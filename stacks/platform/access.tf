# ==================================================================================================================================
# Kubernetes sign-in for the access roles (INFRA-PLAN 5.3.1, MT-7): one IAM role each for developer, operator and viewer
# ==================================================================================================================================
# A role has no AWS permission: it is only an identity to sign in with. Its EKS access entry (module.eks_cluster) carries the Kubernetes
# group that chart cluster-bootstrap of the Helm repository binds, and no EKS access policy, so those role bindings are all it may do.
# Only the IAM users of admin_user_names may assume one. platform-admin needs none: those users are cluster-admin as themselves.
# How to sign in: docs/operations.md.

data "aws_iam_policy_document" "cluster_access_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = [for n in var.admin_user_names : "${local.iam_arn_base}:user/${n}"]
    }
  }
}

resource "aws_iam_role" "cluster_access" {
  for_each = toset(["developer", "operator", "viewer"])

  name               = "${var.name}-${each.key}"
  description        = "Sign-in to the cluster as ${each.key} (EKS access entry); no AWS permissions"
  assume_role_policy = data.aws_iam_policy_document.cluster_access_trust.json
  tags               = local.tags
}
