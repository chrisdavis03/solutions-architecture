# Regional API Gateway custom domain for checkout_fqdn, mapped to the $default
# stage. Created when enable_custom_domain is true. That flag is a known boolean,
# so it can safely drive `count`. checkout_fqdn and certificate_arn may be unknown
# at plan time (the certificate is created in the same apply), so they are only
# referenced inside the resource bodies, and a precondition enforces that both
# are set when the domain is enabled.
#
# The certificate must be in this stack's region. The regional endpoint routes
# by the Host header, so the failover record has to point at this domain's
# target_domain_name (see the custom_domain_target output).

resource "aws_apigatewayv2_domain_name" "this" {
  count = var.enable_custom_domain ? 1 : 0

  domain_name = var.checkout_fqdn

  domain_name_configuration {
    certificate_arn = var.certificate_arn
    endpoint_type   = "REGIONAL"
    security_policy = "TLS_1_2"
  }

  lifecycle {
    precondition {
      condition     = var.checkout_fqdn != "" && var.certificate_arn != ""
      error_message = "enable_custom_domain is true, so checkout_fqdn and certificate_arn must both be set (non-empty). Pass checkout_fqdn and certificate_arn from the global-data module, or set enable_custom_domain = false."
    }
  }
}

resource "aws_apigatewayv2_api_mapping" "this" {
  count = var.enable_custom_domain ? 1 : 0

  api_id      = aws_apigatewayv2_api.this.id
  domain_name = aws_apigatewayv2_domain_name.this[0].id
  stage       = "$default"

  # API Gateway refuses to delete a stage that a base path mapping references.
  # Without this, destroy can remove the $default stage first and fail with
  # "Deleting stage $default failed ... remove all base path mappings".
  # The mapping must be destroyed before the stage.
  depends_on = [aws_apigatewayv2_stage.default]
}
