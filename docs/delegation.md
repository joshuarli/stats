# Delegation

Historical: host selection now delegates to iac; the application keeps build, activation and rollback.

`deploy/deploy-host.sh` resolves `iac` through `IAC_ROOT` or `PATH`, requires the `stats` scope and the named host, and then runs the application's existing activation path. The previous direct selection from `deploy/hosts.json` is historical; `hosts.json` is now a projection of the iac inventory.
