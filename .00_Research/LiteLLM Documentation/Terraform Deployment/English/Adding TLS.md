# TLS/SSL Configuration

## Overview

This document describes the procedure for enabling HTTPS on the deployed LiteLLM ALB, replacing the current plain-HTTP configuration (`allow_plaintext_alb = true`). Verified directly against `terraform/litellm/aws/alb.tf`.

**Status: Not implemented.** The ALB currently serves plain HTTP only. No ACM certificate exists. No custom domain is configured.

## Current State

The ALB listens on port 80 only. All request traffic, including the master key transmitted in the `Authorization` header, travels unencrypted between the client and the ALB. This configuration was accepted as a short-lived, non-production tradeoff and is not appropriate for any deployment serving customers or a wider user population.

## Module Support

TLS is a first-class, curated feature of the module, exposed as `acm_certificate_arn` in `terraform.tfvars`. No hand-written resource is required on the ALB side; this differs from the Bedrock model-access case, where an IAM policy had to be authored independently of the module.

Confirmed behavior in `alb.tf` when `acm_certificate_arn` is set:

- A port-443 HTTPS listener is created, terminating TLS with `ssl_policy = "ELBSecurityPolicy-TLS13-1-2-2021-06"` (TLS 1.2 minimum; no legacy cipher suites)
- The listener carries the same path-routing rules as the existing port-80 listener (UI paths, gateway paths, default-to-backend); routing logic is unaffected
- The existing port-80 listener automatically changes from forwarding traffic to issuing a permanent `301` redirect to HTTPS. This occurs automatically once `acm_certificate_arn` is set; no additional flag is required
- Traffic between the ALB and ECS tasks (gateway/backend/UI) remains plain HTTP. This is expected: that traffic is confined to the VPC on a restricted security group and is not internet-exposed. TLS termination applies to the public-facing hop only

The remaining work is entirely outside module scope: obtaining a certificate for a real domain name, which the module has no mechanism to provide.

## Implementation Procedure

### 1. Select a domain name

ACM cannot issue a certificate for the ALB's AWS-generated hostname (e.g., `diu-litellm-test-175959107.eu-central-1.elb.amazonaws.com`). A certificate requires a domain the requesting party controls and can prove ownership of. A subdomain (for example, `litellm-test.di-unternehmer.com`) must be designated for this purpose.

Prerequisites to resolve before proceeding:
- Whether an existing subdomain convention applies to AWS test/pilot resources, or one must be defined
- Where DNS for the parent domain is hosted (Route53 or otherwise), which determines how much of the following steps can be automated in Terraform
- Whether a public DNS name is acceptable for the target environment, or whether an internal-only certificate is required (see Alternative, below)

### 2. Provision the ACM certificate

Not covered by the module; implemented as a standalone resource in `main.tf`, following the same pattern used for the Bedrock IAM policy.

```hcl
resource "aws_acm_certificate" "litellm" {
  domain_name       = "litellm-test.di-unternehmer.com"
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}
```

The certificate must be requested in the same region as the ALB (`eu-central-1`). ACM certificates for a regional ALB must match the ALB's region. (This differs from CloudFront, which requires `us-east-1`; not applicable here, as no CloudFront distribution exists in this stack.)

### 3. Validate the certificate

ACM requires proof of domain ownership prior to issuance, typically via a DNS CNAME record. Where DNS is hosted in Route53, this can be fully automated:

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

Where DNS is hosted elsewhere, this step is manual: ACM provides the required CNAME record, which must be added at the actual authoritative nameserver, followed by a wait for ACM to detect it (typically minutes, occasionally longer).

### 4. Point the domain at the ALB

Once validated, the domain must resolve to the ALB. In Route53, this is an alias record:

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

Outside Route53, this is a CNAME record pointing at `module.litellm.alb_dns_name`, created wherever DNS is authoritative.

### 5. Enable the certificate and disable the plaintext opt-in

Two changes in `terraform.tfvars`:

```hcl
acm_certificate_arn = "<arn from step 2/3>"
allow_plaintext_alb = false
```

`allow_plaintext_alb = true` may technically remain set without breaking the module's precondition (satisfied by either flag), but disabling it reflects the actual security posture once TLS is active and avoids implying HTTP-only remains an accepted state.

### 6. Apply

`terraform plan` / `apply` from this point affects only ALB listener configuration; no ECS, Aurora, or Redis changes are involved, so none of the capacity or timing considerations relevant elsewhere in this deployment apply here. Expected plan output: new ACM certificate and validation resources, a new `aws_lb_listener.https[0]`, and an in-place update to the existing `aws_lb_listener.http` (forward → redirect).

## Known Limitation: `alb_url` Output

The `alb_url` module output is derived from the ALB's raw hostname, not any custom domain pointed at it via DNS. After TLS is enabled, this output continues to return `https://diu-litellm-test-175959107.eu-central-1.elb.amazonaws.com`, which remains valid and functional over HTTPS, but does not reflect the friendly domain from step 1. If the custom domain becomes the primary reference, it must be tracked separately (e.g., the Route53 record name); the module does not surface it as an output.

## Alternative: Internal-Only Certificate

Where a public domain is undesirable for a non-production environment, ACM supports importing a certificate rather than issuing one publicly: `aws_acm_certificate` with `private_key`/`certificate_body`/`certificate_chain` set directly, using a self-signed certificate or one issued by an internal CA. This avoids public DNS validation entirely. Tradeoff: any client not configured to trust that CA displays a certificate warning. Appropriate for internal tooling with managed trust distribution; not appropriate for external or customer-facing use.

## Cost and Maintenance

ACM certificates used with an integrated AWS service (such as an ALB) incur no additional charge. Certificates issued through Route53-validated ACM auto-renew for as long as the validation DNS record remains in place, requiring no manual renewal process going forward.
