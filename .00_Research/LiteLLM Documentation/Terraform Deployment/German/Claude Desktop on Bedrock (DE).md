# Claude Desktop Drittanbieter-Inferenz über LiteLLM auf Bedrock

## Zielsetzung

Bewertung, ob Claude Desktop so konfiguriert werden kann, dass die Modell-Inferenz über das bereitgestellte LiteLLM-Gateway zu AWS Bedrock geleitet wird, anstelle einzelner Anthropic-Team-Abonnements, als Grundlage für den Wegfall der Abonnementkosten pro Mitarbeiter.

Die Erkenntnisse basieren auf der aktuell veröffentlichten Dokumentation von Anthropic, die direkt verifiziert und nicht lediglich angenommen wurde, da es sich um ein externes Produkt außerhalb dieses Repositorys handelt, das sich im Laufe der Zeit ändern kann.

**Status: Funktionsfähigkeit bestätigt.** End-to-End gegen den bereitgestellten LiteLLM-Stack getestet, über das unten beschriebene Evaluierungsverfahren auf einem einzelnen Rechner. Echte mehrstufige Konversationen im Chat-Tab, unter Verwendung beider konfigurierten Modelle, wurden erfolgreich abgeschlossen und mit präzisen Kostendaten protokolliert.

## Machbarkeit

Bestätigt. Dies ist ein dokumentierter, offizieller Deployment-Modus von Anthropic und kein Workaround: **"Claude Desktop on 3P" (Drittanbieter)**. In der Praxis validiert, nicht nur in der Dokumentation.

## Funktionsweise

Aus der Dokumentation von Anthropic (`claude.com/docs/third-party/claude-desktop/overview`):

> "Claude Desktop on third-party (3P) is a deployment mode of Claude Desktop that routes **all** model inference through a provider you configure: Google Cloud's Agent Platform, Amazon Bedrock, Microsoft Foundry, **any compatible gateway you operate**, or the Anthropic API directly."

> "You get the **full Claude Desktop experience (Chat, Cowork, and Code)**... with inference and billing handled by the provider you choose."

Dies ist eine vollständige Änderung des Deployment-Modus für die gesamte Anwendung und betrifft alle drei Tabs. Der Chat-Tab, die primäre Oberfläche für die allgemeine Nutzung durch Mitarbeiter, ist ausdrücklich eingeschlossen.

## Ablösung des Abonnements

Bestätigt (`code.claude.com/docs/en/llm-gateway`):

> "While a gateway credential variable... is active, a developer's claude.ai subscription **isn't used**: the credential replaces the subscription login for that session, and the subscription's usage limits don't apply. That traffic is billed per token to whoever owns the credential the gateway forwards, such as... your Amazon Bedrock... account when the gateway routes there."

Im 3P-Modus zeigt der Anmeldebildschirm laut Dokumentation zusätzlich: "offers the option to **skip Anthropic authentication** and start the app using your inference-provider configuration instead." Ein Claude-Konto oder -Abonnement ist in diesem Modus nicht Teil des Authentifizierungsablaufs.

## Integrationspunkt: LiteLLM als Gateway

Amazon Bedrock ist eine von vier direkt unterstützten Provider-Optionen. **"Any compatible gateway you operate"** wird separat als unterstützte Option aufgeführt, das heißt, Claude Desktop kann auf den LiteLLM-Endpoint verweisen, der wiederum Bedrock aufruft.

Das Routing über LiteLLM anstatt direkt zu Bedrock ist die bevorzugte Konfiguration: Es ist der Mechanismus, durch den die in diesem Deployment bereits etablierte Governance-Schicht (Spend Tracking, Budgets, Guardrails, Virtual Keys) auf diesen Traffic angewendet wird. Anthropics Konzept der "gateway credential" entspricht direkt den LiteLLM Virtual Keys, einem pro Mitarbeiter, unter Verwendung desselben Modells, das an anderer Stelle in diesem Deployment bereits validiert wurde.

## Deployment-Anforderungen

| Anforderung | Detail |
|---|---|
| Distributionsmechanismus | Betriebssystem-native Konfiguration, flottenweit über MDM (Jamf, Intune, Workspace ONE, Group Policy) bereitgestellt, gemäß dem 3P-Architekturmodell. Eine Pilotgruppe kann pro Rechner ohne MDM konfiguriert werden |
| Gateway-Protokollkompatibilität | LiteLLM muss das in Anthropics Gateway-Kompatibilitätsleitfaden definierte Wire-Format implementieren (`/docs/en/llm-gateway-protocol`). Siehe Offene Punkte |
| Mitarbeiterspezifische Credentials | Werden über dieselbe MDM-Konfiguration verteilt; entsprechen den LiteLLM Virtual Keys |

## Umgang mit Daten

Gemäß der 3P-Übersicht wird der Konversationsverlauf lokal auf dem Gerät des Nutzers gespeichert, nicht zentral in den Systemen von Anthropic, und auch nicht zwangsläufig in den Systemen von LiteLLM, sofern das Logging nicht explizit so konfiguriert ist, dass Prompt-/Response-Inhalte erfasst werden. Inferenzanfragen wandern vom Rechner des Nutzers zum konfigurierten Endpoint (LiteLLM, dann Bedrock). Dieser Datenfluss sollte vor einem breiteren Rollout gegen die für den bestehenden Bedrock-Hub bereits etablierte ISO-27001-/DSGVO-Haltung bewertet werden.

## Deployment-Kontext

Anthropics Dokumentation positioniert den 3P-Modus primär für regulierte oder Compliance-getriebene Organisationen ("standard Claude Desktop... is simpler to deploy... Choose 3P when routing inference through Anthropic's API is not an option"), mit wiederholter Betonung von HIPAA und Datenresidenz. Nichts in der Dokumentation beschränkt diesen Modus auf diesen Anwendungsfall; die hier beabsichtigte Nutzung (Kosten-/Architekturkonsolidierung statt regulatorischer Notwendigkeit) ist eine gültige, aber weniger verbreitete Anwendung derselben Funktion.

## Testverfahren: Evaluierung auf einem einzelnen Rechner

Anthropic dokumentiert einen Evaluierungsweg auf einem einzelnen Rechner, unabhängig von MDM, der genau für dieses Szenario gedacht ist.

1. Einen dedizierten LiteLLM Virtual Key für den Test erstellen, mit begrenztem Budget, getrennt vom Master Key
2. Claude Desktop auf einem einzelnen Testrechner von `claude.com/download` installieren. Nicht anmelden
3. Den Entwicklerkonfigurationsbildschirm aktivieren: `Help → Troubleshooting → Enable Developer Mode`, dann `Developer → Configure Third-Party Inference…`
4. Die Verbindung konfigurieren:
   - Connection type: Gateway
   - Gateway base URL: der LiteLLM-Endpoint (erfordert HTTPS oder ausschließlich `http://localhost`/Loopback; siehe Bekannte Einschränkungen)
   - Credential kind and credential: der Test-Virtual-Key
5. Apply Changes auswählen, dann Save & Restart. Der Anmeldebildschirm sollte eine Option zum Start im Drittanbieter-Modus anzeigen. Fehlt diese Option, wurde die Konfiguration nicht akzeptiert
6. Über `Help → Troubleshooting → Copy Managed Configuration Report` verifizieren, welcher meldet, welche Konfigurationsschlüssel gelesen wurden und ob das Credential validiert wurde
7. Eine Nachricht im Chat-Tab senden, dann den LiteLLM-Endpoint `/spend/logs` prüfen. Eine protokollierte Anfrage mit Kosten und Modell bestätigt, dass die Anfrage über LiteLLM zu Bedrock geroutet wurde
8. Bei einem Fehlschlag das Anwendungslog konsultieren: `~/Library/Logs/Claude-3p/main.log` (macOS) oder `%LOCALAPPDATA%\Claude-3p\Logs\main.log` (Windows)

### HTTPS-Anforderung (Gelöst)

Das Feld Gateway base URL erzwingt HTTPS oder ausschließlich `http://localhost` (Loopback). Eine reine HTTP-URL zu einer Nicht-Loopback-Adresse wird durch die clientseitige Validierung abgelehnt. TLS war eine Voraussetzung für diesen Test und wurde vor dem Testen abgeschlossen (siehe das Dokument TLS/SSL Configuration); der bereitgestellte Endpoint, `https://litellm.diu-service.com/`, erfüllte diese Anforderung unmittelbar.

### Modell-Discovery: Bestätigtes Verhalten und eine echte Lücke

Die Modell-Discovery gegen den bereitgestellten Endpoint war erfolgreich und lieferte 24 Modelle, deutlich mehr als die zwei explizit konfigurierten Aliase. Der Wildcard-Eintrag `proxy_config` (`bedrock/eu.anthropic.*`) sorgt dafür, dass die `/v1/models`-Antwort von LiteLLM jedes Claude-Modell enthält, das der interne Katalog diesem Präfix zuordnet, nicht nur die Modelle, auf die dieses Bedrock-Konto aktuell aktiven Zugriff hat.

Dies führte beim ersten Verbindungstest zu einem echten Fehlschlag: Claude Desktop wählte `bedrock/eu.anthropic.claude-3-haiku-20240307-v1:0`, ein Legacy-Modell, aus der entdeckten Liste aus, und Bedrock lehnte es ab:

> "Access denied. This Model is marked by provider as Legacy and you have not been actively using the model in the last 30 days. Please upgrade to an active model on Amazon Bedrock"

Dies ist eine Einschränkung des Modell-Lebenszyklus auf Seiten von AWS Bedrock, kein Defekt von LiteLLM oder Claude Desktop. Es bestätigt, dass eine breite Wildcard-Discovery als alleiniger Mechanismus zur Modellauswahl für Endnutzer ungeeignet ist, da sie Modelle offenlegt, die das Konto nicht zuverlässig nutzen kann.

**Lösung**: Das Desktop-seitige Override-Feld **Model list** wurde explizit auf die zwei bekanntermaßen funktionierenden Aliase gesetzt (`claude-sonnet` zuerst, wodurch es als Standard festgelegt wird; `claude-opus` an zweiter Stelle), wodurch die Abhängigkeit von der vollständigen entdeckten Liste für Standard-/Auswahlzwecke umgangen wird. Die Modell-Discovery kann zu Informationszwecken aktiviert bleiben, ohne zu beeinflussen, welches Modell tatsächlich standardmäßig verwendet wird.

## Testergebnisse

Getestet über das Evaluierungsverfahren auf einem einzelnen Rechner gegen das Live-Deployment (`https://litellm.diu-service.com/`), unter Verwendung eines dedizierten Virtual Keys (Alias: `claude desktop test`).

- **Verbindungstest**: erfolgreich (`Inference — 1-token completion in 1101 ms · via static key`), nachdem das Model-list-Override angewendet wurde
- **Mehrstufige Konversation im Chat-Tab**: über mehrere Turns hinweg erfolgreich abgeschlossen, unter Verwendung von sowohl `claude-sonnet` als auch `claude-opus`, alle Anfragen protokolliert mit `call_type=anthropic_messages`, was bestätigt, dass die Anfragen wie erwartet über den Anthropic-Messages-Endpoint von LiteLLM geroutet wurden
- **Spend Tracking**: Alle Anfragen, einschließlich der zuvor abgelehnten Anfrage an das Legacy-Modell, erscheinen in `/spend/logs` mit präzisen Kosten-, Token- und Modelldaten. Gesamtausgaben für die Testsitzung: etwa 0,73 $
- **Beobachtetes Kostenverhalten**: Die Token-Anzahl pro Turn stieg im Laufe der Konversation erheblich an (406 Tokens bei der ersten Nachricht, etwa 39.000 Tokens bis zur sechsten), was damit übereinstimmt, dass bei jedem Turn der vollständige Konversationsverlauf erneut gesendet wird. Dies ist erwartetes LLM-Chat-Verhalten, kein Defekt, stellt aber einen wesentlichen Kostentreiber dar, der bei der Budgetierung eines breiteren Rollouts berücksichtigt werden muss
- **Beobachtetes Kostengefälle zwischen Modellen**: Eine Opus-Anfrage (36.861 Tokens) kostete 0,41 $; vergleichbar große Sonnet-Anfragen kosteten 0,015-0,25 $. Die Opus-Nutzung sollte bei Kostenprojektionen gesondert berücksichtigt werden, falls sie breiter verfügbar gemacht wird

## Offene Punkte

- **Protokollkompatibilität speziell für den Chat-Tab**: Das detaillierte Kompatibilitätsprotokoll (Header, Feature-Pass-through, Streaming-Verhalten) ist im Gateway-Leitfaden von Claude Code dokumentiert. Tests bestätigen, dass die Anfragen des Chat-Tabs denselben `anthropic_messages`-Call-Type verwenden und erfolgreich abgeschlossen werden; der volle Umfang der Protokoll-Parität mit Claude Code (Beta-Header, Tool-Use-Felder usw.) wurde nicht unabhängig geprüft, ist aber für den oben bestätigten funktionierenden Zustand nicht erforderlich
- **Wildcard-Scope**: Der Eintrag `bedrock/eu.anthropic.*` von `proxy_config` sollte dahingehend überprüft werden, ob er eingeschränkt werden sollte, da er über die Discovery Legacy-/unbrauchbare Modelle offenlegt. Die aktuelle Abhilfe ist das Desktop-seitige Model-list-Override; an der LiteLLM-seitigen Konfiguration wurde keine Änderung vorgenommen
- Die Mechanik des flottenweiten MDM-Rollouts (Konfigurationsauslieferung, mitarbeiterspezifische Credential-Bereitstellung) bleibt über das hier validierte Verfahren auf einem einzelnen Rechner hinaus im Detail undokumentiert

## Quellen

- [Claude Desktop on 3P: Overview](https://claude.com/docs/third-party/claude-desktop/overview)
- [Installation and setup, including single-machine evaluation](https://claude.com/docs/third-party/claude-desktop/installation)
- [Other LLM gateways](https://code.claude.com/docs/en/llm-gateway)
- [Connect Claude Code to an LLM gateway](https://code.claude.com/docs/en/llm-gateway-connect)
- [Claude Code gateway compatibility guide](https://code.claude.com/docs/en/llm-gateway-protocol)
- [Enterprise network configuration](https://code.claude.com/docs/en/network-config)
- [Claude in Amazon Bedrock (Opus 4.7 and later)](https://platform.claude.com/docs/en/build-with-claude/claude-in-amazon-bedrock)
