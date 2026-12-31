# Roadmap

This is the single plan for this repository: all current and future work, and the handoff for resuming it. Campaigns are sections below, and their items interleave in **Sequence**. "Resume the roadmap" means continue from **Status**.

## Status

- **Agent resource awareness and the Stats menu bar (P1, in progress, 2026-12-31).** [STA-167](../work/tickets/STA-167.json) to STA-176, under the [design](rfc/STA-167-resource-awareness.md). **Done:** the collector, the menu bar viewer and the diagnostic signals are merged; the collector runs on the Mac `sentry` and the Threadripper (`ce6255eb02c1`, rollback `909bed439742`). Claude Code and Codex sessions get warnings on `sentry`. The contention matrix passes on macOS and Linux ([results](awareness.md#qualification-results-2026-12-31)). **Soaks (STA-176):** the macOS soak runs on `sentry` from 2026-12-31 01:50 UTC, build `32660495` (checksum 2821336342), and can be judged after 2027-01-07 01:50 UTC. The Linux soak has not started; its recorder already runs. Installing a new agent on `sentry` restarts its soak; update the start time, build and checksum here when you do. **Handoff, 2026-12-31 03:10 UTC, stopped at the owner's request.** Open pull requests: #189 (branch `fix/viewer-hung-collector`, not ready) and [usr #515](https://github.com/joshuarli/usr/pull/515). Merged but not installed: #190, which shows Claude Code by name instead of its version.
  1. **Viewer under contention (STA-173, #189).** The fix that stops a hung collector's data from being shown as live works: under load no sample older than 10 s was called live, and warnings reached the popup within 4.2 s. The click limit of 2 s, set before the first run, fails: 2,145 ms in [run 52888954597](https://github.com/joshuarli/stats/actions/runs/52888954597) and 2,172 ms in [run 52890273200](https://github.com/joshuarli/stats/actions/runs/52890273200), which then aborted because the accessibility click returned -25204 (cannot complete). In the slow clicks the viewer accepted the click within 100 ms and used 20 to 50 ms of CPU with almost no page-ins, but its next answer took about 1 s, so it waits for a CPU or for another process; which one is not established. One lead: on `sentry` the installed viewer's main thread, started by launchd, has priority 31, while a copy started from a shell has 46, and the check starts it directly. So the installed viewer may be slower than the check shows. Find the cause, do not raise the limit, and run the check only on a disposable runner: `gh workflow run awareness-macos.yml --ref fix/viewer-hung-collector -f cycles=1`. The commits after `bf3149ac` have had no independent review.
  2. **Install on `sentry`** the agent and viewer from master once #189 is merged, keep the previous binaries in `~/.local/share/stats-agent/previous/`, and restart the macOS soak. Then record the viewer results in [awareness](awareness.md).
  3. **Hook release (usr #515).** Its build waits for the macOS runner on `m1-max`, which the owner is bringing back. When [run 52870395087](https://github.com/joshuarli/usr/actions/runs/52870395087) has finished, run `sh tools/sync/usr-hook-release.sh pin` on the branch, commit the pin, push with all checks on, merge, and install on `sentry` and the Threadripper with `sh sync tools usr-hook`, which also acts on other tools. If the run has expired, start it again.
  4. **Remote lane (STA-174):** after 3, qualify a lane from `sentry` to the Threadripper.
  5. **Threadripper reboot:** the owner cannot do it now. `psi=1` is already in `/etc/default/grub` but not in the running kernel, so pressure there reads `unknown` and the status is stale until the reboot. Do not reboot it without the owner. Afterwards check `/proc/pressure/memory` and `stats status`.
  6. **Linux soak:** start it after 3 and 5.
  7. **STA-172** still asks for a reader comparison under contention, although no mactop reader was adopted; the owner may accept that reasoning instead. It blocks STA-176.
  8. **STA-175:** measure how often the signals are wrong in real sessions, then roll out to `stats-recovery-vm`, `stuff-primary` and `m1-max`.
  9. **Judge both soaks (STA-176)** after seven full days each, from `~/.local/state/stats-soak/samples.jsonl` on each host. Then remove the recorders: the LaunchAgent `xyz.17166969.stats-soak` on `sentry` and the `stats-soak` line in the user crontab on the Threadripper.

- **XSH host agent.** The [Linux agent in XSH](../packages/xsh-wire/README.md) collects every metric family the Rust agent sends except block latency (eBPF), encodes the same bytes, and has the same retry, queue and shutdown rules. On 2026-12-31 the two ran side by side on Threadripper for 15 minutes against a private receiver: each took 61 samples, and all 61 were accepted without a failure, duplicate or drop. The XSH agent used 7.1 MB of private memory, flat after the first minute, and 0.3 s of CPU. Its proportional memory was 15.2 to 19.2 MB, depending on how many other processes shared the `xsh` binary, so it is at the edge of the 16 MiB budget rather than clearly inside it. The Rust agent used 1.0 to 2.2 MB private and 7.3 s of CPU, most of it in the local awareness service, which the XSH agent does not have. The Rust agent and the TypeScript CLI remain in production. Before switching a host, the owner must approve registering a second, shadow host with the production receiver; the awareness service also needs an owner outside this agent, and macOS is not covered.

- **[Fleet language displacement](#campaign-xsh-displacement), 2026-12-31.** The [native soak analyzer](../bench/README.md#offline-native-soak-analysis) now runs in XSH. The [development CLI](../packages/xsh-statsctl/README.md) supports project and host discovery through an authenticated loopback proxy. Complete host queries, origin selection and authentication before switching callers. The production CLI and receiver still use TypeScript. Keep the Rust collector in place.

**Owner decision, 2026-12-16: pause P6–P9 and speculative performance research indefinitely.** Preserve all drafts and evidence; ordinary production reliability, compatibility, security and necessary maintenance remain in scope. The candidate qualification is separate. Resume performance work only on explicit owner direction identifying a measured operational bottleneck.

- **Compute observation (owner-requested 2026-12-23, first priority):** [Stats for Boxes, short-lived hosts and XSH workloads](#campaign-compute-observation). Its shared contract is settled there. Boxes moves into the `iac` repository first; the XSH producer and the receiver work do not wait for that.

- **Stats Signal (owner-requested 2026-12-19):** [production evidence and telemetry quality](#campaign-stats-signal). Production runs `stats-node-4ec18abadc83` and the observer of the same release (deployed 2026-12-23 15:41 UTC; rollback `2ca6601147fb`). It adds the incident meaning (#126), producer coverage with declared producer counts, `stuff` 3 and `stats` 1 (#129), and the observer without its false public probes (#132). `2ca6601147fb` added the ongoing-incident read (#121). `e067db938296` (2026-12-22 01:53 UTC) added issue counters (#117), probe history and exact windows (#118), producer versions (#116) and root sampling (#119). `96c7a7e6fd73` (2026-12-21 04:01 UTC) added Stats' own interval frames (#112), the release build without the Cloudflare Vite plugin (#114) and the frame verify fix (#115) to SIG-1A/B retention and event reduction, the 1C interval-frame receiver, SIG-2 parent spans with the trace index (#109), and the #110 aggregate-read digests with the enforced frame byte cap. SIG-1D producers v0.3.0 (#100) and SIG-3's skill and `statsctl init` (#105) are merged. **Critical path: Stuff adoption.** [Stuff #491](https://github.com/laputa-systems/stuff/pull/491) moves Stuff's three native producers to v0.3.0 with the approved sampling policy, targeting about 28,000 raw events a week from 2.17 million. Its rollout waits on Stuff's B1 ingress-header migration (STUF-147), which the owner approved on 2026-12-20; the procedure is being refreshed for the current edge topology. After Stuff sends frames, measure the real reduction, aggregate accuracy, three-instance coverage, producer overhead, receiver CPU, SQLite writes and query responsiveness, separating forecast from measured savings. In parallel: Stats' own repetitive operations move to interval frames, digest-table cleanup joins the rollback tooling, STA-154 and SIG-3 had their real production investigation on 2026-12-21 ([findings and SIG-4 input](#sig-3-production-investigation-stuffs-registry-outage-2026-12-21)), root-sampling propagation is verified across services, and SIG-4 error diagnostics start where independent. Interval frames stay off for Worker isolates. SIG-5 and later stay subordinate to production dogfooding. This does not reopen P6–P9 or authorize an external alert destination.

- **Fewer and faster (owner-authorized 2026-12-17):** a bounded [simplification investigation](#campaign-fewer-and-faster) across all areas, distinct from the paused performance work. FF-0 baseline is recorded; FF-1 starts with the top-ranked high-confidence candidates.

- [Threadripper consolidation](#campaign-threadripper-consolidation) moved canonical ingress, the receiver deployment path and producer ingress to Threadripper. The shared Lisa edge remains in service.
- Production revision: `4ec18abadc83` (`stats-node-4ec18abadc83`), CI and lint green on master. The previous release `2ca6601147fb` is the rollback. The earlier accepted revision `7065c9e8` is superseded.
- The Cloudflare compatibility candidate passed on branch `ci/candidate-qualification` at `d27da4791ac7cf613bbc572d97cb6d033232e083` ([run 48975112244](https://github.com/joshuarli/stats/actions/runs/48975112244)): `@cloudflare/vite-plugin` 2.0.3, `@cloudflare/vitest-plugin` 1.11.3, `cf` 1.1.0, Miniflare 5.20261208.1 and workerd 1.20261208.1, all resolved from upstream npm. The earlier failures had separate causes: upstream npm dropped the `beta` dist-tag when v2 went stable, and the Stuff npm registry serves no dist-tags for `@cloudflare/vite-plugin` and stale `latest` tags for the Vitest plugin (1.10.3) and `cf` (1.0.0-rc.7). The job now selects `latest` and takes the whole group from the registry that resolved the Vite plugin. The candidate needs three migrations that the isolated clone applies and `proposed.diff` records: `bindings.analytics` to `bindings.analyticsSql`, Build Output `v0` to `v1`, and the `analytics-sql` binding type (the local topology now accepts both). The pinned toolchain is unchanged; adopting the candidate group is a separate decision.
- The Engine incident and failed soak are archived in the [load contention record](openorange.md#load-contention-2026-11-25) and [standby soak](../bench/results/2026-11-22-standby-soak/README.md). The owner waived the 24-hour native soak on November 29.
- Performance P6–P9 remain unqualified. The fresh fixture preparation and first overhead study are consumed; STUF-90's tenth Engine shutdown is historical evidence.
- INF-11 Engine promotion is cancelled by the retirement campaign. Observer alert delivery is deferred (STA-130).
- On 2026-11-24 the Lisa-to-Threadripper DNS regression was repaired durably in `~/usr` (`ts.net.` forwarded to MagicDNS plus the tailnet search domain), and Stats was re-verified end to end: health 200, dashboard 200, `statsctl check ingest` all seven steps pass.
- On 2026-11-24 Stuff's write primary was handed to the Threadripper guest under the [Stuff cutover runbook](https://github.com/laputa-systems/stuff/blob/main/docs/roadmap.md#campaign-stuff-primary-on-threadripper): Lisa's coordinators frozen, buckets copied, exports imported byte-identically, route switched to `127.0.0.1:18491` and guest coordinators thawed. An OCI canary publish passed, the exposed guest store key was rotated, and Lisa's `oo-app.stuff` and `oo-replica-sync` were removed from the default runlevel. R2 replication now runs from the guest store and the native canary reached R2; verify freshness before changing that path. On November 29 Lisa moved the shared edge, Store and replica sync to standalone units.
- Parked performance drafts `feat/perf-overview`, `fix/perf-producer-drain`, `test/perf-live-reads`, `test/perf-native-recovery`, `test/preview-production`, and `test/native-dashboard-bench` are unreviewed retained drafts; consult them only if the corresponding work needs missing material. Their individual parking causes are not recorded here.

## Campaign XSH displacement

Track delivery in the typed tickets below. The production receiver remains
`cloudflare/src/node`. Keep the TypeScript implementation as the comparison
target until the replacement passes each caller's contract.

| Work | Evidence before switching callers |
| --- | --- |
| [X0 · Replace standalone tooling with XSH](../work/tickets/STA-177.json) | Offline fixture parity including failure and interruption |
| [X1 · Deliver statsctl in XSH](../work/tickets/STA-178.json) | Read and mutation registry, target checks, snapshots, output and exit parity |
| [X2 · Move observation and deployment to XSH](../work/tickets/STA-179.json) | Observer replay and guest provisioning with rollback |
| [X3 · Port portable ingest and SQLite to XSH](../work/tickets/STA-180.json) | Cross-language corpus and database round trips in both directions |
| [X4 · Qualify the XSH HTTP receiver](../work/tickets/STA-181.json) | Private traffic replay, resource bounds and authorized single-writer canary |
| [X5 · Remove Node from production](../work/tickets/STA-182.json) | Clean guest starts and serves the dashboard with no Node runtime |
| [X6 · Replace legacy test and build infrastructure](../work/tickets/STA-183.json) | Repeatable offline tests and browser builds from a clean checkout |
| [X7 · Qualify collector alternatives after the server migration](../work/tickets/STA-184.json) | Equal-feature measurement including awareness on each platform |
| [X8 · Simplify dashboard delivery independently](../work/tickets/STA-185.json) | Authenticated browser behavior, WebP goldens and accessibility |

**Receiver boundary.** Reuse STB2/STA2 and the current schema. Run read-only
comparisons against the same snapshot. Replay writes against independent
copies, including malformed frames, duplicate and conflicting deliveries,
interrupted commits and retries. Compare stored rows and query results after
reopening each database with the other implementation. Keep credentials out
of traces. Exercise the authenticated HTTP API through the dashboard and CLI.
Keep Cloudflare and OpenOrange compatibility tests until their consumers are
accounted for. Node removal from the production service precedes retirement
of build tools and browser dependencies.

**Runtime gaps.** Record reproducible failures against the pinned XSH
revision before changing a contract. For example, `bench/rusage.py` needs
child CPU, peak RSS and block I/O counters. XSH documents no spawned-child
rusage in its Python porting cases. Retain that wrapper until an equivalent
measurement exists. Keep the Rust menu bar, OS bindings and performance
sensitive readers. Evaluate HTML, CSS, SVG and minimal browser JavaScript
separately, preserving useful charting code.

## Charter

Preserve exact acknowledged data, authentication, bounded queues and gap semantics. Keep failed fixtures and consumed attempt budgets. Time measurements require clear host gates before and after each run. Use the existing rollout transaction and do not treat this roadmap as authority for shared Engine changes, writer transfer or destructive resets.

## Sequence

| ID | Campaign | Owned files | Prerequisites | Acceptance command |
| --- | --- | --- | --- | --- |
| NS | Native Stats | `cloudflare/src/node/`, `deploy/node/`, `deploy/observer/` | Parity lane `campaign/native-stats-parity` accepted | Per-stage acceptance in the campaign below |
| S3 | Simplification | `cloudflare/src/metrics/`, release evaluator | Bring forward the measurements needed by S2 | `make cloudflare-test`; verify the investigation scenarios below |
| S4 | Simplification | `deploy/orange/`, Stuff runtime build | Isolated runtime baseline | `make orange-test`; compare edit-to-ready and closure against baseline |
| STA-128 | Performance W4 | `bench/observation-overhead*.mjs` | Classify original browser failure, preserve attempt ledger; no new allowance is implied | `node --test bench/observation-overhead-analysis.test.mjs`; full five-pair study requires its original conditions |
| FF | Fewer and faster | Per candidate | FF-0 baseline (done) | Per slice in the campaign below |
| SIG | Stats Signal | `packages/producer/`, `packages/stats-producer/`, `cloudflare/src/observe/`, `cloudflare/src/node/`, CLI and docs | SIG-0 (done); owner confirms the SIG-1 cap values; coordinate with FF; per-slice gates below | Existing affected suites, fixtures and release-policy verification; production evidence per slice |

## Campaign: Compute observation

### Objective and scope

Owner-requested 2026-12-23. Make `statsctl` answer what the fleet's compute does: which hosts are available, what ran where, how it ended, how long it took, and what limited it. It must work for permanent machines, the small `boxes` control host, short-lived cloud workers, and short-lived XSH commands. Boxes is the first consumer of `stats-xsh`, and `agent-admit` in `usr` the second.

Stats observes. Boxes executes. IaC owns the infrastructure lifecycle, and usr the host configuration. Reuse the receiver, its database, the agent, the registrations and both wire protocols. No other telemetry backend, queue, daemon or plugin system. The paused performance work stays paused, and hosts that run today keep their behavior.

Owner decision, 2026-12-24: `agent-admit` sends its finished jobs, and there is no SDK layer around `stats-xsh` for now.

- **Waiting for a consumer:** automatic hooks, sampling, queues and interval frames wait for a long-running XSH service that needs them. Trace fields come when one operation crosses two XSH programs. Error identity and source locations wait for an XSH program that runs regularly and fails in ways Stats cannot tell apart. The receiver can be extended for them, as SIG-4 plans for stack frames, and XSH already knows both when a script fails. `xfx` is the likely first one. It never sends prompts, model output or tool output.
- **Rejected:** breadcrumbs and free-form context, because they can carry private data.

### Shared contract

| Question | Decision |
| --- | --- |
| How does a workload reach Stats? | One finished operation is one event of `/ingest/observe/v1/:service/batches`, with no new route or field. The XSH producer sends its package as `{ name: "stats-xsh", version }`. It sends no interval frames, because a finished command is not a service that reports continuously. |
| Which host ran it? | The event's `host` is the registered host ID (`h_` and 32 hex digits), written by trusted provisioning into the producer's configuration. A read joins it with host history only if that ID is in the service's `hostIds`. The ingest token belongs to the service, so the claim is the producer's, not proven per host; reads say so. |
| What identifies a workload? | `eventId` is a digest of the host ID and the lifecycle record's own durable ID. A retry, a second reconciliation or a reboot therefore sends the same event. |
| When did it end, and how long did it take? | From its real start and its recorded end, never from the command that looked later. A lost job has no recorded end: it is sent with outcome `lost`, `durationMs` 0 and `work.duration_unknown` 1, and is left out of every duration distribution. |
| Which outcomes exist? | `ok`, `failed`, `cancelled`, `timed_out`, `output_limit` and `lost`. Everything except `ok` carries an `error.code`. |
| Who delivers it? | The consumer's own durable record. Boxes writes the receipt in the transaction that makes the end visible, and sends it outside every transaction and lock. A receipt is pending, acknowledged, rejected or expired, and rows, bytes and age are bounded. Nothing about telemetry changes a command's exit status. Without configuration there is no write and no network use. |
| Is an idle producer broken? | A service registration says whether it is `continuous` (the default, as today) or `finite`. A finite service needs no health URL and is never silent; its completeness comes from its receipts. |
| When is a host offline? | A host has a collection profile: `persistent` (today's numbers, and the default), `economical` or `ephemeral`, with bounded overrides. Freshness follows from its upload interval, by receiver time. States: reporting, stale, offline, retired, awaiting first observation, unknown. |
| What is a new machine? | A new registration, whatever its name. A reboot keeps the registration and starts a new boot. Retiring records the time and reason, disables the token, ends offline expectations and keeps history. Only the trusted controller retires a host; a missed heartbeat never does. |

### Slices

| Slice | Work | Acceptance |
| --- | --- | --- |
| CO-1 | `packages/xsh-producer/`: encode, send, classify the answer, bounded flush. | The shared fixtures agree with the TypeScript and Rust producers on Linux musl and macOS arm64; a real local receiver answers acknowledged, duplicate, conflict and refused. |
| CO-2 | Boxes, in the `iac` repository: receipts at the authoritative transitions, and one explicit command that settles ended jobs and sends. | **First vertical slice:** a real job ends once in a local receiver and is read with `statsctl` next to host history; sent again it is not counted twice; with Stats down Boxes behaves the same. *Merged in [iac #34](https://github.com/joshuarli/iac/pull/34) as `5926bfbf64bbc3a13dd0807fdf9a751557b90b01`.* |
| CO-3 | Receiver and agent: profiles, freshness, finite services. | Two upload intervals, clock skew and delayed uploads give the right state; existing hosts read exactly as before. *Merged in #134 as `855e72ca14dd04317bdf55fee1cd8c6a4ce75754`, deployed with CO-6; [profiles](architecture.md#collection-profiles), [finite services](integration.md#finite-services). Hosts without a profile are proven unchanged against responses recorded from release `4ec18abadc83`.* |
| CO-4 | Retirement and churn: retire, reconcile, bounds on what retired hosts keep. | Hundreds of synthetic host lifetimes in sequence and together; same name with different machines; history still readable after retirement; a revoked token is refused. *Merged in #135 as `54b687eced4eac1d99b87e1e84f6bb05da10a939`, deployed with CO-6; [retirement](architecture.md#host-retirement). Retired hosts expire by the ordinary retention and keep only a registration, so no existing data is deleted.* |
| CO-5 | `statsctl`: workloads by host, release, backend, operation and outcome, with real receiver queries, coverage and units; the agent skill. | The owner's ten questions are answered or honestly refused; missing never reads as zero; no total is computed from a truncated list. *Merged in #136 as `325523405daa0529e6e3e9fe889816c430330d3d`, deployed with CO-6; [workloads](integration.md#workloads), [which command answers what](operations.md#what-the-compute-hosts-did).* |
| CO-6 | Production: `boxes` observed with the economical profile, Boxes registered, measured overhead, a comparison across releases or backends. | Within the budgets below, or the measured miss reported. *Deployed on 2026-12-23 as `327179ed8351`. Native and container jobs are compared; releases cannot be yet. After one hour every budget but traffic holds: about 40 MB a month instead of 20. The reading after 24 hours is open; [results](#co-6-deployment).* |
| CO-7 | Short-lived hosts end to end in local disposable VMs. A cloud trial needs the owner's approval and a cost limit. | Create, enroll, observe, retire, and every failure between them. *Done in local VMs on 2026-12-23; [results](#co-7-short-lived-hosts). No cloud trial was made.* |

Changes that delete production history need the owner's approval first. No per-job CPU, memory or I/O figure is reported unless a cgroup or process accounting of that job supports it.

Budgets, as targets and not claims: enabled telemetry adds at most 5 ms at p95 to a local Boxes command; below 3% CPU and 5% latency for a workload; the agent on `boxes` uses at most 16 MiB of memory and 1 millicore, and sends below 20 MB a month; no additional daemon; zero duplicate workloads.

### CO-6 deployment

Done on 2026-12-23, with the reading after 24 hours on 2026-12-24. It created no cloud resource and cost nothing. The commands, step by step, are in this section as of `5c20fd0`.

| What | Result |
| --- | --- |
| Receiver | Release `327179ed8351` runs since 20:51 UTC. It was down for about 11 s for the backup. The five expected hosts and all services read as before; hosts without a profile stayed on `default` |
| `boxes` | `h_499d9666037ba7a8245f9344253379e0`, `economical`, reporting |
| Service `boxes` | `finite`, for `boxes` and Threadripper |
| No duplicates | On `boxes` 7 receipts were acknowledged and Stats had 7 events, also after another send. On Threadripper it was 44 and 44 |
| Outcomes seen | `ok`, `failed`, `cancelled` and `lost`. The last two came from jobs that ended before reporting was turned on, so the first send also reported those |

Budgets:

| Budget | Measured |
| --- | --- |
| At most 5 ms at p95 for a local Boxes command | 2.5 ms: 37.8 ms without receipts and 40.3 ms with them, 100 commands each |
| At most 5% latency for a workload | 1.1% at most: the median of three runs was 4.49 s before the agent, then 4.50 s and an hour later 4.54 s with it |
| At most 16 MiB of memory | 3.6 MB (`VmHWM` 3,572 kB) |
| At most 1 millicore | 0.03 millicores: 11 ticks in 3,664 s |
| Below 20 MB a month | **Missed: about 40 MB a month.** 56,424 bytes left in 3,664 s, 12 uploads |
| No additional daemon | The hourly send uses the crond that runs on `boxes` anyway: [iac #39](https://github.com/joshuarli/iac/pull/39), not installed yet |

These figures come from the first hour. **The reading after 24 hours confirms them** (21:19:39 UTC on 2026-12-24, the same process): 239 CPU ticks of the 8,640 that one millicore allows, 3.6 MB of memory, and 1,248,921 bytes sent, or about 37 MB a month. That is within the 40 MB that the owner accepted.

An upload sends about 4.3 KB. Each one opens a new TLS connection, because five minutes lie between them, and five reads of `/health` with `wget` sent 2.6 KB each, so probably more than half of it is the connection and not the samples. Nothing was changed for this. The choices are to accept 40 MB, which is 4% of the 1 GB a month that Google lets out for free, or to upload less often, which also makes `boxes` read stale later. By that estimate, an upload every 15 minutes would still send about 22 MB.

Native and container jobs on Threadripper, 20 each of `sha256sum` over 56 MB, all `ok`: the median was 302 ms native and 214 ms in a container, p95 351 ms and 439 ms. This does not say which backend is faster: the host was busy, the runs were few, and the two had different limits. Durations include starting the job.

The [ten questions](operations.md#what-the-compute-hosts-did) were asked of production. Eight have an answer. Two are refused, with the reason: the work per CPU-second of a backend, because no job is accounted for on its own, and the comparison with the previous release, because only 0.5.0 has sent anything.

Found on the way:

- `make add-host` fails for a Linux host on a machine that cannot run aarch64 programs, such as Threadripper, because `make agent-build` builds both architectures. After the x86_64 half is built, run `deploy/add-host.sh NAME SSH PROFILE`, which the target would call.
- Boxes names an operation `boxes.job.detach` but never sends it. The job's own end is reported, so no work is missing.
- `boxes receipts send` ends with status 0 when another send is at work, so `receipts ls` can still count pending ones right after it.

What remains:

1. Removing the backup, 4.1 GB — decision:STA-165/pre-co6:

   ```sh
   sh deploy/native/guest-ssh.sh 'rm -r /var/lib/stats-node/pre-co6'
   ```

2. Comparing releases, once a Boxes version after 0.5.0 has run.

Rules for a rollback of the receiver, `make stats-rollback RELEASE=4ec18abadc83`:

- During it, administer no hosts (register, retire, rotate), because release `4ec18abadc83` can rotate the token of a retired host.
- A release before the 200-host list cannot show services in its dashboard or `statsctl` once one service lists more than 64 hosts. Shorten that list before rolling back.
- Release `4ec18abadc83` opens the new database, but it ignores profiles and lifecycles: `boxes` reads offline between uploads until the receiver goes forward again.

To take `boxes` out again, before any receiver rollback. Revoking the token deletes the service registration, not its events:

```sh
ssh josh@boxes 'rm -f /var/lib/boxes/stats.json ~/.config/boxes/stats-token'
ssh josh@boxes 'doas rc-service stats stop; doas rc-update del stats default'
statsctl host retire --host h_499d9666037ba7a8245f9344253379e0 --reason co6-undone
statsctl service token revoke --service boxes
```

### CO-7 short-lived hosts

Done on 2026-12-23 in local virtual machines, with a receiver of their own and no contact with production. [The driver](../bench/README.md#short-lived-hosts) uses `add-host.sh`, the x86_64 agent, Boxes and `statsctl` as they are.

| Question | Result |
| --- | --- |
| What identifies a machine? | The host ID survives a reboot. A second machine with the same name gets its own ID, and the histories stay apart. |
| What does a dead controller leave? | Killed after each of six steps, it left no virtual machine, because they end with it. It can leave a live registration, which the next controller finds with `statsctl hosts` and retires. |
| Does a lost answer count twice? | No. The connection broke after the receiver had stored 10 operations and before the worker knew; sent again, they were still 10. |
| What does a killed machine lose? | The operations it had not sent. The receiver cannot know their number and says so: `undelivered` is null and delivery is `not proven`. |
| What does a host read as? | `awaiting-first-observation` with no use before its first sample, then `reporting`, `stale`, `offline`, and `revoked` or `retired`. A revoked token is refused. |
| Does churn lose history? | No. After 3 machines at once and 20 in turn with one name, all 23 histories and 69 operations were readable among 323 retired hosts. |

It found one defect. For a name that was registered, `add-host.sh` rotated the token and gave the new machine the dead one's host ID, against the contract above. It now refuses that for `ephemeral` hosts and names the host to retire. Other profiles still rotate, because a permanent machine may be reinstalled.

Limits:

- A controller must retire what it created, and look for live leftovers when it starts. Stats never retires a host by itself, so an abandoned one reads `offline` until then.
- Send receipts before a machine is destroyed. Whatever is still pending is lost with its disk.
- One `statsctl hosts --window` lists at most 100 retired hosts and reads the use of 50, and warns when it cuts. With more, ask with `--name`.
- A service lists at most 64 live and 200 hosts in all, so many workers under one service need their retired ones removed from the list.
- Only x86_64 Alpine guests on one host were tried: no cloud provider, no aarch64, and no real network between worker and receiver.

## Campaign: Stats Signal

### Objective and scope

Owner-requested 2026-12-19. Make Stats the fleet's production evidence layer:
diagnose failures across services, quantify the useful work a release performs
and its resource cost, and give agents a repeatable path from an incident to a
tested fix to a verified deployment. Borrow the engineering principles of mature
application observability, not their entire product surface.

Production Node/SQLite is the first target; keep portable-core contracts and
supported adapters compatible. Reuse the bounded TypeScript and Rust producers,
existing service catalog, issue grouping, deployment markers, runtime/host
measurements and `statsctl verify`. Preserve the host protocol and its exact
acknowledgment semantics. Do not replace the store, add a collector daemon,
introduce a general log warehouse, or build a second release evaluator. No
Sentry wire compatibility, full OTel SDK dependency, public ingestion,
multi-tenancy, session replay or speculative performance research. Keep work
and personal fleet data separate; use only public specifications and Stats
evidence. Do not import proprietary operational material.

### Sequence and gates

| Slice | Work | Acceptance |
| --- | --- | --- |
| SIG-0 | Inventory registered services and actual running releases, producer versions and expected operations/jobs. Read a bounded seven-day production window: event counts/bytes/rows by operation, error codes and cardinality, delivery gaps, duplicate spans, coverage, missing release identity, retention, resource use, stale producers and alert state. Record unavailable reads as gaps. | Dated evidence with query, window, revision and reproducible commands; rank measured defects and missing signals. No production writes. Reuse FF-0 and refresh rather than duplicate measurements. |
| SIG-1 | Separate measurement from diagnostic detail. Implement bounded producer-side operation counters and mergeable latency histograms, explicit per-operation detail sampling, protected failure evidence, and external-event retention/cap policy. Start with Stats polling (STA-147). | Exact fixture oracle under sampling, retries, duplicates, restart and loss; old producers work during rollout; release comparison denominators and coverage remain valid; before/after event and storage evidence. |
| SIG-2 | Extend trace context with optional parent span identity; propagate W3C trace context at actual trusted boundaries and preserve root sampling decisions. | Cross-language golden fixtures and a two-service local trace with correct parentage, release and missing-parent behavior; no duplicate instrumentation or leaked context. |
| SIG-3 | Agent-native onboarding and health/incident workflows, using existing CLI registry, local stack, producer fixtures and service contracts. | A fresh service can be instrumented, locally verified and queried by an agent using documented commands; bounded JSON reads expose provenance, truncation and failures. Demonstrate a real read-only incident investigation. |
| SIG-4 | Improve actionable errors and release identity: stable grouping, sanitized diagnostics, protected failure summaries, accurate deployed artifact and source maps, regressions and issue lifecycle. | Repeated failure groups once with correct occurrence counts; genuine regressions reopen; handled/async failures are captured once; artifact-specific stack frames resolve; synthetic secrets absent. |
| SIG-5 | Evaluate typed custom metrics, bounded structured diagnostic context, scheduled-job freshness and alert delivery. Add only justified missing capabilities, in that order of need, not as a bundle. | Ongoing-incident state deployed 2026-12-22 ([items 3 and 5](#sig-3-production-investigation-stuffs-registry-outage-2026-12-21)). Each addition has a named consumer/question, bounded data/cost policy and local fault test. Cron detection distinguishes missed, failed, late and unknown. STA-130 delivery remains deferred until owner names a destination; prove notification after approval. |
| SIG-6 | Resource and cost accounting across core services: correlate successful work with CPU, I/O, bytes, elapsed time and relevant provider cost. | Provenance/units documented; reconcile direct counts with aggregate host/service counters without pretending exact per-request attribution; compare release candidates using the existing policy evaluator. |
| SIG-7 | Investigate selective runtime CPU profiling only for a demonstrated bottleneck that traces and existing local profiling cannot explain. | Separate owner decision on any new profiler/runtime dependency; isolated overhead, bounded capture and a useful resolved diagnosis before wider adoption. Otherwise close as unnecessary. |
| SIG-8 | Dogfood on Stats and then willing fleet service owners (e.g. Stuff, Tansu, Niceforge and usr). | At least two real cross-service or release-regression investigations with measured coverage, cost, a tested fix and post-deploy verification; publish remaining gaps rather than claim fleet-wide completion. |

SIG-0 first; SIG-1 is the first implementation priority and is coordinated with
FF rather than opening parallel edits. SIG-2/3 can proceed after the signal
contract is stable; SIG-4 may land independent correctness fixes earlier.
SIG-5/6 follow measured gaps; SIG-7 is conditional. SIG-8 is a closeout, not
authority to change or deploy another repository. Maintain per-slice evidence
and status here; implementation belongs in the owning repository.

### SIG-0 results (2026-12-19)

Read-only, from 20:23 to 20:29 UTC, with `statsctl` at `90e513e`; seven-day windows start at 2026-12-12 20:24. The host had rebooted at about 20:16, so the one-hour figures include a restart. Production's own release is not readable (see the gaps); the host runs observer `3852cf2` and agent `be81856`.

**This audit stalled production for about a minute.** The two `observe application --service stuff` reads (24h and 7d) began at 20:23:52, and other reads took 15 to 46 s until 20:24:54. Host receipts resumed at once and later reads took under 0.5 s. Do not repeat those two reads before SIG-1A.

| Rank | Finding | Measured | Ticket |
| --- | --- | --- | --- |
| 1 | One read can stall all of Stats | Both `stuff` reads timed out after three 15 s attempts (exit 4). The route aggregates raw payloads synchronously on the only event loop. The cause is read from the code and the timing; it was not profiled | Slice 1A (was STA-153) |
| 2 | Release comparison is weak where it works and absent elsewhere | 8 of 15 services have no marker, Stats included. `verify` withholds every application metric above 5,000 raw events. The three readable services with both events and a marker report delivery completeness as unproven. All three showed mean duration up about fivefold after that morning's host move (23 to 123 ms, 24 to 131 ms, 19 to 116 ms); a service verdict has no minimum event count | STA-154, SIG-1C |
| 3 | Raw events are unbounded and mostly Stats watching itself | Stats stored 42,763 events in 7 days (6,625 in the last 24 h; FF-0 read 6,160). 30,036 (70%) are three per `/api/v1/hosts` poll; about 10,080 (24%, derived) are zero-duration probe rounds | Slices 1A and 1B (was STA-147) |
| 4 | Native runtime series never decode | `body_too_large` at 24h and 7d, `invalid native series` at 1h and 6h. The route sends `from` and `to`; the CLI requires `fromMs` and `toMs` | STA-152 |
| 5 | Health and activity do not separate broken from idle | Health: 1 ok, 1 degraded, 6 down (5 of them HTTP 200 with a rejected body, 1 HTTP 503), 7 without a URL. 10 of 15 services sent no events in 7 days, which does not say whether they were idle or not reporting | STA-154, SIG-1C |

Events by service, 7 days: Stats 42,763 (16 failed, all cancelled bodies), `agentctl` 40,484 (166 failed), `discover-preview` 21,674 (0), `discover` 20,956 (0), `stuff` unread, the other ten none. All 36 events of one long-lived session operation are failures and the longest sits at the 24 h duration cap, so streams distort failure share and latency. Retention cleanup ran 1,002 times; its longest run took 195.9 s of wall time, cause unknown. Stats used 0.0160 cores over 24 h (peak 0.0565) and 0.0109 over 7 days; memory read 492 MB after the restart against a 1.77 GB seven-day figure. Only 2 of 15 services report a cgroup. Three of four hosts report; the fourth was last received at 20:12:17.

Storage, measured on a local store built by the production schema (synthetic poll events, 30,000 rows): 1,712 B per event, of which the covering index is 34%; 976 B after dropping that index and vacuuming. At that rate the Stats week above is about 73 MB (derived). Over 200,000 events the raw operations read took 196 ms warm and the same totals from minute rollups 0.6 ms. Deleting 1,000 expired rows took 58 to 69 ms at 20 events a second and 15 to 18 ms without the rollup delete trigger. Times are indicative: the host's load average was 16 to 20.

Reproduce from the repository root with `S="pnpm --dir cloudflare -s statsctl"`:

```sh
$S services --json
$S services usage --window 24h --json                                # also 1h, 7d
$S service deployments --service NAME --json
$S service check --service NAME --json
$S observe application --service NAME --window 7d --json             # never stuff before SIG-1A
$S native series --family rss_bytes --window 1h --json               # exit 4
$S check hosts --hosts HOSTS --max-age 2m --json
$S verify --service NAME --deployment latest --policy POLICY --json  # application.duration, 1h
```

**Gaps.** None of these is zero or healthy:

- `stuff` event counts, operations, failures and store size: the read times out.
- Production release, database sizes, WAL, event-loop delay and telemetry drops: native series does not decode.
- Error codes, their cardinality and issue state: `observe issues`, `observe operations` and `health` exit 2 (`unsupported_on_target`) on Node.
- Duplicate events and spans, per-producer drops and per-event release: no `statsctl` read exposes them. `verify` gives only a completeness word.
- Producer package versions: not on the wire.
- Expected operations and job schedules: not declared anywhere, so a missed job cannot be told from an idle one.
- Alert state: the observer's state directory is not readable without elevated rights, which this audit did not use. Delivery stays unconfigured (STA-130).
- Seven-day CPU per operation and rows read: not recorded on Node.

### Measurement and sampling contract (SIG-1)

- Count eligible operations and outcomes independently of detailed trace capture;
  aggregate count, sum and fixed histogram buckets at the producer with a bounded
  dimension set (service, release, stable operation, outcome and explicitly
  approved dimensions). Do not average percentiles. Document histogram
  approximation, unit, schema, time window, clock and reset semantics.
- Design bounded batching, stable aggregate identity and idempotent ingestion.
  Preserve exact acknowledged data, deduplication and gap semantics. Record
  producer lifetime/sequence, dropped counts, saturation and sampling policy;
  incomplete intervals remain incomplete, never zero. Bound active series and
  buffers; make overflow visible. No synchronous I/O on the application path.
- Keep actionable failure counts independent of detail limits. Preserve the
  first/recent representative diagnostics during storms and count suppressed
  repeats. Keep ordinary successful details at a workload-derived rate (e.g.
  0.1–5% for repetitive reads); low-volume critical jobs may retain all details.
  Exclude unnecessary poll child events; do not discard meaningful failures.
  Root decisions propagate to children; an independently reported error is not
  proof of a complete trace. Do not promise outcome-aware head sampling.
- Define per-service raw-event count/byte/age limits and explicit eviction
  policy, prioritizing useful diagnostics. Cap native external events here. Keep rollups sufficient for release comparisons and
  trend reads; retain exact existing history and deduplication guarantees for
  their documented lifetime. A cap that changes the retention or replay
  contract requires a reviewed migration, including tombstones or explicit
  rejection semantics as appropriate, not silent eviction.
- Existing verification currently uses observed events. Before sampling them,
  migrate counts, failure denominators, distribution queries, coverage and
  uncertainty checks to qualified aggregates or explicitly label sampled
  comparisons and refuse insufficient evidence. Replay the old and new paths
  against a known population; a sampling-policy change must not look like an
  improvement. Retain compatibility for legacy producers and deploy the
  receiver before emitting any new fields. Version strict schemas deliberately.

#### SIG-1 contract (proposal)

Proposed 2026-12-19 from the SIG-0 evidence. Slices 1A and 1B are implemented, not deployed; see the [1A results](#sig-1a-results-2026-12-19). 1C and 1D are not started.

**Do less first.** Two changes need no wire change. Dropping child events for successful polled reads and empty probe rounds removes about 30,100 of Stats' 42,763 weekly events (70%), and dropping the covering index takes the rest from about 73 MB to 12 MB (derived). That is enough for Stats' own storage, and at one poll a minute an aggregate row (1,091 B) costs as much as the event it would replace. It is not enough for the campaign: a poll falls from three events to one (67%, against a 95% goal), `verify` still stops at 5,000 events, and sampling further without producer counts would corrupt its denominators. So land 1A and 1B first, then read `stuff`. `agentctl` already passes the 5,000-event limit in a 24h comparison (5,672 events a day); at 1h and 6h no readable service does. If `stuff` is no busier, ask the owner whether 24h comparisons and the 95% goal still justify 1C and 1D before building them.

**Interval frame.** An optional `intervals` member beside `events` in the existing v1 batch, following the additive `delivery` precedent; `events` may be empty when `intervals` is not. Each frame is strict and carries its own `schemaVersion: 1`:

| Field | Meaning |
| --- | --- |
| `producer` | `{ id, startedAtMs }`, the process lifetime already used by `delivery` |
| `sequence` | 1, 2, 3... per lifetime. `(service, producer.id, sequence)` is the identity |
| `fromMs`, `toMs` | Half-open, by producer clock at `record()`. `fromMs` is the previous frame's `toMs`. A frame holding counts lies within one clock minute; idle time before it goes in its own empty frame |
| `final` | True on the frame sent by `shutdown()` |
| `totals` | Lifetime counters: `recorded`, `failed`, `invalid`, `sampledOut`, `eventsDropped` |
| `series` | At most 32, keyed by release, operation, outcome and error code: `count`, `kept`, `durationMsSum`, `durationMsMax`, sparse `buckets`, and per work key `[present, total]` |
| `overflow` | `{ series, count, failed }` for series beyond 32 or beyond 48 KiB encoded |

Histogram `log4/1` covers integer milliseconds: exact below 8, then four equal buckets per power of two. A reported percentile is the bucket's upper bound, at most 25% high. Frames merge by adding buckets; percentiles are never averaged.

**Idempotency.** A frame is immutable once built, and a retry resends the same bytes. The same identity with the same content is a duplicate; with different content it is `409 event_conflict`. Frames and events of a batch commit in one transaction.

**Reset, loss and saturation.** A restart starts a new lifetime at sequence 1. A lifetime without a `final` frame is incomplete after its last frame, which loses at most the open minute plus unsent frames. The producer holds 15 unsent frames and drops the oldest; the missing sequence marks that interval incomplete, and the change in `totals` says how many operations it held. Idle producers send an empty frame every five minutes, so idle differs from silent. A window with `overflow` keeps its exact total and withholds per-operation metrics. Nothing incomplete reads as zero.

**Detail sampling and failures.** Each operation has a success rate, default 1, so existing users see no change. With a trace the choice is a hash of the trace ID, so one trace's successes share a fate; otherwise it is every Nth event. Failures ignore the rate: each operation and error code keeps its first 5 a minute and then 1 in 100, and `count - kept` is the number suppressed. A kept failure does not imply a complete trace. A sampling producer also sends an optional `delivery.sampledOut`, so its events can never pass for a full population.

**Verify.** The server computes the comparison, so it changes with the receiver. A side whose producers all send frames takes successes, failures, duration sums and work totals from frames, with no 5,000-event limit. It is complete only when every lifetime's frames are contiguous and cover the window without overflow. A side with neither frames nor `sampledOut` uses today's path. A side with `sampledOut` but missing frames is `insufficient-data`. Frames count before sampling, so changing a rate cannot move a metric. Comparing a legacy side with a frame side needs both complete. Frames count an operation when it is recorded and events may carry a start time, so the replay test uses operations shorter than a bucket.

**Retention and cap.** Raw events keep the seven-day age limit and gain a per-service cap of 50,000 rows or 96 MiB of stored payload, whichever comes first. Eviction takes the oldest failures beyond half the row cap first, then the oldest successes, then the oldest failures, and never a row received in the last 15 minutes. Cleanup runs every 15 minutes while a service is above half the cap and hourly otherwise, so the excess is bounded by what the rate limit (15,360 events a minute) admits between passes, not by 230,400 rows as first proposed. Each eviction raises a stored floor. An unknown event ID at or below the floor is rejected with the existing `expired_event`, so a replay can never count twice and no tombstones are needed. Rollups stop shrinking when raw rows go and expire by their own age; they then hold counts the raw rows no longer do, so they leave the snapshot's derived tables and enter backups. Second rollups still go with their raw rows. Frames keep seven days, about 11 MB per producer at three series a minute.

**Rollout.** Receiver first, then producers; no negotiation. Version 0.2 producers keep working unchanged. Version 0.3 sends frames only when configured, and an older receiver rejects that batch whole, so turn frames off before rolling the receiver back.

| Slice | Work | Owned files | Acceptance | Order |
| --- | --- | --- | --- | --- |
| 1A | Cap, floor, age-based rollup expiry, operations read from rollups, covering index removed | `cloudflare/src/observe/core/{store,limits}.ts`, `cloudflare/src/observe/application/{schema,rollups,telemetry}.ts`, matching `test/observe` files, `docs/{observe,integration}.md` | `node cloudflare/scripts/run-tests.mjs --file test/observe/store.test.ts --file test/observe/store-expiry.test.ts --file test/observe/application-rollups.test.ts --file test/node/snapshot.test.ts` | First; parallel with 1B |
| 1B | No `installation.request` or `http.response.body` for successful polled reads, none for empty probe rounds; failures and cancellations still recorded | `cloudflare/src/node/application.ts`, `cloudflare/test/node/self-observation{,-budget}.test.ts`, `docs/platform-observability.md` | `node cloudflare/scripts/run-tests.mjs --file test/node/self-observation.test.ts --file test/node/self-observation-budget.test.ts`, with the read cap lowered from 3 events to 1 | Parallel with 1A |
| 1C | Frame decoder, storage, comparison and `observe application` output; shared golden fixture committed first | `cloudflare/src/observe/ingest/`, `cloudflare/src/observe/core/{store,service}.ts`, `cloudflare/src/observe/{http/api,client/decode}.ts`, `cloudflare/src/observe/cloudflare/store-object.ts`, `cloudflare/src/deployments/service-compare.ts`, `cloudflare/src/{node,cloudflare}/installation.ts`, `cloudflare/src/node/observations.ts`, `cloudflare/src/cli/commands/observe.ts`, `fixtures/observe-ingest/` | `make fixtures && node cloudflare/scripts/run-tests.mjs --file test/observe/ingest.test.ts --file test/node/service-comparison.test.ts --file test/cli/verify-service.test.ts`, including one known population replayed through both paths | After 1A (shares `store.ts`) |
| 1D | Counters, sampling and frames in both producers, version 0.3.0; then enable them for Stats' polls | `packages/producer/`, `packages/stats-producer/`, `cloudflare/test/producer/producer.test.ts`, then `cloudflare/src/node/application.ts` | `cd cloudflare && node --experimental-strip-types --test test/producer/producer.test.ts && cd .. && cargo test --locked -p stats-producer` | Starts at 1C's fixture commit; enabling waits for 1B and the deployed 1C |

**Owner decisions** — decision:STA-166/limits. Whether 50,000 rows and 96 MiB are the right cap values (`EXTERNAL_EVENT_CAP`, unconfirmed), because a busy service then keeps less than seven days of raw events. And the visibility budget: frame counts appear up to about 65 s after the work, while events keep their 5 s target.

#### SIG-1A results (2026-12-19)

Shipped to the repository, not deployed:

- Raw events are capped per service. Each removal, by age or by the cap, raises `removed_through`; an unknown event ID at or below it is `expired_event`.
- Minute rollups outlive raw rows, expire by their own age and are in snapshots. The operations and summary reads use rollups and open no raw row. A window that starts among removed events widens to whole minutes and reports the bounds it covers.
- The covering index is gone: 1,902 to 1,219 bytes an event on a 200,000-row store spread over 6.9 days, and the 7d operations read there fell from about 190 ms to 60 to 72 ms.
- `/external` returns `removedThroughMs` beside its events, read in the same synchronous call, and a comparison whose read starts at or before it is `application-truncated`.

**Preconditions for deploying 1A** (both met on 2026-12-19, in an owner-approved window):

1. **Backup:** Stats was stopped for 12 s (22:27:56 to 22:28:08 UTC) and the whole data directory copied to `/var/lib/stats-node/sig1a-copy` in the guest (3.8 GB). A second copy on Threadripper matched it file by file. Pre-1A snapshots do not import into the new schema, so this copy restores only into the previous release.
2. **Migration time:** `stuff`'s store is 3.2 GB with 2,168,056 events over seven days. Opening every store as the server does at startup took 25.2 s and 25.8 s cold (1,220 MB read from disk) and 1.2 s and 3.7 s warm, on Threadripper itself, not in the guest. It runs before the server listens. `quick_check` passed afterwards.

**What deploying does to `stuff`:** cleanup then removes about 2.1 million events, 250 at a time. On the copy that took 8,461 passes and 267 s of work on the event loop: median 11.6 ms, p99 129 ms, longest 12.7 s. Disk writeback from making the copy may explain part of the longest pass. The file stays 3.2 GB, 98% free pages, until it is vacuumed. At `stuff`'s current rate 50,000 events cover about two hours.

**Drain gate not met (2026-12-20).** With the STA-155 eviction order (PR #95), the same drain on the copy took 8,342 passes and 198 s of event-loop work at load 2 to 5: median 16.7 ms, p99 93 ms, longest 758 ms. It left 25,000 failures and 25,000 successes and passed `quick_check`. A rerun at load 21 to 29, while other work on Threadripper was saturating its disk, took a median of 633 ms a pass, with 90 of 96 passes over 250 ms. Checkpointing the WAL by hand instead of automatically took a median of 769 ms and up to 45 s. Stats runs on Threadripper, so its passes queue behind the same disk. The 250 ms gate is not met even on a quiet host. Neither run qualifies performance, because the host was busy both times. What both runs show is that the stalls come from disk waits under `synchronous = FULL`, not from the eviction queries. Smaller batches would not remove them. Recommended: drain `stuff` once before the server listens, during the deploy window, and keep the bounded cleanup for steady state. That pauses ingest for the length of the drain, and pausing it is an owner decision. Reproduce with the offline drain below, which drives the same `service.cleanup()`.

**Offline drain (2026-12-20).** The drain now runs before the server listens, as `main.mjs drain` against the stopped installation ([procedure](operations.md#draining-observation-stores-offline)). It reuses `cleanup()`, commits every 50 passes with `synchronous = NORMAL`, and checkpoints after each commit. On the production copy on Threadripper it emptied `stuff` to 25,000 failures and 25,000 successes. Runs took 21.5 min, 16 min and 10.9 min at load averages of 9 to 53, 9 to 17 and 5 to 20, after about 7,900 passes each, and `quick_check` passed every time. One run on the busiest host stopped after 6 min with its error unrecorded, most likely the disk filling, and kept what it had committed. With 200 passes per commit the WAL peaked at 740 MB, which is why commits are now every 50 passes. Steady state after the drain then met the gate on a busy host (load about 19): 3,328 new events ingested with a median of 52 to 65 ms per batch of 128, and cleanup took 14 passes of 9 to 172 ms, none over 250 ms. The earlier in-place drain, at load 2 to 5, did the same work in 198 s of passes, so a quiet host should finish the offline drain in a few minutes. Expected gap: ingest is down for the stop, a fresh backup of about 15 s, the drain and the restart. Each producer keeps its newest 256 events and reports the rest as dropped. For `stuff`, at its average rate, the gap is about 220 events a minute, about 2,400 for an 11-minute window, or 0.1% of a week. The file stays about 3.2 GB, mostly free pages that later writes reuse, and is not vacuumed. Reproduce: copy the data directory, run `STATS_DATA_DIR=<copy> node --experimental-strip-types cloudflare/src/node/main.ts drain`, then run `pragma quick_check` and count `observe_application_projection` by outcome.

**Drain qualification (2026-12-20).** On the production copy, with commits every 50 passes (`2a35b67`):

- **Full run:** 7,798 passes in 40 min at load averages of 15 to 40 emptied `stuff` to 25,000 failures and 25,000 successes. `quick_check` passed. The WAL peaked at 300 MB. The run wrote 70 GB (137.5 million 512-byte sectors) to drain a 3.2 GB file: every commit rewrites the pages its deletions touched, and the evicted rows are spread across the whole file. Threadripper's disk is a 92%-full QLC NVMe that it shares with the production guests, so this load slows production as well as the drain.
- **Interruption:** the drain was killed with SIGKILL at a commit, twice. `quick_check` passed after each kill. `stuff`'s events went from 2,168,056 to 2,105,556 after the first run and to 2,041,806 after the rerun, and `removed_through` advanced each time, so the rerun continued from the last commit.
- **Restore:** a copy restored from the backup was byte-identical to it (SHA-256 of both files). The backup holds the pre-migration store, so a restore pairs with the previous release ([procedure](operations.md#draining-observation-stores-offline)).
- **Preflight:** free space must exceed twice the data directory. That covers the backup, the WAL and SQLite's temporary files during the migration on first open.
- **Host load:** the first open's migration took 20 min while the host's disk was saturated by other work, compared with 25 s measured on a quiet host. Schedule the window when Threadripper is quiet, and stop heavy sessions for its duration.
- **Telemetry gap:** ingest is down from the stop to the new release listening: about 15 s of backup, the migration, the drain and the restart. Each producer keeps its newest 256 events. Only `stuff` overflows that queue: at its average of 3.6 events a second it loses about 220 events a minute, about 3,500 for a 16-minute quiet-host drain and about 8,800 for a 40-minute busy one, which is 0.2 to 0.4% of a week. The next busiest producers, Stats at about 4 events a minute and `discover` at about 2, fill their queues in about an hour or more, so they lose nothing in a window that size. No producer sends interval frames yet.

**Stuff on producer v0.3.0: budget and frame retention (2026-12-20).** These figures were read from the production copy's minute rollups for the seven days to 2026-12-19 22:27 UTC.

- **Topology:** `stuff` sends from three producers, `reader-a`, `reader-b` and `publisher` on `stuff-primary` (Stuff's [native host](https://github.com/laputa-systems/stuff/blob/main/docs/native-host.md)). Each runs the producer vendored at v0.2.0 in `crates/stuff-worker/vendor/stats-producer`. In a normal hour the three emit only two operations: `registry.request` (32,241 events) and `stuff.native.runtime` (180, one per instance a minute). A minute holds two or three operation/outcome series, three at most.
- **Week by operation:** `registry.request` had 2,139,420 events, 66,836 of them failed. Of those failures, 66,161 fell in the 132 minutes with more than five failures, which was the outage. `stuff.native.runtime` had 29,861, and publication attempts 25.
- **Budget for at most 50,000 raw events a week:**
  - The runtime event alone takes 60% of the budget at one a minute. Send it every five minutes (about 6,000), or carry its counters elsewhere.
  - The v0.3.0 failure capture keeps the first five failures a minute per operation and code, then 1 in 100. Over this week that keeps about 1,300.
  - A 1% detail rate on successful `registry.request` keeps about 20,700.
  - That totals about 28,000 a week, a 98.7% cut. Exact counts and latency stay in the frames.
- **Frame retention:** three always-on producers write about 4,320 frames a day, 30,240 a week, against the 50,000-frame cap: 1.65 times headroom. The cap holds seven days for up to four always-on producers; a fifth or more would hold less. Restarts start new lifetimes without raising the frame rate. At about 1.1 kB a frame with three series, a week is about 33 MB against the 96 MiB byte cap.
- **Before Stuff's Worker build moves to v0.3.0:** decide whether it may send frames at all. Every isolate would be a separate producer lifetime.

#### Stuff production qualification (2026-12-20)

The owner approved the sampling policy above as Stuff's initial policy, with these findings and gates.

- **Failure distribution:** 66,818 of the week's 66,852 failures came from one producer lifetime during the 131-minute outage. The other 34 were spread over the rest of the week across two lifetimes. Every failure had the same code, `registry.request`, no HTTP status and a duration of about 20 s, so this was one timeout mode. The v0.3.0 rule, applied per lifetime, minute, operation and code, keeps 1,286 of them. That is not an upper bound: a whole week at the outage's rate would keep about 10 a minute per producer, about 100,000 a week. The receiver's event cap and STA-155's success/failure allocation bound that case, not the producer.
- **Runtime metric semantics:** `stuff.native.runtime` mixes three kinds of field. Counters are per-interval deltas (`cpu_user_us`, `cpu_system_us`, `requests`, `errors_5xx`, `bytes_out_kib`, `s3_requests`, `gc_pause_us`, `coordinator_ops`, `coordinator_wait_ms`), so a five-minute interval loses nothing. Event-loop delay comes from a histogram reset at each sample and utilization covers the interval, so a five-minute interval keeps the maximum and reports the five-minute p99 and mean. Gauges are point readings (`rss_kib`, `heap_used_kib`, `active_requests`, `active_streams`), and reading them every five minutes would miss short peaks. The change therefore reports every five minutes but still reads the gauges every minute. Each gauge is sent as its maximum over the interval, under explicit names (`rss_max_kib`, `heap_used_max_kib`, `active_requests_max`, `active_streams_max`). The producer and receiver accept at most 16 work measurements per event, and the event already uses 16, so maxima replace the point readings rather than being added beside them.
- **Restore:** the receiver in production, `stats-node-3121f2890777`, opened a backup restored with `cp -a` from the production copy. It was ready in 4 s, with installation and metrics checks ok. The services and hosts routes answered, the schemas were unchanged, `quick_check` passed on every store afterwards and all 2,157,306 `stuff` events were present. The probe check reported a stale round, as expected for an offline copy. The run used a stub dashboard asset because `workerd` does not run on the musl host, so it covers the data store, not the dashboard.
- **Window preconditions:** load below 4 with heavy sessions stopped, free space above twice the data directory (131 GB free against 3.8 GB on 2026-12-20) and a backup taken after the stop. Expect about 16 minutes of drain on a quiet host and a gap of about 3,500 `stuff` events.
- **Storage headroom (2026-12-20, 18:40 UTC):** `/` on Threadripper had 29.7 GB free of 1.8 TB (98% used), down from 131 GB that morning as other sessions filled it. `~/repos` held 973 GiB. Its largest trees were `big-pile-of-zig/.work` (146 GiB), `laputa-systems/laputa` (132), `laputa-systems/forge` (98), `joshuarli/codex` (88), `bctl/.work` (77), `laputa-systems/xsh` (56), `crabc/.work` (34) and `chromium-build/.work` (20). `/var/lib` held 183 GiB: the `stuff-primary` guest disks took 166 and `stats-recovery-vm` 15. Home toolchains and caches took about 80 GiB. The container store, `/root` and deploy state are not readable without root and are not counted. The 2× precondition (about 7.6 GB) still holds, but the measured full drain wrote 70 GB. A nearly full QLC drive has little fast write cache, so most of those writes would run at QLC speed on the disk the production guests share. Recommendation: before the window, have the sessions that own those `.work` trees retire their completed work until at least 100 GB is free. The 16 GiB cleanup floor still applies to agents in the meantime.
- **Production deploy (2026-12-20):** release `stats-node-b55d8838237c` (artifact `e349a004f575`) replaced `3121f2890777`. The window opened with Threadripper at a load of 2.3 and 117 GB free.
  - **Timeline:** the receiver stopped at 19:41:16 UTC and the `cp -a` backup to `/var/lib/stats-node/pre-drain` took 4.1 GB. The pre-listen drain then ran 1,606 s (26.8 minutes, against 16 rehearsed), of which `stuff` took 9,177 passes, deleted 2,922 events and evicted 2,294,026; every other store needed one pass with nothing to remove. The data directory stayed 4.1 GB, because SQLite does not shrink without a vacuum. `make stats-deploy` from sentry ran 20:08:26–20:08:47, and the receiver was listening again at about 20:08:45.
  - **Interruption:** about 27.5 minutes. With the 256-event producer queue at about 220 `stuff` events a minute, the expected loss is about 6,000 `stuff` events (not measured).
  - **Health:** the controller check reports `b55d8838237c` healthy, with `3121f2890777` kept for rollback. By 20:10 the trailing hour held 10,339 `registry.request` events with no failures and 86 `stuff.native.runtime` events, the latest at 20:10:42, so ingest resumed.
  - **Marker and controller fixes:** the deploy's marker first failed because sentry's `stats.json` still named a retired host (`h_86a9…`). The credential now names `h_159b…` (old file kept as `stats.json.pre-hostids`), and marker `production:threadripper:2026-12-20T20:08:46Z-b55d8838` was recorded at 20:09:22. Sentry's Homebrew Node (26.15.0) fails the `.node-version` pin, so the build and deploy ran under `mise exec node@26.13.1`. iac's inventory selects the new artifact (iac `0052cbb`).
  - **Left in the guest:** the `pre-drain` backup stays until the aggregate-read qualification passes. The guest has 7.0 GB free; the older `main-backup.tar` (3.1 GB) and `sig1a-copy` (3.9 GB) are the owner's to remove.
- **After deploy, before Stuff sends frames:** qualify a full seven-day aggregate query at the frame caps (50,000 frames, 96 MiB) while ingest runs, against the event-loop gates (maintenance p99 at most 50 ms and maximum at most 250 ms; application summary at most 250 ms p95).
- **Aggregate-read qualification (2026-12-20): FAIL; Stuff keeps producer v0.2.0 until it passes.** The run used a drained copy of the production store, with 49,998 synthetic frames for Stuff's three producer IDs (99.5 MB) and ingest at 1x and 10x the production rate. Host load ranged 3.6–48, so all numbers are contended.
  - The 7-day `/external/operations` read (used by the dashboard and `statsctl observe`) blocks the event loop 1.8–2.0 s per call, and 3.0–3.6 s at 10x. RSS goes from 130 MB to 1.3 GB. The time splits into 0.4 s select, 0.55 s JSON.parse of every frame and about 1 s of rollup. At Stuff's expected 30k frames the read still takes 520–580 ms.
  - Maintenance missed its gate in every run. With production sync at 1x, p50 was 73 ms and p99 1.49 s. CPU-only (sync off) at 10x, p50 was 72.5 ms and p99 365 ms; a 250-event eviction pass costs about 70 ms of CPU.
  - The application summary passes on server time (28–48 ms). Clients see it stall behind aggregate reads and disk waits.
  - Defect: `evictIntervalFrames` compares the table column `payload_bytes` in its `HAVING` clause instead of the sum, so the 96 MiB frame cap is never enforced below 50,000 rows.
  - The full drain of the copy took 29 min 16 s and wrote about 127 GB.
  - The fix lane (`fix/sig1-aggregate-read`) targets these gates: no loop block above 250 ms at the caps, maintenance CPU p99 at most 50 ms, and a byte-cap regression test.
  - Fix lane result: the read takes its frames from `observe_frame_digests` and yields once between reading and evaluating, the byte cap compares the sum, and eviction candidates come from an index. On the same 49,998-frame store the operations response is byte-identical (SHA-256 prefix `2c6ac1a7a34c12ee`). The call costs 0.19 s of CPU at host load 1–20 and 0.39–0.43 s at load 25–50, against 3.8–4.0 s before, and RSS stays at 243 MB against 1.23 GB. The yield halves the longest block but does not bound it: the 250 ms loop gate holds on a quiet host (longest loop delay 161 ms at load 1–20) and not under load (267 ms at load 25–50, where a run without reads already showed 212–239 ms). Maintenance CPU p99 was 29.8 ms at load 25–50 with `synchronous=OFF` and 10.0 ms at load 1–20 with fsync. Each frame now costs two more rows written on insert and on delete (its digest row and its eviction-index entry). The first open after upgrade backfills the table (about 16 s for 50k frames at load 50).
- **SIG-2 trace index (2026-12-20): qualified and merged** ([#109](https://github.com/joshuarli/stats/pull/109), `4d2cb10`). The index builds in 83–265 ms on the `stats` store and in about 1.6 s on an undrained 2.17M-event `stuff` store. `readTrace` drops from 87–105 ms to about 0.1 ms. Traced ingest batches cost about 11 µs per event more, with no change for untraced ones. It deploys with the next receiver release. Still to verify there: downstream services honor the propagated root sampling decision when their local policies differ.
- **Second production deploy (2026-12-20, 23:00 UTC):** release `stats-node-5ca0b420ddce` (artifact `1bf79c9daae0`) carries SIG-2's trace index and the [#110](https://github.com/joshuarli/stats/pull/110) fixes: frame digests for the aggregate read, the eviction index and the enforced byte cap.
  - **Interruption:** no drain was needed. The receiver was down 26 s, from the 23:00:15 stop through the `cp -a` backup to `/var/lib/stats-node/pre-sig2` and the 21 s deploy.
  - **Health:** the controller check reports the release healthy, and `b55d8838237c` stays as rollback. The marker was recorded, iac selects the release (iac `4d82471`), and ingest resumed at once: 14,751 `registry.request` events in the trailing hour, none failed.
  - **Backups:** the superseded `pre-drain` backup was removed, leaving 7.0 GB free in the guest.
  - **Rollback:** before activating `b55d8838237c`, drop the digest triggers and table as described in the rollback paragraph below.
  - **Next:** Stuff's producer v0.3.0 adoption ([stuff #491](https://github.com/laputa-systems/stuff/pull/491)) needs a Stuff production deploy from main. That deploy is still blocked by the recorded ingress-header hazard: the Stuff guest accepts only `X-OO-Ingress`, main sends `X-Stuff-Ingress`, and Stuff's owner-gated B1 rollout resolves it.
- **After Stuff sends frames:** check producer coverage against Stuff's roster of three instances (two readers and the publisher). A lifetime that never reports is invisible to the receiver's per-lifetime checks, so this check ran in the qualification ([evidence](#stuff-producer-030-adoption-measured-2026-12-21)). *Receiver side on branch `feat/producer-coverage`, not deployed:* see [producer coverage](#producer-coverage-2026-12-23). Also measure raw-event volume against about 28,000 a week, frame count and bytes, SQLite writes, receiver CPU and producer overhead. Show that changing the detail rate leaves the frame-derived counts and latency unchanged.
- **Worker isolates:** Stuff's Worker build sends no interval frames until isolate lifetime and delivery semantics are qualified separately.
- **Stats' own telemetry on producer 0.3.0 (2026-12-21, deployed 04:01 UTC in `stats-node-96c7a7e6fd73`; measure it against this forecast):** the receiver's producer sends interval frames and keeps 2% of successful detail for its repetitive operations ([policy](platform-observability.md)); failures and operator requests keep detail. The 24 h read of `statsctl observe application --service stats` held 5,348 events (`installation.request` 2,497; `http.get.hosts` 1,400; `http.response.body` 1,192; `cleanup.retention` 141; 22 from operator requests). Replaying that population through the producer with a fake clock stored 91 events a day (2% of the sampled operations plus the 22 kept), 98.3% fewer: 1% gives 52, 5% gives 203. Frames add 1,440 a day, one for each minute with work, about 780 B each. Net rows fall from 5,348 to about 1,530 a day (-71%) and wire bytes from 2.38 MB to 1.16 MB (-51%); a week of frames is about 10,000 against the 50,000 cap. The 24 h window includes hours before 1B was deployed: the last hour held 164 events (72 `http.get.hosts`), so steady state is lower and the frame cost is the larger part of what remains. Ingest stays unobserved by the self-observation budget; counting it in frames without rows is a separate owner decision.
  - **Measured, first hour after the deploy (2026-12-21 04:42–05:41 UTC, `statsctl observe application --service stats --window 1h --json`):** the producer stored 59 interval frames from one lifetime, a complete series with no gaps, and no detail events. The frames covered 68 operations with no failures: 58 `http.get.hosts`, 5 `installation.request` and 5 `cleanup.retention`. Before the deploy the last measured hour held 164 stored events (72 `http.get.hosts`), so stored rows fell from 164 to 59 (−64%) in that pair. The operation mix differs between the two hours, so this is not a controlled comparison. At 2% sampling, 68 successful operations are expected to keep about one detail event; none were kept. Wire bytes and a 24 h read are still open.

A rollback to the previous release opens the migrated store, but it enforces neither the cap nor the floor, so a replay of a removed event is counted again. Only events removed by the cap are exposed: the previous receiver already rejects an event older than seven days, so a service that never reached 50,000 rows or 96 MiB of payload cannot double count. Prefer rolling forward. If a rollback is unavoidable, treat the counts of any service that reached the cap as unproven from the rollback until seven days later.

The frame digests add a second rollback step. Their table and both triggers persist in the store, so the previous release keeps writing digests, and it does not list the table as derived: its snapshots and backups include `observe_frame_digests`, which a fresh object of the previous release rejects ("export tables do not match"). The current release accepts such an export, ignores the digest rows and derives them again from the imported frames. `make stats-rollback` ([operations](operations.md#rolling-back-the-receiver)) does this for a target that predates digests: it stops the receiver, runs this against every observation store and then `iac rollback`. By hand, stop the receiver and run this against every observation store before activating the previous release, so the previous release never sees the table:

```sql
DROP TRIGGER IF EXISTS observe_frame_digest_insert;
DROP TRIGGER IF EXISTS observe_frame_digest_delete;
DROP TABLE IF EXISTS observe_frame_digests;
```

The previous release then neither writes nor exports digests. Rolling forward again rebuilds the table from the stored frames at the first open, and the same rebuild runs if the table or either trigger is missing. The previous release reads the stored frames directly, so its aggregate read is unaffected.

### Agent workflows and healthy telemetry (SIG-3/4)

Prefer a small `statsctl init` instruction command and one reusable
`stats` agent skill to a code-generating wizard. Reuse existing
`statsctl service inspect`, `check`, `observe`, `services usage` and
`verify` rather than duplicate them. Add narrowly scoped doctor/health,
investigate, usage or local commands only where an existing composition is
insufficient. Local verification should use the existing offline stack and
in-memory/captured fixtures. A health report must distinguish measured healthy,
unhealthy, unavailable and not applicable; report query window, deployed
release and exact missing evidence. Check delivery, freshness, route/operation
coverage, duplicates, cardinality, issue capture, source maps, sampling,
privacy, and whether required monitors can actually notify. Never treat
absence of events as absence of faults. Compare expected job schedules with
actual completions; keep long-lived streams and routine cancellations separate
from ordinary latency.

The skill's primary loop: identify a failure or regression, read relevant
issue/trace/host/rollout evidence, locate the owning revision, reproduce
locally, implement and test, deploy through the existing authorized workflow,
then run `statsctl verify` with the established policy and coverage gates.
Keep data reads scoped and bounded; no automatic mutations, deployment,
credential changes or issue resolution on a diagnostic command.

#### SIG-3 production investigation: Stuff's registry outage (2026-12-21)

This was the skill's first real incident, read-only against production `stats-node-5ca0b420ddce` between 00:00 and 00:05 UTC on 2026-12-21. Reads: `statsctl services`; `services usage --window 1h|24h|7d`; `service check`, `service deployments` and `service inspect` for every service; `check hosts`; `observe application --service stuff --window 7d|24h`; and on the tailnet origin, `/api/observe/stuff/external/telemetry/summary` for exact windows of at most two hours around each incident and for each day of the week. Also `/api/observe/stats/external/telemetry/summary` for the same minutes, `/api/observe/stuff/issues`, its one issue and 20 of that issue's occurrences, all with `--json` or as JSON. Stuff's own account of each incident is in its TODO (STUF-228, STUF-229) and roadmap (STUF-194). Every read returned 200 or the documented exit code.

| Incident, as Stuff recorded it | What Stats holds | Visible in Stats |
| --- | --- | --- |
| 2026-12-19 20:16 to 00:10 UTC. After the host reboot, stuff-store lost a boot race with dockerd (stuff #480), and every hostname answered 500 (Cloudflare 1101) | No `stuff` event 20:13–20:15 (the reboot). Stats' own events skip 20:15, 20:16 and 20:24, so Stats rebooted too. Then 235 consecutive minutes with failures: 118,862 failed of 128,591 events. Each full hour 21:00–00:00 had 90–94% of `registry.request` failed, and the first minute 30 of 32. Mean duration was 3.7–4.9 s, against 18–30 ms on other hours, with a maximum of 10.5 s. At 00:10, 27 of 170 failed, and from 00:11 there were none. The week's only other failures are 2 on 12-15 | Yes, at minute resolution from the first minute. Nothing read it or raised an alert for 3 h 54 min |
| 2026-12-20, about 04:08 to 04:24. The Workers Free quota ran out and every registry answered 1027 | No failures. `stuff` events fell from hundreds a minute to a flat 53–56 at 03:47 and returned at 04:24, the minute fail-open was set. That fits a quota exhausted at 03:47, 21 minutes before Stuff's estimate. This is an inference: Stats has no edge signal | Only as a drop in traffic |
| 2026-12-20 15:58, for 13 minutes. ctrs took SIGTERM, which stopped the tunnel, the Stats edge and DNS, and the registries answered 530 | No `stuff` event 15:59–16:10 and no failures. Stats' own events have no gap, so the receiver was up and Stuff's events were lost on the way to it | Only as a 12-minute hole, which looks the same as an idle or dead producer |

What the evidence fails to show:

- **The issue misstates the outage.** There is one open group: `Error` on `registry.request`, with no error code, stack frame, HTTP status, message or trace id. It reports 20,000 occurrences, first seen at 23:23:11. That is the occurrence cap, and its oldest rows were evicted. Trusting it would put the onset 3 h 7 min late and count about a sixth of the failures (STA-156).
- **Raw events are gone.** `recent` is empty for the outage hours, because the 50,000-event cap holds about two hours of Stuff traffic. Per-event fields for the outage cannot be recovered, including `stuff.native.runtime`'s `errors_5xx`. Only rollups (counts and durations) remain, and they stay readable until 12-26 and 12-27.- **No health history.** Stats keeps only each service's latest probe, so whether `stuff`'s health URL failed during any of the three incidents cannot be established. `service check --service stuff` reads ok today (STA-157). Stuff's reader readiness answered 200 while the store was down. Its fix, stuff `bd137581`, is not in the deployed release `db5c4ad01313`.
- **No boot in the timeline.** Host frames carry a boot identity, but no statsctl read surfaces it, so the 20:13 reboot shows only as missing minutes.
- **The release join points at the wrong place.** The issue's `firstVersion` and `lastVersion` are both `native-db5c4ad01313`, which joins to Stuff's only marker (2026-11-30). The join works, but that release had served 19 days without an outage. The cause was the boot order of a host unit, `guest-store.openrc`, which no marker records. The skill's bisect between a marker and the one before it had no earlier marker and nothing to find. The skill now sends the agent to look for a boot, restart or edge change when the release served cleanly before the onset.
- **The CLI cannot bound a past incident.** `observe application` covers only a trailing window and returns no buckets, so locating the onset took a `curl` with exact bounds. `observe issues` exits 2 on a Node origin.
- **The outage was read while it ran.** The Stuff qualification above read a production copy taken at 22:27 on 12-19 and described "the 131-minute outage" as past. At that point it was 2 h 11 min into an outage that lasted another 1 h 43 min. The same note's "duration of about 20 s" does not match the rollups: outage failures took at most 10.5 s, and the 20 s events are the two failures of 12-15.

SIG-4 input, the gaps this outage exposed:

1. **Exact issue counters.** Keep the count and the first and last seen of each issue independent of occurrence retention. Done in #117, deployed 2026-12-22; issues that existed before the upgrade keep lower-bound counts. Acceptance: an outage past 20,000 occurrences reports the rollup count and onset.
2. **Failure modes, not one bucket.** Grouping needs a producer error code. A failure that arrives without one should be flagged by diagnostics, not grouped as `Error`. Stuff's v0.2.0 events carry no code, so Stuff should send codes for store unreachable, upstream timeout and upstream status with v0.3.0 ([stuff #491](https://github.com/laputa-systems/stuff/pull/491)). Protected failure summaries should keep per-code counts in the rollups, so the cause outlives raw events.
3. **An ongoing-incident state.** A read, and a `service check` exit, should say that an operation's failure share is far above its baseline now, since when and for how long. That would have found this outage in its first minutes. Delivering it to a person remains STA-130 and SIG-5, and needs a destination the owner names. *Deployed 2026-12-22 in `stats-node-2ca6601147fb`:* `GET /api/observe/NAME/external/incident` and `service check` report the state, onset, duration, baseline and sample sizes ([rule and limits](integration.md#9-deployment-to-observation-correlation)). Over a fixture shaped like this outage the incident is reported after its third whole minute with onset 20:16, and clears 5 minutes after the last failure. The observer can record the transitions with `--incident-services`, without delivery; IaC passes `stuff,stats` (iac `d6b3a32`), the two services watched so far that send interval frames. On first read both were `ok`, in 2 to 4 ms on a copy of production data. Services without interval frames read `unknown` when quiet, which changes no condition. *Incident semantics follow-up on branch `fix/incident-semantics`, not deployed:* cancellations are reported beside failures and excluded from the failure share (denominator: completed events), a sudden cancellation rise reads `cancelling` without being an incident, `service check` prints when incidents were not checked and exits 5 for an unproven `unknown` operation, and an optional per-service `expectedProducers` suppresses silence while at least that many lifetimes report.
4. **Incident timeline correlation.** One bounded read should join markers, host boots, producer lifetime starts (v0.3.0 frames), probe transitions and delivery gaps for a window, so that "release unchanged, failures began at a reboot" is a result Stats states. This needs probe history (STA-157) and a host-boot read.
5. **Silence versus failure.** Report per-lifetime heartbeat gaps against the expected rate, so that a 12-minute hole or a drop to a floor of 55 a minute reads as a delivery or edge gap, not idleness. An edge failure (1027, 530) never reaches the producer. Stuff's external probe (STUF-228) is the only signal for those, and it must not depend on the edge it watches. *Partly done in the same branch:* a producer with interval frames that sends none for 7 minutes, without a final frame or a replacement, reads as `silent`, apart from `idle` and `stopped`. A drop to a lower but steady rate is not reported, and a service without frames cannot read as silent.
6. **Exact past windows in statsctl.** `observe application --from/--to`, with buckets. Done in #118 with 7 days of probe transitions, deployed 2026-12-22.

#### Producer coverage (2026-12-23)

On branch `feat/producer-coverage`, not deployed. `verify --service` and `service check` answer `insufficient-coverage` (exit 5) when fewer producers reported than expected, with the expected, reported and missing producers and the window as JSON ([contract](integration.md#producer-coverage)). A failure or regression that the reporting producers saw still wins (exit 7). `verify release` reports the same per side from the policy's `requiredSources`; its verdict and reason codes are unchanged, because recorded decisions and receipts store them.

- **Expectation:** the existing `expectedProducers` count, else the previous window, else the last 24 hours' lifetimes. No schema or stored format changed. Producer IDs are random per lifetime and carry no instance name, so existing data cannot show an instance that has never reported; only the declared count can.
- **Behavior changes:** a frame service with no declared count that runs fewer producers after a deployment than before now gets `insufficient-coverage`. The observer no longer resolves an incident when the service turns `silent`.
- **Still to do, by an operator:** on 2026-12-23 neither `stuff` nor `stats` declared a count. After the deploy, run `statsctl service update --service stuff --expected-producers 3`, and 1 for `stats`. Deploy the observer with the receiver.
- **Not covered:** a service whose producers send no interval frames reads `unknown` and is judged as before.

#### Stuff producer 0.3.0 adoption: measured (2026-12-21)

Read-only measurement against production `stats-node-5ca0b420ddce` (unchanged since 2026-12-20 23:00; the self-frames change in #112 is not deployed, so the receiver-side change is Stuff's alone). Stuff `native-68e5ae93bcec` (producer 0.3.0: native interval frames, 1% `registry.request` success sampling, failures first 5 a minute per operation and code then 1 in 100, `stuff.native.runtime` every 5 minutes) deployed 00:41:45 UTC, marker 00:44:49. Before is the full-detail 0.2 producer. Windows: **B1h** 23:05–00:05 and **A1h** 01:45–02:45 (same receiver release, the only fair pair for CPU and I/O); **B2h** 22:30–00:30 (minus the 23:00–23:05 receiver deploy and the 00:10–00:13 tunnel outage for per-minute means) and **A2h** 00:45–02:45. Sources: the exact-window application reads (`/api/observe/stuff/external/operations`, `.../telemetry/summary`, `.../external`), the host agent's per-minute cgroup series (`/api/v1/hosts/HOST/services?fromMs&toMs`) and raw host history for eth0 and `vda`, plus read-only guest samples of the receiver cgroup every 5 minutes from 01:20 to 02:45. Other services' ingest was constant across the windows (discover and discover-preview 122 and 120 events an hour before and after), and Stuff was about 97% of all stored application events before.

| Measure (per minute unless stated) | Before | After | Change |
| --- | --- | --- | --- |
| Stuff stored events, B1h to A1h | 230.0 | 4.1 | -98.2% |
| Stuff stored events, B2h to A2h (120 min totals 32,792 and 596) | 273 | 4.97 | -98.2% |
| Exact `registry.request` from frames, A2h (A1h) | not available | 436.7 (349.9) | stored share of exact: 524 of 52,405 (1.00%); A1h 210 of 20,995 (1.00%) |
| Frames received, A2h | 0 | 1.81 (217 frames, 142,432 B, mean 656 B) | about 20 B/s |
| Failures, stored and exact | 0 | 0 | the failure rule was not exercised: no failure occurred in any measured window |
| Receiver service CPU, mean (p95), B1h to A1h | 8.23 (15.4) millicores | 4.02 (6.95) | -51% |
| Receiver service CPU, B2h to A2h | 8.95 | 4.47 | -50% |
| Receiver cgroup writes, B1h to A1h | 200 KB/s | 42 KB/s | -79%; guest sample cgroup `io.stat` 41.5 KB/s, 2.3 write ops/s over 01:20–02:45 |
| Guest `vda` writes, B1h to A1h | 267 KB/s, 23.8 writes/s | 56 KB/s, 6.3 writes/s | -79% and -74% |
| Guest eth0 receive, B1h to A1h | 9.01 KB/s, 16.2 packets/s | 1.43 KB/s, 4.8 packets/s | -84% and -70% |
| Guest eth0 transmit | 3.05 KB/s | 0.85 KB/s | -72% (A2h 1.97 includes this investigation's reads) |

Same clock hours on earlier days (older receiver release, so context only): 12-20 00:45–02:45 stored 340 events a minute, CPU 11.5 millicores, writes 442 KB/s, eth0 receive 8.85 KB/s; 12-19 00:45–02:45 stored 273 a minute. A2h's exact 437 requests a minute is at least that traffic, so the fall is not lower load.

- **Writes are the win; CPU is small.** The saved 158 KB/s is about 13.6 GB a day of guest writes, or about 42 KB for each stored event removed (WAL commits with `synchronous=FULL`, indexes and rollups). The CPU saving is 4 millicores. Within the before period a per-minute regression of receiver CPU on Stuff events a minute has slope 0.0069 millicores per event a minute with R² 0.20 (n=87), which explains about 1.9 of the 4.2 millicores seen; the rest is coincident but not isolated. Treat the CPU split as unproven.
- **File sizes show nothing.** `stats.sqlite` stayed 525,205,504 B and the Stuff observe store 3,432,316,928 B through the whole sample; the WAL stayed 0.75–1.07 MB. Growth is capped by retention, so only write counters measure the change.
- **Rows by table are not measured.** The receiver holds its databases with `locking_mode=EXCLUSIVE`, the guest has no `sqlite3`, and a copy would add the I/O being measured. From counts: event rows 230 to 4.1 a minute, frame rows 0 to 1.81, and each frame adds two digest and eviction-index rows (#110), so about 230 rows become about 9.5, -96%.
- **Network attribution is inferred, not logged.** The guest counter covers every inbound request, and the receiver does not log ingest sizes. Stuff's payload accounts for only part: 230 events a minute at 385 B is 1.5 KB/s, and 0.05 KB/s after (4.1 events at 434 B plus frames). The rest of the 7.6 KB/s fall is probably per-request overhead, since the 0.2 producer sent many small batches. No other source changed, so I attribute the fall to Stuff, but this is an estimate.
- **Forecast against measurement.** Forecast: about 28,000 raw events a week from 2.17 million. Stored in the 7 days to 2026-12-21 00:40: 2,355,684 (2,326,642 `registry.request`, 118,864 of them failed in the 12-19 outage). Measured sampling is 1.00% of exact requests. Scaling A2h to the week's mean traffic gives about 27,000 sampled requests plus 6,048 runtime events (3 instances, every 5 minutes), about 33,000 a week (-98.6%); the 28,000 forecast falls out if the 0.2 baseline is taken as complete. It is not: see the next point. This is a projection from 2 hours at 1.6 times the weekly mean traffic, not a week of data.
- **The 0.2 baseline was lossy.** The old producers dropped events in their own queue. Reader 8090 dropped 1,627 of 8,309 recorded (19.6%) between 00:00 and 00:16, 24.4% over its lifetime; the publisher 41.7% and reader 8092 12.3%. After adoption the exact count drops nothing; one event was dropped (`eventsDropped` 1 of 54,374 recorded on reader 8090). Stored-event savings therefore understate the true request volume before.

**Three-instance coverage (A2h: status `complete`, no gaps, 3 lifetimes).** Producer ids map to instances through the `instance` field of `stuff.native.runtime` events:

| Producer | Instance | Started | Frames, A2h (sequences) | Recorded (lifetime) |
| --- | --- | --- | --- | --- |
| `d84090dd` | native-reader-8090 | 00:41:34 | 120 (5..124), contiguous | 54,374; 52,405 requests in A2h, 98.96% sampled out |
| `f6ae4413` | native-publisher-8094 | 00:41:59 | 49 (2..50), contiguous | 25; runtime events only |
| `c51eaa96` | native-reader-8092 | 00:46:39 | 48 (1..48), contiguous | 24; runtime events only |

All three report from one start each, no restart and no final frame yet (none has shut down). Reader 8090 serves all registry traffic; the publisher and reader 8092 recorded no `registry.request` in A2h, so they are covered but carry no Stuff request detail. Reader 8092 started 5 minutes after the others, which fits a rolling deploy.

**"No final frame after sequence 1".** A producer rolls a frame when it records something, and an idle interval is sent as one long empty frame only when the next record arrives or the 5-minute runtime event fires (received 45–49 s after its end). Between records the receiver has no frame for the tail of the window, and `evaluateFrameSide` reports `producer ID has no final frame after sequence N at TIME` when the last frame ends before the window does (`evaluateFrameSide` in `frames.ts`). A producer that has just started shows N=1 (reader 8092 at 00:46:39: sequence 1 covered 00:46:39–00:47:00, and sequence 2 did not exist until the runtime event). It is a read-timing effect, not a lost frame: A2h and A1h read after 02:52 are complete. A window's end therefore needs at least 5 minutes of settle time, which the 1-hour verify rule already gives.

**Root sampling propagation: not exercised, and not satisfied by the producers.**

- Stuff passes no trace. `recordOperation` and `recordSample` build no `trace`, nothing in `crates/stuff-worker` reads or writes `traceparent`, and 0 of 2,995 retained events (00:30–01:19) and 0 of 5,000 in the last hour carry one. Without a trace id the producer keeps every 100th success per process (a counter), so the reader and publisher decide independently. In the production trace read (`/api/observe/stuff/traces`) there are none. Nothing forwards context across the reader to publisher hop either, and the publisher recorded no request operation in the window, so there is no pair to inspect in production.
- No service sends trace context into Stuff or Stuff into another. Across all eight services in the last hour only `stats` carries traces (90 of 90 events, 3 with a parent), all its own, and `/api/observe/stats/traces/ID` returns them as one whole trace with `missingParent` false.
- Offline with the vendored Stuff producer (200,000 requests, a root and a child producer, fake sink): as deployed (no trace) 2,000 and 2,000 kept, 0 traces whole; trace passed with equal 1% policies, 1,963 of 1,963 whole; child at 5% keeps 10,038 against 1,991 and only 19.8% of kept traces are whole (8,047 child spans have no kept root, which the receiver reports as missing a parent); child at 0.1% keeps 196, 1,759 roots have no child. Exact counts were 200,000 on both sides in every case. The keep decision is a hash of the trace id against the local rate, so same id plus same rate agrees, but a downstream policy that differs does not inherit the root's decision. The open item from #109, "downstream services honor the propagated root sampling decision when their local policies differ", is therefore false today. Follow-up: carry the root's keep decision (the W3C `sampled` flag) in the producer API, and have Stuff's reader parse or create `traceparent`, forward it to the publisher and pass `trace`.

**Sampling-independent verification.** `statsctl verify --service stuff --deployment latest` with a scratch copy of `bench/policies/service-example.json` (metric `application.duration`, operation `registry.request`) returned `insufficient-data` (exit 5) at 02:53. The side is on the frame path: after-window application evidence comes from frames (exact counts), not from the 1% events, so a sampling-rate change cannot move it. It is unavailable for two reasons, one not in the producers:

1. The before side is legacy and incomplete: `gaps-observed`, because of the 0.2 queue drops above. It cannot be repaired.
2. The after side fails with `producer d84090dd... starts at sequence 9 without sequence 1`. This looks like a verifier defect. `service-compare.ts:492` gives both sides `readFromMs` = before start minus 5 minutes, and `frames.ts:308` tests the first selected frame, which for a window that begins after the producer started is the baseline frame (here sequence 9). A deployment whose producers start at the deploy can then never pass a frame verify unless the window starts inside the first frame. The check should look at the lifetime's first retained frame, not the first selected one. By code reading only; I did not reproduce it offline.

So the verify path cannot yet certify the 0.3.0 release by exact counts. The exact-window `/operations` read does (A2h and A1h `complete`; A2h mean 16.3 ms from exact sums against 16.2 ms from the 1% sample).

Anomaly for Stuff, not explained: `stuff.native.runtime` CPU rose after the deploy at the same request rate (reader 8090 857 to 1,518 ms a minute at about 550 requests a minute; reader 8092 88 to 385 ms at 120). The release changed more than the producer and the event changed from 1-minute to 5-minute with renamed maxima fields, so I do not attribute it to the producer. It is worth a paired read from the Stuff host's own CPU history.

Commands (scratch under `.work/tmp/adoption`, read-only, `STATS_URL=https://stats.17166969.xyz`; `FROM` and `TO` epoch ms):

```sh
curl -fsS "$STATS_URL/api/observe/stuff/external/operations?from=FROM&to=TO"
curl -fsS "$STATS_URL/api/observe/stuff/external/telemetry/summary?from=FROM&to=TO"
curl -fsS "$STATS_URL/api/observe/stuff/external?from=FROM&to=TO&limit=5000"
curl -fsS "$STATS_URL/api/v1/hosts/HOST/services?fromMs=FROM&toMs=TO"
curl -fsS "$STATS_URL/api/v1/hosts/HOST/history?from=FROM&to=TO&kinds=summary,disks,nets,filesystems,block&volume=1"
statsctl verify --service stuff --deployment latest --policy .work/tmp/adoption/stuff-verify-policy.json --json
```

Guest samples came from one read-only `sh -s` over the guest's `/sys/fs/cgroup/openrc.stats-node.main` (`cpu.stat`, `io.stat`, `memory.current`), `/proc/PID/io`, `/proc/net/dev`, `/proc/diskstats` and `stat` on the database files.

What this does not prove: a week of steady state, any failure-path behavior (no failures occurred), query responsiveness, producer overhead on the Stuff host, a CPU split between Stuff and other load, or the per-table rows written.

### Budgets and proof

Reuse existing FF-2 deterministic self-observation count gates and the existing
STA-128/W4 overhead targets as design budgets, **not** as authorization to
re-run its consumed trials or reopen P6–P9. For a new bounded measurement, use
the smallest representative fixture and the existing harness; record baseline,
workload, hardware, paired measurements and uncertainty. No duplicate
benchmark campaign.

| Measure | Initial goal / gate |
| --- | --- |
| Routine polling raw detail | At least 95% reduction versus refreshed baseline for the selected repetitive operation; exact aggregate counts preserved and no increase in unexplained drops |
| CPU and application latency overhead | Aim below 3% CPU and 5% latency against disabled instrumentation on representative paired workloads; inconclusive if noise exceeds the target |
| Event visibility | p95 at most 5 s in a healthy local/qualified deployment, or explain existing batching/runtime limits and obtain an explicit budget revision |
| Resource/storage | Explicit bounded queues, raw rows/bytes, aggregate series and retention; actual steady-state bytes/rows and CPU compared with FF-2 and workload baseline |
| Reliability | No telemetry-caused application failures or recursive observation; collector-down and shutdown tests preserve application behavior |
| Correctness | Sampling-independent counts match fixture oracle; no double counting; missing data visible; old/new producer compatibility and release-policy gates pass |
| Privacy and identity | Synthetic secrets absent from serialized payloads, logs and storage; stable service/release identity for all instrumented core operations |
| Notifications | Required notification paths tested end to end once authorized; never label deferred delivery operational |

Use `make fixtures`, `make agent-test`, producer tests, `make cloudflare-test`,
`make dashboard-test` and `make check` as appropriate to changed surfaces;
record skipped suites and platform blockers. On musl, do not claim Workers or
browser gates passed when their binaries cannot execute. No production
promotion before the existing applicable release gates. Report measured
improvement and any remaining uncertainty after each deployment.

### Later, only with a concrete consumer

For custom metrics, start with counters, gauges and bounded distributions;
prefer existing operation `work` fields and rollups where sufficient. For logs,
favor typed, bounded diagnostic events linked by trace/release, allowlisted
fields and explicit severity; no arbitrary payload forwarding or full-text
warehouse. For alerting, use the existing observer/outbox and an owner-approved
destination; propose an independent dead-man check outside Threadripper, but
do not provision it without approval. For cost accounting, expose measured
resource units and separately versioned price assumptions (not invented
charges). For profiles, reuse local profiling first and require a specific
unanswered CPU question. Update the historical non-goals in [Observe](observe.md)
only when the corresponding gated slice is accepted. Stop adding features
when the operational question is answered.

## Campaign: Fewer and faster

### Goal and state

Owner-authorized 2026-12-17: a bounded simplification investigation. Reduce the work Stats performs and the machinery it keeps, without changing what it observes or guarantees. FF-0 (baseline and ranked candidates) is done; FF-1 has landed candidates 1 to 5 and 7 in [Ranked candidates](#ranked-candidates), one commit each, with results in [FF-1 results](#ff-1-results). FF-2 is enforced for the per-unit caps by `cloudflare/test/node/self-observation-budget.test.ts` ([FF-2 results](#ff-2-results)); the day ceilings stay text. Candidate 6 is closed without landing (see [Conclusions](#conclusions)); candidate 8 landed (`5b62ea9`); candidates 9 and 10 are open.

Areas: architecture, ingestion, storage, dashboard, agents, observability and development. Reuse the runtime metrics in `cloudflare/src/node/runtime.ts`, the [frontend efficiency record](frontend-efficiency.md) and this roadmap's simplification evidence.

### Preserve

Sampling fidelity, acknowledged telemetry, history, gap semantics, authentication and recovery. The [invariants](../AGENTS.md#invariants) and existing gates stay binding.

### Method

- Measure architectural complexity (components, execution paths, independently kept state, dependencies, lines) and computational cost (operations, subprocesses, round trips, parses, bytes, CPU, memory, wall time) separately. Do not combine them into one score.
- For each area, follow a real operation end to end and count the work it performs before timing it. Reuse existing metrics and records (`runtime.ts` metrics, frontend efficiency measurements, bench results); do not build new measurement machinery to start.
- Rank deletion candidates by measured benefit and regression risk. Land the high-confidence reductions first, one attributable commit each, with the narrowest check that proves the preserved contract and the before/after measurement in the commit body. Report capability cuts separately; they need owner authorization.
- Eliminate before accelerating: remove an unnecessary operation, state, dependency or path before optimizing what remains.
- File XSH deficiencies met on the way in laputa-systems/xsh rather than working around them silently.
- Stop when the remaining candidates do not pay for their risk. Record the ranked table and its conclusions here; the evidence lives in the commits.
- This does not reopen the paused speculative performance work.

### Slices

| ID | Slice | Acceptance |
| --- | --- | --- |
| FF-0 | Baseline every area: operations per ingest frame, rows and bytes written, queries per dashboard view, agent CPU and bytes per sample, process and dependency counts, development-loop time. Establish a self-observation cost budget: what Stats spends observing itself, measured from `runtime.ts` metrics. | The ranked candidate table below, with both measures per candidate |
| FF-1 | High-confidence reductions, in ranked order | Per candidate: the affected suite (`make cloudflare-test`, `make agent-test`, `make dashboard-test` or `make fixtures`) passes and the measurement shows the reduction |
| FF-2 | Self-observation stays within its budget | A check or recorded measurement that fails when self-observation exceeds the budget |

### Ranked candidates

FF-0 measured at base `68dccef` on 2026-12-17. Counts are exact and repeatable. Times are indicative: the host (Alpine/musl, 32 CPUs) carried a load average of 17 to 21 throughout, so no timing here is a gate value. Production reads used only existing read-only `statsctl` commands. A row marked *derived* multiplies a measured unit cost by a measured production rate; *inferred* marks a fact read from behavior rather than a record.

**Not measurable on this host.** `workerd` and Chromium are glibc binaries and this host is musl (`spawn workerd ENOENT`). So the 38 Workers-runtime test files, the 16 Playwright files, `make dev`, `make dashboard-bench`, the full `pnpm --dir cloudflare build` (its Cloudflare Vite plugin starts `workerd`) and the Node parity tests did not run, and the `test/node` suites that need a built Node artifact were timed only where they run without one. Dashboard requests per view, dashboard bytes and the dev loop therefore come from [frontend efficiency](frontend-efficiency.md) and `docs/dev-loop/`, labelled recorded. A glibc Linux or macOS host makes them measurable. Production runtime series were unreadable too: `statsctl native series` fails with `body_too_large` at 24h (the CLI caps a response at 1,048,576 bytes) and with `contract: invalid native series` at 1h and 6h, so production database sizes and runtime metrics are not in this baseline. The unit costs below come from scratch scripts that this lane could not commit (it may write only this file). The execution-count part is now committed as `cloudflare/bench/sql-executions.ts` (`bf0a1d4`). The harness wraps `DatabaseSync.prototype.prepare` to count prepares and executions per SQL text, then drives `openNodeInstallation` behind `createStatsServer` with `encodeFrame` frames (500 after 100 warm-up) and `/api/v1/hosts` reads over loopback. FF-1's first slice commits it as the FF-2 budget check.

#### Baseline

| Area | Measure | Value | Reproduce |
| --- | --- | --- | --- |
| Ingestion | One host frame (two `linux-normal` samples, 497 B on the wire): SQLite work | 18.05 prepares; 58.17 executions = 18.05 statements + 36.11 `SELECT total_changes()` + 4 `BEGIN IMMEDIATE`/`COMMIT`; 2 transactions; 5.01 rows changed; 0 self-observation events | scratch harness `FF0_ROOT=$PWD node --experimental-strip-types .work/tmp/ff0/measure.ts` |
| Ingestion | CPU per frame, core path | p50 1.750, 1.786 and 1.801 ms in three runs; p90 about 2.9 ms; 5.69 ms per frame through the HTTP listener with the client in the same process | `node --experimental-strip-types cloudflare/bench/ingest-cpu.ts`; the listener figure from the harness |
| Storage | Bytes per frame | wire 497 B; stored payload 5,289 B (two 1,685 B sample payloads plus one 1,919 B minute rollup rewritten per frame, 10.6 times the wire); main file grows 9,380 B | scratch harness (`dbstat` after shutdown) |
| Storage | Runtime sampler tick, every 10 s | 34 families; 1,650 B row; 8.14 executions (4.08 are `total_changes`); 2.05 prepares; 1 transaction; 1 row inserted, plus 1 expired row deleted per tick (the delete is inferred from `store-core.ts:51` once rows are a day old); 390 us CPU; 8,640 rows kept, about 14.3 MB | scratch harness, 200 ticks |
| Dashboard | Server work per read | `/api/v1/hosts`: 26 executions (about 20 of them self-observation), 3 events, 5 rows written, 165 B body; history 1h and 24h, all kinds: 35 executions, 4 events, 6 rows, 127 to 174 kB; `/api/v1/runtime`: 3 executions, 0 events. Application events add 0.85 ms CPU to a read: 2.06 to 2.17 ms off, 2.90 to 3.04 ms on | scratch harness; `readcpu.ts` for CPU |
| Dashboard | API requests per view, cold / warm (recorded) | fleet 9/8 (a live tick is 1 + one history request per host); host 3/2; projects 10/9; project 11/10; project with sections open 15/14; services and service 3/2. Initial JavaScript, gzip: fleet 81,081 B; host 122,119 B; projects 98,268 B; project 139,434 B; services 88,559 B | [frontend efficiency](frontend-efficiency.md#request-and-byte-reductions-f3); `make dashboard-bench` on a glibc host |
| Dashboard | Production use of the views | 0 history requests in 24 h; the API reads in the event record are dominated by 1,419 `/api/v1/hosts` polls (one per 61 s) | `statsctl observe application --service stats --window 24h --json` |
| Agents | One sample | median collection 1.46 to 1.67 ms over five runs; CPU 1.5 ms (0.2 user, 1.3 system); about 182 syscalls (47 read, 30 open, 26 close, 26 `fcntl`, 15 `mmap`/`munmap`, 20 `stat` of which 18 fail with ENOENT on virtual interfaces); RSS 0.92 to 1.16 MB; binary 3.0 MB | `stats --bench 40 100`; `strace -f -c stats --bench 20 100` |
| Agents | Build and test | cold `cargo build --release --locked` 45.4 s wall; `cargo test --all-targets --locked` 22.05 s, 112 tests, exit 0; 139 locked crates (root workspace 124) | `make agent-build`; `make agent-test` |
| Observability | Production service cost | `stats` mean 0.0128 cores over 24 h (about 1,107 CPU-s/day), peak 0.0576, 1.78 GB; 4 hosts registered, 3 reporting. An idle local process (sampler and schedulers, no traffic, 120 s after a 20 s settle) uses 201 CPU-s/day against 25 for bare Node, so about 800 CPU-s/day in production is not reproduced locally | `statsctl services usage --window 24h --json`; `idle.ts` and `idle0.ts` |
| Observability | Self-observation events in production | 6,160 per day: `installation.request` 3,046; `http.response.body` 1,485; `http.get.hosts` 1,419; `cleanup.retention` 144; others 66. The hosts polls account for 4,257 events (69%), each poll producing three | `statsctl observe application --service stats --window 24h --json` |
| Observability | Observer cycle | one Node process per cycle running `statsctl check hosts`: bundle 0.27 s CPU (0.22 user, 0.05 system), 0.25 s wall, about 81 MB RSS; source form 0.96 s CPU; bare Node 0.05 s. At 1,440 cycles a day (cadence inferred from the 1,419 polls) 389 CPU-s/day on the observer host, derived | `make build-statsctl`, then `/usr/bin/time node dist/statsctl.mjs check hosts --hosts HOSTS --json` |
| Architecture | Paths | 67 Make targets, 8 of them aliases or retired stubs; 4 IaC deploy environments (stats, agent-KEY, observer, recovery) plus one unreachable Docker script; 32 `statsctl` commands: 12 orange-only (exit 2 `unsupported_on_target` on the production Node origin), 19 on both, 1 Node-only | `Makefile`; `cloudflare/src/cli/registry.ts:46,54` |
| Architecture | Lines | Node adapter `cloudflare/src/node` 1,288 in 14 files; Cloudflare adapters `src/cloudflare` 1,018, `src/observe/cloudflare` 588, `observe-worker` 36, `cloudflare/local` 1,505; `deploy/orange` 7,853 in 62 files; `deploy/native` 367; `deploy/node` 281; `deploy/observer` 713; `packages/*` 2,534; `agent/src` 6,147; `cloudflare/test` 49,092 in 608 files; `docs` 8,993 | `git ls-files PATH \| xargs cat \| wc -l` |
| Architecture | Dependencies | 183 locked pnpm snapshots, 54 (29.5%) only for the Cloudflare toolchain (`workerd` for each platform at about 160 MB, `miniflare`, `wrangler`, `vitest` and its plugins, `sharp`); `node_modules/.pnpm` 1.2 GB; `deploy/orange` has its own lock of 16; frozen install 1.7 s (warm store) | `pnpm install --frozen-lockfile`; closure by `lock.mjs` over `pnpm-lock.yaml` |
| Development | Gates that run here | typecheck (4 projects) 2.48 s; `make lint` 1.6 s; `make fixtures` 0.6 s; binary 217 tests 2.6 s; ingest 11 tests 4.3 s; deployments 77 tests 0.9 s; cost 62 tests 2.3 s; metrics 19 tests 3.5 s; all exit 0. Slowest runnable files: `test/observe/store.test.ts` 45.7 s (35 tests), `test/observe/cli.test.ts` 20.8 s (8), `test/node/health-contract.test.ts` 9.1 s (10), `test/node/runtime.test.ts` 5.8 s (4, one test 5.5 s). 191 test files discovered, 170 selected, 21 opt-in | `node cloudflare/scripts/run-tests.mjs --list`; `--file test/binary` and the like |
| Development | CI and dev loop (recorded) | CI `test` job 275 to 332 s (Tests step 188 to 212 s) and `dashboard` job 153 to 229 s across the runs inspected; the `Install the OpenOrange runtime` step costs 16 to 31 s and the legacy baseline checkout, tools and build 12 to 17 s in each; `make dev` runs 2 processes at about 397 MiB RSS | `gh run view RUN --repo joshuarli/stats --json jobs`; [dev-loop comparison](dev-loop/comparison.json) |

#### Self-observation cost budget

What Stats spends observing itself, at a production-equivalent workload (3 reporting hosts at 2 frames a minute = 8,640 frames a day, 6,160 events a day, 8,640 sampler ticks a day; every figure derived from the unit costs above): about 27,500 rows, 19.2 MB of logical bytes and 111,000 SQLite executions a day. The ingest it serves is 43,300 rows, 45.7 MB and 502,600 executions. Self-observation is 39% of rows, 30% of bytes and 18% of executions. Its CPU is small (the sampler 3.4 CPU-s/day, event handling on the 1,419 polls about 1.2 CPU-s/day, against about 1,107 for the service). Its binding costs are rows written, bytes and executions, plus the observer's process per cycle (389 CPU-s/day on its own host). Across everything, 372,000 of 614,000 daily executions are `total_changes` meter reads (61%), of which about 60,000 come from observing (sampler 35,300, events 24,600).

Proposed budget, enforced by FF-2 as a deterministic count check over fixtures. Caps are per unit of work, not ratios to ingest: a ratio would punish removing primary work and reward adding it.

| Unit | Cap | Today |
| --- | --- | --- |
| Host ingest frame | 0 self-observation events, rows or executions | 0 (`excluded()`, `src/node/application.ts:32`) |
| 10 s runtime tick | at most 1 transaction, 2 rows changed, 3 executions (FF-2 tightened it from 5 to the measured steady state), 2,000 B payload | 1 transaction, 1 row, 3 executions, 1,653 B (at FF-2; FF-0 measured 8.14 executions, 1,650 B) |
| API read (`/api/v1/hosts`) | at most 1 event, 3 rows written, 1 observe transaction; a failed or cancelled read 2 events (SIG-1B tightened it from 3 events and 5 rows) | 1 event, 3 rows, 1 observe transaction (at SIG-1B; FF-2 measured 3 events, 5 rows). The row counts are each statement's own changes and exclude rows made by triggers: 4 for each stored event since SIG-1A (projection, two rollups, retention), 3 before |
| Observer cycle | 0 spawned processes | 1 |
| Production-equivalent day | at most 30,000 rows, 20 MB logical, 120,000 executions | about 27,500 rows, 19.2 MB, 111,000 executions |

The day ceilings hold today's rows and bytes. The execution ceiling leaves headroom for the sampler and event write volume to stay as they are while candidates 1 and 2 land; FF-2 tightens it to the measured value afterwards. Lowering rows or bytes below this changes what Stats observes (sampler cadence, duplicate request events) and is listed under capability cuts.

#### Candidates

Ranked by measured benefit for the lowest regression risk. Complexity is what stops existing; cost is the measured work removed; the two are never combined. Test commands are `node cloudflare/scripts/run-tests.mjs --file test/PATH`; the `test/node` and `test/observe` files need a glibc host because they build with `workerd`.

| Rank | Candidate | Area | Complexity (what stops existing) | Cost (work removed) | Regression risk | Consumers and evidence | Confidence | Acceptance check |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | Stop reading `SELECT total_changes()` around every statement in the Node SQL adapter; keep `sql_rows_written` values and per-scope attribution identical | storage, ingestion | 2 executions per statement and the code around them (`sql.ts:14,17-19,66-88`); no path or dependency | ingest frame 58.17 to 22.06 executions (-36.11, -62%); tick 8.14 to 4.06; API read -12; about 372,000 of 614,000 executions a day (derived); core CPU p50 1.871 to 1.725 ms (-7.8%, stub experiment of 5 interleaved runs, not landed) | low to medium: observe-store triggers (`src/observe/application/schema.ts:35-37`, `rollups.ts:23-24`) change rows beyond the statement's own `changes`, and each `NodeSql` scope must keep its own count while operations interleave across awaits | `cloudflare/src/node/sql.ts`; `cloudflare/src/operations.ts:40,46-48` (consumers: summary `rows`, `meteredWritesBy`); `test/node/accounting.test.ts` (retention must not read the meter) | high for the count; medium for equivalence | harness: 22.06 executions per frame; `test/node/accounting.test.ts`, `self-observation.test.ts`, `runtime.test.ts` pass; `sql_rows_written` for `cleanup.retention` and an ingest frame equal before and after |
| 2 | Delete expired runtime samples hourly, not on every 10 s tick | observability, storage | 1 statement of 3 per tick (`src/metrics/store-core.ts:51`) | 8,616 of 8,640 statements a day; 25,848 executions with the meter present, 8,616 after candidate 1 (derived) | low: readers filter by window and cap at 8,640 rows; disk holds up to an hour more than 24 h | `src/metrics/store-core.ts:47-56`; `src/node/runtime.ts`; `test/node/runtime.test.ts:57` (keeps one day, newest 8,640) | high | runtime test passes; harness shows one delete per hour; `statsctl native series` output unchanged in shape |
| 3 | Delete the retired Docker deploy path: [retired Node deploy script](https://github.com/joshuarli/stats/blob/7e97c291c0212a4933dfd7d24377823f551fa139/deploy/node/deploy.sh), `Dockerfile`, `test/scripts/node-replacement.test.ts`, the `node-deploy` stub and the `docs/operations.md` sections that describe it | architecture, development | 1 deployment procedure, 3 files (70 + 27 + 33 lines), 1 Make target; `stats-node.openrc` and `restore-registrations.mjs` stay | no runtime work; one fewer procedure documented | low: `Makefile:220-221` already exits 1; the only readers are `docs/operations.md:595-611,719-720` and `node-replacement.test.ts:8` | a search for the retired Node deploy script | high | a search for the retired Node deploy script finds nothing outside history; `test/scripts` and `make lint` pass; `make -n stats-deploy` unchanged |
| 4 | Collapse alias and stub Make targets: `worker-deploy`, `native-deploy`, `native-deploy-check`, `cloudflare-check`, `dev-local`, `deploy-threadripper`, `observe-deploy` | development | 7 of 67 targets; their `.PHONY` names | no runtime work | low to medium: `make deploy` calls `worker-deploy` (`Makefile:149`); operator habit | `Makefile:22,115-132,174,188`; `docs/operations.md:50,75,173,271,552-554`; `docs/testing.md:14`; `docs/development.md:27` | high | `make -n deploy check` resolves; `rg 'make (worker-deploy\|native-deploy\|dev-local\|cloudflare-check)' docs` empty |
| 5 | Run the observer's host check in-process, not as a `statsctl check hosts` child per cycle | observability | 1 process boundary per cycle; the observer's need to ship the `statsctl` bundle | -1,440 spawns a day (cadence inferred); -389 CPU-s/day and about 81 MB transient RSS per cycle on the observer host (derived), equal to 35% of the service's own CPU; the request to Stats is unchanged | medium: the observer is the independent failure detector and must keep its verdicts and evidence lines | `deploy/observer/observer.mjs:62-70,247`; [historical check commands](https://github.com/joshuarli/stats/blob/8a99aa45c0a22b6f03467e86c80cc465c491da06/cloudflare/src/cli/commands/check.ts); `deploy/observer/observer.test.mts` | medium | observer tests pass; evidence for a fresh and a stale host is identical; zero spawns per cycle |
| 6 | Reuse prepared statements per connection in the Node adapter | ingestion, storage | 18 prepares per frame; adds one per-connection cache (state +1) | -156,000 prepares a day (derived); core CPU p50 1.871 to 1.228 ms (-34%) and 1.151 ms with candidate 1 (stub experiment, 5 interleaved runs, not landed); about 5.5 CPU-s/day of 1,107 (derived) | medium: `iterate()` re-entry, statement lifetime at close, schema change | `cloudflare/src/node/sql.ts:68,77,86`; `cloudflare/bench/ingest-cpu.ts` | medium | node and ingest tests pass; harness shows 0 prepares per frame after warm-up; `ingest-cpu.ts` p50 falls |
| 7 | Read the host once and use one transaction per ingest frame, instead of two reads and a read-only `BEGIN IMMEDIATE` | ingestion | 1 transaction and 1 statement per frame | -4 of 22 executions per frame after candidate 1 (-5 of 58 before); 34,600 executions a day (derived) | medium: revoke and rate-limit checks must still precede any write | `src/core/installation/installation.ts:545-596` | medium | `test/ingest` and `test/node/accounting.test.ts` pass; harness shows one `hosts` read per frame |
| 8 | Build only the assets the native release ships, without the Cloudflare Vite plugin | architecture, development | the plugin's Worker build and its `workerd` start on the production release path | not measured: the full build cannot run here; a client-only build takes 1.33 s (1.68 s wall) | medium: asset layout and the served-docs plugin | `deploy/native/deploy.sh:23`; `cloudflare/vite.config.ts:7` | low | on a glibc host: asset tree identical to the current build and release build time before and after |
| 9 | Classify agent network interfaces once, not with a `stat` of `/sys/class/net/IF/device` per interface per sample | agents | 1 syscall per interface per sample | 18 failing `stat` of 182 syscalls per sample (10%) on this host; production hosts not measured | low to medium: interface hot-plug | `agent/src/linux.rs:137`; `strace` above | low | `make agent-test` passes; `strace -c` shows fewer `stat` calls on a production-shaped host |
| 10 | Remove the 12 of 15 registered services that reported nothing in the last hour, including 5 retired `oo-*` services | observability, state | 12 service registrations and their tokens | not measured: whether they carry probes is not visible read-only | live mutation (`statsctl service token revoke`); owner decision, not a lane | `statsctl services usage --window 1h --json` | low | owner authorization first; then only reporting services are listed |

Candidates 1, 2 and 7 together take the production-equivalent day from about 614,000 to about 199,000 SQLite executions (-68%; derived: 614,000 - 372,000 meter - 8,616 delete - 34,600 read). Candidate 1 alone reaches 242,000. In CPU the gain is small: candidates 1 and 6 together are about 7 of the service's 1,107 CPU-s/day. FF-1 should also account for the roughly 800 CPU-s/day that an idle local process does not explain; that needs profiling on the guest, which read-only access cannot do.

#### FF-1 results

Measured on 2026-12-17 (candidates 4 and 7 and FF-2 on 2026-12-18) at the commits named, by `node --experimental-strip-types cloudflare/bench/sql-executions.ts` (deterministic: in-memory database, fixed clock, 200 fixture frames; its `digest` is a sha256 over every operation summary) and the FF-0 harness. The bench is the check FF-2 reuses for the ingest unit.

| Candidate | Commit | Measured result | Equivalence and checks |
| --- | --- | --- | --- |
| 1. Stop reading `total_changes()` around every statement | `822a091` | ingest frame 58.17 to 22.06 executions (bench: 58 to 22, 0 meter reads, 18 prepares unchanged); 10 s tick 8.14 to 4.13 before candidate 2; `/api/v1/hosts` read 26 to 12; 24 h host history 35 to 15; `/api/v1/runtime` 3 to 1 | `sql_rows_written` identical: ingest frames write 5 or 6 rows and the three `cleanup.retention` alarms 447, 111 and 4 rows before and after; the sha256 over all 223 operation summaries is unchanged. `test/node/sql-meter.test.ts` compares three interleaved scopes with an independent meter, with no triggers, triggers at open and triggers created through the adapter; it fails when trigger detection or schema invalidation is removed |
| 2. Delete expired runtime samples hourly | `7e97c29` | tick 4.13 to 3.135 executions (3 steady: `BEGIN`, insert, `COMMIT`), 1 prepare, 1 row; 8,616 of 8,640 daily deletes gone | one delete on the first sample after open, then one per hour of sample time. The table can hold 9,000 rows, so `nativeSeries` now reads `ORDER BY at_ms DESC LIMIT 8640` and reverses: with the old ascending read, the 7d and 30d windows would have dropped the newest hour. Windows and the cap are unchanged; `test/node/runtime.test.ts` covers 26.5 hours of samples and fails against the old writer and the ascending reader |
| 3. Delete the retired Docker deploy path | `40fda3a` | 207 lines, 3 files, 1 Make target and one documented procedure removed; no runtime work | a search for the retired Node deploy script is empty outside this roadmap; `make -n stats-deploy` and `make -n deploy` are identical to the base; `stats-node.openrc` and `restore-registrations.mjs` stay. `docs/dev-loop/inventory.json` is a dated record and keeps listing the deleted test |
| 4. Collapse alias and stub Make targets | `b1b4dae` | 7 Make targets and their `.PHONY` names gone (`worker-deploy`, `native-deploy`, `native-deploy-check`, `cloudflare-check`, `dev-local`, `deploy-threadripper`, `observe-deploy`); the Makefile is 12 lines shorter; no runtime work | `make deploy` now calls `stats-deploy`, the recipe `worker-deploy` ran. `make -n deploy`, `make -n check` and `make -n stats-deploy` resolve and each removed name fails with "No rule to make target". `rg` for the seven names finds only this roadmap, dated records and unrelated `worker-deploy.log` file names. `make lint` passes |
| 5. Run the observer's host check in-process | `8c081fb` | per cycle 0.237 CPU-s (0.201 user, 0.036 sys) and 80.9 MB peak RSS in a child (20 runs of the built bundle), to 1.9 ms CPU in the observer's own process (300 cycles, loopback fixture); once per observer start 107 ms CPU to import the bundle; resident +13.6 MB (66.3 to 79.9 MB), heap flat at 12 MB over 3,000 cycles. At 1,440 cycles a day about 341 to 3 CPU-s/day (derived). Indicative: load average 17 on 32 CPUs, and the old child also paid a TLS handshake per cycle that the in-process fetch can reuse | `statsctl.mjs` is imported from the directory of `--statsctl`; `statsctl.ts` exports `main` and runs the CLI only as the entry script, so the release tree (`observer.mjs`, `statsctl.mjs`, `statsctl`, `stuff-content.json`, `REVISION`) and IaC's arguments are unchanged. Fresh, stale and missing, revoked and ambiguous, malformed, non-JSON and HTTP 500 fixtures gave identical `hosts` evidence records (timestamps aside) from the old spawn observer and the new one. `deploy/observer/observer.test.mts` (14 tests) compares fresh, stale, revoked and malformed results with the CLI process's envelope and exit code, fails if `spawn`, `exec`, `execFile`, `fork` or their sync forms are called, and checks that a hang (abort and `ok: false` at the timeout), more than 64 KiB of output, unreadable output, a non-zero exit, a throw and a missing bundle are all not ok. A hang is bounded by an abort plus a race, since a loaded module cannot be killed; the 60 s limit is unchanged. `make lint` and `pnpm run typecheck` pass |
| 7. Read the host once and take one transaction per ingest frame | `ca2928e` | ingest frame 22 to 19 executions (statements 18 to 17, transaction control 4 to 2, prepares 18 to 17); reads of the host row per frame 2 to 1. Measured saving is 3, not the 4 estimated: the second host read, `BEGIN` and `COMMIT` (derived: 25,900 executions a day, so the production-equivalent day above is about 207,500, not 199,000) | `sql_rows_written` identical (5 or 6 per frame; `cleanup.retention` 447, 111, 4). The sha256 over all 223 operation summaries with the statement counts left out is `6708df31...d350` before and after; with them it changes because each frame runs one statement fewer. Nothing yields between the authorizing read and the transaction, so the in-transaction re-read always saw the same row. Unknown host, wrong token and revoked host still answer 401 before the rate-limit check, and 429 still comes before any write, neither takes a transaction. `test/node/ingest-admission.test.ts` pins one transaction for an admitted frame and none for 401 and 429, with no rows written by either; it fails against the previous code (2 transactions). `test/ingest`, `test/node` (except the two workerd files), `test/deployments` and `test/binary` pass: 408 of 410 |
| 8. Build only the assets the native release ships | `5b62ea9` | `make stats-deploy` builds with `pnpm --dir cloudflare build:native` (the `assets` and `node` build targets) and no longer starts the Cloudflare Vite plugin or `workerd`, so it runs on the musl Threadripper host: the assets build takes 0.7 s in Vite (1.9 s wall for both targets) | built from `5ca0b420ddce` (the release in production) with the new path on the musl host and compared with `/opt/stats-node/current` read-only: 49 of 49 files, byte counts and modes match; 48 are sha256-identical and `REVISION` differs only because the scratch checkout's HEAD is the commit that carries this change. The previous path was not run for comparison: it needs a glibc host. `cloudflare/test/scripts/native-assets.test.ts` and `deploy/native/deploy.test.mts` guard the new path |

Residual and limits. The observer keeps the loaded bundle resident (about 14 MB) for its life, and its Stats request now reuses a keep-alive connection like its health check; the observer suite ran on Node 26.14.0 here, the host runs 26.13.1. Statements on a table with triggers (every `observe_*` event insert, about 3 per API read) still read the meter around the statement, because a trigger changes rows beyond the statement's own count. The adapter takes its trigger set from the schema when it opens and again after any trigger or `ALTER` it runs, so a trigger created through another handle after open is not seen; production creates them through the adapter or before open. The workerd-backed files (`test/node/parity.test.ts`, `http-parity.test.ts`, `test/observe/budget.test.ts`, and for candidate 7 the Worker's `test/ingest.test.ts`) and the `test/cli` files that need a built artifact could not run on this musl host and are left to CI; the disposable glibc container could not be used because the worktree's `node_modules` carries musl bindings and a glibc install needs network.

Prerequisite finding, not a reduction: `statsctl native series` must read production at 24 h before the budget can be checked there; FF-2 below checks it over fixtures only.

#### FF-2 results

`cloudflare/test/node/self-observation-budget.test.ts` (`1387ff4`) opens a Node installation behind the HTTP server and fails when a unit of work exceeds its cap. It counts events, statements and transactions, never time, so a run is exact and repeats; the SQLite counter is `cloudflare/bench/sql-count.ts`, shared with `bench/sql-executions.ts`, whose output is byte-identical to before the factoring. Counts are attributed to each database file, so observation stores (`*.observe/`) are told from the metrics store and the installation database.

| Unit | Cap enforced | Measured |
| --- | --- | --- |
| Host ingest frame | 0 events, 0 rows, 0 executions in any observation store | 0, 0, 0 |
| 10 s runtime tick | 1 transaction, 2 rows, 3 executions, 2,000 B | 1, 1, 3, 1,653 B |
| `GET /api/v1/hosts` | 3 events, 5 rows, 1 observe transaction | 3, 5, 1 (9 observation executions, not capped) |

The tick cap is 3 executions, tighter than the proposed 5, because 5 would admit two regressions. Rows are the statements' own changed rows, the unit the budget was derived in; rows that triggers change on the observe tables are not in it (`total_changes()` for the same read is 14). The test fails when a cap is broken: observing ingest again fails `ingest frame 0`; reading `total_changes()` around every statement again fails `tick executions 5`. The observer cycle's 0 spawned processes is enforced by `deploy/observer/observer.test.mts` (candidate 5), which no Make target runs yet: run it with `node --experimental-strip-types --test deploy/observer/observer.test.mts`. Not enforced: the production-equivalent day ceilings, which have no deterministic fixture and stay text.

#### Capability cuts (owner authorization required; not reductions)

| Cut | What stops existing | Measured size | Consumers |
| --- | --- | --- | --- |
| OpenOrange and Rivet remnants | `deploy/orange` (62 files, 7,853 lines, its own lock of 16 packages), 4 `orange-*` Make targets, `packages/platform-bridge`, `docs/openorange.md` (743 lines) and the Lisa recovery record (806) | the CI `Install the OpenOrange runtime` step, 16 to 31 s in every `test` job (about 6 to 9% of 275 to 332 s); 12 of 32 `statsctl` commands are orange-only and exit 2 on production | `cloudflare/test/scripts/orange-deploy.test.ts`, `recovery-*.test.ts`, `cloudflare/scripts/bench-platform-runtime.mjs`, `.github/workflows/ci.yml:76` |
| Cloudflare adapter and Worker toolchain (kept by [Decision 2](#campaign-simplification-and-self-optimization); this is a report only) | `src/cloudflare`, `src/observe/cloudflare`, `observe-worker`, `cloudflare/local`, the Cloudflare project and cost features, 38 Workers-runtime test files, the legacy baseline build in CI | 54 of 183 locked packages; `workerd` at about 160 MB per platform copy; 12 to 17 s per CI `test` job; Cloudflare-only dashboard chunks 96.3 kB raw (44.8 + 13.5 + 38), never requested on Node where projects are `[]` | the portable application boundary; `make cloudflare-test` |
| Self-observation fidelity | the 10 s sampler cadence (30 s would save 5,760 rows a day, 60 s 7,200; derived); the `installation.request` and `http.response.body` events that duplicate each `http.*` event (4,531 of 6,160 events a day) | as stated | request explorer, traces, issues and `native series` |

#### Conclusions

FF-0 is done. The ingest path is cheap (about 1.8 ms and 5 rows per frame) and is not observed. The waste is the adapter's bookkeeping (62% of ingest SQLite executions are the row-count meter) and the observation of the observer's own polling (69% of events, plus a process per cycle). FF-1 landed candidates 1 to 5 and 7 (the day goes from about 614,000 to about 207,500 SQLite executions, derived, and the observer host loses a process per cycle) and FF-2 checks the per-unit caps. Candidate 6 is closed without landing: it is acceleration that adds a per-connection statement cache for about 5.5 of 1,107 CPU-s/day (0.5%, derived), which does not pay for its re-entry and lifetime risk; reopen it only if ingest CPU becomes a measured bottleneck. Candidates 8, 9 and 10 need a glibc host, a production-shaped agent host or an owner decision before they can be ranked on measurement. No XSH deficiency was met.

## Campaign: Threadripper consolidation

Stats now terminates tailnet HTTPS on Threadripper and forwards locally to the
existing Node and SQLite guest. IaC owns the Cloudflare record, ingress,
producer routing and guest SSH placement. Lisa remains a monitored host.

The December 3 cutover preserved the guest and its SQLite state. Before
cutover, the exclusive SQLite writer stopped for a cold copy and the same
release returned healthy 19 seconds after the backup began. The off-host
archive `stats-threadripper-20261203.q6lqtP/snapshot.tar.gz` passed SHA-256
verification and SQLite checks on all seven databases. The temporary guest copy
was removed after off-host verification. A sandboxed Node process opened a
disposable extraction and served the host roster, service inventory and
pre-cutover host history.

IaC deployed `0e8ef0ad19b0`, rolled back to `6b59676ee407`, then deployed
`0e8ef0ad19b0` again. The receipts are in IaC's ownership inventory. Public and
Tailscale DNS converged on Threadripper. Lisa's shared Caddy removed the
Stats site with a graceful reload and kept its start time. Its former tunnel
and producer proxy are disabled and removed from active configuration.

Discover preview, Discover production and agentctl now use the write-only
HTTPS listener on the canonical Stats hostname. Lisa needs only a scoped
container egress rule for its own producers. Their existing credentials,
application releases and data directories were kept. A preview deployment
marker was accepted on the scoped listener.

Five HTTP 200 responses per endpoint gave these workstation medians in
milliseconds. The measurements came from separate windows under changing load.

| Request | Lisa ingress | Threadripper ingress |
| --- | ---: | ---: |
| `/health` | 125 | 131 |
| `/api/v1/hosts` | 102 | 89 |
| `/api/v1/services` | 120 | 72 |

The two former dedicated Lisa supervisor cgroups used 4.9 MiB in the
baseline sample. The three Threadripper supervisor cgroups used 14.4 MiB
and held six processes after restart. The separate Caddy and identity
container PIDs used 32.8 MiB and 16.6 MiB RSS. Lisa's shared Caddy and
identity processes still serve unrelated routes. The IaC rollback took
8.3 seconds and the repeat deployment took 7.1 seconds with a cached build.

A full Threadripper reboot needs a window for its other workloads. The guest
receiver and ingress services have separate restart checks and production boot
entries. The registered `tim` host was offline before DNS cutover. Its
last Tailscale sighting was 17:01 UTC and SSH timed out during verification.
The owner accepted the cutover with `tim` offline.

## Campaign: Native Stats

### Goal and state

Run production Stats on the existing Node backend (node:http, node:sqlite),
portable cores, Rust agents and dashboard, with no OpenOrange or Rivet. The
canonical origin, tailnet trust boundary, ingest and service credentials and
host registrations are preserved; telemetry history may restart from an
explicit reset marker. Stats must then observe the Stuff migration (Stuff
roadmap campaign NM) and one bounded improvement cycle. Failed fixtures,
consumed attempt budgets and STA-128 remain evidence.

### Baseline (2026-11-26, read-only)

| Fact | Observed |
| --- | --- |
| Route | Lisa Caddy `stats.17166969.xyz` (tailnet only, identity sidecar, `Stats-Gateway-Secret`) → `127.0.0.1:18489` → `stats-live-tunnel` → Threadripper `127.0.0.1:49177` → guest `127.0.0.1:8080`; direct ingest/markers via `stats-direct-proxy` |
| Guest | `stats-recovery-vm` (`~/.local/share/stats-live-recovery/20261118`, 8 vCPU, 4 GiB, `cpu.weight 10000`, `memory.min 5G`); root filesystem 91% used (2.2 GiB free) |
| Processes | `native-stats` (`orange serve` + two runners, 13 respawns recorded), rivet-engine container (≈4 cores busy continuously, the STA-135 spin), `stats-infra-collector` |
| Observer | Threadripper `stats-observer` (Node 26.13.1 musl), 60 s probes of Stats health, synthetic ingest and registry status codes |
| Host | Threadripper load ≈20; the Stats VM's qemu is the largest CPU consumer (≈415%) |

### Stages

| Stage | What | Acceptance | Recovery | Status |
| --- | --- | --- | --- | --- |
| NS1 | Node parity: gateway auth adapter, operation sink, HTTP capture and browser journeys, runtime/SQLite observations, SQLite WAL/FULL policy, bounded shutdown, loaded identity | `pnpm --dir cloudflare run typecheck lint test:node test:observe test:node-e2e test:metrics` | n/a | Done (merge `0d9d04b3`) |
| NS2 | Guest packaging and isolated candidate | Candidate `stats-node.candidate` on `127.0.0.1:8180`: health, gateway 401 without secret, registration restore rehearsal | Old unit untouched | Done |
| NS3 | Cutover | 04:56:54–04:57:18 UTC; synthetic ingest all seven steps pass; lisa, threadripper and sentry resumed; ten restarts 0.66–1.03 s to ready with exact readback; `statsctl` targets `node` at the canonical origin (`5b26fc4e`) | None since 2026-11-26 15:53 UTC: the OpenOrange units, Engine container and data were deleted | Done |
| NS4 | Run one controlled improvement and remove OpenOrange/Rivet from the guest | Native series reader accepted on release attribution, correctness and rollback. Paired CPU results were inconclusive, not a speedup. The owner waived the 24-hour native soak. | None for OpenOrange/Rivet: removed at 15:53 UTC on 2026-11-26 by owner decision before the 24 h window ended | Accepted |

The [candidate rehearsal](https://github.com/joshuarli/stats/commit/902bcdfc085543a4c2d61c0bb02e9ccb726dc2f6)
verified exact release and process identity, gateway authentication and host
registration after rolling back to `2d848e680d70`. The
[deployed reader and paired request receipt](https://github.com/joshuarli/stats/commit/c89653eff527a35af2e3337a540290dab2d3ecb3)
records attributed samples from `6b59676ee407`. Startup and request CPU
differences on arm64 macOS were within the observed spread. The dashboard view
and a comparison using the stored series remain open in STA-145.

Before the cutover the OpenOrange deployment answered `/health` but returned
503 for `/api/v1/hosts`, `/api/v1/admin/objects` and the service list, and
Lisa's ingress logged about 60 Stats 5xx every ten minutes; inside the guest
the Rivet Engine container used about four cores continuously (STA-135). Stuff's
application events had also been lost since 2026-11-24: its endpoint named the
old Lisa container address. They now go to the canonical origin.

The independent observer on Threadripper records the effect: from 03:00 to
04:56 UTC synthetic ingest failed 18 of 18 rounds and host freshness 89 of 89
while health stayed 200; after the cutover ingest passed 10 of 10 and hosts 52
of 53, the one miss at 05:00:12 inside the deliberate ten-restart check. Stuff
content probes over the same span (04:05–05:50, 10,948 probes on public and
direct paths) recorded no failure. Production cannot yet demonstrate a browser
journey: the journey fires from the project overview and native Stats has no
projects configured; the receiver is covered by `test/node` and
`test/node-e2e`. The observation-overhead gate (STA-128's protocol) assumes the
Engine runtime and has not been run against the native backend; it remains
open.

Post-cutover quality pass (2026-11-26, after an independent review of
`d62a0708..master`):

- **Removed:** the `synthetic-check` host and the `statsctl check ingest`
  command (`d6de8886`). Real-host freshness from `check hosts` replaces both.
  The deploy-verification safety check now reads a `check hosts` document.
  The observe store dropped its `synthetic` column in one forward migration.
- **Health checks:** mandatory and strict (`69a86f5f`, contract in
  [integration](integration.md#4-health-semantics)):
  - Registration requires a health URL.
  - Probes run every 60 s with a 2 s timeout. Only a 200 with a valid body
    counts as up.
  - The latest result is persisted and shown in the services list, CLI and
    dashboard.
  - Stats' own `/health` follows the contract.
  - stats, stuff and tansu probe `ok`. agentctl and discover-wine are `down`
    (`invalid body`: parked apps that still answer in the old format), and
    nine rows are `missing`.
- **Security fixes:**
  - Plaintext registration input shredded on the guest;
    `restore-registrations.mjs` now takes verifiers only (`4cd581a0`).
  - `STATS_AUTH` is now required (`f3e250d6`).
- **Observer fixes:**
  - It no longer stalls silently when evidence space runs out, and rotated
    files are pruned (12 kept, about 14 days).
  - Large artifacts are probed every 5 minutes instead of every 15 s.
- **Backup:** the Node logical backup covers the installation only
  (`fc59fad9`). Node observation stores never implemented export or
  maintenance, so `backup fence` created empty stores and then failed.
- **Hosts and memory:** `m1-max` re-registered from its own verifier.
  `synthetic-check` purged. The guest has 2 GiB with free page reporting:
  host residency fell from about 4.1 GiB to about 640 MiB (`e41da366`).
- **Diagnostics:** `request_failed` records now carry the method, the path
  and the cause (`1d18d6e6`). Two earlier processes that logged it shut down
  slowly once; the cause is unknown until it recurs with the new detail.
Follow-ups are tracked in [work/tickets](../work/tickets).

## Campaign: Simplification and self-optimization

### Goal and state

Make Stats, OpenOrange and Rivet straightforward to change, diagnose and recover. S0 is complete. Reevaluate S1 and S5 against the Node topology before resuming. The ticket backlog is [work/tickets](../work/tickets).

### Outcome

Make Stats, OpenOrange and Rivet straightforward to change, diagnose and recover.
Stats must supply enough trustworthy evidence to identify a dominant cost or
failure, test one change, qualify the exact resulting deployment, and establish
whether the improvement survives operation. Preserve the option to run Stats on
real Cloudflare through the existing portable cores and Cloudflare adapters.

Success means fewer independently managed deployment paths and configuration
facts, reliable behavior under contention, faster iteration, and demonstrated
improvements. Collecting more metrics or completing more infrastructure work is
useful only when it advances those outcomes.

This is the active implementation sequence for that outcome. The
[infrastructure release campaign](roadmap.md#campaign-infrastructure-release) remains the evidence
record for completed releases and the owner of its established release contracts.
The [performance campaign](roadmap.md#campaign-performance) retains its thresholds,
protected fixtures, failed attempts and unresolved acceptance. This document
does not mark their open work complete or reset their consumed attempt budgets.

### Decisions

1. **Keep the current OpenOrange/Rivet deployment while reducing its operating
   surface.** Begin with the supported Threadripper standby writer. A move back
   to Lisa is a separate fenced transfer with its own evidence.
2. **Keep the portable application boundary.** `InstallationCore`, observation
   and metric cores, SQL/clock/scheduler ports, HTTP contracts and producer
   protocols remain the basis of portability. Keep the two Workers and existing
   actor ownership unless measurements justify a particular boundary change.
3. **Converge on the existing Stuff rollout transaction.** Extend its adapters
   and manifests to cover app, runtime and collector releases. Reuse its lease,
   journal, receipt verifier and watchdog. Physical capture must participate in
   the same mutation ownership.
4. **Separate release admissibility from demonstrated improvement.** A safe
   release can be unchanged. An optimization needs a declared objective,
   trustworthy comparison and an improvement beyond the noise floor.
5. **Keep the accepted observer placement.** The observer, controller and
   watchdog run on Threadripper's host outside the candidate VM. Whole-host
   shared fate is accepted; outbound alert delivery remains deferred. Neither a
   new observer host nor an alert destination blocks this campaign.
6. **Keep runtime ownership in Stuff.** Downstream OpenOrange/Rivet source,
   patches, reproducible builds, host definitions and rollout adapters belong
   in `laputa-systems/stuff/deploy/openorange/`. Stats owns telemetry semantics,
   queries, workloads and evaluation. Preserve upstream attribution and the
   owner's private-maintenance policy; do not open upstream issues or PRs.

Do not add another monitoring database, orchestrator, provider abstraction,
query language or release controller. The existing Node/SQLite adapter is a
useful diagnostic and parity reference. Promoting it to the production backend,
replacing Rivet, merging all actors, and removing the VM/container boundary are
separate architectural decisions, justified only by measured benefit and
durability/recovery proof. They are not prerequisites for this campaign.

### What the current evidence actually establishes

| Finding | Evidence at the review baseline | Consequence |
| --- | --- | --- |
| Full runtime identity, bound receipts, two owned OpenOrange patches and unattended recovery exist | [INF qualification record](openorange.md#runtime-release-record-2026-11-20) | Extend these mechanisms; preserve their negative controls. |
| Standby app deployment has a separate activation/rollback implementation | [standby-deploy.sh](openorange.md#deploying-to-the-standby-writer) reads selection before the lease, checks public health after releasing it, and obtains a new lease for unconditional rollback | A failed deployment can restore its old selection after another deployment has taken ownership. This is a source-level race, not an attributed incident cause. |
| The supported standby Engine has manually maintained configuration | [standby incident record](openorange.md#standby-incident-2026-11-21) records an untracked Engine definition and manually applied limits | Reproduction and recovery currently depend on facts outside the checkout. |
| The fast profile is deliberately small | [promotion profile](../deploy/orange/qualification/profiles/promotion.json): 60-second warmup, 600-second measurement, 10 requests/second, 25% relative resource tolerances | Retain its useful functional checks; add representative and failure-specific qualification. Do not label a pass as a performance win. |
| Metric history has a different recovery contract | [metric store](../cloudflare/src/metrics/store-core.ts) retains 24 hours; [logical backup](../cloudflare/src/cli/commands/backup.ts) covers Installation and observations | Freeze optimization evidence independently of metric retention; explicitly define metrics recovery before claiming all-state portability. |
| Observation overhead is still unqualified | [STA-128](../work/tickets/STA-128.json), [resumption](roadmap.md#campaign-performance) | Preserve the <3% CPU and <5% latency targets and the failed-study record. The 38.8% insertion-batching component win does not close this gate. |

The November 18 clocksource/HPET incident has a separate recorded mechanism.
Do not use it to claim the November 21 spin is explained. Native deployment also
reproduced a depot/registration failure, as recorded in [native Lisa](roadmap.md#campaign-native-lisa-deployment).
Deleting Docker or increasing timeouts is not evidence of fixing that failure.

### Target operating model

An operator or agent should need to know the target and proposed change, then
use one supported path to inspect, build, compare, qualify, activate and recover.
The implementation can retain separate components and narrow adapters.

#### One inspectable deployment

Extend the existing release records with a small deployment description that
references immutable components: app Worker bundles/assets, OpenOrange/RivetKit
runtime, native addon, collector, Engine image/binary and configuration,
supervision/resource profile, and required compatibility versions. Reference
unchanged components by digest. App-only changes must reuse the installed runtime
and Engine artifacts.

Distinguish **desired**, **staged** and **actually loaded** identities. Have running
processes publish a startup identity or equivalent verified witness for the
deployment they loaded. A mutable descriptor, package version or symlink alone
does not prove the running program's identity. Include target and active writer
generation in prepare/activation checks; derive writer authority from the
existing authoritative fence/route record.

Use the existing rollout journal for activation and recovery. A single read-only
inspection must show writer authority, loaded identities, resource limits,
operation owner/deadline, last functional check, telemetry freshness, backup
capture age and independently verified restoration age. Missing facts are
unknown. Historical documents must not supply live-state answers.

#### A small path from evidence to action

1. Observe a bottleneck or failure with exact release/workload/source identity.
2. Record one falsifiable hypothesis and one primary objective.
3. Change the relevant layer in an isolated checkout and namespace.
4. Run the cheapest relevant correctness checks and a controlled comparison.
5. Qualify the exact deployment through the existing release evaluator.
6. Activate through the existing transaction when the applicable deployment
   authority and gates permit; independently verify behavior afterward.
7. Preserve the result, rejected candidates and a next action that can resume.

The candidate may emit observations about itself. The workload ledger, raw
resource evidence, evaluator, qualification receipt and recovery journal must
survive the candidate's failure outside its storage. Reuse the current host
observer and evidence files; a second full Stats installation is unnecessary.

#### S0 — Refresh truth and set the baseline

Read current `AGENTS.md`, the runtime/recovery runbooks, existing campaign
records and the referenced Stuff investigations. Inspect authorized hosts
read-only before relying on the dated topology. Record changes since the review
identities and reconcile contradictory current-state prose.

Produce one compact baseline in the existing evidence location:

- Process/listener/supervision graph from ingress through both Workers, actor
  storage, Engine and collector, including which host owns every writable path.
- Desired and loaded app/runtime/Engine/config identities; active writer and
  fence generation; target CPU/memory/IO limits; host and guest clocksource.
- Existing source ownership and build gaps. OpenOrange is rebuilt downstream;
  RivetKit/N-API ownership is still incomplete; patched Engine promotion remains
  held until its release-class qualification is satisfied.
- Clean/warm timings for dependency preparation, app build, focused test,
  backend edit-to-ready, runtime build, staging, restart-to-functional readiness,
  rollback and restore. Separate acquisition, build, transfer and activation.
- Idle and representative-load whole-stack CPU, component CPU, memory, disk
  growth, request latency, verified work counts and observation overhead status.
- Preserved failed depots, original attempt allowances and required environments.
  The old tenfold fixture remains protected; an expired workload window does not
  authorize reimporting it or claiming seven-day coverage.

Record each baseline fact in one canonical location; repeat measurements as
prescribed and refresh live identity before mutations. Freeze workload and
success criteria before changing the implementation. New diagnostic profiles
have their own explicit bounded run budgets; they do not reset earlier campaign
allowances. All started runs, including invalid and interrupted runs, consume
the declared profile budget; renaming a profile or relabeling an acceptance-sized
run as diagnostic does not create another allowance. An unavailable host blocks
that measurement, not unrelated source work. Report it precisely as environment-blocked.

Freeze separate detection, recovery-to-safe-writes, backup data-age/RPO and
restore-time budgets for the supported Stats writer. The recovery runbook's
daily verified off-host recovery point is an interim objective, not an achieved
result or a new shared-S3 project. Preserve stricter existing recovery limits;
record the final budgets before qualifying recovery.

Acceptance: another agent can identify the current supported target and reproduce
the isolated baseline without a developer home directory, guessed branch head,
production secrets, or an undocumented Engine recreation command.

#### S1 — Consolidate deployment and capture ownership

Extend Stuff's `oorollout` native adapter and existing manifest/receipt format.
Use one renewable lease across authority recheck, prepare, activation, functional
verification and conditional recovery. Cover app and collector bytes as well as
the required runtime. Keep build and transfer outside the activation lease;
verify their staged digests again inside it. Holding the maintenance lease
through verification must not pause normal ingest. A write-admission fence is a
separate, bounded operation used only where capture or state transfer requires
it, with explicit buffering limits and post-pause acknowledgment reconciliation.

Prestage immutable app directories. Preserve mutable `.open-orange` state outside
them. Replace the standby script's in-place remove/copy and unconditional
rollback with a thin call into the existing transaction. Reuse adapters for
environment differences; retire the duplicate state machine after parity proof.
Also converge the container app path when it targets an authorized writer.

A rejected lease must cause no mutation. Recovery may affect only the selection
and writer generation owned by the failed operation. Handle partial activation
and controller death from journaled facts. Recheck authority at prepare and
activation; a guest lease cannot make a Lisa-to-Threadripper writer transfer
atomic. Keep cross-host transfer as the existing explicit fence protocol.

Track the current standby Engine definition in Stuff: image digest, config,
storage paths, namespace/pool, network exposure, user, resource limits and startup
dependencies. The review record describes 8 guest vCPUs and an Engine limit of
4 CPUs/3 GiB; verify these before adopting them as the declaration. Recreate the
target in a disposable guest and inspect it against that declaration.

Physical capture currently takes a per-depot lock and stops/restarts the Engine.
Retain its useful precopy and checksum design, but acquire the common mutation
lease, preserve the previous running/stopped intent and journal cleanup. Prove
functional readiness and durable readback after restart before publishing
success. An interrupted capture must not silently leave the writer stopped or
fenced. Keep logical export distinct from a physical Engine capture.

Focused acceptance cases:

1. Lease refusal leaves app, collector and selected runtime unchanged.
2. Deployment A cannot roll back a later deployment B after losing ownership.
3. A writer-authority change between build and prepare prevents activation.
4. Changed app, collector or required runtime bytes invalidate qualification;
   an app-only change reuses unchanged runtime artifacts.
5. Killing the controller after selection and after restart produces one
   journaled completion/recovery and exact readback of acknowledged test writes.
6. Capture and rollout cannot overlap mutations. Interrupted capture restores
   the prior service intent and leaves a truthful failed or successful receipt.
7. A clean disposable guest can recreate, reboot and recover the declared
   deployment, then ingest, read history and replay duplicates correctly.

#### S3 — Make observations useful for diagnosis and comparison

Build a narrow vertical slice using the existing collector, metric catalog,
MetricStoreCore, application events, platform bridge and `statsctl`.

Expose bounded historical metric queries through the authenticated API and CLI.
Retain allowlisted metrics/labels, explicit result limits and truncation. Add
release, collector instance and process incarnation selection before treating
series as comparable: the present `series` method is not a complete query API.
At the current 900-point series limit, 24-hour maximum age and global 20,000-row
eviction cap, long runs need bounded paging or periodic evidence export. Export
before either age expiry or capacity eviction and reconcile every checkpoint;
24 hours is not a guaranteed history window at arbitrary source counts. Never
silently truncate a soak.

Start with questions that select an action:

| Question | Minimum evidence | Useful distinction |
| --- | --- | --- |
| Why is ingest or a dashboard request slow? | Per-operation wall latency/work counts; worker event-loop delay; host/guest CPU pressure; Engine/store queues; bounded profile when needed | Scheduler delay, app work, actor queue, SQLite/VFS work, or Engine storage wait |
| Does the Engine recover after pressure? | Refusal/retry deltas, registration/incarnation, queue/backlog trajectory and independent ingest/readback | Transient overload, draining backlog, stuck retry/spin, or lost registration |
| Did this change reduce resource cost? | Whole-stack and component CPU per verified work, memory, IO/storage growth, same workload mix | Moved work, reduced work, or dropped work |
| Can the evidence be trusted? | Expected/received sequences, gaps, queue/drop counts, reset identity, timestamps, actual loaded deployment | Complete, missing, stale, mixed or confounded data |
| What is safe to do next? | Current lease/writer identity, last recovery verification, selected release and workload verdict | Continue, recover, reject, or gather missing evidence |

Add only missing instrumentation that answers those questions. Engine-wide
metrics remain Engine-wide; do not attribute a shared Engine's total CPU to
Stats. Record accounting boundaries so VM, container and process CPU are not
added together and double-counted. Normalize cost by exactly verified samples,
events or complete dashboard journeys, with operation mixes held constant.
Always retain offered, accepted, rejected and completed counts alongside ratios.

Do not call dispatch-minus-storage a precise queue measurement or a native span
duration pure CPU time. Unavailable native export-loss counters remain unknown.
Distinguish monotonic elapsed time from wall-clock event alignment. Counters
reset across incarnation; histogram comparisons require compatible buckets and
coverage; missing series remain gaps rather than zeros.

Extend release evaluation from family presence to a small set of relevant
behavior gates: bounded backlog, recovery slope/settling, refusal/retry rates per
verified work, unexpected restarts, sustained pressure and source completeness.
Policies are versioned, frozen before the candidate run, and bound into existing
receipts. Add no arbitrary SQL or generic policy language.

Keep recursive telemetry bounded. Telemetry ingestion/export and the destination
actor must not create an unbounded observation cycle. Preserve existing route
exclusions, queue/size limits and failure isolation. Collector failure, queue
overflow and telemetry-store outage must leave application results correct and
make missing evidence explicit. Preserve the STA-128 study's <3% CPU and <5%
latency goals, five complete interleaved pairs and ten real browser clients.
Do not increase sampling or delete difficult samples to manufacture that result.

List the included observation components: application self-events, native bridge,
infrastructure collector and host observer. Charge each enabled component once;
report driver/sampler overhead separately. The historical STA-128 workload
predates parts of INF-7. Passing its original scope does not establish total
shipped-observability overhead unless those additional components were included
in the measurement. Qualify that combined scope explicitly.

**New planned study, SIM-OBS-1.** To make this follow-on executable, allocate one
new bounded acceptance study after classifying the original incomplete-browser
failure as far as retained evidence allows and validating the measurement fixes.
If its cause remains unattributable, preserve that conclusion and first prove
that the new diagnostics distinguish request failure, cancellation and incomplete
rendering; do not relabel the old failure as resolved. Preserve the historical failed
study and spent allowance; this is a separately identified follow-on, with the
same <3% CPU/<5% latency thresholds, representative load, ten browser clients,
exact outputs and collector-failure checks. Include the current shipped
observation components and state which original acceptance conditions it meets.
Allow at most seven attempted pairs to obtain the first five valid pairs in the
frozen order. Only predeclared environmental/measurement invalidity permits
replacement; application defects and guardrail failures reject the candidate.
Every started pair counts, and all results remain in the report.

Reuse a validated isolated state copy where its time coverage is suitable. This
new study plans at most one new isolated timestamped fixture from the same frozen
corpus, with the existing 1,800-second preparation bound, if coverage requires it.
Its preparation attempt is consumed on failure. Never overwrite, reopen or
reimport the protected original for this purpose. Declare and verify the new
fixture's complete identity, logical contents and time coverage. No further
acceptance run or preparation is implied by diagnostics; retain a specific next
proposal if this new budget is exhausted. Historical goals keep their historical
outcomes until fresh evidence satisfies every applicable condition.

The host observer needs a bounded round deadline, isolated check timeouts and
visible late/skipped checks; its present serial checks can delay unrelated
results. Bound its history/outbox storage while preserving incident receipts.
Keep its accepted location and deferred delivery. Readiness must include a fresh,
target-bound write/readback; public `/health` alone is insufficient.

Acceptance: an agent can retrieve a time-bounded incident or experiment and
identify the implicated layer, evidence quality, release and next diagnostic
action without parsing ad hoc logs. Demonstrate this for Engine pressure, a slow
application operation, and missing telemetry. Add a compact dashboard view over
the same queries after the CLI/evaluator slice works.

#### S4 — Shrink production startup and the development loop

The pinned OpenOrange [deployment builder](https://github.com/rivet-dev/open-orange/blob/1cabf2e9db300361c9f0b751c7723da7eb706f5e/src/commands/deploy.ts)
already conditionally omits sandbox/Worker Loader dependencies from generated
deployment images. Stats' custom runtime installs
the broader package closure. First reuse or adapt that capability-based pruning
for the actual Stats workload, with a supported frozen lockfile and reproducible
build. Make this a Stats-specific supported production profile; preserve
capabilities required by other Stuff applications in their profiles. Verify
installed and imported code separately; package presence does not prove a
service runs.

Then measure moving configuration normalization and module rewrites/bundling
into release preparation. At pinned upstream `1cabf2e`, [orange serve](https://github.com/rivet-dev/open-orange/blob/1cabf2e9db300361c9f0b751c7723da7eb706f5e/src/commands/serve.ts)
parses Wrangler configuration and calls [bundleForServe](https://github.com/rivet-dev/open-orange/blob/1cabf2e9db300361c9f0b751c7723da7eb706f5e/src/serve/session.ts);
`no_bundle` still reaches the bundler. A narrow downstream serve entrypoint should consume validated,
prebuilt output if the measured startup/build/closure benefit justifies it.
Keep runtime secrets and environment-specific credentials out of frozen
artifacts. Bind compatibility settings, routes, assets, service bindings and
actor identities into the artifact, preserving their existing semantics.

Reuse upstream runtime modules. Avoid implementing a second Cloudflare runtime.
Remove Wrangler/esbuild from the serve closure only after the selected startup
path no longer imports or invokes them. Keep tooling needed for development and
the official workerd parity oracle in their respective build/test environments.
Do not hand-prune foreign-platform lock entries or make incidental deletion the
definition of success. Abandon the frozen-launch experiment if its new format
and maintenance cost outweigh the measured operational benefit.

Separate build environments deliberately. The musl production target does not
require the Cloudflare Vite plugin's glibc workerd to execute in a musl build
container. Use the pinned compatible build environment, record its identity,
and qualify the resulting runtime on native Linux/musl. Remove the current
dependence on a particular developer's Mac for Worker bundles. Reuse existing
buildlib/capsule support where the owning repositories already prescribe it.

Fix root-owned canary scratch and slow transfer on the measured path. Correct
permissions/lifecycle and content-addressed reuse are preferable to retries or
larger deadlines without explanation. App-only changes should rebuild only
app outputs; frontend edits should not restart the Engine. Preserve failed-build
recovery, retained state, exclusive ownership and clean cancellation in `make dev`.

Acceptance: the chosen serve artifact needs no package downloads or source
checkout at startup, uses only declared runtime endpoints, preserves both
Workers and all configured actor classes, and passes the
exact packaged-runtime canary and recovery checks. Report installed bytes,
package closure, startup CPU/time, staging bytes/time and warm edit-to-ready
before/after. Target at least a 30% reduction in a measured material iteration
or startup bottleneck; use that target to select experiments, not to weaken
correctness or force an unnecessary rewrite. Retire the superseded production
entrypoint only after the new one is qualified.

#### S5 — Turn the existing release loop into an improvement loop

Allow baseline and candidate to select independent immutable app, runtime and
Engine/config inputs. `generate` already accepts an output root; pass per-side
outputs rather than the current shared default. Hold runtime constant for app
experiments and app bundles constant for runtime experiments. Label combined
changes explicitly and attribute their result to the combined deployment.

Keep the current fast profile and its exact acknowledgment/history/event tests.
Add representative qualification using existing corpus and browser machinery,
with distinct profiles for steady mixed traffic, bursts/overload, idle/alarms,
and post-pressure recovery. Include cold and warm state when the hypothesis
depends on them. Do not silently replace protected historical fixtures.

Make the load generator independent of request completion for capacity tests.
Record scheduled, actually offered, completed, timed-out, rejected and correctly
verified work. Measure dispatch lateness and end-to-end deadlines. A slow
candidate must not appear healthy because the driver quietly reduced its load.
Keep concurrency, queues and experiment duration bounded.

Replace hardcoded host-confounding status with evidence. Run the resource sampler
outside the request-driver event loop and record its own cost. Prefer interleaved
paired rounds on the same controlled host; simultaneous runs require verified
resource isolation. Account for CPU/IO/clocksource/thermal conditions relevant
to the host. Run an A/A control before accepting small gains. Preserve every
round and its validity classification; never cherry-pick the fastest runs.

Each experiment record contains:

- Baseline/candidate deployment and source identities, target scope and state
  snapshot/corpus identity.
- Hypothesis, predicted mechanism, one primary metric, meaningful improvement
  floor, absolute limits and guardrails, all fixed before measurement.
- Workload mix/rate, sampling settings, resource envelope, warmup, duration,
  paired-round order and environment admission evidence.
- Exact correctness/durability ledger; source coverage and gaps; component and
  whole-stack resources; per-operation latency and backlog/recovery evidence.
- Existing evaluator/receipt identity and two conclusions: admissible release,
  and improved/unchanged/regressed/insufficient evidence.
- Attempt outcome, raw evidence location/digests, rollback compatibility, and
  next action. Preserve rejected and interrupted experiments.

Default optimization evidence uses at least five valid paired rounds, a median
paired effect and uncertainty/within-variant spread. Predeclare a maximum number
of attempted rounds and an invalid-round replacement rule before starting;
invalid rounds remain visible, and repeated sampling until a favorable result
is prohibited. A claim must exceed the
measured noise floor and a predeclared useful effect. For initial resource
experiments, prefer changes capable of at least 10% improvement in the selected
cost; smaller changes need correspondingly stronger precision. Do not apply
the fast profile's 25% tolerated regression as an optimization target. Establish
tighter per-operation guardrails before the run; begin with a 5% relative
regression bound plus an explicit, justified absolute latency floor. Always
retain hard correctness, durability, delivery and resource limits.

Rank outcomes in this order: correct durable results and recovery; availability
under the declared load; simpler/faster operation; whole-stack resource cost;
per-operation latency and footprint. A weighted score must not let speed
compensate for lost writes, reduced workload, missing metrics or broken recovery.

Complete representative end-to-end experiments in all three layers:

1. A Stats app change, using different app bundles under the same runtime.
2. An OpenOrange packaging/startup change with the same application contract.
3. A Rivet Engine/config change driven by the S2 diagnosis or measured cost.

Use the same comparison, receipt and rollout path. A validated stability fix
counts as an improvement; a forced cosmetic optimization does not. At least two
adopted improvements must span the application and infrastructure layers. Record
an unchanged candidate honestly, then pursue the next measured bottleneck.
Engine promotion remains incomplete until its actual target scope is qualified.

Negative controls must reject a wrong successful HTTP body or lost acknowledged
write, make missing sources/confounded hosts/late load generation inconclusive,
refuse altered staged components before activation, and demonstrate journaled
recovery after controller interruption.
Choose focused fault tests; avoid expanding broad test/mutation suites without
a concrete remaining risk.

#### S6 — Prove portability, recovery and sustained operation

Preserve the existing import boundary test and extend it to keep direct
OpenOrange/Rivet dependencies out of portable cores. Run the shared service/store
corpus through the plain Node reference, OpenOrange and official workerd/Miniflare:
STB2/STA2 identity and integer precision, duplicate/conflicting replay,
transactional failures, authorization and canonical history/observation output.

Exercise adapter-specific concurrency, response durability/output gates,
persisted/overdue alarms, restart/idle rehydration and service bindings against
OpenOrange and workerd. Test logical restore through each supported HTTP
maintenance path. Node's current observation HTTP adapter does not expose the
Cloudflare adapter's administrative maintenance dispatch; portable snapshot unit
tests do not qualify Node HTTP backup or full actor-lifecycle semantics. Keep
Node's reference role precise instead of expanding it into another runtime project.

Cloudflare's current contracts include strongly consistent per-object storage,
transaction/input/output-gate behavior, and at-least-once alarm handling. Test
the semantics Stats relies on rather than broad API-shape compatibility. Keep
unsupported provider CPU/billing/tail capabilities explicitly unavailable on
OpenOrange. Sources: [SQLite storage](https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/),
[alarms](https://developers.cloudflare.com/durable-objects/api/alarms/),
[object lifecycle](https://developers.cloudflare.com/durable-objects/concepts/durable-object-lifecycle/).

Include all configured state owners: Installation, ObservationStore and
MetricStore. Default metric-history policy for this campaign: raw infrastructure
scrapes remain bounded/expiring; frozen incident/qualification evidence is
durable outside that store. Declare this in backup manifests so a restore never
claims full metric-history preservation. Add metric export/import only if a
specific retained-history requirement needs it. Prove fresh collection and
source identity after restore, and replay of independently frozen evidence;
do not claim expired raw scrapes were reconstructed or restored.

Prove logical export/restore into a fresh namespace with exact canonical
readback and replay. A copied Engine directory is not a Cloudflare migration
format. A real Cloudflare staging rehearsal, when the account/environment is
available and authorized, must verify deploy, import, post-import ingest,
alarm/restart behavior and compatibility before a later Cloudflare cutover.
Local workerd parity establishes local compatibility; it does not establish
production Cloudflare readiness. Record the distinction without blocking
independent self-hosted work.

Run one valid 24-hour operational soak of the selected deployment after focused
qualification, with representative traffic, ordinary ingress, complete source
coverage and frozen evidence exported before retention. Include scheduled
private fault/recovery phases and report them separately while retaining the
inclusive user-visible failure accounting. Require no lost acknowledged writes,
no unplanned restart or sustained post-pressure failure, bounded memory/storage,
and the frozen per-operation latency/availability limits. Missing intervals
make the relevant acceptance inconclusive; a collection of short successes is
not a complete soak. Preserve the earlier P8 constraints when claiming P8.

Rehearse recovery on independent state, verify its exact scope and data horizon,
and record both capture and restoration age against the frozen S0 budgets.
Report detection, safe-write recovery and full restoration time separately;
a stale successful restore does not qualify a current recovery point. Keep
backup RPO separate from the
agent's temporary upload queue and from application-runtime rollback. Do not
restore an old database snapshot over newer acknowledged writes to simplify
rollback. Irreversible state changes require their own verified migration and
recovery plan before activation.


### Acceptance and execution boundary

Complete the campaign only when the supported target is reproducible; deployment and capture share ownership; the Engine failure is explained and repaired; observations and overhead are qualified; two improvements across application and infrastructure have valid comparisons; sustained operation, recovery and portability pass; and complexity and iteration time decrease against baseline. Unexplained Engine failure or unqualified overhead prevents closure. The existing transaction and authorizations remain binding.

### Needs environment and reference

Use isolated state for stress and recovery. A real Cloudflare staging rehearsal needs an available, authorized account; local workerd parity does not establish production readiness. Read the [S0 baseline](../bench/results/2026-11-22-sim-s0-baseline/README.md), [standby soak](../bench/results/2026-11-22-standby-soak/README.md), [incident record](openorange.md), and [metrics RFC](rfc/INF-7-infrastructure-metrics.md).

## Campaign: Infrastructure release

### Goal and state

Qualify exact owned OpenOrange and Rivet artifacts against a verified baseline, promote only bound receipts, and recover unattended. INF-1–5 and INF-8–10 landed or were promoted; INF-7 metrics are live but dashboard and gate reads remain open. INF-11 is held pending an Engine-replacement adapter, sustained qualification and representative checks for Stats, Discover, Tansu and Stuff. The Threadripper-host observer shares fate with the host; alert delivery is deferred under STA-130.

### Baseline and reference

The original review started from Stats `7fc3ff9` and Stuff `9fb6f1d`. The bound-receipt promotion and unattended recovery are documented in [OpenOrange operations](openorange.md#runtime-release-record-2026-11-20); the [metrics RFC](rfc/INF-7-infrastructure-metrics.md) remains the contract. RivetKit and the N-API addon still need owned rebuilds.

### Deliverables and backlog

Priority order. Each item has one acceptance command, which runs locally unless
the item is listed under Needs environment.

| ID | Phase | Deliverable | Owner repo | Acceptance | State |
| --- | --- | --- | --- | --- | --- |
| INF-1 | 5 | `statsctl verify release`: offline evidence bundle that yields `pass`, `reject`, `pending` or `inconclusive`, with stable reasons and replay | Stats | `pnpm --dir cloudflare -s test:cli` with `verify-release.test.ts` | landed |
| INF-2 | 3 | OpenOrange serves RivetKit metrics for every Worker, with Worker identity and start time | OpenOrange downstream | `tests/orange-serve.test.ts` two-Worker case | accepted (patch) |
| INF-3 | 1–2 | Source ownership registry, release manifest schema `openorange-release-manifest/1`, read-only `release-inspect` | Stuff | `test_sources.py`, `test_release_inspect.py`, `bin/sources verify` | landed |
| INF-4 | 2 | Drop `@rivet-dev/services` from the Stats runtime closure, with a packaged-runtime proof | Stats | `make orange-test` plus packaged image evidence | promoted (`rt-a26798107529`) |
| INF-5 | 2 | Import INF-2 as the first OpenOrange downstream patch; build an identified release (package tarball and manifest) from a clean checkout with the network disabled after acquisition | Stuff | `bin/sources verify` and a release build that reproduces its digest | landed |
| INF-6 | 3 | Independent observer: a pinned Node/SQLite Stats instance on a host that shares neither the candidate's Engine nor its storage, plus external health alerting | Stats + Stuff | Observer ingests host and service events; stopping the writer raises an alert | runs on Threadripper's host (shared-fate risk accepted); alert delivery out of scope |
| INF-7 | 3 | Typed infrastructure metrics path: allowlisted OpenOrange, RivetKit and Engine Prometheus series stored with counter, gauge or histogram semantics, Worker identity and reset detection | Stats | ingest and readback tests over real scrapes of INF-2 output | live on the standby; dashboard and gate reads open |
| INF-8 | 4 | Isolated baseline and candidate stacks (separate Engine, depot, namespace, credentials, ports) and a deterministic workload driver with an independent request ledger that validates response bodies | Stats + Stuff | A wrong HTTP-200 body fails the workload; both cohorts reconcile every durable result | landed |
| INF-9 | 6 | Resumable rollout transaction (`staged` → `qualified` → `prepared` → `activated` → `verifying` → `promoted` / `recovering`), host maintenance lock, journal outside Stats and Rivet, watchdog | Stuff | Interrupt-and-resume tests at every transition; concurrent lock refusal | landed; receipt-bound, watchdog recovery shown live |
| INF-10 | 7 | State-safe promotion and recovery: previous runtime reads candidate-written state, one authoritative writer, bounded write pause | Stats + Stuff | Good candidate promotes, bad one rejected pre-production, post-activation failure recovers without losing acknowledged writes | promoted `rt-2c70c316ce8d`; unattended watchdog recovery shown |
| INF-11 | 8 | Qualify the existing private Rivet Engine patches through the loop | Stuff | INF-1 `pass` on the Engine release class | qualified; production held |
| STA-130 | ops | Supervise the standby VM; alert on Stats downtime | Stats | See [STA-130](../work/tickets/STA-130.json) | open |

### Rulings

- Runtime promotion targets the current writer, the native standby. Native
  failback to Lisa stays a separate, fenced migration.

- Only `pass` from INF-1 authorizes promotion. `verify --service` remains an
  improvement judgment and is not a promotion gate.
- Synthetic traffic uses isolated service identities. It is never relabelled
  as organic.
- A Stats-only pass qualifies only Stats' deployment scope, never a shared
  Engine promotion.
- The standby deploy refuses runtime-closure changes. INF-4 and INF-5 land on
  master only once INF-9 can deploy runtime releases, or with an explicit
  runtime upgrade of the standby.
- The observation-overhead objectives (STA-128) remain targets needing fresh
  qualification.

### Needs environment

- INF-11 needs every registered consumer of the shared Engine (Stats, Discover,
  Tansu, Stuff) to have a representative contract check.


## Campaign: Performance

### Goal and state

The original campaign closed with blocked goals; later authorized work continues without resetting its thresholds or budgets. P1 and P3 passed only for the recorded production cohorts, P4 for its observed cohort, P5 for local cases, and browser heap for its recorded cohort. Tenfold P6, observation overhead P7, native soak P8 and repeated recovery P9 remain unqualified. P2 natural sleep still needs positive sleep evidence (STUF-86).

The fresh fixture contains 203,950 verified rows. Its fresh preparation allowance is consumed. The first complete overhead study aborted on two incomplete browser journeys; classify that failure before a further accepted comparison, and do not infer a new allowance. Native insertion batching is component evidence, not P6/P7 acceptance. Nine recovery cycles passed; the tenth TERM failed before restart. Preserve the stopped failed depot at `/home/josh/.work/stats-perf-campaign/sta128-20261117/fresh/`; copy the entire stopped root and rewrite both storage paths before reopening. Resolve STUF-90 before another ten-cycle acceptance cohort. P8 needs STUF-88 and complete queue coverage.

### Decisions and baseline

Keep the frozen corpus, failed receipts and existing attempt budgets. W2 has at most three full runs, W3 two attempts, W4 one study and W5 one investigation; diagnostics do not reset consumed allowances. The seven-day test requires a complete window through ordinary tailnet ingress. Do not use the retention-clamped historical endpoint as seven-day evidence. The pre-rollup ten-client 24-hour HTTP p95 was 5,513 ms; maintained rollups measured 398 ms. These do not establish combined browser and ingest performance.

### Next acceptance

STA-128 requires five interleaved enabled/disabled pairs, ten real browsers, representative ingestion, separate Stats and Engine CPU, exact outputs, and collector-failure parity. Report inconclusive when same-variant spread exceeds 3% CPU or 5% latency. P9 requires ten ordinary restart cycles with exact acknowledged state and readiness below 15 seconds. P8 needs a valid representative 24-hour soak and complete queue coverage. See [STA-128](../work/tickets/STA-128.json), the [overhead evidence](../bench/results/2026-11-17-observation-overhead/README.md), [fence diagnosis](../bench/results/2026-11-17-term-fence-diagnosis/README.md), and [closeout evidence](../bench/results/2026-11-16-campaign-closeout/README.md).

### Acceptance goals

| ID | Outcome | Passing evidence |
| --- | --- | --- |
| P1 | Instant cached ranges | Selection to complete charts p95 <50 ms and p99 <100 ms. Zero summary fetches within the valid generation |
| P2 | Fast uncached ranges | Awake actor, empty client range cache: 1h, 6h and 24h p95 <750 ms. After actor sleep: p95 <1,500 ms. Seven-day views p95 <2,000 ms |
| P3 | Fast navigation | Initial project navigation to useful health p95 <1,000 ms and complete overview charts p95 <2,000 ms |
| P4 | Explain slow journeys | Browser input, fetch, server, actor, SQL, decode and render phases correlate. At least 99% of delivered journeys over one second identify the dominant phase. Missing phases stay explicit and do not count as successful attribution |
| P5 | Actionable overview | Scripted healthy, failing, slow, stale and post-deployment incidents expose state, onset and a useful investigation target within ten seconds |
| P6 | Maintain performance at scale | P1–P3 pass against ten times the frozen production corpus, with representative ingestion and ten concurrent dashboard clients. Acknowledged samples remain exact and duplicate handling remains correct |
| P7 | Cheap self-observation | Events queryable p95 <5,000 ms. Enabled instrumentation adds <3% CPU and <5% request latency against disabled instrumentation. Collector failure does not change application outcomes |
| P8 | Stable resource use | Retained browser heap grows <5 MiB after 200 warmed navigation and range cycles. During a 24-hour representative soak, memory, actor counts and queue depths plateau |
| P9 | Proven native recovery | Repeated ordinary restart, idle eviction, overdue alarms and interrupted requests preserve acknowledged state. Ordinary restart readiness <15 seconds |

A goal fails if it relies on any of the following: a cache hit substituted for
a cold read, an empty response, a missing event, a relaxed durability boundary
or a rejected request. The seven-day target uses the actual retention window.

### Measurement contract

The tenfold fixture is derived from a frozen, checksummed capture of the retained
corpus. It preserves size, operation mix, outcomes and time distribution, and it
assigns independent event identities
([corpus](../bench/results/2026-11-15-tenfold-corpus/README.md)).

Measure complete browser journeys from the Mac over the normal tailnet route,
with a fixed viewport, browser build and device settings. Record request, asset
and response bytes. A journey ends when useful health and every expected chart
show committed data for the new window. Errors and cancellations stay in the
result set.

Cached, awake uncached, actor-sleep and process-start conditions are measured
separately. Never flush Lisa's caches to simulate coldness. Resource figures
separate Stats from the shared Engine.

Comparisons use at least five interleaved rounds. Percentile acceptance needs
at least 200 successful journeys per condition, keeps per-range distributions
separate, and reports counts, spread, p50, p95 and p99. Timing gates must pass
before and after each accepted run. Results from a busy host are diagnostics
only. Profiling runs stay out of timing comparisons.

### Execution boundary

There is no Engine upgrade, credential rotation, durable-data migration, new
database, orchestrator or trace backend. S3 backups remain deferred as STUF-75
P1. Explain candidate API, schema, permission or transaction changes before
implementing them, and verify them with their affected callers.


## Campaign: Native Lisa deployment

### Goal and state

Native failback to Lisa is a separate fenced migration. Threadripper remains the supported writer until a fresh verified export, transfer of newer writes, rollback proof and soak pass. Isolated restore and Docker readback were demonstrated; production cutover was not established. The historical rehearsal details remain in [Lisa recovery](lisa-operational-recovery.md#native-lisa-rehearsal).

### Decisions and baseline

Keep network trust boundaries, single-writer authority and a verified rollback. The earlier all-Docker Lisa inventory was a historical baseline, not current production state. Native startup does not itself repair the Engine registration or depot failure.

### What native means here

No container runtime in the serving path. OpenRC supervises host binaries
directly. Docker may remain for offline builds (`make agent-build` already
does this) and for image creation during the transition only. The plan assumes
Alpine stays (not a glibc reinstall): every component has a musl path.

Costs ~2–4 days of engineering plus rehearsal and a soak; touches every app on
the host, not just Stats. It is a platform change owned in the `stuff` repo
(`deploy/openorange/`), with `stats` gaining a native deploy path.

### Component by component

| Component | Native candidate | Notes |
| --- | --- | --- |
| Rivet Engine | `@rivetkit/engine-cli-linux-x64-musl@3.1.2-rc.1` (static-pie Rust, `libc: [glibc, musl]`, published on npm; pin sha256) | open-orange declares Linux x64/arm64 musl a supported host and resolves this package at runtime. Engine command is `rivet-engine --config /etc/rivet/config.json` with `RIVET__AUTH__ADMIN_TOKEN`. Data dirs unchanged → no state migration. Verify `--version` prints 3.1.1 and `/health` answers before trusting it; the deployed glibc image reports the same, so version string cannot distinguish them — pin by npm tarball sha256 + verify report, not `--version`. Re-check what the **image** actually ships: the musl build is a few MB, the image is Debian; the engines differ only by libc, but that is unproven until run. |
| versitygw | Go binary; no apk package; build with `apk add go` or pin a release/static build + sha256 | codelist pins it by image digest today; native replaces digest pin with binary sha256 in `images.lock.json` equivalent. posix backend paths unchanged. |
| Caddy ingress | xcaddy build (caddy 2.11.9 + caddy-dns/cloudflare v0.2.4), static musl; `apk caddy` 2.11.4 lacks the module | `cap_net_bind_service=ep` on the binary or uid 10001; binds only 100.68.104.43:443 and the public 127.0.0.1:18480 listener. The xcaddy build is reproducible today; the ingress Dockerfile does exactly this, minus the musl target. |
| identity sidecar | `apk add python3` (stdlib only) | Already a plain script; runs native with `--network none` semantics replaced by "only listens on /run/openorange/identity/identity.sock, no egress" (tailscaled LocalAPI whois probing stays). |
| CoreDNS | `apk add coredns` 1.15.0 (static Go) | Corefile unchanged. |
| cloudflared | no apk package; pin GitHub release binary + sha256, or build from tag | Same config; health is the tunnel's own metrics. |
| Platform collector and Rivet dashboard | Package their existing entry points and assets for OpenRC | Preserve Stats observation delivery and the authenticated Rivet operator route. |
| Node apps | `apk add nodejs-current` 26.13.1-r0 (edge/community) — exact match to the image's Node 26.13.1 | `orange serve --config stats.jsonc --config observe.jsonc`. The app closure installs on lisa with `pnpm install --prod --ignore-workspace` (same lockfile as the image), assets come from the Mac-side build (build-image.sh minus the docker build), synced to `/opt/openorange/app-releases/stats/<sha>`; `/opt/openorange/apps/stats` is a symlink switched atomically. |
| Tansu, stats-perf | already native | unchanged |

### Layout and networking

- Loopback only: engine `127.0.0.1:6420`, store `127.0.0.1:7070`, each app
  `127.0.0.1:808x`. No bridge, no static IPs, no per-app /24 reservation.
- Caddy binds the tailnet HTTPS address and the loopback public origin.
  Split DNS continues to bind the tailnet address on port 53. Caddy's app
  upstreams move to loopback as each app moves.
- Unix sockets for host IPC that already uses them (identity).
- `/etc/openorange`, `/var/lib/openorange`, `/var/log/openorange`,
  `/run/openorange` unchanged; engine/store state paths unchanged.
- Preserve the current network trust boundaries. Use distinct service UIDs
  and private credentials, drop capabilities and apply cgroup resource limits.
  Loopback listeners restrict incoming connections. Apply and verify separate
  egress controls for apps currently confined by the internal Docker bridge.

### OpenRC and tooling changes (stuff repo)

- `deploy/openorange/openrc/*`: drop the `docker run` command, exec the
  binary directly as the service user. Keep supervise-daemon, respawn limits,
  `output_log`, and `oo_wait` readiness gates.
- `lib/oolib.py`: `run_args` produces `env`+`exec` plans instead of docker
  argv. `bin/pin-verify` grows a `binaries.lock.json` (sha256 per binary)
  replacing image digest checks; keep `images.lock.json` until cutover is
  complete.
- Engine unit: `--user rivet` equivalent, `ulimit -n 1048576`, tmpfs /var/lib/rivet
  equivalent is unnecessary since state dirs are host paths already.
- `oo render` unchanged in behavior (same files it writes today), plus it
  rewrites app upstreams to loopback.
- Stats repo: `deploy/orange/deploy.mts` becomes build+rsync+`swap` (symlink
  switch, restart `oo-app.stats`, health/smoke) instead of image build+set-image.
  `make stats-deploy` is unchanged from the operator's point of view.
- `oo set-image`/`record-deployment` become `oo set-release`/markers; the
  deployment-marker contract (`docs/deployments.md`) is preserved — a native
  release id `<git-sha>` replaces the image tag, carried the same way.

### Rollout

1. **Back up the current writer.** Identify the authority before copying
   data. While Threadripper owns writes, use the
   [current writer capture procedure](lisa-operational-recovery.md#current-writer-backup)
   and verify logical export on an isolated copy. Seal and transfer the
   newer writes during the final handoff.
2. **Rehearsal on a scratch Alpine VM or spare host** (x86_64): install the
   native stack with the rehearsal overlay (demo app, demo bucket/namespace),
   verify ingest→actors→dashboard end-to-end with fixtures, then rehearse
   *restore from the fenced export* into the native stack. This is the one
   step that proves the plan; don't skip it.
   Check `Max open files` in `/proc/<engine-pid>/limits` before the rehearsal.
   Lisa's SSH shell inherited a soft limit of 1,024. The native Engine hit
   `EMFILE` during an isolated import and fail-stopped. Both the planned
   native value and Lisa's production Docker Engine use 1,048,576. Set
   that limit before starting the unit or the isolated rehearsal.
3. **Cutover, separate windows, on lisa:** (a) store+engine first with stats
   fenced, apps stopped, units swapped; verify engine `/health`, store
   multipart probe, then apps; (b) stats app next (`make stats-deploy` native
   path); (c) remaining apps, platform collector, Rivet dashboard, ingress,
   DNS, identity and tunnel last. To roll back a step, restore the fence,
   swap its units back to Docker and start them. Verify application reads and
   resume writes after the rollback passes.
4. **Soak 2 weeks** (docker units and images kept), then delete the image
   references, and only then retire `images.lock.json` and the docker paths.

The first cutover window must preserve reachability for applications still
on the internal Docker bridge. Rehearse restricted listeners on the existing
bridge addresses during the transition, or move the shared runtime and its
remaining clients in the same window. A loopback-only Engine and store
cannot serve the existing container network.

### Known risks / unknowns

- **The engine-musl path is unproven in production** (musl binary exists and
  open-orange supports it, but the tested/rehearsed production engine is the
  glibc image). Mitigation: step 2, plus engine cutover with instant docker
  rollback and pre-staged verification.
- **Ops tooling parity**: every `docker inspect`-based check (`deploy.mts`
  verify, bench harnesses, `docs/openorange.md`) must be reimplemented;
  incomplete parity fails loudly but expensively. Inventory:
  `rg -n "docker (inspect|run|ps|exec)"` in both repos.
- **Niceforge co-tenancy** is unchanged in shape but now invisible to docker;
  make sure ops tooling does not assume `docker ps` covers host capacity.
- **The 2026-11-17 class of failure (ENOSPC) is unaffected** by this plan.
  If this work is ordered to fix that outage, it will not. Disk budgets,
  alerting, and the niceforge cleanup are the actual fix.
- caddy-dns/cloudflare musl static build needs re-verification of ACME
  DNS-01 against the real zone before cutover.

### Decision gates

1. Do the step-2 rehearsal with the engine-musl binary and restore-from-export
   before committing to the cutover. If that fails, stop: either stay on
   docker/OpenOrange, or move lisa to a glibc distro and keep the same native
   layout (that path needs no musl trust).
2. Cutover only after a fenced full backup verifies by import into the
   rehearsal environment.
3. Native cutover on lisa only with the stats fence procedure rehearsed and
   a tested rollback to docker.

### Ship the fixes in order

The targets are proposals for the first drill. Adjust them with the owner
after measuring the available restore paths. Report time to detection,
time to degraded reads, time to safe writes, and data age separately.

| Order | Owner and work | Acceptance evidence |
| --- | --- | --- |
| 1. Detect failures | OpenOrange and app owners. Add external capability probes and one incident status view. Separate ingress, Engine liveness, runner registration, stateful application reads, accepted ingest age and fallback snapshot age. Classify and retain upstream error codes. Stats owns the misleading HTTP 400 mapping. | With Engine `/health` green and runner registration blocked, alert within two minutes. Cover an actual crate download, Stats ingest and readback, Agentctl hosts, Discover search and operator readiness. A dated snapshot shows degraded status even when all read requests return 200. A synthetic storage deadline reports upstream unavailability. |
| 2. Enforce incident ownership | OpenOrange. Add a shared maintenance lock spanning changes to the Engine, deployments, fence and ingress. Give the operator a read-only incident preflight and a handoff with start time, command, owner, deadline, success check and escape path. Keep a separate channel for status updates. | Start two competing recovery commands in the drill. One acquires ownership and the other reports the active owner and operation. Interrupt the first during a simulated restart and recover its state without a blind second mutation. |
| 3. Make deploy and rollback predictable | Stats and OpenOrange. Extend the STA-129 preflight to reconcile selected, running, supervisor and persisted node version before mutation. Retain the active and last verified rollback images in a recovery-accessible store. Bound startup and verify the selected and restored runtime over a real request. | Reproduce stale `starting`, a surviving orphan container, a missing selected image, interrupted activation and rollback. Preflight refuses ambiguity while the current path remains available. A clean rollback survives signalled cancellation and verifies the previous data reads. |
| 4. Make degraded recovery a supported operation | OpenOrange, Stuff, Stats and Discover. Build pinned reader bundles and prepare a warm standby with supervised startup, scoped access to storage, timestamp labeling, and a rollback command. Represent incident routes as inputs to the normal renderer. Keep the original write authority explicit. | In a black-box Engine outage, restore registry pulls and published reads within 15 minutes using only the documented operator entry point. Re-render ingress and reboot the standby during the drill. Protected paths and unsafe methods stay denied. Disable each fallback independently without affecting the others. |
| 5. Verify backups and restore | OpenOrange and Stats. Implement a bounded Engine-only capture and an independently stored full physical and logical recovery set. Carry bucket data, release identities, protected configuration and deployment receipts. Make logical export resume by object and verified page. Disable self-observation before the first restore boot. Track STUF-75 in Stuff. | The drill starts from a fresh copy on a spare host, verifies every table and required bucket hash, and accepts new data. A failed export page never publishes a complete index and never leaves writers fenced. Establish a daily verified off-host recovery point as the interim target. Measure the recovery point and time for each dataset against an owner-approved data-loss budget. |
| 6. Protect host capacity and the release supply chain | Lisa and Stuff operators. Separate build and depot capacity, set disk reservations for startup and verified copies, record co-tenant workload, and retain recovery binaries without a live registry dependency. Pin tools and artifacts before an incident. | Fill the build allocation in a drill. Engine, store and off-host backup can still start and complete. Restore artifacts from their protected copies while the package mirrors are offline. Set alerts from the measured requirement for a full copy and Engine startup. |
| 7. Diagnose the Engine failure and reduce coupling | OpenOrange. Compare paired Lisa and standby trials from identical stopped state at the same image, Node version, limits and workload. Change one environmental variable per trial. Preserve registration failures, lease events, command admission and task scheduling evidence. Check STUF-88 and STUF-90 for relevant previous evidence. Give package pulls a serving path independent of publication coordination. | Produce a failing baseline and a working control for the demonstrated mechanism. Exercise a controlled graceful restart under production-like load. Hold the coordinator offline and verify package pulls and published HQ reads without granting a second writer. Close the root-cause item only when the explanation predicts the original failure and the regression catches it. |
| 8. Rehearse failover, then resume native cutover | OpenOrange with all app owners. Rehearse failover and reverse transfer with real state and isolated receivers. Capture recovery time and loss by dataset. Then return to the [native deployment gates](roadmap.md#campaign-native-lisa-deployment). | Complete a clean drill from an unavailable primary through protected snapshot restoration, read-only service, verified writes under a single authority, and reverse transfer. Propose a 60-minute live recovery target for the first drill. Preserve actual timings and gaps. The native drill still requires the fresh verified export, rollback proof and soak. |

### Close the incident

- Publish per-app verification with probe time, release identity, active
  authority, data freshness and any intentionally offline hosts.
- Record the outage window per Stats host and reconcile acknowledged
  samples against available history. Keep gaps visible where recovery
  cannot restore the missing samples.
- Retire the temporary routes, credentials and VM after the restored
  services pass their checks and the recovery artifacts are archived.
- Convert the proposed targets to agreed budgets and run a second drill
  with a different operator. Track any unproven checks as open work.


## Later

- STA-130: deliver observer alerts when the owner names a destination.
- STA-137: typecheck the canary and qualification harness.
- STUF-75: resume shared S3 backup work when it returns to scope.
