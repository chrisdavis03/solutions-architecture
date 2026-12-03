variable "region" {
  description = "AWS region for the secondary stack."
  type        = string
  default     = "us-west-2"
}

variable "orders_table_name" {
  description = "Orders Global Table name. Must match the value used in terraform/global-data."
  type        = string
  default     = "mrf-orders"
}

variable "inventory_table_name" {
  description = "Inventory Global Table name. Must match the value used in terraform/global-data."
  type        = string
  default     = "mrf-inventory"
}

variable "checkout_hostname" {
  description = "Custom domain for this region's API, e.g. checkout.example.com. Must match checkout_hostname in terraform/global-data (empty there means checkout.<domain_name>). Empty here, or an empty certificate_arn, means no custom domain."
  type        = string
  default     = ""
}

variable "certificate_arn" {
  description = "ACM certificate ARN for checkout_hostname in this region. From the certificate_arn_secondary output of terraform/global-data (created when enable_custom_domain is true). Set together with checkout_hostname."
  type        = string
  default     = ""
}
