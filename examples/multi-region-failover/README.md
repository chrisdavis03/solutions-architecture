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

- **AWS credentials** with permission to manage DynamoDB tables and replicas, Lambda functions and roles, API Gateway HTTP APIs, CloudWatch Logs and Events, Route 53 records and health checks, ACM certificates (request, describe, delete), API Gateway custom domains and API mappings, and IAM roles/policies. The data stack also needs read access to the hosted zone it looks up. `sts:GetCallerIdentity` is handy for a sanity check.
- **OpenTofu** `tofu` >= 1.6. The stacks are plain HCL and also work with Terraform 1.6+ if you swap the binary in every command below.
- **Python 3.11 or 3.12** for the test suite.
- **A public domain name with a public Route 53 hosted zone you create yourself.** OpenTofu never creates or deletes the zone: it looks it up by `domain_name`, so the zone must exist and be delegated before the first `global-data` apply. Create it in the console, or from the CLI:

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

> **Cost warning.** This runs in two regions. Global Tables roughly double the table write cost and add cross-region replication transfer; the idle Lambdas and HTTP APIs are cheap but not free; the Route 53 health check is billed. Expect a few dollars a month at rest, plus normal request and transfer charges at demo traffic. Destroy the stacks when you are done (see [Teardown](#teardown)).

## Layout

```text
examples/multi-region-failover/
├── README.md
├── lambda/
│   ├── common.py        # shared helpers: JSON responses, DynamoDB conversion, logging
│   ├── checkout.py      # POST /checkout
│   ├── inventory.py     # GET /inventory/{sku}
│   ├── healthz.py       # GET /healthz (no data-tier call)
│   └── sweeper.py       # scheduled promotion of pending orders
├── terraform/
│   ├── modules/app-stack/   # shared Lambda + HTTP API module, instantiated per region
│   ├── global-data/         # tables, replicas, health check, failover records
│   ├── app-primary/         # us-east-1 app stack (sweeper disabled)
│   └── app-secondary/       # us-west-2 app stack (sweeper enabled)
└── tests/
    ├── conftest.py
    ├── test_*.py
    └── requirements-dev.txt
```

Each root keeps its own local state. That is fine for a demo and wrong for production; see [Production deltas](#production-deltas--not-for-production).

## Deploy (four phases)

The order matters. The app stacks read table names from the data stack, and they need the certificate ARNs from the certificates phase before they can create their custom domains. The failover records need the custom domain targets and API hostnames that exist only after the app stacks apply. Keep `enable_traffic=false` until both regions are up.

| Phase | Root | What it creates | Key setting |
|-------|------|-----------------|-------------|
| 1. Data | `terraform/global-data` | Global Tables, replicas | `enable_custom_domain=false`, `enable_traffic=false` |
| 2. Certificates | `terraform/global-data` | One Regional ACM certificate per region, DNS-validated | `enable_custom_domain=true` |
| 3. Apps | `terraform/app-primary`, `terraform/app-secondary` | Lambdas, HTTP APIs, regional custom domains | `checkout_fqdn`, `certificate_arn` |
| 4. Traffic | `terraform/global-data` | Health check, failover records | `enable_traffic=true`, record targets |

From `examples/multi-region-failover`, set these once and use the same values everywhere. `EXAMPLE_DIR` keeps every later block copy-pasteable no matter which directory the previous block left you in.

```bash
export EXAMPLE_DIR=$(pwd)          # run this from examples/multi-region-failover
export DOMAIN=mrf.chris-davis.dev  # the example's deployed domain; use your own public hosted zone
export PRIMARY_REGION=us-east-1
export SECONDARY_REGION=us-west-2
```

### Phase 1 — data

Look up the existing public zone (it is never created here) and create the Global Tables and their replicas. Certificates and traffic resources stay off.

The hosted zone is not part of this stack. The data configuration always looks up an existing public zone by `domain_name`, so that zone must already exist and be delegated (see [Prerequisites](#prerequisites)) even though this phase creates only the DynamoDB tables. If it is missing, the lookup fails before anything is created.

```bash
cd "$EXAMPLE_DIR/terraform/global-data"
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set domain_name to a domain whose public hosted
# zone already exists and is delegated, and the regions if you changed them.
# Leave enable_traffic = false and enable_custom_domain = false.
tofu init
tofu apply
```

Verify the replica is live before moving on:

```bash
aws dynamodb describe-table \
  --region "$PRIMARY_REGION" \
  --table-name mrf-inventory \
  --query 'Table.Replicas[].ReplicaStatus' \
  --output text
```

Wait for `ACTIVE`.

### Phase 2 — certificates

Create one Regional ACM certificate per region for the checkout hostname. Each certificate is validated by a DNS record written into the existing public zone, so the parent zone must already be delegated (see [Prerequisites](#prerequisites)). The apply blocks on `aws_acm_certificate_validation` until ACM reports both certificates validated; it will sit there until `dig +short NS "$DOMAIN"` returns the Route 53 name servers.

Set `enable_custom_domain = true` in `terraform/global-data/terraform.tfvars` (or pass `-var "enable_custom_domain=true"`). Optionally set `checkout_hostname` (it defaults to `checkout.$DOMAIN`, and must equal `$DOMAIN` or be a subdomain of it). Changing `checkout_hostname` later is not a rename: it issues new certificates, repeats DNS validation, and requires re-applying both app roots to recreate their custom domains, so re-run from Phase 2. Then apply:

```bash
cd "$EXAMPLE_DIR/terraform/global-data"
tofu apply
export CHECKOUT_FQDN=$(tofu output -raw checkout_fqdn)
export CERT_PRIMARY=$(tofu output -raw certificate_arn_primary)
export CERT_SECONDARY=$(tofu output -raw certificate_arn_secondary)
echo "$CHECKOUT_FQDN"
```

Each certificate ARN must be used in its own region. `CERT_PRIMARY` is in `$PRIMARY_REGION` and `CERT_SECONDARY` is in `$SECONDARY_REGION`. Passing the wrong one fails the app apply.

### Phase 3 — apps

Deploy both regional stacks, passing the checkout hostname and the matching certificate. The primary runs without the sweeper; the secondary runs with it, so exactly one region promotes orders. An empty `checkout_fqdn` or `certificate_arn` skips the custom domain and leaves only the execute-api endpoint.

```bash
cd "$EXAMPLE_DIR/terraform/app-primary"
cp terraform.tfvars.example terraform.tfvars
tofu init
tofu apply \
  -var "checkout_fqdn=$CHECKOUT_FQDN" \
  -var "certificate_arn=$CERT_PRIMARY"
export PRIMARY_HOST=$(tofu output -raw api_hostname)
export PRIMARY_ENDPOINT=$(tofu output -raw api_endpoint)
export PRIMARY_CUSTOM_TARGET=$(tofu output -raw custom_domain_target)

cd "$EXAMPLE_DIR/terraform/app-secondary"
cp terraform.tfvars.example terraform.tfvars
tofu init
tofu apply \
  -var "checkout_fqdn=$CHECKOUT_FQDN" \
  -var "certificate_arn=$CERT_SECONDARY"
export SECONDARY_HOST=$(tofu output -raw api_hostname)
export SECONDARY_ENDPOINT=$(tofu output -raw api_endpoint)
export SECONDARY_CUSTOM_TARGET=$(tofu output -raw custom_domain_target)
```

Both `api_hostname` values are bare hostnames (no `https://`). Confirm them, along with the custom domain targets that Phase 4 uses:

```bash
printf 'primary=%s\nsecondary=%s\n' "$PRIMARY_HOST" "$SECONDARY_HOST"
printf 'primary_custom=%s\nsecondary_custom=%s\n' "$PRIMARY_CUSTOM_TARGET" "$SECONDARY_CUSTOM_TARGET"
```

### Phase 4 — traffic

Re-apply the data stack with the health check and failover records enabled. The health check stays on the raw execute-api hostname. The failover records point at the custom domain targets, so `checkout.<domain>` serves the certificate. These `-var` flags override only this apply; set the same values in `terraform.tfvars` if you want them to stick.

```bash
cd "$EXAMPLE_DIR/terraform/global-data"
tofu apply \
  -var "enable_traffic=true" \
  -var "primary_api_hostname=$PRIMARY_HOST" \
  -var "secondary_api_hostname=$SECONDARY_HOST" \
  -var "primary_record_target=$PRIMARY_CUSTOM_TARGET" \
  -var "secondary_record_target=$SECONDARY_CUSTOM_TARGET"
```

Capture the health check ID for the drill:

```bash
export HEALTH_CHECK_ID=$(tofu output -raw primary_health_check_id)
echo "$HEALTH_CHECK_ID"
```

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

Break the health check by pointing it at a path the handler does not serve. This marks the primary unhealthy without touching the data layer or the API.

```bash
cd "$EXAMPLE_DIR/terraform/global-data"
export HEALTH_CHECK_ID=$(tofu output -raw primary_health_check_id)

aws route53 update-health-check \
  --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path /broken

aws route53 get-health-check-status --health-check-id "$HEALTH_CHECK_ID"
```

Detection math: Route 53 checks every 30 s and needs 3 consecutive failures, so the primary is marked unhealthy after about 90 s. Clients may cache the old answer for up to the 60 s TTL, and Route 53 takes a moment to publish the new answer. Budget roughly **2.5–3 minutes** for traffic to move, which is inside the 5-minute RTO.

Poll DNS and the checkout hostname. The `target` line shows which CNAME target DNS returns, and `region` shows which stack answered:

```bash
while true; do
  target=$(dig +short "checkout.$DOMAIN" | tail -n1)
  region=$(curl -sS "https://checkout.mrf.chris-davis.dev/healthz" | jq -r .region)
  echo "target=$target region=$region"
  [ "$region" = "$SECONDARY_REGION" ] && break
  sleep 15
done
```

`jq` is optional; `python3 -c 'import json,sys; print(json.load(sys.stdin)["region"])'` reads the same field. A successful drill ends with `region=us-west-2`.

Then confirm the standby serves a checkout:

```bash
curl -sS "$SECONDARY_ENDPOINT/inventory/widget"
curl -sS -X POST "$SECONDARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d '{"sku":"widget","quantity":1,"order_id":"drill-1"}'
```

Restore the check:

```bash
aws route53 update-health-check \
  --health-check-id "$HEALTH_CHECK_ID" \
  --resource-path /healthz
```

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

Restore the health check (the command is at the end of the drill), then wait for the PRIMARY record to pass again and traffic to return:

```bash
while true; do
  target=$(dig +short "checkout.$DOMAIN" | tail -n1)
  region=$(curl -sS "https://checkout.mrf.chris-davis.dev/healthz" | jq -r .region)
  echo "target=$target region=$region"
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

## Diagram export

The source is [`diagrams/multi-region-failover.drawio`](../../diagrams/multi-region-failover.drawio). No draw.io CLI is installed in this repo, so the export is manual:

1. Open the `.drawio` file in draw.io (desktop or the web app).
2. Export a PNG or SVG beside the source (`diagrams/multi-region-failover.png` or `.svg`).
3. Commit the export. Generated render artifacts belong in `diagrams/.render/`, which is gitignored — never link to that directory.

Do not invent a PNG path in the README or post before the export exists.

## Teardown

Destroy traffic resources first so the records and health check go away while the APIs they point at still exist, then the app stacks, then the data.

```bash
# 1. Remove records and the health check.
cd "$EXAMPLE_DIR/terraform/global-data"
tofu apply -var "enable_traffic=false"

# 2. Destroy both regional app stacks.
cd "$EXAMPLE_DIR/terraform/app-secondary"
tofu destroy
cd "$EXAMPLE_DIR/terraform/app-primary"
tofu destroy

# 3. Destroy the tables, replicas, certificates, and certificate validation records.
cd "$EXAMPLE_DIR/terraform/global-data"
tofu destroy
```

The certificates live in the data stack, so step 3 removes them. The app stacks release their custom domains in step 2, before the certificates are deleted.

Deletion protection and point-in-time recovery are **off** for the demo, so the table destroy is immediate and unrecoverable. Do not run this against anything you care about.

`tofu destroy` removes only the resources this stack created: the failover records, the health check, the ACM certificates, and their validation records. It never deletes the hosted zone, because the zone was created outside OpenTofu and is only looked up. The zone and its other records are yours to keep or delete.

## Rebuild after teardown

`rebuild.sh` runs the deploy phases in order, so you do not have to paste them one at a time. It is a helper for this demo, not a production deploy tool. Run it from anywhere; it finds the example directory from its own path.

```bash
./rebuild.sh --dry-run --yes   # print every mutating command, execute nothing
./rebuild.sh                   # rebuild (asks you to type "yes")
./rebuild.sh --destroy         # tear down first, wait for the tables to go, then rebuild
./rebuild.sh --destroy-only    # tear down and stop: no rebuild, no smoke test
```

Flags:

| Flag | Effect |
|------|--------|
| `--destroy` | Runs the [Teardown](#teardown) sequence first, then waits until `mrf-orders` and `mrf-inventory` no longer exist in both regions, then rebuilds. |
| `--destroy-only` | Runs the same teardown and table wait, then exits 0. It does not rebuild and does not run the smoke test. It does not require empty state, so it is the way to get an empty example. Mutually exclusive with `--destroy`: passing both exits 1. |
| `--dry-run` | Prints each mutating command with a `[dry-run]` prefix and runs none of them. Read-only checks (AWS identity, hosted zone, DNS delegation, `tofu state list`) still run. |
| `--yes` | Skips the confirmation prompt. Without it, the script prints the target and what it will create, and waits for you to type `yes`. |
| `--help` | Prints usage and the environment variables, then exits 0. |

Environment variables:

| Variable | Default | Purpose |
|----------|---------|---------|
| `DOMAIN` | `domain_name` from `terraform/global-data/terraform.tfvars` | Domain whose public hosted zone must already exist. The script fails if it is unset and cannot be read from that file. |
| `PRIMARY_REGION` | `us-east-1` | Primary region. Passed to the stacks as an override, and used for table polling. |
| `SECONDARY_REGION` | `us-west-2` | Secondary region, same treatment. |
| `CHECKOUT_HOSTNAME` | `checkout.$DOMAIN` | Checkout hostname, passed to all three roots. |
| `TABLE_WAIT_SECONDS` | `600` | How long `--destroy` and `--destroy-only` wait for the tables to disappear. |
| `CURL_RETRIES` | `20` | Smoke-test attempts against `https://$CHECKOUT_HOSTNAME/healthz`, 5 s apart. |
| `FORCE` | `0` | Set `FORCE=1` to rebuild even though a root still has state (see below). |

**What the script checks first (preflight):**

- `tofu` and `aws` are on `PATH`, and `aws sts get-caller-identity` succeeds.
- A public Route 53 zone named `$DOMAIN` exists. The script looks it up and never creates or deletes it.
- If `dig` is installed, `dig +short NS "$DOMAIN"` includes `awsdns`. Without `dig` the script warns and continues.
- Each root has a `.terraform` directory. If one is missing, the script runs `tofu init -input=false` in it.

**State guard.** Without `--destroy` or `--destroy-only`, every root (`global-data`, `app-primary`, `app-secondary`) must have an empty `tofu state list`. If one does not, the script stops and tells you to run `--destroy` (or `--destroy-only`, then rebuild) first. Both destroy modes skip the guard. `FORCE=1` overrides this and rebuilds on top of the existing state. In `--dry-run` the guard prints a warning and the plan is still shown.

**Dependency order.** The rebuild follows the four phases in [Deploy](#deploy-four-phases), each step blocking on the one before it:

1. **Data and certificates.** `global-data` apply with `enable_custom_domain=true` and `enable_traffic=false`. This creates the tables, their replicas, and both ACM certificates, and waits until both certificates are `ISSUED`.
2. **Read the certificate ARNs** from `global-data` outputs.
3. **App stacks.** `app-primary`, then `app-secondary`, each with its own region's certificate. The script reads `api_hostname` and `custom_domain_target` from each.
4. **Traffic.** `global-data` apply with `enable_traffic=true`, the two API hostnames for the health check, and the two custom domain targets for the failover records.
5. **Smoke test.** `curl` polls `https://$CHECKOUT_HOSTNAME/healthz` and prints the body on success. If it never succeeds, the script exits 1 and prints the last curl error.

The script reports these as `[1/6]` through `[6/6]`. `--destroy` adds `[teardown 1/4]` through `[teardown 4/4]` in front of them. `--destroy-only` prints only the teardown steps and exits after step 4/4; it never prints `[1/6]` through `[6/6]`.

**Replica wait.** The rebuild does not poll replica status itself. The `global-data` apply creates the replicas and returns when the provider reports them done, and the certificate wait gates the app phase. If you want to check by hand, use the `ReplicaStatus` command in [Phase 1](#phase-1--data). In `--destroy` and `--destroy-only` modes the script polls `aws dynamodb describe-table` every 15 s in both regions for both tables until each returns `ResourceNotFoundException`, or until `TABLE_WAIT_SECONDS` runs out. A table that is already gone counts as done.

**Stale tfvars caveat.** The script never edits `terraform.tfvars`. It passes the values that change between runs as `-var` overrides: `domain_name`, `primary_region`, `secondary_region`, `region` (each app root), `enable_custom_domain`, `enable_traffic`, `checkout_hostname`, `checkout_fqdn`, `certificate_arn`, the two API hostnames and the two record targets. Everything else comes from the `terraform.tfvars` files as they are: table names, health check settings, record TTL, the sweeper flag, and the other app settings. If one of those was edited for another deployment, the rebuild will use it. Check those files before you run the script. A stale `enable_custom_domain = false` in that file would drop the certificates on the next apply. Teardown preserves the deployed custom-domain setting: its traffic-off step passes `enable_custom_domain=true` only when certificates exist in `global-data` state (and skips that step if the state is empty). The rebuild steps pass `enable_custom_domain=true` explicitly.

## Production deltas / not for production

- **No authentication.** The API routes are public. Add an authorizer (JWT, IAM, or Lambda) before exposing anything.
- **Deletion protection and PITR are off**, and the tables use the AWS-owned key. Enable both, use a customer-managed KMS key, and alarm on `ReplicationLatency`.
- **Local state.** Each root has its own `terraform.tfstate`. Use a remote backend with locking, one state key per root.
- **Single-writer discipline is required.** The conditional update prevents overselling inside one region, not across replicas. Keep writes in one region, or partition stock per region.
- **The custom domain is minimal.** Each region has a single-name ACM certificate, a Regional domain with a TLS 1.2 policy, and a `$default` mapping. There is no WAF, no access logging, and no alarm on the domain. Add those before real traffic depends on it.
- **Automated failover** is a much better fit than mutating a health check by hand. Route 53 Application Recovery Controller (ARC) routing controls give you audited, reversible traffic shifts; the manual drill here is for learning.
- **The sweeper is a stand-in.** EventBridge Global Endpoints are the managed alternative for cross-region event delivery. SQS is regional, so messages sitting in a dead region are trapped — that is exactly why this example runs a sweeper in the standby instead of relying on a queue.
- **No game day, no confidence.** Schedule the drill and failback; a failover you have not run is a drawing.

## Troubleshooting

- **Health check stays green when it should be red.** Check the path and hostname on the check (`aws route53 get-health-check --id "$HEALTH_CHECK_ID"`), confirm `enable_sni=true`, and make sure you are editing the check attached to the PRIMARY record, not a different one.
- **DNS still returns the old region.** The record TTL is 60 s; resolvers and clients may cache longer. Re-run `dig +short "checkout.$DOMAIN"` and try a different resolver.
- **`ReplicaStatus` is not `ACTIVE`.** Replication is asynchronous. Wait, then re-check `describe-table`. Applies against a table whose replica is still creating can fail.
- **`data.aws_route53_zone` lookup fails.** The stack looks up the zone on every plan and apply, whether or not `enable_traffic` is set, so the zone must already exist. Make sure it is public, its name matches `domain_name` exactly, and its name servers are delegated at your registrar.
- **Destroying the stack removes your DNS records.** `tofu destroy` deletes this stack's failover records and health check, so `checkout.<domain>` stops resolving. It does not delete the hosted zone itself. See [Teardown](#teardown).
- **`checkout.<domain>` returns a certificate error or 403.** Check in this order:
  1. `enable_custom_domain` was applied in `global-data`, and `certificate_arn_primary` / `certificate_arn_secondary` are not null.
  2. Each app root has the same `checkout_fqdn` and its own region's certificate ARN. A certificate from the other region fails the apply or the domain.
  3. The PRIMARY and SECONDARY records point at `custom_domain_target` (`dig +short "checkout.$DOMAIN"` should return the `d-*.execute-api.<region>` name), not at the raw execute-api hostname.
  4. The certificate status is `ISSUED` (`aws acm describe-certificate --certificate-arn "$CERT_PRIMARY" --region "$PRIMARY_REGION" --query Certificate.Status --output text`).

  A `403` usually means the `Host` header matches no mapping, so the record points at a domain this stack did not create. Test the regional endpoints directly with `$PRIMARY_ENDPOINT` to separate a DNS problem from an API problem.
- **Checkout returns `409 insufficient_stock` immediately.** The inventory table is empty. Seed the SKU (see [Smoke test](#smoke-test)) or check that `inventory_table_name` matches between the data stack and the app stacks.
- **Destroy fails: `Deleting stage $default failed ... remove all base path mappings`.** The app stack's custom domain still has an API mapping to the `$default` stage. API Gateway will not delete a stage that a base path mapping references. Earlier versions of the module had no ordering between `aws_apigatewayv2_api_mapping.this` and `aws_apigatewayv2_stage.default`, so destroy could remove the stage first. The module now sets `depends_on = [aws_apigatewayv2_stage.default]` on the mapping, so the mapping is destroyed first.

  Recovery, in order:
  1. If the failed destroy ran on an older module version, re-run `tofu destroy` from the app root (`terraform/app-primary` or `terraform/app-secondary`) after pulling this fix.
  2. If it still fails, destroy only the mapping, then run the full destroy again:
     ```bash
     tofu destroy -target=aws_apigatewayv2_api_mapping.this
     tofu destroy
     ```
  3. As a last resort, delete the mapping directly. Get its ID first, then delete it. Afterwards, run `tofu destroy` again so state matches AWS:
     ```bash
     aws apigatewayv2 get-api-mappings --domain-name <checkout host> --region <region>
     aws apigatewayv2 delete-api-mapping --domain-name <checkout host> --api-mapping-id <id> --region <region>
     ```

  The teardown order already destroys the app stacks before the certificates in `global-data`, so the custom domain is released before its certificate is deleted. Running the app-stack destroy before the certificate destroy is required; do not reverse them.
