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

output "custom_domain_name" {
  description = "Custom domain served by this API (checkout_hostname). Empty when no custom domain is created."
  value       = try(aws_apigatewayv2_domain_name.this[0].domain_name, "")
}

output "custom_domain_target" {
  description = "Regional API Gateway hostname that the custom domain's CNAME must point to. Feed to global-data as primary_record_target or secondary_record_target. Empty when no custom domain is created."
  value       = try(aws_apigatewayv2_domain_name.this[0].domain_name_configuration[0].target_domain_name, "")
}

output "custom_domain_url" {
  description = "https URL of the custom domain. Empty when no custom domain is created."
  value       = local.custom_domain_enabled ? "https://${var.checkout_hostname}" : ""

  # Always evaluated, unlike the count-gated domain resources, so a half-set pair fails here.
  precondition {
    condition     = (var.checkout_hostname != "") == (var.certificate_arn != "")
    error_message = "checkout_hostname and certificate_arn must be set together. Set both (from terraform/global-data outputs) or neither."
  }
}
