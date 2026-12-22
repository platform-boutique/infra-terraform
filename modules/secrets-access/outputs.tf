output "role_arns" {
  description = "IAM role of each tenant's SecretStore, keyed by tenant: annotate the tenant's service account with eks.amazonaws.com/role-arn."
  value       = { for k, r in aws_iam_role.tenant : k => r.arn }
}
