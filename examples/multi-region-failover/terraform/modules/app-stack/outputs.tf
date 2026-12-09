output "api_endpoint" {
  description = "Default execute-api endpoint URL for this region's HTTP API (https://...)."
  value       = aws_apigatewayv2_api.this.api_endpoint
}

output "api_hostname" {
  description = "Host part of api_endpoint, without scheme. Used as the CNAME target in global-data."
  value       = trimprefix(aws_apigatewayv2_api.this.api_endpoint, "https://")
}

output "api_id" {
  description = "HTTP API ID."
  value       = aws_apigatewayv2_api.this.id
}

output "custom_domain_target" {
  description = "Regional target DNS name for the custom domain (d-xxxx.execute-api.<region>.amazonaws.com). Use as primary_record_target or secondary_record_target in global-data. Null when no custom domain is configured."
  value       = try(aws_apigatewayv2_domain_name.this[0].domain_name_configuration[0].target_domain_name, null)
}

output "custom_domain_hosted_zone_id" {
  description = "Route 53 hosted zone ID of the custom domain's regional target. Null when no custom domain is configured."
  value       = try(aws_apigatewayv2_domain_name.this[0].domain_name_configuration[0].hosted_zone_id, null)
}
