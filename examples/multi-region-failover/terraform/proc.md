# Multi-Region Failover: manual failover drill

This records a manual drill against the example after it moved to the single root `terraform/env/dev`. For the full deploy, teardown, rebuild, and troubleshooting reference, see [README.md](../README.md).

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

## Simulate an unresponsive API Gateway endpoint

You cannot take down AWS's managed API Gateway control plane or data plane directly, so simulate a regional outage by breaking routing, throttling traffic to zero, or failing the downstream backend. AWS Fault Injection Service would work, but that means more infrastructure. I used stage throttling.

- **Throttle stage limits to zero.** Set the primary stage's throttling to 0 requests per second (rate limit 0, burst limit 0). Every request fails with HTTP 429 without touching the backend.
- **Attach a deny-all resource policy.** Deny `execute-api:Invoke` for all principals, so requests fail with HTTP 403.

I configured this in the AWS Console for the primary region (`us-east-1`). The API immediately returns:

```json
{"message":"Too Many Requests"}
```

Wait about 3 minutes. The health check runs every 30 s and needs 3 consecutive failures, so the primary is marked unhealthy after about 90 s. Add the 60 s record TTL and Route 53 publication time, and traffic typically moves in 2.5-3 minutes.

## Poll the failover

```bash
for i in {1..100}; do
  echo -n "$(date)    "
  curl -s "https://$CHECKOUT_FQDN/healthz"
  sleep 15
  echo
done
```

Observed:

```text
Thu Dec 3 18:29:06 EST 2026 {"status": "ok", "region": "us-east-1"}
set rate limits to 0    @ 6:30pm
set rate limits normal  @ 6:33pm  -> failed back, yes
set rate limits to 0    @ 6:36pm
set rate limits normal  @ 6:40pm  -> failed back, yes
```

Traffic failed over and back as expected.

To break the health check instead of the stage, use the drill in the README: point the check at `/broken` with `aws route53 update-health-check`. The standby's direct endpoint confirms it is serving:

```bash
curl -sS "$SECONDARY_ENDPOINT/inventory/widget"

curl -sS -X POST "$SECONDARY_ENDPOINT/checkout" \
  -H 'content-type: application/json' \
  -d '{"sku":"widget","quantity":1,"order_id":"drill-1"}'
```

Restore the check to `/healthz` when you are done.

## Notes

- Throttling the health check path is not the same as failing the backend, but it is enough to show the Route 53 failover.
- Write fault tolerance is a separate topic. See the README "Split-brain demo" for the last-writer-wins behaviour.
- Do not apply the old multi-root layout over a live deployment. The old state now lives in `terraform/legacy-state/` and the new root starts empty. See the README section [Adopting a live legacy deployment](../README.md#adopting-a-live-legacy-deployment) for the import and clean-destroy options.
- A load test that exceeds the rate limit could trigger failover accidentally. Keep that in mind before running locust against the primary.
