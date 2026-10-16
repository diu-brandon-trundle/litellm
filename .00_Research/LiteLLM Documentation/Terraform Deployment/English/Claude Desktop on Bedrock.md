# Claude Desktop Third-Party Inference via LiteLLM on Bedrock

## Objective

Evaluate whether Claude Desktop can be configured to route model inference through the deployed LiteLLM gateway to AWS Bedrock, in place of individual Anthropic Team subscriptions, as a basis for eliminating per-employee subscription costs.

Findings are based on Anthropic's current published documentation, verified directly rather than assumed, since this concerns an external product outside this repository and subject to change over time.

**Status: Confirmed working.** Tested end to end against the deployed LiteLLM stack via the single-machine evaluation procedure below. Real multi-turn Chat tab conversations, using both configured models, completed successfully and were logged with accurate cost data.

## Feasibility

Confirmed. This is a documented, first-party Anthropic deployment mode, not a workaround: **"Claude Desktop on 3P" (third-party)**. Validated in practice, not only in documentation.

## Mechanism

From Anthropic's documentation (`claude.com/docs/third-party/claude-desktop/overview`):

> "Claude Desktop on third-party (3P) is a deployment mode of Claude Desktop that routes **all** model inference through a provider you configure: Google Cloud's Agent Platform, Amazon Bedrock, Microsoft Foundry, **any compatible gateway you operate**, or the Anthropic API directly."

> "You get the **full Claude Desktop experience (Chat, Cowork, and Code)**... with inference and billing handled by the provider you choose."

This is a full deployment-mode change for the entire application, covering all three tabs. The Chat tab, the primary interface for general employee use, is explicitly included.

## Subscription Replacement

Confirmed (`code.claude.com/docs/en/llm-gateway`):

> "While a gateway credential variable... is active, a developer's claude.ai subscription **isn't used**: the credential replaces the subscription login for that session, and the subscription's usage limits don't apply. That traffic is billed per token to whoever owns the credential the gateway forwards, such as... your Amazon Bedrock... account when the gateway routes there."

In 3P mode, the sign-in screen additionally "offers the option to **skip Anthropic authentication** and start the app using your inference-provider configuration instead." A Claude account or subscription is not part of the authentication flow under this mode.

## Integration Point: LiteLLM as Gateway

Amazon Bedrock is one of four directly supported provider options. **"Any compatible gateway you operate"** is separately listed as a supported option, meaning Claude Desktop can be pointed at the LiteLLM endpoint, which in turn calls Bedrock.

Routing through LiteLLM rather than directly to Bedrock is the preferred configuration: it is the mechanism by which the governance layer already established in this deployment (spend tracking, budgets, guardrails, virtual keys) applies to this traffic. Anthropic's "gateway credential" concept corresponds directly to LiteLLM virtual keys, one per employee, using the same model already validated elsewhere in this deployment.

## Deployment Requirements

| Requirement | Detail |
|---|---|
| Distribution mechanism | OS-native configuration, deployed fleet-wide via MDM (Jamf, Intune, Workspace ONE, Group Policy) per the 3P architecture model. A pilot group can be configured per-machine without MDM |
| Gateway protocol compatibility | LiteLLM must implement the wire format defined in Anthropic's gateway compatibility guide (`/docs/en/llm-gateway-protocol`). See Open Items |
| Per-employee credentials | Distributed through the same MDM configuration; corresponds to LiteLLM virtual keys |

## Data Handling

Per the 3P overview, conversation history is stored on the user's local device, not centrally in Anthropic's systems, and not necessarily in LiteLLM's systems unless logging is explicitly configured to capture prompt/response content. Inference requests travel from the user's machine to the configured endpoint (LiteLLM, then Bedrock). This data flow should be evaluated against the ISO 27001/GDPR posture already established for the existing Bedrock hub before any wider rollout.

## Deployment Context

Anthropic's documentation frames 3P mode primarily for regulated or compliance-driven organizations ("standard Claude Desktop... is simpler to deploy... Choose 3P when routing inference through Anthropic's API is not an option"), with repeated emphasis on HIPAA and data residency. Nothing in the documentation restricts this mode to that use case; the intended use here (cost/architecture consolidation rather than regulatory necessity) is a valid but less common application of the same feature.

## Test Procedure: Single-Machine Evaluation

Anthropic documents a single-machine evaluation path independent of MDM, intended for exactly this scenario.

1. Create a dedicated LiteLLM virtual key for the test, with a constrained budget, distinct from the master key
2. Install Claude Desktop on a single test machine from `claude.com/download`. Do not sign in
3. Enable the developer configuration screen: `Help → Troubleshooting → Enable Developer Mode`, then `Developer → Configure Third-Party Inference…`
4. Configure the connection:
   - Connection type: Gateway
   - Gateway base URL: the LiteLLM endpoint (requires HTTPS, or `http://localhost`/loopback only; see Known Constraints)
   - Credential kind and credential: the test virtual key
5. Select Apply Changes, then Save & Restart. The sign-in screen should present an option to start in third-party mode. Absence of this option indicates the configuration was not accepted
6. Verify via `Help → Troubleshooting → Copy Managed Configuration Report`, which reports which configuration keys were read and whether the credential validated
7. Send a message in the Chat tab, then check the LiteLLM `/spend/logs` endpoint. A logged request with a cost and model confirms the request routed through LiteLLM to Bedrock
8. On failure, consult the application log: `~/Library/Logs/Claude-3p/main.log` (macOS) or `%LOCALAPPDATA%\Claude-3p\Logs\main.log` (Windows)

### HTTPS Requirement (Resolved)

The Gateway base URL field enforces HTTPS, or `http://localhost` (loopback) only. A plain HTTP URL to a non-loopback address is rejected by client-side validation. TLS was a precondition for this test and was completed prior to testing (see the TLS/SSL Configuration document); the deployed endpoint, `https://litellm.diu-service.com/`, satisfied this requirement directly.

### Model Discovery: Confirmed Behavior and a Real Gap

Model discovery succeeded against the deployed endpoint and surfaced 24 models, substantially more than the two explicit aliases configured. The wildcard `proxy_config` entry (`bedrock/eu.anthropic.*`) causes LiteLLM's `/v1/models` response to include every Claude model its internal catalog associates with that prefix, not only the models this Bedrock account has active, current access to.

This produced a real failure on first connection test: Claude Desktop selected `bedrock/eu.anthropic.claude-3-haiku-20240307-v1:0`, a legacy model, from the discovered list, and Bedrock rejected it:

> "Access denied. This Model is marked by provider as Legacy and you have not been actively using the model in the last 30 days. Please upgrade to an active model on Amazon Bedrock"

This is an AWS Bedrock-side model lifecycle restriction, not a LiteLLM or Claude Desktop defect. It confirms that broad wildcard discovery is unsuitable as the sole model-selection mechanism for end users, since it surfaces models the account cannot reliably use.

**Resolution**: the Desktop-side **Model list** override field was set explicitly to the two known-working aliases (`claude-sonnet` first, establishing it as the default; `claude-opus` second), bypassing reliance on the full discovered list for default/selection purposes. Model discovery can remain enabled for informational purposes without affecting which model is actually used by default.

## Test Results

Tested via the single-machine evaluation procedure against the live deployment (`https://litellm.diu-service.com/`), using a dedicated virtual key (alias: `claude desktop test`).

- **Connection test**: succeeded (`Inference — 1-token completion in 1101 ms · via static key`) after the Model list override was applied
- **Multi-turn Chat tab conversation**: completed successfully across multiple turns, using both `claude-sonnet` and `claude-opus`, all requests logged with `call_type=anthropic_messages`, confirming requests routed through LiteLLM's Anthropic Messages endpoint as expected
- **Spend tracking**: all requests, including the earlier rejected legacy-model request, appear in `/spend/logs` with accurate cost, token, and model data. Total spend for the test session: approximately $0.73
- **Cost behavior observed**: per-turn token counts grew substantially across the conversation (406 tokens on the first message, approximately 39,000 tokens by the sixth), consistent with full conversation history being resent each turn. This is expected LLM chat behavior, not a defect, but is a material cost driver to account for in budgeting a wider rollout
- **Model cost differential observed**: one Opus request (36,861 tokens) cost $0.41; comparable-sized Sonnet requests cost $0.015-0.25. Opus usage should be accounted for separately in cost projections if made available broadly

## Open Items

- **Protocol compatibility for the Chat tab specifically**: the detailed compatibility protocol (headers, feature pass-through, streaming behavior) is documented under Claude Code's gateway guide. Testing confirms the Chat tab's requests use the same `anthropic_messages` call type and complete successfully; the full extent of protocol-level parity with Claude Code (beta headers, tool-use fields, etc.) was not independently audited, but is not required for the confirmed working state above
- **Wildcard scope**: `proxy_config`'s `bedrock/eu.anthropic.*` entry should be reviewed for whether it should be narrowed, given it surfaces legacy/unusable models through discovery. Current mitigation is the Desktop-side Model list override; no change has been made to the LiteLLM-side configuration
- Fleet-wide MDM rollout mechanics (configuration delivery, per-employee credential provisioning) remain undocumented in detail beyond the single-machine procedure validated here

## Sources

- [Claude Desktop on 3P: Overview](https://claude.com/docs/third-party/claude-desktop/overview)
- [Installation and setup, including single-machine evaluation](https://claude.com/docs/third-party/claude-desktop/installation)
- [Other LLM gateways](https://code.claude.com/docs/en/llm-gateway)
- [Connect Claude Code to an LLM gateway](https://code.claude.com/docs/en/llm-gateway-connect)
- [Claude Code gateway compatibility guide](https://code.claude.com/docs/en/llm-gateway-protocol)
- [Enterprise network configuration](https://code.claude.com/docs/en/network-config)
- [Claude in Amazon Bedrock (Opus 4.7 and later)](https://platform.claude.com/docs/en/build-with-claude/claude-in-amazon-bedrock)
