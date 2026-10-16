# SSO-Konfiguration

## Übersicht

Dieses Dokument behandelt drei Fragen: ob SSO ein reines Enterprise-Feature ist, ob es ohne kommerzielle Lizenz konfiguriert werden kann, und ob LiteLLM es nativ unterstützt. Die Ergebnisse wurden anhand des Quellcodes (`litellm/proxy/management_endpoints/ui_sso.py`, `saml_sso.py`) verifiziert, nicht anhand der Dokumentation oder von Annahmen.

**Status: Nicht konfiguriert.** Derzeit ist kein SSO-Provider eingerichtet. Die Dashboard-Authentifizierung erfolgt ausschließlich über den Master-Key (`admin` / Secrets-Manager-Key).

## Zusammenfassung

SSO ist nativ im freien/OSS-Codebase implementiert; es ist nicht auf das separate `enterprise/`-Paket beschränkt. Es ist jedoch **nutzungsbeschränkt statt funktionsbeschränkt**: kostenlos für bis zu 5 SSO-Benutzer, mit einer zwingenden Lizenzanforderung oberhalb dieser Schwelle. Für eine Gruppe an oder unterhalb dieser Schwelle handelt es sich um reine Konfiguration, ohne dass eine Lizenz oder Codeänderungen erforderlich sind.

**Bestätigte Anwendbarkeit**: Die tatsächliche Größe der SSO-Gruppe für dieses Deployment wird voraussichtlich 5 Benutzer überschreiten. Eine Enterprise-Lizenz ist daher eine bekannte Voraussetzung für einen breiteren Rollout, kein Eventualfall.

## Native Unterstützung

Vier SSO-Methoden sind direkt in `litellm/proxy/management_endpoints/` implementiert:

| Methode | Konfigurationsvariable | Hinweise |
|---|---|---|
| Google | `GOOGLE_CLIENT_ID` | |
| Microsoft | `MICROSOFT_CLIENT_ID` | Dedizierter Handler, `custom_microsoft_sso.py` |
| Generisches OIDC/OAuth2 | `GENERIC_CLIENT_ID` | Kompatibel mit jedem Standard-OIDC-Identitätsprovider |
| SAML | — | `saml_sso.py`; vollständiger `SAMLAuthHandler` mit einem Assertion-Consumer-Service-Endpoint |

Alle vier sind vollständige, funktionierende Implementierungen; für die Aktivierung ist kein Entwicklungsaufwand erforderlich.

## Durchsetzung der Lizenzierung

Der Durchsetzungsmechanismus, aus `ui_sso.py`:

```python
async def _raise_if_sso_exceeds_free_user_limit(premium_user: bool, prisma_client: PrismaClient | None) -> None:
    """Free tier allows SSO for up to 5 billable users; beyond that requires an Enterprise license."""
    if premium_user is True:
        return
    ...
    billable_users: Final = await UserRepository(prisma_client).count_billable_users()
    if billable_users and billable_users > 5:
        raise ProxyException(
            message="You must be a LiteLLM Enterprise user to use SSO for more than 5 users. ...",
            code=status.HTTP_403_FORBIDDEN,
        )
```

Dies ist ein zwingender, serverseitig durchgesetzter `403`-Fehler, keine Warnung, und wird sowohl im Standard-SSO-Login-Flow als auch im SAML-Callback-Flow geprüft. Der Proxy zählt die abrechnungsfähigen Benutzer in der Datenbank und lehnt den Login ab, sobald SSO konfiguriert ist und diese Anzahl 5 überschreitet, es sei denn, `premium_user` ist `True`. Dieser Wert wird nur gesetzt, wenn eine gültige `LITELLM_LICENSE` vorhanden ist, die dem separat versionierten `litellm-enterprise`-Paket entspricht.

Eine zweite, strengere Prüfung existiert an einem als Debug gekennzeichneten Endpoint (`/sso/debug/callback`), der für jede SSO-Nutzung unabhängig von der Benutzeranzahl eine Lizenz erfordert. Dieser Endpoint ist nicht Teil des Standard-Login-Flows.

## Konfigurationsverfahren (Gruppen mit 5 oder weniger Benutzern)

Für eine Gruppe an oder unterhalb des Free-Tier-Limits ist die SSO-Konfiguration Tier 2 im Terraform-Control-Surface-Framework: Anwendungskonfiguration, die in bestehende kuratierte Variablen eingebunden wird, ohne dass eine neue Terraform-Ressource erforderlich ist.

```hcl
# terraform.tfvars

gateway_extra_env = {
  MICROSOFT_CLIENT_ID = "..."
  MICROSOFT_TENANT_ID = "..."
}
backend_extra_env = {
  MICROSOFT_CLIENT_ID = "..."
  MICROSOFT_TENANT_ID = "..."
}

gateway_extra_secrets = {
  MICROSOFT_CLIENT_SECRET = "arn:aws:secretsmanager:eu-central-1:930853316446:secret:..."
}
backend_extra_secrets = {
  MICROSOFT_CLIENT_SECRET = "arn:aws:secretsmanager:eu-central-1:930853316446:secret:..."
}
```

Microsoft wird als Referenzbeispiel verwendet, konsistent mit dem bereits für den AWS-Zugriff in dieser Umgebung genutzten IAM-Identity-Center-/Microsoft-artigen SSO. Google und generisches OIDC folgen dem identischen Muster mit anderen Variablennamen.

Das Client-Secret muss zunächst im Secrets Manager vorhanden sein (nach demselben Muster wie die bestehenden Secrets für Master-Key und DB-Passwort) und wird dann per ARN referenziert. Alle vier oben verwendeten Variablen (`gateway_extra_env`, `backend_extra_env`, `gateway_extra_secrets`, `backend_extra_secrets`) sind kuratiert und bereits in `terraform.tfvars` vorhanden; eine Ergänzung von `main.tf` ist nicht erforderlich.

## Lizenzanforderung ab mehr als 5 Benutzern

Oberhalb der 5-Benutzer-Schwelle wird dies zu einer zwingenden Anforderung statt eines konfigurierbaren Limits: Die Prüfung wird zur Laufzeit gegen die Datenbank durchgesetzt und kann nicht über Konfiguration umgangen werden. Beschaffungsoptionen für die erforderliche Lizenz sind ein Direktvertrag mit BerriAI oder ein AWS-Marketplace-Private-Offer (siehe den Marketplace-Abschnitt des Untersuchungsberichts; die dort festgestellte Unklarheit des öffentlichen 0,01-$-Angebots sollte vor einer Verlässlichkeit darauf mit BerriAI geklärt werden).

Hinweis: Diese Lizenzanforderung bezieht sich ausschließlich auf SSO. Bedrock-Routing, Spend-Tracking und Guardrails, die in diesem Deployment allesamt anderweitig validiert wurden, bleiben unabhängig von der Benutzeranzahl kostenlos.

## Umgehung der Lizenzprüfung: Nicht empfohlen

Die Durchsetzungsfunktion (`_raise_if_sso_exceeds_free_user_limit`) befindet sich im MIT-lizenzierten Teil des Repositorys, außerhalb von `enterprise/`. Sie ist technisch auf Quellcode-Ebene editierbar oder entfernbar.

Dies ist nicht gleichbedeutend mit einer eigenständigen Entwicklung der SSO-Funktionalität; die SSO-Handler funktionieren bereits ohne Änderung. Das Entfernen dieser Prüfung hebelt gezielt einen Monetarisierungsmechanismus aus, den der Anbieter um ein definiertes Nutzungslimit herum aufgebaut hat. Dies unterscheidet sich wesentlich von der Ausübung der durch die MIT-Lizenz gewährten Rechte (Modifikation und Weiterverbreitung) und stellt stattdessen eine Umgehung eines Lizenzmechanismus des Anbieters dar, die ein Risiko birgt, das unabhängig davon besteht, was die Lizenz der Datei erlaubt: Reputationsrisiko sowie mögliches Risiko im Hinblick auf andere geltende Bedingungen (BerriAIs EULA, Marketplace-Bedingungen oder etwaige Support-Vereinbarungen). Für eine Organisation, die im Auftrag eines realen Kunden unter ISO-27001-/DSGVO-Verpflichtungen agiert, ist dies kein akzeptables Risiko, um Kosten zu vermeiden, die bereits bekannt sind und budgetiert werden können.

**Empfehlung**: Angemessen für die tatsächliche Benutzeranzahl lizenzieren, oder jeden SSO-aktivierten Rollout bis zum Abschluss der Beschaffung auf 5 Benutzer oder weniger begrenzen.

## Offene Punkte

- Auswahl des Identitätsproviders unter den vier unterstützten Methoden
- Bereitstellung von Client-ID/Secret für den ausgewählten Provider
- Klärung des Beschaffungswegs für die Enterprise-Lizenz (Direktvertrag vs. AWS Marketplace)
