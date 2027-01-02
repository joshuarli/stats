export const WORKFLOW = `statsctl workflow: recipes

Every recipe is copy-pastable from the repository root. Add --json to get one statsctl/1
document on stdout (payload or error); the JSON verdict and the exit code always agree.
All times are UTC. A window is half-open: [fromMs, toMs).

1. Discover projects
   pnpm --dir cloudflare -s statsctl projects
   pnpm --dir cloudflare -s statsctl health --project stats --json
   health judges collector freshness, deployment sync, and observe health separately.
   Fix anything unhealthy or unavailable before trusting a cost or verdict.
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

2. Find a bottleneck and drill into it
   pnpm --dir cloudflare -s statsctl cost --project stats --window 1h --json
   pnpm --dir cloudflare -s statsctl cost --project stats --window 24h --series --json
   pnpm --dir cloudflare -s statsctl observe routes --project stats --window 1h --json
   pnpm --dir cloudflare -s statsctl observe traces --project stats --window 1h --failed --json
   Read the biggest priced line in cost, then the routes that spend CPU. Totals name their
   priced meters, excluded meters, and residuals; uncollected means no data, never zero.
   For a sampled service (observe --project nanoshop-storied) the payload carries "sampling":
   percentiles, kept counts and CPU come from the kept invocations only, and "observed" is exact.
   pnpm --dir cloudflare -s statsctl observe operations --project nanoshop-storied --window 1h --json
   observe operations totals one exact window by operation for any observed service: count,
   failed, CPU and wall, plus rows, statements and lag where the service publishes them.
   pnpm --dir cloudflare -s statsctl observe rollouts --settle 3h --within 24h --json
   observe rollouts reads the impact report of each rollout that started between 24h and 3h ago,
   for every observed service (or one, with --project), and lists only rollouts with a new issue
   group, a regression, or a failure-rate or route CPU change beyond twice its standard error.
   Exit 0 nothing to report, 8 findings, each with the commands to drill in. It is stateless: a
   rollout is listed on every run until it ages past --within. Run it from a timer or a routine.

3. Save a snapshot and replay it offline
   pnpm --dir cloudflare -s statsctl snapshot --project stats --window 24h --out .work/statsctl/snapshots/stats-24h.json
   pnpm --dir cloudflare -s statsctl cost --input .work/statsctl/snapshots/stats-24h.json --json
   A snapshot holds raw frames, decoded deployment and observe data, windows, revisions, and
   SHA-256 hashes. --input refuses a mismatched schema, pricing revision, or hash with exit 4.

4. Compare an exact deployment
   pnpm --dir cloudflare -s statsctl deployments --project stats --json
   pnpm --dir cloudflare -s statsctl compare --project stats --deployment DEPLOYMENT_ID --window 1h --json
   Use the immutable deployment id from the list, never a log line. The comparison excludes
   the deployment bucket and one warm-up bucket; read its reasons before its metrics.

5. Write a policy
   Commit the hypothesis and policy before deploying the candidate. Start from
   bench/policies/example.json and read: statsctl help verify, for every field. Strict JSON:
   unknown fields, a minChangePercent under 10, a floor under the metric default, and a
   waiver of safety-check or coverage are all refused.
   cp bench/policies/example.json bench/policies/EXPERIMENT.json
   pnpm --dir cloudflare -s statsctl verify --project stats --deployment DEPLOYMENT_ID --policy bench/policies/EXPERIMENT.json --readiness --json
   --readiness lists each signal the policy needs as available or unavailable:<code>, and
   exits 5 unless all are available. A signal the policy does not use never blocks it.
   During the deployment warm-up (after it begins, before the after window), save the
   safety check; verify never mutates:
   pnpm --dir cloudflare -s statsctl check hosts --hosts threadripper --max-age 2m --json > .work/check-hosts.json

6. Wait for settlement
   pnpm --dir cloudflare -s statsctl verify --project stats --deployment DEPLOYMENT_ID --window 1h --policy bench/policies/EXPERIMENT.json --safety-check-file .work/check-hosts.json --wait --timeout 2h --json
   --wait sleeps until the after window is ready, then polls at most every 15 minutes with
   If-None-Match. On timeout it exits 5 with pending and prints the command to resume.

7. Interpret the verdict (exit codes: 0 improved, 5 pending or insufficient-data,
   6 unchanged or confounded, 7 regressed)
   insufficient-data  a side has too few operations, coverage is not reconciled, or a signal
                      or guardrail has no evidence. Not a pass.
                      Wait for more traffic or widen the window; never lower the minimum.
   insufficient-coverage  (--service only, exit 5) fewer producers reported than expected.
                      Read payload.producerCoverage, then restore the missing ones or
                      correct --expected-producers with service update.
   confounded         another deployment overlapped a window, the rollout was split or
                      deferred, or the workload moved. It says nothing about the change.
                      Retry in a clean window; it may be retried twice per candidate.
   unchanged          the effect is below the policy's material change or metric floor
                      (exit 6). It is inconclusive, no evidence either way, not a small win.
   regressed          any guardrail regressed, or the target moved the wrong way
                      materially. It outranks every other verdict. A guardrail with no
                      evidence is insufficient-data, never a pass.

8. Resume after an interruption
   pnpm --dir cloudflare -s statsctl verify --project stats --deployment DEPLOYMENT_ID --window 1h --policy bench/policies/EXPERIMENT.json --safety-check-file .work/check-hosts.json --wait --timeout 2h --json
   State lives in .work/statsctl/verify/DEPLOYMENT_ID.json; repeating the same command
   continues from it and counts requests across runs. A finished verdict is not re-read.
   To re-derive the verdict offline from the saved evidence (it fails if it differs):
   pnpm --dir cloudflare -s statsctl verify --replay .work/statsctl/verify/DEPLOYMENT_ID.json

9. Check host freshness
   pnpm --dir cloudflare -s statsctl check hosts --hosts threadripper --max-age 2m --json
   Wait until every expected real host is reporting.

10. Record and read service deployments (mutation, Cloudflare and Node origins)
   pnpm --dir cloudflare -s statsctl deploy mark --service stats-node --version COMMIT --message release --token-file .work/credentials/stats-node-deploy.json --origin http://threadripper.tailcf741.ts.net:18790
   pnpm --dir cloudflare -s statsctl services --origin http://threadripper.tailcf741.ts.net:18790
   pnpm --dir cloudflare -s statsctl service deployments --service stats-node --origin http://threadripper.tailcf741.ts.net:18790
   The token file is the JSON returned once when the service was created, mode 0600. The
   marker id defaults to v-VERSION, so repeating a deploy exits 0 and records nothing new;
   a marker id reused with different content exits 2 (marker_conflict).
   Compare a marker with the one before it (resource levels only, never "fewer resources for
   the same work"; Cloudflare and Node origins, exit codes as verify):
   pnpm --dir cloudflare -s statsctl verify --service stats-node --deployment latest --policy bench/policies/service-example.json --origin http://threadripper.tailcf741.ts.net:18790 --json

Why a lower monthly estimate is not necessarily a win
   cost projects a month from one window, so it moves with traffic, time of day, and which
   meters were collected. A candidate can look cheaper because load fell, because a meter
   went uncollected, or because work moved to a line that is not priced. Only verify
   compares the same operation per unit of the same work across matched windows, with
   guardrails for failures, lost data, and coverage. Trust its verdict, not the estimate.

Authentication
   statsctl sends no credential. Stats is reachable only on the tailnet; its gateway, or
   tailscale serve on a Node origin, asserts the caller's tailnet identity.
   A tailnet origin (host ending .ts.net, or a bare name) is a Node origin: only check hosts,
   deploy mark, services, service deployments, and verify --service work there.`;
