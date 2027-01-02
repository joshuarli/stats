##! One ordinary observer scan, driven one check at a time by a coordinator.
##! No probes, alert delivery, service, or background loop are started here.

use cycle
use incident
use outbox_state as outbox
use targets

## Kind of work the coordinator must perform next, in incumbent order.
export enum Kind { Hosts, Health, Runner, Http, Tcp, Incident }
## Target details are returned only to the caller and never put in an error.
## They may contain credentials: do not log or serialize the request or cursor.
export type Request = {kind: Kind, condition: Str, url: Str?, host: Str?, port: Int?, service: Str?}
## Opaque-by-convention cursor: pass it back unchanged after each operation.
export type Scan = {requests: List[Request], index: Int, state: cycle.State, interval_ms: Int}

pure request(kind: Kind, condition: Str) -> Request {
  Request(kind:, condition:, url: null, host: null, port: null, service: null)
}

## Validate the whole plan before the first journal write. The caller has
## already decided whether the ordinary runner check is enabled (runner-apps
## uses a separate loop). Only integral Node timer delays in range are accepted.
## HTTP and TCP strings use the existing observer target configuration syntax.
export proc begin(dir: Path, previous: cycle.State, low_space: Bool, http: Str?, tcp: Str?, services: Str?, ordinary_runner: Bool, interval_ms: Int, now_ms: Int, rotate_bytes = 67108864, rotated_limit = 12, reserve_bytes = 536870912) -> Result[Scan, Error] {
  fail "invalid scan interval" if interval_ms < 1 or interval_ms > 2147483647
  fail "invalid retained count" if rotated_limit < 1 or rotated_limit > 9007199254740991
  fail "scan configuration too large" if (http ?? "").byte_len() > 65536 or (tcp ?? "").byte_len() > 65536 or (services ?? "").byte_len() > 65536
  let http_targets = targets.parse_http(http)?
  let tcp_targets = targets.parse_tcp(tcp)?
  let names = incident.parse_services(services)?
  fail "too many scan checks" if 2 + (if ordinary_runner { 1 } else { 0 }) + http_targets.len() + tcp_targets.len() > 256 or names.len() > 256
  var seen: Set[Str] = set.empty()
  for item in http_targets { seen = seen.add(item.name) }
  for item in tcp_targets {
    fail "duplicate scan target" if item.name in seen
    seen = seen.add(item.name)
  }
  var requests = [request(.Hosts, "hosts"), request(.Health, "health")]
  if ordinary_runner { requests += [request(.Runner, "smolrunners")] }
  for item in http_targets { requests += [Request(kind: .Http, condition: item.name, url: item.url, host: null, port: null, service: null)] }
  for item in tcp_targets { requests += [Request(kind: .Tcp, condition: item.name, url: null, host: item.host, port: item.port, service: null)] }
  for name in names { requests += [Request(kind: .Incident, condition: f"incident:{name}", url: null, host: null, port: null, service: name)] }
  let state = cycle.run_round(dir, previous, low_space, [], [], now_ms, rotate_bytes:, rotated_limit:, reserve_bytes:)?
  Ok(Scan(requests:, index: 0, state:, interval_ms:))
}

## The next operation, or null once every check and incident was recorded.
export pure next(scan: Scan) -> Request? {
  if scan.index < 0 or scan.index >= scan.requests.len() { null } else { scan.requests[scan.index] }
}

# cycle.run_round performs the space transition at entry. Preserve the current
# outbox condition for subsequent steps so it is a no-op, rather than applying
# the initial space reading again. The coordinator must serialize all outbox
# writers across this read and the following run_round.
proc space_is_open(dir: Path) -> Result[Bool, Error] {
  Ok("evidence-space" in outbox.reconstruct(dir)?.open)
}

## Commit the current ordinary result before requesting another check. The caller
## must run the requested bounded probe and pass its result, not a different
## check's result. Errors propagate and may follow a durable evidence write:
## abandon this cursor after an error or interruption, reopen the journals and
## start a fresh scan. Use the same rotation options for every production step.
export proc complete_check(dir: Path, scan: Scan, result: cycle.CheckResult, now_ms: Int, rotate_bytes = 67108864, rotated_limit = 12, reserve_bytes = 536870912) -> Result[Scan, Error] {
  guard let current = next(scan) else { fail "scan is complete" }
  fail "expected incident result" if current.kind == .Incident
  let check = cycle.CapturedCheck(current.condition, result)
  let state = cycle.run_round(dir, scan.state, space_is_open(dir)?, [check], [], now_ms, rotate_bytes:, rotated_limit:, reserve_bytes:)?
  Ok(Scan(requests: scan.requests, index: scan.index + 1, state:, interval_ms: scan.interval_ms))
}

## Commit an interpreted incident before advancing. The incident module owns
## diagnostic projection and outbox transitions.
export proc complete_incident(dir: Path, scan: Scan, result: incident.Observation, now_ms: Int, rotate_bytes = 67108864, rotated_limit = 12, reserve_bytes = 536870912) -> Result[Scan, Error] {
  guard let current = next(scan) else { fail "scan is complete" }
  fail "expected check result" unless current.kind == .Incident
  guard let service = current.service else { fail "invalid scan request" }
  let item = cycle.Incident(service:, result:)
  let state = cycle.run_round(dir, scan.state, space_is_open(dir)?, [], [item], now_ms, rotate_bytes:, rotated_limit:, reserve_bytes:)?
  Ok(Scan(requests: scan.requests, index: scan.index + 1, state:, interval_ms: scan.interval_ms))
}

## Sleep only after the final commit. The interval starts then, not at scan
## start, matching the incumbent's serial loop. Cancellation is propagated.
export proc wait_interval(scan: Scan) -> Result[Unit, Error] {
  fail "scan is not complete" if scan.index != scan.requests.len() or scan.requests.len() < 2
  fail "invalid scan interval" if scan.interval_ms < 1 or scan.interval_ms > 2147483647
  time.sleep(time.millis(scan.interval_ms))
}
