# Terraform Deployment Notes

Log of what's actually been done, step by step, deploying LiteLLM into the test account (930853316446) via `terraform/litellm/aws`. Updated after each step is confirmed complete, not written as an upfront plan. Reasoning behind the pivot away from the local Docker path lives in `.00_Research/Docker Deployment/Docker Deployment.md`

Working directory for all of this: `terraform/litellm/aws/examples/default`

## Quick reference: using the deployed app

**Superseded once (see step 33): the entire stack referenced by the block below was destroyed and rebuilt from scratch on a different architecture (standalone RDS Postgres instead of Aurora, single-node Redis, smaller Fargate tasks — steps 29-38). Everything below assumes the rebuilt stack from step 36 is still up, not the original one from step 22.** All identifiers changed on the rebuild (new VPC, new ALB DNS name, new master key secret, since nothing carries over across a `destroy`). Run in PowerShell.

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

Note: PowerShell needs escaped quotes inside the curl `-d` JSON body as shown above (`\"` not `"`). If running from Git Bash instead, drop the backslashes and use plain double quotes. PowerShell also doesn't understand bash's `\` line-continuation — a multi-line command copied from a bash-flavored answer needs to go on one line, or use PowerShell's backtick continuation instead.

## Done so far

**1. Created the working tfvars file**
```
cd terraform/litellm/aws/examples/default
cp terraform.tfvars.example terraform.tfvars
```
`terraform.tfvars` is gitignored (`*.tfvars` in `.gitignore`), safe to edit locally without risking a commit

**2. Set resource naming**
```
tenant = "diu"
env    = "test"
```
Every resource the module creates is named `<tenant>-litellm-<env>` plus a per-resource suffix, e.g. `diu-litellm-test`, `diu-litellm-test-gateway`. Picked `diu` rather than `diu-litellm` specifically to avoid a redundant `diu-litellm-litellm-test`

**3. Set region and availability zones**
```
region = "eu-central-1"
azs    = ["eu-central-1a", "eu-central-1b"]
```
Matches where the test account's Bedrock/Claude access actually lives. Leaving `vpc_id` unset means the module creates its own VPC, subnets, NAT gateway, and route tables across these two AZs, rather than reusing the test account's existing default VPC

**4. Allowed a plaintext ALB**
```
allow_plaintext_alb = true
```
Without an ACM certificate, `terraform plan` refuses to run at all. No domain/cert exists yet for this pilot, so this explicitly accepts an HTTP-only (not HTTPS) load balancer for now. Accepted tradeoff for a short-lived test in the isolated test account, traffic to the ALB (including the master key on requests) isn't encrypted in transit. Not something to carry into anything resembling production, that's what `acm_certificate_arn` is for once a real domain/cert exists

**5. Left `litellm_master_key` unset**
Decided to let the stack auto-generate one rather than setting it ourselves. It'll land in Secrets Manager, retrievable after deploy via the module's `master_key_secret_arn` output

**6. Set `proxy_config` to define the Bedrock model**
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
Same model used in the abandoned Docker path, for consistency. Deliberately no `aws_role_name` or credentials here, the task will authenticate to Bedrock through the ECS task role once the Bedrock permission gap below is closed

**7. Closed the Bedrock IAM gap**
Added to the bottom of `examples/default/main.tf`, an inline policy granting `bedrock:InvokeModel` / `bedrock:InvokeModelWithResponseStream` to the ECS task role, scoped to the specific Claude model this pilot uses:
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
Not a module edit, added at the `examples/default` root so the module itself stays unmodified/upstream-clean. The `role` field references the task role by its deterministic name (`<tenant>-litellm-<env>-task`) rather than a Terraform resource reference, both this policy and the task role get created in the same `apply`, so no ordering issue. Two resource ARNs are needed because the `eu.` cross-region inference profile routes through the underlying foundation model too, Bedrock checks both

**8. Ran `terraform init`**
Succeeded. Installed `hashicorp/aws` v5.100.0 and `hashicorp/random` v3.9.0, local backend, no AWS credentials needed for this part since it's just pulling provider plugins

**9. Ran `terraform plan`**
Clean plan, no errors: **95 to add, 0 to change, 0 to destroy**. Creates a full stack: its own VPC (10.40.0.0/16) with public/private subnets across eu-central-1a/b, NAT gateway, ALB with three target groups (gateway/backend/ui), an Aurora PostgreSQL cluster (writer + reader, `db.r6g.large` each), ElastiCache Redis, an S3 bucket for the proxy config, Secrets Manager entries for the master key and DB password, the ECS cluster/services, and the Bedrock IAM policy from step 7

Flagged before applying: this is real, non-trivial ongoing AWS spend if left running, NAT gateway + two `db.r6g.large` Aurora instances + ALB + ElastiCache adds up to roughly $1.50-2.50/hr as a rough order of magnitude, not a few cents. No AWS Budget exists on the test account yet (still open from `First Questions.md`). Plan: either set a budget alert first, or commit to tearing the stack down (`terraform destroy`) promptly after testing rather than leaving it running

## Decision needed: Aurora instance class

**What Aurora is for:** it's the proxy's persistent database, virtual API keys, teams, budgets, and spend logs all live there, and it's what the admin UI reads from. Not optional for this pilot specifically, since proving budget enforcement and spend tracking work is one of the actual goals (see `First Questions.md`). There's a DB-less mode (`create_database = false`, no `database_url`), but that also drops key management and spend tracking, which defeats the point

**What the module always creates:** a writer instance and a reader instance together, as a pair. `create_database` is all-or-nothing, there's no toggle to create just the writer and skip the reader

**Current default, as planned:** `db_instance_class = "db.r6g.large"` for both writer and reader (set in `terraform/litellm/aws/variables.tf`, not overridden in our `terraform.tfvars`). `r6g.large` is a memory-optimized Graviton class sized for real production traffic

**Confirmed:** downgrading the instance class is safe. It only affects compute/memory/IO capacity, not compatibility, same Postgres engine and version either way, the proxy doesn't know or care what size instance is behind the connection string. The only real risk of a smaller instance is under heavy concurrent load, which a one- or two-person pilot doesn't approach

**Options:**

| Option | Instance class | Notes |
|---|---|---|
| Keep default | `db.r6g.large` (writer + reader) | Closest to a real production shape, meaningfully higher idle cost for a pilot that doesn't need the headroom |
| Recommended | `db.t4g.medium` (writer + reader) | Small Graviton burstable class, standard choice for dev/test Aurora workloads, roughly a quarter to a half the hourly cost of `r6g.large` per instance |
| Middle ground | `db.t4g.large` (writer + reader) | Same burstable family as the recommended option, double the memory, still well below `r6g.large`, if more headroom is wanted without going all the way to production sizing |

Not yet applied, this variable isn't exposed in the curated example `terraform.tfvars`, if changed it needs to be set directly on the `module "litellm"` block in `main.tf`

**10. Decided: downgrade to `db.t4g.medium`**
Went with the recommended option from the table above. Added to `examples/default/main.tf`:
```hcl
db_instance_class = "db.t4g.medium" # pilot sizing, default is db.r6g.large, see Terraform Deployment Notes.md
```
The default (`db.r6g.large`, set in `terraform/litellm/aws/variables.tf`) stays documented above in this file, and in the comment on that line, so it's easy to find and revert if this ever needs to move toward production sizing. Ran `terraform fmt` afterward to fix alignment

**11. First `terraform apply` attempt, two errors**

Ran `terraform apply`. Two failures:

- **Bedrock policy race**: `aws_iam_role_policy.bedrock_invoke` failed with `NoSuchEntity`, the task role didn't exist yet when Terraform tried to attach the policy. Root cause: `role` was referenced by a plain name string (`"${var.tenant}-litellm-${var.env}-task"`), not a real Terraform reference, so there was no implicit dependency edge forcing correct ordering. Fixed by adding `depends_on = [module.litellm]` to that resource
- **Aurora engine version**: `db_engine_version` defaults to `16.4` in the module (`variables.tf`), which AWS no longer offers as a plain (non-Limitless) version in `eu-central-1`. Checked what's actually available via `aws rds describe-db-engine-versions`, current options are 16.8 through 16.14 (plus `-limitless` variants, a different Aurora product tier, not what we want). Set `db_engine_version = "16.14"` on the module block in `main.tf`, same pattern as the instance class override

**What survived the partial apply**: a real chunk of the stack, VPC, subnets, NAT gateway, ALB, IAM roles, ECS cluster, the UI service, ElastiCache Redis, S3, and the secrets shell, all created successfully before both errors hit. Nothing Aurora-related exists yet (the RDS cluster failed before creating anything), so no wasted spend on the expensive part. Confirmed via `terraform state list`

`terraform fmt` and `terraform validate` both pass on the fixed `main.tf`

**12. `db.t4g.medium` hit `insufficient-capacity`**

Checked the account directly at 13, 21, and 30 minutes into the apply. No errors at 13/21 minutes, everything reported healthy, just slow, plausibly first-ever RDS provisioning overhead in this brand-new account. At 30 minutes, the writer instance had actually failed:
```
Insufficient instance capacity for instance type db.t4g.medium in availability zone null;
putting database instance into insufficient-capacity state.
```
A real AWS-side capacity shortage for that specific instance type, not a config mistake, confirmed via `aws rds describe-events`. This is a downside of the smaller instance class we hadn't discussed before choosing it: capacity availability, not just raw performance

**Decided:** bump to `db.t4g.large`, same burstable family, still well below the original `r6g.large` default, different capacity pool that may not be constrained right now. Updated `main.tf`:
```hcl
db_instance_class = "db.t4g.large" # pilot sizing, default is db.r6g.large, db.t4g.medium hit insufficient-capacity, see Terraform Deployment Notes.md
```
`terraform fmt` and `terraform validate` both pass

**13. Re-ran `terraform plan` after the `db.t4g.large` fix**

Clean, expected plan: **12 to add, 0 to change, 2 to destroy**. Terraform automatically detected both the writer and reader instances as tainted from the failed apply and planned to destroy and recreate them with the new instance class, no manual intervention needed, answers the open question from step 12. Also picked up everything that was blocked behind Aurora before: the `bedrock_invoke` policy (creating for real this time, confirms the `depends_on` fix works), the gateway and backend ECS services plus their autoscaling targets/policies, and the bootstrap/migration tasks

**14. Second `terraform apply`, two more errors**

Ran `terraform apply` on the `db.t4g.large` plan. Two failures:

- **Reader delete rejected**: `InvalidDBInstanceState: Instance diu-litellm-test-reader is currently creating - a final snapshot cannot be taken.` The reader was tainted and due for destroy+recreate, but it was still mid-creation from the very first attempt (over 40 minutes by this point) and never reached a terminal state, so AWS refused the delete. Nothing wrong with the config, just an ordering problem, Terraform can't replace an instance that's still busy being created
- **Writer wait failed with `ExpiredToken`**: the apply ran long enough (30+ minutes) that the SSO session's credentials expired while Terraform was mid-wait on the new writer. This is the same credential-lifecycle issue from the abandoned Docker path, turns out it also applies to the deployment process itself, not just the running proxy, since `terraform apply` has to hold valid credentials for its whole duration and Aurora alone can outlast a typical SSO session

Re-ran `aws sso login --profile 930853316446` to refresh. Checked account state directly afterward: the new writer (`db.t4g.large`) survived and is `creating` normally (old `db.t4g.medium` writer confirmed deleted via RDS event log). The reader is still on the original `db.t4g.medium`, still `creating`, no new errors, just still going

**Decided:** don't re-run `apply` yet. Doing so now would just repeat the reader-delete failure, since it's still mid-creation. Waiting for it to reach a terminal state (`available` or a failure) before retrying

**15. Reader reached a terminal state**

After roughly an hour stuck in `creating`, the reader hit the same `insufficient-capacity` error the writer did earlier, confirmed via `aws rds describe-events`. Expected, given it was still on the original `db.t4g.medium`, same capacity constraint, just slower to surface than the writer's. This unblocks the delete Terraform tried earlier, it's now in a real terminal state instead of stuck mid-creation, so `apply` should be able to replace it with `db.t4g.large` the same way it already did for the writer

Also used this apply attempt to get temporary credentials from the AWS access portal's "Command line or programmatic access" copy-paste option directly, rather than `aws sso login` + `--profile`. Confirmed these are legitimate temporary SSO-derived credentials (`ASIA`-prefixed access key plus a session token, not a static IAM user key), functionally equivalent, just a different way of obtaining the same kind of session

**16. Writer got tainted too, incorrectly, untainted it**

Ran `terraform apply` after the reader hit `insufficient-capacity`. The resulting plan showed the writer marked "tainted, so must be replaced" as well, with no actual config diff (no `instance_class` change, nothing), an artifact of the earlier `ExpiredToken` error interrupting Terraform mid-wait on the writer's create, so it lost confidence the create finished even though the real AWS resource was fine and just still provisioning

Confirmed the writer was still healthy and `creating` normally before doing anything. Did not confirm that apply, it would have tried to delete a still-creating instance (same rejection as the reader hit) and thrown away real progress for no functional reason, since nothing about its config actually changed

**Fix:** `terraform untaint 'module.litellm.aws_rds_cluster_instance.writer[0]'`, succeeded. This clears Terraform's "needs replacing" flag on that one resource without touching the actual AWS instance, appropriate here since we'd independently confirmed the real thing is fine

**17. Confirmed the untaint worked**

Re-ran `terraform plan`. Writer no longer appears anywhere in the plan, confirms it's untouched. Only the reader shows as `destroy and then create replacement`, plus everything still queued behind Aurora (bedrock policy, gateway/backend services, autoscaling, bootstrap/migration tasks). **Plan: 11 to add, 0 to change, 1 to destroy**, down from 12/0/2 before the untaint

**18. Writer succeeded, reader hit `insufficient-capacity` again, plus an unrelated local bash issue**

Writer instance reached `available` cleanly on `db.t4g.large`, no further issues there, confirmed via `aws rds describe-db-instances`

Reader hit `insufficient-capacity` a second time, this time on `db.t4g.large` itself, the same class that just succeeded for the writer. Since the class clearly has capacity somewhere in this account (proven by the writer), this looks like an AZ-specific placement issue rather than a class-wide one, Aurora doesn't report which AZ each instance lands in via the error message, and writer/reader can land in different AZs. Decided not to change instance class again over this, doing so would force the now-healthy writer to be rebuilt too. Retrying as-is instead

Separately, hit a real local-machine error blocking `terraform_data.bootstrap_db`'s `local-exec` provisioner:
```
WSL (895 - Relay) ERROR: CreateProcessCommon:818: execvpe(/bin/bash) failed: No such file or directory
```
Unrelated to AWS/Aurora entirely. Terraform's `local-exec` looks up a program named `bash` on the machine; this machine has three candidates on PATH (`Program Files\Git\usr\bin\bash.exe`, the real one; `System32\bash.exe`, a legacy WSL launcher shim; and a WindowsApps one), and the PowerShell session running `terraform apply` was resolving to the broken WSL shim instead of Git's real bash, since WSL has no working distro behind it here

**Fix:** in the PowerShell session running `terraform apply`, prepend Git's bash to PATH for that session:
```powershell
$env:PATH = "C:\Program Files\Git\usr\bin;$env:PATH"
```
Session-scoped only, not persistent across new terminal windows. Verified with `Get-Command bash` before retrying

**19. Breakthrough: bash fix worked, bootstrap succeeded, migration running, reader retrying**

Confirmed the retry apply. In order:
- Old reader destroyed cleanly this time (1m42s), no rejection, confirms it was genuinely in a terminal state
- Bootstrap task succeeded (51s), WSL/bash PATH fix from step 18 worked, IAM-authed Postgres user created against the writer with no errors
- Migration task kicked off automatically right after (the `depends_on` chain in `bootstrap.tf` working as designed), still running as of this log entry
- New reader instance creating fresh on `db.t4g.large`, too early to know outcome, nothing bad reported yet

**20. ECS services up, Bedrock policy still queued behind the reader**

Migration completed (2m6s). Gateway, backend, and UI ECS services all created and immediately reached full desired count (gateway 2/2, backend 1/1, UI 1/1), confirming DB connectivity works end to end

Checked the Bedrock policy directly: not attached yet (`aws iam list-role-policies` on the task role returns empty). Root cause: the `depends_on = [module.litellm]` fix from step 18 makes the policy wait for the *entire* module to finish, not just the task role, since the module doesn't expose a task role output to depend on more narrowly. Side effect: the policy is now queued behind the still-`creating` reader instance too, even though it has no real relationship to it. Not a bug, just an emergent consequence of the broad dependency, worth remembering: don't test a real chat completion until the reader finishes and the full apply completes, it would fail on a Bedrock permission error even though the gateway itself is already up and reachable

**21. Reader failed a third time on `db.t4g.large`, gave up on burstable classes**

Same `insufficient-capacity` error again, third attempt, two different burstable classes now. Working theory: Aurora places the writer and reader in different AZs deliberately, for HA. The writer's already anchored wherever it landed and keeps succeeding; the reader keeps getting placed in specifically the *other* AZ, which appears to be short on `t4g` capacity right now regardless of which burstable size is requested. Retrying the same family again seemed unlikely to help

**Decided:** give up on cost-optimizing the instance class for this pilot and revert to the module's own default, `db.r6g.large`, for both instances. Removed the `db_instance_class` override entirely from `main.tf` rather than setting it explicitly, so it falls back to the module default cleanly. `r6g.large` draws from a different (general-purpose/memory-optimized) capacity pool than the burstable Graviton family, which may have headroom even in the AZ that's been rejecting `t4g`. This means giving up the cost savings from steps 10/12/16, but after three failed attempts and roughly two hours lost to this specific problem, reliability wins over pilot cost here

This will force the writer to be rebuilt too, since `db_instance_class` applies to both writer and reader with no way to set them independently, and the writer is currently healthy on `db.t4g.large`. Unavoidable given the class is changing back to the default. `terraform fmt` and `terraform validate` both pass

**22. Apply complete**

`db.r6g.large` worked cleanly on the first attempt for both instances, no capacity errors at all, confirming the theory from step 21 that it draws from a different, apparently healthier capacity pool than `t4g` was hitting in this account right now:
- Writer: updated in-place (not rebuilt), 31s
- Reader: destroyed and recreated fresh, 5m45s, succeeded first try
- Bedrock policy: created immediately after, 1s

**`Apply complete! Resources: 2 added, 1 changed, 1 destroyed.`**

Full stack is now live. Key outputs:
- `alb_url` = `http://diu-litellm-test-175959107.eu-central-1.elb.amazonaws.com`
- `master_key_secret_arn` = `arn:aws:secretsmanager:eu-central-1:930853316446:secret:diu-litellm-test-master-key-p6tIGY` (value not yet retrieved)
- `aurora_writer_endpoint` / `aurora_reader_endpoint`, `redis_endpoint`, `s3_bucket`, `ecs_cluster`, `task_security_group_id`, `vpc_id` all populated

Total elapsed time on this deployment, start to finish: roughly 2 hours, almost entirely spent on the `t4g` capacity saga (steps 11-21) and the two unrelated bugs it surfaced (the Bedrock policy ordering issue, the local WSL/bash issue), not on anything wrong with the actual pilot design

**23. First real end-to-end test, success**

Retrieved the master key from Secrets Manager (`aws secretsmanager get-secret-value`, not printed in full here, only the account/holder should need the raw value). Confirmed:

**Command**:
aws secretsmanager get-secret-value --secret-id arn:aws:secretsmanager:eu-central-1:930853316446:secret:diu-litellm-test-master-key-p6tIGY --region eu-central-1 --query SecretString --output text

**Live At**:
http://diu-litellm-test-175959107.eu-central-1.elb.amazonaws.com

**Retrieve the Password for the app from Secrets Manager**:
aws secretsmanager get-secret-value --secret-id arn:aws:secretsmanager:eu-central-1:930853316446:secret:diu-litellm-test-master-key-p6tIGY --region eu-central-1 --query SecretString --output text


- Health check: `GET /health/liveliness` returns `200`
- Real chat completion: `POST /v1/chat/completions` with `model: claude-sonnet` returned a genuine response from Claude Sonnet on Bedrock, `"pong"`, proving the full chain works, ALB to gateway to the ECS task role's Bedrock permission to the actual model call and back
- Spend tracking: `GET /spend/logs` shows the request logged with a full cost breakdown, `$0.000132` total (`$0.0000495` input / `$0.0000825` output), 15 prompt tokens, 5 completion tokens, exact model/endpoint (`bedrock/eu.anthropic.claude-sonnet-4-6` via `bedrock-runtime.eu-central-1.amazonaws.com`), request duration, requester IP

Both core pilot success criteria from `First Questions.md` are now proven for real: LiteLLM can call Bedrock through the ECS task role, and cost attribution lands correctly in the database

**24. Guardrail configured and tested through the dashboard**

Logged into the admin UI (`admin` / master key). Skipped the "Partner Guardrails" row in the Guardrail Garden (Presidio, Bedrock Guardrail, Lakera, etc., all need external services or additional AWS setup) and the "Generic API" type (needs an external check endpoint we don't have, and goes into a pending-admin-review state rather than activating immediately)

Used the **LiteLLM Content Filter** category instead, built-in, `$0/request`, no external dependencies, `<0.1ms` latency. Created **"Insults & Personal Attacks"** (`litellm/cf_denied_insults`), `pre_call` mode, no approval step needed, unlike the Generic API type. Created with "Default On" left off rather than applying it globally

Tested through the dashboard's **Test Playground** tab rather than a raw API call: an insulting prompt got blocked, a normal prompt passed through cleanly. Confirmed working in both directions

Both pilot success criteria from `First Questions.md` are now proven: real Bedrock calls with accurate cost tracking (step 23), and a working, testable guardrail configured entirely through the dashboard (this step)

**25. Added Claude Opus 4.6 as a second model**

Added a second `model_list` entry to `proxy_config` in `terraform.tfvars`, alias `claude-opus` mapping to `bedrock/eu.anthropic.claude-opus-4-6-v1`, same `eu-central-1` region as the existing Sonnet entry. ID confirmed against the actual inference profile list pulled during the account readiness check, not guessed

Also extended the `bedrock_invoke` IAM policy in `main.tf` with both the inference-profile and foundation-model ARNs for Opus 4.6, same two-ARN pattern as Sonnet (the `eu.` cross-region inference profile routes through the underlying foundation model too, Bedrock checks both). Adding a model to `proxy_config` alone isn't enough, without the matching IAM grant the gateway would list the model but get an AccessDenied trying to actually call it

`terraform fmt` and `terraform validate` both pass. Not yet applied: since `proxy_config` changes re-upload the config to S3 and trigger a rolling redeploy of gateway/backend (per the module's own documentation), and the IAM policy change needs to land too, this needs a `terraform plan` / `apply` to take effect, nothing changes for existing traffic in the meantime

**26. Correction to step 22: the writer's resize never actually applied, plus a real module gap**

Running `terraform plan` for the Opus 4.6 addition unexpectedly showed `aws_rds_cluster_instance.writer[0]` changing `instance_class` from `db.t4g.large` to `db.r6g.large` again, the same change from step 22. Checked AWS directly: the writer's live class was still `db.t4g.large`, with `PendingModifiedValues.DBInstanceClass: "db.r6g.large"` queued. So step 22's "writer updated in-place, 31s" was wrong, the `ModifyDBInstance` API call succeeded and returned in 31s, but the actual change never applied, it was queued for the next maintenance window instead. All testing since (steps 23-24) ran against `db.t4g.large`, not `db.r6g.large` as logged

Root cause: `apply_immediately = true` is set on the `aws_rds_cluster` resource in the module, but not on the individual `aws_rds_cluster_instance.writer`/`reader` resources, so instance-level changes like `instance_class` default to queued-for-maintenance-window rather than immediate. A real gap in the module, not something we misconfigured

**Fix:** forced it through directly rather than editing the module or waiting for a maintenance window:
```
aws rds modify-db-instance --db-instance-identifier diu-litellm-test-writer --apply-immediately --region eu-central-1
```
This doesn't fight Terraform, it's the exact same change Terraform's state and config already agree on, just accelerated instead of deferred. Status confirmed `modifying` right after. Once it settles, a `terraform plan` should come back clean for the writer's `instance_class`, no more surprise diffs

## Still to decide / do

**27. Added a wildcard for all Claude models, not just the two named ones**

Rather than adding a new `proxy_config` entry every time a new Claude model ships, added a wildcard entry alongside the two named aliases (`claude-sonnet`, `claude-opus`), which stay for convenience:
```hcl
{
  model_name = "bedrock/eu.anthropic.*"
  litellm_params = {
    model           = "bedrock/eu.anthropic.*"
    aws_region_name = "eu-central-1"
  }
}
```
Verified the exact matching behavior in `litellm/router_utils/pattern_match_deployments.py` before writing this: the whole pattern gets `re.escape()`-d first, so the literal dots in `eu.anthropic.` stay literal, only the trailing `*` becomes a capturing wildcard. Confirmed this won't accidentally match unrelated Bedrock models (e.g. `eu.amazon.nova-*`)

Same dependency as adding Opus 4.6 (step 25): the config wildcard alone isn't enough, the IAM policy needed a matching wildcard too, otherwise the gateway would accept a request for any Claude model but get `AccessDenied` calling one that wasn't explicitly listed. Replaced the four explicit resource ARNs in `main.tf`'s `bedrock_invoke` policy with two wildcarded ones:
```hcl
resources = [
  "arn:aws:bedrock:eu-central-1:930853316446:inference-profile/eu.anthropic.*",
  "arn:aws:bedrock:*::foundation-model/anthropic.*",
]
```
This supersedes the explicit Sonnet/Opus grants from steps 7 and 25, a wildcard covers both already. `terraform fmt` and `terraform validate` both pass

**28. The forced resize triggered a real failover, roles swapped**

While waiting on the writer's resize (step 26's fix), checked the event log again and found more than a simple reboot happened:
```
Applying modification to database instance class
A new writer was promoted. Restarting database as a reader.
```
Confirmed via `aws rds describe-db-clusters` (`DBClusterMembers[].IsClusterWriter`): the instance named `diu-litellm-test-reader` is now the actual cluster writer, and `diu-litellm-test-writer` is now serving as the reader, instance names unchanged, roles swapped. Both are on `db.r6g.large` now, the class change did land on both

**Confirmed this doesn't matter for us.** The app connects via `aurora_writer_endpoint`, Aurora's cluster endpoint, which automatically routes to whichever instance currently holds the writer role regardless of which one that is. Terraform's `aws_rds_cluster_instance` resources track instance-level attributes (class, engine version), not live writer/reader role, so the swap won't show up as a Terraform diff either. Purely an AWS-internal detail of how it executed an `apply_immediately` resize on an active writer, not something that needs fixing

## Cost review and the move off Aurora entirely

Picked back up on a later date with a real AWS Cost Explorer breakdown for `diu-litellm-test` in hand, rather than the estimate this doc had been working from. Two forecasting methods gave different numbers and both are worth recording since the gap itself is informative:

- **Method A (extrapolation from one full day, 9/10)**: total metered cost that day ≈ $11.36 → × 30.4 ≈ **~$345/mo**
- **Method B (list-price calculation from each component's on-demand rate)**: Aurora `db.r6g.large` × 2 ≈ $457/mo, Fargate (2.25 vCPU + 8.5 GB total) ≈ $90/mo, ElastiCache `cache.t4g.small` × 2 ≈ $55/mo, ALB ≈ $20-25/mo, NAT Gateway ≈ $40/mo, Aurora storage/IO + backups ≈ $10-30/mo, misc (Secrets Manager, CloudWatch, S3, KMS) ≈ $5-10/mo → **~$680-710/mo**

Method A undercounted because the account's instances hadn't been running a full 24 hours yet on the day sampled (writer created 10:45 UTC, reader 11:52 UTC per the RDS event log), so realistic steady-state cost is much closer to Method B: **~$650-720/mo** in pure infrastructure, not counting actual Bedrock token spend (which is usage-linear and separate from all of this).

**29. Aurora confirmed as ~65% of the bill, retried `db.t4g.medium` a second time — hit `InsufficientDBInstanceCapacity` again**

User reported hitting "provisioning not available" errors the prior day trying `db_instance_class = "db.t4g.medium"`, without the exact error text in hand. Re-authenticated (`aws sso login --profile 930853316446`, prior token expired) and checked the live account directly rather than guess:

```
aws rds describe-db-clusters --query 'DBClusters[].{id:DBClusterIdentifier,engine:Engine,version:EngineVersion}'
aws rds describe-db-instances --query 'DBInstances[].{id:DBInstanceIdentifier,class:DBInstanceClass,status:DBInstanceStatus}'
```

Both instances were still `db.r6g.large`, `available`. CloudTrail (`aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=CreateDBInstance`) showed the relevant API calls but only an opaque `errorCode: UnknownError` / `"An unknown error occurred"` — CloudTrail logs the API *acceptance*, not what happens during the asynchronous provisioning that follows, so it's the wrong tool for this specific failure mode. The real detail lives in RDS's own event stream:

```
aws rds describe-events --source-identifier diu-litellm-test-reader --source-type db-instance --duration 4320
```

This showed the actual sequence from the prior day: writer hit `Insufficient instance capacity for instance type db.t4g.medium in availability zone null` at 09:50 UTC, forced into `insufficient-capacity`, deleted and recreated; reader hit the identical error for `db.t4g.medium` at 10:17 UTC. Terraform then retried both at `db.t4g.large` — the reader hit `insufficient-capacity` for `db.t4g.large` **twice more** (11:08 and 11:40 UTC) before a third attempt finally succeeded (~11:52 UTC); the writer succeeded moving to `db.t4g.large` via `ModifyDBInstance` between 12:26-12:32 UTC. By the time this session started, both instances had been reverted back to `db.r6g.large` — meaning a `terraform apply` had been run at some point without the `db_instance_class` override in place, and Terraform quietly put both instances back to the module's default.

**Conclusion**: this is a real, then-current AWS-side capacity shortage for the Graviton (`t4g`) burstable family in eu-central-1, hitting both `.medium` and `.large` sizes, not a config mistake.

**30. Tried `db.t3.medium` instead — got stuck as a silent pending change, not an outright failure**

Reasoning: `t3` is the previous-generation Intel/AMD burstable family, a separate EC2 capacity pool from `t4g`'s Graviton pool, so a capacity shortage in one shouldn't necessarily affect the other. Set `db_instance_class = "db.t3.medium"` on the module block in `main.tf` alongside the existing `db_engine_version = "16.14"` override, ran `terraform fmt` and `terraform validate`, both clean.

An unscoped `terraform plan` at this point also surfaced drift unrelated to the DB: the gateway and backend ECS task definitions wanted replacing. Confirmed via `terraform show -json <planfile>` (the human-readable plan hides `container_definitions` as "sensitive," but the JSON plan output contains the real values) that this was driven by a genuine, separate change — `LITELLM_PROXY_CONFIG_S3_ETAG` differed, meaning the `proxy_config` in `terraform.tfvars` had been edited since the last apply, which by design (see `ecs.tf`) forces a new task-def revision — plus cosmetic `portMappings`/`hostPort` noise from AWS API defaults vs. the module's config. Confirmed this drift was pre-existing and unrelated to the instance-class change by `git stash`-ing the edit and re-planning against the original committed `main.tf`: the same ECS drift showed up there too. Used `terraform plan -target=module.litellm.aws_rds_cluster_instance.writer -target=module.litellm.aws_rds_cluster_instance.reader` to get a plan scoped to just the DB resize, isolated from that unrelated drift.

User ran a full (unscoped) `terraform apply` directly rather than the scoped plan. It reported `Apply complete! Resources: 2 added, 4 changed, 2 destroyed` (the 2/2 being the ECS task-def replacement, the 4 being those two services plus the two RDS instances) and looked clean. But a follow-up `aws rds describe-db-instances` still showed both on `db.r6g.large`. Checked `PendingModifiedValues` directly:

```
aws rds describe-db-instances --db-instance-identifier diu-litellm-test-writer --query 'DBInstances[0].{class:DBInstanceClass,status:DBInstanceStatus,pending:PendingModifiedValues}'
```

Both instances had `PendingModifiedValues.DBInstanceClass: "db.t3.medium"` queued, unapplied, despite `apply_immediately = true` being set on the cluster. `aws rds describe-events` showed **no** "Applying modification to database instance class" event this time, unlike the earlier successful `db.t4g.large` resize (which did fire that event and took ~6 minutes end to end) — AWS had silently deferred the change instead of erroring outright, a different failure mode for what looks like the same underlying capacity constraint.

Confirmed current writer/reader role assignment before intervening (roles had been swapped since the earlier forced-resize failover in step 28 — the identifiers don't necessarily match the live role):

```
aws rds describe-db-clusters --db-cluster-identifier diu-litellm-test --query 'DBClusters[0].DBClusterMembers[].{id:DBInstanceIdentifier,isWriter:IsClusterWriter}'
```

`diu-litellm-test-reader` was the live writer, `diu-litellm-test-writer` the live reader. Forced a reboot on the lower-risk reader-role instance to try to push the pending change through: `aws rds reboot-db-instance --db-instance-identifier diu-litellm-test-writer`. The reboot itself completed (confirmed via `DB instance shutdown` / `DB instance restarted` events), but `PendingModifiedValues` still showed `db.t3.medium` unapplied afterward, with no capacity-error event fired either. **Conclusion: `db.t3.medium` was also capacity-blocked in this AZ at this time** — two separate burstable hardware families both blocked simultaneously.

**31. Decision: abandon Aurora entirely for this stack, not just the instance class**

User's framing: "5 people is the maximum for our testing purposes," not a production workload. Re-examined Aurora's actual cost floor rather than continuing to chase capacity:

- Aurora's burstable classes don't go below `.medium` for Postgres, and non-burstable classes don't go below `.large` — there's no smaller size to fall back to even if capacity were available
- The module (`rds.tf`) always provisions a writer **and** a reader together whenever `create_database = true`; there's no toggle to run writer-only
- None of this scale is warranted for 5 users with no HA/read-scaling requirement

Decided to move off Aurora entirely to a single standard (non-Aurora) RDS PostgreSQL instance, using the module's existing bring-your-own-database branch (`create_database = false` + `database_url`) — already a first-class supported path per the module's own comments in `ecs.tf` ("An existing database instead arrives as a DATABASE_URL secret ... which run.py and the proxy both take as-is"), not a workaround. Trade-off accepted: giving up the module's managed Aurora IAM-token auth flow in exchange for a much lower cost floor, true micro/small instance sizes, and a standard-RDS capacity pool that's typically much deeper than Aurora's.

**32. Full teardown rather than keep patching accumulated stuck state**

Rather than keep untangling the pending `t3.medium` resize and the swapped writer/reader roles on top of a stack that was about to be re-architected anyway, ran `terraform destroy` on the whole thing and rebuilt clean.

Confirmed the account was actually clean afterward rather than assuming the destroy caught everything:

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

The one leftover was a final Aurora cluster snapshot, taken automatically during the destroy since `skip_final_snapshot` defaults to `false` in `terraform.tfvars`. Deleted it on request: `aws rds delete-db-cluster-snapshot --db-cluster-snapshot-identifier diu-litellm-test-final-77be585a`, confirmed gone with a follow-up `describe-db-cluster-snapshots`. Genuinely clean slate before rebuilding.

**33. Implemented the standalone-Postgres architecture**

Added a `private_subnet_ids` output to the shared module (`terraform/litellm/aws/outputs.tf`) and re-exported it from the example root (`examples/default/outputs.tf`) — needed to place the new DB in the same private subnets as everything else without hardcoding subnet IDs or duplicating a VPC/subnet lookup. Mirrors the existing `task_security_group_id` output, which follows the same "expose what a BYO resource needs to attach" pattern.

In `examples/default/main.tf`:

- Module block: `create_database = false`, `database_url = local.app_database_url`, replacing the previous `db_engine_version`/`db_instance_class` Aurora overrides (removed entirely — dead once Aurora isn't in use)
- `random_password.app_db`: 32 chars, `special = false`, mirroring the module's own convention for `master_key`/`db_master_password` — special characters would need URL-encoding inside the connection string, alnum-only sidesteps that
- `aws_db_subnet_group.app`, using `module.litellm.private_subnet_ids`
- `aws_security_group.app_db`: ingress-only, Postgres/5432 from `module.litellm.task_security_group_id`, no egress block — mirrors the module's own `aws_security_group.rds` pattern exactly
- `aws_db_instance.app`: `engine = "postgres"`, `engine_version = "16"` (major version only, deliberately, to avoid the exact same "this specific patch version isn't offered in eu-central-1" problem hit with Aurora's `16.4` default), `instance_class = "db.t4g.small"`, 20 GB gp3, `storage_encrypted = true`, `db_name = "litellm"`, `username = "litellm_app"`, single-AZ, 1-day backup retention, `apply_immediately = true`, `skip_final_snapshot = var.skip_final_snapshot` (reusing the existing var), `deletion_protection = false`
- `aws_secretsmanager_secret.app_db_credentials` + version: break-glass credential storage, same JSON shape (`username`/`password`/`host`/`port`/`dbname`) as the module's own `db_master_password` secret
- `local.app_database_url`: composes the plain `postgresql://user:pass@host:port/db` string fed into the module's `database_url` input

Verified before applying, by reading `bootstrap.tf`, `migrations.tf`, and `iam.tf`, that the whole Aurora-specific IAM-auth bootstrap path (`aws_iam_policy.rds_iam_connect`, `terraform_data.bootstrap_db`, the "create the IAM-authed app user" SQL step) is cleanly and entirely gated on `var.create_database`, so none of it gets created when `false` — no leftover cruft. Also confirmed `terraform_data.migration` already has the right `depends_on` ordering for a fast-provisioning bring-your-own database: its own comment in `migrations.tf` explicitly anticipates this exact scenario ("A bring-your-own database has nothing slow in between, so without this the run-task below can fire against a valueless secret").

Updated `examples/default/outputs.tf` to match: `aurora_writer_endpoint`/`aurora_reader_endpoint` → `app_db_endpoint`; `db_master_password_secret_arn`/`db_bootstrap_sql` → `app_db_credentials_secret_arn` (no bootstrap SQL needed anymore — the new instance creates its app user and database directly at creation time, skipping Aurora's separate master-user-then-grant dance entirely).

`terraform fmt` and `terraform validate` both pass.

**34. Right-sized Redis and Fargate at the same time**

While the stack was already being rebuilt from scratch, folded in two more overrides on the module block:

- `redis_num_replicas = 0` — single-node Redis, no Multi-AZ/automatic failover (module default is `1`, which forces `multi_az_enabled` on). No functional difference for 5 users; ElastiCache still auto-replaces a failed node, just without instant failover.
- `gateway_cpu = 512`, `gateway_memory = 2048` (down from the module defaults of 1024/4096) — gateway has an autoscaling safety net (`gateway_autoscaling_enabled = true` by default) if CPU-bound load ever exceeds this
- `backend_cpu = 512`, **`backend_memory = 4096`** (kept at the module default, not halved) — `ecs.tf` documents the backend's `proxy_server` import chain alone needing >1 GiB; the ~$7/mo difference between 2048 and 4096 wasn't worth risking an OOM-kill crash loop to save, given a hard Fargate memory limit fails a task outright rather than gracefully degrading
- UI left untouched (256 CPU / 512 MB) — already at Fargate's practical floor (smallest valid CPU value, smallest valid memory step for that CPU)

`terraform fmt` and `terraform validate` both pass.

**35. Clean rebuild from empty state**

`terraform plan` against the now-empty state came back clean: **87 to add, 0 to change, 0 to destroy** — a full fresh build (own VPC, subnets, NAT, ALB, ECS cluster/services, the new standalone RDS instance, single-node Redis, S3, secrets, IAM, plus the new `aws_db_instance.app` resources).

User ran `terraform apply`. Completed successfully: `Apply complete! Resources: 87 added, 0 changed, 0 destroyed`. The standalone Postgres instance took 6m6s to create (normal for RDS). Because `terraform_data.migration` is a blocking `local-exec` provisioner, the apply completing at all confirms `prisma migrate deploy` succeeded against the new plain-Postgres `DATABASE_URL` on the very first attempt — no capacity issues anywhere in the process this time, unlike every earlier Aurora attempt.

**36. End-to-end verification against the rebuilt stack**

Retrieved the new master key from Secrets Manager (arn ending `-oYTdRj`) and logged into the Admin UI at the new ALB URL. Checked ECS service status right after apply — gateway and backend briefly showed `0 running / 1 pending` each (normal Fargate cold-start: image pull, container start, health check), settled to fully healthy within about a minute (`gateway 2/2`, `backend 1/1`, `ui 1/1`, all deployments `COMPLETED`).

Sent real chat completions through the UI's own Test Key / Playground page against `bedrock/eu.anthropic.claude-sonnet-4-6` — got correct, coherent responses (including correctly identifying itself as Claude when asked) with real latency/token stats (TTFT ~1.6-1.8s, total latency ~1.8-1.9s, matching real Bedrock round-trip behavior, not a mock). Re-checked `aws ecs describe-services` / `list-tasks` after this real traffic: all three services still at `running = desired`, deployments `COMPLETED`, and only a single backend task ARN existed the entire time (no restarts, no OOM-kills) — confirms the reduced backend sizing (0.5 vCPU / 4 GiB) held up fine under actual use, not just at idle.

**37. New cost picture**

| Component | Before (steps 1-28 architecture) | After (steps 29-36 rebuild) |
|---|---|---|
| Database | Aurora `db.r6g.large` × 2 (writer + reader) — ~$457/mo | Standalone `db.t4g.small` × 1, no reader — ~$24/mo |
| Redis | `cache.t4g.small` × 2, Multi-AZ — ~$55/mo | `cache.t4g.small` × 1, single node — ~$27/mo |
| Fargate | Gateway 1 vCPU/4 GiB + Backend 1 vCPU/4 GiB + UI 0.25 vCPU/0.5 GiB — ~$90/mo | Gateway 0.5 vCPU/2 GiB + Backend 0.5 vCPU/4 GiB + UI unchanged — ~$67/mo |
| ALB | ~$20-25/mo | unchanged — already near a fixed floor for an internet-facing ALB |
| NAT Gateway | ~$40/mo | unchanged — already a single zonal gateway, not one per AZ |
| Storage/backups/misc | ~$15-40/mo (Aurora's separate per-IO billing across two instances, 7-day retention) | ~$3-6/mo (one small gp3 volume, 1-day retention) |
| **Total** | **~$680-710/mo** | **~roughly $180-195/mo** |

Roughly a 73% cut in monthly infrastructure cost, driven mostly by dropping Aurora for a single small standard RDS instance appropriately sized for a 5-person test workload, with Redis and Fargate right-sizing contributing the rest. Does not include actual Bedrock token usage, which is separate and traffic-linear.

**Gotchas hit along the way, worth remembering for next time:**
- `describe-events` (RDS-specific), not CloudTrail, is the right tool for diagnosing an async RDS provisioning failure — CloudTrail only records the API call's immediate acceptance, not what happens during the provisioning that follows
- A `ModifyDBInstance` call can report success and still leave the change sitting in `PendingModifiedValues` unapplied, with `apply_immediately = true` set and no error surfaced at all — check `PendingModifiedValues` directly rather than trusting Terraform's "Modifications complete" message
- Aurora doesn't guarantee `-writer`/`-reader` identifiers match the live cluster role after a failover; check `DBClusterMembers[].IsClusterWriter` before assuming which physical instance is which
- PowerShell doesn't support bash's `\` line continuation (it parses as a unary minus operator and fails) — a multi-line command from a bash-flavored source needs to go on one line or use PowerShell's backtick continuation instead

**38. Added Haiku 5.5, GPT-6.1 Sol and the EU Nova models**

Requested: AWS Strands Decider 2B, GPT 6.1, Haiku 5.5, GPT Sol 6.1 and the Nova models. Listed what Bedrock actually offers with `aws bedrock list-inference-profiles` and `aws bedrock list-foundation-models` (profile `930853316446`, `eu-central-1`) instead of guessing IDs. Results:

| Requested | Added as `model_name` | Bedrock ID |
|---|---|---|
| Haiku 5.5 | `claude-haiku-5-5` | `eu.anthropic.claude-haiku-5-5` |
| GPT Sol 6.1 (and "GPT 6.1") | `gpt-6.1-sol-global-internal` | `global.openai.gpt-6.1-sol` |
| Nova | `nova-2-lite`, `nova-pro`, `nova-lite`, `nova-micro` | `eu.amazon.nova-2-lite-v1:0`, `eu.amazon.nova-pro-v1:0`, `eu.amazon.nova-lite-v1:0`, `eu.amazon.nova-micro-v1:0` |
| AWS Strands Decider 2B | not added | not offered in `eu-central-1`, `us-east-1`, `us-west-2`, `eu-west-1` or `eu-north-1` |

There is no plain "GPT 6.1" on Bedrock, only GPT-6.1 Sol, so both requests map to the Sol entry. GPT-6.1 Sol is only offered as a `global.*` profile, so it sits in the `internal-testing-non-eu` access group like the other GPT entries. Strands is AWS's agent SDK rather than a Bedrock model, so the Strands Decider request is parked until someone supplies a model ID or link

Haiku 5.5 and GPT-6.1 Sol were already covered by the existing `eu.anthropic.*` and `global.openai.*` IAM grants. Nova needed two new resources in the `bedrock_invoke` policy in `examples/default/main.tf`: `inference-profile/eu.amazon.nova-*` and `foundation-model/amazon.nova-*`

**39. Config edits now roll the ECS services in a single apply**

While planning step 38, the plan updated the `proxy_config` S3 object but left both ECS task definitions untouched. The task definition carried `LITELLM_PROXY_CONFIG_S3_ETAG`, and the AWS provider doesn't mark an S3 object's `etag` as unknown when its content changes. So at plan time the task definition still saw the old etag, the apply uploaded the new config without restarting anything, and the running tasks kept the old model list. Only a second apply would pick up the new etag and roll the services. This is also why step 30 saw the etag show up as "drift" one apply late

Fix in `ecs.tf`: the env var is now `LITELLM_PROXY_CONFIG_SHA256 = sha256(aws_s3_object.proxy_config[0].content)`. The content is known at plan time, so a config edit shows up in the same plan as a task-def replacement plus an in-place update of both services. Referencing the S3 object still makes the task definition wait for the upload. After the change, the plan for step 38 came back as `2 to add, 5 to change, 2 to destroy` (two new task-def revisions, both services, the S3 object, the IAM policy and the Route 53 record)

New gotcha for the list: a computed attribute like `etag` can't be used to trigger a redeploy on content changes, because it only gets its new value after the apply. Hash the input instead

