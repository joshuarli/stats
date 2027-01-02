# Operations

Production runs in the Threadripper guest behind Threadripper ingress.
See [production in the Threadripper guest](#production-in-the-threadripper-guest)
for deployment and recovery.

## Release build

`xsh tasks.xsh -- agent-build` runs `agent/scripts/build-static.xsh`. It requires Docker
and `curl`. It downloads the pinned
[llvm-prebuilt-musl](https://github.com/laputa-systems/llvm-prebuilt-musl/releases)
release `llvm-musl-23.1.5-c4f9b08` for each architecture into
`.work/llvm-agent-build/`, verifies its sha256, and builds each musl target
with `cargo build --locked` in a container of the matching architecture
(`agent/build/Dockerfile`: Alpine 3.23 by digest, `musl-dev` headers, rustup
by checksum, the Rust channel from `rust-toolchain.toml`). The packaged `clang`
is the linker and C compiler and `llvm-ar` the archiver. The non-native
architecture runs under emulation. The script copies
`stats-<version>-<target>` into `agent/dist/` and rewrites `SHA256SUMS` plus
an `.elf.txt` program-header dump per binary. Older artifacts are left in
place. `xsh tasks.xsh -- agent-build --agent-arch x86_64` or `aarch64` builds only that one, as
`xsh tasks.xsh -- add-host --name LABEL` does for its target. It fails if an ELF has `PT_INTERP` or `NEEDED`. Each container compiles
into `.work/llvm-agent-build/target-<arch>`, never `agent/target`.

## Deployment

[IaC's Stats inventory](https://github.com/joshuarli/iac/blob/master/inventory/services/stats.toml)
owns host placement and service configuration. For host-agent deployment,
`deploy/deploy-host.xsh <key>` refuses an uncommitted tracked tree, reads the
Rust target for `<key>` from `deploy/hosts.json`, stages `agent/dist/stats-<version>-<target>`
as `stats` with a `REVISION` file holding HEAD, and runs `iac package` and
`iac deploy` for `stats:agent-<key>` (`iac` from `IAC_ROOT` or `PATH`). IaC installs
`/opt/stats-agent/releases/<release>`, switches `/opt/stats-agent/current`, owns
`/etc/init.d/stats`, restarts the service and checks that the running executable
is the new release. It preserves `/etc/stats/agent.json` and the token.

```sh
xsh tasks.xsh -- deploy                # preflight, tests, Node release, then host agents
xsh tasks.xsh -- stats-deploy-check     # guest release configuration, service status, and health
xsh tasks.xsh -- deploy-host --key <key> # one host from deploy/hosts.json through iac (stats:agent-<key>)
xsh tasks.xsh -- deploy-hosts          # every host in the manifest
xsh tasks.xsh -- rollback-host --key <key> # iac rollback stats:agent-<key> --yes
xsh tasks.xsh -- observer-deploy       # the observer release through iac (stats:observer)
xsh tasks.xsh -- recovery-deploy       # the recovery VM watchdog release through iac (stats:recovery)
xsh tasks.xsh -- smoke-deployed        # read-only live check
```

`xsh tasks.xsh -- add-host --name <label> --ssh <user@host>` provisions a host end to end. On
macOS it builds the native binary and installs a launchd user agent under the
login account. On Alpine it builds the static musl binary and installs the
OpenRC service as the `stats` user, using passwordless `doas` or `sudo`. In
both cases it creates the host when the label is new, rotates the token when
the server has the host but the target has no config, installs the binary,
config, token, and service unit, and waits for a fresh receipt. It needs a
tailnet device and SSH access to the target; `--ssh local`
installs on the machine running the command. With the `ephemeral` profile, on the
command line or registered, it refuses to rotate instead: a target without a config is
a new machine, so retire the host that has its name and rerun. A rerun updates only the binary,
config, or service unit that changed. `--profile economical` registers that
[collection profile](architecture.md#collection-profiles) and writes the settings the
server resolved into the agent's config; a later run without `--profile` keeps the
registered one. The script stops if the server does not echo the profile. A
Linux host also needs an entry in
`deploy/hosts.json` to receive `xsh tasks.xsh -- deploy-hosts` updates.

With BusyBox `setpriv`, OpenRC starts the agent as `stats` with no new
privileges. Block-latency collection requires util-linux `setpriv` and tracefs.

`xsh tasks.xsh -- stats-deploy` runs `deploy/native/deploy.xsh`: it refuses an
uncommitted tracked tree, stages a release tree with
`packages/{xsh-receiver,xsh-observe,xsh-server,xsh-dashboard}`,
`xsht-config.ini` and `REVISION`, and hands it to `iac package
stats:production` and `iac deploy stats:production` to install it in the
Threadripper guest. Observation storage ships with the server in the same
data directory. The activator checks the current release before changing the
selection and verifies that health reports the expected release after restart.
After a successful activation it records a deployment marker for the service
`stats`: version `stats-node-<commit12>`, marker id
`production:threadripper:<UTC timestamp>-<commit8>`, message
`iac deploy <commit12>`, using `STATS_DEPLOY_TOKEN_FILE` (default
`~/.config/stats/services/stats.json`). A marker failure exits nonzero after
reporting the manual command and leaves the healthy activation in place without
rolling it back.

A host deploy keeps three releases under `/opt/stats-agent/releases/`; the
previous one is the rollback target. `iac status stats:agent-<key>` shows the live
release, its health and recent activations. `xsh tasks.xsh -- add-host` still installs
`/usr/local/bin/stats` for hosts that are not in `deploy/hosts.json`.

The independent observer accepts `--smolrunners http://127.0.0.1:8787/operationalz`
on the controller host. Its local evidence records the active and maximum VM
counts, failed sessions, VM verification and outstanding runner removals.
The `smolrunners` alert opens on lost or malformed responses, scheduler
snapshots older than 30 seconds, inconsistent lanes or degraded service.
Occupied capacity alone is healthy. Use the separate worker TCP check to
distinguish listener loss from a failed VM canary. Transitions stay local by default.

To deliver new `smolrunners` and `smolrunners-worker` transitions, set
`--runner-webhook-file /etc/stats-observer/runner-webhook`. Provision a
single HTTPS URL in this file (root:stats-observer, 0640) outside the
release. Restart after rotation. The receiver must accept JSON POST
with `id`, `at`, `condition`, `transition` (open or resolve) and `text`.
Keep job details in local evidence. The aggregate runner alert waits for
the first GitHub scans when all controller checks are healthy.

Delivery is ordered and at least once. Deduplicate on `Idempotency-Key`
(the event ID). Return 2xx after acceptance. Each attempt has eight
seconds. Redirects, other statuses and network errors keep that event
at the front of the queue for retry after 30 seconds. Observation continues
independently during network retries. A local receipt write failure stops
the observer so that supervision can restart it from durable state.
Preserve `alerts.jsonl` and `runner-delivered.jsonl` together
across restarts. Pending records without receipts resume at the configured
destination. Earlier unconfigured transitions stay local. Other Stats
conditions remain local under STA-130. Host loss stops delivery.

For independent GitHub demand checks, add `--runner-apps PATH`. The private
JSON file maps each owner to `client` (GitHub App client ID), `installation`
(installation ID), `key` (private key path) and `repositories` (full names).
Use dedicated Actions-read installations. The observer samples the controller
every ten seconds and keeps scanning its last known lanes during an outage.
A restart needs a valid controller sample to learn the lanes again.
Scans run every 40 seconds. An incomplete, failed or 55-second-old scan
makes that lane and the total unknown. A queued job with spare capacity
for a minute opens an alert. Optional `--runner-health-port PORT` exposes
only redacted health at loopback `/health`. Keep the port distinct from
the observer's other listeners.

With `--incident-services NAME[,NAME...]` the observer runs `service check` for
each service every interval, in-process, and records `incident:NAME`,
`silent:NAME`, `coverage:NAME` and `cancelling:NAME` transitions in the same outbox,
with the failing operations and producer coverage in `evidence.jsonl`. A failed or
`unknown` read changes no condition. `silent` and `insufficient-coverage` open
their own condition and resolve nothing, because the producers that would show an
incident continuing may be the missing ones. Deploy the observer with the receiver.
These transitions stay local under STA-130. IaC passes
`stuff,stats` in the observer's arguments.

The observer and the recovery VM watchdog deploy the same way:
`deploy/observer/deploy.xsh` refuses an uncommitted tracked tree and stages
`observer.xsh` with its XSH modules, `stuff-content.json` and `REVISION` for
`stats:observer`. The observer's entry executable is the XSH program, run by
the host's `xsh`; it runs `check hosts` and `service check` in-process from
the `xsh-statsctl` modules, and uses `openssl` for GitHub App signing.
`deploy/native/recovery-deploy.xsh` stages `stats-recovery-vm-watchdog` for
`stats:recovery`. IaC holds the observer's arguments in its unit and writes
`/etc/init.d/stats-recovery-vm` and `/etc/init.d/stats-recovery-vm-watchdog`.
Deploying the observer needs `xsh` and `openssl` on its host.
[Delegation](delegation.md) lists the environments.

## Ingest protocol upgrades

Ingest has no negotiation or JSON fallback. Deploy a compatible receiver before
updating agents, and include every host, not only `deploy/hosts.json`. Stage and
verify both Linux architectures and each macOS binary before stopping agents.
After deployment, run `xsh tasks.xsh -- smoke-deployed` and check fresh receipts and retained
history for every host. A pause longer than the in-memory queue loses samples.

Roll back the receiver and affected agents together across a protocol break.
See [receiver recovery](#production-in-the-threadripper-guest) for receiver rollback
and state recovery.
`xsh tasks.xsh -- rollback-host --key <key>` reactivates the previous retained host release.

## Measuring a deployment with statsctl

`packages/xsh-statsctl/statsctl.xsh` (written as `statsctl` below) answers
whether a deployed version used fewer resources for the same work. It reads
the production origin through the tailnet gateway, so run it from a tailnet
device; it sends no credential:

```sh
statsctl help workflow
statsctl service inspect --service stats --json   # producer package, cgroup reason per host
statsctl service update --service discover --health-url https://hq.17166969.xyz/healthz
statsctl service deployments --service stats --json
statsctl verify --service stats --deployment DEPLOYMENT_ID --window 1h --policy bench/policies/service-example.json --json
```

`statsctl help workflow` holds the full recipes and `statsctl help verify`
the policy fields; this page does not copy them. Exit codes: 0 read succeeded
or improved, 2 usage or a deploy marker conflict, 3 authentication (a login
page, a redirect, 401 or 403), 4 transport or contract failure, 5 pending or
insufficient data (or a service check finding a pending probe or marker, a
silent producer, insufficient producer coverage, or an unproven unknown
incident state), 6 unchanged or confounded, 7 regressed or a service check
finding health down or an ongoing incident, 8 findings. `--json` prints one
`statsctl/1` document.

### The statsctl contract

Command definitions in `packages/xsh-statsctl/commands.xsh` own mutation
access, flags and examples (`app.xsh` dispatches them and `help.xsh`
generates help). Run `statsctl help workflow` and the command's help before
use. `--json` returns one `statsctl/1` envelope; diagnostics go to stderr.
Decoders reject incompatible schemas rather than guessing.

Read requests use gateway identity. Mutations that need host or service tokens
read protected credential files (`credentials.xsh`). Never put tokens in argv,
snapshots or reports. `remote.xsh` owns request limits and read retries: a
dropped connection or a 502, 503 or 504 is retried twice, and a read that
times out is attempted once because the server may still be running it. JSON
responses are capped at 1 MiB, history and export responses at 8 MiB, and
marker replies at 64 KiB; requests have a 15-second deadline except backup
export and import, which allow 120 seconds (`backup_cmd.xsh` retries its
reads and writes up to six attempts).

## Local resource awareness

The agent starts its local awareness server with the collector when the runtime
socket directory is available (`$XDG_RUNTIME_DIR/stats` or
`$HOME/.local/state/stats`), or on the shared socket that the Linux service units
name. It survives upload failures and continues until
the agent stops; the runtime joins the service threads before exiting. Usage,
bounds and rollback are in [awareness.md](awareness.md).

```sh
stats status --json
stats ps --group-by agent
stats warnings --active --json
stats warnings --follow --after N
stats explain --pid PID
stats register --pid PID --run RUN --agent NAME --repo REPO
```

The server runs only on the local host and does not require the receiver,
Threadripper, a menu bar or a privileged helper. To roll back the awareness
surface, stop the viewer and hooks first, then deploy the previous agent binary;
the Unix socket and checkpoint beside it are private per-user state. Deleting
that state only loses local warning history, not host telemetry.

## Observability

The receiver writes fixed JSON lines to stdout for startup, listening, checkpoint
failures and unexpected errors. `GET /api/v1/runtime` holds the live counters.

### Watch from outside Threadripper

`.github/workflows/outside-watch.yml` runs [`outside-watch.xsh`](../.github/workflows/scripts/outside-watch.xsh)
on a GitHub runner, so it still works when Threadripper is down. Two things start it:

- **Stuff's registry watch**, a cron job on Threadripper, reads the same public endpoints every two
  minutes and starts this workflow when one fails and again when all recover. See
  [alert on failed reads](https://github.com/laputa-systems/stuff/blob/main/docs/registry-failover.md#alert-on-failed-reads).
- **GitHub's schedule** is the only trigger left when Threadripper, its network or its cron is down.
  It asks for a run every 15 minutes, but GitHub starts them hours apart, so such an outage can go
  unnoticed for hours (STA-160).

It reads the Stuff overview (`llms.txt`), the public crates, npm and PyPI catalogs, the OCI ping and
the mirror's `SHA256SUMS`, all served from Threadripper, and checks each body. Keep these endpoints
and checks in step with the registry watch: a failure that only the registry watch sees opens no
issue. A response
marked `x-stuff-served-by: replica` counts as a failure: Stuff's replica answered because Threadripper
did not. When one endpoint fails three times in a row it opens an issue labelled `outside-watch` that names the owner, and that run fails. GitHub
sends the notifications. Later runs add nothing while the issue is open, and the first healthy run
closes it. Closing the issue by hand during an outage opens a new one.

Stats' own address is tailnet-only, so a GitHub runner cannot reach it. The watch therefore notices
a lost host or tunnel, but not Stats failing alone, an incident or silent producer that Stats
records, or a stopped observer. GitHub may start scheduled runs late or skip them, and disables the schedule after
60 days without a commit.

## Run the server

The server runs from the repository with `xsh`. See
[architecture](architecture.md#xsh-server).

```sh
mkdir -p "$HOME/.local/share/stats-node"
STATS_DATA_DIR="$HOME/.local/share/stats-node" \
  STATS_LISTEN=127.0.0.1:18791 \
  STATS_AUTH=tailscale \
  xsh packages/xsh-server/server.xsh
```

| Variable | Meaning |
| --- | --- |
| `STATS_DATA_DIR` | Required. An existing directory; the database is `stats.sqlite` inside it. Only one server may use it at a time: the server holds an exclusive `fs.lock` on the directory, and a second one exits 2 with `stats: STATS_DATA_DIR ... is in use by another server`. |
| `STATS_SOURCE_COMMIT` | Optional lowercase hexadecimal source commit identifier, exposed in startup identity and the authenticated runtime snapshot. |
| `APPLICATION_EVENTS_RELEASE` | Optional release identifier, exposed in `/health` and the authenticated runtime snapshot. |
| `STATS_AUTH` | Required: `tailscale` or `gateway`; there is no default, so a unit that loses the setting fails to start instead of trusting identity headers. Gateway mode requires the trusted proxy to strip identity headers and assert its secret and tailnet identity. |
| `STATS_GATEWAY_SECRET_FILE` | In gateway mode, path to a readable file containing the shared single-line secret. |
| `STATS_LISTEN` | `IPV4:PORT`, `[IPV6]:PORT`, or `unix:/absolute/path.sock`. Default `127.0.0.1:18791`; port `0` picks a free one. A socket's directory must exist; a stale socket file is replaced, a live one stops startup with exit 2, and the socket is `0600` and removed on shutdown. |

A missing or invalid value stops startup with exit code 2 and a
`stats: <variable> ...` line on stderr; any other startup failure exits 1.
Once listening, the server prints a `startup_identity` line with the release,
source commit, XSH process identity and schema versions, then
`{"event":"listening","host":...,"port":...}`. The authenticated runtime
snapshot exposes the same identity; the observation store has no schema
version marker. On `SIGTERM` or `SIGINT` it stops admitting connections,
finishes active requests and exits 0; a request still running after 9 seconds
makes it exit 1. An XSH runtime fault, such as an out-of-range index, ends the
whole server process; the OpenRC unit's `supervise-daemon` restarts it after
3 seconds.

All file-backed SQLite databases use WAL with `synchronous=FULL` and
immediate write transactions. Each writer waits up to 5 seconds for SQLite's
single write lock, then the request fails with 500 and the client retries.
The scheduler truncates the WAL every 60 seconds; checkpoint results appear in
the runtime snapshot.

Back up the whole `STATS_DATA_DIR` while the server is stopped. It holds
`stats.sqlite`, `stats.sqlite.observe/` (one database per observation service),
`stats.sqlite.metrics/` and `.stats-server-state`. `statsctl backup objects`
lists only the `installation` object; `statsctl backup export --out DIR`
exports it. Observation stores are not part of the logical backup. A complete
backup is a copy of the whole data directory taken with `stats-node.main`
stopped.

In the default `tailscale` mode, every path other than `/health` and ingest
needs a `Tailscale-User-Login` header, which `tailscale serve` adds for tailnet
users, and a loopback TCP peer or the configured Unix socket. Only a loopback
or Unix listener is trusted, because XSH does not expose the peer address. A
connection on a Unix socket is trusted as transport, because only the owning
user and root can open it; it still needs the header:

```sh
tailscale serve --bg --http=18790 http://127.0.0.1:18791
```

In `gateway` mode, the trusted proxy instead supplies `Stats-Gateway-Secret` and
`Stats-Tailnet-Identity` (`user:<login>` or `tags:tag:<label>[,tag:...]`, at
most 512 characters). Protect the secret file and restrict access to the
server listener; the proxy must remove client-supplied identity headers before
adding its own.

Because `tailscale serve` attaches the identity to every request from a
user's device, a page on another site could otherwise drive writes. Every
`/api/v1` request that is not `GET`, `HEAD`, or `OPTIONS` is rejected with
`403 forbidden` when its `Origin` differs from the request's own origin
(`Host`, with `X-Forwarded-Proto: https` for TLS) or its `Sec-Fetch-Site` is
`cross-site`. Clients that send neither header, such as `curl` and
`statsctl`, are unaffected. `POST /api/v1/admin/hosts`,
`POST /api/v1/admin/services`, host retirement and `PATCH` on admin hosts or
services also require `Content-Type: application/json` and answer
`415 unsupported_media_type` otherwise.

### Production in the Threadripper guest

Production still runs the last Node release, built from master before this
change, until the coordinated iac change lands; the guest needs `xsh`
installed before the XSH release can run there.

Threadripper terminates HTTPS for `stats.17166969.xyz` on its Tailscale address.
Caddy uses the identity sidecar and forwards authenticated traffic with
`Stats-Gateway-Secret` to `127.0.0.1:18489`. The local SSH forward reaches
`127.0.0.1:8080` in `stats-recovery-vm`. The guest runs `stats-node.main`
and owns the SQLite data. `deploy/node/stats-node.openrc` starts `/usr/bin/xsh`
on `packages/xsh-server/server.xsh`, and its `supervise-daemon` restarts the
server 3 seconds after it exits. The same hostname on port 18467 accepts only
signed application-event and deployment-marker POSTs. The IaC stats-edge
unit translates the source of local container traffic to that port on
Threadripper's tailnet address. The gateway verifies identity and Stats
still checks each service token. Port 443 has no such translation.

Production moved to Node on 2026-11-26.
On 2026-11-26 at 15:53 UTC the OpenOrange units, the stats-infra-collector,
the Engine container, Docker and all their data were deleted from the guest;
its root filesystem went from 92% to 7% used. There is no OpenOrange rollback.

Lisa's shared edge and its applications moved to standalone services on
November 29. Runtime retirement closed November 30 after restart, ingress,
producer and replica checks. See the [retirement record](https://github.com/joshuarli/stats/blob/e3102e564/campaign-no-oo.md)
for release identities, guest journal stalls and the confirmed recovery checks.

On 2026-11-27 around 04:21 UTC the host's
`~/.local/share/stats-live-recovery/20261118/` was removed while QEMU still held
the qcow2 open, so the installation kept serving until Threadripper rebooted on
2026-11-28; with no disk or seed ISO the VM could not start and the public
origin returned 502. The guest was rebuilt fresh at 21:07 UTC from the Alpine
3.24 cloud base at the same path: Node 26.13.1 in `/opt/node`, release
`2d848e680d70`, and an empty installation with no host or service registrations.
All telemetry before 2026-11-28 21:09 UTC is gone. At 21:25 UTC the four
remote producers (`threadripper`, `lisa`, `tim`, `m1-max`) were re-registered
with `deploy/node/restore-registrations.xsh` from SHA-256 verifiers computed on
each host. `sentry` is this Mac: its host and the nine services in
`~/.config/stats/services/` were restored at 21:37 UTC from their own token
verifiers, with `statsctl check hosts --hosts lisa,threadripper,sentry,tim,m1-max` passing for all five expected hosts. The
stale 19.2 GiB Nov 18 guest backup was deleted. The new guest
has a new SSH host key: Lisa's and the host's `known_hosts` entries for
`stats-native-rehearsal` were replaced to match, and the guest's
`/etc/ssh/sshd_config.d/01-rehearsal-forward.conf` permits the loopback forward
to 8080. The overlay disk now names the copied `base.qcow2` beside it in the
recovery directory, so it no longer depends on the build tree. The rebase was
done during a planned guest stop at 21:28 UTC; the receiver unit came back
without intervention and public health stayed 200.

The default OpenRC runlevel starts `stats-recovery-vm` and its watchdog,
`stats-local-tunnel`, `stats-edge-identity`, and `stats-edge` on Threadripper.
The guest starts `stats-node.main`. The VM unit fails loudly if its disk
or seed ISO is missing, and the receiver unit retries without limit. On 2026-11-28
each entry's runlevel link and started status were verified without a host
reboot; no reboot was performed as part of the repair. Durable roots are
declared in `/etc/conf.d/stats-recovery-vm`; never remove the recovery
directory while QEMU holds its disk or a backing file. Run
`deploy/native/cleanup-guard.xsh DIR [CONFIG]` first: it refuses when the
unit's `recovery_dir`, a QEMU process's cwd/command line, or an open file
still points into that directory.

On 2026-12-05 the recovery directory was missing again. QEMU still held the
unlinked disk and seed ISO open, so they were preserved through a graceful
shutdown and recovered to `/var/lib/stats-recovery-vm`. The guest restarted
with its original SQLite data and release; no backup rollback was needed.

The guest has 2 GiB and a virtio balloon with free page reporting
(the `stats:recovery` unit in IaC); its cgroup
reserves `memory.min 1G`. Until 2026-11-26 it had 4 GiB and a 5 GiB
reservation, and QEMU kept every page the guest had touched, so the host
showed about 4.1 GiB resident while Stats used under 300 MiB (mostly page
cache). After the change the host shows about 640 MiB and the guest 180 MiB
used.

| Piece | Location |
| --- | --- |
| Unit | `/etc/init.d/stats-node` ([source](../deploy/node/stats-node.openrc)), instance `stats-node.main`, user `stats-node`; runs `/usr/bin/xsh` on `packages/xsh-server/server.xsh` |
| Release | `/opt/stats-node/releases/<commit12>/packages/{xsh-receiver,xsh-observe,xsh-server,xsh-dashboard}`, `xsht-config.ini` and `REVISION`; `/opt/stats-node/current` links to the active release |
| Configuration | `/etc/conf.d/stats-node.main` (`stats_data`, `stats_listen`) |
| Secrets | `/etc/stats-node/gateway-secret`, `/etc/stats-node/verifiers.env` (`INFRA_METRICS_TOKEN_SHA256`), root:stats-node 0640 |
| Data | `/var/lib/stats-node/main/`: `stats.sqlite`, `stats.sqlite.observe/`, `stats.sqlite.metrics/`, `RESET.json` |

OpenRC creates a cgroup for each instance. The startup hook gives group
`stats` read and traversal access on the instance cgroup so the host agent
can collect CPU, memory and I/O counters after each restart.

The server runs with `STATS_AUTH=gateway` and the guest's ordinary network, so
service probes reach their health URLs. The authoritative deployment command is
`xsh tasks.xsh -- stats-deploy` ([source](../deploy/native/deploy.xsh)): it refuses an
uncommitted tree, builds a release tree and hands it to `iac package stats:production`
and `iac deploy stats:production` (see [delegation](delegation.md)). IaC reaches the
guest through Threadripper's guest SSH route, installs and verifies the
release, switches `/opt/stats-node/current`, restarts `stats-node.main` and
requires `/health` to report `stats-node-<release>` with status `ok` or
`degraded`. A failed restart or probe restores the previous link and
configuration; an interrupted deploy is settled by the next `iac deploy` or
`iac rollback`. After a successful activation the script records a deployment
marker for the service `stats`: version `stats-node-<commit12>` (the
release the health body reports), marker id
`production:threadripper:<UTC timestamp>-<commit8>`, message
`iac deploy <commit12>`, using `STATS_DEPLOY_TOKEN_FILE` (default
`~/.config/stats/services/stats.json`). A marker failure exits nonzero after
reporting the manual command and leaves the healthy activation in place without
rolling it back. Keep the existing SQLite data and verify guest-local and
canonical health.

#### Rolling back the receiver

`xsh tasks.xsh -- stats-rollback` (`deploy/native/deploy.xsh --rollback [RELEASE]`; `--release <release>` names one) first reads `iac status stats:production --json` and changes nothing until it passes four checks. The target is the named release or `rollback_to`, with an optional `stats-node-` prefix removed, and must be 12 lowercase hex characters, which is how iac names a release. It must also appear in `recorded_releases`, differ from the live release, and the status must report no `in_progress` run (settle one with `iac settle stats:production` first). Then it runs `iac rollback stats:production <release> --yes`.

A target that predates frame digests (commit 722d6e1, first deployed in `stats-node-5ca0b420ddce`) needs one step before that, because the store keeps the digest table and both triggers, the older release keeps writing digest rows into them, and it rejects a snapshot that includes the table. When the repository cannot show that the target contains 722d6e1, the script stops `stats-node.main` in the guest and pipes [`drop-frame-digests.xsh`](../deploy/native/drop-frame-digests.xsh) to `xsh` through `guest-ssh.xsh` as `stats-node`. The script opens `stats.sqlite` and every `stats.sqlite.observe/*.sqlite` in turn and takes each store's exclusive lock first, so a store still in use changes nothing and the script exits 2. It then drops `observe_frame_digest_insert`, `observe_frame_digest_delete` and `observe_frame_digests` with one transaction per store, committed one store after another. A crash between commits leaves some stores dropped and some not, which is safe: the drop is idempotent, so rerun the command. An unknown or unresolvable target counts as older, and dropping the digests for a target that has them is harmless because the current release rebuilds them from the stored frames at its first open. A target that contains 722d6e1 leaves the stores alone.

If the drop fails, `iac rollback` never ran, so the script starts `stats-node.main` again at once. If `iac rollback` exits non-zero after the receiver was stopped, the script prints `checking iac status (up to ~5 min)` and reads `iac status` again, which waits on the readiness probe, so do not interrupt it. It starts the receiver (a no-op when it is running) unless iac reports an interrupted run, then exits with iac's status. With an interrupted run or an unreadable status it prints the recovery instead (`iac settle stats:production`, then rerun or start the receiver with `xsh deploy/native/guest-ssh.xsh 'rc-service stats-node.main start'`). The [rollback caveats](roadmap.md#stuff-production-qualification-2026-12-20) about the retention cap still apply.

#### Rolling back to the last Node release

Release `4ec18abadc83` opens a schema version 16 database, but ignores what versions 14
to 16 added. Until you roll forward again:

- Every host uses the 45-second rule, so an economical host reads offline between uploads.
- A finite service without a health URL reads `missing`.
- Retired hosts are listed as revoked and their tokens refused. If that release rotates such a
  token, the token works until the newer release runs again.
- Guests are listed as ordinary hosts.

#### Draining observation stores offline

`server.xsh drain` opens every observation store under `STATS_DATA_DIR`, runs
cleanup until no store reports more work, and prints one `observe_drained`
line. It takes the data directory's lock, so it exits 2 while the server is up.
An interrupted drain keeps what it committed, and the next run continues.

Use it in the deploy window when a release would otherwise start with a large
cleanup backlog. Free space must exceed twice the data directory, because the
backup is as large as the data:

```sh
du -sk /var/lib/stats-node/main; df -k /var/lib/stats-node
rc-service stats-node.main stop
cp -a /var/lib/stats-node/main /var/lib/stats-node/pre-drain
cd /opt/stats-node/current
doas -u stats-node env STATS_DATA_DIR=/var/lib/stats-node/main xsh packages/xsh-server/server.xsh drain
```

To abandon the deploy, stop the service, move `main` aside, copy `pre-drain`
back to `main` and start the previous release. The drain frees pages inside the
files but does not shrink them.

### The tailnet origin

`tailscale serve` attaches the caller's identity to every tailnet request, so
`deploy/deployed-smoke.xsh` reports its no-credentials check as a failure against
the tailnet origin; the rejection paths are covered by `xsht test tools/tests`,
where `tools/tests/agent_test.xsh` runs `deploy/deployed-smoke.xsh` and both
agents against a loopback server (`xsh tasks.xsh -- local-stack --state DIR`).

Provision a host with
`POST /api/v1/admin/hosts` and `{"name": "<label>"}`; the token is shown once. Set or
change a profile with `PATCH /api/v1/admin/hosts/<id>` and
`{"collection": {"profile": "economical"}}`, and change the agent's config to match. Register a virtual machine under the machine it runs on with
`PATCH /api/v1/admin/hosts/<id>` and `{"guestOf": "<machine id>"}`, so the Hosts page does not count
its hardware twice; [guests](architecture.md#guests) has the rules.

Retire a machine that is gone for good, by ID because names repeat:

```sh
statsctl hosts --json
statsctl host retire --host h_... --reason worker-destroyed
statsctl hosts --retired --json
```

[Host retirement](architecture.md#host-retirement) says what that keeps and refuses.

`statsctl` sends no credential to either origin: the gateway and `tailscale serve`
both add the identity.

Verify the expected online roster with an authenticated read from the
service that accepts production ingest.

```sh
statsctl check hosts --hosts threadripper --max-age 2m --json
```

Exit 7 means at least one expected host is missing, ambiguous, revoked,
retired, or stale. Take a retired host out of the expected list. The check uses the server receipt timestamp, so a dashboard
snapshot can return HTTP 200 while this check fails. A host with a
[collection profile](architecture.md#collection-profiles) is judged by its registered
interval, and can also be `offline`, `awaiting-first-observation` or `unknown`. An explicit
`--max-age` applies to every host, so leave it out when the list has an economical
host. Repeat across two
reporting intervals during recovery and verify history for the affected
range separately.

## Services and deploy markers

A service names the hosts a deployable runs on. A deploy script records each
release with a marker, authenticated by the service's deploy token. Routes,
rules, and responses are in `docs/architecture.md`
([Services and deploy markers](architecture.md#services-and-deploy-markers)).
The statsctl commands `deploy mark`, `services`, and `service deployments`
record and read markers.

Create a service once with a human credential. The 201 response is the only
place the deploy token appears, so write it straight to an owner-only file.
From a tailnet device the gateway asserts identity, so the request carries no
credential:

```sh
umask 077
mkdir -p .work/credentials
curl -sS https://stats.17166969.xyz/api/v1/admin/services \
  -H 'Content-Type: application/json' \
  -d '{"name":"web","hostIds":["h_..."],"healthUrl":"https://web.example.com/health","unit":"web.service"}' \
  > .work/credentials/web-deploy.json
```

Record a deploy after it succeeds. The token file is the creation response
saved above. `statsctl` checks its mode is 0600 and its `name` equals `--service`,
sends the token only in the `Authorization` header, and sends no other
credential. `--host` defaults to the service's `hostIds` from
the file, and `--marker-id` defaults to `v-<version>`, so repeating a deploy is
idempotent:

```sh
statsctl deploy mark --service stats-node --version COMMIT --message release --token-file .work/credentials/stats-node-deploy.json --origin http://threadripper.tailcf741.ts.net:18790
statsctl service deployments --service stats-node --origin http://threadripper.tailcf741.ts.net:18790
```

Replace `COMMIT` with the version, such as `git rev-parse --short=12 HEAD`.
Give each deploy its own `--marker-id`, such as `d-<commit>-<UTC deploy time>`, so a
later rollback to an already-marked commit still shows on the timeline. With the
`v-<version>` default, that repeat would be a no-op.

A new marker answers 201. Sending the same marker again answers 200 with the
stored one, so a retry is safe; `deploy mark` exits 0 for both. Pass
`--at-ms` with the recorded activation time to make a delayed retry keep it;
without it the server stamps the receive time. The same
`markerId` with a different version, message, host set, or `--at-ms` answers
409, which
`deploy mark` reports as `marker_conflict` with exit 2. A 401 or 403 exits 3,
and so does a redirect or login page (`access_challenge`).

The marker `POST` goes to `/ingest/services/NAME/deployments` and ignores
gateway and Tailscale identity, so any process that can reach the origin can
mark with the token; the readback stays on `/api/v1` and needs identity.

### Comparing a service's deployments

Once a service has two markers more than the window apart and its hosts have
reported across both, the dashboard's Services page and `verify` compare
them. The Services page is `/services`. It lists each service once, worst first; use on each
host is under the service's Resources. A service page is `/service/NAME`, with
the deployments timeline and the before and after table. A source the service
lacks (no health URL, no host data in a window) shows as unavailable, never zero.

```sh
statsctl verify --service stats-node --deployment latest --policy bench/policies/service-example.json --origin http://threadripper.tailcf741.ts.net:18790 --json
```

The policy is strict JSON, schema `statsctl-policy/1`, with `id`, `hypothesis`,
`service`, `metric`, `operation`, `work`, `direction`, `minChangePercent`,
`floor`, and `window`. `metric` is one of the level metrics or application
metrics in [Service comparison](architecture.md#service-comparison). A level
metric rejects `operation` and `work`; `application.duration` and
`application.failure` require `operation`; the per-work metrics require
`operation` and `work`. There are no guardrails and no waiting. It makes one
read. Exit 0 improved, 5 pending (the after window has not settled; run it
again), insufficient-data (a source or counter is unavailable) or
insufficient-coverage (fewer producers reported than
[expected](integration.md#producer-coverage)), 6 unchanged
or confounded, 7 regressed. Every output states that resource levels and
per-work ratios are descriptive, not causal. A per-work ratio is unavailable,
with the reason, when the operation's counter is incomplete or the service
cgroup is shared by more than one operation. Service CPU and I/O per work are
per observed work, and the verdict says so: Stats does not record producer
drops, rejected batches or sequence gaps. A truncated or failed application read
makes every application metric `insufficient-data` with reason code
`application-truncated` or `application-unavailable`, and a five-minute bucket
with no events while the service was up does the same for CPU and I/O per work
with `application-gap`. Host metrics include every process
on the hosts the marker names; when the agents on those hosts report the
service's cgroup in both windows, `service.cpu`, `service.memory`, and
`service.io` supersede `host.cpu`, `host.memory`, and `host.disk`. The host rows
stay in the response after the rest, marked `supersededBy`, so a policy on a
host metric is still judged and carries a reason naming the better measure.

The server probes each service's `healthUrl` every 60 seconds. Configure a
reachable endpoint for every service. A container without access to an
endpoint records the probe as down.
