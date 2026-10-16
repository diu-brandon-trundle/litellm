# Model Management and Routing

This chapter covers the `Router` class: the component that decides which underlying model deployment actually
serves a request, how it spreads load across deployments, how it reacts to failures, and how it fails over
between models. Everything here is grounded in `litellm/router.py` (about 14,000 lines) plus the strategy
implementations under `litellm/router_strategy/` and the supporting utilities in `litellm/router_utils/`.

On the proxy, every setting described here is configured under the `router_settings` key in `config.yaml`. The
proxy parses that block by taking each key and, if it matches a real constructor argument of `Router.__init__`,
passing it straight through (`litellm/proxy/proxy_server.py`, around line 5861). Unknown keys are logged as a
warning and ignored, so a typo in `router_settings` fails silently rather than erroring, worth remembering when
a setting does not seem to take effect.

## What a model group is

A "model group" is simply every entry in `model_list` that shares the same `model_name`. The `model_name` is an
alias you invent, it does not have to match the real provider model string. The real target lives in
`litellm_params.model`, in provider/model form (e.g. `azure/my-gpt4-deployment`, `bedrock/us.anthropic.claude-sonnet-4-5-...`).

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

Both entries above belong to the `gpt-4o` model group. A client that calls `model=gpt-4o` does not pick a
deployment directly, the router does, applying whatever load balancing strategy is configured. This is the
mechanism you use to:

- spread traffic across multiple API keys or quota pools for the same model
- spread traffic across regions or cloud accounts for redundancy
- mix providers behind one logical name (e.g. an OpenAI key and an Azure deployment both serving as "gpt-4o")

Internally, `Router.set_model_list` builds `model_name_to_deployment_indices`, a `dict[str, list[int]]` mapping
each `model_name` to the indices of its deployments in `self.model_list`, so any lookup by group name is O(1)
rather than a scan (`litellm/router.py` line 925).

### Model group aliasing

`model_group_alias` (a `Router.__init__` argument, also settable via `router_settings.model_group_alias` in
config) rewrites one model name to another before routing. `resolve_model_group_alias`
(`litellm/router_utils/common_utils.py`) accepts two shapes:

```yaml
router_settings:
  model_group_alias:
    gpt-4: gpt-4o                                   # plain string form
    legacy-model: {model: gpt-4o, hidden: true}     # item form
```

A request for `model=gpt-4` is transparently routed to the `gpt-4o` group. The `hidden: true` flag
(`RouterModelGroupAliasItem` in `litellm/types/router.py` line 860) only affects whether the alias is listed by
`Router.get_model_list`, it does not change routing behavior, use it to keep an old model name working for
existing client code without advertising it as a first-class option.

## Load balancing strategies

The strategy is set with `routing_strategy` (default `"simple-shuffle"`). Valid values, from the `Literal` in
`Router.__init__` (`litellm/router.py` lines 732-740):

| `routing_strategy` value | Implementation | What it optimizes for |
|---|---|---|
| `simple-shuffle` (default) | `litellm/router_strategy/simple_shuffle.py` | Even distribution, or weighted by a static hint |
| `least-busy` | `litellm/router_strategy/least_busy.py` | Fewest requests currently in flight |
| `latency-based-routing` | `litellm/router_strategy/lowest_latency.py` | Lowest observed response latency |
| `usage-based-routing` / `usage-based-routing-v2` | `litellm/router_strategy/lowest_tpm_rpm.py`, `lowest_tpm_rpm_v2.py` | Staying under configured TPM/RPM limits |
| `cost-based-routing` | `litellm/router_strategy/lowest_cost.py` | Lowest $/token deployment |

### simple-shuffle

`simple_shuffle()` (`litellm/router_strategy/simple_shuffle.py`) is a plain random pick among healthy
deployments, unless a deployment in the group sets `weight`, `rpm`, or `tpm` in `litellm_params`, in which case
it does a weighted random pick using whichever of those three fields is present (checked in that order). If a
metric's weights sum to zero for every candidate it falls through to the next metric, and if none apply it falls
back to a uniform `random.choice`. This is the right default when deployments are roughly interchangeable and
you just want traffic spread out, optionally in a fixed ratio (e.g. 80/20 between a primary and backup region
via `weight`).

### least-busy

`LeastBusyLoggingHandler` (`litellm/router_strategy/least_busy.py`) tracks an in-flight request counter per
deployment (`{model_group}_request_count:{deployment_id}`), incremented in `log_pre_api_call` and decremented on
both success and failure. It picks whichever deployment currently has the fewest in-flight calls, reading from
Redis when configured (shared across all proxy workers) and falling back to the local in-memory count if Redis
is unreachable. Prefer this over `simple-shuffle` when request durations vary a lot (e.g. long completions mixed
with short ones), where a purely random pick can pile several slow requests onto one deployment.

### latency-based-routing

`lowest_latency.py` maintains a rolling window of the last `max_latency_list_size` (default 10) latency samples
per deployment, with a default TTL of 1 hour (`RoutingArgs.ttl`), and, for streaming, uses time-to-first-token
rather than total duration. It routes to whichever deployment has the lowest average recorded latency, with a
configurable `lowest_latency_buffer` tolerance. Tune the window via `routing_strategy_args`:

```yaml
router_settings:
  routing_strategy: latency-based-routing
  routing_strategy_args:
    ttl: 3600
    lowest_latency_buffer: 0.1
```

Use this when deployments have materially different real-world response times (e.g. a same-region deployment
versus a cross-region one) and you want the router to learn that over time rather than configuring it manually.

### usage-based-routing / usage-based-routing-v2

`lowest_tpm_rpm_v2.py` (the v2 implementation, recommended over the legacy v1 in `lowest_tpm_rpm.py`) picks the
deployment with the most remaining token/request budget for the current minute, tracked per-deployment via the
`tpm`/`rpm` values set on each `litellm_params` entry. This is the strategy to reach for when your deployments
have hard provider-side rate limits and you want the router to actively avoid tripping them, rather than
reacting only after a 429 forces a cooldown.

### cost-based-routing

`lowest_cost.py` (`LowestCostLoggingHandler`) picks the deployment with the lowest $/token, resolved from
LiteLLM's model cost map or from per-deployment `input_cost_per_token`/`output_cost_per_token` overrides. Use
this when a model group mixes deployments with genuinely different pricing (e.g. a cheaper reserved-capacity
deployment alongside a pay-as-you-go one) and cost, not latency, should decide the tie-break.

### tag-based routing (a filter, not a strategy)

Tag-based routing is a pre-filter applied before whichever `routing_strategy` picks among the survivors, enabled
with `enable_tag_filtering: true`. Each deployment can declare `tags` (or `tag_regex`, matched against request
headers) in `litellm_params`. A request that carries `tags` in its metadata is only routed to deployments whose
tags match, per `is_valid_deployment_tag` in `litellm/router_strategy/tag_based_routing.py`:
`tag_filtering_match_any=True` (the default) requires any overlap between request and deployment tags; `False`
requires the request's tags to be a full subset of the deployment's. Two special markers exist on a deployment's
tag list: a bare `tag` is a positive match candidate, `!tag` excludes deployments carrying that tag, and `&tag`
requires it unconditionally. This is the mechanism to keep, for example, a team's traffic off deployments
reserved for another team while still letting both draw from the same model group.

### Advanced / custom strategies

The repository also ships several more specialized strategies worth knowing exist, even if they are not
everyday choices for a standard deployment: `lar1_routing.py` (routes on an upstream agent's declared confidence
level via `routing_strategy: lar1`), plus pre-routing hooks in `auto_router/`, `complexity_router/`,
`adaptive_router/`, and `quality_router/` that pick a model tier before the load-balancing strategy runs.
`routing_groups` (a `Router.__init__` argument) lets you assign a different `routing_strategy` /
`routing_strategy_args` to a named subset of model groups instead of one global strategy for the whole router
(`litellm/router.py` lines 743, 1068). These are out of scope for a first deployment; mention them here so you
know where to look if a future need arises.

## Fallbacks

Fallbacks let a request that fails against one model group get retried against a different model group,
transparently to the caller. All fallback lists live at the router level (`fallbacks`, `context_window_fallbacks`,
`content_policy_fallbacks`) and can be overridden per-request. Configured in `config.yaml`:

```yaml
router_settings:
  fallbacks:
    - gpt-4o: [gpt-4o-backup, claude-sonnet-4-5]   # if gpt-4o fails, try these in order
  context_window_fallbacks:
    - gpt-4o: [gpt-4o-128k]                        # only used for ContextWindowExceededError
  default_fallbacks: [gpt-4o-backup]               # generic catch-all, applies to every model group
```

There are three distinct kinds of fallback, each resolved by `Router.async_function_with_fallbacks_common_utils`
(`litellm/router.py` line 7242):

- **Model-level fallbacks** (`fallbacks`): a plain retryable failure (rate limit, timeout, server error) after
  the retry budget for the original model group is exhausted triggers a lookup into this list. `{"*": [...]}`
  or the `default_fallbacks` constructor argument (which gets appended to `fallbacks` as `{"*": [...]}}` at
  init time, `litellm/router.py` line 1017-1022) acts as the generic fallback that applies when no
  model-specific entry matches.
- **Context-window fallbacks** (`context_window_fallbacks`): triggered specifically by
  `litellm.ContextWindowExceededError`. If none are configured for the failing model group, the router falls
  through to the generic `fallbacks` list instead of just raising (`litellm/router.py` lines 7372-7401).
- **Content-policy fallbacks** (`content_policy_fallbacks`): triggered by
  `litellm.ContentPolicyViolationError`, or by a provider returning `finish_reason == "content_filter"`
  (`Router._should_raise_content_policy_error`) or an Anthropic safeguard refusal
  (`Router._should_raise_anthropic_refusal_error`). Same fall-through-to-generic behavior if unconfigured.

Fallback lists also accept the "non-standard" client-side format for one-off overrides: a plain list of model
names (`fallbacks=["gpt-4o-backup"]`) or a list of full request overrides
(`fallbacks=[{"model": "gpt-4o-backup", "messages": [...]}]`), detected by `_check_non_standard_fallback_format`
and passed straight to the fallback executor.

There's also an **order-based fallback** mechanism: if deployments in a group set an `order` field (checked in
`litellm_params.order` first, then `model_info.order`, see `_get_deployment_order` in `litellm/utils.py` line
4896), and more than one distinct order value exists in the group, a failure first tries the next-higher order
tier within the same group before falling through to the external `fallbacks` list
(`litellm/router.py` lines 7283-7336). This is how you express "prefer these deployments, only use these others
as a last resort" within a single model group, distinct from cross-group fallbacks.

`max_fallbacks` (default `litellm.ROUTER_MAX_FALLBACKS`, which reads env var `ROUTER_MAX_FALLBACKS` and defaults
to 5) caps how many fallback hops a single request can take, preventing a pathological fallback chain from
looping indefinitely. `disable_fallbacks=True` on a request skips all fallback logic and just raises the
original exception.

### How retries and fallbacks interact

The wrapping order matters: `Router.async_function_with_fallbacks` calls
`Router.async_function_with_retries`, which is what actually retries against the same model group. Only if all
retries within that model group are exhausted does control return to the fallback handler, which then attempts
the next model group (`litellm/router.py` lines 7539-7561). In other words: **retries happen within a model
group first (trying other healthy deployments in that group each attempt), fallbacks happen across model groups
only after retries are exhausted.**

## Retries and timeouts

`num_retries` (default: `litellm.num_retries` if set, else `openai.DEFAULT_MAX_RETRIES`) is the number of retry
attempts within the original model group before falling back. It can be overridden per-request
(`num_retries=...` in the completion call kwargs) or per-exception-type via `retry_policy`:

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

`RetryPolicy` (`litellm/types/router.py` line 95) is a plain Pydantic model with one optional int field per
exception type. `model_group_retry_policy` lets a specific model group override the router-wide policy. A retry
policy takes precedence over the default "should this error type even be retried" check
(`Router.should_retry_this_error`), so setting an explicit `...Retries: 0` is how you stop the router from
retrying (e.g.) authentication errors that will never succeed on retry.

`timeout` and `stream_timeout` are the request-level timeouts, set on the router (applied to every deployment
via `default_litellm_params`) or overridden per-deployment in `litellm_params.timeout` /
`litellm_params.stream_timeout`. `retry_after` (default 0) is a minimum number of seconds to wait before the
first retry, separate from any provider-supplied `Retry-After` header.

## Cooldowns

A cooldown temporarily removes a specific deployment (not the whole model group) from routing consideration.
The logic lives in `litellm/router_utils/cooldown_handlers.py`.

### What triggers a cooldown

`_is_cooldown_required` (cooldown_handlers.py line 206) first filters by HTTP status: 4xx errors other than
`401`, `404`, `408`, and `429` are *not* considered grounds for cooldown (a generic bad request is usually the
caller's fault, not the deployment's); everything else (429, 401, 404, 408, and any 5xx/network error) is.
`APIConnectionError` is explicitly excluded from cooldown consideration by string-matching the exception message.

Given a cooldown-eligible failure, `_should_cooldown_deployment` (line 318) decides deployment-by-deployment:

- If the deployment (via `model_info.allowed_fails` / `model_info.allowed_fails_policy`) or the router
  (`allowed_fails`, `allowed_fails_policy`) has an explicit allowed-fails setting, the deployment is cooled down
  once its fail count in the shared cache exceeds that allowed number (v1/legacy logic).
- Otherwise (the default, no `allowed_fails` configured anywhere), the router uses a rolling per-minute error
  rate:
  - A single `429` immediately triggers cooldown, unless this is the model group's only deployment (see below).
  - If **all** requests failed this minute and there were at least `SINGLE_DEPLOYMENT_TRAFFIC_FAILURE_THRESHOLD`
    (default 1000, env `SINGLE_DEPLOYMENT_TRAFFIC_FAILURE_THRESHOLD`) requests, cooldown.
  - If the failure rate exceeds `DEFAULT_FAILURE_THRESHOLD_PERCENT` (default 0.5, env
    `DEFAULT_FAILURE_THRESHOLD_PERCENT`) with at least `DEFAULT_FAILURE_THRESHOLD_MINIMUM_REQUESTS` (default 5,
    env `DEFAULT_FAILURE_THRESHOLD_MINIMUM_REQUESTS`) requests this minute, cooldown.
  - Otherwise, if `litellm._should_retry()` says this status code should never be retried, cooldown.

Deployments that are the **only** deployment in their model group are deliberately given a pass on the
percentage-based and lone-429 triggers (`is_single_deployment_model_group` in cooldown_handlers.py), since
cooling down your only deployment just makes every request fail outright with no upside. Wildcard/provider
catch-all deployments (see below) are similarly exempt, since they're tracked in
`provider_default_deployment_ids` and `_should_run_cooldown_logic` skips any deployment in that set.

### How long a cooldown lasts

Cooldown duration priority, from `Router.deployment_callback_on_failure` (`litellm/router.py` lines 8237-8258):

1. `model_info.cooldown_time` or `litellm_params.cooldown_time` on the specific deployment, if set (allows an
   individual flaky deployment to have a longer or shorter cooldown than the rest of the group).
2. A `Retry-After` value parsed from the provider's response headers, if the provider sent one.
3. The router's `cooldown_time` (default `DEFAULT_COOLDOWN_TIME_SECONDS`, 5 seconds, env
   `DEFAULT_COOLDOWN_TIME_SECONDS`).

Set `disable_cooldowns: true` in `router_settings` to turn this whole mechanism off (every deployment always
considered healthy, failures still retried/fallback normally, just no temporary removal from rotation). Cooldown
state lives in the router's `DualCache` (Redis-backed when configured), so cooldowns apply fleet-wide across all
proxy worker processes, not just the worker that saw the failure.

## Wildcard / pattern models

A `model_name` containing a `*` is treated as a provider wildcard rather than a literal model group name. When
`Router.set_model_list` sees `*` in `deployment.model_name`, it registers the deployment as a regex pattern in
`self.pattern_router` (`litellm/router.py` line 9505, `PatternMatchRouter` in
`litellm/router_utils/pattern_match_deployments.py`) instead of an ordinary model group entry:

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

This lets any `openai/<whatever-model>` request through using one API key, without listing every OpenAI model
individually. `PatternMatchRouter._pattern_to_regex` turns `openai/*` into `openai/(.*)$`-style matching, and
patterns are matched in order of specificity (longer, more complex patterns checked first), so a specific
override like `openai/gpt-4o-mini` can coexist with a catch-all `openai/*` and win for that one model.
Deployments registered this way are also added to `provider_default_deployment_ids`, which (as noted above)
exempts them from the usual percentage-based cooldown logic, since a wildcard deployment effectively fronts an
unbounded set of models rather than one specific one.

## Health checks

Deployment health checks are separate from cooldowns: cooldowns are reactive (triggered by real request
failures), health checks are a proactive probe. The core logic is `perform_health_check` in
`litellm/proxy/health_check.py` (line 806), which sends a minimal real request to each deployment (a chat
completion for chat-style modes, or a mode-appropriate call otherwise, resolved via `model_info.mode` or the
model cost map) and buckets deployments into healthy/unhealthy.

Relevant proxy endpoints, in `litellm/proxy/health_endpoints/_health_endpoints.py`:

| Endpoint | Purpose |
|---|---|
| `GET /health` | Runs a health check now (optionally scoped to one `model` or `model_id`) and returns healthy/unhealthy deployments |
| `GET /health/history` | Past health check results |
| `GET /health/latest` | Most recent recorded result per deployment, without triggering a new check |
| `GET /health/shared-status` | Cluster-wide health status shared across proxy instances |

On the `Router` itself, `enable_health_check_routing=True` makes the router additionally exclude deployments the
background health check has marked unhealthy from routing consideration (`DeploymentHealthCache`, backed by the
same `DualCache`), on top of the reactive cooldown mechanism. `background_health_check_model_groups` scopes the
periodic background probe to specific model groups instead of the whole `model_list`, and
`health_check_staleness_threshold` (default `DEFAULT_HEALTH_CHECK_INTERVAL * 2`, i.e. 10 minutes given the
5-minute default interval) controls how old a cached health result can be before it's no longer trusted. Set
`general_settings.health_check_interval` (not `router_settings`, the proxy explicitly rejects that key there,
`litellm/proxy/proxy_server.py` line 5877-5880) to control how often the background probe runs.

## Putting it together: a realistic example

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

Line by line: the first two entries put two Azure deployments of the same model into one `gpt-4o` group in
different regions, each declaring its own `tpm`/`rpm` so `usage-based-routing-v2` can balance between them by
remaining budget. The third entry adds a plain OpenAI deployment to the same group with `order: 2`, so it is
only tried after both Azure deployments (implicitly `order: 0` when unset) have failed, an intra-group fallback
of last resort rather than a first-class load-balancing target. `gpt-4o-mini` is a second, unrelated model group
with a single deployment. `num_retries: 2` means a failed call is retried twice against other healthy
deployments inside the `gpt-4o` group (and, per the `order` fields, will surface the OpenAI deployment on those
retries once the Azure ones are cooling down) before the router gives up on the group entirely and consults
`fallbacks`, which redirects to `gpt-4o-mini`. `context_window_fallbacks` covers the case where a prompt is too
long for `gpt-4o`, sending it to `gpt-4o-mini` directly regardless of the generic `fallbacks` entry (though here
they happen to point at the same place). `cooldown_time: 30` and `allowed_fails: 3` together mean: once a
deployment in this router has failed 3 times, it is pulled out of rotation for 30 seconds before being tried
again.
