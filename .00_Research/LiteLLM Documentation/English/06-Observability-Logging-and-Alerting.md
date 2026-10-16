# 06 - Observability, Logging, and Alerting

This chapter covers how to see what your LiteLLM proxy is doing: which integrations can receive a copy of every request/response, how to expose Prometheus metrics, how to wire up distributed tracing, and how to get Slack/Teams/email/webhook alerts when something operational goes wrong (budget crossed, a deployment goes down, requests are hanging).

Everything here is driven by two files in the checkout:

- `litellm/integrations/` - one module or subpackage per logging/observability destination
- `litellm/proxy/_types.py` - the `litellm_settings` and `general_settings` fields that wire integrations into `config.yaml`

## 1. The callback system

LiteLLM logs every LLM call through a callback system. You point it at one or more integrations by name in `config.yaml`, under `litellm_settings`:

```yaml
litellm_settings:
  callbacks: ["datadog"]          # runs on both success and failure
  success_callback: ["langfuse"]  # runs only when the call succeeds
  failure_callback: ["slack"]     # runs only when the call fails/errors
```

The three lists (`callbacks`, `success_callback`, `failure_callback`) are all in `litellm/__init__.py` (`success_callback`, `failure_callback`, `callbacks` module-level lists) and are populated from `litellm_settings` at proxy startup. The distinction that matters day to day:

- `callbacks`: fires the named integration for every call, success or failure. Use this for anything you want a full audit trail of (Datadog, S3, GCS, a SIEM).
- `success_callback`: only fires when the call completed. Typical for cost/usage trackers where a failed call has nothing to log (Langfuse, OpenMeter, Lago).
- `failure_callback`: only fires on error. Typical for alerting-style integrations (Slack) where you don't want a message per successful call, only when something breaks.

Multiple integrations can be listed in the same array (e.g. `success_callback: ["langfuse", "datadog", "prometheus"]`), and each one is a separate `CustomLogger` instance (`litellm/integrations/custom_logger.py`) invoked independently, so one integration failing to log doesn't block another.

`litellm/proxy/proxy_server.py` resolves each string in these lists against a fixed set of known integration names (see the `elif logging_integration == "datadog":` / `"otel"` / `"arize"` / `"generic_api"` / `"prometheus"` / `"langfuse"` branches in `litellm/litellm_core_utils/litellm_logging.py`) and constructs the matching class from `litellm/integrations/`. Anything not in that list is treated as a no-op string and ignored, so double-check spelling against the tables below.

You can also enable callbacks per-team or per-key (not just proxy-wide) via `TeamCallbackMetadata` (`litellm/proxy/_types.py`), which accepts the same `success_callback` / `failure_callback` / `callbacks` shape plus `callback_vars` for per-team credentials (currently only Langfuse honors `callback_vars`).

## 2. Logging / observability integrations found in `litellm/integrations/`

The directory has far more entries than any one team will use. Below are the ones actually present in this checkout, grouped by purpose. Config snippets show `success_callback`; swap in `callbacks` if you also want failure logging from the same integration.

### 2.1 LLM tracing / evaluation platforms

These record full prompts, completions, token usage and (for most of them) let you replay or evaluate individual generations.

| Integration | Callback name | Source | Required env vars |
|---|---|---|---|
| Langfuse | `langfuse` | `litellm/integrations/langfuse/` | `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`, optional `LANGFUSE_HOST` |
| Langfuse (OTEL exporter, v3) | `langfuse_otel` | `litellm/integrations/langfuse/` | same as above |
| LangSmith | `langsmith` | `litellm/integrations/langsmith.py` | `LANGSMITH_API_KEY`, optional `LANGSMITH_PROJECT` |
| Langtrace | `langtrace` | `litellm/integrations/langtrace.py` | see file (OTEL-based) |
| Arize / Arize Phoenix | `arize` | `litellm/integrations/arize/` | `ARIZE_SPACE_ID` + `ARIZE_SPACE_KEY` or `ARIZE_API_KEY`, optional `ARIZE_PROJECT_NAME`, `ARIZE_ENDPOINT` |
| Athina | `athina` | `litellm/integrations/athina.py` | see file |
| Helicone | `helicone` | `litellm/integrations/helicone.py` | see file |
| Humanloop | `humanloop` | `litellm/integrations/humanloop.py` | see file |
| Literal AI | `literalai` | `litellm/integrations/literal_ai.py` | see file |
| Logfire | `logfire` | `litellm/integrations/logfire_logger.py` | see file |
| MLflow | `mlflow` | `litellm/integrations/mlflow.py` | none (logs to local/configured MLflow tracking URI) |
| Opik (Comet) | `opik` | `litellm/integrations/opik/` | see file |
| PostHog | `posthog` | `litellm/integrations/posthog.py` | see file |
| PromptLayer | `promptlayer` | `litellm/integrations/prompt_layer.py` | see file |
| Traceloop (OpenLLMetry) | `traceloop` | `litellm/integrations/traceloop.py` | see file |
| Weave (Weights & Biases) | `wandb`-style via `weave` | `litellm/integrations/weave/` | see file |
| Weights & Biases | `wandb` | `litellm/integrations/weights_biases.py` | see file |
| Galileo | `galileo` | `litellm/integrations/galileo.py` | `GALILEO_PROJECT_ID`, plus either `GALILEO_API_KEY` or `GALILEO_USERNAME`/`GALILEO_PASSWORD` |
| Greenscale | `greenscale` | `litellm/integrations/greenscale.py` | see file |
| Braintrust | `braintrust` | `litellm/integrations/braintrust_logging.py` | `braintrust_api_key`, `braintrust_project_name` |
| Argilla | `argilla` | `litellm/integrations/argilla.py` | see file |
| DeepEval | `deepeval` | `litellm/integrations/deepeval/` | see file |
| Lunary | `lunary` | `litellm/integrations/lunary.py` | see file |

Example: add Langfuse for full trace/eval visibility of every completion.

```yaml
litellm_settings:
  success_callback: ["langfuse"]
```

```bash
export LANGFUSE_PUBLIC_KEY=pk-lf-...
export LANGFUSE_SECRET_KEY=sk-lf-...
```

The precise integration set and their UI-configurable parameters are also captured in `litellm/integrations/callback_configs.json`, which is what drives the "Add Logging Callback" picker in the Admin UI (Arize, Braintrust, Custom Callback API, Datadog, Datadog Metrics, Galileo, Datadog Cost Management, Lago, Langfuse, Langfuse OTEL, LangSmith, New Relic, OpenMeter, OTEL, S3, SQS as of this checkout).

### 2.2 Infra / metrics / APM

| Integration | Callback name | Source | Required env vars |
|---|---|---|---|
| Datadog (logs) | `datadog` | `litellm/integrations/datadog/datadog.py` | `DD_API_KEY`, `DD_SITE` (e.g. `us5.datadoghq.com`) |
| Datadog (custom metrics) | `datadog_metrics` | `litellm/integrations/datadog/` | `DD_API_KEY`, `DD_SITE` |
| Datadog Cloud Cost Management | `datadog_cost_management` | `litellm/integrations/datadog/datadog_cost_management.py` | `DD_API_KEY`, `DD_APP_KEY`, `DD_SITE` |
| New Relic | `newrelic` | `litellm/integrations/newrelic/` | `NEW_RELIC_LICENSE_KEY`, `NEW_RELIC_APP_NAME` |
| Prometheus | `prometheus` | `litellm/integrations/prometheus.py` | none (self-hosted `/metrics`) |
| OpenTelemetry | `otel` | `litellm/integrations/opentelemetry.py`, `litellm/integrations/otel/` | `OTEL_EXPORTER_OTLP_ENDPOINT` (or `OTEL_ENDPOINT`), optional `OTEL_EXPORTER_OTLP_HEADERS` |
| Azure Sentinel / Log Analytics | (Azure Monitor Logs Ingestion API) | `litellm/integrations/azure_sentinel/azure_sentinel.py` | see file |
| AgentOps | (OTEL-based) | `litellm/integrations/agentops/agentops.py` | see file |

Datadog example:

```yaml
litellm_settings:
  callbacks: ["datadog"]
```

```bash
export DD_API_KEY=...
export DD_SITE=us5.datadoghq.com
```

If you're running the proxy on ECS/EKS with a Datadog Agent sidecar instead of shipping straight to Datadog's intake, point it at the agent with `LITELLM_DD_AGENT_HOST` and `LITELLM_DD_AGENT_PORT` (default `10518`) instead of the direct API key path.

### 2.3 Bucket / queue sinks (raw log export)

These write the raw `StandardLoggingPayload` for each call somewhere durable, useful for building your own pipeline downstream (Athena over S3, BigQuery over GCS, etc.) rather than viewing logs in a vendor UI.

| Integration | Callback name | Source |
|---|---|---|
| AWS S3 | `s3` | `litellm/integrations/s3.py`, `s3_v2.py` |
| AWS SQS | `sqs` | `litellm/integrations/sqs.py` |
| AWS DynamoDB | `dynamodb` | `litellm/integrations/dynamodb.py` |
| GCS Bucket | `gcs_bucket` | `litellm/integrations/gcs_bucket/` |
| GCS Pub/Sub | `gcs_pubsub` | `litellm/integrations/gcs_pubsub/` |
| Azure Blob Storage | `azure_storage` | `litellm/integrations/azure_storage/azure_storage.py` |
| Supabase | `supabase` | `litellm/integrations/supabase.py` |

Since this deployment is on AWS, S3 is the natural fit for a durable, cheap append-only log of every request:

```yaml
litellm_settings:
  callbacks: ["s3"]
```

```yaml
# additional s3 settings live under general_settings.s3_callback_params or are passed
# as s3_bucket_name / s3_region_name dynamic params (see callback_configs.json)
```

### 2.4 Generic / custom webhook

`generic_api` (`litellm/integrations/generic_api/generic_api_callback.py`) posts a JSON payload to any HTTP endpoint you control, so you don't need a bespoke integration for an internal log pipeline.

```yaml
litellm_settings:
  success_callback: ["generic_api"]
```

```bash
export GENERIC_LOGGER_ENDPOINT=https://internal-logs.example.com/ingest
export GENERIC_LOGGER_HEADERS="Authorization: Bearer xyz"
```

`litellm/integrations/generic_api/generic_api_compatible_callbacks.json` also ships a few pre-templated destinations built on the same generic mechanism (e.g. `sumologic`, `rubrik`, `qualifire_eval`) that only require setting their specific `*_WEBHOOK_URL` / `*_API_KEY` env vars.

### 2.5 Cost / FinOps export (adjacent, not core observability)

`cloudzero` (`litellm/integrations/cloudzero/`), `vantage` (`litellm/integrations/vantage/vantage_logger.py`, built on the shared `focus` FOCUS-spec export pipeline in `litellm/integrations/focus/`), `openmeter`, and `lago` export spend data to external billing/FinOps platforms rather than to an observability backend. They're listed here for completeness since they live in the same `litellm/integrations/` directory and use the same callback mechanism, but day-to-day spend tracking and budgets are covered in the budgets chapter.

## 3. Prometheus metrics

Add `"prometheus"` to `callbacks` (it works fine alongside other integrations):

```yaml
litellm_settings:
  callbacks: ["prometheus"]
```

On startup, `litellm/integrations/prometheus.py` mounts a metrics endpoint at `/metrics` (`PrometheusLogger._mount_metrics_endpoint`, `app.mount("/metrics", metrics_app)` in `litellm/proxy/proxy_server.py`), and access to it can be gated by `PrometheusAuthMiddleware` (`litellm/proxy/middleware/prometheus_auth_middleware.py`).

Metrics exposed (all defined in `PrometheusLogger.__init__`, `litellm/integrations/prometheus.py`) include, among others:

- Request volume/latency: `litellm_proxy_total_requests_metric`, `litellm_proxy_failed_requests_metric`, `litellm_request_total_latency_metric`, `litellm_llm_api_latency_metric`, `litellm_llm_api_time_to_first_token_metric`, `litellm_overhead_latency_metric`, `litellm_request_queue_time_metric`
- Spend and tokens: `litellm_spend_metric`, `litellm_total_tokens_metric`, `litellm_input_tokens_metric`, `litellm_output_tokens_metric`, `litellm_input_cached_tokens_metric`, `litellm_images_generated_metric`, `litellm_video_duration_seconds_metric`
- Budget gauges: `litellm_remaining_team_budget_metric`, `litellm_remaining_user_budget_metric`, `litellm_remaining_api_key_budget_metric`, `litellm_remaining_org_budget_metric`, `litellm_provider_remaining_budget_metric` (and matching `*_max_budget_metric` / `*_budget_remaining_hours_metric` gauges)
- Rate limits: `litellm_api_key_rate_limit_allowed_metric`, `litellm_api_key_rate_limit_used_metric`, `litellm_team_rate_limit_allowed_metric`, `litellm_team_rate_limit_used_metric`, `litellm_remaining_requests_metric`, `litellm_remaining_tokens_metric`
- Deployment health: `litellm_deployment_total_requests`
- Guardrails: `litellm_guardrail_latency_metric`, `litellm_guardrail_errors_total`, `litellm_guardrail_requests_total`
- Cache: `litellm_cache_hits_metric`, `litellm_cache_misses_metric`, `litellm_cached_tokens_metric`
- Misc counters: `litellm_callback_logging_failures_metric`, `litellm_mcp_tool_calls_total`, `litellm_managed_batch_created_total`, `litellm_managed_file_created_total`, `litellm_check_batch_cost_jobs_processed_total`

The repo root ships a starter Prometheus scrape config at `prometheus.yml`:

```yaml
global:
  scrape_interval: 15s

scrape_configs:
  - job_name: 'litellm'
    static_configs:
      - targets: ['litellm:4000']
```

For the AWS deployment, point the `targets` at wherever the proxy is reachable inside the VPC (the ALB/NLB target group DNS name, or the ECS service's Cloud Map name if scraping service-to-service) instead of the Docker Compose hostname `litellm`, and run Prometheus (or a managed equivalent such as AWS Managed Service for Prometheus) with that scrape config. This is a metrics-endpoint concern only; the surrounding infrastructure for it is not covered in this chapter.

If you run multiple uvicorn workers, set `PROMETHEUS_MULTIPROC_DIR` so metrics are aggregated correctly across processes (`litellm/proxy/proxy_server.py` reads this at startup to reconcile dead workers via `litellm/proxy/prometheus_cleanup.py`).

## 4. OpenTelemetry tracing

Add `"otel"` to `callbacks` or `success_callback`:

```yaml
litellm_settings:
  callbacks: ["otel"]
```

```bash
export OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector.internal:4318
export OTEL_EXPORTER_OTLP_HEADERS="x-honeycomb-team=YOUR_API_KEY"   # example, any OTLP-compatible backend
```

`litellm/integrations/opentelemetry.py` creates one span per LLM call (and per management-endpoint call, via `ManagementEndpointLoggingPayload`) carrying request/response metadata, model, latency, and token/cost attributes using the semantic-convention helpers in `litellm/integrations/opentelemetry_utils/gen_ai_semconv.py`. Relevant env vars:

- `OTEL_EXPORTER_OTLP_ENDPOINT` / `OTEL_ENDPOINT`: where spans are shipped (any OTLP collector: an ADOT/OpenTelemetry Collector sidecar, Honeycomb, Grafana Tempo, etc.)
- `OTEL_EXPORTER_OTLP_PROTOCOL` / `OTEL_EXPORTER`: defaults to `console` if unset, so spans just print locally unless you set an endpoint
- `OTEL_SERVICE_NAME` (default `litellm`), `OTEL_ENVIRONMENT_NAME` (default `production`)
- `LITELLM_OTEL_INTEGRATION_ENABLE_METRICS` / `LITELLM_OTEL_INTEGRATION_ENABLE_EVENTS`: opt in to OTEL metrics/events in addition to traces

Several other integrations in this checkout are themselves built on the OTEL SDK rather than shipping their own wire protocol, notably `arize` (`arize_phoenix.py` can export straight to Arize's hosted OTLP endpoint), `langfuse_otel`, `langtrace`, `traceloop`, and `agentops`. If you already run an OTEL collector, listing just `"otel"` (with the collector fanning out to multiple backends) is often simpler than adding each vendor-specific callback separately.

## 5. Alerting (Slack, Microsoft Teams, email, webhook)

Alerting is a separate system from logging callbacks: it exists to notify a human (via chat/email) about operational events, not to record every call. It's configured under `general_settings`, not `litellm_settings`:

```yaml
general_settings:
  alerting: ["slack"]
  alerting_threshold: 300   # seconds; alert if a request hangs this long
```

```bash
export SLACK_WEBHOOK_URL=https://hooks.slack.com/services/T000/B000/XXXX
```

Implementation lives in `litellm/integrations/SlackAlerting/`:

- `slack_alerting.py`: the main `SlackAlerting` class, batches and sends alerts
- `batching_handler.py`: batches alerts so a burst of failures doesn't spam the channel (flush every ~10s or after enough events)
- `budget_alert_types.py`: one class per budget-alert scope (proxy, team, user, key/token, soft budget, projected-limit-exceeded), each knows how to build its cache key and message
- `ms_teams.py`: same alert payloads reformatted for a Microsoft Teams incoming webhook (`MS_TEAMS_WEBHOOK_URL`)
- `hanging_request_check.py`: background check that fires `llm_requests_hanging` when a request exceeds `alerting_threshold`

`general_settings.alerting` accepts `"slack"` (Slack-format message, also works against any Slack-compatible webhook such as Rocket.Chat or Mattermost), `"webhook"` (structured JSON POSTed to `WEBHOOK_URL`, for piping into your own alert router), and `"email"` (`litellm/integrations/email_alerting.py`, uses `SMTP_*` / `EMAIL_SUPPORT_CONTACT` env vars). Microsoft Teams is layered on the Slack alerting pipeline and enabled via `MS_TEAMS_WEBHOOK_URL` rather than a separate `general_settings.alerting` entry.

### Alert types

`alert_types` (default: all of them, defined as `AlertType` in `litellm/types/integrations/slack_alerting.py`) controls which events actually page you:

| Category | Alert types |
|---|---|
| Call health | `llm_exceptions`, `llm_too_slow`, `llm_requests_hanging` |
| Spend / budget | `budget_alerts` (crossed/threshold/soft-budget/projected-limit events across proxy, team, user, key, org, project scopes), `spend_reports`, `failed_tracking_spend`, `user_spend_thresholds`, `user_spend_anomalies` |
| Infra | `db_exceptions`, `outage_alerts`, `region_outage_alerts`, `cooldown_deployment` |
| Model lifecycle | `new_model_added`, `model_deprecation_warnings` |
| Reporting | `daily_reports` (deployment latency/failure digest), `fallback_reports` |
| Key/team/user CRUD | `new_virtual_key_created`, `virtual_key_updated`, `virtual_key_deleted`, `new_team_created`, `team_updated`, `team_deleted`, `new_internal_user_created`, `internal_user_updated`, `internal_user_deleted` |

To route specific alert types to different webhooks (e.g. budget alerts to a #finance channel, outages to #on-call):

```yaml
general_settings:
  alerting: ["slack"]
  alert_types: ["budget_alerts", "outage_alerts", "llm_too_slow"]
  alert_to_webhook_url:
    budget_alerts: "https://hooks.slack.com/services/T000/FINANCE/XXXX"
    outage_alerts: "https://hooks.slack.com/services/T000/ONCALL/XXXX"
```

`alerting_args` lets you tune batching/cache behavior (e.g. `daily_report_frequency`, `budget_alert_ttl`, `outage_alert_ttl`, `minor_outage_alert_threshold`, `major_outage_alert_threshold`) - see `SlackAlertingArgs` in `litellm/types/integrations/slack_alerting.py` for the full list and defaults.

## 6. How this relates to spend logs in the database

The integrations and metrics in this chapter (Langfuse traces, Datadog logs, Prometheus counters, OTEL spans, Slack alerts) are all point-in-time observability signals shipped out of the proxy process; they are not the source of truth for spend enforcement. Persisted, queryable spend/usage records (used for budget enforcement, the Admin UI usage tab, and `/spend` endpoints) live in the proxy's Postgres database and are covered in the budgets chapter.
