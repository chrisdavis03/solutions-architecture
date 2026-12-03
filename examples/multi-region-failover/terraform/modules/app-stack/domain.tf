# Regional API Gateway custom domain for checkout_fqdn, mapped to the $default
# stage. Created only when both checkout_fqdn and certificate_arn are set, so an
# empty default keeps the stack on the raw execute-api endpoint.
#
# The certificate must be in this stack's region. The regional endpoint routes
# by the Host header, so the failover record has to point at this domain's
# target_domain_name (see the custom_domain_target output).

locals {
  custom_domain_enabled = var.checkout_fqdn != "" && var.certificate_arn != ""
}

resource "aws_apigatewayv2_domain_name" "this" {
  count = local.custom_domain_enabled ? 1 : 0

  domain_name = var.checkout_fqdn

  domain_name_configuration {
    certificate_arn = var.certificate_arn
    endpoint_type   = "REGIONAL"
    security_policy = "TLS_1_2"
  }
}

resource "aws_apigatewayv2_api_mapping" "this" {
  count = local.custom_domain_enabled ? 1 : 0

  api_id      = aws_apigatewayv2_api.this.id
  domain_name = aws_apigatewayv2_domain_name.this[0].id
  stage       = "$default"

  # API Gateway refuses to delete a stage that a base path mapping references.
  # Without this, destroy can remove the $default stage first and fail with
  # "Deleting stage $default failed ... remove all base path mappings".
  # The mapping must be destroyed before the stage.
  depends_on = [aws_apigatewayv2_stage.default]
}
