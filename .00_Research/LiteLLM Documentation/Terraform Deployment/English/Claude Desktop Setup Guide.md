# Claude Desktop Setup Guide: LiteLLM Gateway on Bedrock

## Purpose

This document describes the procedure for configuring Claude Desktop to route model inference through the LiteLLM gateway to AWS Bedrock, in place of an Anthropic Team subscription. It is a setup procedure for a single machine. For the underlying research, protocol findings, and test results this procedure is based on, see `Claude Desktop on Bedrock.md`.

This procedure has been validated against the live deployment at `https://litellm.diu-service.com/`.

## Prerequisites

- Access to the LiteLLM admin dashboard (`https://litellm.diu-service.com/`)
- Claude Desktop installer, downloaded from `claude.com/download`, not yet installed or signed in on the target machine

## Step 1: Create a Virtual Key

1. Log in to the LiteLLM dashboard
2. Navigate to **Virtual Keys**
3. Create a new key for this user or purpose. Assign it a descriptive alias (for example, the employee's name or `claude-desktop-<name>`) and, where a per-user budget policy applies, a budget limit
4. Record the generated key value. It is displayed once at creation time

## Step 2: Install Claude Desktop

1. Download the installer for the target platform from `claude.com/download`
2. Run the installer
3. Launch the app. **Do not sign in and do not create an Anthropic account.** Signing in before completing configuration will need to be undone

## Step 3: Enable Developer Mode

1. From the sign-in screen, open the menu:
   - macOS: menu bar
   - Windows: application menu (☰) in the top-left of the sign-in screen
2. Select **Help → Troubleshooting → Enable Developer Mode**
3. Select **Developer → Configure Third-Party Inference…**

This opens the third-party inference configuration window.

## Step 4: Configure the Gateway Connection

In the **Connection** section:

| Field | Value |
|---|---|
| Connection type | Gateway |
| Credential kind | Static API key |
| Gateway API key | The virtual key value from Step 1 |
| Gateway base URL | `https://litellm.diu-service.com/` |
| Gateway auth scheme | Leave at default unless directed otherwise |

Leave **Artifact preview iframe origin**, **Custom inference headers**, and **Stream idle timeout** at their defaults. The default `300`-second stream idle timeout has been validated as sufficient.

## Step 5: Configure the Model List

In the **Models** section, under **Model list**, add two entries. Do not rely on model discovery alone to determine the default or available models (see Model Discovery Behavior, below).

**Entry 1 (default model):**

| Field | Value |
|---|---|
| Model ID | `claude-sonnet` |
| Display name | Claude Sonnet 4.6 (or leave blank to auto-format from the ID) |

**Entry 2:**

| Field | Value |
|---|---|
| Model ID | `claude-opus` |
| Display name | Claude Opus 4.6 (or leave blank to auto-format from the ID) |

The first entry in the list becomes the default model. Verify the display name on each entry matches the model it actually represents; a mismatched display name does not affect routing but will mislead the user selecting a model.

Model discovery may remain enabled; it does not override the explicit model list for default selection purposes.

## Step 6: Apply and Restart

1. Select **Apply Changes**
2. Select **Save & Restart**

The app restarts and returns to the sign-in screen, which should now present an option to start in third-party mode rather than signing in to Anthropic. If this option does not appear, the configuration was not accepted; recheck Steps 4-5 before proceeding.

## Step 7: Verify the Connection

Before use, verify the configuration two ways:

1. In the Configure Third-Party Inference window, select **Test connection**. A successful result reports a completed inference call (for example, `Inference — 1-token completion in <n> ms · via static key`)
2. Select **Help → Troubleshooting → Copy Managed Configuration Report** to confirm which configuration keys were read and that the credential validated

If Test Connection fails with an error naming a specific model as legacy, deprecated, or access-denied, the failure is on the Bedrock side for that specific model, not the gateway configuration; confirm the model list is set as specified in Step 5 rather than left to discovery.

## Step 8: Confirm in LiteLLM

Send a message from the Chat tab, then confirm it was logged by the gateway:

```
curl -s "https://litellm.diu-service.com/spend/logs" -H "Authorization: Bearer <master key or admin key>"
```

A logged entry with `call_type=anthropic_messages`, the expected model, and a non-zero cost confirms the request routed through LiteLLM to Bedrock.

## Model Discovery Behavior

Model discovery, when enabled, populates the model picker from `https://litellm.diu-service.com/v1/models`. This endpoint returns a broad set of models (validated at 24) due to a wildcard entry in the gateway's model configuration, including legacy Bedrock model versions this account does not have active access to. Discovery-selected models outside the explicit list configured in Step 5 may fail with an access-denied error from Bedrock. The explicit Model list from Step 5 avoids this by removing reliance on discovery for default and available-model selection.

## Cost Considerations

- Per-turn token usage, and therefore cost, increases across a conversation, since each turn resends the full conversation history as context. Long conversations cost meaningfully more per message than the first message in that conversation
- Claude Opus costs substantially more per token than Claude Sonnet (observed: a single Opus request at approximately 37,000 tokens cost roughly $0.41; comparably sized Sonnet requests cost $0.015-0.25). Account for this separately when projecting costs for a broader rollout, particularly if Opus is made available as a default or frequently-selected option
- All usage is visible per virtual key in `/spend/logs` and the dashboard's Usage view, including failed/rejected requests, which are logged at zero cost

## Troubleshooting

| Symptom | Likely Cause | Resolution |
|---|---|---|
| Sign-in screen does not offer a third-party mode option after restart | Configuration not accepted | Recheck required fields (marked with an asterisk in the configuration window); confirm Gateway base URL uses `https://` |
| Gateway base URL rejected with an https-required error | URL uses `http://` to a non-loopback address | Use the `https://` endpoint; plain HTTP is only accepted for `localhost` |
| Test connection or a chat message fails with a 404 naming a specific model as legacy or access-denied | The selected model is not one of the two configured aliases, or discovery surfaced an unsupported model | Confirm the Model list from Step 5 is present and `claude-sonnet` is the first (default) entry |
| Authentication error referencing an invalid or unrecognized key | Virtual key is stale, revoked, or was copied incorrectly | Regenerate or re-verify the virtual key in the LiteLLM dashboard |
| No further diagnostic information available in-app | — | Consult the application log: `~/Library/Logs/Claude-3p/main.log` (macOS) or `%LOCALAPPDATA%\Claude-3p\Logs\main.log` (Windows) |

## Scope

This procedure covers single-machine, manual configuration, appropriate for a pilot or a small number of users. Fleet-wide deployment (MDM-managed configuration, centralized credential distribution) is a separate procedure, not covered here; see the "Deployment Requirements" section of `Claude Desktop on Bedrock.md` and Anthropic's MDM deployment documentation for that path.

## Related Documentation

- `Claude Desktop on Bedrock.md` — feasibility research, protocol findings, and validated test results this procedure is based on
- `Adding TLS.md` — TLS configuration for the LiteLLM gateway endpoint (prerequisite; already completed for `https://litellm.diu-service.com/`)
- `Terraform Control Surface.md` — full configuration reference for the LiteLLM deployment
