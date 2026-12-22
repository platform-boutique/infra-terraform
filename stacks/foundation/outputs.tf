output "certificate_arn" {
  description = "ARN of the certificate for the domain and *.domain (the platform finds it by domain name)."
  value       = module.certificate.certificate_arn
}

output "zone_id" {
  description = "Hosted zone of the domain."
  value       = data.aws_route53_zone.this.zone_id
}

output "ses_identity_arn" {
  description = "ARN of the SES domain identity (verified with DKIM) that email-service sends from."
  value       = module.ses.identity_arn
}

output "observability_bucket_names" {
  description = "Observability buckets by <stack>-<backend>."
  value       = module.observability_buckets.bucket_names
}
