# ==================================================================================================================================
# Data services per environment (INFRA-PLAN 5.7): one PostgreSQL instance and one Valkey cache for each of dev, stage and prod that is switched on, each admitting
# only the security group of the node pool that runs the environment (MT-9). Which environments exist is data_environments: removing an
# entry switches its database and cache off (I-16). Connection details: <secrets_parameter_prefix>/<environment>/{rds,valkey}/*, read by
# the environment's SecretStore. Backstage's database is in main.tf.
# ==================================================================================================================================

module "environment_database" {
  source   = "../../modules/database"
  for_each = var.data_environments

  identifier                = "${var.name}-${each.key}"
  vpc_id                    = module.network.vpc_id
  subnet_ids                = module.network.private_subnet_ids
  client_security_group_ids = { (each.value.node_pool) = module.eks_nodes.pool_security_group_ids[each.value.node_pool] }
  multi_az                  = each.value.database_multi_az
  engine_version            = var.database_engine_version
  instance_class            = each.value.database_instance_class
  allocated_storage_gib     = var.database_allocated_storage_gib
  max_allocated_storage_gib = var.database_max_allocated_storage_gib
  database_name             = null # the in-cluster bootstrap job creates one database and user per service
  master_username           = var.environment_database_username
  backup_retention_days     = var.database_backup_retention_days
  deletion_protection       = var.database_deletion_protection
  skip_final_snapshot       = var.database_skip_final_snapshot
  log_retention_days        = var.log_retention_days
  connection_parameter_path = "${var.secrets_parameter_prefix}/${each.key}/rds"
}

module "environment_cache" {
  source   = "../../modules/valkey"
  for_each = var.data_environments

  identifier                = "${var.name}-${each.key}"
  vpc_id                    = module.network.vpc_id
  subnet_ids                = module.network.private_subnet_ids
  client_security_group_id  = module.eks_nodes.pool_security_group_ids[each.value.node_pool]
  major_engine_version      = var.valkey_major_engine_version
  access_string             = var.valkey_access_string
  password_version          = var.valkey_password_version
  secret_name               = "${trimprefix(var.secrets_parameter_prefix, "/")}/${each.key}/valkey"
  connection_parameter_path = "${var.secrets_parameter_prefix}/${each.key}/valkey"
}

locals {
  # What each environment's External Secrets role may read in Secrets Manager besides its parameters: its own database's master
  # password (for the bootstrap job) and its own cache's password.
  environment_secret_arns = {
    for env in keys(var.data_environments) : env => [
      module.environment_database[env].master_user_secret_arn,
      module.environment_cache[env].secret_arn,
    ]
  }
  environment_secret_kms_key_arns = {
    for env in keys(var.data_environments) : env => [
      module.environment_database[env].kms_key_arn,
      module.environment_cache[env].kms_key_arn,
    ]
  }
}
