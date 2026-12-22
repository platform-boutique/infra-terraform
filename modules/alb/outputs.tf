output "dns_name" {
  description = "DNS name AWS gives the load balancer: the platform's address while there is no domain."
  value       = aws_lb.this.dns_name
}

output "zone_id" {
  description = "Route 53 zone ID of the load balancer (alias records need it)."
  value       = aws_lb.this.zone_id
}

output "arn" {
  description = "ARN of the load balancer."
  value       = aws_lb.this.arn
}

output "target_group_arns" {
  description = "ARN of the target group of each gateway: what the Load Balancer Controller may register nodes in."
  value       = { for name, tg in aws_lb_target_group.gateway : name => tg.arn }
}

output "security_group_id" {
  description = "Security group of the load balancer."
  value       = aws_security_group.alb.id
}
