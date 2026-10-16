# LiteLLM Documentation

An internal how-to guide to the LiteLLM application we deployed to AWS via Terraform: what it does, what every major setting and Admin UI screen means, and how to use it. Every chapter is grounded directly in this repository's code (file paths and line numbers are cited throughout) rather than general LiteLLM knowledge, so it stays accurate to the version we actually run, including the customizations in this fork (for example, the split gateway/backend/ui ECS services described in Chapter 00).

This is a reference to read chapter by chapter when you're learning the app, or to jump into by topic when you need an answer to something specific ("how do I set a team budget", "what does this guardrail do", "why is rate limiting inconsistent across instances"). Nothing here needs to be read in order beyond the Overview.

## Chapters

| # | Chapter | What it answers |
|---|---|---|
| [00](00-Overview-and-Architecture.md) | Overview and Architecture | What LiteLLM is, SDK vs. Proxy, the core components (Router, database, Redis, Admin UI, enterprise package), what's stored in Postgres, how a request flows end to end, and how our own AWS deployment maps onto that architecture |
| [01](01-Configuration-Reference.md) | Configuration Reference | Everything that goes in `config.yaml` (`model_list`, `general_settings`, `litellm_settings`, `router_settings`), environment variables and secrets, DB-backed config, and how the proxy process is started (including how our ECS setup supplies its config) |
| [02](02-Model-Management-and-Routing.md) | Model Management and Routing | Model groups, load balancing strategies, fallbacks, retries, cooldowns, timeouts, wildcard models, and health checks: how the Router decides which deployment serves a request and what happens when one fails |
| [03](03-Authentication-and-Access-Control.md) | Authentication and Access Control | Virtual keys, the master key, users/teams/organizations, RBAC roles, SSO, SCIM, and JWT auth: who can call the proxy and what they're allowed to do |
| [04](04-Spend-Budgets-and-Rate-Limiting.md) | Spend, Budgets, and Rate Limiting | How request cost is calculated, everywhere a budget or RPM/TPM limit can be attached, what happens when one is exceeded, spend logs, tag-based spend, and budget alerts |
| [05](05-Guardrails-and-Content-Safety.md) | Guardrails and Content Safety | The pre-call/during-call/post-call guardrail hooks, every guardrail integration in this codebase (PII masking, prompt injection detection, content moderation, secret detection, and more), and which are enterprise-only |
| [06](06-Observability-Logging-and-Alerting.md) | Observability, Logging, and Alerting | The callback system, every logging/tracing integration available (Langfuse, Datadog, Prometheus, OpenTelemetry, and others), and Slack/Teams/email/webhook alerting for operational events |
| [07](07-Caching.md) | Caching | Response caching backends (in-memory, Redis, Redis Semantic, S3, disk, and more), exact-match vs. semantic caching, config shape, and per-request cache control |
| [08](08-Admin-UI-Walkthrough.md) | Admin UI Walkthrough | A page-by-page tour of the dashboard: Virtual Keys, Models, Teams, Users/Organizations, Usage, Guardrails, SSO/SCIM, Pass-Through, Alerting, Tools/Agents/MCP, Chat Playground, and Settings, with short numbered how-tos for common admin tasks |
| [09](09-Advanced-Endpoints-and-Integrations.md) | Advanced Endpoints and Integrations | Pass-through endpoints, the Batches and Fine-Tuning APIs, native Anthropic/Google endpoints, agent and A2A endpoints, credential management, and MCP support |

## How this guide was produced

Each chapter was researched independently against the checkout at `C:\dev\litellm`: the proxy source under `litellm/proxy`, the router in `litellm/router.py`, the database schema in `schema.prisma`, the enterprise package under `enterprise/`, and the Admin UI source under `ui/litellm-dashboard/src`. Where a feature is enterprise-licensed rather than open source, the relevant chapter says so explicitly. Where this team's own Terraform deployment (`terraform/litellm/aws`) changes how a feature behaves in practice (multi-instance rate limiting needing Redis, how config.yaml is delivered to the containers, and so on), that's called out inline rather than assumed.

Treat this as a living document: LiteLLM's proxy and Admin UI both change quickly, so if a chapter references a file or field that no longer exists, that's a sign the guide needs a refresh for that section rather than that the guide was wrong when written.
