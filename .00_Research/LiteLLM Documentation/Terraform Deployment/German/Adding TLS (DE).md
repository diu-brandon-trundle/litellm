# TLS/SSL-Konfiguration

## Überblick

Dieses Dokument beschreibt das Vorgehen zur Aktivierung von HTTPS auf dem bereitgestellten LiteLLM ALB, wodurch die aktuelle reine HTTP-Konfiguration (`allow_plaintext_alb = true`) abgelöst wird. Direkt gegen `terraform/litellm/aws/alb.tf` verifiziert.

**Status: Nicht implementiert.** Der ALB bedient derzeit ausschließlich reines HTTP. Es existiert kein ACM-Zertifikat. Es ist keine benutzerdefinierte Domain konfiguriert.

## Aktueller Zustand

Der ALB lauscht ausschließlich auf Port 80. Sämtlicher Anfrageverkehr, einschließlich des im `Authorization`-Header übertragenen Master-Keys, läuft unverschlüsselt zwischen Client und ALB. Diese Konfiguration wurde als kurzlebiger, nicht-produktiver Kompromiss akzeptiert und ist für kein Deployment geeignet, das Kunden oder eine breitere Nutzerbasis bedient.

## Unterstützung durch das Modul

TLS ist eine vollwertige, gepflegte Funktion des Moduls, die als `acm_certificate_arn` in `terraform.tfvars` bereitgestellt wird. Auf ALB-Seite ist keine handgeschriebene Ressource erforderlich; dies unterscheidet sich vom Bedrock-Modellzugriffsfall, bei dem eine IAM-Policy unabhängig vom Modul erstellt werden musste.

Bestätigtes Verhalten in `alb.tf`, wenn `acm_certificate_arn` gesetzt ist:

- Es wird ein HTTPS-Listener auf Port 443 erstellt, der TLS mit `ssl_policy = "ELBSecurityPolicy-TLS13-1-2-2021-06"` terminiert (mindestens TLS 1.2; keine veralteten Cipher-Suiten)
- Der Listener übernimmt dieselben pfadbasierten Routing-Regeln wie der bestehende Port-80-Listener (UI-Pfade, Gateway-Pfade, Standard-Weiterleitung an das Backend); die Routing-Logik bleibt unverändert
- Der bestehende Port-80-Listener wechselt automatisch von der Weiterleitung des Datenverkehrs zu einer dauerhaften `301`-Umleitung auf HTTPS. Dies geschieht automatisch, sobald `acm_certificate_arn` gesetzt wird; es ist kein zusätzliches Flag erforderlich
- Der Datenverkehr zwischen dem ALB und den ECS-Tasks (Gateway/Backend/UI) bleibt reines HTTP. Dies ist beabsichtigt: Dieser Datenverkehr ist auf das VPC innerhalb einer eingeschränkten Security Group begrenzt und nicht dem Internet ausgesetzt. Die TLS-Terminierung gilt nur für den öffentlich zugänglichen Hop

Die verbleibende Arbeit liegt vollständig außerhalb des Modulumfangs: die Beschaffung eines Zertifikats für eine reale Domain, wofür das Modul keinen Mechanismus bereitstellt.

## Vorgehen bei der Implementierung

### 1. Domain auswählen

ACM kann kein Zertifikat für den von AWS generierten Hostnamen des ALB ausstellen (z. B. `diu-litellm-test-175959107.eu-central-1.elb.amazonaws.com`). Ein Zertifikat erfordert eine Domain, die die anfragende Partei kontrolliert und deren Eigentümerschaft sie nachweisen kann. Eine Subdomain (zum Beispiel `litellm-test.di-unternehmer.com`) muss für diesen Zweck festgelegt werden.

Vor der Fortsetzung zu klärende Voraussetzungen:
- Ob eine bestehende Subdomain-Konvention für AWS-Test-/Pilotressourcen gilt oder eine neu definiert werden muss
- Wo die DNS-Zone für die übergeordnete Domain gehostet wird (Route53 oder anderweitig), was bestimmt, in welchem Umfang die folgenden Schritte in Terraform automatisiert werden können
- Ob ein öffentlicher DNS-Name für die Zielumgebung akzeptabel ist oder ob ein nur intern gültiges Zertifikat erforderlich ist (siehe Alternative, unten)

### 2. ACM-Zertifikat bereitstellen

Nicht vom Modul abgedeckt; wird als eigenständige Ressource in `main.tf` implementiert, nach demselben Muster wie bei der Bedrock-IAM-Policy.

```hcl
resource "aws_acm_certificate" "litellm" {
  domain_name       = "litellm-test.di-unternehmer.com"
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}
```

Das Zertifikat muss in derselben Region wie der ALB angefordert werden (`eu-central-1`). ACM-Zertifikate für einen regionalen ALB müssen der Region des ALB entsprechen. (Dies unterscheidet sich von CloudFront, das `us-east-1` erfordert; hier nicht relevant, da in diesem Stack keine CloudFront-Distribution existiert.)

### 3. Zertifikat validieren

ACM verlangt vor der Ausstellung einen Nachweis der Domain-Eigentümerschaft, typischerweise über einen DNS-CNAME-Eintrag. Wird die DNS-Zone in Route53 gehostet, kann dieser Schritt vollständig automatisiert werden:

```hcl
resource "aws_route53_record" "litellm_cert_validation" {
  for_each = {
    for dvo in aws_acm_certificate.litellm.domain_validation_options : dvo.domain_name => {
      name  = dvo.resource_record_name
      type  = dvo.resource_record_type
      value = dvo.resource_record_value
    }
  }
  zone_id = data.aws_route53_zone.this.zone_id
  name    = each.value.name
  type    = each.value.type
  records = [each.value.value]
  ttl     = 60
}

resource "aws_acm_certificate_validation" "litellm" {
  certificate_arn         = aws_acm_certificate.litellm.arn
  validation_record_fqdns = [for r in aws_route53_record.litellm_cert_validation : r.fqdn]
}
```

Wird die DNS-Zone anderweitig gehostet, ist dieser Schritt manuell durchzuführen: ACM stellt den erforderlichen CNAME-Eintrag bereit, der beim tatsächlich zuständigen Nameserver hinzugefügt werden muss, gefolgt von einer Wartezeit, bis ACM ihn erkennt (typischerweise Minuten, gelegentlich länger).

### 4. Domain auf den ALB verweisen lassen

Nach erfolgter Validierung muss die Domain auf den ALB auflösen. In Route53 geschieht dies über einen Alias-Eintrag:

```hcl
data "aws_lb" "litellm" {
  name = "${var.tenant}-litellm-${var.env}" # matches the module's local.name, e.g. "diu-litellm-test"
}

resource "aws_route53_record" "litellm" {
  zone_id = data.aws_route53_zone.this.zone_id
  name    = "litellm-test.di-unternehmer.com"
  type    = "A"

  alias {
    name                   = data.aws_lb.litellm.dns_name
    zone_id                = data.aws_lb.litellm.zone_id
    evaluate_target_health = true
  }
}
```

Außerhalb von Route53 handelt es sich um einen CNAME-Eintrag, der auf `module.litellm.alb_dns_name` verweist und dort erstellt wird, wo die DNS-Zone maßgeblich verwaltet wird.

### 5. Zertifikat aktivieren und Plaintext-Opt-in deaktivieren

Zwei Änderungen in `terraform.tfvars`:

```hcl
acm_certificate_arn = "<arn from step 2/3>"
allow_plaintext_alb = false
```

`allow_plaintext_alb = true` kann technisch gesetzt bleiben, ohne die Vorbedingung des Moduls zu verletzen (die durch jedes der beiden Flags erfüllt wird), aber die Deaktivierung spiegelt die tatsächliche Sicherheitslage wider, sobald TLS aktiv ist, und vermeidet den Eindruck, ein reiner HTTP-Zustand sei weiterhin akzeptiert.

### 6. Anwenden

`terraform plan` / `apply` wirkt sich ab diesem Punkt nur auf die ALB-Listener-Konfiguration aus; es sind keine Änderungen an ECS, Aurora oder Redis beteiligt, sodass keine der an anderer Stelle in diesem Deployment relevanten Kapazitäts- oder Timing-Überlegungen hier zutreffen. Erwartete Plan-Ausgabe: neue ACM-Zertifikats- und Validierungsressourcen, ein neuer `aws_lb_listener.https[0]` sowie eine In-Place-Aktualisierung des bestehenden `aws_lb_listener.http` (Weiterleitung → Umleitung).

## Bekannte Einschränkung: `alb_url`-Output

Der Modul-Output `alb_url` wird aus dem rohen Hostnamen des ALB abgeleitet, nicht aus einer über DNS darauf verweisenden benutzerdefinierten Domain. Nach Aktivierung von TLS liefert dieser Output weiterhin `https://diu-litellm-test-175959107.eu-central-1.elb.amazonaws.com`, was über HTTPS gültig und funktionsfähig bleibt, jedoch nicht die freundliche Domain aus Schritt 1 widerspiegelt. Soll die benutzerdefinierte Domain zur primären Referenz werden, muss sie separat nachverfolgt werden (z. B. der Name des Route53-Eintrags); das Modul stellt sie nicht als Output bereit.

## Alternative: Nur intern gültiges Zertifikat

Ist eine öffentliche Domain für eine nicht-produktive Umgebung unerwünscht, unterstützt ACM auch den Import eines Zertifikats anstelle der öffentlichen Ausstellung: `aws_acm_certificate` mit direkt gesetzten `private_key`/`certificate_body`/`certificate_chain`, unter Verwendung eines selbstsignierten Zertifikats oder eines von einer internen CA ausgestellten Zertifikats. Dies vermeidet die öffentliche DNS-Validierung vollständig. Kompromiss: Jeder Client, der nicht so konfiguriert ist, dieser CA zu vertrauen, zeigt eine Zertifikatswarnung an. Geeignet für interne Tools mit verwalteter Vertrauensverteilung; nicht geeignet für externe oder kundenseitige Nutzung.

## Kosten und Wartung

ACM-Zertifikate, die mit einem integrierten AWS-Dienst (wie einem ALB) verwendet werden, verursachen keine zusätzlichen Kosten. Über Route53 validierte ACM-Zertifikate erneuern sich automatisch, solange der Validierungs-DNS-Eintrag bestehen bleibt, wodurch künftig kein manueller Erneuerungsprozess erforderlich ist.
