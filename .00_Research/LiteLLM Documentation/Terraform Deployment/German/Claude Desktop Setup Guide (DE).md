# Claude Desktop Einrichtungsanleitung: LiteLLM-Gateway auf Bedrock

## Zweck

Dieses Dokument beschreibt das Verfahren zur Konfiguration von Claude Desktop, um die Modellinferenz über das LiteLLM-Gateway zu AWS Bedrock zu leiten, anstelle eines Anthropic-Team-Abonnements. Es handelt sich um ein Einrichtungsverfahren für eine einzelne Maschine. Die zugrunde liegende Recherche, die Protokollergebnisse und die Testergebnisse, auf denen dieses Verfahren basiert, finden Sie in `Claude Desktop on Bedrock.md`.

Dieses Verfahren wurde anhand des Live-Deployments unter `https://litellm.diu-service.com/` validiert.

## Voraussetzungen

- Zugriff auf das LiteLLM-Admin-Dashboard (`https://litellm.diu-service.com/`)
- Claude Desktop-Installer, heruntergeladen von `claude.com/download`, der auf der Zielmaschine noch nicht installiert ist und bei dem noch keine Anmeldung erfolgt ist

## Schritt 1: Virtuellen Schlüssel erstellen

1. Bei dem LiteLLM-Dashboard anmelden
2. Zu **Virtual Keys** navigieren
3. Einen neuen Schlüssel für diesen Benutzer oder Zweck erstellen. Diesem einen aussagekräftigen Alias zuweisen (zum Beispiel den Namen des Mitarbeiters oder `claude-desktop-<name>`) sowie, sofern eine benutzerbezogene Budgetrichtlinie gilt, ein Budgetlimit
4. Den generierten Schlüsselwert notieren. Er wird nur einmal bei der Erstellung angezeigt

## Schritt 2: Claude Desktop installieren

1. Den Installer für die Zielplattform von `claude.com/download` herunterladen
2. Den Installer ausführen
3. Die App starten. **Nicht anmelden und kein Anthropic-Konto erstellen.** Eine Anmeldung vor Abschluss der Konfiguration müsste später wieder rückgängig gemacht werden

## Schritt 3: Entwicklermodus aktivieren

1. Auf dem Anmeldebildschirm das Menü öffnen:
   - macOS: Menüleiste
   - Windows: Anwendungsmenü (☰) oben links auf dem Anmeldebildschirm
2. **Help → Troubleshooting → Enable Developer Mode** auswählen
3. **Developer → Configure Third-Party Inference…** auswählen

Dadurch öffnet sich das Konfigurationsfenster für die Drittanbieter-Inferenz.

## Schritt 4: Gateway-Verbindung konfigurieren

Im Abschnitt **Connection**:

| Feld | Wert |
|---|---|
| Connection type | Gateway |
| Credential kind | Static API key |
| Gateway API key | Der virtuelle Schlüsselwert aus Schritt 1 |
| Gateway base URL | `https://litellm.diu-service.com/` |
| Gateway auth scheme | Auf dem Standardwert belassen, sofern nicht anders angewiesen |

**Artifact preview iframe origin**, **Custom inference headers** und **Stream idle timeout** auf den Standardwerten belassen. Der Standard-Stream-Idle-Timeout von `300` Sekunden wurde als ausreichend validiert.

## Schritt 5: Modellliste konfigurieren

Im Abschnitt **Models** unter **Model list** zwei Einträge hinzufügen. Sich nicht allein auf die Modellerkennung verlassen, um das Standardmodell oder die verfügbaren Modelle zu bestimmen (siehe Modellerkennungsverhalten weiter unten).

**Eintrag 1 (Standardmodell):**

| Feld | Wert |
|---|---|
| Model ID | `claude-sonnet` |
| Display name | Claude Sonnet 4.6 (oder leer lassen, um den Namen automatisch aus der ID zu formatieren) |

**Eintrag 2:**

| Feld | Wert |
|---|---|
| Model ID | `claude-opus` |
| Display name | Claude Opus 4.6 (oder leer lassen, um den Namen automatisch aus der ID zu formatieren) |

Der erste Eintrag in der Liste wird zum Standardmodell. Sicherstellen, dass der Anzeigename jedes Eintrags mit dem tatsächlich dahinterstehenden Modell übereinstimmt; ein falscher Anzeigename beeinträchtigt zwar nicht das Routing, führt den Benutzer bei der Modellauswahl jedoch in die Irre.

Die Modellerkennung kann aktiviert bleiben; sie überschreibt die explizite Modellliste nicht hinsichtlich der Standardauswahl.

## Schritt 6: Übernehmen und neu starten

1. **Apply Changes** auswählen
2. **Save & Restart** auswählen

Die App startet neu und kehrt zum Anmeldebildschirm zurück, der nun eine Option zum Start im Drittanbietermodus anstelle der Anmeldung bei Anthropic anbieten sollte. Erscheint diese Option nicht, wurde die Konfiguration nicht übernommen; die Schritte 4-5 vor dem Fortfahren erneut überprüfen.

## Schritt 7: Verbindung überprüfen

Vor der Nutzung die Konfiguration auf zwei Arten überprüfen:

1. Im Fenster Configure Third-Party Inference **Test connection** auswählen. Ein erfolgreiches Ergebnis meldet einen abgeschlossenen Inferenzaufruf (zum Beispiel `Inference — 1-token completion in <n> ms · via static key`)
2. **Help → Troubleshooting → Copy Managed Configuration Report** auswählen, um zu bestätigen, welche Konfigurationsschlüssel gelesen wurden und dass die Anmeldedaten erfolgreich validiert wurden

Schlägt Test Connection mit einem Fehler fehl, der ein bestimmtes Modell als veraltet, nicht mehr unterstützt oder als Zugriff verweigert bezeichnet, liegt die Ursache auf der Bedrock-Seite für dieses spezifische Modell, nicht an der Gateway-Konfiguration; sicherstellen, dass die Modellliste wie in Schritt 5 angegeben gesetzt ist und nicht der Erkennung überlassen wird.

## Schritt 8: In LiteLLM bestätigen

Eine Nachricht über den Chat-Tab senden und anschließend bestätigen, dass sie vom Gateway protokolliert wurde:

```
curl -s "https://litellm.diu-service.com/spend/logs" -H "Authorization: Bearer <master key or admin key>"
```

Ein protokollierter Eintrag mit `call_type=anthropic_messages`, dem erwarteten Modell und einem Kostenwert ungleich null bestätigt, dass die Anfrage über LiteLLM zu Bedrock geroutet wurde.

## Verhalten der Modellerkennung

Ist die Modellerkennung aktiviert, füllt sie die Modellauswahl aus `https://litellm.diu-service.com/v1/models`. Dieser Endpunkt liefert aufgrund eines Wildcard-Eintrags in der Modellkonfiguration des Gateways eine große Menge an Modellen zurück (validiert mit 24), darunter auch veraltete Bedrock-Modellversionen, auf die dieses Konto keinen aktiven Zugriff hat. Über die Erkennung ausgewählte Modelle außerhalb der in Schritt 5 konfigurierten expliziten Liste können mit einem Zugriff-verweigert-Fehler von Bedrock fehlschlagen. Die explizite Modellliste aus Schritt 5 vermeidet dies, indem sie die Abhängigkeit von der Erkennung für die Auswahl des Standardmodells und der verfügbaren Modelle aufhebt.

## Kostenaspekte

- Der Token-Verbrauch pro Runde und damit die Kosten steigen im Verlauf einer Konversation, da bei jeder Runde der vollständige Gesprächsverlauf als Kontext erneut gesendet wird. Lange Konversationen kosten pro Nachricht deutlich mehr als die erste Nachricht dieser Konversation
- Claude Opus kostet pro Token wesentlich mehr als Claude Sonnet (beobachtet: eine einzelne Opus-Anfrage mit etwa 37.000 Token kostete rund 0,41 $; vergleichbar große Sonnet-Anfragen kosteten 0,015-0,25 $). Dies bei der Kostenprognose für einen breiteren Rollout gesondert berücksichtigen, insbesondere wenn Opus als Standard- oder häufig ausgewählte Option verfügbar gemacht wird
- Die gesamte Nutzung ist pro virtuellem Schlüssel in `/spend/logs` und in der Usage-Ansicht des Dashboards sichtbar, einschließlich fehlgeschlagener/abgelehnter Anfragen, die mit Kosten von null protokolliert werden

## Fehlerbehebung

| Symptom | Wahrscheinliche Ursache | Lösung |
|---|---|---|
| Der Anmeldebildschirm bietet nach dem Neustart keine Option für den Drittanbietermodus an | Konfiguration wurde nicht übernommen | Die erforderlichen Felder überprüfen (im Konfigurationsfenster mit einem Sternchen gekennzeichnet); sicherstellen, dass die Gateway base URL `https://` verwendet |
| Die Gateway base URL wird mit einem https-required-Fehler abgelehnt | Die URL verwendet `http://` für eine Nicht-Loopback-Adresse | Den `https://`-Endpunkt verwenden; reines HTTP wird nur für `localhost` akzeptiert |
| Test connection oder eine Chat-Nachricht schlägt mit einem 404-Fehler fehl, der ein bestimmtes Modell als veraltet oder als Zugriff verweigert bezeichnet | Das ausgewählte Modell ist keiner der beiden konfigurierten Aliase, oder die Erkennung hat ein nicht unterstütztes Modell angezeigt | Sicherstellen, dass die Modellliste aus Schritt 5 vorhanden ist und `claude-sonnet` der erste (Standard-)Eintrag ist |
| Authentifizierungsfehler, der auf einen ungültigen oder nicht erkannten Schlüssel verweist | Der virtuelle Schlüssel ist veraltet, wurde widerrufen oder wurde falsch kopiert | Den virtuellen Schlüssel im LiteLLM-Dashboard neu generieren oder erneut überprüfen |
| Keine weiteren Diagnoseinformationen in der App verfügbar | — | Das Anwendungsprotokoll einsehen: `~/Library/Logs/Claude-3p/main.log` (macOS) oder `%LOCALAPPDATA%\Claude-3p\Logs\main.log` (Windows) |

## Geltungsbereich

Dieses Verfahren umfasst die manuelle Konfiguration einer einzelnen Maschine und eignet sich für ein Pilotprojekt oder eine kleine Anzahl von Benutzern. Das flächendeckende Deployment (MDM-verwaltete Konfiguration, zentralisierte Verteilung von Anmeldedaten) ist ein separates Verfahren und wird hier nicht behandelt; siehe hierzu den Abschnitt "Deployment Requirements" in `Claude Desktop on Bedrock.md` sowie die MDM-Deployment-Dokumentation von Anthropic.

## Verwandte Dokumentation

- `Claude Desktop on Bedrock.md` - Machbarkeitsrecherche, Protokollergebnisse und validierte Testergebnisse, auf denen dieses Verfahren basiert
- `Adding TLS.md` - TLS-Konfiguration für den LiteLLM-Gateway-Endpunkt (Voraussetzung; für `https://litellm.diu-service.com/` bereits abgeschlossen)
- `Terraform Control Surface.md` - vollständige Konfigurationsreferenz für das LiteLLM-Deployment
