data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  tags = {
    Project   = "platform-demo"
    ManagedBy = "terraform"
    Stack     = "platform"
  }

  iam_arn_base = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}"

  # Who gets into the cluster besides its creator, by a label that names them.
  admin_principal_arns = merge(
    { for n in var.admin_role_names : "role-${n}" => "${local.iam_arn_base}:role/${n}" },
    { for n in var.admin_user_names : "user-${n}" => "${local.iam_arn_base}:user/${n}" },
  )
  viewer_principal_arns = { for n in var.viewer_role_names : "role-${n}" => "${local.iam_arn_base}:role/${n}" }

  # Namespace of the External Secrets Operator and of the tenants' service accounts that its SecretStores use.
  external_secrets_namespace = split("/", var.external_secrets_service_account)[0]
}

# The three address ranges are carved out by hand, so check them: an overlap would not fail anywhere until pods cannot reach services.
# (Terraform has no function for "do these CIDRs overlap": compare the first and last address of each as numbers.)
locals {
  cidr_ranges = {
    for name, cidr in { vpc = var.vpc_cidr, service = var.service_cidr, pod = var.pod_cidr } : name => {
      first                 = sum([for i, octet in split(".", cidrhost(cidr, 0)) : tonumber(octet) * pow(256, 3 - i)])
      size                  = pow(2, 32 - tonumber(split("/", cidr)[1]))
    }
  }
  cidr_pairs = [["vpc", "service"], ["vpc", "pod"], ["service", "pod"]]
}

check "address_ranges_do_not_overlap" {
  assert {
    condition = alltrue([
      for p in local.cidr_pairs :
      local.cidr_ranges[p[0]].first + local.cidr_ranges[p[0]].size <= local.cidr_ranges[p[1]].first ||
      local.cidr_ranges[p[1]].first + local.cidr_ranges[p[1]].size <= local.cidr_ranges[p[0]].first
    ])
    error_message = "vpc_cidr, service_cidr and pod_cidr must not overlap."
  }
}

module "network" {
  source = "../../modules/network"

  name = var.name
  cidr = var.vpc_cidr
  azs  = var.azs

  private_subnet_tags = { "karpenter.sh/discovery" = var.name }
}

# 1. The control plane, with no add-ons and no nodes.
module "eks_cluster" {
  source = "../../modules/eks-cluster"

  name                  = var.name
  kubernetes_version    = var.kubernetes_version
  vpc_id                = module.network.vpc_id
  subnet_ids            = module.network.private_subnet_ids
  public_access_cidrs   = var.api_allowed_cidrs
  service_cidr          = var.service_cidr
  admin_principal_arns  = local.admin_principal_arns
  viewer_principal_arns = local.viewer_principal_arns
  log_retention_days    = var.log_retention_days
}

# 2. The CNI. Nodes cannot become Ready without it, so it comes before them. depends_on waits for the whole cluster module, which
#    includes the access entries that let this run's identity talk to the API.
module "cilium" {
  source = "../../modules/cilium"

  api_server_host     = module.eks_cluster.endpoint_host
  cilium_version      = var.cilium_version
  gateway_api_version = var.gateway_api_version
  gateway_crds_sha256 = var.gateway_crds_sha256
  pod_cidr            = var.pod_cidr

  depends_on = [module.eks_cluster]
}

# 3. The nodes (one managed node group per pool), and the add-ons that need them (CoreDNS, EBS CSI).
module "eks_nodes" {
  source = "../../modules/eks-nodes"

  cluster_name                       = module.eks_cluster.name
  cluster_endpoint                   = module.eks_cluster.endpoint
  cluster_certificate_authority_data = module.eks_cluster.certificate_authority_data
  cluster_service_cidr               = module.eks_cluster.service_cidr
  kubernetes_version                 = module.eks_cluster.kubernetes_version
  node_security_group_id             = module.eks_cluster.node_security_group_id
  oidc_provider_arn                  = module.eks_cluster.oidc_provider_arn
  oidc_provider                      = module.eks_cluster.oidc_provider

  vpc_id        = module.network.vpc_id
  capacity_type = var.node_capacity_type
  disk_size_gib = var.node_disk_size_gib
  node_pools = {
    for pool, p in var.node_pools : pool => {
      instance_types = p.instance_types
      size           = p.size
      subnet_ids     = [for az in p.azs : module.network.private_subnet_ids[index(var.azs, az)]]
    }
  }

  depends_on = [module.cilium]
}

# 3b. The AWS side of Karpenter: controller role, node role and access entry, interruption queue, discovery tag on the node security
#     group. The controller and its NodePools come from Git. Independent of the nodes, so it is created beside them.
module "karpenter" {
  source = "../../modules/karpenter"

  cluster_name           = module.eks_cluster.name
  oidc_provider_arn      = module.eks_cluster.oidc_provider_arn
  oidc_provider          = module.eks_cluster.oidc_provider
  service_account        = var.karpenter_service_account
  node_security_group_id = module.eks_cluster.node_security_group_id
}

# The domain's hosted zone (created by AWS when the domain was registered) and its certificate (stacks/foundation): looked up, never
# created, so a destroy of the platform cannot remove them. If the certificate is missing, run the Foundation workflow first.
data "aws_route53_zone" "this" {
  name         = var.domain_name
  private_zone = false
}

data "aws_acm_certificate" "this" {
  domain      = var.domain_name
  statuses    = ["ISSUED"]
  most_recent = true
}

# 4. The front door: an ALB in the public subnets, serving HTTPS with that certificate and forwarding to the Gateway's port on the nodes.
module "alb" {
  source = "../../modules/alb"

  name                    = var.name
  certificate_arn         = data.aws_acm_certificate.this.arn
  vpc_id                  = module.network.vpc_id
  subnet_ids              = module.network.public_subnet_ids
  allowed_cidrs           = var.alb_allowed_cidrs
  internal_cidrs          = [for ip in module.network.nat_public_ips : "${ip}/32"] # pods reach https://dex.<domain> via NAT -> ALB
  gateway_port            = var.gateway_port
  node_security_group_id  = module.eks_cluster.node_security_group_id
  autoscaling_group_names = module.eks_nodes.autoscaling_group_names
}

# 5. The host names of the platform's UIs, all pointing at the ALB.
module "dns" {
  source = "../../modules/dns"

  zone_id      = data.aws_route53_zone.this.zone_id
  domain_name  = var.domain_name
  hostnames    = var.hostnames
  alb_dns_name = module.alb.dns_name
  alb_zone_id  = module.alb.zone_id
}

# 6. Read access to the secrets in Parameter Store for the External Secrets Operator (installed later through GitOps): one role per
#    tenant, each limited to its own paths (MT-8). dev, stage and prod read /<prefix>/<env>; the platform reads the paths listed in
#    platform_parameter_paths and the one Secrets Manager secret RDS keeps Backstage's database password in (see "The database").
module "secrets_access" {
  source = "../../modules/secrets-access"

  name              = module.eks_cluster.name
  oidc_provider_arn = module.eks_cluster.oidc_provider_arn
  oidc_provider     = module.eks_cluster.oidc_provider

  tenants = merge(
    {
      for env in var.secret_environments : env => {
        service_account = "${local.external_secrets_namespace}/external-secrets-${env}"
        parameter_paths = ["${var.secrets_parameter_prefix}/${env}"]
      }
    },
    {
      platform = {
        service_account     = var.external_secrets_service_account # the account module.argocd_bootstrap creates
        parameter_paths     = [for p in var.platform_parameter_paths : "${var.secrets_parameter_prefix}/${p}"]
        secret_arns         = [module.database.master_user_secret_arn]
        secret_kms_key_arns = [module.database.kms_key_arn]
      }
    },
  )
}

# ==================================================================================================================================
# The database (Backstage's catalog): Multi-AZ RDS for PostgreSQL in the private subnets, reachable only from the nodes.
# ==================================================================================================================================
# The password never passes through Terraform: RDS keeps it in Secrets Manager (module.secrets_access lets the External Secrets role
# read exactly that secret). Host, port, database and user are written as plain String parameters under
# <secrets_parameter_prefix>/rds/backstage/, where GitOps reads them. See docs/secrets.md.
module "database" {
  source = "../../modules/database"

  identifier                = "${var.name}-backstage"
  vpc_id                    = module.network.vpc_id
  subnet_ids                = module.network.private_subnet_ids
  client_security_group_id  = module.eks_cluster.node_security_group_id
  engine_version            = var.database_engine_version
  instance_class            = var.database_instance_class
  allocated_storage_gib     = var.database_allocated_storage_gib
  max_allocated_storage_gib = var.database_max_allocated_storage_gib
  database_name             = var.database_name
  master_username           = var.database_username
  backup_retention_days     = var.database_backup_retention_days
  deletion_protection       = var.database_deletion_protection
  skip_final_snapshot       = var.database_skip_final_snapshot
  log_retention_days        = var.log_retention_days
  connection_parameter_path = "${var.secrets_parameter_prefix}/rds/backstage"
}

# ==================================================================================================================================
# BEGIN section: storage class and Argo CD bootstrap.
# Order: eks_cluster -> cilium -> eks_nodes -> storage_class -> argocd_bootstrap, then Git (Argo CD) takes over.
# ==================================================================================================================================

locals {
  # Argo CD is served at argocd.<domain> (the host name modules/dns points at the ALB and the Helm repository's HTTPRoute matches).
  argocd_hostname = "argocd.${var.domain_name}"
}

check "argocd_hostname_is_published" {
  assert {
    condition     = contains(var.hostnames, "argocd")
    error_message = "hostnames must contain \"argocd\": Argo CD is reached only through the Gateway, at argocd.<domain>."
  }
}

# 7. The default StorageClass (gp3, encrypted). After the nodes module: that is where the EBS CSI driver is installed.
module "storage_class" {
  source = "../../modules/storage-class"

  name                = var.storage_class_name
  make_default        = true
  demote_legacy_class = true
  legacy_class_name   = "gp2"

  depends_on = [module.eks_nodes]
}

# 8. Argo CD, the root Application, the namespaces and the External Secrets service account. The last thing Terraform puts in the
#    cluster: from here Git (platform-demo-helm, gitops/) deploys everything else and Argo CD manages itself.
module "argocd_bootstrap" {
  source = "../../modules/argocd-bootstrap"

  argocd_chart_version = var.argocd_chart_version
  hostname             = local.argocd_hostname
  admin_enabled        = var.argocd_admin_enabled

  git_repo_url = var.gitops_repo_url
  git_revision = var.gitops_revision
  git_path     = var.gitops_path

  external_secrets_service_account = var.external_secrets_service_account
  external_secrets_role_arn        = module.secrets_access.role_arns["platform"]

  # Nodes Ready, Cilium running, CoreDNS and the EBS CSI driver installed, the default StorageClass in place.
  depends_on = [module.cilium, module.eks_nodes, module.storage_class]
}

# END section: storage class and Argo CD bootstrap

# ==================================================================================================================================
# email-service: sending through SES
# ==================================================================================================================================
# Real sending is prod only (dev and stage store mails and send nothing), so only prod's service account gets a role. It may send from
# the domain identity of stacks/foundation and from nothing else. The ARN is built from the domain: the identity outlives this stack.
data "aws_iam_policy_document" "email_ses" {
  statement {
    sid       = "SendFromTheDomainIdentity"
    actions   = ["ses:SendEmail", "ses:SendRawEmail"]
    resources = ["arn:${data.aws_partition.current.partition}:ses:${var.region}:${data.aws_caller_identity.current.account_id}:identity/${var.domain_name}"]
  }
}

module "email_service_role" {
  source = "../../modules/irsa-role"

  name              = "${module.eks_cluster.name}-email-service"
  description       = "email-service in prod: send mail through SES from the platform domain only"
  oidc_provider_arn = module.eks_cluster.oidc_provider_arn
  oidc_provider     = module.eks_cluster.oidc_provider
  service_accounts  = [var.email_service_account]
  policy_name       = "send-from-domain-identity"
  policy_json       = data.aws_iam_policy_document.email_ses.json
  tags              = local.tags
}
