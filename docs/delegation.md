# Delegation

Set `IAC_ROOT` to the IaC checkout or put `iac` on `PATH`. Stats uses the
inventory to select the receiver and run guest SSH. IaC uploads the archive,
invokes the application activator and records a receipt. Stats owns the build,
release readiness and rollback. Use `make stats-deploy-check` for a read-only
check through the production transport.

`deploy/deploy-host.sh` uses the IaC Stats scope to select the agent host and
keeps the application's activation path. `deploy/hosts.json` records build
targets for that scope.
