# 01 - Konfigurationsreferenz

Dieses Kapitel behandelt `config.yaml`: die Datei, die dem LiteLLM-Proxy mitteilt, welche Modelle er bereitstellen kann, wie er mit seiner Datenbank und seinem Cache kommuniziert, und wie sich das zugrunde liegende `litellm`-Python-Modul verhalten soll. Es behandelt außerdem die Geschichte der Umgebungsvariablen und Secrets, wie die Konfiguration statt (oder zusätzlich zu) der YAML-Datei in der Datenbank liegen kann, und wie der Proxy-Prozess tatsächlich gestartet wird, einschließlich der Frage, wie sich das auf das ECS-Deployment dieses Teams in `terraform/litellm/aws` abbildet.

Alles Folgende basiert auf den echten Pydantic-Modellen, die `config.yaml` validieren (`litellm/proxy/_types.py`, hauptsächlich `ConfigYAML` und `ConfigGeneralSettings`), dem echten Code zum Laden der Konfiguration in `litellm/proxy/proxy_server.py` sowie den im Repository enthaltenen Beispiel-YAML-Dateien (`proxy_server_config.yaml`, `litellm/proxy/dev_config.yaml`, `litellm/proxy/example_config_yaml/`).

## 1. Top-Level-Abschnitte

Eine `config.yaml` ist ein einziges YAML-Dokument. Der Proxy liest sie einmal beim Start (und erneut bei `/config/reload` oder wenn `store_model_in_db` Updates aus der Datenbank abruft). Die Top-Level-Keys, die der Proxy versteht, sind:

| Abschnitt | Zweck |
|---|---|
| `model_list` | Die Modelle/Deployments, an die der Proxy routen kann. Das ist der Kern der Datei: jedes Deployment (Provider, Credentials, Limits pro Deployment) liegt hier. |
| `litellm_settings` | Einstellungen, die direkt auf das zugrunde liegende `litellm`-Python-Modul angewendet werden (`litellm.drop_params`, `litellm.num_retries`, Callbacks, Caching usw.). |
| `general_settings` | Einstellungen auf Proxy-Server-Ebene: Auth (`master_key`), die Datenbankverbindung, Health Checks, Alerting, Verhalten der Admin-UI, Limits für die Requestgröße, Pass-Through-Endpoints und mehr. Dokumentiert durch `ConfigGeneralSettings` in `litellm/proxy/_types.py`. |
| `router_settings` | Einstellungen, die an die `litellm.Router`-Instanz übergeben werden, die tatsächlich Load Balancing/Fallbacks zwischen Deployments durchführt (Routing-Strategie, Redis für gemeinsam genutzten Rate-Limit-State, Pre-Call-Health-Checks, Model-Group-Aliase). Wird im Kapitel zum Routing ausführlich behandelt; dieses Kapitel zeigt nur, wie der Block aussieht. |
| `guardrails` | Guardrail-Definitionen (PII-Masking, Content-Moderation, Prompt-Injection-Erkennung usw.). Wird im Kapitel zu Guardrails ausführlich behandelt. |
| `environment_variables` | Eine Möglichkeit, OS-Umgebungsvariablen direkt aus der YAML-Datei heraus zu setzen, statt (oder zusätzlich zu) der Shell-/Container-Umgebung. |

Weitere Top-Level-Keys existieren für speziellere Features, die in den Beispielkonfigurationen des Repositories auftauchen (`finetune_settings` und `files_settings` für die Endpoints `/fine_tuning` und `/files`, `sandbox_tools` für Code-Interpreter-Sandboxes), aber die sechs oben genannten sind diejenigen, mit denen man bei der alltäglichen Modell- und Proxy-Konfiguration zu tun hat.

Eine minimale Datei besteht nur aus einer Model List:

```yaml
model_list:
  - model_name: gpt-5-mini
    litellm_params:
      model: gpt-5-mini
```

(`litellm/proxy/dev_config.yaml`, die Konfiguration, die in diesem Repository für die lokale Proxy-Entwicklung verwendet wird, ist nur wenig größer als dieses Beispiel.)

## 2. `model_list`: Model-Deployments definieren

Jeder Eintrag in `model_list` wird gegen `ModelParams` validiert (`litellm/proxy/_types.py`):

```python
class ModelParams(LiteLLMPydanticObjectBase):
    model_name: str
    litellm_params: dict
    model_info: ModelInfo
```

Jeder Eintrag besteht also aus genau drei Teilen:

| Feld | Wofür es da ist |
|---|---|
| `model_name` | Der Name, den Clients aufrufen. Das ist es, was im `model`-Feld eines Chat-Completion-Requests gegen den Proxy steht. Er muss keinem echten Provider-Modellnamen entsprechen; es ist der eigene Alias des Proxys. |
| `litellm_params` | Die Parameter, die LiteLLM braucht, um den Call tatsächlich auszuführen: welchen Provider/welches Modell es anspricht, Credentials und Limits pro Deployment. Wird direkt an den zugrunde liegenden Aufruf von `litellm.completion()`/`litellm.Router` durchgereicht, sodass alles, was `litellm` als Call-Kwarg akzeptiert, hier stehen kann. |
| `model_info` | Optionale Metadaten zum Deployment: eine explizite `id`, `mode` (`chat`, `completion` oder `embedding`), Cost-Overrides (`input_cost_per_token`, `output_cost_per_token`), `max_tokens` und `base_model` (wird verwendet, um das Pricing für Modelle nachzuschlagen, deren echtes Basismodell, wie bei Azure-Deployments, nicht im Deployment-Namen steht). Falls weggelassen, generiert LiteLLM eine zufällige `id` und lässt den Rest unset. |

### Ein einzelnes Deployment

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

Gängige `litellm_params`, die in den Beispielkonfigurationen des Repositories auftauchen:

| Key | Bedeutung |
|---|---|
| `model` | Das providerqualifizierte Modell, z. B. `openai/gpt-4.1`, `anthropic/claude-sonnet-4-5`, `bedrock/converse/us.anthropic.claude-haiku-4-5-20251001-v1:0`, `azure_ai/claude-sonnet-4-5`, `vertex_ai/claude-opus-4-5@20251101`, `sagemaker/<endpoint>`. Das Präfix vor dem `/` wählt die Provider-Integration aus. |
| `api_key`, `api_base`, `api_version` | Credentials/Endpoint des Providers. Fast immer als `os.environ/SOME_VAR` geschrieben statt inline (siehe [Secrets und Umgebungsvariablen](#4-secrets-und-umgebungsvariablen) unten). |
| `aws_region_name`, `vertex_project`, `vertex_location`, `vertex_credentials` | Providerspezifische Auth-/Location-Parameter (Bedrock, Vertex AI). |
| `rpm`, `tpm` | Requests-per-Minute-/Tokens-per-Minute-Caps, die von den ratenlimit-bewussten Routing-Strategien des Routers verwendet werden. |
| `timeout`, `stream_timeout` | Request-Timeouts pro Deployment (in Sekunden), die den globalen `request_timeout` in `litellm_settings` überschreiben. |
| `num_retries` | Anzahl der Retries pro Deployment, überschreibt den globalen `num_retries`. |
| `input_cost_per_second` / `input_cost_per_token` / `output_cost_per_token` | Cost-Overrides für Provider, die außerhalb des üblichen Per-Token-Modells abrechnen (z. B. ein SageMaker-Endpoint, der pro Sekunde abgerechnet wird). |
| `extra_body` | Beliebiges zusätzliches JSON, das in den Upstream-Request-Body gemerged wird, z. B. Request-Labels für Vertex AI. |

### Load-Balanced Pools: `model_name` wiederverwenden

Mehrere `model_list`-Einträge können sich denselben `model_name` teilen. Der Router behandelt sie dann als eine logische Model Group und verteilt den Traffic gemäß `router_settings.routing_strategy` (Round Robin, Least-Busy, Usage-Based, Latency-Based usw. - siehe Kapitel zum Routing) auf die zugrunde liegenden Deployments. Das ist der Standardweg, um Traffic auf zwei API-Keys, zwei Regionen oder einen primären Provider plus einen Fallback-Provider unter einem gemeinsamen Namen zu verteilen:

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

(aus `litellm/proxy/example_config_yaml/load_balancer.yaml`). Ein Client, der `model: gpt-3.5-turbo` aufruft, wird an eines dieser drei Deployments geroutet; der Client gibt nie an, an welches.

`proxy_server_config.yaml` im Root des Repositories macht dasselbe für `gpt-5-mini-end-user-test` (ein Bedrock-artiges Deployment, ein direktes OpenAI-Deployment), um Mixed-Provider-Pooling unter einem einzigen Namen zu demonstrieren.

### Wildcard-/Pattern-Modellnamen

Ein `model_name` (und das `model` innerhalb von `litellm_params`) kann ein `*` enthalten. Der Pattern-Router des Proxys (`litellm/router.py`) gleicht diese mit dem ab, was der Client tatsächlich angefragt hat, und expandiert die Wildcard zur Laufzeit. In `proxy_server_config.yaml` tauchen zwei Varianten auf:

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

Ein bloßes `model_name: "*"` ist ein proxyweiter Catch-all: Er matcht jeden Modellnamen, den der Client sendet und der zu keinem spezifischeren Eintrag passt, und leitet ihn unverändert an den genannten Provider weiter. Eine gescopte Wildcard wie `"anthropic/*"` matcht nur Requests, deren Modellname dieses Provider-Präfix trägt, wodurch man den gesamten Katalog eines Providers unter einem API-Key freigeben kann, ohne jedes Modell einzeln aufzulisten.

## 3. `litellm_settings`: Verhalten auf Modulebene

`litellm_settings` ist eine freiformatige Map (`ConfigYAML.litellm_settings: dict`). Beim Start durchläuft `ProxyConfig.load_config()` in `litellm/proxy/proxy_server.py` diese Map Key für Key und wendet alles, was nicht speziell behandelt wird, direkt auf das `litellm`-Modul an: `setattr(litellm, key, value)`. Das bedeutet, dass jedes Attribut, das die `litellm`-Bibliothek selbst kennt, hier gesetzt werden kann; es gibt kein separates Schema, das synchron gehalten werden müsste.

Felder, die in den Beispielkonfigurationen des Repositories verwendet werden:

| Key | Bedeutung |
|---|---|
| `drop_params` | Request-Parameter, die ein Provider nicht unterstützt, stillschweigend verwerfen, statt einen Fehler zu werfen. Wird in fast jeder Beispielkonfiguration im Repository verwendet. |
| `set_verbose` | Aktiviert ausführliches LiteLLM-Logging. `proxy_server_config.yaml` lässt dies auskommentiert, mit dem Hinweis, dass es in Produktion nicht empfohlen wird. |
| `num_retries` | Standard-Retry-Anzahl für fehlgeschlagene LLM-Calls, pro Deployment überschreibbar über `litellm_params.num_retries`. |
| `request_timeout` | Standard-Request-Timeout in Sekunden, pro Deployment überschreibbar über `litellm_params.timeout`. |
| `telemetry` | LiteLLMs eigene anonyme Usage-Telemetrie; in jeder Beispielkonfiguration in diesem Repository auf `False` gesetzt. |
| `context_window_fallbacks` | Mappt einen Modellnamen auf eine Liste von Fallback-Modellnamen, die versucht werden, falls der Request an das Context-Window-Limit dieses Modells stößt, z. B. `[{"gpt-3.5-turbo": ["gpt-3.5-turbo-large"]}]`. |
| `default_team_settings` | Overrides pro `team_id` (eigene Callbacks, eigene Langfuse-Projekt-Keys usw.), die zusätzlich zu den globalen Einstellungen auf Requests angewendet werden, die unter diesem Team gemacht werden. |
| `callbacks`, `success_callback`, `failure_callback` | Registrieren Logging-/Observability-Integrationen (Prometheus, Langfuse, GCS, benutzerdefinierte Callbacks usw.). `success_callback`/`failure_callback` feuern speziell bei abgeschlossenen/fehlgeschlagenen LLM-Calls; `callbacks` ist die allgemeinere Hook-Liste. Ausführlich im Kapitel zu Observability. |
| `cache`, `cache_params` | Aktiviert und konfiguriert LiteLLMs Response-Cache (Redis, Redis Semantic, S3, In-Memory usw.). Ausführlich im Kapitel zum Caching; zu beachten ist, dass das Cache-Backend hier unabhängig von `general_settings.coordination_redis` (unten) ist, das für die Koordination von Rate-Limits/Spend über Pods hinweg gedacht ist, nicht für das Response-Caching. |

Beispiel (`proxy_server_config.yaml`):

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

## 4. `general_settings`: Verhalten des Proxy-Servers

`general_settings` ist ein typisierter Block, validiert gegen `ConfigGeneralSettings` in `litellm/proxy/_types.py`. Diese Klasse ist die maßgebliche Liste aller unterstützten Felder; die Tabelle unten gruppiert diejenigen, die für ein selbst gehostetes Deployment am relevantesten sind.

### Auth und Secrets

| Key | Bedeutung |
|---|---|
| `master_key` | Der Admin-Key des Proxys. Erforderlich, um überhaupt Auth auf dem Proxy durchzusetzen (ohne ihn kann jeder, der den Proxy erreichen kann, ihn auch aufrufen). Jede Beispielkonfiguration im Repository setzt diesen Wert. |
| `key_management_system` | Verweist auf einen externen Key Manager (Google KMS, Azure Key Vault, Hashicorp Vault, CyberArk), von dem Keys entschlüsselt/geladen werden, statt aus einfachen Umgebungsvariablen. |
| `use_google_kms`, `use_azure_key_vault` | Kurzform-Flags für das oben Genannte. |
| `custom_auth` | Pfad zu einem Python-Modul, das `user_api_key_auth` mit vollständig eigener Auth-Logik überschreibt. |
| `trusted_proxy_ranges` | CIDR-Bereiche von Reverse-Proxys, die Identity-Header für Header-basierte Auth liefern dürfen. |

### Datenbank

| Key | Bedeutung |
|---|---|
| `database_url` | Postgres-Connection-String. Erforderlich für Virtual Keys, Spend-Tracking und das Speichern von Konfiguration in der DB. |
| `store_model_in_db` | Falls `True`, werden Modelle und andere Konfigurationsobjekte in der Datenbank gespeichert und von dort geladen (siehe [Abschnitt 6](#6-konfiguration-in-der-datenbank-speichern) unten). |
| `database_connection_pool_limit` | Größe des Connection-Pools des Prisma-Clients (Standard 10). |
| `database_connection_timeout`, `database_connect_timeout`, `database_socket_timeout`, `database_max_idle_connection_lifetime` | Timeout-Tuning für die von Prisma verwaltete Postgres-Verbindung; `database_max_idle_connection_lifetime` ist standardmäßig auf 60 Sekunden gesetzt, speziell damit gepoolte Verbindungen recycelt werden, bevor übliche Infra-Idle-Timeouts (NLB/RDS Proxy/Load Balancer) sie stillschweigend fallenlassen. |
| `database_extra_connection_params` | Escape Hatch für beliebige zusätzliche Query-String-Parameter auf der Prisma-DATABASE_URL (`sslmode`, `pgbouncer` usw.). |
| `database_disable_prepared_statements` | Wird für Deployments mit pgbouncer-Transaction-Pooling gesetzt (setzt Prismas `pgbouncer=true`). |
| `database_type: dynamo_db` + `database_args` | DynamoDB statt Postgres verwenden. |

### Health Checks und Background Jobs

| Key | Bedeutung |
|---|---|
| `background_health_checks` | Führt periodische Health Checks gegen jedes Deployment durch, statt nur bei Bedarf zu prüfen. |
| `health_check_interval` | Sekunden zwischen den Background-Health-Check-Zyklen (Standard 300). |
| `health_check_concurrency` | Obergrenze für gleichzeitige Health Checks pro Zyklus. |
| `background_health_check_model_groups` | Beschränkt Background-Health-Checks (und darauf basierendes Routing) auf eine explizite Allowlist von Model-Group-Namen. |
| `model_list_healthy_only` | Blendet Modelle ohne gesunde Deployments für alle Aufrufer aus `/models`, `/v1/models/{id}` und `/model/info` aus. |
| `use_shared_health_check` | Teilt den Health-Check-State über Pods hinweg via `coordination_redis`. |
| `coordination_redis` | Ein eigenständiges Redis, das ausschließlich für die Koordination über Pods hinweg genutzt wird (Rate Limits, Spend-Tracking, Pod-Locks, gemeinsame Health Checks) - getrennt vom Response-Cache-Redis in `litellm_settings.cache_params`. |
| `cancel_on_disconnect` | Bricht den laufenden Upstream-Request ab, wenn der Client die Verbindung trennt, und gibt so Backend-Kapazität frei. |
| `proxy_budget_rescheduler_min_time` / `_max_time`, `proxy_batch_write_at` | Tuning für die Background Jobs, die Budgets zurücksetzen und Spend in die DB schreiben. |
| `scheduled_job_stagger` | Verteilt geplante Background Jobs (Spend-Flushes, Budget-Resets, Config-Reloads, Exporte) über ein Zeitfenster, statt sie auf jeder Replica gleichzeitig auszulösen. |

### Alerting

| Key | Bedeutung |
|---|---|
| `alerting` | Liste von Alerting-Integrationen, z. B. `alerting: ['slack', 'webhook', 'email']`. |
| `alert_types` | Welche Alert-Typen gesendet werden (standardmäßig alle). |
| `alert_to_webhook_url` | Mappt einen Alert-Typ auf eine bestimmte Webhook-URL. |
| `alerting_args`, `alerting_threshold` | Tuning-Parameter (z. B. Alert auslösen, wenn ein Request 5+ Minuten hängt). |

### Admin UI und SSO

| Key | Bedeutung |
|---|---|
| `ui_access_mode` | `"admin_only"` oder `"all"` - wer die Admin UI erreichen kann. |
| `allowed_routes` | Beschränkt, welche Proxy-API-Endpoints überhaupt erreichbar sind. |
| `disable_password_login_when_sso_enabled` | Sobald SSO konfiguriert ist, wird der Login per Username/Passwort auf `/login`/`/v2/login`/`/v3/login` deaktiviert, sodass SSO der einzige UI-Login-Pfad ist. Der Master Key funktioniert für den API-Zugriff weiterhin, falls dies den UI-Zugang versperrt. |
| `disable_auto_add_proxy_admin_to_teams` | Verhindert, dass der aufrufende Proxy-Admin automatisch jedem neuen Team als Team-Admin hinzugefügt wird. |
| `password_policy_min_length`, `_require_uppercase`, `_require_lowercase`, `_require_numbers`, `_require_special_characters` | Passwort-Policy für lokal verwaltete Admin-UI-Benutzer. |
| `enable_public_model_hub` | Öffentliche Seite mit einer Auflistung verfügbarer Modelle und ihrer unterstützten Parameter. |

Die Admin UI selbst wird in ihrem eigenen Kapitel behandelt; die oben genannten Einstellungen sind die config.yaml-Stellschrauben, die festlegen, was sie tun kann.

### Requests, Limits und Pass-Through-Routen

| Key | Bedeutung |
|---|---|
| `max_parallel_requests`, `global_max_parallel_requests` | Concurrency-Caps pro Key und proxyweit. |
| `max_request_size_mb`, `max_response_size_mb` | Weist überdimensionierte Requests/Responses zurück. |
| `max_file_size_mb`, `max_batch_file_size_mb` | Größenobergrenzen für `/v1/files`-Uploads. |
| `blocked_file_extensions` | Extensions, die bei Datei-Uploads abgelehnt werden (Case-insensitive-Match auf den Dateinamen). |
| `pass_through_endpoints` | Definiert benutzerdefinierte Routen auf dem Proxy, die an eine beliebige Upstream-URL mit konfigurierten Headern weiterleiten, z. B. um Coheres nativen Rerank-Endpoint über den Proxy freizugeben:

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

| `otel` | Aktiviert die Unterstützung für OpenTelemetry (im Code als Beta markiert). Ausführlich im Kapitel zu Observability. |

## 5. `router_settings` und `guardrails` (kurz)

`router_settings` konfiguriert die `litellm.Router`-Instanz, die der Proxy verwendet, um innerhalb eines `model_list`-Pools zwischen Deployments zu wählen: Routing-Strategie, ein Redis-Backend für gemeinsam genutzten Rate-Limit-State über Pods hinweg, Pre-Call-Health-Checks und Model-Group-Aliase. Aus `proxy_server_config.yaml`:

```yaml
router_settings:
  routing_strategy: usage-based-routing-v2
  redis_host: os.environ/REDIS_HOST
  redis_password: os.environ/REDIS_PASSWORD
  redis_port: os.environ/REDIS_PORT
  enable_pre_call_checks: true
  model_group_alias: {"my-special-fake-model-alias-name": "fake-openai-endpoint-3"}
```

Die vollständige Palette an Routing-Strategien, Fallback-Verhalten und Cooldown-/Retry-Mechanik wird im Kapitel zum Routing behandelt.

`guardrails` konfiguriert das Scannen von Requests/Responses (PII-Masking, Moderation, Prompt-Injection-Erkennung und Ähnliches). Es ist ein eigener Top-Level-Abschnitt mit eigenem Schema; die vollständige Referenz findet sich im Kapitel zu Guardrails.

## 6. Secrets und Umgebungsvariablen

### Die `os.environ/`-Konvention

Überall dort, wo in `config.yaml` ein String-Wert erwartet wird - `litellm_params.api_key`, `litellm_params.api_base`, Redis-Verbindungseinstellungen, Langfuse-Keys usw. -, kann man `os.environ/SOME_VAR` statt eines literalen Werts schreiben, und LiteLLM löst diesen beim Laden aus der Prozessumgebung auf:

```yaml
litellm_params:
  api_key: os.environ/OPENAI_API_KEY
  api_base: os.environ/RECORDER_OPENAI_BASE_URL
```

Die Auflösung läuft über `litellm.secret_managers.main.get_secret()` / `get_secret_str()`, die zunächst prüfen, ob ein `key_management_system` (Google KMS, Azure Key Vault, Hashicorp Vault, CyberArk) konfiguriert ist, und andernfalls auf `os.environ` zurückfallen. Dieselbe `os.environ/NAME`-Syntax funktioniert also unabhängig davon, ob der Wert tatsächlich in den Umgebungsvariablen eines Containers oder in einem externen Secret Manager liegt - das Deployment entscheidet, welches von beidem, ohne dass sich die Konfigurationsdatei ändern müsste.

### Der `environment_variables`-Block

`config.yaml` kann auch direkt Umgebungsvariablen setzen, was für Werte nützlich ist, die kein LiteLLM-Parameter sind, aber von irgendeiner nachgelagerten Bibliothek gelesen werden (z. B. dem SDK eines Caching-Backends):

```yaml
environment_variables:
  REDIS_HOST: redis-16337.c322.us-east-1-2.ec2.cloud.redislabs.com
  REDIS_PORT: "16337"
  REDIS_PASSWORD: os.environ/REDIS_PASSWORD_SECRET
```

`ProxyConfig._load_environment_variables()` in `litellm/proxy/proxy_server.py` wendet diese beim Laden an: Ein Wert, der als `os.environ/NAME` geschrieben ist, wird selbst zunächst über den Secret Manager aufgelöst, bevor er gesetzt wird; alles andere wird als literaler String gesetzt. Eine kleine Blockliste (`_BLOCKED_ENV_KEYS`) verhindert, dass bestimmte sensible Keys auf diesem Weg gesetzt werden können.

### Unterstützung von `.env`-Dateien

`litellm/proxy/proxy_cli.py` ruft beim Start `load_dotenv()` auf, sodass eine `.env`-Datei im Arbeitsverzeichnis automatisch in die Prozessumgebung geladen wird, bevor `config.yaml` geparst wird. Das ist der übliche Weg, um Provider-API-Keys und andere Secrets in lokalen/Dev-Setups aus der YAML-Datei (und aus der Versionskontrolle) herauszuhalten; `os.environ/NAME`-Referenzen in `config.yaml` werden dann gegen das aufgelöst, was die `.env`-Datei (oder die echte Umgebung des Containers) liefert.

## 7. Konfiguration in der Datenbank speichern

Wird `general_settings.store_model_in_db: true` gesetzt, kann der Proxy Modelle (und andere Konfigurationsobjekte) aus Postgres laden, statt aus `config.yaml` oder zusätzlich dazu. Das ist es, was einem Admin erlaubt, ein Modell-Deployment über die Admin UI hinzuzufügen, zu bearbeiten oder zu entfernen, ohne eine Datei zu bearbeiten und neu zu deployen.

```yaml
general_settings:
  store_model_in_db: true
```

Ein paar verwandte Stellschrauben:

| Key | Bedeutung |
|---|---|
| `supported_db_objects` | Beschränkt, welche Objekttypen tatsächlich aus der DB geladen werden, wenn `store_model_in_db` aktiv ist: `models`, `mcp`, `guardrails`, `vector_stores`, `pass_through_endpoints`, `prompts`, `model_cost_map`, `tools`, `config_overrides`. Nicht gesetzt bedeutet, dass alle geladen werden. |
| `proxy_config_reload_interval_seconds` | Wie oft (Standard 30 Sekunden) jeder Worker/Pod erneut bei der DB nach Config-in-DB-Objekten anfragt, angewendet beim Start. Niedrigere Werte lassen ein Multi-Pod-Deployment schneller konvergieren, auf Kosten von mehr DB-Last. |

Auf der API-Seite stellt `litellm/proxy/proxy_server.py` die Endpoints bereit, die ein Admin (oder die Admin UI, die diese im Hintergrund aufruft) verwendet, um auf diese Weise gespeicherte Konfiguration zu verwalten - alle mit dem Tag `config.yaml` versehen und auf die Proxy-Admin-Rolle beschränkt:

- `POST /config/update` - schreibt einen oder mehrere Top-Level-Konfigurationsabschnitte (`general_settings`, `environment_variables`, `router_settings`) in die DB. Nur die im Request enthaltenen Abschnitte werden angefasst; alles, was nicht mitgeschickt wird, bleibt unverändert.
- `POST /config/field/update` - aktualisiert ein einzelnes Feld innerhalb von `general_settings`, validiert gegen `ConfigGeneralSettings`, bevor es persistiert wird.
- `GET /config/field/info` - liest die Felder und aktuellen Werte zurück, die für einen bestimmten Settings-Typ verfügbar sind.
- `GET /config/list` - listet die Felder und aktuellen Werte für `general_settings` als Ganzes auf.

Model-Deployments selbst (ein einzelnes `model_list`-Element hinzufügen/aktualisieren/löschen) laufen über die Model-Management-Endpoints (`/model/new` usw.) statt über diese Config-Endpoints; diese werden im Kapitel zur Admin UI / zum Model Management behandelt. `litellm/proxy/config_management_endpoints/` enthält aktuell die Management-Route für Pass-Through-Endpoints (`GET /config/pass_through_endpoints/settings`); der Rest der Config-Management-Oberfläche liegt direkt in `proxy_server.py` unter den oben aufgeführten Routen.

## 8. Den Proxy starten

Der Proxy ist eine Click-basierte CLI, `litellm/proxy/proxy_cli.py`, aufgerufen als `litellm` (installiertes Console Script) oder direkt als `python litellm/proxy/proxy_cli.py`. Die für ein echtes Deployment relevantesten Flags:

| Flag | Env-Variable | Bedeutung |
|---|---|---|
| `--config` / `-c` | - | Pfad zu `config.yaml`. |
| `--host` | `HOST` | Interface, an das gebunden wird (Standard `0.0.0.0`). |
| `--port` | `PORT` | Port, an den gebunden wird (Standard `4000`). |
| `--num_workers` | `NUM_WORKERS` | Anzahl der uvicorn-/gunicorn-/Granian-Worker-Prozesse (Standard 1). |
| `--detailed_debug` | `DETAILED_DEBUG` | Ausführliches Debug-Logging. |
| `--reload` | - | Hot-Reload bei Änderungen am Code oder an der `--config`-Datei (nur für Dev; nicht kompatibel mit mehreren Workern oder gunicorn/hypercorn). |
| `--run_gunicorn` / `--run_hypercorn` / `--run_granian` | - | Läuft unter gunicorn, hypercorn (HTTP/2) oder Granian statt unter plain uvicorn. |
| `--use_v2_migration_resolver` | `USE_V2_MIGRATION_RESOLVER` | Verwendet den v2-Prisma-Migration-Resolver, der einen Diff-and-Force-Recovery-Pfad vermeidet, der zu Schema Thrashing führen kann, wenn zwei Proxy-Versionen während eines Rolling Deploys kurzzeitig um dieselbe DB konkurrieren. |
| `--ssl_keyfile_path` / `--ssl_certfile_path` | `SSL_KEYFILE_PATH` / `SSL_CERTFILE_PATH` | Serviert TLS direkt aus dem Proxy-Prozess. |
| `--prometheus_metrics_port` | `PROMETHEUS_METRICS_PORT` | Serviert `/metrics` aus einem separaten Prozess/Port, damit das Scraping nicht mit den Inference-Workern konkurriert. |

Ein typischer lokaler Aufruf, um in diesem Repository am Proxy zu iterieren:

```bash
python litellm/proxy/proxy_cli.py --config litellm/proxy/dev_config.yaml --detailed_debug --reload --use_v2_migration_resolver
```

### Wie sich das auf das AWS-Deployment des Teams abbildet

Das Terraform-Modul `terraform/litellm/aws` führt den `--config`-Flag der CLI nicht gegen eine ins Image eingebackene Datei aus. Stattdessen wird die Terraform-Variable `proxy_config` als S3-Objekt hochgeladen (`s3.tf`), und der Container-Entrypoint jedes ECS-Tasks lädt sie per boto3 nach `/tmp/litellm-config.yaml` (`CONFIG_FILE_PATH`) herunter, bevor der Server exec't wird (`ecs.tf`, `local.proxy_config_fetch_cmd` / `local.gateway_launch_cmd`). Die Model List oder Proxy-Einstellungen für dieses Deployment zu ändern bedeutet also, den Wert von `proxy_config` in Terraform zu bearbeiten und neu zu apply'en, statt eine Datei auf einer laufenden Box zu bearbeiten; `general_settings.store_model_in_db` (Abschnitt 7) ist der alternative Weg, der für über die Admin UI vorgenommene Modelländerungen ein erneutes Deployment komplett vermeidet.
