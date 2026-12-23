# The platform's environment. Loaded automatically by Terraform, locally and in the pipeline: one place for every choice.
# (Your own address does not belong here: local.auto.tfvars, see docs/operations.md.)

region = "us-east-1"
name   = "platform-demo"

# Network: three zones, a /24 public and private subnet and a NAT gateway in each. Pods use an overlay, so they take no VPC addresses.
azs          = ["us-east-1a", "us-east-1b", "us-east-1c"]
vpc_cidr     = "10.0.0.0/16"
service_cidr = "172.20.0.0/16"
pod_cidr     = "10.244.0.0/16"

# Versions that must fit together: Cilium 1.20 documents Kubernetes 1.33 to 1.36 (EKS also offers 1.37).
kubernetes_version  = "1.36"
cilium_version      = "1.20.5"
gateway_api_version = "v1.7.0"
gateway_crds_sha256 = "e6d2d3407717f54b579b22ad4d164b6863895b3524f21250b0da0c1ff9a05d53"

# Addresses
domain_name = "platform-demo.click"
hostnames   = ["argocd", "backstage", "grafana", "dex", "shop", "dev.shop", "stage.shop"]

# The API endpoint is public and IAM-authenticated (accepted risk, .trivyignore.yaml).
api_allowed_cidrs = ["0.0.0.0/0"]

# Who may use the cluster. Explicit: whoever creates it gets nothing extra.
admin_role_names  = ["platform-demo-github-apply"]
admin_user_names  = ["terraform-platform"]
viewer_role_names = ["platform-demo-github-plan"]
# The roles developer, operator and viewer (access.tf) carry the groups <prefix>:<role>. The GitHub organisation, as in chart cluster-bootstrap.
access_group_prefix = "platform-boutique"

log_retention_days = 7

# Nodes: one managed node group per pool, every node Spot, several families so Spot can pick whichever is cheapest and available
# (INFRA-PLAN 5.2: prod 3 x xlarge in a, b, c; nonprod 2 x xlarge in a, b; platform 2 x 2xlarge in a, b; xlarge = 4 vCPU / 16 GiB,
# 2xlarge = 8 vCPU / 32 GiB). Karpenter adds capacity beyond these (platform-demo-helm).
node_pools = {
  prod = {
    instance_types = ["m6i.xlarge", "m6a.xlarge", "m5.xlarge", "m5a.xlarge", "m7i.xlarge", "m7a.xlarge"]
    size           = 3
    azs            = ["us-east-1a", "us-east-1b", "us-east-1c"]
  }
  nonprod = {
    instance_types = ["m6i.xlarge", "m6a.xlarge", "m5.xlarge", "m5a.xlarge", "m7i.xlarge", "m7a.xlarge"]
    size           = 2
    azs            = ["us-east-1a", "us-east-1b"]
  }
  platform = {
    instance_types = ["m6i.2xlarge", "m6a.2xlarge", "m5.2xlarge", "m5a.2xlarge", "m7i.2xlarge", "m7a.2xlarge"]
    size           = 2
    azs            = ["us-east-1a", "us-east-1b"]
  }
}
node_capacity_type = "SPOT"
# Smaller disks (INFRA-PLAN I-06, owner decision 2026-12-22: 50 GiB): volumes live on PVCs, the node disk only holds image layers.
node_disk_size_gib = 50

# Karpenter's controller service account (the Helm chart in Git uses it; the IAM role trusts only this one).
karpenter_service_account = "karpenter/karpenter"

# The same for the AWS Load Balancer Controller. Terraform creates both service accounts (the charts do not).
load_balancer_controller_service_account = "kube-system/aws-load-balancer-controller"

# The ALB forwards to the fixed node port of an Istio gateway (plain HTTP: TLS ends at the ALB). prod serves the prod shop, other
# serves every other host. Target groups are named <name>-gw-<gateway>: the Helm repository finds them by that name.
gateways = {
  prod  = { node_port = 30080, hosts = ["shop"] }
  other = { node_port = 30081, hosts = [] }
}

secrets_parameter_prefix = "/platform-demo"

# ----------------------------------------------------------------------------------------------------------------------------------
# The database: Multi-AZ RDS for PostgreSQL (not Aurora) for Backstage, in the private subnets, reachable only from the platform nodes.
# The environments' databases and caches are in data.auto.tfvars; the storage, engine version, backup and protection values below apply to them too.
# The environment is ephemeral and destroyed on purpose, so it has no deletion protection and takes no final snapshot. A production
# environment sets database_deletion_protection = true and database_skip_final_snapshot = false (docs/secrets.md).
database_engine_version            = "17.11"
database_instance_class            = "db.t4g.small"
database_allocated_storage_gib     = 20
database_max_allocated_storage_gib = 50
database_name                      = "backstage"
database_username                  = "backstage"
database_backup_retention_days     = 7
database_deletion_protection       = false
database_skip_final_snapshot       = true

# ---- BEGIN section: storage class, Argo CD bootstrap ------------------------------

# The default StorageClass (encrypted gp3). EKS's own gp2 stops being the default.
storage_class_name = "gp3"

# Argo CD is installed once by Terraform with minimal values, then manages itself from Git. Keep the chart version equal to the one in
# gitops/layers/platform/application-argocd.yaml of the Helm repository. No admin account: sign in with GitHub through Dex; `argocd --core` is break-glass.
argocd_chart_version = "10.10.0"
argocd_admin_enabled = false

# The root Application: where Git takes over. The External Secrets service account is created here (it carries the IAM role's ARN, which
# must never be in Git); the External Secrets chart in Git uses it with serviceAccount.create=false and name=external-secrets.
gitops_repo_url                  = "https://github.com/platform-boutique/platform-demo-helm.git"
gitops_revision                  = "main"
gitops_path                      = "gitops/apps"
external_secrets_service_account = "external-secrets/external-secrets"

# ---- END section ------------------------------------------------------------------------------------------------------------------

# Secrets per tenant (INFRA-PLAN MT-8): dev, stage and prod each read only /platform-demo/<environment>; the platform reads these paths.
# The service accounts of the three environments' stores are external-secrets/external-secrets-<environment>.
secret_environments      = ["dev", "stage", "prod"]
platform_parameter_paths = ["github-oauth", "github", "dockerhub", "rds/backstage", "sso", "backstage"]

# email-service sends through SES in prod only (namespace <env>-<app>, the chart's service account is named after the service).
email_service_account = "prod-email-service/email-service"

# Observability (INFRA-PLAN OB-8, OB-10). The buckets are in stacks/foundation (same list there). One S3 role per stack; the service
# accounts are the backends' (namespace <stack>-monitoring) and Grafana's, to be matched by the charts in the Helm repository.
observability_bucket_suffix = "7211f98b" # as in stacks/foundation
observability_backends      = ["mimir-blocks", "mimir-ruler", "mimir-alertmanager", "loki", "tempo", "pyroscope"]
observability_service_accounts = {
  stage = ["stage-monitoring/mimir", "stage-monitoring/loki", "stage-monitoring/tempo", "stage-monitoring/pyroscope"]
  prod  = ["prod-monitoring/mimir", "prod-monitoring/loki", "prod-monitoring/tempo", "prod-monitoring/pyroscope"]
}
grafana_service_account = "monitoring/grafana"
