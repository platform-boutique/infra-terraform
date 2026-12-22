variable "name" {
  description = "Prefix of the bucket names (the platform's name). Bucket names are global, so the account id is added."
  type        = string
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
