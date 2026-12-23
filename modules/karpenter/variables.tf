variable "cluster_name" {
  description = "Name of the EKS cluster. Also the value of the discovery tag karpenter.sh/discovery and the prefix of the names below."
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

variable "service_account" {
  description = "namespace/name of the Karpenter controller's service account (the chart in Git must use exactly this one: it is the only account the controller role trusts)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]+/[a-z0-9-]+$", var.service_account))
    error_message = "Use namespace/name, for example karpenter/karpenter."
  }
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
