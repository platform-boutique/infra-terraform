# The worker nodes (one managed node group per pool) and the add-ons that need them. This module is applied after Cilium (see modules/eks-cluster).

data "aws_partition" "current" {}

# --- Pools and their labels ---------------------------------------------------------------------------------------------------
# One managed node group per pool (prod, nonprod, platform), INFRA-PLAN 5.2 and I-27. Every node carries
#   - the label node-restriction.kubernetes.io/pool=<pool>: what workloads select on (a kubelet cannot change a label under that prefix),
#   - the label platform.demo/pool=<pool>: a readable copy for people and dashboards,
#   - the taint node-restriction.kubernetes.io/pool=<pool>:NoSchedule: a label alone does not keep other pods away. Kyverno (Helm
#     repository) puts the matching nodeSelector and toleration on every tenant pod and rejects any other toleration.
# Karpenter's extra nodes get the same labels and taint from their NodePools.
locals {
  pool_label_key          = "node-restriction.kubernetes.io/pool"
  pool_readable_label_key = "platform.demo/pool"
  cilium_startup_taint    = "node.cilium.io/agent-not-ready"

  # CoreDNS and the EBS CSI controller run on the platform pool, so they need its selector and toleration.
  platform_selector   = { (local.pool_label_key) = "platform" }
  platform_toleration = [{ key = local.pool_label_key, operator = "Equal", value = "platform", effect = "NoSchedule" }]
}

# A security group per pool (INFRA-PLAN MT-9). It has no rules of its own: the nodes keep the cluster's node security group (nodes
# allow each other, the control plane and the ALB reach them), and this one only says "this node is in pool X". The databases and the
# caches admit the pool's group, so prod's RDS and Redis only answer prod nodes. Karpenter's nodes of a pool get the same group
# (EC2NodeClass selects it by the tag platform.demo/pool).
resource "aws_security_group" "pool" {
  #checkov:skip=CKV2_AWS_5:Attached to the nodes through the managed node group's launch template (vpc_security_group_ids of module.node_group), which Checkov cannot follow into the community module.
  for_each = var.node_pools

  name_prefix = "${var.cluster_name}-pool-${each.key}-"
  description = "Nodes of the ${each.key} pool (identity only, no rules)"
  vpc_id      = var.vpc_id

  tags = merge(var.tags, {
    Name                            = "${var.cluster_name}-pool-${each.key}"
    (local.pool_readable_label_key) = each.key
  })

  lifecycle {
    create_before_destroy = true
  }
}

# --- Managed node groups -----------------------------------------------------------------------------------------------------
module "node_group" {
  source  = "terraform-aws-modules/eks/aws//modules/eks-managed-node-group"
  version = "21.29.0"

  for_each = var.node_pools

  name               = each.key
  cluster_name       = var.cluster_name
  kubernetes_version = var.kubernetes_version

  cluster_endpoint     = var.cluster_endpoint
  cluster_auth_base64  = var.cluster_certificate_authority_data
  cluster_service_cidr = var.cluster_service_cidr

  # The pool's subnets (zones). A group balances itself over them: check the layout after the first deploy (INFRA-PLAN 5.2, I-14).
  subnet_ids = each.value.subnet_ids

  # The nodes use the cluster's node security group and the pool's own; the group makes none of its own.
  create_security_group  = false
  vpc_security_group_ids = [var.node_security_group_id, aws_security_group.pool[each.key].id]

  ami_type       = "AL2023_x86_64_STANDARD"
  capacity_type  = var.capacity_type
  instance_types = each.value.instance_types

  min_size     = each.value.size
  max_size     = each.value.size + 2
  desired_size = each.value.size

  block_device_mappings = {
    xvda = {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = var.disk_size_gib
        volume_type           = "gp3"
        encrypted             = true
        delete_on_termination = true
      }
    }
  }

  labels = {
    (local.pool_label_key)          = each.key
    (local.pool_readable_label_key) = each.key
  }

  taints = {
    pool = {
      key    = local.pool_label_key
      value  = each.key
      effect = "NO_SCHEDULE"
    }
    # Startup taint: Cilium's agent removes it when it is ready on the node, so no pod starts before the pod network works (the same
    # taint is on Karpenter's nodes). NoExecute keeps out pods that do not tolerate it.
    cilium = {
      key    = local.cilium_startup_taint
      value  = "true"
      effect = "NO_EXECUTE"
    }
  }

  update_config = {
    max_unavailable = 1
  }

  # IMDSv2 only, and one network hop: a pod (which is one hop further away than the node's own processes) cannot reach the instance
  # metadata service, so it cannot read the node role's credentials. Pods that need AWS use IRSA (the EBS CSI driver below, the
  # External Secrets role, Karpenter, the Load Balancer Controller); Cilium and the gateways run in the host network and are not
  # affected. Pods that need the region or the VPC id from the metadata service (the Load Balancer Controller) get them as settings
  # (INFRA-PLAN I-04). These are also the module's defaults, written down so that nothing changes them silently. (The EBS CSI driver may
  # log that it falls back from IMDS to the Kubernetes API for the node's zone and instance ID: it still works, see docs/architecture.md.)
  metadata_options = {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # No VPC CNI on this cluster, so no CNI policy. Session Manager gives a shell on a node without SSH keys or open ports.
  iam_role_attach_cni_policy = false
  iam_role_additional_policies = {
    ssm = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  tags = var.tags
}

# With access entries (no aws-auth ConfigMap) the node role has to be registered explicitly, or its nodes cannot join.
resource "aws_eks_access_entry" "nodes" {
  for_each = var.node_pools

  cluster_name  = var.cluster_name
  principal_arn = module.node_group[each.key].iam_role_arn
  type          = "EC2_LINUX"
}

# --- Add-ons that need nodes ------------------------------------------------------------------------------------------------
resource "aws_eks_addon" "coredns" {
  cluster_name = var.cluster_name
  addon_name   = "coredns"

  # CoreDNS runs on the platform pool (INFRA-PLAN C9): the pool's taint needs a toleration. It must not tolerate the Cilium startup
  # taint: it cannot work before the pod network does.
  configuration_values = jsonencode({
    nodeSelector = local.platform_selector
    tolerations  = local.platform_toleration
  })

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [module.node_group]
}

# The EBS CSI driver provides PersistentVolumes (Postgres, Mimir, Loki, Grafana ...). Its controller assumes this role through the
# cluster's OIDC provider (IRSA).
data "aws_iam_policy_document" "ebs_csi_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:sub"
      values   = ["system:serviceaccount:kube-system:ebs-csi-controller-sa"]
    }

    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ebs_csi" {
  name               = "${var.cluster_name}-ebs-csi"
  assume_role_policy = data.aws_iam_policy_document.ebs_csi_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name             = var.cluster_name
  addon_name               = "aws-ebs-csi-driver"
  service_account_role_arn = aws_iam_role.ebs_csi.arn

  # The controller runs on the platform pool (INFRA-PLAN C9). The node plugin is a DaemonSet that must run on every node, whatever its
  # taints (it mounts the volumes of every pool).
  configuration_values = jsonencode({
    controller = {
      nodeSelector = local.platform_selector
      tolerations  = local.platform_toleration
    }
    node = {
      tolerateAllTaints = true
    }
  })

  # Volumes the driver creates for PersistentVolumeClaims are not Terraform resources. The driver tags every one of them with
  # ebs.csi.aws.com/cluster=true, which is how what a destroyed cluster leaves behind can be found (docs/operations.md).

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [module.node_group, aws_iam_role_policy_attachment.ebs_csi]
}
