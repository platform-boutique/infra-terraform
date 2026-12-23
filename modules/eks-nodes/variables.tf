variable "cluster_name" {
  description = "Name of the EKS cluster."
  type        = string
}

variable "cluster_endpoint" {
  description = "API server endpoint (https://...)."
  type        = string
}

variable "cluster_certificate_authority_data" {
  description = "Base64 CA of the API server."
  type        = string
}

variable "cluster_service_cidr" {
  description = "CIDR of Kubernetes Services."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes version of the nodes (the control plane's)."
  type        = string
}

variable "vpc_id" {
  description = "VPC of the cluster (the pools' security groups live in it)."
  type        = string
}

variable "node_pools" {
  description = "Node pools by name (the names are the values of the pool label and taint: prod, nonprod, platform). Per pool: instance types (all the same vCPU and memory, so Spot can pick the cheapest available one), number of nodes (the group's minimum and desired size; its maximum is two more, room for the surge node of a rolling update) and the private subnets it spreads over."
  type = map(object({
    instance_types = list(string)
    size           = number
    subnet_ids     = list(string)
  }))

  validation {
    condition     = alltrue([for pool, p in var.node_pools : can(regex("^[a-z][a-z0-9]*$", pool)) && p.size >= 1 && length(p.subnet_ids) >= 1 && length(p.instance_types) >= 1])
    error_message = "Pool names are lowercase letters and digits; every pool needs at least one node, one subnet and one instance type."
  }
}

variable "cni_release_id" {
  description = "Id of the CNI's Helm release. It becomes a node label: that reference is what makes the node groups wait for the CNI."
  type        = string
}

variable "node_security_group_id" {
  description = "Security group of the nodes (created with the cluster)."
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

variable "capacity_type" {
  description = "SPOT or ON_DEMAND, for every pool."
  type        = string

  validation {
    condition     = contains(["SPOT", "ON_DEMAND"], var.capacity_type)
    error_message = "capacity_type must be SPOT or ON_DEMAND."
  }
}

variable "disk_size_gib" {
  description = "Size of the root volume of every node, in all pools."
  type        = number
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
