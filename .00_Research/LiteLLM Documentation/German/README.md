# LiteLLM-Dokumentation

Ein internes Handbuch zu der LiteLLM-Anwendung, die wir per Terraform auf AWS deployed haben: was sie tut, was jede wichtige Einstellung und jeder Admin-UI-Screen bedeutet, und wie man sie benutzt. Jedes Kapitel stützt sich direkt auf den Code dieses Repositories (Dateipfade und Zeilennummern werden durchgehend zitiert) statt auf allgemeines LiteLLM-Wissen, damit es zu der Version passt, die wir tatsächlich betreiben, einschließlich der Anpassungen in diesem Fork (zum Beispiel die aufgeteilten gateway/backend/ui-ECS-Services, die in Kapitel 00 beschrieben werden).

Dies ist ein Nachschlagewerk, das man entweder Kapitel für Kapitel liest, wenn man die Anwendung kennenlernt, oder themenbezogen aufschlägt, wenn man eine konkrete Frage hat ("wie setze ich ein Team-Budget", "was macht dieses Guardrail", "warum ist das Rate Limiting über Instanzen hinweg inkonsistent"). Nichts davon muss über die Overview hinaus in einer bestimmten Reihenfolge gelesen werden.

## Kapitel

| # | Kapitel | Was es beantwortet |
|---|---|---|
| [00](00-Overview-and-Architecture.md) | Overview and Architecture | Was LiteLLM ist, SDK vs. Proxy, die Kernkomponenten (Router, Datenbank, Redis, Admin UI, Enterprise-Paket), was in Postgres gespeichert wird, wie ein Request end-to-end fließt, und wie sich unser eigenes AWS-Deployment auf diese Architektur abbildet |
| [01](01-Configuration-Reference.md) | Configuration Reference | Alles, was in `config.yaml` steht (`model_list`, `general_settings`, `litellm_settings`, `router_settings`), Umgebungsvariablen und Secrets, DB-gestützte Konfiguration, und wie der Proxy-Prozess gestartet wird (einschließlich wie unser ECS-Setup seine Konfiguration bereitstellt) |
| [02](02-Model-Management-and-Routing.md) | Model Management and Routing | Model Groups, Load-Balancing-Strategien, Fallbacks, Retries, Cooldowns, Timeouts, Wildcard-Models und Health Checks: wie der Router entscheidet, welches Deployment einen Request bedient und was passiert, wenn eines ausfällt |
| [03](03-Authentication-and-Access-Control.md) | Authentication and Access Control | Virtual Keys, der Master Key, Users/Teams/Organizations, RBAC-Rollen, SSO, SCIM und JWT-Auth: wer den Proxy aufrufen darf und was er tun darf |
| [04](04-Spend-Budgets-and-Rate-Limiting.md) | Spend, Budgets, and Rate Limiting | Wie die Request-Kosten berechnet werden, überall dort, wo ein Budget oder ein RPM/TPM-Limit angehängt werden kann, was passiert, wenn eines überschritten wird, Spend Logs, tag-basierter Spend und Budget-Alerts |
| [05](05-Guardrails-and-Content-Safety.md) | Guardrails and Content Safety | Die pre-call/during-call/post-call Guardrail Hooks, jede Guardrail-Integration in dieser Codebasis (PII-Masking, Prompt-Injection-Erkennung, Content Moderation, Secret Detection und mehr), und welche davon Enterprise-only sind |
| [06](06-Observability-Logging-and-Alerting.md) | Observability, Logging, and Alerting | Das Callback-System, jede verfügbare Logging-/Tracing-Integration (Langfuse, Datadog, Prometheus, OpenTelemetry und andere), und Slack-/Teams-/E-Mail-/Webhook-Alerting für operative Ereignisse |
| [07](07-Caching.md) | Caching | Response-Caching-Backends (In-Memory, Redis, Redis Semantic, S3, Disk und mehr), Exact-Match- vs. Semantic-Caching, Config-Struktur und Cache-Steuerung pro Request |
| [08](08-Admin-UI-Walkthrough.md) | Admin UI Walkthrough | Eine seitenweise Tour durch das Dashboard: Virtual Keys, Models, Teams, Users/Organizations, Usage, Guardrails, SSO/SCIM, Pass-Through, Alerting, Tools/Agents/MCP, Chat Playground und Settings, mit kurzen nummerierten Anleitungen für gängige Admin-Aufgaben |
| [09](09-Advanced-Endpoints-and-Integrations.md) | Advanced Endpoints and Integrations | Pass-Through-Endpoints, die Batches- und Fine-Tuning-APIs, native Anthropic-/Google-Endpoints, Agent- und A2A-Endpoints, Credential Management und MCP-Support |

## Wie dieser Leitfaden entstanden ist

Jedes Kapitel wurde unabhängig gegen den Checkout unter `C:\dev\litellm` recherchiert: den Proxy-Source unter `litellm/proxy`, den Router in `litellm/router.py`, das Datenbankschema in `schema.prisma`, das Enterprise-Paket unter `enterprise/` und den Admin-UI-Source unter `ui/litellm-dashboard/src`. Wo ein Feature enterprise-lizenziert statt Open Source ist, sagt das jeweilige Kapitel das explizit. Wo unser eigenes Terraform-Deployment (`terraform/litellm/aws`) verändert, wie sich ein Feature in der Praxis verhält (Multi-Instanz-Rate-Limiting, das Redis benötigt, wie config.yaml an die Container ausgeliefert wird, und so weiter), wird das inline erwähnt statt vorausgesetzt.

Betrachten Sie dies als ein lebendes Dokument: LiteLLMs Proxy und Admin UI ändern sich beide schnell, daher ist es, wenn ein Kapitel auf eine Datei oder ein Feld verweist, das nicht mehr existiert, ein Zeichen dafür, dass der Leitfaden für diesen Abschnitt aktualisiert werden muss, und nicht dafür, dass der Leitfaden zum Zeitpunkt des Schreibens falsch war.
