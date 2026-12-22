output "secret_arn" {
  description = "Secrets Manager secret with the user and password (JSON keys username and password)."
  value       = aws_secretsmanager_secret.this.arn
}

output "secret_name" {
  description = "Name of that secret."
  value       = aws_secretsmanager_secret.this.name
}

output "kms_key_arn" {
  description = "Key that encrypts the cache and the secret: a reader of the secret needs kms:Decrypt on it."
  value       = aws_kms_key.this.arn
}

output "connection_parameter_path" {
  description = "Parameter Store path of the non-secret connection details."
  value       = var.connection_parameter_path
}
