output "identity_arn" {
  description = "ARN of the domain identity: the only resource a sender's policy needs to name."
  value       = aws_sesv2_email_identity.this.arn
}

output "domain_name" {
  description = "The verified domain."
  value       = var.domain_name
}
