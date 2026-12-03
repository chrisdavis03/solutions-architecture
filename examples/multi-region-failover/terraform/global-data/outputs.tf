output "inventory_table_name" {
  description = "Inventory table name. Pass to the app roots as inventory_table_name."
  value       = aws_dynamodb_table.inventory.name
}

output "inventory_table_arn" {
  description = "Inventory table ARN in the primary region."
  value       = aws_dynamodb_table.inventory.arn
}

output "orders_table_name" {
  description = "Orders table name. Pass to the app roots as orders_table_name."
  value       = aws_dynamodb_table.orders.name
}

output "orders_table_arn" {
  description = "Orders table ARN in the primary region."
  value       = aws_dynamodb_table.orders.arn
}

output "zone_name_servers" {
  description = "NS records to set at your registrar when this stack created the hosted zone (create_zone = true). Empty when an existing zone was looked up."
  value       = try(aws_route53_zone.this[0].name_servers, [])
}

output "checkout_fqdn" {
  description = "Public failover hostname, checkout.<domain_name>."
  value       = local.checkout_fqdn
}

output "primary_health_check_id" {
  description = "Route 53 health check ID for the primary. Null until enable_traffic is true."
  value       = try(aws_route53_health_check.primary[0].id, null)
}

# Feed these into the app roots as certificate_arn (see terraform/app-primary
# and terraform/app-secondary). Null until enable_custom_domain is true and the
# certificate has validated.
output "certificate_arn_primary" {
  description = "ACM certificate ARN for checkout_fqdn in the primary region. Pass to terraform/app-primary as certificate_arn. Null unless enable_custom_domain is true."
  value       = try(aws_acm_certificate_validation.primary[0].certificate_arn, null)
}

output "certificate_arn_secondary" {
  description = "ACM certificate ARN for checkout_fqdn in the secondary region. Pass to terraform/app-secondary as certificate_arn. Null unless enable_custom_domain is true."
  value       = try(aws_acm_certificate_validation.secondary[0].certificate_arn, null)
}
