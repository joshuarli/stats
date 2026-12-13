# Delegation

Set `IAC_ROOT` to the IaC checkout or put `iac` on `PATH`. `make
stats-deploy` builds the Node receiver bundle into a release tree and runs
`iac package stats:production` and `iac deploy stats:production`. IaC's
`stats` workload record holds the guest, the OpenRC unit (`deploy/node/stats-node.openrc` is its
source), `/etc/conf.d/stats-node.main` and the release-aware `/health`
probe; IaC installs `/opt/stats-node/releases/<release>`, switches
`/opt/stats-node/current`, restarts `stats-node.main` and rolls back a release
that fails the probe. `iac rollback stats:production --yes` returns to the previous
retained release. `make stats-deploy-check` prints `iac status stats:production`.

The same workload holds three host-side components as further environments.
Each script stages a release tree, requires a clean tracked tree, and runs
`iac package` then `iac deploy` with the HEAD commit as the revision:

| Component | Make target | Environment | Release root | Entry executable |
| --- | --- | --- | --- | --- |
| Host agent | `make deploy-host-<key>` (`deploy/deploy-host.sh`) | `stats:agent-<key>` for each key in `deploy/hosts.json` | `/opt/stats-agent` | `stats` |
| Observer | `make observer-deploy` (`deploy/observer/deploy.sh`) | `stats:observer` | `/opt/stats-observer` | `statsctl` |
| Recovery VM watchdog | `make recovery-deploy` (`deploy/native/recovery-deploy.sh`) | `stats:recovery` | `/opt/stats-recovery` | `stats-recovery-vm-watchdog` |

IaC owns the OpenRC units for these environments (`/etc/init.d/stats`,
`/etc/init.d/stats-observer`, `/etc/init.d/stats-recovery-vm` and
`/etc/init.d/stats-recovery-vm-watchdog`), the activation, the readiness probe
and retention. `iac rollback stats:agent-<key> --yes` (`make rollback-host-<key>`)
reactivates the previous retained release. The observer's Node runtime under
`/opt/stats-observer/node-v26.13.1-linux-x64-musl/` stays a host prerequisite.
`deploy/hosts.json` records the Rust target for each agent host;
`deploy/add-host.sh` refuses those hosts and remains the enrollment tool for
others.
