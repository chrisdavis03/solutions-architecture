# Regional ACM certificates for the checkout hostname, one per region.
#
# API Gateway regional custom domains need a certificate in the same region as
# the API, so the primary certificate uses the default provider and the
# secondary certificate uses aws.secondary. Regional endpoints do not require
# us-east-1 (that restriction applies to edge-optimized endpoints only).
#
# Validation is DNS, written into the existing public zone (local.zone_id). Both
# certificates cover the same name, so ACM issues the same validation CNAME for
# each. The two records below therefore write identical values, and
# allow_overwrite lets the second one take over the first.
#
# Caveat: that identical-CNAME guarantee holds only while both certificates
# request the same domain-name set. Never add a SAN (subject alternative name)
# to only one of the two certificates. The two aws_route53_record resources
# would then write different validation values to the same RRSet on each apply,
# and they would fight over it and break auto-renewal. If you need more names,
# add them to both certificates and both for_each key sets together.
#
# Everything here is gated by enable_custom_domain. No hosted zone is created.

locals {
  # Keys are known at plan time, so the record resources can use for_each even
  # though the validation values are only known after the certificate exists.
  cert_validation_names = var.enable_custom_domain ? toset([local.checkout_fqdn]) : toset([])
}

# ---- Primary region (default provider) ----

resource "aws_acm_certificate" "primary" {
  count = var.enable_custom_domain ? 1 : 0

  domain_name       = local.checkout_fqdn
  validation_method = "DNS"

  tags = {
    Name = "mrf-checkout-${var.primary_region}"
  }
}

resource "aws_route53_record" "cert_validation_primary" {
  for_each = local.cert_validation_names

  zone_id         = local.zone_id
  allow_overwrite = true
  ttl             = 60

  name = one([for o in aws_acm_certificate.primary[0].domain_validation_options : o.resource_record_name if lower(o.domain_name) == lower(each.key)])
  type = one([for o in aws_acm_certificate.primary[0].domain_validation_options : o.resource_record_type if lower(o.domain_name) == lower(each.key)])
  records = [
    one([for o in aws_acm_certificate.primary[0].domain_validation_options : o.resource_record_value if lower(o.domain_name) == lower(each.key)]),
  ]
}

resource "aws_acm_certificate_validation" "primary" {
  count = var.enable_custom_domain ? 1 : 0

  certificate_arn         = aws_acm_certificate.primary[0].arn
  validation_record_fqdns = [for r in aws_route53_record.cert_validation_primary : r.fqdn]
}

# ---- Secondary region (aws.secondary) ----

resource "aws_acm_certificate" "secondary" {
  provider = aws.secondary
  count    = var.enable_custom_domain ? 1 : 0

  domain_name       = local.checkout_fqdn
  validation_method = "DNS"

  tags = {
    Name = "mrf-checkout-${var.secondary_region}"
  }
}

resource "aws_route53_record" "cert_validation_secondary" {
  for_each = local.cert_validation_names

  zone_id         = local.zone_id
  allow_overwrite = true
  ttl             = 60

  name = one([for o in aws_acm_certificate.secondary[0].domain_validation_options : o.resource_record_name if lower(o.domain_name) == lower(each.key)])
  type = one([for o in aws_acm_certificate.secondary[0].domain_validation_options : o.resource_record_type if lower(o.domain_name) == lower(each.key)])
  records = [
    one([for o in aws_acm_certificate.secondary[0].domain_validation_options : o.resource_record_value if lower(o.domain_name) == lower(each.key)]),
  ]
}

resource "aws_acm_certificate_validation" "secondary" {
  provider = aws.secondary
  count    = var.enable_custom_domain ? 1 : 0

  certificate_arn         = aws_acm_certificate.secondary[0].arn
  validation_record_fqdns = [for r in aws_route53_record.cert_validation_secondary : r.fqdn]
}
