output "primary_health_check_id" {
  description = "Route 53 health check ID for the primary. Null when enable_traffic is false."
  value       = var.enable_traffic ? aws_route53_health_check.primary[0].id : null
}
