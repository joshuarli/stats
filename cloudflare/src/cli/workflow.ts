export const WORKFLOW = `statsctl workflow: recipes

Every recipe is copy-pastable from the repository root. Add --json to get one statsctl/1
document on stdout (payload or error); the JSON verdict and the exit code always agree.
All times are UTC. A window is half-open: [fromMs, toMs).

1. Find a hot or failing service
   pnpm --dir cloudflare -s statsctl services usage --window 1h --json
   services usage groups services by host, busiest host first, with each service's mean and
   peak cgroup CPU, latest memory, and CPU share of the busiest service on any host.
   A service with no cgroup data carries a cgroup state that says why, and
   service inspect adds its producer package version or unknown.
   pnpm --dir cloudflare -s statsctl service check --service stuff --json
   service check says in payload.incident whether an operation is failing far above its baseline
   now, since when and for how long, whether cancellations jumped above their baseline (cancelling,
   never an incident), or whether a producer went silent. Exit 7 is an incident or a down probe,
   5 a silent producer, insufficient-coverage (fewer producers report than expected; see
   incident.coverage), an unproven operation at 50% or more with no baseline, or a pending probe
   or marker. Read incident.state: exit 0 can still be unknown because there is no interval-frame
   coverage, and a failure at the edge never reaches Stats.
   pnpm --dir cloudflare -s statsctl observe application --service stuff --window 1h --json
   observe application totals the service's operations, failures and durations.

2. Check host freshness
   pnpm --dir cloudflare -s statsctl check hosts --hosts threadripper --max-age 2m --json
   Wait until every expected real host is reporting.

3. Record and read service deployments (deploy mark is a mutation)
   pnpm --dir cloudflare -s statsctl deploy mark --service stats --version COMMIT --message release --token-file .work/credentials/stats-deploy.json
   pnpm --dir cloudflare -s statsctl services
   pnpm --dir cloudflare -s statsctl service deployments --service stats
   The token file is the JSON returned once when the service was created, mode 0600. The
   marker id defaults to v-VERSION, so repeating a deploy exits 0 and records nothing new;
   a marker id reused with different content exits 2 (marker_conflict).

4. Compare a marker with the one before it
   Commit the policy before deploying the candidate. Start from
   bench/policies/service-example.json and read: statsctl help verify, for every field.
   pnpm --dir cloudflare -s statsctl verify --service stats --deployment latest --policy bench/policies/service-example.json --json
   It reads resource levels only, never "fewer resources for the same work".

5. Interpret the verdict (exit codes: 0 improved, 5 pending or insufficient-data,
   6 unchanged or confounded, 7 regressed)
   insufficient-data  a side has too few operations, coverage is not reconciled, or a signal
                      or guardrail has no evidence. Not a pass.
                      Wait for more traffic or widen the window; never lower the minimum.
   insufficient-coverage  (exit 5) fewer producers reported than expected.
                      Read payload.producerCoverage, then restore the missing ones or
                      correct --expected-producers with service update.
   confounded         another deployment overlapped a window, or the workload moved. It says
                      nothing about the change. Retry in a clean window.
   unchanged          the effect is below the policy's material change or metric floor
                      (exit 6). It is inconclusive, no evidence either way, not a small win.
   regressed          any guardrail regressed, or the target moved the wrong way
                      materially. It outranks every other verdict.

Authentication
   statsctl sends no credential. Stats is reachable only on the tailnet, where tailscale serve
   asserts the caller's identity.`;
