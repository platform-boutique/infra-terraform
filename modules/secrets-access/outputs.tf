output "role_arns" {
  description = "IAM role of each tenant's SecretStore, keyed by tenant: annotate the tenant's service account with eks.amazonaws.com/role-arn."
  value       = { for k, r in aws_iam_role.tenant : k => r.arn }
}

output "service_account_role_arns" {
  description = "The same roles keyed by the service account (namespace/name) that may assume each."
  value       = { for k, t in var.tenants : t.service_account => aws_iam_role.tenant[k].arn }
}
