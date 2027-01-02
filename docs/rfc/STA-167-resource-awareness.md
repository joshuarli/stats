# STA-167: Agent resource awareness and the Stats menu bar

Status: draft

## Summary

The first milestone is a warning during a real unattended command on the current
Apple silicon Mac (Mac17,7). With the uploader stalled and the menu closed, the
supervisor should see which worker owns a growing child before the command exits.
The worker gets the evidence at its next safe model boundary. A second session
in the same checkout should hear nothing unless the whole host is at risk.

Keep one production Rust collector. Give the CLI, agent harnesses and native
menu bar the same local view. Use portable fixtures so the XSH pilot can qualify
against the same behavior. Leave the ingest protocol and Threadripper unchanged.

## Motivation

At Stats `a2cd760d`, [the runtime](../../agent/src/runtime.rs) separates uploads
from sampling. [Host history](../../README.md) requires at least 15 seconds
between samples. Shortening that interval would break the history contract.
The existing [Mac reader](../../agent/src/macos.rs) already distinguishes
critical pressure from unknown pressure.

At [mactop bd02244](https://github.com/joshuarli/mactop/tree/bd02244d46e98adc7e0b7bbd09c6841a0a6ab56d),
aggregate history continues with popups closed. Most process rankings refresh
only while visible. Their per-PID display cannot answer who launched a build.
At [usr 97ed8950](https://github.com/joshuarli/usr/tree/97ed8950d178d1ae90551025fa38be73f090afc0),
disk notices already reach several harnesses, but a post-tool hook can arrive
hours late. A supervisor needs an independent subscription.

## Design

### Prove the Mac path first

After implementation authorization and a work claim, start with
[STA-167](../../work/tickets/STA-167.json). Record the installed binary version,
launch identity, OS, physical memory, visible process count and supported harness
events. Check which counters the login user can read for its own children and
other users. Record denied reads explicitly. Capture idle and ordinary build
baselines under the host performance policy. Keep private traces local.

Use a bounded child and a replay clock for the first end-to-end test. Lower
thresholds only in the test configuration. Hold a command open, disconnect
upload in the test transport, grow then release memory and reconnect a subscriber.
Assert one opening and recovery, the correct owner, and no duplicate on replay.
Test critical pressure with recorded inputs. Never exhaust the host for a test.

[Sampling](../../work/tickets/STA-168.json) and
[registration](../../work/tickets/STA-169.json) can proceed together.
[Warnings](../../work/tickets/STA-170.json) joins them.
[Mac delivery](../../work/tickets/STA-171.json) proves the milestone.
[Linux and remote delivery](../../work/tickets/STA-174.json) can start once the
local API works. [Calibration](../../work/tickets/STA-175.json) needs both paths.
[Reader comparison](../../work/tickets/STA-172.json) and the
[frontend](../../work/tickets/STA-173.json) can use fixtures from R0.
[Qualification](../../work/tickets/STA-176.json) joins all three branches.
Stats owns the acceptance records. Cite matching usr revisions and observations
for every launcher, hook, lane and provisioning change before closing its ticket.

### Keep collection independent of clients

Try a two-second process interval. Reserve a cheap pressure check and heartbeat
at least every two seconds while scheduled. Test a one-second pressure check
only if it improves delivery within budget. Share readings where semantics match.
Preserve the existing host interval, rate windows, queue and STB2 bytes.
Bound history by process count, bytes and elapsed time. Skip missed ticks.
Expose dropped coverage. Slow subscribers, disk writes and upload retries must
never hold the sampling loop. Reset windows after sleep, boot changes, counter
regression or excessive gaps. A missing observation cannot prove recovery.

### Keep warnings available under contention

Carry forward the independent readers and one outstanding read per source in
[mactop’s coordinator](https://github.com/joshuarli/mactop/blob/bd02244d46e98adc7e0b7bbd09c6841a0a6ab56d/Sources/mactop/Core/SystemMetricsCoordinator.swift).
Use fixed-capacity histories as in its `MetricHistory.swift`. A stalled GPU
query must not occupy the last execution slot needed for pressure checks.
Bound worker counts and avoid waiting on locks held across system calls.

Reserve space at startup for pressure state, sample age, coverage and a compact
critical notification. Publish to a responsive supervisor without launching
a process, allocating a full snapshot, sorting processes, syncing the journal
or waiting for a slow client. Preserve the current critical state when ordinary
queues fill. Report lost transitions and reconcile from the current snapshot.
Keep the last verified owner and observation time visible as historical evidence.
If attribution is stale, send a host warning immediately and enrich it later
only when identity checks succeed.

When sampling overruns or memory runs low, drop intermediate UI frames, defer
optional detail and limit full scans. Continue checking known growing processes
and rotate a bounded share of work through new candidates to avoid starvation.
Show partial coverage and age per source. A fresh heartbeat alone cannot
establish that the pressure reader works. Resume detail gradually after
sustained recovery. Never replay missed sampling ticks.

### Serve local clients

Use a versioned Unix socket in a private directory, bounded messages, peer
credentials and per-user authorization. On Linux the service often runs as
`stats`. Prove access for each permitted user and isolate their details before
enabling it. Deny unsupported access. Keep host critical summaries anonymous.
Treat labels as untrusted display data. Limit length, escape controls and keep
raw arguments, environment, tokens and private paths out of notices and logs.

Proposed clients include `stats status --json`, `stats ps --group-by agent`
or `repo`, `stats warnings --active --json`, `stats warnings --follow` and
`stats explain --pid PID`. Resolve a PID to its current identity. A warning
must retain its original identity even when that PID now points elsewhere.
Show evidence, units, age, trend, attribution confidence and a safe inspection
step. The client detects a stale socket or heartbeat even when the collector
has stopped. Coalesce outages and report restoration once.

### Attribute only what the host can verify

Key each process by host, boot, PID and kernel start value at native precision.
Validate identities around reads. Capture parent identity, group, executable
basename, observed lifetime, CPU time, footprint or RSS, peak and available I/O.
Keep inaccessible fields absent. Distinguish disappearance from confirmed exit.

Have usr register a live root at launch before it forks where possible. Bind
the peer to a verifiable root and user. Carry opaque run, parent, session,
coordinator and lane IDs with bounded repository, worktree, branch, campaign
and expectation labels. Use agent-run records and subagent-bridge identity
checks. Treat an unregistered native session as partial coverage. Never
attribute on a shared checkout, executable or process group alone.

Prefer registered roots, then verified ancestry. Keep inference separate from
owned totals. Charge each process once to its nearest verified root and label
inclusive coordinator totals. Retain verified links across reparenting.
Revalidate same-boot checkpoints and registrations on restart. Unobserved forks,
conflicts and ambiguous reuse stay unknown. Use delegated cgroup v2 boundaries
where available. Report shared memory caveats and avoid adding cgroup totals
to their member RSS. Ownership grants no permission to signal a process.

### Send evidence at the right time

Start with critical OS pressure and sustained growth. Evaluate each valid
sample. The following values are calibration candidates.

| Signal | Initial interpretation |
| --- | --- |
| Critical Mac pressure | Notify immediately. Qualify Linux stall and reclaim evidence separately. |
| Growth above 512 MiB per minute in three consecutive minutes | Warn the owner of sustained growth. Include headroom and whether memory subsequently falls. |
| Above 15% of RAM for 60 seconds or 40% per run | Show a heavy consumer. Escalate with pressure, sustained growth or a declared budget overrun. |
| At least 90% of one CPU for five minutes | Suspect a spin only with a stalled progress signal the workload promised to supply. |
| Runtime overrun with negligible activity | Require an explicit deadline and exclude expected waits. |
| Live descendants after completion | Require confirmed run closure, retained identity and a grace period. Exclude declared detached services. |
| Rapid child growth or swap churn | Calibrate sustained fanout against expected parallelism. Require concurrent pressure for swap warnings. |

Keep the 16 GiB disk notice and cleanup authority in usr. Avoid duplicate
alerts. A quiet compiler may be doing useful work. Use legitimate builds,
linkers, test pools and waiting supervisors as negative controls. Count misses
and false alerts per rule and per session-hour before enabling wider delivery.

Store active episodes and a bounded transition journal with stable episode IDs,
severity, sequence, monotonic duration and wall time for display. Separate
opening, escalation, recovery and loss of evidence. Require sustained recovery
below a lower threshold to rearm. Preserve active state on rotation. A reader
whose cursor expired gets a gap and a current snapshot. Deduplicate by episode,
transition and recipient across hooks, supervisor delivery and reconnects.

Use the existing lane event channel for sanitized remote summaries from the
execution host. Deliver owner detail and coordinator summary only to verified
recipients. Send critical host conditions to affected sessions. Queue until a
supported boundary when asynchronous delivery is unavailable. Never wake idle
models, alter tool results, write into panes, kill processes or change admission.
Keep healthy hooks on a cheap local path without starting a CLI per tool call
if startup alone exceeds the budget.

### Reuse the frontend and measure the readers separately

Port the views to Rust instead of keeping the archived Swift sources (owner
decision, 2026-12-30: no dependency on the Swift toolchain). Preserve the layout,
formatting and interaction of `StatusItemViews.swift`, `MetricPopups.swift`,
`MetricCharts.swift`, `MactopFormat.swift` and `MactopApp.swift`, including the
SIGTERM and SIGKILL buttons, which act only on a click. Retain source attribution.
Replace the metrics coordinator with a Stats snapshot adapter. Compare fixture screenshots and interactions for CPU,
RAM, GPU, network, history, top processes, pause, wake and compact layouts.
Add warning history, disk space, owner grouping and individual process details.
Show stale values with age. Defer private per-process networking.

Ship a separate accessory AppKit executable with the Mac release and a user
LaunchAgent. No bundle or external runtime is required by the design. Verify
that on the target OS. Pause and quit affect only the viewer. Use two-second
renders where fresh samples exist. Measure the cost of any faster aggregate
reads needed for chart parity.

Compare release builds on the same Mac with identical permissions, visible
processes, workload, intervals, history and output coverage. Pin OS, toolchain
and revisions. First count reads, subprocesses, bytes and allocations.
Use the archived headless benchmark and Stats `--bench` as starting points.
Their defaults measure different work. Isolate CPU, memory, GPU, network and
process readers, including restricted access and fallback paths. Compare
counter definitions and freshness before cost. Decay averages cannot establish
interval CPU parity.

Interleave warmed trials and report spread, CPU time per sample, wakeups,
peak and steady footprint, missed ticks and p95 latency. Follow the host
performance gate for quiet and busy runs. Measure the complete collector and
AppKit with menus closed and open separately. Record a decision per reader.
Adopt a technique only when coverage and accuracy hold, gains exceed variation
and the integrated result still wins. Keep existing readers for inconclusive
comparisons. This comparison leaves the paused server research untouched.

### Qualify the release

These are proposed gates. No baseline or result is claimed.

| Measure | Target |
| --- | --- |
| Healthy idle collector CPU | Below 0.5% of one core |
| Added collector memory at 1,000 processes | Below 16 MiB |
| Menu bar footprint | Below 40 MiB |
| Incremental healthy hook p95 | Below 5 ms |
| Rule eligibility to supervisor receipt p95 | Below 5 seconds locally, with model-boundary delay recorded separately |
| Local warning storage | At most 32 MiB including rotation |
| Healthy model calls and tokens, PID reuse errors, automatic terminations | Zero each |

### Prove delivery under CPU and memory pressure

Run this gate for the first Mac milestone and repeat on both platforms before
rollout. In R0 pin CPU scheduling limits, available memory, process counts,
duration, repetitions, safety cutoffs and per-queue caps. Use deterministic
fault injection first. Verify resource limits on isolated disposable hosts
or guests with an external stop mechanism. Use natural contention for evidence
on the shared Mac. Never manufacture host-wide exhaustion there.

| Condition | Required observation |
| --- | --- |
| CPU contention | Delayed optional readers never overlap. The supervisor receives critical warnings while a tool is still running. |
| Memory pressure | Exhaust optional buffers and deny nonessential allocations. Critical state remains readable and memory stays bounded. |
| Combined contention | Repeat with process churn, upload stalled, journal blocked and a slow subscriber. A second responsive subscriber still gets the warning. |
| Suspension or termination | A running observer flags stale pressure or disconnection. On resume or restart, show the gap and reconcile active warnings without false recovery or duplicate presentation. |

Use an independent observer and a common monotonic clock on the execution
host. Start timing at the injected pressure transition or independently
observed rule eligibility, including sampler delay. Stop at supervisor receipt.
For each schedulable profile require zero missed sustained critical episodes
and p95 below five seconds. Report maximum delay, sample age, dropped work,
peak footprint, queue high-water marks and time to recover. Count missing
receipts as failures. Check that repeated cycles show no accumulating backlog
or memory growth. Compare menu interaction and warning age with popups open
and closed. Keep the same gates when choosing faster readers.

No local process can guarantee a deadline while the entire host is suspended
or starved of CPU. Test that case separately. At the first opportunity to run,
show stale data until a fresh read succeeds. Record the blind interval.

### Soak and rollback

Run seven consecutive days on each platform with actual autonomous sessions.
Record sample gaps, attribution coverage, restarts, stale periods, alert counts
and delivery tails. Verify that UI loss, blocked HTTPS, a full journal and a
disconnected worker leave unrelated work intact. Test rolling back hook, viewer
and collector independently. Disable new consumers first on incompatibility.
Keep ordinary telemetry working throughout.

## Alternatives considered

A hook-only monitor misses the longest commands. A backend alert depends on
connectivity. Independent UI readers duplicate work and can disagree about
ownership. Moving the collector to XSH first delays protection until the pilot
covers macOS. Uploading raw process snapshots increases exposure and volume.

## Open questions

Which native harnesses can register a root before spawn and receive an event
during a command? Which restricted Mac counters are reliable at the proposed
cadence? Can a Linux service verify each user without extra privileges? R0
records the coverage matrix. The Linux trial and reader comparison resolve
platform gaps before rollout.

## Decision

Proposed for implementation review. The archived frontend is the starting
point. Backend changes require comparative evidence. This plan authorizes
no execution, deployment or fleet changes.
