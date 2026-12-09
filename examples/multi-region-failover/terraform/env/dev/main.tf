# One root for the whole example. A single `tofu apply` creates the Global
# Tables and certificates, both regional app stacks, and the failover records.
# OpenTofu orders the work from the references below:
#   global_data -> app_primary / app_secondary -> traffic
# The certificates are validated before the custom domains use them, and the
# failover records are created after both app stacks have their hostnames.

module "global_data" {
  source = "../../modules/global-data"

  providers = {
    aws           = aws
    aws.secondary = aws.secondary
  }

  domain_name          = var.domain_name
  checkout_hostname    = var.checkout_hostname
  primary_region       = var.primary_region
  secondary_region     = var.secondary_region
  orders_table_name    = var.orders_table_name
  inventory_table_name = var.inventory_table_name
  enable_custom_domain = var.enable_custom_domain
}

locals {
  # Custom domain inputs for the app stacks. An empty value keeps a stack on its
  # raw execute-api endpoint, so enable_custom_domain = false creates no
  # certificates and no custom domains.
  checkout_fqdn = var.enable_custom_domain ? module.global_data.checkout_fqdn : ""

  certificate_arn_primary = (
    var.enable_custom_domain && module.global_data.certificate_arn_primary != null
    ? module.global_data.certificate_arn_primary
    : ""
  )

  certificate_arn_secondary = (
    var.enable_custom_domain && module.global_data.certificate_arn_secondary != null
    ? module.global_data.certificate_arn_secondary
    : ""
  )

  # Custom domain targets for the failover records. Null (no custom domain)
  # becomes "", which makes the traffic module fall back to the execute-api hostname.
  primary_custom_target = (
    module.app_primary.custom_domain_target != null ? module.app_primary.custom_domain_target : ""
  )

  secondary_custom_target = (
    module.app_secondary.custom_domain_target != null ? module.app_secondary.custom_domain_target : ""
  )
}

# Primary app stack (default provider, sweeper off).
module "app_primary" {
  source = "../../modules/app-stack"

  providers = {
    aws = aws
  }

  name_prefix          = var.name_prefix
  orders_table_name    = var.orders_table_name
  inventory_table_name = var.inventory_table_name
  orders_table_arn     = module.global_data.orders_table_arn
  inventory_table_arn  = module.global_data.inventory_table_arn
  enable_sweeper       = false
  log_level            = var.log_level
  log_retention_days   = var.log_retention_days
  enable_custom_domain = var.enable_custom_domain
  checkout_fqdn        = local.checkout_fqdn
  certificate_arn      = local.certificate_arn_primary
}

# Secondary app stack. The module's default provider is the secondary region.
# Sweeper on, so only one region promotes pending orders.
module "app_secondary" {
  source = "../../modules/app-stack"

  providers = {
    aws = aws.secondary
  }

  name_prefix          = var.name_prefix
  orders_table_name    = var.orders_table_name
  inventory_table_name = var.inventory_table_name
  orders_table_arn     = module.global_data.orders_table_arn
  inventory_table_arn  = module.global_data.inventory_table_arn
  enable_sweeper       = true
  log_level            = var.log_level
  log_retention_days   = var.log_retention_days
  enable_custom_domain = var.enable_custom_domain
  checkout_fqdn        = local.checkout_fqdn
  certificate_arn      = local.certificate_arn_secondary
}

# Health check and failover records. Route 53 is global, so this module uses the
# default provider.
module "traffic" {
  source = "../../modules/traffic"

  providers = {
    aws = aws
  }

  enable_traffic   = var.enable_traffic
  zone_id          = module.global_data.zone_id
  checkout_fqdn    = module.global_data.checkout_fqdn
  primary_region   = var.primary_region
  secondary_region = var.secondary_region

  primary_api_hostname   = module.app_primary.api_hostname
  secondary_api_hostname = module.app_secondary.api_hostname

  primary_record_target   = var.primary_record_target != "" ? var.primary_record_target : local.primary_custom_target
  secondary_record_target = var.secondary_record_target != "" ? var.secondary_record_target : local.secondary_custom_target

  health_check_interval          = var.health_check_interval
  health_check_failure_threshold = var.health_check_failure_threshold
  record_ttl                     = var.record_ttl
}
