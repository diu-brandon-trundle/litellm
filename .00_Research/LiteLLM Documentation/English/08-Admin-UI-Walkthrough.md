# 08. Admin UI Walkthrough

This chapter is a page-by-page tour of the LiteLLM Admin UI, the Next.js dashboard most people who touch this proxy will actually use. It is built from the source in `ui/litellm-dashboard/src`, and every section below names the component file(s) it is based on so you (or a future contributor) can go verify or extend the behavior directly.

The dashboard is served at `<your-proxy-url>/ui` (for example `https://<your-alb-dns>/ui` on the AWS deployment this team stood up with Terraform). The left sidebar is defined in one place, `ui/litellm-dashboard/src/components/leftnav.tsx`, which groups every page into five sections: AI Gateway, Observability, Access Control, Developer Tools, and Settings. This chapter follows roughly that grouping, front-loaded with the pages a brand-new admin needs first.

## First Login

**Source**: `ui/litellm-dashboard/src/app/login/LoginPage.tsx`, `ui/litellm-dashboard/src/app/(dashboard)/admin-panel/_components/AdminPanel.tsx`

When you open the UI for the first time, you land on `/ui/login`. The page checks `useUIConfig()` for how the proxy is set up before it renders anything:

- If the admin has set `DISABLE_ADMIN_UI=True`, the page shows an "Admin UI Disabled" card and stops there.
- If you already have a valid, unexpired session cookie, it redirects you straight into the dashboard (or back to whatever page you had bookmarked, via a stored "return URL").
- If SSO is configured and `AUTO_REDIRECT_UI_LOGIN_TO_SSO=true`, it redirects straight to the SSO flow instead of showing the form.

Otherwise you get a login card with two ways in:

1. **Username and password (master key login)**. By default the username is `admin` and the password is whatever you set as the proxy's `MASTER_KEY`. This is the login path you will use immediately after a fresh Terraform deploy, before any SSO or per-user accounts exist. The form posts to the proxy's login endpoint through the `useLogin()` hook.
2. **Login with SSO**. This button is disabled (with a tooltip explaining why) until SSO has actually been configured on the proxy; once configured it redirects to `<proxy>/sso/key/generate`, and the callback exchanges a one-time code for a session.

If your deployment runs a "control plane" with multiple backing workers, the login page also shows a **Worker** selector so you can point your session at a specific worker before authenticating.

Once logged in as the master key user, go to **Settings > Admin Settings > SSO Settings** (covered below) to wire up real SSO and stop relying on the master key for day-to-day logins. There is also a note on the login card itself: `Login without SSO` links to `<proxy>/fallback/login`, which is the escape hatch if SSO ever locks everyone out.

### Inviting additional users (first-run alternative to SSO)

**Source**: `ui/litellm-dashboard/src/components/onboarding_link.tsx`, `ui/litellm-dashboard/src/app/onboarding/OnboardingForm.tsx`

Before SSO is set up, the way to bring a second admin or user in without sharing the master key is the **Internal Users** page's invite flow (`CreateUserButton` / `invitationCreateCall`). Creating a user there can generate an invitation link that points at `/ui/onboarding?invitation_id=...`. Opening that link shows a "set your password" form (`OnboardingForm`, variant `signup`); the same flow with variant `reset_password` handles password resets. Submitting the form claims the invite, clears any stale session cookies from the inviting admin, and logs the new user in directly.

## Virtual Keys Page

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/api-keys/ApiKeysDashboard.tsx`, `ui/litellm-dashboard/src/components/VirtualKeysPage/VirtualKeysTable.tsx`, `ui/litellm-dashboard/src/components/organisms/create_key_button.tsx`, `ui/litellm-dashboard/src/components/templates/key_info_view.tsx`

This is the home page of the dashboard (route `api-keys`, labeled "Virtual Keys" in the sidebar). A virtual key is the credential your applications send in the `Authorization` header when calling the gateway; it is distinct from the proxy's master key.

**What you see**: a server-side-paginated, sortable, searchable table of every key (`VirtualKeysTable`), with columns for alias, owner, team, spend, budget, models, and status. You can filter by team, organization, user ID, or key ID from a filter drawer, and search by alias or key ID.

**Creating a key** (the "+ Create New Key" button, `create_key_button.tsx`) opens a form with these fields:
- **Owned by**: you, a service account, or another user (searchable by email)
- **Organization** and **Team** the key belongs to
- **Project** (if your instance has Projects enabled)
- **Key alias** (a human-readable name)
- **Models** the key is allowed to call (leave empty to inherit the team's allowed models)
- **Key type**: default, `llm_api`, or `management`
- **Max Budget (USD)** and **Budget Duration** (reset cadence, e.g. daily/monthly)
- **TPM limit** and **RPM limit**, each with a limit-type toggle
- **Throttle on budget exceeded** and **Enable prompt caching** toggles
- **Guardrails** to attach, plus a **Disable global guardrails** switch
- **Policies** and **Prompts** to attach (see the Guardrails and Developer Tools sections below)
- **Access Groups** the key inherits
- **Allowed pass-through routes** and **Allowed vector stores**
- **Metadata** (freeform JSON) and **Tags**
- **Allowed MCP servers/groups** and per-tool **MCP tool permissions**
- **Allowed agents/groups**
- **Duration** (key expiration, e.g. `30d`)

**Viewing a key**: clicking a row opens `KeyInfoView`, which shows full key details, usage, and lets an admin edit the same fields listed above or regenerate/rotate the key.

**Revoking a key**: deletion is available from the key's detail view or table row actions; a revoked/deleted key stops authenticating immediately.

### How to create your first key

1. Go to **Virtual Keys** (it is the default page after login).
2. Click **+ Create New Key**.
3. Pick who the key is **Owned by** (yourself is the simplest choice for a first key) and, if you already created one, a **Team**.
4. Give it a **Key alias** so you recognize it later (e.g. `my-first-test-key`).
5. Leave **Models** empty to inherit whatever the team/owner already allows, or pick specific models to restrict it further.
6. Set a **Max Budget (USD)** if you want spend capped, and a **Duration** if the key should expire automatically.
7. Click create. The full key string is shown once, copy it immediately, it is not stored anywhere retrievable afterward.
8. Test it from a terminal (`curl <proxy>/chat/completions -H "Authorization: Bearer <key>" ...`) or from the **Playground** page's Chat tab.

## How to add your first model deployment

1. Go to **Models + Endpoints > Add Model**.
2. Choose a **Provider** (e.g. Anthropic, OpenAI, Bedrock).
3. Pick the **model name(s)** for that provider from the list that populates once a provider is chosen.
4. Either paste the provider's API key directly, or select a previously-saved entry from **LLM Credentials** if you already stored one.
5. Leave the advanced settings (custom `api_base`, team scoping, access groups) alone unless you have a specific reason to change them.
6. Submit, then switch to the **All Models** tab and confirm the new deployment shows a healthy status (or run it explicitly from the **Health Status** tab).
7. Verify it from the **Playground**'s Chat tab by selecting the new model and sending a message.

A query-string prefill is supported: navigating to `/ui/api-keys?create=true&team_id=...&key_alias=...&models=...` auto-opens the create-key modal pre-filled with those values, which is how other pages (like Teams) deep-link into "create a key for this team."

## Models + Endpoints Page

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/models-and-endpoints/page.tsx` and its `panels/` and `components/` subfolders

This page (route `models-and-endpoints`, sidebar label "Models + Endpoints") is a tabbed workspace for everything related to model deployments. The tab set is role-gated: internal users who can create models see fewer tabs than proxy admins. Full tab list:

- **All Models / Your Models** (`AllModelsPanel`): every model deployment registered on the proxy, with health/status, provider, and access-group info. Clicking a row opens `ModelInfoView` to edit or delete that specific deployment.
- **Add Model** (`AddModelPanel` / `AddModelForm`): the form to register a new deployment. You pick a **Provider** (OpenAI, Anthropic, Bedrock, Azure, Vertex AI, etc., the same catalog used everywhere provider dropdowns appear, from `provider_info_helpers.tsx`), then the **model name(s)** for that provider, an optional **LiteLLM credential** to reuse stored provider credentials instead of retyping API keys, and advanced settings (custom `api_base`, extra `litellm_params`, per-model access groups, and team scoping so only a specific team's admins can use the new deployment).
- **Auto-Routers** (beta) (`AutoRoutersTabPanel`): configure a routing group that automatically picks among several underlying models (see the automatic-routing chapter for the mechanics; this tab is the UI for creating/editing them).
- **LLM Credentials** (`LlmCredentialsPanel`): a vault of named, reusable provider credentials so you don't have to paste an API key into every model's form.
- **Pass-Through Endpoints** (`PassThroughPanel`, covered in its own section below).
- **Health Status** (`HealthStatusPanel`): runs and displays health checks against configured deployments.
- **Model Retry Settings** (`ModelRetrySettingsPanel`): configure retry behavior per model/provider.
- **Model Group Alias** (`ModelGroupAliasPanel`): map a friendly alias (e.g. `gpt-4o`) to one or more underlying deployments.
- **Model Access Group Budgets** (beta) (`AccessGroupBudgetsPanel`): set spend budgets scoped to a model access group rather than a single key or team.
- **Price Data Reload** (`PriceDataPanel`): reload LiteLLM's model pricing/context-window table (the same data backing cost tracking) without restarting the proxy.

If you are not a proxy admin but you are a team admin, this page still shows "Add Model" (scoped to teams you administer) with the narrower "Add models for teams you are an admin for" description.

## Teams Page

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/teams/page.tsx`, `ui/litellm-dashboard/src/components/Teams.tsx`, `ui/litellm-dashboard/src/components/TeamSSOSettings.tsx`

Teams group users and keys together for shared budgets and shared model access; this is the level most orgs use for cost allocation. The page title reads "Manage teams, members, and their access to models and budgets."

**Creating a team** opens a form with:
- **Team Name** and **Organization** it belongs to
- **Models** the team can access
- **Max Budget (USD)** and **Reset Budget** (duration)
- **Tokens per minute limit (TPM)** and **Requests per minute limit (RPM)**
- **Metadata** (freeform JSON)
- Per-member defaults: **team member budget**, **team member key duration**, **team member RPM limit**, **team member TPM limit**, these become the defaults applied to keys members create for themselves under this team
- **Secret Manager Settings** (JSON, e.g. pointing at a Vault namespace/mount/path prefix for the team's own credentials)
- **Guardrails** to attach (with a **Disable global guardrails** override), **Policies**
- **Access Groups**, **Allowed vector stores**, **Allowed pass-through routes**
- **Allowed MCP servers/groups**, **Allowed agents/groups**
- **Search tools** access (empty means all allowed)

**Managing an existing team**: clicking into a team shows its members (add/remove users, assign a team-level role), its keys, and lets an admin edit any of the fields above. Deleting a team is available with a confirmation dialog.

**Team SSO Settings** (`TeamSSOSettings.tsx`) is a related panel for premium/enterprise setups that maps SSO group claims to automatic team membership, so users are dropped into the right team automatically when they first log in via SSO.

### How to create a team with a shared budget

1. Go to **Teams** and click the create button.
2. Enter a **Team Name** and, if you have organizations set up, the **Organization** it belongs to.
3. Pick the **Models** the whole team should be able to call.
4. Set **Max Budget (USD)** and **Reset Budget** (for example, a monthly reset) so every key created under this team draws from one shared spend cap.
5. Optionally set per-member defaults (**team member budget**, **team member key duration**) so members creating their own keys under this team get sane limits automatically.
6. Save, then open the team and use its **+ Create New Key** shortcut (or the Virtual Keys page with `team_id` pre-filled) to issue keys against the new team.

## Users and Organizations

### Internal Users

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/users/page.tsx` and `ui/litellm-dashboard/src/app/(dashboard)/users/_components/` (`view_users.tsx`, `user_edit_view.tsx`, `view_users/UsersTable.tsx`, `bulk_create_users_button.tsx`, `BulkEditUsers.tsx`, `default-user-settings/DefaultUserSettingsForm.tsx`)

This page (sidebar label "Internal Users", admin-only) lists every user known to the proxy, server-paginated and searchable. From here you can:

- **Invite a single user** (`CreateUserButton`), setting **User ID**, **Email**, **User Alias**, **Role**, **Models**, **Max Budget**, **Budget Duration**, **Metadata**, and **MCP servers/groups** the user can reach. Successful invites can produce a shareable onboarding link (see First Login above).
- **Bulk-create users** (`bulk_create_users_button.tsx`) for onboarding many people at once (e.g. via CSV-style paste).
- **Bulk-edit users** (`BulkEditUsers.tsx`): select multiple rows and change role, budget, or model access for all of them together.
- **Set default settings for new users** (`DefaultUserSettingsForm.tsx`): the baseline budget/model access applied to anyone who is auto-created (for example, the first time someone logs in through SSO without having been explicitly invited).
- **Delete a user** with a confirmation modal.

**Roles** you can assign (from `utils/roles.ts`): `Admin` / `proxy_admin` (full read/write), `Admin Viewer` / `proxy_admin_viewer` (proxy-admin read parity, no writes), `Org Admin` (admin rights scoped to an organization), `Internal User` (can create their own keys and use assigned models), and `Internal Viewer` (read-only internal user). The sidebar itself is filtered by these roles: an `Internal User` never sees Organizations, Access Groups, or Settings, for example.

### Organizations

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/organizations/page.tsx`, `ui/litellm-dashboard/src/app/(dashboard)/organizations/_components/OrganizationsPanel.tsx`

Organizations sit a level above teams (an org can contain many teams). This page is explicitly gated: `OrganizationsPanel` renders a "This is a LiteLLM Enterprise feature, and requires a valid key to use" message with a link to LiteLLM's pricing page if `premiumUser` is not true. With a premium/enterprise key, `Admin` and `Org Admin` users can create organizations, and each organization view lets you edit its alias, assign an org-level budget and model list, and see every team inside it. Deleting an organization asks for confirmation first.

### Access Groups

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/access-groups/_components/AccessGroupsPage.tsx`

An access group is a reusable bundle: a name plus a set of models, MCP servers, and agents, that can then be attached to keys or teams in one shot instead of listing the same models everywhere. This page (proxy-admin write access, everyone with access can view) lists, searches, creates, and deletes access groups, and shows which keys/teams currently reference each one.

### Budgets

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/budgets/_components/budget_panel.tsx`

Separately from the per-key/per-team budget fields described above, this page manages named, reusable **budget objects** (max spend + reset period) that can be assigned to multiple keys or end users at once, so a change to the shared budget updates everywhere it's used. The page also ships copy-paste starter snippets (a curl command to create an end user under a budget, a chat-completions curl call, and an OpenAI Python SDK example) so you can see exactly how a budget object is referenced from client code.

### Projects (beta)

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/projects/_components/ProjectsPage.tsx`

Projects are a lighter-weight grouping than teams, scoped under a team, for organizing keys by sub-initiative. The page lists projects with search, shows the owning team's alias, and supports creating new projects and drilling into a project's detail view.

## Usage / Analytics Pages

### Usage

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/usage/_components/components/UsagePageView.tsx` and its `EntityUsage/`, `EndpointUsage/` subfolders

This is the main spend/usage dashboard (sidebar "Usage"). It queries the proxy's daily-activity aggregate endpoints so it stays fast even with 1M+ spend log rows. Key elements:

- A **view selector** (`UsageViewSelect`) switching between Global (all traffic), My Usage, Team, Organization (if you can view org usage), and per-user views.
- A **date range picker** (`AdvancedDatePicker`) driving every chart on the page.
- Spend and request-count bar/line charts, broken down by day.
- **Top Models**, **Top Keys**, and **Spend by Provider** views, each with a configurable "top N" limit.
- **Endpoint Usage** (`EndpointUsage/`): which API routes (chat completions, embeddings, etc.) are being hit and how much they cost.
- Filters for **tags** and, if agents are enabled, **agent activity** breakdowns (`UserAgentActivity`).
- An **AI chat panel** (`UsageAIChatPanel`) that lets you ask natural-language questions about the usage data currently on screen.
- **Export**: the header exposes both a generic **Export** button (`EntityUsageExportModal`, covered next) and, if configured, a **CloudZero** export shortcut.

### Entity Usage Export

**Source**: `ui/litellm-dashboard/src/components/EntityUsageExport/EntityUsageExportModal.tsx`

This modal is reused across usage views to export the currently-filtered spend data. You choose an **export scope** (daily breakdown vs. a summary), an **export format** (CSV or JSON), and the export runs entirely client-side against the data already loaded (`utils.ts` builds the CSV/JSON from `spendData`, mapping team IDs to their aliases along the way). It is a convenience export for spreadsheets or a quick data dump, not a scheduled/recurring integration.

### CloudZero Cost Tracking

**Source**: `ui/litellm-dashboard/src/components/CloudZeroCostTracking/CloudZeroCostTracking.tsx`, `CloudZeroCreateModal.tsx`

CloudZero is a third-party cloud-cost-analytics platform; this panel (surfaced both under **Logging & Alerts** and inside the Usage export flow) lets you connect LiteLLM's spend data to it. With no integration configured you see an empty-state card ("Connect your CloudZero account to start tracking and analyzing your cloud costs directly from LiteLLM"). Creating one asks for your **CloudZero API Key**, **Connection ID**, and optionally a **Timezone** override; once created, `CloudZeroIntegrationSettings` shows the active connection and lets you edit or remove it. This is a one-way push of LiteLLM spend data into CloudZero's cost dashboards, it is not itself a place to view charts.

### Cost Optimization (beta)

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/cost-optimization/_components/CostOptimizationView.tsx`

A newer page (badged "beta" in the sidebar) that analyzes historical usage and suggests cheaper model substitutions or configuration changes to reduce spend, surfaced next to a feedback banner so early users can react to the suggestions.

### Old Usage

**Source**: sidebar entry under **Developer Tools > Experimental**, route `old-usage`

The previous, pre-aggregate-table usage dashboard, kept around under "Experimental" for anyone who relied on its exact layout during the migration to the new `Usage` page. New setups should use the Usage page described above.

## Guardrails Pages

### Guardrails (configuration)

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/guardrails/_components/GuardrailsPanel.tsx` and its many subfolders (`content_filter/`, `custom_code/`, `pii_configuration.tsx`, `tool_permission/`, `llm_judge/`)

This page (sidebar "Guardrails") is where you attach content-safety and compliance checks to the gateway. The full guardrail data model, hook points (pre-call/post-call/during-call), and supported providers are covered in the dedicated Guardrails chapter; this section only covers what the UI itself lets you do.

- **Guardrail table**: every configured guardrail, its mode (e.g. `pre_call`, `post_call`), and provider, with a detail view (`GuardrailInfoView`) per guardrail.
- **+ Add Guardrail** (`add_guardrail_form.tsx`): a form covering provider selection, per-provider fields (`guardrail_provider_fields.tsx`), PII detection configuration (`pii_configuration.tsx`, `pii_components.tsx`), content-filter category/keyword/pattern management (`content_filter/`, including custom keyword lists, regex patterns, and per-category thresholds), tool-permission rules for agentic use cases (`tool_permission/ToolPermissionRulesEditor.tsx`), and LLM-judge-based guardrails (`llm_judge/LLMJudgeFields.tsx`).
- **Guardrail Garden** (`guardrail_garden.tsx`): a searchable card gallery of pre-built guardrail templates, both LiteLLM's own built-ins and partner-provider templates, so you can pick a template card and get a mostly-filled-in form instead of starting blank.
- **Add via Custom Code** (`custom_code/CustomCodeModal.tsx`): write a custom guardrail as inline code rather than picking a provider.
- **Guardrail Test Playground** (`GuardrailTestPlayground.tsx`, `GuardrailTestPanel.tsx`): send a sample prompt/response through a guardrail before wiring it into production traffic, and see the pass/fail result (`GuardrailTestResults.tsx`).
- **Team Guardrails tab** (`TeamGuardrailsTab.tsx`): view/attach guardrails scoped to a specific team.

#### How to add a guardrail from a template

1. Go to **Guardrails** and click **+ Add Guardrail**.
2. Switch to the **Guardrail Garden** view and search or browse the card gallery (LiteLLM built-ins and partner providers are both listed).
3. Pick a card, for example a PII-detection or prompt-injection template, and open its detail view.
4. Fill in the few fields the template still needs (usually just a provider API key or a threshold), then save. The new guardrail immediately appears in the guardrail table.
5. Attach it to a key or team (from the Virtual Keys or Teams create/edit forms' **Guardrails** field) so it actually runs against traffic; creating a guardrail on this page does not by itself apply it anywhere.
6. Before trusting it in production, use **Guardrail Test Playground** to send a sample prompt through it and confirm it behaves as expected, then check back on **Guardrails Monitor** after some real traffic to see its hit rate.

### Guardrails Monitor

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/guardrails-monitor/_components/GuardrailsMonitorView.tsx`, `GuardrailsOverview.tsx`, `GuardrailDetail.tsx`, `ScoreChart.tsx`

A separate, capability-gated page (`viewGuardrailUsage`) for *observing* guardrails already in production, rather than configuring them. The overview lists every guardrail with hit counts over a selectable date range; drilling into one guardrail (`GuardrailDetail`) shows a score-over-time chart (`ScoreChart`) and a usage breakdown (`GuardrailUsageBreakdown`) so you can see how often it is blocking/flagging traffic and adjust thresholds accordingly. `EvaluationSettingsModal.tsx` lets you tune the sampling/evaluation settings behind these metrics.

## SSO / SCIM Settings

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/admin-panel/_components/AdminPanel.tsx` (route `admin-panel`, sidebar "Admin Settings"), `ui/litellm-dashboard/src/components/Settings/AdminSettings/SSOSettings/`, `ui/litellm-dashboard/src/components/SCIM.tsx`

The Admin Settings page is a tabbed panel; the tabs relevant to identity are:

- **SSO Settings**: the current, non-deprecated place to configure SSO. Add/edit/delete SSO provider configs (Google, Microsoft, or a generic OIDC/SAML provider) through modals (`AddSSOSettingsModal`, `EditSSOSettingsModal`, `DeleteSSOSettingsModal`), and set up **Role Mappings** (`RoleMappings.tsx`) that translate an identity provider's group/role claims into a LiteLLM role (Admin, Internal User, etc.) automatically at first login.
- **Security Settings** (legacy): still functional but explicitly marked deprecated in favor of the SSO Settings tab above. It also holds two settings that have not moved yet:
  - **Allowed IPs**: an enterprise/premium feature restricting which source IPs may reach the UI/API; add or remove IPs from a simple list dialog.
  - **UI Access Control** (`UIAccessControlForm.tsx`): another premium feature, restricting which pages of the Admin UI are visible to non-admin roles.
- **SCIM**: `SCIMConfig` (`components/SCIM.tsx`) manages SCIM provisioning, so an external identity provider (Okta, Azure AD, etc.) can automatically create/update/deactivate LiteLLM users and group memberships without an admin doing it by hand in the Users page.

An informational banner on this page always reminds you that a non-SSO login path still exists at `<proxy>/fallback/login`, so you can't lock yourself out by misconfiguring SSO.

### How to turn on SSO for the first time

1. Log in with the master key (username `admin`, password your `MASTER_KEY`) since no other login method exists yet.
2. Go to **Settings > Admin Settings > SSO Settings** and click to add a new SSO configuration.
3. Pick your identity provider type (Google, Microsoft, or generic OIDC/SAML) and fill in the client ID/secret and any provider-specific fields from the modal.
4. Save, then set up **Role Mappings** so a claim/group from your identity provider maps to a LiteLLM role (for example, mapping an `engineering-admins` group to `Admin`).
5. Log out and confirm the login page now shows an enabled **Login with SSO** button, then test it end to end before telling your team to switch over.
6. Keep the master key credentials somewhere safe: `<proxy>/fallback/login` is your recovery path if the SSO configuration is ever broken.

## Pass-Through Endpoint Settings

**Source**: `ui/litellm-dashboard/src/components/PassThroughSettings/PassThroughSettings.tsx`, surfaced as the **Pass-Through Endpoints** tab on the Models + Endpoints page

A pass-through endpoint forwards requests hitting a custom path on your proxy straight through to another upstream URL, optionally with LiteLLM features layered on top. Each endpoint (`passThroughItem`) is configured with:

- **Path**: the route on your LiteLLM proxy that should trigger the pass-through
- **Target**: the upstream URL requests get forwarded to
- **Headers**: static headers injected into the forwarded request (e.g. an upstream API key)
- **Include subpath**: whether nested paths under `path` are also forwarded
- **Cost per request**: a flat cost to attribute to this endpoint for spend tracking
- **Timeout**
- **Auth**: whether LiteLLM's own key auth is enforced on this route
- **Methods**: which HTTP methods are allowed through
- **Guardrails**: request/response fields to run guardrail checks against, per guardrail
- **Default query params**: query parameters appended automatically

This is the mechanism you'd use to expose, say, a vendor's native REST API through the same gateway/domain as your LLM traffic, while still getting LiteLLM's auth and cost accounting on it. Deleting an endpoint asks for confirmation; clicking one opens `PassThroughInfoView` to edit it.

## Alerting Settings

**Source**: `ui/litellm-dashboard/src/components/settings.tsx` (rendered at route `logging-and-alerts`, sidebar "Logging & Alerts")

This page is a tabbed panel covering both logging integrations and alerting in one place:

- **Logging Callbacks** (`LoggingCallbacksTable`): add/edit/delete/test observability integrations (Datadog, Langfuse, Slack, generic webhooks, and the rest of LiteLLM's supported callback providers). Adding one lets you pick a callback from a searchable combobox, then fills in that callback's specific dynamic parameters (API keys, endpoints, etc.) with the right input type (password, select, number) per field. A **Test** action per callback triggers a health check.
- **CloudZero Cost Tracking**: the same panel described in the Usage section above, also reachable from here.
- **Alerting Types**: a table of alert categories, each with an on/off switch and a **Webhook URL** field. Categories include LLM exceptions, LLM responses too slow, LLM requests hanging, budget alerts, user spend thresholds, user-spend anomaly detection, DB exceptions, weekly/monthly spend reports, outage alerts, region outage alerts (enterprise-only), and model deprecation warnings. Alerts post to any Slack-compatible incoming webhook (Slack, Rocket.Chat, Mattermost, etc.); a **Test Alerts** button fires a real test notification. This is the page you'd use to route proxy alerts into a Slack channel.
- **Alerting Settings** (`AlertingSettings`): fine-tune Slack alerting internals (thresholds, batching) via a dynamically generated form driven by the proxy's own `alerting_args` schema.
- **Email Alerts** (`EmailSettings`): configure email-based notifications (SMTP settings, which events trigger an email).
- **MS Teams Alerts** (`MSTeamsSettings`): the Microsoft Teams equivalent of the Slack webhook integration.

### How to route budget alerts to Slack

1. Create an incoming webhook URL for a Slack channel (Slack's own `api.slack.com/messaging/webhooks` page, linked directly from this tab).
2. Go to **Logging & Alerts > Alerting Types**.
3. Paste the webhook URL into the row for **Budget Alerts (API Keys, Users)** (and any other alert types you want, like **LLM Exceptions** or **Outage Alerts**).
4. Toggle the switch on for each alert type you pasted a webhook into.
5. Click **Save Changes**, then click **Test Alerts** to confirm a message actually lands in the Slack channel before relying on it.

## Tools / Agents / MCP Pages

### Agentic > Agents

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/agents/_components/AgentsPanel.tsx`, `add_agent_form.tsx`

An "agent" here is a registered, callable agent definition (not a raw model), for example a Claude Code-style coding agent or a custom agent backend that the proxy can dispatch requests to like any other model target. This page lists registered agents with health-check status, and lets you delete one (with a confirmation dialog) or run a health check on demand. **Add Agent** is a multi-step form:

- Choose an **agent type** (a specific supported integration, shown with its logo, or a "GENERIC" custom type)
- **Agent Name** and **Description**
- Per-type connection fields (rendered dynamically per selected agent type)
- **Team** the agent belongs to
- **Key assignment**: either create a new dedicated key for this agent (recommended, with its own alias) or attach an existing key by searching for it
- **Entitlement models** and **entitlement agents** the agent is allowed to use (leave empty for "all")
- **Allowed MCP servers/groups**
- **Guardrails** to attach
- Rate/budget fields (requests-per-minute-style and dollar-budget-style inputs)

### Agentic > Workflow Runs (deprecated)

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/workflows/WorkflowRuns.tsx`

Shows a table of automated workflow runs (status: pending/running/paused/completed/failed) with per-run event timelines, PR links, and worktree paths where applicable. The page currently renders a deprecation banner, so treat it as read-only history rather than a page to build new automation around.

### Agentic > Memory (deprecated)

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/memory/_components/MemoryView.tsx`

A searchable, paginated table of stored "memory" records (create/edit/delete, with a detail drawer per row) used by agent integrations that persist state between calls. Like Workflow Runs, this page now carries a deprecation banner.

### MCP Servers

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/mcp-servers/_components/mcp_servers.tsx`, `CreateMCPServer.tsx`

MCP (Model Context Protocol) servers are external tool providers your models can call through the gateway. This page lists connected MCP servers as cards (`MCPServerCard`) with connection status, and **Create MCP Server** covers:

- **Server Name**, **Alias**, **Description**, **GitHub / Source URL**
- **Transport Type**: `http`, `sse`, `stdio`, or an OpenAPI-spec-based connector (`OpenAPIFormSection`, `OpenAPIQuickPicker` for picking a known spec)
- **MCP Server URL** (for http/sse transports) or a full **stdio configuration** (command/args/env, for locally-spawned MCP servers)
- **Max concurrent requests**
- **Authentication**: none, OAuth2 (with token-exchange and DCR-bridge options for enterprise IdPs), AWS SigV4, or client-forwarded-token modes
- Network settings (`MCPNetworkSettings`) and permission management (`MCPPermissionManagement`, controlling which keys/teams can call this server's tools)
- **Import MCP Servers** (`ImportMCPServers.tsx`) to bulk-import a connector config instead of filling the form by hand
- A **Toolsets** tab (`MCPToolsetsTab`) grouping an MCP server's individual tools, and a **Tool Test Panel** (`ToolTestPanel.tsx`) to invoke a tool directly from the UI and see the raw response
- Cost configuration per MCP server/tool (`mcp_server_cost_config.tsx`) if you want to attribute a dollar cost to MCP tool calls in spend reporting

### Tools > Search Tools

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/search-tools/_components/CreateSearchTools.tsx`

Search tools wire a hosted web-search provider (its logo/name shown from `searchProviderLogoMap`) into the gateway so models can be given search as a tool. Creating one asks for a **Search Tool Name**, a **Search Provider** (chosen from whatever providers the proxy backend reports as available), an **API Key** for that provider, and an optional **Description**. A built-in tester (`SearchToolTester.tsx`, `SearchConnectionTest.tsx`) lets you fire a live test query before saving.

### Tools > Vector Stores

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/vector-stores/_components/VectorStoreForm.tsx`, `S3VectorsConfig.tsx`, `IndexesTab.tsx`

Vector stores back retrieval-augmented workflows. Creating one asks for a **Provider** (Bedrock Knowledge Bases, PGVector via LiteLLM's own bundled server, S3 Vectors, and others from `VectorStoreProviders`), the **Vector Store ID** from that provider, a **Name** and **Description**, and optionally a stored **LiteLLM credential** to use for authenticating to the provider (e.g. a Bedrock API key). Provider-specific fields appear dynamically once a provider is chosen. Tabs on this page also expose **Indexes** (for providers with a separate index concept, e.g. S3 Vectors) and a **Documents** table for stores that support browsing ingested documents, plus a **Test** tab (`TestVectorStoreTab.tsx`) to run a sample retrieval query.

### Tools > Tool Policies

**Source**: `ui/litellm-dashboard/src/components/ToolPoliciesView.tsx`, `ToolDetail.tsx`

A capability-gated (`viewToolPolicies`), admin-only page that lists every tool the proxy knows about (from MCP servers, search tools, etc.) and lets you drill into a specific tool (`ToolDetail`) to see and constrain how it can be invoked, for example restricting which arguments or argument values are permitted, independent of which key/team is calling it. Non-admins see a plain "only available to admin users" message instead of the panel.

## Chat Playground

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/playground/page.tsx` and its `components/` subfolder

The Playground (sidebar "Playground", hidden entirely for view-only roles) is where you test a model directly from the browser instead of curling the API. It has four tabs:

- **Chat** (`ChatUI`): a standard chat interface against any model/model-group your key can reach, useful for a quick sanity check that a newly added deployment actually works end to end.
- **Compare** (`CompareUI`): send the same prompt to multiple models side by side to compare outputs, latency, or cost.
- **Compliance** (`ComplianceUI`): run a prompt through the chat path with guardrails/compliance checks visibly applied, useful for demonstrating a guardrail's behavior to a reviewer.
- **Agent Builder (Experimental)** (`AgentBuilderView`): an experimental, deprecated (per its own in-page banner) flow for assembling an agent interactively.

The playground authenticates using your own logged-in session (it can optionally create a personal key on your behalf, unless `disabledPersonalKeyCreation` is set), so testing here does not require you to already have a virtual key in hand.

## AI Hub (Model Catalog)

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/model-hub-table/page.tsx`, `ui/litellm-dashboard/src/components/AIHub/ModelHubTable.tsx`, `ui/litellm-dashboard/src/components/public_model_hub.tsx`

Labeled "AI Hub" in the sidebar (route `model-hub-table`), this is a public-style catalog of every model your proxy exposes. Admins get the full `ModelHubTable`, which is essentially a searchable, filterable directory of models with provider, context window, and pricing info, useful for pointing internal developers at "here is everything you can call" without giving them access to the admin-only Models + Endpoints page. Non-admin roles are shown `PublicModelHub` instead: a read-only, embeddable version of the same catalog (this is also the component used if the catalog is ever exposed outside the authenticated dashboard entirely).

## General Settings

The sidebar's **Settings** group is itself admin-only and fans out into five pages:

### Admin Settings

Covered in full under **SSO / SCIM Settings** above. Beyond SSO/SCIM, its remaining tabs are:
- **UI Settings** (`Settings/AdminSettings/UISettings/UISettings.tsx`) plus **User Banner Settings** (`UserBannerSettings.tsx`): control UI-wide toggles (for example, whether internal users can create their own keys/models) and configure a banner message shown to all users of the dashboard.
- **Logging Settings** (`Settings/AdminSettings/LoggingSettings/LoggingSettings.tsx`): proxy-wide logging behavior separate from the per-callback configuration on the Logging & Alerts page.
- **Hashicorp Vault** and **CyberArk Conjur** (`Settings/AdminSettings/HashicorpVault/`, `CyberArk/`): configure an external secrets manager so model/provider credentials can be pulled from Vault or Conjur instead of being stored directly by LiteLLM.
- **Plugins** (`Settings/AdminSettings/PluginSettings/PluginSettings.tsx`): manage installed proxy plugins.

### Router Settings

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/router-settings/_components/general_settings.tsx`, `ui/litellm-dashboard/src/components/router_settings.tsx`, `Settings/RouterSettings/Fallbacks/Fallbacks.tsx`, `ui/litellm-dashboard/src/components/routing_groups.tsx`

A form-driven view over the proxy's general/router settings (each backed by a `field_type` of Integer, Boolean, Float, or Dollar, rendered with the matching input control), plus dedicated sub-panels for **Fallbacks** (which model to fall back to if the primary fails) and **Routing Groups**. A **Prompt Caching** tab specifically surfaces Anthropic prompt-caching toggles (`enable_anthropic_prompt_caching`, its TTL) since that is a commonly-tuned setting.

### Cost Tracking

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/cost-tracking/_components/CostTrackingSettings.tsx`

Settings that affect how spend/cost is computed and attributed proxy-wide (distinct from the Usage page, which only displays already-computed spend).

### UI Theme

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/ui-theme/UIThemeSettings.tsx`

Lets an admin customize the dashboard's branding: logo (light/dark variants, the same ones shown in the sidebar header), and color/theme overrides, for white-labeling the Admin UI to your org.

### Response Cache

**Source**: `ui/litellm-dashboard/src/app/(dashboard)/caching/_components/cache_dashboard.tsx`

The UI for LiteLLM's response caching layer (Redis/in-memory/etc.); see the dedicated Caching chapter for the underlying mechanics. From this page an admin can see cache hit-rate stats and adjust cache configuration without editing the YAML config directly.

## Developer Tools (remaining pages)

A few more Developer Tools entries worth knowing about even though they are outside this chapter's primary focus:

- **API Reference** (route `api-reference`, now carrying a deprecation banner): an in-dashboard, interactive view of the proxy's OpenAPI-style API reference (`APIReferenceView`).
- **Learning Resources**: an external link straight to `https://models.litellm.ai/cookbook`, not an in-app page.
- **Skills** (route `skills`, sidebar label "Skills", rendered by `ClaudeCodePluginsPanel.tsx`): despite the generic name, this page specifically manages Claude Code plugins/skills that can be installed and made available through the gateway, listing installed plugins, letting you add new ones, and viewing plugin/skill details.
- **Policies** (route `policies`, capability-gated `viewPolicies`): a more general rule/attachment system than guardrails alone, letting you build multi-step policy pipelines (`pipeline_flow_builder`), attach a policy to keys/teams/routes (`AttachmentTable`), start from `PolicyTemplates`, get AI-assisted suggestions (`ai_suggestion_modal.tsx`), and test a policy before attaching it (`policy_test_panel.tsx`).
- **Prompts** (route `prompts`, now deprecated per its own banner): a prompt-template management page (`PromptsPanel`), for centrally storing and versioning prompt templates that keys/teams can reference by name.
- **Tag Management** (route `tag-management`): manage the tag taxonomy used for spend/usage tagging elsewhere in the UI.
- **API Playground** (route `transform-request`, labeled "API Playground" in the sidebar under Experimental): `TransformRequestPanel` lets you paste a raw request and see how LiteLLM would transform/route it, useful for debugging provider-specific request translation without making a real call.

Every page above enforces its own role/capability checks client-side (via `useAuthorized()`, `useCan()`, and the `roles.ts` helpers), but the proxy's backend API is the real enforcement boundary; the UI hiding a button is a convenience, not a security control on its own. See the Authentication and Access Control chapter for how roles and permissions are actually enforced server-side.
