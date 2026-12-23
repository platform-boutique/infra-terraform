# Read-only access for the External Secrets Operator to the platform's secrets in Systems Manager Parameter Store: one IAM role per
# tenant (INFRA-PLAN MT-8), each limited to its own paths. A tenant is dev, stage, prod or the platform.
#
# The secrets that cannot be generated (the GitHub OAuth App's client ID and secret, a GitHub token, a Docker Hub token, the databases'
# and Kafka users' passwords) are typed into the AWS console ONCE as SecureString parameters. They are not Terraform resources on
# purpose: their values would end up in the state, and a destroyed platform would destroy them. The operator copies them into Kubernetes
# Secrets on every new cluster, through the SecretStore of the tenant that owns the namespace.
#
# Besides that, a role can read named Secrets Manager secrets that Terraform-made resources keep by themselves (secret_arns, with the keys
# that encrypt them in secret_kms_key_arns): the RDS master user secret of each database (modules/database) and the password secret of
# each cache (modules/valkey), each for the tenant that owns it. Read-only, exact ARNs.

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  parameter_arn_base = "arn:${data.aws_partition.current.partition}:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter"
}

data "aws_iam_policy_document" "assume" {
  for_each = var.tenants

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:sub"
      values   = ["system:serviceaccount:${replace(each.value.service_account, "/", ":")}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "read_secrets" {
  for_each = var.tenants

  statement {
    sid = "ReadTenantParameters"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
    ]
    resources = flatten([
      for path in each.value.parameter_paths : [
        "${local.parameter_arn_base}${path}",
        "${local.parameter_arn_base}${path}/*",
      ]
    ])
  }

  # Decrypting a SecureString: only through Systems Manager, so the role cannot use any key for anything else.
  statement {
    sid       = "DecryptThroughSsmOnly"
    actions   = ["kms:Decrypt"]
    resources = ["arn:${data.aws_partition.current.partition}:kms:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${data.aws_region.current.region}.amazonaws.com"]
    }
  }

  # Secrets Manager secrets of Terraform-made resources (a database's master user, a cache's user): read-only, on the exact ARNs.
  # Reading is limited to those ARNs, so the role cannot read any other secret.
  dynamic "statement" {
    for_each = length(each.value.secret_arns) > 0 ? [1] : []

    content {
      sid = "ReadNamedSecrets"
      actions = [
        "secretsmanager:GetSecretValue",
        "secretsmanager:DescribeSecret",
      ]
      resources = each.value.secret_arns
    }
  }

  # The RDS secret is named `rds!db-<random id>` and the id changes with every new database, so the External Secrets Operator FINDS it by
  # name or tag (ListSecrets) instead of having the id written into Git. ListSecrets cannot be limited to a resource; it returns names, not values.
  dynamic "statement" {
    for_each = length(each.value.secret_arns) > 0 ? [1] : []

    content {
      sid       = "FindNamedSecrets"
      actions   = ["secretsmanager:ListSecrets"]
      resources = ["*"]
    }
  }

  # Those secrets are encrypted with customer-managed keys: decrypt with exactly those keys, and only through Secrets Manager.
  dynamic "statement" {
    for_each = length(each.value.secret_kms_key_arns) > 0 ? [1] : []

    content {
      sid       = "DecryptNamedSecretsThroughSecretsManagerOnly"
      actions   = ["kms:Decrypt"]
      resources = each.value.secret_kms_key_arns

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["secretsmanager.${data.aws_region.current.region}.amazonaws.com"]
      }
    }
  }
}

resource "aws_iam_role" "tenant" {
  for_each = var.tenants

  name               = "${var.name}-external-secrets-${each.key}"
  description        = "External Secrets Operator, tenant ${each.key}: reads only its own Parameter Store paths"
  assume_role_policy = data.aws_iam_policy_document.assume[each.key].json
  tags               = var.tags
}

resource "aws_iam_role_policy" "read_secrets" {
  for_each = var.tenants

  name   = "read-${each.key}-parameters"
  role   = aws_iam_role.tenant[each.key].id
  policy = data.aws_iam_policy_document.read_secrets[each.key].json
}
