# Chapter 00: Overview and Architecture

This chapter is the orientation point for the rest of the guide. It explains what LiteLLM actually is, the two ways your team can use it, how the pieces fit together, what lives in the database, how a request moves through the system end to end, and roughly how our own AWS deployment maps onto that architecture. Later chapters go deep on configuration, routing, auth, budgets, guardrails, observability, caching, the Admin UI, and advanced endpoints; this one just gives you the map.

Every file path below is a real path in this repository (`C:\dev\litellm`), so you can open any of them and read further.

---

## 1. What LiteLLM is

LiteLLM is an open source **AI gateway** that gives you one OpenAI-compatible interface for calling more than 100 LLM providers (OpenAI, Anthropic, Azure, AWS Bedrock, Google Vertex/Gemini, Cohere, and many more). The project describes itself in `README.md` as:

> Open Source AI Gateway for 100+ LLMs. Self-hosted. Enterprise-ready. Call any LLM in OpenAI format.

Concretely, LiteLLM ships as two things that share the same underlying code:

1. **A Python SDK** (`litellm/` as an importable package) that translates each provider's request/response shape into the OpenAI `chat.completions` format (and a few other OpenAI-shaped formats: embeddings, images, responses, etc.). You call `litellm.completion(model="claude-...", messages=[...])` the same way you'd call `litellm.completion(model="gpt-4o", messages=[...])`, and LiteLLM handles the provider-specific translation underneath.
2. **A standalone Proxy Server** (`litellm/proxy/proxy_server.py`), a FastAPI application that wraps the SDK with everything a shared, multi-team deployment needs: authentication, virtual API keys, budgets, rate limits, routing/fallbacks, logging, guardrails, and an Admin UI. This is what we've deployed to AWS.

The root `ARCHITECTURE.md` puts the relationship between the two very plainly:

```
OpenAI SDK (client)    ──▶  LiteLLM AI Gateway (proxy/)  ──▶  LiteLLM SDK (litellm/)  ──▶  LLM API
Anthropic SDK (client) ──▶  LiteLLM AI Gateway (proxy/)  ──▶  LiteLLM SDK (litellm/)  ──▶  LLM API
Any HTTP client        ──▶  LiteLLM AI Gateway (proxy/)  ──▶  LiteLLM SDK (litellm/)  ──▶  LLM API
```

The Gateway (Proxy) always calls back into the SDK to actually talk to a provider. The SDK never needs the Proxy. That one-directional dependency is the key thing to remember: the Proxy is a superset of the SDK's capability, built for running as a shared service instead of an in-process library.

---

## 2. The two ways to use LiteLLM

### 2.1 Python SDK

Install `litellm` as a library and call it directly in your own Python process:

```python
import litellm

response = litellm.completion(
    model="anthropic/claude-sonnet-4-5",
    messages=[{"role": "user", "content": "hello"}],
)
```

This is defined by `litellm.completion()` at `litellm/main.py:4963` (and its async twin `litellm.acompletion()` at `litellm/main.py:390`). There's no server, no database, no auth layer: your application process imports the library, and every call happens in-process. Cost calculation, retries, and provider-format translation all still happen, but there's nothing to deploy and nothing to administer.

**When to reach for the SDK:** a single application or script that needs multi-provider LLM calls and doesn't need to share access, budgets, or keys across a team. Think: a Python backend service, a batch job, a notebook, or a CLI tool that already has its own auth and doesn't need centralized spend tracking across multiple consumers.

### 2.2 Proxy Server (AI Gateway)

Run LiteLLM as a standalone HTTP service that many clients (internal apps, other teams, CI jobs, other engineers hitting it with `curl` or the OpenAI SDK pointed at a different `base_url`) can all call through one place. This is what our Terraform deployment stands up on AWS.

You start it with the `litellm` CLI (installed by the `litellm[proxy]` package) or by running `litellm/proxy/proxy_cli.py` directly:

```bash
litellm --config /path/to/config.yaml --port 4000

# equivalent, running the script directly:
python litellm/proxy/proxy_cli.py --config litellm/proxy/dev_config.yaml --detailed_debug --reload
```

`proxy_cli.py` is a Click-based CLI (see the `@click.option` decorators starting around `litellm/proxy/proxy_cli.py:660`) that exposes flags such as `--host`, `--port`, `--num_workers`, `--config`, `--detailed_debug`, `--run_gunicorn` / `--run_hypercorn`, `--health`, and `--version`. It loads your YAML config, then hands off to the FastAPI app defined in `litellm/proxy/proxy_server.py`.

**When to reach for the Proxy:** any time more than one caller (multiple engineers, multiple services, multiple teams) needs LLM access, and you want a single point for issuing API keys, enforcing budgets/rate limits, picking between providers or model deployments, and centrally logging spend. This is our deployment model, and the rest of this documentation set assumes the Proxy.

### 2.3 Side by side

| | Python SDK | Proxy Server |
|---|---|---|
| Deployment | None: it's a library import | A standalone FastAPI service you run/deploy (this is what our Terraform stands up) |
| Entry point | `litellm.completion()` / `litellm.acompletion()` (`litellm/main.py`) | `litellm/proxy/proxy_server.py`, started via `litellm --config ...` or `proxy_cli.py` |
| Auth | None built in, your application handles its own | Virtual API keys, JWT/OIDC, RBAC (`litellm/proxy/auth/`) |
| Multi-tenant budgets/limits | No | Yes: keys, teams, users, orgs, and tags are all budgetable (§4.2) |
| Routing across deployments | Possible via the `Router` class used directly | Built in, via the same `Router` (`litellm/router.py`), configured from `model_list` |
| Central spend logging | No | Yes, via `SpendLogs` and the daily rollup tables (§4.2) |
| Admin UI | N/A | Yes (`ui/litellm-dashboard`) |
| Typical caller | Your own process, in-language | Any HTTP client, anywhere, via `Authorization: Bearer sk-...` |

---

## 3. Core architectural components

### 3.1 The Proxy Server (FastAPI app)

`litellm/proxy/proxy_server.py` is a large FastAPI application (the file is roughly 18,700 lines) that instantiates `app = FastAPI(...)` (`litellm/proxy/proxy_server.py:1461`) and registers hundreds of routes: the OpenAI-compatible LLM endpoints (`/v1/chat/completions`, `/v1/embeddings`, `/v1/responses`, etc.), management endpoints (create/update/delete keys, teams, users, budgets), and the Admin UI's own supporting endpoints. For example, `async def chat_completion(...)` at `litellm/proxy/proxy_server.py:10648` is the handler behind `/v1/chat/completions` and `/chat/completions`.

Two module-level globals matter for understanding the file: `premium_user: bool = _license_check.is_premium()` (`litellm/proxy/proxy_server.py:814`) determines whether enterprise-only code paths are unlocked (see §3.5), and `llm_router` holds the single `Router` instance (§3.2) that the whole process shares for picking which deployment answers a given request.

Two related packages worth knowing:

- `litellm/proxy/auth/`: API key validation, JWT/OIDC auth, RBAC checks (own chapter).
- `litellm/proxy/litellm_pre_call_utils.py`: normalizes and enriches the incoming request before it reaches the router. It pulls identifying metadata (user/team/org ids) out of the authenticated key, merges team-level and key-level settings, resolves special headers (session ids, credential headers, cache-control headers), and hands back a `LitellmDataForBackendLLMCall`-shaped payload. This is the "pre-call" stage referenced in §5.

### 3.2 The Router (`litellm/router.py`)

`litellm/router.py` (roughly 14,200 lines) defines the `Router` class (`litellm/router.py:675`), which is the load-balancing and fallback brain of the Proxy. You configure it with a `model_list`: one or more logical model names, each mapped to one or more concrete deployments (a specific provider + credentials + model id). At request time, the Router decides which deployment answers a given logical model name.

The constructor's `routing_strategy` parameter (`litellm/router.py:732`) accepts strategies such as `simple-shuffle`, `least-busy`, `usage-based-routing`, `latency-based-routing`, and `cost-based-routing`; the docstring at `litellm/router.py:785` explains that this is the default for any model not claimed by a named `routing_groups` entry, so different model groups can use different strategies at once. The Router also owns retry/fallback behavior (per-deployment and per-model fallbacks), cooldowns for unhealthy deployments, and (via `litellm/router_strategy/budget_limiter.py`, imported at `litellm/router.py:106`) budget-aware routing. All of the fine detail on configuring `model_list`, fallbacks, and routing strategies is its own chapter; the point here is just: **the Router is the component that turns "call gpt-4o" into "call this specific Azure OpenAI deployment, in this region, with this API key."**

The Router is usable directly from the SDK too (`from litellm import Router`), independent of the Proxy, but in our deployment it's instantiated once, inside the Proxy process, from the `model_list` in our config file. A minimal `model_list` entry looks like this (the configuration chapter covers the full set of fields):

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

Two entries sharing one `model_name` is exactly how you get load balancing and fallback between providers for the same logical model: the Router treats every `litellm_params` block with the same `model_name` as one interchangeable deployment group.

### 3.3 The database layer (Prisma / PostgreSQL)

The Proxy's persistent state (virtual keys, teams, users, budgets, spend history, and a long list of other entities, see §4) lives in PostgreSQL, accessed through a Prisma schema at the repository root: `schema.prisma` (also mirrored at `litellm/proxy/schema.prisma`, which is byte-for-byte identical. It's the same file, just referenced from two places for build/tooling reasons). The `datasource client` block at the top of that file declares `provider = "postgresql"` and reads its connection string from the `DATABASE_URL` environment variable.

The database is optional in the strictest sense (the Proxy can run keyless, config-only, with no persistence), but in any real multi-user deployment, including ours, it's what makes virtual keys, per-team/user budgets, and spend history durable across restarts and shared across multiple Proxy instances. Migrations are managed by Prisma and applied at boot, before the process starts serving traffic (this matters operationally: see the note on migrations in the terraform chapter and in this repo's `CLAUDE.md`, which is why migrations must only ever change schema, never rewrite rows).

### 3.4 Redis (optional cache and cross-instance coordination)

Redis is optional but strongly recommended once you run more than one Proxy replica. Two jobs it does:

- **Caching**: response caching so identical requests can be served without re-calling the provider (its own chapter covers cache configuration in depth).
- **Cross-instance rate limiting and coordination**: when multiple Proxy workers or replicas are running, which is our case (see §6), each one needs a shared view of "how many requests has this key/user/team made in the current window" for rate limits and budgets to be enforced correctly. Redis is that shared state. Without it, each replica would only know about its own local traffic, undercounting limits.

Our deployment provisions Redis via `terraform/litellm/aws/redis.tf`, using an ElastiCache **replication group** (not the single-node `aws_elasticache_cluster` resource) specifically so it can run as a Redis 7.1 cluster with automatic failover, both at-rest and in-transit encryption enabled, connected over `rediss://` (TLS). Caching and rate-limiting configuration are covered in their own chapters.

### 3.5 The Admin UI (`ui/litellm-dashboard`)

The Admin UI is a separate Next.js application under `ui/litellm-dashboard` (see its `package.json`, which defines `next dev` / `next build` / `next start` scripts). It's the web console for creating and managing virtual keys, teams, users, budgets, and guardrails, and for viewing spend and usage dashboards: the visual counterpart to everything you could otherwise do via the Proxy's management API.

In a stock, single-service deployment, the Proxy serves the UI's built static assets itself: `litellm/proxy/proxy_server.py` mounts `StaticFiles` at `/ui` (see `app.mount("/ui", StaticFiles(directory=ui_path, html=True), name="ui")` around `litellm/proxy/proxy_server.py:2079`). Our deployment instead runs the UI as its own ECS service behind the same load balancer (see §6). Same code, just split out for independent scaling/deployment rather than bundled into the same process as the LLM traffic.

The Admin UI gets its own chapter. This section is just here to place it on the map.

### 3.6 The `enterprise/` folder: OSS vs. licensed features

Everything under `litellm/` is open source (the base MIT-style OSS license covers the SDK and the core Proxy). The `enterprise/` directory is different: `enterprise/README.md` states plainly that "Code in this folder is licensed under a commercial license" and that these features are "covered under the LiteLLM Enterprise contract."

The actual installable package lives at `enterprise/litellm_enterprise/`, with subpackages such as:

| Path | What it adds |
|---|---|
| `enterprise/litellm_enterprise/proxy/auth/custom_sso_handler.py` | Enterprise SSO handling |
| `enterprise/litellm_enterprise/proxy/management_endpoints/` | Extra management endpoints (internal users, keys, projects) beyond the OSS set |
| `enterprise/litellm_enterprise/proxy/audit_logging_endpoints.py` | Audit log retrieval endpoints |
| `enterprise/litellm_enterprise/proxy/vector_stores/` | Managed vector store endpoints |
| `enterprise/litellm_enterprise/proxy/hooks/managed_files.py`, `managed_vector_stores.py` | Hooks for managed file/vector-store handling |
| `enterprise/litellm_enterprise/enterprise_callbacks/` | Enterprise logging/guardrail integrations (e.g. `llm_guard.py`, `llama_guard.py`, `secret_detection.py`) |

Whether these enterprise code paths actually activate at runtime is gated by a license check: `litellm/proxy/proxy_server.py:814` sets `premium_user: bool = _license_check.is_premium()` at import time, and that flag (along with `premium_user_data`, the parsed license payload) is checked throughout the codebase before enabling a licensed feature. Our Terraform stores that license key in AWS Secrets Manager (`aws_secretsmanager_secret.license` in `terraform/litellm/aws/secrets.tf`) and injects it into the Proxy's environment, alongside the master key and UI password secrets.

The practical rule of thumb: if a feature's code lives under `enterprise/`, it requires a valid license to actually turn on; if it lives under `litellm/`, it's available in the open-source build. Later chapters will call out specifically which settings are enterprise-gated where it matters (SSO, some guardrail integrations, some audit/compliance features).

---

## 4. The database schema, in plain language

`schema.prisma` defines around 70 Prisma models. You don't need to memorize all of them, but understanding the main ones gives you a mental model for "where does X live" whenever a later chapter says "this is stored in the database." Every table name is prefixed `LiteLLM_`; the prefix is dropped below for readability.

### 4.1 Identity and access: who can call the gateway

| Table | Real-world concept |
|---|---|
| `VerificationToken` | A **virtual API key**. This is what a caller actually authenticates with (`sk-...`). Holds spend, budget, rate limits (`tpm_limit`/`rpm_limit`), which models it can call, which team/user/org it belongs to, and key rotation state. This is the single most important table in the whole schema: almost every other entity (budgets, teams, spend logs) ultimately traces back to a key. |
| `UserTable` | An internal user (a person or service identity), their role (`user_role`), their own budget/rate limits, and which team(s) they belong to. |
| `TeamTable` | A group of users that share models, a budget, and rate limits: "assign prod keys to groups, not individuals," as the schema comment puts it. Teams belong to an organization. |
| `OrganizationTable` | The top-level grouping above teams, for multi-tenant setups where several business units or customers share one Proxy deployment. |
| `ProjectTable` | Sits between teams and keys for finer-grained use-case scoping (its own budget, models, and spend, under a team). |
| `EndUserTable` | Tracks a *customer's end user*: someone downstream of your own application on whose behalf the key is being used. Used for per-end-user budget and region enforcement, separate from the internal `UserTable`. |
| `InvitationLink` | Invite links admins send so a person can self-onboard as a `UserTable` row. |
| `OrganizationMembership` / `TeamMembership` | Join tables tracking a user's role and per-scope spend/budget *within* a specific org or team (a user can be in many teams, each with different limits). |

### 4.2 Budgets, spend, and rate limits

| Table | Real-world concept |
|---|---|
| `BudgetTable` | A reusable budget definition (max/soft budget, TPM/RPM limits, reset schedule) that can be attached to an org, project, key, end user, tag, or team membership. |
| `SpendLogs` | One row per LLM request: tokens, cost, model, latency, which key/team/org/end-user made it, and the raw request/response payload. This is the ground-truth audit log the Admin UI's usage views and cost dashboards are built from. |
| `DailyUserSpend`, `DailyTeamSpend`, `DailyOrganizationSpend`, `DailyEndUserSpend`, `DailyAgentSpend`, `DailyTagSpend` | Pre-aggregated daily rollups (per user/team/org/end-user/agent/tag, further broken down by model and API key) so usage dashboards don't have to scan raw `SpendLogs` for every query. |
| `BudgetWindowSpend` | Tracks spend within a specific rolling budget window per entity, used for budget enforcement rather than reporting. |
| `TagTable` | Lets you budget/track spend by request tag (a free-form label attached to a request) rather than only by who made it. |
| `ModelAccessGroupBudgetTable` | Budget/spend for a named "model access group": a way to budget across a set of models rather than a single one. |

### 4.3 Models, credentials, and routing metadata

| Table | Real-world concept |
|---|---|
| `ProxyModelTable` | A model entry configured on the Proxy (its `litellm_params`, i.e. provider + deployment config). This is the database-backed equivalent of an entry in your `model_list` config, letting models be added/edited via the Admin UI or API instead of only via the YAML file. |
| `CredentialsTable` | Named, reusable provider credentials (so multiple models can reference one stored credential instead of repeating API keys). |
| `ModelTable` | Team-level model aliasing. |
| `Config` | Stores the proxy's `config.yaml` content in the database itself, so config changes made through the API/UI can be persisted and reloaded. |
| `HealthCheckTable` | Results of periodic health checks against configured model deployments. |

### 4.4 Guardrails, policies, and tool governance

| Table | Real-world concept |
|---|---|
| `GuardrailsTable` | A configured guardrail (PII detection, content moderation, prompt injection detection, etc.). Its own chapter covers guardrails configuration in depth. |
| `PolicyTable` / `PolicyAttachmentTable` | Versioned "policies" that bundle guardrails together and attach them to a scope (a team, key pattern, model, or tag). |
| `DailyGuardrailMetrics`, `DailyGuardrailUsageUnits`, `DailyPolicyMetrics` | Usage/cost rollups for guardrail and policy evaluation, mirroring the spend-rollup pattern in §4.2. |
| `ToolTable` | A registry of tools observed being called through the gateway (e.g. via MCP), with per-tool trust policy (`input_policy`/`output_policy`) governing whether that tool's input/output is trusted by default. |
| `AccessGroupTable` | Unified access groups: named bundles of permissions that can be granted to keys/teams/users. |

### 4.5 MCP, agents, files, and other managed resources

| Table | Real-world concept |
|---|---|
| `MCPServerTable`, `MCPToolsetTable`, `MCPUserCredentials`, `MCPUserEnvVars` | Configuration for Model Context Protocol (MCP) servers the gateway can proxy tool calls to, including per-user credentials/env vars for "bring your own key" MCP servers. |
| `AgentsTable` | Registered agents (as in, agent-to-agent/agent-card style entities) with their own budget and rate limits, similar in shape to a key or team. |
| `ManagedFileTable`, `ManagedObjectTable`, `ManagedVectorStoreTable`/`ManagedVectorStoresTable` | Unified tracking for files, batch/fine-tuning jobs, and vector stores that get created *through* the gateway and mapped across one or more underlying provider accounts. |
| `SkillsTable` | LiteLLM-managed "skills" (packaged instructions), including uploaded skill files. |
| `WorkflowRun`, `WorkflowEvent`, `WorkflowMessage` | State for the gateway's workflow-execution feature. |

### 4.6 Operational / audit tables

| Table | Real-world concept |
|---|---|
| `AuditLog` | Generic before/after change tracking for admin actions (key/team/user edits): who changed what. |
| `DeletedTeamTable`, `DeletedVerificationToken` | Historical snapshots preserved when a team or key is deleted, so spend history survives deletion. |
| `DeprecatedVerificationToken` | Old keys kept alive for a grace period during key rotation. |
| `ProxyWorkerHeartbeat` | One row per live Proxy worker process, upserted on a heartbeat, so the system (and the Admin UI) can tell how many workers are sharing one database. This is used to know whether Redis is actually needed for correct rate limiting in a given deployment. |
| `CronJob` | Leader-election state so only one pod runs a given scheduled job at a time. |
| `SSOConfig`, `SSOIdentityAssertion` | SSO configuration and per-user captured identity assertions from SSO login. |

The exact meaning of specific fields on the key/team/budget tables (rate limits, budget durations, allowed models, etc.) is covered in the auth and budgets chapters; this section is meant to help you recognize a table name in a log line or an Admin UI screen and know roughly what real-world thing it represents.

---

## 5. How a request flows through the system

This is deliberately conceptual. The routing, auth, and guardrail chapters go deep on each stage. At a high level, a `POST /v1/chat/completions` request travels through these stages:

1. **Client sends the request** to the Proxy, with an `Authorization: Bearer sk-...` header carrying a virtual key.
2. **Authentication** (`litellm/proxy/auth/user_api_key_auth.py`, wired into the route via FastAPI's `Depends(user_api_key_auth)`; see the signature of `chat_completion` at `litellm/proxy/proxy_server.py:10648`) resolves that key against the `VerificationToken` table (cached in Redis/in-memory to avoid a DB hit on every request), and returns a `UserAPIKeyAuth` object carrying the key's user, team, org, budget, and allowed-model info. An invalid, expired, or budget-exhausted key is rejected here, before anything else happens.
3. **Request normalization** happens in `litellm/proxy/litellm_pre_call_utils.py`: the caller's identifying metadata (user/team/org id) is stamped onto the request, team- and key-level settings (allowed models, extra headers, callback config) are merged in, and special headers (session id, cache-control, credential headers) are parsed out.
4. **Pre-call hooks and guardrails** run next: rate limiting (parallel request limits, TPM/RPM limits), budget checks, and any configured guardrails (PII detection, prompt injection scanning, policy enforcement). These are implemented as hooks registered on the shared `ProxyLogging` object (`class ProxyLogging` in `litellm/proxy/utils.py`, whose `pre_call_hook()` methods fire before the LLM call). A hook can block the request outright (budget exceeded, blocked content) before any provider is ever called.
5. **The Router picks a deployment.** The logical model name in the request (e.g. `"gpt-4o"`) is resolved by the shared `Router` instance (`litellm/router.py`) against the configured `model_list`, using whatever routing strategy and fallback rules apply to that model group.
6. **The SDK calls the provider.** The Proxy calls back into `litellm.acompletion()` (`litellm/main.py`), which transforms the request into the target provider's wire format, makes the HTTP call, and transforms the response back into the OpenAI-compatible shape.
7. **Cost is calculated and the response is decorated.** Token counts and per-token pricing produce a cost figure attached to the response's hidden params (surfaced to the caller as the `x-litellm-response-cost` header).
8. **Post-call logging and spend tracking** run asynchronously: the request/response is written to `SpendLogs`, daily rollup tables are updated, and any configured logging integrations (observability chapter) receive the event. This happens after the response is on its way back to the client, so logging latency doesn't add to the caller's response time.
9. **The client receives the OpenAI-shaped response**, with LiteLLM-specific headers layered on (cost, which deployment answered, etc.), indistinguishable in shape from a response it would have gotten from a raw OpenAI API call.

The root `ARCHITECTURE.md` has a sequence diagram covering this same flow with more implementation detail (specific handler/transform classes per stage) if you want the fully-detailed version.

---

## 6. Our deployment's shape, in brief

Our Terraform (`terraform/litellm/aws/`) does not run the Proxy as one monolithic service. It splits the same underlying FastAPI application into three independently scaled ECS Fargate services behind one Application Load Balancer:

- A **gateway** service (`gateway/main.py`, port 4000) that imports the full app from `litellm.proxy.proxy_server` and, at startup, trims its route table down to just the LLM data-plane surface (chat completions, embeddings, and so on; see the allowlist in `gateway/routes/allowlist.py`) so it can scale independently based on inference traffic.
- A **backend** service (`backend/main.py`, port 4001) running the same app with the complementary route set: management and admin endpoints, so control-plane traffic (creating keys, editing teams) doesn't compete with LLM traffic for capacity.
- A **ui** service serving the Admin UI, rather than the Proxy serving `/ui` itself as it does in a single-process deployment.

Persistence is an Aurora PostgreSQL cluster (`aws_rds_cluster` in `terraform/litellm/aws/rds.tf`), provisioned with IAM database authentication so the ECS tasks connect using IAM-signed tokens instead of a stored password. Redis is an ElastiCache replication group (`terraform/litellm/aws/redis.tf`) with TLS and at-rest encryption on. The proxy config file, master key, license key, and UI password are kept out of the container images: the config lives in S3 (`aws_s3_object.proxy_config` in `terraform/litellm/aws/s3.tf`) and the secrets live in AWS Secrets Manager (`terraform/litellm/aws/secrets.tf`).

The Terraform-specific chapter covers this in full depth; this is only here so the architecture above doesn't feel abstract relative to what's actually running.

---

## 7. Key files at a glance

A quick index for orienting yourself in the codebase, gathered from everything cited above:

| File / directory | What it is |
|---|---|
| `litellm/main.py` | The SDK entry points: `completion()`, `acompletion()`, and friends |
| `litellm/proxy/proxy_server.py` | The Proxy's FastAPI app: `app = FastAPI(...)`, every LLM and management route |
| `litellm/proxy/proxy_cli.py` | The `litellm` CLI (Click) that boots the Proxy from a config file |
| `litellm/proxy/litellm_pre_call_utils.py` | Request normalization/enrichment before the Router runs |
| `litellm/proxy/utils.py` | `ProxyLogging`, home of the pre-call/post-call hook machinery |
| `litellm/proxy/auth/` | Key validation, JWT/OIDC, RBAC |
| `litellm/router.py` | The `Router` class: load balancing, fallbacks, cooldowns |
| `litellm/router_strategy/` | Individual routing strategy implementations (least-busy, budget-limited, etc.) |
| `schema.prisma` (= `litellm/proxy/schema.prisma`) | The full database schema |
| `ui/litellm-dashboard/` | The Next.js Admin UI |
| `enterprise/litellm_enterprise/` | Commercially-licensed features, gated by `premium_user` |
| `gateway/main.py`, `backend/main.py` | Our deployment's split of the Proxy app into data-plane / control-plane services |
| `terraform/litellm/aws/` | This team's AWS infrastructure-as-code for all of the above |
| `ARCHITECTURE.md` | Upstream's own contributor-facing architecture notes, with a detailed sequence diagram |

---

## 8. Where to go next

- **Configuration**: the `config.yaml` schema, `model_list`, `general_settings`, `router_settings`, and environment variables.
- **Routing**: a deep dive on `litellm/router.py`, covering routing strategies, fallbacks, cooldowns, and retries.
- **Authentication**: virtual keys, JWT/OIDC auth, RBAC, SSO.
- **Budgets and rate limits**: how budgets, TPM/RPM limits, and the tables in §4.2 interact.
- **Guardrails**: configuring the tables and policies in §4.4.
- **Observability**: logging integrations, `SpendLogs`, callbacks.
- **Caching**: Redis-backed response caching.
- **Admin UI**: walking the actual screens in `ui/litellm-dashboard`.
- **Advanced endpoints**: files, batches, vector stores, MCP, agents (§4.5).
