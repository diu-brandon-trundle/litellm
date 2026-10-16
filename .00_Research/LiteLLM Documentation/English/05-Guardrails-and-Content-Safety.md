# 05 - Guardrails and Content Safety

This chapter explains LiteLLM's guardrail system: the mechanism the proxy uses to inspect, block, or rewrite requests and responses for safety, compliance, and data-loss-prevention reasons. Everything here is grounded in the code under `litellm/proxy/guardrails/`, `litellm/integrations/custom_guardrail.py`, and `enterprise/litellm_enterprise/`.

## 1. What a guardrail is

A guardrail is a callback object (a subclass of `CustomGuardrail`, defined in `litellm/integrations/custom_guardrail.py`, which itself extends `CustomLogger`) that the proxy invokes at specific points in a request's lifecycle. A guardrail can:

- read and modify the request before it is sent to the LLM (mask a social security number, block a prompt-injection attempt, reject a disallowed tool call)
- run concurrently with the LLM call itself, so its check does not add to the latency of the call
- read and modify the response after the LLM has replied (redact PII the model echoed back, block a jailbroken completion)

Guardrails are registered once at proxy startup (or dynamically through the DB/API) and then run automatically on every matching request, or only when a request explicitly asks for them.

### The registry

`litellm/proxy/guardrails/guardrail_registry.py` is the central piece: it maintains `guardrail_initializer_registry` and `guardrail_class_registry`, dictionaries that map a guardrail's `litellm_params.guardrail` string (e.g. `"presidio"`, `"bedrock"`, `"lakera_v2"`) to the Python factory/class that builds it. Most integrations do not need to be added to these dictionaries by hand: `get_guardrail_initializer_from_hooks()` and `get_guardrail_class_from_hooks()` walk every subdirectory of `litellm/proxy/guardrails/guardrail_hooks/`, import it, and pick up whatever `guardrail_initializer_registry` / `guardrail_class_registry` / `initialize_guardrail` it exports. Adding a new guardrail integration is therefore just adding a new subdirectory there.

`InMemoryGuardrailHandler` (also in that file) is the runtime object that actually instantiates guardrails from a config or DB row, keeps track of whether each one came from `config.yaml` or from the Guardrails DB table, and supports hot-reinitialization when an admin edits a guardrail through the UI/API without restarting the proxy.

## 2. The three hook points

`GuardrailEventHooks` (in `litellm/types/guardrails.py`) defines the lifecycle stages a guardrail can attach to:

| Event hook | When it runs | Typical use |
|---|---|---|
| `pre_call` | Before the request is sent to the LLM. Can block the request outright or rewrite it (e.g. mask PII) before any tokens are spent. | Block a disallowed prompt, redact secrets/PII from the outbound prompt, reject a request that fails a policy check, all before you pay for an LLM call. |
| `during_call` | Dispatched in parallel with the actual LLM call (`ProxyLogging.during_call_hook` in `litellm/proxy/utils.py` runs every `during_call` guardrail's `async_moderation_hook`/`apply_guardrail` concurrently via `asyncio.gather`). | Run a moderation/prompt-injection check that does not need to block the call from starting, but must still be able to cancel the response before it reaches the client. Keeps added latency close to the guardrail's own runtime rather than adding it on top of the LLM's latency. |
| `post_call` | After the LLM has produced a response (`ProxyLogging.post_call_success_hook`), before it is returned to the caller. | Redact PII the model generated, block a response that violates policy, run an LLM-as-a-judge quality check on the completion. |

Two additional hooks exist for MCP tool calls specifically: `pre_mcp_call`, `during_mcp_call`, `post_mcp_call` (used by guardrails such as `mcp_security` and `tool_permission` to inspect MCP tool invocations the same way chat requests are inspected), plus `logging_only` (scans a copy of the request/response purely for observability, never blocks) and `realtime_input_transcription` (for `/v1/realtime` audio sessions).

A guardrail declares which hooks it supports via `supported_event_hooks` (e.g. Presidio supports `pre_call`, `during_call`, `post_call`, `logging_only`, `pre_mcp_call`, `post_mcp_call`) and is assigned one (or a list, or a tag-based `Mode`) via the `mode` field in its `litellm_params`. Setting `LITELLM_STRICT_GUARDRAIL_MODES=false` downgrades an unsupported-mode configuration from a startup error to a warning; the default is to fail closed at boot.

### `run_in_parallel` and `scan_raw_request`

Within a single hook, multiple guardrails normally run sequentially in list order (so a later guardrail sees whatever an earlier one rewrote). Two `litellm_params` flags change this, both handled in `CustomGuardrail.__init__` (`litellm/integrations/custom_guardrail.py`):

- `run_in_parallel: true` runs this guardrail concurrently with the other opted-in guardrails of the same hook. Only safe for block-only guardrails that never mutate the request/response.
- `scan_raw_request: true` always scans the request as it looked before any guardrail in that hook ran, so an earlier PII-masking guardrail cannot accidentally hide a violation from a later block-only guardrail.

## 3. Guardrail integrations in this codebase

Every entry below has a directory or file under `litellm/proxy/guardrails/guardrail_hooks/` and a corresponding value in the `SupportedGuardrailIntegrations` enum (`litellm/types/guardrails.py`). "Enterprise" means the class lives in the `litellm_enterprise` package and the OSS proxy raises `CommonProxyErrors.missing_enterprise_package` if it isn't installed, or the class checks `premium_user` at runtime.

### PII, PHI, and secret/credential detection

| Guardrail | `litellm_params.guardrail` value | What it does | License |
|---|---|---|---|
| Presidio PII masking | `presidio` | Calls a self-hosted Microsoft Presidio analyzer/anonymizer (`PRESIDIO_ANALYZER_API_BASE`, `PRESIDIO_ANONYMIZER_API_BASE`) to detect and mask entities such as names, emails, SSNs, credit cards. Supports per-entity actions (`pii_entities_config`), score thresholds, an entity deny-list, and `apply_to_output` for scanning responses too. File: `guardrail_hooks/presidio.py`. | OSS |
| Hide Secrets | `hide-secrets` | Runs `detect-secrets` (AWS keys, Stripe keys, JWTs, Slack/Discord/Artifactory tokens, and more) against prompts/responses and masks matches. Initializer explicitly imports `litellm_enterprise.enterprise_callbacks.secret_detection._ENTERPRISE_SecretDetection` and raises if the enterprise package is missing. File: `guardrail_initializers.py` (`initialize_hide_secrets`), class in `enterprise/litellm_enterprise/enterprise_callbacks/secret_detection.py`. | Enterprise |
| IBM Guardrails | `ibm_guardrails` | Talks to an IBM FMS Guardrails detector server or orchestrator; ships with example configs for jailbreak and PII detectors. File: `guardrail_hooks/ibm_guardrails/`. | OSS |
| Microsoft Purview DLP | `microsoft_purview` | Integrates with Microsoft Purview's data-loss-prevention scanning. File: `guardrail_hooks/microsoft_purview/`. | OSS |

### Prompt injection, jailbreak, and semantic attack detection

| Guardrail | Config value | What it does | License |
|---|---|---|---|
| Lakera Guard (v1) | `lakera` | Calls Lakera's `/moderations`-style prompt-injection classifier. File: `guardrail_hooks/lakera_ai.py`. | OSS |
| Lakera Guard (v2) | `lakera_v2` | Newer Lakera integration with category thresholds (`LakeraCategoryThresholds`) and richer breakdown of flagged categories. File: `guardrail_hooks/lakera_ai_v2.py`. | OSS |
| PromptGuard | `promptguard` | Runs Meta's Prompt Guard-style classifier for jailbreak/injection detection. File: `guardrail_hooks/promptguard/`. | OSS |
| Semantic Guard | `semantic_guard` | Embedding-based prompt injection detection using `semantic-router`: matches prompts against known attack patterns by semantic similarity rather than regex, described in the module docstring as "smarter than regex, lighter than an LLM call". File: `guardrail_hooks/semantic_guard/`. | OSS |
| Azure Prompt Shield | `azure/prompt_shield` | Azure AI Content Safety's dedicated prompt-injection/jailbreak detector. File: `guardrail_hooks/azure/prompt_shield.py`. | OSS |
| Vigil Guard | `vigil_guard` | Prompt injection/jailbreak scanning via the Vigil project. File: `guardrail_hooks/vigil_guard/`. | OSS |
| Aim Security | `aim` | Aim's LLM security guardrail for prompt/response threats. File: `guardrail_hooks/aim/aim.py`. | OSS |
| Pangea | `pangea` | Pangea AI Guard integration. File: `guardrail_hooks/pangea/`. | OSS |
| Straiker | `straiker` | Straiker AI security guardrail. File: `guardrail_hooks/straiker/`. | OSS |
| GraySwan | `grayswan` | GraySwan's Cygnal guardrail for adversarial-input detection. File: `guardrail_hooks/grayswan/`. | OSS |
| RepelloAI | `repelloai` | Repello AI's red-team-informed detection guardrail. File: `guardrail_hooks/repelloai/`. | OSS |
| Qualifire | `qualifire` | Qualifire's LLM safety/quality guardrail. File: `guardrail_hooks/qualifire/`. | OSS |
| Hiddenlayer | `hiddenlayer` | Hiddenlayer's model/prompt security scanning. File: `guardrail_hooks/hiddenlayer/`. | OSS |
| PANW Prisma AIRS | `panw_prisma_airs` | Palo Alto Networks Prisma AIRS AI runtime security. File: `guardrail_hooks/panw_prisma_airs/`. | OSS |
| Cisco AI Defense | `cisco_ai_defense` | Cisco's AI Defense guardrail, with an MCP-specific variant (`cisco_ai_defense_mcp.py`). File: `guardrail_hooks/cisco_ai_defense/`. | OSS |
| CrowdStrike AIDR | `crowdstrike_aidr` | CrowdStrike AI Detection and Response guardrail. File: `guardrail_hooks/crowdstrike_aidr/`. | OSS |
| Noma (v1/v2) | `noma` / `noma_v2` | Noma Security's data/prompt security scanning. File: `guardrail_hooks/noma/`. | OSS |
| Lasso | `lasso` | Lasso Security's LLM guardrail. File: `guardrail_hooks/lasso/`. | OSS |
| Pillar | `pillar` | Pillar Security's guardrail integration. File: `guardrail_hooks/pillar/`. | OSS |
| DynamoAI | `dynamoai` | DynamoAI's guardrail integration. File: `guardrail_hooks/dynamoai/`. | OSS |
| Enkrypt AI | `enkryptai` | Enkrypt AI's guardrail integration. File: `guardrail_hooks/enkryptai/`. | OSS |
| DeepKeep | `deepkeep` | DeepKeep's guardrail integration. File: `guardrail_hooks/deepkeep/`. | OSS |
| Prompt Security | `prompt_security` | Prompt Security's guardrail integration. File: `guardrail_hooks/prompt_security/`. | OSS |
| XecGuard | `xecguard` | XecGuard's guardrail integration. File: `guardrail_hooks/xecguard/`. | OSS |
| Javelin | `javelin` | Javelin's guardrail integration. File: `guardrail_hooks/javelin/`. | OSS |
| Cato Networks | `cato_networks` | Cato Networks' guardrail integration. File: `guardrail_hooks/cato_networks/`. | OSS |
| Onyx | `onyx` | Onyx's guardrail integration. File: `guardrail_hooks/onyx/`. | OSS |
| Zscaler AI Guard | `zscaler_ai_guard` | Zscaler's AI Guard content/security scanning. File: `guardrail_hooks/zscaler_ai_guard/`. | OSS |
| Qohash (Qostodian Nexus) | `qostodian_nexus` | Qohash's data-security guardrail. File: `guardrail_hooks/qohash/`. | OSS |
| Singulr | `singulr` | Singulr's guardrail integration. File: `guardrail_hooks/singulr/`. | OSS |
| Rubrik | `rubrik` | Rubrik's guardrail integration. File: `guardrail_hooks/rubrik/`. | OSS |
| Alice | `alice` | Alice's guardrail integration. File: `guardrail_hooks/alice/`. | OSS |
| Akto | `akto` | Akto's API/LLM security guardrail. File: `guardrail_hooks/akto/`. | OSS |
| Headroom | `headroom` | Headroom's guardrail integration. File: `guardrail_hooks/headroom/`. | OSS |
| Ovalix | `ovalix` | Ovalix's guardrail integration. File: `guardrail_hooks/ovalix/`. | OSS |
| Guardrails AI | `guardrails_ai` | Integration with the open-source Guardrails AI validator framework. File: `guardrail_hooks/guardrails_ai/`. | OSS |
| Generic Guardrail API | `generic_guardrail_api` | A thin adapter that lets you point at any HTTP endpoint implementing LiteLLM's basic guardrail API contract (`/beta/litellm_basic_guardrail_api`), for guardrail vendors without a dedicated integration. File: `guardrail_hooks/generic_guardrail_api/`. | OSS |

### Content moderation / toxicity

| Guardrail | Config value | What it does | License |
|---|---|---|---|
| OpenAI Moderation (native) | `openai_moderation` | Calls OpenAI's `/v1/moderations` endpoint to score content for hate, self-harm, sexual, and violent categories. File: `guardrail_hooks/openai/moderations.py`. | OSS |
| Azure Text Moderation | `azure/text_moderations` | Azure AI Content Safety's text-moderation categories. File: `guardrail_hooks/azure/text_moderation.py`. | OSS |
| Aporia AI | `aporia` | Aporia's content/PII/hallucination guardrail policies. File: `guardrail_hooks/aporia_ai/aporia_ai.py`. | OSS |
| Model Armor | `model_armor` | Google Cloud Model Armor content-safety scanning, including a dedicated file-scanning path (`file_scanning.py`). File: `guardrail_hooks/model_armor/`. | OSS |
| LiteLLM Content Filter | `litellm_content_filter` | Built-in regex/keyword content filter with configurable blocked-word lists and pattern categories (`patterns.py`, `categories/`), plus a "competitor intent" sub-feature (`competitor_intent/`) that detects whether a prompt is asking about a named competitor. File: `guardrail_hooks/litellm_content_filter/`. | OSS |
| LLM-as-a-Judge | `llm_as_a_judge` | Uses a second LLM call to score a response against weighted, admin-defined criteria and block/flag low-scoring responses. File: `guardrail_hooks/llm_as_a_judge/`. | OSS |

### Legacy enterprise callbacks (not part of the `guardrails:` system)

A small set of older content-safety integrations still exist under `enterprise/enterprise_hooks/` (`openai_moderation.py`, `google_text_moderation.py`, `banned_keywords.py`, `blocked_user_list.py`) and are wired up through the general-purpose `litellm_settings.callbacks` list rather than the `guardrails:` block described in this chapter (see `litellm/proxy/common_utils/callback_utils.py`). They predate the current `CustomGuardrail`/`guardrails:` model. New content-safety needs should use the guardrail integrations above; these are called out here only because they are enterprise-only and can be encountered in older configs.

### Amazon Bedrock Guardrails

`bedrock` (file `guardrail_hooks/bedrock_guardrails.py`) calls an AWS Bedrock Guardrail you've already created and configured in the AWS console (denied topics, content filters, word filters, PII/sensitive-information filters, contextual grounding checks). Since this team's LiteLLM deployment already runs on AWS via Terraform, this is usually the lowest-friction guardrail to adopt: no new vendor, IAM-based auth, and the guardrail policy itself is managed in Bedrock rather than in LiteLLM. Configuration needs `guardrailIdentifier` and `guardrailVersion` (see the docstring example at the top of `litellm/types/guardrails.py`). OSS.

### Tool, code, and MCP security

| Guardrail | Config value | What it does | License |
|---|---|---|---|
| Tool Permission | `tool_permission` | Allow/deny individual tool calls (by tool name or pattern) that a model tries to invoke, independent of any specific vendor. File: `guardrail_hooks/tool_permission.py`. | OSS |
| Tool Policy | `tool_policy` | Broader policy engine for constraining which tools/arguments are permitted. File: `guardrail_hooks/tool_policy/`. | OSS |
| Block Code Execution | `block_code_execution` | Detects fenced markdown code blocks in a request or response and blocks/masks them when the language matches a configured deny-list (or all code blocks if the list is empty), with confidence scoring and a tunable threshold. File: `guardrail_hooks/block_code_execution/block_code_execution.py`. | OSS |
| Custom Code Guardrail | `custom_code` | Runs a user-supplied `apply_guardrail(inputs, request_data, input_type)` function in a sandbox, with LiteLLM-provided primitives (`regex_match`, `block`, `allow`, `http_post`, etc.) so admins can write bespoke logic without a full Python plugin. Files: `guardrail_hooks/custom_code/` (`sandbox.py`, `primitives.py`). | OSS |
| MCP Security | `mcp_security` | Validates that any MCP server referenced in a request's tool list is actually registered on this LiteLLM gateway, blocking or alerting on unregistered servers. File: `guardrail_hooks/mcp_security/mcp_security_guardrail.py`. | OSS |
| MCP End-User Permission | `mcp_end_user_permission` | Enforces per-end-user permissions for MCP tool access. File: `guardrail_hooks/mcp_end_user_permission/`. | OSS |
| MCP JWT Signer | `mcp_jwt_signer` | Signs/validates JWTs used in MCP tool-call flows. File: `guardrail_hooks/mcp_jwt_signer/`. | OSS |

### Fully custom guardrails

Beyond the `custom_code` sandboxed guardrail above, you can also point `litellm_params.guardrail` at a dotted Python path (e.g. `my_module.MyGuardrailClass`) to any subclass of `CustomGuardrail` you write and deploy alongside the proxy. `InMemoryGuardrailHandler._create_callbacks` detects the `"."` in the guardrail value and loads it via `get_instance_fn` (`guardrail_registry.py`, `initialize_custom_guardrail`) instead of looking it up in the built-in registry. This is the same mechanism the test suite in `litellm/proxy/example_config_yaml/test_pipeline_config.yaml` uses (`pipeline_test_guardrails.StrictFilter`).

## 4. Configuring guardrails

### The `guardrails:` config.yaml section

Guardrails are declared in either the top-level `guardrails:` block or under `litellm_settings.guardrails` (both are accepted; the generic-guardrail-api and ibm examples above use each form respectively). Each entry has a `guardrail_name` (how the guardrail is referred to elsewhere, e.g. in `extra_body`) and a `litellm_params` block whose `guardrail` field selects the integration:

```yaml
guardrails:
  - guardrail_name: "pii-masking"
    litellm_params:
      guardrail: presidio
      mode: pre_call
      default_on: true
      pii_entities_config:
        EMAIL_ADDRESS: MASK
        CREDIT_CARD: BLOCK
        US_SSN: BLOCK
      presidio_analyzer_api_base: os.environ/PRESIDIO_ANALYZER_API_BASE
      presidio_anonymizer_api_base: os.environ/PRESIDIO_ANONYMIZER_API_BASE
```

### Scoping: global, team, key, and per-request

- **Global (`default_on: true`)**: the guardrail runs on every request that reaches its configured hook, without the caller having to ask for it. A key or team can be exempted from a specific global guardrail via `opted_out_global_guardrails` in its metadata, or from all global guardrails via `disable_global_guardrails` (both are admin-set key/team metadata fields, read in `CustomGuardrail.get_disable_global_guardrail` / `get_opted_out_global_guardrails_from_metadata`; they are never read from the request body itself, so a caller cannot self-exempt).
- **Per-team / per-key (opt-in, `default_on` unset or `false`)**: a guardrail with a name only runs for requests that explicitly list that name. Team and key objects (managed through `/team/update` and `/key/update` or the Admin UI) can carry a default `guardrails` list that is merged into every request's metadata, effectively scoping the guardrail to that team or key without every caller having to specify it per call.
- **Per-request**: any request body can include a top-level `"guardrails": [...]` array naming which configured guardrails to apply to just that call. Entries can be a plain name (`"pii-masking"`) or an object carrying dynamic parameters for that call: `{"pii-masking": {"extra_body": {"success_threshold": 0.9}}}`, retrieved inside the guardrail via `get_guardrail_dynamic_request_body_params`. Passing `extra_body` this way requires a premium license (`_validate_premium_user`); non-premium deployments can still select which named guardrails to run per request, just not override their parameters per request.

### Tag-based mode (enterprise)

Instead of a single `mode`, `litellm_params.mode` can be a `Mode` object mapping request tags to different hooks (e.g. run as `pre_call` for a `"strict"` tag but `post_call` otherwise). This is gated behind `litellm_enterprise` (`EnterpriseCustomGuardrailHelper._should_run_if_mode_by_tag` raises unless `premium_user` is true).

## 5. How violations surface

What the client sees depends on which exception the guardrail raises (all defined in `litellm/exceptions.py`, all recognized by `is_guardrail_intervention()` in `litellm/integrations/custom_guardrail.py`):

| Exception | HTTP behavior seen by the client |
|---|---|
| `GuardrailRaisedException` (generic guardrail API, tool permission, block/deny decisions) | Proxy returns an HTTP error with the exception's `status_code` (default 400) and a message identifying the guardrail and reason. |
| `BlockedPiiEntityError` (Presidio, when a detected entity type is configured to `BLOCK` rather than `MASK`) | HTTP 400 with a message naming the blocked entity type and the guardrail that caught it. |
| `ModifyResponseException` | Caught by the proxy and turned into an HTTP 200 whose body is the guardrail's own violation message, so the caller gets a normal-looking chat completion response rather than an error, with the offending call never made (pre/during-call) or its real answer replaced (post-call). Used by guardrails that support a "passthrough" mode via `raise_passthrough_exception`. |
| `SensitiveDataRouteException` | Not surfaced as an error at all: the proxy reroutes the request to a different (e.g. on-premise) model instead of blocking it, optionally "sticking" the session to that model for subsequent turns (`sticky_session_routing`). |

A guardrail can also choose not to block at all but instead call `inject_advisory_message`, which appends a system message telling the model itself that the user's last message was flagged, so the model can use judgment rather than the request being hard-blocked or silently allowed.

Every guardrail invocation, whether it allows, masks, or blocks, is recorded via `add_standard_logging_guardrail_information_to_request_data` into `standard_logging_guardrail_information`, which flows into the standard logging payload (and from there into whatever logging integrations you have enabled, such as DataDog, Langfuse, OTEL, or spend logs) and into an OTEL guardrail span. The Admin UI's Guardrails Monitor (`ui/litellm-dashboard/src/components/GuardrailsMonitor/`) reads this data to show guardrail hit rates, latency, and cost over time; the UI chapter covers that view in depth.

## 6. Worked example: PII masking with Presidio

This assumes Presidio's analyzer and anonymizer containers are already running and reachable from the proxy (they are separate services LiteLLM calls over HTTP, not something LiteLLM runs itself).

```yaml
guardrails:
  - guardrail_name: "pii-masking"          # name used in extra_body / per-request "guardrails" lists
    litellm_params:
      guardrail: presidio                  # selects _OPTIONAL_PresidioPIIMasking (guardrail_hooks/presidio.py)
      mode: pre_call                       # scan the prompt before it reaches the LLM
      default_on: true                     # runs on every request unless a key/team opts out
      pii_entities_config:
        EMAIL_ADDRESS: MASK                # replace with a placeholder token
        US_SSN: BLOCK                       # reject the request outright if found
        CREDIT_CARD: MASK
      presidio_score_thresholds:
        EMAIL_ADDRESS: 0.6                 # only mask if Presidio's confidence is >= 0.6
      apply_to_output: true                # also scan the model's response, not just the prompt
      presidio_analyzer_api_base: os.environ/PRESIDIO_ANALYZER_API_BASE
      presidio_anonymizer_api_base: os.environ/PRESIDIO_ANONYMIZER_API_BASE
```

Line by line:

- `guardrail_name` is an arbitrary label; it is what you reference from a request body's `"guardrails": ["pii-masking"]` array or from team/key default guardrail lists.
- `litellm_params.guardrail: presidio` tells `guardrail_registry.py` to build a `_OPTIONAL_PresidioPIIMasking` instance.
- `mode: pre_call` runs the scan in `ProxyLogging.pre_call_hook`, before any tokens are sent to the LLM; use `during_call` to overlap the scan with the LLM call, or `post_call` to only scan what comes back.
- `default_on: true` makes this a global guardrail; every request hits it unless the caller's key/team has `pii-masking` in `opted_out_global_guardrails`, or `disable_global_guardrails` is set.
- `pii_entities_config` maps Presidio entity types to an action: `MASK` replaces the detected span, `BLOCK` raises `BlockedPiiEntityError` (HTTP 400) instead of letting the request through.
- `presidio_score_thresholds` lets you require higher confidence for a specific entity type before acting on it, per-entity, overriding a global default threshold.
- `apply_to_output: true` runs the same scan against the model's response (the `post_call` side of this same guardrail instance), so a model that echoes back a detected SSN from context still gets redacted before the client sees it.
- `presidio_analyzer_api_base` / `presidio_anonymizer_api_base` point at your self-hosted Presidio services; both are required (the guardrail raises at startup if either is missing), and `os.environ/...` pulls the value from an environment variable rather than hardcoding it in the YAML.
