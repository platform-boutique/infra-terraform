# What outlives the platform. The platform is built and destroyed to save cost; the certificate for its domain is free, takes minutes to
# validate and has no reason to be thrown away each time, so it lives here, in a stack that the Destroy workflow never touches.
# Apply it once (Actions -> Foundation) after registering the domain, before the first Deploy.

# The hosted zone belongs to the registered domain: AWS created it at registration and pointed the domain's name servers at it. It is looked up,
# never created, so that no apply or destroy can replace it (a new zone would have new name servers).
data "aws_route53_zone" "this" {
  name         = var.domain_name
  private_zone = false
}

module "certificate" {
  source = "../../modules/certificate"

  domain_name = var.domain_name
  zone_id     = data.aws_route53_zone.this.zone_id

  # The shop has one host per environment: shop (prod), dev.shop and stage.shop. A wildcard covers one label, so *.domain does not cover the last two.
  additional_names = ["*.shop.${var.domain_name}"]
}

# The domain identity the platform sends mail from (email-service in prod), with DKIM. It outlives the platform like the certificate: the
# verification records stay valid, and the SES sandbox request (a console step) is made once. The sending role is in stacks/platform.
module "ses" {
  source = "../../modules/ses-identity"

  domain_name = var.domain_name
  zone_id     = data.aws_route53_zone.this.zone_id
}

# The S3 buckets of the observability stacks (stage and prod), per backend: they keep the data across destroys of the platform. The
# roles that use them are in stacks/platform.
module "observability_buckets" {
  source = "../../modules/observability-buckets"

  name        = var.name
  suffix      = var.observability_bucket_suffix
  stacks      = var.observability_stacks
  backends    = var.observability_backends
  expiry_days = var.observability_expiry_days
}
