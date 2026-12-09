data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  # Region in the stack name keeps IAM roles (account-global) and functions unique per region.
  stack = "${var.name_prefix}-${data.aws_region.current.name}"

  # Layout: examples/multi-region-failover/{lambda,terraform/modules/app-stack}.
  # From modules/app-stack, ../../../ resolves to examples/multi-region-failover.
  # Everything under lambda/ is zipped once and shared by every function.
  # Each function picks its handler by filename.
  lambda_source_dir = "${path.module}/../../../lambda"
  build_dir         = "${path.module}/../../../.build"

  # Sweeper only exists when enable_sweeper is true, so the for_each map
  # (and everything keyed on it) drops it when disabled.
  functions = merge(
    {
      checkout  = { module = "checkout", timeout = 10 }
      inventory = { module = "inventory", timeout = 5 }
      healthz   = { module = "healthz", timeout = 3 }
    },
    var.enable_sweeper ? { sweeper = { module = "sweeper", timeout = 60 } } : {}
  )
}
