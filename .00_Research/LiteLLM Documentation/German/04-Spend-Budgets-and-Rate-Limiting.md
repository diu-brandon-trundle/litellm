# 04 - Spend, Budgets und Rate Limiting

LiteLLM bepreist jeden Request anhand einer statischen Preistabelle, protokolliert das Ergebnis in Postgres und kann einen Request rundweg ablehnen, sobald ein konfiguriertes Limit überschritten wird. Dieses Kapitel behandelt, wie der Dollarbetrag berechnet wird, an welchen Stellen überall ein Budget oder Rate Limit angehängt werden kann, was passiert, wenn eines erreicht wird, und wie diese Daten anschließend fürs Reporting wieder auftauchen.

## Wie LiteLLM die Kosten eines Requests berechnet

Jedes Modell, dessen Preis LiteLLM kennt, ist in `model_prices_and_context_window.json` im Repo-Root hinterlegt. Jeder Eintrag ist nach Modellname indiziert und enthält Felder wie `input_cost_per_token`, `output_cost_per_token`, `litellm_provider`, `max_input_tokens` sowie modusspezifische Felder (Preise für Cache-Lese-/Schreibzugriffe, Preise für Reasoning-Token, Kosten pro Suchanfrage und so weiter). Der `sample_spec`-Eintrag am Anfang der Datei dokumentiert jedes Feld, das das Schema unterstützt; alle anderen Einträge sind reale Modellzeilen.

Die zentrale Pricing-Funktion ist `litellm.cost_calculator.cost_per_token()` (`litellm/cost_calculator.py:312`). Anhand eines Modellnamens, einer Token-Usage-Aufschlüsselung und (bei manchen Providern) Zeichenzahlen für Prompt/Completion sucht sie die Zeile des Modells in der Kostentabelle nach und liefert `(prompt_cost, completion_cost)` in USD zurück. Die Token-Zahlen selbst stammen aus dem `usage`-Objekt, das die eigene API-Response des jeweiligen Providers zurückgibt (`prompt_tokens`, `completion_tokens`, plus providerspezifische Felder wie Anthropics `cache_read_input_tokens`/`cache_creation_input_tokens` oder OpenAIs `prompt_tokens_details.cached_tokens`). `cost_per_token` normalisiert diese providerspezifischen Usage-Formen auf eine einzige interne Repräsentation, bevor das Pricing erfolgt, sodass Prompt-Caching-Rabatte unabhängig davon, welcher Provider den Request bedient hat, im Endkostenwert berücksichtigt werden. `litellm.completion_cost()` (`litellm/cost_calculator.py:1185`) kapselt das für ein vollständiges Response-Objekt und wird von den meisten Stellen im Code aufgerufen, um eine einzelne Gesamtkostenzahl zu erhalten; mehrere Provider (Bedrock, Vertex, Azure, Anthropic, xAI usw.) bringen unter `litellm/llms/<provider>/` ihre eigene `cost_calculator.py` für Pricing-Eigenheiten mit, die der generische Pfad nicht abdeckt (zeichenbasierte Abrechnung, Kosten pro Session usw.), wobei am Ende alle Preise aus derselben `model_prices_and_context_window.json`-Tabelle aufgelöst werden.

Steht ein Modell nicht in der Kostentabelle und wurde kein Custom Pricing konfiguriert, wirft die Kostenberechnung einen Fehler, statt stillschweigend null zurückzugeben, und verweist damit auf die Datei, in der Pricing für eigene oder neu erschienene Modelle ergänzt werden muss.

## Was ein Budget tragen kann

Ein "Budget" in LiteLLM besteht aus einem `max_budget` (einer Dollar-Obergrenze) plus einer `budget_duration` (einem Reset-Fenster) und optional einem `soft_budget` (einer Warnschwelle unterhalb der harten Obergrenze). Budgets können auf mehreren Ebenen angehängt werden, jede davon durch eine eigene Tabelle in `schema.prisma` abgesichert:

| Entität | Tabelle | Anmerkungen |
|---|---|---|
| Virtual Key | `LiteLLM_VerificationToken` | `max_budget`, `soft_budget`, `budget_duration`, `budget_reset_at`, `model_max_budget` (Obergrenzen pro Modell innerhalb des Keys), `budget_limits` (mehrere gleichzeitige Budgetfenster über `budget_id` -> `LiteLLM_BudgetTable`) |
| User | `LiteLLM_UserTable` | Gleiche Struktur wie bei Keys, bezogen auf `user_id` |
| Team | `LiteLLM_TeamTable` | Gleiche Struktur, plus `budget_limits` für Team-Budgets pro Modell |
| Team-Mitglied | `LiteLLM_TeamMembership` | Ein Budget pro User innerhalb eines Teams, getrennt vom Budget des Teams selbst |
| Organisation | `LiteLLM_OrganizationTable` | Verweist über `budget_id` auf eine gemeinsam genutzte `LiteLLM_BudgetTable`-Zeile |
| Projekt | `LiteLLM_ProjectTable` | Sitzt zwischen Team und Keys, mit eigener `budget_id` |
| End User (`user`-Feld im Request) | `LiteLLM_EndUserTable` | Für die Zuordnung pro Kunde/pro End User innerhalb eines Keys |
| Tag | `LiteLLM_TagTable` | Freiform-Tags, die an einen Request angehängt werden, siehe unten |
| Model Access Group | `LiteLLM_ModelAccessGroupBudgetTable` | Ein gemeinsames Budget über eine benannte Gruppe von Modellen |
| Agent | `LiteLLM_AgentsTable` | `spend`, `tpm_limit`, `rpm_limit` direkt auf der Zeile |

Die gemeinsame `LiteLLM_BudgetTable` (`schema.prisma:13`) ist der kanonische Budget-Datensatz: `max_budget`, `soft_budget`, `max_parallel_requests`, `tpm_limit`, `rpm_limit`, `model_max_budget`, `budget_duration`, `budget_reset_at`. Organisationen, Projekte, Keys, End User, Tags und Model Access Groups verweisen alle über einen `budget_id`-Fremdschlüssel auf eine Zeile in dieser Tabelle, sodass dasselbe Budget über mehrere Entitäten hinweg geteilt werden kann (z. B. mehrere Keys, die auf ein organisationsweites Budget verweisen).

Auf der Request-/Response-Seite definiert `litellm/proxy/_types.py` die Pydantic-Modelle, die von der Management-API verwendet werden. `GenerateRequestBase` (`_types.py:1134`), die gemeinsame Basis für Create-/Update-Requests von Keys und Usern, trägt `max_budget`, `budget_duration`, `budget_limits` (eine Liste von `BudgetLimitEntry`, `litellm/models/team.py:45`: jeder Eintrag besitzt eine unabhängige Kombination aus `budget_duration` + `max_budget` + `reset_at`, wodurch ein Key z. B. sowohl eine Tages- als auch eine Monatsobergrenze durchsetzen kann), `model_max_budget`, `tpm_limit` und `rpm_limit`. `GenerateKeyRequest` (`_types.py:1219`) ergänzt zusätzlich `soft_budget`. `TagNewRequest`/`TagUpdateRequest` (`litellm/types/tag_management.py`) tragen dieselben Felder `max_budget`/`soft_budget`/`tpm_limit`/`rpm_limit`/`budget_duration` für Tag-Budgets.

### Was passiert, wenn ein Budget überschritten wird

Die Durchsetzung von Budgets erfolgt während der Request-Authentifizierung in `litellm/proxy/auth/auth_checks.py`. Es gibt pro Entität eine eigene Prüffunktion: `_virtual_key_max_budget_check`, `_user_max_budget_check` (inline in `user_api_key_auth.py`), `_team_max_budget_check`, `_project_max_budget_check`, `_organization_max_budget_check`, `_tag_max_budget_check`, `_model_access_group_max_budget_check`, `_check_team_member_budget`, `_check_end_user_budget`, sowie `_virtual_key_multi_budget_check`/`_team_multi_budget_check` für den Fall mehrerer gleichzeitiger `budget_limits`-Fenster. Jede davon vergleicht den aktuellen `spend` mit `max_budget` und wirft, sobald der Spend das Limit erreicht (oder in den meisten Fällen überschreitet), `litellm.BudgetExceededError` (`litellm/exceptions.py:963`), die `current_cost`, `max_budget`, `status_code = 429` sowie die auslösende Entität/ID trägt.

`auth_exception_handler.py` wandelt diese Exception in die `ProxyException` um, die der Client tatsächlich zu sehen bekommt: HTTP 429, mit `type: "budget_exceeded"` und einer Nachricht wie `"Budget has been exceeded! Key=... Current cost: X, Max budget: Y"`. Es gibt außerdem ein globales, proxy-weites Budget (`litellm.max_budget` in `config.yaml`, durchgesetzt von `_global_proxy_budget_check`), das jeden Request blockiert, sobald der gesamte Proxy-Spend darüber liegt, sowie einen speziellen Pfad für das Ende der Kulanzfrist (`throttle_on_budget_exceeded`, `litellm/proxy/auth/budget_throttle.py`), der, wenn pro Key aktiviert und ein globaler `budget_exceeded_throttle_percentage` konfiguriert ist, einen über dem Budget liegenden Key auf eine reduzierte TPM-/RPM-Rate herabstuft, statt ihn komplett zu blockieren, was nützlich ist, wenn man ein Team lieber drosseln als komplett kappen möchte. Ohne dieses Opt-in ist eine Budgetüberschreitung ein harter Block.

### Budgetdauer und Reset

`budget_duration` akzeptiert kurze Dauer-Strings (`"30s"`, `"1h"`, `"7d"`, `"1mo"`), die von `litellm/litellm_core_utils/duration_parser.py` geparst werden, plus die Aliase `"daily"`, `"weekly"`, `"monthly"`, `"hourly"`. `duration_in_seconds()` wandelt diesen String in eine TTL um; `get_next_standardized_reset_time()` berechnet den nächsten ausgerichteten Reset-Zeitpunkt (tägliche Resets fallen auf Mitternacht in der konfigurierten Zeitzone, wöchentliche Resets fallen auf Montag, monatliche Resets fallen auf den 1. und so weiter) und wird verwendet, um `budget_reset_at` auf der Zeile zu setzen. Ein Hintergrundjob (`litellm/proxy/common_utils/reset_budget_job.py`) durchsucht regelmäßig jede Tabelle mit Budgetfeldern nach Zeilen, deren `budget_reset_at` bereits verstrichen ist, setzt deren `spend` auf null zurück und berechnet das nächste `budget_reset_at` neu. Dies läuft proxyseitig unter einem Lock (über `PodLockManager`), sodass in einem Multi-Instanz-Deployment nur ein Pod den Reset durchführt.

### Soft Budgets: Warnung, kein Block

`soft_budget` blockiert niemals einen Request. `_virtual_key_soft_budget_check` und die entsprechende Team-Prüfung vergleichen lediglich `spend >= soft_budget` und lösen, falls überschritten, einen asynchronen `budget_alerts(type="soft_budget", ...)`-Aufruf aus: eine Benachrichtigung, während der Request weiterhin bedient wird. Nur `max_budget` erzeugt einen harten 429er. Es gibt eine separate, näher an der Grenze liegende Prüfung, `_virtual_key_max_budget_alert_check`, die eine frühzeitige Warnung sendet (standardmäßig bei 80 % von `max_budget`, konfigurierbar), bevor das harte Limit tatsächlich erreicht wird, sowie eine zweite Warnung genau an der Schwelle. Diese dienen ausschließlich dem Alerting und sind vor dem Block durch das Modell-Max-Budget angesiedelt, nicht als zusätzliche Durchsetzung.

## Rate Limiting: RPM und TPM

Getrennt von den Dollar-Budgets setzt LiteLLM Obergrenzen für Requests pro Minute (RPM) und Token pro Minute (TPM) durch. Diese Felder existieren auf denselben Tabellen wie die Budgets: `tpm_limit`/`rpm_limit` auf `LiteLLM_VerificationToken`, `LiteLLM_UserTable`, `LiteLLM_TeamTable`, `LiteLLM_BudgetTable` und `LiteLLM_AgentsTable`, plus `max_parallel_requests` für Obergrenzen gleichzeitig laufender Requests. Die Granularität geht über die Felder auf oberster Ebene hinaus:

- **Key-Ebene**: `tpm_limit` / `rpm_limit` / `max_parallel_requests` auf dem Key selbst.
- **Pro Modell, pro Key**: `model_rpm_limit` / `model_tpm_limit` (Dict von Modellname -> Limit) auf einem Team, sowie `model_max_budget` für Dollar-Obergrenzen pro Modell.
- **Tag-Ebene**: `tag_rpm_limit` (Dict von Tag -> RPM-Limit) auf einem Key.
- **MCP-Ebene**: `mcp_rpm_limit` speziell für MCP-Tool-Calls.
- **User / Team / Organisation / End User / Model Access Group**: dieselbe `tpm_limit`/`rpm_limit`-Struktur wie bei Keys.

Die Durchsetzung erfolgt in `litellm/proxy/hooks/parallel_request_limiter.py` (die seit Langem bestehende Implementierung) sowie einem neueren `parallel_request_limiter_v3.py` (im eigenen Docstring ausdrücklich als "currently in development and not yet ready for production" gekennzeichnet, was man wissen sollte, bevor man sich darauf verlässt). Beide sind `CustomLogger`-Proxy-Hooks, die vor dem eigentlichen Call eine Prüfung über jede konfigurierte Dimension hinweg durchführen (Key, pro Modell pro Key, User, Team, End User) und sofort einen 429er werfen, sobald eine davon erreicht ist, wobei eine Fehlerklasse (`ProxyRateLimitError`, in `litellm/proxy/common_utils/proxy_rate_limit_error.py`) zum Einsatz kommt, die gleichzeitig ein `RateLimitError` und eine `HTTPException` ist und `retry-after` sowie `rate_limit_type` (`"requests"`, `"tokens"` oder `"max_parallel_requests"`) in der Response mitführt, sodass ein Aufrufer einen RPM-Treffer von einem TPM-Treffer von einem Concurrency-Treffer unterscheiden kann.

### In-Memory vs. Redis: warum das bei einem Multi-Instanz-AWS-Deployment wichtig ist

Die Zähler für Rate Limits liegen in einem `DualCache` (`litellm/caching/dual_cache.py`): ein In-Process-Dict, optional gestützt durch einen gemeinsam genutzten Redis-Cache. `DualCache` schreibt immer in den lokalen In-Memory-Cache und spiegelt Lese-/Schreibzugriffe nur dann nach Redis, wenn ein `redis_cache` konfiguriert wurde. Betreibt man mehr als eine Proxy-Instanz hinter einem Load Balancer (eine normale Konstellation für das AWS-Terraform-Deployment, das dieses Team betreibt) **und hat man Redis nicht konfiguriert**, führt jede Instanz ihre eigenen, unabhängigen RPM-/TPM-Zähler: Ein auf 100 RPM konfigurierter Key könnte über `N` Instanzen hinweg nahezu `100 * N` Requests pro Minute sehen, bevor der lokale Zähler einer einzelnen Instanz überhaupt anspringt. Die Konfiguration von `redis_host`/`redis_port`/`redis_password` (oder einer vollständigen `redis_url`) unter `litellm_settings` (oder `router_settings`) sorgt dafür, dass die Zähler über alle Instanzen hinweg geteilt und korrekt sind; darauf sind auch die Lua-Skripte des v3-Rate-Limiters (`BATCH_RATE_LIMITER_SCRIPT`, `CHECK_AND_INCREMENT_BY_N_SCRIPT`) ausgelegt, die Prüfung und Inkrementierung atomar in Redis durchführen, um Race Conditions zwischen gleichzeitigen Requests auf unterschiedlichen Pods zu vermeiden.

## Spend Logs

Jeder abgeschlossene (in manchen Fällen auch fehlgeschlagene) LLM-Call wird als Zeile in `LiteLLM_SpendLogs` (`schema.prisma:628`) geschrieben. Bemerkenswerte Spalten:

- `spend`: die berechneten Dollarkosten für diesen konkreten Call
- `total_tokens` / `prompt_tokens` / `completion_tokens`
- `model`, `model_id`, `model_group`, `custom_llm_provider`, `api_base`
- `api_key`: das **gehashte** Key-Token, nicht der rohe Virtual Key
- `user`, `team_id`, `organization_id`, `end_user`: die Zuordnungskette für den Call
- `request_tags`: JSON-Array der an den Request angehängten Tags
- `startTime` / `endTime` / `request_duration_ms` / `completionStartTime` (Zeit bis zum ersten Token, für Streaming)
- `cache_hit` / `cache_key`
- `metadata` (JSON, enthält `project_id`), `messages`, `response` (Rohdaten-Payloads, nützlich zum Debuggen, aber bei der Überlegung, was gespeichert bleibt, zu berücksichtigen)
- `status`, `requester_ip_address`, `session_id`, `agent_id`

Die Zeile wird von `get_logging_payload()` in `litellm/proxy/spend_tracking/spend_tracking_utils.py:334` zusammengestellt, welche die Token-Usage aus dem Response-Objekt des Providers (oder aus einem `StandardLoggingPayload`, falls dieses bereits weiter vorne in der Logging-Pipeline erstellt wurde) entnimmt, die Kosten über denselben, oben beschriebenen Cost-Calculator-Pfad auflöst und den API-Key redigiert, bevor er persistiert wird. Eine begleitende `LiteLLM_BudgetWindowSpend`-Tabelle (`schema.prisma:669`) verfolgt den laufenden Spend pro Entität und pro Budgetfenster, gegen den die Prüfungen für die mehreren gleichzeitigen `budget_limits`-Fenster sowie der Reset-Job lesen, getrennt vom vollständigen Log pro Request.

Diese Tabelle bildet die Grundlage für die Usage-Seite des Admin UI (Spend-Charts pro Key, pro Team, pro Modell sowie Top-Consumer-Ansichten), die im Admin-UI-Kapitel dieses Leitfadens behandelt wird und hier nicht wiederholt wird.

## Tag-basiertes Spend-Tracking

Ein Request kann über `metadata.tags` im Request-Body ein oder mehrere Freiform-Tags tragen; ein Key oder Team kann außerdem Standard-Tags besitzen, die automatisch hinzugefügt werden. Jedes eindeutige Tag kann optional über die Management-Endpoints `/tag/new` und `/tag/update` (`litellm/proxy/management_endpoints/tag_management_endpoints.py`) gegen ein Budget registriert werden, wodurch eine Zeile in `LiteLLM_TagTable` (`schema.prisma:606`) angelegt oder aktualisiert wird, mit eigenem `spend`, `budget_id` (die auf eine gemeinsam genutzte `LiteLLM_BudgetTable`-Zeile verweist) und sogar einer eingeschränkten Liste von `models`, die das Tag verwenden darf. Dies ist der Mechanismus, um Spend nach Projekt oder Kostenstellen-Label zuzuordnen und zu deckeln, ohne für jedes einzelne einen separaten Key oder ein separates Team anzulegen: Man versieht einen Request mit `metadata: {"tags": ["project-atlas"]}`, und `LiteLLM_SpendLogs.request_tags` sowie die eigenen Budget-/Spend-Zähler des Tags erfassen ihn. `_tag_max_budget_check` in `auth_checks.py` setzt das `max_budget` des Tags genauso durch wie bei jeder anderen Entität und wirft `BudgetExceededError` für jedes Tag im Request, dessen Budget überschritten ist.

## Budget-Alerts

Das Überschreiten eines Soft Budgets, einer Frühwarnschwelle bei einem harten Budget oder eines tatsächlichen `max_budget` löst `ProxyLogging.budget_alerts()` (`litellm/proxy/utils.py:2541`) aus, was an alle konfigurierten Alerting-Backends verteilt wird (Slack über `litellm.integrations.SlackAlerting.slack_alerting.SlackAlerting`, oder E-Mail). `litellm/integrations/SlackAlerting/budget_alert_types.py` definiert eine Alert-Typ-Klasse pro Entität (`ProxyBudgetAlert`, `SoftBudgetAlert`, `UserBudgetAlert`, `TeamBudgetAlert`, `OrganizationBudgetAlert`, `TokenBudgetAlert`, `ProjectedLimitExceededAlert`, `ProjectBudgetAlert`), von denen jede die menschenlesbare Event-Nachricht sowie den Cache-Key liefert, der zur Deduplizierung wiederholter Alerts für dieselbe Entität verwendet wird. Die Konfiguration der Webhook-URL, des Slack-Kanals und der aktiven Alert-Typen wird im Observability-/Alerting-Kapitel dieses Leitfadens behandelt; dieses Kapitel merkt nur an, dass Budgetüberschreitungen eine der Event-Quellen sind, die von der Alerting-Pipeline jenes Kapitels verarbeitet werden.
