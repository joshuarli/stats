# XSH statsctl

This is the XSH implementation of the Stats CLI. It covers every command in the
reference registry: `init`, `native series`, `observe application`, `hosts`,
`host retire`, `check hosts`, `verify`, `verify release`, `deploy mark`,
`services`, `services usage`, `service create`, `service update`,
`service inspect`, `service deployments`, `service token rotate`,
`service token revoke`, `service check`, and the `backup` family. Help text is
generated from one declaration per command in `commands.xsh`.

```sh
xsh packages/xsh-statsctl/statsctl.xsh -- --help
xsh packages/xsh-statsctl/statsctl.xsh -- help workflow
xsh packages/xsh-statsctl/statsctl.xsh -- services --json
xsh packages/xsh-statsctl/statsctl.xsh -- check hosts --hosts threadripper --max-age 2m --json
xsh packages/xsh-statsctl/statsctl.xsh -- deploy mark --service stats --version COMMIT --token-file .work/credentials/stats.json
xsh packages/xsh-statsctl/statsctl.xsh -- verify --service stats --deployment latest --policy bench/policies/service-example.json --json
```

## Origin and credentials

The origin is `--origin`, else `STATS_URL`, else
`https://stats.17166969.xyz` (the production default). An origin is a bare
scheme, host and optional port; it must be `https`, or `http` on loopback
(`127.0.0.1`, `localhost`, `[::1]`) or the tailnet (`*.ts.net`, or a bare
tailnet hostname). Redirects are never followed. `statsctl` sends no credential
except `deploy mark`, which sends only the service deploy token in the
Authorization header to the configured origin.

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

Repeated options exit 2 before any request, even where the Node client
tolerates them. The legacy positional `PORT HOST_ID` form is not supported; use
`hosts`/`native series` or the documented commands.

## Interruption

Ctrl-C or SIGTERM cancels active reads and retries. The CLI writes
`interrupted` to stderr and terminates by the same signal (shell status 130 for
SIGINT, 143 for SIGTERM); a second signal forces termination.

## Tests and recorded goldens

`xsht test` runs against loopback stub servers. New tests use recorded goldens
under `tests/goldens/` captured from the Node reference CLI; they do not run
Node. Existing differential tests may still compare with Node. The registry
coverage test extracts every command declaration from
`cloudflare/src/cli/commands/*.ts` and checks that the XSH CLI help lists it and
`app.xsh` dispatches it.

Known XSH-specific limits:

- `verify release --receipt-out` validates the destination and replay decision,
  then refuses with `--receipt-out requires the built statsctl bundle`; XSH has
  no built `statsctl-<version>.mjs` bundle to identify.
- XSH's JSON codec is stricter than JavaScript's on duplicate object keys and
  integers outside signed 64-bit range, and `json.encode` sorts object keys;
  fixtures compare parsed/normalized documents.
- `--origin` and `STATS_URL` accept the same origins as the reference, but
  paths and `INIT_CWD` resolve through the XSH invocation directory.
