##! Validate a runner health document and merge optional queue demand, as Node's runnerCheck does.

use cycle

## Validated runner observation fields before demand is merged.
export type RunnerStatus = {ok: Bool, verified: Bool, disconnected: List[Str], pending: Int?, active: Int?, capacity: Int?, reason: cycle.RunnerReason?}
## Validated status and its sparse Node-compatible JSON representation.
export type Check = {ok: Bool, reason: cycle.RunnerReason?, wire: Map[Any]}
type Loaded = {status: Int, body: Any}

# Optional property lookup at the foreign JSON boundary, matching JavaScript.
pure lookup(fields: Map[Any], key: Str) -> Any? {
  (fields.get(key) ?? null).require(Any?) ?? null
}

pure member(value: Any?, key: Str) -> Any? {
  guard value != null else { return null }
  let fields = value.require(Map[Any]) ?? {}
  lookup(fields, key)
}

pure as_map(value: Any?) -> Result[Map[Any], Error] {
  guard value != null else { fail "expected object" }
  value.require()
}

pure as_list(value: Any?) -> Result[List[Any], Error] {
  guard value != null else { fail "expected array" }
  value.require()
}

pure safe_nonnegative(value: Any?) -> Int? {
  guard value != null else { return null }
  if let Ok(integer) = value.require(Int) {
    return integer when integer >= 0 and integer <= 9007199254740991
    return null
  }
  if let Ok(number) = value.require(Float) {
    guard number == number and number >= 0.0 and number <= 9007199254740991.0 else { return null }
    guard let whole = number.floor() else { return null }
    guard whole.float() == number else { return null }
    return whole
  }
  null
}

pure string_list(value: Any?, require_nonempty: Bool) -> Bool {
  guard value != null else { return false }
  let rows = value.require(List[Any]) ?? null
  guard rows != null else { return false }
  return false when require_nonempty and rows.is_empty()
  for item in rows {
    let text = item.require(Str) ?? null
    return false when text == null or text.is_empty()
  }
  true
}

pure lane_names(rows: List[Map[Any]]) -> Result[List[Str], Error] {
  var seen: Set[Str] = set.empty()
  let names: List[Str] = collect {
   for lane in rows {
    let raw = lookup(lane, "name")
    let name = raw.require(Str) ?? null
    if name == null or name.is_empty() { fail "invalid policy" }
    let text = name
    fail "invalid policy" if text in seen
    seen = seen.add(text)
    yield text
   }
  }
  fail "invalid policy" if names.is_empty()
  Ok(names)
}

pure lane_matches(value: Any?, names: List[Str]) -> Bool {
  guard value != null else { return false }
  let lanes = value.require(Map[Any]) ?? null
  guard lanes != null else { return false }
  guard lanes.len() == names.len() else { return false }
  for name in names {
    guard name in lanes else { return false }
  }
  true
}

pure exact_true(value: Any?) -> Bool {
  guard value != null else { return false }
  if let Ok(flag) = value.require(Bool) { return flag }
  false
}

pure assigned_valid(value: Any?, names: List[Str]) -> Bool {
  guard value != null else { return false }
  let fields = value.require(Map[Any]) ?? null
  guard fields != null else { return false }
  guard lane_matches(fields, names) else { return false }
  for name in names {
    let count = lookup(fields, name)
    guard safe_nonnegative(count) != null else { return false }
  }
  true
}

## Validate a decoded report body the way runnerCheck does. The caller supplies
## the current clock and whether policy demand fields are required.
export pure interpret(body: Any, status_code: Int, now_ms: Int, require_observe_policy: Bool) -> Result[RunnerStatus, Error] {
  let root = body.require(Map[Any])?
  let policy = member(root, "policy")
  let policy_fields = as_map(policy)?
  let lanes = member(policy_fields, "lanes")
  let rows = as_list(lanes)?
  let lane_maps: List[Map[Any]] = collect {
    for item in rows {
      let lane = item.require(Map[Any]) ?? null
      guard lane != null else { fail "invalid policy" }
      yield lane
    }
  }
  let names = lane_names(lane_maps)?
  if require_observe_policy {
    guard string_list(member(policy_fields, "labels"), true) else { fail "invalid policy" }
    let required = ["trusted_refs", "trusted_repositories", "trusted_events", "trusted_workflows"]
    for lane in lane_maps {
      for key in required {
        guard string_list(member(lane, key), key != "trusted_refs") else { fail "invalid policy" }
      }
    }
  }
  let github = member(root, "github_session")
  let github_fields = as_map(github)?
  let github_lanes = member(github_fields, "lanes")
  # JavaScript accepts an array here as an object; an empty one has no lanes.
  let github_lane_map: Map[Any] = if as_list(github_lanes) is Ok(_) { {} } else { as_map(github_lanes)? }
  let disconnected: List[Str] = collect {
    for name in names {
      let lane = lookup(github_lane_map, name)
      yield name unless exact_true(member(lane, "connected"))
    }
  }
  let github_connected = exact_true(member(github_fields, "connected"))
  let scheduler = member(root, "scheduler")
  var valid = false
  var active_length = null
  var capacity = null
  var pending = null
  if let sampled_at = safe_nonnegative(member(scheduler, "sampled_at_ms")) {
    let age = now_ms - sampled_at
    if age >= 0 and age <= 30000 {
      let active = member(scheduler, "active")
      let active_rows = active.require(List[Any]) ?? null
      let max_concurrency = safe_nonnegative(member(scheduler, "max_concurrency"))
      let removals = safe_nonnegative(member(scheduler, "unconfirmed_removals"))
      let assigned = member(scheduler, "assigned")
      if active_rows != null and max_concurrency != null and max_concurrency > 0 and removals != null and assigned_valid(assigned, names) {
        valid = true
        active_length = active_rows.len()
        capacity = max_concurrency
        pending = removals
      }
    }
  }
  let lanes_ok = lane_matches(github_lanes, names)
  let reason: cycle.RunnerReason? = if !lanes_ok { .Lanes } else if !valid { .Scheduler } else { null }
  let vm = member(root, "vm_execution")
  guard vm != null else { fail "missing vm execution" }
  let verified = exact_true(member(vm, "verified"))
  let reported_ok = exact_true(member(root, "ok"))
  let ok = reason == null and status_code == 200 and reported_ok and github_connected and verified and disconnected.is_empty() and pending == 0
  Ok(RunnerStatus(ok:, verified:, disconnected:, pending:, active: active_length, capacity:, reason:))
}

pure status_map(status: RunnerStatus, include_reason: Bool) -> Map[Any] {
  var result: Map[Any] = {
    ok: status.ok,
    verified: status.verified,
    disconnected: status.disconnected,
    pending: status.pending,
    active: status.active,
    capacity: status.capacity,
  }
  if include_reason {
    if let reason = status.reason { result = result.set("reason", reason) }
  }
  result
}

pure controller() -> Check {
  let reason: cycle.RunnerReason = .Controller
  Check(ok: false, reason:, wire: {ok: false, reason})
}

proc load(url: Str) -> Result[Loaded, Error] {
  let response = net.request({
    url: url, method: "GET", redirects: 0, redirect_limit: "return", timeout: 2s,
    max_body_bytes: 65536, truncate_body: true,
  })?
  if response.status != 200 and response.status != 503 { fail "unsupported status" }
  var media = null
  for header in response.headers {
    if header.name.lower() == "content-type" { media = header.value; break }
  }
  guard let header = media else { fail "missing content type" }
  fail "unsupported content type" unless header.split(";")[0].trim().lower() == "application/json"
  fail "body too large" if response.truncated
  let text = response.body.utf8() ?? ""
  let body = json.decode(text)?
  Ok(Loaded(status: response.status, body:))
}

## Fetch and validate a runner health URL without queue demand.
export proc check(url: Str) -> Result[Check, Error] {
  let data = match load(url) {
    Ok(value) => value
    Err(problem) => {
      return Err(problem) when problem is Canceled
      return Ok(controller())
    }
  }
  let interpreted = interpret(data.body, data.status, time.now(), false)
  let status = interpreted ?? { |problem|
    return Err(problem) when problem is Canceled
    return Ok(controller())
  }
  if let reason = status.reason { return Ok(Check(ok: false, reason:, wire: {ok: false, reason})) }
  Ok(Check(status.ok, status.reason, status_map(status, false)))
}

## Fetch and validate a runner health URL, then merge demand from the callback.
export proc check_observed(url: Str, observe: proc(policy: Any, status: Map[Any]) -> Result[Map[Any], Error]) -> Result[Check, Error] {
  let data = match load(url) {
    Ok(value) => value
    Err(problem) => {
      return Err(problem) when problem is Canceled
      return Ok(controller())
    }
  }
  let interpreted = interpret(data.body, data.status, time.now(), true)
  let status = interpreted ?? { |problem|
    return Err(problem) when problem is Canceled
    return Ok(controller())
  }
  let fields = status_map(status, true)
  let root = data.body.require(Map[Any])?
  let scheduler = member(root, "scheduler")
  let assigned = member(scheduler, "assigned") ?? null
  let callback_status = fields.set("assigned", assigned)
  let demand = match observe(member(root, "policy") ?? null, callback_status) {
    Ok(value) => value
    Err(problem) => {
      return Err(problem) when problem is Canceled
      return Ok(controller())
    }
  }
  let stalled = match as_list(member(demand, "stalled")) {
    Ok(value) => value
    Err(problem) => {
      return Err(problem) when problem is Canceled
      return Ok(controller())
    }
  }
  var merged = fields
  for {key: key, value: value} in demand { merged = merged.set(key, value) }
  let demand_warming = exact_true(member(demand, "warming"))
  let demand_queued = member(demand, "queued")
  let warming = status.ok and demand_warming and stalled.is_empty()
  let ok = status.ok and demand_queued != null and stalled.is_empty()
  Ok(Check(ok:, reason: status.reason, wire: merged.set("warming", warming).set("ok", ok)))
}

## Validated controller status with the policy and assigned counts needed to observe demand.
export type Probed = {check: Check, policy: Any?, assigned: Any?}

## Fetch and validate a runner health URL without merging queue demand.
export proc probe_observed(url: Str) -> Result[Probed, Error] {
  let data = match load(url) {
    Ok(value) => value
    Err(problem) => {
      return Err(problem) when problem is Canceled
      return Ok(Probed(check: controller(), policy: null, assigned: null))
    }
  }
  let interpreted = interpret(data.body, data.status, time.now(), true)
  let status = interpreted ?? { |problem|
    return Err(problem) when problem is Canceled
    return Ok(Probed(check: controller(), policy: null, assigned: null))
  }
  let fields = status_map(status, true)
  let root = data.body.require(Map[Any])?
  let scheduler = member(root, "scheduler")
  let assigned = member(scheduler, "assigned")
  let policy = member(root, "policy")
  Ok(Probed(check: Check(ok: status.ok, reason: status.reason, wire: fields), policy: policy, assigned: assigned))
}
