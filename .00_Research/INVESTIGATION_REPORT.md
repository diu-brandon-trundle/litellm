# LiteLLM Repository Investigation Report

Prepared 2026-09-09. This is an independent read-through of the codebase as it stands on `litellm_internal_staging`, written for someone with no prior context on the project

## 1. What this repository is

LiteLLM is an open source AI gateway maintained by BerriAI (Y Combinator W23). It gives callers a single, OpenAI-shaped interface to over 100 LLM providers (OpenAI, Anthropic, Gemini, Bedrock, Azure, Vertex AI, and many smaller ones), and ships in two forms:

- A **Python SDK** (`import litellm`) that any Python app can call directly, in place of provider-specific SDKs
- A **Proxy Server / AI Gateway**, a FastAPI service that wraps the SDK with authentication, virtual keys, budgets, rate limiting, routing/fallbacks, guardrails, and spend tracking, plus an admin dashboard

The project is large and mature: `git log` shows roughly 47,800 commits, PyPI package `litellm` is at version 1.102.0 (`pyproject.toml`), and the repo carries 50 GitHub Actions workflows, a dedicated enterprise package, an in-progress Rust rewrite, and a Next.js admin UI. It is dual-licensed: everything outside `enterprise/` is MIT, and `enterprise/` carries a commercial BerriAI Enterprise License (see `LICENSE` and `enterprise/LICENSE.md`)

## 2. High-level architecture

The relationship between the pieces, as described in the repo's own `ARCHITECTURE.md`:

```
OpenAI/Anthropic/HTTP client -> AI Gateway (litellm/proxy/) -> LiteLLM SDK (litellm/) -> LLM provider API
```

The proxy is not a separate product from the SDK, it is a FastAPI wrapper around it. Every provider call the proxy makes ultimately goes through `litellm/main.py`'s `completion()` / `acompletion()`, the same functions an SDK-only user would call

A request through the full gateway flows roughly as follows:

1. `proxy/proxy_server.py` receives the HTTP request (e.g. `POST /v1/chat/completions`)
2. `proxy/auth/user_api_key_auth.py` authenticates the virtual key, checking Redis first and Postgres on a cache miss
3. Proxy hooks run (`max_budget_limiter`, `parallel_request_limiter`, etc.) against Redis-backed counters
4. `router.py` picks a deployment (load balancing / fallback logic) and calls into `litellm.acompletion()`
5. `llms/custom_httpx/llm_http_handler.py` dispatches to the right provider's `Config` class, which implements `transform_request()` / `transform_response()` to convert between the OpenAI-shaped request and that provider's native format
6. The response's cost is computed in `cost_calculator.py` and stashed on `response._hidden_params["response_cost"]`
7. Success/failure is logged asynchronously through `litellm_logging.py` to whichever callbacks are configured (Langfuse, Datadog, S3, etc.), and spend is queued in Redis and flushed to Postgres in batches every 60 seconds by a background job

This split (SDK does the LLM call and format translation, proxy does everything about auth/governance/persistence around it) is the central organizing idea of the codebase, and it is why the same provider bug can usually be reproduced and fixed purely in the SDK layer without touching the proxy

## 3. Repository layout

Top-level directories that matter for understanding the system:

| Path | Purpose |
|---|---|
| `litellm/` | The Python SDK: provider integrations, routing, caching, cost calculation, and the proxy server itself lives under here as a subpackage |
| `litellm/proxy/` | The AI Gateway / admin API: auth, management endpoints, guardrails, hooks, background jobs, Prisma schema |
| `litellm/llms/` | One directory per LLM provider (140 provider directories today), each with a `Config` class doing request/response transformation |
| `litellm/integrations/` | Logging/observability callback integrations (83 entries): Langfuse, Datadog, Arize, GCS, DynamoDB, OpenTelemetry, Slack alerting, and more |
| `litellm/router_strategy/` | Load-balancing algorithms: lowest latency, lowest cost, TPM/RPM aware, adaptive/auto/complexity/quality routers |
| `litellm/models/` + `litellm/repositories/` | Pydantic models for persisted entities (keys, teams, users) and a repository layer (`BaseRepository[T]`) that owns the Prisma-backed CRUD for them |
| `enterprise/` | Commercially licensed add-ons (`litellm_enterprise/`): enterprise-only hooks, integrations, and proxy extensions, imported by the OSS proxy where present |
| `gateway/` and `backend/` | Thin FastAPI entrypoints that re-use `proxy/proxy_server.py`'s app object but trim its route table down to, respectively, the LLM data-plane surface and the admin/management surface, for split deployments |
| `litellm-rust/` | A staged Rust reimplementation of the SDK core (see section 7) |
| `ui/litellm-dashboard/` | The admin dashboard, a Next.js 16 / React 19 app |
| `tests/` | The test suite, mirroring `litellm/`'s package structure; roughly 2,650 `test_*.py` files |
| `docker/`, `helm/`, `terraform/` | Deployment assets: Dockerfiles (including a non-root variant and a "database" variant with Prisma baked in), Helm charts, Terraform modules |
| `schema.prisma`, `migrations/` | The Postgres schema (keys, teams, users, spend logs, etc.) and its migration history |
| `model_prices_and_context_window.json` | A large (2.4 MB) generated registry of per-model pricing and context window limits, kept in sync with providers via a scheduled workflow |

## 4. The SDK (`litellm/`)

The SDK's job is: given an OpenAI-shaped request and a model string, figure out which provider that model belongs to, translate the request into that provider's native shape, make the HTTP call, translate the response back, and report the cost

Each provider lives in its own directory under `litellm/llms/<provider>/`, generally split into `chat/`, `embedding/`, `completion/`, etc., each with a `transformation.py` defining a `Config` class that subclasses `BaseConfig` (`llms/base_llm/chat/transformation.py`) and implements `transform_request()` / `transform_response()`. This is deliberately the *only* place provider-specific format knowledge should live; `llm_http_handler.py`, the shared orchestrator, never needs to change when a new provider is added. The same pattern repeats for the `/v1/messages` (Anthropic Messages API) surface, which several providers (Bedrock, Vertex) implement as their own translation

Other notable SDK subsystems:

- `router.py` and `router_strategy/` implement multi-deployment load balancing, fallbacks, cooldowns, and budget-aware routing, including several ML-flavored strategies (`adaptive_router`, `quality_router`, `complexity_router`)
- `caching/` implements a `Cache` class and `DualCache` (in-memory plus Redis) used both for LLM response caching and, on the proxy side, for rate limit counters and key lookups
- `cost_calculator.py` computes per-request cost from `model_prices_and_context_window.json`
- `litellm_core_utils/streaming_handler.py` normalizes streaming responses across providers into one shape
- `integrations/` holds the pluggable logging/observability callbacks; a `CustomLogger` base class is the extension point
- `google_genai/`, `anthropic_interface/`, `responses/`, `a2a_protocol/`, `realtime_api/`, `rerank_api/`, `vector_stores/`, `assistants/`, `batches/`, `fine_tuning/`, `images/`, `videos/`, `ocr/` are each a first-class API surface the SDK exposes beyond plain chat completions

## 5. The Proxy / AI Gateway (`litellm/proxy/`)

This is the largest single subsystem and the part most users interact with in production. `proxy_server.py` is the FastAPI app; everything else in the directory feeds into it.

Functional areas, by directory:

- **Auth**: `auth/` handles virtual API keys, JWT, OAuth2/SSO (`management_endpoints/sso/`, `custom_sso.py`)
- **Management API**: `management_endpoints/` covers keys, teams, organizations, budgets, internal users, SCIM provisioning, MCP server registration, model access groups, callback configuration, and more, each as its own endpoints module
- **Guardrails**: `guardrails/` wires in content moderation/PII/prompt-injection style hooks via a `guardrail_registry.py` and per-hook implementations under `guardrail_hooks/`
- **Hooks**: `hooks/` are proxy-level `CustomLogger` implementations that run at specific points in the request lifecycle (budget limiting, parallel request limiting, cache control checks); registered centrally in `PROXY_HOOKS`
- **LLM-shaped endpoints**: dedicated directories exist per non-chat surface exposed by the proxy: `batches_endpoints/`, `openai_files_endpoints/`, `fine_tuning_endpoints/`, `rerank_endpoints/`, `response_api_endpoints/`, `vector_store_endpoints/`, `image_endpoints/`, `realtime_endpoints/`, `video_endpoints/`, `anthropic_endpoints/` (`/v1/messages`), `vertex_ai_endpoints/` and `google_endpoints/` (passthrough), and a generic `pass_through_endpoints/` for arbitrary provider passthrough
- **Data access**: `db/` holds `PrismaClient` and `db_spend_update_writer.py`, which batches spend writes so that high request volume doesn't turn into one Postgres write per request
- **Background jobs**: initialized in `ProxyStartupEvent`, scheduled via APScheduler: spend flushing (60s), budget resets (10-12min), spend log cleanup, batch/response cost reconciliation, API key auto-rotation, deployment health checks, and weekly/monthly Slack spend reports
- **Config**: the proxy is driven by a YAML config (`proxy_server_config.yaml` at the repo root is a large example; `proxy/example_config_yaml/` and `proxy/dev_config.yaml` hold others) that lists model deployments, general settings, and callback wiring

The proxy is also where OSS and Enterprise code visibly meet: several management endpoints and hooks check for enterprise availability and delegate into `enterprise.litellm_enterprise` when the package is installed, falling back to OSS behavior otherwise

## 6. Split-deployment entrypoints (`gateway/`, `backend/`)

Two small, recently added FastAPI entrypoints reuse the same `proxy_server.py` app object rather than duplicating routes:

- `gateway/main.py` strips the app down to just the LLM data-plane routes (chat completions, embeddings, etc.), meant to run as the high-throughput, horizontally-scaled piece
- `backend/main.py` strips it down to the management/admin API surface that the dashboard talks to

Both do the trimming inside the FastAPI lifespan context, after the proxy's own startup hooks have run, specifically so that routes registered dynamically at startup (plugins, enterprise extensions) are still present before the filter runs. Both also assemble `DATABASE_URL` from discrete `DATABASE_*` env vars before importing `proxy_server`, since importing it eagerly initializes Prisma. This is an operational optimization on top of the same codebase, not a second implementation: `litellm.proxy.proxy_server:app` remains the full, non-trimmed entrypoint and is presumably what most self-hosted deployments still run

## 7. The Rust rewrite (`litellm-rust/`)

A staged, in-progress rewrite of the SDK core in Rust, organized as a Cargo workspace with five crates: `litellm-core` (the SDK itself: per-route entrypoints, provider transforms, provider resolution, the HTTP call, routing), `litellm-config` (config loading, can delegate to Python), `litellm-ai-gateway` (an axum server behind a feature flag), `litellm-python-interop` and `litellm-python-bridge` (PyO3 layers exposing the Rust implementation back to Python)

Per `litellm-rust/README.md`, only the `/v1/messages` route currently has a Rust implementation (`core/src/messages/`), following the same directory shape as the Python provider tree (`providers/<provider>/<route>/transformation.rs`). Python continues to own configuration, retries, routing policy, logging, callbacks, and spend tracking "until each Rust path has parity coverage and production evidence" (their words). There's a `test-rust.yml` CI workflow and a `rust-python-harness` test directory (`tests/rust-python-harness/`, `tests/test_rust_python_harness`), suggesting the migration is validated by running both implementations against the same inputs and diffing results rather than by rewriting tests from scratch

## 8. Enterprise package (`enterprise/`)

`enterprise/litellm_enterprise/` mirrors the shape of `litellm/proxy/` (its own `proxy/`, `integrations/`, `enterprise_callbacks/`, `litellm_core_utils/`, `types/`) and is published separately as the `litellm-enterprise` PyPI package (pinned in `pyproject.toml`'s `proxy` extra, currently `==0.1.66`). It's licensed under the BerriAI Enterprise License rather than MIT, meaning production use requires a commercial subscription; the OSS proxy imports from it where it's installed but functions without it otherwise. `enterprise/enterprise_ui/` and `enterprise/enterprise_hooks/` suggest dashboard and hook-level enterprise features respectively, and `enterprise/cloudformation_stack/` provides an AWS deployment path specific to the enterprise offering

## 9. Admin dashboard (`ui/litellm-dashboard/`)

A Next.js 16 / React 19 app (TypeScript, Tailwind 4) that talks to the proxy's management API. Notable choices: `@tanstack/react-query` and `@tanstack/react-table` for data fetching/tables, `openapi-fetch` + `openapi-react-query` with a `gen:api` script that generates typed API client code from the proxy's OpenAPI spec (`litellm/proxy/openapi.json` / `_lazy_openapi_snapshot.json`), Vitest for unit/component/integration test projects, and `knip` for dead-code detection. A `check-ui-api-types.yml` CI workflow presumably fails a PR if the generated types drift from the actual API. The UI is served either bundled into the main proxy container or as its own container (`ui/Dockerfile`, `ui/nginx.conf`), consistent with the gateway/backend split described above

## 10. Persistence and infrastructure

- **PostgreSQL** via Prisma (`schema.prisma`, ~69KB, defines tables like `LiteLLM_VerificationToken`, `LiteLLM_TeamTable`, `LiteLLM_UserTable`, `LiteLLM_SpendLogs`) is the system of record for keys, teams, users, and spend logs. `migrations/` holds the migration history, and a dedicated test (`tests/code_coverage_tests/check_migrations_no_data_rewrites.py`) statically enforces that migrations only change schema and never rewrite rows in place, since they run synchronously at proxy boot
- **Redis** is used for rate limit counters, API key caching, TPM/RPM tracking, deployment cooldowns, LLM response caching, and as a queue that batches spend increments before they're flushed to Postgres. `caching/redis_cache.py` and `caching/dual_cache.py` are the relevant abstractions
- **litellm-proxy-extras** (`litellm-proxy-extras/`) is a separately versioned/pinned sub-package (pinned `==0.4.95` in `pyproject.toml`) that appears to hold Prisma-adjacent proxy assets shipped independently of the main package's release cadence

## 11. Testing

`tests/` deliberately mirrors `litellm/`'s package layout (documented in `tests/README.MD`), with `tests/test_litellm/` as the parallel tree and other top-level directories for cross-cutting concerns: `e2e/`, `llm_translation/` (per-provider transformation tests), `router_unit_tests/`, `guardrails_tests/`, `proxy_security_tests/`, `load_tests/`, `benchmarks/`, `mcp_tests/`, `otel_tests/`, and more. There are roughly 2,650 `test_*.py` files in total. A `mutation-test.yml` workflow and the root `test-quality-budget.json` indicate the project runs mutation testing to check that tests actually fail when the code they cover is broken, not just that they execute, which lines up with the "test function, not structure" philosophy laid out in this repo's `CLAUDE.md`

## 12. CI/CD and code quality gates

50 GitHub Actions workflows cover a wide surface: unit tests (`test-unit.yml`, matrixed via `_test-unit-base.yml`), UI build/lint/unit (`test-litellm-ui-*.yml`), Rust (`test-rust.yml`), Terraform (`test-terraform-modules.yml`, `test-terraform-provider.yml`), Helm (`helm_unit_test.yml`), linting (`test-linting.yml`), security scanning (`codeql.yml`, `test-semgrep.yml`, `osv-scan.yml`, `scorecard.yml`, `zizmor.yml`, `image-scan.yml`), a schema-sync check between Prisma and generated types (`check-schema-sync.yml`, `sync-schema.yml`), model price/context-window auto-sync (`auto_update_price_and_context_window.yml`, `sync-together-ai-models.yml`), performance regression tracking (`codspeed.yml`), and repo hygiene automation (`conventional-commits.yml`, `stale.yml`, `auto-close-duplicates.yml`, LLM-based issue triage in `triage_issue_with_llm.yml`)

The codebase also self-imposes an unusually strict, incrementally-ratcheted set of static analysis budgets, tracked in root JSON files: `ruff-strict-budget.json`, `type-discipline-budget.json`, `basedpyright-code-budget.json`, `test-quality-budget.json`. Per this repo's `CLAUDE.md`, a scheduled automation lowers these limits over time as violations get fixed, and PR branches are barred from editing them directly, which is a mechanism for driving down technical debt monotonically rather than merely gating new debt

## 13. Coding conventions worth knowing before contributing

The repo enforces a functional, immutability-leaning style well beyond typical Python conventions, via custom lint rules referenced throughout `CLAUDE.md`:

- No mutation: prefer comprehensions/`tuple()`/`MappingProxyType()`/`frozenset()` over building up mutable lists/dicts; custom lint codes `LIT001`/`LIT002` catch violations, `LIT010` requires `Final` annotations on variables, `LIT011` forbids rebinding function parameters
- `LIT012` requires `ReadOnly[...]` on TypedDict fields
- `LIT009` bans bare `# type: ignore` (the pyright config disables it outright); every suppression must name the specific rule and carry a reason
- Composition over inheritance, early returns over nested conditionals, modeling failures as values rather than raising where avoidable, tagged unions with exhaustive `match`, dependency injection over monkeypatching in tests
- No `Any` or loosely-typed `dict`; when a function needs to accept something untyped, validate it at the boundary with a Pydantic model or `TypeAdapter`
- API-fragmentation awareness: logic that branches on which API surface (chat completions vs Anthropic Messages vs Responses API) produced or consumes data should route through the shared helpers in `litellm_core_utils/prompt_templates/factory.py` rather than duplicating format-detection per module

Combined with the comment policy (no comments except for genuinely non-obvious business logic, tool-readable markers like lint suppressions, or linked TODOs) and the "don't assume the existing code is correct" instruction, the overall posture is closer to a style-strict internal codebase than a typical fast-moving open source project, despite being MIT-licensed and having tens of thousands of external commits

## 14. Deployment options

The repo supports several deployment paths side by side: a single Docker image (`Dockerfile`, plus `docker/Dockerfile.non_root` and `docker/Dockerfile.database` variants, the latter bundling Prisma), Helm charts (`helm/litellm/`, `helm/litellm-helm/`), Terraform modules (`terraform/litellm/`, `terraform/provider/`), one-click deploy buttons for Render and Railway (referenced in `README.md`), an AWS CloudShell/CloudFormation path from `enterprise/cloudformation_stack/`, and the newer split gateway/backend/UI three-container topology described in sections 6 and 9. `docker-compose.yml` and `docker-compose.hardened.yml` give a local multi-container reference setup (proxy plus Postgres plus Redis)

## 15. Observations for a newcomer

A few things stood out while reading through this that seem worth flagging rather than burying in the sections above:

- The "SDK first" architecture is real, not aspirational: provider bugs, translation bugs, and cost-calculation bugs are almost always fixable and testable entirely within `litellm/llms/<provider>/` and `tests/llm_translation/`, without booting the proxy or a database at all
- The gateway/backend split (`gateway/`, `backend/`) and the Rust rewrite (`litellm-rust/`) both read as mid-flight performance/scale initiatives layered on top of the existing monolith rather than replacements for it; both explicitly avoid modifying the code they wrap or supersede, favoring additive filtering/bridging layers instead
- The 50-workflow CI setup and the ratcheted lint/type/mutation-test budgets suggest the project has been through, or is actively working through, a large-scale code-quality remediation, given how much of `CLAUDE.md` and the CI config is dedicated to preventing regressions on axes (typing strictness, mutation-testing kill rate, comment noise) that most projects this size don't automate at all
- Company-name redaction in commit/PR/issue text (an explicit rule in `CLAUDE.md`) implies the OSS repo is used directly by BerriAI's commercial support process, with customer-specific feature requests routinely landing as generic-sounding OSS commits

## 16. Fit against an existing in-house AWS Bedrock multi-tenant hub

This section captures a follow-up piece of research: how this repository (LiteLLM) compares against, and could be used alongside, an existing in-house project that already provides multi-tenant AWS Bedrock access, and whether adopting it would be worthwhile. Customer names have been generalized rather than used directly, consistent with this repo's own convention (section 13) of not naming customer companies in written material

### 16.1 The existing setup

The in-house hub is a CloudFormation-based system, run from a central "Bedrock Hub" AWS account in `eu-central-1`, that gives each onboarded customer isolated access to Claude models via Bedrock:

- One Bedrock **Application Inference Profile** plus one **cross-account IAM role** per tenant, provisioned as its own CloudFormation stack
- Callers either assume that IAM role directly from their own AWS account (`sts:AssumeRole`, then call `bedrock-runtime` with the assumed credentials), or, optionally, go through an API Gateway + Lambda proxy that takes an `X-Tenant-ID` header
- Budget monitoring via AWS Budgets at 50/80/90/100 percent thresholds, routed through SNS to email; this is deliberately **alert-only**, the project's own documentation records "no hard block" as an explicit architecture decision made because building enforcement was judged not worth the operational effort
- Budget limits live in SSM Parameter Store so they can be changed without a CloudFormation redeploy, though the CloudFormation stack's own parameter also needs updating separately to keep them in sync long-term
- CloudTrail (365-day retention, log file validation) and a CloudWatch dashboard for observability, positioned against ISO 27001 and GDPR requirements, with the region pinned to `eu-central-1` specifically so data doesn't leave the EU
- A real internal work log for onboarding a second customer shows the actual operational cost of this design: seven ordered CloudFormation deploy steps per tenant, template variants that only support a fixed tenant count (a 3-tenant template had to be forked into a 2-tenant version to onboard the second customer without corrupting the first), and budget figures tracked as placeholders in a markdown file pending a real number from a stakeholder

Separately, employees at this company hold individual seat subscriptions to the claude.ai and chatgpt.com web apps. Those are unrelated to the hub: a web chat subscription is not an API, and LiteLLM (like the hub) only governs programmatic API access. Any recommendation below assumes "workflows" refers to applications and integrations calling an LLM API, not people chatting in a browser; that assumption is worth confirming before acting on it

### 16.2 What LiteLLM already covers, mapped to the existing hub

| Hub capability today | LiteLLM equivalent |
|---|---|
| One CloudFormation stack + Inference Profile + IAM role per tenant | A team or virtual key created via the management API or dashboard, no redeploy needed |
| Budget alerts at fixed thresholds, alert-only by design | Per-key/per-team budgets enforced in real time; a request can be hard-blocked the moment it goes over, via `proxy/hooks/max_budget_limiter.py` |
| Manual CLI/CloudFormation commands to add a tenant or change a budget | Self-service admin dashboard for the same actions, no AWS console or CLI access required |
| Bedrock only, Claude models only | Bedrock plus direct Anthropic, OpenAI, and 100+ other providers behind one gateway, with routing/fallback between them |
| Cross-account IAM AssumeRole, or an API Gateway/Lambda HTTP proxy keyed by tenant header | Both patterns are supported: LiteLLM's Bedrock provider has native STS assume-role support (`aws_role_name`, `aws_external_id`, `aws_session_name`, confirmed in `litellm/llms/bedrock/base_aws_llm.py`), so it can call through the hub's *existing* per-tenant IAM roles without rebuilding that part, while also exposing an HTTP/API-key surface for callers that prefer that today |
| CloudTrail plus a CloudWatch dashboard | A Postgres-backed spend/audit log (`LiteLLM_SpendLogs`) plus optional export to Datadog, S3, CloudWatch, and others via `integrations/` |

The overall shape is that the hub is a narrower, AWS-native, serverless version of a meaningful slice of what the LiteLLM proxy does out of the box, purpose-built for one provider. That is not a criticism of the existing work, it already supports live customers; it's the reason the comparison is worth making now rather than earlier

### 16.3 Where adopting LiteLLM would help

The clearest pain point visible in the hub's own operational history is tenant onboarding: it is a multi-step, hand-run CloudFormation process today, and the template already had to be forked once (3-tenant to 2-tenant) to accommodate a second real customer without disturbing the first. That gets worse, not better, as more customers are added. Turning "new customer" into one API call or dashboard action, instead of a new CloudFormation stack and a template edit, is LiteLLM's single biggest structural advantage for this use case

The second clear gap is budget enforcement. The hub's own documentation records skipping a hard spending cap as a deliberate tradeoff against operational effort. LiteLLM ships real-time enforcement already, so this would close a gap the existing design chose to leave open rather than requiring new engineering

The third gap is provider breadth. The hub can only ever serve Bedrock-hosted Claude models, by construction. If a future customer, or an internal workflow, needs GPT models, or needs automatic fallback if Bedrock is throttled, the current design cannot do that without a separate, parallel system. LiteLLM removes that ceiling

### 16.4 Where it would cost something

Running LiteLLM's proxy means running Postgres and Redis continuously, a real piece of infrastructure to provision, patch, and monitor. The current hub is serverless with effectively no idle cost; that property would be given up unless LiteLLM's own hosted proxy offering is used instead of self-hosting

The trust model would also change. AssumeRole, which the hub uses today, means no shared secret ever leaves AWS IAM. LiteLLM's virtual keys are bearer tokens, closer to a conventional API key. The Bedrock leg of a call can still go through the existing IAM roles under the hood (per 16.2), but callers talking to LiteLLM itself would authenticate with a LiteLLM-issued key rather than an assumed AWS role, which is a deliberate tradeoff to evaluate rather than an automatic downgrade or upgrade

Data residency needs conscious re-establishing. The hub's `eu-central-1`-only, no-data-leaves-the-account design is a load-bearing part of its GDPR/ISO 27001 story. LiteLLM can be self-hosted entirely within the EU, including its database, but that guarantee becomes something the deploying team configures and maintains (region selection, and making sure no default logging/callback integration ships prompts or responses to a non-EU SaaS tool), rather than something inherited for free from Bedrock's regional guarantee

Licensing is a smaller consideration: the proxy itself is MIT-licensed and free to self-host. Only SSO/SCIM and a handful of other governance features sit behind the commercial Enterprise package (section 8), and are only relevant if those specific features turn out to be wanted

### 16.5 Recommendation

With only a small number of live tenants on the existing hub today, and that hub currently working, this does not read as a case for an immediate rip-and-replace. The more defensible next step is a scoped, non-production pilot: run a self-hosted LiteLLM proxy against Bedrock only, in a non-prod AWS account, reusing the existing per-tenant IAM roles via LiteLLM's native assume-role support, and compare it directly against the CloudFormation flow on one concrete task, such as onboarding a throwaway test tenant end to end and confirming a hard budget limit actually stops a request. That would produce a real answer on whether the operational savings are worth the new infrastructure, before any live customer's setup is touched

---

*This report reflects the state of the repository as of the investigation date above. Fast-moving areas (Rust migration progress, provider count, workflow list) will drift over time; treat specific counts as a snapshot rather than a guarantee*
