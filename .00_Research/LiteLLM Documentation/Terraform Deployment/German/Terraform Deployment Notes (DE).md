# Terraform Deployment Notes

Protokoll dessen, was tatsächlich Schritt für Schritt umgesetzt wurde, um LiteLLM über `terraform/litellm/aws` in den Testaccount (930853316446) zu deployen. Wird nach jedem bestätigt abgeschlossenen Schritt aktualisiert, nicht im Vorfeld als Plan geschrieben. Die Begründung für den Wechsel weg vom lokalen Docker-Pfad steht in `.00_Research/Docker Deployment/Docker Deployment.md`

Arbeitsverzeichnis für all das: `terraform/litellm/aws/examples/default`

## Kurzreferenz: die deployte App nutzen

**Einmal überholt (siehe Schritt 33: der gesamte im folgenden Block referenzierte Stack wurde komplett zerstört und auf einer anderen Architektur neu aufgebaut (eigenständige RDS-Postgres-Instanz statt Aurora, Single-Node-Redis, kleinere Fargate-Tasks — Schritte 29-38). Alles unten geht davon aus, dass der neu aufgebaute Stack aus Schritt 36 noch läuft, nicht der ursprüngliche aus Schritt 22.** Alle Identifier haben sich beim Neuaufbau geändert (neue VPC, neuer ALB-DNS-Name, neues Master-Key-Secret, da bei einem `destroy` nichts übernommen wird). Ausführung in PowerShell.

```powershell
# Log in if the SSO session has expired
aws sso login --profile 930853316446

# Retrieve the master key (needed for every request below and for dashboard login)
aws secretsmanager get-secret-value --secret-id arn:aws:secretsmanager:eu-central-1:930853316446:secret:diu-litellm-test-master-key-oYTdRj --region eu-central-1 --query SecretString --output text

# Health check
curl http://diu-litellm-test-427414139.eu-central-1.elb.amazonaws.com/health/liveliness

# Admin dashboard, open in a browser, log in with the master key
http://diu-litellm-test-427414139.eu-central-1.elb.amazonaws.com

# Send a real chat completion request (replace <MASTER_KEY>)
curl http://diu-litellm-test-427414139.eu-central-1.elb.amazonaws.com/v1/chat/completions -H "Authorization: Bearer <MASTER_KEY>" -H "Content-Type: application/json" -d '{\"model\":\"claude-sonnet\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}'

# Check spend logs (replace <MASTER_KEY>)
curl http://diu-litellm-test-427414139.eu-central-1.elb.amazonaws.com/spend/logs -H "Authorization: Bearer <MASTER_KEY>"

# Check the standalone Postgres instance and ECS status directly, useful if something looks off
# (single instance now, not a writer/reader pair - see step 34)
aws rds describe-db-instances --region eu-central-1 --query "DBInstances[].{Id:DBInstanceIdentifier,Status:DBInstanceStatus,Class:DBInstanceClass}" --output table
aws ecs describe-services --cluster diu-litellm-test --region eu-central-1 --services diu-litellm-test-gateway diu-litellm-test-backend diu-litellm-test-ui --query "services[].{Name:serviceName,Desired:desiredCount,Running:runningCount,Pending:pendingCount}" --output table

# Break-glass: standalone Postgres master credentials (host/port/username/password/dbname as JSON)
aws secretsmanager get-secret-value --secret-id arn:aws:secretsmanager:eu-central-1:930853316446:secret:diu-litellm-test-app-db-credentials-8WD83i --region eu-central-1 --query SecretString --output text
```

Hinweis: PowerShell benötigt escapte Anführungszeichen im curl-`-d`-JSON-Body wie oben gezeigt (`\"` statt `"`). Wird stattdessen aus Git Bash ausgeführt, die Backslashes weglassen und normale doppelte Anführungszeichen verwenden. PowerShell versteht außerdem Bashs `\`-Zeilenfortsetzung nicht — ein mehrzeiliger Befehl, der aus einer Bash-geprägten Antwort kopiert wurde, muss in eine Zeile gepackt werden oder stattdessen PowerShells Backtick-Fortsetzung verwenden.

## Bisher erledigt

**1. tfvars-Arbeitsdatei erstellt**
```
cd terraform/litellm/aws/examples/default
cp terraform.tfvars.example terraform.tfvars
```
`terraform.tfvars` ist in der `.gitignore` gelistet (`*.tfvars`), kann also lokal gefahrlos bearbeitet werden, ohne einen Commit zu riskieren

**2. Ressourcen-Namensschema gesetzt**
```
tenant = "diu"
env    = "test"
```
Jede vom Modul erstellte Ressource wird `<tenant>-litellm-<env>` plus ressourcenspezifischem Suffix benannt, z. B. `diu-litellm-test`, `diu-litellm-test-gateway`. `diu` statt `diu-litellm` gewählt, um ein redundantes `diu-litellm-litellm-test` zu vermeiden

**3. Region und Availability Zones gesetzt**
```
region = "eu-central-1"
azs    = ["eu-central-1a", "eu-central-1b"]
```
Entspricht dort, wo der Bedrock/Claude-Zugriff des Testaccounts tatsächlich liegt. Wird `vpc_id` nicht gesetzt, erstellt das Modul eine eigene VPC, Subnetze, ein NAT-Gateway und Routentabellen über diese beiden AZs hinweg, statt die vorhandene Default-VPC des Testaccounts wiederzuverwenden

**4. Plaintext-ALB erlaubt**
```
allow_plaintext_alb = true
```
Ohne ACM-Zertifikat verweigert `terraform plan` gänzlich die Ausführung. Für dieses Pilotprojekt existiert noch keine Domain/kein Zertifikat, daher wird hiermit explizit ein reiner HTTP-Load-Balancer (nicht HTTPS) für den Moment akzeptiert. Akzeptierter Trade-off für einen kurzlebigen Test im isolierten Testaccount: Traffic zum ALB (einschließlich des Master-Keys in Requests) ist bei der Übertragung nicht verschlüsselt. Nichts, das in irgendetwas Produktionsähnliches übernommen werden sollte — dafür ist `acm_certificate_arn` gedacht, sobald eine echte Domain/ein echtes Zertifikat existiert

**5. `litellm_master_key` nicht gesetzt**
Entschieden, den Stack selbst einen generieren zu lassen, statt ihn selbst festzulegen. Landet im Secrets Manager, nach dem Deploy über den Modul-Output `master_key_secret_arn` abrufbar

**6. `proxy_config` gesetzt, um das Bedrock-Modell zu definieren**
```hcl
proxy_config = {
  model_list = [
    {
      model_name = "claude-sonnet"
      litellm_params = {
        model           = "bedrock/eu.anthropic.claude-sonnet-4-6"
        aws_region_name = "eu-central-1"
      }
    }
  ]
}
```
Dasselbe Modell wie im aufgegebenen Docker-Pfad, aus Konsistenzgründen. Bewusst kein `aws_role_name` oder Credentials hier — der Task authentifiziert sich über die ECS-Task-Rolle gegenüber Bedrock, sobald die untenstehende Bedrock-Berechtigungslücke geschlossen ist

**7. Bedrock-IAM-Lücke geschlossen**
Am Ende von `examples/default/main.tf` hinzugefügt: eine Inline-Policy, die `bedrock:InvokeModel` / `bedrock:InvokeModelWithResponseStream` an die ECS-Task-Rolle vergibt, eingeschränkt auf das konkrete Claude-Modell, das dieses Pilotprojekt nutzt:
```hcl
data "aws_iam_policy_document" "bedrock_invoke" {
  statement {
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = [
      "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/eu.anthropic.claude-sonnet-4-6",
      "arn:aws:bedrock:*::foundation-model/anthropic.claude-sonnet-4-6",
    ]
  }
}

resource "aws_iam_role_policy" "bedrock_invoke" {
  name   = "bedrock-invoke"
  role   = "${var.tenant}-litellm-${var.env}-task"
  policy = data.aws_iam_policy_document.bedrock_invoke.json
}
```
Keine Modul-Änderung, sondern im `examples/default`-Root ergänzt, damit das Modul selbst unverändert/upstream-sauber bleibt. Das `role`-Feld referenziert die Task-Rolle über ihren deterministischen Namen (`<tenant>-litellm-<env>-task`) statt über eine Terraform-Ressourcenreferenz — sowohl diese Policy als auch die Task-Rolle entstehen im selben `apply`, sodass kein Reihenfolgeproblem besteht. Zwei Ressourcen-ARNs sind nötig, weil das `eu.`-Cross-Region-Inference-Profile ebenfalls über das zugrunde liegende Foundation Model läuft — Bedrock prüft beide

**8. `terraform init` ausgeführt**
Erfolgreich. Installierte `hashicorp/aws` v5.100.0 und `hashicorp/random` v3.9.0, lokales Backend, keine AWS-Credentials für diesen Teil nötig, da nur Provider-Plugins gezogen werden

**9. `terraform plan` ausgeführt**
Sauberer Plan, keine Fehler: **95 to add, 0 to change, 0 to destroy**. Erstellt einen kompletten Stack: eine eigene VPC (10.40.0.0/16) mit öffentlichen/privaten Subnetzen über eu-central-1a/b hinweg, NAT-Gateway, ALB mit drei Target Groups (gateway/backend/ui), einen Aurora-PostgreSQL-Cluster (Writer + Reader, je `db.r6g.large`), ElastiCache Redis, einen S3-Bucket für die Proxy-Config, Secrets-Manager-Einträge für den Master-Key und das DB-Passwort, den ECS-Cluster/die ECS-Services und die Bedrock-IAM-Policy aus Schritt 7

Vor dem Apply angemerkt: das ist echter, nicht trivialer laufender AWS-Spend, wenn es stehen bleibt — NAT-Gateway plus zwei `db.r6g.large`-Aurora-Instanzen plus ALB plus ElastiCache summiert sich grob auf etwa $1,50-2,50/h als grobe Größenordnung, nicht ein paar Cent. Für den Testaccount existiert noch kein AWS Budget (noch offen aus `First Questions.md`). Plan: entweder zuerst einen Budget-Alert einrichten, oder verbindlich zusagen, den Stack nach dem Test zeitnah abzureißen (`terraform destroy`), statt ihn laufen zu lassen

## Entscheidung nötig: Aurora-Instanzklasse

**Wofür Aurora gebraucht wird:** es ist die persistente Datenbank des Proxys — virtuelle API-Keys, Teams, Budgets und Spend-Logs liegen alle dort, und darauf greift auch das Admin-UI zu. Für dieses Pilotprojekt speziell nicht optional, da der Nachweis, dass Budget-Enforcement und Spend-Tracking funktionieren, eines der eigentlichen Ziele ist (siehe `First Questions.md`). Es gibt einen DB-losen Modus (`create_database = false`, kein `database_url`), der aber auch das Key-Management und Spend-Tracking wegfallen lässt, was den Zweck verfehlt

**Was das Modul immer erstellt:** eine Writer- und eine Reader-Instanz zusammen, als Paar. `create_database` ist alles-oder-nichts, es gibt keinen Schalter, um nur den Writer zu erstellen und den Reader auszulassen

**Aktueller Default, so geplant:** `db_instance_class = "db.r6g.large"` für Writer und Reader (gesetzt in `terraform/litellm/aws/variables.tf`, in unserer `terraform.tfvars` nicht überschrieben). `r6g.large` ist eine speicheroptimierte Graviton-Klasse, dimensioniert für echten Produktionstraffic

**Bestätigt:** das Herabstufen der Instanzklasse ist gefahrlos. Es betrifft nur Compute-/Memory-/IO-Kapazität, nicht Kompatibilität — dieselbe Postgres-Engine und -Version in jedem Fall, der Proxy weiß und kümmert sich nicht darum, welche Instanzgröße hinter dem Connection String steckt. Das einzige reale Risiko einer kleineren Instanz besteht bei starker gleichzeitiger Last, was ein Ein- oder Zweipersonen-Pilotprojekt nicht ansatzweise erreicht

**Optionen:**

| Option | Instanzklasse | Anmerkungen |
|---|---|---|
| Default beibehalten | `db.r6g.large` (Writer + Reader) | Am nächsten an echter Produktionsdimensionierung, deutlich höhere Idle-Kosten für ein Pilotprojekt, das den Spielraum nicht braucht |
| Empfohlen | `db.t4g.medium` (Writer + Reader) | Kleine burstable Graviton-Klasse, Standardwahl für Dev/Test-Aurora-Workloads, etwa ein Viertel bis die Hälfte der Stundenkosten von `r6g.large` pro Instanz |
| Mittelweg | `db.t4g.large` (Writer + Reader) | Gleiche burstable Familie wie die empfohlene Option, doppelter Speicher, immer noch deutlich unter `r6g.large`, falls mehr Spielraum gewünscht ist, ohne komplett auf Produktionsdimensionierung zu gehen |

Noch nicht angewendet, diese Variable ist in der kuratierten Beispiel-`terraform.tfvars` nicht exponiert, bei Änderung muss sie direkt am `module "litellm"`-Block in `main.tf` gesetzt werden

**10. Entschieden: Herabstufung auf `db.t4g.medium`**
Für die empfohlene Option aus der obigen Tabelle entschieden. Zu `examples/default/main.tf` hinzugefügt:
```hcl
db_instance_class = "db.t4g.medium" # pilot sizing, default is db.r6g.large, see Terraform Deployment Notes.md
```
Der Default (`db.r6g.large`, gesetzt in `terraform/litellm/aws/variables.tf`) bleibt oben in dieser Datei und im Kommentar dieser Zeile dokumentiert, damit er leicht auffindbar und rückgängig zu machen ist, falls das jemals Richtung Produktionsdimensionierung gehen muss. Danach `terraform fmt` ausgeführt, um die Ausrichtung zu korrigieren

**11. Erster `terraform apply`-Versuch, zwei Fehler**

`terraform apply` ausgeführt. Zwei Fehlschläge:

- **Bedrock-Policy-Race**: `aws_iam_role_policy.bedrock_invoke` schlug mit `NoSuchEntity` fehl — die Task-Rolle existierte noch nicht, als Terraform versuchte, die Policy anzuhängen. Grundursache: `role` wurde über einen reinen Namensstring (`"${var.tenant}-litellm-${var.env}-task"`) referenziert, nicht über eine echte Terraform-Referenz, sodass keine implizite Abhängigkeitskante die korrekte Reihenfolge erzwang. Behoben durch Hinzufügen von `depends_on = [module.litellm]` an dieser Ressource
- **Aurora-Engine-Version**: `db_engine_version` steht im Modul (`variables.tf`) standardmäßig auf `16.4`, was AWS als reine (Nicht-Limitless-)Version in `eu-central-1` nicht mehr anbietet. Über `aws rds describe-db-engine-versions` geprüft, was tatsächlich verfügbar ist — aktuelle Optionen sind 16.8 bis 16.14 (plus `-limitless`-Varianten, eine andere Aurora-Produktstufe, nicht das, was wir wollen). `db_engine_version = "16.14"` am Modul-Block in `main.tf` gesetzt, gleiches Muster wie bei der Instanzklassen-Überschreibung

**Was den Teil-Apply überlebt hat**: ein echter Teil des Stacks — VPC, Subnetze, NAT-Gateway, ALB, IAM-Rollen, ECS-Cluster, der UI-Service, ElastiCache Redis, S3 und die Secrets-Hülle, alles erfolgreich erstellt, bevor beide Fehler auftraten. Nichts Aurora-Bezogenes existiert bisher (der RDS-Cluster ist gescheitert, bevor irgendetwas erstellt wurde), also kein verschwendeter Spend am teuren Teil. Bestätigt über `terraform state list`

`terraform fmt` und `terraform validate` laufen beide sauber gegen das korrigierte `main.tf`

**12. `db.t4g.medium` traf auf `insufficient-capacity`**

Den Account direkt nach 13, 21 und 30 Minuten in den Apply geprüft. Keine Fehler bei 13/21 Minuten, alles meldete sich gesund, nur langsam — plausibel erstmaliger RDS-Provisioning-Overhead in diesem brandneuen Account. Nach 30 Minuten war die Writer-Instanz tatsächlich fehlgeschlagen:
```
Insufficient instance capacity for instance type db.t4g.medium in availability zone null;
putting database instance into insufficient-capacity state.
```
Ein echter, AWS-seitiger Kapazitätsengpass für diesen konkreten Instanztyp, kein Konfigurationsfehler, bestätigt über `aws rds describe-events`. Das ist ein Nachteil der kleineren Instanzklasse, der vor der Wahl nicht besprochen wurde: Kapazitätsverfügbarkeit, nicht nur reine Performance

**Entschieden:** Hochstufung auf `db.t4g.large`, gleiche burstable Familie, immer noch deutlich unter dem ursprünglichen `r6g.large`-Default, anderer Kapazitätspool, der gerade eventuell nicht eingeschränkt ist. `main.tf` aktualisiert:
```hcl
db_instance_class = "db.t4g.large" # pilot sizing, default is db.r6g.large, db.t4g.medium hit insufficient-capacity, see Terraform Deployment Notes.md
```
`terraform fmt` und `terraform validate` laufen beide sauber

**13. `terraform plan` nach der `db.t4g.large`-Korrektur erneut ausgeführt**

Sauberer, erwarteter Plan: **12 to add, 0 to change, 2 to destroy**. Terraform erkannte automatisch, dass sowohl Writer- als auch Reader-Instanz vom gescheiterten Apply als tainted markiert waren, und plante, sie mit der neuen Instanzklasse zu zerstören und neu zu erstellen — kein manuelles Eingreifen nötig, beantwortet die offene Frage aus Schritt 12. Auch alles, was vorher hinter Aurora blockiert war, wurde aufgenommen: die `bedrock_invoke`-Policy (diesmal tatsächlich erstellt, bestätigt, dass die `depends_on`-Korrektur funktioniert), die Gateway- und Backend-ECS-Services samt ihrer Autoscaling-Targets/-Policies sowie die Bootstrap-/Migrations-Tasks

**14. Zweiter `terraform apply`, zwei weitere Fehler**

`terraform apply` gegen den `db.t4g.large`-Plan ausgeführt. Zwei Fehlschläge:

- **Reader-Löschung abgelehnt**: `InvalidDBInstanceState: Instance diu-litellm-test-reader is currently creating - a final snapshot cannot be taken.` Der Reader war als tainted markiert und für Destroy+Recreate vorgesehen, war aber zu diesem Zeitpunkt (über 40 Minuten) immer noch mitten in der Erstellung aus dem allerersten Versuch und erreichte nie einen Endzustand, sodass AWS die Löschung ablehnte. Nichts an der Konfiguration falsch, nur ein Reihenfolgeproblem — Terraform kann eine Instanz, die noch mit der Erstellung beschäftigt ist, nicht ersetzen
- **Writer-Warten scheiterte mit `ExpiredToken`**: der Apply lief lange genug (30+ Minuten), dass die Credentials der SSO-Session abliefen, während Terraform mitten im Warten auf den neuen Writer war. Das ist dasselbe Credential-Lifecycle-Problem aus dem aufgegebenen Docker-Pfad — stellt sich heraus, es betrifft auch den Deployment-Prozess selbst, nicht nur den laufenden Proxy, da `terraform apply` für seine gesamte Dauer gültige Credentials vorhalten muss und allein Aurora eine typische SSO-Session überdauern kann

`aws sso login --profile 930853316446` erneut ausgeführt, um zu aktualisieren. Danach den Account-Status direkt geprüft: der neue Writer (`db.t4g.large`) hat überlebt und ist normal `creating` (alter `db.t4g.medium`-Writer über das RDS-Event-Log als gelöscht bestätigt). Der Reader ist noch auf dem ursprünglichen `db.t4g.medium`, weiterhin `creating`, keine neuen Fehler, läuft nur noch

**Entschieden:** `apply` noch nicht erneut ausführen. Das würde jetzt nur den Reader-Löschungsfehler wiederholen, da er noch mitten in der Erstellung ist. Wird abgewartet, bis er einen Endzustand erreicht (`available` oder ein Fehlschlag), bevor erneut versucht wird

**15. Reader erreichte einen Endzustand**

Nach etwa einer Stunde in `creating` traf der Reader auf denselben `insufficient-capacity`-Fehler wie zuvor der Writer, über `aws rds describe-events` bestätigt. Erwartbar, da er noch auf dem ursprünglichen `db.t4g.medium` lief — derselbe Kapazitätsengpass, nur langsamer sichtbar geworden. Das gibt die Löschung frei, an der Terraform zuvor gescheitert war — er befindet sich jetzt in einem echten Endzustand statt mitten in der Erstellung stecken zu bleiben, sodass `apply` ihn genauso mit `db.t4g.large` ersetzen können sollte, wie es bereits beim Writer geschehen ist

Bei diesem Apply-Versuch wurden zudem temporäre Credentials direkt über die "Command line or programmatic access"-Copy-Paste-Option des AWS Access Portals bezogen, statt `aws sso login` + `--profile`. Bestätigt, dass das legitime, temporäre SSO-abgeleitete Credentials sind (`ASIA`-präfixierter Access Key plus Session-Token, kein statischer IAM-User-Key), funktional gleichwertig, nur ein anderer Weg, dieselbe Art von Session zu erhalten

**16. Writer wurde ebenfalls fälschlich tainted, wieder untainted**

`terraform apply` ausgeführt, nachdem der Reader auf `insufficient-capacity` gestoßen war. Der resultierende Plan zeigte den Writer ebenfalls als "tainted, so must be replaced" — ohne tatsächlichen Konfigurations-Diff (keine `instance_class`-Änderung, nichts), ein Artefakt des früheren `ExpiredToken`-Fehlers, der Terraform mitten im Warten auf die Fertigstellung des Writers unterbrach, wodurch das Vertrauen verloren ging, dass die Erstellung abgeschlossen war, obwohl die reale AWS-Ressource in Ordnung war und nur noch provisionierte

Bestätigt, dass der Writer weiterhin gesund und normal `creating` war, bevor irgendetwas unternommen wurde. Dieser Apply wurde nicht bestätigt — er hätte versucht, eine noch in Erstellung befindliche Instanz zu löschen (dieselbe Ablehnung wie beim Reader) und echten Fortschritt ohne funktionalen Grund weggeworfen, da sich an der Konfiguration tatsächlich nichts geändert hatte

**Fix:** `terraform untaint 'module.litellm.aws_rds_cluster_instance.writer[0]'`, erfolgreich. Das entfernt Terraforms "needs replacing"-Markierung an dieser einen Ressource, ohne die tatsächliche AWS-Instanz anzufassen — angemessen hier, da unabhängig bestätigt wurde, dass das reale Ding in Ordnung ist

**17. Bestätigt, dass das Untaint funktioniert hat**

`terraform plan` erneut ausgeführt. Der Writer taucht im Plan nirgends mehr auf, bestätigt, dass er unangetastet ist. Nur der Reader erscheint als `destroy and then create replacement`, plus alles, was weiterhin hinter Aurora wartet (Bedrock-Policy, Gateway-/Backend-Services, Autoscaling, Bootstrap-/Migrations-Tasks). **Plan: 11 to add, 0 to change, 1 to destroy**, runter von 12/0/2 vor dem Untaint

**18. Writer erfolgreich, Reader erneut auf `insufficient-capacity` gestoßen, plus ein unabhängiges lokales Bash-Problem**

Die Writer-Instanz erreichte sauber `available` auf `db.t4g.large`, keine weiteren Probleme dort, über `aws rds describe-db-instances` bestätigt

Der Reader traf ein zweites Mal auf `insufficient-capacity`, diesmal auf `db.t4g.large` selbst — derselben Klasse, die gerade beim Writer funktioniert hatte. Da die Klasse offensichtlich irgendwo im Account Kapazität hat (durch den Writer bewiesen), sieht das eher nach einem AZ-spezifischen Placement-Problem aus als nach einem klassenweiten — Aurora meldet in der Fehlermeldung nicht, in welcher AZ jede Instanz landet, und Writer/Reader können in unterschiedlichen AZs landen. Entschieden, die Instanzklasse deswegen nicht erneut zu ändern, da das den inzwischen gesunden Writer ebenfalls zum Neuaufbau zwingen würde. Stattdessen unverändert erneut versucht

Separat davon trat ein echter lokaler Fehler auf, der den `local-exec`-Provisioner von `terraform_data.bootstrap_db` blockierte:
```
WSL (895 - Relay) ERROR: CreateProcessCommon:818: execvpe(/bin/bash) failed: No such file or directory
```
Völlig unabhängig von AWS/Aurora. Terraforms `local-exec` sucht nach einem Programm namens `bash` auf der Maschine; diese Maschine hat drei Kandidaten im PATH (`Program Files\Git\usr\bin\bash.exe`, das echte; `System32\bash.exe`, ein Legacy-WSL-Launcher-Shim; und eines aus WindowsApps), und die PowerShell-Session, die `terraform apply` ausführte, löste auf das defekte WSL-Shim auf statt auf Gits echtes Bash, da WSL hier keine funktionierende Distro dahinter hat

**Fix:** in der PowerShell-Session, die `terraform apply` ausführt, Gits Bash für diese Session an den PATH voranstellen:
```powershell
$env:PATH = "C:\Program Files\Git\usr\bin;$env:PATH"
```
Nur für die Session gültig, nicht dauerhaft über neue Terminalfenster hinweg. Vor dem erneuten Versuch mit `Get-Command bash` verifiziert

**19. Durchbruch: Bash-Fix hat funktioniert, Bootstrap erfolgreich, Migration läuft, Reader erneut im Versuch**

Den erneuten Apply-Versuch bestätigt. In dieser Reihenfolge:
- Alter Reader diesmal sauber gelöscht (1m42s), keine Ablehnung, bestätigt, dass er tatsächlich in einem Endzustand war
- Bootstrap-Task erfolgreich (51s), der WSL/Bash-PATH-Fix aus Schritt 18 hat funktioniert, IAM-authentifizierter Postgres-User ohne Fehler gegen den Writer erstellt
- Migrations-Task direkt danach automatisch gestartet (die `depends_on`-Kette in `bootstrap.tf` funktioniert wie vorgesehen), läuft zum Zeitpunkt dieses Log-Eintrags noch
- Neue Reader-Instanz wird frisch auf `db.t4g.large` erstellt, zu früh, um den Ausgang zu kennen, bisher nichts Schlechtes gemeldet

**20. ECS-Services oben, Bedrock-Policy weiterhin hinter dem Reader in der Warteschlange**

Migration abgeschlossen (2m6s). Gateway-, Backend- und UI-ECS-Services alle erstellt und sofort auf vollem Desired Count (Gateway 2/2, Backend 1/1, UI 1/1), was bestätigt, dass die DB-Konnektivität durchgängig funktioniert

Die Bedrock-Policy direkt geprüft: noch nicht angehängt (`aws iam list-role-policies` auf der Task-Rolle liefert leer zurück). Grundursache: der `depends_on = [module.litellm]`-Fix aus Schritt 18 lässt die Policy auf das *gesamte* Modul warten, nicht nur auf die Task-Rolle, da das Modul keinen Task-Rollen-Output exponiert, an den enger angeknüpft werden könnte. Nebeneffekt: die Policy steht jetzt auch hinter der noch `creating`-Reader-Instanz in der Warteschlange, obwohl sie damit real nichts zu tun hat. Kein Bug, nur eine emergente Folge der breiten Abhängigkeit, wichtig zu merken: keinen echten Chat-Completion-Test starten, bevor der Reader fertig ist und der komplette Apply abgeschlossen ist — er würde an einem Bedrock-Berechtigungsfehler scheitern, obwohl das Gateway selbst bereits oben und erreichbar ist

**21. Reader scheiterte ein drittes Mal auf `db.t4g.large`, burstable Klassen aufgegeben**

Derselbe `insufficient-capacity`-Fehler erneut, dritter Versuch, mittlerweile zwei unterschiedliche burstable Klassen. Arbeitsthese: Aurora platziert Writer und Reader bewusst in unterschiedlichen AZs, für HA. Der Writer ist bereits dort verankert, wo er gelandet ist, und gelingt weiterhin; der Reader wird immer wieder speziell in der *anderen* AZ platziert, die aktuell offenbar knapp an `t4g`-Kapazität ist, unabhängig davon, welche burstable Größe angefragt wird. Ein erneuter Versuch in derselben Familie schien wenig aussichtsreich

**Entschieden:** die Kostenoptimierung der Instanzklasse für dieses Pilotprojekt aufgeben und zum eigenen Default des Moduls zurückkehren, `db.r6g.large`, für beide Instanzen. Die `db_instance_class`-Überschreibung vollständig aus `main.tf` entfernt statt explizit gesetzt, sodass sauber auf den Modul-Default zurückgefallen wird. `r6g.large` schöpft aus einem anderen (General-Purpose/speicheroptimierten) Kapazitätspool als die burstable Graviton-Familie, der eventuell auch in der AZ Spielraum hat, die `t4g` bisher abgelehnt hat. Das bedeutet, die Kostenersparnis aus den Schritten 10/12/16 aufzugeben, aber nach drei gescheiterten Versuchen und rund zwei verlorenen Stunden an diesem konkreten Problem gewinnt hier Zuverlässigkeit gegenüber Pilotkosten

Das erzwingt auch den Neuaufbau des Writers, da `db_instance_class` sowohl auf Writer als auch Reader angewendet wird, ohne Möglichkeit, sie unabhängig zu setzen, und der Writer gerade gesund auf `db.t4g.large` läuft. Unvermeidbar, da sich die Klasse zurück zum Default ändert. `terraform fmt` und `terraform validate` laufen beide sauber

**22. Apply abgeschlossen**

`db.r6g.large` funktionierte beim ersten Versuch für beide Instanzen sauber, überhaupt keine Kapazitätsfehler, was die These aus Schritt 21 bestätigt, dass es aus einem anderen, offenbar gesünderen Kapazitätspool schöpft als `t4g`, auf den der Account gerade traf:
- Writer: in-place aktualisiert (nicht neu aufgebaut), 31s
- Reader: zerstört und frisch neu erstellt, 5m45s, beim ersten Versuch erfolgreich
- Bedrock-Policy: unmittelbar danach erstellt, 1s

**`Apply complete! Resources: 2 added, 1 changed, 1 destroyed.`**

Der komplette Stack läuft jetzt. Wichtige Outputs:
- `alb_url` = `http://diu-litellm-test-175959107.eu-central-1.elb.amazonaws.com`
- `master_key_secret_arn` = `arn:aws:secretsmanager:eu-central-1:930853316446:secret:diu-litellm-test-master-key-p6tIGY` (Wert noch nicht abgerufen)
- `aurora_writer_endpoint` / `aurora_reader_endpoint`, `redis_endpoint`, `s3_bucket`, `ecs_cluster`, `task_security_group_id`, `vpc_id` alle befüllt

Gesamte verstrichene Zeit für dieses Deployment, von Anfang bis Ende: rund 2 Stunden, fast vollständig aufgewendet für die `t4g`-Kapazitäts-Saga (Schritte 11-21) und die beiden dadurch aufgedeckten unabhängigen Bugs (das Bedrock-Policy-Reihenfolgeproblem, das lokale WSL/Bash-Problem), nicht für irgendetwas, das am eigentlichen Pilotdesign falsch war

**23. Erster echter End-to-End-Test, erfolgreich**

Den Master-Key aus dem Secrets Manager abgerufen (`aws secretsmanager get-secret-value`, hier nicht vollständig abgedruckt, nur Account/Halter sollten den Rohwert brauchen). Bestätigt:

**Command**:
aws secretsmanager get-secret-value --secret-id arn:aws:secretsmanager:eu-central-1:930853316446:secret:diu-litellm-test-master-key-p6tIGY --region eu-central-1 --query SecretString --output text

**Live At**:
http://diu-litellm-test-175959107.eu-central-1.elb.amazonaws.com

**Retrieve the Password for the app from Secrets Manager**:
aws secretsmanager get-secret-value --secret-id arn:aws:secretsmanager:eu-central-1:930853316446:secret:diu-litellm-test-master-key-p6tIGY --region eu-central-1 --query SecretString --output text


- Health-Check: `GET /health/liveliness` liefert `200`
- Echter Chat-Completion: `POST /v1/chat/completions` mit `model: claude-sonnet` lieferte eine echte Antwort von Claude Sonnet über Bedrock, `"pong"`, was beweist, dass die gesamte Kette funktioniert — ALB zu Gateway zu der Bedrock-Berechtigung der ECS-Task-Rolle zum tatsächlichen Modellaufruf und zurück
- Spend-Tracking: `GET /spend/logs` zeigt den Request mit vollständiger Kostenaufschlüsselung protokolliert, `$0.000132` gesamt (`$0.0000495` Input / `$0.0000825` Output), 15 Prompt-Tokens, 5 Completion-Tokens, exaktes Modell/Endpoint (`bedrock/eu.anthropic.claude-sonnet-4-6` über `bedrock-runtime.eu-central-1.amazonaws.com`), Request-Dauer, anfragende IP

Beide Kern-Erfolgskriterien des Pilotprojekts aus `First Questions.md` sind jetzt real bewiesen: LiteLLM kann Bedrock über die ECS-Task-Rolle aufrufen, und die Kostenzuordnung landet korrekt in der Datenbank

**24. Guardrail über das Dashboard konfiguriert und getestet**

Im Admin-UI eingeloggt (`admin` / Master-Key). Die Zeile "Partner Guardrails" im Guardrail Garden übersprungen (Presidio, Bedrock Guardrail, Lakera usw., alle benötigen externe Dienste oder zusätzliches AWS-Setup) sowie den Typ "Generic API" (benötigt einen externen Check-Endpoint, den wir nicht haben, und geht in einen Pending-Admin-Review-Zustand statt sofort aktiv zu werden)

Stattdessen die Kategorie **LiteLLM Content Filter** verwendet, eingebaut, `$0/request`, keine externen Abhängigkeiten, `<0.1ms` Latenz. **"Insults & Personal Attacks"** erstellt (`litellm/cf_denied_insults`), `pre_call`-Modus, kein Freigabeschritt nötig, anders als beim Generic-API-Typ. Erstellt mit ausgeschaltetem "Default On" statt es global anzuwenden

Über den **Test Playground**-Tab des Dashboards getestet statt über einen rohen API-Aufruf: ein beleidigender Prompt wurde geblockt, ein normaler Prompt kam sauber durch. In beide Richtungen als funktionierend bestätigt

Beide Pilot-Erfolgskriterien aus `First Questions.md` sind jetzt bewiesen: echte Bedrock-Aufrufe mit akkuratem Cost-Tracking (Schritt 23), und ein funktionierendes, testbares Guardrail, komplett über das Dashboard konfiguriert (dieser Schritt)

**25. Claude Opus 4.6 als zweites Modell hinzugefügt**

Einen zweiten `model_list`-Eintrag zu `proxy_config` in `terraform.tfvars` hinzugefügt, Alias `claude-opus`, gemappt auf `bedrock/eu.anthropic.claude-opus-4-6-v1`, gleiche `eu-central-1`-Region wie der bestehende Sonnet-Eintrag. ID gegen die tatsächliche Inference-Profile-Liste bestätigt, die während der Account-Readiness-Prüfung gezogen wurde, nicht geraten

Auch die `bedrock_invoke`-IAM-Policy in `main.tf` um sowohl die Inference-Profile- als auch die Foundation-Model-ARNs für Opus 4.6 erweitert, gleiches Zwei-ARN-Muster wie bei Sonnet (das `eu.`-Cross-Region-Inference-Profile läuft ebenfalls über das zugrunde liegende Foundation Model — Bedrock prüft beide). Ein Modell nur in `proxy_config` hinzuzufügen reicht nicht aus — ohne die passende IAM-Freigabe würde das Gateway das Modell zwar listen, aber beim tatsächlichen Aufruf AccessDenied bekommen

`terraform fmt` und `terraform validate` laufen beide sauber. Noch nicht angewendet: da `proxy_config`-Änderungen laut der eigenen Modul-Dokumentation die Config erneut nach S3 hochladen und ein Rolling Redeploy von Gateway/Backend auslösen, und die IAM-Policy-Änderung ebenfalls landen muss, braucht das einen `terraform plan` / `apply`, um wirksam zu werden — für bestehenden Traffic ändert sich in der Zwischenzeit nichts

**26. Korrektur zu Schritt 22: das Resize des Writers hat nie tatsächlich gegriffen, plus eine echte Modul-Lücke**

Beim Ausführen von `terraform plan` für die Opus-4.6-Ergänzung zeigte sich unerwartet, dass `aws_rds_cluster_instance.writer[0]` `instance_class` von `db.t4g.large` auf `db.r6g.large` ändern würde — dieselbe Änderung wie in Schritt 22. AWS direkt geprüft: die live laufende Klasse des Writers war weiterhin `db.t4g.large`, mit wartendem `PendingModifiedValues.DBInstanceClass: "db.r6g.large"`. Das "Writer in-place aktualisiert, 31s" aus Schritt 22 war also falsch — der `ModifyDBInstance`-API-Aufruf gelang und lieferte in 31s zurück, aber die eigentliche Änderung griff nie, sondern wurde für das nächste Wartungsfenster vorgemerkt. Sämtliches Testing seither (Schritte 23-24) lief gegen `db.t4g.large`, nicht wie protokolliert gegen `db.r6g.large`

Grundursache: `apply_immediately = true` ist an der `aws_rds_cluster`-Ressource im Modul gesetzt, aber nicht an den einzelnen `aws_rds_cluster_instance.writer`/`reader`-Ressourcen, sodass Änderungen auf Instanz-Ebene wie `instance_class` standardmäßig für das Wartungsfenster vorgemerkt statt sofort angewendet werden. Eine echte Lücke im Modul, nichts, was falsch konfiguriert wurde

**Fix:** direkt erzwungen statt das Modul zu editieren oder auf ein Wartungsfenster zu warten:
```
aws rds modify-db-instance --db-instance-identifier diu-litellm-test-writer --apply-immediately --region eu-central-1
```
Das widerspricht Terraform nicht, es ist exakt dieselbe Änderung, über die sich Terraforms State und Config bereits einig sind, nur beschleunigt statt aufgeschoben. Status unmittelbar danach als `modifying` bestätigt. Sobald sich das eingependelt hat, sollte ein `terraform plan` für die `instance_class` des Writers sauber zurückkommen, keine Überraschungs-Diffs mehr

## Noch zu entscheiden / erledigen

**27. Wildcard für alle Claude-Modelle hinzugefügt, nicht nur die zwei benannten**

Statt jedes Mal, wenn ein neues Claude-Modell erscheint, einen neuen `proxy_config`-Eintrag hinzuzufügen, wurde ein Wildcard-Eintrag neben den beiden benannten Aliassen ergänzt (`claude-sonnet`, `claude-opus`), die aus Bequemlichkeit erhalten bleiben:
```hcl
{
  model_name = "bedrock/eu.anthropic.*"
  litellm_params = {
    model           = "bedrock/eu.anthropic.*"
    aws_region_name = "eu-central-1"
  }
}
```
Das exakte Matching-Verhalten vorab in `litellm/router_utils/pattern_match_deployments.py` verifiziert: das gesamte Pattern wird zunächst `re.escape()`-t, sodass die literalen Punkte in `eu.anthropic.` literal bleiben, nur das abschließende `*` wird zu einem erfassenden Wildcard. Bestätigt, dass das nicht versehentlich unbeteiligte Bedrock-Modelle trifft (z. B. `eu.amazon.nova-*`)

Gleiche Abhängigkeit wie beim Hinzufügen von Opus 4.6 (Schritt 25): die Config-Wildcard allein reicht nicht, die IAM-Policy brauchte ebenfalls eine passende Wildcard, sonst würde das Gateway einen Request für jedes Claude-Modell annehmen, aber beim Aufruf eines nicht explizit gelisteten Modells `AccessDenied` bekommen. Die vier expliziten Ressourcen-ARNs in der `bedrock_invoke`-Policy in `main.tf` durch zwei wildcarded ersetzt:
```hcl
resources = [
  "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/eu.anthropic.*",
  "arn:aws:bedrock:*::foundation-model/anthropic.*",
]
```
Das ersetzt die expliziten Sonnet-/Opus-Freigaben aus den Schritten 7 und 25, eine Wildcard deckt beide bereits ab. `terraform fmt` und `terraform validate` laufen beide sauber

**28. Das erzwungene Resize löste einen echten Failover aus, Rollen wurden getauscht**

Während auf das Resize des Writers gewartet wurde (Fix aus Schritt 26), erneut das Event-Log geprüft und festgestellt, dass mehr als ein einfacher Reboot passiert ist:
```
Applying modification to database instance class
A new writer was promoted. Restarting database as a reader.
```
Über `aws rds describe-db-clusters` bestätigt (`DBClusterMembers[].IsClusterWriter`): die Instanz namens `diu-litellm-test-reader` ist jetzt der tatsächliche Cluster-Writer, und `diu-litellm-test-writer` dient jetzt als Reader, Instanznamen unverändert, Rollen getauscht. Beide laufen jetzt auf `db.r6g.large`, die Klassenänderung hat auf beiden gegriffen

**Bestätigt, dass das für uns keine Rolle spielt.** Die App verbindet sich über `aurora_writer_endpoint`, Auroras Cluster-Endpoint, der automatisch zu der Instanz routet, die gerade die Writer-Rolle innehat, unabhängig davon, welche das ist. Terraforms `aws_rds_cluster_instance`-Ressourcen tracken Attribute auf Instanz-Ebene (Klasse, Engine-Version), nicht die live Writer-/Reader-Rolle, daher taucht der Tausch auch nicht als Terraform-Diff auf. Rein ein AWS-internes Detail dessen, wie ein `apply_immediately`-Resize an einem aktiven Writer ausgeführt wurde, nichts, das behoben werden müsste

## Kostenüberprüfung und der komplette Wechsel weg von Aurora

Zu einem späteren Zeitpunkt mit einer echten AWS-Cost-Explorer-Aufschlüsselung für `diu-litellm-test` in der Hand weitergemacht, statt der Schätzung, mit der dieses Dokument bisher gearbeitet hatte. Zwei Prognosemethoden lieferten unterschiedliche Zahlen, und beide sind es wert, festgehalten zu werden, da die Abweichung selbst aufschlussreich ist:

- **Methode A (Hochrechnung aus einem vollen Tag, 9/10)**: gemessene Gesamtkosten dieses Tages ≈ $11,36 → × 30,4 ≈ **~$345/Monat**
- **Methode B (Listenpreis-Berechnung aus dem On-Demand-Tarif jeder Komponente)**: Aurora `db.r6g.large` × 2 ≈ $457/Monat, Fargate (2,25 vCPU + 8,5 GB gesamt) ≈ $90/Monat, ElastiCache `cache.t4g.small` × 2 ≈ $55/Monat, ALB ≈ $20-25/Monat, NAT-Gateway ≈ $40/Monat, Aurora-Storage/IO + Backups ≈ $10-30/Monat, Sonstiges (Secrets Manager, CloudWatch, S3, KMS) ≈ $5-10/Monat → **~$680-710/Monat**

Methode A hat zu niedrig gezählt, weil die Instanzen des Accounts am gesampelten Tag noch keine vollen 24 Stunden liefen (Writer erstellt 10:45 UTC, Reader 11:52 UTC laut RDS-Event-Log), daher liegen die realistischen Steady-State-Kosten viel näher an Methode B: **~$650-720/Monat** an reiner Infrastruktur, ohne den tatsächlichen Bedrock-Token-Spend (der nutzungslinear und von all dem separat ist).

**29. Aurora als ~65% der Rechnung bestätigt, `db.t4g.medium` ein zweites Mal versucht — erneut auf `InsufficientDBInstanceCapacity` gestoßen**

Der Nutzer berichtete, am Vortag beim Versuch mit `db_instance_class = "db.t4g.medium"` auf "provisioning not available"-Fehler gestoßen zu sein, ohne den genauen Fehlertext zur Hand zu haben. Erneut authentifiziert (`aws sso login --profile 930853316446`, vorheriges Token abgelaufen) und den lebenden Account direkt geprüft, statt zu raten:

```
aws rds describe-db-clusters --query 'DBClusters[].{id:DBClusterIdentifier,engine:Engine,version:EngineVersion}'
aws rds describe-db-instances --query 'DBInstances[].{id:DBInstanceIdentifier,class:DBInstanceClass,status:DBInstanceStatus}'
```

Beide Instanzen waren weiterhin `db.r6g.large`, `available`. CloudTrail (`aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=CreateDBInstance`) zeigte die relevanten API-Aufrufe, aber nur ein nichtssagendes `errorCode: UnknownError` / `"An unknown error occurred"` — CloudTrail protokolliert die API-*Annahme*, nicht das, was während des anschließenden asynchronen Provisionings passiert, daher ist es für diesen konkreten Fehlermodus das falsche Werkzeug. Das eigentliche Detail steckt im eigenen Event-Stream von RDS:

```
aws rds describe-events --source-identifier diu-litellm-test-reader --source-type db-instance --duration 4320
```

Das zeigte die tatsächliche Abfolge vom Vortag: der Writer traf um 09:50 UTC auf `Insufficient instance capacity for instance type db.t4g.medium in availability zone null`, wurde in `insufficient-capacity` gezwungen, gelöscht und neu erstellt; der Reader traf um 10:17 UTC auf denselben Fehler für `db.t4g.medium`. Terraform versuchte daraufhin beide erneut mit `db.t4g.large` — der Reader traf **zwei weitere Male** (11:08 und 11:40 UTC) auf `insufficient-capacity` für `db.t4g.large`, bevor ein dritter Versuch schließlich erfolgreich war (~11:52 UTC); der Writer wechselte zwischen 12:26-12:32 UTC erfolgreich über `ModifyDBInstance` zu `db.t4g.large`. Bis diese Session begann, waren beide Instanzen wieder auf `db.r6g.large` zurückgesetzt — was bedeutet, dass zu irgendeinem Zeitpunkt ein `terraform apply` ohne die `db_instance_class`-Überschreibung ausgeführt worden war, und Terraform beide Instanzen stillschweigend auf den Modul-Default zurückgesetzt hat.

**Fazit**: das ist ein echter, damals aktueller AWS-seitiger Kapazitätsengpass für die Graviton-(`t4g`-)burstable-Familie in eu-central-1, der sowohl `.medium` als auch `.large` betrifft, kein Konfigurationsfehler.

**30. `db.t3.medium` stattdessen versucht — als stille Pending-Änderung hängen geblieben, kein glatter Fehlschlag**

Überlegung: `t3` ist die vorherige Intel/AMD-burstable-Familie, ein separater EC2-Kapazitätspool gegenüber `t4g`s Graviton-Pool, sodass ein Kapazitätsengpass in einem nicht zwingend den anderen betreffen sollte. `db_instance_class = "db.t3.medium"` am Modul-Block in `main.tf` gesetzt, neben der bestehenden `db_engine_version = "16.14"`-Überschreibung, `terraform fmt` und `terraform validate` ausgeführt, beide sauber.

Ein ungescopter `terraform plan` an dieser Stelle förderte auch DB-unabhängigen Drift zutage: die Gateway- und Backend-ECS-Taskdefinitionen sollten ersetzt werden. Über `terraform show -json <planfile>` bestätigt (der menschenlesbare Plan verbirgt `container_definitions` als "sensitive", aber der JSON-Plan-Output enthält die echten Werte), dass das von einer echten, separaten Änderung getrieben war — `LITELLM_PROXY_CONFIG_S3_ETAG` unterschied sich, was bedeutet, dass `proxy_config` in `terraform.tfvars` seit dem letzten Apply bearbeitet worden war, was laut Design (siehe `ecs.tf`) eine neue Taskdef-Revision erzwingt — plus kosmetisches `portMappings`/`hostPort`-Rauschen aus AWS-API-Defaults gegenüber der Modul-Config. Bestätigt, dass dieser Drift bereits vorher bestand und unabhängig von der Instanzklassen-Änderung war, indem die Änderung per `git stash` beiseitegelegt und gegen das ursprüngliche committete `main.tf` erneut geplant wurde: derselbe ECS-Drift zeigte sich auch dort. `terraform plan -target=module.litellm.aws_rds_cluster_instance.writer -target=module.litellm.aws_rds_cluster_instance.reader` verwendet, um einen Plan zu erhalten, der auf nur das DB-Resize eingegrenzt ist, isoliert von diesem unabhängigen Drift.

Der Nutzer führte direkt einen vollständigen (ungescopten) `terraform apply` aus statt des gescopten Plans. Es meldete `Apply complete! Resources: 2 added, 4 changed, 2 destroyed` (die 2/2 sind der ECS-Taskdef-Ersatz, die 4 sind diese zwei Services plus die zwei RDS-Instanzen) und sah sauber aus. Aber ein nachfolgendes `aws rds describe-db-instances` zeigte weiterhin beide auf `db.r6g.large`. `PendingModifiedValues` direkt geprüft:

```
aws rds describe-db-instances --db-instance-identifier diu-litellm-test-writer --query 'DBInstances[0].{class:DBInstanceClass,status:DBInstanceStatus,pending:PendingModifiedValues}'
```

Beide Instanzen hatten `PendingModifiedValues.DBInstanceClass: "db.t3.medium"` vorgemerkt, nicht angewendet, trotz gesetztem `apply_immediately = true` am Cluster. `aws rds describe-events` zeigte diesmal **kein** "Applying modification to database instance class"-Event, anders als beim früheren erfolgreichen `db.t4g.large`-Resize (das dieses Event feuerte und insgesamt ~6 Minuten dauerte) — AWS hatte die Änderung diesmal still zurückgestellt statt offen einen Fehler zu melden, ein anderer Fehlermodus für offenbar denselben zugrunde liegenden Kapazitätsengpass.

Vor dem Eingreifen die aktuelle Writer-/Reader-Rollenzuordnung bestätigt (Rollen waren seit dem früheren erzwungenen-Resize-Failover in Schritt 28 getauscht — die Identifier müssen nicht mit der live Rolle übereinstimmen):

```
aws rds describe-db-clusters --db-cluster-identifier diu-litellm-test --query 'DBClusters[0].DBClusterMembers[].{id:DBInstanceIdentifier,isWriter:IsClusterWriter}'
```

`diu-litellm-test-reader` war der lebende Writer, `diu-litellm-test-writer` der lebende Reader. Einen Reboot an der Instanz mit der risikoärmeren Reader-Rolle erzwungen, um zu versuchen, die vorgemerkte Änderung durchzudrücken: `aws rds reboot-db-instance --db-instance-identifier diu-litellm-test-writer`. Der Reboot selbst wurde abgeschlossen (über die Events `DB instance shutdown` / `DB instance restarted` bestätigt), aber `PendingModifiedValues` zeigte danach weiterhin `db.t3.medium` unangewendet, ebenfalls ohne gefeuertes Kapazitätsfehler-Event. **Fazit: `db.t3.medium` war zu diesem Zeitpunkt in dieser AZ ebenfalls kapazitätsblockiert** — zwei separate burstable Hardware-Familien gleichzeitig blockiert.

**31. Entscheidung: Aurora für diesen Stack komplett aufgeben, nicht nur die Instanzklasse**

Formulierung des Nutzers: "5 Personen ist das Maximum für unsere Testzwecke", kein Produktions-Workload. Auroras tatsächliche Kostenuntergrenze erneut betrachtet, statt weiter der Kapazität hinterherzujagen:

- Auroras burstable Klassen gehen für Postgres nicht unter `.medium`, und Nicht-burstable Klassen gehen nicht unter `.large` — es gibt keine kleinere Größe zum Ausweichen, selbst wenn Kapazität verfügbar wäre
- Das Modul (`rds.tf`) provisioniert immer einen Writer **und** einen Reader zusammen, sobald `create_database = true` — es gibt keinen Schalter für Writer-only
- Nichts von dieser Dimensionierung ist für 5 Nutzer ohne HA-/Read-Scaling-Anforderung gerechtfertigt

Entschieden, komplett weg von Aurora hin zu einer einzelnen standardmäßigen (Nicht-Aurora-)RDS-PostgreSQL-Instanz zu wechseln, über den bestehenden Bring-your-own-Database-Zweig des Moduls (`create_database = false` + `database_url`) — bereits ein erstklassig unterstützter Pfad laut den eigenen Kommentaren des Moduls in `ecs.tf` ("An existing database instead arrives as a DATABASE_URL secret ... which run.py and the proxy both take as-is"), kein Workaround. Akzeptierter Trade-off: den IAM-Token-Auth-Flow von Auroras Managed-Modus im Austausch gegen eine deutlich niedrigere Kostenuntergrenze, echte Mikro-/Small-Instanzgrößen und einen Standard-RDS-Kapazitätspool aufgeben, der typischerweise deutlich tiefer ist als der von Aurora.

**32. Kompletter Teardown statt weiter am angehäuften feststeckenden Zustand herumzupatchen**

Statt das ausstehende `t3.medium`-Resize und die getauschten Writer-/Reader-Rollen an einem Stack weiter zu entwirren, der ohnehin gerade neu architektiert werden sollte, ein `terraform destroy` über alles ausgeführt und sauber neu aufgebaut.

Danach bestätigt, dass der Account tatsächlich sauber ist, statt anzunehmen, dass der Destroy alles erfasst hat:

```
aws rds describe-db-clusters / describe-db-instances                          -> empty
aws rds describe-db-cluster-snapshots --snapshot-type manual                  -> one leftover: diu-litellm-test-final-77be585a
aws rds describe-db-snapshots --snapshot-type manual                          -> empty
aws elasticache describe-replication-groups                                   -> empty
aws ecs list-clusters                                                          -> empty
aws elbv2 describe-load-balancers / describe-target-groups                    -> empty
aws ec2 describe-nat-gateways / describe-addresses                            -> empty
aws ec2 describe-vpcs --filters Name=isDefault,Values=false                   -> empty
aws s3api list-buckets                                                         -> empty (zero buckets in the account)
aws secretsmanager list-secrets (filtered to diu-litellm)                     -> empty
aws iam list-roles / list-policies (filtered to diu-litellm)                  -> empty
aws logs describe-log-groups (filtered to /ecs/diu-litellm)                   -> empty
aws kms list-aliases (filtered to litellm)                                    -> empty
```

Der einzige Rest war ein finaler Aurora-Cluster-Snapshot, der während des Destroys automatisch aufgenommen wurde, da `skip_final_snapshot` in `terraform.tfvars` standardmäßig auf `false` steht. Auf Wunsch gelöscht: `aws rds delete-db-cluster-snapshot --db-cluster-snapshot-identifier diu-litellm-test-final-77be585a`, mit einem nachfolgenden `describe-db-cluster-snapshots` als verschwunden bestätigt. Echt sauberer Zustand vor dem Neuaufbau.

**33. Die eigenständige-Postgres-Architektur umgesetzt**

Einen `private_subnet_ids`-Output zum gemeinsamen Modul hinzugefügt (`terraform/litellm/aws/outputs.tf`) und aus dem Beispiel-Root (`examples/default/outputs.tf`) erneut exportiert — nötig, um die neue DB in denselben privaten Subnetzen wie alles andere zu platzieren, ohne Subnetz-IDs hart zu kodieren oder eine VPC-/Subnetz-Lookup zu duplizieren. Spiegelt den bestehenden `task_security_group_id`-Output, der demselben Muster "das exponieren, was eine BYO-Ressource zum Anhängen braucht" folgt.

In `examples/default/main.tf`:

- Modul-Block: `create_database = false`, `database_url = local.app_database_url`, ersetzt die vorherigen `db_engine_version`/`db_instance_class`-Aurora-Überschreibungen (komplett entfernt — tot, sobald Aurora nicht mehr genutzt wird)
- `random_password.app_db`: 32 Zeichen, `special = false`, spiegelt die eigene Konvention des Moduls für `master_key`/`db_master_password` — Sonderzeichen müssten innerhalb des Connection Strings URL-kodiert werden, alnum-only umgeht das
- `aws_db_subnet_group.app`, unter Verwendung von `module.litellm.private_subnet_ids`
- `aws_security_group.app_db`: nur Ingress, Postgres/5432 von `module.litellm.task_security_group_id`, kein Egress-Block — spiegelt exakt das eigene `aws_security_group.rds`-Muster des Moduls
- `aws_db_instance.app`: `engine = "postgres"`, `engine_version = "16"` (nur Hauptversion, bewusst, um genau dasselbe "diese konkrete Patch-Version wird in eu-central-1 nicht angeboten"-Problem wie bei Auroras `16.4`-Default zu vermeiden), `instance_class = "db.t4g.small"`, 20 GB gp3, `storage_encrypted = true`, `db_name = "litellm"`, `username = "litellm_app"`, Single-AZ, 1-Tag-Backup-Retention, `apply_immediately = true`, `skip_final_snapshot = var.skip_final_snapshot` (bestehende Variable wiederverwendet), `deletion_protection = false`
- `aws_secretsmanager_secret.app_db_credentials` + Version: Break-Glass-Credential-Speicherung, gleiche JSON-Form (`username`/`password`/`host`/`port`/`dbname`) wie das eigene `db_master_password`-Secret des Moduls
- `local.app_database_url`: setzt den reinen `postgresql://user:pass@host:port/db`-String zusammen, der in den `database_url`-Input des Moduls eingespeist wird

Vor dem Apply verifiziert, durch Lesen von `bootstrap.tf`, `migrations.tf` und `iam.tf`, dass der gesamte Aurora-spezifische IAM-Auth-Bootstrap-Pfad (`aws_iam_policy.rds_iam_connect`, `terraform_data.bootstrap_db`, der SQL-Schritt "IAM-authentifizierten App-User erstellen") sauber und vollständig hinter `var.create_database` gated ist, sodass bei `false` nichts davon erstellt wird — kein Restmüll. Auch bestätigt, dass `terraform_data.migration` bereits die richtige `depends_on`-Reihenfolge für eine schnell provisionierende Bring-your-own-Database hat: der eigene Kommentar in `migrations.tf` antizipiert dieses genaue Szenario explizit ("A bring-your-own database has nothing slow in between, so without this the run-task below can fire against a valueless secret").

`examples/default/outputs.tf` entsprechend aktualisiert: `aurora_writer_endpoint`/`aurora_reader_endpoint` → `app_db_endpoint`; `db_master_password_secret_arn`/`db_bootstrap_sql` → `app_db_credentials_secret_arn` (keine Bootstrap-SQL mehr nötig — die neue Instanz erstellt ihren App-User und ihre Datenbank direkt bei der Erstellung, überspringt Auroras separaten Master-User-dann-Grant-Tanz vollständig).

`terraform fmt` und `terraform validate` laufen beide sauber.

**34. Redis und Fargate im selben Zug richtig dimensioniert**

Während der Stack ohnehin von Grund auf neu aufgebaut wurde, zwei weitere Überschreibungen am Modul-Block eingebracht:

- `redis_num_replicas = 0` — Single-Node-Redis, kein Multi-AZ/automatischer Failover (Modul-Default ist `1`, was `multi_az_enabled` erzwingt). Kein funktionaler Unterschied für 5 Nutzer, ElastiCache ersetzt weiterhin automatisch einen ausgefallenen Node, nur ohne sofortigen Failover.
- `gateway_cpu = 512`, `gateway_memory = 2048` (runter von den Modul-Defaults 1024/4096) — das Gateway hat ein Autoscaling-Sicherheitsnetz (`gateway_autoscaling_enabled = true` per Default), falls CPU-gebundene Last dies jemals übersteigt
- `backend_cpu = 512`, **`backend_memory = 4096`** (beim Modul-Default belassen, nicht halbiert) — `ecs.tf` dokumentiert, dass allein die `proxy_server`-Import-Kette des Backends >1 GiB benötigt; der ~$7/Monat-Unterschied zwischen 2048 und 4096 war es nicht wert, dafür einen OOM-Kill-Crash-Loop zu riskieren, zumal ein hartes Fargate-Memory-Limit einen Task glatt scheitern lässt statt graduell zu degradieren
- UI unangetastet gelassen (256 CPU / 512 MB) — bereits an Fargates praktischer Untergrenze (kleinster gültiger CPU-Wert, kleinster gültiger Memory-Schritt für diese CPU)

`terraform fmt` und `terraform validate` laufen beide sauber.

**35. Sauberer Neuaufbau aus leerem State**

`terraform plan` gegen den nun leeren State kam sauber zurück: **87 to add, 0 to change, 0 to destroy** — ein kompletter Neubau (eigene VPC, Subnetze, NAT, ALB, ECS-Cluster/-Services, die neue eigenständige RDS-Instanz, Single-Node-Redis, S3, Secrets, IAM, plus die neuen `aws_db_instance.app`-Ressourcen).

Der Nutzer führte `terraform apply` aus. Erfolgreich abgeschlossen: `Apply complete! Resources: 87 added, 0 changed, 0 destroyed`. Die eigenständige Postgres-Instanz brauchte 6m6s zur Erstellung (normal für RDS). Da `terraform_data.migration` ein blockierender `local-exec`-Provisioner ist, bestätigt der überhaupt abgeschlossene Apply, dass `prisma migrate deploy` gegen die neue reine Postgres-`DATABASE_URL` beim allerersten Versuch erfolgreich war — diesmal nirgends im Prozess Kapazitätsprobleme, anders als bei jedem früheren Aurora-Versuch.

**36. End-to-End-Verifizierung gegen den neu aufgebauten Stack**

Den neuen Master-Key aus dem Secrets Manager abgerufen (ARN endet auf `-oYTdRj`) und sich in das Admin-UI unter der neuen ALB-URL eingeloggt. Den ECS-Service-Status direkt nach dem Apply geprüft — Gateway und Backend zeigten kurz jeweils `0 running / 1 pending` (normaler Fargate-Kaltstart: Image Pull, Container-Start, Health-Check), pendelten sich innerhalb von etwa einer Minute vollständig gesund ein (`gateway 2/2`, `backend 1/1`, `ui 1/1`, alle Deployments `COMPLETED`).

Echte Chat-Completions über die eigene Test-Key-/Playground-Seite des UI gegen `bedrock/eu.anthropic.claude-sonnet-4-6` gesendet — korrekte, kohärente Antworten erhalten (inklusive korrekter Selbstidentifikation als Claude bei entsprechender Frage) mit echten Latenz-/Token-Statistiken (TTFT ~1,6-1,8s, Gesamtlatenz ~1,8-1,9s, passend zu echtem Bedrock-Roundtrip-Verhalten, kein Mock). Nach diesem echten Traffic `aws ecs describe-services` / `list-tasks` erneut geprüft: alle drei Services weiterhin bei `running = desired`, Deployments `COMPLETED`, und über die gesamte Zeit existierte nur eine einzige Backend-Task-ARN (keine Restarts, keine OOM-Kills) — bestätigt, dass die reduzierte Backend-Dimensionierung (0,5 vCPU / 4 GiB) unter tatsächlicher Nutzung gut funktioniert, nicht nur im Idle.

**37. Neues Kostenbild**

| Komponente | Vorher (Architektur Schritte 1-28) | Nachher (Neuaufbau Schritte 29-36) |
|---|---|---|
| Datenbank | Aurora `db.r6g.large` × 2 (Writer + Reader) — ~$457/Monat | Eigenständig `db.t4g.small` × 1, kein Reader — ~$24/Monat |
| Redis | `cache.t4g.small` × 2, Multi-AZ — ~$55/Monat | `cache.t4g.small` × 1, Single Node — ~$27/Monat |
| Fargate | Gateway 1 vCPU/4 GiB + Backend 1 vCPU/4 GiB + UI 0,25 vCPU/0,5 GiB — ~$90/Monat | Gateway 0,5 vCPU/2 GiB + Backend 0,5 vCPU/4 GiB + UI unverändert — ~$67/Monat |
| ALB | ~$20-25/Monat | unverändert — bereits nahe einer festen Untergrenze für einen internetzugewandten ALB |
| NAT-Gateway | ~$40/Monat | unverändert — bereits ein einzelnes zonales Gateway, nicht eines pro AZ |
| Storage/Backups/Sonstiges | ~$15-40/Monat (Auroras separate Per-IO-Abrechnung über zwei Instanzen, 7-Tage-Retention) | ~$3-6/Monat (ein kleines gp3-Volume, 1-Tag-Retention) |
| **Gesamt** | **~$680-710/Monat** | **~ca. $180-195/Monat** |

Rund 73% Reduktion der monatlichen Infrastrukturkosten, größtenteils getrieben durch den Wegfall von Aurora zugunsten einer einzelnen kleinen Standard-RDS-Instanz, angemessen dimensioniert für einen 5-Personen-Test-Workload, wobei Redis- und Fargate-Rightsizing den Rest beisteuern. Beinhaltet nicht den tatsächlichen Bedrock-Token-Verbrauch, der separat und traffic-linear ist.

**Stolpersteine unterwegs, wert, sich zu merken für das nächste Mal:**
- `describe-events` (RDS-spezifisch), nicht CloudTrail, ist das richtige Werkzeug zur Diagnose eines asynchronen RDS-Provisioning-Fehlschlags — CloudTrail zeichnet nur die unmittelbare Annahme des API-Aufrufs auf, nicht das, was während des anschließenden Provisionings passiert
- Ein `ModifyDBInstance`-Aufruf kann Erfolg melden und die Änderung trotzdem unangewendet in `PendingModifiedValues` liegen lassen, mit gesetztem `apply_immediately = true` und ganz ohne gemeldeten Fehler — `PendingModifiedValues` direkt prüfen statt Terraforms "Modifications complete"-Meldung zu vertrauen
- Aurora garantiert nicht, dass die `-writer`/`-reader`-Identifier nach einem Failover mit der live Cluster-Rolle übereinstimmen; vor der Annahme, welche physische Instanz welche ist, `DBClusterMembers[].IsClusterWriter` prüfen
- PowerShell unterstützt Bashs `\`-Zeilenfortsetzung nicht (wird als unärer Minus-Operator geparst und schlägt fehl) — ein mehrzeiliger Befehl aus einer Bash-geprägten Quelle muss in eine Zeile gepackt werden oder stattdessen PowerShells Backtick-Fortsetzung verwenden

**38. Haiku 5.5, GPT-6.1 Sol und die EU-Nova-Modelle hinzugefügt**

Angefragt: AWS Strands Decider 2B, GPT 6.1, Haiku 5.5, GPT Sol 6.1 und die Nova-Modelle. Statt IDs zu raten, mit `aws bedrock list-inference-profiles` und `aws bedrock list-foundation-models` (Profil `930853316446`, `eu-central-1`) aufgelistet, was Bedrock tatsächlich anbietet. Ergebnis:

| Angefragt | Hinzugefügt als `model_name` | Bedrock-ID |
|---|---|---|
| Haiku 5.5 | `claude-haiku-5-5` | `eu.anthropic.claude-haiku-5-5` |
| GPT Sol 6.1 (und "GPT 6.1") | `gpt-6.1-sol-global-internal` | `global.openai.gpt-6.1-sol` |
| Nova | `nova-2-lite`, `nova-pro`, `nova-lite`, `nova-micro` | `eu.amazon.nova-2-lite-v1:0`, `eu.amazon.nova-pro-v1:0`, `eu.amazon.nova-lite-v1:0`, `eu.amazon.nova-micro-v1:0` |
| AWS Strands Decider 2B | nicht hinzugefügt | in `eu-central-1`, `us-east-1`, `us-west-2`, `eu-west-1` und `eu-north-1` nicht verfügbar |

Ein reines "GPT 6.1" gibt es auf Bedrock nicht, nur GPT-6.1 Sol, daher landen beide Anfragen beim Sol-Eintrag. GPT-6.1 Sol wird nur als `global.*`-Profil angeboten und liegt deshalb wie die anderen GPT-Einträge in der Access Group `internal-testing-non-eu`. Strands ist das Agent-SDK von AWS und kein Bedrock-Modell, daher ist die Strands-Decider-Anfrage zurückgestellt, bis jemand eine Modell-ID oder einen Link liefert

Haiku 5.5 und GPT-6.1 Sol waren bereits durch die bestehenden IAM-Freigaben `eu.anthropic.*` und `global.openai.*` abgedeckt. Für Nova brauchte die `bedrock_invoke`-Policy in `examples/default/main.tf` zwei neue Ressourcen: `inference-profile/eu.amazon.nova-*` und `foundation-model/amazon.nova-*`

**39. Config-Änderungen rollen die ECS-Services jetzt in einem einzigen Apply aus**

Beim Planen von Schritt 38 aktualisierte der Plan das `proxy_config`-S3-Objekt, ließ aber beide ECS-Taskdefinitionen unverändert. Die Taskdefinition enthielt `LITELLM_PROXY_CONFIG_S3_ETAG`, und der AWS-Provider markiert das `etag` eines S3-Objekts bei Inhaltsänderungen nicht als unbekannt. Zur Plan-Zeit sah die Taskdefinition also noch das alte Etag, der Apply lud die neue Config hoch, ohne etwas neu zu starten, und die laufenden Tasks behielten die alte Modellliste. Erst ein zweiter Apply hätte das neue Etag übernommen und die Services neu ausgerollt. Das erklärt auch, warum das Etag in Schritt 30 ein Apply zu spät als "Drift" auftauchte

Fix in `ecs.tf`: Die Umgebungsvariable ist jetzt `LITELLM_PROXY_CONFIG_SHA256 = sha256(aws_s3_object.proxy_config[0].content)`. Der Inhalt ist zur Plan-Zeit bekannt, also erscheint eine Config-Änderung im selben Plan als Taskdef-Ersatz plus In-place-Update beider Services. Durch die Referenz auf das S3-Objekt wartet die Taskdefinition weiterhin auf den Upload. Nach der Änderung ergab der Plan für Schritt 38 `2 to add, 5 to change, 2 to destroy` (zwei neue Taskdef-Revisionen, beide Services, das S3-Objekt, die IAM-Policy und der Route-53-Eintrag)

Neuer Stolperstein für die Liste: Ein berechnetes Attribut wie `etag` taugt nicht als Redeploy-Auslöser bei Inhaltsänderungen, weil es seinen neuen Wert erst nach dem Apply bekommt. Stattdessen den Input hashen
