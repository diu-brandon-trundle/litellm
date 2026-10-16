# SSO Configuration

## Overview

This document addresses three questions: whether SSO is an Enterprise-only feature, whether it can be configured without a commercial license, and whether LiteLLM supports it natively. Findings are verified against source (`litellm/proxy/management_endpoints/ui_sso.py`, `saml_sso.py`), not documentation or assumption.

**Status: Not configured.** No SSO provider is currently set up. Dashboard authentication is master-key-only (`admin` / Secrets Manager key).

## Summary

SSO is natively implemented in the free/OSS codebase; it is not restricted to the separate `enterprise/` package. However, it is **usage-gated rather than feature-gated**: free for up to 5 SSO users, with a hard license requirement beyond that threshold. For a group at or under that threshold, this is pure configuration, with no license and no code changes required.

**Confirmed applicability**: the actual SSO group size for this deployment is expected to exceed 5 users. An Enterprise license is therefore a known requirement for a wider rollout, not a contingency.

## Native Support

Four SSO methods are implemented directly in `litellm/proxy/management_endpoints/`:

| Method | Configuration variable | Notes |
|---|---|---|
| Google | `GOOGLE_CLIENT_ID` | |
| Microsoft | `MICROSOFT_CLIENT_ID` | Dedicated handler, `custom_microsoft_sso.py` |
| Generic OIDC/OAuth2 | `GENERIC_CLIENT_ID` | Compatible with any standard OIDC identity provider |
| SAML | — | `saml_sso.py`; full `SAMLAuthHandler` with an Assertion Consumer Service endpoint |

All four are complete, working implementations; no development effort is required to enable any of them.

## Licensing Enforcement

The enforcement mechanism, from `ui_sso.py`:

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

This is a hard, server-enforced `403`, not a warning, checked on both the standard SSO login flow and the SAML callback flow. The proxy counts billable users in the database and rejects login once SSO is configured and that count exceeds 5, unless `premium_user` is `True`. That value is set only when a valid `LITELLM_LICENSE` is present, corresponding to the separately-versioned `litellm-enterprise` package.

A second, stricter check exists on a debug-tagged endpoint (`/sso/debug/callback`), requiring a license for any SSO use regardless of user count. This endpoint is not part of the standard login flow.

## Configuration Procedure (Groups of 5 or Fewer)

For a group at or under the free-tier limit, SSO configuration is Tier 2 in the Terraform Control Surface framework: application configuration folded into existing curated variables, requiring no new Terraform resource.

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

Microsoft is used as the reference example, consistent with the existing IAM Identity Center/Microsoft-style SSO already in use for AWS access in this environment. Google and generic OIDC follow the identical pattern with different variable names.

The client secret must exist in Secrets Manager first (the same pattern as the existing master key and DB password secrets), then be referenced by ARN. All four variables used above (`gateway_extra_env`, `backend_extra_env`, `gateway_extra_secrets`, `backend_extra_secrets`) are curated and already present in `terraform.tfvars`; no addition to `main.tf` is required.

## Licensing Requirement Beyond 5 Users

Past the 5-user threshold, this becomes a hard requirement rather than a configurable limit: the check is enforced against the database at runtime and cannot be worked around through configuration. Procurement options for the required license are a direct contract with BerriAI or an AWS Marketplace private offer (see the investigation report's Marketplace section; the ambiguous nature of the $0.01 public offer identified there should be resolved with BerriAI before it is relied upon).

Note: this license requirement is scoped to SSO specifically. Bedrock routing, spend tracking, and guardrails, all otherwise validated in this deployment, remain free regardless of user count.

## Circumventing the License Check: Not Recommended

The enforcement function (`_raise_if_sso_exceeds_free_user_limit`) resides in the MIT-licensed portion of the repository, outside `enterprise/`. It is technically editable or removable at the source level.

This is not equivalent to building SSO functionality independently; the SSO handlers already function without modification. Removing this check specifically defeats a monetization control the vendor has built around a defined usage limit. This differs materially from exercising rights the MIT license grants (modification and redistribution) and instead constitutes circumvention of a vendor licensing mechanism, carrying risk independent of what the file's license permits: reputational exposure, and potential exposure under other applicable terms (BerriAI's EULA, Marketplace terms, or any support agreement). For an organization operating under ISO 27001/GDPR obligations on behalf of a real customer, this is not an acceptable risk to avoid a cost that is already known and can be budgeted.

**Recommendation**: license appropriately for the actual user count, or constrain any SSO-enabled rollout to 5 users or fewer pending procurement.

## Open Items

- Identity provider selection among the four supported methods
- Client ID/secret provisioning for the selected provider
- Resolution of the Enterprise procurement path (direct contract vs. AWS Marketplace)
