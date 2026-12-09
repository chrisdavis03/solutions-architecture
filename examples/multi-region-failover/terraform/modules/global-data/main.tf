# The public hosted zone for var.domain_name must already exist. It is created
# manually outside OpenTofu, must be public, and must match var.domain_name.
# This module never creates or deletes the zone; it only looks it up.
#
# The zone lookup is unconditional, so the zone must exist even when
# enable_custom_domain and enable_traffic are both false.
#
# The precondition on checkout_hostname lives here because this lookup is
# always evaluated, even with enable_custom_domain false.
# Cross-variable validation blocks need Terraform 1.9+, and this configuration
# allows 1.6.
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
