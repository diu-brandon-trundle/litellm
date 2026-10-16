# Docker Deployment - Fastest Path to a Test Environment

Goal: get a real LiteLLM proxy running against real Bedrock access in the test account (930853316446), without deploying any AWS infrastructure yet. Uses the repo's own `docker-compose.yml` plus the SSO session already logged into that account. Should take about 15-20 minutes end to end

This proves the core idea works: real Bedrock calls through LiteLLM, with cost tracking, virtual keys, and budgets to test. It does not yet give a shareable URL for anyone else to hit, or the AssumeRole-based cross-account tenant pattern the real hub uses, that's what the `terraform/litellm/aws` module is for, as a deliberate next step once this confirms the idea holds up

## Prerequisites

- Docker Desktop running locally
- Already logged into the test account via SSO: `aws sso login --profile 930853316446`

## Steps

**1. Create the env file from the template**
```
cp .env.example .env
```
Change `LITELLM_MASTER_KEY` from the default `sk-1234` to something private, this file is about to also hold real AWS credentials. Leave `DATABASE_URL` and `STORE_MODEL_IN_DB` as-is, they already match the `db` service in `docker-compose.yml`

**2. Pull in Bedrock credentials from the existing SSO session**
```
aws configure export-credentials --profile 930853316446 --format env-no-export >> .env
```
Reuses the login already done, no new IAM setup, no role to create. Gotcha: SSO-derived credentials expire (typically within a few hours). If calls later fail with an expired-token error, rerun this command and restart the container

**3. Create a `config.yaml` at the repo root**, defining one Bedrock model
```yaml
model_list:
  - model_name: claude-sonnet
    litellm_params:
      model: bedrock/eu.anthropic.claude-sonnet-4-6
      aws_region_name: eu-central-1
```
No `aws_role_name`/assume-role config needed yet since this uses the admin SSO session directly in the account. That becomes relevant later when testing the actual cross-account tenant pattern the real hub uses

**4. Uncomment the config lines already sitting in `docker-compose.yml`**
The `volumes:` mount for `config.yaml` and the `command: --config=/app/config.yaml` line, both are already there, just commented out, so the proxy picks up the model just defined

**5. Start it**
```
docker compose up -d
```

**6. Confirm it's alive**
```
curl http://localhost:4000/health/liveliness
```

**7. Send a real request through it**
```
curl http://localhost:4000/v1/chat/completions \
  -H "Authorization: Bearer <your LITELLM_MASTER_KEY>" \
  -H "Content-Type: application/json" \
  -d '{"model":"claude-sonnet","messages":[{"role":"user","content":"Hello"}]}'
```

**8. Check that spend got tracked**, the actual point of testing this over calling Bedrock directly
```
curl http://localhost:4000/spend/logs -H "Authorization: Bearer <your LITELLM_MASTER_KEY>"
```
Or open `http://localhost:4000/ui` in a browser and log in with the master key, the admin dashboard from the investigation report, running against real test data

## Safety notes

- Both `.env` and a root-level `config.yaml` are already gitignored, confirmed in `.gitignore`, so none of this risks landing in a commit
- No AWS Budget is configured yet on the test account, worth setting one before generating much real spend through this

## Status: abandoned partway through, moved to Terraform

**What we actually did, before stopping:**
- Copied `.env.example` to `.env` at the repo root
- Confirmed the provider API key placeholders at the top of `.env` (OpenAI, Cohere, Anthropic, etc.) don't apply to us at all, we go through Bedrock only, so those stay blank
- Changed `LITELLM_MASTER_KEY` to a private value instead of the default `sk-1234`
- Stopped right before step 2 (`aws configure export-credentials`), once the credential-refresh problem below came up

**What we decided, and why:**

We're not finishing this local docker-compose path. Moving to the `terraform/litellm/aws` module instead.

Reasoning: the credentials `aws configure export-credentials` would pull from the SSO session are short-lived, roughly an hour. Once pasted into `.env`, they're a frozen snapshot, they don't auto-refresh on their own. Every time they expired, we'd have had to manually re-export and restart the container. On top of that, this setup only runs on one person's laptop, nobody else (including whoever needs to see this working) could test it without repeating the entire local setup themselves.

The Terraform path fixes both problems at once: ECS tasks get Bedrock access through an IAM role attached directly to the task, which AWS rotates automatically forever, no export, no restart, ever, plus the result is a real, shared URL anyone can hit, not something local to one machine.

This file stays as reference for the local/manual credential mechanics (useful background on why the exported-credential approach doesn't hold up), but it's no longer the active plan. See the Terraform deployment work for what's actually being built now.

