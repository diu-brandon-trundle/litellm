# 04 - Spend, Budgets, and Rate Limiting

LiteLLM prices every request against a static cost table, records the result in Postgres, and can refuse a request outright once a configured limit is crossed. This chapter covers how the dollar figure is calculated, everywhere a budget or rate limit can be attached, what happens when one is hit, and how that data resurfaces for reporting.

## How LiteLLM calculates the cost of a request

Every model LiteLLM knows how to price lives in `model_prices_and_context_window.json` at the repo root. Each entry is keyed by model name and carries fields such as `input_cost_per_token`, `output_cost_per_token`, `litellm_provider`, `max_input_tokens`, and mode-specific fields (cache read/write pricing, reasoning-token pricing, per-query search cost, and so on). The `sample_spec` entry at the top of the file documents every field the schema supports; every other entry is a real model row.

The core pricing function is `litellm.cost_calculator.cost_per_token()` (`litellm/cost_calculator.py:312`). Given a model name, a token usage breakdown, and (for some providers) prompt/completion character counts, it looks up the model's row in the cost map and returns `(prompt_cost, completion_cost)` in USD. Token counts themselves come from the `usage` object the provider's own API response returns (`prompt_tokens`, `completion_tokens`, plus provider-specific fields like Anthropic's `cache_read_input_tokens`/`cache_creation_input_tokens`, or OpenAI's `prompt_tokens_details.cached_tokens`). `cost_per_token` normalizes these provider-specific usage shapes onto one internal representation before pricing, so prompt-caching discounts are reflected in the final cost regardless of which provider served the request. `litellm.completion_cost()` (`litellm/cost_calculator.py:1185`) wraps this for a full response object and is what most of the codebase calls to get a single total-cost figure; several providers (Bedrock, Vertex, Azure, Anthropic, xAI, etc.) plug in their own `cost_calculator.py` under `litellm/llms/<provider>/` for pricing quirks the generic path doesn't cover (character-based billing, per-session costs, etc.), all ultimately resolving pricing from the same `model_prices_and_context_window.json` map.

If a model isn't in the cost map and no custom pricing was configured, cost calculation raises rather than silently returning zero, pointing you at the file to add pricing for custom or newly released models.

## What can carry a budget

A "budget" in LiteLLM is a `max_budget` (a dollar ceiling) plus a `budget_duration` (a reset window) and, optionally, a `soft_budget` (a warning threshold below the hard ceiling). Budgets can be attached at several levels, each backed by its own table in `schema.prisma`:

| Entity | Table | Notes |
|---|---|---|
| Virtual key | `LiteLLM_VerificationToken` | `max_budget`, `soft_budget`, `budget_duration`, `budget_reset_at`, `model_max_budget` (per-model caps within the key), `budget_limits` (multiple concurrent budget windows via `budget_id` -> `LiteLLM_BudgetTable`) |
| User | `LiteLLM_UserTable` | Same shape as keys, scoped to `user_id` |
| Team | `LiteLLM_TeamTable` | Same shape, plus `budget_limits` per-model team budgets |
| Team member | `LiteLLM_TeamMembership` | A per-user budget inside one team, distinct from the team's own budget |
| Organization | `LiteLLM_OrganizationTable` | References a shared `LiteLLM_BudgetTable` row via `budget_id` |
| Project | `LiteLLM_ProjectTable` | Sits between team and keys, its own `budget_id` |
| End user (`user` field on a request) | `LiteLLM_EndUserTable` | For per-customer/per-end-user attribution behind one key |
| Tag | `LiteLLM_TagTable` | Free-form tags attached to a request, see below |
| Model access group | `LiteLLM_ModelAccessGroupBudgetTable` | A shared budget across a named group of models |
| Agent | `LiteLLM_AgentsTable` | `spend`, `tpm_limit`, `rpm_limit` directly on the row |

The shared `LiteLLM_BudgetTable` (`schema.prisma:13`) is the canonical budget record: `max_budget`, `soft_budget`, `max_parallel_requests`, `tpm_limit`, `rpm_limit`, `model_max_budget`, `budget_duration`, `budget_reset_at`. Organizations, projects, keys, end users, tags, and model access groups all point at a row in this table through a `budget_id` foreign key, so the same budget can be shared across multiple entities (e.g. several keys pointing at one organization-wide budget).

On the request/response side, `litellm/proxy/_types.py` defines the Pydantic models used by the management API. `GenerateRequestBase` (`_types.py:1134`), the shared base for key and user create/update requests, carries `max_budget`, `budget_duration`, `budget_limits` (a list of `BudgetLimitEntry`, `litellm/models/team.py:45`: each entry is an independent `budget_duration` + `max_budget` + `reset_at`, letting one key enforce, say, both a daily and a monthly cap), `model_max_budget`, `tpm_limit`, and `rpm_limit`. `GenerateKeyRequest` (`_types.py:1219`) adds `soft_budget` on top. `TagNewRequest`/`TagUpdateRequest` (`litellm/types/tag_management.py`) carry the same `max_budget`/`soft_budget`/`tpm_limit`/`rpm_limit`/`budget_duration` fields for tag budgets.

### What happens when a budget is exceeded

Budget enforcement happens during request auth, in `litellm/proxy/auth/auth_checks.py`. There is a dedicated check function per entity: `_virtual_key_max_budget_check`, `_user_max_budget_check` (inlined in `user_api_key_auth.py`), `_team_max_budget_check`, `_project_max_budget_check`, `_organization_max_budget_check`, `_tag_max_budget_check`, `_model_access_group_max_budget_check`, `_check_team_member_budget`, `_check_end_user_budget`, plus `_virtual_key_multi_budget_check`/`_team_multi_budget_check` for the multi-window `budget_limits` case. Each one compares current `spend` against `max_budget` and, once spend reaches (or in most cases exceeds) the limit, raises `litellm.BudgetExceededError` (`litellm/exceptions.py:963`), which carries `current_cost`, `max_budget`, `status_code = 429`, and which entity/id tripped it.

`auth_exception_handler.py` converts that exception into the `ProxyException` the client actually sees: HTTP 429, with `type: "budget_exceeded"` and a message like `"Budget has been exceeded! Key=... Current cost: X, Max budget: Y"`. There is also a global proxy-wide budget (`litellm.max_budget` in `config.yaml`, enforced by `_global_proxy_budget_check`) that blocks every request once total proxy spend crosses it, and a special end-of-grace-period path (`throttle_on_budget_exceeded`, `litellm/proxy/auth/budget_throttle.py`) that, when opted into per key and a global `budget_exceeded_throttle_percentage` is configured, degrades an over-budget key to a reduced TPM/RPM rate instead of blocking it outright, useful if you'd rather slow a team down than cut it off entirely. Without that opt-in, over-budget is a hard block.

### Budget duration and reset

`budget_duration` accepts short duration strings (`"30s"`, `"1h"`, `"7d"`, `"1mo"`) parsed by `litellm/litellm_core_utils/duration_parser.py`, plus the aliases `"daily"`, `"weekly"`, `"monthly"`, `"hourly"`. `duration_in_seconds()` converts that string to a TTL; `get_next_standardized_reset_time()` computes the next aligned reset instant (daily resets land at midnight in the configured timezone, weekly resets land on Monday, monthly resets land on the 1st, and so on) and is used to stamp `budget_reset_at` on the row. A background job (`litellm/proxy/common_utils/reset_budget_job.py`) periodically scans every budget-bearing table for rows whose `budget_reset_at` has passed, zeroes their `spend`, and recomputes the next `budget_reset_at`. This runs proxy-side on a lock (via `PodLockManager`) so only one pod does the reset in a multi-instance deployment.

### Soft budgets: warning, not a block

`soft_budget` never blocks a request. `_virtual_key_soft_budget_check` and the equivalent team check only compare `spend >= soft_budget` and, if crossed, fire an async `budget_alerts(type="soft_budget", ...)` call: a notification, with the request still served. Only `max_budget` produces a hard 429. There is a separate, closer-to-the-edge check, `_virtual_key_max_budget_alert_check`, which sends an early warning (default at 80% of `max_budget`, configurable) before the hard limit is actually reached, and a second alert right at the threshold. These are alerting only, layered before the model max-budget block, not additional enforcement.

## Rate limiting: RPM and TPM

Separate from dollar budgets, LiteLLM enforces requests-per-minute (RPM) and tokens-per-minute (TPM) ceilings. These fields exist on the same tables as budgets: `tpm_limit`/`rpm_limit` on `LiteLLM_VerificationToken`, `LiteLLM_UserTable`, `LiteLLM_TeamTable`, `LiteLLM_BudgetTable`, and `LiteLLM_AgentsTable`, plus `max_parallel_requests` for concurrent in-flight request caps. Granularity goes further than the top-level fields suggest:

- **Key level**: `tpm_limit` / `rpm_limit` / `max_parallel_requests` on the key itself.
- **Per-model, per-key**: `model_rpm_limit` / `model_tpm_limit` (dict of model name -> limit) on a team, and `model_max_budget` for per-model dollar caps.
- **Tag level**: `tag_rpm_limit` (dict of tag -> RPM limit) on a key.
- **MCP level**: `mcp_rpm_limit` for MCP tool calls specifically.
- **User / team / organization / end-user / model-access-group**: the same `tpm_limit`/`rpm_limit` shape as keys.

Enforcement lives in `litellm/proxy/hooks/parallel_request_limiter.py` (the long-standing implementation) and a newer `parallel_request_limiter_v3.py` (explicitly marked in its own docstring as "currently in development and not yet ready for production", worth knowing before relying on it). Both are `CustomLogger` proxy hooks that run a pre-call check across every configured dimension (key, per-model-per-key, user, team, end user) and raise a 429 the moment any one of them is hit, using a class of error (`ProxyRateLimitError`, in `litellm/proxy/common_utils/proxy_rate_limit_error.py`) that is simultaneously a `RateLimitError` and an `HTTPException`, carrying `retry-after` and `rate_limit_type` (`"requests"`, `"tokens"`, or `"max_parallel_requests"`) on the response so a caller can distinguish an RPM hit from a TPM hit from a concurrency hit.

### In-memory vs Redis: why this matters for a multi-instance AWS deployment

Rate limit counters live in a `DualCache` (`litellm/caching/dual_cache.py`): an in-process dict backed, optionally, by a shared Redis cache. `DualCache` always writes to the local in-memory cache and, only if a `redis_cache` was configured, mirrors reads and writes to Redis. If you run more than one proxy instance behind a load balancer (a normal shape for the AWS Terraform deployment this team is running) **and you have not configured Redis**, each instance keeps its own independent RPM/TPM counters: a key configured for 100 RPM could see close to `100 * N` requests per minute across `N` instances before any single instance's local counter trips. Configuring `redis_host`/`redis_port`/`redis_password` (or a full `redis_url`) under `litellm_settings` (or `router_settings`) is what makes the counters shared and accurate across instances; this is also what the v3 rate limiter's Lua scripts (`BATCH_RATE_LIMITER_SCRIPT`, `CHECK_AND_INCREMENT_BY_N_SCRIPT`) are built around, doing the check-and-increment atomically in Redis to avoid race conditions between concurrent requests hitting different pods.

## Spend logs

Every completed (or failed, in some cases) LLM call is written as a row in `LiteLLM_SpendLogs` (`schema.prisma:628`). Notable columns:

- `spend`: the calculated dollar cost for this specific call
- `total_tokens` / `prompt_tokens` / `completion_tokens`
- `model`, `model_id`, `model_group`, `custom_llm_provider`, `api_base`
- `api_key`: the **hashed** key token, not the raw virtual key
- `user`, `team_id`, `organization_id`, `end_user`: the attribution chain for the call
- `request_tags`: JSON array of tags attached to the request
- `startTime` / `endTime` / `request_duration_ms` / `completionStartTime` (time to first token, for streaming)
- `cache_hit` / `cache_key`
- `metadata` (JSON, includes `project_id`), `messages`, `response` (raw payloads, useful for debugging but consider this when thinking about what's retained)
- `status`, `requester_ip_address`, `session_id`, `agent_id`

The row is assembled by `get_logging_payload()` in `litellm/proxy/spend_tracking/spend_tracking_utils.py:334`, which pulls token usage off the provider's response object (or a `StandardLoggingPayload` when one was already built earlier in the logging pipeline), resolves cost via the same cost-calculator path described above, and redacts the API key before it's persisted. A companion `LiteLLM_BudgetWindowSpend` table (`schema.prisma:669`) tracks rolling spend per entity per budget window, which is what the multi-window `budget_limits` checks and the reset job read against, separate from the full per-request log.

This table is what backs the Admin UI's Usage page (per-key, per-team, per-model spend charts and top-consumers views), covered in the Admin UI chapter of this guide, not repeated here.

## Tag-based spend tracking

A request can carry one or more free-form tags via `metadata.tags` in the request body; a key or team can also have default tags merged in automatically. Each unique tag can optionally be registered against a budget through the `/tag/new` and `/tag/update` management endpoints (`litellm/proxy/management_endpoints/tag_management_endpoints.py`), which creates or updates a row in `LiteLLM_TagTable` (`schema.prisma:606`) with its own `spend`, `budget_id` (pointing at a shared `LiteLLM_BudgetTable` row), and even a scoped list of `models` the tag is allowed to use. This is the mechanism for attributing and capping spend by project or cost-center label without creating a separate key or team for every one: tag a request `metadata: {"tags": ["project-atlas"]}`, and `LiteLLM_SpendLogs.request_tags` plus the tag's own budget/spend counters track it. `_tag_max_budget_check` in `auth_checks.py` enforces the tag's `max_budget` the same way as every other entity, raising `BudgetExceededError` per over-budget tag matched on the request.

## Budget alerts

Crossing a soft budget, an early-warning threshold on a hard budget, or an actual `max_budget` triggers `ProxyLogging.budget_alerts()` (`litellm/proxy/utils.py:2541`), which fans out to whichever alerting backends are configured (Slack via `litellm.integrations.SlackAlerting.slack_alerting.SlackAlerting`, or email). `litellm/integrations/SlackAlerting/budget_alert_types.py` defines one alert-type class per entity (`ProxyBudgetAlert`, `SoftBudgetAlert`, `UserBudgetAlert`, `TeamBudgetAlert`, `OrganizationBudgetAlert`, `TokenBudgetAlert`, `ProjectedLimitExceededAlert`, `ProjectBudgetAlert`), each supplying the human-readable event message and the cache key used to dedupe repeated alerts for the same entity. Configuring the webhook URL, Slack channel, and which alert types are active is covered in this guide's observability/alerting chapter; this chapter only notes that budget crossings are one of the event sources that chapter's alerting pipeline handles.
