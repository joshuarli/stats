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
  if !("collection" in row) {
    return Ok({name: "persistent", source: "default", sampleIntervalMs: null, uploadIntervalMs: null})
  }
  let item = row.get("collection")?.require(Collection)?
  fail "invalid intervals" if !valid(item.sampleIntervalMs) or !valid(item.uploadIntervalMs)
  Ok({name: item.profile, source: "registered", sampleIntervalMs: item.sampleIntervalMs, uploadIntervalMs: item.uploadIntervalMs})
}

proc freshness(row: Map[Any], item: Live) -> Result[Str, Error] {
  if item.revoked { return Ok("revoked") }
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

## Validate every host before applying the optional exact name filter.
export proc render(data: Any, machine: Bool, name: Str?, retired_page: Bool) -> Result[Map[Any], Error] {
  let listing = data.require(Map[Any])?
  let count = if retired_page { 0 } else if let Ok(total) = listing.get("retiredHosts") { total.require(Int?)? ?? 0 } else { 0 }
  let next: Str? = if retired_page { listing.get("next")?.require(Str?)? } else { null }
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
    if !retired_page and name != null and item.name != name { continue }
    hosts = hosts.push(host.set("state", state))
    states = states.set(state, (states.get(state) ?? 0) + 1)
    if !machine {
      let label = if configured.source == "default" { "persistent (default)" } else { configured.name }
      rows = rows.push([item.hostId, item.name, state, label, display.timestamp(item.lastReceivedAtMs)?, retired])
    }
  }
  if !machine {
    display.table(rows)?
    if count > 0 { print f"{count} retired, not listed; see --retired" }
    if let cursor = next { print f"more: --before {cursor}" }
    for item in LIMITS { print f"cannot be known: {item.question}, because {item.because}" }
  }
  Ok({source: "host-telemetry", states: states, population: if retired_page { "one page of retired hosts" } else { "every registered host that is not retired" }, hosts: hosts,
    retiredHosts: if retired_page { null } else { count }, next: next, cannotKnow: LIMITS,
    values: {state: "inferred", lastReceivedAtMs: "measured", profile: "registered", release: "unavailable"}})
}
