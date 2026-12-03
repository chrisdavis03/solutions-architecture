#!/usr/bin/env bash
# Rebuild the multi-region-failover example after a teardown.
# Optionally runs the teardown sequence first (--destroy), or only the teardown (--destroy-only).
# Never edits terraform.tfvars or any tracked file; values are passed as -var overrides.
# See README.md, section "Rebuild after teardown".
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GLOBAL_DIR="$EXAMPLE_DIR/terraform/global-data"
PRIMARY_DIR="$EXAMPLE_DIR/terraform/app-primary"
SECONDARY_DIR="$EXAMPLE_DIR/terraform/app-secondary"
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

Rebuilds the multi-region-failover example after a teardown, in dependency order:
data + certificates -> app stacks (primary, secondary) -> traffic -> smoke test.
--destroy-only runs the teardown and stops there; nothing is rebuilt.

Flags:
  --destroy       Run the teardown sequence first (traffic off, app stacks, data stack),
                  wait for both tables to disappear in both regions, then rebuild.
  --destroy-only  Run the teardown sequence only (same steps as --destroy), wait for the
                  tables to disappear, then exit 0. No rebuild step and no smoke test.
                  Does not require empty state.
  --dry-run       Print every mutating command with a [dry-run] prefix and execute nothing.
  --yes           Skip the interactive "yes" confirmation prompt.
  --help          Print this help and exit.

--destroy and --destroy-only are mutually exclusive; passing both exits 1.
Without a destroy flag, rebuild mode requires every root to have empty state (see FORCE).

Environment:
  DOMAIN               Domain with an existing public Route 53 zone. Default: domain_name
                       parsed from terraform/global-data/terraform.tfvars.
  PRIMARY_REGION       Default: us-east-1
  SECONDARY_REGION     Default: us-west-2
  CHECKOUT_HOSTNAME    Default: checkout.$DOMAIN
  TABLE_WAIT_SECONDS   Max wait for tables to disappear (--destroy, --destroy-only). Default: 600
  CURL_RETRIES         Smoke-test attempts, 5 s apart. Default: 20
  FORCE=1              Rebuild even if a root already has state (rebuild mode only; ignored
                       in --dry-run).

Examples:
  ./rebuild.sh --dry-run --yes      Print the full rebuild plan, execute nothing.
  ./rebuild.sh --destroy-only       Tear down only; leaves the example empty.
  ./rebuild.sh --destroy            Tear down, then rebuild.

Never creates or deletes the hosted zone, and never edits terraform.tfvars.
EOF
}

die() { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }
step() { echo; echo "==> $*"; }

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

# run <dir> <cmd...>: print the command, then run it in <dir> (only print in --dry-run).
run() {
  local dir=$1; shift
  local rel=${dir#"$EXAMPLE_DIR"/}
  if (( DRY_RUN )); then
    echo "[dry-run] (cd $rel) $*"
    return 0
  fi
  echo "+ (cd $rel) $*"
  (cd "$dir" && "$@")
}

# tofu_output <dir> <name>: read an output. Nothing is applied in --dry-run, so use a placeholder.
tofu_output() {
  if (( DRY_RUN )); then
    echo "<${1##*/} $2>"
    return 0
  fi
  (cd "$1" && tofu output -raw "$2")
}

parse_domain_from_tfvars() {
  local file="$GLOBAL_DIR/terraform.tfvars"
  [[ -f "$file" ]] || return 0
  sed -n '/^[[:space:]]*domain_name[[:space:]]*=/{s/^[^"]*"\([^"]*\)".*/\1/p;q}' "$file"
}

resolve_config() {
  if [[ -z "$DOMAIN" ]]; then
    DOMAIN="$(parse_domain_from_tfvars)"
    [[ -n "$DOMAIN" ]] || die "DOMAIN is not set and domain_name could not be read from terraform/global-data/terraform.tfvars. Set DOMAIN=<your-domain>."
  fi
  DOMAIN="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')"
  DOMAIN="${DOMAIN%.}"
  CHECKOUT_HOSTNAME="${CHECKOUT_HOSTNAME:-checkout.$DOMAIN}"
  # Overrides keep the Terraform inputs in step with the values the script checked and polls.
  GLOBAL_VARS=(-var "domain_name=$DOMAIN" -var "primary_region=$PRIMARY_REGION" -var "secondary_region=$SECONDARY_REGION")
  PRIMARY_VARS=(-var "region=$PRIMARY_REGION")
  SECONDARY_VARS=(-var "region=$SECONDARY_REGION")
  [[ "$TABLE_WAIT_SECONDS" =~ ^[0-9]+$ ]] || die "TABLE_WAIT_SECONDS must be a whole number of seconds"
  [[ "$CURL_RETRIES" =~ ^[1-9][0-9]*$ ]] || die "CURL_RETRIES must be a positive whole number"
}

ensure_init() {
  local dir=$1
  [[ -d "$dir/.terraform" ]] || run "$dir" tofu init -input=false -no-color
}

preflight() {
  step "Preflight"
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

  ensure_init "$GLOBAL_DIR"
  ensure_init "$PRIMARY_DIR"
  ensure_init "$SECONDARY_DIR"
}

# In rebuild mode every root must start with empty state.
state_guard() {
  local dir=$1 name resources count msg
  name=${dir#"$EXAMPLE_DIR/terraform/"}
  if ! resources=$(cd "$dir" && tofu state list 2>&1); then
    if (( DRY_RUN )); then
      warn "$name: could not list state in dry-run ($resources); state guard skipped"
      return 0
    fi
    die "$name: 'tofu state list' failed: $resources"
  fi
  [[ -z "$resources" ]] && return 0

  count=$(grep -c . <<< "$resources")
  msg="$name still has state ($count resources). Run ./rebuild.sh --destroy (or --destroy-only, then rebuild) first, or set FORCE=1 to rebuild on top of it."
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
DESTROY: failover records and health check, both app stacks, and the data stack
         (tables, replicas, certificates).

EOF
  else
    if (( DO_DESTROY )); then
      cat <<EOF
Action: TEARDOWN, THEN REBUILD.
First DESTROY: failover records and health check, both app stacks, and the data stack
               (tables, replicas, certificates).
EOF
    else
      echo "Action: REBUILD."
    fi
    cat <<EOF
Then CREATE:
  - DynamoDB Global Tables $ORDERS_TABLE and $INVENTORY_TABLE (replicas in $SECONDARY_REGION)
  - two ACM certificates for $CHECKOUT_HOSTNAME (one per region, DNS-validated)
  - API Gateway HTTP APIs, Lambdas and custom domains in both regions
  - Route 53 health check and PRIMARY/SECONDARY failover records (traffic on)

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

# traffic_off: teardown step 1. Skips the apply when global-data state is empty (so it cannot
# create tables or certificates just to destroy them). Otherwise it passes enable_custom_domain=true
# only when certificates are in state, so the apply cannot plan to destroy them.
traffic_off() {
  local resources cert_flag=()
  if ! resources=$(cd "$GLOBAL_DIR" && tofu state list 2>&1); then
    (( DRY_RUN )) || die "global-data: 'tofu state list' failed: $resources"
    warn "global-data: state unreadable in dry-run ($resources); printing enable_custom_domain=true as the safe default"
    cert_flag=(-var "enable_custom_domain=true")
  elif [[ -z "$resources" ]]; then
    echo "    global-data state is empty; nothing to turn off"
    return 0
  elif grep -Eq '^aws_acm_certificate(_validation)?[.[]' <<< "$resources"; then
    echo "    certificates in global-data state; passing enable_custom_domain=true to keep them"
    cert_flag=(-var "enable_custom_domain=true")
  else
    echo "    no certificates in global-data state; enable_custom_domain not passed"
  fi
  run "$GLOBAL_DIR" tofu apply -input=false -no-color -auto-approve "${GLOBAL_VARS[@]}" \
    ${cert_flag[@]+"${cert_flag[@]}"} -var "enable_traffic=false"
}

teardown() {
  step "[teardown 1/4] Traffic off (failover records and health check)"
  traffic_off

  step "[teardown 2/4] Destroy app stacks (custom domains release before certificates)"
  run "$SECONDARY_DIR" tofu destroy -input=false -no-color -auto-approve "${SECONDARY_VARS[@]}"
  run "$PRIMARY_DIR" tofu destroy -input=false -no-color -auto-approve "${PRIMARY_VARS[@]}"

  step "[teardown 3/4] Destroy data stack (tables, replicas, certificates)"
  run "$GLOBAL_DIR" tofu destroy -input=false -no-color -auto-approve "${GLOBAL_VARS[@]}"

  step "[teardown 4/4] Wait for tables to disappear in both regions"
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

rebuild() {
  step "[1/6] Data + certificates"
  run "$GLOBAL_DIR" tofu apply -input=false -no-color -auto-approve "${GLOBAL_VARS[@]}" \
    -var "enable_custom_domain=true" -var "enable_traffic=false" \
    -var "checkout_hostname=$CHECKOUT_HOSTNAME"

  step "[2/6] Read certificate ARNs"
  local cert_p cert_s
  cert_p=$(tofu_output "$GLOBAL_DIR" certificate_arn_primary)
  cert_s=$(tofu_output "$GLOBAL_DIR" certificate_arn_secondary)
  echo "    primary:   $cert_p"
  echo "    secondary: $cert_s"

  step "[3/6] App stack: primary ($PRIMARY_REGION)"
  run "$PRIMARY_DIR" tofu apply -input=false -no-color -auto-approve "${PRIMARY_VARS[@]}" \
    -var "checkout_fqdn=$CHECKOUT_HOSTNAME" -var "certificate_arn=$cert_p"
  local p_host p_target
  p_host=$(tofu_output "$PRIMARY_DIR" api_hostname)
  p_target=$(tofu_output "$PRIMARY_DIR" custom_domain_target)
  echo "    api_hostname=$p_host"
  echo "    custom_domain_target=$p_target"

  step "[4/6] App stack: secondary ($SECONDARY_REGION)"
  run "$SECONDARY_DIR" tofu apply -input=false -no-color -auto-approve "${SECONDARY_VARS[@]}" \
    -var "checkout_fqdn=$CHECKOUT_HOSTNAME" -var "certificate_arn=$cert_s"
  local s_host s_target
  s_host=$(tofu_output "$SECONDARY_DIR" api_hostname)
  s_target=$(tofu_output "$SECONDARY_DIR" custom_domain_target)
  echo "    api_hostname=$s_host"
  echo "    custom_domain_target=$s_target"

  step "[5/6] Traffic on (health check + failover records)"
  run "$GLOBAL_DIR" tofu apply -input=false -no-color -auto-approve "${GLOBAL_VARS[@]}" \
    -var "enable_custom_domain=true" -var "enable_traffic=true" \
    -var "checkout_hostname=$CHECKOUT_HOSTNAME" \
    -var "primary_api_hostname=$p_host" -var "secondary_api_hostname=$s_host" \
    -var "primary_record_target=$p_target" -var "secondary_record_target=$s_target"

  step "[6/6] Smoke test"
  smoke_test
}

main() {
  resolve_config
  preflight

  # Rebuild mode only: both destroy modes skip the guard (--destroy-only is how state gets emptied).
  if (( ! DO_DESTROY && ! DO_DESTROY_ONLY )); then
    step "State guard (rebuild mode requires empty state)"
    state_guard "$GLOBAL_DIR"
    state_guard "$PRIMARY_DIR"
    state_guard "$SECONDARY_DIR"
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
