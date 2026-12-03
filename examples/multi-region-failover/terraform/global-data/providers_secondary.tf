# Secondary-region provider. The ACM certificate for API Gateway must live in the
# same region as the regional API, so the secondary certificate needs this alias.
# The default provider is the primary region and aws.primary is already defined
# in providers.tf.
provider "aws" {
  alias  = "secondary"
  region = var.secondary_region
}
