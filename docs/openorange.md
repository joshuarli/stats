# Stats on OpenOrange

This is the historical deployment and incident record. Lisa's OpenOrange and
Rivet runtime was removed on November 29, 2026. For active deployment and
recovery, see [Operations](operations.md#production-in-the-threadripper-guest).

## Host DNS (2026-11-24)

On Alpine hosts `unbound` owns `127.0.0.1:53`, so tailscaled cannot install
MagicDNS there. The shared `~/usr/host/dns/unbound.conf` forwards `ts.net.` to
`100.100.100.100`, and `~/usr/host/dns/resolv.conf` carries
`search tailcf741.ts.net`. This is what keeps the Lisa-to-Threadripper SSH
jumps resolving after a `~/usr` sync; do not remove either entry. Verified on
Lisa: `getent hosts threadripper` → `100.98.145.91` with
`nameserver 127.0.0.1` in `/etc/resolv.conf`.

## What runs

| Piece | Where |
| --- | --- |
| Image | `deploy/orange/Dockerfile`: Node 26.13.1 Debian (digest-pinned), the pinned `deploy/orange` closure (open-orange 1.0.2, rivetkit 3.1.2-rc.1), both Workers |
| Descriptors | `deploy/orange/generate.mts` derives `stats.jsonc` and `observe.jsonc` from the typed `cf/config` build output; Analytics SQL and the tail consumer are dropped with reasons |
| Durable state | `Installation` and one `ObservationStore` per service, as Rivet actors in namespace `stats-prod` |
| Access | The ingress asserts `Stats-Tailnet-Identity` with the per-app `GATEWAY_SECRET`; ingest and deploy markers keep their bearer tokens |

## Service telemetry

The Services view lists registered services with their health probe, CPU and
memory, and reads their native deployment markers and application events; the
former Projects routes redirect to it. Overview shows operation counts;
Requests shows the newest 50 events; Signals charts counts, reported HTTP
statuses and elapsed wall time. Errors retains issue triage and diagnostics.
Range and zoom apply within the seven-day event retention. Missing intervals
stay gaps. The API is `GET /api/observe/NAME/external/telemetry?from=MS&to=MS`;
totals cover the whole window while operation and recent-event detail are capped.

Stats captures HTTP status and time to response headers under bounded route
labels. It excludes health checks and application-event ingest, and records no
request URLs, query strings, headers or bodies. Cancelled requests have no
invented HTTP response status. Delivery runs in the request's
`waitUntil` with a five-second timeout and logs a bounded failure code; it does
not block the response or retry failed request events. Accepted events persist
in the observation actor. Other applications appear when they report events
through the producer SDK.

Cloudflare analytics, tail capture, deployment polling and cost views remain in
the Cloudflare adapter. The generated OpenOrange descriptors disable those
provider bindings; native views use application events without CPU or billing
estimates. Selecting a Cloudflare deployment with those capabilities enabled
restores its existing project views.

### Per-container resources on Lisa

OpenOrange starts each long-lived container under its own cgroup parent,
`/oo.slice/oo-ROLE.slice`, where ROLE is the unit or app name with `-` written
as `_` (`oolib.cgroup_slice` in Stuff's `deploy/openorange`). The parent
survives container recreation, so Lisa's agent lists each one in
`/etc/stats/agent.json` as `{"name": "NAME", "unit": "oo-ROLE.slice"}`; a
`NAME` that matches a registered service shows on that service's Resources
section, and every name shows on Lisa's host page. Registered services that are
not apps (`oo-engine`, `oo-store`, `oo-ingress`) carry no deploy markers.

## Deploy

```sh
make stats-deploy-check ORANGE_HOST=lisa
make stats-deploy ORANGE_HOST=lisa
```

The read-only check verifies local write authority, OpenRC's running
state, and the selected image's availability. It compares the selected
image reference, image ID, and persisted node version with the running
container. Reconcile a mismatch before deployment. If a standby
holds write authority, follow the failback procedure before deploying
on Lisa.
`make deploy` runs this check before its fixtures, Worker tests, agent tests
and agent builds. The deployment checks the state again before building.

The deploy script builds a committed tree, conditionally selects its image,
restarts Stats and runs health and live smoke checks. It displays elapsed
time, the current stage and its deadline. Silent commands print wait updates.
The full log is `.work/tmp/steps/worker-deploy.log`. `STEP_LOG_DIR` overrides
the directory. The log is private and rejects a symlink at the log filename.
Run `deploy/orange/deploy.sh --help` for the enforced deadlines.

Failure restores the previous image only after selection was acknowledged
and verified, while the observed release still matches this deployment.
Uncertain ownership requires inspection. Cancellation lets an in-flight selection or restart
finish within its deadline before rollback begins. Further cancellation
signals do not interrupt rollback. The command verifies the restored image
and runtime node version before re-raising the original signal.
If rollback cannot be verified, the command reports both errors and fails.
Command termination has a bounded grace after its deadline.
The host retains its image-conditional write contract. Deployment is not one
atomic transaction with a concurrent manual operator.

Every smoke HTTP request has a connection timeout and request deadline.
Dashboard requests also share the existing dashboard deadline. `make deploy`
runs the complete smoke inside app deployment once, then updates the agents.
The standalone `make smoke-deployed` command remains available.
Successful activations and healthy rollbacks are recorded through the shared
host's `oo record-deployment` helper. Provision the Stats service's protected
deploy credential on the host as described in
[deployment markers](https://github.com/laputa-systems/stuff/blob/main/deploy/openorange/DEPLOYMENTS.md).
Delivery failures retain the exact marker for `oo sync-deployments stats` and
leave the healthy app selected. Repeated releases after a rollback get a new
marker because the selected node version changes.
Read the selection with `ssh lisa doas -n /opt/openorange/bin/oo deployment stats`.
For manual rollback, conditionally select the previous image with
`oo set-image stats PREVIOUS --if-current CURRENT`, then restart `oo-app.stats`.
The actor schema migrates forward on start; rolling back an image across a
schema migration needs a restore.

### Deploying to the standby writer

While Threadripper's standby VM holds write authority, `make stats-deploy`
refuses Lisa. Deploy the committed tree to the standby instead:

```sh
make standby-deploy-check   # app identity, writer authority and runtime pins; changes nothing
make standby-deploy
```

Both need `STANDBY_SSH_CONFIG` (host alias `stats-standby`, jumping through
Threadripper with the pinned guest host key) and `STATS_ROLLOUT`, Stuff's
`deploy/openorange/bin/rollout`. Deploying also needs
`STATS_CHECK_HOSTS` (the comma-separated real host names) and `STATSCTL` for the functional check.

`deploy/orange/standby-deploy.mts` refuses unless the standby's running app is
its selected app, Lisa's recovery route names the standby as writer, and
`deploy/orange/package.json` and `pnpm-lock.yaml` match the selected runtime.
From a clean tree it runs the admission checks `build` (`build-context.sh`),
`collector-build` and `cloudflare-test` (`make cloudflare-test`, about two
minutes), assembles the app release (both Workers, their descriptors and the
collector) and stages it with `rollout stage --target-kind native-app`, which
changes no running state. It then writes a `stats-app-admission/1` receipt
binding the staged digest, the selected runtime digest and the check logs,
plus a policy, to
`~/.local/state/openorange/apps/<app>/<time>/`, and runs `rollout start
--target-kind native-app`. The policy allows 120 s for the restarted app to
pass the functional check (fresh receipts from all expected hosts), then requires
every check over a 120 s window, every 30 s. One lease covers
writer-authority recheck, activation, verification and conditional recovery; recovery reactivates the
previous app only while this run's candidate is still selected. Exit codes are
the controller's: 0 promoted, 3 rejected or recovered, 4 lease held, 5 needs
an operator. Journals are in `~/.local/state/openorange/rollouts/`. The
adapter, release layout and conversion are documented in Stuff's
[rollout transactions](https://github.com/laputa-systems/stuff/blob/main/docs/openorange-rollouts.md#stats-app-releases-native-app).
Admission establishes an admissible release, not a qualified or improved one.

App releases live in `/opt/native-rehearsal/apps/app-<hex>/`; `app/current`
selects one and `app/.open-orange` keeps runtime state. The first deployment
converts the in-place app and collector into the baseline release. Directories
under `/opt/native-rehearsal/releases/` are from the retired in-place
deployment script and are not used for recovery.

### Standby incident (2026-11-21)

Ingest returned 503 `storage_unavailable` from 02:10:51 to 03:33 UTC, and the
dashboard returned 502 from 02:53. Threadripper was saturated (load up to 68 on
32 cores) by unrelated builds and an 8.5 GB copy onto its disk. The Engine's
volume alarms were refused as overloaded, filled their frontier and kept
missing deadlines, and envoys could not register. Engine-only restarts relapsed
within seconds, and with the app stopped three Engine workers still spun. A
2-CPU cap on the Engine container did not let `native-stats` register within its
30 s limit. When host load fell to 12, the Engine went idle and one supervised
start under the guest lease recovered service, confirmed by synthetic ingest
with exact readback. Recovery order: stop `native-stats`, let the Engine settle
until its CPU drops, then start `native-stats` and `stats-infra-collector`,
each through `rollout lease run`. Stopping `native-stats` also stops the
collector, which needs it, and starting `native-stats` does not start it
again; after the 22:40 UTC recovery on 2026-11-21 infrastructure metrics were
missing until the collector was started at 23:15. The qemu threads were reniced to
`-10` at 03:01; that does not survive a VM restart. Follow-up is STA-135.

Since 03:45 the VM's OpenRC cgroup reserves its resources against host load,
set live and persisted in the `stats:recovery` unit in IaC
through `rc_cgroup_settings`: `cpu.weight 10000` (loose root-cgroup build
threads each weigh as much as a default cgroup, so at weight 100 the VM's four
vCPUs shared one build thread's share), `memory.min 5G` with
`memory.swap.max 0` (the host had swapped 600 MB of guest memory), and an
`io.latency` target of 10 ms on the disk that holds `stats.qcow2`, derived at
start because the controller rejects partitions.

A drill at 03:46–03:56 added 64 busy shell loops and repeated 8 GB direct
writes to the image's disk on top of other builds, holding host load at 76–81.
Every probe passed: public health answered in under 0.45 s, and synthetic
ingest with exact readback took 0.34–1.3 s, matching the unloaded baseline. The
Engine logged no warnings. Rerun the drill whenever this reservation changes.

At 03:57 the guest restarted with 8 vCPUs (`-smp 8`, previously 4), with 55 s
of downtime. Its Engine container `live-stats-engine` was created by hand on
2026-11-18. Its Docker limits are 3 GiB of memory and 4 CPUs (`docker update
--cpus 4`, set at 03:08), so the Engine cannot take the cores the app needs to
register. Recreating the container must keep both limits.

Since 2026-11-21 the container is declared in Stuff's
`deploy/openorange/standby/stats-engine.json`: image digest, entrypoint,
user, host networking, restart policy, CPU and memory limits, mounts, the
configuration file's content, listeners 6420 and 6430, namespace and guest
vCPUs. The admin token is declared only by name. Compare the guest with it
read-only:

```sh
deploy/openorange/bin/standby-engine inspect --host stats-standby \
  --ssh-config ~/.config/stats/standby/ssh_config   # in the Stuff checkout
```

It matched at 23:50 UTC. `standby-engine create-args --env-file FILE` prints
the `docker create` argv for the declared container, with the admin token
only in the env file; a locally created container from it has no container
drift. Replacing the live Engine still needs a journaled, conditional
replacement adapter, and recreation on a disposable guest has not run. The
exited `rollback-engine` container from 2026-11-18 is not part of it.

### Load contention (2026-11-25)

Threadripper ran at load 74–99 on 32 cores from unrelated Chromium and `xsh`
builds. `/` and `/health` answered 200, but `/api/v1/hosts` returned 503 after
5 s with `depot.request_deadline_exceeded`. The guest Engine was at 394% CPU
with `volume alarm callback failed`, `command_capacity` and
`filesystem_overloaded` refusals, and `refusing envoy connect that storage
could not register`; `native-stats` logged the same depot deadline. This is the
STA-135 loop, not plain CPU starvation: the Engine spins while registration
keeps missing deadlines. At 04:06:52 UTC the writer VM exited; the host
`stats-recovery-vm-watchdog` restarted it (1 of 3 within 3600 s). After boot
`native-stats` still missed RivetKit's 30 s registration limit and the site
stayed 502. Its supervisor kept retrying without limit, as STA-138 requires.

The documented 03:01 renice was lost at the 03:57 VM restart, so the running
VM and all 28 of its threads were reniced to `-10` live. The persistent part
now lives in `start_post()` in
the IaC-owned `/etc/init.d/stats-recovery-vm`: each start re-nices every qemu thread, so a
watchdog restart restores the priority that the 03:46 drill validated. No
process was stopped to apply it.

The declared `storage.log_shard.max_disk_bytes` (1 GiB) and
`storage.cold_store.disk_cache_bytes` (512 MiB) were already present in
`/opt/native-rehearsal/live-engine.json` (mtime 2026-11-22 16:00), and
`standby-engine inspect` reported no drift. An `apply-engine-config.sh` attempt
therefore found the configuration already applied and changed nothing; it
recorded a `failed` receipt only because this Linux host has no `shasum`, so the
driver's digest pipeline silently produced an empty hash.

Recovery under `rollout lease run`: stopped `native-stats` and the collector,
restarted the Engine (it relapsed to about 400% CPU within seconds), then
started both services again (the app still missed RivetKit's 30 s limit). Three
bounded trials, each staged with a backup and reverted after about 75 s, did
not clear the loop: an 8-CPU Engine cap (spin stayed near four cores),
`storage.command_timeout_ms: 30000` and
`storage.max_background_cold_reads: 16`. All three were reverted; the Engine is
back at its declared 4-CPU/3-GiB limits with the declared configuration, and
the writer VM's threads are at `-10`. Current Engine logs show tablet
maintainer fencing, repeated volume unload/reload and a near-capacity alarm
frontier. The root cause remains STA-135. A 20 s perf profile of the spinning process
(99 Hz, both frame-pointer and DWARF unwinds) put the dominant userspace cost
in SlateDB row-iterator initialization (`slatedb::sst_iter::FilterIterator::init`),
`sqlite_prefetch::overflow::OverflowMap::covering`, repeated
`BTreeMap<u32, …>::insert`/`remove`, `depot_fs_core::keys::slatedb::decode_key`,
`foundationdb_tuple::pack::parse_slice` and `rivet_topology::Topology::permits_worker`.
That is a read/decode-heavy loop, not an idle epoll or futex wait, and explains
why no command-timeout, cold-read, alarm-slot or CPU-cap lever changed it.

The site recovered at about 08:34 UTC after roughly 19 minutes of unlimited
supervised app retries: `/`, `/health` and `/api/v1/hosts` returned 200, a
synthetic `check ingest` passed all seven steps with exact readback and no
warnings, and all five expected hosts had fresh receipts. Engine CPU fell from
about 394% to 30–160% with the app registered. No data was replaced: the
temporary 2026-11-22 depot restore was reverted and the client-side RivetKit
timeout patches were reverted. The Engine container is the declared image with
its declared configuration and 4-CPU/3-GiB limits; its recreation also restored
the hand-created container's `--read-only`, `no-new-privileges` and
`/var/lib/rivet` tmpfs flags, which the generated create argv omitted. Rerun
`deploy/orange/recovery/contention-drill.sh start` after the renice persistence
change and a real repair of the spin.

### Recreating the standby guest

`deploy/orange/recovery/guest/` is the tracked build of this guest: package
list, the `native-stats` unit and `provision.sh`, which restores a sealed
capture onto a fresh Alpine 3.24 cloud guest without network access and
installs the declared Engine, runtime and app. `recreate.sh` runs it on a
disposable guest and checks real host freshness, the app identity and Engine drift
before and after a reboot. The expected hosts must deliver to the isolated guest. It has not passed end to end yet, and
it must not run on the host whose disk holds this writer
([record](../bench/results/2026-11-22-guest-recreation/README.md)).

The `native-stats` unit overrides the guest's `rc.conf` limit of 5 respawns per
30 minutes. It retries without limit, with delays growing from 5 s to 60 s, so
a slow Engine recovery cannot leave the app stopped. A running supervisor keeps
the arguments it started with, so a changed unit takes effect at the next
service start. `deploy/orange/recovery/guest/test-native-stats-respawn.sh`
checks this policy under the guest's OpenRC version and needs Docker.

### Standby operations record (2026-11-20)

- **Access.** The guest key, pinned host key and SSH config live in
  `~/.config/stats/standby/` on the workstation; `make standby-deploy` uses
  them.
- **Reboot.** `rc-service stats-recovery-vm stop` shut the guest down
  gracefully, `qemu-img snapshot -c pre-reboot-20261120 stats.qcow2` recorded a
  rollback point, and `rc-service stats-recovery-vm start` booted it. Docker,
  the Engine and `native-stats` started unattended (`native-stats` respawned
  once while the Engine settled); the public health route answered after 76 s,
  the release was unchanged, and all five hosts reported again. Delete the
  internal snapshot at the next planned stop (`qemu-img snapshot -d
  pre-reboot-20261120 stats.qcow2` with the guest down), since it grows the
  image.
- **Deployment markers.** Lisa's relay at `172.29.80.20:8080`
  also forwarded
  `POST /ingest/services/NAME/deployments`, which Stats authenticates with the
  service deploy token. OpenOrange's `record-deployment` and `sync-deployments`
  deliver again; the queued Discover and Wine markers were drained.
- **Outage (13:51–15:41 UTC).** The guest's qemu process exited around 13:51
  (last `stats.qcow2` write; OpenRC reported `crashed`; no OOM or qemu
  segfault in the host log at that time, so the cause is unknown). Lisa's
  `oo-stats-live-tunnel` and `oo-stats-direct-tunnel` then could not
  reconnect: udhcpc's 07:50 lease renewal had replaced `/etc/resolv.conf`
  with `nameserver 10.0.1.1`, tailscaled did not repair it as it had at
  19:50 the day before, and `threadripper` stopped resolving. The open
  tunnels hid this until the guest died. Public health returned 502 for
  about 1 h 50 min and nothing alerted. Recovery: `qemu-img check -U` found
  no errors, `rc-service stats-recovery-vm restart` booted the guest
  (`native-stats` listening with 2 Workers after about a minute),
  `tailscale set --accept-dns=false` then `--accept-dns=true` on Lisa
  restored MagicDNS, and health answered 200 at 15:41:34 on release
  `accd14a0364c`. Lisa's `/etc/udhcpc/udhcpc.conf` now sets
  `RESOLV_CONF="no"` (original kept as `udhcpc.conf.pre-20261120`) so
  renewals leave tailscaled's file alone. Agents buffer about four minutes,
  so samples from most of the window are lost and read as gaps. STA-130
  tracks guest supervision and independent alerting.
- **Crash watchdog.** `deploy/native/stats-recovery-vm-watchdog`
  (deployed by `make recovery-deploy` as
  `/opt/stats-recovery/current/stats-recovery-vm-watchdog`, run by the IaC-owned
  OpenRC unit `stats-recovery-vm-watchdog`, default runlevel) checks
  `stats-recovery-vm` every 30 s. Only an OpenRC `crashed` state triggers it:
  it copies `console.log` to `console.log.crash-EPOCH` (newest five kept),
  restarts the VM, and gives up after three restarts within an hour, logging
  through syslog tag `stats-recovery-vm-watchdog`. A stopped VM stays stopped,
  so planned stops and the graceful guest poweroff are unchanged.
- **Service telemetry.** Since 2026-11-21 the `stats` service is assigned to
  `threadripper` with unit `openrc.stats-recovery-vm`. Threadripper's agent
  (`/etc/stats/agent.json`, previous copy `agent.json.pre-services-20261121`)
  reports that cgroup as `stats`, so its CPU and memory cover the whole guest,
  Engine included. It also reports `agentctl-node` from `openrc.agentctl-node`.
  On failback, move the service and the agent entry back to Lisa.
- **Failback.** Native Stats on Lisa with its own Engine remains a planned
  migration: production units, the ingress move, a soak and a fenced handoff
  are still gated in [native Lisa](roadmap.md#campaign-native-lisa-deployment). Until then the standby is
  the supported writer, and `stats-prod` on Lisa keeps its 17 stranded actors.

### Runtime release record (2026-11-20)

The standby writer runs runtime release `rt-3abd20d29960` (closure
`sha256:3abd20d2996009547bc188653d6d7607203f67cdc3d92c967afceaa7b1b51151`):
the repository closure with `open-orange@1.0.2-laputa.1` from the Stuff npm
registry, which is upstream `1cabf2e` plus the per-Worker metrics patch
(tarball `sha256:2a3932cd…`). The previous release `rt-13b896622da5`
(upstream 1.0.2) remains in `/opt/native-rehearsal/runtime/` as the recovery
artifact.

- Qualification: the musl artifact was built in a pinned linux/amd64 Alpine
  container ([historical builder](https://github.com/joshuarli/stats/blob/6bfb00d5b71448aff19b76bbc526b298c1c48b6c/deploy/orange/runtime-artifact/build.sh)); a baseline built the
  same way reproduced the live digest exactly. The in-container canary ran
  the exact extracted bytes for both releases and `statsctl verify release`
  returned `pass`. The evidence is in
  `~/.local/state/openorange/releases/rt-3abd20d29960/` on the workstation.
- Promotion: Stuff's `rollout stage` then `rollout start --target-kind
  native` (journal `~/.local/state/openorange/rollouts/83a31437381647c29cb9034ca32c5046`).
  Converting the in-place runtime took 2 s and activation, including the
  `native-stats` restart and health wait, 5 s. Twenty checks over the
  five-minute window passed, and the run ended `promoted`. Public health
  answered 200 throughout. All five hosts reported within two minutes
  afterwards, and the standby deployment check reported matching runtime pins.
- Recovery drill (17:56 UTC): a second rollout activated `rt-13b896622da5`
  (upstream 1.0.2) as the candidate against `rt-3abd20d29960`, with
  reverse-direction artifact canary evidence (`pass`). The previous runtime
  started on the state the owned release had written and passed two checks.
  The controller was then killed with SIGKILL mid-verification. `rollout
  abort --run …/4da37e92a8f54c83932b74e1b1a7aee6` reconciled the orphaned
  run, re-activated `rt-3abd20d29960` and ended `recovered` (exit 3) in 4.8 s.
  Public health stayed 200 and all five hosts kept reporting.
- Services removal (18:14 UTC): `rt-a26798107529` (closure
  `sha256:a26798107529…`) is `rt-3abd20d29960` without `@rivet-dev/services`
  and its platform packages. `make orange-artifact-test` built both artifacts
  (the baseline reproduced `3abd20d2…`) and the exact-bytes canary returned
  `pass`. Rollout `58dfe686ce674848873f5173cf4a6350` passed 20 of 20 checks
  and ended `promoted`. The standby has no services package installed, and
  `rt-3abd20d29960` stays as its recovery artifact.

### Infrastructure metrics on the standby

`deploy/orange/collector/install.sh` provisions the INF-7 collector on the
standby guest: its account, `/etc/stats-infra/collector.json`, credential and
OpenRC unit. It is idempotent. The collector code ships in each app release
and `/opt/stats-infra-collector` links to `app/current/collector`. It runs as OpenRC `stats-infra-collector`
(user `stats-infra`, log `/var/log/stats-infra-collector.log`) and scrapes
`engine:live` (`127.0.0.1:6430`), `worker:stats:0` (`:9100`) and
`worker:stats-observe:1` (`:9101`) every 15 s, posting to the local
`/ingest/metrics/v1/batches`. The script generates the `stats-infra` token on
the guest in `/etc/stats-infra/token` and writes only its SHA-256 verifier
(`INFRA_METRICS_TOKEN_SHA256`, added to `ORANGE_WORKER_SECRETS`) and
`RIVETKIT_METRICS_PORT=9100` into `/etc/conf.d/native-stats`. The first run
kept the previous file as `native-stats.pre-infra-metrics`. The collector
needs `native-stats`, so every runtime or app rollout restarts it (app
activation waits for it to start on the new release), and its `start_pre` rewrites `/run/stats-infra/release.json` from
the `orange` symlink and the deployed descriptor.

Read the sources over the tailnet:

```sh
now=$(($(date +%s)*1000))
curl -sS "https://stats.17166969.xyz/api/observe/stats-infra/metrics/sources?from=$((now-900000))&to=$now&release=runtime"
```

Enabled 2026-11-20 with app `stats-46ac80216376` on runtime
`rt-a26798107529`. All three sources reported every round with no scrape
failures. A `native-stats` restart restarted the collector and rewrote the
release file; the read then showed two incarnations per Worker and one
`refused` scrape while the Workers started, counted as a gap. `resets` counts
only restarts seen by one collector instance, so it stayed 0. Metrics are stored outside the installation and observation
objects and are not in logical backups. The dashboard does not show them yet.

### Engine load record (2026-11-19)

Lisa's Engine used 1.7 cores with idle applications. Its Prometheus endpoint
(`172.29.80.11:6430/metrics`) and per-app stop tests attributed the load:

- About 1.05 cores came from the `discover-wine` space alarm. Wine queued
  `page.published` and `page.withdrawn` outbox rows that nothing delivers, so
  each re-arm landed in the past and the alarm re-fired about 1.4 times a
  second from the first publications on 2026-11-18. Discover
  [#49](https://github.com/joshuarli/discover/pull/49) (`discover-wine:8d6580a4ea6d`)
  removed the rows and the loop; Engine CPU fell to 0.65 cores.
- About 0.35 cores came from alarms of Stats actors in namespaces with no Stats
  runner on Lisa, which the Engine retries forever. The Nov 14 rehearsal
  namespaces `stats` and `stats-r1` were archived (irreversible in this Engine),
  leaving 0.33 cores.
- `stats-prod` still holds 17 such actors, the pre-failover Stats copy kept
  for failback. Failback to Lisa ends their retries; if Stats stays off Lisa,
  archive `stats-prod` once the sealed copy under
  `/var/lib/openorange/recovery/stats-live-failover-20261118/engine` is no
  longer needed.

Stats shows the Engine's share on Lisa's host page and the `oo-engine`
service's Resources section.

- Second patch (22:38 UTC): `rt-2c70c316ce8d` (content manifest
  `sha256:2c70c316ce8d89e4…`) is the production closure on
  `open-orange@1.0.2-laputa.2`: `laputa.1` plus the serve-version patch, so
  `orange serve` logs `(open-orange 1.0.2-laputa.2)`. Package and runtime were
  each built twice byte-identically from fresh clones on Threadripper with
  Stuff's pinned descriptors (`runtime-candidate-laputa.2.json`). The
  production descriptor rebuilt `sha256:64e03bb8…`, the content of the running
  `rt-a26798107529`. The promotion profile judged the pair `pass`; its receipt
  binds the candidate digest that `rollout stage` recomputed on the guest, and
  the archive SHA-256 it staged (`6cb79216…`). Rollout
  `4130c23316344b789076ccb401d55e04` passed 13 of 13 adapter and functional
  checks over 600 s and ended `promoted`. `rt-a26798107529` stays as the
  recovery artifact. The [roadmap](roadmap.md#campaign-infrastructure-release)
  retains the remaining qualification work.

### Runtime artifacts

Runtime artifacts are built in Stuff from a pinned descriptor that names a
Stats revision and the SHA-256 of each closure input
(`deploy/openorange/bin/build-runtime-artifact --descriptor FILE --stats-repo
PATH --out DIR`; see Stuff's `docs/openorange-releases.md`). Each output holds
`runtime.tar`, the full content `manifest.json` and `build.json`. Qualify a
pair with `deploy/orange/qualification/promotion.mts` on native Linux
([deployments](deployments.md)); the receipt binds the content manifest digest
that the rollout recomputes on the guest.

## Back up and restore

The application export is the recovery contract; it does not depend on the
Engine's directories.

A logical export of an observation store holds 21 tables. It omits only
`observe_application_projection`, which a fresh import clears and the insert
trigger rebuilds; resuming an import retains work from acknowledged pages. It
includes `observe_application_rollups` and `observe_external_retention`, because
minute rollups outlive the raw events that made them, and an import does not
recount them.

An export from a release before those two tables joined it has a 16-table
fingerprint and imports only into such a release. Take one before the first start
of a newer release: it is the way back to the earlier state. The earlier release
also opens a migrated store, but it enforces neither the cap nor the removal
floor, so a replay of a removed event is counted again.

The producer-package table `observe_external_producers` joined the export after
that, so an export from a release before it has a 20-table fingerprint and
imports only into such a release; an import needs the exact table list, so a
newer release refuses it as incompatible. Take an export before the first start
of the newer release: it is the way back to the earlier state. The table holds
only the producer versions seen in the last 7 days and refills from new batches.

The issue counters added four columns to `observe_issues` (`occurrence_total`,
`first_seen_at`, `last_seen_at`, `counts_exact`). The table list stays at 21,
but an import also compares each table's definition, so an export from a release
before the counters refuses with "table observe_issues has a different
definition" and a newer release's export cannot be restored into the earlier one.
Take an export before the first start of the newer release, which is the way back.
Do not roll the binary back over a store the newer release has opened: the
earlier release ignores the new columns, so its issues stop being counted while
the totals stay frozen and still read `countExact: true` once the newer release
returns. Restore the pre-upgrade export instead.
Opening an older store adds the columns and fills them from the occurrences still
retained, so those issues read `countExact: false`.

The optional expected producer count adds a nullable `services.expected_producers`
column (installation schema version 13), so the installation export's `services`
definition changes: an export from before it does not import into this release,
and take an export before the first start to restore the earlier state. The
earlier release opens the migrated store and ignores the column, so services
work unchanged without an expectation. The observation frame digest keeps its
table definition and adds the cancelled count as a trailing field of each
operation tuple; the first start after the upgrade rebuilds it from stored
frames before listening (2.3 s for 15,000 frames and 11 s for the 50,000 cap on
Threadripper, 2026-12-23), and the earlier
release reads the first five fields it expects, so rolling back the receiver
works without restoring the observation store.

```sh
pnpm --dir cloudflare -s statsctl backup fence --state fenced
pnpm --dir cloudflare -s statsctl backup export --out .work/backups/<name>
pnpm --dir cloudflare -s statsctl backup fence --state open
STATSCTL_TARGET=orange pnpm --dir cloudflare -s statsctl backup import --in .work/backups/<name> --origin https://<fresh-origin>
```

A fence pauses writes (503 with `Retry-After`; agents retry), alarms and service
health probes, so `/health` reads `degraded` once the last probe round is three
minutes old. Hours still waiting for their rollup are stored as the fence is set,
so reads change nothing while it holds. Agents buffer about four minutes
(`maxQueueSamples` 16 at 15 s). Export writes
per-table NDJSON checked against each object's row counts and SHA-256 digests;
`index.json` is written last. Import requires empty objects (the time of the last
probe round, which a running server writes by itself, is replaced) with identical
table definitions and resumes from recorded progress. The server re-verifies
every table before reopening the object. The CLI checks the returned table
counts and digests against the archive before reporting success. Backups
contain token verifiers: keep them
owner-only and off shared storage. `make orange-test` proves the round trip
into a fresh namespace.

Use `backup import --serial` to restore one object at a time if the
destination cannot sustain concurrent imports. After an interrupted
restore, inspect the recorded progress and resume the unfinished objects
individually with `backup import --object OBJECT`.

On an isolated copy that is still fenced, resume an interrupted export
into a new output directory.

```sh
pnpm --dir cloudflare -s statsctl backup export \
  --out ~/backups/openorange/stats/retried \
  --resume-from ~/backups/openorange/stats/original.partial
```

Use the same origin and object selection. The command fetches each
manifest again, checks the schema and table digests, and resumes after
the last verified page. A completed object needs only a manifest
request. The earlier directory is left intact. The published archive
uses `stats-backup/1`. Keep the partial directory until the retry
verifies. Use `--serial` if parallel export overloads the source.
Archives from older exporters without page checkpoints need a fresh
export.

For a live source, reopen writes within the agent queue budget even
when export fails. If source data changed after reopening, start with
a fresh fence and export. Checkpoint reuse does not extend a production
maintenance window. Batch reopening attempts each object and lists any
unconfirmed results. An exit of 4 means state remains unconfirmed for
the listed objects. Retry each with `backup fence --state open --object`.

Use `statsctl backup status --object observe:stuff --json` to inspect
acknowledged row offsets during a restore. This is a read-only request.
A finished import reports `open` and clears its per-table offsets.

## Cutover record (2026-11-14)

| Step | UTC | Result |
| --- | --- | --- |
| Export routes deployed to Cloudflare (branch `migration/cloudflare-export`) | 05:29 | stats `c8c216af`, stats-observe `9565445b`; smoke passed |
| Rehearsal: export 10 objects (686k rows), import into `stats-r1` | 05:32–05:46 | 6 hosts byte-identical 6 h history, services equal; found and fixed an OOM in digests, schema text normalization, and Engine write backpressure |
| First fence | 05:49–05:51 | Export failed with repeated 500s under concurrent export; fence lifted after 2 min 05 s, nothing imported |
| Final fence | 05:52 | Export 64 s, import into fresh `stats-prod` 7 min |
| Parity | 06:00 | 24 h history byte-identical for all 6 hosts, host records equal |
| DNS | 06:00:42 | Workers custom domain detached; A `stats` → `100.68.104.43`, DNS-only, TTL 60 |
| Agents on `lisa` | 06:06 | sentry, threadripper, lisa, m1-max delivering; tim offline before cutover |

Writes were refused from 05:52 to about 06:06 depending on each host's DNS
cache, longer than the agent queue, so hosts lost the oldest samples of that
window; the gap reads as missing data, never zero.

## Recovery

On 2026-11-14 the Cloudflare `stats` and `stats-observe` Workers were deleted
after their old tail consumer references were removed. Their Durable Object
namespaces are gone, so a DNS reversal cannot restore those stores.

The source cutover export is at `/Users/josh/backups/openorange/stats/source-cutover`;
all 10 objects and 627,253 rows were reverified. Recover by importing a logical
backup into a fresh OpenOrange namespace. This cutover export predates subsequent
Orange writes. Physical snapshot `20261114T184204Z` passed independent Engine/S3
restoration and an off-host SHA-256 check. Its protected
Mac copy is `/Users/josh/backups/openorange/lisa/post-stuff-cutover/state.tar`;
the shared-stack runbook records recovery tooling and the archive digest.

The later fenced snapshot `20261114T214525Z` includes the native deployment
outbox and delivery receipts. Its 76,609 files are preserved in
`/Users/josh/backups/openorange/lisa/post-native-observability/state.tar.gz`.
The 5,112,712,834-byte Mac archive matches Lisa's SHA-256:
`7a7b33689724196b34f22291d1642c742541efa3bbf963de8e5eeba2676db8ca`.
Matching runtime images and restore instructions are under
`/Users/josh/backups/openorange/stats/native-observability/`.
Restore the selected image, node version and marker state from the same snapshot.
The recovery notes distinguish that snapshot's Stats image from the newer
production image. Writes after the fence are outside this backup.

## Retained Cloudflare adapter

OpenOrange skips Cloudflare Analytics SQL, provider deployment polling, tail
capture and the project probes that ran inside the provider collector. Imported
Worker, R2, D1 and cost histories remain historical. The Cloudflare adapter keeps
its collection and billing implementation for a separate provider deployment.

The Orange tail shim supplies no usable CPU or caught-error diagnostics.
Stats reports its operations, HTTP requests and errors through application
events instead. The default Projects dashboard uses those native events and
service markers. `/api/v1/capabilities` reports the enabled sources.

## Shared migration recovery

Stuff, Discover and Tansu cutover records live in their owning repositories.
The shared stack's [runbook](https://github.com/laputa-systems/stuff/blob/main/docs/openorange-runtime.md)
records resource retirement, the off-host archive checksum and runtime recovery.
The second copy is `/Users/josh/backups/openorange` on the Mac. Discover's
fresh logical snapshots and independent recovery reports are under
`discover/cutover-refresh` and `discover-preview/cutover-refresh`; their source
artifacts were unchanged from the physical snapshot. Protected runtime contexts
and the selected configuration are retained alongside them.

## Application overview release (2026-11-14)

`stats:87ff3ca79243` is deployed at Orange node version 8. The production
browser verified all three overview charts, recent requests, mobile layout and
release history. A fixed historical window retained all 1,851 events and 1,464
requests; the same six services and host associations remained registered.
Performance and memory evidence is in [frontend efficiency](frontend-efficiency.md#native-application-overview-2026-11-14).

The first image attempt inherited a protected shell's 077 umask and could not
read root-owned application files as the runtime user. The deploy script
restored the previous healthy image. Images now give the runtime user ownership
of application artifacts, and an isolated image preflight reads both descriptors,
entry modules and the dashboard asset before production selection changes.

The selected image and protected replay/verification captures are saved under
`~/backups/openorange/stats/performance-overview` on the Mac. Retain that image
supplement with the earlier full physical backup; it does not contain Engine
or Store state. Shared health after the subsequent registry-stream repair
reported 92 passes, one disk-capacity warning and no failures.

## Range refresh hardening (2026-11-14)

`stats:434ea6ed31f5` is deployed at Orange node version 15. Slow reads survive
live clock ticks. Completed ranges reuse a bounded summary cache, while manual
and periodic refresh still read fresh data. Summary responses and stored HTTP
events carry paired query and actor-call timings. Stats batches its own events
through the existing private observation binding.

The [hardening audit](runtime-hardening.md) records installed artifacts,
compatibility evidence, measured results and unresolved gaps. Its
[validation and rollback](runtime-hardening.md#validate-or-roll-back-the-hardening-release)
section has the commands. The Engine, persistence backend and credentials are unchanged.

### Standby mutation leases

Set `STATS_ROLLOUT` to the rollout executable and `STANDBY_SSH_CONFIG` to the
SSH configuration before running standby mutations. `make standby-deploy`
stages under a `stage` lease and activates through a `rollout start`
transaction, which holds the `deployment` lease through verification and any
recovery. `collector/install.sh` takes `collector-install` for provisioning. Restart `native-stats` through `rollout lease run --target-kind
native --host stats-standby --ssh-config FILE --operation native-stats-restart
--bound-s 300 -- rc-service native-stats restart`. The backup fence uses the
application API and does not mutate the host, so it does not take the host
lease. Writer handoff on Lisa is outside the standby guest lease and is owned
by Stuff. `make standby-deploy-check` is read-only and takes no lease.

The rollout policy can invoke `deploy/orange/functional-check.mjs` with
`--target-kind` (`native` for runtime releases, `native-app` for app releases,
which also requires the collector on the release), `--rollout`, `--ssh-config`,
`--host`, `--hosts`, and `--statsctl`
(or `STATS_ROLLOUT`, `STANDBY_SSH_CONFIG`, `STATS_ROLLOUT_HOST`,
`STATS_CHECK_HOSTS` and `STATSCTL`). Pass them as arguments when a
supervised watchdog runs recovery, since it does not inherit the operator's
environment. The controller supplies `ROLLOUT_RELEASE` and `ROLLOUT_DIGEST`. The check verifies target identity
before and after the host freshness check, including process continuity.

## Independent observer

`deploy/observer/observer.mjs` checks public health and host freshness every
round. Optional
`--http NAME=URL,...` and `--tcp NAME=HOST:PORT,...` lists add named checks;
on Threadripper they cover the Niceforge forge's public health (`niceforge`),
and its Git SSH port (`niceforge-ssh`). `--http` names go through the host's
own resolver. `--content-file PATH` adds a separate loop
(`--content-interval-s`, 15 s on Threadripper, at most four probes at a time)
that downloads each target completely and records status, bytes, SHA-256,
completeness and time to first byte
to `content.jsonl`. Every target is `"path": "direct"` with a `resolve` address,
which pins the hostname to Threadripper's tailnet Caddy (`100.98.145.91`); the
observer refuses any other target at startup. It does not check the public path
(see [what covers it](#public-path-records-since-2026-12-21)). A target with `sha256`
fails on any other digest; content-addressed artifacts carry one, mutable
pages only need a complete 200. A target may set `intervalS` in seconds.
Without an override, an artifact larger than 256 KiB is fetched every five
minutes after its size is observed. Threadripper's targets are
[`stuff-content.json`](../deploy/observer/stuff-content.json): the two
Cargo configs, an index entry and a `.crate`, npm index, packument and tarball, PyPI
simple, project and wheel, OCI ping, tags and a 1.9 MB blob, mirror sums and
an artifact, and `llms.txt`. Evidence files rotate at 64 MiB into
`NAME-TIMESTAMP.jsonl`; the new file starts with a checkpoint naming the
rotated file and its SHA-256. `--retained-count` sets the number of rotated
files retained per evidence stream; the default is 12. At 56 MB per day,
12 files of 64 MiB retain approximately 14.4 days, plus the active file.
The observer deletes the oldest rotations. It opens an `evidence-space` alert
below 1 GiB free. Below 512 MiB, it records one exhaustion event and continues
health checks and alert transitions. Its fsynced
evidence and alert outbox must reside outside the candidate stack. Alert
transitions record `delivery: unconfigured`; no sender is provided.

It runs on Threadripper's host, outside the standby VM, as the OpenRC service
`stats-observer` under `supervise-daemon`, which respawns it after 10 s. The
owner accepted that an outage of Threadripper itself stops both the writer and
the observer. Layout:

| Path | Contents |
| --- | --- |
| `/opt/stats-observer/node-v26.13.1-linux-x64-musl/` | Node from unofficial-builds; `.tar.xz` SHA-256 `1b8a8a393c7fa5b2f66eaf0314aaa23c2f3cd3a3be14d5c7bac011bf9de236ea` |
| `/opt/stats-observer/current/` | the active release: `observer.mjs`, `statsctl.mjs`, its `statsctl` wrapper and `stuff-content.json`. Each round the observer runs `check hosts` in its own process by importing `statsctl.mjs` from the directory of its `--statsctl` path (no child process; a 60 s abort bounds it); the wrapper is kept for operators |
| `/var/lib/stats-observer/` | `evidence.jsonl`, `content.jsonl` and their rotations, `alerts.jsonl` |
| `/var/log/stats-observer/observer.log` | stdout and stderr |

The candidate directory is the VM's recovery directory from
`/etc/conf.d/stats-recovery-vm`. The `stats-observer` user cannot traverse it,
so the containment check compares paths lexically. `make observer-deploy`
builds `statsctl` and runs `iac package` and `iac deploy` for `stats:observer`;
the unit with its arguments lives in IaC's workload record, which sets
`--candidate-dir /var/lib/stats-recovery-vm`.

### Public path records since 2026-12-21

At 2026-12-21 01:32 UTC Threadripper's `/etc/hosts` began to send the Stuff
names to its own tailnet address. From then until the first observer release
without them, these records describe the tailnet path, not Cloudflare or the
tunnel:

- in `content.jsonl`, every row with `"path":"public"`. Its `cache` is `null`,
  while an answer through Cloudflare has a `cf-cache-status`.
- in `evidence.jsonl`, the `crates`, `npm`, `pypi` and `mirror` rows, until IaC
  drops those `--http` checks. The content targets cover the same URLs.
- in `alerts.jsonl`, the transitions of those conditions and of
  `content:NAME.public`. One that was open when its check was removed never
  resolves.

The public path belongs to Stuff's registry watch and the
[outside watch](operations.md#watch-from-outside-threadripper). They read
`stuff`, `crates`, `npm`, `pypi`, `oci` and `mirror`. Neither reads
`crates-blobs` or `oci-blobs`, so nothing checks those two through Cloudflare.

The workstation's launchd observer is retired; its evidence through 2026-11-21 01:08 UTC stays in
`~/.local/state/stats-observer/`.



## Rollout control

Runtime rollouts run on Threadripper's host, beside the VM. The watchdog only
recovers runs whose controller wrote its own journal directory, so the
controller and the watchdog share that host. A Threadripper outage stops the
target too, so the watchdog loses nothing by sharing its fate.

| Path | Contents |
| --- | --- |
| `/opt/openorange-rollout/stuff-49b03cc2/deploy/openorange/` | Stuff's rollout tree, extracted with `git archive` at one commit |
| `~/.local/state/openorange/rollout/journals/` | controller journals |
| `~/.local/state/openorange/rollout/policy-standby.json` | rollout policy; the functional check takes every input as an argument |
| `~/.local/state/openorange/rollout/tools/` | `functional-check-f7d2d65.mjs`, bundled `statsctl` and its wrapper |
| `~/.config/stats/standby/` | guest key, pinned host key and `ssh_config` (`stats-standby`, direct to `127.0.0.1:49177`) |

The watchdog is the OpenRC service `openorange-rollout-watchdog`. It runs as
`josh` under `supervise-daemon`, which respawns it after 10 s, and logs to
`~/.local/state/openorange/rollout/watchdog.log`. Render it with Stuff's
`deploy/openorange/watchdog/install --kind openrc --user josh`. Start
rollouts with that tree's `bin/rollout` and `--policy` on Threadripper, never
from the workstation. To pin a new Stuff commit, extract it beside the old
tree, then re-render the service and update the policy's `--rollout`. The
workstation's journals through 2026-11-20 and its retired launchd plist
remain in `~/.local/state/openorange/rollout/`.
