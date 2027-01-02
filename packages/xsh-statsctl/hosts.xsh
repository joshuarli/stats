##! Interpret registered host profiles and freshness without guessing host availability.
use display

type Live = {hostId: Str, name: Str, createdAtMs: Int, lastReceivedAtMs: Int?, revoked: Bool, online: Bool}
type Collection = {profile: Str, sampleIntervalMs: Int, uploadIntervalMs: Int}
type Retirement = {atMs: Int, reason: Str}
type Profile = {name: Str, source: Str, sampleIntervalMs: Int?, uploadIntervalMs: Int?}

const LIMITS = [
  {question: "whether a host would accept another workload now", because: "Stats receives telemetry and does not schedule; reporting means only that the host sends samples"},
  {question: "machines that were never registered", because: "a machine without a registration sends nothing that Stats could miss"},
]

pure valid(value: Int) -> Bool { value >= 0 and value <= 9007199254740991 }

proc profile(row: Map[Any]) -> Result[Profile, Error] {
  guard "collection" in row else {
    return Ok({name: "persistent", source: "default", sampleIntervalMs: null, uploadIntervalMs: null})
  }
  let item = row.get("collection")?.require(Collection)?
  fail "invalid intervals" if !valid(item.sampleIntervalMs) or !valid(item.uploadIntervalMs)
  Ok({name: item.profile, source: "registered", sampleIntervalMs: item.sampleIntervalMs, uploadIntervalMs: item.uploadIntervalMs})
}

proc freshness(row: Map[Any], item: Live) -> Result[Str, Error] {
  return Ok("revoked") when item.revoked
  if let Ok(evidence) = row.get("freshness") {
    if let Ok(fields) = evidence.require(Map[Any]) {
      if let Ok(value) = fields.get("state") {
        let state = value.require(Str)?
        fail "invalid freshness" if !(state in ["reporting", "stale", "offline", "awaiting-first-observation", "unknown"])
        return Ok(state)
      }
    }
  }
  Ok(if item.online { "reporting" } else if item.lastReceivedAtMs == null { "awaiting-first-observation" } else { "stale" })
}

pure safe_time(value: Any) -> Result[Int, Error] {
  if let Ok(integer) = value.require(Int) {
    fail "invalid host state" if integer < 0 or integer > 9007199254740991
    return Ok(integer)
  }
  if let Ok(decimal) = value.require(Float) {
    fail "invalid host state" if decimal < 0.0 or decimal > 9007199254740991.0
    let integer = decimal.floor()?
    fail "invalid host state" if integer.float() != decimal
    return Ok(integer)
  }
  fail "invalid host state"
}

pure decode_profile_value(row: Map[Any]) -> Result[Map[Any], Error] {
  return Ok({name: "persistent", source: "default", sampleIntervalMs: null, uploadIntervalMs: null}) unless "collection" in row
  guard let item = row.get("collection")?.require(Map[Any]) else { fail "invalid host collection profile" }
  guard let name = item.get("profile")?.require(Str) else { fail "invalid host collection profile" }
  guard let sample = item.get("sampleIntervalMs")?.require(Int) ?? null else { fail "invalid host collection profile" }
  guard let upload = item.get("uploadIntervalMs")?.require(Int) ?? null else { fail "invalid host collection profile" }
  fail "invalid host collection profile" if sample < 0 or sample > 9007199254740991 or upload < 0 or upload > 9007199254740991
  Ok({name: name, source: "registered", sampleIntervalMs: sample, uploadIntervalMs: upload})
}

pure freshness_text(value: Str) -> Result[Str, Error] {
  if value in ["reporting", "stale", "offline", "awaiting-first-observation", "unknown"] { return Ok(value) }
  fail "invalid host freshness"
}

## Decode one host with the reference validation and wire shape.
export pure decode_json(value: Any) -> Result[Map[Any], Error] {
  guard let row = value.require(Map[Any]) else { fail "invalid host identity" }
  guard let host_id = (row.get("hostId") ?? null).require(Str) else { fail "invalid host identity" }
  fail "invalid host identity" unless rx"^h_[0-9a-f]{32}$".matches(host_id)
  guard let name = (row.get("name") ?? null).require(Str) else { fail "invalid host identity" }
  guard "createdAtMs" in row else { fail "invalid host state" }
  guard let created = safe_time(row.get("createdAtMs")?) else { fail "invalid host state" }
  guard "lastReceivedAtMs" in row else { fail "invalid host state" }
  let raw_last = row.get("lastReceivedAtMs")?
  var last: Int? = null
  if raw_last != null { guard let stamp = safe_time(raw_last) else { fail "invalid host state" }; last = stamp }
  guard let revoked = (row.get("revoked") ?? null).require(Bool) else { fail "invalid host state" }
  guard let online = (row.get("online") ?? null).require(Bool) else { fail "invalid host state" }
  let profile = decode_profile_value(row)?
  var result: Map[Any] = {hostId: host_id, name: name, createdAtMs: created, lastReceivedAtMs: last, profile: profile}
  if "retired" in row {
    guard let retirement = row.get("retired")?.require(Map[Any]) else { fail "invalid host retirement" }
    guard let at = retirement.get("atMs")?.require(Int) ?? null else { fail "invalid host retirement" }
    guard let reason = retirement.get("reason")?.require(Str) else { fail "invalid host retirement" }
    fail "invalid host retirement" if at < 0 or at > 9007199254740991
    return Ok(result.set("state", "retired").set("retired", {atMs: at, reason: reason}))
  }
  if revoked { return Ok(result.set("state", "revoked")) }
  if "freshness" in row and row.get("freshness")? != null {
    guard let fresh = row.get("freshness")?.require(Map[Any]) else { fail "invalid host freshness" }
    if "state" in fresh {
      guard let judged = fresh.get("state")?.require(Str) ?? null else { fail "invalid host freshness" }
      return Ok(result.set("state", freshness_text(judged)?))
    }
  }
  let state = if online { "reporting" } else if last == null { "awaiting-first-observation" } else { "stale" }
  Ok(result.set("state", state))
}

## Validate every host before applying the optional exact name filter.
export proc render(data: Any, machine: Bool, name: Str?, retired_page: Bool) -> Result[Map[Any], Error] {
  let listing = data.require(Map[Any])?
  let count = if retired_page { 0 } else if let Ok(total) = listing.get("retiredHosts") { total.require(Int?)? ?? 0 } else { 0 }
  let next: Str? = if retired_page { listing.get("next")?.require()? } else { null }
  fail "invalid retired count" if !valid(count)
  var states: Map[Int] = {}
  var hosts: List[Map[Any]] = []
  var rows = [["host", "name", "state", "profile", "last receipt", "retired"]]
  for entry in listing.get("hosts")?.require(List[Any])? {
    let row = entry.require(Map[Any])?
    let item = entry.require(Live)?
    fail "invalid host" if !rx"^h_[0-9a-f]{32}$".matches(item.hostId) or !valid(item.createdAtMs) or
      !("lastReceivedAtMs" in row) or !valid(item.lastReceivedAtMs ?? 0)
    let configured = profile(row)?
    var host: Map[Any] = {hostId: item.hostId, name: item.name, createdAtMs: item.createdAtMs, lastReceivedAtMs: item.lastReceivedAtMs, profile: configured}
    var state = "retired"
    var retired = "-"
    if let Ok(details) = row.get("retired") {
      let reason = details.require(Retirement)?
      fail "invalid retirement" if !valid(reason.atMs)
      host = host.set("retired", reason)
      if !machine { retired = display.timestamp(reason.atMs)? + " " + reason.reason }
    } else {
      state = freshness(row, item)?
    }
    continue when ! retired_page and name != null and item.name != name
    hosts += [host.set("state", state)]
    states = states.set(state, (states.get(state) ?? 0) + 1)
    if !machine {
      let label = if configured.source == "default" { "persistent (default)" } else { configured.name }
      rows += [[item.hostId, item.name, state, label, display.timestamp(item.lastReceivedAtMs)?, retired]]
    }
  }
  if !machine {
    display.table(rows)
    if count > 0 { print f"{count} retired, not listed; see --retired" }
    if let cursor = next { print f"more: --before {cursor}" }
    for item in LIMITS { print f"cannot be known: {item.question}, because {item.because}" }
  }
  Ok({source: "host-telemetry", states: states, population: if retired_page { "one page of retired hosts" } else { "every registered host that is not retired" }, hosts: hosts,
    retiredHosts: if retired_page { null } else { count }, next: next, cannotKnow: LIMITS,
    values: {state: "inferred", lastReceivedAtMs: "measured", profile: "registered", release: "unavailable"}})
}
