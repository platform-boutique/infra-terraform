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
  group_principals = {
    for role, r in aws_iam_role.cluster_access : role => { principal_arn = r.arn, group = "${var.access_group_prefix}:${role}" }
  }
  log_retention_days = var.log_retention_days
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
  cni_release_id                     = module.cilium.release_id # the node groups wait for the CNI through this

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
}

# 3b. The AWS side of Karpenter: controller role, node role and access entry, interruption queue. The controller and its NodePools come
#     from Git. Independent of the nodes, so it is created beside them.
module "karpenter" {
  source = "../../modules/karpenter"

  cluster_name      = module.eks_cluster.name
  oidc_provider_arn = module.eks_cluster.oidc_provider_arn
  oidc_provider     = module.eks_cluster.oidc_provider
  service_account   = var.karpenter_service_account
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

  name                   = var.name
  certificate_arn        = data.aws_acm_certificate.this.arn
  vpc_id                 = module.network.vpc_id
  subnet_ids             = module.network.public_subnet_ids
  allowed_cidrs          = var.alb_allowed_cidrs
  internal_cidrs         = [for ip in module.network.nat_public_ips : "${ip}/32"] # pods reach https://dex.<domain> via NAT -> ALB
  node_security_group_id = module.eks_cluster.node_security_group_id
  gateways = {
    for name, g in var.gateways : name => {
      node_port  = g.node_port
      host_names = [for h in g.hosts : "${h}.${var.domain_name}"]
    }
  }
}

# The AWS Load Balancer Controller (installed by the Helm repository) only registers nodes in the gateways' target groups
# (TargetGroupBinding). It manages no load balancers and no security group rules, so its role can do nothing but that. The describe
# calls have no resource-level permissions.
data "aws_iam_policy_document" "load_balancer_controller" {
  #checkov:skip=CKV_AWS_356:The Describe actions do not support resource-level permissions; the write actions name the two target groups.
  statement {
    sid = "Describe"
    actions = [
      "ec2:DescribeInstances",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeVpcs",
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeTargetHealth",
    ]
    resources = ["*"]
  }

  statement {
    sid = "RegisterTargets"
    actions = [
      "elasticloadbalancing:RegisterTargets",
      "elasticloadbalancing:DeregisterTargets",
    ]
    resources = values(module.alb.target_group_arns)
  }
}

module "load_balancer_controller_role" {
  source = "../../modules/irsa-role"

  name              = "${var.name}-load-balancer-controller"
  description       = "AWS Load Balancer Controller: registers nodes in the gateways' target groups"
  oidc_provider_arn = module.eks_cluster.oidc_provider_arn
  oidc_provider     = module.eks_cluster.oidc_provider
  service_accounts  = [var.load_balancer_controller_service_account]
  policy_name       = "register-targets"
  policy_json       = data.aws_iam_policy_document.load_balancer_controller.json
  tags              = local.tags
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
#    tenant, each limited to its own paths (MT-8). dev, stage and prod read /<prefix>/<env> and the Secrets Manager secrets of their
#    own database and cache (data.tf); the platform reads the paths listed in platform_parameter_paths and the one Secrets Manager
#    secret RDS keeps Backstage's database password in (see "The database").
module "secrets_access" {
  source = "../../modules/secrets-access"

  name              = module.eks_cluster.name
  oidc_provider_arn = module.eks_cluster.oidc_provider_arn
  oidc_provider     = module.eks_cluster.oidc_provider

  tenants = merge(
    {
      for env in var.secret_environments : env => {
        service_account     = "${local.external_secrets_namespace}/external-secrets-${env}"
        parameter_paths     = ["${var.secrets_parameter_prefix}/${env}"]
        secret_arns         = lookup(local.environment_secret_arns, env, [])
        secret_kms_key_arns = lookup(local.environment_secret_kms_key_arns, env, [])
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
# The database (Backstage's catalog): Multi-AZ RDS for PostgreSQL in the private subnets, reachable only from the platform nodes.
# ==================================================================================================================================
# The password never passes through Terraform: RDS keeps it in Secrets Manager (module.secrets_access lets the External Secrets role
# read exactly that secret). Host, port, database and user are written as plain String parameters under
# <secrets_parameter_prefix>/rds/backstage/, where GitOps reads them. See docs/secrets.md. The environments' databases are in data.tf.
module "database" {
  source = "../../modules/database"

  identifier                = "${var.name}-backstage"
  vpc_id                    = module.network.vpc_id
  subnet_ids                = module.network.private_subnet_ids
  client_security_group_ids = { platform = module.eks_nodes.pool_security_group_ids["platform"] }
  multi_az                  = true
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

# 8. Argo CD, the root Application, the namespaces and the service accounts with IAM roles. The last thing Terraform puts in the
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
  # The accounts of the environments' SecretStores (the platform's is the one above).
  external_secrets_environment_role_arns = {
    for account, arn in module.secrets_access.service_account_role_arns : account => arn if account != var.external_secrets_service_account
  }

  load_balancer_controller_service_account = var.load_balancer_controller_service_account
  load_balancer_controller_role_arn        = module.load_balancer_controller_role.role_arn
  karpenter_service_account                = module.karpenter.service_account
  karpenter_role_arn                       = module.karpenter.controller_role_arn
  email_service_account                    = var.email_service_account
  email_service_role_arn                   = module.email_service_role.role_arn
  grafana_service_account                  = var.grafana_service_account
  grafana_role_arn                         = module.grafana_cloudwatch_role.role_arn
  observability_service_accounts           = var.observability_service_accounts
  observability_role_arns                  = { for stack, role in module.observability_role : stack => role.role_arn }

  # Nodes Ready, Cilium running, CoreDNS and the EBS CSI driver installed, the default StorageClass in place. And everything in AWS that
  # Argo CD's first sync reads or uses: the inputs above are role ARNs, which exist before the roles' policies, the parameters, the
  # secrets and the databases do. The module has no data source, so this wait postpones no lookup to the apply.
  depends_on = [
    module.cilium, module.eks_nodes, module.storage_class,
    module.secrets_access, module.database, module.environment_database, module.environment_cache,
    module.alb, module.karpenter, module.load_balancer_controller_role, module.observability_role, module.email_service_role,
    module.grafana_cloudwatch_role,
  ]
}

# END section: storage class and Argo CD bootstrap

# ==================================================================================================================================
# email-service: sending through SES
# ==================================================================================================================================
# Real sending is prod only (dev and stage store mails and send nothing), so only prod's service account gets a role. It may send
# with a sender address of the platform domain and with no other. The resource is every identity of the account and not only the domain's:
# in the SES sandbox the recipient is a verified identity too, and SES may ask for the right on it as well (not verified).
data "aws_iam_policy_document" "email_ses" {
  statement {
    sid       = "SendFromThePlatformDomain"
    actions   = ["ses:SendEmail", "ses:SendRawEmail"]
    resources = ["arn:${data.aws_partition.current.partition}:ses:${var.region}:${data.aws_caller_identity.current.account_id}:identity/*"]

    condition {
      test     = "StringLike"
      variable = "ses:FromAddress"
      values   = ["*@${var.domain_name}"]
    }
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

# ==================================================================================================================================
# Observability: S3 access per stack, and Grafana's read-only CloudWatch access
# ==================================================================================================================================
# The buckets are in stacks/foundation (they keep the data across destroys); the roles are here because they trust this cluster's OIDC
# provider, which is new on every build. One role per stack (stage, prod), for the pods of its backends: only its own buckets, built with
# the rule of modules/observability-buckets (<name>-obs-<stack>-<backend>-<suffix>).
locals {
  observability_bucket_arns = {
    for stack in keys(var.observability_service_accounts) : stack => [
      for backend in var.observability_backends :
      "arn:${data.aws_partition.current.partition}:s3:::${var.name}-obs-${stack}-${backend}-${var.observability_bucket_suffix}"
    ]
  }
}

data "aws_iam_policy_document" "observability_s3" {
  for_each = local.observability_bucket_arns

  statement {
    sid       = "ListOwnBuckets"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = each.value
  }

  statement {
    sid = "ReadWriteOwnObjects"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = [for arn in each.value : "${arn}/*"]
  }
}

module "observability_role" {
  source   = "../../modules/irsa-role"
  for_each = var.observability_service_accounts

  name              = "${module.eks_cluster.name}-observability-${each.key}"
  description       = "Observability backends of the ${each.key} stack: read and write its own S3 buckets only"
  oidc_provider_arn = module.eks_cluster.oidc_provider_arn
  oidc_provider     = module.eks_cluster.oidc_provider
  service_accounts  = each.value
  policy_name       = "own-s3-buckets"
  policy_json       = data.aws_iam_policy_document.observability_s3[each.key].json
  tags              = local.tags
}

# Grafana reads CloudWatch (control plane logs, RDS, ElastiCache, ALB and NAT metrics): read-only. The actions are the ones Grafana's
# CloudWatch data source documents; log queries are limited to the cluster's and the databases' log groups.
data "aws_iam_policy_document" "grafana_cloudwatch" {
  #checkov:skip=CKV_AWS_356:Metrics, log group listing and tag lookups cannot be limited to a resource; every action here is read-only.
  #checkov:skip=CKV_AWS_111:Read-only actions only; nothing here writes.
  statement {
    sid = "ReadMetricsAndAlarms"
    actions = [
      "cloudwatch:DescribeAlarmsForMetric",
      "cloudwatch:DescribeAlarmHistory",
      "cloudwatch:DescribeAlarms",
      "cloudwatch:ListMetrics",
      "cloudwatch:GetMetricData",
      "cloudwatch:GetMetricStatistics",
      "cloudwatch:GetInsightRuleReport",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "FindLogGroups"
    actions   = ["logs:DescribeLogGroups", "logs:DescribeLogStreams", "logs:GetLogGroupFields", "logs:GetQueryResults", "logs:StopQuery"]
    resources = ["*"]
  }

  statement {
    sid     = "QueryClusterAndDatabaseLogs"
    actions = ["logs:StartQuery", "logs:GetLogEvents", "logs:FilterLogEvents"]
    resources = [
      "arn:${data.aws_partition.current.partition}:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/eks/${module.eks_cluster.name}/*",
      "arn:${data.aws_partition.current.partition}:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/rds/*",
    ]
  }

  statement {
    sid       = "ResolveNamesAndTags"
    actions   = ["ec2:DescribeTags", "ec2:DescribeInstances", "ec2:DescribeRegions", "tag:GetResources"]
    resources = ["*"]
  }
}

module "grafana_cloudwatch_role" {
  source = "../../modules/irsa-role"

  name              = "${module.eks_cluster.name}-grafana-cloudwatch"
  description       = "Grafana: read-only access to CloudWatch metrics and the cluster's and databases' logs"
  oidc_provider_arn = module.eks_cluster.oidc_provider_arn
  oidc_provider     = module.eks_cluster.oidc_provider
  service_accounts  = [var.grafana_service_account]
  policy_name       = "read-cloudwatch"
  policy_json       = data.aws_iam_policy_document.grafana_cloudwatch.json
  tags              = local.tags
}
