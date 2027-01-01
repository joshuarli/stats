##! Pure incident replay decisions. Callers own reading, persistence and delivery.

## Incumbent service states; null means the read could not establish a state.
export enum State: Str { Incident = "incident", Silent = "silent", Coverage = "insufficient-coverage", StateCancelling = "cancelling", StateUnknown = "unknown", Stopped = "stopped", Idle = "idle", Healthy = "ok" }
## Operation states accepted in diagnostics.
export enum OperationState: Str { Failing = "failing", Unproven = "unproven", OpCancelling = "cancelling", OpInsufficient = "insufficient", Clear = "clear" }
## Source of operation evidence.
export enum Source: Str { Frames = "frames", Rollups = "rollups", Mixed = "mixed" }
## Coverage judgment.
export enum CoverageState: Str { Sufficient = "sufficient", CoverageInsufficient = "insufficient", CoverageUnknown = "unknown" }
## Origin of coverage expectations.
export enum CoverageBasis: Str { Declared = "declared", Previous = "previous-window", Recent = "recent-lifetimes" }

# Number fields are Any because JSON admits both integer and decimal spellings.
# Every such field is validated before the value can leave this module.
## Validated incident diagnostic fields.
export type Window = {events: Any?, failed: Any?, cancelled: Any?, share: Any?, cancelledShare: Any?, fromMs: Any?, toMs: Any?, hours: Any?, onsetMs: Any?, durationMs: Any?, badMinutes: Any?}
## Validated incident diagnostic fields.
export type Operation = {operation: Str?, state: OperationState?, reason: Str?, source: Source?, current: Window?, baseline: Window?, threshold: Any?, sinceOnset: Window?, cancellationRise: Bool?, cancellationBaseline: Window?, cancellationThreshold: Any?}
## Validated incident diagnostic fields.
export type SilentProducer = {id: Str?, startedAtMs: Any?, lastReportedMs: Any?, silentMs: Any?}
## Validated incident diagnostic fields.
export type Missing = {count: Any?, unidentified: Any?, producers: List[SilentProducer]?}
## Validated incident diagnostic fields.
export type CoverageDetail = {state: CoverageState?, reason: Str?, fromMs: Any?, toMs: Any?, expected: Any?, basis: CoverageBasis?, reported: Any?, unframed: Any?, missing: Missing?}
## Typed decision plus validated wire fields, preserving absent versus null diagnostics.
export type Observation = {state: State?, wire: Map[Any]}
## Ordered requests to the existing outbox, not a second outbox implementation.
export type Transition = {condition: Str, failed: Bool}
## Rejection without echoing input.
export error IncidentError = InvalidServices | InvalidDiagnostics

## Parse the comma-separated service list, or none when the flag is absent.
export pure parse_services(value: Str?) -> Result[List[Str], Error] {
  guard value != null else { return Ok([]) }
  let names = value.split(",")
  var seen: Set[Str] = set.empty()
  for name in names {
    if !rx"\A[a-z][a-z0-9-]{0,31}\z".matches(name) or name in seen {
      return Err(IncidentError.InvalidServices("--incident-services must be distinct service names, comma-separated"))
    }
    seen = seen.add(name)
  }
  Ok(names)
}

## Apply calls in order, stopping on the first error; the existing outbox suppresses duplicates.
export pure transitions(service: Str, state: State?) -> List[Transition] {
  return [] when state == null or state == .StateUnknown
  return [Transition(f"incident:{service}", true)] when state == .Incident
  return [Transition(f"silent:{service}", true)] when state == .Silent
  return [Transition(f"coverage:{service}", true)] when state == .Coverage
  [Transition(f"incident:{service}", false), Transition(f"silent:{service}", false), Transition(f"coverage:{service}", false), Transition(f"cancelling:{service}", state == .StateCancelling)]
}

pure number(value: Any?) -> Bool {
  guard value != null else { return true }
  if let Ok(n) = value.require(Int) { return n >= -9007199254740991 and n <= 9007199254740991 }
  if let Ok(n) = value.require(Float) { n >= -9007199254740991.0 and n <= 9007199254740991.0 } else { false }
}
pure window_valid(value: Window?) -> Bool {
  value == null or (number(value.events) and number(value.failed) and number(value.cancelled) and number(value.share) and number(value.cancelledShare) and number(value.fromMs) and number(value.toMs) and number(value.hours) and number(value.onsetMs) and number(value.durationMs) and number(value.badMinutes))
}
pure silent_valid(rows: List[SilentProducer]?) -> Bool {
  guard rows != null else { return true }
  for row in rows {
    if !number(row.startedAtMs) or !number(row.lastReportedMs) or !number(row.silentMs) { return false }
  }
  true
}
pure coverage_valid(value: CoverageDetail?) -> Bool {
  guard value != null else { return true }
  if !number(value.fromMs) or !number(value.toMs) or !number(value.expected) or !number(value.reported) or !number(value.unframed) { return false }
  let missing = value.missing
  missing == null or (number(missing.count) and number(missing.unidentified) and silent_valid(missing.producers))
}

# Optional chaining at the foreign JSON boundary. Non-objects have no property.
pure member(value: Any?, key: Str) -> Any? {
  guard value != null else { return null }
  let fields = value.require(Map[Any]) ?? {}
  (fields.get(key) ?? null).require(Any?) ?? null
}

## Interpret a decoded statsctl envelope, irrespective of its exit code. Null is
## the transport/read failure. Callers must enforce the incumbent 65536 UTF-16
## code-unit limit and handle timeout, launch, output and JSON parse failures first.
## Unknown diagnostic shapes are rejected before use without echoing their content.
export pure interpret(value: Any?) -> Result[Observation, Error] {
  let incident = member(member(value, "payload"), "incident")
  let raw_state = member(incident, "state")
  var state: State? = null
  if raw_state != null {
    let name = raw_state.require(Str) ?? ""
    let parsed: Result[State, Error] = name.require()
    state = parsed ?? null
  }
  var wire: Map[Any] = {}
  wire["state"] = json.decode("null")?
  return Ok(Observation(state: null, wire:)) when state == null
  let fields = incident.require(Map[Any]) ?? {}
  wire["state"] = fields.get("state")?
  let reason_raw = member(incident, "reason")
  let operations_raw = member(incident, "operations")
  let silent_raw = member(member(incident, "producers"), "silent")
  let coverage_raw = member(incident, "coverage")
  var reason = null
  if reason_raw != null { reason = reason_raw.require(Str) ?? null; if reason == null { return Err(IncidentError.InvalidDiagnostics("invalid incident diagnostics")) } }
  if "reason" in fields { wire["reason"] = fields.get("reason")? }
  if operations_raw != null {
    let rows = operations_raw.require_exact(List[Operation]) ?? null
    if rows == null { return Err(IncidentError.InvalidDiagnostics("invalid incident diagnostics")) }
    for row in rows {
      if !window_valid(row.current) or !window_valid(row.baseline) or !window_valid(row.sinceOnset) or !window_valid(row.cancellationBaseline) or !number(row.threshold) or !number(row.cancellationThreshold) { return Err(IncidentError.InvalidDiagnostics("invalid incident diagnostics")) }
    }
    let raw_rows = operations_raw.require(List[Any])?
    let selected = [raw_rows[i] for i in range(rows.len()) if rows[i].state == .Failing or rows[i].state == .OpCancelling]
    wire["operations"] = selected
  }
  if silent_raw != null {
    let silent = silent_raw.require_exact(List[SilentProducer]) ?? null
    if silent == null or !silent_valid(silent) { return Err(IncidentError.InvalidDiagnostics("invalid incident diagnostics")) }
  }
  let producer_raw = member(incident, "producers")
  if producer_raw != null {
    let producers = producer_raw.require(Map[Any]) ?? {}
    if "silent" in producers { wire["silent"] = producers.get("silent")? }
  }
  if coverage_raw != null {
    let coverage = coverage_raw.require_exact(CoverageDetail) ?? null
    if coverage == null or !coverage_valid(coverage) { return Err(IncidentError.InvalidDiagnostics("invalid incident diagnostics")) }
  }
  if "coverage" in fields { wire["coverage"] = fields.get("coverage")? }
  Ok(Observation(state:, wire:))
}
