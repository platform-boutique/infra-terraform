variable "name" {
  description = "Prefix of the bucket names (the platform's name). Bucket names are global: see suffix."
  type        = string
}

variable "suffix" {
  description = "Fixed end of every bucket name, which makes it unique among all S3 buckets. Committed, not the account id: the charts in the Helm repository name the buckets."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]{4,12}$", var.suffix))
    error_message = "suffix must be 4 to 12 lowercase letters and digits."
  }
}

variable "stacks" {
  description = "Observability stacks that get buckets (stage and prod)."
  type        = list(string)
}

variable "backends" {
  description = "Buckets per stack, one for each backend's own data (for example mimir-blocks, mimir-ruler, mimir-alertmanager, loki, tempo, pyroscope)."
  type        = list(string)
}

variable "expiry_days" {
  description = "Days after which every object expires: a safety net behind the backends' own retention, for the time the cluster is off."
  type        = number
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
