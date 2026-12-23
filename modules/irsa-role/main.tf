# An IAM role for pods (IAM roles for service accounts): only the listed Kubernetes service accounts of this cluster may assume it, and it
# has one policy. The service account carries the role's ARN as eks.amazonaws.com/role-arn; the ARN holds the AWS account id, so it is
# set from Terraform's output and not written into Git.

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:sub"
      values   = [for sa in var.service_accounts : "system:serviceaccount:${replace(sa, "/", ":")}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = var.name
  description        = var.description
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "this" {
  name   = var.policy_name
  role   = aws_iam_role.this.id
  policy = var.policy_json
}
