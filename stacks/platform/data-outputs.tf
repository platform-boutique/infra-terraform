# ---- Data services per environment (data.tf). Names and ARNs only, no secret values. ------------------------------------------------

output "environment_database_secret_arns" {
  description = "Per environment: the Secrets Manager secret RDS keeps the master password in (tag platform.demo/db=<name>-<environment>)."
  value       = { for env, m in module.environment_database : env => m.master_user_secret_arn }
}

output "environment_cache_secret_names" {
  description = "Per environment: the Secrets Manager secret with the cache's username and password."
  value       = { for env, m in module.environment_cache : env => m.secret_name }
}

output "environment_connection_parameter_paths" {
  description = "Per environment: the Parameter Store paths of the non-secret connection details of its database and cache."
  value = {
    for env in keys(var.data_environments) : env => {
      database = module.environment_database[env].connection_parameter_path
      cache    = module.environment_cache[env].connection_parameter_path
    }
  }
}
