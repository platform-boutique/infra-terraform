variable "identifier" {
  description = "Name of the cache, of its user (id and name) and user group, and the prefix of its security group and KMS alias. At most 40 characters: letters, digits and single hyphens."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9]*(-[a-z0-9]+)*$", var.identifier)) && length(var.identifier) <= 40
    error_message = "identifier must start with a letter, hold lowercase letters, digits and single hyphens, and be at most 40 characters."
  }
}

variable "vpc_id" {
  description = "VPC the cache lives in."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets of the cache's endpoints (two or three zones)."
  type        = list(string)
}

variable "client_security_group_id" {
  description = "The only source allowed to reach the cache: the security group of the environment's node pool."
  type        = string
}

variable "major_engine_version" {
  description = "Major version of Valkey."
  type        = string
}

variable "access_string" {
  description = "Valkey ACL rules of the cache's one user."
  type        = string
}

variable "password_version" {
  description = "Raise to generate and store a new password."
  type        = number
}

variable "secret_name" {
  description = "Name of the Secrets Manager secret that holds {username,password}."
  type        = string
}

variable "connection_parameter_path" {
  description = "Parameter Store path of the non-secret connection details: <path>/host, /port and /username."
  type        = string
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
