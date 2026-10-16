# 01 - Configuration Reference

This chapter covers `config.yaml`: the file that tells the LiteLLM proxy which models it can serve, how it talks to its database and cache, and how the underlying `litellm` Python module should behave. It also covers the environment variable and secrets story, how config can live in the database instead of (or alongside) the YAML file, and how the proxy process is actually started, including how that maps to this team's ECS deployment in `terraform/litellm/aws`.

Everything below is grounded in the real Pydantic models that validate config.yaml (`litellm/proxy/_types.py`, principally `ConfigYAML` and `ConfigGeneralSettings`), the real config-loading code in `litellm/proxy/proxy_server.py`, and the example YAML files shipped in the repo (`proxy_server_config.yaml`, `litellm/proxy/dev_config.yaml`, `litellm/proxy/example_config_yaml/`).

## 1. Top-level sections

A `config.yaml` is a single YAML document. The proxy reads it once at startup (and again on `/config/reload` or when `store_model_in_db` pulls updates from the database). The top-level keys the proxy understands are:

| Section | Purpose |
|---|---|
| `model_list` | The models/deployments the proxy can route to. This is the core of the file: every deployment (provider, credentials, per-deployment limits) lives here. |
| `litellm_settings` | Settings applied directly to the underlying `litellm` Python module (`litellm.drop_params`, `litellm.num_retries`, callbacks, caching, etc.). |
| `general_settings` | Proxy-server-level settings: auth (`master_key`), the database connection, health checks, alerting, admin UI behavior, request-size limits, pass-through endpoints, and more. Documented by `ConfigGeneralSettings` in `litellm/proxy/_types.py`. |
| `router_settings` | Settings passed to the `litellm.Router` instance that actually does load balancing/fallbacks between deployments (routing strategy, Redis for shared rate-limit state, pre-call health checks, model group aliases). Covered in depth in the routing chapter; this chapter only shows what the block looks like. |
| `guardrails` | Guardrail definitions (PII masking, content moderation, prompt injection detection, etc.). Covered in depth in the guardrails chapter. |
| `environment_variables` | A way to set OS environment variables from inside the YAML file itself, instead of (or in addition to) the shell/container environment. |

Other top-level keys exist for narrower features seen in the repo's example configs (`finetune_settings` and `files_settings` for the `/fine_tuning` and `/files` endpoints, `sandbox_tools` for code-interpreter sandboxes) but the six above are what you will touch for day-to-day model and proxy configuration.

A minimal file is just a model list:

```yaml
model_list:
  - model_name: gpt-5-mini
    litellm_params:
      model: gpt-5-mini
```

(`litellm/proxy/dev_config.yaml`, the config used for local proxy development in this repo, is only a little larger than this.)

## 2. `model_list`: defining model deployments

Each entry in `model_list` is validated against `ModelParams` (`litellm/proxy/_types.py`):

```python
class ModelParams(LiteLLMPydanticObjectBase):
    model_name: str
    litellm_params: dict
    model_info: ModelInfo
```

So every entry has exactly three parts:

| Field | What it's for |
|---|---|
| `model_name` | The name clients call. This is what goes in the `model` field of a chat completion request against the proxy. It does not need to match any real provider model name; it is the proxy's own alias. |
| `litellm_params` | The parameters LiteLLM needs to actually make the call: which provider/model to hit, credentials, and per-deployment limits. This is passed straight through to the underlying `litellm.completion()`/`litellm.Router` call, so anything `litellm` accepts as a call kwarg can go here. |
| `model_info` | Optional metadata about the deployment: an explicit `id`, `mode` (`chat`, `completion`, or `embedding`), cost overrides (`input_cost_per_token`, `output_cost_per_token`), `max_tokens`, and `base_model` (used to look up pricing for models, like Azure deployments, whose real base model isn't in the deployment name). If omitted, LiteLLM generates a random `id` and leaves the rest unset. |

### A single deployment

```yaml
model_list:
  - model_name: gpt-4
    litellm_params:
      model: openai/gpt-4.1
      api_key: os.environ/OPENAI_API_KEY
      api_base: os.environ/RECORDER_OPENAI_BASE_URL
      rpm: 480
      timeout: 300
      stream_timeout: 60
```

Common `litellm_params` you'll see across the repo's example configs:

| Key | Meaning |
|---|---|
| `model` | The provider-qualified model, e.g. `openai/gpt-4.1`, `anthropic/claude-sonnet-4-5`, `bedrock/converse/us.anthropic.claude-haiku-4-5-20251001-v1:0`, `azure_ai/claude-sonnet-4-5`, `vertex_ai/claude-opus-4-5@20251101`, `sagemaker/<endpoint>`. The prefix before the `/` selects the provider integration. |
| `api_key`, `api_base`, `api_version` | Provider credentials/endpoint. Almost always written as `os.environ/SOME_VAR` rather than inline (see [Secrets and environment variables](#4-secrets-and-environment-variables) below). |
| `aws_region_name`, `vertex_project`, `vertex_location`, `vertex_credentials` | Provider-specific auth/location parameters (Bedrock, Vertex AI). |
| `rpm`, `tpm` | Requests-per-minute / tokens-per-minute caps used by the router's rate-limit-aware routing strategies. |
| `timeout`, `stream_timeout` | Per-deployment request timeouts (seconds), overriding the global `request_timeout` in `litellm_settings`. |
| `num_retries` | Per-deployment retry count, overriding the global `num_retries`. |
| `input_cost_per_second` / `input_cost_per_token` / `output_cost_per_token` | Cost overrides for providers priced outside the standard per-token model (e.g. a SageMaker endpoint billed per second). |
| `extra_body` | Arbitrary extra JSON merged into the upstream request body, e.g. Vertex AI request labels. |

### Load-balanced pools: reusing `model_name`

Multiple `model_list` entries can share the same `model_name`. The router then treats them as one logical model group and load-balances across the underlying deployments according to `router_settings.routing_strategy` (round robin, least-busy, usage-based, latency-based, etc. - see the routing chapter). This is the standard way to spread traffic across two API keys, two regions, or a primary provider plus a fallback provider under one name:

```yaml
model_list:
  - model_name: gpt-3.5-turbo
    litellm_params:
      model: gpt-3.5-turbo
      api_key: sk-uj6F
    rpm: 3
  - model_name: gpt-3.5-turbo
    litellm_params:
      model: gpt-3.5-turbo
      api_key: sk-Imn
    rpm: 3
  - model_name: gpt-3.5-turbo
    litellm_params:
      model: openrouter/gpt-3.5-turbo
```

(from `litellm/proxy/example_config_yaml/load_balancer.yaml`). A client calling `model: gpt-3.5-turbo` gets routed to one of these three deployments; the client never specifies which one.

`proxy_server_config.yaml` in the repo root does the same thing for `gpt-5-mini-end-user-test` (one Bedrock-style deployment, one direct OpenAI deployment) to demonstrate mixed-provider pooling under a single name.

### Wildcard / pattern model names

A `model_name` (and the `model` inside `litellm_params`) can contain a `*`. The proxy's pattern router (`litellm/router.py`) matches these against whatever the client actually asked for and expands the wildcard at call time. Two shapes show up in `proxy_server_config.yaml`:

```yaml
model_list:
  # catch-all: any OpenAI model name is proxied straight through
  - model_name: "*"
    litellm_params:
      model: openai/*
      api_key: os.environ/OPENAI_API_KEY

  # provider-scoped wildcard: only requests for anthropic/<model> match
  - model_name: "anthropic/*"
    litellm_params:
      model: "anthropic/*"
      api_key: os.environ/ANTHROPIC_API_KEY
  - model_name: "bedrock/*"
    litellm_params:
      model: "bedrock/*"
  - model_name: "groq/*"
    litellm_params:
      model: "groq/*"
      api_key: os.environ/GROQ_API_KEY
```

A bare `model_name: "*"` is a proxy-wide catch-all: it matches any model name the client sends that doesn't match a more specific entry, and forwards it to the named provider unmodified. A scoped wildcard like `"anthropic/*"` only matches requests whose model name has that provider prefix, letting you expose an entire provider's catalog under one API key without listing every model individually.

## 3. `litellm_settings`: module-level behavior

`litellm_settings` is a free-form map (`ConfigYAML.litellm_settings: dict`). At startup, `ProxyConfig.load_config()` in `litellm/proxy/proxy_server.py` walks this map key by key and, for anything not special-cased, applies it directly to the `litellm` module: `setattr(litellm, key, value)`. That means any attribute the `litellm` library itself recognizes can be set here; there's no separate schema to keep in sync.

Fields you'll see used across the repo's config examples:

| Key | Meaning |
|---|---|
| `drop_params` | Silently drop request parameters a provider doesn't support instead of erroring. Used in nearly every example config in the repo. |
| `set_verbose` | Turn on verbose LiteLLM logging. `proxy_server_config.yaml` keeps this commented out with a note that it's not recommended in production. |
| `num_retries` | Default retry count for failed LLM calls, overridable per-deployment via `litellm_params.num_retries`. |
| `request_timeout` | Default request timeout in seconds, overridable per-deployment via `litellm_params.timeout`. |
| `telemetry` | LiteLLM's own anonymous usage telemetry; `False` in every example config in this repo. |
| `context_window_fallbacks` | Maps a model name to a list of fallback model names to retry against if the request hits that model's context window limit, e.g. `[{"gpt-3.5-turbo": ["gpt-3.5-turbo-large"]}]`. |
| `default_team_settings` | Per-`team_id` overrides (own callbacks, own Langfuse project keys, etc.) applied on top of the global settings for requests made under that team. |
| `callbacks`, `success_callback`, `failure_callback` | Register logging/observability integrations (Prometheus, Langfuse, GCS, custom callbacks, etc.). `success_callback`/`failure_callback` fire on completed/failed LLM calls specifically; `callbacks` is the more general hook list. Detailed in the observability chapter. |
| `cache`, `cache_params` | Enable and configure LiteLLM's response cache (Redis, Redis Semantic, S3, in-memory, etc.). Detailed in the caching chapter; note the cache backend here is independent from `general_settings.coordination_redis` (below), which is for cross-pod rate-limit/spend coordination, not response caching. |

Example (`proxy_server_config.yaml`):

```yaml
litellm_settings:
  drop_params: True
  success_callback: ["prometheus"]
  num_retries: 5
  request_timeout: 600
  telemetry: False
  context_window_fallbacks: [{"gpt-3.5-turbo": ["gpt-3.5-turbo-large"]}]
  default_team_settings:
    - team_id: team-1
      success_callback: ["langfuse"]
      failure_callback: ["langfuse"]
      langfuse_public_key: os.environ/LANGFUSE_PROJECT1_PUBLIC
      langfuse_secret: os.environ/LANGFUSE_PROJECT1_SECRET
```

## 4. `general_settings`: proxy server behavior

`general_settings` is a typed block, validated against `ConfigGeneralSettings` in `litellm/proxy/_types.py`. That class is the authoritative list of every supported field; the table below groups the ones most relevant to a self-hosted deployment.

### Auth and secrets

| Key | Meaning |
|---|---|
| `master_key` | The proxy's admin key. Required to enforce auth on the proxy at all (without it, anyone who can reach the proxy can call it). Every example config in the repo sets this. |
| `key_management_system` | Points at an external key manager (Google KMS, Azure Key Vault, Hashicorp Vault, CyberArk) to decrypt/load keys from, instead of plain environment variables. |
| `use_google_kms`, `use_azure_key_vault` | Shorthand flags for the above. |
| `custom_auth` | Path to a Python module overriding `user_api_key_auth` with fully custom auth logic. |
| `trusted_proxy_ranges` | CIDR ranges of reverse proxies allowed to supply identity headers for header-based auth. |

### Database

| Key | Meaning |
|---|---|
| `database_url` | Postgres connection string. Required for virtual keys, spend tracking, and storing config in the DB. |
| `store_model_in_db` | If `True`, models and other config objects are stored in and loaded from the database (see [Section 6](#6-storing-config-in-the-database) below). |
| `database_connection_pool_limit` | Prisma client connection pool size (default 10). |
| `database_connection_timeout`, `database_connect_timeout`, `database_socket_timeout`, `database_max_idle_connection_lifetime` | Timeout tuning for the Prisma-managed Postgres connection; `database_max_idle_connection_lifetime` defaults to 60s specifically so pooled connections get recycled before common infra idle timeouts (NLB/RDS Proxy/load balancers) silently drop them. |
| `database_extra_connection_params` | Escape hatch for arbitrary extra query-string params on the Prisma DATABASE_URL (`sslmode`, `pgbouncer`, etc.). |
| `database_disable_prepared_statements` | Set for pgbouncer transaction-pooling deployments (sets Prisma's `pgbouncer=true`). |
| `database_type: dynamo_db` + `database_args` | Use DynamoDB instead of Postgres. |

### Health checks and background jobs

| Key | Meaning |
|---|---|
| `background_health_checks` | Run periodic health checks against every deployment rather than only checking on demand. |
| `health_check_interval` | Seconds between background health check cycles (default 300). |
| `health_check_concurrency` | Cap on concurrent health checks per cycle. |
| `background_health_check_model_groups` | Restrict background health checks (and health-check-based routing) to an explicit allowlist of model group names. |
| `model_list_healthy_only` | Hide models with no healthy deployments from `/models`, `/v1/models/{id}`, and `/model/info` for every caller. |
| `use_shared_health_check` | Share health-check state across pods via `coordination_redis`. |
| `coordination_redis` | A standalone Redis used purely for cross-pod coordination (rate limits, spend tracking, pod locks, shared health checks) - separate from the response-cache Redis in `litellm_settings.cache_params`. |
| `cancel_on_disconnect` | Cancel the in-flight upstream request when the client disconnects, freeing backend capacity. |
| `proxy_budget_rescheduler_min_time` / `_max_time`, `proxy_batch_write_at` | Tuning for the background jobs that reset budgets and flush spend to the DB. |
| `scheduled_job_stagger` | Spreads scheduled background jobs (spend flushes, budget resets, config reloads, exports) across a time window instead of firing them simultaneously on every replica. |

### Alerting

| Key | Meaning |
|---|---|
| `alerting` | List of alerting integrations, e.g. `alerting: ['slack', 'webhook', 'email']`. |
| `alert_types` | Which alert types to send (defaults to all). |
| `alert_to_webhook_url` | Maps an alert type to a specific webhook URL. |
| `alerting_args`, `alerting_threshold` | Tuning knobs (e.g. alert if a request hangs for 5+ minutes). |

### Admin UI and SSO

| Key | Meaning |
|---|---|
| `ui_access_mode` | `"admin_only"` or `"all"` - who can reach the Admin UI. |
| `allowed_routes` | Restrict which proxy API endpoints are reachable at all. |
| `disable_password_login_when_sso_enabled` | Once SSO is configured, disables username/password login on `/login`/`/v2/login`/`/v3/login` so SSO is the only UI login path. The master key still works for API access if this locks out the UI. |
| `disable_auto_add_proxy_admin_to_teams` | Stop auto-adding the calling proxy admin to every new team as a team admin. |
| `password_policy_min_length`, `_require_uppercase`, `_require_lowercase`, `_require_numbers`, `_require_special_characters` | Password policy for locally-managed Admin UI users. |
| `enable_public_model_hub` | Public page listing available models and their supported params. |

The Admin UI itself is covered in its own chapter; the settings above are the config.yaml knobs that shape what it can do.

### Requests, limits, and pass-through routes

| Key | Meaning |
|---|---|
| `max_parallel_requests`, `global_max_parallel_requests` | Per-key and proxy-wide concurrency caps. |
| `max_request_size_mb`, `max_response_size_mb` | Reject oversized requests/responses. |
| `max_file_size_mb`, `max_batch_file_size_mb` | Size caps for `/v1/files` uploads. |
| `blocked_file_extensions` | Extensions rejected on file uploads (case-insensitive match on filename). |
| `pass_through_endpoints` | Define custom routes on the proxy that forward to an arbitrary upstream URL with configured headers, e.g. exposing Cohere's native rerank endpoint through the proxy:

```yaml
general_settings:
  pass_through_endpoints:
    - path: "/v1/rerank"
      target: "https://api.cohere.com/v1/rerank"
      headers:
        content-type: application/json
        accept: application/json
      forward_headers: True
```

| `otel` | Turns on OpenTelemetry support (marked beta in the code). Detailed in the observability chapter. |

## 5. `router_settings` and `guardrails` (brief)

`router_settings` configures the `litellm.Router` instance the proxy uses to pick between deployments in a `model_list` pool: routing strategy, a Redis backend for shared rate-limit state across pods, pre-call health checks, and model group aliases. From `proxy_server_config.yaml`:

```yaml
router_settings:
  routing_strategy: usage-based-routing-v2
  redis_host: os.environ/REDIS_HOST
  redis_password: os.environ/REDIS_PASSWORD
  redis_port: os.environ/REDIS_PORT
  enable_pre_call_checks: true
  model_group_alias: {"my-special-fake-model-alias-name": "fake-openai-endpoint-3"}
```

The full set of routing strategies, fallback behavior, and cooldown/retry mechanics are covered in the routing chapter.

`guardrails` configures request/response scanning (PII masking, moderation, prompt-injection detection, and similar). It is its own top-level section with its own schema; see the guardrails chapter for the full reference.

## 6. Secrets and environment variables

### The `os.environ/` convention

Anywhere a string value is expected in `config.yaml` - `litellm_params.api_key`, `litellm_params.api_base`, Redis connection settings, Langfuse keys, etc. - you can write `os.environ/SOME_VAR` instead of a literal value, and LiteLLM resolves it from the process environment at load time:

```yaml
litellm_params:
  api_key: os.environ/OPENAI_API_KEY
  api_base: os.environ/RECORDER_OPENAI_BASE_URL
```

Resolution goes through `litellm.secret_managers.main.get_secret()` / `get_secret_str()`, which first checks whether a `key_management_system` (Google KMS, Azure Key Vault, Hashicorp Vault, CyberArk) is configured and falls back to `os.environ` otherwise. So the same `os.environ/NAME` syntax works whether the value actually lives in a container's environment variables or in an external secret manager - the deployment decides which, the config file doesn't need to change.

### The `environment_variables` block

`config.yaml` can also set environment variables directly, which is useful for values that aren't a LiteLLM param but are read by some downstream library (e.g. a caching backend's SDK):

```yaml
environment_variables:
  REDIS_HOST: redis-16337.c322.us-east-1-2.ec2.cloud.redislabs.com
  REDIS_PORT: "16337"
  REDIS_PASSWORD: os.environ/REDIS_PASSWORD_SECRET
```

`ProxyConfig._load_environment_variables()` in `litellm/proxy/proxy_server.py` applies these at load time: a value written as `os.environ/NAME` is itself resolved through the secret manager before being set, anything else is set as a literal string. A small blocklist (`_BLOCKED_ENV_KEYS`) prevents certain sensitive keys from being set this way.

### `.env` file support

`litellm/proxy/proxy_cli.py` calls `load_dotenv()` on startup, so a `.env` file in the working directory is loaded into the process environment automatically, before `config.yaml` is parsed. This is the usual way to keep provider API keys and other secrets out of the YAML file (and out of version control) in local/dev setups; `os.environ/NAME` references in `config.yaml` then resolve against whatever `.env` (or the container's real environment) provides.

## 7. Storing config in the database

Setting `general_settings.store_model_in_db: true` lets the proxy load models (and other config objects) from Postgres instead of, or in addition to, `config.yaml`. This is what lets an admin add, edit, or remove a model deployment from the Admin UI without editing a file and redeploying.

```yaml
general_settings:
  store_model_in_db: true
```

A few related knobs:

| Key | Meaning |
|---|---|
| `supported_db_objects` | Restricts which object types are actually loaded from the DB when `store_model_in_db` is on: `models`, `mcp`, `guardrails`, `vector_stores`, `pass_through_endpoints`, `prompts`, `model_cost_map`, `tools`, `config_overrides`. Unset means all of them load. |
| `proxy_config_reload_interval_seconds` | How often (default 30s) each worker/pod re-polls the DB for config-in-DB objects, applied at startup. Lower values converge a multi-pod deployment faster at the cost of more DB load. |

On the API side, `litellm/proxy/proxy_server.py` exposes the endpoints an admin (or the Admin UI, which calls these under the hood) uses to manage config stored this way, all tagged `config.yaml` and gated to the proxy admin role:

- `POST /config/update` - write one or more top-level config sections (`general_settings`, `environment_variables`, `router_settings`) into the DB. Only the sections present in the request are touched; anything not sent is left as-is.
- `POST /config/field/update` - update a single field inside `general_settings`, validated against `ConfigGeneralSettings` before being persisted.
- `GET /config/field/info` - read back the fields and current values available for a given settings type.
- `GET /config/list` - list the fields and current values for `general_settings` as a whole.

Model deployments themselves (add/update/delete a single `model_list` entry) go through the model-management endpoints (`/model/new`, etc.) rather than these config endpoints; those are covered in the Admin UI / model management chapter. `litellm/proxy/config_management_endpoints/` currently holds the pass-through-endpoint management route (`GET /config/pass_through_endpoints/settings`); the rest of the config-management surface lives directly in `proxy_server.py` at the routes listed above.

## 8. Starting the proxy

The proxy is a Click-based CLI, `litellm/proxy/proxy_cli.py`, invoked as `litellm` (installed console script) or directly as `python litellm/proxy/proxy_cli.py`. The flags most relevant to a real deployment:

| Flag | Env var | Meaning |
|---|---|---|
| `--config` / `-c` | - | Path to `config.yaml`. |
| `--host` | `HOST` | Interface to bind (default `0.0.0.0`). |
| `--port` | `PORT` | Port to bind (default `4000`). |
| `--num_workers` | `NUM_WORKERS` | Number of uvicorn/gunicorn/Granian worker processes (default 1). |
| `--detailed_debug` | `DETAILED_DEBUG` | Verbose debug logging. |
| `--reload` | - | Hot-reload on code or `--config` file changes (dev only; incompatible with multiple workers or gunicorn/hypercorn). |
| `--run_gunicorn` / `--run_hypercorn` / `--run_granian` | - | Run under gunicorn, hypercorn (HTTP/2), or Granian instead of plain uvicorn. |
| `--use_v2_migration_resolver` | `USE_V2_MIGRATION_RESOLVER` | Use the v2 Prisma migration resolver, which avoids a diff-and-force recovery path that can cause schema thrashing when two proxy versions briefly contend for the same DB during a rolling deploy. |
| `--ssl_keyfile_path` / `--ssl_certfile_path` | `SSL_KEYFILE_PATH` / `SSL_CERTFILE_PATH` | Serve TLS directly from the proxy process. |
| `--prometheus_metrics_port` | `PROMETHEUS_METRICS_PORT` | Serve `/metrics` from a separate process/port so scraping doesn't compete with inference workers. |

A typical local invocation for iterating on the proxy in this repo:

```bash
python litellm/proxy/proxy_cli.py --config litellm/proxy/dev_config.yaml --detailed_debug --reload --use_v2_migration_resolver
```

### How this maps to the team's AWS deployment

The `terraform/litellm/aws` module does not run the CLI's `--config` flag against a file baked into the image. Instead, the `proxy_config` Terraform variable is uploaded as an S3 object (`s3.tf`), and each ECS task's container entrypoint downloads it via boto3 to `/tmp/litellm-config.yaml` (`CONFIG_FILE_PATH`) before exec'ing the server (`ecs.tf`, `local.proxy_config_fetch_cmd` / `local.gateway_launch_cmd`). Changing the model list or proxy settings for this deployment means editing the `proxy_config` value in Terraform and re-applying, rather than editing a file on a running box; `general_settings.store_model_in_db` (Section 7) is the alternative path that avoids a redeploy entirely for model changes made through the Admin UI.
