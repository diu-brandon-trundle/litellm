# 06 - Observability, Logging und Alerting

Dieses Kapitel behandelt, wie man sieht, was der eigene LiteLLM-Proxy gerade tut: welche Integrationen eine Kopie jedes Requests/jeder Response erhalten können, wie man Prometheus-Metriken bereitstellt, wie man Distributed Tracing anbindet, und wie man Slack-/Teams-/E-Mail-/Webhook-Alerts erhält, wenn operativ etwas schiefläuft (Budget überschritten, ein Deployment fällt aus, Requests hängen).

Alles hier basiert auf zwei Dateien im Checkout:

- `litellm/integrations/` - ein Modul oder Subpackage pro Logging-/Observability-Ziel
- `litellm/proxy/_types.py` - die `litellm_settings`- und `general_settings`-Felder, über die Integrationen in `config.yaml` eingebunden werden

## 1. Das Callback-System

LiteLLM protokolliert jeden LLM-Call über ein Callback-System. Man verweist in `config.yaml` unter `litellm_settings` per Namen auf eine oder mehrere Integrationen:

```yaml
litellm_settings:
  callbacks: ["datadog"]          # runs on both success and failure
  success_callback: ["langfuse"]  # runs only when the call succeeds
  failure_callback: ["slack"]     # runs only when the call fails/errors
```

Die drei Listen (`callbacks`, `success_callback`, `failure_callback`) befinden sich alle in `litellm/__init__.py` (die Module-Level-Listen `success_callback`, `failure_callback`, `callbacks`) und werden beim Proxy-Start aus `litellm_settings` befüllt. Der Unterschied, der im Alltag zählt:

- `callbacks`: löst die genannte Integration bei jedem Call aus, ob erfolgreich oder fehlgeschlagen. Verwendet man dies für alles, wovon man einen vollständigen Audit-Trail haben möchte (Datadog, S3, GCS, ein SIEM).
- `success_callback`: löst nur aus, wenn der Call erfolgreich abgeschlossen wurde. Typisch für Cost-/Usage-Tracker, bei denen ein fehlgeschlagener Call nichts zu protokollieren hat (Langfuse, OpenMeter, Lago).
- `failure_callback`: löst nur bei einem Fehler aus. Typisch für Alerting-artige Integrationen (Slack), bei denen man keine Nachricht pro erfolgreichem Call möchte, sondern nur, wenn etwas kaputtgeht.

Mehrere Integrationen können im selben Array aufgeführt werden (z. B. `success_callback: ["langfuse", "datadog", "prometheus"]`), und jede davon ist eine eigene `CustomLogger`-Instanz (`litellm/integrations/custom_logger.py`), die unabhängig aufgerufen wird, sodass eine fehlschlagende Integration beim Loggen eine andere nicht blockiert.

`litellm/proxy/proxy_server.py` gleicht jeden String in diesen Listen mit einer festen Menge bekannter Integrationsnamen ab (siehe die Zweige `elif logging_integration == "datadog":` / `"otel"` / `"arize"` / `"generic_api"` / `"prometheus"` / `"langfuse"` in `litellm/litellm_core_utils/litellm_logging.py`) und konstruiert die passende Klasse aus `litellm/integrations/`. Alles, was nicht in dieser Liste steht, wird als No-Op-String behandelt und ignoriert, daher lohnt sich ein Abgleich der Schreibweise mit den Tabellen unten.

Callbacks lassen sich außerdem pro Team oder pro Key (nicht nur proxy-weit) über `TeamCallbackMetadata` (`litellm/proxy/_types.py`) aktivieren, die dieselbe `success_callback`- / `failure_callback`- / `callbacks`-Struktur akzeptiert, plus `callback_vars` für Credentials pro Team (aktuell unterstützt nur Langfuse `callback_vars`).

## 2. Logging-/Observability-Integrationen in `litellm/integrations/`

Das Verzeichnis enthält weit mehr Einträge, als ein einzelnes Team je nutzen wird. Unten stehen die tatsächlich in diesem Checkout vorhandenen, nach Zweck gruppiert. Die Konfigurationsschnipsel zeigen `success_callback`; für zusätzliches Failure-Logging derselben Integration tauscht man dies gegen `callbacks`.

### 2.1 LLM-Tracing-/Evaluierungsplattformen

Diese zeichnen vollständige Prompts, Completions, Token-Usage auf und erlauben (bei den meisten davon), einzelne Generierungen erneut abzuspielen oder zu evaluieren.

| Integration | Callback-Name | Quelle | Erforderliche Umgebungsvariablen |
|---|---|---|---|
| Langfuse | `langfuse` | `litellm/integrations/langfuse/` | `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`, optional `LANGFUSE_HOST` |
| Langfuse (OTEL-Exporter, v3) | `langfuse_otel` | `litellm/integrations/langfuse/` | wie oben |
| LangSmith | `langsmith` | `litellm/integrations/langsmith.py` | `LANGSMITH_API_KEY`, optional `LANGSMITH_PROJECT` |
| Langtrace | `langtrace` | `litellm/integrations/langtrace.py` | siehe Datei (OTEL-basiert) |
| Arize / Arize Phoenix | `arize` | `litellm/integrations/arize/` | `ARIZE_SPACE_ID` + `ARIZE_SPACE_KEY` oder `ARIZE_API_KEY`, optional `ARIZE_PROJECT_NAME`, `ARIZE_ENDPOINT` |
| Athina | `athina` | `litellm/integrations/athina.py` | siehe Datei |
| Helicone | `helicone` | `litellm/integrations/helicone.py` | siehe Datei |
| Humanloop | `humanloop` | `litellm/integrations/humanloop.py` | siehe Datei |
| Literal AI | `literalai` | `litellm/integrations/literal_ai.py` | siehe Datei |
| Logfire | `logfire` | `litellm/integrations/logfire_logger.py` | siehe Datei |
| MLflow | `mlflow` | `litellm/integrations/mlflow.py` | keine (loggt in lokale/konfigurierte MLflow Tracking-URI) |
| Opik (Comet) | `opik` | `litellm/integrations/opik/` | siehe Datei |
| PostHog | `posthog` | `litellm/integrations/posthog.py` | siehe Datei |
| PromptLayer | `promptlayer` | `litellm/integrations/prompt_layer.py` | siehe Datei |
| Traceloop (OpenLLMetry) | `traceloop` | `litellm/integrations/traceloop.py` | siehe Datei |
| Weave (Weights & Biases) | `wandb`-artig über `weave` | `litellm/integrations/weave/` | siehe Datei |
| Weights & Biases | `wandb` | `litellm/integrations/weights_biases.py` | siehe Datei |
| Galileo | `galileo` | `litellm/integrations/galileo.py` | `GALILEO_PROJECT_ID`, plus entweder `GALILEO_API_KEY` oder `GALILEO_USERNAME`/`GALILEO_PASSWORD` |
| Greenscale | `greenscale` | `litellm/integrations/greenscale.py` | siehe Datei |
| Braintrust | `braintrust` | `litellm/integrations/braintrust_logging.py` | `braintrust_api_key`, `braintrust_project_name` |
| Argilla | `argilla` | `litellm/integrations/argilla.py` | siehe Datei |
| DeepEval | `deepeval` | `litellm/integrations/deepeval/` | siehe Datei |
| Lunary | `lunary` | `litellm/integrations/lunary.py` | siehe Datei |

Beispiel: Langfuse hinzufügen für vollständige Trace-/Eval-Sichtbarkeit jeder Completion.

```yaml
litellm_settings:
  success_callback: ["langfuse"]
```

```bash
export LANGFUSE_PUBLIC_KEY=pk-lf-...
export LANGFUSE_SECRET_KEY=sk-lf-...
```

Die genaue Integrationsmenge und ihre über die UI konfigurierbaren Parameter sind ebenfalls in `litellm/integrations/callback_configs.json` erfasst, welche die Auswahl "Add Logging Callback" im Admin UI antreibt (Arize, Braintrust, Custom Callback API, Datadog, Datadog Metrics, Galileo, Datadog Cost Management, Lago, Langfuse, Langfuse OTEL, LangSmith, New Relic, OpenMeter, OTEL, S3, SQS, Stand dieses Checkouts).

### 2.2 Infrastruktur / Metriken / APM

| Integration | Callback-Name | Quelle | Erforderliche Umgebungsvariablen |
|---|---|---|---|
| Datadog (Logs) | `datadog` | `litellm/integrations/datadog/datadog.py` | `DD_API_KEY`, `DD_SITE` (z. B. `us5.datadoghq.com`) |
| Datadog (Custom Metrics) | `datadog_metrics` | `litellm/integrations/datadog/` | `DD_API_KEY`, `DD_SITE` |
| Datadog Cloud Cost Management | `datadog_cost_management` | `litellm/integrations/datadog/datadog_cost_management.py` | `DD_API_KEY`, `DD_APP_KEY`, `DD_SITE` |
| New Relic | `newrelic` | `litellm/integrations/newrelic/` | `NEW_RELIC_LICENSE_KEY`, `NEW_RELIC_APP_NAME` |
| Prometheus | `prometheus` | `litellm/integrations/prometheus.py` | keine (selbst gehostetes `/metrics`) |
| OpenTelemetry | `otel` | `litellm/integrations/opentelemetry.py`, `litellm/integrations/otel/` | `OTEL_EXPORTER_OTLP_ENDPOINT` (oder `OTEL_ENDPOINT`), optional `OTEL_EXPORTER_OTLP_HEADERS` |
| Azure Sentinel / Log Analytics | (Azure Monitor Logs Ingestion API) | `litellm/integrations/azure_sentinel/azure_sentinel.py` | siehe Datei |
| AgentOps | (OTEL-basiert) | `litellm/integrations/agentops/agentops.py` | siehe Datei |

Datadog-Beispiel:

```yaml
litellm_settings:
  callbacks: ["datadog"]
```

```bash
export DD_API_KEY=...
export DD_SITE=us5.datadoghq.com
```

Wer den Proxy auf ECS/EKS mit einem Datadog-Agent-Sidecar betreibt, statt direkt an Datadogs Intake zu senden, richtet ihn stattdessen über `LITELLM_DD_AGENT_HOST` und `LITELLM_DD_AGENT_PORT` (Standard `10518`) auf den Agent aus, anstatt den direkten API-Key-Pfad zu nutzen.

### 2.3 Bucket-/Queue-Senken (Rohdaten-Export)

Diese schreiben die rohe `StandardLoggingPayload` für jeden Call an einen dauerhaften Speicherort, was nützlich ist, um eine eigene Pipeline stromabwärts zu bauen (Athena über S3, BigQuery über GCS usw.), anstatt Logs in einer Vendor-UI anzusehen.

| Integration | Callback-Name | Quelle |
|---|---|---|
| AWS S3 | `s3` | `litellm/integrations/s3.py`, `s3_v2.py` |
| AWS SQS | `sqs` | `litellm/integrations/sqs.py` |
| AWS DynamoDB | `dynamodb` | `litellm/integrations/dynamodb.py` |
| GCS Bucket | `gcs_bucket` | `litellm/integrations/gcs_bucket/` |
| GCS Pub/Sub | `gcs_pubsub` | `litellm/integrations/gcs_pubsub/` |
| Azure Blob Storage | `azure_storage` | `litellm/integrations/azure_storage/azure_storage.py` |
| Supabase | `supabase` | `litellm/integrations/supabase.py` |

Da dieses Deployment auf AWS läuft, ist S3 die naheliegende Wahl für ein dauerhaftes, günstiges Append-only-Log jedes Requests:

```yaml
litellm_settings:
  callbacks: ["s3"]
```

```yaml
# additional s3 settings live under general_settings.s3_callback_params or are passed
# as s3_bucket_name / s3_region_name dynamic params (see callback_configs.json)
```

### 2.4 Generischer / benutzerdefinierter Webhook

`generic_api` (`litellm/integrations/generic_api/generic_api_callback.py`) sendet ein JSON-Payload per POST an einen beliebigen, selbst kontrollierten HTTP-Endpoint, sodass man für eine interne Log-Pipeline keine maßgeschneiderte Integration benötigt.

```yaml
litellm_settings:
  success_callback: ["generic_api"]
```

```bash
export GENERIC_LOGGER_ENDPOINT=https://internal-logs.example.com/ingest
export GENERIC_LOGGER_HEADERS="Authorization: Bearer xyz"
```

`litellm/integrations/generic_api/generic_api_compatible_callbacks.json` liefert außerdem einige vorgefertigte Ziele auf Basis desselben generischen Mechanismus (z. B. `sumologic`, `rubrik`, `qualifire_eval`), die nur das Setzen ihrer jeweiligen `*_WEBHOOK_URL` / `*_API_KEY` Umgebungsvariablen erfordern.

### 2.5 Cost-/FinOps-Export (angrenzend, nicht Kern-Observability)

`cloudzero` (`litellm/integrations/cloudzero/`), `vantage` (`litellm/integrations/vantage/vantage_logger.py`, aufgebaut auf der gemeinsam genutzten `focus` FOCUS-Spec-Export-Pipeline in `litellm/integrations/focus/`), `openmeter` und `lago` exportieren Spend-Daten an externe Billing-/FinOps-Plattformen statt an ein Observability-Backend. Sie sind hier der Vollständigkeit halber aufgeführt, da sie im selben Verzeichnis `litellm/integrations/` liegen und denselben Callback-Mechanismus nutzen, aber das alltägliche Spend-Tracking und Budgets werden im Budgets-Kapitel behandelt.

## 3. Prometheus-Metriken

`"prometheus"` zu `callbacks` hinzufügen (funktioniert problemlos neben anderen Integrationen):

```yaml
litellm_settings:
  callbacks: ["prometheus"]
```

Beim Start bindet `litellm/integrations/prometheus.py` einen Metriken-Endpoint unter `/metrics` ein (`PrometheusLogger._mount_metrics_endpoint`, `app.mount("/metrics", metrics_app)` in `litellm/proxy/proxy_server.py`), und der Zugriff darauf kann über `PrometheusAuthMiddleware` (`litellm/proxy/middleware/prometheus_auth_middleware.py`) abgesichert werden.

Bereitgestellte Metriken (alle in `PrometheusLogger.__init__`, `litellm/integrations/prometheus.py` definiert) umfassen unter anderem:

- Request-Volumen/Latenz: `litellm_proxy_total_requests_metric`, `litellm_proxy_failed_requests_metric`, `litellm_request_total_latency_metric`, `litellm_llm_api_latency_metric`, `litellm_llm_api_time_to_first_token_metric`, `litellm_overhead_latency_metric`, `litellm_request_queue_time_metric`
- Spend und Tokens: `litellm_spend_metric`, `litellm_total_tokens_metric`, `litellm_input_tokens_metric`, `litellm_output_tokens_metric`, `litellm_input_cached_tokens_metric`, `litellm_images_generated_metric`, `litellm_video_duration_seconds_metric`
- Budget-Gauges: `litellm_remaining_team_budget_metric`, `litellm_remaining_user_budget_metric`, `litellm_remaining_api_key_budget_metric`, `litellm_remaining_org_budget_metric`, `litellm_provider_remaining_budget_metric` (sowie die passenden Gauges `*_max_budget_metric` / `*_budget_remaining_hours_metric`)
- Rate Limits: `litellm_api_key_rate_limit_allowed_metric`, `litellm_api_key_rate_limit_used_metric`, `litellm_team_rate_limit_allowed_metric`, `litellm_team_rate_limit_used_metric`, `litellm_remaining_requests_metric`, `litellm_remaining_tokens_metric`
- Deployment-Gesundheit: `litellm_deployment_total_requests`
- Guardrails: `litellm_guardrail_latency_metric`, `litellm_guardrail_errors_total`, `litellm_guardrail_requests_total`
- Cache: `litellm_cache_hits_metric`, `litellm_cache_misses_metric`, `litellm_cached_tokens_metric`
- Sonstige Zähler: `litellm_callback_logging_failures_metric`, `litellm_mcp_tool_calls_total`, `litellm_managed_batch_created_total`, `litellm_managed_file_created_total`, `litellm_check_batch_cost_jobs_processed_total`

Im Repository-Root liegt eine Starter-Scrape-Konfiguration für Prometheus unter `prometheus.yml`:

```yaml
global:
  scrape_interval: 15s

scrape_configs:
  - job_name: 'litellm'
    static_configs:
      - targets: ['litellm:4000']
```

Für das AWS-Deployment richtet man die `targets` dahin aus, wo der Proxy innerhalb der VPC erreichbar ist (der DNS-Name der ALB-/NLB-Target-Group, oder der Cloud-Map-Name des ECS-Service, falls Service-zu-Service gescraped wird), statt des Docker-Compose-Hostnamens `litellm`, und betreibt Prometheus (oder ein verwaltetes Äquivalent wie AWS Managed Service for Prometheus) mit dieser Scrape-Konfiguration. Dies betrifft nur den Metriken-Endpoint; die umgebende Infrastruktur dafür wird in diesem Kapitel nicht behandelt.

Wer mehrere uvicorn-Worker betreibt, sollte `PROMETHEUS_MULTIPROC_DIR` setzen, damit Metriken über die Prozesse hinweg korrekt aggregiert werden (`litellm/proxy/proxy_server.py` liest dies beim Start, um tote Worker über `litellm/proxy/prometheus_cleanup.py` zu bereinigen).

## 4. OpenTelemetry-Tracing

`"otel"` zu `callbacks` oder `success_callback` hinzufügen:

```yaml
litellm_settings:
  callbacks: ["otel"]
```

```bash
export OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector.internal:4318
export OTEL_EXPORTER_OTLP_HEADERS="x-honeycomb-team=YOUR_API_KEY"   # example, any OTLP-compatible backend
```

`litellm/integrations/opentelemetry.py` erzeugt einen Span pro LLM-Call (und pro Management-Endpoint-Call, über `ManagementEndpointLoggingPayload`) mit Request-/Response-Metadaten, Modell, Latenz sowie Token-/Cost-Attributen unter Verwendung der Semantic-Convention-Helfer in `litellm/integrations/opentelemetry_utils/gen_ai_semconv.py`. Relevante Umgebungsvariablen:

- `OTEL_EXPORTER_OTLP_ENDPOINT` / `OTEL_ENDPOINT`: wohin Spans gesendet werden (jeder OTLP-Collector: ein ADOT-/OpenTelemetry-Collector-Sidecar, Honeycomb, Grafana Tempo usw.)
- `OTEL_EXPORTER_OTLP_PROTOCOL` / `OTEL_EXPORTER`: standardmäßig `console`, sofern nicht gesetzt, sodass Spans lokal ausgegeben werden, solange kein Endpoint konfiguriert ist
- `OTEL_SERVICE_NAME` (Standard `litellm`), `OTEL_ENVIRONMENT_NAME` (Standard `production`)
- `LITELLM_OTEL_INTEGRATION_ENABLE_METRICS` / `LITELLM_OTEL_INTEGRATION_ENABLE_EVENTS`: optionale Aktivierung von OTEL-Metriken/-Events zusätzlich zu Traces

Mehrere andere Integrationen in diesem Checkout bauen selbst auf dem OTEL-SDK auf, statt ein eigenes Wire-Protokoll mitzuliefern, insbesondere `arize` (`arize_phoenix.py` kann direkt an Arizes gehosteten OTLP-Endpoint exportieren), `langfuse_otel`, `langtrace`, `traceloop` und `agentops`. Wer bereits einen OTEL-Collector betreibt, für den ist es oft einfacher, nur `"otel"` aufzulisten (wobei der Collector auf mehrere Backends verteilt), als jeden vendor-spezifischen Callback einzeln hinzuzufügen.

## 5. Alerting (Slack, Microsoft Teams, E-Mail, Webhook)

Alerting ist ein von den Logging-Callbacks getrenntes System: Es existiert, um einen Menschen (per Chat/E-Mail) über operative Ereignisse zu benachrichtigen, nicht um jeden Call aufzuzeichnen. Es wird unter `general_settings` konfiguriert, nicht unter `litellm_settings`:

```yaml
general_settings:
  alerting: ["slack"]
  alerting_threshold: 300   # seconds; alert if a request hangs this long
```

```bash
export SLACK_WEBHOOK_URL=https://hooks.slack.com/services/T000/B000/XXXX
```

Die Implementierung liegt in `litellm/integrations/SlackAlerting/`:

- `slack_alerting.py`: die zentrale Klasse `SlackAlerting`, batcht und versendet Alerts
- `batching_handler.py`: batcht Alerts, damit ein Ausbruch von Fehlern den Channel nicht zuspammt (Flush alle ~10s oder nach genügend Ereignissen)
- `budget_alert_types.py`: eine Klasse pro Budget-Alert-Scope (Proxy, Team, User, Key/Token, Soft Budget, Projected-Limit-Exceeded), jede weiß, wie sie ihren Cache-Key und ihre Nachricht baut
- `ms_teams.py`: dieselben Alert-Payloads, umformatiert für einen Microsoft-Teams-Incoming-Webhook (`MS_TEAMS_WEBHOOK_URL`)
- `hanging_request_check.py`: Hintergrund-Check, der `llm_requests_hanging` auslöst, wenn ein Request `alerting_threshold` überschreitet

`general_settings.alerting` akzeptiert `"slack"` (Slack-Format-Nachricht, funktioniert auch gegen jeden Slack-kompatiblen Webhook wie Rocket.Chat oder Mattermost), `"webhook"` (strukturiertes JSON, das per POST an `WEBHOOK_URL` gesendet wird, um es in einen eigenen Alert-Router einzuspeisen) sowie `"email"` (`litellm/integrations/email_alerting.py`, verwendet `SMTP_*` / `EMAIL_SUPPORT_CONTACT` Umgebungsvariablen). Microsoft Teams ist auf der Slack-Alerting-Pipeline aufgesetzt und wird über `MS_TEAMS_WEBHOOK_URL` aktiviert statt über einen separaten Eintrag in `general_settings.alerting`.

### Alert-Typen

`alert_types` (Standard: alle, definiert als `AlertType` in `litellm/types/integrations/slack_alerting.py`) steuert, welche Ereignisse tatsächlich einen Alert auslösen:

| Kategorie | Alert-Typen |
|---|---|
| Call-Gesundheit | `llm_exceptions`, `llm_too_slow`, `llm_requests_hanging` |
| Spend / Budget | `budget_alerts` (überschrittene/Schwellenwert-/Soft-Budget-/Projected-Limit-Ereignisse über Proxy-, Team-, User-, Key-, Org-, Projekt-Scopes hinweg), `spend_reports`, `failed_tracking_spend`, `user_spend_thresholds`, `user_spend_anomalies` |
| Infrastruktur | `db_exceptions`, `outage_alerts`, `region_outage_alerts`, `cooldown_deployment` |
| Modell-Lifecycle | `new_model_added`, `model_deprecation_warnings` |
| Reporting | `daily_reports` (tägliche Zusammenfassung zu Deployment-Latenz/-Fehlern), `fallback_reports` |
| Key-/Team-/User-CRUD | `new_virtual_key_created`, `virtual_key_updated`, `virtual_key_deleted`, `new_team_created`, `team_updated`, `team_deleted`, `new_internal_user_created`, `internal_user_updated`, `internal_user_deleted` |

Um bestimmte Alert-Typen an unterschiedliche Webhooks zu routen (z. B. Budget-Alerts an einen #finance-Channel, Outages an #on-call):

```yaml
general_settings:
  alerting: ["slack"]
  alert_types: ["budget_alerts", "outage_alerts", "llm_too_slow"]
  alert_to_webhook_url:
    budget_alerts: "https://hooks.slack.com/services/T000/FINANCE/XXXX"
    outage_alerts: "https://hooks.slack.com/services/T000/ONCALL/XXXX"
```

`alerting_args` erlaubt es, Batching-/Cache-Verhalten fein abzustimmen (z. B. `daily_report_frequency`, `budget_alert_ttl`, `outage_alert_ttl`, `minor_outage_alert_threshold`, `major_outage_alert_threshold`) - siehe `SlackAlertingArgs` in `litellm/types/integrations/slack_alerting.py` für die vollständige Liste samt Standardwerten.

## 6. Zusammenhang mit Spend Logs in der Datenbank

Die Integrationen und Metriken in diesem Kapitel (Langfuse-Traces, Datadog-Logs, Prometheus-Zähler, OTEL-Spans, Slack-Alerts) sind sämtlich punktuelle Observability-Signale, die aus dem Proxy-Prozess heraus versendet werden; sie sind nicht die Source of Truth für die Budget-Durchsetzung. Persistente, abfragbare Spend-/Usage-Datensätze (verwendet für Budget-Enforcement, den Usage-Tab im Admin UI und die `/spend`-Endpoints) liegen in der Postgres-Datenbank des Proxys und werden im Budgets-Kapitel behandelt.
