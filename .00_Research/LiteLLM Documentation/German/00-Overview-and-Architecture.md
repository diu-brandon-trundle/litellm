# Kapitel 00: Überblick und Architektur

Dieses Kapitel ist der Orientierungspunkt für den Rest des Guides. Es erklärt, was LiteLLM eigentlich ist, die zwei Arten, wie euer Team es nutzen kann, wie die einzelnen Teile zusammenspielen, was in der Datenbank liegt, wie ein Request end-to-end durch das System läuft, und grob, wie sich unser eigenes AWS-Deployment auf diese Architektur abbildet. Spätere Kapitel gehen tief auf Konfiguration, Routing, Auth, Budgets, Guardrails, Observability, Caching, die Admin UI und fortgeschrittene Endpoints ein; dieses Kapitel liefert nur die Landkarte.

Jeder Dateipfad unten ist ein echter Pfad in diesem Repository (`C:\dev\litellm`), sodass ihr jede dieser Dateien öffnen und weiterlesen könnt.

---

## 1. Was LiteLLM ist

LiteLLM ist ein Open-Source-**AI Gateway**, das euch eine einzige OpenAI-kompatible Schnittstelle für den Aufruf von mehr als 100 LLM-Providern gibt (OpenAI, Anthropic, Azure, AWS Bedrock, Google Vertex/Gemini, Cohere und viele mehr). Das Projekt beschreibt sich selbst in `README.md` so:

> Open Source AI Gateway for 100+ LLMs. Self-hosted. Enterprise-ready. Call any LLM in OpenAI format.

Konkret liefert LiteLLM zwei Dinge aus, die sich denselben zugrunde liegenden Code teilen:

1. **Ein Python SDK** (`litellm/` als importierbares Package), das die Request/Response-Form jedes Providers in das OpenAI-`chat.completions`-Format übersetzt (sowie einige weitere OpenAI-förmige Formate: Embeddings, Images, Responses usw.). Ihr ruft `litellm.completion(model="claude-...", messages=[...])` genauso auf, wie ihr `litellm.completion(model="gpt-4o", messages=[...])` aufrufen würdet, und LiteLLM übernimmt darunter die providerspezifische Übersetzung.
2. **Einen eigenständigen Proxy Server** (`litellm/proxy/proxy_server.py`), eine FastAPI-Anwendung, die das SDK um alles erweitert, was ein gemeinsam genutztes Multi-Team-Deployment braucht: Authentifizierung, virtuelle API-Keys, Budgets, Rate Limits, Routing/Fallbacks, Logging, Guardrails und eine Admin UI. Genau das haben wir auf AWS deployed.

Die `ARCHITECTURE.md` im Root-Verzeichnis bringt die Beziehung zwischen beiden sehr klar auf den Punkt:

```
OpenAI SDK (client)    ──▶  LiteLLM AI Gateway (proxy/)  ──▶  LiteLLM SDK (litellm/)  ──▶  LLM API
Anthropic SDK (client) ──▶  LiteLLM AI Gateway (proxy/)  ──▶  LiteLLM SDK (litellm/)  ──▶  LLM API
Any HTTP client        ──▶  LiteLLM AI Gateway (proxy/)  ──▶  LiteLLM SDK (litellm/)  ──▶  LLM API
```

Das Gateway (der Proxy) ruft immer wieder in das SDK zurück, um tatsächlich mit einem Provider zu sprechen. Das SDK braucht den Proxy nie. Diese unidirektionale Abhängigkeit ist der wichtigste Punkt, den man sich merken sollte: Der Proxy ist eine Obermenge der Fähigkeiten des SDK, gebaut dafür, als gemeinsam genutzter Service statt als In-Process-Library zu laufen.

---

## 2. Die zwei Arten, LiteLLM zu nutzen

### 2.1 Python SDK

Installiert `litellm` als Library und ruft es direkt in eurem eigenen Python-Prozess auf:

```python
import litellm

response = litellm.completion(
    model="anthropic/claude-sonnet-4-5",
    messages=[{"role": "user", "content": "hello"}],
)
```

Dies wird definiert durch `litellm.completion()` in `litellm/main.py:4963` (und sein asynchrones Gegenstück `litellm.acompletion()` in `litellm/main.py:390`). Es gibt keinen Server, keine Datenbank, keinen Auth-Layer: Eure Anwendung importiert die Library, und jeder Aufruf passiert in-process. Kostenberechnung, Retries und Provider-Format-Übersetzung passieren trotzdem alle, aber es gibt nichts zu deployen und nichts zu administrieren.

**Wann ihr zum SDK greifen solltet:** eine einzelne Anwendung oder ein Skript, das Multi-Provider-LLM-Aufrufe braucht und Zugriff, Budgets oder Keys nicht teamübergreifend teilen muss. Denkt an: einen Python-Backend-Service, einen Batch-Job, ein Notebook oder ein CLI-Tool, das bereits seine eigene Auth hat und kein zentralisiertes Spend-Tracking über mehrere Consumer hinweg braucht.

### 2.2 Proxy Server (AI Gateway)

Betreibt LiteLLM als eigenständigen HTTP-Service, den viele Clients (interne Anwendungen, andere Teams, CI-Jobs, andere Engineers, die mit `curl` oder dem OpenAI SDK mit einer anderen `base_url` darauf zugreifen) alle über eine Stelle aufrufen können. Genau das stellt unser Terraform-Deployment auf AWS auf.

Ihr startet ihn mit der `litellm`-CLI (installiert durch das `litellm[proxy]`-Package) oder indem ihr `litellm/proxy/proxy_cli.py` direkt ausführt:

```bash
litellm --config /path/to/config.yaml --port 4000

# equivalent, running the script directly:
python litellm/proxy/proxy_cli.py --config litellm/proxy/dev_config.yaml --detailed_debug --reload
```

`proxy_cli.py` ist eine Click-basierte CLI (siehe die `@click.option`-Decorators ab etwa `litellm/proxy/proxy_cli.py:660`), die Flags wie `--host`, `--port`, `--num_workers`, `--config`, `--detailed_debug`, `--run_gunicorn` / `--run_hypercorn`, `--health` und `--version` bereitstellt. Sie lädt eure YAML-Config und übergibt dann an die FastAPI-App, die in `litellm/proxy/proxy_server.py` definiert ist.

**Wann ihr zum Proxy greifen solltet:** immer dann, wenn mehr als ein Caller (mehrere Engineers, mehrere Services, mehrere Teams) LLM-Zugriff braucht und ihr eine zentrale Stelle für die Ausgabe von API-Keys, die Durchsetzung von Budgets/Rate Limits, die Auswahl zwischen Providern oder Model-Deployments und zentrales Spend-Logging wollt. Das ist unser Deployment-Modell, und der Rest dieser Dokumentation setzt den Proxy voraus.

### 2.3 Gegenüberstellung

| | Python SDK | Proxy Server |
|---|---|---|
| Deployment | Keins: es ist ein Library-Import | Ein eigenständiger FastAPI-Service, den ihr betreibt/deployt (genau das stellt unser Terraform auf) |
| Entry Point | `litellm.completion()` / `litellm.acompletion()` (`litellm/main.py`) | `litellm/proxy/proxy_server.py`, gestartet über `litellm --config ...` oder `proxy_cli.py` |
| Auth | Nichts eingebaut, eure Anwendung übernimmt ihre eigene | Virtuelle API-Keys, JWT/OIDC, RBAC (`litellm/proxy/auth/`) |
| Multi-Tenant-Budgets/-Limits | Nein | Ja: Keys, Teams, Users, Orgs und Tags sind alle budgetierbar (§4.2) |
| Routing über Deployments hinweg | Möglich über die direkt verwendete `Router`-Klasse | Eingebaut, über denselben `Router` (`litellm/router.py`), konfiguriert über `model_list` |
| Zentrales Spend-Logging | Nein | Ja, über `SpendLogs` und die täglichen Rollup-Tabellen (§4.2) |
| Admin UI | N/A | Ja (`ui/litellm-dashboard`) |
| Typischer Caller | Euer eigener Prozess, in-language | Jeder HTTP-Client, überall, via `Authorization: Bearer sk-...` |

---

## 3. Zentrale Architekturkomponenten

### 3.1 Der Proxy Server (FastAPI-App)

`litellm/proxy/proxy_server.py` ist eine große FastAPI-Anwendung (die Datei hat rund 18.700 Zeilen), die `app = FastAPI(...)` instanziiert (`litellm/proxy/proxy_server.py:1461`) und Hunderte Routes registriert: die OpenAI-kompatiblen LLM-Endpoints (`/v1/chat/completions`, `/v1/embeddings`, `/v1/responses` usw.), Management-Endpoints (Keys, Teams, Users, Budgets anlegen/bearbeiten/löschen) und die eigenen unterstützenden Endpoints der Admin UI. Zum Beispiel ist `async def chat_completion(...)` in `litellm/proxy/proxy_server.py:10648` der Handler hinter `/v1/chat/completions` und `/chat/completions`.

Zwei Globals auf Modulebene sind wichtig, um die Datei zu verstehen: `premium_user: bool = _license_check.is_premium()` (`litellm/proxy/proxy_server.py:814`) legt fest, ob Enterprise-only-Codepfade freigeschaltet sind (siehe §3.5), und `llm_router` hält die einzige `Router`-Instanz (§3.2), die sich der gesamte Prozess teilt, um zu entscheiden, welches Deployment einen gegebenen Request beantwortet.

Zwei weitere Packages, die man kennen sollte:

- `litellm/proxy/auth/`: API-Key-Validierung, JWT/OIDC-Auth, RBAC-Checks (eigenes Kapitel).
- `litellm/proxy/litellm_pre_call_utils.py`: normalisiert und reichert den eingehenden Request an, bevor er den Router erreicht. Es zieht identifizierende Metadaten (User-/Team-/Org-IDs) aus dem authentifizierten Key, merged Team-Level- und Key-Level-Settings und löst spezielle Header auf (Session-IDs, Credential-Header, Cache-Control-Header) und gibt ein `LitellmDataForBackendLLMCall`-förmiges Payload zurück. Dies ist die "Pre-Call"-Stage, auf die in §5 verwiesen wird.

### 3.2 Der Router (`litellm/router.py`)

`litellm/router.py` (rund 14.200 Zeilen) definiert die `Router`-Klasse (`litellm/router.py:675`), die das Load-Balancing- und Fallback-Gehirn des Proxys ist. Ihr konfiguriert ihn mit einer `model_list`: einem oder mehreren logischen Modellnamen, jeder gemappt auf ein oder mehrere konkrete Deployments (ein bestimmter Provider + Credentials + Model-ID). Zum Request-Zeitpunkt entscheidet der Router, welches Deployment einen gegebenen logischen Modellnamen beantwortet.

Der `routing_strategy`-Parameter des Constructors (`litellm/router.py:732`) akzeptiert Strategien wie `simple-shuffle`, `least-busy`, `usage-based-routing`, `latency-based-routing` und `cost-based-routing`; der Docstring in `litellm/router.py:785` erklärt, dass dies der Default für jedes Modell ist, das nicht von einem benannten `routing_groups`-Eintrag beansprucht wird, sodass verschiedene Model-Groups gleichzeitig unterschiedliche Strategien nutzen können. Der Router besitzt außerdem das Retry-/Fallback-Verhalten (pro Deployment und pro Modell), Cooldowns für ungesunde Deployments und (via `litellm/router_strategy/budget_limiter.py`, importiert in `litellm/router.py:106`) budgetbewusstes Routing. Alle feinen Details zur Konfiguration von `model_list`, Fallbacks und Routing-Strategien sind ein eigenes Kapitel; der Punkt hier ist nur: **Der Router ist die Komponente, die "rufe gpt-4o auf" in "rufe dieses spezifische Azure-OpenAI-Deployment, in dieser Region, mit diesem API-Key auf" verwandelt.**

Der Router ist auch direkt aus dem SDK heraus nutzbar (`from litellm import Router`), unabhängig vom Proxy, aber in unserem Deployment wird er einmal, innerhalb des Proxy-Prozesses, aus der `model_list` in unserer Config-Datei instanziiert. Ein minimaler `model_list`-Eintrag sieht so aus (das Konfigurationskapitel deckt die vollständige Menge an Feldern ab):

```yaml
model_list:
  - model_name: gpt-4o            # the logical name callers request
    litellm_params:
      model: azure/gpt-4o-prod    # the actual provider + deployment
      api_base: https://our-azure-resource.openai.azure.com
      api_key: os.environ/AZURE_API_KEY
  - model_name: gpt-4o
    litellm_params:
      model: openai/gpt-4o        # a second deployment behind the same logical name
      api_key: os.environ/OPENAI_API_KEY
```

Zwei Einträge, die sich einen `model_name` teilen, sind genau der Weg, wie ihr Load Balancing und Fallback zwischen Providern für dasselbe logische Modell bekommt: Der Router behandelt jeden `litellm_params`-Block mit demselben `model_name` als ein austauschbares Deployment innerhalb einer Gruppe.

### 3.3 Der Datenbank-Layer (Prisma / PostgreSQL)

Der persistente Zustand des Proxys (virtuelle Keys, Teams, Users, Budgets, Spend-Historie und eine lange Liste weiterer Entitäten, siehe §4) liegt in PostgreSQL, zugänglich über ein Prisma-Schema im Repository-Root: `schema.prisma` (auch gespiegelt unter `litellm/proxy/schema.prisma`, was byte-für-byte identisch ist. Es ist dieselbe Datei, nur aus zwei Stellen referenziert aus Build-/Tooling-Gründen). Der `datasource client`-Block am Anfang dieser Datei deklariert `provider = "postgresql"` und liest seinen Connection-String aus der Umgebungsvariable `DATABASE_URL`.

Die Datenbank ist im strengsten Sinne optional (der Proxy kann keyless laufen, nur config-basiert, ohne Persistenz), aber in jedem echten Multi-User-Deployment, unserem eingeschlossen, ist sie das, was virtuelle Keys, Per-Team/User-Budgets und Spend-Historie über Neustarts hinweg dauerhaft und über mehrere Proxy-Instanzen hinweg gemeinsam nutzbar macht. Migrationen werden von Prisma verwaltet und beim Boot angewendet, bevor der Prozess anfängt, Traffic zu bedienen (das ist operativ relevant: siehe den Hinweis zu Migrationen im Terraform-Kapitel und in der `CLAUDE.md` dieses Repositories, weshalb Migrationen ausschließlich das Schema ändern dürfen, niemals Zeilen umschreiben).

### 3.4 Redis (optionaler Cache und Cross-Instance-Koordination)

Redis ist optional, aber dringend empfohlen, sobald ihr mehr als eine Proxy-Replica betreibt. Zwei Aufgaben, die es übernimmt:

- **Caching**: Response-Caching, sodass identische Requests bedient werden können, ohne den Provider erneut aufzurufen (ein eigenes Kapitel deckt die Cache-Konfiguration im Detail ab).
- **Cross-Instance-Rate-Limiting und -Koordination**: Wenn mehrere Proxy-Worker oder -Replicas laufen, was bei uns der Fall ist (siehe §6), braucht jeder von ihnen eine gemeinsame Sicht darauf, "wie viele Requests hat dieser Key/User/Team im aktuellen Zeitfenster gemacht", damit Rate Limits und Budgets korrekt durchgesetzt werden. Redis ist dieser gemeinsame Zustand. Ohne ihn würde jede Replica nur ihren eigenen lokalen Traffic kennen und Limits unterzählen.

Unser Deployment provisioniert Redis über `terraform/litellm/aws/redis.tf`, mit einer ElastiCache-**Replication Group** (nicht der Single-Node-Ressource `aws_elasticache_cluster`), gezielt so, dass sie als Redis-7.1-Cluster mit automatischem Failover läuft, sowohl Encryption at Rest als auch in Transit aktiviert, verbunden über `rediss://` (TLS). Caching- und Rate-Limiting-Konfiguration werden in ihren eigenen Kapiteln behandelt.

### 3.5 Die Admin UI (`ui/litellm-dashboard`)

Die Admin UI ist eine separate Next.js-Anwendung unter `ui/litellm-dashboard` (siehe deren `package.json`, die `next dev` / `next build` / `next start`-Scripts definiert). Sie ist die Web-Konsole zum Erstellen und Verwalten von virtuellen Keys, Teams, Users, Budgets und Guardrails sowie zum Betrachten von Spend- und Usage-Dashboards: das visuelle Gegenstück zu allem, was ihr sonst über die Management-API des Proxys machen könntet.

In einem Standard-Single-Service-Deployment liefert der Proxy die gebauten statischen Assets der UI selbst aus: `litellm/proxy/proxy_server.py` mountet `StaticFiles` unter `/ui` (siehe `app.mount("/ui", StaticFiles(directory=ui_path, html=True), name="ui")` um `litellm/proxy/proxy_server.py:2079`). Unser Deployment betreibt die UI stattdessen als eigenen ECS-Service hinter demselben Load Balancer (siehe §6). Derselbe Code, nur aufgeteilt für unabhängiges Skalieren/Deployen statt in denselben Prozess wie der LLM-Traffic gebündelt.

Die Admin UI bekommt ihr eigenes Kapitel. Dieser Abschnitt dient nur dazu, sie auf der Landkarte zu platzieren.

### 3.6 Der Ordner `enterprise/`: OSS vs. lizenzierte Features

Alles unter `litellm/` ist Open Source (die grundlegende MIT-artige OSS-Lizenz deckt das SDK und den Core-Proxy ab). Das Verzeichnis `enterprise/` ist anders: `enterprise/README.md` stellt klar fest, dass "Code in this folder is licensed under a commercial license" und dass diese Features "covered under the LiteLLM Enterprise contract" sind.

Das eigentliche installierbare Package liegt unter `enterprise/litellm_enterprise/`, mit Subpackages wie:

| Pfad | Was er hinzufügt |
|---|---|
| `enterprise/litellm_enterprise/proxy/auth/custom_sso_handler.py` | Enterprise-SSO-Handling |
| `enterprise/litellm_enterprise/proxy/management_endpoints/` | Zusätzliche Management-Endpoints (interne Users, Keys, Projects) über die OSS-Menge hinaus |
| `enterprise/litellm_enterprise/proxy/audit_logging_endpoints.py` | Endpoints zum Abrufen von Audit-Logs |
| `enterprise/litellm_enterprise/proxy/vector_stores/` | Verwaltete Vector-Store-Endpoints |
| `enterprise/litellm_enterprise/proxy/hooks/managed_files.py`, `managed_vector_stores.py` | Hooks für die Verwaltung von Files/Vector Stores |
| `enterprise/litellm_enterprise/enterprise_callbacks/` | Enterprise-Logging-/Guardrail-Integrationen (z. B. `llm_guard.py`, `llama_guard.py`, `secret_detection.py`) |

Ob diese Enterprise-Codepfade zur Laufzeit tatsächlich aktiviert werden, wird durch einen Lizenz-Check gesteuert: `litellm/proxy/proxy_server.py:814` setzt zur Import-Zeit `premium_user: bool = _license_check.is_premium()`, und dieses Flag (zusammen mit `premium_user_data`, dem geparsten Lizenz-Payload) wird im gesamten Codebase geprüft, bevor ein lizenziertes Feature aktiviert wird. Unser Terraform speichert diesen Lizenz-Key in AWS Secrets Manager (`aws_secretsmanager_secret.license` in `terraform/litellm/aws/secrets.tf`) und injiziert ihn in die Umgebung des Proxys, neben dem Master-Key und den UI-Passwort-Secrets.

Die praktische Faustregel: Wenn der Code eines Features unter `enterprise/` liegt, braucht es eine gültige Lizenz, um tatsächlich aktiviert zu werden; wenn er unter `litellm/` liegt, ist es im Open-Source-Build verfügbar. Spätere Kapitel werden konkret benennen, welche Settings enterprise-gated sind, wo es relevant ist (SSO, einige Guardrail-Integrationen, einige Audit-/Compliance-Features).

---

## 4. Das Datenbankschema, in einfacher Sprache

`schema.prisma` definiert rund 70 Prisma-Modelle. Ihr müsst euch nicht alle merken, aber die wichtigsten zu verstehen gibt euch ein mentales Modell dafür, "wo lebt X", wann immer ein späteres Kapitel sagt "das wird in der Datenbank gespeichert." Jeder Tabellenname ist mit `LiteLLM_` prefixed; der Prefix wird unten der Lesbarkeit halber weggelassen.

### 4.1 Identität und Zugriff: wer das Gateway aufrufen darf

| Tabelle | Real-Welt-Konzept |
|---|---|
| `VerificationToken` | Ein **virtueller API-Key**. Damit authentifiziert sich ein Caller tatsächlich (`sk-...`). Hält Spend, Budget, Rate Limits (`tpm_limit`/`rpm_limit`), welche Modelle er aufrufen darf, zu welchem Team/User/Org er gehört, und den Key-Rotation-Zustand. Dies ist die mit Abstand wichtigste Tabelle im gesamten Schema: fast jede andere Entität (Budgets, Teams, Spend Logs) lässt sich letztlich auf einen Key zurückführen. |
| `UserTable` | Ein interner User (eine Person oder Service-Identität), deren Rolle (`user_role`), eigenes Budget/Rate Limits und zu welchem Team bzw. welchen Teams sie gehören. |
| `TeamTable` | Eine Gruppe von Users, die sich Modelle, ein Budget und Rate Limits teilen: "assign prod keys to groups, not individuals," wie es der Schema-Kommentar ausdrückt. Teams gehören zu einer Organisation. |
| `OrganizationTable` | Die oberste Gruppierungsebene über Teams, für Multi-Tenant-Setups, in denen sich mehrere Business Units oder Kunden ein Proxy-Deployment teilen. |
| `ProjectTable` | Sitzt zwischen Teams und Keys für feiner granulare Use-Case-Abgrenzung (eigenes Budget, eigene Modelle und Spend, unter einem Team). |
| `EndUserTable` | Verfolgt einen *End User eines Kunden*: jemanden nachgelagert zu eurer eigenen Anwendung, in dessen Auftrag der Key genutzt wird. Wird für Per-End-User-Budget- und Regions-Durchsetzung genutzt, getrennt von der internen `UserTable`. |
| `InvitationLink` | Einladungslinks, die Admins verschicken, damit sich eine Person selbst als `UserTable`-Zeile onboarden kann. |
| `OrganizationMembership` / `TeamMembership` | Join-Tabellen, die die Rolle eines Users und Per-Scope-Spend/-Budget *innerhalb* einer bestimmten Org oder eines Teams verfolgen (ein User kann in vielen Teams sein, jeweils mit unterschiedlichen Limits). |

### 4.2 Budgets, Spend und Rate Limits

| Tabelle | Real-Welt-Konzept |
|---|---|
| `BudgetTable` | Eine wiederverwendbare Budget-Definition (Max-/Soft-Budget, TPM-/RPM-Limits, Reset-Zeitplan), die an eine Org, ein Project, einen Key, einen End User, einen Tag oder eine Team Membership angehängt werden kann. |
| `SpendLogs` | Eine Zeile pro LLM-Request: Tokens, Kosten, Modell, Latenz, welcher Key/Team/Org/End User ihn gemacht hat, und das rohe Request-/Response-Payload. Dies ist das Ground-Truth-Audit-Log, aus dem die Usage-Views und Cost-Dashboards der Admin UI gebaut werden. |
| `DailyUserSpend`, `DailyTeamSpend`, `DailyOrganizationSpend`, `DailyEndUserSpend`, `DailyAgentSpend`, `DailyTagSpend` | Vorab aggregierte tägliche Rollups (pro User/Team/Org/End User/Agent/Tag, weiter aufgeschlüsselt nach Modell und API-Key), damit Usage-Dashboards nicht bei jeder Query die rohen `SpendLogs` durchsuchen müssen. |
| `BudgetWindowSpend` | Verfolgt Spend innerhalb eines bestimmten rollierenden Budget-Zeitfensters pro Entität, genutzt für die Budget-Durchsetzung statt für Reporting. |
| `TagTable` | Erlaubt euch, Spend nach Request-Tag (einem Freitext-Label, das an einen Request angehängt wird) zu budgetieren/verfolgen, statt nur danach, wer ihn gemacht hat. |
| `ModelAccessGroupBudgetTable` | Budget/Spend für eine benannte "Model Access Group": ein Weg, über eine Menge von Modellen hinweg zu budgetieren statt nur über ein einzelnes. |

### 4.3 Modelle, Credentials und Routing-Metadaten

| Tabelle | Real-Welt-Konzept |
|---|---|
| `ProxyModelTable` | Ein auf dem Proxy konfigurierter Model-Eintrag (dessen `litellm_params`, also Provider- + Deployment-Config). Dies ist das datenbankgestützte Äquivalent zu einem Eintrag in eurer `model_list`-Config, das es erlaubt, Modelle über die Admin UI oder API hinzuzufügen/zu bearbeiten statt nur über die YAML-Datei. |
| `CredentialsTable` | Benannte, wiederverwendbare Provider-Credentials (sodass mehrere Modelle auf ein gespeichertes Credential verweisen können, statt API-Keys zu wiederholen). |
| `ModelTable` | Team-Level-Model-Aliasing. |
| `Config` | Speichert den Inhalt der `config.yaml` des Proxys direkt in der Datenbank, sodass über API/UI vorgenommene Config-Änderungen persistiert und neu geladen werden können. |
| `HealthCheckTable` | Ergebnisse periodischer Health Checks gegen konfigurierte Model-Deployments. |

### 4.4 Guardrails, Policies und Tool Governance

| Tabelle | Real-Welt-Konzept |
|---|---|
| `GuardrailsTable` | Ein konfigurierter Guardrail (PII-Erkennung, Content Moderation, Prompt-Injection-Erkennung usw.). Ein eigenes Kapitel behandelt die Guardrail-Konfiguration im Detail. |
| `PolicyTable` / `PolicyAttachmentTable` | Versionierte "Policies", die Guardrails bündeln und an einen Scope anhängen (ein Team, ein Key-Pattern, ein Modell oder einen Tag). |
| `DailyGuardrailMetrics`, `DailyGuardrailUsageUnits`, `DailyPolicyMetrics` | Usage-/Kosten-Rollups für die Guardrail- und Policy-Auswertung, nach demselben Muster wie die Spend-Rollups in §4.2. |
| `ToolTable` | Ein Register von Tools, die beobachtet wurden, wie sie durch das Gateway aufgerufen werden (z. B. via MCP), mit einer Per-Tool-Trust-Policy (`input_policy`/`output_policy`), die steuert, ob Input/Output dieses Tools standardmäßig als vertrauenswürdig gilt. |
| `AccessGroupTable` | Vereinheitlichte Access Groups: benannte Bündel von Berechtigungen, die Keys/Teams/Users gewährt werden können. |

### 4.5 MCP, Agents, Files und andere verwaltete Ressourcen

| Tabelle | Real-Welt-Konzept |
|---|---|
| `MCPServerTable`, `MCPToolsetTable`, `MCPUserCredentials`, `MCPUserEnvVars` | Konfiguration für Model-Context-Protocol-(MCP)-Server, zu denen das Gateway Tool-Aufrufe weiterleiten kann, einschließlich Per-User-Credentials/-Umgebungsvariablen für "bring your own key"-MCP-Server. |
| `AgentsTable` | Registrierte Agents (im Sinne von Agent-zu-Agent-/Agent-Card-artigen Entitäten) mit eigenem Budget und Rate Limits, ähnlich aufgebaut wie ein Key oder Team. |
| `ManagedFileTable`, `ManagedObjectTable`, `ManagedVectorStoreTable`/`ManagedVectorStoresTable` | Vereinheitlichtes Tracking für Files, Batch-/Fine-Tuning-Jobs und Vector Stores, die *durch* das Gateway erstellt und auf einen oder mehrere zugrunde liegende Provider-Accounts gemappt werden. |
| `SkillsTable` | Von LiteLLM verwaltete "Skills" (gepackte Anweisungen), einschließlich hochgeladener Skill-Dateien. |
| `WorkflowRun`, `WorkflowEvent`, `WorkflowMessage` | Zustand für das Workflow-Execution-Feature des Gateways. |

### 4.6 Operative / Audit-Tabellen

| Tabelle | Real-Welt-Konzept |
|---|---|
| `AuditLog` | Generisches Before-/After-Change-Tracking für Admin-Aktionen (Key-/Team-/User-Bearbeitungen): wer hat was geändert. |
| `DeletedTeamTable`, `DeletedVerificationToken` | Historische Snapshots, die aufbewahrt werden, wenn ein Team oder Key gelöscht wird, damit die Spend-Historie das Löschen überlebt. |
| `DeprecatedVerificationToken` | Alte Keys, die für eine Übergangsfrist während der Key-Rotation am Leben gehalten werden. |
| `ProxyWorkerHeartbeat` | Eine Zeile pro laufendem Proxy-Worker-Prozess, upserted bei jedem Heartbeat, sodass das System (und die Admin UI) erkennen kann, wie viele Worker sich eine Datenbank teilen. Dies wird genutzt, um zu wissen, ob Redis in einem gegebenen Deployment für korrektes Rate Limiting tatsächlich gebraucht wird. |
| `CronJob` | Leader-Election-Zustand, sodass nur ein Pod einen gegebenen geplanten Job zur gleichen Zeit ausführt. |
| `SSOConfig`, `SSOIdentityAssertion` | SSO-Konfiguration und pro User erfasste Identity Assertions aus dem SSO-Login. |

Die genaue Bedeutung bestimmter Felder auf den Key-/Team-/Budget-Tabellen (Rate Limits, Budget-Laufzeiten, erlaubte Modelle usw.) wird in den Auth- und Budgets-Kapiteln behandelt; dieser Abschnitt soll euch nur helfen, einen Tabellennamen in einer Log-Zeile oder auf einem Admin-UI-Screen wiederzuerkennen und grob zu wissen, welches Real-Welt-Ding er repräsentiert.

---

## 5. Wie ein Request durch das System fließt

Dies ist bewusst konzeptionell gehalten. Die Kapitel zu Routing, Auth und Guardrails gehen für jede Stage in die Tiefe. Auf hoher Ebene durchläuft ein `POST /v1/chat/completions`-Request diese Stages:

1. **Der Client sendet den Request** an den Proxy, mit einem `Authorization: Bearer sk-...`-Header, der einen virtuellen Key trägt.
2. **Authentifizierung** (`litellm/proxy/auth/user_api_key_auth.py`, über FastAPIs `Depends(user_api_key_auth)` in die Route eingebunden; siehe die Signatur von `chat_completion` in `litellm/proxy/proxy_server.py:10648`) löst diesen Key gegen die `VerificationToken`-Tabelle auf (in Redis/im Speicher gecacht, um bei jedem Request einen DB-Hit zu vermeiden) und gibt ein `UserAPIKeyAuth`-Objekt zurück, das die User-, Team-, Org-, Budget- und Allowed-Model-Informationen des Keys trägt. Ein ungültiger, abgelaufener oder budget-erschöpfter Key wird hier abgelehnt, bevor sonst irgendetwas passiert.
3. **Request-Normalisierung** passiert in `litellm/proxy/litellm_pre_call_utils.py`: Die identifizierenden Metadaten des Callers (User-/Team-/Org-ID) werden auf den Request gestempelt, Team- und Key-Level-Settings (erlaubte Modelle, zusätzliche Header, Callback-Config) werden gemerged, und spezielle Header (Session-ID, Cache-Control, Credential-Header) werden geparst.
4. **Pre-Call-Hooks und Guardrails** laufen als Nächstes: Rate Limiting (Parallel-Request-Limits, TPM-/RPM-Limits), Budget-Checks und jegliche konfigurierten Guardrails (PII-Erkennung, Prompt-Injection-Scanning, Policy-Enforcement). Diese sind als Hooks implementiert, die auf dem gemeinsam genutzten `ProxyLogging`-Objekt registriert sind (`class ProxyLogging` in `litellm/proxy/utils.py`, dessen `pre_call_hook()`-Methoden vor dem LLM-Aufruf feuern). Ein Hook kann den Request von vornherein blockieren (Budget überschritten, blockierter Content), bevor überhaupt ein Provider aufgerufen wird.
5. **Der Router wählt ein Deployment aus.** Der logische Modellname im Request (z. B. `"gpt-4o"`) wird von der gemeinsam genutzten `Router`-Instanz (`litellm/router.py`) gegen die konfigurierte `model_list` aufgelöst, unter Verwendung der Routing-Strategie und Fallback-Regeln, die für diese Model Group gelten.
6. **Das SDK ruft den Provider auf.** Der Proxy ruft zurück in `litellm.acompletion()` (`litellm/main.py`), das den Request in das Wire-Format des Ziel-Providers transformiert, den HTTP-Aufruf durchführt und die Response zurück in die OpenAI-kompatible Form transformiert.
7. **Die Kosten werden berechnet und die Response wird angereichert.** Token-Zählungen und Per-Token-Pricing ergeben einen Kostenwert, der an die versteckten Parameter der Response angehängt wird (dem Caller als `x-litellm-response-cost`-Header sichtbar gemacht).
8. **Post-Call-Logging und Spend-Tracking** laufen asynchron: Der Request/die Response wird in `SpendLogs` geschrieben, tägliche Rollup-Tabellen werden aktualisiert, und jegliche konfigurierten Logging-Integrationen (Observability-Kapitel) erhalten das Event. Dies geschieht, nachdem die Response bereits auf dem Weg zurück zum Client ist, sodass Logging-Latenz nicht zur Response-Zeit des Callers hinzukommt.
9. **Der Client erhält die OpenAI-förmige Response**, mit darüber gelegten LiteLLM-spezifischen Headern (Kosten, welches Deployment geantwortet hat usw.), von der Form her nicht von einer Response zu unterscheiden, die er von einem rohen OpenAI-API-Aufruf bekommen hätte.

Die `ARCHITECTURE.md` im Root-Verzeichnis hat ein Sequenzdiagramm, das denselben Ablauf mit mehr Implementierungsdetail abdeckt (spezifische Handler-/Transform-Klassen pro Stage), falls ihr die vollständig detaillierte Version wollt.

---

## 6. Die Form unseres Deployments, in Kürze

Unser Terraform (`terraform/litellm/aws/`) betreibt den Proxy nicht als einen monolithischen Service. Es teilt dieselbe zugrunde liegende FastAPI-Anwendung in drei unabhängig skalierte ECS-Fargate-Services hinter einem Application Load Balancer auf:

- Einen **gateway**-Service (`gateway/main.py`, Port 4000), der die vollständige App aus `litellm.proxy.proxy_server` importiert und beim Start seine Routing-Tabelle auf nur die LLM-Data-Plane-Oberfläche zurechtstutzt (Chat Completions, Embeddings usw.; siehe die Allowlist in `gateway/routes/allowlist.py`), sodass er unabhängig basierend auf Inference-Traffic skalieren kann.
- Einen **backend**-Service (`backend/main.py`, Port 4001), der dieselbe App mit der komplementären Route-Menge betreibt: Management- und Admin-Endpoints, sodass Control-Plane-Traffic (Keys anlegen, Teams bearbeiten) nicht mit dem LLM-Traffic um Kapazität konkurriert.
- Einen **ui**-Service, der die Admin UI ausliefert, statt dass der Proxy `/ui` selbst ausliefert, wie er es in einem Single-Process-Deployment tun würde.

Persistenz ist ein Aurora-PostgreSQL-Cluster (`aws_rds_cluster` in `terraform/litellm/aws/rds.tf`), provisioniert mit IAM-Datenbankauthentifizierung, sodass sich die ECS-Tasks über IAM-signierte Tokens verbinden statt über ein gespeichertes Passwort. Redis ist eine ElastiCache-Replication-Group (`terraform/litellm/aws/redis.tf`) mit aktiviertem TLS und Encryption at Rest. Die Proxy-Config-Datei, der Master-Key, der Lizenz-Key und das UI-Passwort werden aus den Container-Images herausgehalten: Die Config liegt in S3 (`aws_s3_object.proxy_config` in `terraform/litellm/aws/s3.tf`) und die Secrets liegen in AWS Secrets Manager (`terraform/litellm/aws/secrets.tf`).

Das Terraform-spezifische Kapitel behandelt dies in voller Tiefe; dies ist nur hier, damit sich die obige Architektur nicht abstrakt anfühlt im Verhältnis zu dem, was tatsächlich läuft.

---

## 7. Wichtige Dateien auf einen Blick

Ein schneller Index zur Orientierung in der Codebase, zusammengetragen aus allem, was oben zitiert wurde:

| Datei / Verzeichnis | Was es ist |
|---|---|
| `litellm/main.py` | Die SDK-Entry-Points: `completion()`, `acompletion()` und Verwandte |
| `litellm/proxy/proxy_server.py` | Die FastAPI-App des Proxys: `app = FastAPI(...)`, jede LLM- und Management-Route |
| `litellm/proxy/proxy_cli.py` | Die `litellm`-CLI (Click), die den Proxy aus einer Config-Datei bootet |
| `litellm/proxy/litellm_pre_call_utils.py` | Request-Normalisierung/-Anreicherung, bevor der Router läuft |
| `litellm/proxy/utils.py` | `ProxyLogging`, die Heimat der Pre-Call-/Post-Call-Hook-Mechanik |
| `litellm/proxy/auth/` | Key-Validierung, JWT/OIDC, RBAC |
| `litellm/router.py` | Die `Router`-Klasse: Load Balancing, Fallbacks, Cooldowns |
| `litellm/router_strategy/` | Einzelne Implementierungen von Routing-Strategien (least-busy, budget-limited usw.) |
| `schema.prisma` (= `litellm/proxy/schema.prisma`) | Das vollständige Datenbankschema |
| `ui/litellm-dashboard/` | Die Next.js-Admin-UI |
| `enterprise/litellm_enterprise/` | Kommerziell lizenzierte Features, gated durch `premium_user` |
| `gateway/main.py`, `backend/main.py` | Die Aufteilung unseres Deployments der Proxy-App in Data-Plane-/Control-Plane-Services |
| `terraform/litellm/aws/` | Die AWS-Infrastructure-as-Code dieses Teams für alles Obige |
| `ARCHITECTURE.md` | Die eigenen contributor-seitigen Architektur-Notizen von Upstream, mit einem detaillierten Sequenzdiagramm |

---

## 8. Wo es als Nächstes weitergeht

- **Konfiguration**: das `config.yaml`-Schema, `model_list`, `general_settings`, `router_settings` und Umgebungsvariablen.
- **Routing**: eine Tiefenanalyse von `litellm/router.py`, die Routing-Strategien, Fallbacks, Cooldowns und Retries abdeckt.
- **Authentifizierung**: virtuelle Keys, JWT/OIDC-Auth, RBAC, SSO.
- **Budgets und Rate Limits**: wie Budgets, TPM-/RPM-Limits und die Tabellen aus §4.2 zusammenspielen.
- **Guardrails**: Konfiguration der Tabellen und Policies aus §4.4.
- **Observability**: Logging-Integrationen, `SpendLogs`, Callbacks.
- **Caching**: Redis-gestütztes Response-Caching.
- **Admin UI**: ein Durchgang durch die tatsächlichen Screens in `ui/litellm-dashboard`.
- **Fortgeschrittene Endpoints**: Files, Batches, Vector Stores, MCP, Agents (§4.5).
