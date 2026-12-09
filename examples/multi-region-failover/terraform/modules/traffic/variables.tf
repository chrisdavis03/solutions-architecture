variable "enable_traffic" {
  description = "Create the health check and failover records. Set false to create nothing in this module."
  type        = bool
  default     = false
}

variable "zone_id" {
  description = "Route 53 hosted zone ID that holds the failover records. Passed from the global-data module (zone_id output)."
  type        = string
}

variable "checkout_fqdn" {
  description = "Public failover hostname for the PRIMARY and SECONDARY records. Passed from the global-data module (checkout_fqdn output)."
  type        = string
}

variable "primary_region" {
  description = "Primary region. Used in the PRIMARY record's set_identifier."
  type        = string
  default     = "us-east-1"
}

variable "secondary_region" {
  description = "Secondary region. Used in the SECONDARY record's set_identifier."
  type        = string
  default     = "us-west-2"
}

variable "primary_api_hostname" {
  description = "Host part of the primary app stack's execute-api endpoint. Used as the health check host and as the fallback CNAME target for the PRIMARY record when primary_record_target is empty. Required when enable_traffic is true."
  type        = string
  default     = ""
}

variable "secondary_api_hostname" {
  description = "Host part of the secondary app stack's execute-api endpoint. Used as the fallback CNAME target for the SECONDARY record when secondary_record_target is empty. Required when enable_traffic is true."
  type        = string
  default     = ""
}

variable "primary_record_target" {
  description = "CNAME target for the PRIMARY failover record. Normally the primary app stack's custom_domain_target. Empty falls back to primary_api_hostname (the raw execute-api hostname)."
  type        = string
  default     = ""
}

variable "secondary_record_target" {
  description = "CNAME target for the SECONDARY failover record. Normally the secondary app stack's custom_domain_target. Empty falls back to secondary_api_hostname (the raw execute-api hostname)."
  type        = string
  default     = ""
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
