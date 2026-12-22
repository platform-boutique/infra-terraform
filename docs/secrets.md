# Secrets in Parameter Store, and the database

What a person has to type once, and where it lives so that a rebuilt cluster does not ask again.

| Parameter (SecureString) | What | Needed by |
|---|---|---|
| `/platform-demo/github-oauth/client-id` | Client ID of the GitHub OAuth App | Dex (GitHub sign-in) |
| `/platform-demo/github-oauth/client-secret` | Client secret of that OAuth App | Dex |
| `/platform-demo/sso/argocd-client-secret`, `/platform-demo/sso/backstage-client-secret` | Random strings (`openssl rand -base64 32`) | Dex, shared with Argo CD and Backstage |
| `/platform-demo/backstage/auth-session-secret` | A random string | Backstage (sign-in session) |
| `/platform-demo/github/token` | A GitHub token that can read the organisation's repositories | Backstage (catalog discovery, releases view) |
| `/platform-demo/dockerhub/username`, `/platform-demo/dockerhub/token` | A read-only Docker Hub token | Kyverno (image signature verification), optional |

The random strings are typed too, once. The
database password is generated too, by RDS, and never passes through Terraform or the repositories ([the database](#the-database) below).

## Why by hand and not with Terraform

A `aws_ssm_parameter` resource puts the value into the Terraform state and into the plan output, and destroying the platform would delete
it. Created in the console, the value never touches Git or the state, and it survives every `terraform destroy`.

## Create a parameter (AWS console)

1. Systems Manager -> **Parameter Store** -> **Create parameter**. Region **us-east-1**.
2. **Name** the full path, for example `/platform-demo/github-oauth/client-secret`. **Tier**: Standard (free). **Type**: **SecureString**.
3. **KMS key source**: My current account, key `alias/aws/ssm` (the default, free).
4. **Value**: the secret. **Create parameter**. Repeat for each row.

## One role per tenant

`module.secrets_access` creates one IAM role per tenant, `<cluster>-external-secrets-<tenant>`, each allowed to read **only** its own paths
in Parameter Store (and to decrypt through Systems Manager):

| Tenant | Reads | Trusted service account |
|---|---|---|
| `dev`, `stage`, `prod` | `/platform-demo/<env>/*` | `external-secrets/external-secrets-<env>` |
| `platform` | the paths in `platform_parameter_paths` (`github-oauth`, `github`, `dockerhub`, `rds/backstage`, `sso`, `backstage` under `/platform-demo/`), and the RDS secret of Backstage | `external-secrets/external-secrets` |

A SecretStore of a tenant uses its tenant's service account, so a namespace that uses another tenant's store reads nothing of it (the
rule "a namespace uses only its tenant's store" is Kyverno's, in the Helm repository). The prefix and the environments are
`secrets_parameter_prefix` and `secret_environments` in `platform.auto.tfvars`; the roles' ARNs are `terraform output external_secrets_role_arns`.

The External Secrets Operator is installed through GitOps, but the **service accounts are created by Terraform**
(`modules/argocd-bootstrap`): `external-secrets/external-secrets`, annotated with the platform role (`terraform output external_secrets_role_arn`),
and `external-secrets/external-secrets-<env>` for dev, stage and prod, each with its tenant's role.
The role's ARN contains the AWS account id, which a public Git repository must never hold, so the operator's chart in Git runs with
`serviceAccount.create=false` and `serviceAccount.name=external-secrets`, in the namespace `external-secrets` (which Terraform also creates, with
Pod Security `baseline`). The operator turns the parameters into the Kubernetes Secrets the charts expect (`sso/dex-secrets`,
`backstage/backstage-secrets`).

The GitHub OAuth App's callback URL is the HTTPS address Dex is served on: **`https://dex.platform-demo.click/callback`** (see [the ALB and the Gateway](alb-and-gateway.md)).

## The database

Backstage's PostgreSQL is a Multi-AZ RDS instance that Terraform creates and destroys with the platform ([Architecture](architecture.md#database)).
Its connection details reach the cluster in two parts, so that nothing in the repositories has to know the generated host name and no password is ever in the state:

| What | Where | Type | Written by |
|---|---|---|---|
| host (the address only, no port) | `/platform-demo/rds/backstage/host` | Parameter Store, **String** | Terraform |
| port | `/platform-demo/rds/backstage/port` | String | Terraform |
| database name | `/platform-demo/rds/backstage/database` | String | Terraform |
| user name | `/platform-demo/rds/backstage/username` | String | Terraform |
| **password** | Secrets Manager secret `rds!db-...` (JSON keys `username` and `password`); its ARN is `terraform output database_secret_arn` | Secrets Manager, encrypted with the database's KMS key | **RDS** (`manage_master_user_password`) |

The first four are plain `aws_ssm_parameter` resources of type String under `<secrets_parameter_prefix>/rds/backstage` (the prefix is
`secrets_parameter_prefix` in `platform.auto.tfvars`). They are not secret, so having them in the state does no harm, and unlike the typed
SecureString parameters above they are removed with the platform and written again by the next one. The password exists only in Secrets
Manager.

**What the platform's External Secrets role may read.** `module.secrets_access` adds, besides its Parameter Store paths, exactly two things, both
read-only: `secretsmanager:GetSecretValue` and `DescribeSecret` on **that one secret's ARN** (no wildcard, no listing of other secrets), and `kms:Decrypt` on the
database's KMS key, only when the request comes through Secrets Manager (`kms:ViaService`). The role's ARN is unchanged
(`terraform output external_secrets_role_arn`). In the Helm repository an `ExternalSecret` reads the four parameters (`ssm`) and the secret
(`secretsmanager`, `remoteRef.key` = the ARN from `terraform output database_secret_arn`, `property: password`).

**The password rotates.** RDS rotates a managed master password by itself, every 7 days, and keeps the same secret ARN with a new version. A
consumer that read the password once would break a week later, so the consumer has to pick it up again: External Secrets refreshes the
Kubernetes Secret on its `refreshInterval`, and a Reloader restarts the pods that mount it (both are set up in the Helm repository). Connections already open
keep working until they end; only new connections need the new password.

**Production.** The ephemeral environment destroys the database without a snapshot and without protection. A production environment sets, in its tfvars,
`database_deletion_protection = true` and `database_skip_final_snapshot = false`; the database then refuses `terraform destroy` until protection is
switched off in a separate, reviewed change. Cross-region replicas, Performance Insights and enhanced monitoring are left out of this test environment on purpose (inline
`#checkov:skip` with the reason, next to `aws_db_instance`).

**The pipeline's plan role** may not read Parameter Store values (it is read-only and any branch can run a plan), except the
`/platform-demo/rds/*` parameters, which hold no secret and which Terraform has to refresh. That exception is in `stacks/bootstrap`
(`github-oidc.tf`) and takes effect when `scripts/bootstrap.sh` is run again. The Secrets Manager values stay denied.

## The database password is found by name

RDS keeps the master password in a Secrets Manager secret named `rds!db-<random id>`, and the id changes every time the database is built, so it cannot be written down in Git. The External Secrets Operator therefore **finds** the secret by that name pattern (an ExternalSecret with `dataFrom.find`, in the Helm repository's `external-secrets-config`). This needs `secretsmanager:ListSecrets` (names only; it cannot be limited to a resource); reading a value stays limited to the exact ARN of the database's secret, and decrypting to its own KMS key.

## Sending e-mail (SES)

`stacks/foundation` creates the SES **domain identity** for `platform-demo.click` with Easy DKIM: the three DKIM CNAME records are written into the
hosted zone, so the identity verifies itself. It outlives the platform. SES starts in the **sandbox** (verified recipients only, 200 mails a day,
1 a second); recipient addresses are verified by hand in the console, and production access is a request to AWS.

email-service sends from prod only. `stacks/platform` creates the role `<cluster>-email-service` (`modules/irsa-role`): it allows `ses:SendEmail` and
`ses:SendRawEmail` on the domain identity's ARN and nothing else, and only the service account `email_service_account` (`prod-email-service/email-service`)
may assume it. The prod service account needs the annotation `eks.amazonaws.com/role-arn` with `terraform output email_service_role_arn`.
