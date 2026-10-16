# 05 - Guardrails und Content Safety

Dieses Kapitel erklärt das Guardrail-System von LiteLLM: den Mechanismus, mit dem der Proxy Requests und Responses aus Sicherheits-, Compliance- und Data-Loss-Prevention-Gründen inspiziert, blockiert oder umschreibt. Alles hier basiert auf dem Code unter `litellm/proxy/guardrails/`, `litellm/integrations/custom_guardrail.py` und `enterprise/litellm_enterprise/`.

## 1. Was ein Guardrail ist

Ein Guardrail ist ein Callback-Objekt (eine Subklasse von `CustomGuardrail`, definiert in `litellm/integrations/custom_guardrail.py`, welche wiederum `CustomLogger` erweitert), das der Proxy an bestimmten Punkten im Lebenszyklus eines Requests aufruft. Ein Guardrail kann:

- den Request lesen und modifizieren, bevor er an das LLM gesendet wird (eine Sozialversicherungsnummer maskieren, einen Prompt-Injection-Versuch blockieren, einen nicht erlaubten Tool-Call ablehnen)
- gleichzeitig mit dem eigentlichen LLM-Call laufen, sodass seine Prüfung die Latenz des Calls nicht erhöht
- die Response lesen und modifizieren, nachdem das LLM geantwortet hat (PII redigieren, die das Modell zurückgegeben hat, eine jailbroken Completion blockieren)

Guardrails werden einmalig beim Start des Proxys registriert (oder dynamisch über die DB/API) und laufen anschließend automatisch bei jedem passenden Request, oder nur, wenn ein Request sie explizit anfordert.

### Die Registry

`litellm/proxy/guardrails/guardrail_registry.py` ist das zentrale Stück: Es verwaltet `guardrail_initializer_registry` und `guardrail_class_registry`, Dictionaries, die den `litellm_params.guardrail`-String eines Guardrails (z. B. `"presidio"`, `"bedrock"`, `"lakera_v2"`) auf die Python-Factory/Klasse abbilden, die ihn erstellt. Die meisten Integrationen müssen nicht manuell zu diesen Dictionaries hinzugefügt werden: `get_guardrail_initializer_from_hooks()` und `get_guardrail_class_from_hooks()` durchlaufen jedes Unterverzeichnis von `litellm/proxy/guardrails/guardrail_hooks/`, importieren es und übernehmen, was auch immer es an `guardrail_initializer_registry` / `guardrail_class_registry` / `initialize_guardrail` exportiert. Eine neue Guardrail-Integration hinzuzufügen bedeutet daher lediglich, dort ein neues Unterverzeichnis anzulegen.

`InMemoryGuardrailHandler` (ebenfalls in dieser Datei) ist das Runtime-Objekt, das Guardrails tatsächlich aus einer Konfiguration oder einer DB-Zeile instanziiert, nachverfolgt, ob jedes einzelne aus der `config.yaml` oder aus der Guardrails-DB-Tabelle stammt, und Hot-Reinitialisierung unterstützt, wenn ein Administrator ein Guardrail über die UI/API bearbeitet, ohne den Proxy neu zu starten.

## 2. Die drei Hook-Punkte

`GuardrailEventHooks` (in `litellm/types/guardrails.py`) definiert die Lifecycle-Stufen, an die sich ein Guardrail anhängen kann:

| Event Hook | Wann er läuft | Typische Verwendung |
|---|---|---|
| `pre_call` | Bevor der Request an das LLM gesendet wird. Kann den Request komplett blockieren oder ihn umschreiben (z. B. PII maskieren), bevor überhaupt Tokens verbraucht werden. | Einen nicht erlaubten Prompt blockieren, Secrets/PII aus dem ausgehenden Prompt redigieren, einen Request ablehnen, der eine Policy-Prüfung nicht besteht, all das bevor man für einen LLM-Call bezahlt. |
| `during_call` | Wird parallel zum eigentlichen LLM-Call ausgeführt (`ProxyLogging.during_call_hook` in `litellm/proxy/utils.py` führt den `async_moderation_hook`/`apply_guardrail` jedes `during_call`-Guardrails gleichzeitig über `asyncio.gather` aus). | Eine Moderation-/Prompt-Injection-Prüfung durchführen, die den Beginn des Calls nicht blockieren muss, aber trotzdem in der Lage sein muss, die Response abzubrechen, bevor sie den Client erreicht. Hält die zusätzliche Latenz nahe an der eigenen Laufzeit des Guardrails, statt sie zusätzlich zur Latenz des LLM aufzuaddieren. |
| `post_call` | Nachdem das LLM eine Response erzeugt hat (`ProxyLogging.post_call_success_hook`), bevor sie an den Aufrufer zurückgegeben wird. | PII redigieren, die das Modell generiert hat, eine Response blockieren, die gegen eine Policy verstößt, eine LLM-as-a-Judge-Qualitätsprüfung auf der Completion durchführen. |

Zwei zusätzliche Hooks existieren speziell für MCP-Tool-Calls: `pre_mcp_call`, `during_mcp_call`, `post_mcp_call` (verwendet von Guardrails wie `mcp_security` und `tool_permission`, um MCP-Tool-Aufrufe auf die gleiche Weise zu inspizieren wie Chat-Requests), sowie `logging_only` (scannt eine Kopie des Requests/der Response rein zu Observability-Zwecken, blockiert nie) und `realtime_input_transcription` (für `/v1/realtime`-Audio-Sessions).

Ein Guardrail deklariert über `supported_event_hooks`, welche Hooks es unterstützt (z. B. unterstützt Presidio `pre_call`, `during_call`, `post_call`, `logging_only`, `pre_mcp_call`, `post_mcp_call`) und bekommt über das `mode`-Feld in seinen `litellm_params` einen (oder eine Liste, oder einen tag-basierten `Mode`) zugewiesen. Das Setzen von `LITELLM_STRICT_GUARDRAIL_MODES=false` stuft eine nicht unterstützte Mode-Konfiguration von einem Startup-Fehler zu einer Warnung herab; der Standard ist, beim Boot fail closed zu sein.

### `run_in_parallel` und `scan_raw_request`

Innerhalb eines einzelnen Hooks laufen mehrere Guardrails normalerweise sequenziell in Listenreihenfolge (sodass ein späteres Guardrail sieht, was ein früheres umgeschrieben hat). Zwei `litellm_params`-Flags ändern dieses Verhalten, beide werden in `CustomGuardrail.__init__` (`litellm/integrations/custom_guardrail.py`) behandelt:

- `run_in_parallel: true` lässt dieses Guardrail gleichzeitig mit den anderen opt-in-Guardrails desselben Hooks laufen. Nur sicher für reine Block-Guardrails, die den Request/die Response niemals mutieren.
- `scan_raw_request: true` scannt den Request immer so, wie er aussah, bevor irgendein Guardrail in diesem Hook lief, sodass ein früheres PII-maskierendes Guardrail einem späteren reinen Block-Guardrail nicht versehentlich einen Verstoß verbergen kann.

## 3. Guardrail-Integrationen in dieser Codebase

Jeder Eintrag unten hat ein Verzeichnis oder eine Datei unter `litellm/proxy/guardrails/guardrail_hooks/` und einen entsprechenden Wert im `SupportedGuardrailIntegrations`-Enum (`litellm/types/guardrails.py`). "Enterprise" bedeutet, dass die Klasse im Package `litellm_enterprise` liegt und der OSS-Proxy `CommonProxyErrors.missing_enterprise_package` wirft, falls es nicht installiert ist, oder dass die Klasse zur Laufzeit `premium_user` prüft.

### PII-, PHI- und Secret-/Credential-Erkennung

| Guardrail | Wert von `litellm_params.guardrail` | Was es tut | Lizenz |
|---|---|---|---|
| Presidio PII Masking | `presidio` | Ruft einen selbst gehosteten Microsoft-Presidio-Analyzer/Anonymizer auf (`PRESIDIO_ANALYZER_API_BASE`, `PRESIDIO_ANONYMIZER_API_BASE`), um Entitäten wie Namen, E-Mails, Sozialversicherungsnummern und Kreditkarten zu erkennen und zu maskieren. Unterstützt Aktionen pro Entität (`pii_entities_config`), Score-Schwellenwerte, eine Entity-Deny-List sowie `apply_to_output`, um auch Responses zu scannen. Datei: `guardrail_hooks/presidio.py`. | OSS |
| Hide Secrets | `hide-secrets` | Führt `detect-secrets` (AWS-Keys, Stripe-Keys, JWTs, Slack-/Discord-/Artifactory-Tokens und mehr) gegen Prompts/Responses aus und maskiert Treffer. Der Initializer importiert explizit `litellm_enterprise.enterprise_callbacks.secret_detection._ENTERPRISE_SecretDetection` und wirft einen Fehler, falls das Enterprise-Package fehlt. Datei: `guardrail_initializers.py` (`initialize_hide_secrets`), Klasse in `enterprise/litellm_enterprise/enterprise_callbacks/secret_detection.py`. | Enterprise |
| IBM Guardrails | `ibm_guardrails` | Kommuniziert mit einem IBM-FMS-Guardrails-Detector-Server oder -Orchestrator; wird mit Beispielkonfigurationen für Jailbreak- und PII-Detektoren ausgeliefert. Datei: `guardrail_hooks/ibm_guardrails/`. | OSS |
| Microsoft Purview DLP | `microsoft_purview` | Integriert sich mit dem Data-Loss-Prevention-Scanning von Microsoft Purview. Datei: `guardrail_hooks/microsoft_purview/`. | OSS |

### Prompt-Injection-, Jailbreak- und semantische Angriffserkennung

| Guardrail | Config-Wert | Was es tut | Lizenz |
|---|---|---|---|
| Lakera Guard (v1) | `lakera` | Ruft Lakeras `/moderations`-artigen Prompt-Injection-Klassifikator auf. Datei: `guardrail_hooks/lakera_ai.py`. | OSS |
| Lakera Guard (v2) | `lakera_v2` | Neuere Lakera-Integration mit Kategorie-Schwellenwerten (`LakeraCategoryThresholds`) und detaillierterer Aufschlüsselung markierter Kategorien. Datei: `guardrail_hooks/lakera_ai_v2.py`. | OSS |
| PromptGuard | `promptguard` | Führt einen Klassifikator im Stil von Metas Prompt Guard zur Jailbreak-/Injection-Erkennung aus. Datei: `guardrail_hooks/promptguard/`. | OSS |
| Semantic Guard | `semantic_guard` | Embedding-basierte Prompt-Injection-Erkennung mit `semantic-router`: Vergleicht Prompts anhand semantischer Ähnlichkeit statt Regex mit bekannten Angriffsmustern, im Modul-Docstring beschrieben als "smarter than regex, lighter than an LLM call". Datei: `guardrail_hooks/semantic_guard/`. | OSS |
| Azure Prompt Shield | `azure/prompt_shield` | Der dedizierte Prompt-Injection-/Jailbreak-Detektor von Azure AI Content Safety. Datei: `guardrail_hooks/azure/prompt_shield.py`. | OSS |
| Vigil Guard | `vigil_guard` | Prompt-Injection-/Jailbreak-Scanning über das Vigil-Projekt. Datei: `guardrail_hooks/vigil_guard/`. | OSS |
| Aim Security | `aim` | Aims LLM-Security-Guardrail für Prompt-/Response-Bedrohungen. Datei: `guardrail_hooks/aim/aim.py`. | OSS |
| Pangea | `pangea` | Pangea-AI-Guard-Integration. Datei: `guardrail_hooks/pangea/`. | OSS |
| Straiker | `straiker` | Straiker-AI-Security-Guardrail. Datei: `guardrail_hooks/straiker/`. | OSS |
| GraySwan | `grayswan` | GraySwans Cygnal-Guardrail zur Erkennung adversarialer Eingaben. Datei: `guardrail_hooks/grayswan/`. | OSS |
| RepelloAI | `repelloai` | Repello AIs Red-Team-basiertes Erkennungs-Guardrail. Datei: `guardrail_hooks/repelloai/`. | OSS |
| Qualifire | `qualifire` | Qualifires LLM-Safety-/Quality-Guardrail. Datei: `guardrail_hooks/qualifire/`. | OSS |
| Hiddenlayer | `hiddenlayer` | Hiddenlayers Modell-/Prompt-Security-Scanning. Datei: `guardrail_hooks/hiddenlayer/`. | OSS |
| PANW Prisma AIRS | `panw_prisma_airs` | Palo Alto Networks Prisma AIRS AI Runtime Security. Datei: `guardrail_hooks/panw_prisma_airs/`. | OSS |
| Cisco AI Defense | `cisco_ai_defense` | Ciscos AI-Defense-Guardrail, mit einer MCP-spezifischen Variante (`cisco_ai_defense_mcp.py`). Datei: `guardrail_hooks/cisco_ai_defense/`. | OSS |
| CrowdStrike AIDR | `crowdstrike_aidr` | CrowdStrikes AI Detection and Response Guardrail. Datei: `guardrail_hooks/crowdstrike_aidr/`. | OSS |
| Noma (v1/v2) | `noma` / `noma_v2` | Noma Securitys Daten-/Prompt-Security-Scanning. Datei: `guardrail_hooks/noma/`. | OSS |
| Lasso | `lasso` | Lasso Securitys LLM-Guardrail. Datei: `guardrail_hooks/lasso/`. | OSS |
| Pillar | `pillar` | Pillar Securitys Guardrail-Integration. Datei: `guardrail_hooks/pillar/`. | OSS |
| DynamoAI | `dynamoai` | DynamoAIs Guardrail-Integration. Datei: `guardrail_hooks/dynamoai/`. | OSS |
| Enkrypt AI | `enkryptai` | Enkrypt AIs Guardrail-Integration. Datei: `guardrail_hooks/enkryptai/`. | OSS |
| DeepKeep | `deepkeep` | DeepKeeps Guardrail-Integration. Datei: `guardrail_hooks/deepkeep/`. | OSS |
| Prompt Security | `prompt_security` | Prompt Securitys Guardrail-Integration. Datei: `guardrail_hooks/prompt_security/`. | OSS |
| XecGuard | `xecguard` | XecGuards Guardrail-Integration. Datei: `guardrail_hooks/xecguard/`. | OSS |
| Javelin | `javelin` | Javelins Guardrail-Integration. Datei: `guardrail_hooks/javelin/`. | OSS |
| Cato Networks | `cato_networks` | Cato Networks' Guardrail-Integration. Datei: `guardrail_hooks/cato_networks/`. | OSS |
| Onyx | `onyx` | Onyxs Guardrail-Integration. Datei: `guardrail_hooks/onyx/`. | OSS |
| Zscaler AI Guard | `zscaler_ai_guard` | Zscalers AI-Guard-Content-/Security-Scanning. Datei: `guardrail_hooks/zscaler_ai_guard/`. | OSS |
| Qohash (Qostodian Nexus) | `qostodian_nexus` | Qohashs Data-Security-Guardrail. Datei: `guardrail_hooks/qohash/`. | OSS |
| Singulr | `singulr` | Singulrs Guardrail-Integration. Datei: `guardrail_hooks/singulr/`. | OSS |
| Rubrik | `rubrik` | Rubriks Guardrail-Integration. Datei: `guardrail_hooks/rubrik/`. | OSS |
| Alice | `alice` | Alices Guardrail-Integration. Datei: `guardrail_hooks/alice/`. | OSS |
| Akto | `akto` | Aktos API-/LLM-Security-Guardrail. Datei: `guardrail_hooks/akto/`. | OSS |
| Headroom | `headroom` | Headrooms Guardrail-Integration. Datei: `guardrail_hooks/headroom/`. | OSS |
| Ovalix | `ovalix` | Ovalix' Guardrail-Integration. Datei: `guardrail_hooks/ovalix/`. | OSS |
| Guardrails AI | `guardrails_ai` | Integration mit dem Open-Source-Validator-Framework Guardrails AI. Datei: `guardrail_hooks/guardrails_ai/`. | OSS |
| Generic Guardrail API | `generic_guardrail_api` | Ein schlanker Adapter, mit dem man auf jeden HTTP-Endpoint zeigen kann, der den einfachen Guardrail-API-Vertrag von LiteLLM implementiert (`/beta/litellm_basic_guardrail_api`), für Guardrail-Anbieter ohne dedizierte Integration. Datei: `guardrail_hooks/generic_guardrail_api/`. | OSS |

### Content Moderation / Toxicity

| Guardrail | Config-Wert | Was es tut | Lizenz |
|---|---|---|---|
| OpenAI Moderation (nativ) | `openai_moderation` | Ruft den `/v1/moderations`-Endpoint von OpenAI auf, um Inhalte auf Hass, Selbstverletzung, sexuelle und gewalttätige Kategorien zu bewerten. Datei: `guardrail_hooks/openai/moderations.py`. | OSS |
| Azure Text Moderation | `azure/text_moderations` | Die Text-Moderation-Kategorien von Azure AI Content Safety. Datei: `guardrail_hooks/azure/text_moderation.py`. | OSS |
| Aporia AI | `aporia` | Aporias Content-/PII-/Halluzinations-Guardrail-Policies. Datei: `guardrail_hooks/aporia_ai/aporia_ai.py`. | OSS |
| Model Armor | `model_armor` | Content-Safety-Scanning von Google Cloud Model Armor, inklusive eines eigenen File-Scanning-Pfads (`file_scanning.py`). Datei: `guardrail_hooks/model_armor/`. | OSS |
| LiteLLM Content Filter | `litellm_content_filter` | Eingebauter Regex-/Keyword-Content-Filter mit konfigurierbaren Blocked-Word-Listen und Pattern-Kategorien (`patterns.py`, `categories/`), plus einem "Competitor Intent"-Subfeature (`competitor_intent/`), das erkennt, ob ein Prompt nach einem namentlich genannten Konkurrenten fragt. Datei: `guardrail_hooks/litellm_content_filter/`. | OSS |
| LLM-as-a-Judge | `llm_as_a_judge` | Verwendet einen zweiten LLM-Call, um eine Response gegen gewichtete, vom Administrator definierte Kriterien zu bewerten und niedrig bewertete Responses zu blockieren/markieren. Datei: `guardrail_hooks/llm_as_a_judge/`. | OSS |

### Legacy-Enterprise-Callbacks (nicht Teil des `guardrails:`-Systems)

Eine kleine Anzahl älterer Content-Safety-Integrationen existiert noch unter `enterprise/enterprise_hooks/` (`openai_moderation.py`, `google_text_moderation.py`, `banned_keywords.py`, `blocked_user_list.py`) und wird über die allgemeine `litellm_settings.callbacks`-Liste eingebunden statt über den in diesem Kapitel beschriebenen `guardrails:`-Block (siehe `litellm/proxy/common_utils/callback_utils.py`). Sie stammen aus der Zeit vor dem heutigen `CustomGuardrail`/`guardrails:`-Modell. Neue Content-Safety-Anforderungen sollten die oben genannten Guardrail-Integrationen verwenden; diese werden hier nur erwähnt, weil sie nur in der Enterprise-Version verfügbar sind und in älteren Konfigurationen noch vorkommen können.

### Amazon Bedrock Guardrails

`bedrock` (Datei `guardrail_hooks/bedrock_guardrails.py`) ruft ein AWS Bedrock Guardrail auf, das man bereits in der AWS-Konsole erstellt und konfiguriert hat (Denied Topics, Content Filters, Word Filters, PII-/Sensitive-Information-Filter, Contextual-Grounding-Checks). Da das LiteLLM-Deployment dieses Teams bereits über Terraform auf AWS läuft, ist dies in der Regel das Guardrail mit der geringsten Einstiegshürde: kein neuer Anbieter, IAM-basierte Authentifizierung, und die Guardrail-Policy selbst wird in Bedrock verwaltet statt in LiteLLM. Die Konfiguration benötigt `guardrailIdentifier` und `guardrailVersion` (siehe das Docstring-Beispiel am Anfang von `litellm/types/guardrails.py`). OSS.

### Tool-, Code- und MCP-Sicherheit

| Guardrail | Config-Wert | Was es tut | Lizenz |
|---|---|---|---|
| Tool Permission | `tool_permission` | Erlaubt/verweigert einzelne Tool-Calls (nach Tool-Name oder Pattern), die ein Modell aufzurufen versucht, unabhängig von einem bestimmten Anbieter. Datei: `guardrail_hooks/tool_permission.py`. | OSS |
| Tool Policy | `tool_policy` | Umfassendere Policy-Engine, um einzuschränken, welche Tools/Argumente erlaubt sind. Datei: `guardrail_hooks/tool_policy/`. | OSS |
| Block Code Execution | `block_code_execution` | Erkennt eingezäunte Markdown-Code-Blöcke in einem Request oder einer Response und blockiert/maskiert sie, wenn die Sprache mit einer konfigurierten Deny-List übereinstimmt (oder alle Code-Blöcke, falls die Liste leer ist), mit Confidence-Scoring und einem einstellbaren Schwellenwert. Datei: `guardrail_hooks/block_code_execution/block_code_execution.py`. | OSS |
| Custom Code Guardrail | `custom_code` | Führt eine vom Nutzer bereitgestellte Funktion `apply_guardrail(inputs, request_data, input_type)` in einer Sandbox aus, mit von LiteLLM bereitgestellten Primitives (`regex_match`, `block`, `allow`, `http_post`, etc.), sodass Administratoren maßgeschneiderte Logik schreiben können, ohne ein vollständiges Python-Plugin zu benötigen. Dateien: `guardrail_hooks/custom_code/` (`sandbox.py`, `primitives.py`). | OSS |
| MCP Security | `mcp_security` | Validiert, dass jeder in der Tool-Liste eines Requests referenzierte MCP-Server tatsächlich auf diesem LiteLLM-Gateway registriert ist, und blockiert oder alarmiert bei nicht registrierten Servern. Datei: `guardrail_hooks/mcp_security/mcp_security_guardrail.py`. | OSS |
| MCP End-User Permission | `mcp_end_user_permission` | Setzt Berechtigungen pro Endnutzer für den MCP-Tool-Zugriff durch. Datei: `guardrail_hooks/mcp_end_user_permission/`. | OSS |
| MCP JWT Signer | `mcp_jwt_signer` | Signiert/validiert JWTs, die in MCP-Tool-Call-Abläufen verwendet werden. Datei: `guardrail_hooks/mcp_jwt_signer/`. | OSS |

### Vollständig benutzerdefinierte Guardrails

Über das oben beschriebene sandboxed `custom_code`-Guardrail hinaus kann man `litellm_params.guardrail` auch auf einen gepunkteten Python-Pfad zeigen lassen (z. B. `my_module.MyGuardrailClass`), auf jede Subklasse von `CustomGuardrail`, die man selbst schreibt und zusammen mit dem Proxy deployt. `InMemoryGuardrailHandler._create_callbacks` erkennt den `"."` im Guardrail-Wert und lädt ihn über `get_instance_fn` (`guardrail_registry.py`, `initialize_custom_guardrail`), statt ihn in der eingebauten Registry nachzuschlagen. Dies ist derselbe Mechanismus, den die Test-Suite in `litellm/proxy/example_config_yaml/test_pipeline_config.yaml` verwendet (`pipeline_test_guardrails.StrictFilter`).

## 4. Guardrails konfigurieren

### Der `guardrails:`-Abschnitt der config.yaml

Guardrails werden entweder im obersten `guardrails:`-Block oder unter `litellm_settings.guardrails` deklariert (beide Formen werden akzeptiert; die obigen Beispiele für Generic Guardrail API und IBM verwenden jeweils eine der beiden Formen). Jeder Eintrag hat einen `guardrail_name` (wie das Guardrail an anderer Stelle referenziert wird, z. B. in `extra_body`) und einen `litellm_params`-Block, dessen `guardrail`-Feld die Integration auswählt:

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

### Scoping: global, Team, Key und pro Request

- **Global (`default_on: true`)**: Das Guardrail läuft bei jedem Request, der seinen konfigurierten Hook erreicht, ohne dass der Aufrufer es explizit anfordern muss. Ein Key oder Team kann über `opted_out_global_guardrails` in seinen Metadaten von einem bestimmten globalen Guardrail ausgenommen werden, oder über `disable_global_guardrails` von allen globalen Guardrails (beides sind vom Administrator gesetzte Key-/Team-Metadatenfelder, gelesen in `CustomGuardrail.get_disable_global_guardrail` / `get_opted_out_global_guardrails_from_metadata`; sie werden niemals aus dem Request-Body selbst gelesen, sodass sich ein Aufrufer nicht selbst ausnehmen kann).
- **Pro Team / pro Key (Opt-in, `default_on` nicht gesetzt oder `false`)**: Ein benanntes Guardrail läuft nur bei Requests, die diesen Namen explizit auflisten. Team- und Key-Objekte (verwaltet über `/team/update` und `/key/update` oder die Admin UI) können eine standardmäßige `guardrails`-Liste tragen, die in die Metadaten jedes Requests eingemischt wird, wodurch das Guardrail effektiv auf dieses Team oder diesen Key beschränkt wird, ohne dass jeder Aufrufer es pro Call angeben muss.
- **Pro Request**: Jeder Request-Body kann ein Top-Level-Array `"guardrails": [...]` enthalten, das benennt, welche konfigurierten Guardrails nur für diesen Call angewendet werden sollen. Einträge können ein einfacher Name (`"pii-masking"`) sein oder ein Objekt, das dynamische Parameter für diesen Call trägt: `{"pii-masking": {"extra_body": {"success_threshold": 0.9}}}`, abgerufen innerhalb des Guardrails über `get_guardrail_dynamic_request_body_params`. Die Übergabe von `extra_body` auf diese Weise erfordert eine Premium-Lizenz (`_validate_premium_user`); Non-Premium-Deployments können weiterhin auswählen, welche benannten Guardrails pro Request laufen, aber deren Parameter nicht pro Request überschreiben.

### Tag-basierter Modus (Enterprise)

Statt eines einzelnen `mode` kann `litellm_params.mode` ein `Mode`-Objekt sein, das Request-Tags auf unterschiedliche Hooks abbildet (z. B. für ein `"strict"`-Tag als `pre_call` laufen, ansonsten als `post_call`). Dies ist hinter `litellm_enterprise` abgesichert (`EnterpriseCustomGuardrailHelper._should_run_if_mode_by_tag` wirft einen Fehler, sofern `premium_user` nicht wahr ist).

## 5. Wie Verstöße sichtbar werden

Was der Client sieht, hängt davon ab, welche Exception das Guardrail wirft (alle definiert in `litellm/exceptions.py`, alle erkannt von `is_guardrail_intervention()` in `litellm/integrations/custom_guardrail.py`):

| Exception | HTTP-Verhalten aus Sicht des Clients |
|---|---|
| `GuardrailRaisedException` (Generic Guardrail API, Tool Permission, Block-/Deny-Entscheidungen) | Der Proxy gibt einen HTTP-Fehler mit dem `status_code` der Exception zurück (Standard 400) sowie eine Meldung, die das Guardrail und den Grund benennt. |
| `BlockedPiiEntityError` (Presidio, wenn ein erkannter Entitätstyp auf `BLOCK` statt `MASK` konfiguriert ist) | HTTP 400 mit einer Meldung, die den blockierten Entitätstyp und das Guardrail nennt, das ihn erkannt hat. |
| `ModifyResponseException` | Wird vom Proxy abgefangen und in ein HTTP 200 umgewandelt, dessen Body die eigene Verstoßmeldung des Guardrails ist, sodass der Aufrufer eine normal aussehende Chat-Completion-Response erhält statt eines Fehlers, wobei der beanstandete Call entweder nie ausgeführt wird (pre-/during-call) oder seine eigentliche Antwort ersetzt wird (post-call). Wird von Guardrails verwendet, die über `raise_passthrough_exception` einen "Passthrough"-Modus unterstützen. |
| `SensitiveDataRouteException` | Wird überhaupt nicht als Fehler sichtbar: Der Proxy leitet den Request stattdessen an ein anderes (z. B. On-Premise-)Modell um, statt ihn zu blockieren, optional mit "Sticky"-Bindung der Session an dieses Modell für nachfolgende Turns (`sticky_session_routing`). |

Ein Guardrail kann sich auch dafür entscheiden, überhaupt nicht zu blockieren, sondern stattdessen `inject_advisory_message` aufzurufen, was eine System-Message anhängt, die dem Modell selbst mitteilt, dass die letzte Nachricht des Nutzers markiert wurde, sodass das Modell eigenes Urteilsvermögen einsetzen kann, statt dass der Request hart blockiert oder stillschweigend zugelassen wird.

Jeder Guardrail-Aufruf, ob er zulässt, maskiert oder blockiert, wird über `add_standard_logging_guardrail_information_to_request_data` in `standard_logging_guardrail_information` erfasst, das in den Standard-Logging-Payload einfließt (und von dort in alle aktivierten Logging-Integrationen, etwa DataDog, Langfuse, OTEL oder Spend Logs) sowie in einen OTEL-Guardrail-Span. Der Guardrails Monitor der Admin UI (`ui/litellm-dashboard/src/components/GuardrailsMonitor/`) liest diese Daten, um Guardrail-Trefferraten, Latenz und Kosten im Zeitverlauf anzuzeigen; das UI-Kapitel behandelt diese Ansicht ausführlich.

## 6. Durchgerechnetes Beispiel: PII-Masking mit Presidio

Dies setzt voraus, dass die Analyzer- und Anonymizer-Container von Presidio bereits laufen und vom Proxy aus erreichbar sind (es sind separate Dienste, die LiteLLM über HTTP aufruft, nicht etwas, das LiteLLM selbst ausführt).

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

Zeile für Zeile:

- `guardrail_name` ist ein beliebiges Label; darauf verweist man aus dem `"guardrails": ["pii-masking"]`-Array eines Request-Bodys oder aus den Default-Guardrail-Listen von Team/Key.
- `litellm_params.guardrail: presidio` weist `guardrail_registry.py` an, eine `_OPTIONAL_PresidioPIIMasking`-Instanz zu erstellen.
- `mode: pre_call` führt den Scan in `ProxyLogging.pre_call_hook` aus, bevor irgendwelche Tokens an das LLM gesendet werden; verwende `during_call`, um den Scan mit dem LLM-Call zu überlappen, oder `post_call`, um nur das zu scannen, was zurückkommt.
- `default_on: true` macht dies zu einem globalen Guardrail; jeder Request trifft darauf, es sei denn, der Key/das Team des Aufrufers hat `pii-masking` in `opted_out_global_guardrails`, oder `disable_global_guardrails` ist gesetzt.
- `pii_entities_config` bildet Presidio-Entitätstypen auf eine Aktion ab: `MASK` ersetzt die erkannte Textstelle, `BLOCK` wirft `BlockedPiiEntityError` (HTTP 400), statt den Request durchzulassen.
- `presidio_score_thresholds` erlaubt es, für einen bestimmten Entitätstyp eine höhere Konfidenz zu verlangen, bevor darauf reagiert wird, pro Entität, und überschreibt damit einen globalen Standard-Schwellenwert.
- `apply_to_output: true` führt denselben Scan gegen die Response des Modells aus (die `post_call`-Seite derselben Guardrail-Instanz), sodass ein Modell, das eine erkannte Sozialversicherungsnummer aus dem Kontext zurückgibt, trotzdem redigiert wird, bevor der Client sie sieht.
- `presidio_analyzer_api_base` / `presidio_anonymizer_api_base` verweisen auf die selbst gehosteten Presidio-Dienste; beide sind erforderlich (das Guardrail wirft beim Start einen Fehler, falls eines davon fehlt), und `os.environ/...` bezieht den Wert aus einer Umgebungsvariable, statt ihn fest in der YAML zu hinterlegen.
