variable "name" {
  description = "Name of the load balancer (at most 23 characters: a target group appends \"-gw-<gateway>\")."
  type        = string

  validation {
    condition     = length(var.name) <= 23
    error_message = "name must be at most 23 characters."
  }
}

variable "vpc_id" {
  description = "VPC of the load balancer and the nodes."
  type        = string
}

variable "subnet_ids" {
  description = "Public subnets of the load balancer, one per availability zone."
  type        = list(string)
}

variable "certificate_arn" {
  description = "ACM certificate of the domain (stacks/foundation). The load balancer serves HTTPS with it; port 80 only redirects to HTTPS."
  type        = string
}

variable "ssl_policy" {
  description = "TLS policy of the HTTPS listener (TLS 1.2 and 1.3)."
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-2021-06"
}

variable "allowed_cidrs" {
  description = "CIDRs allowed to reach the load balancer on ports 80 and 443 (your own address, /32)."
  type        = list(string)

  validation {
    condition     = length(var.allowed_cidrs) > 0 && alltrue([for c in var.allowed_cidrs : can(cidrhost(c, 0))])
    error_message = "Give at least one valid CIDR, for example [\"203.0.113.7/32\"]."
  }
}

variable "internal_cidrs" {
  description = "Addresses inside the platform that may also reach the load balancer on ports 80 and 443: the NAT gateways' public IPs. Pods (Argo CD, Backstage) reach https://dex.<domain> through the NAT gateway and the ALB, so without them single sign-on cannot work. A list whose LENGTH is known at plan time (the values need not be)."
  type        = list(string)
  default     = []
}

variable "gateways" {
  description = "The ingress gateways by name. node_port: the fixed NodePort of the gateway's Service, where the load balancer sends traffic and checks health. host_names: the hosts routed to this gateway; exactly one gateway has none and gets all other requests."
  type = map(object({
    node_port  = number
    host_names = list(string)
  }))

  validation {
    condition     = length([for g in var.gateways : g if length(g.host_names) == 0]) == 1
    error_message = "Exactly one gateway must have no host_names: it is the default."
  }

  validation {
    condition     = alltrue([for name, g in var.gateways : g.node_port >= 30000 && g.node_port <= 32767 && length(name) <= 5])
    error_message = "node_port must be in the NodePort range 30000-32767, and a gateway name at most 5 characters (target group names are limited to 32)."
  }
}

variable "node_security_group_id" {
  description = "Security group of the nodes: it gets rules that let the load balancer reach the node ports."
  type        = string
}

variable "deletion_protection" {
  description = "Protect the load balancer from deletion (turn on once the platform is long-lived)."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}
