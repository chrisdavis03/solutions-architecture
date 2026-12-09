# The public hosted zone for var.domain_name must already exist. It is created
# manually outside OpenTofu, must be public, and must match var.domain_name.
# This stack never creates or deletes the zone; it only looks it up.
#
# `tofu destroy` removes only the health check and failover records this stack
# owns. The hosted zone and any other records in it are left in place.
#
# The precondition on checkout_hostname lives here because this lookup is
# always evaluated, even with enable_traffic and enable_custom_domain false.
# Cross-variable validation blocks need Terraform 1.9+, and this root allows 1.6.
data "aws_route53_zone" "this" {
  name         = var.domain_name
  private_zone = false

  lifecycle {
    precondition {
      condition = (
        var.checkout_hostname == "" ||
        lower(trimsuffix(var.checkout_hostname, ".")) == lower(var.domain_name) ||
        endswith(lower(trimsuffix(var.checkout_hostname, ".")), ".${lower(var.domain_name)}")
      )
      error_message = "checkout_hostname must be empty, equal to domain_name, or a subdomain of domain_name (for example checkout.${var.domain_name})."
    }
  }
}

locals {
  checkout_fqdn = lower(trimsuffix(var.checkout_hostname != "" ? var.checkout_hostname : "checkout.${var.domain_name}", "."))
  zone_id       = data.aws_route53_zone.this.zone_id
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

  zone_id        = local.zone_id
  name           = local.checkout_fqdn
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
      error_message = "secondary_api_hostname must be set when enable_traffic is true (use the api_hostname output of terraform/app-secondary)."
    }
  }
}

# Custom domain (built when enable_custom_domain is true). Each app stack creates
# an API Gateway regional custom domain for checkout_fqdn with the certificate
# from acm.tf in its own region, and a $default API mapping. Once the failover
# records point at those custom domain targets (primary_record_target and
# secondary_record_target), clients see a valid certificate for the checkout
# hostname. The health check still uses the raw execute-api hostname, which
# needs no custom domain.
