# Multi-region failover

A runnable warm-standby reference system for an order checkout that shares inventory across regions. The primary region serves traffic; a second region is fully provisioned and takes over when a Route 53 health check marks the primary unhealthy. Data lives in DynamoDB Global Tables, so the standby reads and writes the same logical tables.

Architecture at a glance:

- **Route 53 failover** — `checkout.<domain>` is a pair of CNAME records, PRIMARY and SECONDARY, pointing at each region's API Gateway custom domain. An HTTPS health check on the primary's raw execute-api `/healthz` (30 s interval, 3 failures, TTL 60 s) decides which record answers.
- **Regional custom domains** — one ACM certificate per region for `checkout.<domain>`, DNS-validated in the existing zone, and a Regional API Gateway domain with a `$default` mapping in each stack. Clients get a valid certificate for the checkout hostname.
- **Two identical regional stacks** — API Gateway HTTP API plus Python 3.12 Lambdas (`checkout`, `inventory`, `healthz`, and `sweeper` in the standby only).
- **DynamoDB Global Tables** — `mrf-orders` and `mrf-inventory`, each with a replica in the standby region. Replication is asynchronous and last-writer-wins.
- **One transaction per checkout** — a conditional stock decrement and a conditional order insert in a single `TransactWriteItems` call, with idempotent replay on the same `order_id`.
- **Sweeper** — an EventBridge `rate(5 minutes)` schedule in the standby that promotes `pending` orders through the `status-index` GSI.

Diagram source: [`diagrams/multi-region-failover.drawio`](../../diagrams/multi-region-failover.drawio). The PNG/SVG export is a manual step; see [Diagram export](#diagram-export).

## Prerequisites

- **AWS credentials** with permission to manage DynamoDB tables and replicas, Lambda functions and roles, API Gateway HTTP APIs, CloudWatch Logs and Events, Route 53 records and health checks, ACM certificates (request, describe, delete), API Gateway custom domains and API mappings, and IAM roles/policies. The `global-data` module also needs read access to the hosted zone it looks up. `sts:GetCallerIdentity` is handy for a sanity check.
- **OpenTofu** `tofu` >= 1.6. The stacks are plain HCL and also work with Terraform 1.6+ if you swap the binary in every command below.
- **Python 3.11 or 3.12** for the test suite.
- **A public domain name with a public Route 53 hosted zone you create yourself.** OpenTofu never creates or deletes the zone: it looks it up by `domain_name`, so the zone must exist and be delegated before the first `tofu apply`. Create it in the console, or from the CLI:

  ```bash
  aws route53 create-hosted-zone --name "$DOMAIN" --caller-reference "mrf-$(date +%s)"
  aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN" \
    --query 'HostedZones[0].Id' --output text
  # then read the four NS records and set them at your registrar/DNS provider
  ```

  Delegate the zone by copying the four `NS` records Route 53 returns into your registrar or DNS provider, then confirm the delegation has propagated:

  ```bash
  dig +short NS "$DOMAIN"
  # must show the four awsdns-*.org / awsdns-*.com / awsdns-*.net / awsdns-*.co.uk servers
  ```

  The example only works when that zone is public and its name matches `domain_name` exactly. A private zone, or a name mismatch, makes the lookup fail. (The block above assumes `DOMAIN` is set to your domain; the deploy section exports it again.)

> **DNS delegation prerequisite (do this first).** A public hosted zone for `domain_name` must already exist, and if you delegate it from a parent zone (for example a Cloudflare or other registrar parent), the four `NS` records must be **live and resolvable before you apply**. The single apply creates ACM certificates whose DNS validation records are written into this zone, and it blocks on validation. An undelegated zone does not fail fast: the apply sits on the certificate validation step until delegation propagates. Confirm with `dig +short NS "$DOMAIN"` returning the four `awsdns` servers.

> **Cost warning.** This runs in two regions. Global Tables roughly double the table write cost and add cross-region replication transfer; the idle Lambdas and HTTP APIs are cheap but not free; the Route 53 health check is billed. Expect a few dollars a month at rest, plus normal request and transfer charges at demo traffic. Destroy the stacks when you are done (see [Teardown](#teardown)).

## Layout

```text
examples/multi-region-failover/
├── README.md
├── rebuild.sh               # one-shot rebuild/teardown helper
├── failover-drill.sh        # scripted failover/failback drill
├── lambda/
│   ├── common.py            # shared helpers: JSON responses, DynamoDB conversion, logging
│   ├── checkout.py          # POST /checkout
│   ├── inventory.py         # GET /inventory/{sku}
│   ├── healthz.py           # GET /healthz (no data-tier call)
│   └── sweeper.py           # scheduled promotion of pending orders
├── terraform/
│   ├── env/dev/             # the only root: providers, variables, outputs, main.tf
│   │   ├── main.tf          # four module calls (see dependency order below)
│   │   ├── providers.tf     # aws (primary region) + aws.secondary alias
│   │   ├── variables.tf
│   │   ├── outputs.tf
│   │   ├── versions.tf
│   │   └── terraform.tfvars.example
│   ├── modules/
│   │   ├── global-data/     # DynamoDB Global Tables, ACM certs + validation, zone lookup
│   │   ├── app-stack/       # per-region HTTP API + Lambda + IAM + regional custom domain
│   │   └── traffic/         # health check + PRIMARY/SECONDARY failover CNAMEs
│   └── legacy-state/        # old per-root state moved here for history (gitignored)
└── tests/
    ├── conftest.py
    ├── test_*.py
    └── requirements-dev.txt
```

There is **one root**: `terraform/env/dev`. Its `main.tf` calls four modules in a fixed, implicit order:

```text
global_data  ->  app_primary  +  app_secondary  ->  traffic
```

- **`global-data`** creates the two Global Tables and their replicas, the two Regional ACM certificates (one per region) and their DNS-validation records, and looks up the existing hosted zone. It uses both the default and `aws.secondary` providers.
- **`app-stack`**, called once per region as `app_primary` (sweeper off) and `app_secondary` (sweeper on), creates the HTTP API, Lambdas, IAM roles and the regional API Gateway custom domain. It reads the table names and the certificate from `global_data`.
- **`traffic`** creates the Route 53 health check and the PRIMARY/SECONDARY failover records. It reads the API hostnames from both app stacks and the zone ID from `global_data`.

Nothing tells you which phase to run: OpenTofu derives the order from the module references (`app_primary` needs `global_data`'s certificate, `traffic` needs both app stacks' hostnames). There are no cross-root outputs to copy. The root keeps one local state file, `terraform/env/dev/terraform.tfstate`; that is fine for a demo and wrong for production (see [Production deltas](#production-deltas--not-for-production)).

## Deploy (single apply)

One apply creates everything: the two Global Tables and their replicas, the two Regional ACM certificates and their validation records, both regional app stacks with their custom domains, and the Route 53 health check and failover records.

From `examples/multi-region-failover`, set the values once. `EXAMPLE_DIR` keeps every later block copy-pasteable.

```bash
export EXAMPLE_DIR=$(pwd)          # run this from examples/multi-region-failover
export DOMAIN=mrf.chris-davis.dev  # the example's deployed domain; use your own public hosted zone
export PRIMARY_REGION=us-east-1
export SECONDARY_REGION=us-west-2
```

Copy the example variables, set `domain_name`, and apply from the single root:

```bash
cd "$EXAMPLE_DIR/terraform/env/dev"
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set domain_name to a domain whose public hosted zone
# already exists and is delegated. The regions default to us-east-1 and us-west-2.
tofu init
tofu apply
```

The apply blocks on `aws_acm_certificate_validation` until ACM reports both certificates validated; it will sit there until `dig +short NS "$DOMAIN"` returns the Route 53 name servers. If the zone is not delegated yet, stop and fix delegation rather than waiting (see [Prerequisites](#prerequisites)).

The health check targets the primary's raw execute-api hostname, not `checkout.<domain>`, so it measures the origin rather than its own answer. The failover records point at the regional custom-domain targets when a custom domain exists, and fall back to the raw execute-api hostnames when it does not.

Capture the outputs you need for testing and the manual fallback (`failover-drill.sh` reads them itself):

```bash
export CHECKOUT_FQDN=$(tofu output -raw checkout_fqdn)
export PRIMARY_ENDPOINT=$(tofu output -raw primary_api_endpoint)
export SECONDARY_ENDPOINT=$(tofu output -raw secondary_api_endpoint)
export HEALTH_CHECK_ID=$(tofu output -raw primary_health_check_id)
printf 'checkout=%s\nprimary=%s\nsecondary=%s\nhealth_check=%s\n' \
  "$CHECKOUT_FQDN" "$PRIMARY_ENDPOINT" "$SECONDARY_ENDPOINT" "$HEALTH_CHECK_ID"
```

Other root outputs: `certificate_arn_primary`, `certificate_arn_secondary`, `primary_custom_domain_target`, `secondary_custom_domain_target`, `orders_table_name`, `inventory_table_name`.

### Feature flags

`terraform/env/dev` has two independent flags, both `true` by default in `terraform.tfvars.example`:

| Variable | Default | Effect |
|----------|---------|--------|
| `enable_custom_domain` | `true` | Creates one Regional ACM certificate per region and a regional API Gateway custom domain in each app stack. `false` creates no certificates and leaves both stacks on their raw execute-api endpoints. |
| `enable_traffic` | `true` | Creates the Route 53 health check and the PRIMARY/SECONDARY failover records. `false` creates only the tables, certificates and app stacks. |

They are independent, but **both can be `false` and the apply still needs the public hosted zone**: the `data.aws_route53_zone` lookup is unconditional. A missing or private zone fails the plan before anything is created.

Set either with a `-var` override or in `terraform.tfvars`. Optionally set `checkout_hostname` (it defaults to `checkout.$DOMAIN` and must equal `$DOMAIN` or be a subdomain of it). Changing `checkout_hostname` later is not a rename: it issues new certificates, repeats DNS validation, and rebuilds both custom domains in the same apply.

The health check and record timings are also root variables: `health_check_interval` (10 or 30), `health_check_failure_threshold` (2–10), and `record_ttl` (at least 60).

## Smoke test

Seed one SKU first. The stacks create empty tables, so `GET /inventory/widget` would otherwise return `404` and every checkout would fail the stock condition.

```bash
aws dynamodb put-item \
  --region "$PRIMARY_REGION" \
  --table-name mrf-inventory \
  --item '{"sku":{"S":"widget"},"quantity":{"N":"5"}}'
```

Call the primary regional endpoint directly. This is the path that works out of the box:

```bash
curl -sS "$PRIMARY_ENDPOINT/healthz"
# {"status": "ok", "region": "us-east-1"}

curl -sS "$PRIMARY_ENDPOINT/inventory/widget"
# {"sku": "widget", "quantity": 5}

curl -sS -X POST "$PRIMARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d '{"sku":"widget","quantity":2,"order_id":"demo-1"}'
# {"order_id": "demo-1", "sku": "widget", "quantity": 2, "status": "pending",
#  "created_at": "2026-11-28T12:00:00+00:00"}

curl -sS -X POST "$PRIMARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d '{"sku":"widget","quantity":99,"order_id":"demo-2"}'
# {"error": "insufficient_stock"}
```

Expected status codes are `201` for the first checkout and `409` for the over-order. To show the code explicitly:

```bash
curl -sS -o /dev/null -w '%{http_code}\n' -X POST "$PRIMARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d '{"sku":"widget","quantity":99,"order_id":"demo-3"}'
# 409
```

The public path is `checkout.<domain>`. With `DOMAIN=mrf.chris-davis.dev` this is `https://checkout.mrf.chris-davis.dev/healthz`. If you set `checkout_hostname`, use that host instead. No `-k` is needed, because the certificate is valid for the checkout hostname:

```bash
curl -sS "https://checkout.mrf.chris-davis.dev/healthz"
# {"status": "ok", "region": "us-east-1"}
```

If this fails with a certificate error or `403`, the custom domain is not wired up yet. The troubleshooting section lists the checks. For day-to-day testing you can still use `$PRIMARY_ENDPOINT` / `$SECONDARY_ENDPOINT`. The health check is unaffected either way, because it calls the execute-api hostname directly with SNI.

## Failover drill

`failover-drill.sh` runs the whole drill end to end: it seeds orders, forces a DNS-layer failover, proves the standby serves writes, checks cross-region replication, exercises idempotency, fails back, and waits for the sweeper. Run it from `examples/multi-region-failover`. It reads every value it needs from the tofu outputs, so there is nothing to export or paste first.

For the same drill as a human-run procedure with manual AWS CLI and `curl` commands, acceptance criteria, and rollback, see **[FAILOVER-DRILL.md](FAILOVER-DRILL.md)**. The script automates that procedure.

```bash
./failover-drill.sh --dry-run --yes   # print every mutation and API call, execute none
./failover-drill.sh --yes             # run the live drill
```

The dry run still resolves outputs, but it mutates nothing and only prints the regional `/healthz` checks (read-only; no calls). Without `--yes` the script prints the target and waits for you to type `yes` before it changes the health check.

Before it starts, the preflight reads the health check's current settings. It refuses to run if the check is **disabled** (`Disabled=true`) or **inverted** (`Inverted=true`), or if it has no resource path. See [Three ways to simulate an outage](#three-ways-to-simulate-an-outage) for why a disabled check cannot drive a failover.

The script sets `AWS_PAGER=cat` at startup and captures the output of every `aws` call, so the AWS CLI never starts a pager (`less`) and you never have to press `q`. If you run `aws` commands from this README by hand and the CLI pages its output, either set `AWS_PAGER=cat` for the shell or add `--no-cli-pager` to the command. `--no-cli-pager` is not available in every CLI version, so the script does not depend on it.

`jq` is optional. The script reads the health check's settings with `aws route53 get-health-check`. When `jq` is on `PATH`, the JSON goes through `jq`; when it is not, the script uses `--query 'HealthCheck.HealthCheckConfig.<Field>' --output text`. Either way the full JSON stays off the terminal. Python 3 still parses the API JSON for the endpoint checks. The manual commands below use the `--query` form, so they work without `jq`.

The script never parses the response of `update-health-check`. That response has a different shape (its settings are not under `HealthCheckConfig`). The script checks the exit code, then re-reads `ResourcePath` and `FailureThreshold` with `get-health-check` to confirm each change applied.

### What each phase proves

| Phase | What it does | What it proves |
|-------|--------------|----------------|
| `preflight` | Checks `tofu`, `aws`, `curl`, `python3` on `PATH`; reads the six outputs; reads the health check's `Disabled`, `Inverted`, `ResourcePath` and `FailureThreshold` with `get-health-check` (read-only) and records the two originals; `GET`s both regional `/healthz`. Refuses to start if the check is disabled or inverted, or has no resource path. | The example is applied, both regions are healthy, and the check is in a state a drill can use. |
| `ensure-sku` | Creates `drill-sku` at `DRILL_SKU_QUANTITY` (100000) **only if it does not exist**; leaves an existing quantity alone. | The drill has stock and never touches a real SKU. |
| `seed-primary` | `POST`s `--orders` (default 3) checkouts to the primary execute-api endpoint (`drill-<epoch>-NN`). | The primary accepts writes right before the flap, and gives the integrity phase orders written on the primary. |
| `failover` | `aws route53 update-health-check --resource-path "$TRIGGER_PATH" --failure-threshold "$TRIGGER_FAILURE_THRESHOLD"` (default `TRIGGER_PATH=/failover-drill-unhealthy`, default `TRIGGER_FAILURE_THRESHOLD=1`), re-reads the check to confirm both values, then polls `https://$CHECKOUT_FQDN/healthz` until `region` is the secondary. | The failover records move traffic, and reports how long it took. |
| `seed-secondary` | `POST`s another `--orders` to the secondary execute-api endpoint (`drill-<epoch>-s-NN`). | The standby accepts writes directly while it is serving. |
| `integrity` | Reads every drill order from both regions with `--consistent-read`, waits until both copies agree on `sku`/`quantity`/`status`, and measures per-order replication lag. | Writes reached both replicas; the lag is an empirical RPO. |
| `idempotency` | Replays the first primary order unchanged (expects 200 and no inventory movement), then replays it with a different quantity (expects 409 `order_id_conflict`). | Replay is a no-op and a conflicting reuse of an `order_id` is rejected. |
| `failback` | `aws route53 update-health-check --resource-path "$ORIGINAL_RESOURCE_PATH" --failure-threshold "$ORIGINAL_FAILURE_THRESHOLD"` (the values recorded in preflight), re-reads the check to confirm, then polls until `region` is the primary. | Traffic returns to the primary, and the check is back to its original settings. |
| `sweeper` | Waits until every drill order is `fulfilled` in the secondary (the standby runs the sweeper). | The sweeper promotes `pending` orders. |

The failover phase prints a live `HTTP <code> region=<region>` line on every poll and the summary reports the measured failover and failback durations, plus max and mean replication lag.

The script's trigger is fast. It points the check at `TRIGGER_PATH` and sets the failure threshold to `TRIGGER_FAILURE_THRESHOLD` (default 1), so with the default it reports the primary unhealthy after one failed probe: about one check interval (30 s with the default interval). Each extra failure required adds one check interval, so a threshold of 3 is about 90 s. The 60 s record TTL and Route 53 publication time add to that. The script reports the measured failover time.

When the check fails on its own instead (modes b and c below), the threshold you configured applies: with a 30 s interval and 3 consecutive failures, the primary is marked unhealthy after about 90 s. Either way the budget is well inside the 5-minute RTO.

### Three ways to simulate an outage

The script uses the first. The others exercise different layers, and each has a tradeoff.

**a. Point the health check at a failing path — what the script does.** The script sets the check's `ResourcePath` to `TRIGGER_PATH` (default `/failover-drill-unhealthy`). The primary API returns 404 for that path, and Route 53 counts a 404 as a failed check. The origin still works and nothing else is touched. Route 53 is told the primary is unhealthy, so this simulates "the region is down" at the DNS layer. It is reversible (the script restores the original path and threshold), breaks no resources, and never touches the app. It proves the failover records and TTL behaviour. It does *not* prove the health check would notice a real outage — you are making the decision for it.

> **Disabling the health check does not cause failover.** Route 53 treats `Disabled=true` as "always healthy", so traffic stays on the primary. This is the trap we hit: an earlier version of this drill disabled the check and never failed over. Do not disable the check to simulate an outage. The script refuses to start if the check is already disabled.

**b. Throttle the API stage to zero (the old burst=0 drill).** Set the primary stage's rate and burst limits to 0 so every request returns HTTP 429, then restore them. This simulates an API-level outage and does exercise the health check's own detection (the `/healthz` call fails, ~90 s, then failover). It only breaks the HTTP path: Lambda, DynamoDB and the regional custom domain are untouched, and restoring the limits is manual.

```bash
PRIMARY_API_ID=$(aws apigatewayv2 get-apis --region "$PRIMARY_REGION" \
  --query "Items[?Name=='mrf-us-east-1-api'].ApiId" --output text)
aws apigatewayv2 update-stage --region "$PRIMARY_REGION" --api-id "$PRIMARY_API_ID" \
  --stage-name '$default' \
  --default-route-settings ThrottlingBurstLimit=0,ThrottlingRateLimit=0

# restore when done (these are API Gateway's defaults)
aws apigatewayv2 update-stage --region "$PRIMARY_REGION" --api-id "$PRIMARY_API_ID" \
  --stage-name '$default' \
  --default-route-settings ThrottlingBurstLimit=5000,ThrottlingRateLimit=10000
```

**c. Reserved concurrency = 0 on the primary Lambdas.** Set the primary functions' reserved concurrency to 0 so every invocation throttles; `/healthz` fails and Route 53 fails over on its own. This simulates "compute dead, DNS path alive" and catches a stuck-on-broken-primary scenario: the check, not a human, decides whether traffic moves.

```bash
for fn in healthz checkout inventory; do
  aws lambda put-function-concurrency --region "$PRIMARY_REGION" \
    --function-name "mrf-$PRIMARY_REGION-$fn" --reserved-concurrent-executions 0
done

# restore: removing the reservation returns the function to unreserved concurrency
for fn in healthz checkout inventory; do
  aws lambda delete-function-concurrency --region "$PRIMARY_REGION" \
    --function-name "mrf-$PRIMARY_REGION-$fn"
done
```

The function and API names above assume the default `name_prefix = "mrf"` and primary region `us-east-1`. Adjust them if you changed either.

### Data integrity and the empirical RPO

The integrity phase reads every drill order from both regions with `--consistent-read` and waits until the two copies agree on `sku`, `quantity` (always 1) and `status`. It then prints each order's replication lag and a max/mean line. Lag is measured from the moment an order was `POST`ed to the moment both replicas reported it, so the max is an **empirical RPO**: how much recent data the standby would have been missing if the primary had died at the moment you failed over. Global Tables replicate asynchronously, so this is an observation, not a guarantee. Run the drill a few times to see the spread; use it to decide whether a few seconds of writes can be lost, or whether you need a stronger data strategy.

### Idempotency and conflicts

The idempotency phase talks to the primary execute-api endpoint directly (not the custom domain), so it runs while DNS still points at the secondary. It `POST`s the first primary order twice with the same `order_id` and compares inventory before and after:

- **Same `order_id` and payload → HTTP 200.** The replay is a no-op: the order already exists, the conditional stock decrement did not run again, and inventory is unchanged.
- **Same `order_id`, different payload (quantity 2) → HTTP 409 `order_id_conflict`.** The order is already written; the API refuses to silently change it. Treat a 409 as a caller bug, not a retryable error.

Conflicts are not merged. If the same `order_id` is later written with a different payload after failback, Global Tables resolve the item copy **last-writer-wins**, so the later write wins outright and the earlier one is dropped.

### Safety and the drill SKU

`failover-drill.sh` changes live AWS resources, so it has guard rails:

- **`--yes` is required for the failover action.** Without it the script prints the target and waits for you to type `yes`.
- **`--dry-run` prints every mutation and API call and executes none.** The preflight still reads the tofu outputs; it prints the regional `/healthz` checks (read-only; no calls) instead of making them.
- **An exit trap restores the check.** If the run exits early — an error, Ctrl-C, `SIGTERM` — after the script changed the check's path or threshold and before failback completed, the trap sets `--resource-path` and `--failure-threshold` back to the values recorded in preflight, and confirms them. If that restore also fails, the script prints the exact command to run by hand. A failed drill does not leave traffic pinned to the secondary.
- **`--skip-failback` is the deliberate exception.** It leaves the check on `TRIGGER_PATH` and traffic on the secondary so you can inspect the standby. The trap does not restore it in that mode; restore it yourself when you are done.
- **The drill uses a dedicated `drill-sku`.** `ensure-sku` creates it at 100000 units if it is missing, and `--no-ensure-sku` skips the check entirely. Real SKUs are never consumed. Each drill order takes one unit from `drill-sku`, so a long series of drills can eventually exhaust it; delete or reset the item, or pick a different `SKU`, if that happens.

Run `./failover-drill.sh --help` for the full flag list.

| Flag | Effect |
|------|--------|
| `--yes` | Skip the confirmation before pointing the health check at `TRIGGER_PATH`. |
| `--dry-run` | Print every mutation and API call; execute none. |
| `--orders N` | Orders seeded per batch, primary and secondary. Default `3`; must be 1–50 (cost guard). |
| `--seed-retries N` | Retries per seed POST on transient failures: HTTP 429, 500, 502, 503, 504, or 409 `insufficient_stock` (a stale replica during failover). Never retried: 400, 403, 404, 409 `order_id_conflict`. Must be 0–10. Default `3`. |
| `--seed-retry-delay S` | Seconds between seed retries. Must be 1–60. Default `5`. |
| `--interval S` | Polling interval in seconds. Default `15`. |
| `--trigger-failure-threshold N` | Failed health checks before Route 53 marks the primary unhealthy during the failover. Must be 1–10. Default `1`. |
| `--failover-timeout S` | Max wait for failover and failback. Default `600`. |
| `--replica-timeout S` | Max wait for each order to replicate to both regions. Default `300`. |
| `--sweep-wait S` | Max wait for the sweeper to fulfil every order. Default `600`. |
| `--skip-failback` | Leave traffic on the secondary; does not restore the check. |
| `--hold-before-failback` | Pause for Enter before restoring the check. |
| `--skip-integrity` | Skip the cross-region replication check. |
| `--skip-sweeper` | Skip the sweeper wait. |
| `--no-ensure-sku` | Do not create or verify the drill SKU. |
| `--help`, `-h` | Print usage and exit. |

Environment variables use the same names as the flags: `PRIMARY_REGION`, `SECONDARY_REGION`, `ORDERS`, `SKU` (default `drill-sku`), `POLL_INTERVAL`, `FAILOVER_TIMEOUT`, `REPLICA_TIMEOUT`, `SWEEP_WAIT`, and `DRILL_SKU_QUANTITY`. `TRIGGER_PATH` (default `/failover-drill-unhealthy`) is the health check path the drill points at to fail the primary over. It must start with `/`, must not be the check's own resource path (`/healthz` in this example), and should be a path the primary API does not serve. `TRIGGER_FAILURE_THRESHOLD` (default `1`, the `--trigger-failure-threshold` flag) is the `FailureThreshold` set during the failover; it must be an integer from 1 to 10. The original threshold is restored on failback either way. `DRILL_SEED_RETRIES` (default `3`, the `--seed-retries` flag) and `DRILL_SEED_RETRY_DELAY` (default `5`, the `--seed-retry-delay` flag) set the seed retry count (0–10) and the delay between attempts in seconds (1–60). `DRILL_LOG` overrides the log path. A summary block from every live run is appended to `data/fail-over-drill.log`. Each failing phase also appends a timestamped `detail` line with the actionable context: the seed POST status and body, the last HTTP status and region on a failover or failback timeout, the order and field on an integrity mismatch, the replayed or conflicting response on an idempotency mismatch, the unfulfilled orders on a sweeper timeout, and any health-check update or restore failure. Nothing is written to the log in `--dry-run`.

### Manual fallback

If the script cannot run, you can still force the DNS-layer failover by hand. This is the same mechanism the script uses, minus the seeding, integrity and sweeper checks. Run it from `examples/multi-region-failover`:

```bash
export CHECKOUT_FQDN=$(tofu -chdir=terraform/env/dev output -raw checkout_fqdn)
export HEALTH_CHECK_ID=$(tofu -chdir=terraform/env/dev output -raw primary_health_check_id)
export SECONDARY_REGION=${SECONDARY_REGION:-us-west-2}
export TRIGGER_PATH=${TRIGGER_PATH:-/failover-drill-unhealthy}

# Record the settings to restore later. Read them only with get-health-check.
ORIGINAL_RESOURCE_PATH=$(aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.ResourcePath' --output text)
ORIGINAL_FAILURE_THRESHOLD=$(aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.FailureThreshold' --output text)

# Point the check at a path the primary does not serve, with threshold 1. Route 53
# then reports the primary unhealthy. Do not parse the update output; it has a
# different shape. Confirm the change with get-health-check instead.
# --no-cli-pager stops the CLI from opening less; on older CLI versions use AWS_PAGER=cat instead.
aws --no-cli-pager route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path "$TRIGGER_PATH" --failure-threshold 1 >/dev/null
aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold]' --output text

# Watch the checkout hostname until the secondary answers.
while true; do
  region=$(curl -sS "https://$CHECKOUT_FQDN/healthz" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("region",""))')
  echo "region=$region"
  [ "$region" = "$SECONDARY_REGION" ] && break
  sleep 15
done

# Fail back when done: restore the recorded path and threshold, then confirm.
aws --no-cli-pager route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path "$ORIGINAL_RESOURCE_PATH" --failure-threshold "$ORIGINAL_FAILURE_THRESHOLD" >/dev/null
aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold]' --output text
```

> **Do not disable the check to simulate an outage.** `Disabled=true` makes Route 53 treat the check as always healthy, so traffic stays on the primary. Use the path and threshold change above, or the script.

## Split-brain demo (the teaching moment)

Leave the primary healthy and write to the standby **directly**, bypassing Route 53. This simulates two writers accepting orders for the same SKU at once.

```bash
# Standby accepts a checkout while the primary is still serving.
curl -sS -X POST "$SECONDARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d '{"sku":"widget","quantity":1,"order_id":"split-1"}'

# Read the same item from each region.
aws dynamodb get-item --region "$PRIMARY_REGION" --table-name mrf-inventory \
  --key '{"sku":{"S":"widget"}}' --query 'Item.quantity.N' --output text

aws dynamodb get-item --region "$SECONDARY_REGION" --table-name mrf-inventory \
  --key '{"sku":{"S":"widget"}}' --query 'Item.quantity.N' --output text
```

Both reads report a decrement for a moment, then the replicas converge. Global Tables resolve conflicts **last-writer-wins per item**, so one decrement survives and the other is silently dropped. The SKU can therefore be oversold even though each region's conditional decrement (`attribute_exists(sku) AND quantity >= :qty`) passed locally.

This is deliberate. The example uses a single writer plus failover, not active/active. If you need multi-region writes, allocate stock per region (escrow) or use one writer per SKU; a global counter is not what DynamoDB gives you.

## Failback

`failover-drill.sh` fails back on its own: after the idempotency phase it restores the health check's original `ResourcePath` and `FailureThreshold` (recorded in preflight) and polls until the primary answers. `--skip-failback` is the only way it leaves traffic on the secondary, and that is for inspecting the standby, not a normal finish.

If you changed the check by hand (see [Manual fallback](#manual-fallback)), restore the path and threshold you recorded, then wait for the PRIMARY record to pass again and traffic to return:

```bash
export CHECKOUT_FQDN=$(tofu -chdir=terraform/env/dev output -raw checkout_fqdn)
export HEALTH_CHECK_ID=$(tofu -chdir=terraform/env/dev output -raw primary_health_check_id)
export PRIMARY_REGION=${PRIMARY_REGION:-us-east-1}
# ORIGINAL_RESOURCE_PATH and ORIGINAL_FAILURE_THRESHOLD: the values recorded in Manual fallback.

aws --no-cli-pager route53 update-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path "$ORIGINAL_RESOURCE_PATH" --failure-threshold "$ORIGINAL_FAILURE_THRESHOLD" >/dev/null
aws --no-cli-pager route53 get-health-check --health-check-id "$HEALTH_CHECK_ID" \
  --query 'HealthCheck.HealthCheckConfig.[ResourcePath,FailureThreshold]' --output text

while true; do
  region=$(curl -sS "https://$CHECKOUT_FQDN/healthz" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("region",""))')
  echo "region=$region"
  [ "$region" = "$PRIMARY_REGION" ] && break
  sleep 15
done
```

Replication is bidirectional, so there is no manual re-seed. Two caveats:

- Writes in flight during the flip can be lost. LWW keeps one copy of a conflicting item; it does not merge.
- The sweeper runs only in the standby on a 5-minute schedule. Orders left `pending` are promoted on its next run after it is reachable again.

## Tests

The suite is offline: `moto` emulates DynamoDB, credentials are dummy, and no AWS call leaves the machine.

```bash
cd "$EXAMPLE_DIR"
python3 -m venv .venv
. .venv/bin/activate
pip install -r tests/requirements-dev.txt
python3 -m pytest -q
```

Expected: **48 passed** (pytest 8.x, moto 5.x). The tests cover checkout atomicity and idempotency, invalid input, inventory reads, healthz, the sweeper's pagination and conditional-update races, and the shared response helpers.

### Local verification

Run these from `examples/multi-region-failover`. The format check covers the whole `terraform/` tree; validate each root and module separately because they are independent configurations:

```bash
tofu fmt -check -recursive terraform/

tofu -chdir=terraform/env/dev init -backend=false
tofu -chdir=terraform/env/dev validate

for module in modules/global-data modules/traffic modules/app-stack; do
  tofu -chdir="terraform/$module" init -backend=false
  tofu -chdir="terraform/$module" validate
done

.venv/bin/python -m pytest tests -q   # or a venv with tests/requirements-dev.txt
```

`init -backend=false` does not touch state or AWS. Delete the `.terraform` directories afterwards if you do not want them lying around.

## Diagram export

The source is [`diagrams/multi-region-failover.drawio`](../../diagrams/multi-region-failover.drawio). No draw.io CLI is installed in this repo, so the export is manual:

1. Open the `.drawio` file in draw.io (desktop or the web app).
2. Export a PNG or SVG beside the source (`diagrams/multi-region-failover.png` or `.svg`).
3. Commit the export. Generated render artifacts belong in `diagrams/.render/`, which is gitignored — never link to that directory.

Do not invent a PNG path in the README or post before the export exists.

## Teardown

One destroy removes the whole example. OpenTofu derives the order from the module references: the failover records and health check go first, then both app stacks (releasing their custom domains), then the two ACM certificates and their validation records, then the Global Tables and their replicas.

From `examples/multi-region-failover`:

```bash
tofu -chdir=terraform/env/dev destroy

# or let the helper destroy and wait for the tables:
./rebuild.sh --destroy-only    # destroy, wait, stop
./rebuild.sh --destroy         # destroy, wait, rebuild
```

DynamoDB deletes a table asynchronously, so the destroy can return before the tables are gone. Poll both regions until each table reports `ResourceNotFoundException` (change the region list if you deployed elsewhere):

```bash
for region in us-east-1 us-west-2; do
  for table in mrf-orders mrf-inventory; do
    if aws dynamodb describe-table --region "$region" --table-name "$table" \
         --query 'Table.TableStatus' --output text 2>&1 | grep -q ResourceNotFoundException; then
      echo "$table in $region: gone"
    else
      echo "$table in $region: still there"
    fi
  done
done
```

`./rebuild.sh --destroy` and `--destroy-only` do this wait for you, giving each table in each region its own `TABLE_WAIT_SECONDS` budget (default 600 s) and polling every 15 s.

Deletion protection and point-in-time recovery are **off** for the demo, so the table destroy is immediate and unrecoverable. Do not run this against anything you care about.

The two certificates live in the root (`module.global_data`). OpenTofu destroys them only after both app stacks have released their custom domains, so the destroy does not hit the API Gateway "base path mapping" error described in [Troubleshooting](#troubleshooting).

The **Route 53 hosted zone is never created or deleted**. OpenTofu only looks it up by `domain_name`, so `tofu destroy` leaves the zone and any other records in it untouched. Delete the zone yourself if you created it for this demo.

## Rebuild after teardown

There is one root, `terraform/env/dev`, so a rebuild is one apply followed by a smoke test. `rebuild.sh` wraps the apply (and optionally the teardown) so you do not paste the commands one at a time. It is a helper for this demo, not a production deploy tool. Run it from anywhere; it finds the example directory from its own path.

```bash
./rebuild.sh --dry-run --yes   # print every mutating command, execute nothing
./rebuild.sh                   # apply, then poll the checkout URL (asks you to type "yes")
./rebuild.sh --destroy         # destroy, wait for the tables, then apply and smoke test
./rebuild.sh --destroy-only    # destroy and wait for the tables, then stop
```

The commands behind it are a single apply or destroy, then a `curl` smoke test:

```bash
tofu -chdir=terraform/env/dev apply
tofu -chdir=terraform/env/dev destroy
curl -fsS "https://checkout.$DOMAIN/healthz"
```

Flags:

| Flag | Effect |
|------|--------|
| `--destroy` | Runs the [Teardown](#teardown) destroy, waits until `mrf-orders` and `mrf-inventory` are gone in both regions, then rebuilds and runs the smoke test. |
| `--destroy-only` | Runs the same destroy and table wait, then exits 0. It does not rebuild and does not run the smoke test. It does not require empty state, so it is the way to get an empty example. Mutually exclusive with `--destroy`: passing both exits 1. |
| `--dry-run` | Prints each mutating command with a `[dry-run]` prefix and runs none of them. Read-only checks (AWS identity, hosted zone, DNS delegation, `tofu state list`) still run. |
| `--yes` | Skips the confirmation prompt. Without it, the script prints the target and what it will create, and waits for you to type `yes`. |
| `--help` | Prints usage and the environment variables, then exits 0. |

Environment variables:

| Variable | Default | Purpose |
|----------|---------|---------|
| `DOMAIN` | `domain_name` from `terraform/env/dev/terraform.tfvars` | Domain whose public hosted zone must already exist. The script fails if it is unset and cannot be read from that file. |
| `PRIMARY_REGION` | `us-east-1` | Primary region, passed to the root and used for table polling. |
| `SECONDARY_REGION` | `us-west-2` | Secondary region, same treatment. |
| `CHECKOUT_HOSTNAME` | `checkout.$DOMAIN` | Checkout hostname, passed to the root. |
| `TABLE_WAIT_SECONDS` | `600` | Max wait **per table, per region** during `--destroy` and `--destroy-only`. Each of the four table/region pairs gets its own budget. |
| `CURL_RETRIES` | `20` | Smoke-test attempts against `https://$CHECKOUT_HOSTNAME/healthz`, 5 s apart. |
| `FORCE` | `0` | Set `FORCE=1` to rebuild even though the root already has state (see below). |

**What the script checks first (preflight):**

- `tofu` and `aws` are on `PATH`, and `aws sts get-caller-identity` succeeds.
- A public Route 53 zone named `$DOMAIN` exists. The script looks it up and never creates or deletes it.
- If `dig` is installed, `dig +short NS "$DOMAIN"` includes `awsdns`. Without `dig` the script warns and continues.
- `terraform/env/dev/.terraform` exists. If it does not, the script runs `tofu -chdir=terraform/env/dev init -input=false`.

**State guard.** Without `--destroy` or `--destroy-only`, `tofu -chdir=terraform/env/dev state list` must be empty. If it is not, the script stops and tells you to run `--destroy` (or `--destroy-only`, then rebuild) first. Both destroy modes skip the guard. `FORCE=1` overrides this and rebuilds on top of the existing state. In `--dry-run` the guard prints a warning and continues.

**Dependency order.** The apply creates everything in one pass. OpenTofu derives the order from the module references:

1. `global_data` creates the tables and replicas and both ACM certificates, and waits until both certificates are validated.
2. `app_primary` and `app_secondary` create the HTTP APIs, Lambdas, IAM roles and custom domains, using the certificate from their own region.
3. `traffic` creates the health check and the PRIMARY/SECONDARY failover records once both app stacks have reported their hostnames.

**Smoke test.** After the apply, the script polls `https://$CHECKOUT_HOSTNAME/healthz` up to `CURL_RETRIES` times, 5 s apart, and prints the response body on success. If it never succeeds, the script exits 1 and prints the last error.

**Replica wait.** The apply does not poll replica status itself; the provider returns when the replicas are created, and certificate validation gates the app stacks. To check by hand, use `aws dynamodb describe-table --query 'Table.Replicas'` in either region. In `--destroy` and `--destroy-only` modes the script polls `aws dynamodb describe-table` every 15 s in both regions for both tables until each returns `ResourceNotFoundException`, or until that table's `TABLE_WAIT_SECONDS` runs out. A table that is already gone counts as done.

**Stale tfvars caveat.** The script never edits `terraform/env/dev/terraform.tfvars`. It passes the values that change between runs as `-var` overrides: `domain_name`, `checkout_hostname`, `primary_region`, `secondary_region`, `enable_custom_domain=true`, and `enable_traffic=true`. Everything else comes from that one `terraform.tfvars` as it is: table names, health check settings, record TTL, log level and retention. If one of those was edited for another deployment, the rebuild will use it, so check the file before you run the script. The two feature flags are pinned to `true` by the script, so a local `enable_custom_domain = false` cannot silently drop the certificates.

## Production deltas / not for production

- **No authentication.** The API routes are public. Add an authorizer (JWT, IAM, or Lambda) before exposing anything.
- **Deletion protection and PITR are off**, and the tables use the AWS-owned key. Enable both, use a customer-managed KMS key, and alarm on `ReplicationLatency`.
- **Local state, one root.** This is a dev environment: a single root (`terraform/env/dev`) with one local `terraform.tfstate`. For production, use a remote backend with locking (for example S3 with DynamoDB state locking, or HCP Terraform) and create one root per stage (`env/staging`, `env/prod`) so stages cannot share state. Keep the shared logic in `terraform/modules`, and give each environment its own state key or workspace.
- **Single-writer discipline is required.** The conditional update prevents overselling inside one region, not across replicas. Keep writes in one region, or partition stock per region.
- **The custom domain is minimal.** Each region has a single-name ACM certificate, a Regional domain with a TLS 1.2 policy, and a `$default` mapping. There is no WAF, no access logging, and no alarm on the domain. Add those before real traffic depends on it.
- **Automated failover** is a much better fit than disabling a health check by hand. Route 53 Application Recovery Controller (ARC) routing controls give you audited, reversible traffic shifts; `failover-drill.sh` is a scripted learning drill, not a production control plane.
- **The sweeper is a stand-in.** EventBridge Global Endpoints are the managed alternative for cross-region event delivery. SQS is regional, so messages sitting in a dead region are trapped — that is exactly why this example runs a sweeper in the standby instead of relying on a queue.
- **No game day, no confidence.** Schedule the drill and failback; a failover you have not run is a drawing.

## Adopting a live legacy deployment

The refactor collapsed three roots (`terraform/global-data`, `terraform/app-primary`, `terraform/app-secondary`) into one root, `terraform/env/dev`. The old roots' state was moved to `terraform/legacy-state/`, which is gitignored. Those files are history only: the example never reads them, and nothing in the new root knows about the old state.

If a deployment created by the old roots is still live, a plain `tofu -chdir=terraform/env/dev apply` is not safe. The new root starts with empty state, so OpenTofu would try to create a second copy of every resource. The names collide with the live objects (table names, IAM roles, API names, certificates), so the apply fails or partially creates. `./rebuild.sh --destroy` does not help either: it destroys from the new root's empty state, so it removes nothing and leaves the old deployment running.

A plain apply from `env/dev` is only safe when the environment has no resources: `tofu -chdir=terraform/env/dev state list` is empty, which is the current active state here. If it is not empty, or the old deployment is still live, choose one of the two options below.

### Option A: import the live resources

Importing adopts the existing resources into the new root. Nothing is recreated and the data stays put. Work from `examples/multi-region-failover`:

```bash
tofu -chdir=terraform/env/dev init

# One import per address, using the real ID for each resource.
tofu -chdir=terraform/env/dev import 'module.global_data.aws_dynamodb_table.orders' mrf-orders
tofu -chdir=terraform/env/dev import 'module.global_data.aws_dynamodb_table.inventory' mrf-inventory
```

The addresses below are the complete set the new root expects. `for_each` resources take a key (`["checkout"]`, `["inventory"]`, `["healthz"]`, and `["sweeper"]` in the secondary stack only); `count` resources take `[0]`. Every ID is environment-specific: fetch it from AWS with the CLI or console, do not copy an ID from another account or region.

**`module.global_data`**

| Address | ID to fetch |
|---------|-------------|
| `module.global_data.aws_dynamodb_table.orders` | Table name (`mrf-orders`). |
| `module.global_data.aws_dynamodb_table.inventory` | Table name (`mrf-inventory`). |
| `module.global_data.aws_acm_certificate.primary[0]` | Primary-region certificate ARN. |
| `module.global_data.aws_acm_certificate.secondary[0]` | Secondary-region certificate ARN. |
| `module.global_data.aws_acm_certificate_validation.primary[0]` | Same primary certificate ARN. |
| `module.global_data.aws_acm_certificate_validation.secondary[0]` | Same secondary certificate ARN. |
| `module.global_data.aws_route53_record.cert_validation_primary["<checkout_fqdn>"]` | DNS validation CNAME (zone ID, record name, type). |
| `module.global_data.aws_route53_record.cert_validation_secondary["<checkout_fqdn>"]` | Same CNAME values, written by the secondary certificate. |

The `cert_validation_*` key is your checkout hostname, for example `"checkout.mrf.chris-davis.dev"`. `data.aws_route53_zone.this` is a data source; there is nothing to import for it.

**`module.app_primary` and `module.app_secondary`**

Use the same addresses twice, once with each module prefix. Both app stacks have these:

| Address (prefix with `module.app_primary.` or `module.app_secondary.`) | ID to fetch |
|---------|-------------|
| `aws_apigatewayv2_api.this` | API ID. |
| `aws_apigatewayv2_stage.default` | API ID and stage name (`$default`). |
| `aws_apigatewayv2_integration.fn["healthz" / "inventory" / "checkout"]` | API ID and integration ID. |
| `aws_apigatewayv2_route.this["healthz" / "inventory" / "checkout"]` | API ID and route ID. |
| `aws_lambda_permission.apigw["healthz" / "inventory" / "checkout"]` | Function name and statement ID. |
| `aws_apigatewayv2_domain_name.this` | Custom domain name (`checkout.<domain>`). |
| `aws_apigatewayv2_api_mapping.this` | Custom domain name and API mapping ID. |
| `aws_lambda_function.fn["healthz" / "inventory" / "checkout"]` | Function name. |
| `aws_iam_role.fn["healthz" / "inventory" / "checkout"]` | Role name. |
| `aws_iam_role_policy.logs["healthz" / "inventory" / "checkout"]` | Role name and policy name (`logs`). |
| `aws_iam_role_policy.table_access["inventory" / "checkout"]` | Role name and policy name (`dynamodb`). `healthz` has no table-access policy. |
| `aws_cloudwatch_log_group.fn["healthz" / "inventory" / "checkout"]` | Log group name. |

The secondary stack also has the sweeper:

| Address (prefix with `module.app_secondary.`) | ID to fetch |
|---------|-------------|
| `aws_lambda_function.fn["sweeper"]` | Function name. |
| `aws_iam_role.fn["sweeper"]` | Role name. |
| `aws_iam_role_policy.logs["sweeper"]` | Role name and policy name (`logs`). |
| `aws_iam_role_policy.table_access["sweeper"]` | Role name and policy name (`dynamodb`). |
| `aws_cloudwatch_log_group.fn["sweeper"]` | Log group name. |
| `aws_cloudwatch_event_rule.sweeper[0]` | Rule name. |
| `aws_cloudwatch_event_target.sweeper[0]` | Rule name and target ID. |
| `aws_lambda_permission.sweeper_events[0]` | Function name and statement ID. |

**`module.traffic`**

| Address | ID to fetch |
|---------|-------------|
| `module.traffic.aws_route53_health_check.primary[0]` | Health check ID. |
| `module.traffic.aws_route53_record.checkout_primary[0]` | Zone ID, record name, type and set identifier (`primary-<region>`). |
| `module.traffic.aws_route53_record.checkout_secondary[0]` | Zone ID, record name, type and set identifier (`secondary-<region>`). |

The `tofu import` ID syntax for each resource type is in the AWS provider docs; the table says which identifier to find. After importing everything, `tofu -chdir=terraform/env/dev plan` should report no changes. Fix drift or import a missed address, then apply and run the smoke test:

```bash
tofu -chdir=terraform/env/dev plan
tofu -chdir=terraform/env/dev apply
curl -fsS "https://checkout.$DOMAIN/healthz"
```

If your provider version cannot import one of the addresses (certificate validation is the usual suspect), use Option B instead of mixing approaches.

### Option B: destroy the old deployment, then apply the new root

This is simpler to script, but it **destroys the live deployment**, including the tables and their data. Deletion protection and point-in-time recovery are off. Take a backup first if the data matters.

1. Check out the pre-refactor commit. `4f47925` is `main` before the single-root refactor.
   ```bash
   git switch --detach 4f47925
   ```
2. Put the legacy state back into the old root directories:
   ```bash
   cd examples/multi-region-failover
   cp terraform/legacy-state/global-data/* terraform/global-data/
   cp terraform/legacy-state/app-primary/* terraform/app-primary/
   cp terraform/legacy-state/app-secondary/* terraform/app-secondary/
   ```
   At this commit the three root directories exist and contain the old configuration.
3. Destroy in the old order: traffic off, then both app roots, then the data root.
   ```bash
   cd terraform/global-data
   tofu init
   tofu apply -var "enable_traffic=false"

   cd ../app-secondary
   tofu init
   tofu destroy

   cd ../app-primary
   tofu init
   tofu destroy

   cd ../global-data
   tofu destroy
   ```
4. Return to this branch and apply the single root:
   ```bash
   cd ../..                     # back to examples/multi-region-failover
   git switch fix/terraform-sub-modules
   tofu -chdir=terraform/env/dev init
   ./rebuild.sh --yes
   ```
   The restored state in the old directories is local and gitignored; remove those files after the destroy so they cannot be applied by accident.

Whichever option you choose, confirm `tofu -chdir=terraform/env/dev state list` matches what you expect before the first apply. An empty new state with a live legacy deployment is exactly the collision case this section exists to prevent.

## Troubleshooting

- **Health check stays green when it should be red.** Check the path and hostname on the check (`aws route53 get-health-check --id "$HEALTH_CHECK_ID"`), confirm `enable_sni=true`, and make sure you are editing the check attached to the PRIMARY record, not a different one.
- **DNS still returns the old region.** The record TTL is 60 s; resolvers and clients may cache longer. Re-run `dig +short "checkout.$DOMAIN"` and try a different resolver.
- **`ReplicaStatus` is not `ACTIVE`.** Replication is asynchronous. Wait, then re-check `describe-table`. Applies against a table whose replica is still creating can fail.
- **`data.aws_route53_zone` lookup fails.** The root looks up the zone on every plan and apply, whether or not `enable_traffic` is set, so the zone must already exist. Make sure it is public, its name matches `domain_name` exactly, and its name servers are delegated at your registrar.
- **Destroying the stack removes your DNS records.** `tofu destroy` deletes the root's failover records and health check, so `checkout.<domain>` stops resolving. It does not delete the hosted zone itself. See [Teardown](#teardown).
- **`checkout.<domain>` returns a certificate error or 403.** Check in this order:
  1. `enable_custom_domain` is `true` in `terraform/env/dev`, and `tofu -chdir=terraform/env/dev output certificate_arn_primary` / `certificate_arn_secondary` are not null.
  2. Both app stacks use the same `checkout_fqdn` and the certificate from their own region (`app_primary` gets `certificate_arn_primary`, `app_secondary` gets `certificate_arn_secondary`). A certificate from the other region fails the apply or the domain.
  3. The PRIMARY and SECONDARY records point at `custom_domain_target` (`dig +short "checkout.$DOMAIN"` should return the `d-*.execute-api.<region>` name), not at the raw execute-api hostname.
  4. The certificate status is `ISSUED` (`aws acm describe-certificate --certificate-arn "$CERT_PRIMARY" --region "$PRIMARY_REGION" --query Certificate.Status --output text`).

  A `403` usually means the `Host` header matches no mapping, so the record points at a domain this stack did not create. Test the regional endpoints directly with `$PRIMARY_ENDPOINT` to separate a DNS problem from an API problem.
- **Checkout returns `409 insufficient_stock` immediately.** The inventory table is empty. Seed the SKU (see [Smoke test](#smoke-test)) or check that `inventory_table_name` matches between `module.global_data` and the app stacks.
- **Destroy fails: `Deleting stage $default failed ... remove all base path mappings`.** The app stack's custom domain still has an API mapping to the `$default` stage. API Gateway will not delete a stage that a base path mapping references. Earlier versions of the module had no ordering between `aws_apigatewayv2_api_mapping.this` and `aws_apigatewayv2_stage.default`, so destroy could remove the stage first. The module now sets `depends_on = [aws_apigatewayv2_stage.default]` on the mapping, so the mapping is destroyed first.

  Recovery, in order:
  1. Pull this fix, then re-run the full destroy from the single root:
     ```bash
     tofu -chdir=terraform/env/dev destroy
     ```
  2. If it still fails, destroy the mapping for the region that errored, then run the full destroy again:
     ```bash
     tofu -chdir=terraform/env/dev destroy -target=module.app_primary.aws_apigatewayv2_api_mapping.this
     tofu -chdir=terraform/env/dev destroy -target=module.app_secondary.aws_apigatewayv2_api_mapping.this
     tofu -chdir=terraform/env/dev destroy
     ```
     You only need the line for the region named in the error; the second is harmless when both stacks exist.
  3. As a last resort, delete the mapping directly. Get its ID first, then delete it. Afterwards, run `tofu -chdir=terraform/env/dev destroy` again so state matches AWS:
     ```bash
     aws apigatewayv2 get-api-mappings --domain-name <checkout host> --region <region>
     aws apigatewayv2 delete-api-mapping --domain-name <checkout host> --api-mapping-id <id> --region <region>
     ```

  The single root already destroys both app stacks before the certificates in `module.global_data`, because each custom domain holds a certificate reference. Do not reverse that with targeted destroys: release the custom domain first, then the certificate.
