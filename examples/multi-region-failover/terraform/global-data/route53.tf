# Public hosted zone for var.domain_name. Toggled by var.create_zone:
#   create_zone = true   this stack creates the zone. Point your registrar's NS
#                        records at the zone_name_servers output.
#   create_zone = false  this stack looks up an existing public zone instead.
#
# WARNING: with create_zone = true, `tofu destroy` deletes the zone and therefore
# all DNS in that domain. The same applies to any other records you add to it.
resource "aws_route53_zone" "this" {
  count = var.create_zone ? 1 : 0

  name = var.domain_name

  tags = {
    Name = "mrf-${var.domain_name}"
  }
}

data "aws_route53_zone" "this" {
  count = var.create_zone ? 0 : 1

  name         = var.domain_name
  private_zone = false
}

locals {
  checkout_fqdn = var.checkout_hostname != "" ? var.checkout_hostname : "checkout.${var.domain_name}"
  zone_id       = try(aws_route53_zone.this[0].zone_id, data.aws_route53_zone.this[0].zone_id)

  # CNAME targets for the failover records. The custom-domain target is preferred;
  # the ternary falls back to the raw execute-api host when it is empty, so setups
  # without a custom domain keep working. This is a ternary rather than coalesce:
  # coalesce errors when every argument is empty, and these locals are evaluated
  # on every plan, which would break the enable_traffic = false first apply.
  primary_record_target   = var.primary_record_target != "" ? var.primary_record_target : var.primary_api_hostname
  secondary_record_target = var.secondary_record_target != "" ? var.secondary_record_target : var.secondary_api_hostname
}

# Health check against the PRIMARY API's raw execute-api hostname, not checkout.<domain>
# and not the custom-domain target. checkout.<domain> resolves through these very
# records, so checking it would make the check depend on its own answer. The
# custom-domain target cannot be checked either: it only routes requests whose
# Host/SNI is checkout.<domain>, so a health check against it would not match.
# The raw execute-api host measures the origin directly.
#
# enable_sni = true because execute-api serves only its own certificate and
# needs the SNI hostname during the TLS handshake.
resource "aws_route53_health_check" "primary" {
  count = var.enable_traffic ? 1 : 0

  type              = "HTTPS"
  fqdn              = var.primary_api_hostname
  port              = 443
  resource_path     = "/healthz"
  request_interval  = var.health_check_interval
  failure_threshold = var.health_check_failure_threshold
  measure_latency   = false
  enable_sni        = true

  tags = {
    Name = "mrf-primary-healthz"
  }

  lifecycle {
    precondition {
      condition     = var.primary_api_hostname != ""
      error_message = "primary_api_hostname must be set when enable_traffic is true (use the api_hostname output of terraform/app-primary; the health check cannot use the custom-domain target)."
    }
  }
}

# PRIMARY record: answers while the health check passes.
resource "aws_route53_record" "checkout_primary" {
  count = var.enable_traffic ? 1 : 0

  zone_id         = local.zone_id
  name            = local.checkout_fqdn
  type            = "CNAME"
  ttl             = var.record_ttl
  records         = [local.primary_record_target]
  set_identifier  = "primary-${var.primary_region}"
  health_check_id = aws_route53_health_check.primary[0].id

  failover_routing_policy {
    type = "PRIMARY"
  }

  lifecycle {
    precondition {
      condition     = local.primary_record_target != ""
      error_message = "The PRIMARY record needs a target: set primary_record_target (custom_domain_target of terraform/app-primary) or primary_api_hostname."
    }
  }
}

# SECONDARY record: answers when the primary is unhealthy. No health check is
# attached, so Route 53 always treats it as available. If both regions are down,
# clients still get a (failing) answer rather than NXDOMAIN.
resource "aws_route53_record" "checkout_secondary" {
  count = var.enable_traffic ? 1 : 0

  zone_id        = local.zone_id
  name           = local.checkout_fqdn
  type           = "CNAME"
  ttl            = var.record_ttl
  records        = [local.secondary_record_target]
  set_identifier = "secondary-${var.secondary_region}"

  failover_routing_policy {
    type = "SECONDARY"
  }

  lifecycle {
    precondition {
      condition     = local.secondary_record_target != ""
      error_message = "The SECONDARY record needs a target: set secondary_record_target (custom_domain_target of terraform/app-secondary) or secondary_api_hostname."
    }
  }
}

# Custom domain flow (when enable_custom_domain is true, see acm.tf):
#   1. Each region gets an ACM certificate for checkout_fqdn, validated by DNS
#      records in this zone.
#   2. Each app stack gets an API Gateway regional custom domain with that
#      certificate, and maps it to its stage. The app stack's custom_domain_target
#      is the regional API Gateway hostname.
#   3. The failover CNAMEs above point at those custom_domain_target values, so
#      checkout_fqdn reaches the same routes in either region over valid TLS.
