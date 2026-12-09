output "inventory_table_name" {
  description = "Inventory table name. Passed to the app stacks as inventory_table_name."
  value       = aws_dynamodb_table.inventory.name
}

output "inventory_table_arn" {
  description = "Inventory table ARN in the primary region."
  value       = aws_dynamodb_table.inventory.arn
}

output "orders_table_name" {
  description = "Orders table name. Passed to the app stacks as orders_table_name."
  value       = aws_dynamodb_table.orders.name
}

output "orders_table_arn" {
  description = "Orders table ARN in the primary region."
  value       = aws_dynamodb_table.orders.arn
}

output "zone_id" {
  description = "Route 53 hosted zone ID for domain_name. Passed to the traffic module for the failover records and used by the certificate validation records."
  value       = local.zone_id
}

output "checkout_fqdn" {
  description = "Public failover hostname, checkout.<domain_name> (or checkout_hostname when set)."
  value       = local.checkout_fqdn
}

output "certificate_arn_primary" {
  description = "ACM certificate ARN for checkout_fqdn in the primary region. Passed to the primary app stack as certificate_arn. Null until enable_custom_domain is true and validation completes."
  value       = var.enable_custom_domain ? aws_acm_certificate_validation.primary[0].certificate_arn : null
}

output "certificate_arn_secondary" {
  description = "ACM certificate ARN for checkout_fqdn in the secondary region. Passed to the secondary app stack as certificate_arn. Null until enable_custom_domain is true and validation completes."
  value       = var.enable_custom_domain ? aws_acm_certificate_validation.secondary[0].certificate_arn : null
}
