# The worker nodes (one managed node group per pool) and the add-ons that need them. This module is applied after Cilium (see modules/eks-cluster).

data "aws_partition" "current" {}

# --- Pools and their labels ---------------------------------------------------------------------------------------------------
# One managed node group per pool (prod, nonprod, platform), INFRA-PLAN 5.2. The one pool key is platform.demo/pool (the owner dropped
# node-restriction.kubernetes.io/pool: the EKS managed node group API may reject keys under kubernetes.io/). Every node carries
#   - the label platform.demo/pool=<pool>: what workloads select on,
#   - the taint platform.demo/pool=<pool>:NoSchedule: a label alone does not keep other pods away. Kyverno (Helm repository) puts the
#     matching nodeSelector and toleration on every tenant pod and rejects any other toleration.
# Karpenter's extra nodes get the same label and taint from their NodePools.
#
# Two startup taints keep pods off a new node until it is ready for them (also on Karpenter's nodes). EKS puts them on a node when it
# joins and does not add them back after their owner has removed them.
#   - node.cilium.io/agent-not-ready (NoExecute): removed by the Cilium agent once the pod network works.
#   - cni.istio.io/not-ready (NoSchedule): removed by istiod once the Istio CNI agent is ready, so that pods are captured by the mesh
#     (I-13). Istio comes through Argo CD, so whatever has to run before it tolerates the taint: the Cilium operator, CoreDNS, the EBS CSI
#     driver and Argo CD here, and in the Helm repository everything Argo CD syncs before Istio.
locals {
  pool_label_key       = "platform.demo/pool"
  cilium_startup_taint = "node.cilium.io/agent-not-ready"
  istio_startup_taint  = "cni.istio.io/not-ready"

  # CoreDNS and the EBS CSI controller run on the platform pool, so they need its selector and toleration, and they start before Istio.
  platform_selector = { (local.pool_label_key) = "platform" }
  platform_tolerations = [
    { key = local.pool_label_key, operator = "Equal", value = "platform", effect = "NoSchedule" },
    { key = local.istio_startup_taint, operator = "Exists", effect = "NoSchedule" },
  ]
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
    Name                   = "${var.cluster_name}-pool-${each.key}"
    (local.pool_label_key) = each.key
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

  ami_type = "AL2023_x86_64_STANDARD"
  # The module would otherwise read the newest AMI version from a public AWS parameter while planning, which the read-only plan role
  # may not read. Without it a new node group gets the newest AMI anyway, and the platform is rebuilt every session.
  use_latest_ami_release_version = false
  capacity_type                  = var.capacity_type
  instance_types                 = each.value.instance_types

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

  # platform.demo/cni names the CNI's release. Nodes are not Ready without the CNI, and this reference makes the node group, and only it,
  # wait for it: a depends_on on the whole module postponed every lookup in it to the apply, which replaced the nodes' role attachments
  # (F-02).
  labels = {
    (local.pool_label_key) = each.key
    "platform.demo/cni"    = var.cni_release_id
  }

  taints = {
    pool = {
      key    = local.pool_label_key
      value  = each.key
      effect = "NO_SCHEDULE"
    }
    # The startup taints (see the top of this file).
    cilium = {
      key    = local.cilium_startup_taint
      value  = "true"
      effect = "NO_EXECUTE"
    }
    istio_cni = {
      key    = local.istio_startup_taint
      value  = "true"
      effect = "NO_SCHEDULE"
    }
  }

  update_config = {
    max_unavailable = 1
  }

  # IMDSv2 only, and one network hop: a pod (which is one hop further away than the node's own processes) cannot reach the instance
  # metadata service, so it cannot read the node role's credentials. Pods that need AWS use IRSA (the EBS CSI driver below, the
  # External Secrets role, Karpenter, the Load Balancer Controller); Cilium runs in the host network and is not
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

# No access entry for the node roles here: EKS creates one itself for every managed node group (a second one is refused, HTTP 409).

# --- Add-ons that need nodes ------------------------------------------------------------------------------------------------
resource "aws_eks_addon" "coredns" {
  cluster_name = var.cluster_name
  addon_name   = "coredns"

  # CoreDNS runs on the platform pool (INFRA-PLAN C9). It tolerates the Istio startup taint (Argo CD needs DNS to install Istio), but
  # not the Cilium one: it cannot work before the pod network does.
  configuration_values = jsonencode({
    nodeSelector = local.platform_selector
    tolerations  = local.platform_tolerations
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

  # The controller runs on the platform pool (INFRA-PLAN C9) and may start before Istio. The node plugin is a DaemonSet that must run on every node, whatever its
  # taints (it mounts the volumes of every pool).
  configuration_values = jsonencode({
    controller = {
      nodeSelector = local.platform_selector
      tolerations  = local.platform_tolerations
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
