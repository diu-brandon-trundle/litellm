output "alb_dns_name" {
  description = "Public DNS name of the LiteLLM ALB."
  value       = module.litellm.alb_dns_name
}

output "alb_url" {
  description = "Proxy URL over the raw ALB hostname. Dashboard at /, API at /v1/*. Still valid over HTTPS once TLS is on, but doesn't reflect custom_domain_url below — see Adding TLS.md's known limitation."
  value       = module.litellm.alb_url
}

output "custom_domain_url" {
  description = "Proxy URL over the custom domain (see Adding TLS.md). Dashboard at /, API at /v1/*."
  value       = "https://${aws_route53_record.litellm.name}"
}

output "ecs_cluster" {
  description = "ECS cluster name."
  value       = module.litellm.ecs_cluster
}

output "vpc_id" {
  description = "VPC the stack runs in, whether module-created or supplied."
  value       = module.litellm.vpc_id
}

output "task_security_group_id" {
  description = "Tasks security group. Allow this inbound on an existing database or Redis."
  value       = module.litellm.task_security_group_id
}

output "private_subnet_ids" {
  description = "Private subnet IDs the stack runs in."
  value       = module.litellm.private_subnet_ids
}

output "app_db_endpoint" {
  description = "Standalone Postgres endpoint (host:port). Replaces Aurora for this stack — see main.tf."
  value       = "${aws_db_instance.app.address}:${aws_db_instance.app.port}"
}

output "redis_endpoint" {
  description = "ElastiCache Redis primary endpoint (TLS)."
  value       = module.litellm.redis_endpoint
}

output "s3_bucket" {
  description = "S3 bucket name."
  value       = module.litellm.s3_bucket
}

output "master_key_secret_arn" {
  description = "Secrets Manager ARN holding LITELLM_MASTER_KEY."
  value       = module.litellm.master_key_secret_arn
}

output "app_db_credentials_secret_arn" {
  description = "Secrets Manager ARN holding the standalone Postgres credentials (break-glass only — the app connects via database_url, wired directly into its own secret by the module)."
  value       = aws_secretsmanager_secret.app_db_credentials.arn
}

output "migration_run_command" {
  description = "Break-glass command to re-run the one-off prisma migration task."
  value       = module.litellm.migration_run_command
}
