# A public ACM certificate for the domain and every host under it, validated through DNS. Public certificates cost nothing when they
# are used with a load balancer. Requested and validated with no clicking: the validation records are written into the hosted zone.

resource "aws_acm_certificate" "this" {
  #checkov:skip=CKV2_AWS_71:The wildcards are on purpose (INFRA-PLAN 5.5): one certificate for every host of the platform and the shop. The main name is the apex, without a wildcard.
  domain_name               = var.domain_name
  subject_alternative_names = concat(["*.${var.domain_name}"], var.additional_names)
  validation_method         = "DNS"

  tags = var.tags

  lifecycle {
    create_before_destroy = true
  }
}

# The apex and the first wildcard are validated by the same record, hence the key by domain name and allow_overwrite.
resource "aws_route53_record" "validation" {
  for_each = {
    for o in aws_acm_certificate.this.domain_validation_options : o.domain_name => {
      name   = o.resource_record_name
      type   = o.resource_record_type
      record = o.resource_record_value
    }
  }

  zone_id         = var.zone_id
  name            = each.value.name
  type            = each.value.type
  records         = [each.value.record]
  ttl             = 60
  allow_overwrite = true
}

# Waits until ACM has seen the records and issued the certificate (a few minutes).
resource "aws_acm_certificate_validation" "this" {
  certificate_arn         = aws_acm_certificate.this.arn
  validation_record_fqdns = [for r in aws_route53_record.validation : r.fqdn]
}
