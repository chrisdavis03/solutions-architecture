output "checkout_fqdn" {
  description = "Public checkout hostname, checkout.<domain_name> (or checkout_hostname). Set even when enable_custom_domain is false."
  value       = module.global_data.checkout_fqdn
}

output "orders_table_name" {
  description = "Orders Global Table name."
  value       = module.global_data.orders_table_name
}

output "inventory_table_name" {
  description = "Inventory Global Table name."
  value       = module.global_data.inventory_table_name
}

output "certificate_arn_primary" {
  description = "ACM certificate ARN for checkout_fqdn in the primary region. Null when enable_custom_domain is false."
  value       = module.global_data.certificate_arn_primary
}

output "certificate_arn_secondary" {
  description = "ACM certificate ARN for checkout_fqdn in the secondary region. Null when enable_custom_domain is false."
  value       = module.global_data.certificate_arn_secondary
}

output "primary_api_endpoint" {
  description = "Default execute-api endpoint of the primary region's HTTP API."
  value       = module.app_primary.api_endpoint
}

output "secondary_api_endpoint" {
  description = "Default execute-api endpoint of the secondary region's HTTP API."
  value       = module.app_secondary.api_endpoint
}

output "primary_custom_domain_target" {
  description = "Regional custom domain target in the primary region. Null when enable_custom_domain is false."
  value       = module.app_primary.custom_domain_target
}

output "secondary_custom_domain_target" {
  description = "Regional custom domain target in the secondary region. Null when enable_custom_domain is false."
  value       = module.app_secondary.custom_domain_target
}

output "primary_health_check_id" {
  description = "Route 53 health check ID for the primary. Null when enable_traffic is false."
  value       = module.traffic.primary_health_check_id
}
