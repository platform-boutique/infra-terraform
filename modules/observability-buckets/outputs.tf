output "bucket_names" {
  description = "Bucket names by <stack>-<backend>."
  value       = { for k, b in aws_s3_bucket.this : k => b.id }
}
