# Performance measurement

Local numbers from a development macOS host are not evidence. Record the host, its load, the revision and the interval
with every measurement, and report the median and spread of repeated runs.

## Receiver

```sh
xsh packages/xsh-server/tests/measure.xsh
```

It starts the server on a temporary database and prints its startup time and its ingest and read latency. Earlier
receiver, history and observation studies measured the Node and Cloudflare implementations; their records are in
[`results`](results), [binary ingest](../docs/binary-ingest.md) and [binary history](../docs/binary-history.md).

## Agent

Run on a named Linux host only, with the release binary:

```sh
/usr/bin/time -v agent/dist/stats-x86_64-unknown-linux-musl --bench 4 15000
```

`--bench ITERATIONS INTERVAL_MS` samples without network, reports collection latency, process user and system CPU and
maximum RSS, and exits. `perf stat` adds cycles, instructions, context switches and page faults where it is available.
Record the kernel, CPU model, filesystem, capabilities, load and interval.

Compare with Node Exporter only on the same host and interval, and never mix partial metric sets. The agent's targets
are aspirations: at most 16 MiB steady RSS and under 0.1% of one logical CPU at 15 s on an idle representative host.

### Recorded 2026-10-31

Host `oracle-free`: Ubuntu 24.04.4 LTS, kernel 6.17.0-1007-oracle, x86_64,
AMD EPYC 7551 (2 vCPU), ext4, about 1 GiB RAM, load 0.00-0.07 during the runs.
The telemetry service was stopped and the two tools ran interleaved: five runs
of four samples at 15 s, plus one agent run under `/usr/bin/time -v` and
`perf stat`. Node Exporter 1.12.1 used its default collectors, scraped four
times per run. Median [minimum-maximum]:

| Metric | Agent | Node Exporter |
| --- | --- | --- |
| CPU per sample | 0.93 ms [0.89-1.15] | 22.5 ms [15.0-32.5] |
| CPU over the run | 0.0082% [0.0079-0.0102] | 0.199% [0.133-0.288] |
| Max RSS | 1.70 MiB | 20.45 MiB [20.38-20.58] |

The agent's collection latency median was 0.92 ms [0.87-1.05]. The separate
perf run recorded 136.5 ms task-clock, 10,001,322 cycles, 6,011,430
instructions, 5 context switches, and 51 page faults over 45.14 s; `/usr/bin/time`
reported 1,124 KiB maximum RSS for that run. The event set did not include
syscalls, and the collection-only benchmark did not measure bytes sent. The
agent met both targets on this
host. Node Exporter's default collectors expose a broader metric set than the
agent's fixed groups, so this is a same-host, same-interval cost comparison,
not a like-for-like metric-set comparison. `threadripper` was not used because
its load average was above 5.5 on 32 CPUs; no performance claim is made for it.

## Short-lived hosts

`short-lived-hosts.xsh` takes virtual machines through the life of a short-lived host: create, enroll with
`deploy/add-host.xsh` as `ephemeral`, observe, run a Boxes job, retire. It then checks that the host's history and
operations are still readable and that nothing was counted twice. The receiver is the local stack
(`tools/local_stack.xsh --empty`), with a new data directory for each run. A machine has no network: only a port on this
machine's loopback leads to its SSH, and the receiver comes to it through that connection. Production is never contacted. At most three machines run at once.

It needs Linux with KVM, usr's VM modules, an image of the Boxes control host with the installer it was built with, and a
Boxes bundle. In the `iac` repository the `boxes` image and bundle targets make them, below `~/alpine`. Build the agent first:

```sh
xsh tasks.xsh -- agent-build --agent-arch x86_64
sh ~/alpine/images/.usr/host/alpine/vm/module.sh run $PWD/bench/short-lived-hosts.xsh $PWD $PWD/.work/tmp/short-lived IMAGE ~/alpine/store/ISO_SHA256 ~/alpine/bundles/boxes-COMMIT.tar
```

`IMAGE` is a directory of `~/alpine/images`, and its `manifest.json` names the installer as `iso_sha256`. The first run
unpacks the image and adds a throwaway key to an overlay of it, which later runs reuse. After a failure the files and logs
stay in the directory that the script names.

Without a scenario it runs all three; add a name to the command to run one.

| Scenario | What it shows |
| --- | --- |
| `identity` | A reboot keeps the host ID. A new machine with a dead one's name does not get its registration, and their histories stay apart. |
| `failures` | A host that never reports; a controller killed after each step of a life; a connection cut after the receiver stored the operations and before it answered; a killed machine with unsent operations; a revoked token. |
| `churn` | Three machines at once, twenty in turn with one name, and 300 registrations that are only made and retired. |

Give the reservation 3 GiB: `agent-admit --class agent --memory-max 3G -- sh ...`. `churn` is the longest, at about twenty minutes on a busy host.
