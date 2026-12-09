#!/usr/bin/env bash
# Rebuild the multi-region-failover example after a teardown.
# Optionally runs the teardown first (--destroy), or only the teardown (--destroy-only).
# Never edits terraform.tfvars or any tracked file; values are passed as -var overrides.
# See README.md, section "Rebuild after teardown".
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_ROOT="terraform/env/dev"
ORDERS_TABLE="mrf-orders"
INVENTORY_TABLE="mrf-inventory"

DOMAIN="${DOMAIN:-}"
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
SECONDARY_REGION="${SECONDARY_REGION:-us-west-2}"
CHECKOUT_HOSTNAME="${CHECKOUT_HOSTNAME:-}"
TABLE_WAIT_SECONDS="${TABLE_WAIT_SECONDS:-600}"
CURL_RETRIES="${CURL_RETRIES:-20}"
FORCE="${FORCE:-0}"

DO_DESTROY=0
DO_DESTROY_ONLY=0
DRY_RUN=0
ASSUME_YES=0

usage() {
  cat <<'EOF'
Usage: ./rebuild.sh [--destroy | --destroy-only] [--dry-run] [--yes] [--help]

Rebuilds the multi-region-failover example after a teardown. One OpenTofu root
(terraform/env/dev) creates everything in a single apply: Global Tables,
certificates, both regional app stacks, and the failover records. The smoke
test runs after the apply.
--destroy-only runs the teardown and stops there; nothing is rebuilt.

Flags:
  --destroy       Run the teardown first (tofu destroy of terraform/env/dev), wait for
                  both tables to disappear in both regions, then rebuild.
  --destroy-only  Run the teardown only (same destroy), wait for the tables to
                  disappear, then exit 0. No apply and no smoke test.
                  Does not require empty state.
  --dry-run       Print every mutating command with a [dry-run] prefix and execute nothing.
  --yes           Skip the interactive "yes" confirmation prompt.
  --help          Print this help and exit.

--destroy and --destroy-only are mutually exclusive; passing both exits 1.
Without a destroy flag, rebuild mode requires terraform/env/dev to have empty state (see FORCE).

Environment:
  DOMAIN               Domain with an existing public Route 53 zone. Default: domain_name
                       parsed from terraform/env/dev/terraform.tfvars.
  PRIMARY_REGION       Default: us-east-1
  SECONDARY_REGION     Default: us-west-2
  CHECKOUT_HOSTNAME    Default: checkout.$DOMAIN
  TABLE_WAIT_SECONDS   Max wait per table, per region, for it to disappear (--destroy, --destroy-only).
                       Default: 600 (each of the 4 table/region pairs gets its own 600 s budget)
  CURL_RETRIES         Smoke-test attempts, 5 s apart. Default: 20
  FORCE=1              Rebuild even if terraform/env/dev already has state (rebuild mode only;
                       ignored in --dry-run).

Examples:
  ./rebuild.sh --dry-run --yes      Print the full rebuild plan, execute nothing.
  ./rebuild.sh --destroy-only       Tear down only; leaves the example empty.
  ./rebuild.sh --destroy            Tear down, then rebuild.

Never creates or deletes the hosted zone, and never edits terraform.tfvars.
EOF
}

die() { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }

for arg in "$@"; do
  case "$arg" in
    --destroy) DO_DESTROY=1 ;;
    --destroy-only) DO_DESTROY_ONLY=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --yes) ASSUME_YES=1 ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown argument: $arg (see --help)" ;;
  esac
done

if (( DO_DESTROY && DO_DESTROY_ONLY )); then
  die "--destroy and --destroy-only are mutually exclusive (see --help)"
fi

# run <cmd...>: print the command, then run it (only print in --dry-run).
# Commands run from EXAMPLE_DIR, so every tofu call uses -chdir=$ENV_ROOT.
run() {
  if (( DRY_RUN )); then
    echo "[dry-run] $*"
    return 0
  fi
  echo "+ $*"
  "$@"
}

parse_domain_from_tfvars() {
  local file="$EXAMPLE_DIR/$ENV_ROOT/terraform.tfvars"
  [[ -f "$file" ]] || return 0
  sed -n '/^[[:space:]]*domain_name[[:space:]]*=/{s/^[^"]*"\([^"]*\)".*/\1/p;q}' "$file"
}

resolve_config() {
  if [[ -z "$DOMAIN" ]]; then
    DOMAIN="$(parse_domain_from_tfvars)"
    [[ -n "$DOMAIN" ]] || die "DOMAIN is not set and domain_name could not be read from $ENV_ROOT/terraform.tfvars. Set DOMAIN=<your-domain>."
  fi
  DOMAIN="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')"
  DOMAIN="${DOMAIN%.}"
  CHECKOUT_HOSTNAME="${CHECKOUT_HOSTNAME:-checkout.$DOMAIN}"
  # Overrides keep the Terraform inputs in step with the values the script checked and polls.
  # Both feature flags are pinned to true so a local tfvars change cannot skip the custom domain or traffic.
  ROOT_VARS=(
    -var "domain_name=$DOMAIN"
    -var "checkout_hostname=$CHECKOUT_HOSTNAME"
    -var "primary_region=$PRIMARY_REGION"
    -var "secondary_region=$SECONDARY_REGION"
    -var "enable_custom_domain=true"
    -var "enable_traffic=true"
  )
  [[ "$TABLE_WAIT_SECONDS" =~ ^[0-9]+$ ]] || die "TABLE_WAIT_SECONDS must be a whole number of seconds"
  [[ "$CURL_RETRIES" =~ ^[1-9][0-9]*$ ]] || die "CURL_RETRIES must be a positive whole number"
}

ensure_init() {
  [[ -d "$EXAMPLE_DIR/$ENV_ROOT/.terraform" ]] || run tofu -chdir="$ENV_ROOT" init -input=false -no-color
}

preflight() {
  echo "Preflight"
  command -v tofu >/dev/null || die "tofu not found on PATH (install OpenTofu >= 1.6)"
  command -v aws >/dev/null || die "aws CLI not found on PATH"

  local ident
  if ! ident=$(aws sts get-caller-identity --output text 2>&1); then
    die "aws sts get-caller-identity failed; check your AWS credentials or profile: $ident"
  fi
  echo "    AWS account/identity: $ident"

  local zones name private found=0
  zones=$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN." \
    --query 'HostedZones[].[Name,Config.PrivateZone]' --output text 2>&1) \
    || die "route53 list-hosted-zones-by-name failed: $zones"
  while IFS=$'\t' read -r name private; do
    if [[ "${name%.}" == "$DOMAIN" && "$private" == "False" ]]; then
      found=1
    fi
  done <<< "$zones"
  if (( ! found )); then
    die "no public Route 53 hosted zone named $DOMAIN in this account. Create it, delegate its NS records at your registrar, then re-run. This script never creates the zone (see README, Prerequisites)."
  fi
  echo "    hosted zone: $DOMAIN (public)"

  if command -v dig >/dev/null; then
    local ns
    ns=$(dig +short NS "$DOMAIN" 2>/dev/null || true)
    grep -q awsdns <<< "$ns" \
      || die "$DOMAIN is not delegated to Route 53 (dig +short NS returned: ${ns:-nothing}). Set the zone's four awsdns NS records at your registrar, then wait for propagation."
    echo "    delegation: awsdns name servers found"
  else
    warn "dig not found; skipping the delegation check"
  fi

  ensure_init
}

# In rebuild mode the root must start with empty state.
state_guard() {
  local resources="" errors="" count msg errfile
  # stdout holds only resource addresses; stderr (errors and any warnings) goes to a separate file,
  # so a warning on a successful list can never be counted as a resource.
  errfile="$(mktemp)"
  if ! resources=$(tofu -chdir="$ENV_ROOT" state list 2>"$errfile"); then
    errors="$(cat "$errfile")"
    rm -f "$errfile"
    # A root that has never been applied has no state file at all. That is empty state, not an error.
    [[ "$errors" == *"No state file was found"* ]] && return 0
    if (( DRY_RUN )); then
      warn "$ENV_ROOT: could not list state in dry-run ($errors); state guard skipped"
      return 0
    fi
    die "$ENV_ROOT: 'tofu state list' failed: $errors"
  fi
  if [[ -s "$errfile" ]]; then
    cat "$errfile" >&2
  fi
  rm -f "$errfile"
  [[ -z "$resources" ]] && return 0

  count=$(grep -c . <<< "$resources")
  msg="$ENV_ROOT still has state ($count resources). Run ./rebuild.sh --destroy (or --destroy-only, then rebuild) first, or set FORCE=1 to rebuild on top of it."
  if (( DRY_RUN )); then
    warn "$msg (dry-run: continuing)"
  elif [[ "$FORCE" == "1" ]]; then
    warn "$msg (FORCE=1: continuing)"
  else
    die "$msg"
  fi
}

confirm() {
  if (( DRY_RUN || ASSUME_YES )); then
    return 0
  fi
  cat <<EOF

Target: domain=$DOMAIN  checkout=$CHECKOUT_HOSTNAME
        primary=$PRIMARY_REGION  secondary=$SECONDARY_REGION
EOF
  if (( DO_DESTROY_ONLY )); then
    cat <<EOF
Action: TEARDOWN ONLY. Nothing will be recreated; the script stops after the tables are gone.
DESTROY: everything in $ENV_ROOT: failover records and health check, both app stacks,
         certificates, and the Global Tables (with replicas).

EOF
  else
    if (( DO_DESTROY )); then
      cat <<EOF
Action: TEARDOWN, THEN REBUILD.
First DESTROY: everything in $ENV_ROOT (failover records and health check, both app stacks,
               certificates, and the Global Tables with replicas).
EOF
    else
      echo "Action: REBUILD."
    fi
    cat <<EOF
Then CREATE (one apply):
  - DynamoDB Global Tables $ORDERS_TABLE and $INVENTORY_TABLE (replicas in $SECONDARY_REGION)
  - two ACM certificates for $CHECKOUT_HOSTNAME (one per region, DNS-validated)
  - API Gateway HTTP APIs, Lambdas and custom domains in both regions
  - Route 53 health check and PRIMARY/SECONDARY failover records

EOF
  fi
  printf 'Type "yes" to continue: '
  local answer=""
  read -r answer || true
  [[ "$answer" == "yes" ]] || die "aborted: confirmation not given"
}

# Poll until describe-table reports ResourceNotFoundException (the table is gone).
wait_tables_gone() {
  local region table deadline err
  for region in "$PRIMARY_REGION" "$SECONDARY_REGION"; do
    for table in "$ORDERS_TABLE" "$INVENTORY_TABLE"; do
      if (( DRY_RUN )); then
        echo "[dry-run] poll: aws dynamodb describe-table --region $region --table-name $table until ResourceNotFoundException (timeout ${TABLE_WAIT_SECONDS}s)"
        continue
      fi
      # Per-table budget: each table/region pair gets its own TABLE_WAIT_SECONDS deadline.
      deadline=$(( SECONDS + TABLE_WAIT_SECONDS ))
      while true; do
        if err=$(aws dynamodb describe-table --region "$region" --table-name "$table" --output json 2>&1 >/dev/null); then
          echo "    $table in $region: still exists"
        elif [[ "$err" == *ResourceNotFoundException* ]]; then
          echo "    $table in $region: gone"
          break
        else
          echo "    $table in $region: unexpected error (will retry): $err"
        fi
        (( SECONDS < deadline )) || die "timed out after ${TABLE_WAIT_SECONDS}s waiting for $table in $region to disappear"
        sleep 15
      done
    done
  done
}

# Teardown: one destroy. OpenTofu removes the failover records and health check
# before the app stacks, and the custom domains before the certificates.
teardown() {
  echo "Teardown: destroying $ENV_ROOT"
  run tofu -chdir="$ENV_ROOT" destroy -input=false -no-color -auto-approve "${ROOT_VARS[@]}"

  echo "Waiting for tables to disappear in both regions"
  wait_tables_gone
}

smoke_test() {
  local url="https://$CHECKOUT_HOSTNAME/healthz" body="" i
  if (( DRY_RUN )); then
    echo "[dry-run] poll: curl -fsS $url up to $CURL_RETRIES times, 5 s apart"
    return 0
  fi
  for (( i = 1; i <= CURL_RETRIES; i++ )); do
    if body=$(curl -fsS --max-time 10 "$url" 2>&1); then
      echo "    attempt $i: $body"
      echo "Smoke test passed: $url"
      return 0
    fi
    echo "    attempt $i/$CURL_RETRIES failed"
    if (( i < CURL_RETRIES )); then
      sleep 5
    fi
  done
  die "smoke test failed after $CURL_RETRIES attempts. Last curl error: $body"
}

# Rebuild: one apply creates the whole stack. OpenTofu orders the work from the
# references in terraform/env/dev/main.tf.
rebuild() {
  echo "Apply: $ENV_ROOT (data, certificates, app stacks, traffic)"
  run tofu -chdir="$ENV_ROOT" apply -input=false -no-color -auto-approve "${ROOT_VARS[@]}"

  echo "Smoke test"
  smoke_test
}

main() {
  cd "$EXAMPLE_DIR"
  resolve_config
  preflight

  # Rebuild mode only: both destroy modes skip the guard (--destroy-only is how state gets emptied).
  if (( ! DO_DESTROY && ! DO_DESTROY_ONLY )); then
    echo "State guard (rebuild mode requires empty state)"
    state_guard
  fi

  confirm

  if (( DO_DESTROY || DO_DESTROY_ONLY )); then
    teardown
  fi

  if (( DO_DESTROY_ONLY )); then
    echo
    if (( DRY_RUN )); then
      echo "Dry run complete. Nothing was executed."
    else
      echo "Teardown complete. Nothing was recreated (--destroy-only)."
    fi
    return 0
  fi

  rebuild
  echo
  if (( DRY_RUN )); then
    echo "Dry run complete. Nothing was executed."
  else
    echo "Rebuild complete."
  fi
}

main
