output "controller_role_arn" {
  description = "IAM role of the Karpenter controller (annotation eks.amazonaws.com/role-arn on its service account)."
  value       = module.karpenter.iam_role_arn
}

output "service_account" {
  description = "namespace/name of the service account the controller role trusts."
  value       = var.service_account
}

output "queue_name" {
  description = "Name of the interruption queue (chart setting settings.interruptionQueue)."
  value       = module.karpenter.queue_name
}

output "queue_arn" {
  description = "ARN of the interruption queue."
  value       = module.karpenter.queue_arn
}

output "node_role_name" {
  description = "IAM role of the nodes Karpenter launches (EC2NodeClass spec.role)."
  value       = module.karpenter.node_iam_role_name
}

output "node_role_arn" {
  description = "ARN of that role."
  value       = module.karpenter.node_iam_role_arn
}

output "discovery_tag" {
  description = "Tag (key and value) on the private subnets and on the node security group that an EC2NodeClass selects them by."
  value       = { "karpenter.sh/discovery" = var.cluster_name }
}
