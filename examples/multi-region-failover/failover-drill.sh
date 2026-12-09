#!/usr/bin/env bash
# Failover drill: force the checkout endpoint to fail over to the secondary
# region, verify cross-region order replication, exercise idempotency, fail
# back, and wait for the sweeper to fulfil the drill orders.
#
# This script mutates live AWS resources: it disables and re-enables the Route 53
# health check and writes drill orders/inventory into the live tables. Run it
# against a deployed environment you are allowed to disturb.
#
# See README.md for the example this drills.
set -euo pipefail

# Never invoke an interactive pager from this unattended script.
export AWS_PAGER=cat

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_DIR="$SCRIPT_DIR/terraform/env/dev"
DATA_DIR="$SCRIPT_DIR/data"
LOG_FILE="$DATA_DIR/fail-over-drill.log"

# Config (environment overrides keep the same names as the flags).
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
SECONDARY_REGION="${SECONDARY_REGION:-us-west-2}"
ORDERS="${ORDERS:-3}"
MAX_ORDERS=50 # cost guard: each order is a checkout plus replicated reads and writes
SKU="${SKU:-drill-sku}"
POLL_INTERVAL="${POLL_INTERVAL:-15}"
FAILOVER_TIMEOUT="${FAILOVER_TIMEOUT:-600}"
REPLICA_TIMEOUT="${REPLICA_TIMEOUT:-300}"
SWEEP_WAIT="${SWEEP_WAIT:-600}"
DRILL_SKU_QUANTITY="${DRILL_SKU_QUANTITY:-100000}"

ASSUME_YES=0
DRY_RUN=0
SKIP_FAILBACK=0
HOLD_BEFORE_FAILBACK=0
SKIP_INTEGRITY=0
SKIP_SWEEPER=0
NO_ENSURE_SKU=0

CHECKOUT_FQDN=""
ORDERS_TABLE=""
INVENTORY_TABLE=""
PRIMARY_API=""
SECONDARY_API=""
HEALTH_CHECK_ID=""
DRILL_EPOCH=""

HEALTH_CHECK_DISABLED_BY_US=0
HEALTH_CHECK_REENABLED=0
HC_DISABLED_VALUE="" # Disabled value returned by the last set_health_check_disabled call

FAILOVER_SECONDS=""
FAILBACK_SECONDS=""
MAX_REPL_LAG=""
MEAN_REPL_LAG=""

PHASE_NAMES=()
PHASE_RESULTS=()

ALL_ORDER_IDS=()
ALL_WRITE_TS=()
PRIMARY_ORDER_IDS=()

usage() {
  cat <<'EOF'
Usage: ./failover-drill.sh [options]

Runs a failover drill against the deployed multi-region-failover example:
seed orders in the primary, disable the Route 53 health check, wait for the
secondary to serve traffic, seed more orders there, verify replication, check
idempotency, fail back, and wait for the sweeper.

Options:
  --yes                    Skip the interactive confirmation before failover.
  --dry-run                Print every mutating/API command and execute nothing.
  --orders N               Number of orders seeded per batch, 1-50. Default: 3
  --interval S             Polling interval in seconds. Default: 15
  --failover-timeout S     Max seconds to wait for failover/failback. Default: 600
  --replica-timeout S      Max seconds to wait for each order to replicate. Default: 300
  --sweep-wait S           Max seconds to wait for the sweeper. Default: 600
  --skip-failback          Leave traffic on the secondary (health check stays disabled).
  --hold-before-failback   Pause for Enter before re-enabling the health check.
  --skip-integrity         Skip the cross-region replication check.
  --skip-sweeper           Skip the sweeper wait.
  --no-ensure-sku          Do not create or verify the drill SKU inventory item.
  --help, -h               Print this help and exit.

Environment (same names as the flags):
  PRIMARY_REGION       Default: us-east-1
  SECONDARY_REGION     Default: us-west-2
  ORDERS               Default: 3
  SKU                  Default: drill-sku
  POLL_INTERVAL        Default: 15
  FAILOVER_TIMEOUT     Default: 600
  REPLICA_TIMEOUT      Default: 300
  SWEEP_WAIT           Default: 600
  DRILL_SKU_QUANTITY   Inventory quantity seeded for the drill SKU. Default: 100000

Reads the deployed values from `tofu -chdir=terraform/env/dev output -raw`.
EOF
}

die() { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }

# jq is optional. When it is on PATH, Route 53 JSON is piped through it; otherwise
# the same field is read with the CLI's --query/--output text form.
have_jq() { command -v jq >/dev/null 2>&1; }

is_pos_int() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

# require_value FLAG VALUE: exit with a clear error when a flag has no argument.
require_value() { [[ -n "$2" ]] || die "$1 requires a value"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) ASSUME_YES=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --orders) require_value "$1" "${2:-}"; ORDERS="$2"; shift 2 ;;
    --interval) require_value "$1" "${2:-}"; POLL_INTERVAL="$2"; shift 2 ;;
    --failover-timeout) require_value "$1" "${2:-}"; FAILOVER_TIMEOUT="$2"; shift 2 ;;
    --replica-timeout) require_value "$1" "${2:-}"; REPLICA_TIMEOUT="$2"; shift 2 ;;
    --sweep-wait) require_value "$1" "${2:-}"; SWEEP_WAIT="$2"; shift 2 ;;
    --skip-failback) SKIP_FAILBACK=1; shift ;;
    --hold-before-failback) HOLD_BEFORE_FAILBACK=1; shift ;;
    --skip-integrity) SKIP_INTEGRITY=1; shift ;;
    --skip-sweeper) SKIP_SWEEPER=1; shift ;;
    --no-ensure-sku) NO_ENSURE_SKU=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

is_pos_int "$ORDERS" || die "ORDERS must be a positive whole number"
# ${#ORDERS} <= 3 keeps the arithmetic comparison clear of 64-bit overflow.
(( ${#ORDERS} <= 3 && ORDERS <= MAX_ORDERS )) || die "ORDERS must be at most $MAX_ORDERS (got $ORDERS)"
is_pos_int "$POLL_INTERVAL" || die "POLL_INTERVAL must be a positive whole number"
is_pos_int "$FAILOVER_TIMEOUT" || die "FAILOVER_TIMEOUT must be a positive whole number"
is_pos_int "$REPLICA_TIMEOUT" || die "REPLICA_TIMEOUT must be a positive whole number"
is_pos_int "$SWEEP_WAIT" || die "SWEEP_WAIT must be a positive whole number"
is_pos_int "$DRILL_SKU_QUANTITY" || die "DRILL_SKU_QUANTITY must be a positive whole number"
[[ "$SKU" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die "SKU must be 1-64 characters: letters, digits, '.', '_', '-'"

# --- small helpers -----------------------------------------------------------

now_epoch() { date +%s; }

print_cmd() { printf '[dry-run]'; printf ' %q' "$@"; printf '\n'; }

record_phase() {
  PHASE_NAMES+=("$1")
  PHASE_RESULTS+=("$2")
}

skip_phase() {
  echo
  echo "== $1 =="
  echo "    skipped: $2"
  record_phase "$1" "SKIP"
}

json_field() {
  python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$1"
}

# order_state reads a get-item JSON document on stdin and prints one tab
# separated line: PRESENT <order_id> <sku> <quantity> <status>, or MISSING /
# PARSE_ERROR.
order_state() {
  python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR")
    raise SystemExit(0)
item = data.get("Item")
if not item:
    print("MISSING")
    raise SystemExit(0)
def value(attr):
    if not attr:
        return ""
    for kind in ("S", "N", "B", "BOOL"):
        if kind in attr:
            return str(attr[kind])
    return str(next(iter(attr.values()), ""))
print("\t".join([
    "PRESENT",
    value(item.get("order_id")),
    value(item.get("sku")),
    value(item.get("quantity")),
    value(item.get("status")),
]))
'
}

# http_request fills HTTP_STATUS and HTTP_BODY. It never lets curl's exit code
# abort the script; a transport failure shows up as status 000.
http_request() {
  local method="$1" url="$2" data="${3:-}"
  local bodyfile status
  bodyfile="$(mktemp)"
  local -a args=(-sS -m 10 -o "$bodyfile" -w '%{http_code}' -X "$method" -H 'Content-Type: application/json')
  [[ -n "$data" ]] && args+=(--data "$data")
  if ! status="$(curl "${args[@]}" "$url" 2>/dev/null)"; then
    status="000"
  fi
  HTTP_STATUS="$status"
  HTTP_BODY="$(<"$bodyfile")"
  rm -f "$bodyfile"
}

tf_output() {
  tofu -chdir="$ENV_DIR" output -raw "$1"
}

resolve_outputs() {
  local rc=0 value name errfile
  errfile="$(mktemp)"
  for name in checkout_fqdn orders_table_name inventory_table_name \
              primary_api_endpoint secondary_api_endpoint primary_health_check_id; do
    # stdout is the value only; stderr (tofu warnings/errors) goes to a file so
    # it can never be merged into the value.
    if ! value="$(tf_output "$name" 2>"$errfile")"; then
      warn "tofu output $name failed: $(<"$errfile")"
      rc=1
      continue
    fi
    if [[ -z "$value" || "$value" == "null" ]]; then
      warn "tofu output $name is empty/null; is the example applied with enable_traffic/enable_custom_domain?"
      rc=1
      continue
    fi
    case "$name" in
      checkout_fqdn) CHECKOUT_FQDN="$value" ;;
      orders_table_name) ORDERS_TABLE="$value" ;;
      inventory_table_name) INVENTORY_TABLE="$value" ;;
      primary_api_endpoint) PRIMARY_API="${value%/}" ;;
      secondary_api_endpoint) SECONDARY_API="${value%/}" ;;
      primary_health_check_id) HEALTH_CHECK_ID="$value" ;;
    esac
  done
  rm -f "$errfile"
  return "$rc"
}

# fetch_order prints the get-item JSON on stdout and nothing else, so it can be
# fed straight to order_state. stderr (CLI warnings) goes to a file: it is
# discarded on success and surfaced as a warning on failure. Returns non-zero
# on failure; the caller should just return/continue.
fetch_order() {
  local region="$1" id="$2" json err
  local -a args=(dynamodb get-item --region "$region" --table-name "$ORDERS_TABLE" \
    --key "{\"order_id\":{\"S\":\"$id\"}}" --consistent-read --output json)
  err="$(mktemp)"
  if ! json="$(aws "${args[@]}" 2>"$err")"; then
    warn "get-item $id in $region failed: $(<"$err")"
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  printf '%s\n' "$json"
}

# set_health_check_disabled FLAG ACTION: runs update-health-check with FLAG
# (--disabled or --no-disabled). The full CLI JSON never reaches the terminal:
# with jq it is piped through jq, without jq --query extracts the field. On
# success the new value ("true"/"false") is left in HC_DISABLED_VALUE and 0 is
# returned. On failure a warning with the captured stderr is printed and 1 is
# returned; the caller decides whether that is fatal.
set_health_check_disabled() {
  local flag="$1" action="$2" err value msg rc=0
  err="$(mktemp)"
  if have_jq; then
    value="$(aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" "$flag" 2>"$err" \
      | jq -r '.HealthCheck.HealthCheckConfig.Disabled')" || rc=$?
  else
    value="$(aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" "$flag" \
      --query 'HealthCheck.HealthCheckConfig.Disabled' --output text 2>"$err")" || rc=$?
  fi
  if (( rc != 0 )); then
    msg="$(<"$err")"
    rm -f "$err"
    warn "could not $action health check $HEALTH_CHECK_ID${msg:+: $msg}"
    return 1
  fi
  rm -f "$err"
  # jq prints true/false, the CLI text form prints True/False: normalise.
  HC_DISABLED_VALUE="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')"
  return 0
}

fmt_secs() {
  if [[ -n "$1" ]]; then
    printf '%ss' "$1"
  else
    printf 'n/a'
  fi
}

# --- phases ------------------------------------------------------------------

phase_preflight() {
  local rc=0 tool
  for tool in tofu aws curl python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      warn "required tool not found on PATH: $tool"
      rc=1
    fi
  done
  (( rc == 0 )) || return 1

  if ! resolve_outputs; then
    return 1
  fi
  echo "    checkout: $CHECKOUT_FQDN"
  echo "    primary:  $PRIMARY_API ($PRIMARY_REGION)"
  echo "    secondary: $SECONDARY_API ($SECONDARY_REGION)"
  echo "    health check: $HEALTH_CHECK_ID"
  echo "    tables: orders=$ORDERS_TABLE inventory=$INVENTORY_TABLE"

  # Read-only: confirm the health check exists and is currently enabled. If it
  # is already disabled, traffic is already pinned to the secondary and a drill
  # would be meaningless, so refuse to start.
  local hc_disabled hc_err rc_read=0
  if (( DRY_RUN )); then
    if have_jq; then
      echo "[dry-run] aws route53 get-health-check --health-check-id $HEALTH_CHECK_ID | jq -r '.HealthCheck.HealthCheckConfig.Disabled'"
    else
      print_cmd aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
        --query 'HealthCheck.HealthCheckConfig.Disabled' --output text
    fi
  else
    hc_err="$(mktemp)"
    if have_jq; then
      hc_disabled="$(aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" 2>"$hc_err" \
        | jq -r '.HealthCheck.HealthCheckConfig.Disabled')" || rc_read=$?
    else
      hc_disabled="$(aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
        --query 'HealthCheck.HealthCheckConfig.Disabled' --output text 2>"$hc_err")" || rc_read=$?
    fi
    if (( rc_read != 0 )); then
      warn "could not read health check $HEALTH_CHECK_ID: $(<"$hc_err")"
      rm -f "$hc_err"
      return 1
    fi
    rm -f "$hc_err"
    # jq prints true/false, the CLI text form prints True/False: normalise.
    hc_disabled="$(printf '%s' "$hc_disabled" | tr '[:upper:]' '[:lower:]')"
    case "$hc_disabled" in
      true)
        warn "health check is already disabled; re-enable it or traffic is already failed over"
        return 1
        ;;
      false) ;;
      *)
        warn "unexpected Disabled value for health check $HEALTH_CHECK_ID: '${hc_disabled:-<empty>}'"
        return 1
        ;;
    esac
    echo "    health check $HEALTH_CHECK_ID disabled=$hc_disabled"
  fi

  local url
  for url in "$PRIMARY_API/healthz" "$SECONDARY_API/healthz"; do
    if (( DRY_RUN )); then
      print_cmd curl -sS -m 10 "$url"
      continue
    fi
    http_request GET "$url"
    if [[ "$HTTP_STATUS" != "200" ]]; then
      warn "$url returned HTTP $HTTP_STATUS"
      rc=1
    else
      echo "    $url -> $HTTP_BODY"
    fi
  done
  return "$rc"
}

phase_ensure_sku() {
  local item
  item="$(printf '{"sku":{"S":"%s"},"quantity":{"N":"%s"}}' "$SKU" "$DRILL_SKU_QUANTITY")"
  local -a args=(dynamodb put-item --region "$PRIMARY_REGION" --table-name "$INVENTORY_TABLE" \
    --item "$item" --condition-expression "attribute_not_exists(sku)")

  if (( DRY_RUN )); then
    print_cmd aws "${args[@]}"
    return 0
  fi

  local err rc=0
  err="$(mktemp)"
  # stdout is discarded: put-item prints nothing we need, and it must not reach the terminal.
  if aws "${args[@]}" >/dev/null 2>"$err"; then
    echo "    created $SKU with quantity $DRILL_SKU_QUANTITY"
  else
    local msg
    msg="$(<"$err")"
    if [[ "$msg" == *ConditionalCheckFailedException* ]]; then
      echo "    $SKU already exists; leaving its quantity unchanged"
    else
      warn "put-item for $SKU failed: $msg"
      rc=1
    fi
  fi
  rm -f "$err"
  return "$rc"
}

# seed_batch stamps every order id with DRILL_EPOCH. prefix is either "" for the
# primary batch (drill-<epoch>-NN) or "s-" for the secondary batch.
seed_batch() {
  local endpoint="$1" prefix="$2" track="$3"
  local i id payload
  local url="$endpoint/checkout"

  for (( i = 1; i <= ORDERS; i++ )); do
    id="$(printf 'drill-%s-%s%02d' "$DRILL_EPOCH" "$prefix" "$i")"
    payload="$(printf '{"order_id":"%s","sku":"%s","quantity":1}' "$id" "$SKU")"

    if (( DRY_RUN )); then
      print_cmd curl -sS -m 10 -X POST -H 'Content-Type: application/json' --data "$payload" "$url"
      continue
    fi

    http_request POST "$url" "$payload"
    if [[ "$HTTP_STATUS" != "201" ]]; then
      warn "POST $url for $id returned HTTP $HTTP_STATUS: $HTTP_BODY"
      return 1
    fi
    ALL_ORDER_IDS+=("$id")
    ALL_WRITE_TS+=("$(now_epoch)")
    if [[ "$track" == "primary" ]]; then
      PRIMARY_ORDER_IDS+=("$id")
    fi
    echo "    created $id (HTTP 201)"
  done
  return 0
}

phase_seed_primary() {
  seed_batch "$PRIMARY_API" "" primary
}

phase_failover() {
  if (( DRY_RUN )); then
    print_cmd aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" --disabled
    print_cmd curl -sS -m 10 "https://$CHECKOUT_FQDN/healthz"
    echo "[dry-run] poll every ${POLL_INTERVAL}s until region == $SECONDARY_REGION (timeout ${FAILOVER_TIMEOUT}s)"
    return 0
  fi

  if (( ! ASSUME_YES )); then
    cat <<EOF

Target: checkout=$CHECKOUT_FQDN  primary=$PRIMARY_REGION  secondary=$SECONDARY_REGION
Action: disable health check $HEALTH_CHECK_ID and force traffic to $SECONDARY_REGION.
EOF
    printf 'Type "yes" to start the failover: '
    local answer=""
    read -r answer || true
    if [[ "$answer" != "yes" ]]; then
      warn "aborted: confirmation not given"
      return 1
    fi
  fi

  if ! set_health_check_disabled --disabled "disable"; then
    return 1
  fi
  HEALTH_CHECK_DISABLED_BY_US=1

  local start region deadline
  start="$(now_epoch)"
  deadline=$(( SECONDS + FAILOVER_TIMEOUT ))
  echo "    health check $HEALTH_CHECK_ID disabled: $HC_DISABLED_VALUE; polling https://$CHECKOUT_FQDN/healthz"
  while true; do
    http_request GET "https://$CHECKOUT_FQDN/healthz"
    region=""
    if [[ "$HTTP_STATUS" == "200" ]]; then
      region="$(json_field region <<< "$HTTP_BODY" 2>/dev/null || true)"
    fi
    echo "    HTTP $HTTP_STATUS region=${region:-unknown}"
    if [[ "$region" == "$SECONDARY_REGION" ]]; then
      FAILOVER_SECONDS=$(( $(now_epoch) - start ))
      echo "    serving from $SECONDARY_REGION after ${FAILOVER_SECONDS}s"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      warn "failover timed out after ${FAILOVER_TIMEOUT}s (last HTTP $HTTP_STATUS region=${region:-unknown})"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

phase_seed_secondary() {
  seed_batch "$SECONDARY_API" "s-" secondary
}

phase_integrity() {
  if (( DRY_RUN )); then
    # Dry-run seeds nothing, so ALL_ORDER_IDS is empty. Guard the loop: on
    # bash < 4.4, "${arr[@]}" on an empty array is an unbound-variable error under set -u.
    if (( ${#ALL_ORDER_IDS[@]} == 0 )); then
      echo "[dry-run] would verify $ORDERS primary and $ORDERS secondary orders in both regions"
      return 0
    fi
    local id
    for id in "${ALL_ORDER_IDS[@]}"; do
      print_cmd aws dynamodb get-item --region "$PRIMARY_REGION" --table-name "$ORDERS_TABLE" \
        --key "{\"order_id\":{\"S\":\"$id\"}}" --consistent-read --output json
      print_cmd aws dynamodb get-item --region "$SECONDARY_REGION" --table-name "$ORDERS_TABLE" \
        --key "{\"order_id\":{\"S\":\"$id\"}}" --consistent-read --output json
    done
    return 0
  fi

  local idx id written lag total=0 count=0 max=0
  local p_resp s_resp p_state p_id p_sku p_qty p_status s_state s_id s_sku s_qty s_status
  for idx in "${!ALL_ORDER_IDS[@]}"; do
    id="${ALL_ORDER_IDS[$idx]}"
    written="${ALL_WRITE_TS[$idx]}"
    local deadline=$(( SECONDS + REPLICA_TIMEOUT ))
    lag=""
    while true; do
      if ! p_resp="$(fetch_order "$PRIMARY_REGION" "$id")"; then
        return 1
      fi
      if ! s_resp="$(fetch_order "$SECONDARY_REGION" "$id")"; then
        return 1
      fi
      IFS=$'\t' read -r p_state p_id p_sku p_qty p_status <<< "$(order_state <<< "$p_resp")"
      IFS=$'\t' read -r s_state s_id s_sku s_qty s_status <<< "$(order_state <<< "$s_resp")"

      if [[ "$p_state" == "PRESENT" && "$s_state" == "PRESENT" ]]; then
        # sku/quantity are fixed at write time, so a mismatch will not converge:
        # fail this order now instead of polling until REPLICA_TIMEOUT.
        if [[ "$p_sku" != "$SKU" || "$s_sku" != "$SKU" ]]; then
          warn "$id: FAIL sku mismatch (primary=$p_sku secondary=$s_sku expected=$SKU)"
          return 1
        elif [[ "$p_qty" != "1" || "$s_qty" != "1" ]]; then
          warn "$id: FAIL quantity mismatch (primary=$p_qty secondary=$s_qty expected=1)"
          return 1
        elif [[ "$p_status" != "$s_status" ]]; then
          echo "    $id: waiting for status to converge (primary=$p_status secondary=$s_status)"
        elif [[ "$p_status" != "pending" && "$p_status" != "fulfilled" ]]; then
          warn "$id: unexpected status $p_status"
        else
          lag=$(( $(now_epoch) - written ))
          break
        fi
      else
        echo "    $id: waiting (primary=$p_state secondary=$s_state)"
      fi

      if (( SECONDS >= deadline )); then
        warn "$id did not replicate to both regions within ${REPLICA_TIMEOUT}s"
        return 1
      fi
      sleep "$POLL_INTERVAL"
    done

    echo "    $id replication lag ${lag}s"
    total=$(( total + lag ))
    count=$(( count + 1 ))
    if (( lag > max )); then
      max="$lag"
    fi
  done

  MAX_REPL_LAG="$max"
  if (( count > 0 )); then
    MEAN_REPL_LAG=$(( total / count ))
    echo "    max replication lag ${MAX_REPL_LAG}s, mean ${MEAN_REPL_LAG}s"
  fi
  return 0
}

phase_idempotency() {
  local id
  local checkout_url="$PRIMARY_API/checkout"
  local inventory_url="$PRIMARY_API/inventory/$SKU"
  local replay conflict before after code

  if (( DRY_RUN )); then
    # Dry-run seeds nothing, so plan against the id seed_batch would generate
    # for the first primary order instead of indexing an empty array.
    id="drill-$DRILL_EPOCH-01"
  else
    # ${arr[0]:-} is safe under set -u when the array is empty.
    id="${PRIMARY_ORDER_IDS[0]:-${ALL_ORDER_IDS[0]:-}}"
    if [[ -z "$id" ]]; then
      warn "no seeded order id available for the idempotency check"
      return 1
    fi
  fi

  replay="$(printf '{"order_id":"%s","sku":"%s","quantity":1}' "$id" "$SKU")"
  conflict="$(printf '{"order_id":"%s","sku":"%s","quantity":2}' "$id" "$SKU")"

  if (( DRY_RUN )); then
    echo "[dry-run] would check idempotency using $id (first primary order)"
    print_cmd curl -sS -m 10 "$inventory_url"
    print_cmd curl -sS -m 10 -X POST -H 'Content-Type: application/json' --data "$replay" "$checkout_url"
    print_cmd curl -sS -m 10 -X POST -H 'Content-Type: application/json' --data "$conflict" "$checkout_url"
    return 0
  fi

  http_request GET "$inventory_url"
  if [[ "$HTTP_STATUS" != "200" ]]; then
    warn "GET $inventory_url returned HTTP $HTTP_STATUS: $HTTP_BODY"
    return 1
  fi
  before="$(json_field quantity <<< "$HTTP_BODY")"

  http_request POST "$checkout_url" "$replay"
  if [[ "$HTTP_STATUS" != "200" ]]; then
    warn "replaying $id returned HTTP $HTTP_STATUS (expected 200): $HTTP_BODY"
    return 1
  fi
  echo "    replay of $id returned HTTP 200"

  http_request GET "$inventory_url"
  if [[ "$HTTP_STATUS" != "200" ]]; then
    warn "GET $inventory_url after replay returned HTTP $HTTP_STATUS: $HTTP_BODY"
    return 1
  fi
  after="$(json_field quantity <<< "$HTTP_BODY")"
  if [[ "$before" != "$after" ]]; then
    warn "inventory changed on replay ($before -> $after)"
    return 1
  fi
  echo "    inventory for $SKU unchanged ($after)"

  http_request POST "$checkout_url" "$conflict"
  if [[ "$HTTP_STATUS" != "409" ]]; then
    warn "conflicting replay of $id returned HTTP $HTTP_STATUS (expected 409): $HTTP_BODY"
    return 1
  fi
  code="$(json_field error <<< "$HTTP_BODY")"
  if [[ "$code" != "order_id_conflict" ]]; then
    warn "conflicting replay returned 409 but code=$code (expected order_id_conflict)"
    return 1
  fi
  echo "    conflicting replay returned 409 $code"
  return 0
}

phase_failback() {
  if (( DRY_RUN )); then
    if (( HOLD_BEFORE_FAILBACK )); then
      echo "[dry-run] would pause for Enter before failback"
    fi
    print_cmd aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" --no-disabled
    print_cmd curl -sS -m 10 "https://$CHECKOUT_FQDN/healthz"
    echo "[dry-run] poll every ${POLL_INTERVAL}s until region == $PRIMARY_REGION (timeout ${FAILOVER_TIMEOUT}s)"
    return 0
  fi

  if (( HOLD_BEFORE_FAILBACK )); then
    printf 'Traffic is on %s. Press Enter to re-enable the health check and fail back: ' "$SECONDARY_REGION"
    read -r _ || true
  fi

  if ! set_health_check_disabled --no-disabled "re-enable"; then
    return 1
  fi
  HEALTH_CHECK_REENABLED=1

  local start region deadline
  start="$(now_epoch)"
  deadline=$(( SECONDS + FAILOVER_TIMEOUT ))
  echo "    health check $HEALTH_CHECK_ID enabled: disabled=$HC_DISABLED_VALUE; polling https://$CHECKOUT_FQDN/healthz"
  while true; do
    http_request GET "https://$CHECKOUT_FQDN/healthz"
    region=""
    if [[ "$HTTP_STATUS" == "200" ]]; then
      region="$(json_field region <<< "$HTTP_BODY" 2>/dev/null || true)"
    fi
    echo "    HTTP $HTTP_STATUS region=${region:-unknown}"
    if [[ "$region" == "$PRIMARY_REGION" ]]; then
      FAILBACK_SECONDS=$(( $(now_epoch) - start ))
      echo "    serving from $PRIMARY_REGION after ${FAILBACK_SECONDS}s"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      warn "failback timed out after ${FAILOVER_TIMEOUT}s (last HTTP $HTTP_STATUS region=${region:-unknown})"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

phase_sweeper() {
  if (( DRY_RUN )); then
    # Guarded for the same reason as phase_integrity (empty array under set -u on bash < 4.4).
    if (( ${#ALL_ORDER_IDS[@]} > 0 )); then
      local id
      for id in "${ALL_ORDER_IDS[@]}"; do
        print_cmd aws dynamodb get-item --region "$SECONDARY_REGION" --table-name "$ORDERS_TABLE" \
          --key "{\"order_id\":{\"S\":\"$id\"}}" --consistent-read --output json
      done
    fi
    echo "[dry-run] poll every ${POLL_INTERVAL}s until every order is fulfilled (timeout ${SWEEP_WAIT}s)"
    return 0
  fi

  local deadline=$(( SECONDS + SWEEP_WAIT ))
  local idx id resp state status
  while true; do
    local all_done=1
    for idx in "${!ALL_ORDER_IDS[@]}"; do
      id="${ALL_ORDER_IDS[$idx]}"
      if ! resp="$(fetch_order "$SECONDARY_REGION" "$id")"; then
        all_done=0
        continue
      fi
      IFS=$'\t' read -r state _ _ _ status <<< "$(order_state <<< "$resp")"
      if [[ "$state" != "PRESENT" || "$status" != "fulfilled" ]]; then
        echo "    $id: ${status:-$state}"
        all_done=0
      fi
    done
    if (( all_done )); then
      echo "    all orders fulfilled"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      warn "sweeper did not fulfil every order within ${SWEEP_WAIT}s"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# --- summary / trap ----------------------------------------------------------

print_summary() {
  local overall="$1" i
  echo
  echo "===== Failover drill summary ====="
  printf '%-18s %s\n' "PHASE" "RESULT"
  for i in "${!PHASE_NAMES[@]}"; do
    printf '%-18s %s\n' "${PHASE_NAMES[$i]}" "${PHASE_RESULTS[$i]}"
  done
  printf '%-18s %s\n' "failover duration" "$(fmt_secs "$FAILOVER_SECONDS")"
  printf '%-18s %s\n' "failback duration" "$(fmt_secs "$FAILBACK_SECONDS")"
  printf '%-18s %s\n' "max replication lag" "$(fmt_secs "$MAX_REPL_LAG")"
  printf '%-18s %s\n' "mean replication lag" "$(fmt_secs "$MEAN_REPL_LAG")"
  printf '%-18s %s\n' "overall" "$overall"
}

append_log() {
  local overall="$1"
  (( DRY_RUN )) && return 0
  mkdir -p "$DATA_DIR"
  local ts i
  # Portable ISO-8601 timestamp (date -Is is GNU-only; BSD/macOS date rejects it).
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
  {
    printf '%s drill summary: overall=%s failover=%s failback=%s max_replication_lag=%s mean_replication_lag=%s orders=%s sku=%s\n' \
      "$ts" "$overall" "$(fmt_secs "$FAILOVER_SECONDS")" "$(fmt_secs "$FAILBACK_SECONDS")" \
      "$(fmt_secs "$MAX_REPL_LAG")" "$(fmt_secs "$MEAN_REPL_LAG")" "$ORDERS" "$SKU"
    for i in "${!PHASE_NAMES[@]}"; do
      printf '%s   phase %-18s %s\n' "$ts" "${PHASE_NAMES[$i]}" "${PHASE_RESULTS[$i]}"
    done
  } >> "$LOG_FILE"
  echo "Summary appended to $LOG_FILE"
}

# run_phase prints a header and records PASS/FAIL. In --dry-run every phase is
# expected to print its plan and return 0, so it is recorded as DRY-RUN.
run_phase() {
  local name="$1"
  shift
  echo
  echo "== $name =="
  local rc=0
  "$@" || rc=$?
  if (( DRY_RUN )); then
    if (( rc == 0 )); then record_phase "$name" "DRY-RUN"; else record_phase "$name" "FAIL"; fi
  else
    if (( rc == 0 )); then record_phase "$name" "PASS"; else record_phase "$name" "FAIL"; fi
  fi
  return "$rc"
}

cleanup() {
  if (( DRY_RUN )); then
    return 0
  fi
  if (( HEALTH_CHECK_DISABLED_BY_US )) && (( ! HEALTH_CHECK_REENABLED )); then
    if (( SKIP_FAILBACK )); then
      warn "health check $HEALTH_CHECK_ID left disabled (--skip-failback)"
    else
      warn "drill did not complete failback; re-enabling Route 53 health check $HEALTH_CHECK_ID"
      # set_health_check_disabled already warns with the CLI error on failure.
      if [[ -n "$HEALTH_CHECK_ID" ]] && set_health_check_disabled --no-disabled "re-enable"; then
        warn "health check $HEALTH_CHECK_ID re-enabled"
      else
        warn "health check $HEALTH_CHECK_ID must be re-enabled manually"
      fi
    fi
  fi
  return 0
}

finish() {
  local overall="PASS" r
  for r in "${PHASE_RESULTS[@]}"; do
    if [[ "$r" == "FAIL" ]]; then
      overall="FAIL"
    fi
  done
  print_summary "$overall"
  append_log "$overall"
  echo
  if [[ "$overall" == "PASS" ]]; then
    echo "Drill PASSED."
    exit 0
  fi
  echo "Drill FAILED."
  exit 1
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

main() {
  cd "$SCRIPT_DIR"
  DRILL_EPOCH="$(now_epoch)"

  if ! run_phase "preflight" phase_preflight; then
    finish
  fi

  if (( NO_ENSURE_SKU )); then
    skip_phase "ensure-sku" "--no-ensure-sku"
  elif ! run_phase "ensure-sku" phase_ensure_sku; then
    finish
  fi

  if ! run_phase "seed-primary" phase_seed_primary; then
    finish
  fi

  if ! run_phase "failover" phase_failover; then
    finish
  fi

  if ! run_phase "seed-secondary" phase_seed_secondary; then
    finish
  fi

  if (( SKIP_INTEGRITY )); then
    skip_phase "integrity" "--skip-integrity"
  elif ! run_phase "integrity" phase_integrity; then
    finish
  fi

  if ! run_phase "idempotency" phase_idempotency; then
    finish
  fi

  if (( SKIP_FAILBACK )); then
    skip_phase "failback" "--skip-failback"
  elif ! run_phase "failback" phase_failback; then
    finish
  fi

  if (( SKIP_SWEEPER )); then
    skip_phase "sweeper" "--skip-sweeper"
  elif ! run_phase "sweeper" phase_sweeper; then
    finish
  fi

  finish
}

main
