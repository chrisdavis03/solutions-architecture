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

variable "enable_custom_domain" {
  description = "Create one Regional ACM certificate per region for the checkout hostname, validated by DNS in the existing zone. The app stacks then create their regional custom domains with these certificates."
  type        = bool
  default     = false
}

variable "checkout_hostname" {
  description = "Full public hostname for checkout. Empty means checkout.<domain_name>. Must equal domain_name or be a subdomain of it. Changing it issues new certificates and repeats DNS validation."
  type        = string
  default     = ""
}
