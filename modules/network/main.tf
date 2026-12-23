# VPC with one public and one private /24 subnet per availability zone and one NAT gateway per zone.
#
#   public  subnets  10.0.0.0/24, 10.0.1.0/24, ...    only the load balancer lives here (and the NAT gateways)
#   private subnets  10.0.10.0/24, 10.0.11.0/24, ...  nodes; egress through the NAT gateway of the same zone
#
# Pods do not use VPC addresses (Cilium runs as an overlay), so /24 subnets only have to hold nodes.

locals {
  subnet_newbits = 24 - tonumber(split("/", var.cidr)[1])

  public_subnets  = [for i, _ in var.azs : cidrsubnet(var.cidr, local.subnet_newbits, i)]
  private_subnets = [for i, _ in var.azs : cidrsubnet(var.cidr, local.subnet_newbits, 10 + i)]
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.7.3"

  name = var.name
  cidr = var.cidr
  azs  = var.azs

  public_subnets  = local.public_subnets
  private_subnets = local.private_subnets

  enable_dns_hostnames = true
  enable_dns_support   = true

  enable_nat_gateway     = true
  single_nat_gateway     = false
  one_nat_gateway_per_az = true

  # The default security group stays but allows nothing: nothing may rely on it by accident.
  manage_default_security_group  = true
  default_security_group_ingress = []
  default_security_group_egress  = []

  # Karpenter finds the subnets of its nodes by this kind of tag (INFRA-PLAN 5.2): the private ones only.
  private_subnet_tags = var.private_subnet_tags

  tags = var.tags
}

# Gateway endpoint for S3: free, and image layers (ECR), the observability buckets and the Terraform state bucket are in S3, so their
# traffic stays off the NAT gateways (which bill per GiB). Added to the route tables of the private subnets.
data "aws_region" "current" {}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = merge(var.tags, { Name = "${var.name}-s3" })
}

# Interface endpoints (INFRA-PLAN I-10): the pods reach these AWS APIs inside the VPC instead of through the NAT gateways. Billed per hour
# and per zone. Private DNS points the endpoint's own host name at it:
#   sts    sts.<region>.amazonaws.com, the usual name (the sign-in of service accounts): clients need nothing.
#   email  email.<region>.api.aws, NOT the SDK's default email.<region>.amazonaws.com: the client of the SES API must be told to use it
#          (AWS_ENDPOINT_URL_SESV2).
resource "aws_security_group" "interface_endpoints" {
  name        = "${var.name}-interface-endpoints"
  description = "HTTPS from inside the VPC to the interface endpoints"
  vpc_id      = module.vpc.vpc_id

  tags = merge(var.tags, { Name = "${var.name}-interface-endpoints" })
}

resource "aws_vpc_security_group_ingress_rule" "interface_endpoints_https" {
  security_group_id = aws_security_group.interface_endpoints.id
  description       = "HTTPS from the VPC (pods leave the cluster with their node's address)"
  cidr_ipv4         = var.cidr
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_endpoint" "interface" {
  for_each = toset(["email", "sts"])

  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${data.aws_region.current.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.interface_endpoints.id]
  private_dns_enabled = true

  tags = merge(var.tags, { Name = "${var.name}-${each.key}" })
}
