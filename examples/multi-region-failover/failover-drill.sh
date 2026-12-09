#!/usr/bin/env bash
# Failover drill: force the checkout endpoint to fail over to the secondary
# region, verify cross-region order replication, exercise idempotency, fail
# back, and wait for the sweeper to fulfil the drill orders.
#
# This script mutates live AWS resources: it points the Route 53 health check at a
# failing path (and restores its settings afterwards) and writes drill
# orders/inventory into the live tables. Run it against a deployed environment
# you are allowed to disturb.
#
# See README.md for the example this drills.
set -euo pipefail

# Never invoke an interactive pager from this unattended script.
export AWS_PAGER=cat

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_DIR="$SCRIPT_DIR/terraform/env/dev"
DATA_DIR="$SCRIPT_DIR/data"
# DRILL_LOG overrides the log path (the stub tests point it at a temp file).
LOG_FILE="${DRILL_LOG:-$DATA_DIR/fail-over-drill.log}"

# Config (environment overrides keep the same names as the flags).
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
SECONDARY_REGION="${SECONDARY_REGION:-us-west-2}"
ORDERS="${ORDERS:-3}"
MAX_ORDERS=50 # cost guard: each order is a checkout plus replicated reads and writes
SKU="${SKU:-drill-sku}"
# Path the health check is pointed at to make the primary report unhealthy. The
# primary API returns 404 here, which Route 53 counts as a failed check.
TRIGGER_PATH="${TRIGGER_PATH:-/failover-drill-unhealthy}"
# Consecutive failed checks before Route 53 marks the primary unhealthy (1-10).
TRIGGER_FAILURE_THRESHOLD="${TRIGGER_FAILURE_THRESHOLD:-1}"
POLL_INTERVAL="${POLL_INTERVAL:-15}"
FAILOVER_TIMEOUT="${FAILOVER_TIMEOUT:-600}"
REPLICA_TIMEOUT="${REPLICA_TIMEOUT:-300}"
SWEEP_WAIT="${SWEEP_WAIT:-600}"
DRILL_SKU_QUANTITY="${DRILL_SKU_QUANTITY:-100000}"
# Retries for a seed POST that fails transiently (see seed_batch).
SEED_RETRIES="${DRILL_SEED_RETRIES:-3}"
SEED_RETRY_DELAY="${DRILL_SEED_RETRY_DELAY:-5}"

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

HEALTH_CHECK_TRIGGERED_BY_US=0  # set before this run changes the check's path/threshold
FAILBACK_COMPLETE=0             # set once the primary serves again after failback
ORIGINAL_RESOURCE_PATH=""       # recorded in preflight, restored on failback/exit
ORIGINAL_FAILURE_THRESHOLD=""
HC_VALUE=""                     # result of the last hc_read call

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
seed orders in the primary, point the Route 53 health check at a failing path,
wait for the secondary to serve traffic, seed more orders there, verify
replication, check idempotency, restore the health check (fail back), and wait
for the sweeper.

Options:
  --yes                    Skip the interactive confirmation before failover.
  --dry-run                Print every mutating/API command and execute nothing.
  --orders N               Number of orders seeded per batch, 1-50. Default: 3
  --seed-retries N         Retries per seed POST on transient failures (429, 500, 502,
                           503, 504, or 409 insufficient_stock), 0-10. Default: 3
  --seed-retry-delay S     Seconds between seed retries, 1-60. Default: 5
  --interval S             Polling interval in seconds. Default: 15
  --trigger-failure-threshold N
                           Failed health checks before the primary is marked unhealthy,
                           1-10. Default: 1
  --failover-timeout S     Max seconds to wait for failover/failback. Default: 600
  --replica-timeout S      Max seconds to wait for each order to replicate. Default: 300
  --sweep-wait S           Max seconds to wait for the sweeper. Default: 600
  --skip-failback          Leave traffic on the secondary (health check stays on TRIGGER_PATH).
  --hold-before-failback   Pause for Enter before restoring the health check.
  --skip-integrity         Skip the cross-region replication check.
  --skip-sweeper           Skip the sweeper wait.
  --no-ensure-sku          Do not create or verify the drill SKU inventory item.
  --help, -h               Print this help and exit.

Environment (same names as the flags):
  PRIMARY_REGION       Default: us-east-1
  SECONDARY_REGION     Default: us-west-2
  ORDERS               Default: 3
  SKU                  Default: drill-sku
  TRIGGER_PATH         Health check path used to fail the primary over. Must start with
                       "/" and differ from the check's own ResourcePath. Default: /failover-drill-unhealthy
  TRIGGER_FAILURE_THRESHOLD
                       Failed health checks before the primary is marked unhealthy, 1-10.
                       Default: 1
  POLL_INTERVAL        Default: 15
  FAILOVER_TIMEOUT     Default: 600
  REPLICA_TIMEOUT      Default: 300
  SWEEP_WAIT           Default: 600
  DRILL_SKU_QUANTITY   Inventory quantity seeded for the drill SKU. Default: 100000
  DRILL_SEED_RETRIES   Seed POST retries on transient failures, 0-10. Default: 3
  DRILL_SEED_RETRY_DELAY
                       Seconds between seed retries, 1-60. Default: 5
  DRILL_LOG            Log file path. Default: data/fail-over-drill.log

Reads the deployed values from `tofu -chdir=terraform/env/dev output -raw`.
EOF
}

die() { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }

# log_detail MESSAGE: appends a timestamped failure detail line to $LOG_FILE.
# Best effort: a logging error is warned about and never aborts the drill. Writes
# nothing in --dry-run.
log_detail() {
  (( DRY_RUN )) && return 0
  local ts line msg
  # Portable ISO-8601 timestamp (date -Is is GNU-only).
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || true)"
  # One entry per line: API bodies may contain newlines, so flatten them.
  msg="${*//$'\n'/ }"
  line="${ts:-?}   detail $msg"
  if ! { mkdir -p "$(dirname "$LOG_FILE")" && printf '%s\n' "$line" >> "$LOG_FILE"; } 2>/dev/null; then
    warn "could not append failure detail to $LOG_FILE"
  fi
  return 0
}

# warn_logged MESSAGE: warns on the console and records the same text in the log.
warn_logged() { warn "$@"; log_detail "$@"; }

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
    --seed-retries) require_value "$1" "${2:-}"; SEED_RETRIES="$2"; shift 2 ;;
    --seed-retry-delay) require_value "$1" "${2:-}"; SEED_RETRY_DELAY="$2"; shift 2 ;;
    --interval) require_value "$1" "${2:-}"; POLL_INTERVAL="$2"; shift 2 ;;
    --trigger-failure-threshold) require_value "$1" "${2:-}"; TRIGGER_FAILURE_THRESHOLD="$2"; shift 2 ;;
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
# Route 53 accepts FailureThreshold 1-10. Pattern rejects 0, 11, and leading zeros.
[[ "$TRIGGER_FAILURE_THRESHOLD" =~ ^([1-9]|10)$ ]] || die "TRIGGER_FAILURE_THRESHOLD must be a whole number from 1 to 10 (got '$TRIGGER_FAILURE_THRESHOLD')"
is_pos_int "$FAILOVER_TIMEOUT" || die "FAILOVER_TIMEOUT must be a positive whole number"
is_pos_int "$REPLICA_TIMEOUT" || die "REPLICA_TIMEOUT must be a positive whole number"
is_pos_int "$SWEEP_WAIT" || die "SWEEP_WAIT must be a positive whole number"
is_pos_int "$DRILL_SKU_QUANTITY" || die "DRILL_SKU_QUANTITY must be a positive whole number"
[[ "$SEED_RETRIES" =~ ^(0|[1-9]|10)$ ]] || die "SEED_RETRIES (--seed-retries / DRILL_SEED_RETRIES) must be a whole number from 0 to 10 (got '$SEED_RETRIES')"
[[ "$SEED_RETRY_DELAY" =~ ^([1-9]|[1-5][0-9]|60)$ ]] || die "SEED_RETRY_DELAY (--seed-retry-delay / DRILL_SEED_RETRY_DELAY) must be a whole number from 1 to 60 (got '$SEED_RETRY_DELAY')"
[[ "$SKU" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die "SKU must be 1-64 characters: letters, digits, '.', '_', '-'"
[[ "$TRIGGER_PATH" =~ ^/[A-Za-z0-9._~/-]*$ ]] || die "TRIGGER_PATH must start with / and contain only URL path characters (got '$TRIGGER_PATH')"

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

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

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

# hc_read FIELD: reads HealthCheck.HealthCheckConfig.FIELD of HEALTH_CHECK_ID
# into HC_VALUE. get-health-check is the only read used: its response has the
# settings under HealthCheckConfig, which update-health-check does not return.
# With jq the JSON goes through jq; without it --query extracts the field. None
# or null becomes "". Case is kept because resource paths are case-sensitive;
# callers lowercase booleans. Returns 1 (after a warning) on failure.
hc_read() {
  local field="$1" err value rc=0
  err="$(mktemp)"
  if have_jq; then
    value="$(aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" 2>"$err" \
      | jq -r ".HealthCheck.HealthCheckConfig.$field")" || rc=$?
  else
    value="$(aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
      --query "HealthCheck.HealthCheckConfig.$field" --output text 2>"$err")" || rc=$?
  fi
  if (( rc != 0 )); then
    warn_logged "could not read $field of health check $HEALTH_CHECK_ID: $(<"$err")"
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  case "$value" in
    None|null) value="" ;;
  esac
  HC_VALUE="$value"
  return 0
}

# hc_set PATH THRESHOLD ACTION: sets ResourcePath and FailureThreshold on the
# check. The update response is discarded: it has a different shape from
# get-health-check and is never parsed for state. Success is the exit code plus
# a get-health-check re-read confirming both values. Returns 1 after a warning
# on any failure; the caller decides whether that is fatal.
hc_set() {
  local path="$1" threshold="$2" action="$3" err rc=0
  err="$(mktemp)"
  aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
    --resource-path "$path" --failure-threshold "$threshold" >/dev/null 2>"$err" || rc=$?
  if (( rc != 0 )); then
    warn_logged "could not $action health check $HEALTH_CHECK_ID: $(<"$err")"
    rm -f "$err"
    return 1
  fi
  rm -f "$err"

  hc_read ResourcePath || return 1
  if [[ "$HC_VALUE" != "$path" ]]; then
    warn_logged "health check $HEALTH_CHECK_ID ResourcePath is '${HC_VALUE:-<empty>}' after update, expected '$path'"
    return 1
  fi
  hc_read FailureThreshold || return 1
  if [[ "$HC_VALUE" != "$threshold" ]]; then
    warn_logged "health check $HEALTH_CHECK_ID FailureThreshold is '${HC_VALUE:-<empty>}' after update, expected '$threshold'"
    return 1
  fi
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

  # Read-only: record the check's current settings so failback restores them
  # exactly. Refuse when the check cannot show a meaningful drill:
  #  - Disabled=true is "always healthy" in Route 53, so it never fails over.
  #  - Inverted=true flips the result, so the failover would not mirror reality.
  #  - An empty ResourcePath means this is not an endpoint check the drill can drive.
  if (( DRY_RUN )); then
    local f
    for f in Disabled Inverted ResourcePath FailureThreshold; do
      print_cmd aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
        --query "HealthCheck.HealthCheckConfig.$f" --output text
    done
    echo "[dry-run] (with jq on PATH the same four fields are read through jq instead)"
  else
    local disabled inverted
    hc_read Disabled || return 1
    disabled="$(lower "$HC_VALUE")"
    hc_read Inverted || return 1
    inverted="$(lower "$HC_VALUE")"
    hc_read ResourcePath || return 1
    ORIGINAL_RESOURCE_PATH="$HC_VALUE"
    hc_read FailureThreshold || return 1
    ORIGINAL_FAILURE_THRESHOLD="$HC_VALUE"

    # An absent field (read as "") means the default, which is false.
    case "$disabled" in
      true)
        warn "health check $HEALTH_CHECK_ID is disabled. Route 53 treats a disabled check as always healthy, so this cannot trigger failover. Enable it and rerun."
        return 1
        ;;
      false|"") ;;
      *)
        warn "unexpected Disabled value for health check $HEALTH_CHECK_ID: '${disabled:-<empty>}'"
        return 1
        ;;
    esac
    case "$inverted" in
      true)
        warn "health check $HEALTH_CHECK_ID is inverted (Inverted=true); the drill would not reflect real health. Refusing to start."
        return 1
        ;;
      false|"") ;;
      *)
        warn "unexpected Inverted value for health check $HEALTH_CHECK_ID: '${inverted:-<empty>}'"
        return 1
        ;;
    esac
    if [[ -z "$ORIGINAL_RESOURCE_PATH" ]]; then
      warn "health check $HEALTH_CHECK_ID has no ResourcePath; the drill needs an endpoint health check"
      return 1
    fi
    if ! is_pos_int "$ORIGINAL_FAILURE_THRESHOLD"; then
      warn "unexpected FailureThreshold for health check $HEALTH_CHECK_ID: '${ORIGINAL_FAILURE_THRESHOLD:-<empty>}'"
      return 1
    fi
    if [[ "$ORIGINAL_RESOURCE_PATH" == "$TRIGGER_PATH" ]]; then
      warn "health check $HEALTH_CHECK_ID already uses TRIGGER_PATH=$TRIGGER_PATH; set TRIGGER_PATH to a different path"
      return 1
    fi
    echo "    health check $HEALTH_CHECK_ID: ResourcePath=$ORIGINAL_RESOURCE_PATH FailureThreshold=$ORIGINAL_FAILURE_THRESHOLD (Disabled=false Inverted=false)"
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

# seed_retryable: succeeds when the last http_request result is a transient seed
# failure: 429, 5xx gateway/server errors, or 409 insufficient_stock (a stale
# replica during failover). 400/403/404 and 409 order_id_conflict are permanent.
seed_retryable() {
  case "$HTTP_STATUS" in
    429|500|502|503|504) return 0 ;;
    409) [[ "$(json_field error <<< "$HTTP_BODY" 2>/dev/null)" == "insufficient_stock" ]] ;;
    *) return 1 ;;
  esac
}

# seed_batch stamps every order id with DRILL_EPOCH. prefix is either "" for the
# primary batch (drill-<epoch>-NN) or "s-" for the secondary batch.
seed_batch() {
  local endpoint="$1" prefix="$2" track="$3"
  local i id payload attempt
  local url="$endpoint/checkout"

  for (( i = 1; i <= ORDERS; i++ )); do
    id="$(printf 'drill-%s-%s%02d' "$DRILL_EPOCH" "$prefix" "$i")"
    payload="$(printf '{"order_id":"%s","sku":"%s","quantity":1}' "$id" "$SKU")"

    if (( DRY_RUN )); then
      print_cmd curl -sS -m 10 -X POST -H 'Content-Type: application/json' --data "$payload" "$url"
      continue
    fi

    attempt=0
    http_request POST "$url" "$payload"
    while [[ "$HTTP_STATUS" != "201" ]] && (( attempt < SEED_RETRIES )) && seed_retryable; do
      attempt=$(( attempt + 1 ))
      echo "    retrying $id in ${SEED_RETRY_DELAY}s (attempt $attempt/$SEED_RETRIES, last HTTP $HTTP_STATUS: $HTTP_BODY)"
      sleep "$SEED_RETRY_DELAY"
      http_request POST "$url" "$payload"
    done
    if [[ "$HTTP_STATUS" != "201" ]]; then
      warn "POST $url for $id returned HTTP $HTTP_STATUS: $HTTP_BODY"
      log_detail "seed POST $url for $id failed: HTTP $HTTP_STATUS after $attempt of $SEED_RETRIES retries: $HTTP_BODY"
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
    print_cmd aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
      --resource-path "$TRIGGER_PATH" --failure-threshold "$TRIGGER_FAILURE_THRESHOLD"
    echo "[dry-run] then re-read ResourcePath and FailureThreshold with get-health-check and require $TRIGGER_PATH and $TRIGGER_FAILURE_THRESHOLD"
    print_cmd curl -sS -m 10 "https://$CHECKOUT_FQDN/healthz"
    echo "[dry-run] poll every ${POLL_INTERVAL}s until region == $SECONDARY_REGION (timeout ${FAILOVER_TIMEOUT}s)"
    return 0
  fi

  if (( ! ASSUME_YES )); then
    cat <<EOF

Target: checkout=$CHECKOUT_FQDN  primary=$PRIMARY_REGION  secondary=$SECONDARY_REGION
Action: point health check $HEALTH_CHECK_ID at $TRIGGER_PATH with failure threshold $TRIGGER_FAILURE_THRESHOLD
        (Route 53 then reports the primary unhealthy) and force traffic to $SECONDARY_REGION.
EOF
    printf 'Type "yes" to start the failover: '
    local answer=""
    read -r answer || true
    if [[ "$answer" != "yes" ]]; then
      warn "aborted: confirmation not given"
      return 1
    fi
  fi

  # Set the flag before the update so the exit trap restores the originals even
  # if the update fails partway.
  HEALTH_CHECK_TRIGGERED_BY_US=1
  if ! hc_set "$TRIGGER_PATH" "$TRIGGER_FAILURE_THRESHOLD" "point at $TRIGGER_PATH"; then
    return 1
  fi

  local start region deadline
  start="$(now_epoch)"
  deadline=$(( SECONDS + FAILOVER_TIMEOUT ))
  echo "    health check $HEALTH_CHECK_ID now ResourcePath=$TRIGGER_PATH FailureThreshold=$TRIGGER_FAILURE_THRESHOLD (verified)"
  echo "    detection is about check interval x failure threshold (30s x $TRIGGER_FAILURE_THRESHOLD at the default 30s interval), plus the DNS record TTL"
  echo "    polling https://$CHECKOUT_FQDN/healthz"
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
      warn_logged "failover timed out after ${FAILOVER_TIMEOUT}s (last HTTP $HTTP_STATUS region=${region:-unknown}, expected $SECONDARY_REGION)"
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
          warn_logged "$id: FAIL sku mismatch (primary=$p_sku secondary=$s_sku expected=$SKU)"
          return 1
        elif [[ "$p_qty" != "1" || "$s_qty" != "1" ]]; then
          warn_logged "$id: FAIL quantity mismatch (primary=$p_qty secondary=$s_qty expected=1)"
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
        warn_logged "$id did not replicate to both regions within ${REPLICA_TIMEOUT}s (primary=$p_state secondary=$s_state)"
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
    warn_logged "GET $inventory_url returned HTTP $HTTP_STATUS: $HTTP_BODY"
    return 1
  fi
  before="$(json_field quantity <<< "$HTTP_BODY")"

  http_request POST "$checkout_url" "$replay"
  if [[ "$HTTP_STATUS" != "200" ]]; then
    warn_logged "replaying $id returned HTTP $HTTP_STATUS (expected 200): $HTTP_BODY"
    return 1
  fi
  echo "    replay of $id returned HTTP 200"

  http_request GET "$inventory_url"
  if [[ "$HTTP_STATUS" != "200" ]]; then
    warn_logged "GET $inventory_url after replay returned HTTP $HTTP_STATUS: $HTTP_BODY"
    return 1
  fi
  after="$(json_field quantity <<< "$HTTP_BODY")"
  if [[ "$before" != "$after" ]]; then
    warn_logged "inventory changed on replay ($before -> $after)"
    return 1
  fi
  echo "    inventory for $SKU unchanged ($after)"

  http_request POST "$checkout_url" "$conflict"
  if [[ "$HTTP_STATUS" != "409" ]]; then
    warn_logged "conflicting replay of $id returned HTTP $HTTP_STATUS (expected 409): $HTTP_BODY"
    return 1
  fi
  code="$(json_field error <<< "$HTTP_BODY")"
  if [[ "$code" != "order_id_conflict" ]]; then
    warn_logged "conflicting replay returned 409 but code=$code (expected order_id_conflict)"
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
    echo '[dry-run] restore the originals read in preflight (values shown as variables):'
    echo "[dry-run] aws route53 update-health-check --health-check-id $HEALTH_CHECK_ID --resource-path \"\$ORIGINAL_RESOURCE_PATH\" --failure-threshold \"\$ORIGINAL_FAILURE_THRESHOLD\""
    echo '[dry-run] then re-read ResourcePath and FailureThreshold with get-health-check and require the originals'
    print_cmd curl -sS -m 10 "https://$CHECKOUT_FQDN/healthz"
    echo "[dry-run] poll every ${POLL_INTERVAL}s until region == $PRIMARY_REGION (timeout ${FAILOVER_TIMEOUT}s)"
    return 0
  fi

  if (( HOLD_BEFORE_FAILBACK )); then
    printf 'Traffic is on %s. Press Enter to restore the health check and fail back: ' "$SECONDARY_REGION"
    read -r _ || true
  fi

  if ! hc_set "$ORIGINAL_RESOURCE_PATH" "$ORIGINAL_FAILURE_THRESHOLD" "restore"; then
    return 1
  fi

  local start region deadline
  start="$(now_epoch)"
  deadline=$(( SECONDS + FAILOVER_TIMEOUT ))
  echo "    health check $HEALTH_CHECK_ID restored: ResourcePath=$ORIGINAL_RESOURCE_PATH FailureThreshold=$ORIGINAL_FAILURE_THRESHOLD (verified)"
  echo "    polling https://$CHECKOUT_FQDN/healthz"
  while true; do
    http_request GET "https://$CHECKOUT_FQDN/healthz"
    region=""
    if [[ "$HTTP_STATUS" == "200" ]]; then
      region="$(json_field region <<< "$HTTP_BODY" 2>/dev/null || true)"
    fi
    echo "    HTTP $HTTP_STATUS region=${region:-unknown}"
    if [[ "$region" == "$PRIMARY_REGION" ]]; then
      FAILBACK_SECONDS=$(( $(now_epoch) - start ))
      FAILBACK_COMPLETE=1
      echo "    serving from $PRIMARY_REGION after ${FAILBACK_SECONDS}s"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      warn_logged "failback timed out after ${FAILOVER_TIMEOUT}s (last HTTP $HTTP_STATUS region=${region:-unknown}, expected $PRIMARY_REGION)"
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
  local idx id resp state status pending
  while true; do
    local all_done=1
    pending=""  # orders still unfulfilled on this pass, for the timeout detail
    for idx in "${!ALL_ORDER_IDS[@]}"; do
      id="${ALL_ORDER_IDS[$idx]}"
      if ! resp="$(fetch_order "$SECONDARY_REGION" "$id")"; then
        pending+=" $id=fetch-failed"
        all_done=0
        continue
      fi
      IFS=$'\t' read -r state _ _ _ status <<< "$(order_state <<< "$resp")"
      if [[ "$state" != "PRESENT" || "$status" != "fulfilled" ]]; then
        echo "    $id: ${status:-$state}"
        pending+=" $id=${status:-$state}"
        all_done=0
      fi
    done
    if (( all_done )); then
      echo "    all orders fulfilled"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      warn "sweeper did not fulfil every order within ${SWEEP_WAIT}s"
      log_detail "sweeper timed out after ${SWEEP_WAIT}s in $SECONDARY_REGION; not fulfilled:$pending"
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
  local ts i
  # Portable ISO-8601 timestamp (date -Is is GNU-only; BSD/macOS date rejects it).
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
  # A logging error is warned about; it must not change the drill's exit path.
  if ! {
    mkdir -p "$(dirname "$LOG_FILE")" && {
      printf '%s drill summary: overall=%s failover=%s failback=%s max_replication_lag=%s mean_replication_lag=%s orders=%s sku=%s\n' \
        "$ts" "$overall" "$(fmt_secs "$FAILOVER_SECONDS")" "$(fmt_secs "$FAILBACK_SECONDS")" \
        "$(fmt_secs "$MAX_REPL_LAG")" "$(fmt_secs "$MEAN_REPL_LAG")" "$ORDERS" "$SKU"
      for i in "${!PHASE_NAMES[@]}"; do
        printf '%s   phase %-18s %s\n' "$ts" "${PHASE_NAMES[$i]}" "${PHASE_RESULTS[$i]}"
      done
    } >> "$LOG_FILE"
  } 2>/dev/null; then
    warn "could not append the drill summary to $LOG_FILE"
    return 0
  fi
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
  if (( HEALTH_CHECK_TRIGGERED_BY_US )) && (( ! FAILBACK_COMPLETE )); then
    local manual="aws route53 update-health-check --health-check-id $HEALTH_CHECK_ID --resource-path '$ORIGINAL_RESOURCE_PATH' --failure-threshold $ORIGINAL_FAILURE_THRESHOLD"
    if (( SKIP_FAILBACK )); then
      warn_logged "IMPORTANT: health check $HEALTH_CHECK_ID left pointing at $TRIGGER_PATH (--skip-failback). Restore it when you are done: $manual"
    else
      warn "IMPORTANT: drill did not complete failback; restoring health check $HEALTH_CHECK_ID to ResourcePath=$ORIGINAL_RESOURCE_PATH FailureThreshold=$ORIGINAL_FAILURE_THRESHOLD"
      # hc_set already warns with the CLI error or the mismatch on failure.
      if [[ -n "$HEALTH_CHECK_ID" && -n "$ORIGINAL_RESOURCE_PATH" ]] \
        && hc_set "$ORIGINAL_RESOURCE_PATH" "$ORIGINAL_FAILURE_THRESHOLD" "restore"; then
        warn "health check $HEALTH_CHECK_ID restored"
      else
        warn_logged "IMPORTANT: health check $HEALTH_CHECK_ID MUST be restored manually: $manual"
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
