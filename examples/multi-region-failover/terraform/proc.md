# Multi-Region Failover

This is a WIP for now.

## Start with a pre-determined domain

I am using chris-davis.dev. This is currently host on Cloudflare so there will be some extra complexity that you will not encounter.

Create Route 53 domain outside of the terraform/tofu infra
we will create mrf.chris-davis.dev in route53. That will create NS records that will provide 4x nameservers that allow cloudflare to route the sub-domain to AWS.

ns-737.awsdns-28.net.
ns-472.awsdns-59.com.
ns-1218.awsdns-24.org.
ns-1874.awsdns-42.co.uk.

Once we have this, we need to create 4x NS records in Cloudflare 'named' 'mrf' that each point to these nameservers.

This won't change as often since this is managed outside of TF. TF will alter the NS records related to 'checkout.mrf.chris-davis.dev' based on this examples template.

## We will change the template in the future, but for now, lets record the testing proc.

Hit https://checkout.mrf.chris-davis.dev/healthz
returns:
`{"status": "ok", "region": "us-east-1"}`
This tells us that the primrary region is serving our requests.

? how do we simulate a region outage in this scenario.

> Because you cannot take down AWS's managed API Gateway control or data plane directly, you simulate a Regional outage by breaking routing, throttling traffic to zero, or failing downstream backend

## Simulate an Unresponsive API Gateway Endpoint

There is a the AWS Fault Injecttion Service, but I do not want to spin up any further infra. We are left with 2 options from here. I will user the first option to throttle the primary to zero, simulating a an unresponsive api gateway.

• Throttle Stage Limits to Zero: Update your API Gateway stage throttling settings to 0 requests per second (rate-limit = 0, burst-limit = 0). Every incoming request immediately fails with HTTP 429 Too Many Requests without touching your backend.
• Attach a Deny-All Resource Policy: Add a resource policy to the REST API that explicitly denies execute-api:Invoke for _ (Principal: "_"), causing all requests to fail with HTTP 403 Forbidden.

I configured this in the AWS Console in us-east-1

I immediately get `{"message":"Too Many Requests"}`

ill come back in 3 min....

- taking longer than expected.

## Test

```
for i in {1..100}; do echo -n "$(date)    " && curl -s https://checkout.mrf.chris-davis.dev/healthz && sleep 15 && echo -e; done
```

Thu Dec 3 18:29:06 EST 2026 {"status": "ok", "region": "us-east-1"}
set rate limits to 0 @ 6:30pm
set rate limits to normal @ 6:33pm ?? will it fail back? -- yes
set rate limits to 0 @ 6:36pm
set rate limits to normal @ 6:40pm ?? will it fail back? -- yes

this is failing back and forth as expected.

- [ ] todo -- use locust to exceed rate limit ?!
      This could be bad if exceeding a rate limit causes fail-over.

? do I really need to test write fault tolerance? - maybe leave that for a further/later article
