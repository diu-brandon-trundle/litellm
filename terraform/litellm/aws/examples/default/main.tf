# One-command deploy of the LiteLLM AWS stack.
#
#   cd terraform/litellm/aws/examples/default
#   cp terraform.tfvars.example terraform.tfvars   # edit it
#   terraform init
#   terraform apply
#
# This root just wires the provider (see providers.tf) to the module. The
# module itself (../../) declares no provider, so it can also be consumed
# from your own config with count/for_each/aliased or assume-role providers:
#
#   module "litellm" {
#     source  = "github.com/BerriAI/litellm//terraform/litellm/aws?ref=<tag>"
#     ...
#   }
#
# Knobs not surfaced as variables here (per-component sizing, autoscaling,
# RDS/Redis tuning) can be set directly on this block — see ../../variables.tf.
module "litellm" {
  source = "../../"

  region = var.region
  tenant = var.tenant
  env    = var.env
  azs    = var.azs

  vpc_id                             = var.vpc_id
  public_subnet_ids                  = var.public_subnet_ids
  private_subnet_ids                 = var.private_subnet_ids
  additional_task_security_group_ids = var.additional_task_security_group_ids

  # Aurora is sized for HA/read-scaling this test stack (max 5 users) doesn't
  # need, and its burstable classes (t4g, then t3) both hit
  # InsufficientDBInstanceCapacity in eu-central-1 on 2026-09-10. Pointing at
  # the standalone aws_db_instance.app below instead — see that resource.
  create_database = false
  database_url    = local.app_database_url
  create_redis    = var.create_redis
  redis_url       = var.redis_url
  # Single-node Redis, no Multi-AZ failover — 5 users doesn't need it.
  redis_num_replicas = 0

  litellm_master_key = var.litellm_master_key
  litellm_license    = var.litellm_license
  ui_password        = var.ui_password

  # Module defaults (1 vCPU / 4 GiB each) are sized well above what 5 users'
  # worth of traffic needs. Backend keeps the full 4 GiB — ../../ecs.tf notes
  # its proxy_server import chain alone needs >1 GiB, and the ~$7/mo
  # difference isn't worth risking an OOM-kill loop to save.
  gateway_cpu    = 512
  gateway_memory = 2048
  backend_cpu    = 512
  backend_memory = 4096

  # See Adding TLS.md — cert is issued/validated below via the existing
  # litellm.diu-service.com Route53 zone, not passed in through tfvars,
  # since it has to reference the validation resource.
  acm_certificate_arn = aws_acm_certificate_validation.litellm.certificate_arn
  allow_plaintext_alb = var.allow_plaintext_alb
  s3_force_destroy    = var.s3_force_destroy
  skip_final_snapshot = var.skip_final_snapshot

  proxy_config          = var.proxy_config
  gateway_extra_env     = var.gateway_extra_env
  backend_extra_env     = var.backend_extra_env
  gateway_extra_secrets = var.gateway_extra_secrets
  backend_extra_secrets = var.backend_extra_secrets

  gateway_metrics_port         = var.gateway_metrics_port
  gateway_metrics_scrape_cidrs = var.gateway_metrics_scrape_cidrs
}

# The module's task role (assumed by the running container) has no Bedrock
# permissions by default, see ../../iam.tf. Anthropic is wildcarded under the
# EU inference-profile prefix (matching the wildcard proxy_config entry in
# terraform.tfvars), OpenAI GPT and Amazon Ergo under the global.* prefix, Nova under the EU
# inference-profile prefix, and GPT-OSS / Qwen
# are on-demand foundation models. The foundation-model ARN is needed
# alongside each inference-profile ARN because Bedrock checks both. For
# global.* profiles that ARN has no region, which `*` still matches.
data "aws_iam_policy_document" "bedrock_invoke" {
  statement {
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = [
      "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/eu.anthropic.*",
      "arn:aws:bedrock:*::foundation-model/anthropic.*",
      "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/global.openai.*",
      "arn:aws:bedrock:*::foundation-model/openai.*",
      "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/global.amazon.ergo-*",
      "arn:aws:bedrock:*::foundation-model/amazon.ergo-*",
      "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/eu.amazon.nova-*",
      "arn:aws:bedrock:*::foundation-model/amazon.nova-*",
      "arn:aws:bedrock:eu-central-1::foundation-model/qwen.qwen3-coder-30b-a3b-v1:0",
      "arn:aws:bedrock:eu-central-1::foundation-model/qwen.qwen3-235b-a22b-2507-v1:0",
      "arn:aws:bedrock:eu-central-1::foundation-model/qwen.qwen3-32b-v1:0",
    ]
  }
}

# role is referenced by name string rather than a module output (the module
# doesn't expose one), so this has no implicit dependency edge on the task
# role's creation. Without depends_on, Terraform can (and did, once) try to
# attach this before the role exists on a fresh apply.
resource "aws_iam_role_policy" "bedrock_invoke" {
  name       = "bedrock-invoke"
  role       = "${var.tenant}-litellm-${var.env}-task"
  policy     = data.aws_iam_policy_document.bedrock_invoke.json
  depends_on = [module.litellm]
}

# ---------- Standalone Postgres (replaces the module's Aurora cluster) ----------
#
# A single db.t4g.small instance instead of an Aurora writer+reader pair:
# this stack tops out at 5 users, so there's no read-scaling or failover to
# pay for. Standard RDS also offers real micro/small sizes (Aurora bottoms
# out at db.t4g.medium/db.r6g.large) and draws from a much deeper capacity
# pool than the Aurora burstable classes that failed above.
#
# No IAM database auth here (that's an Aurora-cluster-only path in rds.tf) —
# just a password the app connects with directly, which the module already
# supports as its bring-your-own-database branch (create_database = false +
# database_url, see ecs.tf's byo_database_secrets).
resource "random_password" "app_db" {
  length      = 32
  special     = false
  min_lower   = 4
  min_upper   = 4
  min_numeric = 4
}

resource "aws_db_subnet_group" "app" {
  name       = "${var.tenant}-litellm-${var.env}-app-db"
  subnet_ids = module.litellm.private_subnet_ids

  tags = {
    "litellm:stack" = "${var.tenant}-litellm-${var.env}"
    "managed-by"    = "terraform"
  }
}

resource "aws_security_group" "app_db" {
  name        = "${var.tenant}-litellm-${var.env}-app-db"
  description = "Standalone Postgres for LiteLLM - tasks only."
  vpc_id      = module.litellm.vpc_id

  ingress {
    description     = "Postgres from ECS tasks"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [module.litellm.task_security_group_id]
  }

  tags = {
    "litellm:stack" = "${var.tenant}-litellm-${var.env}"
    "managed-by"    = "terraform"
  }
}

resource "aws_db_instance" "app" {
  identifier     = "${var.tenant}-litellm-${var.env}-app-db"
  engine         = "postgres"
  engine_version = "16"
  instance_class = "db.t4g.small"

  allocated_storage = 20
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = "litellm"
  username = "litellm_app"
  password = random_password.app_db.result

  db_subnet_group_name   = aws_db_subnet_group.app.name
  vpc_security_group_ids = [aws_security_group.app_db.id]
  publicly_accessible    = false
  multi_az               = false

  backup_retention_period   = 1
  apply_immediately         = true
  skip_final_snapshot       = var.skip_final_snapshot
  final_snapshot_identifier = var.skip_final_snapshot ? null : "${var.tenant}-litellm-${var.env}-app-db-final"
  deletion_protection       = false

  tags = {
    "litellm:stack" = "${var.tenant}-litellm-${var.env}"
    "managed-by"    = "terraform"
  }
}

resource "aws_secretsmanager_secret" "app_db_credentials" {
  name                    = "${var.tenant}-litellm-${var.env}-app-db-credentials"
  description             = "Standalone Postgres master credentials for LiteLLM (bootstrap/break-glass)."
  recovery_window_in_days = 0

  tags = {
    "litellm:stack" = "${var.tenant}-litellm-${var.env}"
    "managed-by"    = "terraform"
  }
}

resource "aws_secretsmanager_secret_version" "app_db_credentials" {
  secret_id = aws_secretsmanager_secret.app_db_credentials.id
  secret_string = jsonencode({
    username = aws_db_instance.app.username
    password = random_password.app_db.result
    host     = aws_db_instance.app.address
    port     = aws_db_instance.app.port
    dbname   = aws_db_instance.app.db_name
  })
}

locals {
  app_database_url = "postgresql://${aws_db_instance.app.username}:${random_password.app_db.result}@${aws_db_instance.app.address}:${aws_db_instance.app.port}/${aws_db_instance.app.db_name}"
}

# ---------- TLS (see Adding TLS.md) ----------
#
# litellm.diu-service.com is an existing Route53 public hosted zone (already
# delegated from the parent diu-service.com zone, confirmed via public DNS
# lookup) — used as the domain outright rather than a further subdomain
# under it.
data "aws_route53_zone" "litellm" {
  name         = "litellm.diu-service.com"
  private_zone = false
}

resource "aws_acm_certificate" "litellm" {
  domain_name       = "litellm.diu-service.com"
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "litellm_cert_validation" {
  for_each = {
    for dvo in aws_acm_certificate.litellm.domain_validation_options : dvo.domain_name => {
      name  = dvo.resource_record_name
      type  = dvo.resource_record_type
      value = dvo.resource_record_value
    }
  }

  zone_id = data.aws_route53_zone.litellm.zone_id
  name    = each.value.name
  type    = each.value.type
  records = [each.value.value]
  ttl     = 60
}

resource "aws_acm_certificate_validation" "litellm" {
  certificate_arn         = aws_acm_certificate.litellm.arn
  validation_record_fqdns = [for r in aws_route53_record.litellm_cert_validation : r.fqdn]
}

# module.litellm.alb_dns_name is only the raw hostname, not the ALB's own
# hosted-zone ID that an alias record needs — the module has no output for
# that, so look the ALB up directly by its deterministic name instead of
# adding one.
data "aws_lb" "litellm" {
  name       = "${var.tenant}-litellm-${var.env}"
  depends_on = [module.litellm]
}

resource "aws_route53_record" "litellm" {
  zone_id = data.aws_route53_zone.litellm.zone_id
  name    = "litellm.diu-service.com"
  type    = "A"

  alias {
    name                   = data.aws_lb.litellm.dns_name
    zone_id                = data.aws_lb.litellm.zone_id
    evaluate_target_health = true
  }
}
