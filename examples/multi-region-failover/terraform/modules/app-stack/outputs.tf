output "api_endpoint" {
  description = "Default execute-api endpoint URL for this region's HTTP API (https://...)."
  value       = aws_apigatewayv2_api.this.api_endpoint
}

output "api_hostname" {
  description = "Host part of api_endpoint, without scheme. Used as the health check host and the fallback failover CNAME target in the env root."
  value       = trimprefix(aws_apigatewayv2_api.this.api_endpoint, "https://")
}

output "api_id" {
  description = "HTTP API ID."
  value       = aws_apigatewayv2_api.this.id
}

output "custom_domain_target" {
  description = "Regional target DNS name for the custom domain (d-xxxx.execute-api.<region>.amazonaws.com). Used as the failover record target in the env root. Null when no custom domain is configured."
  value       = try(aws_apigatewayv2_domain_name.this[0].domain_name_configuration[0].target_domain_name, null)
}
