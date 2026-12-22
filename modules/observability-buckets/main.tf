# S3 buckets for the observability backends: one per stack (stage, prod) and per backend (Mimir blocks, Mimir ruler, Mimir alertmanager,
# Loki, Tempo, Pyroscope), so a role, a lifecycle rule or a mistake never reaches more than one backend of one stack.
#
# They live in stacks/foundation, not with the platform, so the data survives a destroy of the cluster (INFRA-PLAN OB-8). The backends
# enforce the retention (7 days); the expiry here is the safety net for the time the cluster is off. Nothing is versioned, so an expired
# object is gone. The IAM role of each stack is in stacks/platform (it trusts the cluster's OIDC provider, which is new every time) and
# builds the bucket names with the same rule: <name>-obs-<stack>-<backend>-<account id>.

data "aws_caller_identity" "current" {}

locals {
  buckets = {
    for pair in setproduct(var.stacks, var.backends) : "${pair[0]}-${pair[1]}" => {
      stack   = pair[0]
      backend = pair[1]
      name    = "${var.name}-obs-${pair[0]}-${pair[1]}-${data.aws_caller_identity.current.account_id}"
    }
  }
}

resource "aws_s3_bucket" "this" {
  #checkov:skip=CKV_AWS_145:SSE-S3 on purpose: seven days of telemetry, no customer-managed key to pay for, rotate or grant to every role.
  #checkov:skip=CKV_AWS_18:Access logging would need a second bucket to log into; these buckets hold seven days of telemetry and are used only by the backends.
  #checkov:skip=CKV_AWS_21:Versioning is off on purpose: objects expire after a few days and a version would only keep data longer than the retention allows.
  #checkov:skip=CKV_AWS_144:No replication: the data is telemetry that expires in days, and a second region would cost more than it protects.
  #checkov:skip=CKV2_AWS_62:No event notifications are needed: nothing reacts to these objects.
  for_each = local.buckets

  bucket = each.value.name

  tags = merge(var.tags, {
    Name    = each.value.name
    Stack   = each.value.stack
    Backend = each.value.backend
  })
}

# SSE-S3 (AWS-managed keys): no key to pay for or to grant, and no KMS request per object (the backends write many small objects).
resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  for_each = aws_s3_bucket.this

  bucket = each.value.id

  rule {
    bucket_key_enabled = true

    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each = aws_s3_bucket.this

  bucket = each.value.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "this" {
  for_each = aws_s3_bucket.this

  bucket = each.value.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "this" {
  for_each = aws_s3_bucket.this

  bucket = each.value.id

  rule {
    id     = "expire-after-${var.expiry_days}-days"
    status = "Enabled"

    filter {}

    expiration {
      days = var.expiry_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

# Only TLS: the backends reach S3 through the VPC gateway endpoint over HTTPS anyway; this refuses the rest.
data "aws_iam_policy_document" "tls_only" {
  for_each = aws_s3_bucket.this

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [each.value.arn, "${each.value.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "tls_only" {
  for_each = aws_s3_bucket.this

  bucket = each.value.id
  policy = data.aws_iam_policy_document.tls_only[each.key].json

  depends_on = [aws_s3_bucket_public_access_block.this]
}
