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
  checkout_fqdn = "checkout.${var.domain_name}"
  zone_id       = try(aws_route53_zone.this[0].zone_id, data.aws_route53_zone.this[0].zone_id)
}

# Health check against the PRIMARY API's execute-api hostname, not checkout.<domain>.
# checkout.<domain> resolves through these very records, so checking it would
# make the check depend on its own answer. Checking the origin directly is the
# only way to measure the primary.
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
      error_message = "primary_api_hostname must be set when enable_traffic is true (use the api_hostname output of terraform/app-primary)."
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
  records         = [var.primary_api_hostname]
  set_identifier  = "primary-${var.primary_region}"
  health_check_id = aws_route53_health_check.primary[0].id

  failover_routing_policy {
    type = "PRIMARY"
  }

  lifecycle {
    precondition {
      condition     = var.primary_api_hostname != ""
      error_message = "primary_api_hostname must be set when enable_traffic is true."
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
  records        = [var.secondary_api_hostname]
  set_identifier = "secondary-${var.secondary_region}"

  failover_routing_policy {
    type = "SECONDARY"
  }

  lifecycle {
    precondition {
      condition     = var.secondary_api_hostname != ""
      error_message = "secondary_api_hostname must be set when enable_traffic is true (use the api_hostname output of terraform/app-secondary)."
    }
  }
}

# Not built in this example. Clients connecting to checkout.<domain> will see a
# TLS certificate mismatch, because execute-api only presents its own
# certificate for the default hostname. Serving checkout.<domain> properly needs
# an ACM certificate in each region plus an API Gateway custom domain name and
# API mapping. Treat that as the next step before any real client uses this host.
