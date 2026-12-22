# Data services per environment (data.tf); values in data.auto.tfvars.

variable "data_environments" {
  description = "Environments that get a database and a cache, keyed by name (each one of secret_environments). node_pool is the only pool that may connect. Removing an entry destroys that environment's database and cache."
  type = map(object({
    node_pool               = string
    database_instance_class = string
    database_multi_az       = bool
  }))

  validation {
    condition     = alltrue([for env, e in var.data_environments : contains(keys(var.node_pools), e.node_pool)])
    error_message = "Every node_pool must be one of node_pools."
  }

  validation {
    condition     = alltrue([for env in keys(var.data_environments) : contains(var.secret_environments, env)])
    error_message = "Every environment must be one of secret_environments, so that it has a role that can read its connection details."
  }
}

variable "environment_database_username" {
  description = "Master user of the environment databases. Its password is generated and kept by RDS in Secrets Manager."
  type        = string
}

variable "valkey_major_engine_version" {
  description = "Major version of Valkey of the caches."
  type        = string
}

variable "valkey_access_string" {
  description = "Valkey ACL rules of each cache's one user (the cart service)."
  type        = string
}

variable "valkey_password_version" {
  description = "Raise to give every cache a new password."
  type        = number
}
