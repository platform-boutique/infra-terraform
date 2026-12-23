output "alb_dns_name" {
  description = "Address of the platform: the DNS name AWS gave the ALB."
  value       = module.alb.dns_name
}

output "alb_url" {
  description = "The ALB's own address (it answers on the host names below; its certificate is for the domain)."
  value       = "https://${module.alb.dns_name}"
}

output "urls" {
  description = "The platform's UIs."
  value       = { for k, v in module.dns.fqdns : k => "https://${v}" }
}

output "load_balancer_controller_role_arn" {
  description = "IAM role of the AWS Load Balancer Controller: the eks.amazonaws.com/role-arn annotation of its service account."
  value       = module.load_balancer_controller_role.role_arn
}

output "cluster_name" {
  description = "Cluster name."
  value       = module.eks_cluster.name
}

output "node_pool_security_group_ids" {
  description = "Security group of each node pool (prod, nonprod, platform), tagged platform.demo/pool=<pool>: what the databases and caches admit, and what Karpenter's EC2NodeClass selects by that tag."
  value       = module.eks_nodes.pool_security_group_ids
}

# ---- Karpenter: what the chart in platform-demo-helm needs (settings, EC2NodeClass, service account annotation) --------------------
output "karpenter_controller_role_arn" {
  description = "IAM role of the Karpenter controller: annotation eks.amazonaws.com/role-arn on its service account."
  value       = module.karpenter.controller_role_arn
}

output "karpenter_service_account" {
  description = "namespace/name of the service account the controller role trusts."
  value       = module.karpenter.service_account
}

output "karpenter_queue_name" {
  description = "Interruption queue: chart setting settings.interruptionQueue."
  value       = module.karpenter.queue_name
}

output "karpenter_node_role_name" {
  description = "IAM role of the nodes Karpenter launches: EC2NodeClass spec.role."
  value       = module.karpenter.node_role_name
}

output "karpenter_node_role_arn" {
  description = "ARN of the Karpenter node role."
  value       = module.karpenter.node_role_arn
}

output "karpenter_discovery_tag" {
  description = "Tag on the private subnets and the node security group (EC2NodeClass subnetSelectorTerms and securityGroupSelectorTerms). The pool security groups are selected by platform.demo/pool=<pool> instead."
  value       = module.karpenter.discovery_tag
}

output "kubeconfig_command" {
  description = "Writes the cluster into your kubeconfig."
  value       = "aws eks update-kubeconfig --name ${module.eks_cluster.name} --region ${var.region}"
}

output "vpc_id" {
  description = "VPC ID."
  value       = module.network.vpc_id
}

output "nat_public_ips" {
  description = "Addresses the private subnets reach the internet from (for allow-lists elsewhere)."
  value       = module.network.nat_public_ips
}

output "external_secrets_role_arn" {
  description = "IAM role of the platform tenant for the External Secrets Operator's service account (annotation eks.amazonaws.com/role-arn)."
  value       = module.secrets_access.role_arns["platform"]
}

output "external_secrets_role_arns" {
  description = "IAM role of each tenant's SecretStore (dev, stage, prod, platform), for the annotation eks.amazonaws.com/role-arn on that tenant's service account."
  value       = module.secrets_access.role_arns
}

output "secrets_parameter_prefix" {
  description = "Parameter Store path the secrets live under (each tenant reads only its own part of it)."
  value       = var.secrets_parameter_prefix
}

output "email_service_role_arn" {
  description = "IAM role of email-service in prod. The Argo CD bootstrap puts it on the service account as the annotation eks.amazonaws.com/role-arn."
  value       = module.email_service_role.role_arn
}

# ==================================================================================================================================
# The database
# ==================================================================================================================================
output "database_host" {
  description = "Host name of Backstage's PostgreSQL database (also in Parameter Store under database_connection_parameter_path)."
  value       = module.database.address
}

output "database_port" {
  description = "Port of the database."
  value       = module.database.port
}

output "database_name" {
  description = "Name of the database."
  value       = module.database.database_name
}

output "database_username" {
  description = "Master user of the database (its password is only in the Secrets Manager secret below)."
  value       = module.database.username
}

output "database_secret_arn" {
  description = "Secrets Manager secret RDS keeps the master password in (JSON keys username and password, rotated every 7 days). The External Secrets role may read it."
  value       = module.database.master_user_secret_arn
}

output "database_connection_parameter_path" {
  description = "Parameter Store path of the non-secret connection details: <path>/host, /port, /database, /username."
  value       = module.database.connection_parameter_path
}

# ---- BEGIN section: storage class, Argo CD bootstrap --------------------------

output "argocd_url" {
  description = "Argo CD, reachable only through the ALB and the Gateway (it answers once Git has created the Gateway and HTTPRoute)."
  value       = "https://${local.argocd_hostname}"
}

output "argocd_initial_access" {
  description = "How a person first gets into Argo CD, and the break-glass path."
  value       = <<-EOT
    Normal: https://${local.argocd_hostname} -> "Log in via Dex" (GitHub). Needs Dex, the External Secrets Operator and the GitHub OAuth App secrets in Parameter Store (docs/secrets.md).
    There is no admin account (argocd_admin_enabled = ${var.argocd_admin_enabled}; Git switches it off anyway).
    Break-glass, with no password and no Dex (your IAM identity must be a cluster admin, see admin_user_names):
      aws eks update-kubeconfig --name ${module.eks_cluster.name} --region ${var.region}
      kubectl config set-context --current --namespace=argocd
      argocd app list --core          # the CLI talks to the Kubernetes API directly, as you
    Details: docs/operations.md, "Getting into Argo CD".
  EOT
}

output "storage_class_name" {
  description = "The default StorageClass created by Terraform."
  value       = module.storage_class.name
}

output "external_secrets_service_account" {
  description = "namespace/name of the pre-created, IAM-annotated External Secrets service account (the chart in Git must use it with serviceAccount.create=false)."
  value       = "${module.argocd_bootstrap.external_secrets_namespace}/${module.argocd_bootstrap.external_secrets_service_account}"
}

# ---- END section ------------------------------------------------------------------------------------------------------------------

output "observability_role_arns" {
  description = "IAM role of each observability stack (stage, prod), for the annotation eks.amazonaws.com/role-arn on its backends' service accounts."
  value       = { for k, m in module.observability_role : k => m.role_arn }
}

output "grafana_cloudwatch_role_arn" {
  description = "Read-only CloudWatch role for Grafana's service account (annotation eks.amazonaws.com/role-arn)."
  value       = module.grafana_cloudwatch_role.role_arn
}
