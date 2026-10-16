# 03: Authentifizierung und Zugriffskontrolle

Dieses Kapitel behandelt, wie LiteLLM entscheidet, wer Ihren Proxy aufrufen darf und was diese Aufrufer tun dürfen, sobald sie drin sind: virtuelle Keys, den Master-Key, die User-/Team-/Organisationshierarchie, rollenbasierte Zugriffskontrolle (RBAC), SSO, SCIM und JWT-basierte Authentifizierung. Alles Folgende basiert auf dem Code unter `litellm/proxy/auth/`, `litellm/proxy/management_endpoints/`, `litellm/proxy/_types.py` und `schema.prisma`.

## 1. Das Kernkonzept: virtuelle Keys

Ein virtueller Key ist ein vom Proxy ausgestellter API-Key. Er ist keiner Ihrer zugrunde liegenden Provider-Keys (Ihre OpenAI-, Anthropic- oder Bedrock-Credentials); er ist ein `sk-...`-String, den LiteLLM generiert, hasht und in seiner eigenen Datenbank speichert (`LiteLLM_VerificationToken` in `schema.prisma`, Zeile 419). Clients authentifizieren sich beim Proxy auf dieselbe Weise wie bei OpenAI:

```
Authorization: Bearer sk-...
```

LiteLLM sucht den gehashten Token nach, lädt alles, was daran hängt, und entscheidet erst dann, ob der Request mit den auf der Proxy-Seite konfigurierten echten Provider-Credentials an den tatsächlichen Provider weitergeleitet wird. Der Aufrufer sieht den zugrunde liegenden Provider-Key nie und braucht ihn auch nicht.

### Was Sie einem virtuellen Key mitgeben können

Die Tabelle `LiteLLM_VerificationToken` sowie die Modelle `GenerateKeyRequest` / `UpdateKeyRequest` (`litellm/proxy/_types.py`, Zeilen 1134-1330) definieren, was ein Key tragen kann:

| Attribut | Feld(er) | Zweck |
|---|---|---|
| Budget | `max_budget`, `soft_budget`, `budget_duration`, `budget_reset_at`, `budget_limits` (mehrere gleichzeitige Budgetfenster), `model_max_budget` (Budget pro Modell) | Begrenzt, wie viel ein Key ausgeben kann, mit optionalem Reset-Rhythmus |
| Rate Limits | `tpm_limit`, `rpm_limit`, `max_parallel_requests`, `model_rpm_limit`/`model_tpm_limit` (pro Modell), `rpm_limit_type`/`tpm_limit_type` (`guaranteed_throughput`, `best_effort_throughput`, `dynamic`) | Drosselt Tokens/Requests pro Minute sowie die Nebenläufigkeit |
| Modellzugriff | `models`, `allowed_routes`, `allowed_passthrough_routes`, `access_group_ids` | Schränkt ein, welche Modelle und Routes der Key aufrufen kann |
| Team-/Org-/User-Zuordnung | `team_id`, `user_id`, `organization_id`, `project_id`, `agent_id` | Verknüpft Spend und Zugriff des Keys mit einem Knoten der Hierarchie |
| Metadaten | `metadata` (frei formbares Dict), `key_alias`, `tags` | Beschriftung, Zuordnung und Kosten-Tagging |
| Ablauf | `duration` (z. B. `30d`) beim Erstellen, `expires` auf dem gespeicherten Datensatz | Keys können zeitlich befristet werden |
| Guardrails / Policies | `guardrails`, `disable_global_guardrails`, `policies`, `prompts` | Override des Guardrail-/Policy-Verhaltens pro Key (siehe Guardrails-Kapitel) |
| Objekt-Berechtigungen | `object_permission` (MCP-Server, Vector Stores, Agents) | Schränkt den Zugriff auf Nicht-Modell-Ressourcen ein |
| Rotation | `auto_rotate`, `rotation_interval` | Geplante Key-Rotation |
| Key-Typ | `key_type`: `llm_api`, `management`, `read_only`, `default` | Beschränkt einen Key auf nur LLM-Call-Routes, nur Management-Routes oder Nur-Lese-Routes (`litellm/proxy/_types.py`, Zeilen 1208-1216) |

Ein Key kann auch ein **Service-Account**-Key sein (`POST /key/service-account/generate`, `litellm/proxy/management_endpoints/key_management_endpoints.py:1940`), der nicht an eine menschliche Nutzerin bzw. einen menschlichen Nutzer gebunden ist, sondern für Machine-to-Machine-Zwecke gedacht ist.

### REST-Endpunkte für Key-Management

Alle definiert in `litellm/proxy/management_endpoints/key_management_endpoints.py`:

| Route | Methode | Was sie tut |
|---|---|---|
| `/key/generate` | POST | Einen neuen virtuellen Key erstellen |
| `/key/service-account/generate` | POST | Einen nicht-menschlichen Service-Account-Key erstellen |
| `/key/update` | POST | Die Einstellungen eines bestehenden Keys aktualisieren |
| `/key/bulk_update` | POST | Mehrere Keys gleichzeitig aktualisieren |
| `/key/delete` | POST | Einen Key widerrufen |
| `/key/info`, `/v2/key/info` | GET / POST | Einstellungen und Spend eines Keys einsehen |
| `/key/list` | GET | Keys auflisten (filterbar) |
| `/key/{key}/regenerate`, `/key/regenerate` | POST | Das Secret eines Keys rotieren, während dessen Einstellungen erhalten bleiben |
| `/key/{key}/reset_spend` | POST | Den erfassten Spend eines Keys zurücksetzen |
| `/key/block`, `/key/unblock` | POST | Einen Key vorübergehend deaktivieren/wieder aktivieren, ohne ihn zu löschen |
| `/key/health` | POST | Health-Check für die konfigurierten Modelle eines Keys |

Das Admin-UI (in einem eigenen Kapitel behandelt) ist ein Frontend über genau diesen Endpunkten; nichts im UI tut irgendetwas, das Sie nicht auch durch einen direkten API-Aufruf erreichen könnten.

## 2. Der Master-Key

Der Master-Key wird über `LITELLM_MASTER_KEY` (Umgebungsvariable) oder `general_settings.master_key` in `config.yaml` gesetzt (`litellm/proxy/proxy_server.py:5600`). Er ist kein Datensatz in der Datenbank: Er wird direkt gegen den eingehenden `Authorization`-Header geprüft, mittels eines zeitkonstanten Vergleichs (`litellm/proxy/auth/user_api_key_auth.py:1811`, `secrets.compare_digest`).

Ein mit dem Master-Key authentifizierter Request wird immer als `proxy_admin` mit vollem Zugriff behandelt, einschließlich einer Reihe von **nur für den Master-Key zugänglichen Routes**, die kein virtueller Key aufrufen kann, unabhängig von dessen Rolle: `/global/spend/reset`, `/memory-usage-in-mem-cache` und `/memory-usage-in-mem-cache-items` (`LiteLLMRoutes.master_key_only_routes`, `litellm/proxy/_types.py:618`).

Ist `LITELLM_MASTER_KEY` nicht gesetzt, protokolliert der Proxy eine Warnung und behandelt jeglichen unauthentifizierten Traffic als `internal_user` ohne Admin-Zugriff (`litellm/proxy/proxy_server.py:5609`), und das Admin-UI verweigert den Start ohne einen solchen Key (`litellm/proxy/proxy_server.py:15802`). Da er das gesamte User-/Team-/Org-Berechtigungsmodell umgeht, sollte der Master-Key nur von möglichst wenigen Personen gehalten und nur zum Bootstrapping und für Break-Glass-Zugriffe verwendet werden, nicht für die alltägliche Key-Ausstellung.

## 3. Users, Teams und Organisationen

LiteLLM modelliert drei Gruppierungsebenen, aus `schema.prisma`:

- **`LiteLLM_UserTable`** (Zeile 236): eine einzelne Person oder ein einzelnes Konto. Hat ein eigenes `max_budget`, `spend`, `tpm_limit`/`rpm_limit`, `models` und eine `user_role`. Eine Nutzerin bzw. ein Nutzer kann mehreren Teams angehören (`teams: String[]`) und gleichzeitig zu genau einer Organisation gehören (`organization_id`).
- **`LiteLLM_TeamTable`** (Zeile 120): eine Gruppe von Usern, die sich ein Budget und eine Modell-Allow-List teilen. Kommentar im Schema: "Assign prod keys to groups, not individuals." Hat ein eigenes `max_budget`, `tpm_limit`/`rpm_limit`, `models`, `budget_duration`, `blocked` sowie einen `members_with_roles`-JSON-Blob, der die Rolle jedes Mitglieds innerhalb des Teams festhält.
- **`LiteLLM_OrganizationTable`** (Zeile 86): die oberste Gruppierungsebene, typischerweise eine Business-Unit oder ein Kunde. Hat ein eigenes Budget (über `budget_id` -> `LiteLLM_BudgetTable`), `models` und besitzt eine Menge von Teams und Usern.

Mitgliedschaft und Spend pro Scope werden in separaten Join-Tabellen erfasst:

- **`LiteLLM_TeamMembership`** (Zeile 705): erfasst Spend und Budget einer bestimmten Nutzerin bzw. eines bestimmten Nutzers *innerhalb* eines bestimmten Teams, sodass dieselbe Person bei Team A ein anderes Budget haben kann als bei Team B.
- **`LiteLLM_OrganizationMembership`** (Zeile 716): erfasst die `user_role` und den Spend einer Nutzerin bzw. eines Nutzers innerhalb einer bestimmten Organisation (eine org-spezifische Rolle, getrennt von der globalen `user_role` dieser Person).

### Wie diese Hierarchie in der Praxis genutzt wird

Ein gängiges Setup: pro Business-Unit eine **Organisation** anlegen, darin pro Produkt/Projekt ein **Team** anlegen und **virtuelle Keys** ausstellen, die diesem Team zugeordnet sind, sodass jeder für ein Projekt erstellte Key sich das Budget und die Modellliste des Teams teilt. Das ergibt:

- **Budget-Isolation pro Team**: Das `max_budget` der `LiteLLM_TeamTable` eines Marketing-Teams wird unabhängig von dem eines Engineering-Teams durchgesetzt, selbst wenn beide Organisationen denselben Proxy und dieselben zugrunde liegenden Provider-Keys teilen.
- **Zuordnung pro User**: Da jeder Key eine `user_id` tragen kann, lassen sich Spend-Logs (`LiteLLM_SpendLogs`) und tägliche Spend-Aggregate (`LiteLLM_DailyUserSpend`) nach Einzelperson aufschlüsseln, selbst wenn sich viele Personen ein Team teilen.
- **Admin-Scoping auf Org-Ebene**: Ein `org_admin` kann Teams und User innerhalb der eigenen Organisation verwalten, ohne andere Organisationen einsehen oder anfassen zu können (siehe RBAC unten).

Budgets kaskadieren nicht automatisch im Sinne eines strikten "Parent begrenzt Child": Das `max_budget` eines Teams und das `max_budget` eines Keys sind unabhängige numerische Limits, die jeweils auf ihrem eigenen Scope durchgesetzt werden, zusätzlich gibt es ein separates Budget pro User innerhalb eines Teams (`LiteLLM_TeamMembership`) sowie ein Budget pro Modell (`model_max_budget`), die alle gleichzeitig auf denselben Request angewendet werden können. Im Effekt wird ein Request gegen jedes Budget geprüft, das an jedem Scope hängt, den er berührt (Key, User, Team, Team-Membership, Organisation), und wird eines davon überschritten, wird der Request blockiert.

### Management-REST-Endpunkte

| Scope | Datei | Repräsentative Routes |
|---|---|---|
| Users | `litellm/proxy/management_endpoints/internal_user_endpoints.py` | `POST /user/new`, `POST /user/update`, `POST /user/bulk_update`, `GET /user/list`, `GET /user/info`, `GET /v2/user/info`, `POST /user/delete`, `GET /user/available_roles` |
| Teams | `litellm/proxy/management_endpoints/team_endpoints.py` | `POST /team/new`, `POST /team/update`, `PATCH /team/{team_id}`, `POST /team/member_add`, `POST /team/member_update`, `POST /team/member_delete`, `POST /team/bulk_member_add`, `POST /team/delete`, `GET /team/info`, `GET /team/list`, `POST /team/block`/`/team/unblock`, `POST /team/model/add`/`/team/model/delete` |
| Organisationen | `litellm/proxy/management_endpoints/organization_endpoints.py` | `POST /organization/new`, `PATCH /organization/update`, `GET /organization/list`, `GET /organization/info`, `POST /organization/member_add`, `PATCH /organization/member_update`, `DELETE /organization/member_delete`, `DELETE /organization/delete` |

Wie bei den Keys sind auch die Users-/Teams-/Organisationen-Seiten des Admin-UIs lediglich ein benutzerfreundliches Frontend für genau diese Endpunkte.

## 4. Rollenbasierte Zugriffskontrolle (RBAC)

### Proxy-weite Rollen (`LitellmUserRoles`)

Definiert in `litellm/proxy/_types.py` (Zeile 127) und zuweisbar über `/user/new`, `/user/update` sowie beim SSO-Login:

| Rolle | Wert | Beschreibung (aus dem Code) |
|---|---|---|
| Proxy Admin | `proxy_admin` | Admin über die gesamte Plattform, hat alle Berechtigungen |
| Proxy Admin (nur lesend) | `proxy_admin_viewer` | Kann sich einloggen, alle Keys einsehen, allen Spend einsehen, kann aber nichts ändern |
| Org Admin | `org_admin` | Admin über eine bestimmte Organisation; kann Teams und User nur innerhalb der eigenen Organisation anlegen |
| Internal User | `internal_user` | Kann sich einloggen, eigene Keys erstellen/einsehen/löschen, eigenen Spend einsehen |
| Internal User (nur lesend) | `internal_user_viewer` | Kann sich einloggen, eigene Keys und eigenen Spend einsehen, kann aber keine Keys erstellen/löschen |
| Team | `team` | Nicht über `/user/new` zuweisbar; wird verwendet, um ein team-scoped Principal für JWT-Auth darzustellen |
| Customer | `customer` | Externe Endnutzer, die zu Kostenzwecken erfasst werden (`LiteLLM_EndUserTable`), keine Proxy-Betreiber |

Nur `proxy_admin`, `proxy_admin_viewer`, `internal_user` und `internal_user_viewer` können explizit über `NewUserRequest`/`UpdateUserRequest` bei einer Nutzerin bzw. einem Nutzer gesetzt werden (`litellm/proxy/_types.py:1772`); `org_admin` wird pro Organisation über `LiteLLM_OrganizationMembership.user_role` vergeben, nicht über die globale Rolle der Nutzerin bzw. des Nutzers.

### Rollen auf Team-Ebene

Innerhalb eines Teams hat jedes Mitglied entweder die Rolle `admin` oder `user` (`Member.role`, `litellm/models/team.py:40`): "'admin' users can manage team settings and members, 'user' is a regular team member." Dies wird in `LiteLLM_TeamTable.members_with_roles` erfasst und über `/team/member_add` / `/team/member_update` gesetzt.

Es gibt außerdem eine neuere, kleinere interne Rollen-/Identitätsauflösungsschicht in `litellm/proxy/auth/roles.py` (`Role`: `platform_admin`, `platform_viewer`, `org_admin`, `org_viewer`, `team_admin`, `team_member`; `TeamRole`: `admin`, `member`), die von einem in Arbeit befindlichen "Auth-Seam"-Refactoring (`litellm/proxy/auth/resolvers/`) genutzt wird, das die Identität des Aufrufers für neuere Code-Pfade normalisiert. Sie bildet auf dieselben zugrunde liegenden Werte `proxy_admin`/`proxy_admin_viewer`/`org_admin` ab (`_ROLE_MAP`, `litellm/proxy/auth/roles.py:21`), statt neue, nach außen sichtbare Rollen einzuführen; die Rollentabelle oben ist das, was Sie heute im API/UI konfigurieren und sehen.

### Durchsetzung

RBAC-Prüfungen befinden sich in `litellm/proxy/auth/auth_checks.py`, die admin-only Aktionen gegen `user_role == LitellmUserRoles.PROXY_ADMIN` absichert (bzw. `PROXY_ADMIN_VIEW_ONLY` für Lesezugriff), sowie über Routen-Kategorie-Allow-Lists in `litellm/proxy/_types.py` (`LitellmRoutes`, z. B. `management_routes`, `spend_tracking_routes`, `info_routes`), die von `enforce_rbac` und den Einstellungen `admin_allowed_routes`/`team_allowed_routes` der JWT-Auth (siehe JWT-Abschnitt) pro Rolle angewendet werden.

## 5. SSO (Single Sign-On)

Das Admin-UI unterstützt den Login via SSO anstelle von (oder zusätzlich zu) Username/Passwort. Unterstützte Provider, aus `litellm/proxy/management_endpoints/ui_sso.py` und `litellm/proxy/management_endpoints/sso/`:

| Provider | Wie er konfiguriert wird |
|---|---|
| Google Workspace | Umgebungsvariable `GOOGLE_CLIENT_ID` (plus das übliche OAuth-Client-Secret) |
| Microsoft Entra ID (Azure AD) | `MICROSOFT_CLIENT_ID` + `MICROSOFT_TENANT`; Endpunkte können mit `MICROSOFT_AUTHORIZATION_ENDPOINT`/`MICROSOFT_TOKEN_ENDPOINT`/`MICROSOFT_USERINFO_ENDPOINT` überschrieben werden (`litellm/proxy/management_endpoints/sso/custom_microsoft_sso.py`) |
| Generisches OIDC | `GENERIC_CLIENT_ID` (funktioniert mit Okta, Auth0, Keycloak oder jedem OIDC-konformen IdP); unterstützt PKCE, custom Header (`GENERIC_SSO_HEADERS`) und zusätzliche IdP-Attribute (`GENERIC_USER_EXTRA_ATTRIBUTES`) |
| SAML 2.0 | `SAML_IDP_METADATA_URL` oder inline `SAML_IDP_METADATA_XML` (`litellm/proxy/management_endpoints/sso/saml_sso.py`). Unterstützt sowohl SP-initiierten als auch IdP-initiierten Login via HTTP-POST-Binding mittels des `python3-saml`-Toolkits. Dies ist eine **optionale Abhängigkeit**: Sind `python3-saml`/`xmlsec` nicht installiert, liefern die SAML-Routes einen klaren Fehler zurück, statt den Proxy-Start zu unterbrechen |

Alle Provider laufen auf einem gemeinsamen Post-Login-Pfad zusammen, sodass sich unabhängig vom verwendeten IdP eigene Logik einhängen lässt: Implementieren Sie `custom_sso_handler` in `litellm/proxy/custom_sso.py`, um eigenen Code auszuführen, nachdem LiteLLM die IdP-Identität abgerufen hat und bevor die Nutzerin bzw. der Nutzer eingeloggt wird (zum Beispiel, um anhand von IdP-Attributen eine Standardrolle, ein Standardbudget oder ein Standardteam zu setzen).

Sie können außerdem die IdP-Gruppenzugehörigkeit automatisch auf eine LiteLLM-Rolle abbilden, über `determine_role_from_groups` (`litellm/proxy/management_endpoints/ui_sso.py:818`), die die Rolle mit den höchsten Privilegien wählt (`proxy_admin` > `proxy_admin_viewer` > `internal_user` > `internal_user_viewer`), deren konfigurierte Gruppenliste sich mit den Gruppen im SSO-Token überschneidet.

**Hinweis zur Lizenzierung:** Der SSO-Login ist für bis zu 5 abrechenbare User kostenlos. Darüber hinaus wirft der Proxy einen HTTP-403-Fehler und verlangt eine Enterprise-Lizenz (Umgebungsvariable `LITELLM_LICENSE`), um fortzufahren (`_raise_if_sso_exceeds_free_user_limit`, `litellm/proxy/management_endpoints/ui_sso.py:987`).

## 6. SCIM (automatisiertes User-/Gruppen-Provisioning)

LiteLLM implementiert einen SCIM-v2-Server unter `/scim/v2` (`litellm/proxy/management_endpoints/scim/scim_v2.py`), sodass ein Identity-Provider (Okta, Azure AD, OneLogin usw.) User und Gruppen in LiteLLM automatisch anlegen, aktualisieren und deaktivieren kann, sobald sie sich im IdP ändern, statt dass ein Admin die Änderungen manuell nachpflegt.

| Endpunkt | Methode | Zweck |
|---|---|---|
| `/scim/v2/Users` | GET / POST | User auflisten / erstellen |
| `/scim/v2/Users/{user_id}` | GET / PUT / DELETE | Einen User abrufen, aktualisieren oder entfernen |
| `/scim/v2/Groups` | GET / POST | Gruppen auflisten / erstellen (auf LiteLLM-Teams abgebildet) |
| `/scim/v2/Groups/{group_id}` | GET / PUT / DELETE | Eine Gruppe abrufen, aktualisieren oder entfernen |

Mapping: SCIM User ID -> `user_id`, SCIM User Email -> `user_email`, SCIM-Gruppenzugehörigkeit -> LiteLLM-User-/Team-Beziehungen; SCIM Group ID -> `team_id`, SCIM Group Display Name -> `team_alias`.

**Dies ist ein reines Enterprise-Feature.** Jede Route in `scim_v2.py` ist über `Depends(_premium_user_check)` abgesichert (Zeile 264), und der Router ist im Quellcode explizit mit `"SCIM v2 (Enterprise Only)"` getaggt. Es wird eine aktive Enterprise-Lizenz benötigt, genau wie bei SSO über 5 User hinaus.

## 7. JWT-basierte Authentifizierung

Als Alternative (oder Ergänzung) zur Verteilung statischer virtueller Keys kann LiteLLM JWTs direkt validieren, sodass der eigene, vom Identity-Provider ausgestellte Access-Token eines Aufrufers (z. B. ein Entra-ID- oder Okta-Access-Token) den Request autorisiert, ohne dass jemals ein proxy-spezifischer Key erzeugt werden muss. Aktivieren Sie es mit:

```yaml
general_settings:
  enable_jwt_auth: true
```

(`litellm/proxy/auth/user_api_key_auth.py:1317`). Der Proxy ruft die öffentlichen JWKS-Keys des IdP ab und cacht sie (Umgebungsvariable `JWT_PUBLIC_KEY_URL`, `litellm/proxy/auth/handle_jwt.py:894`), um Signaturen zu verifizieren, mit konfigurierbarer TTL (`public_key_ttl`, Standard 600s) und einer Stale-Key-Karenzzeit (`public_key_stale_ttl`), falls der IdP nicht erreichbar ist.

Das Verhalten wird über `litellm_settings.litellm_jwtauth` konfiguriert, modelliert durch `LiteLLM_JWTAuth` (`litellm/proxy/_types.py:4772`). Wichtige Optionen:

- **Claim-Mapping**: `user_id_jwt_field`, `user_email_jwt_field`, `team_id_jwt_field` (Standard `client_id`), `team_ids_jwt_field`, `org_id_jwt_field`, `end_user_id_jwt_field` teilen LiteLLM mit, welche JWT-Claims welchen internen Entitäten entsprechen.
- **Rollen-Mapping**: `roles_jwt_field` + `role_mappings`, oder die älteren `admin_jwt_scope`/`team_jwt_scope`, übersetzen JWT-Scopes/-Claims in `LitellmUserRoles`.
- **RBAC-Durchsetzung**: `enforce_rbac: true` verlangt, dass jede Route einer expliziten Allow-List entspricht (`admin_allowed_routes`, `team_allowed_routes`, `public_allowed_routes`).
- **Auto-Provisioning**: `team_id_upsert`, `user_id_upsert` und `upsert_sso_user_to_team` erlauben es LiteLLM, beim ersten Auftreten einer neuen JWT-Identität die entsprechende Team-/User-Zeile anzulegen, statt zu verlangen, dass sie vorab existiert.
- **UserInfo-Fallback**: `oidc_userinfo_enabled` + `oidc_userinfo_endpoint` erlauben es LiteLLM, den UserInfo-Endpunkt des IdP für Identitätsfelder aufzurufen, die im JWT selbst nicht vorhanden sind.
- **JWT-zu-virtuellem-Key-Mapping**: `virtual_key_claim_field` sucht einen bestimmten Claim (z. B. `sub`) gegen `LiteLLM_JWTKeyMapping` (`schema.prisma:483`) nach, um ein JWT auf die Einstellungen (Budget, Modelle usw.) eines bereits bestehenden virtuellen Keys aufzulösen, wobei `unregistered_jwt_client_behavior` steuert, was bei einem nicht zugeordneten Claim-Wert passiert (Fallback auf teambasierte Auth, Ablehnung oder automatische Registrierung).

JWT-Auth ist im untersuchten Code nicht hinter einer Enterprise-Lizenzprüfung verriegelt; es ist eine Standard-Konfigurationsoption des Proxys.

## 8. Alles zusammengefügt

Für ein frisches Deployment sieht eine typische Bootstrap-Sequenz so aus:

1. `LITELLM_MASTER_KEY` setzen und auf eine kleine Anzahl von Operatoren beschränkt halten.
2. Den Master-Key einmalig verwenden, um den ersten `proxy_admin`-User anzulegen (`POST /user/new`), oder SSO/SCIM konfigurieren, sodass sich die alltäglichen Admins mit ihrer eigenen Identität einloggen, statt sich den Master-Key zu teilen.
3. Organisationen für die wichtigsten Business-Units anlegen (`POST /organization/new`), darin Teams für Projekte anlegen (`POST /team/new`) und virtuelle Keys ausstellen, die dem jeweils passenden Team zugeordnet sind (`POST /key/generate`), für jede Anwendung oder Person, die ein Modell aufrufen muss.
4. Budgets und Rate Limits auf der Ebene setzen (Key, User, Team, Org), die dazu passt, wie der Spend isoliert werden soll, und sich für die Zuordnung auf `LiteLLM_SpendLogs`/`LiteLLM_DailyUserSpend` verlassen.

Das Admin-UI (eigenes Kapitel) stellt all dies über Formulare bereit; jede Aktion, die es ausführt, bildet auf einen der oben aufgeführten REST-Endpunkte ab.
