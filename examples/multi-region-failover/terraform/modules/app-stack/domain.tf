# Regional API Gateway custom domain for checkout. Created only when both the
# hostname and the certificate are set. The pair check lives on the custom_domain_url
# output (see outputs.tf): a precondition on these count-gated resources would never run
# when one input is missing.
#
# The API mapping uses an empty api_mapping_key, so the hostname maps to the
# root of the stage. The existing /healthz, /inventory/{sku} and /checkout paths
# therefore keep their exact URLs under checkout.<domain>.
locals {
  custom_domain_enabled = var.checkout_hostname != "" && var.certificate_arn != ""
}

resource "aws_apigatewayv2_domain_name" "this" {
  count = local.custom_domain_enabled ? 1 : 0

  domain_name = var.checkout_hostname

  domain_name_configuration {
    certificate_arn = var.certificate_arn
    endpoint_type   = "REGIONAL"
    security_policy = "TLS_1_2"
  }
}

resource "aws_apigatewayv2_api_mapping" "this" {
  count = local.custom_domain_enabled ? 1 : 0

  api_id          = aws_apigatewayv2_api.this.id
  domain_name     = aws_apigatewayv2_domain_name.this[0].id
  stage           = aws_apigatewayv2_stage.default.name
  api_mapping_key = ""
}
