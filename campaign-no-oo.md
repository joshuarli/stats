# OpenOrange and Rivet retirement

## Status

Lisa's five app health endpoints recovered at 21:14 UTC on November 29. Discover preview (`2d5966d44f45`), Discover production (`784137fa5640`), Wine (`5cdec3e4639a`), Nanoshop (`4f589a80e1b9`), and agentctl (`f1189d8a1dc7`) now serve from standalone runtimes. Every app restarted and returned HTTP 200 after runtime removal. Both original agentctl hosts reconnected over uplink v2.

Lisa's OpenOrange and Rivet runtime was removed at 23:11 UTC. The cold `stats-prod` depot and retired installation are protected in `/var/lib/retired-openorange/20261129T231100Z`. The independent edge, identity, DNS, tunnels, Store and replica sync are active. The Stats and Stuff guests report their own unit samples. NS4 passed native release attribution, rollback and paired correctness checks. The 24-hour native soak was waived.

Production retirement closed early on November 30 with owner approval to expedite. The 03:10 UTC review confirmed all six routed endpoints healthy, fresh application events from Discover, Discover preview, agentctl and Stuff, attributable Stats and Stuff guest samples, both agentctl hosts connected, Discover alarms, agentctl inbox pruning, and a completed replica pass. Lisa had no old runtime paths, enabled units, running containers, network, or image tags. The archive remains root-owned with mode `0700`.

The two monitors recorded 402 HTTP 200s out of 408 probes by that review. The six misses were timeouts, five on Stats and one on Discover preview, and both endpoints subsequently recovered. Stats' intermittent guest journal stalls are documented below. The active app releases passed standalone restart and recovery checks, including Wine's verified logical restore. Wine's first scheduled workerd backup is due later on November 30. Passive probing continues to 23:14 UTC and the existing collector writes `receipt.txt` at 23:16 UTC under `~/.local/state/stats-retirement/20261129T231100Z/`. These later checks are follow-up to the expedited decision. The repository and guest startup changes are recorded under [post-removal checks](#post-removal-deployment-and-producer-checks).

## Original assessment

**I recommend completing the removal, with Engine debugging taken off the critical path.** My earlier recommendation to retain and repair OpenOrange/Rivet is obsolete given the production migrations.

The replacement I’d choose is straightforward: **independently managed edge services, the native Stats and Stuff backends you already have, Nanoshop’s existing native backend, and a short qualification of plain `workerd` for the remaining Workers-based applications.** There is no reason to rebuild a general application platform to finish this exit.

I reviewed Stats at `7065c9e8`, Stuff at `d113e15d`, and the current Discover, Nanoshop and agentctl sources. I also wrote the updated formal campaign, including sequencing, state-transfer requirements, roadmap dispositions and completion criteria:

[openorange-rivet-retirement-campaign-2026-11-29.md](https://chatgpt.com/library?file_id=libfile_fde3_f-fa247f7810f0819184fbdeffdad8d05c_c6613e489d2c8191b79f26486c730b26&account_id=personal)

## 1. The remaining problem is finite

Your description of Stats is correct. STA-135 explicitly records its disposition as retired by replacement, with the cause unresolved. The November 29 recheck records roughly 0.2 core on Lisa, occasional bursts, and no CPU change after archiving the old Stats namespace. I would preserve that evidence and stop investigating the caller unless it becomes necessary to keep an app functioning during migration. [STA-135](https://github.com/joshuarli/stats/blob/7065c9e890c4f24e4eee21a645c6c8a9f2735c08/TODO.md)

There are, however, **more operational dependencies than the five app processes**:

| Remaining dependency | What needs to happen |
|---|---|
| Lisa’s Caddy, identity, DNS and tunnels | Give them independent configuration, build, startup and recovery definitions. |
| Five parked app deployments | Migrate or explicitly retire each one, preserving its required state and behavior. |
| Stuff’s Versity store | Extract its service management from `oo-store`; keep the existing store and data layout. |
| Stuff’s R2 replica sync | Extract its unit, helper scripts, credentials by reference and replication ledger. |
| Development, deployment and recovery tooling | Remove paths that still invoke or reconstruct Orange/Rivet after production has moved away. |

The store and replication dependencies matter. Native Stuff still uses `oo-store`, whose startup invokes `/opt/openorange` tooling. The replica-sync unit also executes scripts under that tree and declares an `oo-store` dependency. Deleting the old tree while leaving current processes alive would produce a system that breaks on restart or reconstruction. [Store unit](https://github.com/laputa-systems/stuff/blob/d113e15db593c1497aecfb0c255eb78b4b741bc7/deploy/openorange/openrc/oo-store) · [Replica-sync unit](https://github.com/laputa-systems/stuff/blob/d113e15db593c1497aecfb0c255eb78b4b741bc7/deploy/openorange/openrc/oo-replica-sync)

The newer Stuff migration record says R2 replication is running from the guest store and records the native canary reaching R2. That supersedes the older “no replica is fed” record. Preserve that working path and verify its freshness during implementation. [Stuff migration record](https://github.com/laputa-systems/stuff/blob/d113e15db593c1497aecfb0c255eb78b4b741bc7/docs/roadmap.md#campaign-native-stats-and-stuff)

## 2. The lean replacement I’d choose

### Keep the ordinary infrastructure; remove OpenOrange’s ownership of it

Caddy, CoreDNS, cloudflared, SSH forwards and Versity are not inherently the problem. Replacing those components would enlarge this migration without necessarily simplifying their responsibilities.

I would retain them under a small, explicit deployment directory containing their configuration, pinned build inputs and service units. That directory should be able to reconstruct the retained services without an Orange app manifest, Engine configuration, actor registration or the `oo` command.

In particular:

- **Caddy** keeps the current routing, TLS state and Cloudflare DNS module.
- **Identity** keeps the existing tailnet verification and fail-closed behavior.
- **Tunnels and DNS** keep the current identities, restricted keys, host-key checks and routing.
- **Versity** keeps its exact data, version and IAM directories, permissions, fsync behavior and bucket identities.
- **Replica sync** keeps object verification before advancing `current`, with an explicit dependency on its actual guest-store source.

The current renderer mixes ingress generation with Engine configuration and app ordering. The existing `drain --apps` command also explicitly stops the shared tunnel and ingress. Those are concrete dependencies to eliminate. [Renderer and lifecycle commands](https://github.com/laputa-systems/stuff/blob/d113e15db593c1497aecfb0c255eb78b4b741bc7/deploy/openorange/bin/oo) · [Drain behavior](https://github.com/laputa-systems/stuff/blob/d113e15db593c1497aecfb0c255eb78b4b741bc7/deploy/openorange/bin/drain)

**This extraction should initially preserve the running configuration and processes.** Changing ownership does not require changing hostnames, moving store data or renaming every service immediately.

There is a specific reason for that restraint: Stuff’s current documentation records connection resets during Caddy reloads. Its native reader rollout already avoids ingress reloads by withdrawing, draining, restarting and restoring one reader at a time. Keep that procedure. Any later edge switch needs its own demonstrated no-reset method. [Native Stuff operations](https://github.com/laputa-systems/stuff/blob/d113e15db593c1497aecfb0c255eb78b4b741bc7/docs/native-host.md#build-release-and-rollout)

### Use native Node where it already exists

Stats and Stuff should stay on their current implementations. Nanoshop also has substantial native support, discussed below.

This removes an entire category of unnecessary work: another runtime migration for applications that have already escaped.

### Qualify plain `workerd` for the applications that still benefit from Workers semantics

This is the replacement worth investigating first.

Current upstream supports direct Wrangler configuration and disk-backed Durable Objects. The storage interface remains marked experimental; assets, R2 and crons also involve experimental configuration. Linux prebuilt binaries require glibc, so packaging on your Alpine environment needs a real proof. These capabilities justify a trial, rather than an immediate production commitment. [raw.githubusercontent.com](https://raw.githubusercontent.com/cloudflare/workerd/main/README.md?utm_source=chatgpt.com)

My proposed trial is deliberately small:

> **One pinned upstream runtime, one app process, one explicit configuration and one durable state directory, running Discover preview’s existing application.**

Qualify restart, restore, authentication, artifacts and background work. Use a small fixed container if that is the cleanest packaging solution on Lisa. Avoid a custom runtime fork or new distributed machinery.

I would give this **one focused implementation day**, with a second day only for a specific bounded packaging or configuration issue. If it starts requiring another application registry, scheduler service, actor directory or deployment controller, select the app-owned native adapter instead.

That preserves your eventual Cloudflare option while allowing the current exit to proceed.

## 3. What I would do with each parked app

The five deployments come from **three repositories**. Discover production, preview and Wine can share most of the runtime work.

| Deployment | Recommended destination | Main qualification requirement |
|---|---|---|
| **discover-preview** | First plain-workerd candidate | Existing Worker, SQL state, artifact bytes, auth, tasks/alarms, restart and restore. |
| **Discover production** | Follow the proven preview method | Fresh authoritative production export and an explicit writer handoff. |
| **discover-wine** | Same runtime family as Discover | First obtain and verify a production logical snapshot and artifact recovery. |
| **Nanoshop** | Existing native Node/SQLite backend | Complete production identity/admin integration and preserve commerce restore behavior. |
| **agentctl** | Existing Worker on qualified plain workerd | Preserve outbound uplinks, browser channels, attention state, reconnect and replay prevention. |

These are proposed migration destinations. “Parked” does not establish that an app is unused. An explicitly unwanted deployment can instead take a verified archive-and-retire path.

### Discover: preserve the existing application before undertaking a port

Discover’s `ResearchSpace` remains substantially coupled to Durable Object storage and lifecycle APIs. The Node SQL support visible in the repository is a test adapter, not a completed native production backend. That makes direct workerd a reasonable first choice. [ResearchSpace](https://github.com/joshuarli/discover/blob/e25a848b2a9c7d4e770cf602ca476af5b332047a/apps/artists/cloudflare/src/research-space.ts) · [Node test adapter](https://github.com/joshuarli/discover/blob/e25a848b2a9c7d4e770cf602ca476af5b332047a/packages/research-core/test/support/sql.ts)

There are two important migration details:

**The backup fence is insufficient for cutover.** Discover releases its export fence when export finishes, and that fence can expire. The source must remain unable to accept mutations or run autonomous writers from the final authoritative export until destination activation. Otherwise writes can land between snapshot and cutover.

**Restore deliberately changes some state.** It requires compatible schema, excludes credentials and old-epoch receipts, expires live attempts and returns leased tasks to ready. The migration must retain bootstrap access, reissue credentials and verify old-token/old-epoch rejection. [Discover migration contract](https://github.com/joshuarli/discover/blob/e25a848b2a9c7d4e770cf602ca476af5b332047a/docs/migration.md)

Also decouple the daily sweep from its current `RUNTIME === "openorange"` condition and deliberately choose one scheduler. That is a small application change with a real consequence if overlooked.

### Wine: recovery is the first task

Wine’s current roadmap explicitly says the deployed space has **no verified logical snapshot**. Source code containing snapshot endpoints does not establish that the live deployment can recover. Verify export and isolated restore, including referenced artifact bytes, before changing its runtime or retiring it. [DSC-78 and current status](https://github.com/joshuarli/discover/blob/e25a848b2a9c7d4e770cf602ca476af5b332047a/docs/roadmap.md)

This work should start early, even while the preview runtime trial runs.

### Nanoshop: finish the native integration already present

Nanoshop already has native SQLite, filesystem media, background work, payments/webhooks, checkout and publication. The concrete gap is that the current **Node release does not serve merchant admin with production identity**. There is an authentication seam to complete; this should remain a finite integration task. [Native assembly](https://github.com/joshuarli/nanoshop/blob/0f205f99c8da34efcbb075d2934792c2b3bf9c4e/src/app/assemble.ts) · [Release and operations contract](https://github.com/joshuarli/nanoshop/blob/0f205f99c8da34efcbb075d2934792c2b3bf9c4e/docs/operations.md)

Reuse its canonical state transfer and restore hold. Preserve carts, sessions, commerce identities, media and pending work; reconcile provider outcomes before resuming. Once the replacement accepts commerce writes, routing back to an older database is not a valid rollback.

### agentctl: retain the current control plane

The deployed control plane uses ordinary Durable Object SQL, alarms and WebSocket APIs. I found no source-supported reason to rewrite it before trying the qualified runtime. Give it additional tests for long-lived host uplinks, bounded channels, acknowledgements, cursors, restart/reconnect and replay refusal. [Current ControlPlane](https://github.com/joshuarli/agentctl/blob/b0865308f323a0f7c22514dfdf9d76cfec39636c/apps/orange/src/control-plane.ts)

The existing native `apps/hub` is an older topology. Its connection direction, authentication and attention collection differ from the current system; substituting it would lose current behavior. [Topology history](https://github.com/joshuarli/agentctl/blob/b0865308f323a0f7c22514dfdf9d76cfec39636c/docs/pilot.md)

There is also a recovery gap: the backup script covers local hub/inbox/node databases, not the deployed ControlPlane DO. Add a bounded state export/import or verify a consistent extraction. Human read, dismissal and decision state cannot all be reconstructed by replaying events. [Backup scope](https://github.com/joshuarli/agentctl/blob/b0865308f323a0f7c22514dfdf9d76cfec39636c/scripts/ops/backup.mjs)

## 4. Stats needs its own native continuation

I would run this alongside platform retirement. These are now higher-return Stats tasks than Engine investigation.

### First: make the native installation recoverable

The November 28 outage followed deletion of the active VM disk directory while QEMU still held it open. The failure appeared on host reboot. That is a persistent-state ownership problem that removing Rivet does not address.

The replacement has a local backing image and checked boot entries, but the repair record does not include a host reboot test. The next proof should be an **isolated reconstruction and restore**, using declared durable roots and backups independent of the VM/build workspace. Cleanup should refuse referenced live disks and their backing files. [Native guest incident and repair](https://github.com/joshuarli/stats/blob/7065c9e890c4f24e4eee21a645c6c8a9f2735c08/docs/operations.md#production-in-the-threadripper-guest)

The backup scope matters too: `statsctl backup` currently covers Installation only. Observation stores and native metric history require the complete stopped data-directory copy. A successful logical backup alone does not establish full native recovery. [Native backup contract](https://github.com/joshuarli/stats/blob/7065c9e890c4f24e4eee21a645c6c8a9f2735c08/docs/operations.md)

### Second: make the default commands operate the actual production architecture

This is a concrete contributor to the complexity you are feeling:

- Default development still uses Orange.
- `make stats-deploy` and aggregate deployment still target Orange.
- Default checks still pull in Orange.
- `make node-deploy` targets the retired host Docker installation.

The actual guest-native deployment needs one authoritative command. Renaming `node-deploy` is insufficient if its implementation still targets the wrong installation. [Makefile](https://github.com/joshuarli/stats/blob/7065c9e890c4f24e4eee21a645c6c8a9f2735c08/Makefile) · [Current Node deployment script](https://github.com/joshuarli/stats/blob/7065c9e890c4f24e4eee21a645c6c8a9f2735c08/deploy/node/deploy.sh)

Make native dev/test/build/deploy the default, retain a separate direct Cloudflare compatibility lane, and retire obsolete commands. Move the live VM/watchdog/tunnel definitions out of `deploy/orange` before deleting it.

### Third: finish consuming the observations already collected

STA-145 records around **8,640 native runtime samples per day with only test consumers**. The useful raw measurements largely exist: CPU, memory, event-loop behavior, GC, SQLite/WAL and telemetry delivery. The immediate work is a bounded authenticated read API/CLI, followed by a compact view where it helps. [STA-145](https://github.com/joshuarli/stats/blob/7065c9e890c4f24e4eee21a645c6c8a9f2735c08/TODO.md)

There is a further issue for recursive optimization: the runtime snapshot contains release identity, but the persisted sample currently stores only metric families. **The historical measurements need exact release/source/runtime and process-start identity attached.** Otherwise comparing two releases is unnecessarily ambiguous. [Native sampler](https://github.com/joshuarli/stats/blob/7065c9e890c4f24e4eee21a645c6c8a9f2735c08/cloudflare/src/node/runtime.ts)

Complete STA-143 as well: enroll the Stats and Stuff guests and attribute their actual service units. Host-side QEMU accounting cannot distinguish application consumption from guest overhead. [STA-143](https://github.com/joshuarli/stats/blob/7065c9e890c4f24e4eee21a645c6c8a9f2735c08/TODO.md)

Finish NS4 with one controlled improvement alongside the retirement work. The loop should produce an attributable result—accepted, rejected or inconclusive—with correctness, performance and recovery evidence. The owner waived the 24-hour native soak on 2026-11-29.

## 5. The sequence I recommend

**Start with four parallel preparation tasks:**

1. **Correct the canonical roadmaps and operating instructions.** Stats’ current Status still points at Engine restart/reproduction work despite recording native production. Remove those obsolete prerequisites while retaining the incident evidence.
2. **Inventory and extract edge/store/replication management.** Capture the actual effective configurations and reconstruct them in isolation with OpenOrange unavailable.
3. **Protect and restore native Stats, then fix its default commands.**
4. **Run the Discover preview runtime proof and close the Wine/agentctl recovery gaps.**

Then perform app cutovers one at a time: preview, Discover, Wine, Nanoshop and agentctl is a reasonable initial order. Implementation can proceed in parallel; fresh activity or an explicit retirement decision may justify changing the cutover order.

After the final app disconnects, stop Engine and remove the old runtime, SDK, runner-generation, installer and operational dependencies. The original 24-hour retirement observation covered real requests, producers and background work. The owner authorized closing this gate early on November 30 after independent service, producer, and background work verification.

The completion criterion should be:

> **The retained system can serve, deploy, restart and recover with OpenOrange and Rivet unavailable.**

That is stronger than “Engine is currently stopped,” and it directly addresses the incidents and slow iteration you want to escape.

I would put the shared retirement campaign in **Stuff’s existing roadmap**, with native Stats continuation in **Stats’ existing roadmap** and each app’s migration in its owning repository. The attached campaign provides that division and the exact acceptance gates. The first implementation slice should produce independent edge/store definitions, a recoverable native Stats installation and a qualified—or decisively rejected—Discover preview runtime. Those are concrete steps toward getting the stack completely out.

## Execution status (2026-11-29)

Done and verified:

- **Corrected roadmaps and defaults.** Stats' Status no longer treats Engine reproduction as a prerequisite (`dadf07515`). `make stats-deploy` now runs `deploy/native/deploy.sh`; `--check` was exercised against the live guest and printed release `2d848e680d70`, service status `started` and a 200 health body. `make node-deploy` fails loudly; Cloudflare and Orange work stays behind `cloudflare-check` and `orange-*` (`a89c3e3bd`).
- **Moved live definitions out of `deploy/orange`.** The VM, watchdog, direct-proxy/tunnel units and Caddyfile are under `deploy/native/`; the watchdog and native-deploy tests pass (`a89c3e3bd`, `83c6b46bd`).
- **Recovery guard.** `deploy/native/cleanup-guard.sh` refuses removal when the unit's `recovery_dir`, a QEMU cwd/command line, or `lsof` still references the directory; four focused tests pass (`83c6b46bd`).
- **Native observations are read.** Samples now carry release, source commit, Node version and process start time; `GET /api/observe/stats-infra/metrics/native` and `statsctl native series --family FAMILY --window RANGE --json` serve them. Typecheck, metrics/node tests and CLI help checks pass (`2d5f4bf53`).
- **Independent shared definitions.** Stuff has `deploy/native/store.openrc`, `replica-sync.openrc` and `edge/` (Caddyfile, Corefile, four units) with root-only env files and pinned images; `deploy/test-native-units.sh` checks independence, paths and pins (`04eef6ba10`, `f1c374ca9c`).
- **Plain workerd bounded proof.** Pinned `workerd@1.20261129.1` served a Worker and persisted a SQLite Durable Object across a restart with `--data-dir`. On Lisa, Alpine `gcompat`/`libc6-compat` failed with `__res_init: symbol not found`, but the same binary ran in `debian:bookworm-slim` on the Alpine host and persisted DO SQL across a container restart. The real preview migration is still open (`0bcd01e1`, `81371c83`).
- **Discover preview fixture rehearsal.** The built preview Worker passed local gateway and operator auth, fixture import, original-byte readback after restart, and snapshot export and verified restore on plain workerd. The Orange media-rendering path returned 503 because workerd does not implement `child_process.spawn`. The same fixture completed with the existing operator-side rendition renderer and uploaded verified WebP objects. App-specific Linux qualification, production artifact transfer, readiness and the daily source watch remain open.
- **Wine recovery closed.** `make orange-test` passed and `discover-wine:81371c83a516` was deployed with a delivered marker. Migration routes, a daily snapshot schedule and schema 6 are live; `backup-1795972496754` is finalized. `discover migration export --remote` wrote 1,170 rows in 47 chunks, `verifySnapshotManifest` verified them, and an isolated `replacement-20261129T171608Z` restore verified all 1,170 rows (`5546c77c`).

### Blocked: live edge/store cutover attempt (2026-11-29)

An approved staged cutover was attempted on Lisa. Stopping `oo-store` cascaded
through OpenRC to all five dependent apps and exposed the documented STA-135
Engine registration loop (`refusing envoy connect that storage could not
register`, `request_deadline_exceeded`). The replacement `stuff-store` unit also
failed its 10 s readiness check and its log directory was missing; both are
fixed in Stuff `ddf75c327a`. Repeated Engine restarts and app retries made the
loop worse: with zig qualification builds already loading the 8-core host, load
reached 87 and the Engine spun near four cores. All five apps currently return
502. The retry loop and a temporary readiness-gate bypass were stopped and
reverted; the zig builds were left running at the owner's request. No further
live change should be attempted until service is restored. The Engine has no
declared log-shard or cold-cache capacity (`zone: None`), and the documented
capacity, command-timeout and CPU-cap levers did not clear this loop on the
standby; a clean recovery needs low host load or a validated depot restore.

Remaining, in order:

1. Restore the five app deployments to 200 health before any further cutover. Do not retry `oo-store`/`stuff-store` switching under load.
2. Enroll the Stuff and Stats guests as Stats hosts and attribute their actual units (STA-143). The local `stats-standby` key is rejected by the rebuilt guest; deployment must go through lisa's protected forward key, which the current `add-host` wrapper does not use.
3. Migrate preview, then Discover and agentctl one at a time, using the proven glibc-container packaging path for Workers-based apps. Wine's recovery is already closed, so its runtime cutover can follow the same method.
4. Enroll the Stats and Stuff guests, attribute their actual units and finish Nanoshop's native admin integration.
5. Continue NS4 with one controlled improvement using the new attributable samples, alongside retirement. The owner waived the 24-hour native soak.

Completion criterion remains unchanged: the retained system must serve, deploy, restart and recover with OpenOrange and Rivet unavailable. Steps 1–2 were approved; step 3 onward is implementation work in the owning repositories.

## Handoff to the next agent (2026-11-29 18:45 UTC)

### Live state on Lisa

- **Host is cool.** Load fell from 87 to 13 (1-minute average) after the Engine was stopped at 18:41 UTC. The zig qualification builds are still running at about four cores; the owner explicitly asked that they not be stopped, frozen or re-niced. Do not touch them.
- **Stopped deliberately:** `oo-engine` and all five `oo-app.*` services. All five app health endpoints return 502. This is an active outage.
- **Still running and healthy:** `oo-store`, `oo-ingress`, `oo-identity`, `oo-dns`, `oo-tunnel`, `oo-platform`, `oo-rivet`, and the tunnels.
- **Clean host state:** `/etc/init.d/oo-app` and its five app symlinks were restored to their original content (`start_post` uses `oo_wait app "$OO_APP" 90`). No retry loops or patched units remain. Backups are at `/home/josh/.work/tmp/oo-app-init-backup/` on Lisa.
- **Installed but not activated:** the independent Stuff units `stuff-store`, `stuff-replica-sync`, `stuff-caddy`, `stuff-dns`, `stuff-tunnel`, `stuff-identity`, with root-only env files in `/etc/stuff-native/` and helper scripts in `/opt/stuff-native/replica-sync/`. None is in the default runlevel and no cutover succeeded.

### What broke

`rc-service oo-store stop` cascaded through OpenRC `depend()` to all five apps and replica-sync. The replacement `stuff-store` failed its readiness check; rollback restarted the store but not the apps. The apps then failed RivetKit registration (`did not register within 30000ms`, exit 1) and the Engine entered the documented STA-135 loop (`refusing envoy connect that storage could not register`, `request_deadline_exceeded`, `zone: None`, `unknown_zone_tablets=1`). Repeated Engine restarts and app retry loops amplified it; combined with the zig load, the Engine spun at 771% and load reached 87.

Levers known not to clear this loop: declared log-shard/cold-cache capacities, `command_timeout_ms` 30000, `max_background_cold_reads` 16, and an 8-CPU cap. Lisa has no declared capacities and its auto-sized budget is far above the resident shard, so the standby's mechanism does not apply. The two documented recoveries — an Engine restart while apps were running, and roughly 19 minutes of unlimited supervised retries — were both attempted here and failed under the current load and Engine state.

### Repositories (all pushed, clean worktrees)

| Repo | HEAD | Change |
| --- | --- | --- |
| `stats` | `625e79d210` | Incident and blocker recorded in this file |
| `stuff` | `ddf75c327a` | Store unit uses a 90 s readiness window, creates its log directory, and both are guarded by `deploy/test-native-units.sh` |
| `discover` | `5546c77c73` | DSC-78 closed after Wine snapshot and isolated restore |

Discover's untracked `handoff.md` is user work and was left untouched.

### Next steps, in order

1. **Restore service before any further live change.** Do not retry the store cutover under load. Wait for the zig builds to finish, then make one clean attempt: confirm `oo-store` health, start `oo-engine`, wait for it to settle near 0.1 core with no warnings, then start one app with `rc-service oo-app.NAME start` and watch for up to five minutes. If it reaches 200, start the remaining apps one at a time. If a clean low-load attempt still fails, stop and escalate: the remaining options are a validated depot restore (no complete backup of all app actor state exists) or accepting downtime until the apps are migrated off Rivet. Do not run aggressive app retry loops; they amplified the spin.
2. **STA-143:** enroll the Stuff and Stats guests and attribute their actual units. The local `stats-standby` key is rejected by the rebuilt guest; route through Lisa's protected `live-forward` key with `ProxyJump threadripper`.
3. **Migrate apps one at a time:** preview onto plain workerd in a `debian:bookworm-slim` container (Alpine `gcompat` fails with `__res_init: symbol not found`), then Discover production, Wine, Nanoshop (finish native admin integration) and agentctl. Each needs a state transfer and a writer handoff.
4. **NS4:** begin the controlled improvement with attributable samples. The owner waived the 24-hour native soak.
5. **Final removal:** stop the Engine, delete the OpenOrange/Rivet runtime and operational dependencies, and verify serve, deploy, restart and recovery with both unavailable.

### Evidence and procedures

- STA-135 mechanism and failed levers: `stats/TODO.md` (lines 55–58), `stats/docs/openorange.md` §§226–286, `stats/bench/results/2026-11-22-engine-degradation/README.md`.
- Wine snapshot: `~/backups/openorange/discover/wine-20261129T171455Z` (1,170 rows, 47 chunks, manifest verified, both files checked byte-for-byte against the export) and isolated restore space `replacement-20261129T171608Z`.
- Workerd proof: `discover/docs/plain-workerd-trial.md` and `discover/TODO.md` (DSC-78 closed).
- Native Stats commands: `deploy/native/deploy.sh`, `deploy/native/cleanup-guard.sh`, `statsctl native series`.

All owner decisions needed for this campaign — staged edge/store activation, Wine deployment and snapshot, guest enrollment and service attribution, Lisa incident-era cleanup and the `stats-prod` namespace archive — were approved. Do not re-ask for them.

### Low-load recovery attempt (2026-11-29 19:37–19:40 UTC)

The original Zig qualification jobs had exited. Lisa's one-minute load was 2.46, and `oo wait store 5` passed. Engine passed OpenRC readiness and settled at 12–14% of one core across three samples. Starting only `oo-app.discover-preview` reproduced Engine storage deadlines and refused envoy registration within seconds. Engine used about three cores during the failure, Lisa's one-minute load reached 11.38, and preview missed its 90-second readiness deadline. Both services were stopped and their containers were gone at 19:39:45 UTC. Store readiness still passed, and the five health routes through Lisa ingress all returned 502.

The one clean retry is spent. The next recovery decision is whether to validate a depot backup in isolation or recover the apps on replacement runtimes. The latest protected physical snapshot has a 2026-11-14 fence. Confirm post-fence state coverage before considering a live restore.

The physical snapshot manifest at `~/backups/openorange/lisa/post-native-observability/manifest.json` declares Discover, Discover preview, Stats and Stuff. It provides no restore evidence for Wine, Nanoshop or agentctl. The separate logical exports under `~/backups/openorange/discover/` both passed `verifySnapshotManifest`. `pre-dsc77` contains 15,477 Discover rows from November 18 and `wine-20261129T171455Z` contains 1,170 Wine rows from November 29. Each directory now includes a private `artifacts.tar` with every key in its manifest. All 234 Discover and 132 Wine files matched the manifest's byte count and SHA-256 after copying from Lisa's store. The Discover export predates later writes.

Wine's November 29 export restored into an isolated plain-workerd candidate on macOS ARM64 and in a Linux amd64 `debian:bookworm-slim` container with a read-only CA bundle. Both verified all 1,170 rows and persisted all 132 artifact digests across restart. The Linux rehearsal also seeded the bucket twice with `workerd test --data-dir`, without opening an upload endpoint, and restored and verified the snapshot through the unmodified Wine Worker. The reader, Foradori page, private admin and operator status passed after selecting the restored space and restarting. Live routing and writer handoff remain open.

The November 29 Engine depot is preserved off-host at `~/backups/openorange/lisa/depot-20261129T194329Z/engine.tar`. Engine was stopped before and after the capture. The archive contains its filesystem log and object tiers, configuration, image lock and deployment catalog. The archive checksum and required member checks passed. It excludes the live Store's application buckets. A copy of the archive booted with the pinned Linux amd64 Engine image in a network-disabled local container. All five namespaces, both pools in each namespace, and their OpenOrange actor records were readable. The named queries returned 4 live Discover records, 4 preview, 2 Wine, 1 Nanoshop and 1 agentctl, with no pagination. App registration and payload readback still need an isolated app rehearsal.

An isolated Discover preview rehearsal reproduced the live registration failure. The exact deployed image `discover-preview:43c45441d614` matched Lisa's image ID after loading. The copied Engine and pinned Store both answered health before the app started. The runner timed out at 30 seconds. Engine logged four refused envoy registrations, eight `request_deadline_exceeded` lines and `zone: None`. Preview never returned 200. The rehearsal used fresh disposable volumes and a shared network namespace with no network access. The image, bucket archive and sanitized-check output are under the private depot backup's `discover-preview` directory. Lisa's Engine and app remained stopped and its Store passed health.

A paired rehearsal used a private internal bridge with Lisa's Engine, Store and preview addresses. The empty depot provisioned the preview namespace and both pools, then the exact app image registered. Health, authorized admin, isolated operator bootstrap and operator status returned 200. The reader returned 503 with the fresh catalog. Replacing only the Engine depot with the November 29 copy reproduced the refused registrations and storage deadlines. This establishes that the captured depot is needed to reproduce the failure in this rehearsal. The exact storage failure inside the depot remains open.

The November 14 21:45 UTC fenced archive matched its off-host SHA-256 receipt. Its Engine and Store pins match the November 29 capture. An isolated rehearsal combined that archive's Engine and preview artifact bucket with the deployed November 29 preview image on an internal bridge. Preview registered and returned 200 for health, the public reader, trusted admin, operator bootstrap and operator status. The result qualifies a historical preview recovery point. Post-fence writes and the three apps absent from the physical manifest are outside this proof.

Two logical preview manifests were also verified directly against the 667 rows in the 27 preserved Store chunks. The latest matching manifest is `orange-export-1794682996323` from November 14 19:03 UTC, under `~/backups/openorange/discover/preview-orange-export-1794682996323/`. The later 20:17 UTC manifest did not match those rows. A fresh logical export from the isolated 21:45 physical archive verified all 670 rows and 27 chunks. It is preserved at `~/backups/openorange/discover/preview-from-fence-20261114T214525Z/` and references no external objects. The export time is November 29 and the source is the November 14 fence.

The 670-row preview export restored and passed `verify-restore` on Linux amd64 plain workerd. The unmodified preview Worker prepared publication, served 503 while the launch gate was closed, opened it with the restored data epoch, and returned 200 health, reader, trusted admin and operator status after restart. Anonymous admin returned 403. Live promotion of this candidate would require accepting the November 14 preview recovery point. Source-watch egress still needs qualification.

Nanoshop's private `~/backups/openorange/nanoshop/source-cutover/preflight/state.json` contains 279 products, 87 collections and site history, with zero sessions, orders or payments. It is a preflight export from the old Cloudflare source before the current Lisa deployment. The current Nanoshop tenant state and merchant admin still need recovery evidence.

The pinned Engine with `storage.zone = "lisa"` cleared `unknown_zone_tablets` on a disposable November 29 copy and still refused preview registration. A separate disposable copy opened with Engine `3.1.2-rc.5`, Linux amd64 digest `sha256:d3a5556610fdf335973382d58f34d86c6625b9fc1cd0003f46fbccc0edc6f375`. The exact deployed preview image registered and returned 200 for health, reader, trusted admin and operator access. The resulting authenticated logical export verified 670 rows and 27 chunks and is preserved under `~/backups/openorange/discover/preview-from-current-depot-20261129/`. Compared with the historical rehearsal export, one planner-settings row and one event row have different digests. The November 29 export also passed the Linux amd64 plain-workerd restore, publication and restart rehearsal, including reader, private admin and operator checks. It replaces the November 14 preview fallback for a cutover using the stopped depot. Source-watch egress, live ingress and writer handoff remain unqualified.

The four remaining deployed images, deployment records and three artifact buckets are preserved and checksummed under the private depot backup's `remaining-apps/` directory. With Engine `3.1.2-rc.5` and fresh isolated copies of the November 29 depot, Nanoshop and agentctl both registered and returned 200 health. Nanoshop's storefront and trusted admin passed. Its operator state and media export in `nanoshop-current/` includes 279 products, one session, one cart revision, and zero orders, payments or media objects. The older preflight export had no session. Agentctl refused anonymous access and returned two enrolled hosts and nine inbox items through its authenticated APIs. Those response files are under `agentctl-current-readback/`.

Discover production and Wine also registered on fresh isolated copies with Engine `3.1.2-rc.5`. Their public reader, trusted admin and operator probes returned 200. The verified exports from the November 29 depot are `~/backups/openorange/discover/discover-from-current-depot-20261129/` (15,478 rows, 622 chunks and 234 artifacts) and `~/backups/openorange/discover/wine-from-current-depot-20261129/` (1,171 rows, 47 chunks and 132 artifacts). All referenced files were recovered from the archived Store and checked by length and SHA-256. Both exports passed Linux amd64 plain-workerd restore and reader, admin and operator checks after restart. Discover's publication was prepared and its reader opened with the restored epoch.

An isolated, temporary export entrypoint around the exact deployed agentctl Worker read all 11 application tables of the `owner` ControlPlane object. The private `remaining-apps/agentctl-current-sql/` backup includes a checksummed SQL representation and SQLite file. SQLite reproduced all row literals and passed integrity and foreign-key checks. A one-shot Linux workerd test handler loaded the tables into the same named SQLite Durable Object. The original agentctl Worker then matched the stored host and inbox responses across two starts. Live uplink, socket replay and route handoff still need qualification.

The current Nanoshop export imported into a fresh native Node SQLite tenant and exported back to identical canonical JSON. The isolated tenant reported no restore hold and no pending provider or background operations. Production Node admin identity and live storefront handoff remain open. Lisa's five health routes still returned 502 after this offline work. Live Engine activation remains pending authorization.

All five exact deployed images passed together on a single isolated copy of the November 29 Engine depot and Store buckets. After Engine `3.1.2-rc.5` was stopped and recreated on that same copied state, all five regained readiness without app restarts. The four public reader or storefront routes and their trusted admin routes returned 200 before and after the Engine restart. Agentctl's trusted host route returned both enrolled hosts. The rehearsal used no published ports or live credentials. This qualifies shared startup and restart on the copied depot. Production activation still requires the owner decision made necessary by the failed live recovery attempt.

### Live service restored (2026-11-29 21:14 UTC)

With owner approval, Lisa selected the verified `3.1.2-rc.5` image after a checksum comparison between the stopped original and a separate local depot copy. The directories were exchanged atomically while Engine and the five apps were stopped. The original is fenced at `/var/lib/openorange/recovery/engine-rc5-20261129T210900Z/engine-slot`, and the active copy is at `/var/lib/openorange/engine`. The recovery directory records both directory identities, the comparison result and the image selection. Store and ingress stayed up, and the original init scripts served the restart.

Discover preview passed first, then Discover production, Wine, Nanoshop and agentctl passed health one at a time. The four public readers or storefronts, four private admin routes and agentctl host inventory returned 200 through the configured hostnames. Engine logged zero refused envoy registrations or storage deadlines during activation. The active copy now owns new writes. Preserve both depots and keep the old depot fenced when planning recovery or the app writer handoffs.

### Guest enrollment

Both `stats-recovery-vm` and `stuff-primary` have fresh Stats receipts. The Stats guest used Lisa's protected `live-forward` key through Threadripper. The Stuff guest used `~/.config/stuff/primary/ssh_config`; Lisa's forwarding-only key refused shell access as configured. Agent commit `eb543896e` lets the OpenRC unit start on the Stats guest's BusyBox `setpriv` without optional BPF capabilities. The first failed start left a crashed OpenRC state. After confirming that no `stats` process was running, `rc-service stats zap` and `start` recovered the installed unit.

Stuff's agent collects its publisher and both reader cgroups. The host resource API returned CPU, memory and I/O points for `stuff-publisher`, `stuff-reader-a` and `stuff-reader-b`. The `stuff` registry entry points to `stuff-primary` and probes its live public health URL. Read the three resource series from the guest host. A combined service series would require a shared parent cgroup or support for multiple units.

On the Stats guest, OpenRC enables cgroup v2 at sysinit. A single restart placed the Stats Node supervisor and its worker in `openrc.stats-node.main`. Guest-local and public health returned 200. The agent configuration maps this cgroup to `stats`, the host resource API returned CPU, memory and I/O points, and the existing Stats registry entry now points to the guest and actual unit. The pre-attribution agent configs are preserved on both guests. Both guests are in the normal [fleet deploy inventory](deploy/hosts.json).

The post-removal audit found a gap in the Stats unit series. The 23:06 UTC Node rollout recreated its directory as root-only. At 00:47 UTC, the running group was given read and traversal access for group `stats`, and the Node startup hook was updated to grant it on future starts. The receiver remained healthy. The next resource read showed fresh Stats CPU, memory and I/O points, along with fresh points for all three Stuff units.

### Preview standby on Lisa (2026-11-29)

Discover commit `5cdec3e4` gives standalone workerd the existing durable 09:00 UTC watch and readiness endpoint. The test advances the watch and checks the next alarm after restart. Linux workerd `1.20261129.1` reached a public HTTPS host and refused loopback using its default outbound capability. The Orange-specific Node connector failed because workerd does not implement its custom DNS lookup option.

The fresh live export at `~/backups/openorange/discover/preview-live-20261129T213225Z` contains 669 verified rows in 27 chunks and no referenced objects. The sole active source credential matches the configured bootstrap verifier. The restored standby `replacement-workerd-preview-20261129` passed verification and prepared publication at epoch `workerd-preview-20261129`. The source still owns production writes. The standby is reachable on Lisa's `127.0.0.1:18461` in Docker container `discover-preview-workerd`. Its release is under `/opt/discover-workerd/releases/5cdec3e4639a`, its restricted descriptor and prepared selection are under `/etc/discover-workerd/preview/`, and its state is under `/var/lib/discover-workerd/preview/`.

A new Zig build and I/O wait raised Lisa's one-minute load above the eight-core capacity. Wait for quiet before acquiring the source fence. Take a held export using `begin-backup`, `readAllRows` and `snapshot-meta`. Compare its verified `snapshotHash` with the prepared snapshot. Abort the source fence if the content changed and restore the fresh payload before attempting the handoff. Select the replacement space, verify the original operator credential locally, open the candidate launch gate, then stop and disable only `oo-app.discover-preview` while its fence is held. The current public and tailnet upstreams both use `172.29.80.23:8080`. Assign that vacated address to the standby on the existing Docker network to avoid reloading the shared ingress. Verify both host paths and retain the stopped original. The native ingress must later use the standalone listener so the old network can be removed.

The old preview telemetry endpoint targets `172.29.80.20:8080`, where `oo-stats-direct-proxy` now forwards to native Stats. `discover-preview` is absent from the current Stats service registry. The standalone config omits this private endpoint. Restore the registration and provide a dedicated producer path that preserves workerd's public-only source fetch before closing retirement verification. The production Stats release `2d848e680d70` still returns 404 for the native metric-series read route, so NS4 needs current-release measurement evidence.

### Preview live cutover (2026-11-29 22:02 UTC)

With Lisa below four on eight cores at both cutover checks, the held preview export matched the verified standby's 669 rows and object inventory. The private receipt is `~/backups/openorange/discover/preview-fenced-20261129T220148Z`. The selected standby authenticated the existing operator and opened publication at epoch `workerd-preview-20261129` while the source was fenced. OpenRC stopped `oo-app.discover-preview` and removed it from the default runlevel. The workerd container took over `172.29.80.23:8080` without an ingress reload. It owns preview writes. Reverse any future handoff from the active workerd state.

All five Lisa health routes returned 200. Preview's public reader, private admin and authenticated operator status passed on release `5cdec3e4639a`. The public connector's preview admin route returned 404. Engine and Store continued serving the four remaining apps. Preview's writable state, descriptor and standalone listener are documented above. Move the route to `127.0.0.1:18461` during the independent ingress cutover, then the old network dependency can be removed.

### Discover production and Wine standbys

Discover production's held export at `~/backups/openorange/discover/discover-fenced-20261129T220749Z` contained 15,477 rows and the same 234 verified artifacts as the depot archive. The standby comparison found one removed event, released the source fence and left the live route on the original writer. The fresh export then restored and prepared publication on `discover-production-workerd` in `replacement-workerd-production-20261129-current`, epoch `workerd-discover-20261129-live`. The candidate listens on `127.0.0.1:18462`, with descriptor in `/etc/discover-workerd/production/` and state in `/var/lib/discover-workerd/production/`. Take a fresh held comparison before switching its existing ingress address `172.29.80.22:8080`.

Wine's live export at `~/backups/openorange/discover/wine-live-20261129T221250Z` verified 1,170 rows and 132 objects. The object inventory matched the earlier verified archive. The standby `discover-wine-workerd` restored these into `replacement-workerd-wine-20261129`, epoch `workerd-wine-20261129`, on `127.0.0.1:18463`. Its descriptor and state use the same `/etc/discover-workerd/wine/` and `/var/lib/discover-workerd/wine/` layout. After Discover production, compare against a held source export, bootstrap the existing Wine owner credential, and reissue the researcher credential with the exact five scopes, three kinds and concurrency captured from its authenticated status. Verify the researcher and Foradori requests through Wine's existing `172.29.80.28:8080` route after the handoff.

### Discover production and Wine live cutovers

Discover production's final held export at `~/backups/openorange/discover/discover-fenced-20261129T221712Z` matched 15,477 rows and all 234 objects. With more than five CPU cores idle and I/O wait below 2% at the handoff, the selected workerd space opened publication, took `172.29.80.22:8080` and became the production writer. Public health and reads, private admin and authenticated operator access passed. The original service is stopped and removed from its boot runlevel.

Wine's final held export at `~/backups/openorange/discover/wine-fenced-20261129T222159Z` matched 1,170 rows and 132 objects. The selected workerd space at `172.29.80.28:8080` now owns writes. The Wine owner credential continued to work. A replacement researcher credential passed live with the same scopes, task kinds and concurrency, and the old credential returned 403. The Foradori page, private admin, operator status and public health passed. The original service is stopped and removed from its boot runlevel. The temporary bootstrap binding was removed. Wine retained its assigned ingress address and passed the reader and both credential checks after a container restart.

All five app health endpoints returned 200 after both changes. Nanoshop and agentctl remain on Engine and Store. The three Discover containers still use their assigned addresses on the retained Docker network. Switch the independent ingress to the loopback listeners before removing that network.

### Nanoshop live cutover

Nanoshop sources `bee6572` and `0633f1d` provide native private admin, operator transfer, the packaged uploader and storefront health. Build with fleet Node 26.12.1 and pnpm 11.0.2 on Linux amd64. The Alpine build container needs the GCC and C++ runtime libraries for the pinned Lightning CSS addon. The packaged executable ran on the pinned Alpine base without those build-time packages. The disposable restore matched the archived canonical state. Public health, private browser and operator access, and the packaged uploader passed. An isolated cart write survived an executable restart.

The temporary fence layer kept the source image `159a08d7ed2e` and reinstalled the existing operator-only fence gateway around its Orange Worker without changing the app schema. Rehearsal verified blocked writes, unchanged exports and resume. On Lisa, held export `~/backups/openorange/nanoshop/storied-fenced-20261129T224804Z` matched the native standby's canonical export, including 279 products, one session and zero media objects, orders or payments. The source was stopped while held and removed from its runlevel. The nonroot container `nanoshop-native` now owns writes at `172.29.80.25:8080` and listens on `127.0.0.1:18464`. The restricted gateway bindings and config live under `/etc/nanoshop-native/`, and SQLite lives at `/var/lib/nanoshop-native/storied/store.db`. Public storefront and health, private admin and the existing operator credential passed after handoff. Reverse any future handoff from the active SQLite state.

### Agentctl transport rehearsal

The exact live image `agentctl:f1189d8a1dc7` uses uplink v2. On the isolated Linux workerd restoration of all 11 tables, a temporary enrolled host authenticated and exchanged frames in both directions with an authenticated browser. After restarting workerd, the same store epoch reconnected with a new process epoch and a higher generation. Resending the acknowledged attention sequence received the same acknowledgment and left the projected inbox item identical. The live uplinks and the authoritative state handoff still need verification.

### Agentctl live cutover

The temporary export layer kept the exact Worker and added a gated control path reachable only through Lisa's private container network. The persisted fence refused new writes and upgrades with reads still available. In rehearsal it survived restart, reproduced the full dump and could be resumed. The live handoff disconnected active sockets before capturing `~/backups/openorange/agentctl/control-plane-fenced-20261129T225218Z`. All 11 tables passed exact row readback, SQLite integrity and foreign-key checks. A one-shot workerd test handler verified the same SQL rows before starting the unmodified Worker.

`agentctl-workerd` took `172.29.80.26:8080` and serves locally on `127.0.0.1:18465`. The descriptor is under `/etc/agentctl-workerd/` and SQLite storage is under `/var/lib/agentctl-workerd/control-plane/`. The held original stopped and was removed from its boot runlevel. Both original hosts reconnected over uplink v2, the nine inbox items remained visible, and anonymous host inventory was denied. At this point all five apps were off Engine and serving HTTP 200. Shared ingress, DNS, storage and tunnel cutovers are tracked separately from the app writer changes.

### NS4 native series candidate

The hypothesis is that candidate `2d5f4bf53` exposes process-attributed samples on the native metrics route while keeping the existing installation usable through an upgrade and rollback. The deployed baseline `2d848e680d70` answered 404. Build both Node bundles on Node 26.13.1 and give them identical assets and gateway configuration. On a disposable installation, enroll a host on baseline, start the candidate against the same data, and check `rss_bytes` for its exact release, source commit, Node version and process start. Require 401 without gateway identity. Start baseline again and confirm health and the same host registration. This rehearsal passed.

Five interleaved startup pairs on the busy arm64 Mac measured process user plus system CPU through the first authenticated runtime read after health, with a fresh SQLite directory per run. Baseline median was 79.277 ms (72.137–83.758), and candidate median was 79.365 ms (72.252–85.727). The median paired ratio was 1.024 (0.911–1.084). All ten runs returned the expected health and runtime checks. The difference was within the spread of this startup workload. Production deployment, attributed samples and the steady-state comparison remain open.

### Lisa independent edge and Engine shutdown

The native identity sidecar and Caddy passed a parallel rehearsal on alternate listeners, including public storefronts, OCI, private app administration and Stats. The native tunnel had four ready Cloudflare connections before stopping the old listener. Lisa now runs `stuff-identity`, `stuff-caddy`, `stuff-tunnel` and `stuff-dns` in its default runlevel. CoreDNS passed tailnet A lookups over UDP and TCP. Caddy forwards all five apps through loopback, with the private routes and public shop admin denial preserved.

The Rivet dashboard, platform observer and Engine stopped and were removed from the boot runlevel. After that, all five apps still returned HTTP 200 and their containers were detached from the old Docker network. Lisa's Versity data moved intact to `/var/lib/stuff-native/store`. The independent `stuff-store` at `127.0.0.1:7070` returned the same authenticated package pointer ETag before and after handoff. An orphaned supervisor from the earlier failed start had continued relaunching the staged Store. It was explicitly stopped before the successful migration. Native replica synchronization uses the preserved ledger under `/var/lib/stuff-native/replica-sync` and the same Stuff guest source. Its first replication pass is still being verified. The Stuff guest has a separate local Store. Its matching legacy subnet is confined to that guest.

Stats release `6b59676ee407` passed guest and external health after correcting a deployment manifest that incorrectly hashed itself. The production credentials lacked the infrastructure metrics verifier. A narrowly scoped ingest credential is stored under root-only permissions in the guest, with only its verifier passed to the service. The authenticated native RSS series returns historical and new samples with release, source commit, Node version and process start time.

For the paired request check, use the exact guest bundles from `2d848e680d70` and `6b59676ee407` with the same dashboard assets, fresh disposable SQLite directories and Node 26.13.1. On arm64 macOS, warm each process with 96 authenticated capability reads and measure its user plus system CPU between two authenticated runtime snapshots. Send 480 identical capability requests in groups of eight and check each response. Five interleaved pairs measured a baseline median of 549.41 µs of CPU per request (535.05–636.46) and a candidate median of 571.25 µs (539.61–599.11). The paired median ratio was 0.982 (0.941–1.074). Accept the native series reader on correctness and rollback evidence. The cost difference was within this workload's spread.

### Lisa runtime removal

Lisa's Stats live forward, private producer proxy, Stuff readers and Stuff origin store now use standalone services. The signed producer proxy on `127.0.0.1:18467` denies unrelated paths and rejects uncredentialed events. Stats health, both Stuff readers, the guest Store and OCI passed after switching their forwards. Native replica synchronization completed a full pass using the guest origin and preserved ledger.

At 23:11 UTC, Lisa had no enabled OpenOrange service, running OpenOrange container or active container mount under its runtime paths. The empty bridge was removed. Its stopped runtime installation, config, state and service definitions were moved to root-only `/var/lib/retired-openorange/20261129T231100Z`. This archive preserves the cold Engine depot and former Stats namespace without reactivating it. All five app endpoints returned HTTP 200 afterward. The separate Stuff guest still uses its Versity Store at its local private address. Lisa's app producers and default build/deploy commands need independent qualification, followed by the retirement observation window.

All five containers restarted individually with the OpenOrange runtime paths removed and returned HTTP 200 on both their standalone and routed endpoints. The unused egress bridge and the retired Engine and platform image tags were removed. After restart agentctl still showed nine inbox items. Threadripper reconnected over uplink v2. The other enrollment, `m1-max`, had last reported at 23:07 UTC and timed out over SSH during verification.

Discover revision `f7b76c37e505` switched the default preview and production deploy commands to workerd. A preview attempt with unreadable packaged files restored the old healthy container. The corrected nonroot package passed an isolated boot and then deployed through `make cloud-preview` at the exact revision. The preview reader and private admin returned 200. Stats accepted deployment markers from separate service credentials for Discover production and preview, Nanoshop, and agentctl. Application event delivery is a separate check.

### Post-removal deployment and producer checks

Discover preview `2d5966d44f45` and production `784137fa5640` deployed through their normal workerd targets. The exact production revision passed `make check` and `make cloud-check`. Its health, reader and private admin returned 200. A private thumbnail returned bytes matching the SHA-256 in the fenced export. Stats accepted live page, admin and status events with each exact release.

Nanoshop's default deployment built `4f589a80e1b9` for Linux amd64, verified the pinned toolchain checksums and loaded the exact image on Lisa. The disk-load check postponed activation. Once headroom returned, the same activation command verified the image ID and switched the live container. Public health and the storefront, private admin and the original operator credential passed. Stats recorded the release marker.

Agentctl routed its existing event producer to the scoped Stats receiver. Live host and inbox list requests, probes and uplink admission produced accepted events under `f1189d8a1dc7`. Threadripper and `m1-max` both reconnected.

The 00:35 UTC observation found three `m1-max` probe timeouts. Two had an uplink protocol-violation event one millisecond later and were followed by successful reconnects and probes. Threadripper probes succeeded in the same intervals. Both hosts reported connected and AHP-ready. Stats reported zero agentctl HTTP 5xx responses in the observed interval. The deployed v2 code removes a timed-out probe channel and treats a subsequent frame for an unknown channel as a protocol violation. The live events lack the close reason, so they establish the timing and recovery.

The Stuff guest Store's active init script was replaced with the independent Versity unit at 00:15 UTC on November 30. The replacement preserves the Docker invocation, private address, attached data disk, IAM and version mounts, and service name. The same container ID and start time passed health afterward. The remaining guest paths and bridge carry their original names. Caddy and identity images rebuilt from the standalone Stuff definitions, and the Caddy binary exposed its DNS module.

An isolated restart used the guest's pinned Linux amd64 Versity manifest `sha256:5da5e2cd887eec7ae6ab1cd6f5099207c754964358ab6351da2a9d6b80507e4e`, the production POSIX and fsync arguments, UID 10001, and disposable data, versions, IAM and admin volumes. A synthetic S3 credential created a bucket and wrote an object. After removing the first container, clearing the admin socket and starting a new container on the same volumes, health passed and a signed GET returned byte-identical content. This covers persistence across container replacement. The live guest startup configuration was verified in place.

Both Stuff readers and the publisher restarted on `native-db5c4ad01313` after replacing their rejected Stats credential with the current scoped credential. Both readers, the Store tunnel, npm and OCI passed. Stats accepted `registry.request` and a release-tagged `stuff.native.runtime` event from reader A. Continue checking sample coverage during observation.

At 00:39 UTC, Stats had accepted 3,290 registry events and two runtime samples. The later runtime sample from reader A carried producer counters of 4,057 accepted locally and 3,385 dropped. The retained Worker entry flushes the producer after each request, while Stats caps ingestion at 120 batches per service per minute. This is a possible contributor to the observed loss. The delivery payload does not carry the drop reason.

By 00:59 UTC, Stats had accepted 19 runtime samples. Recent event detail included `native-reader-8090`, `native-reader-8092` and `native-publisher-8094`, each tagged `native-db5c4ad01313`. Both guest host receipts were fresh, and both agentctl hosts were connected and AHP-ready.

Wine's authenticated operator status showed its first scheduled snapshot on workerd due November 30 at 22:14 UTC, with a 24-hour interval and seven retained snapshots. The retirement receipt collects the latest scheduled job ID, result and finish time from `/api/v1/operator/status`.

The workstation's 02:08 UTC probe to Stats `/health` reached its 10-second timeout before receiving a response. All five app probes in that round returned HTTP 200. Direct Stats checks from both hosts returned HTTP 200 on repeat, as did the 02:09 Threadripper and 02:13 workstation rounds. The monitor retains the timeout in its count of unsuccessful probes.

At 02:33 UTC, Stats timed out from the workstation, Threadripper, and Lisa's loopback forward. The guest's own loopback health check also timed out during a later stall. The Stats Node main thread was in uninterruptible sleep at `jbd2_log_wait_commit`. The guest uses ext4, and the production SQLite connection uses WAL with `synchronous=FULL`. Threadripper reported blocked tasks and I/O wait during the same interval. The guest and public route returned HTTP 200 by 02:35 UTC with the same Node process and release `6b59676ee407`. The VM's configured I/O latency target was already active. The checks located a guest journal wait and left the underlying device contention unassigned. All five migrated apps passed their scheduled probes during the incident.

During the 02:36 UTC follow-up, the backing `nvme0n1` stayed busy for three consecutive two-second samples. The first two ended with 661 and 148 requests in flight. A separate five-second read of cgroup `io.stat` on the same device attributed 170,074,112 written bytes to `openrc.ctrs` and 339,968 to `openrc.stats-recovery-vm`. These samples establish concurrent writes on the shared backing disk. They were taken after Stats recovered and do not attribute the earlier stall to a specific request or workload.

Threadripper's 02:39 UTC probe also timed out. The guest and public route both returned 200 at 02:40 UTC. A synchronized follow-up sampled the Node main thread once per second and the backing disk and both cgroups every two seconds. From 02:45:04 through 02:45:13 UTC, ten successive guest samples put the main thread in `jbd2_log_wait_commit`. Over the corresponding host intervals, the backing device was busy throughout each sample. The `openrc.ctrs` write counters increased by tens to hundreds of megabytes per interval, and Stats wrote less than one megabyte per interval. The workstation's 02:43 UTC and Threadripper's 02:44 UTC rounds passed all six endpoints. Guest-local and public Stats health returned HTTP 200 again at 02:45 UTC.

The workstation's 02:53 UTC round timed out before receiving HTTP responses from Discover preview and Stats. The other four app checks returned 200. Discover preview returned 200 on immediate repeat from the workstation, Threadripper, and its standalone Lisa listener. Stats also returned 200 on repeat. Threadripper's 02:54 UTC round passed all six endpoints.

### Native Stats storage follow-up

At 03:46 UTC, the guest's Node main thread waited in `fsync` through ext4's `jbd2_log_wait_commit`. Guest `/proc` syscall and descriptor samples put the waits on the installation, application observation, and infrastructure metrics SQLite WAL files. The Stats host and Lisa's routed probes both timed out while the guest was stalled.

The approved live experiment capped only Threadripper's `openrc.ctrs` writes to 20 MiB/s from 03:48:36 through 03:51:36 UTC. One workstation sent the same public Stats health request before, during, and after. Five of eight requests timed out before the cap, five of 48 during it, and four of 15 after restoring the old setting. The later misses occurred while the cap was still active. The NVMe still built up a queue, and follow-up process counters showed substantial writes outside `openrc.ctrs`. This single busy-host experiment did not establish a durable mitigation. The cap automatically expired and the original `io.max` was verified. SQLite durability settings and service processes were unchanged.

Lisa verified the archived production release `6b59676ee407` against its manifest and ran it with Node 26.13.1 on a private Unix socket. A disposable synthetic host was registered using gateway authentication. The process shut down cleanly, the complete disposable data directory was copied, and the exact release returned the same authenticated host inventory from the copy. Threadripper retained production write authority throughout.

The current Stats development and deployment paths, Discover and Nanoshop packages, and the agentctl bundler run independently of the retired runtime. Stats passed `make cloudflare-test` with 1,060 Node cases (one skipped) and 375 Workers cases. Its historical compatibility files and the existing CI install step remain. Agentctl's source integration gate passed on standalone workerd, including restart, recovery and signal cleanup. Its active v2 deployment uses the archived exact release. Deploying current v3 source requires a coordinated host rollout.

Stuff's normal native deploy path in `7ce135f2b0` passed the native test gate and verified candidate `cecfadad3f47` on the guest with `--check`. An isolated forced second-reader failure restored both prior selections with the publisher untouched. Concurrent-lock and interrupt checks passed. The candidate includes different WebAssembly bytes from the production release, which continues to serve as `native-db5c4ad01313`.
