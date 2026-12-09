# Failover routing for checkout_fqdn: a health-checked PRIMARY record and a
# SECONDARY record. Both are gated by enable_traffic. When it is false this
# module creates nothing.
#
# `tofu destroy` removes only the health check and failover records this module
# owns. The hosted zone and any other records in it are left in place.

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
      error_message = "primary_api_hostname must be set when enable_traffic is true (the api_hostname output of the primary app stack)."
    }
  }
}

# PRIMARY record: answers while the health check passes.
resource "aws_route53_record" "checkout_primary" {
  count = var.enable_traffic ? 1 : 0

  zone_id         = var.zone_id
  name            = var.checkout_fqdn
  type            = "CNAME"
  ttl             = var.record_ttl
  records         = [var.primary_record_target != "" ? var.primary_record_target : var.primary_api_hostname]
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

  zone_id        = var.zone_id
  name           = var.checkout_fqdn
  type           = "CNAME"
  ttl            = var.record_ttl
  records        = [var.secondary_record_target != "" ? var.secondary_record_target : var.secondary_api_hostname]
  set_identifier = "secondary-${var.secondary_region}"

  failover_routing_policy {
    type = "SECONDARY"
  }

  lifecycle {
    precondition {
      condition     = var.secondary_api_hostname != ""
      error_message = "secondary_api_hostname must be set when enable_traffic is true (the api_hostname output of the secondary app stack)."
    }
  }
}

# Custom domains (built when enable_custom_domain is true). Each app stack creates
# an API Gateway regional custom domain for checkout_fqdn with the certificate
# from global-data in its own region. Once the failover records point at those
# custom domain targets (primary_record_target and secondary_record_target),
# clients see a valid certificate for the checkout hostname. The health check
# still uses the raw execute-api hostname, which needs no custom domain.
