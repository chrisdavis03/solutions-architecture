# ACM certificates for the checkout custom domain, one per API region.
# API Gateway regional custom domains need a certificate in the same region as
# the API, so each region gets its own certificate. Both use DNS validation in
# the same public zone, so the validation CNAMEs are created here and ACM
# completes validation without manual steps.
#
# Gated by enable_custom_domain. Keep it false until the zone is publicly
# delegated: validation cannot finish while the domain does not resolve.

locals {
  # Certificate and DNS records must sit under the zone managed here.
  checkout_in_zone = local.checkout_fqdn == var.domain_name || endswith(local.checkout_fqdn, ".${var.domain_name}")
}

resource "aws_acm_certificate" "primary" {
  count    = var.enable_custom_domain ? 1 : 0
  provider = aws.primary

  domain_name       = local.checkout_fqdn
  validation_method = "DNS"

  tags = {
    Name = "mrf-checkout-primary"
  }

  lifecycle {
    create_before_destroy = true

    precondition {
      condition     = local.checkout_in_zone
      error_message = "checkout_hostname must equal domain_name or be a subdomain of it (checkout_hostname = ${local.checkout_fqdn}, domain_name = ${var.domain_name})."
    }
  }
}

resource "aws_acm_certificate" "secondary" {
  count    = var.enable_custom_domain ? 1 : 0
  provider = aws.secondary

  domain_name       = local.checkout_fqdn
  validation_method = "DNS"

  tags = {
    Name = "mrf-checkout-secondary"
  }

  lifecycle {
    create_before_destroy = true

    precondition {
      condition     = local.checkout_in_zone
      error_message = "checkout_hostname must equal domain_name or be a subdomain of it (checkout_hostname = ${local.checkout_fqdn}, domain_name = ${var.domain_name})."
    }
  }
}

locals {
  # Both certificates cover the same domain, so their DNS validation CNAMEs are
  # identical (derived from the account and domain). One record set serves both.
  # The first domain_validation_options entry is used; a single-domain
  # certificate has exactly one. tolist() is needed because the attribute is a set.
  cert_validation_primary   = var.enable_custom_domain ? tolist(aws_acm_certificate.primary[0].domain_validation_options)[0] : null
  cert_validation_secondary = var.enable_custom_domain ? tolist(aws_acm_certificate.secondary[0].domain_validation_options)[0] : null
}

# One deduped DNS validation record for both regional certificates. Two resources
# would both own the same record and fight over it. This single resource owns it.
# allow_overwrite covers a record that already exists.
#
# for_each is not used: its keys (the resource_record_name values) are only known
# after the certificates are created, and OpenTofu rejects that at plan time. A
# count gated by enable_custom_domain has a static key set.
resource "aws_route53_record" "cert_validation" {
  count = var.enable_custom_domain ? 1 : 0

  zone_id         = local.zone_id
  name            = local.cert_validation_primary.resource_record_name
  type            = local.cert_validation_primary.resource_record_type
  ttl             = 60
  records         = [local.cert_validation_primary.resource_record_value]
  allow_overwrite = true

  lifecycle {
    # Guard the sharing assumption: the secondary certificate must produce the
    # same CNAME, otherwise one record cannot validate both.
    precondition {
      condition = (
        local.cert_validation_secondary.resource_record_name == local.cert_validation_primary.resource_record_name &&
        local.cert_validation_secondary.resource_record_value == local.cert_validation_primary.resource_record_value
      )
      error_message = "The primary and secondary ACM certificates produced different DNS validation records; a single shared record cannot validate both."
    }
  }
}

resource "aws_acm_certificate_validation" "primary" {
  count    = var.enable_custom_domain ? 1 : 0
  provider = aws.primary

  certificate_arn         = aws_acm_certificate.primary[0].arn
  validation_record_fqdns = [aws_route53_record.cert_validation[0].fqdn]
}

resource "aws_acm_certificate_validation" "secondary" {
  count    = var.enable_custom_domain ? 1 : 0
  provider = aws.secondary

  certificate_arn         = aws_acm_certificate.secondary[0].arn
  validation_record_fqdns = [aws_route53_record.cert_validation[0].fqdn]
}
