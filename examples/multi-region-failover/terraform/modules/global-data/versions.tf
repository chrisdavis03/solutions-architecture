terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.60"
      # The secondary-region ACM certificate is created through this alias.
      # The calling root supplies it; this module never declares a provider block.
      configuration_aliases = [aws.secondary]
    }
  }
}
