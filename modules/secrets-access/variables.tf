variable "name" {
  description = "Prefix of the IAM role names (the cluster name)."
  type        = string
}

variable "oidc_provider_arn" {
  description = "ARN of the cluster's OIDC provider."
  type        = string
}

variable "oidc_provider" {
  description = "Issuer of the OIDC provider without the scheme."
  type        = string
}

variable "tenants" {
  description = <<-EOT
    One IAM role per tenant, keyed by the tenant's name (dev, stage, prod, platform). Each has:
      service_account     namespace/name of the Kubernetes service account that may assume the role (the one the tenant's SecretStore uses),
      parameter_paths     Parameter Store paths the role may read, each with everything below it (no trailing slash), for example /platform-demo/dev,
      secret_arns         ARNs of Secrets Manager secrets (not Parameter Store) it may also read, for example the master user secret RDS manages. Exact ARNs only,
      secret_kms_key_arns customer-managed KMS keys those secrets are encrypted with: it may decrypt with them, through Secrets Manager only.
    The parameters are created by hand (never by Terraform, so the values stay out of the state) and kept when the platform is destroyed.
  EOT
  type = map(object({
    service_account     = string
    parameter_paths     = list(string)
    secret_arns         = optional(list(string), [])
    secret_kms_key_arns = optional(list(string), [])
  }))

  validation {
    condition = alltrue(flatten([
      for t in var.tenants : [for path in t.parameter_paths : can(regex("^/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$", path))]
    ]))
    error_message = "Every parameter path must look like /platform-demo/dev (leading slash, no trailing slash, not the root)."
  }

  validation {
    condition     = alltrue([for t in var.tenants : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?/[a-z0-9]([-a-z0-9.]*[a-z0-9])?$", t.service_account))])
    error_message = "service_account must be namespace/name, for example external-secrets/external-secrets-dev."
  }
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
