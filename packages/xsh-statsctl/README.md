# XSH statsctl

Two library entry points run against offline captures. `health.assess`
combines validated collector, deployment and observation results.
`snapshot.read` checks a bounded cost snapshot without live observation.
The command dispatcher does not invoke these helpers yet.

This is the read-only development CLI. Use an authenticated HTTP proxy on
loopback. The proxy owns credentials. Pass only its origin to this program.
The production CLI remains the reference for all commands. Run `--help` or
`help COMMAND` offline to see the subset available here. Bare invocation,
`-h` and `--help` also work offline. Specify each option once. Repeated
options exit with code 2 before any request, even where Node tolerates them.

```sh
xsh packages/xsh-statsctl/statsctl.xsh -- help services
xsh packages/xsh-statsctl/statsctl.xsh -- projects --origin http://127.0.0.1:8787
xsh packages/xsh-statsctl/statsctl.xsh -- projects --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- deployments --project stats --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- compare --project stats --deployment latest --window 6h --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- observe rollouts --project stats --settle 3h --within 24h --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- check hosts --hosts buildbox,runner --max-age 2m --origin http://127.0.0.1:8787 --json
STATSCTL_TARGET=node xsh packages/xsh-statsctl/statsctl.xsh -- native series --family rss_bytes --window 1h --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- services --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- service check --service stats-node --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- services usage --window 1h --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- hosts --name buildbox --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- hosts --window 24h --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- hosts --retired --limit 100 --origin http://127.0.0.1:8787 --json
xsh packages/xsh-statsctl/statsctl.xsh -- 8787 h_0123456789abcdef0123456789abcdef
```

The last invocation reads the latest CPU counters for the specified host.
Host discovery reads `/api/v1/hosts` and accepts an optional exact name,
which can match multiple IDs. `hosts --retired` reads one historical page;
pass its `next` cursor as `--before` to read the next page. `--limit` accepts
1 through 500, and `--name` filters on the server. `hosts --window` accepts
`1h`, `6h`, `24h`, `7d` or `30d`, includes hosts retired within that window,
and reads usage for at most 50 hosts. A warning identifies truncated results.
The window and retired-page options are mutually exclusive.
`native series` reads Node runtime samples through a loopback proxy for a Node
origin. Set `STATSCTL_TARGET=node`; the default loopback target is orange and
is rejected for this command. It accepts the five history windows and limits
responses to 8 MiB. The native-series renderer supports the numeric and
identity subset described in its implementation and rejects unsupported data.
Project discovery reads `/api/v1/projects`. `deployments --project ID` reads
the project's recorded deployment history and reports sync status and comparison
window cleanliness. Text shows the newest 50 deployments; JSON includes all
recorded deployments. `services` lists registered services and their health
from `/api/v1/services`; it omits service token fields. These reads use a 1 MiB
response cap, a 15-second timeout per attempt, no redirects and at most two retries for
network failures and 502, 503 or 504. Each prints a table or one `statsctl/1`
document. Exit codes are 0 for success, 2 for usage, 3 for authentication
and 4 for transport or invalid data.

During a read, Ctrl-C or SIGTERM stops the active request and any remaining
retries. XSH observes the signal while waiting for the network or sleeping
between attempts. The CLI writes `interrupted` to stderr and terminates by
the same signal (shell status 130 for SIGINT or 143 for SIGTERM). A second
signal forces termination. Before the CLI starts, the XSH runner can cancel
preparation without output and exit 3. An interrupted host check emits no
partial report.

`check hosts` reports each requested name in order. It exits 7 when any
expected host is not reporting. A missing name can require a second lookup
among retired hosts. Use `--max-age` to override the two-minute default and
the registered sampling cadence.

`service check` reads service configuration, deployment markers, probe changes
and incident evidence concurrently. Probe changes and incident evidence are
best effort; unavailable evidence is null. Exit 7 reports down health or an
incident, 5 reports pending or insufficient evidence, and 0 reports neither.
Read the incident state and coverage even on exit 0.
When a required read fails while another read is still pending, this client
waits for the outstanding reads before emitting the error. The Node client
emits the error immediately, although its process can remain alive while the
other reads finish. Each attempt still has the 15-second deadline.

`observe rollouts` checks observed services' deployment histories and impact
reports for settled rollouts, without deploying or recording state. It reads
only the orange target; `STATSCTL_TARGET=node` is rejected before a request.
`--settle` defaults to `3h`, `--within` to `24h`; both take 1–9999 minutes,
hours or days (`m`, `h`, `d`) and settle must be shorter. The selection
includes both age endpoints. Expired impacts and disabled histories produce
warnings. Exit 8 means findings; exit 0 means none. Each run reports the same
findings again until they age out. Status filters and pagination options are
not part of this command; a single deployment history is limited to 1,000 rows.

The development client additionally limits a run to 1,000 impact reports and
requires selected project IDs to be lowercase ASCII project identifiers of at
most 32 characters. The existing impact renderer enforces its own numeric,
string, list and safe drill-in limits (see `rollout.xsh`); out-of-range or
unsupported inputs fail closed. Contract-error details can differ from Node,
including its distinction between missing fields and invalid fields. Use the
production CLI when these restrictions or diagnostics matter. The test suite
compares loopback JSON, text, windows, request order, target and error behavior
with Node and separately checks inclusive endpoints and interruption.

`compare` reads an exact deployment or `latest` over a `1h`, `6h` or `24h`
window. A successful read exits 0 regardless of the server verdict. The
development client rejects integers outside JavaScript's safe range,
floating-point display values with a magnitude of at least 100,000,000,
and values too close to rounding ties. The same limits apply to JSON
and text output.

`services usage` reads the assigned hosts' service resources and latest reports,
groups them by host and ranks CPU use. It accepts the same five windows as
`hosts --window`, defaulting to `1h`. The development client rejects requests
with more than 200 distinct assigned hosts. It also rejects equal-CPU ties
whose names require locale-sensitive collation beyond lowercase ASCII letters,
digits and hyphens. A missing-cgroup explanation also requires ASCII when it
lists multiple agent service names. Use the production client for those cases.
Its human-readable byte values use en-US number punctuation; the production
client uses Node's default locale.

Run the differential check with the repository's pinned Node and pnpm
and an XSH runtime on PATH.

```sh
make node-ready
cd packages/xsh-statsctl && xsht test && cd ../..
STATS_XSH="$(command -v xsh)" node --experimental-strip-types --test --test-name-pattern='XSH projects' cloudflare/test/node-e2e/server.test.ts
```

The deployment command accepts project IDs beginning with a lowercase ASCII
letter and containing up to 32 lowercase ASCII letters, digits or hyphens.
The XSH client does not yet implement production origin selection, credential
files, all error diagnostics, JSON usage errors or the other command families.
A number outside the XSH JSON decoder's range, including an integer outside
signed 64-bit range or an overflowed exponent, can cause `malformed_json` where
Node reports a contract error or ignores the field. Malformed resource bodies
can have different diagnostics. Keep using the production client where these
differences matter.
See [the migration gates](../../docs/roadmap.md#campaign-xsh-displacement).
