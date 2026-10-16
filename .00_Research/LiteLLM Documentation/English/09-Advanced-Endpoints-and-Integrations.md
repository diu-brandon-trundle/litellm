# 09. Advanced Endpoints and Integrations

Everything in this chapter lives on top of the same proxy process you already deployed. None of it requires a separate service: it is more router code inside `litellm/proxy`, reachable on the same host and port as `/chat/completions`. The common thread is that each of these surfaces exists because plain chat completions is the wrong shape for the job: sometimes you need the provider's own wire format, sometimes you need a long-running job instead of a request/response call, and sometimes you need the proxy to broker something that isn't a completion at all (a file, a container, a credential, an agent).

Source directories referenced below all live under `litellm/proxy/`, unless otherwise noted.

## Pass-through endpoints

Directory: `litellm/proxy/pass_through_endpoints/` (see `architecture.md` inside it for a sequence diagram of what happens on each request).

A pass-through endpoint lets a client speak a provider's native API dialect directly, while the proxy still terminates the connection: it swaps your LiteLLM virtual key for the real upstream credential, builds the correct provider URL, and logs and doles out budget the same way it would for `/chat/completions`. The request and response bodies are not translated: what you send is what the provider receives, byte for byte (aside from the auth header swap and a few opt-in extras). This matters when you have a client SDK (the Anthropic SDK, the Vertex AI SDK, the Cohere SDK, boto3 for Bedrock) that already knows how to build native requests and you don't want to reimplement that in LiteLLM's OpenAI-style schema, or when you need a provider feature LiteLLM hasn't mapped into its unified format yet.

Per `llm_passthrough_endpoints.py`, registered prefixes include `/gemini/*`, `/cohere/*`, `/vllm/*`, `/mistral/*`, `/milvus/*`, `/anthropic/*`, `/bedrock/*`, `/assemblyai/*`, `/azure/*` and `/azure_ai/*`, `/vertex_ai/*` (and the `/vertex-ai/*` alias), `/openai/*`, `/cursor/*`, `/gigachat/*`, and `/watsonx/*`, plus a dedicated pair of routes for AWS Comprehend Medical (`/comprehendmedical` and `/comprehendmedical/{operation}`). Each accepts `GET/POST/PUT/DELETE/PATCH` on a `{endpoint:path}` wildcard, so the proxy forwards whatever sub-path the provider's own API defines.

What the proxy still does on your behalf, per `architecture.md`:
- Builds the provider URL, including regional endpoints (Vertex AI, Bedrock).
- Swaps the `Authorization` header carrying your LiteLLM key for real provider credentials.
- Forwards any `x-pass-<provider>-*` header with the `x-pass-` prefix stripped (e.g. `x-pass-anthropic-beta` becomes `anthropic-beta`).
- Reads `x-litellm-tags` and attaches it to request metadata for logging.
- Collects streaming chunks asynchronously so cost and logging still work on SSE responses.
- Optionally runs guardrails and injects cost into streaming usage, both opt-in.

Example: hitting native Anthropic Messages API through the proxy with the Anthropic SDK's own base URL override:

```bash
curl http://localhost:4000/anthropic/v1/messages \
  -H "Authorization: Bearer sk-1234" \
  -H "anthropic-version: 2023-06-01" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "claude-sonnet-4-5-20250929",
    "max_tokens": 1024,
    "messages": [{"role": "user", "content": "Hello"}]
  }'
```

Provider-specific response-logging translation for pass-through traffic lives in `pass_through_endpoints/llm_provider_handlers/` (one handler per provider: Anthropic, Cohere, Gemini, Vertex, OpenAI, AssemblyAI, Comprehend Medical, and a Vertex AI Live handler), so spend tracking and logs still work even though the response body itself is untouched.

## Batches endpoints (OpenAI Batch API)

Directory: `litellm/proxy/batches_endpoints/` (`endpoints.py`).

This exposes the OpenAI-style Batch API (`POST /v1/batches`, `GET /v1/batches/{batch_id}`, `GET /v1/batches`, `POST /v1/batches/{batch_id}/cancel`, each also reachable under a `/{provider}/v1/batches...` prefix and a bare `/batches...` alias) so you can submit a large set of requests as one asynchronous job instead of paying per-request round trips. It's the right tool when you have a bulk workload (nightly scoring, dataset labeling, backfills) that can tolerate turnaround measured in minutes to hours in exchange for the discounted batch pricing most providers offer.

The proxy layers real functionality on top of the raw provider Batch API: it resolves which model/credentials to use from an encoded file ID, a `model` field, an `x-litellm-model` header, or a `custom_llm_provider` fallback; it can load-balance batch creation across a `model_list` group when `litellm.enable_loadbalancing_on_batch_endpoints` is set; and it persists batch state to the proxy's database so `retrieve_batch` can serve from the DB for terminal-state batches instead of re-hitting the provider.

```bash
curl http://localhost:4000/v1/batches \
  -H "Authorization: Bearer sk-1234" \
  -H "Content-Type: application/json" \
  -d '{
    "input_file_id": "file-abc123",
    "endpoint": "/v1/chat/completions",
    "completion_window": "24h"
  }'
```

## Fine-tuning endpoints

Directory: `litellm/proxy/fine_tuning_endpoints/` (`endpoints.py`).

Mirrors the OpenAI fine-tuning API (`POST /v1/fine_tuning/jobs`, also under bare `/fine_tuning/jobs`) for creating and managing fine-tuning jobs against providers that support it, so a team can kick off and track a fine-tune without leaving the LiteLLM auth/budget boundary. Note the code marks this an "(Enterprise)" endpoint in its route `summary` and the handler raises unless `premium_user is True`, so on the OSS build you'll need to check whether your deployment has that flag before relying on it. Provider-side fine-tuning credentials are configured via a `finetune_settings`-style block resolved through `get_fine_tuning_provider_config`; check `endpoints.py` directly for the full parameter surface (only job creation was read in detail here).

```bash
curl http://localhost:4000/v1/fine_tuning/jobs \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer sk-1234" \
  -d '{
    "model": "gpt-3.5-turbo",
    "training_file": "file-abc123",
    "hyperparameters": {"n_epochs": 4}
  }'
```

## Anthropic native endpoints

Directory: `litellm/proxy/anthropic_endpoints/` (`endpoints.py`, `skills_endpoints.py`, `claude_code_endpoints/`).

`POST /v1/messages` (plus `POST /v1/messages/count_tokens` and `POST /api/event_logging/batch`) implements the Anthropic Messages API shape natively on the proxy, as opposed to going through the pass-through layer. This is the endpoint the Claude Code CLI and any Anthropic-SDK-based client should point at when you want LiteLLM's routing/fallback logic and unified logging to apply to a model configured under `model_list`, while the request/response still looks exactly like talking to `api.anthropic.com`. It also normalizes the response: the code explicitly strips the OpenAI-flavored `usage.total_tokens` field LiteLLM otherwise injects, so the response matches the real Anthropic usage schema.

```bash
curl http://localhost:4000/v1/messages \
  -H "Authorization: Bearer sk-1234" \
  -H "anthropic-version: 2023-06-01" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "claude-sonnet-4-5-20250929",
    "max_tokens": 1024,
    "messages": [{"role": "user", "content": "Hello"}]
  }'
```

`skills_endpoints.py` adds a beta Anthropic Skills API: `POST /v1/skills`, `GET /v1/skills`, `GET /v1/skills/{skill_id}` for registering and listing Claude "skills" (packaged tool/instruction bundles) through the proxy.

`claude_code_endpoints/claude_code_marketplace.py` is a separate, narrower feature: a registry/discovery layer for Claude Code plugins. Plugin metadata and git source references are stored in the LiteLLM database (the actual plugin files stay on GitHub/GitLab/Bitbucket); routes are `GET /claude-code/marketplace.json` (unauthenticated, for Claude Code's own discovery), and admin-gated CRUD at `/claude-code/plugins[/{name}][/enable|/disable]`. Useful if your team wants to run an internal Claude Code plugin marketplace behind the same proxy.

## Google native endpoints

Directory: `litellm/proxy/google_endpoints/` (`endpoints.py`, `agents_endpoints.py`).

`endpoints.py` implements the native Gemini/Google GenAI request shape so you can point Google's own SDKs at the proxy: `POST /v1beta/models/{model}:generateContent`, `:streamGenerateContent`, and `:countTokens`, each also reachable without the `/v1beta` prefix. Same rationale as the Anthropic native endpoint: you keep the exact Google request/response contract while gaining LiteLLM's key auth, budgeting, and logging.

`agents_endpoints.py` is a distinct feature: it proxies Google AI Studio's Managed Agents API (`/v1beta/agents` and friends: create, list, get, delete, list versions) so an existing Google agents workflow can point at the proxy host with just a base-URL and auth-header swap. The file's docstring is explicit that this is unrelated to the A2A agent registry described next, despite both using the word "agent." One detail worth knowing if you use it: for non-admin callers, these endpoints refuse to fall back to the proxy's shared `GOOGLE_API_KEY`/`GEMINI_API_KEY` environment credentials, since (unlike model-list-routed calls) there's no `model_list` entry gating access, so a caller-supplied `api_key` is required or the request is rejected with 401.

## Agents and the A2A (Agent-to-Agent) protocol

Directories: `litellm/proxy/agent_endpoints/` and `litellm/proxy/a2a/`.

LiteLLM can register upstream agents (LangGraph deployments, other A2A-compliant agent servers, etc.) and front them with its own auth, spend tracking, and virtual-key issuance, the same way it fronts LLM models. This is for teams that have agent backends (not just chat models) they want behind the same gateway and budget/audit boundary as everything else.

Registration flow, per `agent_endpoints/endpoints.py` and `a2a/endpoints.py`:
1. `POST /v1/a2a/discover` fetches the upstream agent's well-known agent card (tries `/.well-known/agent-card.json` and similar paths, or a LangGraph-Platform-specific query-param form) so an admin can see what the agent exposes before registering it. Proxy-admin only.
2. `POST /v1/agents` registers the agent, merging the upstream card into a LiteLLM-fronted card served at `/a2a/{agent_id}`.
3. `GET /v1/agents` lists registered agents (with semantic search support via `agent_search.py` when an embedding model is configured); `GET /v1/agents/{agent_id}` fetches one; `PATCH` and `DELETE` on the same path manage it; `POST /v1/agents/{agent_id}/make_public` (and a bulk `/v1/agents/make_public`) control visibility.
4. Once registered, the actual A2A protocol traffic is served at `GET /a2a/{agent_id}/.well-known/agent-card.json` (and the legacy `agent.json` name) and `POST /a2a/{agent_id}` / `POST /a2a/{agent_id}/message/send` (also under `/v1/a2a/{agent_id}/message/send`), per `agent_endpoints/a2a_endpoints.py`.

Sensitive fields (credentials embedded in `litellm_params`, static/extra headers, issued virtual keys) are redacted from list/get responses for non-admin callers; admins never get raw credential values back either, only a masked marker.

```bash
curl -X POST "http://localhost:4000/v1/a2a/discover" \
  -H "Authorization: Bearer <admin_key>" \
  -H "Content-Type: application/json" \
  -d '{"url": "https://upstream-agent.example.com"}'
```

Registering the discovered agent and calling it afterwards is a `POST /v1/agents` call followed by client traffic against `/a2a/{agent_id}/message/send`; see `agent_endpoints/endpoints.py` for the exact registration payload shape, since it wasn't fully enumerated here.

## Image generation endpoints

Directory: `litellm/proxy/image_endpoints/` (`endpoints.py`).

`POST /v1/images/generations` (also `/images/generations` and an Azure-compatible `/openai/deployments/{model}/images/generations`) routes image generation calls through the same `model_list`/router path as chat completions, so image models get the same key auth, budget enforcement, and logging as everything else. The file also handles multipart image-edit requests (uploading source images as `UploadFile`s converted to in-memory buffers) for providers that support image editing, not just pure generation.

```bash
curl http://localhost:4000/v1/images/generations \
  -H "Authorization: Bearer sk-1234" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "dall-e-3",
    "prompt": "A watercolor painting of a mountain lake",
    "n": 1,
    "size": "1024x1024"
  }'
```

## Credential endpoints

Directory: `litellm/proxy/credential_endpoints/` (`endpoints.py`).

Instead of pasting an API key into every `model_list` entry that uses the same provider account, you can register the credential once as a named object and reference it by name from multiple models. `POST /credentials` stores a credential (values are encrypted before being written to the database via `encrypt_value_helper`, and can also be derived from an existing model's config by passing `model_id` instead of raw values); `GET /credentials` lists them. The proxy's `CredentialAccessor` keeps an in-memory upsert of active credentials so they take effect without a full restart. The endpoint's own docstring flags it as beta ("this might change unexpectedly").

```bash
curl http://localhost:4000/credentials \
  -H "Authorization: Bearer sk-1234" \
  -H "Content-Type: application/json" \
  -d '{
    "credential_name": "my-azure-creds",
    "credential_values": {"api_key": "...", "api_base": "https://my-azure.openai.azure.com"},
    "credential_info": {"custom_llm_provider": "azure"}
  }'
```

## Discovery endpoints

Directory: `litellm/proxy/discovery_endpoints/` (`ui_discovery_endpoints.py`, plus a `README.md`).

This is not a model-discovery endpoint; per the directory's own README, it exists so the Admin UI can find out where the proxy itself is mounted. `GET /.well-known/litellm-ui-config` (and `/litellm/.well-known/litellm-ui-config` for deployments that mount the proxy under a `/litellm` sub-path) returns the proxy's base URL, server root path, SSO/auto-redirect configuration, whether the Admin UI is disabled, and (for multi-worker/control-plane deployments) the registered worker list. Useful to know about mainly because it explains an otherwise-mysterious unauthenticated `.well-known` route in your access logs; it's UI plumbing, not a general model catalog.

## Container endpoints

Directory: `litellm/proxy/container_endpoints/` (`endpoints.py`, `ownership.py`, `handler_factory.py`).

Implements the OpenAI Containers API surface (`POST /v1/containers`, also bare `/containers`) for providers whose code-execution/sandbox tools run inside a provider-managed container (OpenAI's Code Interpreter-style containers, for instance). The proxy resolves which provider handles the request via header (`custom-llm-provider`), query param, or request body, and `ownership.py` tracks which API key created which container so later operations can be scoped to their owner.

```bash
curl -X POST "http://localhost:4000/v1/containers" \
  -H "Authorization: Bearer sk-1234" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "My Container",
    "expires_after": {"anchor": "last_active_at", "minutes": 20}
  }'
```

## Analytics endpoints

Directory: `litellm/proxy/analytics_endpoints/` (`analytics_endpoints.py`, `cache_activity.py`).

This directory is small and specific: the one route found, `GET /global/activity/cache_hits` (`include_in_schema=False`, i.e. hidden from the public OpenAPI docs), backs the Admin UI's cache dashboard. It aggregates, per call type, cache hits versus successful versus failed LLM requests over a date range, filterable by key alias and model, and requires a connected database (it errors out otherwise). Treat this as UI-support plumbing rather than a general analytics API; broader spend/usage reporting lives in the management/spend endpoints covered in other chapters.

## MCP (Model Context Protocol) server support

Files: `mcp_servers.json` at the repo root, `litellm/proxy/mcp_registry.json`, `litellm/proxy/mcp_tools.py`, and the bulk of the implementation under `litellm/proxy/_experimental/mcp_server/` (`server.py`, `mcp_server_manager.py`, `rest_endpoints.py`, `discoverable_endpoints.py`, `tool_registry.py`, `toolset_db.py`, and more).

LiteLLM can act as an MCP gateway: it hosts one or more MCP servers (configured in `config.yaml` under `mcp_servers:`, or registered through the Admin UI/DB) and exposes them over the standard MCP Streamable HTTP transport, using the official `mcp` Python SDK's `StreamableHTTPSessionManager` under the hood (see the import in `_experimental/mcp_server/server.py`). That means any MCP-compliant client (Claude Desktop, Claude Code, an agent framework with MCP support) can point at your LiteLLM proxy instead of connecting to each tool server directly, and get the proxy's key auth, per-key tool access control, and logging for free.

Routes registered in `proxy_server.py`:
- `/mcp` (and its `/mcp/*` mount): the aggregate endpoint exposing every configured MCP server's tools together.
- `/{mcp_server_name}/mcp`: a single named server's tools only.
- `/toolset/{toolset_name}/mcp`: a curated subset of tools (a "toolset"), access-controlled per key via `object_permission.mcp_toolsets`.
- OAuth/device-flow and well-known discovery routes (`discoverable_endpoints.py`) for MCP servers that require their own OAuth handshake.
- A REST convenience surface in `rest_endpoints.py` (`GET /tools/list`, `POST /tools/call`, plus connection-test routes) for callers that would rather hit plain JSON endpoints than speak the full MCP protocol.

Example `config.yaml` block (from `litellm/proxy/proxy_config.yaml`):

```yaml
mcp_servers:
  wikipedia:
    transport: "stdio"
    command: "uvx"
    args: ["mcp-server-fetch"]
    description: "Fetch web pages and Wikipedia content"
  deepwiki:
    transport: "http"
    url: "https://mcp.deepwiki.com/mcp"
```

The two JSON files are directories, not runtime config: `mcp_servers.json` at the repo root and `litellm/proxy/mcp_registry.json` both list well-known third-party MCP servers (GitHub, GitLab, Atlassian, Zapier, DeepWiki, and similar) with their transport type, URL, and required environment variables, for populating an in-product "add an MCP server from a catalog" picker rather than something you edit to configure your own deployment.

```bash
curl http://localhost:4000/tools/list \
  -H "Authorization: Bearer sk-1234"
```
