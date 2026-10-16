# 08. Rundgang durch die Admin UI

Dieses Kapitel ist eine Seite-für-Seite-Tour durch die LiteLLM Admin UI, das Next.js-Dashboard, das die meisten Nutzer dieses Proxys tatsächlich verwenden werden. Sie basiert auf dem Quellcode in `ui/litellm-dashboard/src`, und jeder Abschnitt unten nennt die Komponentendatei(en), auf denen er beruht, sodass Sie (oder ein künftiger Contributor) das Verhalten direkt nachvollziehen oder erweitern können.

Das Dashboard wird unter `<your-proxy-url>/ui` ausgeliefert (zum Beispiel `https://<your-alb-dns>/ui` bei dem AWS-Deployment, das dieses Team mit Terraform aufgesetzt hat). Die linke Sidebar wird an einer einzigen Stelle definiert, `ui/litellm-dashboard/src/components/leftnav.tsx`, die jede Seite einer von fünf Gruppen zuordnet: AI Gateway, Observability, Access Control, Developer Tools und Settings. Dieses Kapitel folgt grob dieser Gruppierung, wobei die Seiten, die ein frisch eingerichteter Admin zuerst braucht, vorangestellt sind.

## Erste Anmeldung

**Quelle**: `ui/litellm-dashboard/src/app/login/LoginPage.tsx`, `ui/litellm-dashboard/src/app/(dashboard)/admin-panel/_components/AdminPanel.tsx`

Wenn Sie die UI zum ersten Mal öffnen, landen Sie auf `/ui/login`. Die Seite prüft `useUIConfig()`, um zu sehen, wie der Proxy konfiguriert ist, bevor überhaupt etwas gerendert wird:

- Wenn der Admin `DISABLE_ADMIN_UI=True` gesetzt hat, zeigt die Seite eine Karte "Admin UI Disabled" und bricht dort ab.
- Wenn bereits ein gültiges, nicht abgelaufenes Session-Cookie vorhanden ist, leitet die Seite direkt ins Dashboard weiter (oder zurück zu der Seite, die als Lesezeichen gespeichert war, über eine hinterlegte "return URL").
- Wenn SSO konfiguriert ist und `AUTO_REDIRECT_UI_LOGIN_TO_SSO=true` gesetzt ist, wird direkt zum SSO-Flow weitergeleitet, statt das Formular anzuzeigen.

Andernfalls erhalten Sie eine Login-Karte mit zwei Wegen der Anmeldung:

1. **Benutzername und Passwort (Master-Key-Login)**. Standardmäßig lautet der Benutzername `admin`, das Passwort ist das, was Sie als `MASTER_KEY` des Proxys gesetzt haben. Diesen Login-Pfad nutzen Sie unmittelbar nach einem frischen Terraform-Deploy, bevor SSO oder individuelle Benutzerkonten existieren. Das Formular sendet die Daten über den `useLogin()`-Hook an den Login-Endpoint des Proxys.
2. **Login with SSO**. Dieser Button ist deaktiviert (mit einem erklärenden Tooltip), solange SSO nicht tatsächlich auf dem Proxy konfiguriert ist; sobald es konfiguriert ist, leitet er zu `<proxy>/sso/key/generate` weiter, und der Callback tauscht einen Einmalcode gegen eine Session.

Falls Ihr Deployment eine "Control Plane" mit mehreren dahinterliegenden Workern betreibt, zeigt die Login-Seite zusätzlich einen **Worker**-Selector, mit dem Sie Ihre Session vor der Authentifizierung auf einen bestimmten Worker ausrichten können.

Sobald Sie als Master-Key-Benutzer angemeldet sind, gehen Sie zu **Settings > Admin Settings > SSO Settings** (weiter unten behandelt), um echtes SSO einzurichten und sich für den täglichen Login nicht mehr auf den Master-Key verlassen zu müssen. Auf der Login-Karte selbst findet sich außerdem ein Hinweis: `Login without SSO` verlinkt auf `<proxy>/fallback/login`, die Rückfalloption, falls SSO jemals alle aussperren sollte.

### Weitere Benutzer einladen (Alternative zu SSO beim ersten Setup)

**Quelle**: `ui/litellm-dashboard/src/components/onboarding_link.tsx`, `ui/litellm-dashboard/src/app/onboarding/OnboardingForm.tsx`

Bevor SSO eingerichtet ist, bringen Sie einen zweiten Admin oder Benutzer am besten über den Invite-Flow der **Internal Users**-Seite ins System, ohne den Master-Key zu teilen (`CreateUserButton` / `invitationCreateCall`). Das Anlegen eines Benutzers dort kann einen Einladungslink erzeugen, der auf `/ui/onboarding?invitation_id=...` verweist. Öffnet man diesen Link, erscheint ein Formular "Passwort festlegen" (`OnboardingForm`, Variante `signup`); dieselbe Komponente übernimmt mit der Variante `reset_password` auch Passwort-Zurücksetzungen. Das Absenden des Formulars löst die Einladung ein, entfernt etwaige veraltete Session-Cookies des einladenden Admins und meldet den neuen Benutzer direkt an.

## Seite "Virtual Keys"

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/api-keys/ApiKeysDashboard.tsx`, `ui/litellm-dashboard/src/components/VirtualKeysPage/VirtualKeysTable.tsx`, `ui/litellm-dashboard/src/components/organisms/create_key_button.tsx`, `ui/litellm-dashboard/src/components/templates/key_info_view.tsx`

Dies ist die Startseite des Dashboards (Route `api-keys`, in der Sidebar mit "Virtual Keys" beschriftet). Ein Virtual Key ist das Credential, das Ihre Anwendungen im `Authorization`-Header beim Aufruf des Gateways mitschicken; er ist getrennt vom Master-Key des Proxys.

**Was Sie sehen**: eine serverseitig paginierte, sortierbare, durchsuchbare Tabelle aller Keys (`VirtualKeysTable`) mit Spalten für Alias, Owner, Team, Spend, Budget, Models und Status. Sie können nach Team, Organisation, User-ID oder Key-ID über eine Filter-Drawer filtern und nach Alias oder Key-ID suchen.

**Einen Key erstellen** (Button "+ Create New Key", `create_key_button.tsx`) öffnet ein Formular mit folgenden Feldern:
- **Owned by**: Sie selbst, ein Service Account oder ein anderer Benutzer (per E-Mail durchsuchbar)
- **Organization** und **Team**, denen der Key zugeordnet ist
- **Project** (falls Projects in Ihrer Instanz aktiviert sind)
- **Key alias** (ein menschenlesbarer Name)
- **Models**, die der Key aufrufen darf (leer lassen, um die erlaubten Models des Teams zu erben)
- **Key type**: `default`, `llm_api` oder `management`
- **Max Budget (USD)** und **Budget Duration** (Reset-Zyklus, z. B. täglich/monatlich)
- **TPM limit** und **RPM limit**, jeweils mit einem Umschalter für den Limit-Typ
- Umschalter **Throttle on budget exceeded** und **Enable prompt caching**
- **Guardrails**, die angehängt werden sollen, plus ein Schalter **Disable global guardrails**
- **Policies** und **Prompts**, die angehängt werden sollen (siehe die Abschnitte Guardrails und Developer Tools weiter unten)
- **Access Groups**, die der Key erbt
- **Allowed pass-through routes** und **Allowed vector stores**
- **Metadata** (freies JSON) und **Tags**
- **Allowed MCP servers/groups** und Tool-spezifische **MCP tool permissions**
- **Allowed agents/groups**
- **Duration** (Ablauf des Keys, z. B. `30d`)

**Einen Key ansehen**: Ein Klick auf eine Zeile öffnet `KeyInfoView`, die vollständige Key-Details und Nutzung zeigt und es einem Admin erlaubt, dieselben oben genannten Felder zu bearbeiten oder den Key neu zu generieren/zu rotieren.

**Einen Key widerrufen**: Das Löschen ist sowohl aus der Detailansicht des Keys als auch über die Zeilenaktionen der Tabelle verfügbar; ein widerrufener/gelöschter Key authentifiziert sich ab sofort nicht mehr.

### So erstellen Sie Ihren ersten Key

1. Gehen Sie zu **Virtual Keys** (die Standardseite nach dem Login).
2. Klicken Sie auf **+ Create New Key**.
3. Wählen Sie, wem der Key **Owned by** sein soll (Sie selbst ist die einfachste Wahl für einen ersten Key) und, falls bereits eines angelegt wurde, ein **Team**.
4. Geben Sie ihm einen **Key alias**, damit Sie ihn später wiedererkennen (z. B. `my-first-test-key`).
5. Lassen Sie **Models** leer, um zu erben, was Team/Owner bereits erlauben, oder wählen Sie bestimmte Models, um den Key weiter einzuschränken.
6. Setzen Sie ein **Max Budget (USD)**, falls der Spend gedeckelt werden soll, und eine **Duration**, falls der Key automatisch ablaufen soll.
7. Klicken Sie auf Erstellen. Der vollständige Key-String wird einmalig angezeigt, kopieren Sie ihn sofort, er wird danach an keiner abrufbaren Stelle gespeichert.
8. Testen Sie ihn aus einem Terminal (`curl <proxy>/chat/completions -H "Authorization: Bearer <key>" ...`) oder über den Chat-Tab der **Playground**-Seite.

## So fügen Sie Ihr erstes Model-Deployment hinzu

1. Gehen Sie zu **Models + Endpoints > Add Model**.
2. Wählen Sie einen **Provider** (z. B. Anthropic, OpenAI, Bedrock).
3. Wählen Sie den/die **Modellnamen** für diesen Provider aus der Liste, die sich füllt, sobald ein Provider ausgewählt wurde.
4. Fügen Sie entweder den API-Key des Providers direkt ein, oder wählen Sie einen bereits gespeicherten Eintrag aus **LLM Credentials**, falls Sie schon einen hinterlegt haben.
5. Lassen Sie die erweiterten Einstellungen (individuelle `api_base`, Team-Scoping, Access Groups) unverändert, sofern Sie keinen bestimmten Grund haben, sie zu ändern.
6. Absenden, dann zum Tab **All Models** wechseln und bestätigen, dass das neue Deployment einen gesunden Status zeigt (oder den Health-Check explizit über den Tab **Health Status** ausführen).
7. Verifizieren Sie es über den Chat-Tab des **Playground**, indem Sie das neue Model auswählen und eine Nachricht senden.

Ein Vorbefüllen per Query-String wird unterstützt: Navigiert man zu `/ui/api-keys?create=true&team_id=...&key_alias=...&models=...`, öffnet sich automatisch das Modal zum Erstellen eines Keys, vorausgefüllt mit diesen Werten. So verlinken andere Seiten (wie Teams) direkt auf "erstelle einen Key für dieses Team".

## Seite "Models + Endpoints"

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/models-and-endpoints/page.tsx` sowie ihre Unterordner `panels/` und `components/`

Diese Seite (Route `models-and-endpoints`, Sidebar-Label "Models + Endpoints") ist ein tab-basierter Arbeitsbereich für alles rund um Model-Deployments. Die verfügbaren Tabs sind rollenabhängig: Interne Benutzer, die Models anlegen dürfen, sehen weniger Tabs als Proxy-Admins. Vollständige Tab-Liste:

- **All Models / Your Models** (`AllModelsPanel`): jedes auf dem Proxy registrierte Model-Deployment, mit Health-/Status-Informationen, Provider und Access-Group-Zugehörigkeit. Ein Klick auf eine Zeile öffnet `ModelInfoView`, um das jeweilige Deployment zu bearbeiten oder zu löschen.
- **Add Model** (`AddModelPanel` / `AddModelForm`): das Formular zum Registrieren eines neuen Deployments. Sie wählen einen **Provider** (OpenAI, Anthropic, Bedrock, Azure, Vertex AI usw., derselbe Katalog, der überall dort verwendet wird, wo Provider-Dropdowns auftauchen, aus `provider_info_helpers.tsx`), dann den/die **Modellnamen** für diesen Provider, optional ein **LiteLLM credential**, um gespeicherte Provider-Credentials wiederzuverwenden statt API-Keys erneut einzutippen, sowie erweiterte Einstellungen (individuelle `api_base`, zusätzliche `litellm_params`, Model-spezifische Access Groups und Team-Scoping, sodass nur die Admins eines bestimmten Teams das neue Deployment nutzen können).
- **Auto-Routers** (Beta) (`AutoRoutersTabPanel`): Konfiguration einer Routing-Gruppe, die automatisch unter mehreren zugrunde liegenden Models auswählt (die Mechanik dazu finden Sie im Kapitel zum automatischen Routing; dieser Tab ist die UI zum Erstellen/Bearbeiten).
- **LLM Credentials** (`LlmCredentialsPanel`): ein Tresor benannter, wiederverwendbarer Provider-Credentials, sodass Sie nicht in jedes Model-Formular erneut einen API-Key einfügen müssen.
- **Pass-Through Endpoints** (`PassThroughPanel`, im eigenen Abschnitt weiter unten behandelt).
- **Health Status** (`HealthStatusPanel`): führt Health-Checks gegen konfigurierte Deployments aus und zeigt die Ergebnisse an.
- **Model Retry Settings** (`ModelRetrySettingsPanel`): Konfiguration des Retry-Verhaltens je Model/Provider.
- **Model Group Alias** (`ModelGroupAliasPanel`): ordnet einen freundlichen Alias (z. B. `gpt-4o`) einem oder mehreren zugrunde liegenden Deployments zu.
- **Model Access Group Budgets** (Beta) (`AccessGroupBudgetsPanel`): setzt Spend-Budgets, die an eine Model-Access-Group gebunden sind statt an einen einzelnen Key oder ein Team.
- **Price Data Reload** (`PriceDataPanel`): lädt LiteLLMs Tabelle für Model-Pricing/Context-Window (dieselben Daten, die auch dem Cost Tracking zugrunde liegen) neu, ohne den Proxy neu zu starten.

Sind Sie kein Proxy-Admin, aber Team-Admin, zeigt diese Seite weiterhin "Add Model" (beschränkt auf Teams, die Sie administrieren) mit der engeren Beschreibung "Add models for teams you are an admin for".

## Seite "Teams"

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/teams/page.tsx`, `ui/litellm-dashboard/src/components/Teams.tsx`, `ui/litellm-dashboard/src/components/TeamSSOSettings.tsx`

Teams gruppieren Benutzer und Keys für gemeinsame Budgets und gemeinsamen Model-Zugriff; dies ist die Ebene, auf der die meisten Organisationen ihre Kostenzuordnung vornehmen. Der Seitentitel lautet "Manage teams, members, and their access to models and budgets".

**Ein Team erstellen** öffnet ein Formular mit:
- **Team Name** und **Organization**, zu der es gehört
- **Models**, auf die das Team zugreifen kann
- **Max Budget (USD)** und **Reset Budget** (Dauer)
- **Tokens per minute limit (TPM)** und **Requests per minute limit (RPM)**
- **Metadata** (freies JSON)
- Standardwerte pro Mitglied: **team member budget**, **team member key duration**, **team member RPM limit**, **team member TPM limit**, diese werden zu den Standardwerten für Keys, die Mitglieder für sich selbst unter diesem Team anlegen
- **Secret Manager Settings** (JSON, z. B. Verweis auf einen Vault-Namespace/Mount/Pfad-Präfix für die eigenen Credentials des Teams)
- **Guardrails**, die angehängt werden sollen (mit einer Überschreibung **Disable global guardrails**), **Policies**
- **Access Groups**, **Allowed vector stores**, **Allowed pass-through routes**
- **Allowed MCP servers/groups**, **Allowed agents/groups**
- **Search tools**-Zugriff (leer bedeutet alle erlaubt)

**Ein bestehendes Team verwalten**: Ein Klick auf ein Team zeigt seine Mitglieder (Benutzer hinzufügen/entfernen, eine Team-Rolle zuweisen), seine Keys und erlaubt einem Admin, jedes der oben genannten Felder zu bearbeiten. Das Löschen eines Teams ist mit einem Bestätigungsdialog verfügbar.

**Team SSO Settings** (`TeamSSOSettings.tsx`) ist ein zugehöriges Panel für Premium-/Enterprise-Setups, das SSO-Gruppen-Claims auf automatische Team-Mitgliedschaft abbildet, sodass Benutzer beim ersten Login über SSO automatisch dem richtigen Team zugeordnet werden.

### So erstellen Sie ein Team mit gemeinsamem Budget

1. Gehen Sie zu **Teams** und klicken Sie auf den Erstellen-Button.
2. Geben Sie einen **Team Name** ein und, falls Organisationen eingerichtet sind, die **Organization**, zu der es gehört.
3. Wählen Sie die **Models**, die das gesamte Team aufrufen können soll.
4. Setzen Sie **Max Budget (USD)** und **Reset Budget** (zum Beispiel einen monatlichen Reset), sodass jeder unter diesem Team erstellte Key von einem gemeinsamen Spend-Cap zehrt.
5. Optional setzen Sie Standardwerte pro Mitglied (**team member budget**, **team member key duration**), damit Mitglieder, die ihre eigenen Keys unter diesem Team anlegen, automatisch sinnvolle Limits erhalten.
6. Speichern, dann das Team öffnen und über dessen Shortcut **+ Create New Key** (oder die Virtual-Keys-Seite mit vorausgefülltem `team_id`) Keys für das neue Team ausstellen.

## Benutzer und Organisationen

### Internal Users

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/users/page.tsx` und `ui/litellm-dashboard/src/app/(dashboard)/users/_components/` (`view_users.tsx`, `user_edit_view.tsx`, `view_users/UsersTable.tsx`, `bulk_create_users_button.tsx`, `BulkEditUsers.tsx`, `default-user-settings/DefaultUserSettingsForm.tsx`)

Diese Seite (Sidebar-Label "Internal Users", nur für Admins) listet jeden dem Proxy bekannten Benutzer, serverseitig paginiert und durchsuchbar. Von hier aus können Sie:

- **Einen einzelnen Benutzer einladen** (`CreateUserButton`), indem Sie **User ID**, **Email**, **User Alias**, **Role**, **Models**, **Max Budget**, **Budget Duration**, **Metadata** und **MCP servers/groups** festlegen, auf die der Benutzer zugreifen kann. Erfolgreiche Einladungen können einen teilbaren Onboarding-Link erzeugen (siehe "Erste Anmeldung" oben).
- **Benutzer im Bulk anlegen** (`bulk_create_users_button.tsx`), um viele Personen auf einmal zu onboarden (z. B. per CSV-artigem Einfügen).
- **Benutzer im Bulk bearbeiten** (`BulkEditUsers.tsx`): mehrere Zeilen auswählen und Rolle, Budget oder Model-Zugriff für alle gemeinsam ändern.
- **Standardeinstellungen für neue Benutzer festlegen** (`DefaultUserSettingsForm.tsx`): das Basis-Budget/den Basis-Model-Zugriff, der auf jeden angewendet wird, der automatisch angelegt wird (zum Beispiel, wenn sich jemand zum ersten Mal über SSO anmeldet, ohne explizit eingeladen worden zu sein).
- **Einen Benutzer löschen** mit einem Bestätigungsdialog.

**Rollen**, die Sie vergeben können (aus `utils/roles.ts`): `Admin` / `proxy_admin` (volle Lese-/Schreibrechte), `Admin Viewer` / `proxy_admin_viewer` (Leserechte auf Proxy-Admin-Niveau, keine Schreibrechte), `Org Admin` (Admin-Rechte, beschränkt auf eine Organisation), `Internal User` (kann eigene Keys anlegen und zugewiesene Models nutzen) und `Internal Viewer` (interner Benutzer nur mit Leserechten). Die Sidebar selbst wird nach diesen Rollen gefiltert: Ein `Internal User` sieht zum Beispiel niemals Organizations, Access Groups oder Settings.

### Organizations

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/organizations/page.tsx`, `ui/litellm-dashboard/src/app/(dashboard)/organizations/_components/OrganizationsPanel.tsx`

Organisationen stehen eine Ebene über Teams (eine Organisation kann viele Teams enthalten). Diese Seite ist ausdrücklich gesperrt: `OrganizationsPanel` zeigt die Meldung "This is a LiteLLM Enterprise feature, and requires a valid key to use" mit einem Link zur Pricing-Seite von LiteLLM, falls `premiumUser` nicht wahr ist. Mit einem Premium-/Enterprise-Key können `Admin`- und `Org Admin`-Benutzer Organisationen anlegen, und jede Organisationsansicht erlaubt es, deren Alias zu bearbeiten, ein Budget und eine Model-Liste auf Organisationsebene zuzuweisen und jedes darin enthaltene Team zu sehen. Das Löschen einer Organisation fragt zuerst nach einer Bestätigung.

### Access Groups

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/access-groups/_components/AccessGroupsPage.tsx`

Eine Access Group ist ein wiederverwendbares Bündel: ein Name plus eine Menge an Models, MCP servers und Agents, das anschließend in einem Schritt an Keys oder Teams angehängt werden kann, statt dieselben Models überall einzeln aufzulisten. Diese Seite (Schreibzugriff für Proxy-Admins, jeder mit Zugriff kann sie ansehen) listet Access Groups, durchsucht sie, erstellt und löscht sie und zeigt, welche Keys/Teams jede von ihnen aktuell referenzieren.

### Budgets

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/budgets/_components/budget_panel.tsx`

Getrennt von den oben beschriebenen Budget-Feldern pro Key/Team verwaltet diese Seite benannte, wiederverwendbare **Budget-Objekte** (Max-Spend + Reset-Zeitraum), die mehreren Keys oder End Usern gleichzeitig zugewiesen werden können, sodass eine Änderung am gemeinsamen Budget überall dort wirkt, wo es verwendet wird. Die Seite liefert außerdem fertige Copy-Paste-Snippets (ein curl-Befehl zum Anlegen eines End Users unter einem Budget, ein curl-Aufruf für Chat Completions und ein Beispiel mit dem OpenAI-Python-SDK), damit Sie genau sehen, wie ein Budget-Objekt aus Client-Code referenziert wird.

### Projects (Beta)

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/projects/_components/ProjectsPage.tsx`

Projects sind eine leichtgewichtigere Gruppierung als Teams, unterhalb eines Teams angesiedelt, um Keys nach Unterinitiativen zu organisieren. Die Seite listet Projects mit Suche, zeigt den Alias des zugehörigen Teams und unterstützt das Anlegen neuer Projects sowie das Aufrufen der Detailansicht eines Projects.

## Usage- / Analytics-Seiten

### Usage

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/usage/_components/components/UsagePageView.tsx` und ihre Unterordner `EntityUsage/`, `EndpointUsage/`

Dies ist das zentrale Spend-/Usage-Dashboard (Sidebar "Usage"). Es fragt die aggregierten Daily-Activity-Endpoints des Proxys ab, damit es auch bei über 1 Million Spend-Log-Einträgen performant bleibt. Wichtige Elemente:

- Ein **View-Selector** (`UsageViewSelect`), der zwischen Global (gesamter Traffic), My Usage, Team, Organization (falls Sie Org-Usage einsehen dürfen) und Ansichten pro Benutzer wechselt.
- Ein **Date-Range-Picker** (`AdvancedDatePicker`), der jedes Diagramm auf der Seite steuert.
- Spend- und Request-Count-Balken-/Liniendiagramme, aufgeschlüsselt nach Tag.
- Ansichten **Top Models**, **Top Keys** und **Spend by Provider**, jeweils mit einem konfigurierbaren "Top N"-Limit.
- **Endpoint Usage** (`EndpointUsage/`): welche API-Routen (Chat Completions, Embeddings usw.) wie stark und mit welchen Kosten genutzt werden.
- Filter nach **Tags** und, sofern Agents aktiviert sind, Aufschlüsselungen der **Agent Activity** (`UserAgentActivity`).
- Ein **AI-Chat-Panel** (`UsageAIChatPanel`), mit dem Sie natürlichsprachige Fragen zu den aktuell angezeigten Usage-Daten stellen können.
- **Export**: In der Kopfzeile finden sich sowohl ein allgemeiner **Export**-Button (`EntityUsageExportModal`, im Folgenden behandelt) als auch, falls konfiguriert, ein **CloudZero**-Export-Shortcut.

### Entity Usage Export

**Quelle**: `ui/litellm-dashboard/src/components/EntityUsageExport/EntityUsageExportModal.tsx`

Dieses Modal wird über mehrere Usage-Ansichten hinweg wiederverwendet, um die aktuell gefilterten Spend-Daten zu exportieren. Sie wählen einen **Export Scope** (tägliche Aufschlüsselung vs. eine Zusammenfassung), ein **Export-Format** (CSV oder JSON), und der Export läuft vollständig clientseitig gegen die bereits geladenen Daten (`utils.ts` baut das CSV/JSON aus `spendData`, wobei Team-IDs dabei auf ihre Aliase abgebildet werden). Es handelt sich um einen praktischen Export für Tabellenkalkulationen oder einen schnellen Datendump, nicht um eine geplante/wiederkehrende Integration.

### CloudZero Cost Tracking

**Quelle**: `ui/litellm-dashboard/src/components/CloudZeroCostTracking/CloudZeroCostTracking.tsx`, `CloudZeroCreateModal.tsx`

CloudZero ist eine Cloud-Kostenanalyse-Plattform eines Drittanbieters; dieses Panel (zugänglich sowohl unter **Logging & Alerts** als auch innerhalb des Usage-Export-Flows) erlaubt es, LiteLLMs Spend-Daten mit ihr zu verbinden. Ohne konfigurierte Integration sehen Sie eine Leerzustands-Karte ("Connect your CloudZero account to start tracking and analyzing your cloud costs directly from LiteLLM"). Beim Anlegen werden Ihr **CloudZero API Key**, Ihre **Connection ID** und optional eine **Timezone**-Überschreibung abgefragt; einmal erstellt, zeigt `CloudZeroIntegrationSettings` die aktive Verbindung an und erlaubt es, sie zu bearbeiten oder zu entfernen. Dies ist ein einseitiges Übertragen von LiteLLM-Spend-Daten in die Kosten-Dashboards von CloudZero, kein Ort, um selbst Diagramme anzusehen.

### Cost Optimization (Beta)

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/cost-optimization/_components/CostOptimizationView.tsx`

Eine neuere Seite (in der Sidebar mit "beta" markiert), die die historische Nutzung analysiert und günstigere Model-Alternativen oder Konfigurationsänderungen zur Kostensenkung vorschlägt, dargestellt neben einem Feedback-Banner, über das frühe Nutzer auf die Vorschläge reagieren können.

### Old Usage

**Quelle**: Sidebar-Eintrag unter **Developer Tools > Experimental**, Route `old-usage`

Das frühere, vor-aggregierte Usage-Dashboard, das unter "Experimental" erhalten bleibt für alle, die sich während der Migration zur neuen `Usage`-Seite auf sein exaktes Layout verlassen haben. Neue Setups sollten die oben beschriebene Usage-Seite verwenden.

## Guardrails-Seiten

### Guardrails (Konfiguration)

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/guardrails/_components/GuardrailsPanel.tsx` und ihre zahlreichen Unterordner (`content_filter/`, `custom_code/`, `pii_configuration.tsx`, `tool_permission/`, `llm_judge/`)

Auf dieser Seite (Sidebar "Guardrails") hängen Sie Content-Safety- und Compliance-Prüfungen an das Gateway an. Das vollständige Datenmodell der Guardrails, die Hook-Points (pre-call/post-call/during-call) und die unterstützten Provider werden im eigenen Guardrails-Kapitel behandelt; dieser Abschnitt beschreibt nur, was die UI selbst ermöglicht.

- **Guardrail-Tabelle**: jede konfigurierte Guardrail, ihr Modus (z. B. `pre_call`, `post_call`) und Provider, mit einer Detailansicht (`GuardrailInfoView`) je Guardrail.
- **+ Add Guardrail** (`add_guardrail_form.tsx`): ein Formular, das Provider-Auswahl, providerspezifische Felder (`guardrail_provider_fields.tsx`), PII-Erkennungskonfiguration (`pii_configuration.tsx`, `pii_components.tsx`), Content-Filter-Verwaltung nach Kategorie/Keyword/Pattern (`content_filter/`, einschließlich individueller Keyword-Listen, Regex-Patterns und Schwellenwerten pro Kategorie), Tool-Permission-Regeln für agentische Anwendungsfälle (`tool_permission/ToolPermissionRulesEditor.tsx`) und LLM-Judge-basierte Guardrails (`llm_judge/LLMJudgeFields.tsx`) abdeckt.
- **Guardrail Garden** (`guardrail_garden.tsx`): eine durchsuchbare Kartengalerie vorgefertigter Guardrail-Templates, sowohl LiteLLMs eigene Built-ins als auch Partner-Provider-Templates, sodass Sie eine Template-Karte auswählen und ein weitgehend ausgefülltes Formular erhalten, statt bei null zu beginnen.
- **Add via Custom Code** (`custom_code/CustomCodeModal.tsx`): eine eigene Guardrail als Inline-Code schreiben, statt einen Provider auszuwählen.
- **Guardrail Test Playground** (`GuardrailTestPlayground.tsx`, `GuardrailTestPanel.tsx`): einen Beispiel-Prompt/eine Antwort durch eine Guardrail schicken, bevor sie in den produktiven Traffic eingebunden wird, und das Pass/Fail-Ergebnis (`GuardrailTestResults.tsx`) einsehen.
- **Team Guardrails Tab** (`TeamGuardrailsTab.tsx`): Guardrails ansehen/anhängen, die auf ein bestimmtes Team beschränkt sind.

#### So fügen Sie eine Guardrail aus einem Template hinzu

1. Gehen Sie zu **Guardrails** und klicken Sie auf **+ Add Guardrail**.
2. Wechseln Sie zur Ansicht **Guardrail Garden** und suchen oder durchstöbern Sie die Kartengalerie (sowohl LiteLLM-Built-ins als auch Partner-Provider sind gelistet).
3. Wählen Sie eine Karte, zum Beispiel ein Template für PII-Erkennung oder Prompt-Injection, und öffnen Sie deren Detailansicht.
4. Füllen Sie die wenigen Felder aus, die das Template noch benötigt (meist nur ein Provider-API-Key oder ein Schwellenwert), und speichern Sie. Die neue Guardrail erscheint sofort in der Guardrail-Tabelle.
5. Hängen Sie sie an einen Key oder ein Team an (über das Feld **Guardrails** in den Erstellen-/Bearbeiten-Formularen von Virtual Keys oder Teams), damit sie tatsächlich gegen den Traffic ausgeführt wird, das bloße Anlegen einer Guardrail auf dieser Seite wendet sie noch nirgends an.
6. Bevor Sie ihr in Produktion vertrauen, nutzen Sie den **Guardrail Test Playground**, um einen Beispiel-Prompt durch sie zu schicken und ihr Verhalten zu bestätigen, und prüfen Sie anschließend nach etwas echtem Traffic den **Guardrails Monitor**, um ihre Trefferquote zu sehen.

### Guardrails Monitor

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/guardrails-monitor/_components/GuardrailsMonitorView.tsx`, `GuardrailsOverview.tsx`, `GuardrailDetail.tsx`, `ScoreChart.tsx`

Eine separate, capability-gesperrte Seite (`viewGuardrailUsage`) zum *Beobachten* bereits produktiv eingesetzter Guardrails, statt sie zu konfigurieren. Die Übersicht listet jede Guardrail mit Trefferzahlen über einen wählbaren Zeitraum; das Aufrufen einer einzelnen Guardrail (`GuardrailDetail`) zeigt ein Score-Verlaufsdiagramm (`ScoreChart`) und eine Nutzungsaufschlüsselung (`GuardrailUsageBreakdown`), sodass Sie sehen können, wie oft sie Traffic blockiert/markiert, und Schwellenwerte entsprechend anpassen können. `EvaluationSettingsModal.tsx` erlaubt es, die Sampling-/Evaluierungseinstellungen hinter diesen Metriken feinzujustieren.

## SSO-/SCIM-Einstellungen

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/admin-panel/_components/AdminPanel.tsx` (Route `admin-panel`, Sidebar "Admin Settings"), `ui/litellm-dashboard/src/components/Settings/AdminSettings/SSOSettings/`, `ui/litellm-dashboard/src/components/SCIM.tsx`

Die Admin-Settings-Seite ist ein tab-basiertes Panel; die für Identität relevanten Tabs sind:

- **SSO Settings**: der aktuelle, nicht veraltete Ort, um SSO zu konfigurieren. SSO-Provider-Konfigurationen (Google, Microsoft oder ein generischer OIDC-/SAML-Provider) über Modals hinzufügen/bearbeiten/löschen (`AddSSOSettingsModal`, `EditSSOSettingsModal`, `DeleteSSOSettingsModal`) und **Role Mappings** (`RoleMappings.tsx`) einrichten, die die Gruppen-/Rollen-Claims eines Identity Providers beim ersten Login automatisch auf eine LiteLLM-Rolle (Admin, Internal User usw.) übersetzen.
- **Security Settings** (Legacy): weiterhin funktionsfähig, aber ausdrücklich zugunsten des SSO-Settings-Tabs oben als veraltet markiert. Sie enthält außerdem zwei Einstellungen, die noch nicht umgezogen sind:
  - **Allowed IPs**: ein Enterprise-/Premium-Feature, das einschränkt, von welchen Quell-IPs aus die UI/API erreichbar ist; IPs über einen einfachen Listendialog hinzufügen oder entfernen.
  - **UI Access Control** (`UIAccessControlForm.tsx`): ein weiteres Premium-Feature, das einschränkt, welche Seiten der Admin UI für Nicht-Admin-Rollen sichtbar sind.
- **SCIM**: `SCIMConfig` (`components/SCIM.tsx`) verwaltet SCIM-Provisioning, sodass ein externer Identity Provider (Okta, Azure AD usw.) LiteLLM-Benutzer und Gruppenmitgliedschaften automatisch anlegen/aktualisieren/deaktivieren kann, ohne dass ein Admin dies manuell in der Users-Seite erledigen muss.

Ein Informationsbanner auf dieser Seite erinnert stets daran, dass ein Login-Pfad ohne SSO weiterhin unter `<proxy>/fallback/login` existiert, sodass Sie sich durch eine SSO-Fehlkonfiguration nicht selbst aussperren können.

### So aktivieren Sie SSO zum ersten Mal

1. Melden Sie sich mit dem Master-Key an (Benutzername `admin`, Passwort Ihr `MASTER_KEY`), da noch keine andere Login-Methode existiert.
2. Gehen Sie zu **Settings > Admin Settings > SSO Settings** und klicken Sie, um eine neue SSO-Konfiguration hinzuzufügen.
3. Wählen Sie den Typ Ihres Identity Providers (Google, Microsoft oder generisches OIDC/SAML) und tragen Sie Client-ID/Secret sowie alle providerspezifischen Felder im Modal ein.
4. Speichern, dann **Role Mappings** einrichten, sodass ein Claim/eine Gruppe Ihres Identity Providers auf eine LiteLLM-Rolle abgebildet wird (zum Beispiel eine Gruppe `engineering-admins` auf `Admin`).
5. Melden Sie sich ab und bestätigen Sie, dass die Login-Seite jetzt einen aktivierten Button **Login with SSO** zeigt, testen Sie ihn dann vollständig, bevor Sie Ihrem Team sagen, dass sie umsteigen sollen.
6. Bewahren Sie die Master-Key-Zugangsdaten an einem sicheren Ort auf: `<proxy>/fallback/login` ist Ihr Recovery-Pfad, falls die SSO-Konfiguration jemals kaputtgeht.

## Pass-Through-Endpoint-Einstellungen

**Quelle**: `ui/litellm-dashboard/src/components/PassThroughSettings/PassThroughSettings.tsx`, dargestellt als Tab **Pass-Through Endpoints** auf der Seite Models + Endpoints

Ein Pass-Through-Endpoint leitet Requests, die auf einem individuellen Pfad Ihres Proxys eingehen, direkt an eine andere Upstream-URL weiter, optional mit darübergelegten LiteLLM-Features. Jeder Endpoint (`passThroughItem`) wird konfiguriert mit:

- **Path**: die Route auf Ihrem LiteLLM-Proxy, die das Pass-Through auslösen soll
- **Target**: die Upstream-URL, an die Requests weitergeleitet werden
- **Headers**: statische Header, die in den weitergeleiteten Request eingefügt werden (z. B. ein Upstream-API-Key)
- **Include subpath**: ob verschachtelte Pfade unterhalb von `path` ebenfalls weitergeleitet werden
- **Cost per request**: feste Kosten, die diesem Endpoint für das Spend Tracking zugeordnet werden
- **Timeout**
- **Auth**: ob LiteLLMs eigene Key-Authentifizierung auf dieser Route erzwungen wird
- **Methods**: welche HTTP-Methoden durchgelassen werden
- **Guardrails**: Request-/Response-Felder, gegen die Guardrail-Prüfungen je Guardrail ausgeführt werden
- **Default query params**: Query-Parameter, die automatisch angehängt werden

Dies ist der Mechanismus, den Sie verwenden würden, um zum Beispiel die native REST-API eines Anbieters über dasselbe Gateway/dieselbe Domain wie Ihren LLM-Traffic bereitzustellen, während Sie weiterhin LiteLLMs Auth und Kostenerfassung darauf erhalten. Das Löschen eines Endpoints fragt nach einer Bestätigung; ein Klick auf einen Endpoint öffnet `PassThroughInfoView` zum Bearbeiten.

## Alerting-Einstellungen

**Quelle**: `ui/litellm-dashboard/src/components/settings.tsx` (dargestellt unter der Route `logging-and-alerts`, Sidebar "Logging & Alerts")

Diese Seite ist ein tab-basiertes Panel, das sowohl Logging-Integrationen als auch Alerting an einem Ort abdeckt:

- **Logging Callbacks** (`LoggingCallbacksTable`): Observability-Integrationen hinzufügen/bearbeiten/löschen/testen (Datadog, Langfuse, Slack, generische Webhooks und die übrigen von LiteLLM unterstützten Callback-Provider). Beim Hinzufügen wählen Sie einen Callback aus einer durchsuchbaren Combobox aus, danach werden die spezifischen dynamischen Parameter dieses Callbacks (API-Keys, Endpoints usw.) mit dem passenden Eingabetyp (Passwort, Auswahl, Zahl) je Feld angezeigt. Eine **Test**-Aktion je Callback löst einen Health-Check aus.
- **CloudZero Cost Tracking**: dasselbe Panel, das oben im Abschnitt Usage beschrieben wurde, auch von hier aus erreichbar.
- **Alerting Types**: eine Tabelle mit Alert-Kategorien, jeweils mit einem An-/Aus-Schalter und einem Feld **Webhook URL**. Zu den Kategorien zählen LLM Exceptions, LLM Responses Too Slow, LLM Requests Hanging, Budget Alerts, User Spend Thresholds, User-Spend-Anomalieerkennung, DB Exceptions, wöchentliche/monatliche Spend-Reports, Outage Alerts, Region Outage Alerts (nur Enterprise) und Model-Deprecation-Warnungen. Alerts werden an jeden Slack-kompatiblen Incoming-Webhook gepostet (Slack, Rocket.Chat, Mattermost usw.); ein Button **Test Alerts** löst eine echte Testbenachrichtigung aus. Über diese Seite würden Sie Proxy-Alerts in einen Slack-Channel routen.
- **Alerting Settings** (`AlertingSettings`): interne Feineinstellungen für Slack-Alerting (Schwellenwerte, Batching) über ein dynamisch generiertes Formular, das vom eigenen `alerting_args`-Schema des Proxys angetrieben wird.
- **Email Alerts** (`EmailSettings`): E-Mail-basierte Benachrichtigungen konfigurieren (SMTP-Einstellungen, welche Ereignisse eine E-Mail auslösen).
- **MS Teams Alerts** (`MSTeamsSettings`): das Microsoft-Teams-Gegenstück zur Slack-Webhook-Integration.

### So leiten Sie Budget-Alerts an Slack weiter

1. Erstellen Sie eine Incoming-Webhook-URL für einen Slack-Channel (die eigene Seite von Slack unter `api.slack.com/messaging/webhooks`, die direkt von diesem Tab aus verlinkt ist).
2. Gehen Sie zu **Logging & Alerts > Alerting Types**.
3. Fügen Sie die Webhook-URL in die Zeile für **Budget Alerts (API Keys, Users)** ein (und in beliebige weitere Alert-Typen, die Sie möchten, wie **LLM Exceptions** oder **Outage Alerts**).
4. Schalten Sie den Schalter für jeden Alert-Typ ein, bei dem Sie eine Webhook-URL eingefügt haben.
5. Klicken Sie auf **Save Changes**, dann auf **Test Alerts**, um zu bestätigen, dass tatsächlich eine Nachricht im Slack-Channel ankommt, bevor Sie sich darauf verlassen.

## Tools-/Agents-/MCP-Seiten

### Agentic > Agents

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/agents/_components/AgentsPanel.tsx`, `add_agent_form.tsx`

Ein "Agent" ist hier eine registrierte, aufrufbare Agent-Definition (kein rohes Model), zum Beispiel ein Coding-Agent im Stil von Claude Code oder ein individuelles Agent-Backend, an das der Proxy Requests wie an jedes andere Model-Ziel weiterleiten kann. Diese Seite listet registrierte Agents mit Health-Check-Status und erlaubt es, einen davon zu löschen (mit Bestätigungsdialog) oder auf Verlangen einen Health-Check auszuführen. **Add Agent** ist ein mehrstufiges Formular:

- Einen **Agent-Typ** wählen (eine bestimmte unterstützte Integration, mit ihrem Logo angezeigt, oder ein individueller Typ "GENERIC")
- **Agent Name** und **Description**
- Typspezifische Verbindungsfelder (dynamisch je nach gewähltem Agent-Typ gerendert)
- **Team**, zu dem der Agent gehört
- **Key-Zuweisung**: entweder einen neuen dedizierten Key für diesen Agenten anlegen (empfohlen, mit eigenem Alias) oder einen bestehenden Key per Suche anhängen
- **Entitlement models** und **entitlement agents**, die der Agent nutzen darf (leer lassen für "alle")
- **Allowed MCP servers/groups**
- **Guardrails**, die angehängt werden sollen
- Rate-/Budget-Felder (Requests-pro-Minute-artige und Dollar-Budget-artige Eingaben)

### Agentic > Workflow Runs (veraltet)

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/workflows/WorkflowRuns.tsx`

Zeigt eine Tabelle automatisierter Workflow-Runs (Status: pending/running/paused/completed/failed) mit Ereignis-Zeitleisten je Run, PR-Links und, wo zutreffend, Worktree-Pfaden. Die Seite zeigt derzeit einen Deprecation-Banner, behandeln Sie sie also als schreibgeschützte Historie statt als Seite, auf der neue Automatisierung aufgebaut werden sollte.

### Agentic > Memory (veraltet)

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/memory/_components/MemoryView.tsx`

Eine durchsuchbare, paginierte Tabelle gespeicherter "Memory"-Einträge (Erstellen/Bearbeiten/Löschen, mit einer Detail-Drawer je Zeile), die von Agent-Integrationen genutzt werden, um Zustand zwischen Aufrufen zu persistieren. Wie Workflow Runs trägt auch diese Seite mittlerweile einen Deprecation-Banner.

### MCP Servers

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/mcp-servers/_components/mcp_servers.tsx`, `CreateMCPServer.tsx`

MCP-Server (Model Context Protocol) sind externe Tool-Anbieter, die Ihre Models über das Gateway aufrufen können. Diese Seite listet verbundene MCP-Server als Karten (`MCPServerCard`) mit Verbindungsstatus, und **Create MCP Server** deckt ab:

- **Server Name**, **Alias**, **Description**, **GitHub / Source URL**
- **Transport Type**: `http`, `sse`, `stdio` oder ein OpenAPI-Spec-basierter Connector (`OpenAPIFormSection`, `OpenAPIQuickPicker` zur Auswahl einer bekannten Spec)
- **MCP Server URL** (für http-/sse-Transports) oder eine vollständige **stdio-Konfiguration** (Command/Args/Env, für lokal gestartete MCP-Server)
- **Max concurrent requests**
- **Authentication**: keine, OAuth2 (mit Token-Exchange- und DCR-Bridge-Optionen für Enterprise-IdPs), AWS SigV4, oder client-weitergeleitete-Token-Modi
- Netzwerkeinstellungen (`MCPNetworkSettings`) und Berechtigungsverwaltung (`MCPPermissionManagement`, steuert, welche Keys/Teams die Tools dieses Servers aufrufen dürfen)
- **Import MCP Servers** (`ImportMCPServers.tsx`), um eine Connector-Konfiguration im Bulk zu importieren, statt das Formular per Hand auszufüllen
- Ein Tab **Toolsets** (`MCPToolsetsTab`), der die einzelnen Tools eines MCP-Servers gruppiert, und ein **Tool Test Panel** (`ToolTestPanel.tsx`), um ein Tool direkt aus der UI aufzurufen und die rohe Antwort zu sehen
- Kostenkonfiguration je MCP-Server/Tool (`mcp_server_cost_config.tsx`), falls Sie MCP-Tool-Aufrufen einen Dollarbetrag im Spend Reporting zuordnen möchten

### Tools > Search Tools

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/search-tools/_components/CreateSearchTools.tsx`

Search Tools verdrahten einen gehosteten Websuche-Provider (dessen Logo/Name aus `searchProviderLogoMap` angezeigt) mit dem Gateway, sodass Models Suche als Tool zur Verfügung gestellt werden kann. Beim Anlegen werden ein **Search Tool Name**, ein **Search Provider** (ausgewählt aus den Providern, die das Proxy-Backend als verfügbar meldet), ein **API Key** für diesen Provider und optional eine **Description** abgefragt. Ein eingebauter Tester (`SearchToolTester.tsx`, `SearchConnectionTest.tsx`) erlaubt es, vor dem Speichern eine echte Testabfrage abzusetzen.

### Tools > Vector Stores

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/vector-stores/_components/VectorStoreForm.tsx`, `S3VectorsConfig.tsx`, `IndexesTab.tsx`

Vector Stores unterstützen Retrieval-Augmented-Workflows. Beim Anlegen werden ein **Provider** (Bedrock Knowledge Bases, PGVector über LiteLLMs eigenen mitgelieferten Server, S3 Vectors und weitere aus `VectorStoreProviders`), die **Vector Store ID** dieses Providers, ein **Name** und eine **Description** sowie optional ein gespeichertes **LiteLLM credential** zur Authentifizierung beim Provider (z. B. ein Bedrock-API-Key) abgefragt. Providerspezifische Felder erscheinen dynamisch, sobald ein Provider gewählt ist. Tabs auf dieser Seite zeigen außerdem **Indexes** (für Provider mit einem separaten Index-Konzept, z. B. S3 Vectors) und eine **Documents**-Tabelle für Stores, die das Durchsuchen eingelesener Dokumente unterstützen, sowie einen Tab **Test** (`TestVectorStoreTab.tsx`), um eine Beispiel-Retrieval-Abfrage auszuführen.

### Tools > Tool Policies

**Quelle**: `ui/litellm-dashboard/src/components/ToolPoliciesView.tsx`, `ToolDetail.tsx`

Eine capability-gesperrte (`viewToolPolicies`), nur für Admins zugängliche Seite, die jedes dem Proxy bekannte Tool listet (aus MCP-Servern, Search Tools usw.) und es erlaubt, ein bestimmtes Tool (`ToolDetail`) aufzurufen, um zu sehen und einzuschränken, wie es aufgerufen werden kann, zum Beispiel indem eingeschränkt wird, welche Argumente oder Argumentwerte zulässig sind, unabhängig davon, welcher Key/welches Team den Aufruf tätigt. Nicht-Admins sehen statt des Panels lediglich die Meldung "only available to admin users".

## Chat Playground

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/playground/page.tsx` und ihr Unterordner `components/`

Der Playground (Sidebar "Playground", für reine Leserollen vollständig ausgeblendet) ist der Ort, an dem Sie ein Model direkt aus dem Browser testen, statt die API zu curlen. Er hat vier Tabs:

- **Chat** (`ChatUI`): eine übliche Chat-Oberfläche gegen jedes Model/jede Model-Group, die Ihr Key erreichen kann, nützlich für einen schnellen Sanity Check, dass ein neu hinzugefügtes Deployment tatsächlich Ende-zu-Ende funktioniert.
- **Compare** (`CompareUI`): denselben Prompt an mehrere Models parallel senden, um Outputs, Latenz oder Kosten zu vergleichen.
- **Compliance** (`ComplianceUI`): einen Prompt durch den Chat-Pfad laufen lassen, wobei Guardrails/Compliance-Prüfungen sichtbar angewendet werden, nützlich, um einem Reviewer das Verhalten einer Guardrail zu demonstrieren.
- **Agent Builder (Experimental)** (`AgentBuilderView`): ein experimenteller, laut eigenem In-Page-Banner veralteter Flow zum interaktiven Zusammenstellen eines Agenten.

Der Playground authentifiziert sich mit Ihrer eigenen angemeldeten Session (er kann optional in Ihrem Namen einen persönlichen Key anlegen, sofern `disabledPersonalKeyCreation` nicht gesetzt ist), sodass Sie zum Testen hier keinen Virtual Key vorher besitzen müssen.

## AI Hub (Model-Katalog)

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/model-hub-table/page.tsx`, `ui/litellm-dashboard/src/components/AIHub/ModelHubTable.tsx`, `ui/litellm-dashboard/src/components/public_model_hub.tsx`

In der Sidebar als "AI Hub" beschriftet (Route `model-hub-table`), ist dies ein öffentlich anmutender Katalog jedes Models, das Ihr Proxy bereitstellt. Admins erhalten die vollständige `ModelHubTable`, im Wesentlichen ein durchsuchbares, filterbares Verzeichnis von Models mit Provider-, Context-Window- und Pricing-Informationen, nützlich, um interne Entwickler auf "hier ist alles, was du aufrufen kannst" hinzuweisen, ohne ihnen Zugriff auf die nur für Admins gedachte Seite Models + Endpoints zu geben. Nicht-Admin-Rollen sehen stattdessen `PublicModelHub`: eine schreibgeschützte, einbettbare Version desselben Katalogs (dieselbe Komponente wird auch verwendet, falls der Katalog jemals vollständig außerhalb des authentifizierten Dashboards bereitgestellt wird).

## Allgemeine Einstellungen

Die Sidebar-Gruppe **Settings** ist selbst nur für Admins zugänglich und fächert sich in fünf Seiten auf:

### Admin Settings

Vollständig unter **SSO-/SCIM-Einstellungen** oben behandelt. Über SSO/SCIM hinaus sind ihre übrigen Tabs:
- **UI Settings** (`Settings/AdminSettings/UISettings/UISettings.tsx`) plus **User Banner Settings** (`UserBannerSettings.tsx`): steuern UI-weite Umschalter (zum Beispiel, ob interne Benutzer eigene Keys/Models anlegen dürfen) und konfigurieren eine Bannernachricht, die allen Nutzern des Dashboards angezeigt wird.
- **Logging Settings** (`Settings/AdminSettings/LoggingSettings/LoggingSettings.tsx`): proxyweites Logging-Verhalten, getrennt von der Callback-spezifischen Konfiguration auf der Seite Logging & Alerts.
- **Hashicorp Vault** und **CyberArk Conjur** (`Settings/AdminSettings/HashicorpVault/`, `CyberArk/`): einen externen Secrets Manager konfigurieren, sodass Model-/Provider-Credentials aus Vault oder Conjur bezogen werden können, statt direkt von LiteLLM gespeichert zu werden.
- **Plugins** (`Settings/AdminSettings/PluginSettings/PluginSettings.tsx`): installierte Proxy-Plugins verwalten.

### Router Settings

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/router-settings/_components/general_settings.tsx`, `ui/litellm-dashboard/src/components/router_settings.tsx`, `Settings/RouterSettings/Fallbacks/Fallbacks.tsx`, `ui/litellm-dashboard/src/components/routing_groups.tsx`

Eine formulargetriebene Ansicht der allgemeinen Router-Einstellungen des Proxys (jede unterlegt mit einem `field_type` von Integer, Boolean, Float oder Dollar, gerendert mit dem passenden Eingabeelement), plus dedizierte Unterpanels für **Fallbacks** (auf welches Model zurückgegriffen wird, falls das primäre fehlschlägt) und **Routing Groups**. Ein Tab **Prompt Caching** stellt speziell die Anthropic-Prompt-Caching-Umschalter dar (`enable_anthropic_prompt_caching`, dessen TTL), da dies eine häufig angepasste Einstellung ist.

### Cost Tracking

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/cost-tracking/_components/CostTrackingSettings.tsx`

Einstellungen, die beeinflussen, wie Spend/Kosten proxyweit berechnet und zugeordnet werden (im Unterschied zur Usage-Seite, die nur bereits berechneten Spend anzeigt).

### UI Theme

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/ui-theme/UIThemeSettings.tsx`

Erlaubt einem Admin, das Branding des Dashboards anzupassen: Logo (Varianten für Hell/Dunkel, dieselben, die im Sidebar-Header angezeigt werden) sowie Farb-/Theme-Überschreibungen, zum White-Labeling der Admin UI für Ihre Organisation.

### Response Cache

**Quelle**: `ui/litellm-dashboard/src/app/(dashboard)/caching/_components/cache_dashboard.tsx`

Die UI für LiteLLMs Response-Caching-Schicht (Redis/In-Memory/usw.); die zugrunde liegende Mechanik finden Sie im eigenen Caching-Kapitel. Über diese Seite kann ein Admin Cache-Hit-Rate-Statistiken einsehen und die Cache-Konfiguration anpassen, ohne die YAML-Konfiguration direkt zu bearbeiten.

## Developer Tools (verbleibende Seiten)

Ein paar weitere Developer-Tools-Einträge sind es wert, bekannt zu sein, auch wenn sie außerhalb des primären Fokus dieses Kapitels liegen:

- **API Reference** (Route `api-reference`, mittlerweile mit einem Deprecation-Banner): eine interaktive In-Dashboard-Ansicht der OpenAPI-artigen API-Referenz des Proxys (`APIReferenceView`).
- **Learning Resources**: ein externer Link direkt zu `https://models.litellm.ai/cookbook`, keine In-App-Seite.
- **Skills** (Route `skills`, Sidebar-Label "Skills", gerendert von `ClaudeCodePluginsPanel.tsx`): trotz des generischen Namens verwaltet diese Seite speziell Claude-Code-Plugins/-Skills, die installiert und über das Gateway verfügbar gemacht werden können, listet installierte Plugins, erlaubt das Hinzufügen neuer und das Ansehen von Plugin-/Skill-Details.
- **Policies** (Route `policies`, capability-gesperrt `viewPolicies`): ein allgemeineres Regel-/Anhang-System als Guardrails allein, mit dem Sie mehrstufige Policy-Pipelines bauen (`pipeline_flow_builder`), eine Policy an Keys/Teams/Routes anhängen (`AttachmentTable`), von `PolicyTemplates` ausgehen, KI-gestützte Vorschläge erhalten (`ai_suggestion_modal.tsx`) und eine Policy testen, bevor sie angehängt wird (`policy_test_panel.tsx`).
- **Prompts** (Route `prompts`, laut eigenem Banner mittlerweile veraltet): eine Seite zur Verwaltung von Prompt-Templates (`PromptsPanel`), um Prompt-Templates zentral zu speichern und zu versionieren, die Keys/Teams anhand ihres Namens referenzieren können.
- **Tag Management** (Route `tag-management`): verwaltet die Tag-Taxonomie, die an anderer Stelle in der UI für das Spend-/Usage-Tagging verwendet wird.
- **API Playground** (Route `transform-request`, in der Sidebar unter Experimental als "API Playground" beschriftet): `TransformRequestPanel` erlaubt es, einen rohen Request einzufügen und zu sehen, wie LiteLLM ihn transformieren/routen würde, nützlich zum Debuggen providerspezifischer Request-Übersetzung, ohne einen echten Call auszuführen.

Jede Seite oben erzwingt clientseitig ihre eigenen Rollen-/Capability-Prüfungen (über `useAuthorized()`, `useCan()` und die Helper aus `roles.ts`), aber die eigentliche Durchsetzungsgrenze ist die Backend-API des Proxys; dass die UI einen Button verbirgt, ist eine Annehmlichkeit, keine Sicherheitskontrolle für sich genommen. Siehe das Kapitel Authentication and Access Control dafür, wie Rollen und Berechtigungen tatsächlich serverseitig durchgesetzt werden.
