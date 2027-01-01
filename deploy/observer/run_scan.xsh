##! Execute one serial, offline observer scan. No service or delivery is started.
##! The caller supplies bounded hosts, health, runner and incident acquisition;
##! the existing HTTP and TCP probes are restricted to explicit IPv4 loopback.

use cycle
use http-check as http_check
use incident
use scan
use targets
use tcp-check as tcp_check

# Reject unsupported network targets before scan.begin can write an outbox.
proc validate_targets(http: Str?, tcp: Str?) {
  fail "scan configuration too large" if (http ?? "").byte_len() > 65536 or (tcp ?? "").byte_len() > 65536
  for item in targets.parse_http(http)? {
    let parts = rx"\Ahttp://127\.0\.0\.1:([1-9][0-9]{0,4})(?:[/?#][^\r\n]*)?\z".captures(item.url)
    fail "unsupported HTTP target" if parts.len() != 2
    let port = parts[1].parse_int() ?? 0
    let parsed = net.parse_url(item.url) ?? null
    fail "unsupported HTTP target" if port > 65535 or parsed == null
    fail "unsupported HTTP target" if parsed.scheme != "http" or parsed.host != "127.0.0.1" or (parsed.port != port and !(parsed.port == null and port == 80)) or parsed.username != "" or parsed.password != ""
  }
  for item in targets.parse_tcp(tcp)? {
    fail "unsupported TCP target" if item.host != "127.0.0.1" or item.port < 1 or item.port > 65535
  }
}

## Run one cycle, including the post-commit interval. Callbacks must perform
## bounded, explicitly scoped acquisition and return interpreted observations;
## failures and cancellation propagate. They must not log sensitive inputs. The
## caller serializes all writers to dir and abandons the cycle on any error.
## Keep the returned state for the next cycle. A failure can follow a durable
## write; reopen the journals before starting again.
export proc run_cycle(dir: Path, previous: cycle.State, low_space: Bool, http: Str?, tcp: Str?, services: Str?, ordinary_runner: Bool, interval_ms: Int, check: proc(kind: scan.Kind) -> Result[cycle.CheckResult, Error], observe_incident: proc(service: Str) -> Result[incident.Observation, Error], rotate_bytes = 67108864, rotated_limit = 12, reserve_bytes = 536870912) -> Result[cycle.State, Error] {
  validate_targets(http, tcp)
  var cursor = scan.begin(dir, previous, low_space, http, tcp, services, ordinary_runner, interval_ms, time.now(), rotate_bytes:, rotated_limit:, reserve_bytes:)?
  while let request = scan.next(cursor) {
    if request.kind == .Incident {
      guard let service = request.service else { fail "invalid incident request" }
      let result = observe_incident(service)?
      cursor = scan.complete_incident(dir, cursor, result, time.now(), rotate_bytes:, rotated_limit:, reserve_bytes:)?
    } else {
      let result = if request.kind == .Http {
        guard let url = request.url else { fail "invalid HTTP request" }
        let observed = http_check.check(url)?
        cycle.CheckResult(observed.ok, {ok: observed.ok})
      } else if request.kind == .Tcp {
        guard let host = request.host else { fail "invalid TCP request" }
        guard let port = request.port else { fail "invalid TCP request" }
        let observed = tcp_check.check(host, port)?
        cycle.CheckResult(observed.ok, {ok: observed.ok})
      } else {
        check(request.kind)?
      }
      cursor = scan.complete_check(dir, cursor, result, time.now(), rotate_bytes:, rotated_limit:, reserve_bytes:)?
    }
  }
  scan.wait_interval(cursor)
  Ok(cursor.state)
}
