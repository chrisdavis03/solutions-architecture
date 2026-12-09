output "api_endpoint" {
  description = "Default execute-api endpoint for the secondary region's HTTP API."
  value       = module.app.api_endpoint
}

output "api_hostname" {
  description = "Host part of api_endpoint. Set as primary_api_hostname or secondary_api_hostname in terraform/global-data."
  value       = module.app.api_hostname
}

output "custom_domain_target" {
  description = "Regional custom domain target (d-xxxx.execute-api.<region>.amazonaws.com). Set as primary_record_target or secondary_record_target in global-data. Null until checkout_fqdn and certificate_arn are set."
  value       = module.app.custom_domain_target
}
