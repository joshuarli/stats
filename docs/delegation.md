# Delegation

Set `IAC_ROOT` to the IaC checkout or put `iac` on `PATH`. `xsh tasks.xsh --
stats-deploy` runs `deploy/native/deploy.xsh`, which stages
`packages/{xsh-receiver,xsh-observe,xsh-server,xsh-dashboard}`,
`xsht-config.ini` and `REVISION` into a release tree and runs `iac package
stats:production` and `iac deploy stats:production`. IaC's `stats` workload
record holds the guest, the OpenRC unit (`deploy/node/stats-node.openrc` is
its source), `/etc/conf.d/stats-node.main` and the release-aware `/health`
probe; IaC installs `/opt/stats-node/releases/<release>`, switches
`/opt/stats-node/current`, restarts `stats-node.main` and rolls back a release
that fails the probe. The unit runs `/usr/bin/xsh` on
`packages/xsh-server/server.xsh`; the guest needs `xsh` installed.
`iac rollback stats:production --yes` returns to the previous retained
release. `xsh tasks.xsh -- stats-deploy-check` prints
`iac status stats:production`.

The same workload holds three host-side components as further environments.
Each script stages a release tree, requires a clean tracked tree, and runs
`iac package` then `iac deploy` with the HEAD commit as the revision:

| Component | Task (`xsh tasks.xsh --`) | Environment | Release root | Entry executable |
| --- | --- | --- | --- | --- |
| Host agent | `deploy-host --key KEY` (`deploy/deploy-host.xsh`) | `stats:agent-<key>` for each key in `deploy/hosts.json` | `/opt/stats-agent` | `stats` |
| Observer | `observer-deploy` (`deploy/observer/deploy.xsh`) | `stats:observer` | `/opt/stats-observer` | `observer.xsh` |
| Recovery VM watchdog | `recovery-deploy` (`deploy/native/recovery-deploy.xsh`) | `stats:recovery` | `/opt/stats-recovery` | `stats-recovery-vm-watchdog` |

`xsh tasks.xsh -- rollback-host --key KEY` runs
`deploy/deploy-host.xsh KEY --rollback` for one host. `xsh tasks.xsh --
deploy-hosts` tests, builds and pushes every host in `deploy/hosts.json`, and
`push-hosts` skips the tests and build.

IaC owns the OpenRC units for these environments (`/etc/init.d/stats`,
`/etc/init.d/stats-observer`, `/etc/init.d/stats-recovery-vm` and
`/etc/init.d/stats-recovery-vm-watchdog`), the activation, the readiness probe
and retention. `iac rollback stats:agent-<key> --yes` reactivates the previous
retained release. The observer is an XSH program: it runs on the host's `xsh`
and uses `openssl` for GitHub App signing.
`deploy/hosts.json` records the Rust target for each agent host;
`deploy/add-host.xsh` refuses those hosts and remains the enrollment tool for
others.
