output "pool_security_group_ids" {
  description = "Security group of each pool (identity only, no rules): what the databases and caches admit, and what Karpenter's nodes of the pool get. Tagged platform.demo/pool=<pool>."
  value       = { for pool, sg in aws_security_group.pool : pool => sg.id }
}
