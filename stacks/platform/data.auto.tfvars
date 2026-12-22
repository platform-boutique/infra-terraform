# Data services per environment (data.tf, INFRA-PLAN DB-3, DB-4, MT-9). Removing an entry switches that environment's database and cache
# off (I-16). Storage, engine version, backups and deletion protection are the database_* values of platform.auto.tfvars.

data_environments = {
  dev   = { node_pool = "nonprod", database_instance_class = "db.t4g.micro", database_multi_az = false }
  stage = { node_pool = "nonprod", database_instance_class = "db.t4g.micro", database_multi_az = false }
  prod  = { node_pool = "prod", database_instance_class = "db.t4g.small", database_multi_az = true }
}

environment_database_username = "postgres"

valkey_major_engine_version = "8"
# What cart-service needs (tested on a local Valkey cluster, not on ElastiCache): without cluster|nodes most writes fail.
valkey_access_string    = "on ~* +@read +@write +@connection -@dangerous +info +cluster|nodes"
valkey_password_version = 1
