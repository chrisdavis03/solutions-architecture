variable "domain_name" {
  description = "The public domain name, e.g. example.com. The public hosted zone for it already exists (created manually) and is looked up, never created. Checkout is served at checkout.<domain_name> unless checkout_hostname overrides it."
  type        = string
}

variable "checkout_hostname" {
  description = "Full public hostname for checkout. Empty means checkout.<domain_name>. Must equal domain_name or be a subdomain of it. Changing it issues new certificates and repeats DNS validation."
  type        = string
  default     = ""
}

variable "primary_region" {
  description = "Region that serves traffic when healthy. Also the Global Table writer region for the demo."
  type        = string
  default     = "us-east-1"
}

variable "secondary_region" {
  description = "Warm-standby region. Holds a Global Table replica and takes traffic when the primary fails its health check."
  type        = string
  default     = "us-west-2"
}

variable "name_prefix" {
  description = "Prefix for every resource name. Region is appended automatically so the two regional app stacks can coexist in one account."
  type        = string
  default     = "mrf"
}

variable "orders_table_name" {
  description = "Name of the orders Global Table."
  type        = string
  default     = "mrf-orders"
}

variable "inventory_table_name" {
  description = "Name of the inventory Global Table."
  type        = string
  default     = "mrf-inventory"
}

variable "enable_custom_domain" {
  description = "Create one Regional ACM certificate per region for the checkout hostname (DNS-validated in the existing zone), and a regional API Gateway custom domain in each app stack. Set false to keep both app stacks on their raw execute-api endpoints and create no certificates."
  type        = bool
  default     = true
}

variable "enable_traffic" {
  description = "Create the Route 53 health check and the PRIMARY/SECONDARY failover records. Set false to create only the tables, certificates and app stacks. The hosted zone is still looked up either way."
  type        = bool
  default     = true
}

variable "log_level" {
  description = "LOG_LEVEL passed to the Lambda functions."
  type        = string
  default     = "INFO"
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for each function's log group."
  type        = number
  default     = 7
}

variable "health_check_interval" {
  description = "Seconds between Route 53 health checks. Valid values are 10 and 30."
  type        = number
  default     = 30
}

variable "health_check_failure_threshold" {
  description = "Consecutive failures before the primary is marked unhealthy. With a 30s interval, 3 means about 90s to fail over."
  type        = number
  default     = 3

  validation {
    condition     = var.health_check_failure_threshold >= 2 && var.health_check_failure_threshold <= 10
    error_message = "health_check_failure_threshold must be between 2 and 10 (Route 53 valid range)."
  }
}

variable "record_ttl" {
  description = "TTL in seconds for the failover CNAME records. Low TTL keeps clients from caching the old answer for long."
  type        = number
  default     = 60

  validation {
    condition     = var.record_ttl >= 60
    error_message = "record_ttl must be at least 60 seconds."
  }
}

variable "primary_record_target" {
  description = "Optional override for the PRIMARY failover CNAME target. Empty uses the primary app stack's custom domain target (or its execute-api hostname when no custom domain exists)."
  type        = string
  default     = ""
}

variable "secondary_record_target" {
  description = "Optional override for the SECONDARY failover CNAME target. Empty uses the secondary app stack's custom domain target (or its execute-api hostname when no custom domain exists)."
  type        = string
  default     = ""
}
