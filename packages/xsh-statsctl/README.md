# XSH statsctl

This is the XSH Stats CLI. It covers `init`, `native series`,
`observe application`, `hosts`, `host retire`, `check hosts`, `verify`,
`verify release`, `deploy mark`, `services`, `services usage`,
`service create`, `service update`, `service inspect`, `service deployments`,
`service token rotate`, `service token revoke`, `service check`, and the
`backup` family. Help text is generated from one declaration per command in
`commands.xsh`.

`statsctl.xsh` is executable. Run it from the repository root or from any other
directory:

```sh
packages/xsh-statsctl/statsctl.xsh --help
packages/xsh-statsctl/statsctl.xsh help workflow
packages/xsh-statsctl/statsctl.xsh services --json
packages/xsh-statsctl/statsctl.xsh check hosts --hosts threadripper --max-age 2m --json
packages/xsh-statsctl/statsctl.xsh deploy mark --service stats --version COMMIT --token-file .work/credentials/stats.json
packages/xsh-statsctl/statsctl.xsh verify --service stats --deployment latest --policy bench/policies/service-example.json --json
```

## Origin and credentials

The origin is `--origin`, else `STATS_URL`, else
`https://stats.17166969.xyz` (the production default). An origin is a bare
scheme, host and optional port; it must be `https`, or `http` on loopback
(`127.0.0.1`, `localhost`, `[::1]`) or the tailnet (a `ts.net` hostname, or a
bare tailnet hostname). Redirects are never followed. `statsctl` sends no
credential except `deploy mark`, which sends only the service deploy token in
the Authorization header to the configured origin.

Credential files are JSON objects with mode `0600` (no group or other bits);
symlinks and non-regular files are refused. `service create` writes a new file
with both tokens and never prints them; `service token rotate` preserves the
other token and saves the new one to the existing file or creates it from the
service configuration; `service token revoke` verifies the file's service name
before deleting the service.

## HTTP limits

JSON responses are capped at 1 MiB and history/export responses at 8 MiB;
marker replies are capped at 64 KiB. Requests have a 15-second deadline, except
`backup export` and `backup import`, which allow 120 seconds. A `GET` retries
network failures and 502, 503 and 504 responses at most twice; timeouts, body
limits, authentication failures and all writes are not retried. Backup export
row/manifest reads retry server failures up to six attempts, and backup import
writes retry transport failures (except contract failures) up to six attempts.

## Output and exits

Text is for humans; `--json` prints one `statsctl/1` document on stdout,
including failures (`error` replaces `payload`). Diagnostics go to stderr. Help
and `--json` envelopes use UTC times and keep u64/fixed-point values exact as
decimal strings or numbers. Exit codes: 0 success, 2 usage (or marker conflict),
3 authentication, 4 transport or contract failure, 5 pending/insufficient data,
6 unchanged/confounded, 7 regressed/down incident, 8 findings.

Repeated options exit 2 before any request. The legacy positional `PORT HOST_ID`
form is not supported; use `hosts`/`native series` or the documented commands.

`verify release --receipt-out` writes `stats-qualification-receipt/1` with the
evidence and bundle hashes. It requires `decision.json` to replay to the current
verdict, refuses a destination inside the evidence directory or an existing
file, and creates the receipt atomically with mode `0444`. `evaluator.name` is
`statsctl verify release`, `evaluator.version` is `xsh`, and `evaluator.sha256`
is the SHA-256 over the sorted list of `<sha256>  <file name>\n` lines of the
`*.xsh` files next to the running `statsctl.xsh`.

## Interruption

Ctrl-C or SIGTERM cancels active reads and retries. The CLI writes
`interrupted` to stderr and terminates by the same signal (shell status 130 for
SIGINT, 143 for SIGTERM); a second signal forces termination.

## Tests

Tests resolve paths relative to the package directory and run against loopback
stub servers; they never start Node. Run them from the package directory:

```sh
cd packages/xsh-statsctl
xsht test tests
```

Check the package from the repository root:

```sh
xsht check packages/xsh-statsctl
```

Expected outputs, exit codes and requests are recorded under `tests/fixtures/`
and `tests/goldens/`; the registry test compares `commands.xsh` with `app.xsh`
dispatch and help against the frozen 23 command names.

Known XSH-specific limits:

- XSH's JSON codec refuses duplicate object keys and integers outside signed
  64-bit range, and `json.encode` sorts object keys; fixtures compare
  parsed/normalized documents.
- `--origin` and `STATS_URL` accept the documented origins, but paths and
  `INIT_CWD` resolve through the XSH invocation directory.
