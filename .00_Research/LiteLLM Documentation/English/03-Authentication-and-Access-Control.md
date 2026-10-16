# 03: Authentication and Access Control

This chapter covers how LiteLLM decides who is allowed to call your proxy and what they are allowed to do once they are in: virtual keys, the master key, the user/team/organization hierarchy, role-based access control (RBAC), SSO, SCIM, and JWT-based auth. Everything below is grounded in the code under `litellm/proxy/auth/`, `litellm/proxy/management_endpoints/`, `litellm/proxy/_types.py`, and `schema.prisma`.

## 1. The core concept: virtual keys

A virtual key is a proxy-issued API key. It is not one of your underlying provider keys (your OpenAI, Anthropic, or Bedrock credentials); it is a `sk-...` string that LiteLLM generates, hashes, and stores in its own database (`LiteLLM_VerificationToken` in `schema.prisma`, line 419). Clients authenticate to the proxy the same way they would to OpenAI:

```
Authorization: Bearer sk-...
```

LiteLLM looks up the hashed token, loads everything attached to it, and only then decides whether to forward the request to the real provider using the real provider credentials configured on the proxy side. The caller never sees or needs the underlying provider key.

### What you can attach to a virtual key

The `LiteLLM_VerificationToken` table and the `GenerateKeyRequest` / `UpdateKeyRequest` models (`litellm/proxy/_types.py`, lines 1134-1330) define what a key can carry:

| Attribute | Field(s) | Purpose |
|---|---|---|
| Budget | `max_budget`, `soft_budget`, `budget_duration`, `budget_reset_at`, `budget_limits` (multiple concurrent budget windows), `model_max_budget` (per-model budget) | Caps how much a key can spend, with an optional reset cadence |
| Rate limits | `tpm_limit`, `rpm_limit`, `max_parallel_requests`, `model_rpm_limit`/`model_tpm_limit` (per-model), `rpm_limit_type`/`tpm_limit_type` (`guaranteed_throughput`, `best_effort_throughput`, `dynamic`) | Throttles tokens/requests per minute and concurrency |
| Model access | `models`, `allowed_routes`, `allowed_passthrough_routes`, `access_group_ids` | Restricts which models and routes the key can call |
| Team / org / user attribution | `team_id`, `user_id`, `organization_id`, `project_id`, `agent_id` | Ties the key's spend and access to a hierarchy node |
| Metadata | `metadata` (free-form dict), `key_alias`, `tags` | Labeling, attribution, and cost-tagging |
| Expiration | `duration` (e.g. `30d`) on create, `expires` on the stored row | Keys can be time-boxed |
| Guardrails / policies | `guardrails`, `disable_global_guardrails`, `policies`, `prompts` | Per-key override of guardrail/policy behavior (see the guardrails chapter) |
| Object permissions | `object_permission` (MCP servers, vector stores, agents) | Scopes access to non-model resources |
| Rotation | `auto_rotate`, `rotation_interval` | Scheduled key rotation |
| Key type | `key_type`: `llm_api`, `management`, `read_only`, `default` | Restricts a key to only LLM-call routes, only management routes, or read-only routes (`litellm/proxy/_types.py`, lines 1208-1216) |

A key can also be a **service account** key (`POST /key/service-account/generate`, `litellm/proxy/management_endpoints/key_management_endpoints.py:1940`), which is not tied to a human user, for machine-to-machine use.

### Key management REST endpoints

All defined in `litellm/proxy/management_endpoints/key_management_endpoints.py`:

| Route | Method | What it does |
|---|---|---|
| `/key/generate` | POST | Create a new virtual key |
| `/key/service-account/generate` | POST | Create a non-human service-account key |
| `/key/update` | POST | Update an existing key's settings |
| `/key/bulk_update` | POST | Update many keys at once |
| `/key/delete` | POST | Revoke a key |
| `/key/info`, `/v2/key/info` | GET / POST | Inspect a key's settings and spend |
| `/key/list` | GET | List keys (filterable) |
| `/key/{key}/regenerate`, `/key/regenerate` | POST | Rotate a key's secret while keeping its settings |
| `/key/{key}/reset_spend` | POST | Reset a key's tracked spend |
| `/key/block`, `/key/unblock` | POST | Temporarily disable/re-enable a key without deleting it |
| `/key/health` | POST | Health-check a key's configured models |

The Admin UI (covered in its own chapter) is a front end over these same endpoints; nothing in the UI does anything you couldn't do by calling the API directly.

## 2. The master key

The master key is set via `LITELLM_MASTER_KEY` (env var) or `general_settings.master_key` in `config.yaml` (`litellm/proxy/proxy_server.py:5600`). It is not a row in the database: it is checked directly against the incoming `Authorization` header using a constant-time comparison (`litellm/proxy/auth/user_api_key_auth.py:1811`, `secrets.compare_digest`).

A request authenticated with the master key is always treated as `proxy_admin` with full access, including a set of **master-key-only routes** that no virtual key, regardless of role, can call: `/global/spend/reset`, `/memory-usage-in-mem-cache`, and `/memory-usage-in-mem-cache-items` (`LiteLLMRoutes.master_key_only_routes`, `litellm/proxy/_types.py:618`).

If `LITELLM_MASTER_KEY` is not set, the proxy logs a warning and treats all unauthenticated traffic as an `internal_user` with no admin access (`litellm/proxy/proxy_server.py:5609`), and the Admin UI refuses to start without one (`litellm/proxy/proxy_server.py:15802`). Because it bypasses the entire user/team/org permission model, the master key should be held by as few people as possible and used only for bootstrapping and break-glass access, not for day-to-day key issuance.

## 3. Users, teams, and organizations

LiteLLM models three levels of grouping, from `schema.prisma`:

- **`LiteLLM_UserTable`** (line 236): an individual person or account. Has its own `max_budget`, `spend`, `tpm_limit`/`rpm_limit`, `models`, and a `user_role`. A user can belong to multiple teams (`teams: String[]`) and one organization at a time (`organization_id`).
- **`LiteLLM_TeamTable`** (line 120): a group of users who share a budget and a model allow-list. Comment in the schema: "Assign prod keys to groups, not individuals." Has its own `max_budget`, `tpm_limit`/`rpm_limit`, `models`, `budget_duration`, `blocked`, and a `members_with_roles` JSON blob recording each member's role within the team.
- **`LiteLLM_OrganizationTable`** (line 86): the top-level grouping, typically a business unit or customer. Has its own budget (via `budget_id` -> `LiteLLM_BudgetTable`), `models`, and owns a set of teams and users.

Membership and per-scope spend are tracked in separate join tables:

- **`LiteLLM_TeamMembership`** (line 705): tracks a specific user's spend and budget *within* a specific team, so the same user can have a different budget on Team A than on Team B.
- **`LiteLLM_OrganizationMembership`** (line 716): tracks a user's `user_role` and spend within a specific organization (an org-scoped role, separate from that user's global `user_role`).

### How this hierarchy is used in practice

A common setup: create an **organization** per business unit, create a **team** per product/project inside it, and issue **virtual keys** scoped to that team so every key created for a project shares the team's budget and model list. This gives you:

- **Per-team budget isolation**: a marketing team's `LiteLLM_TeamTable.max_budget` is enforced independently of an engineering team's, even though both organizations share the same proxy and the same underlying provider keys.
- **Per-user attribution**: because every key can carry a `user_id`, spend logs (`LiteLLM_SpendLogs`) and daily spend aggregates (`LiteLLM_DailyUserSpend`) can be broken down by individual, even when many people share one team.
- **Org-level admin scoping**: an `org_admin` can manage teams and users inside their own organization without being able to see or touch other organizations (see RBAC below).

Budgets do not automatically cascade in a strict parent-caps-child sense: a team's `max_budget` and a key's `max_budget` are independent numeric limits that are each enforced on their own scope, plus there is a separate per-user-within-team budget (`LiteLLM_TeamMembership`) and a per-model budget (`model_max_budget`) that can all apply simultaneously to the same request. In effect, a request is checked against every budget attached to every scope it touches (key, user, team, team-membership, organization), and if any one of them is exceeded, the request is blocked.

### Management REST endpoints

| Scope | File | Representative routes |
|---|---|---|
| Users | `litellm/proxy/management_endpoints/internal_user_endpoints.py` | `POST /user/new`, `POST /user/update`, `POST /user/bulk_update`, `GET /user/list`, `GET /user/info`, `GET /v2/user/info`, `POST /user/delete`, `GET /user/available_roles` |
| Teams | `litellm/proxy/management_endpoints/team_endpoints.py` | `POST /team/new`, `POST /team/update`, `PATCH /team/{team_id}`, `POST /team/member_add`, `POST /team/member_update`, `POST /team/member_delete`, `POST /team/bulk_member_add`, `POST /team/delete`, `GET /team/info`, `GET /team/list`, `POST /team/block`/`/team/unblock`, `POST /team/model/add`/`/team/model/delete` |
| Organizations | `litellm/proxy/management_endpoints/organization_endpoints.py` | `POST /organization/new`, `PATCH /organization/update`, `GET /organization/list`, `GET /organization/info`, `POST /organization/member_add`, `PATCH /organization/member_update`, `DELETE /organization/member_delete`, `DELETE /organization/delete` |

As with keys, the Admin UI's Users/Teams/Organizations pages are a friendly front end for these same endpoints.

## 4. Role-based access control (RBAC)

### Proxy-wide roles (`LitellmUserRoles`)

Defined in `litellm/proxy/_types.py` (line 127) and assignable on `/user/new`, `/user/update`, and SSO login:

| Role | Value | Description (from code) |
|---|---|---|
| Proxy Admin | `proxy_admin` | Admin over the whole platform, has all permissions |
| Proxy Admin (View Only) | `proxy_admin_viewer` | Can log in, view all keys, view all spend, cannot change anything |
| Org Admin | `org_admin` | Admin over a specific organization; can create teams and users only within their own organization |
| Internal User | `internal_user` | Can log in, create/view/delete their own keys, view their own spend |
| Internal User (View Only) | `internal_user_viewer` | Can log in, view their own keys and spend, cannot create/delete keys |
| Team | `team` | Not user-assignable through `/user/new`; used to represent a team-scoped principal for JWT auth |
| Customer | `customer` | External end users tracked for cost purposes (`LiteLLM_EndUserTable`), not proxy operators |

Only `proxy_admin`, `proxy_admin_viewer`, `internal_user`, and `internal_user_viewer` can be explicitly set on a user via `NewUserRequest`/`UpdateUserRequest` (`litellm/proxy/_types.py:1772`); `org_admin` is granted per-organization through `LiteLLM_OrganizationMembership.user_role`, not the user's global role.

### Team-level roles

Within a team, each member has a role of either `admin` or `user` (`Member.role`, `litellm/models/team.py:40`): "'admin' users can manage team settings and members, 'user' is a regular team member." This is tracked in `LiteLLM_TeamTable.members_with_roles` and set via `/team/member_add` / `/team/member_update`.

There is also a newer, smaller internal role/identity-resolution layer in `litellm/proxy/auth/roles.py` (`Role`: `platform_admin`, `platform_viewer`, `org_admin`, `org_viewer`, `team_admin`, `team_member`; `TeamRole`: `admin`, `member`) used by an in-progress "auth seam" refactor (`litellm/proxy/auth/resolvers/`) that normalizes caller identity for newer code paths. It maps onto the same underlying `proxy_admin`/`proxy_admin_viewer`/`org_admin` values (`_ROLE_MAP`, `litellm/proxy/auth/roles.py:21`) rather than introducing new externally-facing roles; the roles table above is what you configure and see in the API/UI today.

### Enforcement

RBAC checks live in `litellm/proxy/auth/auth_checks.py`, which gates admin-only actions on `user_role == LitellmUserRoles.PROXY_ADMIN` (or `PROXY_ADMIN_VIEW_ONLY` for read access), and route-category allow-lists in `litellm/proxy/_types.py` (`LitellmRoutes`, e.g. `management_routes`, `spend_tracking_routes`, `info_routes`) that JWT auth's `enforce_rbac` and `admin_allowed_routes`/`team_allowed_routes` settings (see JWT section) apply per-role.

## 5. SSO (Single Sign-On)

The Admin UI supports logging in via SSO instead of (or in addition to) username/password. Supported providers, from `litellm/proxy/management_endpoints/ui_sso.py` and `litellm/proxy/management_endpoints/sso/`:

| Provider | How it's configured |
|---|---|
| Google Workspace | `GOOGLE_CLIENT_ID` env var (plus the usual OAuth client secret) |
| Microsoft Entra ID (Azure AD) | `MICROSOFT_CLIENT_ID` + `MICROSOFT_TENANT`; endpoints can be overridden with `MICROSOFT_AUTHORIZATION_ENDPOINT`/`MICROSOFT_TOKEN_ENDPOINT`/`MICROSOFT_USERINFO_ENDPOINT` (`litellm/proxy/management_endpoints/sso/custom_microsoft_sso.py`) |
| Generic OIDC | `GENERIC_CLIENT_ID` (works with Okta, Auth0, Keycloak, or any OIDC-compliant IdP); supports PKCE, custom headers (`GENERIC_SSO_HEADERS`), and extra IDP attributes (`GENERIC_USER_EXTRA_ATTRIBUTES`) |
| SAML 2.0 | `SAML_IDP_METADATA_URL` or inline `SAML_IDP_METADATA_XML` (`litellm/proxy/management_endpoints/sso/saml_sso.py`). Supports both SP-initiated and IdP-initiated login via HTTP-POST binding using the `python3-saml` toolkit. This is an **optional dependency**: if `python3-saml`/`xmlsec` are not installed, the SAML routes return a clear error instead of breaking proxy startup |

All providers converge on a shared post-login path, so custom logic can be layered on regardless of which IdP you use: implement `custom_sso_handler` in `litellm/proxy/custom_sso.py` to run your own code after LiteLLM retrieves the IdP identity and before the user is signed in (for example, to set a default role, budget, or team based on IdP attributes).

You can also map IdP group membership to a LiteLLM role automatically via `determine_role_from_groups` (`litellm/proxy/management_endpoints/ui_sso.py:818`), which picks the highest-privilege role (`proxy_admin` > `proxy_admin_viewer` > `internal_user` > `internal_user_viewer`) whose configured group list intersects the groups on the SSO token.

**Licensing note:** SSO login is free for up to 5 billable users. Beyond that, the proxy raises an HTTP 403 and requires an Enterprise license (`LITELLM_LICENSE` env var) to continue (`_raise_if_sso_exceeds_free_user_limit`, `litellm/proxy/management_endpoints/ui_sso.py:987`).

## 6. SCIM (automated user/group provisioning)

LiteLLM implements a SCIM v2 server at `/scim/v2` (`litellm/proxy/management_endpoints/scim/scim_v2.py`), so an identity provider (Okta, Azure AD, OneLogin, etc.) can automatically create, update, and deactivate users and groups in LiteLLM as they change in the IdP, instead of an admin manually mirroring changes.

| Endpoint | Method | Purpose |
|---|---|---|
| `/scim/v2/Users` | GET / POST | List / create users |
| `/scim/v2/Users/{user_id}` | GET / PUT / DELETE | Get, update, or remove a user |
| `/scim/v2/Groups` | GET / POST | List / create groups (mapped to LiteLLM teams) |
| `/scim/v2/Groups/{group_id}` | GET / PUT / DELETE | Get, update, or remove a group |

Mapping: SCIM User ID -> `user_id`, SCIM User Email -> `user_email`, SCIM group membership -> LiteLLM user/team relationships; SCIM Group ID -> `team_id`, SCIM Group Display Name -> `team_alias`.

**This is an Enterprise-only feature.** Every route in `scim_v2.py` is gated by `Depends(_premium_user_check)` (line 264) and the router is explicitly tagged `"SCIM v2 (Enterprise Only)"` in the source. It requires an active Enterprise license the same way SSO-beyond-5-users does.

## 7. JWT-based auth

As an alternative (or supplement) to distributing static virtual keys, LiteLLM can validate JWTs directly, so a caller's own identity-provider-issued access token (e.g. an Entra ID or Okta access token) authorizes the request without ever generating a proxy-specific key. Enable it with:

```yaml
general_settings:
  enable_jwt_auth: true
```

(`litellm/proxy/auth/user_api_key_auth.py:1317`). The proxy fetches and caches the IdP's public JWKS keys (`JWT_PUBLIC_KEY_URL` env var, `litellm/proxy/auth/handle_jwt.py:894`) to verify signatures, with a configurable TTL (`public_key_ttl`, default 600s) and a stale-key grace period (`public_key_stale_ttl`) if the IdP becomes unreachable.

Behavior is configured through `litellm_settings.litellm_jwtauth`, modeled by `LiteLLM_JWTAuth` (`litellm/proxy/_types.py:4772`). Key options:

- **Claim mapping**: `user_id_jwt_field`, `user_email_jwt_field`, `team_id_jwt_field` (default `client_id`), `team_ids_jwt_field`, `org_id_jwt_field`, `end_user_id_jwt_field` tell LiteLLM which JWT claims correspond to which internal entities.
- **Role mapping**: `roles_jwt_field` + `role_mappings`, or the older `admin_jwt_scope`/`team_jwt_scope`, translate JWT scopes/claims into `LitellmUserRoles`.
- **RBAC enforcement**: `enforce_rbac: true` requires every route to match an explicit allow-list (`admin_allowed_routes`, `team_allowed_routes`, `public_allowed_routes`).
- **Auto-provisioning**: `team_id_upsert`, `user_id_upsert`, and `upsert_sso_user_to_team` let LiteLLM create the corresponding team/user row on first sight of a new JWT identity instead of requiring it to be pre-created.
- **UserInfo fallback**: `oidc_userinfo_enabled` + `oidc_userinfo_endpoint` let LiteLLM call the IdP's UserInfo endpoint for identity fields not present in the JWT itself.
- **JWT-to-virtual-key mapping**: `virtual_key_claim_field` looks up a specific claim (e.g. `sub`) against `LiteLLM_JWTKeyMapping` (`schema.prisma:483`) to resolve a JWT to a pre-existing virtual key's settings (budget, models, etc.), with `unregistered_jwt_client_behavior` controlling what happens for an unmapped claim value (fall back to team-based auth, reject, or auto-register).

JWT auth is not gated behind an Enterprise license check in the code reviewed; it is a standard proxy configuration option.

## 8. Putting it together

For a fresh deployment, a typical bootstrap sequence is:

1. Set `LITELLM_MASTER_KEY` and keep it restricted to a small number of operators.
2. Use the master key once to create your first `proxy_admin` user (`POST /user/new`), or configure SSO/SCIM so day-to-day admins log in with their own identity instead of sharing the master key.
3. Create organizations for major business units (`POST /organization/new`), teams under each for projects (`POST /team/new`), and issue virtual keys scoped to the appropriate team (`POST /key/generate`) for each application or user that needs to call a model.
4. Set budgets and rate limits at whichever level (key, user, team, org) matches how you want spend isolated, and rely on `LiteLLM_SpendLogs`/`LiteLLM_DailyUserSpend` for attribution.

The Admin UI (its own chapter) exposes all of this through forms; every action it takes maps to one of the REST endpoints listed above.
