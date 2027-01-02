# Observer

The observer runs entirely in XSH. `observer.xsh` probes hosts, Stats health,
HTTP/TCP targets, runner health and pinned content URLs, records rotation
evidence and alert transitions, delivers runner webhooks with durable receipts,
and serves the loopback runner health port. `deploy.xsh` stages a release with
every XSH module it needs (including the `packages/xsh-statsctl` check logic)
and deploys it through IaC.

The host unit is owned by another repository, and its service unit must run
`observer.xsh` with `xsh` and `openssl` on the host `PATH`, landing together
with this release. `xsh` executes the staged `observer.xsh` through its
`#!/usr/bin/env xsh` interpreter line; `openssl` signs GitHub App RS256
installation tokens when `--runner-apps` is used. `deploy.xsh` checks that
both tools are locally on `PATH` and that `observer.xsh` keeps that
interpreter line before it publishes, without contacting the host. The unit
must run:

```text
command="/opt/stats-observer/current/observer.xsh"
command_args="--state-dir /var/lib/stats-observer --candidate-dir /var/lib/stats-recovery-vm --hosts threadripper --health https://stats.17166969.xyz/health --interval-s 60 --http niceforge=https://niceforge.17166969.xyz/api/forge/v1/health --smolrunners http://127.0.0.1:8787/operationalz --runner-apps /etc/stats-observer/apps.json --runner-health-port 18788 --tcp niceforge-ssh=100.98.145.91:12222,smolrunners-worker=100.67.125.73:18789 --content-file /opt/stats-observer/current/stuff-content.json --content-interval-s 15 --incident-services stuff,stats"
```

The equivalent expanded command line is:

```text
/opt/stats-observer/current/observer.xsh --state-dir /var/lib/stats-observer --candidate-dir /var/lib/stats-recovery-vm --hosts threadripper --health https://stats.17166969.xyz/health --interval-s 60 --http niceforge=https://niceforge.17166969.xyz/api/forge/v1/health --smolrunners http://127.0.0.1:8787/operationalz --runner-apps /etc/stats-observer/apps.json --runner-health-port 18788 --tcp niceforge-ssh=100.98.145.91:12222,smolrunners-worker=100.67.125.73:18789 --content-file /opt/stats-observer/current/stuff-content.json --content-interval-s 15 --incident-services stuff,stats
```

The release keeps existing `alerts.jsonl` and `runner-delivered.jsonl` formats
readable across upgrades. `deploy.xsh` refuses arguments and dirty tracked
trees, stages under `.work/tmp`, and cleans its stage on success and on
HUP/INT/TERM.

Run the checks from the repository root:

```sh
xsht check deploy/observer
xsht test deploy/observer/tests
```
