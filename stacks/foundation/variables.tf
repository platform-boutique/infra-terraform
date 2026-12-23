variable "region" {
  description = "AWS region. The certificate must be in the region of the load balancer."
  type        = string
}

variable "domain_name" {
  description = "The registered domain (Route 53 -> Registered domains), for example platform-demo.click."
  type        = string
}

variable "name" {
  description = "Name of the platform: the prefix of the observability bucket names (stacks/platform builds the same names from its own `name`)."
  type        = string
}

variable "observability_bucket_suffix" {
  description = "Fixed end of the observability bucket names (stacks/platform and the Helm repository use the same)."
  type        = string
}

variable "observability_stacks" {
  description = "Observability stacks that get S3 buckets."
  type        = list(string)
}

variable "observability_backends" {
  description = "Buckets per stack: one for each backend's own data."
  type        = list(string)
}

variable "observability_expiry_days" {
  description = "Days after which objects in these buckets expire (a safety net behind the backends' own 3 days retention while the cluster is off)."
  type        = number
}
