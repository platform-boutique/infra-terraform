# One ElastiCache Serverless cache (engine Valkey) with its own access control, for one environment (INFRA-PLAN 5.7, I-12).
#
#   pods (Cilium overlay) --leave through the node--> pool security group --6379,6380--> cache security group --> serverless cache (3 zones)
#
# - Reachable only from the node pool's security group given here; TLS is always on (serverless).
# - Access control is a Valkey user group with exactly one user. A VALKEY user group needs no "default" user, so nothing else can sign in.
# - The password is generated here by an ephemeral resource and passed only through write-only arguments, to the user and to a Secrets
#   Manager secret with a fixed name: it is never in Git, in the plan, in the state or in an output. To set a new one, raise
#   password_version (both are written again). Raise it too if an apply failed between the two writes: they would not match.
# - Host, port and user name are written as plain Parameter Store String parameters, the contract with GitOps.

resource "aws_kms_key" "this" {
  #checkov:skip=CKV2_AWS_64:The default key policy is intended: it delegates to IAM (account root), and the only other principals (ElastiCache, the External Secrets role) get access through their own IAM policies.
  description             = "${var.identifier} cache: data at rest and the password secret"
  enable_key_rotation     = true
  deletion_window_in_days = 7

  tags = var.tags
}

resource "aws_kms_alias" "this" {
  name          = "alias/${var.identifier}-cache"
  target_key_id = aws_kms_key.this.key_id
}

resource "aws_security_group" "this" {
  #checkov:skip=CKV2_AWS_5:Attached to the serverless cache below (security_group_ids), which Checkov does not recognise.
  name_prefix = "${var.identifier}-cache-"
  description = "Cache ${var.identifier}: Valkey from its node pool only"
  vpc_id      = var.vpc_id

  tags = merge(var.tags, { Name = "${var.identifier}-cache" })

  lifecycle {
    create_before_destroy = true
  }
}

# 6379 is the cache's endpoint, 6380 its reader endpoint. No egress rule: the cache opens no connection of its own.
resource "aws_vpc_security_group_ingress_rule" "valkey" {
  for_each = toset(["6379", "6380"])

  security_group_id            = aws_security_group.this.id
  description                  = "Valkey from the node pool"
  referenced_security_group_id = var.client_security_group_id
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
  ip_protocol                  = "tcp"
}

# Letters and digits only: the password goes into a connection string where a comma would end it.
ephemeral "random_password" "this" {
  length  = 48
  special = false
}

resource "aws_elasticache_user" "this" {
  user_id              = var.identifier
  user_name            = var.identifier
  engine               = "valkey"
  access_string        = var.access_string
  passwords_wo         = ephemeral.random_password.this.result
  passwords_wo_version = var.password_version

  tags = var.tags
}

resource "aws_elasticache_user_group" "this" {
  user_group_id = var.identifier
  engine        = "valkey"
  user_ids      = [aws_elasticache_user.this.user_id]

  tags = var.tags
}

resource "aws_elasticache_serverless_cache" "this" {
  name                 = var.identifier
  description          = "${var.identifier}: carts"
  engine               = "valkey"
  major_engine_version = var.major_engine_version
  kms_key_id           = aws_kms_key.this.arn
  subnet_ids           = var.subnet_ids
  security_group_ids   = [aws_security_group.this.id]
  user_group_id        = aws_elasticache_user_group.this.user_group_id

  tags = var.tags
}

resource "aws_secretsmanager_secret" "this" {
  #checkov:skip=CKV2_AWS_57:The password is replaced by raising password_version; the platform is rebuilt often, which also replaces it.
  name        = var.secret_name
  description = "User and password of the ${var.identifier} cache"
  kms_key_id  = aws_kms_key.this.arn

  # Deleted at once: the next build of the platform creates a secret with the same name.
  recovery_window_in_days = 0

  tags = var.tags
}

resource "aws_secretsmanager_secret_version" "this" {
  secret_id = aws_secretsmanager_secret.this.id
  secret_string_wo = jsonencode({
    username = aws_elasticache_user.this.user_name
    password = ephemeral.random_password.this.result
  })
  secret_string_wo_version = var.password_version
}

locals {
  connection_parameters = {
    host     = aws_elasticache_serverless_cache.this.endpoint[0].address
    port     = tostring(aws_elasticache_serverless_cache.this.endpoint[0].port)
    username = aws_elasticache_user.this.user_name
  }
}

resource "aws_ssm_parameter" "connection" {
  #checkov:skip=CKV2_AWS_34:Host, port and user name are not secret (the password lives only in Secrets Manager); a String parameter keeps them readable by the plan role.
  for_each = toset(["host", "port", "username"])

  name        = "${var.connection_parameter_path}/${each.key}"
  description = "${var.identifier}: ${each.key} of the cache (not a secret)"
  type        = "String"
  value       = local.connection_parameters[each.key]

  tags = var.tags
}
