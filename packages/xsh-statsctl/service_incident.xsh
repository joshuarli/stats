##! Decode the diagnostic incident response from the service observer.
use display

## Incident state reported by the origin.
export enum State: Str { Happening = "incident", Silent = "silent", InsufficientCoverage = "insufficient-coverage", Cancelling = "cancelling", Unknown = "unknown", Stopped = "stopped", Idle = "idle", Clear = "ok" }
enum OperationState: Str { Failing = "failing", Unproven = "unproven", OperationCancelling = "cancelling", Insufficient = "insufficient", OperationClear = "clear" }
enum Source: Str { Frames = "frames", Rollups = "rollups", Mixed = "mixed" }
enum ProducersState: Str { Reporting = "reporting", ProducersSilent = "silent", ProducersStopped = "stopped", ProducersUnknown = "unknown" }
enum CoverageState: Str { Sufficient = "sufficient", CoverageInsufficient = "insufficient", CoverageUnknown = "unknown" }
enum CoverageBasis: Str { Declared = "declared", PreviousWindow = "previous-window", RecentLifetimes = "recent-lifetimes" }
type Share = {events: Int, failed: Int, cancelled: Int, share: Float, cancelled_share: Float}
type Window = {from: Int, to: Int, share: Share}
type Baseline = {window: Window}
type Onset = {share: Share, onset_ms: Int, duration_ms: Int, bad_minutes: Int}
type Operation = {name: Str, state: OperationState, reason: Str, source: Source, current: Window, baseline: Baseline?, threshold: Float?, onset: Onset?, cancellation_baseline: Baseline?, cancellation_threshold: Float?}
type SilentProducer = {id: Str, last_ms: Int, silent_ms: Int}
type Producers = {state: ProducersState, reporting: Int, stopped: Int, silent_count: Int, expected: Int?, silent: List[SilentProducer]}
type Coverage = {state: CoverageState, reason: Str, missing: Int, unidentified: Int, producers: List[SilentProducer]}
## Validated incident and its normalized wire representation.
export type Incident = {state: State, reason: Str, operations: List[Operation], more: Bool, producers: Producers, coverage: Coverage?, gaps: List[Str], not_detected: Str, payload: Map[Any]}

## Whether any operation has an unproven failure rate.
export pure unproven(incident: Incident) -> Bool { ![operation for operation in incident.operations if operation.state is .Unproven].is_empty() }

pure object(value: Any) -> Result[Map[Any], Error] { value.require() }
pure text(value: Any, limit = 4096) -> Result[Str, Error] {
  let result = value.require(Str)?
  fail "invalid incident text" if display.width(result) > limit
  Ok(result)
}
pure integer(value: Any) -> Result[Int, Error] {
  if let Ok(result) = value.require(Int) {
    fail "invalid incident integer" if result < 0 or result > 9007199254740991
    return Ok(result)
  }
  let number = value.require(Float)?
  fail "invalid incident integer" if number < 0.0 or number > 9007199254740991.0
  let result = number.floor()?
  fail "invalid incident integer" if result.float() != number
  Ok(result)
}
pure measure(value: Any) -> Result[Float, Error] {
  let number = if let Ok(result) = value.require(Int) { result.float() } else { value.require(Float)? }
  fail "invalid incident measure" if number < 0.0
  Ok(number)
}
pure normalized_measure(value: Any) -> Result[Any, Error] {
  let number = measure(value)?
  if let Ok(integer_value) = value.require(Int) {
    return Ok(integer_value) when integer_value <= 9007199254740991
    return Ok(number.floor()?) when number < 9223372036854775808.0
  }
  if number <= 9007199254740991.0 {
    let whole = number.floor()?
    return Ok(whole) when whole.float() == number
  }
  Ok(number)
}
pure list(value: Any, limit: Int) -> Result[List[Any], Error] {
  let rows = value.require(List[Any])?
  fail "invalid incident list" if rows.len() > limit
  Ok(rows)
}
pure nullable_int(value: Any) -> Result[Int?, Error] { if value == null { Ok(null) } else { Ok(integer(value)?) } }
pure nullable_measure(value: Any) -> Result[Any, Error] { if value == null { Ok(null) } else { normalized_measure(value) } }
pure silent(value: Any) -> Result[List[Map[Any]], Error] {
  let rows = list(value, 20)?
  let result: List[Map[Any]] = collect {
    for entry in rows {
      let row = object(entry)?
      yield {id: text(row.get("id")?, 64)?, startedAtMs: integer(row.get("startedAtMs")?)?, lastReportedMs: integer(row.get("lastReportedMs")?)?, silentMs: integer(row.get("silentMs")?)?}
    }
  }
  Ok(result)
}
pure share(value: Any, span: Bool, baseline: Bool) -> Result[Map[Any], Error] {
  let row = object(value)?
  var result: Map[Any] = {events: integer(row.get("events")?)?, failed: integer(row.get("failed")?)?, cancelled: integer(row.get("cancelled")?)?, share: normalized_measure(row.get("share")?)?, cancelledShare: normalized_measure(row.get("cancelledShare")?)?}
  if span { result = result.set("fromMs", integer(row.get("fromMs")?)?).set("toMs", integer(row.get("toMs")?)?) }
  if baseline { result = result.set("hours", integer(row.get("hours")?)?) }
  Ok(result)
}
pure optional_share(value: Any) -> Result[Map[Any]?, Error] { if value == null { Ok(null) } else { Ok(share(value, true, true)?) } }
pure coverage(value: Any) -> Result[Map[Any]?, Error] {
  guard value != null else { return Ok(null) }
  let row = object(value)?
  let missing = object(row.get("missing")?)?
  let basis = row.get("basis")?
  let state = row.get("state")?.require(CoverageState)?
  let basis_value = if basis == null { null } else { f"{basis.require(CoverageBasis)?}" }
  let result: Map[Any] = {state: f"{state}", reason: text(row.get("reason")?)?, fromMs: integer(row.get("fromMs")?)?, toMs: integer(row.get("toMs")?)?, expected: nullable_int(row.get("expected")?)?, basis: basis_value, reported: integer(row.get("reported")?)?, unframed: integer(row.get("unframed")?)?, missing: {count: integer(missing.get("count")?)?, unidentified: integer(missing.get("unidentified")?)?, producers: silent(missing.get("producers")?)?}}
  Ok(result)
}

pure share_view(row: Map[Any]) -> Result[Share, Error] {
  Ok({events: row.get("events")?.require()?, failed: row.get("failed")?.require()?, cancelled: row.get("cancelled")?.require()?, share: measure(row.get("share")?)?, cancelled_share: measure(row.get("cancelledShare")?)?})
}
pure window_view(row: Map[Any]) -> Result[Window, Error] {
  Ok({from: row.get("fromMs")?.require()?, to: row.get("toMs")?.require()?, share: share_view(row)?})
}
pure baseline_view(value: Any) -> Result[Baseline?, Error] {
  guard value != null else { return Ok(null) }
  let result = Baseline(window_view(value.require()?)?)
  Ok(result)
}
pure onset_view(value: Any) -> Result[Onset?, Error] {
  guard value != null else { return Ok(null) }
  let row = value.require(Map[Any])?
  let result = Onset(share: share_view(row)?, onset_ms: row.get("onsetMs")?.require()?, duration_ms: row.get("durationMs")?.require()?, bad_minutes: row.get("badMinutes")?.require()?)
  Ok(result)
}
pure optional_float(value: Any) -> Result[Float?, Error] { if value == null { Ok(null) } else { Ok(measure(value)?) } }
pure operation_view(row: Map[Any]) -> Result[Operation, Error] {
  Ok({name: row.get("operation")?.require()?, state: row.get("state")?.require()?, reason: row.get("reason")?.require()?, source: row.get("source")?.require()?, current: window_view(row.get("current")?.require()?)?, baseline: baseline_view(row.get("baseline")?)?, threshold: optional_float(row.get("threshold")?)?, onset: onset_view(row.get("sinceOnset")?)?, cancellation_baseline: baseline_view(row.get("cancellationBaseline")?)?, cancellation_threshold: optional_float(row.get("cancellationThreshold")?)?})
}
pure silent_view(value: Any) -> Result[List[SilentProducer], Error] {
  let rows = value.require(List[Map[Any]])?
  let result = [SilentProducer(id: row.get("id")?.require()?, last_ms: row.get("lastReportedMs")?.require()?, silent_ms: row.get("silentMs")?.require()?) for row in rows]
  Ok(result)
}
pure producers_view(row: Map[Any]) -> Result[Producers, Error] {
  Ok({state: row.get("state")?.require()?, reporting: row.get("reporting")?.require()?, stopped: row.get("stopped")?.require()?, silent_count: row.get("silentCount")?.require()?, expected: row.get("expected")?.require()?, silent: silent_view(row.get("silent")?)?})
}
pure coverage_view(value: Any) -> Result[Coverage?, Error] {
  guard value != null else { return Ok(null) }
  let row = value.require(Map[Any])?
  let missing = row.get("missing")?.require(Map[Any])?
  let result = Coverage(state: row.get("state")?.require()?, reason: row.get("reason")?.require()?, missing: missing.get("count")?.require()?, unidentified: missing.get("unidentified")?.require()?, producers: silent_view(missing.get("producers")?)?)
  Ok(result)
}

## Validate an incident, dropping unknown response fields as the reference does.
export pure decode(value: Any) -> Result[Incident, Error] {
  let root = object(value)?
  let state = root.get("state")?.require(State)?
  let rule = object(root.get("rule")?)?
  var normalized_rule: Map[Any] = {}
  for key in ["lookbackMinutes", "maxHistoryFrames", "currentMinutes", "maxCurrentMinutes", "minEvents", "minFailed", "minBadMinutes", "minBaselineEvents", "minRise", "unprovenShare", "recoveryMinutes", "silentAfterMs"] {
    normalized_rule = normalized_rule.set(key, normalized_measure(rule.get(key)?)?)
  }
  let raw_operations = list(root.get("operations")?, 20)?
  let operations: List[Map[Any]] = collect {
    for entry in raw_operations {
      let row = object(entry)?
      let status = row.get("state")?.require(OperationState)?
      let source = row.get("source")?.require(Source)?
      let onset = row.get("sinceOnset")?
      let since = if onset == null { null } else {
        let raw = object(onset)?
        share(onset, false, false)?.set("onsetMs", integer(raw.get("onsetMs")?)?).set("durationMs", integer(raw.get("durationMs")?)?).set("badMinutes", integer(raw.get("badMinutes")?)?)
      }
      yield {operation: text(row.get("operation")?, 64)?, state: f"{status}", reason: text(row.get("reason")?)?, source: f"{source}", current: share(row.get("current")?, true, false)?, baseline: optional_share(row.get("baseline")?)?, threshold: nullable_measure(row.get("threshold")?)?, sinceOnset: since, cancellationRise: row.get("cancellationRise")?.require(Bool)?, cancellationBaseline: optional_share(row.get("cancellationBaseline")?)?, cancellationThreshold: nullable_measure(row.get("cancellationThreshold")?)?}
    }
  }
  let producers = object(root.get("producers")?)?
  let producer_state = producers.get("state")?.require(ProducersState)?
  let normalized_producers: Map[Any] = {state: f"{producer_state}", reporting: integer(producers.get("reporting")?)?, stopped: integer(producers.get("stopped")?)?, silentCount: integer(producers.get("silentCount")?)?, expected: nullable_int(producers.get("expected")?)?, silent: silent(producers.get("silent")?)?}
  let gaps = [text(gap)? for gap in list(root.get("gaps")?, 8)?]
  let payload: Map[Any] = {state: f"{state}", reason: text(root.get("reason")?)?, atMs: integer(root.get("atMs")?)?, fromMs: integer(root.get("fromMs")?)?, toMs: integer(root.get("toMs")?)?, rule: normalized_rule, operations: operations, moreOperations: root.get("moreOperations")?.require(Bool)?, producers: normalized_producers, coverage: coverage(root.get("coverage") ?? null)?, gaps: gaps, notDetected: text(root.get("notDetected")?)?}
  Ok({state: state, reason: root.get("reason")?.require()?, operations: [operation_view(row)? for row in operations], more: root.get("moreOperations")?.require()?, producers: producers_view(normalized_producers)?, coverage: coverage_view(payload.get("coverage")?)?, gaps: gaps, not_detected: root.get("notDetected")?.require()?, payload: payload})
}

proc timestamp(ms: Int) -> Result[Str, Error] {
  let result = display.timestamp(ms)?
  if result.starts_with("+") and result.split("-")[0].byte_len() == 6 { return Ok("+0" + result[1..]) }
  Ok(result)
}
pure percent(value: Float) -> Result[Str, Error] { display.fixed(value * 100.0, 1) }
pure minutes(value: Int) -> Str { f"{value / 60000} min" }

proc operation_lines(row: Operation) -> Result[List[Str], Error] {
  let {name, state, reason, source, current, baseline, cancellation_baseline: cancel_baseline, onset, ..} = row
  let {from, to, share: {events, failed, cancelled, ..}, ..} = current
  let current_share = percent(current.share.share)?
  let cancelled_share = percent(current.share.cancelled_share)?
  let cancel_threshold = row.cancellation_threshold ?? 0.0
  var cancel_line = "    cancellation baseline: none"
  if cancel_baseline != null { cancel_line = f"    cancellation baseline: median hour {percent(cancel_baseline.window.share.cancelled_share)?}%, threshold {percent(cancel_threshold)?}%" }
  if state is .OperationCancelling and onset == null {
    return Ok([f"  {name}: {state} ({reason})", f"    now: {current_share}% ({failed} of {events - cancelled}) failed, {cancelled} cancelled ({cancelled_share}%) in the last {minutes(to - from)}; from {source}", cancel_line])
  }
  if state is .OperationClear or state is .Insufficient or onset == null { return Ok([f"  {name}: {state} ({reason})"]) }
  let {share: {events: onset_events, failed: onset_failed, cancelled: onset_cancelled, ..}, ..} = onset
  let since = percent(onset.share.share)?
  let cancelled_since = percent(onset.share.cancelled_share)?
  let onset_time = timestamp(onset.onset_ms)?
  let duration = minutes(onset.duration_ms)
  let bad = onset.bad_minutes
  var base_line = "    baseline: none, too few events before the onset"
  if baseline != null {
    let base_share = percent(baseline.window.share.share)?
    let {window: {share: {failed: base_failed, events: base_events, ..}, ..}, ..} = baseline
    let base_at = timestamp(baseline.window.from)?
    let threshold = row.threshold ?? 0.0
    base_line = f"    baseline: median hour {base_share}%, over {base_failed} failed of {base_events} events from {base_at}; threshold {percent(threshold)?}%"
  }
  var result = [f"  {name}: {state} since {onset_time}, for {duration}", f"    now: {current_share}% ({failed} of {events - cancelled}) in the last {minutes(to - from)}, {cancelled} cancelled ({cancelled_share}%); since onset: {since}% ({onset_failed} of {onset_events - onset_cancelled}) failed, {onset_cancelled} cancelled ({cancelled_since}%), {bad} bad minutes; from {source}", base_line]
  if cancel_baseline != null { result += [cancel_line] }
  Ok(result)
}

## Render the diagnostic incident in the CLI's bounded text format.
export proc lines(incident: Incident?) -> Result[List[Str], Error] {
  guard incident != null else { return Ok(["incident: the origin could not provide it; incidents were not checked"]) }
  let reason = incident.reason
  var result = [f"incident: {incident.state} ({reason})"]
  if incident.state is .Unknown and !unproven(incident) { result += [f"incidents were not checked: {reason}"] }
  let operations = incident.operations
  for row in operations[..if operations.len() > 50 { 50 } else { operations.len() }] { result += operation_lines(row)? }
  if incident.more or operations.len() > 50 { result += ["  more operations failed; use --json"] }
  let producers = incident.producers
  let {state, reporting, silent_count, stopped, expected, ..} = producers
  result += [f"producers: {state}, {reporting} reporting, {silent_count} silent, {stopped} stopped{if expected == null { "" } else { f", expected {expected}" }}"]
  let silent_rows = producers.silent
  for item in silent_rows[..if silent_rows.len() > 50 { 50 } else { silent_rows.len() }] {
    let id = item.id
    let duration = minutes(item.silent_ms)
    let last = timestamp(item.last_ms)?
    result += [f"  {id}: silent for {duration}, last reported {last}"]
  }
  let coverage_row = incident.coverage
  if coverage_row != null {
    let {state: coverage_state, reason: coverage_reason, missing: count, ..} = coverage_row
    var suffix = ""
    if count != 0 {
      let missing_producers = coverage_row.producers
      var names = []
      for item in missing_producers {
        let id = item.id
        let at = timestamp(item.last_ms)?
        names += [f"{id} last reported {at}"]
      }
      let unidentified = coverage_row.unidentified
      if unidentified != 0 { names += [f"{unidentified} not identified by any frame in this read"] }
      suffix = "; missing: " + names.join("; ")
    }
    result += [f"producer coverage: {coverage_state} ({coverage_reason}){suffix}"]
  }
  let gaps = incident.gaps
  for gap in gaps { result += [f"  not covered: {gap}"] }
  let not_detected = incident.not_detected
  result += [f"  not detected: {not_detected}"]
  Ok(result)
}
