##! One bounded offline replay of the ordinary observer record loop.
##! The caller supplies captured check results, the space verdict and a clock;
##! this module neither probes nor delivers alerts.

use evidence
use incident
use outbox_state as outbox

## Captured fields from the hosts interpreter, status-only probes, or the
## ordinary runner constructors below. A hosts result may contain null.
export type CheckResult = {ok: Bool, wire: Map[Any]}
## Ordinary runner failures contain only ok and a reason.
export enum RunnerReason: Str { Lanes = "lanes", Scheduler = "scheduler", Controller = "controller" }
## Ordinary runner status, without the separate runner-apps observer fields.
export type RunnerSnapshot = {verified: Bool, disconnected: List[Str], pending: Int, active: Int, capacity: Int}

## Capture a successful or unhealthy but structurally valid runner status.
export pure runner_status(ok: Bool, status: RunnerSnapshot) -> CheckResult {
  CheckResult(ok:, wire: {ok, verified: status.verified, disconnected: status.disconnected, pending: status.pending, active: status.active, capacity: status.capacity})
}

## Capture a runner read, policy or scheduler failure.
export pure runner_failure(reason: RunnerReason) -> CheckResult {
  CheckResult(false, {ok: false, reason})
}
## One named ordinary check.
export type CapturedCheck = {condition: Str, result: CheckResult}
## The incident interpreter retains absent and null diagnostic fields in wire.
export type Incident = {service: Str, result: incident.Observation}
## Retain this state between successful cycles, starting with false.
export type State = {exhausted: Bool}

proc record(dir: Path, fields: Map[Any], exhausted: Bool, now_ms: Int, rotate_bytes: Int, rotated_limit: Int, reserve_bytes: Int) -> Result[Bool, Error] {
  let at = time.format_ms(now_ms, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)?
  var row = fields
  row["at"] = at
  match evidence.append_rotating_at(dir / "evidence.jsonl", row, now_ms, rotate_bytes:, rotated_limit:, reserve_bytes:) {
    Ok(_) => Ok(false)
    Err(e) => {
      return Err(e) unless e is evidence.EvidenceError.Exhausted
      if !exhausted {
        evidence.append_durable(dir / "exhaustion.jsonl", {at, condition: "evidence", ok: false, exhausted: e.message})
      }
      Ok(true)
    }
  }
}

## Replay one ordered round. reserve_bytes and rotation options allow disposable
## fixtures to force exhaustion and rotation; defaults match the incumbent.
## low_space is the captured `available < 2 * 536870912` verdict. No webhook
## is configured: all transitions remain local and unconfigured.
export proc run_round(dir: Path, previous: State, low_space: Bool, checks: List[CapturedCheck], incidents: List[Incident], now_ms: Int, rotate_bytes = 67108864, rotated_limit = 12, reserve_bytes = 536870912) -> Result[State, Error] {
  fail "too many captured results" if checks.len() > 256 or incidents.len() > 256
  let at = time.format_ms(now_ms, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)?
  var exhausted = previous.exhausted
  outbox.transition(dir, "evidence-space", low_space, false, at, null)
  for check in checks {
    var fields: Map[Any] = {condition: check.condition, ok: check.result.ok}
    for key in ["result", "verified", "disconnected", "pending", "active", "capacity", "reason"] {
      if key in check.result.wire { fields[key] = check.result.wire.get(key)? }
    }
    exhausted = record(dir, fields, exhausted, now_ms, rotate_bytes, rotated_limit, reserve_bytes)?
    outbox.transition(dir, check.condition, !check.result.ok, false, at, null)
  }
  for item in incidents {
    var fields = item.result.wire
    fields["condition"] = f"incident:{item.service}"
    exhausted = record(dir, fields, exhausted, now_ms, rotate_bytes, rotated_limit, reserve_bytes)?
    for change in incident.transitions(item.service, item.result.state) {
      outbox.transition(dir, change.condition, change.failed, false, at, null)
    }
  }
  Ok(State(exhausted:))
}
