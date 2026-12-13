# Delegation

Set `IAC_ROOT` to the IaC checkout or put `iac` on `PATH`. `make
stats-deploy` builds the Node receiver bundle into a release tree and runs
`iac package stats` and `iac deploy stats`. IaC's `stats` workload record
holds the guest, the OpenRC unit (`deploy/node/stats-node.openrc` is its
source), `/etc/conf.d/stats-node.main` and the release-aware `/health`
probe; IaC installs `/opt/stats-node/releases/<release>`, switches
`/opt/stats-node/current`, restarts `stats-node.main` and rolls back a release
that fails the probe. `iac rollback stats --yes` returns to the previous
retained release. `make stats-deploy-check` prints `iac status stats`.

`deploy/deploy-host.sh` uses the IaC Stats scope to select the agent host and
keeps the application's activation path. `deploy/hosts.json` records build
targets for that scope.
