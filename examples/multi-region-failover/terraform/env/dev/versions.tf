terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.60"
    }
    # Used by the app-stack module (Lambda zip packaging). Declared here so the
    # root lists every provider the configuration needs.
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }

  # Local state for the demo. Real use needs a remote backend (for example S3
  # with a DynamoDB lock table) so state is shared and locked. Do not commit *.tfstate.
  # backend "s3" {}
}
