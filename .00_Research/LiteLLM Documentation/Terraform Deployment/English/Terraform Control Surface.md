# Terraform Control Surface: `terraform/litellm/aws`

## Purpose

This document catalogs every configuration point exposed by the `terraform/litellm/aws` Terraform module, compiled directly from source (`variables.tf`, 51 variables total). It defines the full control surface available for deployment configuration, without requiring changes to the module itself.

## Configuration Model

Two mechanisms exist for setting any variable in this module:

| Mechanism | Applies to | Location |
|---|---|---|
| Curated variables (26) | Exposed directly by the example root | `terraform/litellm/aws/examples/default/variables.tf` and `terraform.tfvars` |
| Direct override (25) | Not surfaced in the example root | Set directly on the `module "litellm" { ... }` block in `main.tf` |

No configuration in this document requires modifying the module source (`terraform/litellm/aws/*.tf`). Every entry is a standard Terraform input variable.

Not all deployment-relevant configuration is a module variable. Model access control specifically requires two components in agreement: one module variable (`proxy_config`) and one resource defined independently of the module. See "Model Access Control" below before treating `proxy_config` as sufficient on its own.

## Model Access Control

Model availability requires two components to agree:

**1. `proxy_config.model_list`** (module variable, curated, `terraform.tfvars`). Defines which model names the gateway accepts from callers and which upstream Bedrock model ID each maps to. This is a generic LiteLLM mechanism, not AWS-specific; the same structure applies to OpenAI, Azure, or any other provider.

**2. The `bedrock_invoke` IAM policy** (not a module variable; a resource defined in `main.tf`, external to the module). Governs which Bedrock model ARNs the ECS task role is permitted to invoke. The module grants the task role no Bedrock access by default.

```hcl
resource "aws_iam_role_policy" "bedrock_invoke" {
  name       = "bedrock-invoke"
  role       = "${var.tenant}-litellm-${var.env}-task"
  policy     = data.aws_iam_policy_document.bedrock_invoke.json
  depends_on = [module.litellm]
}
```

Resource scope:

```hcl
resources = [
  "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/eu.anthropic.*",
  "arn:aws:bedrock:*::foundation-model/anthropic.*",
]
```

**Dependency:** a model listed in `proxy_config` without a matching IAM grant results in the gateway accepting the request and receiving `AccessDenied` from Bedrock. An IAM grant with no corresponding `proxy_config` entry is unreachable and has no effect. Adding a model outside the current `eu.anthropic.*` scope requires updating both components together.

## Configuration Tiers

Deployment control falls into one of three tiers:

**Tier 1 — AWS infrastructure not covered by module variables.** Implemented as a standalone `resource` block in `main.tf`, alongside the `module "litellm"` declaration (the `bedrock_invoke` policy is an example). Applies to any AWS-side requirement the module has no variable for: additional IAM permissions, CloudWatch alarms, AWS Budgets, Route53 records, etc.

**Tier 2 — LiteLLM application configuration.** Not a Terraform resource; content added to the existing `proxy_config` variable, whose value is the proxy's `config.yaml`. Covers model definitions, guardrail definitions, router settings, logging callbacks, and general settings. No new resource required.

**Tier 3 — LiteLLM runtime data.** Teams, virtual keys, budgets, internal users, and guardrail instances are stored in the Aurora database, not Terraform state. Two management paths exist:
- The admin dashboard or management API at runtime
- A second, separate Terraform provider (`terraform/provider/` in this repository), a custom `litellm` provider distinct from `hashicorp/aws`, which manages models, teams, keys, budgets, and guardrails declaratively against the deployed proxy's management API

Infrastructure gaps are hand-written (Tier 1); application configuration extends an existing variable (Tier 2); application data is managed through the dashboard/API or a dedicated provider (Tier 3). The AWS module itself has no visibility into Tier 2 or Tier 3 concerns.

## Variable Reference

### Identity and Tagging

| Variable | Curated | Default | Description |
|---|---|---|---|
| `region` | Yes | *(required)* | AWS region for all resources |
| `tenant` | Yes | *(required)* | Naming prefix; combined with `env` as `<tenant>-litellm-<env>` on every resource. Lower-kebab-case, 1-21 characters |
| `env` | Yes | *(required)* | Naming suffix. Lower-kebab-case, 1-9 characters |
| `tags` | No | `{}` | Additional tags applied to every taggable resource, on top of the module's own `litellm:stack`/`managed-by` tags |

### Secrets

| Variable | Curated | Default | Description |
|---|---|---|---|
| `litellm_master_key` | Yes | `""` (auto-generated) | Pre-set master key instead of stack-generated. Must begin with `sk-` |
| `litellm_license` | Yes | `""` | Enterprise license string. Empty restricts the deployment to OSS-tier functionality |
| `ui_password` | Yes | `""` | UI admin password. Empty falls back to the master key for dashboard login |

### Networking

| Variable | Curated | Default | Description |
|---|---|---|---|
| `vpc_id` | Yes | `""` (module creates its own) | Deploy into an existing VPC. Requires `public_subnet_ids`/`private_subnet_ids`; private subnets must have existing egress |
| `public_subnet_ids` | Yes | `[]` | Existing public subnets for the ALB. Used only when `vpc_id` is set |
| `private_subnet_ids` | Yes | `[]` | Existing private subnets for tasks/Aurora/Redis. Used only when `vpc_id` is set |
| `additional_task_security_group_ids` | Yes | `[]` | Extra security groups on ECS tasks, for reaching an existing database/cache without modifying its ingress rules |
| `vpc_cidr` | No | `10.40.0.0/16` | CIDR for the module-created VPC. Unused when `vpc_id` is set |
| `azs` | Yes | `[]` | Availability zones for module-created subnets |

### Container Images

All four default to the same GHCR release tag (`v1.86.0-dev` at time of writing). None are curated; all require a `main.tf` override to change.

| Variable | Default | Description |
|---|---|---|
| `gateway_image` | `ghcr.io/berriai/litellm-gateway:v1.86.0-dev` | Data-plane container (port 4000) |
| `backend_image` | `ghcr.io/berriai/litellm-backend:v1.86.0-dev` | Management-API container (port 4001) |
| `ui_image` | `ghcr.io/berriai/litellm-ui:v1.86.0-dev` | Dashboard container (port 3000) |
| `migrations_image` | `ghcr.io/berriai/litellm-migrations:v1.86.0-dev` | One-off Prisma migration task |

These variables also serve as the mechanism for deploying a self-built image from a private registry in place of the publicly-published BerriAI images, where image provenance is a requirement.

### Per-Component Sizing

None are curated. Fargate CPU/memory/count settings; require a `main.tf` override.

| Variable | Default | Description |
|---|---|---|
| `gateway_cpu` | `1024` (1 vCPU) | Gateway task CPU |
| `gateway_memory` | `4096` MiB | Gateway task memory |
| `gateway_desired_count` | `2` | Initial gateway task count (superseded by autoscaling once active) |
| `gateway_num_workers` | `1` | uvicorn worker processes per gateway task |
| `backend_cpu` | `1024` | Backend task CPU |
| `backend_memory` | `4096` MiB | Backend task memory (the `proxy_server` import chain requires >1 GiB) |
| `backend_desired_count` | `1` | Initial backend task count |
| `ui_cpu` | `256` | UI task CPU |
| `ui_memory` | `512` MiB | UI task memory |
| `ui_desired_count` | `1` | Initial UI task count |

### Autoscaling

Mirrors the Helm chart's HPA defaults. Not curated; `main.tf` only.

| Variable | Default | Description |
|---|---|---|
| `gateway_autoscaling_enabled` | `true` | Target-tracking toggle for the gateway service |
| `gateway_min_capacity` / `gateway_max_capacity` | `1` / `10` | Gateway autoscaling range |
| `gateway_cpu_target` | `70` (%) | Gateway CPU target |
| `gateway_memory_target` | `80` (%) | Gateway memory target; `0` disables the memory policy |
| `backend_autoscaling_enabled` | `true` | Target-tracking toggle for the backend service |
| `backend_min_capacity` / `backend_max_capacity` | `1` / `4` | Backend autoscaling range |
| `backend_cpu_target` | `70` (%) | Backend CPU target |
| `ui_autoscaling_enabled` | `false` | Disabled by default; a static nginx export typically needs only one task |
| `ui_min_capacity` / `ui_max_capacity` | `1` / `3` | UI autoscaling range, when enabled |
| `ui_cpu_target` | `80` (%) | UI CPU target, when enabled |

### Database (Aurora)

| Variable | Curated | Default | Description |
|---|---|---|---|
| `create_database` | Yes | `true` | Creates the Aurora cluster. `false` with an empty `database_url` runs fully database-less (master-key auth only; no key management, spend tracking, or guardrail persistence) |
| `database_url` | Yes | `""` | Existing Postgres connection string. Read only when `create_database = false` |
| `db_instance_class` | No | `db.r6g.large` | Aurora instance class for both writer and reader; no independent control between the two. See Known Issues |
| `db_engine_version` | No | `16.4` | Aurora Postgres version. The default may not be available in all regions; verify against `aws rds describe-db-engine-versions` before deploying |
| `db_name` | No | `litellm` | Initial database name |
| `db_master_username` | No | `postgres` | Aurora superuser, used only for bootstrap |
| `db_username` | No | `litellm_app` | IAM-authenticated application user |

### Cache (Redis)

| Variable | Curated | Default | Description |
|---|---|---|---|
| `create_redis` | Yes | `true` | Creates the ElastiCache replication group. `false` without `redis_url` removes cross-task state: rate limits, budgets, and router cooldowns become per-task rather than cluster-wide |
| `redis_url` | Yes | `""` | Existing Redis connection string. Read only when `create_redis = false` |
| `redis_node_type` | No | `cache.t4g.small` | ElastiCache instance size. A burstable Graviton class; subject to the same class of regional capacity constraints documented for Aurora instance classes |
| `redis_num_replicas` | No | `1` | Read replicas beyond the primary. `0` for single-node, `1+` for high availability |

### TLS / ALB

| Variable | Curated | Default | Description |
|---|---|---|---|
| `acm_certificate_arn` | Yes | `""` | ACM certificate for the HTTPS listener. When set, adds a 443 listener and converts the 80 listener to an HTTP→HTTPS redirect |
| `allow_plaintext_alb` | Yes | `false` | Explicit opt-in to HTTP-only operation. Without a certificate, `terraform plan` fails unless this is `true`. Intended for short-lived, non-production deployments only |

### Destroy Safety

| Variable | Curated | Default | Description |
|---|---|---|---|
| `skip_final_snapshot` | Yes | `false` | Skips the Aurora final snapshot on `terraform destroy`. Leave `false` outside disposable environments |
| `s3_force_destroy` | Yes | `false` | Permits destroying the S3 bucket while it still contains objects |

### Extra Environment Variables, Secrets, and Proxy Configuration

| Variable | Curated | Default | Description |
|---|---|---|---|
| `gateway_extra_env` | Yes | `{}` | Plain-text environment variables on the gateway container |
| `backend_extra_env` | Yes | `{}` | Plain-text environment variables on the backend container |
| `gateway_extra_secrets` | Yes | `{}` | Environment variables sourced from Secrets Manager (env-var name to secret ARN). The execution role gains read access to each ARN referenced |
| `backend_extra_secrets` | Yes | `{}` | Same as above, applied to the backend container |
| `proxy_config` | Yes | `{}` | The proxy's `config.yaml` content: model list, guardrails, general settings. Uploaded to S3 and downloaded by gateway/backend at task start. Changes trigger a new task-definition revision and a rolling redeploy |

### Metrics and Logging

| Variable | Curated | Default | Description |
|---|---|---|---|
| `gateway_metrics_port` | Yes | `null` (disabled) | Serves Prometheus `/metrics` from a sidecar container rather than an inference worker. Not routed through the ALB and unauthenticated; requires `gateway_metrics_scrape_cidrs` to restrict access. Requires `gateway_image` v1.101.0 or later |
| `gateway_metrics_scrape_cidrs` | Yes | `[]` | CIDR blocks permitted to reach the metrics port |
| `log_retention_days` | No | `30` | CloudWatch log retention across all three services |

### OpenTelemetry

All uncurated; all gated on `otel_endpoint`. When `otel_endpoint` is empty, no OTel-related configuration is added to the container environment.

| Variable | Default | Description |
|---|---|---|
| `otel_endpoint` | `""` | OTLP collector endpoint; the enabling switch for this block |
| `otel_exporter` | `otlp_http` | One of `otlp_http`, `otlp_grpc`, `console` |
| `otel_environment_name` | `""` (falls back to `var.env`) | `deployment.environment` tag on spans |
| `otel_capture_message_content` | `no_content` | Set to `prompt_and_completion` only after review; captures raw prompts/completions |
| `otel_headers_secret_arn` | `""` | Secrets Manager ARN for `OTEL_HEADERS` |

### Enterprise Billing Metrics

All uncurated; all gated on `billing_metrics_endpoint`. Requires an enterprise license (`litellm_license`) to take effect.

| Variable | Default | Description |
|---|---|---|
| `billing_metrics_endpoint` | `""` | OTLP/HTTP endpoint for request metering; the enabling switch |
| `billing_metrics_client_cert_pem` | `""` | mTLS client certificate for the metering collector |
| `billing_metrics_client_key_pem` | `""` | Matching private key |
| `billing_metrics_ca_cert_pem` | `""` | CA bundle, required only for a collector whose CA is not publicly trusted |

## Outputs

| Output | Description |
|---|---|
| `alb_dns_name` / `alb_url` | ALB DNS name and full URL (scheme depends on whether `acm_certificate_arn` is set) |
| `ecs_cluster` | ECS cluster name |
| `vpc_id` | VPC in use, module-created or supplied |
| `task_security_group_id` | Security group attached to ECS tasks |
| `aurora_writer_endpoint` / `aurora_reader_endpoint` | Aurora cluster endpoints; null when `create_database = false` |
| `redis_endpoint` | ElastiCache primary endpoint; null when `create_redis = false` |
| `s3_bucket` | Bucket name; also exposed to containers as `S3_BUCKET_NAME` |
| `master_key_secret_arn` | Secrets Manager ARN for the master key |
| `db_master_password_secret_arn` | Aurora master credentials (bootstrap-only) |
| `db_bootstrap_sql` | Reference copy of the SQL used to create the IAM-authenticated application user (runs automatically during apply; this output is the manual break-glass version) |
| `migration_run_command` | Command to manually re-run the migration task |

## Known Issues

- **`db_instance_class`**: applies uniformly to both the writer and reader instance; no independent sizing. Certain instance classes may be subject to regional capacity availability; verify capacity before deployment or plan for a fallback class
- **`db_engine_version`**: the module default may lag AWS's currently offered Aurora PostgreSQL versions in a given region. Verify against `aws rds describe-db-engine-versions --engine aurora-postgresql --region <region>` before applying
- Instance-level modifications to `aws_rds_cluster_instance` resources (e.g., an instance class change) do not set `apply_immediately`, so changes may be queued for the next maintenance window rather than applied immediately. Use `aws rds modify-db-instance --apply-immediately` to force an already-accepted pending change through outside of Terraform if needed

## Summary

Of the 51 module variables, 26 are exposed in the curated `terraform.tfvars`; the remaining 25 require a direct override on the `module "litellm"` block in `main.tf`. No configuration described here requires a module fork.
