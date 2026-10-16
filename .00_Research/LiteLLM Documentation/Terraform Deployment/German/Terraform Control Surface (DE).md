# Terraform-Konfigurationsoberfläche: `terraform/litellm/aws`

## Zweck

Dieses Dokument katalogisiert jeden Konfigurationspunkt, den das Terraform-Modul `terraform/litellm/aws` bereitstellt, direkt aus dem Quellcode zusammengestellt (`variables.tf`, insgesamt 51 Variablen). Es beschreibt die vollständige Konfigurationsoberfläche, die für die Deployment-Konfiguration zur Verfügung steht, ohne dass Änderungen am Modul selbst notwendig sind.

## Konfigurationsmodell

Für das Setzen jeder Variable in diesem Modul stehen zwei Mechanismen zur Verfügung:

| Mechanismus | Gilt für | Ort |
|---|---|---|
| Kuratierte Variablen (26) | Direkt vom Beispiel-Root bereitgestellt | `terraform/litellm/aws/examples/default/variables.tf` und `terraform.tfvars` |
| Direkte Überschreibung (25) | Nicht im Beispiel-Root freigelegt | Direkt im Block `module "litellm" { ... }` in `main.tf` gesetzt |

Keine der in diesem Dokument beschriebenen Konfigurationen erfordert eine Änderung am Modul-Quellcode (`terraform/litellm/aws/*.tf`). Jeder Eintrag ist eine Standard-Terraform-Eingabevariable.

Nicht jede deploymentrelevante Konfiguration ist eine Modulvariable. Die Zugriffssteuerung für Modelle erfordert insbesondere zwei aufeinander abgestimmte Komponenten: eine Modulvariable (`proxy_config`) und eine unabhängig vom Modul definierte Ressource. Siehe "Zugriffssteuerung für Modelle" weiter unten, bevor `proxy_config` als für sich allein ausreichend betrachtet wird.

## Zugriffssteuerung für Modelle

Die Verfügbarkeit eines Modells erfordert die Übereinstimmung zweier Komponenten:

**1. `proxy_config.model_list`** (Modulvariable, kuratiert, `terraform.tfvars`). Legt fest, welche Modellnamen das Gateway von Aufrufern akzeptiert und auf welche vorgelagerte Bedrock-Modell-ID jeder davon abgebildet wird. Dies ist ein allgemeiner LiteLLM-Mechanismus, kein AWS-spezifischer; dieselbe Struktur gilt ebenso für OpenAI, Azure oder jeden anderen Anbieter.

**2. Die IAM-Richtlinie `bedrock_invoke`** (keine Modulvariable; eine in `main.tf` definierte Ressource außerhalb des Moduls). Bestimmt, welche Bedrock-Modell-ARNs die ECS-Task-Rolle aufrufen darf. Das Modul gewährt der Task-Rolle standardmäßig keinen Bedrock-Zugriff.

```hcl
resource "aws_iam_role_policy" "bedrock_invoke" {
  name       = "bedrock-invoke"
  role       = "${var.tenant}-litellm-${var.env}-task"
  policy     = data.aws_iam_policy_document.bedrock_invoke.json
  depends_on = [module.litellm]
}
```

Ressourcenumfang:

```hcl
resources = [
  "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/eu.anthropic.*",
  "arn:aws:bedrock:*::foundation-model/anthropic.*",
]
```

**Abhängigkeit:** Ein in `proxy_config` gelistetes Modell ohne passende IAM-Freigabe führt dazu, dass das Gateway die Anfrage annimmt und von Bedrock ein `AccessDenied` erhält. Eine IAM-Freigabe ohne entsprechenden `proxy_config`-Eintrag ist nicht erreichbar und wirkungslos. Um ein Modell außerhalb des aktuellen `eu.anthropic.*`-Bereichs hinzuzufügen, müssen beide Komponenten gemeinsam aktualisiert werden.

## Konfigurationsebenen

Die Deployment-Steuerung gliedert sich in eine von drei Ebenen:

**Ebene 1 — AWS-Infrastruktur, die nicht durch Modulvariablen abgedeckt ist.** Umgesetzt als eigenständiger `resource`-Block in `main.tf`, neben der Deklaration `module "litellm"` (die Richtlinie `bedrock_invoke` ist ein Beispiel dafür). Gilt für jede AWS-seitige Anforderung, für die das Modul keine Variable bereitstellt: zusätzliche IAM-Berechtigungen, CloudWatch-Alarme, AWS Budgets, Route53-Einträge usw.

**Ebene 2 — LiteLLM-Anwendungskonfiguration.** Keine Terraform-Ressource; Inhalt wird der bestehenden Variable `proxy_config` hinzugefügt, deren Wert der `config.yaml` des Proxys entspricht. Umfasst Modelldefinitionen, Guardrail-Definitionen, Router-Einstellungen, Logging-Callbacks und allgemeine Einstellungen. Es ist keine neue Ressource erforderlich.

**Ebene 3 — LiteLLM-Laufzeitdaten.** Teams, virtuelle Keys, Budgets, interne Benutzer und Guardrail-Instanzen werden in der Aurora-Datenbank gespeichert, nicht im Terraform-State. Es existieren zwei Verwaltungswege:
- Das Admin-Dashboard oder die Management-API zur Laufzeit
- Ein zweiter, separater Terraform-Provider (`terraform/provider/` in diesem Repository), ein eigener `litellm`-Provider, der sich von `hashicorp/aws` unterscheidet und Modelle, Teams, Keys, Budgets und Guardrails deklarativ über die Management-API des bereitgestellten Proxys verwaltet

Infrastrukturlücken werden von Hand geschrieben (Ebene 1); die Anwendungskonfiguration erweitert eine bestehende Variable (Ebene 2); Anwendungsdaten werden über das Dashboard/die API oder einen dedizierten Provider verwaltet (Ebene 3). Das AWS-Modul selbst hat keine Sichtbarkeit auf Belange der Ebenen 2 oder 3.

## Variablenreferenz

### Identität und Tagging

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `region` | Ja | *(erforderlich)* | AWS-Region für alle Ressourcen |
| `tenant` | Ja | *(erforderlich)* | Namenspräfix; wird zusammen mit `env` als `<tenant>-litellm-<env>` auf jede Ressource angewendet. Lower-Kebab-Case, 1–21 Zeichen |
| `env` | Ja | *(erforderlich)* | Namenssuffix. Lower-Kebab-Case, 1–9 Zeichen |
| `tags` | Nein | `{}` | Zusätzliche Tags, die auf jede taggbare Ressource angewendet werden, zusätzlich zu den modul­eigenen Tags `litellm:stack`/`managed-by` |

### Secrets

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `litellm_master_key` | Ja | `""` (automatisch generiert) | Vorab festgelegter Master-Key anstelle des vom Stack generierten. Muss mit `sk-` beginnen |
| `litellm_license` | Ja | `""` | Enterprise-Lizenzstring. Bei leerem Wert ist das Deployment auf den Funktionsumfang der OSS-Stufe beschränkt |
| `ui_password` | Ja | `""` | UI-Admin-Passwort. Bei leerem Wert wird für die Anmeldung am Dashboard auf den Master-Key zurückgegriffen |

### Netzwerk

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `vpc_id` | Ja | `""` (Modul erstellt eine eigene) | Deployment in eine bestehende VPC. Erfordert `public_subnet_ids`/`private_subnet_ids`; private Subnetze müssen bereits über Egress verfügen |
| `public_subnet_ids` | Ja | `[]` | Bestehende öffentliche Subnetze für den ALB. Wird nur verwendet, wenn `vpc_id` gesetzt ist |
| `private_subnet_ids` | Ja | `[]` | Bestehende private Subnetze für Tasks/Aurora/Redis. Wird nur verwendet, wenn `vpc_id` gesetzt ist |
| `additional_task_security_group_ids` | Ja | `[]` | Zusätzliche Security Groups an ECS-Tasks, um eine bestehende Datenbank/einen bestehenden Cache zu erreichen, ohne deren Ingress-Regeln zu ändern |
| `vpc_cidr` | Nein | `10.40.0.0/16` | CIDR für die vom Modul erstellte VPC. Ungenutzt, wenn `vpc_id` gesetzt ist |
| `azs` | Ja | `[]` | Availability Zones für die vom Modul erstellten Subnetze |

### Container-Images

Alle vier verwenden standardmäßig denselben GHCR-Release-Tag (`v1.86.0-dev` zum Zeitpunkt der Erstellung). Keine davon ist kuratiert; alle erfordern zur Änderung eine Überschreibung in `main.tf`.

| Variable | Standardwert | Beschreibung |
|---|---|---|
| `gateway_image` | `ghcr.io/berriai/litellm-gateway:v1.86.0-dev` | Data-Plane-Container (Port 4000) |
| `backend_image` | `ghcr.io/berriai/litellm-backend:v1.86.0-dev` | Management-API-Container (Port 4001) |
| `ui_image` | `ghcr.io/berriai/litellm-ui:v1.86.0-dev` | Dashboard-Container (Port 3000) |
| `migrations_image` | `ghcr.io/berriai/litellm-migrations:v1.86.0-dev` | Einmaliger Prisma-Migrations-Task |

Diese Variablen dienen auch als Mechanismus, um anstelle der öffentlich veröffentlichten BerriAI-Images ein selbst gebautes Image aus einer privaten Registry bereitzustellen, wenn die Herkunft des Images ein Erfordernis ist.

### Sizing pro Komponente

Keine davon ist kuratiert. Fargate-CPU/Memory/Count-Einstellungen; erfordern eine Überschreibung in `main.tf`.

| Variable | Standardwert | Beschreibung |
|---|---|---|
| `gateway_cpu` | `1024` (1 vCPU) | CPU des Gateway-Tasks |
| `gateway_memory` | `4096` MiB | Speicher des Gateway-Tasks |
| `gateway_desired_count` | `2` | Anfängliche Anzahl an Gateway-Tasks (wird durch Autoscaling überschrieben, sobald dieses aktiv ist) |
| `gateway_num_workers` | `1` | uvicorn-Worker-Prozesse pro Gateway-Task |
| `backend_cpu` | `1024` | CPU des Backend-Tasks |
| `backend_memory` | `4096` MiB | Speicher des Backend-Tasks (die Importkette von `proxy_server` erfordert mehr als 1 GiB) |
| `backend_desired_count` | `1` | Anfängliche Anzahl an Backend-Tasks |
| `ui_cpu` | `256` | CPU des UI-Tasks |
| `ui_memory` | `512` MiB | Speicher des UI-Tasks |
| `ui_desired_count` | `1` | Anfängliche Anzahl an UI-Tasks |

### Autoscaling

Spiegelt die HPA-Standardwerte des Helm-Charts wider. Nicht kuratiert; nur in `main.tf`.

| Variable | Standardwert | Beschreibung |
|---|---|---|
| `gateway_autoscaling_enabled` | `true` | Target-Tracking-Schalter für den Gateway-Service |
| `gateway_min_capacity` / `gateway_max_capacity` | `1` / `10` | Autoscaling-Bereich des Gateways |
| `gateway_cpu_target` | `70` (%) | CPU-Ziel des Gateways |
| `gateway_memory_target` | `80` (%) | Speicher-Ziel des Gateways; `0` deaktiviert die Speicher-Policy |
| `backend_autoscaling_enabled` | `true` | Target-Tracking-Schalter für den Backend-Service |
| `backend_min_capacity` / `backend_max_capacity` | `1` / `4` | Autoscaling-Bereich des Backends |
| `backend_cpu_target` | `70` (%) | CPU-Ziel des Backends |
| `ui_autoscaling_enabled` | `false` | Standardmäßig deaktiviert; ein statischer nginx-Export benötigt in der Regel nur einen Task |
| `ui_min_capacity` / `ui_max_capacity` | `1` / `3` | Autoscaling-Bereich der UI, sofern aktiviert |
| `ui_cpu_target` | `80` (%) | CPU-Ziel der UI, sofern aktiviert |

### Datenbank (Aurora)

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `create_database` | Ja | `true` | Erstellt den Aurora-Cluster. `false` in Kombination mit einer leeren `database_url` läuft vollständig ohne Datenbank (nur Master-Key-Authentifizierung; keine Key-Verwaltung, kein Spend-Tracking, keine Guardrail-Persistenz) |
| `database_url` | Ja | `""` | Bestehender Postgres-Verbindungsstring. Wird nur gelesen, wenn `create_database = false` |
| `db_instance_class` | Nein | `db.r6g.large` | Aurora-Instanzklasse sowohl für Writer als auch Reader; keine unabhängige Steuerung zwischen beiden. Siehe Bekannte Probleme |
| `db_engine_version` | Nein | `16.4` | Aurora-Postgres-Version. Der Standardwert ist möglicherweise nicht in allen Regionen verfügbar; vor dem Deployment mit `aws rds describe-db-engine-versions` prüfen |
| `db_name` | Nein | `litellm` | Name der initialen Datenbank |
| `db_master_username` | Nein | `postgres` | Aurora-Superuser, nur für das Bootstrapping verwendet |
| `db_username` | Nein | `litellm_app` | IAM-authentifizierter Anwendungsbenutzer |

### Cache (Redis)

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `create_redis` | Ja | `true` | Erstellt die ElastiCache Replication Group. `false` ohne `redis_url` entfernt Task-übergreifenden State: Rate Limits, Budgets und Router-Cooldowns werden dann pro Task statt clusterweit geführt |
| `redis_url` | Ja | `""` | Bestehender Redis-Verbindungsstring. Wird nur gelesen, wenn `create_redis = false` |
| `redis_node_type` | Nein | `cache.t4g.small` | ElastiCache-Instanzgröße. Eine Burstable-Graviton-Klasse; unterliegt denselben regionalen Kapazitätsbeschränkungen wie bei den Aurora-Instanzklassen dokumentiert |
| `redis_num_replicas` | Nein | `1` | Read-Replicas zusätzlich zum Primary. `0` für Single-Node, `1+` für Hochverfügbarkeit |

### TLS / ALB

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `acm_certificate_arn` | Ja | `""` | ACM-Zertifikat für den HTTPS-Listener. Wenn gesetzt, wird ein 443-Listener hinzugefügt und der 80-Listener zu einer HTTP-zu-HTTPS-Weiterleitung umgewandelt |
| `allow_plaintext_alb` | Ja | `false` | Explizites Opt-in für den reinen HTTP-Betrieb. Ohne Zertifikat schlägt `terraform plan` fehl, sofern dieser Wert nicht `true` ist. Nur für kurzlebige Nicht-Produktions-Deployments gedacht |

### Destroy-Sicherheit

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `skip_final_snapshot` | Ja | `false` | Überspringt den finalen Aurora-Snapshot bei `terraform destroy`. Außerhalb von Wegwerf-Umgebungen auf `false` belassen |
| `s3_force_destroy` | Ja | `false` | Erlaubt das Löschen des S3-Buckets, auch wenn er noch Objekte enthält |

### Zusätzliche Umgebungsvariablen, Secrets und Proxy-Konfiguration

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `gateway_extra_env` | Ja | `{}` | Umgebungsvariablen im Klartext am Gateway-Container |
| `backend_extra_env` | Ja | `{}` | Umgebungsvariablen im Klartext am Backend-Container |
| `gateway_extra_secrets` | Ja | `{}` | Aus dem Secrets Manager bezogene Umgebungsvariablen (Name der Umgebungsvariable auf Secret-ARN abgebildet). Die Execution Role erhält für jeden referenzierten ARN Lesezugriff |
| `backend_extra_secrets` | Ja | `{}` | Wie oben, angewendet auf den Backend-Container |
| `proxy_config` | Ja | `{}` | Der Inhalt der `config.yaml` des Proxys: Modellliste, Guardrails, allgemeine Einstellungen. Wird zu S3 hochgeladen und beim Task-Start von Gateway/Backend heruntergeladen. Änderungen lösen eine neue Task-Definition-Revision und ein Rolling Redeploy aus |

### Metriken und Logging

| Variable | Kuratiert | Standardwert | Beschreibung |
|---|---|---|---|
| `gateway_metrics_port` | Ja | `null` (deaktiviert) | Stellt Prometheus-`/metrics` über einen Sidecar-Container statt über einen Inference-Worker bereit. Wird nicht über den ALB geroutet und ist unauthentifiziert; erfordert `gateway_metrics_scrape_cidrs` zur Zugriffsbeschränkung. Erfordert `gateway_image` Version 1.101.0 oder höher |
| `gateway_metrics_scrape_cidrs` | Ja | `[]` | CIDR-Blöcke, die auf den Metrics-Port zugreifen dürfen |
| `log_retention_days` | Nein | `30` | CloudWatch-Log-Aufbewahrung über alle drei Services hinweg |

### OpenTelemetry

Alle nicht kuratiert; alle an `otel_endpoint` gekoppelt. Ist `otel_endpoint` leer, wird der Container-Umgebung keine OTel-bezogene Konfiguration hinzugefügt.

| Variable | Standardwert | Beschreibung |
|---|---|---|
| `otel_endpoint` | `""` | OTLP-Collector-Endpunkt; der Schalter, der diesen Block aktiviert |
| `otel_exporter` | `otlp_http` | Einer von `otlp_http`, `otlp_grpc`, `console` |
| `otel_environment_name` | `""` (fällt auf `var.env` zurück) | `deployment.environment`-Tag auf Spans |
| `otel_capture_message_content` | `no_content` | Nur nach Prüfung auf `prompt_and_completion` setzen; erfasst rohe Prompts/Completions |
| `otel_headers_secret_arn` | `""` | Secrets-Manager-ARN für `OTEL_HEADERS` |

### Enterprise-Billing-Metriken

Alle nicht kuratiert; alle an `billing_metrics_endpoint` gekoppelt. Erfordert eine Enterprise-Lizenz (`litellm_license`), um wirksam zu werden.

| Variable | Standardwert | Beschreibung |
|---|---|---|
| `billing_metrics_endpoint` | `""` | OTLP/HTTP-Endpunkt für die Anfragenmessung; der aktivierende Schalter |
| `billing_metrics_client_cert_pem` | `""` | mTLS-Client-Zertifikat für den Metering-Collector |
| `billing_metrics_client_key_pem` | `""` | Zugehöriger privater Schlüssel |
| `billing_metrics_ca_cert_pem` | `""` | CA-Bundle, nur erforderlich für einen Collector, dessen CA nicht öffentlich vertrauenswürdig ist |

## Outputs

| Output | Beschreibung |
|---|---|
| `alb_dns_name` / `alb_url` | DNS-Name und vollständige URL des ALB (Schema hängt davon ab, ob `acm_certificate_arn` gesetzt ist) |
| `ecs_cluster` | Name des ECS-Clusters |
| `vpc_id` | Verwendete VPC, entweder vom Modul erstellt oder bereitgestellt |
| `task_security_group_id` | An ECS-Tasks angehängte Security Group |
| `aurora_writer_endpoint` / `aurora_reader_endpoint` | Endpunkte des Aurora-Clusters; null, wenn `create_database = false` |
| `redis_endpoint` | Primärer ElastiCache-Endpunkt; null, wenn `create_redis = false` |
| `s3_bucket` | Bucket-Name; wird Containern auch als `S3_BUCKET_NAME` bereitgestellt |
| `master_key_secret_arn` | Secrets-Manager-ARN für den Master-Key |
| `db_master_password_secret_arn` | Aurora-Master-Anmeldedaten (nur für Bootstrapping) |
| `db_bootstrap_sql` | Referenzkopie des SQL-Skripts zur Erstellung des IAM-authentifizierten Anwendungsbenutzers (läuft automatisch während des Applys; dieser Output ist die manuelle Break-Glass-Variante) |
| `migration_run_command` | Befehl zum manuellen erneuten Ausführen des Migrations-Tasks |

## Bekannte Probleme

- **`db_instance_class`**: gilt einheitlich sowohl für die Writer- als auch die Reader-Instanz; keine unabhängige Größenanpassung. Bestimmte Instanzklassen können regionalen Kapazitätsbeschränkungen unterliegen; Kapazität vor dem Deployment prüfen oder eine Fallback-Klasse einplanen
- **`db_engine_version`**: Der Modul-Standardwert kann hinter den aktuell von AWS in einer bestimmten Region angebotenen Aurora-PostgreSQL-Versionen zurückliegen. Vor dem Anwenden mit `aws rds describe-db-engine-versions --engine aurora-postgresql --region <region>` prüfen
- Änderungen auf Instanzebene an `aws_rds_cluster_instance`-Ressourcen (z. B. eine Änderung der Instanzklasse) setzen `apply_immediately` nicht, sodass Änderungen unter Umständen erst zum nächsten Wartungsfenster angewendet werden, statt sofort. Bei Bedarf `aws rds modify-db-instance --apply-immediately` verwenden, um eine bereits akzeptierte ausstehende Änderung außerhalb von Terraform zu erzwingen

## Zusammenfassung

Von den 51 Modulvariablen sind 26 in der kuratierten `terraform.tfvars` freigelegt; die verbleibenden 25 erfordern eine direkte Überschreibung im Block `module "litellm"` in `main.tf`. Keine der hier beschriebenen Konfigurationen erfordert einen Fork des Moduls.
