# The default provider is the primary region. Route 53 is global, and the
# primary app stack and the Global Table writer use it.
#
# The aws.secondary alias is the secondary region. It is passed to the
# global-data module for the secondary ACM certificate and to the secondary app
# stack. API Gateway regional custom domains need a certificate in the same
# region as their API, so each region gets its own certificate.
provider "aws" {
  region = var.primary_region
}

provider "aws" {
  alias  = "secondary"
  region = var.secondary_region
}
