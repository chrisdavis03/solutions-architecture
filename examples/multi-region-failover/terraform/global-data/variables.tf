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

variable "domain_name" {
  description = "The public domain name, e.g. example.com. The public hosted zone for it already exists (created manually) and is looked up, never created. Checkout is served at checkout.<domain_name> unless checkout_hostname overrides it."
  type        = string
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

variable "enable_traffic" {
  description = "Create the health check and failover records. Keep false on the first apply (tables only). Set true after both app stacks are deployed and their api_hostname outputs are known. This avoids a circular dependency: records need hostnames that only exist after the app stacks apply."
  type        = bool
  default     = false
}

variable "primary_api_hostname" {
  description = "api_hostname output from terraform/app-primary. Used as the health check host and as the fallback CNAME target for the PRIMARY record when primary_record_target is empty. Required when enable_traffic is true."
  type        = string
  default     = "8n4eifjzc9.execute-api.us-east-1.amazonaws.com"
}

variable "secondary_api_hostname" {
  description = "api_hostname output from terraform/app-secondary. Used as the fallback CNAME target for the SECONDARY record when secondary_record_target is empty. Required when enable_traffic is true."
  type        = string
  default     = "j5ehlfn1rc.execute-api.us-west-2.amazonaws.com"
}

variable "health_check_interval" {
  description = "Seconds between Route 53 health checks. Valid values are 10 and 30."
  type        = number
  default     = 30

  validation {
    condition     = contains([10, 30], var.health_check_interval)
    error_message = "health_check_interval must be 10 or 30 (Route 53 supported values)."
  }
}

variable "health_check_failure_threshold" {
  description = "Consecutive failures before the primary is marked unhealthy. With a 30s interval, 3 means about 90s to fail over."
  type        = number
  default     = 3
}

variable "record_ttl" {
  description = "TTL in seconds for the failover CNAME records. Low TTL keeps clients from caching the old answer for long."
  type        = number
  default     = 60
}

variable "enable_custom_domain" {
  description = "Create one Regional ACM certificate per region for the checkout hostname, validated by DNS in the existing zone. Keep false until the zone is delegated. Set true before deploying the app stacks, which need the certificate ARNs from this stack's outputs."
  type        = bool
  default     = false
}

variable "checkout_hostname" {
  description = "Full public hostname for checkout. Empty means checkout.<domain_name>. Must equal domain_name or be a subdomain of it. Use the same value as checkout_fqdn in both app roots. Changing it issues new certificates, repeats DNS validation, and requires re-applying both app roots."
  type        = string
  default     = ""
}

variable "primary_record_target" {
  description = "CNAME target for the PRIMARY failover record. Use the custom_domain_target output of terraform/app-primary. Empty falls back to primary_api_hostname (the raw execute-api hostname)."
  type        = string
  default     = ""
}

variable "secondary_record_target" {
  description = "CNAME target for the SECONDARY failover record. Use the custom_domain_target output of terraform/app-secondary. Empty falls back to secondary_api_hostname (the raw execute-api hostname)."
  type        = string
  default     = ""
}
