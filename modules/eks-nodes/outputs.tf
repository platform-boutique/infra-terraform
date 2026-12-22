output "autoscaling_group_names" {
  description = "Auto Scaling groups by pool name (a map, so its keys are known when planning): the ALB module attaches its target group to them."
  value       = { for pool, group in module.node_group : pool => group.node_group_autoscaling_group_names[0] }
}

output "pool_security_group_ids" {
  description = "Security group of each pool (identity only, no rules): what the databases and caches admit, and what Karpenter's nodes of the pool get. Tagged platform.demo/pool=<pool>."
  value       = { for pool, sg in aws_security_group.pool : pool => sg.id }
}
