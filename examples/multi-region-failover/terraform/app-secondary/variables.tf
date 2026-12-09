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

variable "checkout_fqdn" {
  description = "Public checkout hostname (checkout_fqdn output of terraform/global-data). Empty leaves this stack without a custom domain. Must match the value used in terraform/global-data."
  type        = string
  default     = ""
}

variable "certificate_arn" {
  description = "ACM certificate ARN for checkout_fqdn in this stack's region (certificate_arn_* output of terraform/global-data). Empty leaves this stack without a custom domain."
  type        = string
  default     = ""
}
