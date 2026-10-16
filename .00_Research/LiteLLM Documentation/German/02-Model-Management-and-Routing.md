# Modellverwaltung und Routing

Dieses Kapitel behandelt die `Router`-Klasse: die Komponente, die entscheidet, welches zugrunde liegende Model Deployment eine Anfrage tatsächlich bedient, wie sie die Last auf mehrere Deployments verteilt, wie sie auf Fehler reagiert und wie sie zwischen Modellen einen Failover durchführt. Alles hier basiert auf `litellm/router.py` (etwa 14.000 Zeilen) sowie den Strategie-Implementierungen unter `litellm/router_strategy/` und den unterstützenden Utilities in `litellm/router_utils/`.

Auf dem Proxy wird jede hier beschriebene Einstellung unter dem Schlüssel `router_settings` in `config.yaml` konfiguriert. Der Proxy parst diesen Block, indem er jeden Schlüssel prüft und ihn, falls er einem echten Konstruktorargument von `Router.__init__` entspricht, direkt durchreicht (`litellm/proxy/proxy_server.py`, um Zeile 5861). Unbekannte Schlüssel werden lediglich als Warnung geloggt und ignoriert, sodass ein Tippfehler in `router_settings` stillschweigend fehlschlägt, statt einen Fehler auszulösen, ein Punkt, den man im Hinterkopf behalten sollte, wenn eine Einstellung scheinbar keine Wirkung zeigt.

## Was eine Modellgruppe ist

Eine „Modellgruppe" ist schlicht jeder Eintrag in `model_list`, der denselben `model_name` teilt. Der `model_name` ist ein selbst gewählter Alias, er muss nicht mit dem tatsächlichen Provider-Modellstring übereinstimmen. Das eigentliche Ziel steht in `litellm_params.model`, in der Form Provider/Modell (z. B. `azure/my-gpt4-deployment`, `bedrock/us.anthropic.claude-sonnet-4-5-...`).

```yaml
model_list:
  - model_name: gpt-4o                # <- what clients request
    litellm_params:
      model: azure/gpt-4o-eastus      # <- what actually gets called
      api_key: os.environ/AZURE_API_KEY_EASTUS
      api_base: https://eastus-resource.openai.azure.com
  - model_name: gpt-4o
    litellm_params:
      model: azure/gpt-4o-westus
      api_key: os.environ/AZURE_API_KEY_WESTUS
      api_base: https://westus-resource.openai.azure.com
```

Beide obigen Einträge gehören zur Modellgruppe `gpt-4o`. Ein Client, der `model=gpt-4o` aufruft, wählt das Deployment nicht selbst aus, das übernimmt der Router, unter Anwendung der jeweils konfigurierten Load-Balancing-Strategie. Das ist der Mechanismus, mit dem man:

- Traffic über mehrere API-Keys oder Quota-Pools für dasselbe Modell verteilt
- Traffic über Regionen oder Cloud-Accounts hinweg für Redundanz verteilt
- Provider hinter einem logischen Namen mischt (z. B. ein OpenAI-Key und ein Azure-Deployment, die beide als „gpt-4o" fungieren)

Intern baut `Router.set_model_list` `model_name_to_deployment_indices` auf, ein `dict[str, list[int]]`, das jeden `model_name` auf die Indizes seiner Deployments in `self.model_list` abbildet, sodass jede Suche nach Gruppennamen O(1) ist statt eines vollständigen Scans (`litellm/router.py` Zeile 925).

### Aliasing von Modellgruppen

`model_group_alias` (ein Argument von `Router.__init__`, auch über `router_settings.model_group_alias` in der Konfiguration einstellbar) schreibt vor dem Routing einen Modellnamen in einen anderen um. `resolve_model_group_alias` (`litellm/router_utils/common_utils.py`) akzeptiert zwei Formen:

```yaml
router_settings:
  model_group_alias:
    gpt-4: gpt-4o                                   # plain string form
    legacy-model: {model: gpt-4o, hidden: true}     # item form
```

Eine Anfrage mit `model=gpt-4` wird transparent an die Gruppe `gpt-4o` weitergeleitet. Das Flag `hidden: true` (`RouterModelGroupAliasItem` in `litellm/types/router.py` Zeile 860) beeinflusst lediglich, ob der Alias von `Router.get_model_list` aufgelistet wird, es ändert nichts am Routing-Verhalten. Damit lässt sich ein alter Modellname für bestehenden Client-Code weiter nutzbar halten, ohne ihn als vollwertige Option zu bewerben.

## Load-Balancing-Strategien

Die Strategie wird mit `routing_strategy` festgelegt (Standard: `"simple-shuffle"`). Gültige Werte, gemäß dem `Literal` in `Router.__init__` (`litellm/router.py` Zeilen 732-740):

| `routing_strategy`-Wert | Implementierung | Wonach optimiert wird |
|---|---|---|
| `simple-shuffle` (Standard) | `litellm/router_strategy/simple_shuffle.py` | Gleichmäßige Verteilung, oder gewichtet nach einem statischen Hinweis |
| `least-busy` | `litellm/router_strategy/least_busy.py` | Wenigste aktuell laufende Requests |
| `latency-based-routing` | `litellm/router_strategy/lowest_latency.py` | Niedrigste beobachtete Antwortlatenz |
| `usage-based-routing` / `usage-based-routing-v2` | `litellm/router_strategy/lowest_tpm_rpm.py`, `lowest_tpm_rpm_v2.py` | Einhaltung der konfigurierten TPM/RPM-Limits |
| `cost-based-routing` | `litellm/router_strategy/lowest_cost.py` | Deployment mit den niedrigsten Kosten pro Token ($/Token) |

### simple-shuffle

`simple_shuffle()` (`litellm/router_strategy/simple_shuffle.py`) trifft eine rein zufällige Auswahl unter den gesunden Deployments, es sei denn, ein Deployment in der Gruppe setzt `weight`, `rpm` oder `tpm` in `litellm_params`. In diesem Fall erfolgt eine gewichtete Zufallsauswahl anhand des jeweils vorhandenen dieser drei Felder (in dieser Reihenfolge geprüft). Summieren sich die Gewichte einer Metrik für alle Kandidaten zu null, wird auf die nächste Metrik zurückgefallen, und wenn keine zutrifft, greift ein einfaches, gleichverteiltes `random.choice`. Das ist die richtige Standardeinstellung, wenn Deployments weitgehend austauschbar sind und man den Traffic einfach nur verteilen möchte, optional in einem festen Verhältnis (z. B. 80/20 zwischen einer primären und einer Backup-Region über `weight`).

### least-busy

`LeastBusyLoggingHandler` (`litellm/router_strategy/least_busy.py`) verfolgt einen In-Flight-Request-Zähler pro Deployment (`{model_group}_request_count:{deployment_id}`), der in `log_pre_api_call` erhöht und sowohl bei Erfolg als auch bei Fehler wieder verringert wird. Er wählt jeweils das Deployment mit den aktuell wenigsten laufenden Aufrufen, liest dabei aus Redis, wenn konfiguriert (über alle Proxy-Worker hinweg geteilt), und fällt bei nicht erreichbarem Redis auf den lokalen In-Memory-Zähler zurück. Diese Strategie ist gegenüber `simple-shuffle` vorzuziehen, wenn die Request-Dauern stark variieren (z. B. lange Completions gemischt mit kurzen), da eine rein zufällige Auswahl mehrere langsame Requests auf einem Deployment anhäufen kann.

### latency-based-routing

`lowest_latency.py` führt pro Deployment ein rollierendes Fenster der letzten `max_latency_list_size` (Standard: 10) Latenzmesswerte, mit einer Standard-TTL von 1 Stunde (`RoutingArgs.ttl`), und verwendet bei Streaming die Time-to-First-Token statt der Gesamtdauer. Es routet an das Deployment mit der niedrigsten durchschnittlich erfassten Latenz, mit einer konfigurierbaren Toleranz über `lowest_latency_buffer`. Das Fenster lässt sich über `routing_strategy_args` anpassen:

```yaml
router_settings:
  routing_strategy: latency-based-routing
  routing_strategy_args:
    ttl: 3600
    lowest_latency_buffer: 0.1
```

Diese Strategie eignet sich, wenn Deployments in der Praxis deutlich unterschiedliche Antwortzeiten haben (z. B. ein Deployment in derselben Region gegenüber einem regionübergreifenden), und der Router das über die Zeit selbst lernen soll, statt es manuell zu konfigurieren.

### usage-based-routing / usage-based-routing-v2

`lowest_tpm_rpm_v2.py` (die v2-Implementierung, empfohlen gegenüber dem Legacy-v1 in `lowest_tpm_rpm.py`) wählt das Deployment mit dem größten verbleibenden Token-/Request-Budget für die aktuelle Minute, pro Deployment nachverfolgt über die auf jedem `litellm_params`-Eintrag gesetzten Werte `tpm`/`rpm`. Zu dieser Strategie sollte man greifen, wenn die Deployments harte providerseitige Rate Limits haben und der Router aktiv vermeiden soll, diese zu überschreiten, statt erst nach einem 429 mit einem Cooldown zu reagieren.

### cost-based-routing

`lowest_cost.py` (`LowestCostLoggingHandler`) wählt das Deployment mit den niedrigsten Kosten pro Token, ermittelt aus LiteLLMs Model Cost Map oder aus den Overrides `input_cost_per_token`/`output_cost_per_token` je Deployment. Diese Strategie eignet sich, wenn eine Modellgruppe Deployments mit tatsächlich unterschiedlicher Preisgestaltung mischt (z. B. ein günstigeres Deployment mit reservierter Kapazität neben einem Pay-as-you-go-Deployment) und die Kosten, nicht die Latenz, den Ausschlag geben sollen.

### Tag-basiertes Routing (ein Filter, keine Strategie)

Tag-basiertes Routing ist ein Vorfilter, der angewendet wird, bevor die jeweils konfigurierte `routing_strategy` unter den verbleibenden Kandidaten auswählt, aktiviert mit `enable_tag_filtering: true`. Jedes Deployment kann in `litellm_params` `tags` (oder `tag_regex`, abgeglichen gegen Request-Header) deklarieren. Eine Anfrage, die `tags` in ihren Metadaten trägt, wird gemäß `is_valid_deployment_tag` in `litellm/router_strategy/tag_based_routing.py` nur an Deployments geroutet, deren Tags übereinstimmen: `tag_filtering_match_any=True` (Standard) verlangt eine beliebige Überschneidung zwischen den Tags von Request und Deployment; bei `False` müssen die Tags des Requests eine vollständige Teilmenge der Tags des Deployments sein. Auf der Tag-Liste eines Deployments gibt es zwei Sondermarkierungen: ein einfaches `tag` ist ein Kandidat für einen positiven Match, `!tag` schließt Deployments mit diesem Tag aus, und `&tag` verlangt es bedingungslos. Damit lässt sich zum Beispiel der Traffic eines Teams von Deployments fernhalten, die einem anderen Team vorbehalten sind, während beide weiterhin aus derselben Modellgruppe schöpfen können.

### Erweiterte / benutzerdefinierte Strategien

Das Repository bringt außerdem mehrere spezialisiertere Strategien mit, deren Existenz man kennen sollte, auch wenn sie für ein Standard-Deployment keine alltägliche Wahl sind: `lar1_routing.py` (routet anhand eines von einem vorgelagerten Agent deklarierten Confidence-Levels über `routing_strategy: lar1`), sowie Pre-Routing-Hooks in `auto_router/`, `complexity_router/`, `adaptive_router/` und `quality_router/`, die eine Modellstufe wählen, bevor die Load-Balancing-Strategie läuft. `routing_groups` (ein Argument von `Router.__init__`) erlaubt es, einer benannten Teilmenge von Modellgruppen eine andere `routing_strategy` / `routing_strategy_args` zuzuweisen, statt einer einzigen globalen Strategie für den gesamten Router (`litellm/router.py` Zeilen 743, 1068). Diese liegen außerhalb des Rahmens für ein erstes Deployment; sie werden hier erwähnt, damit man weiß, wo man nachsehen kann, falls ein zukünftiger Bedarf entsteht.

## Fallbacks

Fallbacks erlauben es, dass eine Anfrage, die gegen eine Modellgruppe fehlschlägt, transparent für den Aufrufer gegen eine andere Modellgruppe erneut versucht wird. Alle Fallback-Listen existieren auf Router-Ebene (`fallbacks`, `context_window_fallbacks`, `content_policy_fallbacks`) und können pro Request überschrieben werden. Konfiguriert in `config.yaml`:

```yaml
router_settings:
  fallbacks:
    - gpt-4o: [gpt-4o-backup, claude-sonnet-4-5]   # if gpt-4o fails, try these in order
  context_window_fallbacks:
    - gpt-4o: [gpt-4o-128k]                        # only used for ContextWindowExceededError
  default_fallbacks: [gpt-4o-backup]               # generic catch-all, applies to every model group
```

Es gibt drei unterschiedliche Arten von Fallback, jeweils aufgelöst durch `Router.async_function_with_fallbacks_common_utils` (`litellm/router.py` Zeile 7242):

- **Fallbacks auf Modellebene** (`fallbacks`): Ein gewöhnlicher, wiederholbarer Fehler (Rate Limit, Timeout, Server-Fehler) löst, nachdem das Retry-Budget der ursprünglichen Modellgruppe aufgebraucht ist, eine Suche in dieser Liste aus. `{"*": [...]}` oder das Konstruktorargument `default_fallbacks` (das zur Init-Zeit als `{"*": [...]}}` an `fallbacks` angehängt wird, `litellm/router.py` Zeile 1017-1022) fungiert als generischer Fallback, der greift, wenn kein modellspezifischer Eintrag passt.
- **Context-Window-Fallbacks** (`context_window_fallbacks`): Werden gezielt durch `litellm.ContextWindowExceededError` ausgelöst. Sind für die betroffene Modellgruppe keine konfiguriert, fällt der Router auf die generische `fallbacks`-Liste zurück, statt einfach nur einen Fehler auszulösen (`litellm/router.py` Zeilen 7372-7401).
- **Content-Policy-Fallbacks** (`content_policy_fallbacks`): Werden durch `litellm.ContentPolicyViolationError` ausgelöst, oder dadurch, dass ein Provider `finish_reason == "content_filter"` zurückgibt (`Router._should_raise_content_policy_error`), oder durch eine Anthropic-Safeguard-Ablehnung (`Router._should_raise_anthropic_refusal_error`). Gleiches Fallback-auf-generisch-Verhalten, wenn nicht konfiguriert.

Fallback-Listen akzeptieren außerdem das „nicht standardmäßige" clientseitige Format für einmalige Overrides: entweder eine einfache Liste von Modellnamen (`fallbacks=["gpt-4o-backup"]`) oder eine Liste vollständiger Request-Overrides (`fallbacks=[{"model": "gpt-4o-backup", "messages": [...]}]`), erkannt durch `_check_non_standard_fallback_format` und direkt an den Fallback-Executor weitergereicht.

Zudem existiert ein **ordnungsbasierter Fallback**-Mechanismus: Setzen Deployments in einer Gruppe ein `order`-Feld (geprüft wird zuerst `litellm_params.order`, dann `model_info.order`, siehe `_get_deployment_order` in `litellm/utils.py` Zeile 4896) und gibt es in der Gruppe mehr als einen unterschiedlichen `order`-Wert, versucht ein Fehlschlag zunächst die nächsthöhere Order-Stufe innerhalb derselben Gruppe, bevor er auf die externe `fallbacks`-Liste zurückfällt (`litellm/router.py` Zeilen 7283-7336). So drückt man innerhalb einer einzigen Modellgruppe aus: „Bevorzuge diese Deployments, nutze die anderen nur als letzten Ausweg", im Unterschied zu gruppenübergreifenden Fallbacks.

`max_fallbacks` (Standard: `litellm.ROUTER_MAX_FALLBACKS`, das die Umgebungsvariable `ROUTER_MAX_FALLBACKS` liest und standardmäßig 5 beträgt) begrenzt, wie viele Fallback-Hops eine einzelne Anfrage durchlaufen kann, und verhindert so, dass sich eine fehlerhafte Fallback-Kette endlos im Kreis dreht. `disable_fallbacks=True` auf einer Anfrage überspringt die gesamte Fallback-Logik und löst einfach die ursprüngliche Exception aus.

### Wie Retries und Fallbacks zusammenspielen

Die Reihenfolge der Verschachtelung ist entscheidend: `Router.async_function_with_fallbacks` ruft `Router.async_function_with_retries` auf, was die eigentlichen Retries gegen dieselbe Modellgruppe durchführt. Erst wenn alle Retries innerhalb dieser Modellgruppe aufgebraucht sind, geht die Kontrolle zurück an den Fallback-Handler, der dann die nächste Modellgruppe versucht (`litellm/router.py` Zeilen 7539-7561). Anders gesagt: **Retries finden zunächst innerhalb einer Modellgruppe statt (bei jedem Versuch werden andere gesunde Deployments dieser Gruppe probiert), Fallbacks finden gruppenübergreifend erst statt, nachdem die Retries aufgebraucht sind.**

## Retries und Timeouts

`num_retries` (Standard: `litellm.num_retries`, sofern gesetzt, sonst `openai.DEFAULT_MAX_RETRIES`) ist die Anzahl der Retry-Versuche innerhalb der ursprünglichen Modellgruppe, bevor auf einen Fallback zurückgegriffen wird. Es lässt sich pro Request überschreiben (`num_retries=...` in den Kwargs des Completion-Aufrufs) oder pro Exception-Typ über `retry_policy`:

```yaml
router_settings:
  num_retries: 2
  retry_policy:
    BadRequestErrorRetries: 0
    AuthenticationErrorRetries: 0
    TimeoutErrorRetries: 3
    RateLimitErrorRetries: 3
    ContentPolicyViolationErrorRetries: 0
    InternalServerErrorRetries: 2
    DefaultRetries: 2
  model_group_retry_policy:
    gpt-4o:
      TimeoutErrorRetries: 5
```

`RetryPolicy` (`litellm/types/router.py` Zeile 95) ist ein einfaches Pydantic-Modell mit einem optionalen Int-Feld pro Exception-Typ. `model_group_retry_policy` erlaubt es einer bestimmten Modellgruppe, die router-weite Policy zu überschreiben. Eine Retry-Policy hat Vorrang vor der Standardprüfung, ob ein Fehlertyp überhaupt wiederholt werden sollte (`Router.should_retry_this_error`); ein explizit gesetztes `...Retries: 0` ist also der Weg, den Router davon abzuhalten, z. B. Authentifizierungsfehler zu wiederholen, die bei einem erneuten Versuch ohnehin nie erfolgreich wären.

`timeout` und `stream_timeout` sind die Timeouts auf Request-Ebene, gesetzt am Router (über `default_litellm_params` auf jedes Deployment angewendet) oder pro Deployment in `litellm_params.timeout` / `litellm_params.stream_timeout` überschrieben. `retry_after` (Standard: 0) ist eine Mindestanzahl an Sekunden, die vor dem ersten Retry gewartet wird, unabhängig von einem etwaigen vom Provider gelieferten `Retry-After`-Header.

## Cooldowns

Ein Cooldown entfernt ein bestimmtes Deployment (nicht die gesamte Modellgruppe) vorübergehend aus der Routing-Betrachtung. Die Logik dafür befindet sich in `litellm/router_utils/cooldown_handlers.py`.

### Was einen Cooldown auslöst

`_is_cooldown_required` (cooldown_handlers.py Zeile 206) filtert zunächst nach HTTP-Status: 4xx-Fehler außer `401`, `404`, `408` und `429` gelten *nicht* als Grund für einen Cooldown (ein generischer Bad Request liegt in der Regel am Aufrufer, nicht am Deployment); alles andere (429, 401, 404, 408 sowie jeder 5xx-/Netzwerkfehler) hingegen schon. `APIConnectionError` wird über einen String-Abgleich der Exception-Message explizit von der Cooldown-Betrachtung ausgeschlossen.

Bei einem für einen Cooldown grundsätzlich infrage kommenden Fehler entscheidet `_should_cooldown_deployment` (Zeile 318) Deployment für Deployment:

- Hat das Deployment (über `model_info.allowed_fails` / `model_info.allowed_fails_policy`) oder der Router (`allowed_fails`, `allowed_fails_policy`) eine explizite Allowed-Fails-Einstellung, wird das Deployment in einen Cooldown versetzt, sobald sein Fehlerzähler im gemeinsamen Cache diese erlaubte Anzahl überschreitet (v1-/Legacy-Logik).
- Andernfalls (der Standardfall, wenn nirgends `allowed_fails` konfiguriert ist) verwendet der Router eine rollierende Fehlerrate pro Minute:
  - Ein einzelner `429` löst sofort einen Cooldown aus, außer es handelt sich um das einzige Deployment der Modellgruppe (siehe unten).
  - Sind **alle** Requests in dieser Minute fehlgeschlagen und gab es mindestens `SINGLE_DEPLOYMENT_TRAFFIC_FAILURE_THRESHOLD` (Standard: 1000, Umgebungsvariable `SINGLE_DEPLOYMENT_TRAFFIC_FAILURE_THRESHOLD`) Requests, erfolgt ein Cooldown.
  - Überschreitet die Fehlerrate `DEFAULT_FAILURE_THRESHOLD_PERCENT` (Standard: 0.5, Umgebungsvariable `DEFAULT_FAILURE_THRESHOLD_PERCENT`) bei mindestens `DEFAULT_FAILURE_THRESHOLD_MINIMUM_REQUESTS` (Standard: 5, Umgebungsvariable `DEFAULT_FAILURE_THRESHOLD_MINIMUM_REQUESTS`) Requests in dieser Minute, erfolgt ein Cooldown.
  - Andernfalls, wenn `litellm._should_retry()` besagt, dass dieser Statuscode niemals wiederholt werden sollte, erfolgt ein Cooldown.

Deployments, die das **einzige** Deployment ihrer Modellgruppe sind, werden bei den prozentbasierten Triggern und beim Einzel-429-Trigger bewusst ausgenommen (`is_single_deployment_model_group` in cooldown_handlers.py), da ein Cooldown des einzigen Deployments schlicht dazu führen würde, dass jeder Request ohne jeden Vorteil komplett fehlschlägt. Wildcard-/Provider-Catch-all-Deployments (siehe unten) sind aus demselben Grund ausgenommen, da sie in `provider_default_deployment_ids` erfasst werden und `_should_run_cooldown_logic` jedes Deployment in dieser Menge überspringt.

### Wie lange ein Cooldown dauert

Priorität für die Cooldown-Dauer, gemäß `Router.deployment_callback_on_failure` (`litellm/router.py` Zeilen 8237-8258):

1. `model_info.cooldown_time` oder `litellm_params.cooldown_time` am jeweiligen Deployment, falls gesetzt (erlaubt es einem einzelnen instabilen Deployment, einen längeren oder kürzeren Cooldown als der Rest der Gruppe zu haben).
2. Ein aus den Response-Headern des Providers geparster `Retry-After`-Wert, sofern der Provider einen gesendet hat.
3. Der `cooldown_time`-Wert des Routers (Standard: `DEFAULT_COOLDOWN_TIME_SECONDS`, 5 Sekunden, Umgebungsvariable `DEFAULT_COOLDOWN_TIME_SECONDS`).

Mit `disable_cooldowns: true` in `router_settings` lässt sich dieser gesamte Mechanismus abschalten (jedes Deployment gilt dann stets als gesund, Fehler werden weiterhin normal per Retry/Fallback behandelt, nur die vorübergehende Entfernung aus der Rotation entfällt). Der Cooldown-Zustand liegt im `DualCache` des Routers (bei entsprechender Konfiguration Redis-gestützt), sodass Cooldowns fleet-weit über alle Proxy-Worker-Prozesse hinweg gelten, nicht nur für den Worker, der den Fehler beobachtet hat.

## Wildcard-/Pattern-Modelle

Ein `model_name`, der ein `*` enthält, wird als Provider-Wildcard behandelt statt als wörtlicher Modellgruppenname. Sieht `Router.set_model_list` ein `*` in `deployment.model_name`, registriert es das Deployment als Regex-Pattern in `self.pattern_router` (`litellm/router.py` Zeile 9505, `PatternMatchRouter` in `litellm/router_utils/pattern_match_deployments.py`) statt als gewöhnlichen Modellgruppeneintrag:

```yaml
model_list:
  - model_name: "openai/*"
    litellm_params:
      model: "openai/*"
      api_key: os.environ/OPENAI_API_KEY
  - model_name: "anthropic/*"
    litellm_params:
      model: "anthropic/*"
      api_key: os.environ/ANTHROPIC_API_KEY
```

Damit lässt sich jede `openai/<beliebiges-modell>`-Anfrage mit einem einzigen API-Key durchreichen, ohne jedes OpenAI-Modell einzeln aufzulisten. `PatternMatchRouter._pattern_to_regex` wandelt `openai/*` in einen Match nach dem Muster `openai/(.*)$` um, und Patterns werden nach Spezifität abgeglichen (längere, komplexere Patterns zuerst geprüft), sodass ein spezifischer Override wie `openai/gpt-4o-mini` neben einem Catch-all `openai/*` bestehen und für dieses eine Modell gewinnen kann. So registrierte Deployments werden außerdem zu `provider_default_deployment_ids` hinzugefügt, was sie (wie oben erwähnt) von der üblichen prozentbasierten Cooldown-Logik ausnimmt, da ein Wildcard-Deployment praktisch eine unbegrenzte Menge an Modellen abdeckt statt eines einzelnen bestimmten.

## Health Checks

Health Checks für Deployments sind von Cooldowns zu unterscheiden: Cooldowns sind reaktiv (ausgelöst durch tatsächliche Request-Fehlschläge), Health Checks sind eine proaktive Prüfung. Die Kernlogik ist `perform_health_check` in `litellm/proxy/health_check.py` (Zeile 806), die an jedes Deployment eine minimale echte Anfrage sendet (eine Chat Completion bei Chat-artigen Modi, sonst einen zum jeweiligen Modus passenden Aufruf, ermittelt über `model_info.mode` oder die Model Cost Map) und die Deployments in gesund/ungesund einteilt.

Relevante Proxy-Endpoints, in `litellm/proxy/health_endpoints/_health_endpoints.py`:

| Endpoint | Zweck |
|---|---|
| `GET /health` | Führt sofort einen Health Check durch (optional beschränkt auf ein bestimmtes `model` oder `model_id`) und gibt gesunde/ungesunde Deployments zurück |
| `GET /health/history` | Vergangene Health-Check-Ergebnisse |
| `GET /health/latest` | Zuletzt erfasstes Ergebnis pro Deployment, ohne einen neuen Check auszulösen |
| `GET /health/shared-status` | Cluster-weiter Health-Status, geteilt über alle Proxy-Instanzen |

Am `Router` selbst sorgt `enable_health_check_routing=True` zusätzlich dafür, dass der Router Deployments, die der Hintergrund-Health-Check als ungesund markiert hat, von der Routing-Betrachtung ausschließt (`DeploymentHealthCache`, gestützt auf denselben `DualCache`), zusätzlich zum reaktiven Cooldown-Mechanismus. `background_health_check_model_groups` beschränkt die periodische Hintergrundprüfung auf bestimmte Modellgruppen statt auf die gesamte `model_list`, und `health_check_staleness_threshold` (Standard: `DEFAULT_HEALTH_CHECK_INTERVAL * 2`, also 10 Minuten beim Standardintervall von 5 Minuten) steuert, wie alt ein zwischengespeichertes Health-Ergebnis sein darf, bevor es nicht mehr vertrauenswürdig ist. Mit `general_settings.health_check_interval` (nicht `router_settings`, der Proxy weist diesen Schlüssel dort explizit zurück, `litellm/proxy/proxy_server.py` Zeile 5877-5880) steuert man, wie oft die Hintergrundprüfung läuft.

## Alles zusammen: ein realistisches Beispiel

```yaml
model_list:
  - model_name: gpt-4o
    litellm_params:
      model: azure/gpt-4o-eastus
      api_key: os.environ/AZURE_API_KEY_EASTUS
      api_base: https://eastus-resource.openai.azure.com
      api_version: "2024-08-01-preview"
      tpm: 200000
      rpm: 1000
  - model_name: gpt-4o
    litellm_params:
      model: azure/gpt-4o-westus
      api_key: os.environ/AZURE_API_KEY_WESTUS
      api_base: https://westus-resource.openai.azure.com
      api_version: "2024-08-01-preview"
      tpm: 200000
      rpm: 1000
  - model_name: gpt-4o
    litellm_params:
      model: openai/gpt-4o
      api_key: os.environ/OPENAI_API_KEY
      order: 2                          # last resort: only used if both Azure deployments fail
  - model_name: gpt-4o-mini
    litellm_params:
      model: azure/gpt-4o-mini-eastus
      api_key: os.environ/AZURE_API_KEY_EASTUS
      api_base: https://eastus-resource.openai.azure.com

router_settings:
  routing_strategy: usage-based-routing-v2   # spread load by remaining TPM/RPM budget
  num_retries: 2                             # retry within the gpt-4o group up to twice before falling back
  cooldown_time: 30                          # unhealthy deployment sits out for 30s (default is 5s)
  allowed_fails: 3                           # cool a deployment down after 3 fails (v1 fixed-count logic)
  fallbacks:
    - gpt-4o: [gpt-4o-mini]                  # if the whole gpt-4o group is exhausted, degrade to gpt-4o-mini
  context_window_fallbacks:
    - gpt-4o: [gpt-4o-mini]                  # a too-long prompt for gpt-4o also degrades to gpt-4o-mini
```

Zeile für Zeile: Die ersten beiden Einträge bringen zwei Azure-Deployments desselben Modells in unterschiedlichen Regionen in eine gemeinsame Gruppe `gpt-4o`, wobei jedes sein eigenes `tpm`/`rpm` deklariert, damit `usage-based-routing-v2` anhand des verbleibenden Budgets zwischen ihnen ausbalancieren kann. Der dritte Eintrag fügt derselben Gruppe ein einfaches OpenAI-Deployment mit `order: 2` hinzu, sodass es erst versucht wird, nachdem beide Azure-Deployments (implizit `order: 0`, wenn nicht gesetzt) fehlgeschlagen sind, ein gruppeninterner Fallback letzter Instanz statt eines vollwertigen Ziels für das Load Balancing. `gpt-4o-mini` ist eine zweite, unabhängige Modellgruppe mit einem einzigen Deployment. `num_retries: 2` bedeutet, dass ein fehlgeschlagener Aufruf zweimal gegen andere gesunde Deployments innerhalb der Gruppe `gpt-4o` wiederholt wird (und, gemäß den `order`-Feldern, dabei das OpenAI-Deployment zutage tritt, sobald die Azure-Deployments im Cooldown sind), bevor der Router die Gruppe insgesamt aufgibt und `fallbacks` konsultiert, was auf `gpt-4o-mini` umleitet. `context_window_fallbacks` deckt den Fall ab, dass ein Prompt für `gpt-4o` zu lang ist, und schickt ihn direkt an `gpt-4o-mini`, unabhängig vom generischen `fallbacks`-Eintrag (auch wenn beide hier zufällig auf dasselbe Ziel zeigen). `cooldown_time: 30` und `allowed_fails: 3` bedeuten zusammen: Sobald ein Deployment in diesem Router dreimal fehlgeschlagen ist, wird es für 30 Sekunden aus der Rotation genommen, bevor es erneut versucht wird.
