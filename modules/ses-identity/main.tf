# A verified SES domain identity with Easy DKIM, verified through records in the domain's hosted zone: no clicking and no e-mail to
# open. Sending stays in the SES sandbox (verified recipients only) until AWS grants production access; that is a request in the console.

resource "aws_sesv2_email_identity" "this" {
  email_identity = var.domain_name

  dkim_signing_attributes {
    next_signing_key_length = "RSA_2048_BIT"
  }

  tags = var.tags
}

# Easy DKIM: three CNAME records, one per signing key. The tokens are known only after the identity exists, but their number is fixed.
resource "aws_route53_record" "dkim" {
  count = 3

  zone_id         = var.zone_id
  name            = "${aws_sesv2_email_identity.this.dkim_signing_attributes[0].tokens[count.index]}._domainkey.${var.domain_name}"
  type            = "CNAME"
  ttl             = 600
  records         = ["${aws_sesv2_email_identity.this.dkim_signing_attributes[0].tokens[count.index]}.dkim.amazonses.com"]
  allow_overwrite = true
}
