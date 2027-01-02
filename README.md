# Stats

Stats monitors Linux and macOS hosts and displays their telemetry in a
tailnet-only dashboard. The agent samples every 15 seconds by default and
uploads binary batches over HTTPS. Threadripper handles HTTPS and tailnet
identity. One [XSH](packages/xsh-server/README.md) process with SQLite runs in its `stats-recovery-vm` guest.

See [host provisioning](docs/operations.md#deployment) and the
[application telemetry guide](docs/integration.md).

## Install the agent

Download the installer from a [release](https://github.com/joshuarli/stats/releases)
and run it as root on Linux (OpenRC or systemd) or as your user on macOS
(launchd). It selects the binary, verifies it against `SHA256SUMS`, and sets up
the service. A missing manifest, missing verifier, malformed checksum or mismatch
stops installation. Verify the release asset before using the manual path below.
Provision the host to get a `hostId` and token, place them in the
config and token files the installer prints, then start the service.

To install manually, use the verified release binary for your platform,
provision the host, then run the following on Linux.

```sh
useradd --system --no-create-home --shell /usr/sbin/nologin stats
install -m 0755 stats /usr/local/bin/stats
install -d -m 0700 -o stats -g stats /etc/stats
install -m 0600 -o stats -g stats agent.json /etc/stats/agent.json
install -m 0600 -o stats -g stats token /etc/stats/token
```

Start it with one of:

- systemd: install `agent/contrib/systemd/stats.service` to
  `/etc/systemd/system/`, then `systemctl daemon-reload` and
  `systemctl enable --now stats`.
- OpenRC (Alpine): install `agent/contrib/openrc/stats`, then
  `rc-service stats start`.
- No service manager: `agent/contrib/supervise.xsh /etc/stats/agent.json`.

Stop it with SIGTERM; the supervisor and service scripts stop the child and
keep the configuration. [Retire the host](docs/architecture.md#host-retirement), or revoke its
credential if it may return, before removing the binary, configuration, and token.

## Install on macOS or Alpine

From a tailnet device with this repository, point it at the host:

```sh
xsh tasks.xsh -- add-host --name m1-max --ssh josh@m1-max
```

The target detects the remote OS. On macOS it builds the native binary and
installs a launchd user agent under the login account, with no root. On Alpine
it builds the static musl binary and installs an OpenRC service that runs as
the `stats` user, using passwordless `doas` or `sudo`. Either way it creates
the host when the name is new, rotates the token when the server knows the host
but the target has no config, installs the binary, config, token, and service
unit, and waits for the first upload. Set `--ssh local`, or omit `--ssh`, to set up
the machine running the command. Rerunning keeps the existing host, token and
optional agent settings while updating the endpoint, host ID and token-file path.

To install the macOS agent by hand, use the verified release binary for your
platform, provision the host, then:

```sh
install -d -m 0700 ~/.local/bin ~/.config/stats
install -m 0755 stats ~/.local/bin/stats
install -m 0600 agent.json token ~/.config/stats/
sed "s|HOME_DIR|$HOME|g" agent/contrib/launchd/xyz.17166969.stats.plist \
  > ~/Library/LaunchAgents/xyz.17166969.stats.plist
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/xyz.17166969.stats.plist
```

Set `tokenFile` in `agent.json` to the absolute path of `~/.config/stats/token`.
Logs go to `~/Library/Logs/stats.log`. Stop it with
`launchctl bootout "gui/$(id -u)/xyz.17166969.stats"`.

macOS has no pressure stall information, so `psi` is reported as
unavailable; the kernel's memory pressure level (normal, warn, critical) is sent
instead, and the dashboard charts the share of time at each. It has no I/O wait, steal time, interface transmit drops, or disk
busy time, so those fields are absent and the dashboard hides disk busy time
for the host. Disks are the physical devices IOKit reports, without disk
images. Network
interfaces default to Ethernet-type `en*` ports, and filesystems to writable
local volumes that Finder shows plus the `/System/Volumes/Data` volume. The
binary links only system libraries and frameworks.

On macOS the agent also reports GPU busy time and GPU energy from IOReport, a
private library it opens at runtime, and whole-system power from the battery's
power telemetry, which updates about once a minute. Either group is reported
unavailable when its source is missing, for example system power on a Mac
without a battery. CPU, DRAM, and Neural Engine energy are not reported: their
IOReport counters do not advance for an unprivileged process.

On Linux the agent reads top-level CPU package zones in
`/sys/class/powercap` and discharging batteries in `/sys/class/power_supply`.
CPU package and battery discharge appear as separate power series. Package
subzones and Linux GPU energy are excluded. Missing permissions or incomplete
readings leave gaps. Counter wraps, resets, and package changes also leave gaps.

Power collection never changes permissions. To enable a root-only package
counter, grant the agent account read access to that package's `energy_uj`
through your host's device-permission policy. On OpenRC hosts without udev,
apply that policy in a local service after the powercap driver loads, and
reapply it after driver reloads. Keep the agent unprivileged. Deploy the updated
receiver before agents that emit the extended STB2 power fields.

## Configuration

The config and the token file must be regular, owner-only files (no group or
other permission bits, no symlinks) owned by the running user. A token is
never accepted in argv or written to logs.

```json
{
  "endpoint": "https://telemetry.example.com",
  "hostId": "h_0123456789abcdef0123456789abcdef",
  "tokenFile": "/etc/stats/token",
  "sampleIntervalMs": 15000,
  "uploadIntervalMs": 30000,
  "maxQueueSamples": 16,
  "requestTimeoutMs": 10000,
  "services": [{ "name": "stats-node", "unit": "stats-node.service" }]
}
```

Only `endpoint`, `hostId`, and `tokenFile` are required; the interval, queue,
and timeout values shown are the defaults. Unknown keys are rejected, and
`agent/src/config.rs` holds the accepted range of each value.
`sampleIntervalMs` must be at least 15000 because raw history uses a
15-second step, and `uploadIntervalMs` must be at least 10000 to stay under
the server's six ingest requests per host per minute.

`includeVirtualInterfaces` and `includeVirtualFilesystems` are optional and
default to `false`. By default the agent reports only physical network
interfaces (those with a sysfs `device` link, so no `veth*`, bridges, or
tunnels) and skips `tmpfs` and `overlay` mounts, which container hosts have
dozens of. Set either to `true` to report them again; each list is still
capped at 16.

`families` is optional and names the metric groups to read; the default is all of
them: `cpu`, `load`, `mem`, `uptime`, `disks`, `nets`, `psi`, `filesystems`, `block`,
`gpu`, `power` and `services`. At least one of the first four is required. A group
left out is absent from every sample and is not reported as unavailable. Agents
older than this key refuse it.

The intervals, timeout, queue and families can come from a
[collection profile](docs/architecture.md#collection-profiles) registered for the
host at the server, which then judges the host by its own upload interval.

A Linux release can attach a `block` latency histogram using its embedded
eBPF probe. Source builds opt in with the `block-latency` feature; see
[building the agent](docs/development.md#build-the-agent).
Loading needs tracefs mounted and `CAP_BPF`/`CAP_PERFMON` (or `CAP_SYS_ADMIN`
on older kernels); the shipped systemd and OpenRC units grant exactly those two
capabilities and remount tracefs for the `stats` group. If the probe fails to
load, or a read fails, `block` is absent from the sample. macOS builds never
contain or load BPF code.

`services` is optional and lists at most 16 services, each a `name` (the
service name on the server, 1-32 lowercase letters, digits, or hyphens,
starting with a letter) and a `unit`. On a host with a cgroup v2 hierarchy at
`/sys/fs/cgroup`, each sample reads that unit's `cpu.stat` `usage_usec`,
`memory.current`, `memory.peak` where the kernel has it, and `io.stat` summed
over its devices, and sends them as the `services` group
([`docs/protocol.md`](docs/protocol.md)). The unit picks the cgroup:

| `unit` | cgroup under `/sys/fs/cgroup` |
| --- | --- |
| `openrc.<name>` | `openrc.<name>` |
| `name.service` | `system.slice/name.service` |
| `name@instance.service` | `system.slice/system-name.slice/name@instance.service` (`-` in `name` becomes `\x2d`) |
| `docker-<id>.scope` (Docker with the systemd cgroup driver) | `system.slice/docker-<id>.scope` |
| `libpod-<id>.scope` (Podman), `machine-<name>.scope` (machined) | `machine.slice/<unit>` |
| `a-b.slice` (a slice, or a container started with `--cgroup-parent=/a.slice/a-b.slice` under Docker's cgroupfs driver) | `a.slice/a-b.slice`, one level per `-`; counters include every cgroup below it |

The `unit` registered with `statsctl service create --unit` is display metadata: a host
reports only the services in its own agent `services` list, matched to the registered service
by `name`. `statsctl services usage` and `service inspect` say which of these applies when a
service has no cgroup data. A unit whose cgroup does not exist is sent as unavailable, never zero; a
memory or io controller that is not enabled for it leaves those values
absent. With no cgroup v2 hierarchy, including on macOS, the whole group is
unavailable. A container scope carries the container id, so a recreated
container needs its new scope in the config. `io.stat` is summed over every
device it lists, so stacked devices (device-mapper, md) can count one I/O twice.
Reading these files needs no privileges.

Upgrade the receiver before enabling new agent fields. Unknown frame fields
reject the whole upload; see [protocol compatibility](docs/protocol.md).

## Running

```sh
stats --config /etc/stats/agent.json   # run in the foreground
stats --once                           # print one sample as JSON, no network or credential
stats --bench <iterations> <interval_ms>  # sample without network and report cost
stats --record <bundle> <interval_ms>  # record this host to a local file, no server
stats --mark <bundle> <label>          # start a named segment in that recording
stats --report <bundle>                # summarize a recording; --report-json for all rows
stats --version
stats --help                           # complete offline CLI reference
```

Running `stats` without arguments also prints the reference.

### Recording without a server

`--record` watches a host during one piece of work, such as a test run. It
needs no configuration, token or server, and opens no network connection. The
interval can be as short as 100 ms.

```sh
stats --record run.jsonl 1000 &
recorder=$!
# wait until run.jsonl exists, then name each part of the work
stats --mark run.jsonl build
cargo build
stats --mark run.jsonl tests
cargo test
kill "$recorder"
stats --report run.jsonl
```

The report has one row per segment (elapsed time, cores used, pressure stalls,
peak memory, swap and disk traffic), then the cgroups and processes that used
the most CPU in it. A segment starts at the last sample before its mark, so its
edges are accurate to one interval. A bundle can be copied and read on another
machine.

- Every leaf cgroup is recorded without being listed anywhere. CPU used outside
  a leaf cgroup appears only in the segment row. macOS records the host only.
- The stall columns show `-` when the host does not report pressure. macOS never
  does.
- A cgroup's memory and disk columns show `-` when the host does not enable
  those controllers for it.
- A Docker container shows its name when the recorder can read
  `/var/run/docker.sock`, and its cgroup path otherwise. Only the name is kept.
- Processes are those in the recorder's PID namespace. The bundle holds their
  names, never their arguments or environment. A process that starts and exits
  between two samples is missing from the process rows but still counted in its
  cgroup and segment.
- The file is created with mode 0600 and never overwrites another. It holds the
  hostname, mounts, interfaces, and cgroup and process names, so treat it as
  private. Recording stops with an error at 1 GiB.

The agent keeps unsent samples in memory only, at most `maxQueueSamples`. A
new sample on a full queue displaces the oldest. Each upload sends up to two
samples, or up to 16 when a backlog has built up. Collection never waits for
an upload.

- 5xx, timeouts, TLS failures, network errors, and statuses other than the
  permanent ones below keep the batch and retry with exponential backoff and
  jitter (1 s base, 60 s cap). 429 honors `Retry-After`. A batch put back on a
  full queue displaces the newest samples.
- 400, 404, 413, 422, or a bad URL drops the batch. The agent encodes a
  batch once as a binary STB2 frame and sends the longest prefix of samples
  that fits the 65,536-byte body cap; the rest go back to the front of the
  queue and start the next frame. A sample that cannot be encoded on its own
  is dropped and counted, never retried.
- 410, 415, or a success response that is not a valid STA2 acknowledgment
  covering every sample in the batch is a protocol error: the server does not
  speak ingest v2, so the batch is dropped and the error is logged. An agent
  of this version and a server older than ingest v2 cannot exchange data.
- 401 and 403 keep the batch, retry at the 60 s cap, and reread the token file
  before each retry. Rotating a host token is a file replace; the agent picks
  up the new token without a restart. A revoked host keeps retrying and
  logging until the token file changes or the agent stops.
- SIGTERM and SIGINT stop sampling, let any in-flight upload finish, then
  keep uploading until the queue is empty, an upload fails, or 5 seconds have
  passed. Each queued request is bounded by `requestTimeoutMs` (max 30 s); the
  final flush uses a 2 s timeout.

The agent logs each failed upload to stderr with the error class and message,
without the token or body. A repeated failure logs once immediately and then
only a count every 60 seconds. A line that stderr cannot take, because its disk
is full or nobody reads it, is dropped and the agent goes on. On exit it prints `accepted`, `duplicates`,
`rejected_by_server`, `dropped_local`, and `upload_failures` counts.

## Local resource awareness

The agent also serves local pressure and process warnings over a private Unix
socket, independent of uploads and the dashboard. Query it with `stats status`,
`stats ps`, `stats warnings --follow`, `stats explain --pid PID`, and register
managed run roots with `stats register`/`stats unregister`. See
[docs/awareness.md](docs/awareness.md) for the identity, evidence, threshold,
API, contention and rollout contract. These local subcommands do not change the
host telemetry wire format or sampling interval.

### Menu bar

On an Apple silicon Mac, `stats-menu-bar` shows network, CPU, memory and GPU use in
the menu bar, and resource warnings and process owners in the RAM popup. It reads
the agent's socket, so the agent must run on the same Mac. Building it needs only the
Rust toolchain. To install it and start it at login:

```sh
(cd menu-bar && cargo build --locked --release)
install -m 0755 menu-bar/target/release/stats-menu-bar ~/.local/bin/
sed "s|HOME_DIR|$HOME|g" menu-bar/contrib/xyz.17166969.stats-menu-bar.plist \
  > ~/Library/LaunchAgents/xyz.17166969.stats-menu-bar.plist
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/xyz.17166969.stats-menu-bar.plist
```

Select a process to see its owner and to send it SIGTERM or SIGKILL. The buttons act
at once, without a confirmation. The quit button in a popup stops the viewer until the
next login; the agent keeps running and warning. Remove it with
`launchctl bootout "gui/$(id -u)/xyz.17166969.stats-menu-bar"`.

## Dashboard

Open `https://stats.17166969.xyz` from a tailnet device (no login). Hosts are at `/` and
services at `/services`. The Hosts page draws every host on one scale, in cores
and bytes, so a small machine's line stays small beside a large one's. Host pages show resource status, charts and device
tables. Uptime is measured at the latest sample. The Network and Disk headers give the bytes moved in the selected
window; their tooltips give the total since boot, from the cumulative counters on the latest sample. The since-boot
total covers the disks and interfaces still reporting; devices and interfaces
can reset their own counters. The Services page lists every service, worst first. A service page plots its
newest events by time and duration, filtered by clicking a result, an operation or a stretch of time, and adds
resources, deployment comparisons, errors and signals. Applications send events directly to Stats.

Host controls:

- Choose 1 h, 6 h, 24 h, 7 d or 30 d, or drag across a chart to zoom every chart to the
  same window. The minimum zoom is two samples of the selected storage tier. The arrows
  beside the ranges pan a zoomed page, and its reset link returns to the range.
- Hover a chart, or focus it and use the arrow keys, for the values at one time. Each
  chart's data table lists the same values. Axes use the browser's time zone; deployment
  windows are labelled UTC.
- Live refresh runs every 15 seconds and pauses while the page is zoomed or hidden.
- Pressure charts share the kernel's 10 s, 1 min or 5 min average selector. Host facts
  are behind the button beside the name; device tables show devices still reporting.

A host is online when a sample arrived in the last 45 seconds, or within the
limit of its [collection profile](docs/architecture.md#collection-profiles). Missing values
render as `—` or `unavailable`; optional power, pressure and block-latency
panels depend on the host's capabilities. Linux disk means come from
`/proc/diskstats`; latency distributions require the optional collector.
