variable "name" {
  description = "Name of the IAM role."
  type        = string
}

variable "description" {
  description = "What the role is for."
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

variable "service_accounts" {
  description = "Kubernetes service accounts (namespace/name, exact) that may assume the role."
  type        = list(string)

  validation {
    condition     = length(var.service_accounts) > 0 && alltrue([for sa in var.service_accounts : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?/[a-z0-9]([-a-z0-9.]*[a-z0-9])?$", sa))])
    error_message = "service_accounts must be a non-empty list of namespace/name entries, for example prod-email-service/email-service."
  }
}

variable "policy_name" {
  description = "Name of the inline policy."
  type        = string
}

variable "policy_json" {
  description = "The role's policy document (JSON), for example from aws_iam_policy_document."
  type        = string
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
