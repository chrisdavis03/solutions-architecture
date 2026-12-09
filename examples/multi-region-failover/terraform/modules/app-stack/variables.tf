variable "name_prefix" {
  description = "Prefix for every resource name. Region is appended automatically so two regional stacks can coexist in one account."
  type        = string
  default     = "mrf"
}

variable "orders_table_name" {
  description = "Name of the orders table, set as the ORDERS_TABLE Lambda environment variable. Created by the global-data module."
  type        = string
  default     = "mrf-orders"
}

variable "inventory_table_name" {
  description = "Name of the inventory table, set as the INVENTORY_TABLE Lambda environment variable. Created by the global-data module."
  type        = string
  default     = "mrf-inventory"
}

variable "orders_table_arn" {
  description = "ARN of the orders DynamoDB table (from the global-data module)."
  type        = string
}

variable "inventory_table_arn" {
  description = "ARN of the inventory DynamoDB table (from the global-data module)."
  type        = string
}

variable "enable_sweeper" {
  description = "Deploy the sweeper Lambda and its 5-minute EventBridge schedule. Enable in one region only, or both regions will promote the same orders."
  type        = bool
  default     = false
}

variable "log_level" {
  description = "LOG_LEVEL passed to the Lambda functions."
  type        = string
  default     = "INFO"

  validation {
    condition     = contains(["DEBUG", "INFO", "WARNING", "ERROR"], var.log_level)
    error_message = "log_level must be one of DEBUG, INFO, WARNING, ERROR."
  }
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for each function's log group."
  type        = number
  default     = 7
}

variable "enable_custom_domain" {
  description = "Create the API Gateway custom domain and $default API mapping for this region. Must be true only when checkout_fqdn and certificate_arn are provided."
  type        = bool
  default     = false
}

variable "checkout_fqdn" {
  description = "Public hostname for the regional custom domain, e.g. checkout.example.com. Used only when enable_custom_domain is true. Must match the checkout_fqdn output of the global-data module."
  type        = string
  default     = ""
}

variable "certificate_arn" {
  description = "ARN of an ACM certificate for checkout_fqdn in THIS stack's region. Used only when enable_custom_domain is true. Use certificate_arn_primary or certificate_arn_secondary from the global-data module."
  type        = string
  default     = ""
}
