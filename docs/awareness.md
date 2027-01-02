# Agent resource awareness

The Rust agent runs one local collector beside the existing host sampler. It
observes host memory pressure and per-process memory/CPU every two seconds and
serves them over a private Unix socket to CLI clients, agent hooks and the
menu-bar viewer. Collection and delivery do not depend on uploads, the network,
the menu bar or the Threadripper receiver. The host wire format, sample
interval, queue and STB2 fixtures are unchanged.

The contract and acceptance gates are in
[STA-167](rfc/STA-167-resource-awareness.md). This page records the portable
model, local API, R0 measurements and the procedures for measurement, soak and
rollback.

## Identity and evidence

A process identity is `{ pid, start }`, where `start` is the kernel start value
in the reader's native precision: microseconds since the epoch on macOS
(`pbi_start_tvsec`/`pbi_start_tvusec`) and clock ticks since boot on Linux
(`/proc/PID/stat` field 22). PIDs are never identity on their own. On macOS a
process that started before the scan did held its PID through every read; for a newer
one the scan checks the start value again after reading the counters. On Linux it reads every
field through one open `/proc/PID`, which cannot reach a later process with the same
PID. A changed PID or failed read is reported as denied/missing coverage, never as a
new process with zero usage. A process belongs to its effective user on both systems.
Peak memory is reported on Linux only, for processes of at least 256 MiB. A process is
named by its executable; on macOS one named after a version, as in
`claude/versions/2.1.0`, gets its program's name instead. The version stays
when the executable has been deleted, as an update may do, and on Linux, where the
service may not read another user's executable path.

A warning has a stable episode `id`, rule, severity, sequence, monotonic and wall
times, `subject` (when process-scoped), bounded owner labels, and `evidence`.
Evidence keeps missing fields absent: `observed`, `baseline`, rate, threshold,
unit, sample age and trend are explicit. An inaccessible field is not zero.
`confidence` is `verified` when the subject is a registered root or its verified
descendant, `partial` when no owner is known, and `host` for host-wide warnings. A PID reused by a different kernel start never
inherits an old warning or owner.

Ownership comes only from explicit registration or verified ancestry in the
current scan. An unregistered process is `unknown`. Labels are bounded to 128
bytes, controls are rejected, and raw arguments, environments, tokens and
private paths are never collected. `register` and `unregister` take a process
scan after the request arrives and decide from it: the root must be running
under the peer's user, and the peer must be the root or its descendant. At most
256 roots are registered at once; the next one is refused. A registration and
its recorded ancestry last as long as any descendant is observed, so a worker
reparented after its launcher exits keeps its owner. A process whose launcher
exits before a scan sees both, as with `sh -c 'worker & echo'`, has no observed
ancestry: it stays `unknown` and only the host view shows its growth. Concurrent requests share
one scan; at most 32 wait for it, for 3 seconds, and the rest are refused. Process
groups, executables and shared checkouts are not attribution evidence.

## Rules and transitions

Active rules include the following conditions.

- `active_after_completion` opens when a verified descendant of an explicitly
  completed run continues after its root exits, holding at least 1 GiB and
  using at least 90% of one CPU together for a continuous minute. Losing
  either reading ends the observation without claiming recovery. The alert
  asks for investigation. Stats never terminates the process.

- `host_pressure_critical`: macOS `kern.memorystatus_vm_pressure_level` critical;
  Linux PSI memory `full avg10 >= 10`, or `some avg10 >= 20` while `MemAvailable`
  is below a fifth of `MemTotal`. The second condition is needed because `full`
  excludes time in which any task runs, so CPU-bound processes hide a stall from
  it. The Linux reader reports `unknown` when PSI is unavailable.
  The `awareness_contention` example checks both thresholds in a disposable VM; they
  are not yet qualified on production hosts.
- `process_memory_growth`: three consecutive 60-second windows above 512 MiB per
  minute, measured from the process memory source (macOS physical footprint,
  otherwise resident memory). Recovery requires two sustained low windows below
  the lower threshold. A missing observation cannot prove recovery.

Critical pressure opens immediately and stays active through `unknown` reads. It
recovers only after the configured sustained normal interval (30 seconds).
Pressure or process-read failure marks an active episode stale and emits one
`lost` transition; a later fresh observation emits `escalation` without opening
a duplicate episode, and each further loss emits `lost` again. An unread or
`unknown` pressure sample restarts the recovery interval. When successful scans
have not listed a growing process for 120 seconds, its episode closes with
status and transition `ended`, which is not a recovery. Growth windows reset on
gaps, sleep, unreadable memory or boot change, and time without scans counts
toward those 120 seconds only up to the gap limit (15 seconds per gap). A restored same-boot checkpoint reconciles active episodes against
the new scan without duplicating `opening`.

Transitions (`opening`, `escalation`, `recovery`, `lost`, `ended`) are
stored in a bounded journal (256 transitions) with sequence numbers. Each
collector start continues in an unused sequence range, no lower than the wall
time in microseconds, so the cursor of an event lost in a crash or an earlier
boot is not mistaken for a current one. The one exception needs the wall clock to
be set back and the collector to crash before its first checkpoint. `--after N`
replays events after `N`; a cursor the journal cannot continue from receives
`gap_from_sequence` and the current active snapshot. A subscriber that cannot keep up gets that same
gap and snapshot, is disconnected, and is counted in
`coverage.subscriber_dropped`. Unrelated responsive subscribers continue
receiving events.

A follow stream sends a heartbeat every 5 seconds. The first frame and each
heartbeat carry `stale`, which is true when the collector has no usable pressure
or process sample from the last 10 seconds, plus sample ages in `coverage`. The
first frame also carries `cursor`, the sequence to resume from. A client treats
a closed stream or 30 seconds of silence as a lost collector, never as healthy.
`stats warnings --follow` prints one `freshness` line when that state changes
and reconnects from its cursor until its output closes; it exits non-zero only
when the first connection fails.

## Diagnostic signals

`stats ps`, `stats explain` and `stats status` also show signals. They are never
sent to an agent and open no episode, because each one describes healthy work as
well as a fault:

| Signal | Shown on | Condition | Healthy work that looks the same |
| --- | --- | --- | --- |
| `heavy_run` | the registered root | its processes hold more than 15% of memory for a minute | a large link step or test pool |
| `crowded_run` | the registered root | more than four live processes per CPU for a minute | a wide test pool |
| `sustained_cpu` | the process | at least 90% of a CPU for five minutes | a long compile |
| `outlived_run` | the process | its registered root exited a minute ago or more | a detached service |
| `swap_churn` | the host, macOS only | 512 MiB per minute swapped in and out throughout a minute of raised pressure | reopening idle applications |

The memory of a run is the sum over its processes, each charged to its nearest
registered root. On Linux that counts shared pages once per process. When the
root has exited, only `outlived_run` is shown. An interval ends at the last sample
and restarts after a gap in the scans. Linux reports no level between normal and
critical, where the pressure warning already says more than `swap_churn` would.
On a shared socket, a process in another user's run shows only `sustained_cpu`.

### Workload reports

Use `stats register --pid PID --run ID --state running --timeout-seconds 1200 --output-bytes 0`
from the launcher. Repeat with the same owner labels and timeout as the output
count advances. Finish with `--state completed` or `--state timed-out`. Both
timeout and output count are optional. The local socket accepts an optional
`workload` object on registration with `state` (`running`, `completed`, `timed_out`),
`timeout_seconds` and `output_bytes`. The collector anchors the deadline to
the first running registration. A changed deadline, decreasing count or
update after completion is rejected. A timeout alone cannot trigger the
completed-run warning.

After the deadline, the root's `deadline_exceeded` signal shows milliseconds
overdue in `held_ms` and milliseconds since the last reported output change
in `observed` when available. Silence can be normal during a compile. Neither
this signal nor CPU utilization proves a spin. The thresholds for the new
warning await production qualification. Upgrade local readers before enabling
workload reporting. The host ingest format is unchanged.

At usr `5299960c`, unbounded local Codex and agy runs report increases in
event bytes every ten seconds. Timed local runs keep their runtime timeout
and send the initial and final counts. Remote Codex and agy send the
requested deadline as a hint. Their tmux script does not enforce it. Tmux
turns report start and completion in order. Claude can keep a pane open
after reporting completion, so the exited-root condition can delay the
combined alert. None of these reports contains command text or event data.

### Labeled workload replay

On December 31, 2026, all 13 tests in `awareness::signals` passed on macOS
and Linux (Threadripper). Reproduce with `cd agent && cargo test --locked --lib awareness::signals`.
The table counts labeled synthetic traces per platform. A positive means the
named signal or warning was expected. Each diagnostic trace also checks for
unexpected automatic warnings at every scan.

| Expected result | Positive | Negative | False positives | Misses |
| --- | ---: | ---: | ---: | ---: |
| Aggregate memory signal | 1 | 2 | 0 | 0 |
| Process count signal | 1 | 2 | 0 | 0 |
| Sustained CPU signal in the CPU replay | 1 | 3 | 0 | 0 |
| Surviving descendant signal | 1 | 3 | 0 | 0 |
| Swap churn signal | 1 | 3 | 0 | 0 |
| Deadline signal | 3 | 2 | 0 | 0 |
| Growth warning | 1 | 2 | 0 | 0 |
| Active descendant warning | 1 | 4 | 0 | 0 |

The deadline cases include a blocked command, a silent spin and a build
with advancing output. All three exceeded the declared budget. Only the
build had recent progress. A command exactly at its deadline and one with
no deadline showed no deadline signal. There is no classifier for blockage
or spins. Swap input is synthetic on Linux.

At production thresholds, growth of 512 MiB/min for three minutes opened
one warning. A byte less per minute or a two-minute burst stayed quiet.
The surviving worker at 1 GiB and 90% of one core warned after a minute.
Reducing either reading, reporting a timeout or leaving the run in progress
suppressed it. These tests call the tracker with simulated samples and
exercise no process control or admission policy. Field error rates still
require the two production soaks.

## Local API

The default socket is `$XDG_RUNTIME_DIR/stats/awareness-v1.sock` (must be an
absolute path) or `$HOME/.local/state/stats/awareness-v1.sock`. The parent is
created mode `0700`, the socket `0600`, and non-socket/symlink paths are
refused. On macOS peer credentials use `getpeereid` plus `LOCAL_PEERPID`; on
Linux `SO_PEERCRED`. Requests from another UID are rejected, except on a shared socket (below). Requests are
newline-delimited JSON bounded to 16 KiB and must arrive within 2 seconds in
total; responses are bounded to 1 MiB. At most 64 connections are served at
once, of which 24 may follow and 32 may wait for a process scan; a refused connection receives an explicit
`awareness server is busy` error.

A Linux service runs as its own `stats` user, so the agents it should warn could
not reach a private socket. With `STATS_AWARENESS_SOCKET` set to an absolute path,
as the OpenRC and systemd units do (`/run/stats/awareness-v1.sock`), the collector
serves every local user there. The directory must exist, belong to the collector's
user and be writable by nobody else. Each user reads host-wide pressure, coverage
counts and warnings, but only its own processes and those that run under its
registered sessions, such as privileged children, with the warnings about them.
Owner labels and registrations are shown only to the user who registered them, who
alone can remove them. Root and the collector's user read everything. Clients use this socket when no collector
of the user's own answers. The connection, follower and registration limits are
shared by all users, so one user can exhaust them, and can keep process scans
running back to back with registration requests. A peer in another PID
namespace is refused when the collector cannot see its PID.

Every request has `{ "version": 1, "op": ... }`. CLI options:

```sh
stats status [--json] [--socket PATH]
stats ps [--json] [--group-by agent|repo] [--socket PATH]
stats warnings [--json] [--active|--all] [--follow] [--after N] [--pid PID] [--socket PATH]
stats explain --pid PID [--json] [--socket PATH]
stats register --pid PID [--start N] [--run ID] [--agent NAME] [--repo NAME] \
  [--worktree PATH] [--branch NAME] [--campaign NAME] [--session ID] \
  [--parent ID] [--lane NAME] [--coordinator ID] [--socket PATH]
stats unregister --pid PID [--start N] [--socket PATH]
```

Operations are `status`, `ps`, `warnings`, `explain`, `register`, `unregister`,
`host` and `follow` (server streaming). Status includes pressure level, age, stale flag,
coverage counters (listed/observed/denied/attributed, scan time, ages, dropped
journal/subscriber, skipped ticks) and active/recent warnings. `ps` returns at
most 512 observed processes with owner, attribution and age. `explain` resolves a
PID to its current identity and evidence; if the PID disappeared it fails
instead of inventing a process.

`warnings --pid PID` is the query for hooks and supervisors. It returns active
host-wide warnings plus those whose subject is `PID` or its verified descendant,
so a launcher sees its workers' warnings and an unrelated session does not. With
`--after N` it replays the events that concerned `PID` when they happened, so an
episode that began and ended during one long tool call is still delivered. The
response also carries `stale`, `cursor` and the registration that owns `PID`: its
own, or its nearest registered ancestor's. It reads collector state only and
never starts a scan.

`host` gives a local viewer cumulative CPU, network and GPU counters and the memory
breakdown, so the viewer needs no readers of its own. It has no CLI
command. Nothing is read until a viewer asks, viewers share a reading for one
second, and a group the host could not read is absent. While a read is running,
other viewers get the previous reading with its `age_ms`, so a stuck reader holds
one connection. A collector that predates the operation answers `ok: false`.
Rates come from the difference between two readings; a counter that went down is
a gap.

## Portable behavior examples

The agent unit tests are executable examples. Expected recipient sets are:

| Situation | Owner / subject | Recipients |
| --- | --- | --- |
| Growth under a registered run root | verified descendant, nearest root owner | that run's supervisor/owner; coordinator receives summary |
| Host critical pressure | host, no process subject | every active verified session on the host |
| Unregistered worker growth | unknown subject, no verified owner | host/supervisor summary only; no guessed owner |
| Process disappears during warning | retained original identity, `lost` and stale, then `ended` | warning recipients once per transition; no recovery claim |
| Cursor expired after rotation | current state | reconnecting subscriber gets gap + active snapshot, deduplicated by episode/sequence |
| Collector stops or socket disappears | latest observation retained | client detects stale/disconnect; reconnect gets snapshot/gap |
| PID reused (different `start`) | new identity | no inheritance of owner or episode |

A representative CLI explanation after registration:

```text
$ stats register --pid 1234 --run run-42 --agent worker --repo stats
registered pid=1234 start=1700000000000000 owner=run-42
$ stats warnings --active
status=active severity=warning rule=process_memory_growth transition=opening confidence=Verified seq=3 id=... subject=[pid=1234 start=... name=linker attribution=VerifiedDescendant] owner=[run=run-42 agent=worker repo=stats] evidence=[metric=memory_growth observed=... baseline=... rate_bytes_per_min=... threshold=... unit=bytes_per_minute sample_age_ms=0 trend=rising] inspect="stats explain --pid 1234"
```

Exact labels depend on the live registration. `stats warnings --json` emits the
same structure plus policy fields.

## Persistence and failure behavior

Changes are checkpointed atomically to `awareness-state-v1.json` beside the
socket (mode `0600`, 2 MiB cap, symlink/non-regular files rejected). The oldest
journal entries are dropped when it would exceed the cap. It stores active
episodes, registrations and the ancestry below registered roots; a change that
only adds ancestry is written at most every 30 seconds and on clean shutdown. A checkpoint is used only when its boot identity matches the current
boot. A missing or mismatched checkpoint starts clean and cannot claim old
ownership. Checkpoint writes are coalesced by a writer thread and never run on
the sampling or pressure path; failed writes are retried with a delay that
doubles from 2 to 30 seconds. A full or failing disk loses only future
checkpoint progress; the live collector, warnings and local API continue.

The pressure and process readers run on independent threads, one outstanding
read per source. Missed ticks are skipped and counted, never replayed as a
burst. The sampling loop takes a short state lock; slow clients have their own
bounded 32-event channel and network writes happen outside the lock. Full scans
are capped at 512 returned processes (`ps`) and process state is bounded by
retention pruning; checkpoint and journal sizes are bounded.

## R0 host record (2026-12-30, Mac17,7)

- Host: macOS 27.3.0 arm64, Apple M5 Max, 18 CPUs, 48 GiB RAM (51,539,607,552
  bytes), page size 16 KiB. Host boot UUID recorded through the existing Mac
  boot identity source.
- Installed service: `~/.local/bin/stats` 0.1.0 under LaunchAgent
  `xyz.17166969.stats` (`~/Library/LaunchAgents/xyz.17166969.stats.plist`,
  runtime PID 944 at measurement). Candidate worktree binary reported
  `stats 0.1.0` from commit `2d47d036`; **candidate and installed versions are
  identified independently** and must not be conflated in later qualification.
- Toolchain: rustc/cargo 1.102.0-nightly (2026-11-08), Swift 6.4.2. Existing host
  telemetry and fixtures remained unchanged.
- Visibility: a candidate smoke run with upload pointed at closed
  `127.0.0.1:9` reported 658 listed processes, 385 observed, 273 denied and 385
  with both footprint and CPU evidence; pressure `normal`, scan age ~1 s after
  two samples. The service kept serving local status/ps/explain while the
  uploader failed with connection refused. Denied other-user processes remain
  explicit `processes_denied`; they are never presented as healthy/zero.
- Managed launcher/supervisor: usr `agent-run` launches lane processes and
  records run metadata; `usr-hook` is the native fast path for harness hooks.
  The live Mac milestone uses those components; exact usr revision and receipt
  evidence are recorded when the integration lands.
- Host policy: measurements run under the host performance policy
  (`~/.agents/instructions/performance.md`), including quiet/busy checks and
  interleaved warmed trials. Scratch and temporary state belong under the repo
  `.work/tmp`.

## Reader comparison with mactop (2026-12-30, Mac17,7)

**Decision: keep every current Stats reader and adopt none from mactop.** The
archived app at `bd02244` was built in scratch and measured against the release
agent on this Mac. The host was busy (load about 6), so the figures are paired
ratios, not budgets.

| Reader | mactop against Stats | Decision |
| --- | --- | --- |
| Process memory | 0.58 to 0.60 of the CPU time over two runs of 80 scans, but it reads usage without confirming identity | Keep: the saving is the start-time check that ownership and PID-reuse safety depend on |
| Process list from one `KERN_PROC_ALL` call | Median 1.18 and 1.42 times the current scan, spread 0.34 to 1.79. It names 728 processes instead of about 459, but truncates 196 names to 16 characters | Keep: no stable gain |
| Memory, swap and pressure | 0.024 ms per tick, but swap and pressure are cached for 5 s | Keep: older pressure delays warnings |
| CPU, network | 1.58 and 0.42 ms per tick; a whole Stats sample takes 1.26 ms (median) | Keep: no gain |
| GPU | 0.14 ms per tick from `IOAccelerator`, which defines utilization differently from the current `IOReport` reader | Keep: the outputs cannot be compared |

One Stats process scan takes 3.5 to 4.0 ms of CPU time for 728 processes. The
readers were not compared under contention: with nothing adopted, that result
could not change the decision. Repeat the comparison under contention before
replacing a reader.

## Contention profiles (defined before results)

These profiles use deterministic fault injection first and isolated disposable
hosts or guests for resource limits. On the shared Mac use natural contention
only; never manufacture host-wide exhaustion. Each profile records
repetitions, duration, safety cutoffs and queue caps before running.

1. **CPU contention.** Natural or isolated busy load at a fixed cap; assert
   optional readers do not overlap, pressure checks keep their interval, and a
   supervisor receives a warning while a tool remains blocked.
2. **Memory pressure.** Isolated guest or injected tracker/source with bounded
   allocation failure; assert optional buffers/queues can be exhausted while
   reserved critical state, freshness and memory bounds remain readable.
3. **Combined contention.** Add process churn, stalled upload, blocked journal
   and a slow subscriber; a second responsive subscriber must get the critical
   warning with bounded queues and no catch-up burst.
4. **Suspension/termination.** Stop or freeze the collector/observer; assert
   clients report stale/disconnect, then reconcile snapshot/gap on restart with
   no false recovery or duplicate opening.

Pass criteria are the STA-167 gates: zero missed sustained critical episodes in
schedulable profiles, p95 eligibility-to-receipt below 5 seconds (max delay and
sample age recorded), healthy idle collector CPU below 0.5% of a core, added
memory below 16 MiB at 1,000 processes, bounded disk state at most 32 MiB,
incremental healthy hook p95 below 5 ms, zero healthy model calls/tokens,
zero PID-reuse errors and zero automatic terminations. The results are below.

## Qualification results (2026-12-31)

**Not qualified yet:** neither seven-day soak is complete.

| Check | Where | Result |
| --- | --- | --- |
| Pressure, idle and with CPU load, process churn, a full journal and a slow subscriber | Linux VM, 2 CPUs and 1 GB | 30 of 30 episodes reported, slowest 1.9 s |
| The same | [macOS runner](https://github.com/joshuarli/stats/actions/runs/52871480888) | 60 of 60 reported, slowest 1.9 s |
| Memory growth, idle and with CPU load | both | Warned with the right owner while the child ran |
| Agent frozen, then killed | both | Readers saw stale evidence. The open episode survived the restart, after 5.2 s without evidence on Linux and 8.0 s on macOS |
| Live warning to a working agent, uploads failing | Claude Code and Codex on macOS, Claude Code on the Threadripper | Each session was told of its own growing process while the command ran |
| Shared socket, read by another user in a container | Threadripper | That user saw host pressure and its own processes only |
| Collector CPU, 711 processes | Threadripper | 0.32% of a core, down from 0.8% before each process was read once per scan |
| Collector CPU, 617 processes | macOS, quiet host | 0.31% of a core, and 0.35% for the whole agent; the collector used 0.48% before each scan was halved. Resident size 12 MiB |
| The same during a release and a debug build | macOS | 0.02 s of CPU for the whole agent in 6 s, 375 processes, no warning |
| Healthy hook, beside three others as Claude Code runs them | macOS, quiet host, 480 runs each | Median 2.1 ms more; p95 35.6 ms with it and 37.2 ms without |

The first macOS run failed: one warning took 28.4 s and another 5.6 s. The
LaunchAgent ran the agent in the background scheduling band. It is now an
interactive job, and an installed Mac needs the new LaunchAgent as well as the new
binary.

Host pressure on Linux needs PSI. Alpine's kernel builds it in but leaves it off
until `psi=1` is on the kernel command line. Without it the level is `unknown`,
status is always `stale`. Process attribution and growth detection still
work. The candidate's completed-run check also uses process data.

### Candidate Linux repeat

Stats `b8ea1cdf` passed the Linux agent suite and static x86-64 build.
The shipped-format binary had SHA-256
`c53732c90eec7a7a2bce67fcb1529d916bf42fae7d8590f7792a9a3192ef4329`.
Run `xsh tasks.xsh -- agent-build --agent-arch x86_64` and, from `agent`, run
`cargo run --release --example awareness_contention -- pressure 5` twice
and `cargo run --release --example awareness_contention -- growth 1` once.
Use the default VM mode. Never run these loads directly on a shared host.

The two completed pressure runs used separate 2-vCPU, 1 GiB KVM guests
with PSI enabled. An interrupted run was excluded. Of 30 critical episodes
all 30 arrived, with nearest-rank p95 0.85 s. The maxima by profile were
0.91 s for memory alone, 0.74 s with CPU load and 0.65 s with churn, a full
journal and a slow subscriber. All 1,430 status polls succeeded. Maximum
poll latency was 20 ms, pressure age 1,991 ms and process age 2,001 ms.
Neither 90-second healthy CPU interval triggered an alert.

Both runs also froze and restarted the agent. With those two extra episodes
per guest, each reported 17 distinct IDs and 17 openings. The first status
after resuming was stale in both runs. The observer counted one frame during
the first suspension and zero during the second. Both restarts preserved the
open ID across a 5.20 s observation gap. The slowest opening across these
additional scenarios was 1.95 s. In the 4 GiB growth run, alerts named the
live child and owner after 180.81 s without CPU load and 183.97 s with it.
Both owner queries succeeded.

See [the shared socket and SSH checks](integration.md#linux-lane-qualification-2026-12-31)
for a separate 4 GiB guest. All three [usr hook release archives](https://github.com/joshuarli/usr/releases/tag/usr-hook-release-61c1be4bcb40904540bfca6269dbdb2f46bfb95a)
matched SHA256SUMS. Isolated `sh sync tools usr-hook` installs at
`11e06a2e` matched the extracted Darwin ARM64 and Linux x86-64 binaries.
A synthetic completed-run replay through the published Darwin hook printed
one advisory, then stayed quiet on repeat.

### Candidate macOS repeat

The [ten-cycle pressure job](https://github.com/joshuarli/stats/actions/runs/53047111941/job/164260313678)
on December 31, 2026 detected 30 of 30 regular episodes across memory,
CPU plus memory, and combined contention. The largest regular delay was
1.81 s. Including suspension and restart, there were 32 distinct openings
for 32 induced episodes. Two status requests failed alongside 1,301
successful polls, one failure each under CPU plus memory and combined
load. The slowest successful poll took 4,325 ms. A subscriber receiving a
warning does not guarantee that a separate status query returns promptly.

On resume, pressure was 11 ms old and the process scan was 27,026 ms old.
The reply was stale. The harness now checks both sample times against the
resume time when a reply claims freshness, since the socket can answer
after both readers have refreshed. It compares the original warning
receipt with the independent sampler's timestamp after the existing hold.
The allowed 500 ms reference skew and 5 s delivery bound are unchanged.

The [growth job](https://github.com/joshuarli/stats/actions/runs/53052009474/job/164276443144)
reported both growing children and their owners while still running, at
182.71 s idle and 185.91 s with CPU load. Both owner queries succeeded.

The [viewer check](https://github.com/joshuarli/stats/actions/runs/53052009474/job/164276442971)
at `f0230da7` kept all 21 workers alive and observed pressure in all 74
loaded samples. The slowest of 20 clicks with a responsive collector took
1,866 ms. The slowest of 54 with a delayed collector took 1,887 ms.
Warnings reached the popup within 2,499 ms. Recovery took 1,211 ms.
No old reply appeared live, no request overlapped and no warning regressed.
The check includes locating the RAM control, pressing it and reading the
popup. Each press has only the remainder of the 2,000 ms budget.

Earlier trials saw intermittent accessibility failures, including a
[missing popup](https://github.com/joshuarli/stats/actions/runs/53047111941/job/164260313674)
and [delayed clicks and warnings](https://github.com/joshuarli/stats/actions/runs/53050449082/job/164271258441).
The viewer now creates buttons after AppKit launch, uses a solid backdrop,
refreshes immediately on opening and exposes the summary on the panel
and canvas. The passing run establishes a canary baseline. Check for
recurrence in real sessions, including under launchd.

## Soak, rollout and rollback

On December 31 both hosts fast-forwarded usr to [27ac10a4](https://github.com/joshuarli/usr/pull/529).
The installed hooks matched the extracted Darwin and x86-64 Linux binaries
of the [pinned release](https://github.com/joshuarli/usr/releases/tag/usr-hook-release-61c1be4bcb40904540bfca6269dbdb2f46bfb95a).
The previous binaries are in `~/.local/share/stats-agent/previous/20261231/`.

On `sentry` the collector from `35ad2829` and viewer from `f0230da7`
match the respective production sources at merge `4f77dbf3`. Their
installed SHA-256 digests are
`13922a9eefdff43680663f5e7f88184c63d5b98e058f63bab94a6e234524b015`
and `8e611ad0ab83d1dd6e09b0044d358b058a455f443d9f5ce8b0a7dcd18fcb45d1`.
The first fresh recorder sample for collector checksum `1962520840`
was 2026-12-31 23:23:16 UTC. Both hosts reported new receiver timestamps
after the collector restart. Both accepted running and completed reports
for one process identity and then unregistered it.

The first viewer restart with `kickstart` hit a launch constraint despite
a valid on-disk signature. Reloading the LaunchAgent succeeded. The previous
collector stayed up as its scan count advanced from 6,934 to 6,946.
The viewer then stayed up through collector replacement. With a second
viewer suspended and then terminated, the new collector advanced from
28 scans to 32 and then 34, with fresh status throughout. A real login
transition is still unverified.

For upgrades and rollback on this Mac, verify the staged binary with
`codesign --verify --strict`. Use `launchctl bootout` on the affected GUI
service and wait until `launchctl print` no longer finds it before
bootstrapping the existing plist. Bootstrapping while the previous process
is still exiting can return error 5. Replace each binary by rename in
`~/.local/bin`, retaining the saved copies. Confirm the PID, executable
digest and fresh `stats status --json` after loading.

Threadripper's [inventory](https://github.com/joshuarli/iac/pull/99)
selects `35ad2829fcf7`, rollback `ce6255eb02c1`. The running executable
matched the qualified static binary above. Running and completed reports
for the same process identity succeeded, followed by unregister. The
recorder captured checksum `1769085601` at 21:39:49 UTC. Host telemetry
is reporting, but pressure remains unknown. No Linux soak time counts yet.
Run the deployment command on Threadripper itself. IaC selects local
transport there, so running it elsewhere targets the wrong machine.

On 2026-12-31 from 01:50 through 20:52:07 UTC, the macOS recorder captured
38 samples of build checksum `2821336342`. None was null or stale. The
pressure and process failure counters and both drop counters were zero.
The last observation of PID 25383 was at 03:31:47 UTC. The next observation
was PID 982 at 19:32:01 UTC with a different boot ID. The missing 16 hours
cannot establish continuous service. The ten distinct growth episodes in
recent history still need session review. History can predate the sample.

The release gate requires seven consecutive days per platform with real
autonomous sessions, recording sample gaps, coverage, restarts, stale periods,
warnings, delivery tails and false alerts/misses. The Mac and Linux canaries
must also pass the contention matrix with production settings. A soak is not
complete until those days have elapsed; starting a canary is not a substitute.

A scheduled job on each canary appends one JSON line every five minutes to
`~/.local/state/stats-soak/samples.jsonl`: the build's checksum, the agent's PID, CPU
seconds and resident size, and the parts of `stats status --json` that show level,
coverage, counters and recent episodes. It is `~/.local/share/stats-soak/record`, run
by the LaunchAgent `xyz.17166969.stats-soak` on macOS and by the user's crontab on
Linux. To judge a soak, read the seven days after its start and look for gaps
between lines, a changed PID or build, `"status":null`, `stale` lines, and counters
that rose: `pressure_failures`, `process_failures`, `journal_dropped` and
`subscriber_dropped`. A sleeping Mac leaves a gap that is not a failure. Check each
warning in `recent` against the session it named. Remove the job and its files when
the soak has been judged.
Disable consumers (hooks, viewer) before incompatible collector changes and
keep ordinary host telemetry running. Roll back collector and hooks
independently; automatic process termination and admission changes are out of
scope.
