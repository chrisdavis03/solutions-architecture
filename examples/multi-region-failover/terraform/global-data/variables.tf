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
  description = "The public domain name, e.g. example.com. With create_zone = true a public hosted zone is created for it; with create_zone = false an existing public zone for it is looked up. Checkout is served at checkout.<domain_name>."
  type        = string
}

variable "create_zone" {
  description = "true = this stack creates the public hosted zone for domain_name (tofu destroy deletes it). false = look up an existing zone by domain_name (you own the domain and have delegated it)."
  type        = bool
  default     = true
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
  description = "Raw execute-api host from the api_hostname output of terraform/app-primary. Used ONLY by the Route 53 health check, which must hit the origin directly. Falls back to the CNAME target when primary_record_target is empty. Required when enable_traffic is true."
  type        = string
  default     = ""
}

variable "secondary_api_hostname" {
  description = "Raw execute-api host from the api_hostname output of terraform/app-secondary. Falls back to the CNAME target when secondary_record_target is empty. Required when enable_traffic is true."
  type        = string
  default     = ""
}

variable "primary_record_target" {
  description = "CNAME target for the PRIMARY failover record. Set to custom_domain_target from terraform/app-primary (API Gateway custom domain target). Empty falls back to primary_api_hostname, which keeps the raw execute-api route working."
  type        = string
  default     = ""
}

variable "secondary_record_target" {
  description = "CNAME target for the SECONDARY failover record. Set to custom_domain_target from terraform/app-secondary. Empty falls back to secondary_api_hostname."
  type        = string
  default     = ""
}

variable "enable_custom_domain" {
  description = "Create ACM certificates (one per region) and their DNS validation records for the checkout hostname. Keep false until the hosted zone is publicly delegated: ACM DNS validation cannot complete while the domain does not resolve publicly, and the apply would block."
  type        = bool
  default     = false
}

variable "checkout_hostname" {
  description = "Full hostname for the checkout custom domain, e.g. shop.example.com. Empty means checkout.<domain_name>. Must be a subdomain of domain_name for the ACM certificate and records to be valid."
  type        = string
  default     = ""

  validation {
    condition     = var.checkout_hostname == "" || can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.checkout_hostname))
    error_message = "checkout_hostname must be empty or a lowercase hostname such as checkout.example.com."
  }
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
