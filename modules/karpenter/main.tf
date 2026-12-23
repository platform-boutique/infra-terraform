# The AWS side of Karpenter (INFRA-PLAN 5.2, NP-6): what the controller and the nodes it creates need. The controller itself, the NodePools
# and the EC2NodeClass are installed through Git (platform-demo-helm). Karpenter only adds capacity beyond the fixed managed node groups,
# on the platform nodes; its nodes carry the same pool labels and taints.
#
#   - an IAM role for the controller, assumed through IRSA by exactly one service account (as every other role of this stack; no Pod
#     Identity agent is needed),
#   - an IAM role for the nodes it launches, and its EKS access entry (without the entry those nodes cannot join),
#   - an SQS queue and EventBridge rules for Spot interruption, rebalance, health and instance state events, so Karpenter drains a node
#     before AWS takes it,
#   - the discovery tag karpenter.sh/discovery=<cluster> on the node security group (the private subnets are tagged by modules/network).
#
# Instances Karpenter launches are not Terraform resources: scripts/destroy-prepare.sh removes them before the destroy.

data "aws_partition" "current" {}

data "aws_iam_policy_document" "controller_irsa" {
  statement {
    sid     = "IRSA"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:sub"
      values   = ["system:serviceaccount:${replace(var.service_account, "/", ":")}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

# The community module's role is built for Pod Identity; it keeps that (harmless: it needs an association that only an administrator can
# create) and the statement above adds IRSA.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.29.0"

  cluster_name = var.cluster_name

  # Controller role (IRSA).
  create_pod_identity_association         = false
  iam_role_name                           = "${var.cluster_name}-karpenter-controller"
  iam_role_use_name_prefix                = false
  iam_policy_name                         = "${var.cluster_name}-karpenter-controller"
  iam_policy_use_name_prefix              = false
  iam_role_source_assume_policy_documents = [data.aws_iam_policy_document.controller_irsa.json]

  # Interruption queue and the rules that feed it.
  queue_name = "${var.cluster_name}-karpenter"

  # Node role and access entry (EC2_LINUX). No VPC CNI on this cluster, so no CNI policy; Session Manager as on the managed nodes.
  node_iam_role_name              = "${var.cluster_name}-karpenter-node"
  node_iam_role_use_name_prefix   = false
  node_iam_role_attach_cni_policy = false
  node_iam_role_additional_policies = {
    ssm = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  tags = var.tags
}

# EC2NodeClass finds the security group by this tag (the pool groups are found by platform.demo/pool, see modules/eks-nodes).
resource "aws_ec2_tag" "node_security_group_discovery" {
  resource_id = var.node_security_group_id
  key         = "karpenter.sh/discovery"
  value       = var.cluster_name
}
