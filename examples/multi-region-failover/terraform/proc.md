# Multi-Region Failover: failover drill procedure

This records the drill against the example after it moved to the single root `terraform/env/dev`. For the full deploy, teardown, rebuild, and troubleshooting reference, see [README.md](../README.md).

> **Authoritative runbook:** the step-by-step manual drill, with exact AWS CLI and `curl` commands, acceptance criteria, rollback, and troubleshooting, is [FAILOVER-DRILL.md](../FAILOVER-DRILL.md). The notes below are the short version and keep the Cloudflare/NS delegation setup.

## Start with a pre-determined domain

I am using `chris-davis.dev`, hosted at Cloudflare, so delegation takes an extra step. Create `mrf.chris-davis.dev` as a public hosted zone in Route 53, outside OpenTofu. The zone returns four NS records:

```text
ns-737.awsdns-28.net.
ns-472.awsdns-59.com.
ns-1218.awsdns-24.org.
ns-1874.awsdns-42.co.uk.
```

Create four NS records in Cloudflare named `mrf`, one for each Route 53 name server. Confirm the delegation:

```bash
dig +short NS mrf.chris-davis.dev
```

This does not change often because the zone is managed outside Terraform. OpenTofu looks the zone up by `domain_name` and never creates or deletes it. It writes the ACM validation records for `checkout.mrf.chris-davis.dev` and the failover records into this zone.

## Deploy the current single-root version

From `examples/multi-region-failover`:

```bash
tofu -chdir=terraform/env/dev init
tofu -chdir=terraform/env/dev apply
# or, if the example is already torn down:
./rebuild.sh --yes
```

One apply creates the Global Tables and replicas, both ACM certificates, both regional app stacks, and the Route 53 health check and failover records. Capture the outputs used below:

```bash
export CHECKOUT_FQDN=$(tofu -chdir=terraform/env/dev output -raw checkout_fqdn)
export PRIMARY_ENDPOINT=$(tofu -chdir=terraform/env/dev output -raw primary_api_endpoint)
export SECONDARY_ENDPOINT=$(tofu -chdir=terraform/env/dev output -raw secondary_api_endpoint)
export PRIMARY_REGION=us-east-1
export SECONDARY_REGION=us-west-2
```

## Test the healthy path

```bash
curl -sS "https://$CHECKOUT_FQDN/healthz"
# {"status": "ok", "region": "us-east-1"}
```

The primary region is serving.

## Run the drill

The supported drill is `./failover-drill.sh`. It reads the tofu outputs itself, so the exports above are only needed for the manual checks. Dry-run first, then run it live:

```bash
./failover-drill.sh --dry-run --yes   # print every mutation and API call, execute none
./failover-drill.sh --yes             # live drill
```

One run does the whole sequence:

1. **preflight** — checks `tofu`, `aws`, `curl`, `python3`; reads the six outputs; `GET`s both regional `/healthz`.
2. **ensure-sku** — creates `drill-sku` (100000 units) only if it is missing, so the drill never consumes a real SKU.
3. **seed-primary** — posts orders to the primary execute-api endpoint.
4. **failover** — points the Route 53 health check at a failing path (`--resource-path "$TRIGGER_PATH"`, default `/failover-drill-unhealthy`) with `--failure-threshold "$TRIGGER_FAILURE_THRESHOLD"` (default `1`, set with `--trigger-failure-threshold N`, 1–10), re-reads the check to confirm, and polls the custom-domain `/healthz` until `region` is the secondary. Detection takes about the check interval × failure threshold, plus the DNS record TTL. For example, a 30 s interval with `--trigger-failure-threshold 3` takes about 90 s.
5. **seed-secondary** — posts more orders to the secondary execute-api endpoint.
6. **integrity** — reads every drill order from both regions with consistent reads, waits for the copies to agree, and reports max/mean replication lag.
7. **idempotency** — replays an order unchanged (expects 200, no inventory movement) and with a different quantity (expects 409 `order_id_conflict`).
8. **failback** — restores the `ResourcePath` and `FailureThreshold` recorded in preflight, re-reads the check to confirm, and polls until the primary answers.
9. **sweeper** — waits until every drill order is `fulfilled` in the secondary.

The script needs `aws`, `tofu`, `curl`, and `python3`. `jq` is optional. The script reads the health check's settings only with `aws route53 get-health-check`: when `jq` is on `PATH` it pipes that JSON through `jq` (`.HealthCheck.HealthCheckConfig.<field>`); otherwise it uses `--query 'HealthCheck.HealthCheckConfig.<field>' --output text`. Either way the full JSON stays off the terminal. It appends a summary block to `data/fail-over-drill.log`.

Preflight refuses to start if the check has `Disabled=true` or `Inverted=true`, or no resource path. See the note below on why a disabled check cannot drive a failover.

If a run fails after the check was changed and before failback finishes, its exit trap sets the recorded `ResourcePath` and `FailureThreshold` back, so traffic does not stay pinned to the secondary. If that restore also fails, the trap prints the exact command to run by hand. `--skip-failback` is the deliberate exception: it leaves the check on `TRIGGER_PATH` for inspection, and you must restore it yourself.

> **Disabling the health check does not cause failover.** Route 53 treats `Disabled=true` as "always healthy", so traffic stays on the primary. The drill does not disable the check. It points the check at a failing path instead.

Run `./failover-drill.sh --help` for every flag (`--orders`, `--interval`, `--trigger-failure-threshold`, `--failover-timeout`, `--replica-timeout`, `--sweep-wait`, `--seed-retries`, `--seed-retry-delay`, `--skip-integrity`, `--skip-sweeper`, `--no-ensure-sku`, and the rest). Seed POSTs retry transient failures (`--seed-retries`, default 3; `--seed-retry-delay`, default 5 s), and each failing phase appends a timestamped `detail` line to `data/fail-over-drill.log`.

The script sets `AWS_PAGER=cat` and captures every `aws` call, so it never opens a pager. When you run the `aws` commands below by hand, the CLI may page its JSON output in `less`; either `export AWS_PAGER=cat` in your shell or add `--no-cli-pager` to each command. `--no-cli-pager` is not in every CLI version, so the script itself uses `AWS_PAGER=cat`. The manual commands below use `--query` so they work without `jq`.

### Manual fallback

If the script cannot run, for example because the IAM principal may not change the health check, force the DNS-layer failover by hand. This is the same mechanism, without the seeding, integrity, or sweeper checks:

```bash
export HEALTH_CHECK_ID=$(tofu -chdir=terraform/env/dev output -raw primary_health_check_id)
export TRIGGER_PATH=${TRIGGER_PATH:-/failover-drill-unhealthy}

# Record the originals first. Read state only with get-health-check.
ORIGINAL_RESOURCE_PATH=$(aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.ResourcePath' --output text)
ORIGINAL_FAILURE_THRESHOLD=$(aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.FailureThreshold' --output text)

# Route 53 now treats the primary as unhealthy. Do not parse the update output;
# confirm with get-health-check. Manual use only: add --no-cli-pager
# (or export AWS_PAGER=cat) so the CLI does not open less.
aws --no-cli-pager route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path "$TRIGGER_PATH" --failure-threshold 1 >/dev/null
aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold]' --output text

# Wait for the secondary to answer on the public hostname.
while true; do
  region=$(curl -sS "https://$CHECKOUT_FQDN/healthz" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("region",""))')
  echo "region=$region"
  [ "$region" = "$SECONDARY_REGION" ] && break
  sleep 15
done
```

Confirm the standby serves a checkout directly, then fail back:

```bash
curl -sS "$SECONDARY_ENDPOINT/inventory/widget"
curl -sS -X POST "$SECONDARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d '{"sku":"widget","quantity":1,"order_id":"drill-1"}'

aws --no-cli-pager route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path "$ORIGINAL_RESOURCE_PATH" --failure-threshold "$ORIGINAL_FAILURE_THRESHOLD" >/dev/null
aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold]' --output text
```

## Throttle alternative (secondary)

The way I first ran this: throttle the primary stage to zero so the health check fails on its own, rather than changing the check. This is a secondary option now. This is a secondary option now. It exercises the health check's detection (the `/healthz` call fails, ~90 s with a 30 s interval and 3 failures), but it only breaks the HTTP path; Lambda, DynamoDB, and the custom domain are untouched, and you must restore the limits yourself.

```bash
PRIMARY_API_ID=$(aws apigatewayv2 get-apis --region "$PRIMARY_REGION" \
  --query "Items[?Name=='mrf-us-east-1-api'].ApiId" --output text)
aws apigatewayv2 update-stage --region "$PRIMARY_REGION" --api-id "$PRIMARY_API_ID" \
  --stage-name '$default' \
  --default-route-settings ThrottlingBurstLimit=0,ThrottlingRateLimit=0

# restore (API Gateway defaults)
aws apigatewayv2 update-stage --region "$PRIMARY_REGION" --api-id "$PRIMARY_API_ID" \
  --stage-name '$default' \
  --default-route-settings ThrottlingBurstLimit=5000,ThrottlingRateLimit=10000
```

The API returns `{"message":"Too Many Requests"}` until you restore it. Observed timing from an earlier run, with the check left enabled:

```text
Thu Dec 3 18:29:06 EST 2026 {"status": "ok", "region": "us-east-1"}
set rate limits to 0    @ 6:30pm
set rate limits normal  @ 6:33pm  -> failed back, yes
set rate limits to 0    @ 6:36pm
set rate limits normal  @ 6:40pm  -> failed back, yes
```

## Notes

- The script simulates the failure at the DNS layer (the health check points at a failing path); the throttle alternative simulates it at the API layer and lets the check detect it. Neither kills the backend. For a compute-level outage, set the primary Lambdas' reserved concurrency to 0 and let the check decide — see the three outage modes in the README.
- Write fault tolerance is a separate topic. See the README "Split-brain demo" for the last-writer-wins behaviour.
- Do not apply the old multi-root layout over a live deployment. The old state now lives in `terraform/legacy-state/` and the new root starts empty. See the README section [Adopting a live legacy deployment](../README.md#adopting-a-live-legacy-deployment) for the import and clean-destroy options.
- A load test that exceeds the rate limit could trigger failover accidentally. Keep that in mind before running locust against the primary.
