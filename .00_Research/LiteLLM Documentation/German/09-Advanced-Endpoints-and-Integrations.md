# 09. Erweiterte Endpoints und Integrationen

Alles in diesem Kapitel läuft auf demselben Proxy-Prozess, den Sie bereits deployt haben. Nichts davon erfordert einen separaten Service: Es ist weiterer Router-Code innerhalb von `litellm/proxy`, erreichbar auf demselben Host und Port wie `/chat/completions`. Der gemeinsame Nenner ist, dass jede dieser Oberflächen existiert, weil ein einfacher Chat-Completion-Request die falsche Form für die Aufgabe ist: Manchmal benötigen Sie das native Wire-Format des Providers, manchmal benötigen Sie einen lang laufenden Job statt eines Request/Response-Calls, und manchmal muss der Proxy etwas vermitteln, das gar kein Completion ist (eine Datei, einen Container, ein Credential, einen Agenten).

Die unten referenzierten Quellverzeichnisse liegen alle unter `litellm/proxy/`, sofern nicht anders angegeben.

## Pass-Through-Endpoints

Verzeichnis: `litellm/proxy/pass_through_endpoints/` (siehe `architecture.md` darin für ein Sequenzdiagramm dessen, was bei jedem Request passiert).

Ein Pass-Through-Endpoint erlaubt es einem Client, direkt den nativen API-Dialekt eines Providers zu sprechen, während der Proxy die Verbindung weiterhin terminiert: Er tauscht Ihren LiteLLM Virtual Key gegen das echte Upstream-Credential aus, baut die korrekte Provider-URL und protokolliert und verrechnet Budget genauso, wie er es für `/chat/completions` tun würde. Request- und Response-Bodies werden nicht übersetzt: Was Sie senden, ist byte-für-byte das, was der Provider empfängt (abgesehen vom Austausch des Auth-Headers und ein paar Opt-in-Extras). Das ist relevant, wenn Sie ein Client-SDK haben (das Anthropic SDK, das Vertex AI SDK, das Cohere SDK, boto3 für Bedrock), das bereits weiß, wie native Requests gebaut werden, und Sie das nicht in LiteLLMs OpenAI-artigem Schema neu implementieren möchten, oder wenn Sie ein Provider-Feature benötigen, das LiteLLM noch nicht in sein einheitliches Format übernommen hat.

Laut `llm_passthrough_endpoints.py` gehören zu den registrierten Prefixes `/gemini/*`, `/cohere/*`, `/vllm/*`, `/mistral/*`, `/milvus/*`, `/anthropic/*`, `/bedrock/*`, `/assemblyai/*`, `/azure/*` und `/azure_ai/*`, `/vertex_ai/*` (und der Alias `/vertex-ai/*`), `/openai/*`, `/cursor/*`, `/gigachat/*` und `/watsonx/*`, plus ein eigenes Paar von Routen für AWS Comprehend Medical (`/comprehendmedical` und `/comprehendmedical/{operation}`). Jeder akzeptiert `GET/POST/PUT/DELETE/PATCH` auf einem `{endpoint:path}`-Wildcard, sodass der Proxy jeden Sub-Path weiterleitet, den die eigene API des Providers definiert.

Was der Proxy weiterhin für Sie erledigt, laut `architecture.md`:
- Baut die Provider-URL, einschließlich regionaler Endpoints (Vertex AI, Bedrock).
- Tauscht den `Authorization`-Header mit Ihrem LiteLLM Key gegen echte Provider-Credentials aus.
- Leitet jeden Header mit dem Prefix `x-pass-<provider>-*` weiter, wobei das `x-pass-`-Prefix entfernt wird (z. B. wird `x-pass-anthropic-beta` zu `anthropic-beta`).
- Liest `x-litellm-tags` und hängt es an die Request-Metadaten für Logging an.
- Sammelt Streaming-Chunks asynchronisch, damit Cost-Tracking und Logging auch bei SSE-Responses funktionieren.
- Führt optional Guardrails aus und injiziert Kosten in Streaming-Usage, beides Opt-in.

Beispiel: Aufruf der nativen Anthropic Messages API über den Proxy mit dem eigenen Base-URL-Override des Anthropic SDK:

```bash
curl http://localhost:4000/anthropic/v1/messages \
  -H "Authorization: Bearer sk-1234" \
  -H "anthropic-version: 2023-06-01" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "claude-sonnet-4-5-20250929",
    "max_tokens": 1024,
    "messages": [{"role": "user", "content": "Hello"}]
  }'
```

Providerspezifische Übersetzung des Response-Loggings für Pass-Through-Traffic liegt in `pass_through_endpoints/llm_provider_handlers/` (ein Handler pro Provider: Anthropic, Cohere, Gemini, Vertex, OpenAI, AssemblyAI, Comprehend Medical und ein Vertex AI Live Handler), sodass Spend-Tracking und Logs weiterhin funktionieren, obwohl der Response-Body selbst unangetastet bleibt.

## Batches-Endpoints (OpenAI Batch API)

Verzeichnis: `litellm/proxy/batches_endpoints/` (`endpoints.py`).

Dies stellt die OpenAI-artige Batch API bereit (`POST /v1/batches`, `GET /v1/batches/{batch_id}`, `GET /v1/batches`, `POST /v1/batches/{batch_id}/cancel`, jeweils auch erreichbar unter einem `/{provider}/v1/batches...`-Prefix und einem bloßen `/batches...`-Alias), sodass Sie eine große Menge an Requests als einen einzigen asynchronen Job einreichen können, statt pro Request einen Round-Trip zu bezahlen. Es ist das richtige Werkzeug, wenn Sie eine Bulk-Workload haben (nächtliches Scoring, Dataset-Labeling, Backfills), die eine Durchlaufzeit von Minuten bis Stunden tolerieren kann, im Austausch für die vergünstigte Batch-Preisgestaltung, die die meisten Provider anbieten.

Der Proxy legt echte Funktionalität über die rohe Batch API des Providers: Er ermittelt, welches Modell/welche Credentials verwendet werden sollen, aus einer kodierten File-ID, einem `model`-Feld, einem `x-litellm-model`-Header oder einem `custom_llm_provider`-Fallback; er kann die Batch-Erstellung über eine `model_list`-Gruppe load-balancen, wenn `litellm.enable_loadbalancing_on_batch_endpoints` gesetzt ist; und er persistiert den Batch-Status in der Datenbank des Proxys, sodass `retrieve_batch` für Batches im Terminal-Status aus der Datenbank bedienen kann, statt den Provider erneut anzusprechen.

```bash
curl http://localhost:4000/v1/batches \
  -H "Authorization: Bearer sk-1234" \
  -H "Content-Type: application/json" \
  -d '{
    "input_file_id": "file-abc123",
    "endpoint": "/v1/chat/completions",
    "completion_window": "24h"
  }'
```

## Fine-Tuning-Endpoints

Verzeichnis: `litellm/proxy/fine_tuning_endpoints/` (`endpoints.py`).

Spiegelt die OpenAI Fine-Tuning API (`POST /v1/fine_tuning/jobs`, auch unter dem bloßen `/fine_tuning/jobs`) zum Erstellen und Verwalten von Fine-Tuning-Jobs bei Providern, die dies unterstützen, sodass ein Team ein Fine-Tuning starten und nachverfolgen kann, ohne die Auth-/Budget-Grenze von LiteLLM zu verlassen. Beachten Sie, dass der Code diesen Endpoint in seiner Routen-`summary` als "(Enterprise)" markiert und der Handler eine Exception wirft, sofern nicht `premium_user is True` ist. Im OSS-Build sollten Sie also prüfen, ob Ihr Deployment dieses Flag gesetzt hat, bevor Sie sich darauf verlassen. Provider-seitige Fine-Tuning-Credentials werden über einen `finetune_settings`-artigen Block konfiguriert, der über `get_fine_tuning_provider_config` aufgelöst wird; prüfen Sie `endpoints.py` direkt für die vollständige Parameterübersicht (hier wurde nur die Job-Erstellung im Detail betrachtet).

```bash
curl http://localhost:4000/v1/fine_tuning/jobs \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer sk-1234" \
  -d '{
    "model": "gpt-3.5-turbo",
    "training_file": "file-abc123",
    "hyperparameters": {"n_epochs": 4}
  }'
```

## Native Anthropic-Endpoints

Verzeichnis: `litellm/proxy/anthropic_endpoints/` (`endpoints.py`, `skills_endpoints.py`, `claude_code_endpoints/`).

`POST /v1/messages` (plus `POST /v1/messages/count_tokens` und `POST /api/event_logging/batch`) implementiert die Form der Anthropic Messages API nativ auf dem Proxy, im Gegensatz zum Weg über den Pass-Through-Layer. Dies ist der Endpoint, den die Claude Code CLI und jeder auf einem Anthropic SDK basierende Client ansprechen sollten, wenn LiteLLMs Routing-/Fallback-Logik und einheitliches Logging auf ein unter `model_list` konfiguriertes Modell angewendet werden sollen, während der Request/Response weiterhin exakt so aussieht, als würde man mit `api.anthropic.com` sprechen. Er normalisiert außerdem die Response: Der Code entfernt explizit das OpenAI-artige Feld `usage.total_tokens`, das LiteLLM andernfalls einfügen würde, sodass die Response dem echten Anthropic-Usage-Schema entspricht.

```bash
curl http://localhost:4000/v1/messages \
  -H "Authorization: Bearer sk-1234" \
  -H "anthropic-version: 2023-06-01" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "claude-sonnet-4-5-20250929",
    "max_tokens": 1024,
    "messages": [{"role": "user", "content": "Hello"}]
  }'
```

`skills_endpoints.py` fügt eine Beta-Anthropic-Skills-API hinzu: `POST /v1/skills`, `GET /v1/skills`, `GET /v1/skills/{skill_id}` zum Registrieren und Auflisten von Claude "Skills" (gebündelte Tool-/Instruktions-Pakete) über den Proxy.

`claude_code_endpoints/claude_code_marketplace.py` ist ein separates, engeres Feature: eine Registry-/Discovery-Schicht für Claude-Code-Plugins. Plugin-Metadaten und Git-Source-Referenzen werden in der LiteLLM-Datenbank gespeichert (die eigentlichen Plugin-Dateien bleiben auf GitHub/GitLab/Bitbucket); die Routen sind `GET /claude-code/marketplace.json` (unauthentifiziert, für die eigene Discovery von Claude Code) sowie admin-gesteuertes CRUD unter `/claude-code/plugins[/{name}][/enable|/disable]`. Nützlich, wenn Ihr Team einen internen Claude-Code-Plugin-Marketplace hinter demselben Proxy betreiben möchte.

## Native Google-Endpoints

Verzeichnis: `litellm/proxy/google_endpoints/` (`endpoints.py`, `agents_endpoints.py`).

`endpoints.py` implementiert die native Gemini/Google-GenAI-Request-Form, sodass Sie die eigenen SDKs von Google auf den Proxy richten können: `POST /v1beta/models/{model}:generateContent`, `:streamGenerateContent` und `:countTokens`, jeweils auch ohne das `/v1beta`-Prefix erreichbar. Gleiche Begründung wie beim nativen Anthropic-Endpoint: Sie behalten den exakten Google-Request/Response-Vertrag bei und gewinnen gleichzeitig LiteLLMs Key-Auth, Budgetierung und Logging.

`agents_endpoints.py` ist ein eigenständiges Feature: Es proxyt die Managed Agents API von Google AI Studio (`/v1beta/agents` und verwandte Routen: Erstellen, Auflisten, Abrufen, Löschen, Versionen auflisten), sodass ein bestehender Google-Agents-Workflow den Proxy-Host mit lediglich einem Austausch von Base-URL und Auth-Header ansprechen kann. Das Docstring der Datei stellt ausdrücklich klar, dass dies nichts mit der weiter unten beschriebenen A2A-Agent-Registry zu tun hat, obwohl beide das Wort "Agent" verwenden. Ein Detail, das wissenswert ist, wenn Sie dies nutzen: Für nicht-administrative Aufrufer verweigern diese Endpoints den Fallback auf die von der Proxy-Instanz gemeinsam genutzten Umgebungs-Credentials `GOOGLE_API_KEY`/`GEMINI_API_KEY`, da es (anders als bei über `model_list` gerouteten Calls) keinen `model_list`-Eintrag gibt, der den Zugriff absichert; ein vom Aufrufer mitgegebener `api_key` ist daher erforderlich, sonst wird der Request mit 401 abgelehnt.

## Agenten und das A2A-Protokoll (Agent-to-Agent)

Verzeichnisse: `litellm/proxy/agent_endpoints/` und `litellm/proxy/a2a/`.

LiteLLM kann Upstream-Agenten registrieren (LangGraph-Deployments, andere A2A-konforme Agent-Server usw.) und sie mit eigener Auth, Spend-Tracking und Virtual-Key-Ausstellung versehen, genauso wie es das bei LLM-Modellen tut. Das ist für Teams gedacht, die Agent-Backends (nicht nur Chat-Modelle) besitzen, die sie hinter demselben Gateway und derselben Budget-/Audit-Grenze wie alles andere betreiben möchten.

Registrierungsablauf, laut `agent_endpoints/endpoints.py` und `a2a/endpoints.py`:
1. `POST /v1/a2a/discover` ruft die Well-Known Agent Card des Upstream-Agenten ab (versucht `/.well-known/agent-card.json` und ähnliche Pfade, oder eine LangGraph-Platform-spezifische Query-Parameter-Form), sodass ein Admin sehen kann, was der Agent bereitstellt, bevor er registriert wird. Nur für Proxy-Admins.
2. `POST /v1/agents` registriert den Agenten und führt die Upstream-Card in einer von LiteLLM bereitgestellten Card zusammen, die unter `/a2a/{agent_id}` ausgeliefert wird.
3. `GET /v1/agents` listet registrierte Agenten auf (mit Unterstützung für semantische Suche über `agent_search.py`, sofern ein Embedding-Modell konfiguriert ist); `GET /v1/agents/{agent_id}` ruft einen einzelnen ab; `PATCH` und `DELETE` auf demselben Pfad verwalten ihn; `POST /v1/agents/{agent_id}/make_public` (und ein Bulk-`/v1/agents/make_public`) steuern die Sichtbarkeit.
4. Sobald registriert, wird der eigentliche A2A-Protokoll-Traffic unter `GET /a2a/{agent_id}/.well-known/agent-card.json` (und dem Legacy-Namen `agent.json`) sowie `POST /a2a/{agent_id}` / `POST /a2a/{agent_id}/message/send` (auch unter `/v1/a2a/{agent_id}/message/send`) bedient, laut `agent_endpoints/a2a_endpoints.py`.

Sensible Felder (in `litellm_params` eingebettete Credentials, statische/zusätzliche Header, ausgestellte Virtual Keys) werden aus List-/Get-Responses für nicht-administrative Aufrufer entfernt; auch Admins erhalten keine rohen Credential-Werte zurück, sondern nur einen maskierten Platzhalter.

```bash
curl -X POST "http://localhost:4000/v1/a2a/discover" \
  -H "Authorization: Bearer <admin_key>" \
  -H "Content-Type: application/json" \
  -d '{"url": "https://upstream-agent.example.com"}'
```

Das Registrieren des entdeckten Agenten und der anschließende Aufruf ist ein `POST /v1/agents`-Call, gefolgt von Client-Traffic gegen `/a2a/{agent_id}/message/send`; siehe `agent_endpoints/endpoints.py` für die genaue Form des Registrierungs-Payloads, da diese hier nicht vollständig aufgeführt wurde.

## Bildgenerierungs-Endpoints

Verzeichnis: `litellm/proxy/image_endpoints/` (`endpoints.py`).

`POST /v1/images/generations` (auch `/images/generations` und ein Azure-kompatibles `/openai/deployments/{model}/images/generations`) leitet Bildgenerierungs-Calls über denselben `model_list`-/Router-Pfad wie Chat Completions, sodass Bildmodelle dieselbe Key-Auth, Budget-Durchsetzung und Logging erhalten wie alles andere. Die Datei behandelt außerdem Multipart-Bildbearbeitungs-Requests (Hochladen von Quellbildern als `UploadFile`s, die in In-Memory-Buffer konvertiert werden) für Provider, die Bildbearbeitung unterstützen, nicht nur reine Generierung.

```bash
curl http://localhost:4000/v1/images/generations \
  -H "Authorization: Bearer sk-1234" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "dall-e-3",
    "prompt": "A watercolor painting of a mountain lake",
    "n": 1,
    "size": "1024x1024"
  }'
```

## Credential-Endpoints

Verzeichnis: `litellm/proxy/credential_endpoints/` (`endpoints.py`).

Statt einen API-Key in jeden `model_list`-Eintrag einzufügen, der dasselbe Provider-Konto verwendet, können Sie das Credential einmal als benanntes Objekt registrieren und es von mehreren Modellen aus per Namen referenzieren. `POST /credentials` speichert ein Credential (Werte werden verschlüsselt, bevor sie über `encrypt_value_helper` in die Datenbank geschrieben werden, und können auch aus der Konfiguration eines bestehenden Modells abgeleitet werden, indem `model_id` statt roher Werte übergeben wird); `GET /credentials` listet sie auf. Der `CredentialAccessor` des Proxys hält ein In-Memory-Upsert der aktiven Credentials, sodass sie ohne vollständigen Neustart wirksam werden. Das Docstring des Endpoints selbst kennzeichnet ihn als Beta ("this might change unexpectedly").

```bash
curl http://localhost:4000/credentials \
  -H "Authorization: Bearer sk-1234" \
  -H "Content-Type: application/json" \
  -d '{
    "credential_name": "my-azure-creds",
    "credential_values": {"api_key": "...", "api_base": "https://my-azure.openai.azure.com"},
    "credential_info": {"custom_llm_provider": "azure"}
  }'
```

## Discovery-Endpoints

Verzeichnis: `litellm/proxy/discovery_endpoints/` (`ui_discovery_endpoints.py`, plus eine `README.md`).

Dies ist kein Modell-Discovery-Endpoint; laut dem eigenen README des Verzeichnisses existiert er, damit das Admin UI herausfinden kann, wo der Proxy selbst gemountet ist. `GET /.well-known/litellm-ui-config` (und `/litellm/.well-known/litellm-ui-config` für Deployments, die den Proxy unter einem `/litellm`-Sub-Path mounten) liefert die Base-URL des Proxys, den Server-Root-Path, die SSO-/Auto-Redirect-Konfiguration, ob das Admin UI deaktiviert ist, und (für Multi-Worker-/Control-Plane-Deployments) die Liste der registrierten Worker. Nützlich zu wissen, vor allem weil es eine ansonsten mysteriöse unauthentifizierte `.well-known`-Route in Ihren Access-Logs erklärt; es ist UI-Plumbing, kein allgemeiner Modellkatalog.

## Container-Endpoints

Verzeichnis: `litellm/proxy/container_endpoints/` (`endpoints.py`, `ownership.py`, `handler_factory.py`).

Implementiert die Oberfläche der OpenAI Containers API (`POST /v1/containers`, auch bloß `/containers`) für Provider, deren Code-Execution-/Sandbox-Tools innerhalb eines vom Provider verwalteten Containers laufen (etwa die Code-Interpreter-artigen Container von OpenAI). Der Proxy ermittelt, welcher Provider den Request bedient, über Header (`custom-llm-provider`), Query-Parameter oder Request-Body, und `ownership.py` verfolgt, welcher API Key welchen Container erstellt hat, sodass spätere Operationen auf ihre Eigentümer beschränkt werden können.

```bash
curl -X POST "http://localhost:4000/v1/containers" \
  -H "Authorization: Bearer sk-1234" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "My Container",
    "expires_after": {"anchor": "last_active_at", "minutes": 20}
  }'
```

## Analytics-Endpoints

Verzeichnis: `litellm/proxy/analytics_endpoints/` (`analytics_endpoints.py`, `cache_activity.py`).

Dieses Verzeichnis ist klein und spezifisch: Die einzige gefundene Route, `GET /global/activity/cache_hits` (`include_in_schema=False`, d. h. aus der öffentlichen OpenAPI-Doku ausgeblendet), versorgt das Cache-Dashboard des Admin UI. Sie aggregiert, pro Call-Type, Cache Hits gegenüber erfolgreichen und fehlgeschlagenen LLM-Requests über einen Zeitraum, filterbar nach Key-Alias und Modell, und benötigt eine verbundene Datenbank (ansonsten schlägt sie mit einem Fehler fehl). Betrachten Sie dies als UI-Support-Plumbing statt als allgemeine Analytics-API; umfassenderes Spend-/Usage-Reporting befindet sich in den in anderen Kapiteln behandelten Management-/Spend-Endpoints.

## MCP-Server-Unterstützung (Model Context Protocol)

Dateien: `mcp_servers.json` im Repo-Root, `litellm/proxy/mcp_registry.json`, `litellm/proxy/mcp_tools.py`, sowie der Großteil der Implementierung unter `litellm/proxy/_experimental/mcp_server/` (`server.py`, `mcp_server_manager.py`, `rest_endpoints.py`, `discoverable_endpoints.py`, `tool_registry.py`, `toolset_db.py` und weitere).

LiteLLM kann als MCP-Gateway fungieren: Es hostet einen oder mehrere MCP-Server (konfiguriert in `config.yaml` unter `mcp_servers:`, oder registriert über das Admin UI/die Datenbank) und stellt sie über den Standard-MCP-Streamable-HTTP-Transport bereit, wobei unter der Haube der `StreamableHTTPSessionManager` des offiziellen `mcp`-Python-SDK verwendet wird (siehe den Import in `_experimental/mcp_server/server.py`). Das bedeutet, dass jeder MCP-konforme Client (Claude Desktop, Claude Code, ein Agent-Framework mit MCP-Unterstützung) statt einer direkten Verbindung zu jedem einzelnen Tool-Server Ihren LiteLLM-Proxy ansprechen kann und dabei die Key-Auth, die Tool-Zugriffskontrolle pro Key und das Logging des Proxys gratis erhält.

In `proxy_server.py` registrierte Routen:
- `/mcp` (und dessen `/mcp/*`-Mount): der aggregierte Endpoint, der die Tools aller konfigurierten MCP-Server zusammen bereitstellt.
- `/{mcp_server_name}/mcp`: nur die Tools eines einzelnen benannten Servers.
- `/toolset/{toolset_name}/mcp`: eine kuratierte Teilmenge von Tools (ein "Toolset"), pro Key zugriffskontrolliert über `object_permission.mcp_toolsets`.
- OAuth-/Device-Flow- und Well-Known-Discovery-Routen (`discoverable_endpoints.py`) für MCP-Server, die einen eigenen OAuth-Handshake erfordern.
- Eine REST-Convenience-Oberfläche in `rest_endpoints.py` (`GET /tools/list`, `POST /tools/call`, plus Connection-Test-Routen) für Aufrufer, die lieber schlichte JSON-Endpoints ansprechen möchten, statt das vollständige MCP-Protokoll zu sprechen.

Beispiel-`config.yaml`-Block (aus `litellm/proxy/proxy_config.yaml`):

```yaml
mcp_servers:
  wikipedia:
    transport: "stdio"
    command: "uvx"
    args: ["mcp-server-fetch"]
    description: "Fetch web pages and Wikipedia content"
  deepwiki:
    transport: "http"
    url: "https://mcp.deepwiki.com/mcp"
```

Die beiden JSON-Dateien sind Verzeichnisse, keine Laufzeitkonfiguration: `mcp_servers.json` im Repo-Root und `litellm/proxy/mcp_registry.json` listen beide bekannte Third-Party-MCP-Server (GitHub, GitLab, Atlassian, Zapier, DeepWiki und ähnliche) mit ihrem Transport-Typ, ihrer URL und den benötigten Umgebungsvariablen auf, um eine produktinterne "MCP-Server aus einem Katalog hinzufügen"-Auswahl zu befüllen, statt etwas zu sein, das Sie zur Konfiguration Ihres eigenen Deployments bearbeiten.

```bash
curl http://localhost:4000/tools/list \
  -H "Authorization: Bearer sk-1234"
```
