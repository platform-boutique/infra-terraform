# Every value of the environment is set in platform.auto.tfvars (committed). Only what belongs to a person goes in local.auto.tfvars.

variable "region" {
  description = "AWS region."
  type        = string
}

variable "name" {
  description = "Name of the platform: cluster, VPC and load balancer (at most 28 characters)."
  type        = string
}

variable "azs" {
  description = "Availability zones (three: one NAT gateway and one subnet pair each)."
  type        = list(string)
}

variable "vpc_cidr" {
  description = "CIDR of the VPC; the subnets are /24 blocks of it."
  type        = string
}

variable "service_cidr" {
  description = "CIDR of Kubernetes Services. Must not overlap the VPC or the pod CIDR."
  type        = string
}

variable "pod_cidr" {
  description = "CIDR the pods get their addresses from (Cilium's overlay: not routed in the VPC). Must not overlap the VPC or the service CIDR."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes version of the cluster: the newest EKS version the pinned Cilium release supports (Cilium 1.20 documents 1.33 to 1.36; EKS also offers 1.37)."
  type        = string
}

variable "cilium_version" {
  description = "Version of the cilium/cilium Helm chart."
  type        = string
}

variable "gateway_api_version" {
  description = "Version of the Gateway API CRDs (experimental channel, a superset of the standard one)."
  type        = string
}

variable "gateway_crds_sha256" {
  description = "SHA-256 of experimental-install.yaml of that Gateway API release: the download is refused if it differs."
  type        = string
}

variable "domain_name" {
  description = "The registered domain (Route 53 -> Registered domains). Its hosted zone and its certificate (stacks/foundation) must exist."
  type        = string
}

variable "hostnames" {
  description = "Host names under the domain that point at the load balancer: the platform UIs, the prod shop (shop) and the dev and stage shops (dev.shop, stage.shop). A name may have more than one label."
  type        = list(string)
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the public Kubernetes API endpoint. Every request is still authenticated by IAM; 0.0.0.0/0 is what lets a GitHub runner (new address every run) and a laptop (address changes) in, with a plan that does not depend on either."
  type        = list(string)
}

variable "alb_allowed_cidrs" {
  description = "CIDRs allowed to reach the ALB on ports 80 and 443: your own address as /32. Not committed: set it in local.auto.tfvars, and as the repository variable ALB_ALLOWED_CIDRS for the pipeline."
  type        = list(string)
}

variable "admin_role_names" {
  description = "IAM roles that get cluster-admin (the pipeline's apply role). Names, not ARNs: the account is the current one."
  type        = list(string)
}

variable "admin_user_names" {
  description = "IAM users that get cluster-admin (the person who runs kubectl from a laptop)."
  type        = list(string)
}

variable "viewer_role_names" {
  description = "IAM roles that may read everything in the cluster (the pipeline's plan role: Terraform refreshes its Helm releases and manifests)."
  type        = list(string)
}

variable "access_group_prefix" {
  description = "Prefix of the Kubernetes groups of the access roles (access.tf): <prefix>:<role>, as chart cluster-bootstrap of the Helm repository binds them (values access.groups)."
  type        = string
}

variable "log_retention_days" {
  description = "Retention of the control plane logs in CloudWatch."
  type        = number
}

variable "node_pools" {
  description = "The node pools, each one managed node group (INFRA-PLAN 5.2): instance types (all the same vCPU and memory, in several families so Spot can pick whichever is cheapest and available), number of nodes and the zones the group spreads over (names from azs). The keys are the pool names: prod, nonprod, platform."
  type = map(object({
    instance_types = list(string)
    size           = number
    azs            = list(string)
  }))

  validation {
    condition     = alltrue([for pool, p in var.node_pools : alltrue([for az in p.azs : contains(var.azs, az)])])
    error_message = "Every zone of a pool must be one of azs."
  }
}

variable "node_capacity_type" {
  description = "SPOT or ON_DEMAND, for every pool (INFRA-PLAN CL-2: every node is Spot)."
  type        = string
}

variable "node_disk_size_gib" {
  description = "Root volume of every node, in all pools."
  type        = number
}

variable "karpenter_service_account" {
  description = "namespace/name of the Karpenter controller's service account: the only account its IAM role trusts. The chart in Git (platform-demo-helm) must run the controller with exactly this one."
  type        = string
}

variable "load_balancer_controller_service_account" {
  description = "namespace/name of the AWS Load Balancer Controller's service account (the release in the Helm repository uses it)."
  type        = string
}

variable "gateways" {
  description = "The Istio gateways behind the ALB, by name. node_port: the fixed NodePort of the gateway's Service. hosts: the host names (below domain_name) routed to it; the one gateway with none gets everything else. Keep names, ports and hosts equal to platform-gateway in the Helm repository."
  type = map(object({
    node_port = number
    hosts     = list(string)
  }))
}

variable "secrets_parameter_prefix" {
  description = "Parameter Store path of the platform's secrets (created by hand in the console, see docs/secrets.md)."
  type        = string
}

# ==================================================================================================================================
# The database
# ==================================================================================================================================
variable "database_engine_version" {
  description = "PostgreSQL version of the RDS instance (17.x; RDS applies later minor versions by itself)."
  type        = string
}

variable "database_instance_class" {
  description = "RDS instance class."
  type        = string
}

variable "database_allocated_storage_gib" {
  description = "Initial size of the database's gp3 volume (at least 20)."
  type        = number
}

variable "database_max_allocated_storage_gib" {
  description = "Storage autoscaling limit of the database; 0 turns autoscaling off."
  type        = number
}

variable "database_name" {
  description = "Name of the database Backstage uses."
  type        = string
}

variable "database_username" {
  description = "Master user of the database. Its password is generated and kept by RDS in Secrets Manager."
  type        = string
}

variable "database_backup_retention_days" {
  description = "Days the database's automated backups are kept."
  type        = number
}

variable "database_deletion_protection" {
  description = "Refuse to delete the database. False while the platform is ephemeral and destroyed on purpose; a production environment sets true."
  type        = bool
}

variable "database_skip_final_snapshot" {
  description = "Skip the database's final snapshot on deletion. True while the platform is ephemeral; a production environment sets false."
  type        = bool
}

# ---- BEGIN section: storage class, Argo CD bootstrap --------------------------

variable "storage_class_name" {
  description = "Name of the default StorageClass Terraform creates (gp3 on the EBS CSI driver). Charts that set no class get it as the default."
  type        = string
}

variable "argocd_chart_version" {
  description = "Version of the argo/argo-cd chart for the bootstrap install: the same as targetRevision in gitops/layers/platform/application-argocd.yaml of the Helm repository. Only read when the release is created; Argo CD upgrades itself from Git afterwards."
  type        = string
}

variable "argocd_admin_enabled" {
  description = "Keep Argo CD's built-in admin account (and its initial password Secret) during the bootstrap, until Git switches it off. false: nobody has a password; break-glass is `argocd --core`. Only read when the release is created."
  type        = bool
}

variable "gitops_repo_url" {
  description = "Git repository of the root Application (the Helm repository, gitops/apps)."
  type        = string
}

variable "gitops_revision" {
  description = "Branch, tag or commit the root Application follows."
  type        = string
}

variable "gitops_path" {
  description = "Directory of that repository the root Application syncs."
  type        = string
}

variable "external_secrets_service_account" {
  description = "namespace/name of the External Secrets Operator's service account: created by Terraform with the IAM role annotation (the chart in Git runs with serviceAccount.create=false), and the only account the role trusts."
  type        = string
}

# ---- END section ------------------------------------------------------------------------------------------------------------------

# ==================================================================================================================================
# Secrets per tenant, and email-service
# ==================================================================================================================================
variable "secret_environments" {
  description = "Environments that get their own secret role, reading <secrets_parameter_prefix>/<environment>. Each one's SecretStore uses the service account external-secrets-<environment> in the External Secrets namespace."
  type        = list(string)
}

variable "platform_parameter_paths" {
  description = "Parameter Store paths, relative to secrets_parameter_prefix, that the platform tenant may read (each with everything below it)."
  type        = list(string)
}

variable "email_service_account" {
  description = "namespace/name of email-service's service account in prod: the only account that may assume the SES sending role."
  type        = string
}

# ==================================================================================================================================
# Observability
# ==================================================================================================================================
variable "observability_service_accounts" {
  description = "Per observability stack (stage, prod): the service accounts (namespace/name) of its backends, which share the stack's S3 role."
  type        = map(list(string))
}

variable "observability_bucket_suffix" {
  description = "Fixed end of the observability bucket names, the same as in stacks/foundation."
  type        = string
}

variable "observability_backends" {
  description = "Buckets of each stack (the same list as stacks/foundation's observability_backends): the stack's role may use exactly these."
  type        = list(string)
}

variable "grafana_service_account" {
  description = "namespace/name of Grafana's service account: the only one that may assume the read-only CloudWatch role."
  type        = string
}
