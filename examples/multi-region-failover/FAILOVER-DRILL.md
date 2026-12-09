# Multi-region failover drill runbook

This is the human-run procedure for a failover drill against the `multi-region-failover` example. It uses the AWS CLI, `curl`, and the OpenTofu outputs directly, so you can execute and validate the drill without reading `failover-drill.sh`. The script automates the same steps; this document is authoritative when the two disagree.

## Purpose and scope

The drill proves that the example can move checkout traffic from the primary region to the standby, keep accepting writes, replicate those writes back to the primary's replica, and return traffic without manual data repair.

What the drill proves:

- The Route 53 health check, failover CNAME records, and the configured record TTL (60 s by default) move `checkout.<domain>` to the secondary region.
- The secondary API accepts orders while it is serving.
- DynamoDB Global Tables replicate both directions, and you can measure the replication lag you actually observed.
- Checkout is idempotent on `order_id`, and a conflicting reuse is rejected.
- The standby sweeper promotes `pending` orders to `fulfilled`.
- Failback restores the original health check settings and primary traffic.

What the drill does not prove:

- That Route 53 would detect a real regional outage. The primary path flip in step 6d tells Route 53 the primary is unhealthy; it does not test the check's own detection. The alternatives in [Alternative outage simulations](#alternative-outage-simulations) exercise detection.
- A data-loss bound. Global Tables replication is asynchronous, so the measured lag is an empirical RPO, not a guarantee.
- Capacity, latency, or behaviour under production load.
- Active/active correctness. The example is single-writer with failover; split-brain writes can be lost (last-writer-wins).
- Certificate renewal, WAF, authentication, or other production controls.

## Roles and assumptions

- **Who runs it:** one engineer with AWS credentials for the account that holds the example. The operator needs permission to read and update the Route 53 health check, read and write the DynamoDB tables, and call the public APIs.
- **Environment:** the dev/demo deployment in `terraform/env/dev`. This is not a production procedure. It writes to live tables and changes a live DNS health check.
- **Data written:** `drill-sku` inventory (created if missing, then decremented by one per drill order), and orders with ids `drill-<epoch>-NN` and `drill-<epoch>-s-NN`. The health check is changed in Route 53 and restored. No Terraform files or state are changed.
- **Time:** allow 15–20 minutes. Detection and failback each wait for the health-check interval × threshold plus DNS TTL, and the sweeper runs every 5 minutes.
- **Risk:** during the drill, public traffic follows the health check. If you stop mid-drill without restoring the check, traffic stays on the secondary and the primary stays marked unhealthy.

## Prerequisites

- The stack is applied with `enable_custom_domain = true` and `enable_traffic = true`. You need the custom domain for the public `checkout.<domain>` checks and the failover records for the drill.
- The public Route 53 hosted zone for `domain_name` exists and is delegated. The stack looks it up; it does not create it.
- `tofu` (OpenTofu 1.6+ or Terraform 1.6+ with the binary swapped), AWS CLI v2, `curl`, and `python3` are on `PATH`. `jq` is optional.
- IAM permissions:
  - `route53:GetHealthCheck`, `route53:UpdateHealthCheck`
  - `route53:ListHostedZonesByName`, `route53:ListResourceRecordSets` for the read-only pre-flight
  - `dynamodb:GetItem`, `dynamodb:PutItem`; `dynamodb:DeleteItem` if you clean up drill data
  - permission to invoke the public APIs (the routes are unauthenticated, so normal network access plus `execute-api:Invoke` if your account policies restrict it)
  - `sts:GetCallerIdentity` for a sanity check
- An AWS profile or environment that targets the right account. Confirm before you start:

  ```bash
  aws sts get-caller-identity
  ```

## Session setup

Run everything from `examples/multi-region-failover`. Set the region and domain values to match `terraform/env/dev/terraform.tfvars`; the defaults below match the example.

```bash
cd examples/multi-region-failover   # from the repository root; skip if already here
export AWS_PAGER=cat                # keep the CLI out of less

export PRIMARY_REGION=${PRIMARY_REGION:-us-east-1}
export SECONDARY_REGION=${SECONDARY_REGION:-us-west-2}
export DOMAIN=${DOMAIN:-mrf.chris-davis.dev}      # must match terraform.tfvars
export TRIGGER_PATH=${TRIGGER_PATH:-/failover-drill-unhealthy}
export TRIGGER_FAILURE_THRESHOLD=${TRIGGER_FAILURE_THRESHOLD:-1}
export ORDERS=${ORDERS:-3}
export SKU=${SKU:-drill-sku}
export DRILL_SKU_QUANTITY=${DRILL_SKU_QUANTITY:-100000}

export CHECKOUT_FQDN=$(tofu -chdir=terraform/env/dev output -raw checkout_fqdn)
export PRIMARY_ENDPOINT=$(tofu -chdir=terraform/env/dev output -raw primary_api_endpoint)
export SECONDARY_ENDPOINT=$(tofu -chdir=terraform/env/dev output -raw secondary_api_endpoint)
export ORDERS_TABLE=$(tofu -chdir=terraform/env/dev output -raw orders_table_name)
export INVENTORY_TABLE=$(tofu -chdir=terraform/env/dev output -raw inventory_table_name)
export HEALTH_CHECK_ID=$(tofu -chdir=terraform/env/dev output -raw primary_health_check_id)

printf 'checkout=%s\nprimary=%s\nsecondary=%s\nhealth_check=%s\ntables=%s,%s\n' \
  "$CHECKOUT_FQDN" "$PRIMARY_ENDPOINT" "$SECONDARY_ENDPOINT" \
  "$HEALTH_CHECK_ID" "$ORDERS_TABLE" "$INVENTORY_TABLE"
```

The other root outputs are informational for this drill: `certificate_arn_primary`, `certificate_arn_secondary`, `primary_custom_domain_target`, and `secondary_custom_domain_target`.

## Configuration

| Variable | Example | How to obtain | Notes |
|----------|---------|---------------|-------|
| `PRIMARY_REGION` | `us-east-1` | `primary_region` in `terraform/env/dev`; default `us-east-1` | Region that serves while healthy and holds the health check. |
| `SECONDARY_REGION` | `us-west-2` | `secondary_region` in `terraform/env/dev`; default `us-west-2` | Standby region. The sweeper runs only here. |
| `DOMAIN` | `mrf.chris-davis.dev` | `domain_name` in `terraform.tfvars` | Parent domain of the hosted zone. Used only to find the zone for the record pre-flight. |
| `CHECKOUT_FQDN` | `checkout.mrf.chris-davis.dev` | `tofu ... output -raw checkout_fqdn` | Public failover hostname. |
| `PRIMARY_ENDPOINT` | `https://abc123.execute-api.us-east-1.amazonaws.com` | `tofu ... output -raw primary_api_endpoint` | Direct primary API endpoint. No trailing slash in the variable. |
| `SECONDARY_ENDPOINT` | `https://def456.execute-api.us-west-2.amazonaws.com` | `tofu ... output -raw secondary_api_endpoint` | Direct standby API endpoint. |
| `ORDERS_TABLE` | `mrf-orders` | `tofu ... output -raw orders_table_name` | Hash key `order_id`; GSI `status-index` on `status` (hash) and `created_at` (range). |
| `INVENTORY_TABLE` | `mrf-inventory` | `tofu ... output -raw inventory_table_name` | Hash key `sku`. |
| `HEALTH_CHECK_ID` | `39a25bc7-...` | `tofu ... output -raw primary_health_check_id` | Health check on the primary's raw execute-api `/healthz`. |
| `ORIGINAL_RESOURCE_PATH` | `/healthz` | `get-health-check` in pre-flight | Restore this on failback. |
| `ORIGINAL_FAILURE_THRESHOLD` | `3` | `get-health-check` in pre-flight | Root default is 3; the drill overrides it to `TRIGGER_FAILURE_THRESHOLD` and restores this. |
| `TRIGGER_PATH` | `/failover-drill-unhealthy` | convention | A path the primary API does not serve. Do not use `/healthz`. |
| `TRIGGER_FAILURE_THRESHOLD` | `1` | convention | Route 53 accepts 1–10. Lower is faster detection. |
| `RECORD_TTL` | `60` | `record_ttl` root variable | Failover CNAME TTL. Added to detection time. |
| `DRILL_EPOCH` | `1765300000` | `date +%s` at step 6b | Prefix for all drill order ids. |
| `ORDERS` | `3` | your choice, 1–50 | Orders per batch, primary and secondary. |
| `SKU` | `drill-sku` | convention | Dedicated drill SKU. Never use a real SKU. |
| `DRILL_SKU_QUANTITY` | `100000` | your choice | Created only if the SKU is missing. The drill consumes `2 × ORDERS` units. |

Optional `jq` reads:

```bash
aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  | jq -r '.HealthCheck.HealthCheckConfig.ResourcePath'
```

All commands below use `--query`, so `jq` is not required. Read health-check state only from `get-health-check`. `update-health-check` returns `HealthCheck.{...}` without the `HealthCheckConfig` block, so do not parse its output for state.

### API shapes used by the drill

| Request | Success | Failure |
|---------|---------|---------|
| `POST /checkout` with `{"order_id":"...","sku":"...","quantity":N}` | `201` with the pending order. A replay of the same `order_id` and payload returns `200` with the original order. | `409 insufficient_stock` for an unknown or under-stocked SKU; `409 order_id_conflict` when the `order_id` exists with a different payload; `400` for invalid input. |
| `GET /inventory/{sku}` | `200 {"sku":"<sku>","quantity":N}`. | `404 not_found` when the SKU does not exist. |
| `GET /healthz` | `200 {"status":"ok","region":"<region>"}`. | Any non-200 means that region's API is not healthy. |

## Pre-flight checks (read-only)

Do not change the health check until every check below passes and the originals are captured.

### 1. Outputs resolve

```bash
for name in checkout_fqdn primary_api_endpoint secondary_api_endpoint \
            primary_health_check_id orders_table_name inventory_table_name; do
  printf '%-24s %s\n' "$name" "$(tofu -chdir=terraform/env/dev output -raw "$name")"
done
```

Every value must be present. An empty or `null` value means the stack is not applied with the required flags.

### 2. Health check exists and is enabled

```bash
aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.{Type:Type,FQDN:FQDN,Path:ResourcePath,Interval:RequestInterval,Threshold:FailureThreshold,Disabled:Disabled,Inverted:Inverted}' \
  --output table
```

Expected: `Type=HTTPS`, `Path=/healthz`, `Interval=30` (the example default; `10` is valid if configured), `Disabled=False`, `Inverted=False`, and a real execute-api `FQDN`. If `Disabled=True`, stop. A disabled check is always healthy in Route 53 and cannot drive a failover. If `Inverted=True`, stop as well; the drill would not mirror real health.

### 3. Both regions are healthy and identify themselves

```bash
curl -sS -m 10 "$PRIMARY_ENDPOINT/healthz"; echo
curl -sS -m 10 "$SECONDARY_ENDPOINT/healthz"; echo
```

Expected: HTTP 200 with `{"status":"ok","region":"us-east-1"}` and `{"status":"ok","region":"us-west-2"}` respectively.

### 4. Capture the original health-check settings

```bash
export ORIGINAL_RESOURCE_PATH=$(aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.ResourcePath' --output text)
export ORIGINAL_FAILURE_THRESHOLD=$(aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.FailureThreshold' --output text)
export ORIGINAL_DISABLED=$(aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.Disabled' --output text)
export ORIGINAL_INVERTED=$(aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.Inverted' --output text)

[ "$ORIGINAL_RESOURCE_PATH" = "None" ] && export ORIGINAL_RESOURCE_PATH=""
printf 'path=%s threshold=%s disabled=%s inverted=%s\n' \
  "${ORIGINAL_RESOURCE_PATH:-<empty>}" "$ORIGINAL_FAILURE_THRESHOLD" \
  "${ORIGINAL_DISABLED:-False}" "${ORIGINAL_INVERTED:-False}"

[ -n "$ORIGINAL_RESOURCE_PATH" ] || { echo "no ResourcePath; stop" >&2; }
case "$ORIGINAL_DISABLED" in true|True) echo "check is disabled; stop" >&2 ;; esac
case "$ORIGINAL_INVERTED" in true|True) echo "check is inverted; stop" >&2 ;; esac
```

Keep these values for the whole run. `None` becomes an empty string for an absent path.

### 5. Confirm the drill SKU state

```bash
aws dynamodb get-item --region "$PRIMARY_REGION" --table-name "$INVENTORY_TABLE" \
  --key '{"sku":{"S":"drill-sku"}}' --consistent-read \
  --query 'Item.{sku:sku.S,quantity:quantity.N}' --output json
```

`null` means the SKU does not exist yet and step 6a creates it. An existing low quantity is acceptable only if it is clearly the drill SKU; top it up yourself or choose another `SKU` rather than consuming a real one.

### 6. Confirm both failover records exist

The zone ID is not a root output. Derive it from the domain:

```bash
export ZONE_ID=$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN" \
  --query 'HostedZones[0].Id' --output text | sed 's#^/hostedzone/##')

aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
  --query "ResourceRecordSets[?starts_with(Name, '$CHECKOUT_FQDN')].{Name:Name,Type:Type,TTL:TTL,Set:SetIdentifier,Failover:Failover,HealthCheck:HealthCheckId}" \
  --output table
```

Expected: exactly two CNAME rows, one `PRIMARY` with the health check ID and one `SECONDARY` with no health check. Both should show TTL 60 (or your configured `record_ttl`). If the zone lookup returns the wrong zone, set `ZONE_ID` explicitly.

## Procedure

Each step states the intent, the commands, the expected result, and the pass/fail criterion. If a step fails its criterion, stop and use [Abort and rollback](#abort-and-rollback) before continuing.

### 6a. Prepare the drill SKU

**Intent:** give the drill stock that is not a real SKU. The checkout transaction decrements inventory, so use a dedicated item.

```bash
aws dynamodb put-item --region "$PRIMARY_REGION" --table-name "$INVENTORY_TABLE" \
  --item "{\"sku\":{\"S\":\"$SKU\"},\"quantity\":{\"N\":\"$DRILL_SKU_QUANTITY\"}}" \
  --condition-expression 'attribute_not_exists(sku)'
```

- **Expected:** the command succeeds, or fails with `ConditionalCheckFailedException` because the item already exists.
- **Pass:** `get-item` in step 5 returns the SKU with a quantity large enough for `2 × ORDERS`. The script never resets an existing quantity; do the same.

### 6b. Baseline writes to the primary

**Intent:** write orders on the primary immediately before the flap, so the integrity check has data that originated there.

```bash
export DRILL_EPOCH=$(date +%s)
: > drill-orders.txt        # id and write timestamp, one per line

for i in $(seq 1 "$ORDERS"); do
  id=$(printf 'drill-%s-%02d' "$DRILL_EPOCH" "$i")
  payload=$(printf '{"order_id":"%s","sku":"%s","quantity":1}' "$id" "$SKU")
  code=$(curl -sS -m 10 -o "/tmp/$id.json" -w '%{http_code}' \
    -X POST "$PRIMARY_ENDPOINT/checkout" \
    -H 'content-type: application/json' --data "$payload")
  ts=$(date +%s)
  printf '%-28s HTTP %s %s\n' "$id" "$code" "$(cat "/tmp/$id.json")"
  [ "$code" = "201" ] || { echo "primary seed failed; stop" >&2; break; }
  printf '%s %s\n' "$id" "$ts" >> drill-orders.txt
done
```

- **Expected:** HTTP 201 for every order, with `"status":"pending"` and `"quantity":1`.
- **Pass:** every intended order is in `drill-orders.txt` as a 201. If a POST returns 409 `insufficient_stock`, the SKU is missing or too small; fix step 6a before retrying with a new epoch.

### 6c. Confirm the healthy baseline through the custom domain

**Intent:** make sure public DNS still points at the primary before you break it.

```bash
curl -sS -m 10 "https://$CHECKOUT_FQDN/healthz"; echo
```

- **Expected:** `{"status":"ok","region":"us-east-1"}` (your primary region).
- **Pass:** `region` equals `PRIMARY_REGION`. If it is the secondary, a previous drill left the check failing or DNS is still cached; fix that before starting.

### 6d. Force the primary unhealthy

**Intent:** make Route 53 mark the primary unhealthy so the SECONDARY failover record answers. Point the check at a path the primary does not serve and lower the failure threshold for fast detection.

```bash
aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path "$TRIGGER_PATH" \
  --failure-threshold "$TRIGGER_FAILURE_THRESHOLD" >/dev/null
```

Verify the change with `get-health-check`, not with the update response:

```bash
aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold]' --output text
```

- **Expected:** `/failover-drill-unhealthy 1` (or your values).
- **Pass:** the re-read shows `TRIGGER_PATH` and `TRIGGER_FAILURE_THRESHOLD`. If it does not, do not continue; restore the originals.

Why not `--disabled`:

Route 53 treats `Disabled=true` as "always healthy". Disabling the check does not mark the primary unhealthy, so traffic stays on the primary and the drill never fails over. The path flip makes the check fail while leaving the application, Lambda, and tables untouched. Do not use `--disabled` to simulate an outage.

The root Terraform variable validates the configured threshold at 2–10, but the Route 53 API accepts 1–10. The drill sets `1` out of band and restores the configured value on failback.

### 6e. Observe failover

**Intent:** measure how long the public hostname takes to answer from the standby.

```bash
start=$(date +%s)
failover_seconds=""
while :; do
  body=$(curl -sS -m 10 "https://$CHECKOUT_FQDN/healthz" 2>/dev/null || true)
  region=$(printf '%s' "$body" | python3 -c \
    'import json,sys; print(json.load(sys.stdin).get("region",""))' 2>/dev/null || true)
  printf '%s region=%s\n' "$(date -u +%H:%M:%SZ)" "${region:-unknown}"
  if [ "$region" = "$SECONDARY_REGION" ]; then
    failover_seconds=$(( $(date +%s) - start ))
    break
  fi
  if [ $(( $(date +%s) - start )) -ge 600 ]; then
    echo "failover timeout after 600s" >&2
    break
  fi
  sleep 15
done
echo "failover_seconds=${failover_seconds:-timeout}"
```

- **Expected:** `region=us-west-2` (your secondary) within about `check_interval × threshold + TTL`. With the defaults, 30 s × 1 + 60 s TTL is roughly 90 s. If you use the configured threshold of 3, expect roughly 30 s × 3 + 60 s, about 150 s. Route 53 publication and resolver caching can add time.
- **Pass:** the secondary region answers within the 600 s budget and `failover_seconds` is recorded. Traffic is now on the secondary.

### 6f. Write to the secondary while it serves

**Intent:** prove the standby accepts writes directly, and create orders that originate in the secondary for the integrity check.

```bash
for i in $(seq 1 "$ORDERS"); do
  id=$(printf 'drill-%s-s-%02d' "$DRILL_EPOCH" "$i")
  payload=$(printf '{"order_id":"%s","sku":"%s","quantity":1}' "$id" "$SKU")
  code=""
  for attempt in 1 2 3 4; do
    code=$(curl -sS -m 10 -o "/tmp/$id.json" -w '%{http_code}' \
      -X POST "$SECONDARY_ENDPOINT/checkout" \
      -H 'content-type: application/json' --data "$payload")
    [ "$code" = "201" ] && break
    echo "  retry $id after HTTP $code: $(cat "/tmp/$id.json")"
    sleep 5
  done
  ts=$(date +%s)
  printf '%-28s HTTP %s %s\n' "$id" "$code" "$(cat "/tmp/$id.json")"
  [ "$code" = "201" ] || { echo "secondary seed failed; stop" >&2; break; }
  printf '%s %s\n' "$id" "$ts" >> drill-orders.txt
done
```

- **Expected:** HTTP 201 for every order.
- **Pass:** every secondary order is 201 and recorded. A `409 insufficient_stock` or `5xx` immediately after failover can be replica lag or a cold start; retry as shown before treating it as a failure. Do not retry a `409 order_id_conflict`.

### 6g. Verify cross-region integrity and measure replication lag

**Intent:** read each seeded order from both regions, wait for the copies to agree, and record how long replication took.

```bash
deadline=$(( $(date +%s) + 300 ))
MAX_LAG=0
while :; do
  pending=0
  while read -r id ts; do
    p=$(aws dynamodb get-item --region "$PRIMARY_REGION" --table-name "$ORDERS_TABLE" \
      --key "{\"order_id\":{\"S\":\"$id\"}}" --consistent-read \
      --query 'Item.[sku.S,quantity.N,status.S]' --output text)
    s=$(aws dynamodb get-item --region "$SECONDARY_REGION" --table-name "$ORDERS_TABLE" \
      --key "{\"order_id\":{\"S\":\"$id\"}}" --consistent-read \
      --query 'Item.[sku.S,quantity.N,status.S]' --output text)
    [ "$p" = "None" ] && p=""
    [ "$s" = "None" ] && s=""
    if [ -z "$p" ] || [ -z "$s" ] || [ "$p" != "$s" ]; then
      echo "  $id primary=[$p] secondary=[$s]"
      pending=$((pending + 1))
    else
      lag=$(( $(date +%s) - ts ))
      [ "$lag" -gt "$MAX_LAG" ] && MAX_LAG=$lag
      echo "  $id $p lag=${lag}s"
    fi
  done < drill-orders.txt
  [ "$pending" -eq 0 ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "integrity timeout: $pending order(s) not converged" >&2
    break
  fi
  sleep 15
done
echo "max_observed_lag=${MAX_LAG}s"
```

- **Expected:** every order shows the same `sku quantity status` in both regions, with `sku=drill-sku`, `quantity=1`, and `status` either `pending` or `fulfilled`.
- **Pass:** no order is missing from either region and no field differs. `max_observed_lag` is the empirical RPO for this run: how much recent data the standby would have been missing if the primary had died at failover. Replication is asynchronous, so treat it as an observation, not a guarantee.

### 6h. Exercise idempotency and conflict handling

**Intent:** prove a replay does not decrement stock twice, and that a reused `order_id` with a different payload is rejected.

```bash
FIRST_ID=$(awk 'NR==1{print $1}' drill-orders.txt)

before=$(curl -sS "$PRIMARY_ENDPOINT/inventory/$SKU" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["quantity"])')

replay_code=$(curl -sS -m 10 -o /tmp/replay.json -w '%{http_code}' \
  -X POST "$PRIMARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d "{\"order_id\":\"$FIRST_ID\",\"sku\":\"$SKU\",\"quantity\":1}")
after=$(curl -sS "$PRIMARY_ENDPOINT/inventory/$SKU" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["quantity"])')
printf 'replay HTTP %s inventory %s -> %s\n' "$replay_code" "$before" "$after"
cat /tmp/replay.json; echo

conflict_code=$(curl -sS -m 10 -o /tmp/conflict.json -w '%{http_code}' \
  -X POST "$PRIMARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d "{\"order_id\":\"$FIRST_ID\",\"sku\":\"$SKU\",\"quantity\":2}")
printf 'conflict HTTP %s\n' "$conflict_code"
cat /tmp/conflict.json; echo
```

- **Expected replay:** HTTP 200, inventory `before` equals `after`.
- **Expected conflict:** HTTP 409 with `{"error":"order_id_conflict"}`.
- **Pass:** both expectations hold. The replay response is the original order, not a new one. A 409 `order_id_conflict` is a caller bug, not a retryable error. (A 409 `insufficient_stock` is a different condition and is not part of this check.)

The primary API is still reachable even though DNS points at the secondary, so this step intentionally uses `PRIMARY_ENDPOINT` directly.

### 6i. Fail back

**Intent:** restore the original health check settings and move traffic back to the primary.

```bash
aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path "$ORIGINAL_RESOURCE_PATH" \
  --failure-threshold "$ORIGINAL_FAILURE_THRESHOLD" >/dev/null

aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold]' --output text
```

Expected: the original path and threshold. Then poll:

```bash
start=$(date +%s)
failback_seconds=""
while :; do
  body=$(curl -sS -m 10 "https://$CHECKOUT_FQDN/healthz" 2>/dev/null || true)
  region=$(printf '%s' "$body" | python3 -c \
    'import json,sys; print(json.load(sys.stdin).get("region",""))' 2>/dev/null || true)
  printf '%s region=%s\n' "$(date -u +%H:%M:%SZ)" "${region:-unknown}"
  if [ "$region" = "$PRIMARY_REGION" ]; then
    failback_seconds=$(( $(date +%s) - start ))
    break
  fi
  if [ $(( $(date +%s) - start )) -ge 600 ]; then
    echo "failback timeout after 600s" >&2
    break
  fi
  sleep 15
done
echo "failback_seconds=${failback_seconds:-timeout}"
```

- **Expected:** `region=us-east-1` (your primary) within about `check_interval × original_threshold + TTL`. With defaults, 30 s × 3 + 60 s is roughly 150 s.
- **Pass:** the health check config is restored, the primary answers, and `failback_seconds` is recorded. If the config restore fails, see [Abort and rollback](#abort-and-rollback) before waiting.

### 6j. Verify the sweeper

**Intent:** confirm the standby sweeper promotes every drill order from `pending` to `fulfilled`.

```bash
deadline=$(( $(date +%s) + 600 ))
while :; do
  pending=0
  while read -r id ts; do
    status=$(aws dynamodb get-item --region "$SECONDARY_REGION" --table-name "$ORDERS_TABLE" \
      --key "{\"order_id\":{\"S\":\"$id\"}}" --consistent-read \
      --query 'Item.status.S' --output text)
    [ "$status" = "None" ] && status=""
    if [ "$status" != "fulfilled" ]; then
      echo "  $id status=${status:-missing}"
      pending=$((pending + 1))
    fi
  done < drill-orders.txt
  [ "$pending" -eq 0 ] && { echo "all orders fulfilled"; break; }
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "sweeper timeout: $pending order(s) still pending" >&2
    break
  fi
  sleep 15
done
```

- **Expected:** every order becomes `fulfilled`.
- **Pass:** all orders are `fulfilled` within 10 minutes. The EventBridge rule runs `rate(5 minutes)` in the secondary only, and the `status-index` GSI is eventually consistent, so a newly written order can wait almost one full cycle or be picked up on the next run. A wait of up to two cycles is normal.

### 6k. Cleanup and reporting

**Intent:** leave the environment as you found it and keep an evidence trail.

1. Confirm the health check is back to its originals:

   ```bash
   aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
     --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold,Disabled,Inverted]' --output text
   ```

   Expected: the original path and threshold, with `Disabled` and `Inverted` unchanged.

2. Record the result before deleting anything:

   ```text
   failover_seconds=...
   failback_seconds=...
   max_observed_lag=...s
   primary orders: <ORDERS> x HTTP 201
   secondary orders: <ORDERS> x HTTP 201
   replay: HTTP 200, inventory unchanged
   conflict: HTTP 409 order_id_conflict
   sweeper: all fulfilled
   ```

   Keep the terminal transcript, or redirect the session to `data/manual-failover-drill-$(date +%Y%m%dT%H%M%S).log`. The scripted drill appends its own summaries to `data/fail-over-drill.log`.

3. Optional: delete only the drill orders (they replicate to both regions):

   ```bash
   while read -r id ts; do
     aws dynamodb delete-item --region "$PRIMARY_REGION" --table-name "$ORDERS_TABLE" \
       --key "{\"order_id\":{\"S\":\"$id\"}}"
   done < drill-orders.txt
   rm -f /tmp/drill-*.json /tmp/replay.json /tmp/conflict.json drill-orders.txt
   ```

4. Optional: remove the drill SKU. Leave it if other drills will reuse it.

   ```bash
   aws dynamodb delete-item --region "$PRIMARY_REGION" --table-name "$INVENTORY_TABLE" \
     --key '{"sku":{"S":"drill-sku"}}'
   ```

Do not delete real SKUs or order ids. Do not change the health check back to `Disabled=true`.

## Abort and rollback

If you stop after step 6d and before step 6i, the health check is still on the failing path. Restore it immediately:

```bash
aws route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path "$ORIGINAL_RESOURCE_PATH" \
  --failure-threshold "$ORIGINAL_FAILURE_THRESHOLD" >/dev/null

aws route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold]' --output text
```

Then wait for the primary to answer again before you leave. This loop has no timeout; stop it yourself if the primary never returns and follow the failback-failure notes below.

```bash
until [ "$(curl -sS -m 10 "https://$CHECKOUT_FQDN/healthz" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin).get("region",""))')" = "$PRIMARY_REGION" ]; do
  sleep 15
done
```

If failback fails:

1. Re-run the restore command and re-read the config. A transient `AccessDenied` or throttling error can be retried.
2. If `update-health-check` is denied, use the Route 53 console or a principal with `route53:UpdateHealthCheck`. Do not leave the check on the failing path; while it is failing, traffic stays on the secondary.
3. If you lost the originals, read them from state (the example uses local state):

   ```bash
   tofu -chdir=terraform/env/dev state show 'module.traffic.aws_route53_health_check.primary[0]' \
     | grep -E 'resource_path|failure_threshold'
   ```

   The stack's configured path is `/healthz` and the configured threshold comes from `health_check_failure_threshold` (default 3).
4. If you used the throttle or reserved-concurrency alternatives, restore those as well (see the next section). Those changes are not part of the health check and the check restore does not undo them.

Do not delete the hosted zone or the failover records to "clean up" a failed drill. Restore the health check.

## Alternative outage simulations

All three modes can drive the same drill. They fail at different layers and prove different things. The main procedure uses mode (a).

| Mode | What you change | What it proves | What it does not prove / caveat |
|------|-----------------|----------------|---------------------------------|
| (a) Resource-path flip | Point `ResourcePath` at `/failover-drill-unhealthy`, optionally lower `FailureThreshold`. | Failover records, TTL, secondary serving, data replication, idempotency, sweeper, and failback. | Not that the health check would notice a real outage; you are making the unhealthy decision. App, Lambda, and tables stay up. |
| (b) Throttle the API stage to 0 | Set the primary stage's `ThrottlingBurstLimit` and `ThrottlingRateLimit` to 0. | The health check's own detection: `/healthz` starts returning 429, Route 53 marks the primary unhealthy, and traffic moves. API-level outage. | Only the HTTP path is broken. Lambda, DynamoDB, and the custom domain are untouched. Restore the limits by hand. |
| (c) Lambda reserved concurrency 0 | Set reserved concurrency to 0 on the primary `healthz`, `checkout`, and `inventory` functions. | Compute dead, DNS alive: the health check detects the failure and moves traffic without a human touching the check. | All primary compute is throttled; restore concurrency by hand. Other primary resources remain up. |

Commands for (b) and (c), including the restore steps, are in [`README.md`](README.md#three-ways-to-simulate-an-outage). Use the same procedure above for seeding, integrity, idempotency, failback, and sweeper. For (b) and (c), failback means restoring the throttle or concurrency first, then waiting for the check to recover; you do not change the health check's resource path.

## Data integrity notes

- **Asynchronous replication.** DynamoDB Global Tables replicate continuously, typically within about a second, with no guaranteed bound. The integrity step measures the lag you actually observed from write time to convergence. That number is an empirical RPO.
- **Last-writer-wins.** If the same item is written in both regions during a replication gap, Global Tables keep one copy. Writes in flight during the flip, or conflicting writes during failback, can be lost. They are not merged.
- **Idempotency.** A checkout is a single `TransactWriteItems`: a conditional stock decrement and a conditional order insert. Replaying the same `order_id` with the same payload returns 200 and does not decrement stock again. Reusing the `order_id` with a different payload returns 409 `order_id_conflict`. A missing or under-stocked SKU returns 409 `insufficient_stock`, which is a different error.
- **Sweeper semantics.** The sweeper is deployed only in the secondary and runs every 5 minutes. It queries the `status-index` GSI for `pending` orders and promotes each with a conditional update. The GSI is eventually consistent, so a newly written order can be missed until the next run. The conditional update makes repeated runs safe. Orders left `pending` when the primary dies are promoted on the sweeper's next reachable run.
- **A pass looks like:** every primary and secondary drill order exists in both regions with matching `sku`, `quantity`, and `status`; the replay returns 200 with unchanged inventory; the conflicting replay returns 409 `order_id_conflict`; the health check is restored; the primary answers again; and every drill order is `fulfilled`.

## Acceptance checklist

| Done | Check | Pass condition |
|------|-------|----------------|
| [ ] | Outputs resolve | All six drill outputs are non-empty. |
| [ ] | Health check usable | `Disabled=False`, `Inverted=False`, `ResourcePath=/healthz`. |
| [ ] | Originals captured | `ORIGINAL_RESOURCE_PATH` and `ORIGINAL_FAILURE_THRESHOLD` are recorded. |
| [ ] | Both regions healthy | Primary and secondary `/healthz` return 200 with the expected regions. |
| [ ] | Drill SKU present | `drill-sku` exists with enough quantity for `2 × ORDERS`. |
| [ ] | Failover records present | PRIMARY and SECONDARY CNAMEs exist; only PRIMARY has the health check. |
| [ ] | Baseline on primary | Every primary order returns 201. |
| [ ] | Public baseline | `https://<checkout_fqdn>/healthz` reports the primary region. |
| [ ] | Trigger applied | `get-health-check` shows `TRIGGER_PATH` and the lowered threshold. |
| [ ] | Failover observed | Public hostname reports the secondary region; duration recorded. |
| [ ] | Secondary writes | Every secondary order returns 201. |
| [ ] | Integrity | Every order exists in both regions with matching fields; max lag recorded. |
| [ ] | Idempotent replay | HTTP 200, inventory unchanged. |
| [ ] | Conflict rejected | HTTP 409 `order_id_conflict`. |
| [ ] | Health check restored | `get-health-check` shows the original path and threshold. |
| [ ] | Failback observed | Public hostname reports the primary region; duration recorded. |
| [ ] | Sweeper | Every drill order is `fulfilled` within 10 minutes. |
| [ ] | Clean exit | No temporary health-check, throttle, or concurrency change remains; summary kept. |

## Troubleshooting

| Symptom | Likely cause | Action |
|---------|--------------|--------|
| Traffic still on the primary after the threshold | The check is still on `/healthz`, the wrong health check ID was changed, `Disabled=True`, `Inverted=True`, or the threshold is higher than expected. | Re-read `ResourcePath`, `FailureThreshold`, `Disabled`, and `Inverted` with `get-health-check`. Confirm `HEALTH_CHECK_ID` matches `primary_health_check_id`. Wait at least interval × threshold + TTL. |
| `AccessDenied` on `update-health-check` | The principal lacks `route53:UpdateHealthCheck`, is in the wrong account, or an SCP denies it. | Run `aws sts get-caller-identity` and check the profile. Use a principal with the permission or the console. Do not leave the check failing. |
| Secondary POST returns 409 `insufficient_stock` or 500 right after failover | The `drill-sku` or a recent order has not replicated yet, or the Lambda is warming. | Wait a few seconds and retry. The script retries 429/5xx and 409 `insufficient_stock`, but not 400/403/404 or 409 `order_id_conflict`. |
| DNS still returns the old region | The 60 s TTL has not expired, the resolver cached the answer, or the local stub resolver holds it. | Wait up to the TTL plus resolver cache. Query an external resolver (`dig +short "$CHECKOUT_FQDN" @1.1.1.1`) and retry. Do not change the TTL mid-drill. |
| Certificate or custom-domain error on `https://<checkout_fqdn>` | The ACM certificate is not validated, the custom domain is not wired, or DNS points at a raw execute-api target. | Check `certificate_arn_primary`/`certificate_arn_secondary`, the record targets, and `aws acm describe-certificate`. Use `curl -v` to see the certificate name. |
| `get-health-check` shows an empty `ResourcePath` | The health check is not an endpoint check or the wrong ID is set. | Confirm `primary_health_check_id` from the root outputs. The example's check is HTTPS with `/healthz`. |
| `update-health-check` JSON looks different | The update response is `HealthCheck.{...}` without `HealthCheckConfig`. | This is expected. Read state with `get-health-check`, never with the update response. |
| Failback is slow | The original configured threshold (default 3) needs three passing checks, then the TTL expires. | Wait about 30 s × threshold + 60 s. Re-read the config to confirm the restore applied. |
| Sweeper never fulfils orders | The sweeper exists only in the secondary, its EventBridge rule is disabled, the function is failing, or the GSI has not caught up. | Check the secondary `mrf-<region>-sweeper` function and its EventBridge rule, then the CloudWatch logs. Allow up to two 5-minute cycles. |
| `tofu output` is empty | The stack is not applied, or `enable_traffic`/`enable_custom_domain` is false. | Apply the stack with both flags true before running the drill. |

## Relationship to `failover-drill.sh`

`failover-drill.sh` automates this procedure. Its phases map to the steps above: `preflight` → pre-flight checks, `ensure-sku` → 6a, `seed-primary` → 6b, `failover` → 6d–6e, `seed-secondary` → 6f, `integrity` → 6g, `idempotency` → 6h, `failback` → 6i, and `sweeper` → 6j. The script adds seed retries, an exit trap that restores the health check, and a summary log.

This document remains authoritative for what the drill is supposed to do and how to judge it. Run the procedure by hand when you need to inspect each step, when the script cannot run, or when you are validating a change to the script.
