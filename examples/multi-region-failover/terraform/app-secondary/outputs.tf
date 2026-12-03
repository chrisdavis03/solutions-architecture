output "api_endpoint" {
  description = "Default execute-api endpoint for the secondary region's HTTP API."
  value       = module.app.api_endpoint
}

output "api_hostname" {
  description = "Host part of api_endpoint. Set as primary_api_hostname or secondary_api_hostname in terraform/global-data."
  value       = module.app.api_hostname
}

output "custom_domain_name" {
  description = "Custom domain served by this region's API. Empty when no custom domain is configured."
  value       = module.app.custom_domain_name
}

output "custom_domain_target" {
  description = "Regional API Gateway hostname for the custom domain. Set as the CNAME target in terraform/global-data (<region>_record_target). Empty when no custom domain is configured."
  value       = module.app.custom_domain_target
}

output "custom_domain_url" {
  description = "https URL of the custom domain. Empty when no custom domain is configured."
  value       = module.app.custom_domain_url
}
