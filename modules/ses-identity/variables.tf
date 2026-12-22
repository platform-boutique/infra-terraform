variable "domain_name" {
  description = "The domain to send from (for example platform-demo.click). Every address under it is covered by the identity."
  type        = string
}

variable "zone_id" {
  description = "Hosted zone of the domain; the DKIM records are written there."
  type        = string
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
