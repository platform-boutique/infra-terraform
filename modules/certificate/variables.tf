variable "domain_name" {
  description = "The domain the certificate is for. It also covers every host under it (*.domain_name)."
  type        = string
}

variable "additional_names" {
  description = "More names on the certificate. A wildcard covers one label only, so *.domain_name does not cover dev.shop.domain_name: add *.shop.domain_name."
  type        = list(string)
  default     = []
}

variable "zone_id" {
  description = "Route 53 hosted zone of the domain: the DNS validation records are created in it."
  type        = string
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
