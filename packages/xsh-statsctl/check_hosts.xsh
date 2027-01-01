##! Validate and judge the expected host roster.
use display

## Invalid roster or duration supplied to the check.
export error CheckError = Invalid(message: Str)
## Host freshness and registration outcomes.
export enum State { Reporting, Stale, Offline, Awaiting, Unknown, Missing, Ambiguous, Revoked, Retired }
## Registered cadence evidence.
export type Cadence = {state: State, stale_after: Int, sample: Int, observed: Int?}
## One live host in the roster.
export type Host = {name: Str, revoked: Bool, last: Int?, cadence: Cadence?}
## Validated live roster and retired count.
export type Roster = {hosts: List[Host], retired: Int}
## Result for one expected name.
export type Report = {name: Str, state: State, last: Int?, max_age: Int?}
## Code emitted by the host cadence check.
export enum WarningCode: Str { CadenceMismatch = "cadence_mismatch" }
## One cadence warning.
export type Warning = {code: WarningCode, message: Str}

pure invalid(message: Str) -> Error { CheckError.Invalid(message) }

pure number(value: Any) -> Result[Int, Error] {
  return Ok(value) when value is Int
  if value is Float {
    fail "invalid number" if value < 0.0 or value > 9007199254740991.0
    let integer = value.floor()?
    fail "invalid number" if integer.float() != value
    return Ok(integer)
  }
  fail "invalid number"
}

pure time_number(value: Any) -> Result[Int, Error] {
  let n = number(value)?
  fail "invalid number" if n < 0 or n > 9007199254740991
  Ok(n)
}

pure interval(value: Any) -> Result[Int, Error] {
  let n = time_number(value)?
  fail "invalid interval" if n == 0
  Ok(n)
}

pure state(text: Str) -> Result[State, Error] {
  match text {
    "reporting" => Ok(.Reporting), "stale" => Ok(.Stale), "offline" => Ok(.Offline),
    "awaiting-first-observation" => Ok(.Awaiting), "unknown" => Ok(.Unknown),
    else => Err(invalid("invalid host freshness")),
  }
}

## Convert a result state to its wire spelling.
export pure state_text(value: State) -> Str {
  match value {
    Reporting => "reporting", Stale => "stale", Offline => "offline", Awaiting => "awaiting-first-observation",
    Unknown => "unknown", Missing => "missing", Ambiguous => "ambiguous", Revoked => "revoked", Retired => "retired",
  }
}

pure decode_cadence(row: Map[Any]) -> Result[Cadence?, Error] {
  return Ok(null) if "freshness" not in row
  let parsed = try {
    let fresh = row.get("freshness")?.require(Map[Any])?
    let collection = row.get("collection")?.require(Map[Any])?
    let observed = row.get("observedSampleIntervalMs") ?? null
    let value: Cadence = Cadence(
      state: state(fresh.get("state")?.require()?)?,
      stale_after: interval(fresh.get("staleAfterMs")?)?,
      sample: interval(collection.get("sampleIntervalMs")?)?,
      observed: if observed == null { null } else { interval(observed)? },
    )
    value
  }
  guard let cadence = parsed else { return Err(invalid("invalid host freshness")) }
  Ok(cadence)
}

## Decode the entire roster before making any decisions.
export pure decode(data: Any) -> Result[Roster, Error] {
  let obj = data.require(Map[Any]) ?? {}
  let raw = obj.get("hosts")
  guard let list = raw else { return Err(invalid("expected a hosts array")) }
  let items = list.require(List[Any])
  guard let entries = items else { return Err(invalid("expected a hosts array")) }
  let count_value = obj.get("retiredHosts") ?? 0
  let total = time_number(count_value)
  guard let retired = total else { return Err(invalid("invalid retired host count")) }
  let hosts: List[Host] = collect {
    for item in entries {
      let mapped = item.require(Map[Any])
      guard let row = mapped else { return Err(invalid("invalid host identity")) }
      let name = try { row.get("name")?.require(Str)? }
      let revoked = try { row.get("revoked")?.require(Bool)? }
      guard let host_name = name else { return Err(invalid("invalid host identity")) }
      guard let disabled = revoked else { return Err(invalid("invalid host identity")) }
      guard "lastReceivedAtMs" in row else { return Err(invalid("invalid host reporting data")) }
      let received = row.get("lastReceivedAtMs")?
      var last = null
      if received != null {
        let checked = time_number(received)
        guard let stamp = checked else { return Err(invalid("invalid host reporting data")) }
        return Err(invalid("invalid host reporting data")) when stamp > 8640000000000000
        last = stamp
      }
      yield Host(name: host_name, revoked: disabled, last:, cadence: decode_cadence(row)?)
    }
  }
  Ok(Roster(hosts:, retired:))
}

## Validate the complete retired-host page and return receipt times in page order.
export pure retired_page(data: Any) -> Result[List[Int?], Error] {
  let obj = data.require(Map[Any]) ?? {}
  let next = obj.get("next")
  guard let cursor = next else { return Err(invalid("invalid next page")) }
  return Err(invalid("invalid next page")) when cursor != null and ! (cursor is Str)
  let raw = obj.get("hosts")
  guard let list = raw else { return Err(invalid("expected a hosts array")) }
  let items = list.require(List[Any])
  guard let entries = items else { return Err(invalid("expected a hosts array")) }
  collect {
    for entry in entries {
      let decoded = entry.require(Map[Any])
      guard let row = decoded else { return Err(invalid("invalid host identity")) }
      let identity = try { [row.get("hostId")?.require(Str)?, row.get("name")?.require(Str)?] }
      guard let host_identity = identity else { return Err(invalid("invalid host identity")) }
      if !rx"^h_[0-9a-f]{32}$".matches(host_identity[0]) { return Err(invalid("invalid host identity")) }
      let status = try {
        let created = time_number(row.get("createdAtMs")?)?
        let revoked = row.get("revoked")?.require(Bool)?
        let online = row.get("online")?.require(Bool)?
        guard "lastReceivedAtMs" in row else { fail "missing receipt" }
        let received = row.get("lastReceivedAtMs")?
        let last: Int? = if received == null { null } else { time_number(received)? }
        {created, revoked, online, last}
      }
      guard let host = status else { return Err(invalid("invalid host state")) }
      if "collection" in row {
        let profile = try {
          let collection = row.get("collection")?.require(Map[Any])?
          let _ = collection.get("profile")?.require(Str)?
          let _ = time_number(collection.get("sampleIntervalMs")?)?
          let _ = time_number(collection.get("uploadIntervalMs")?)?
        }
        return Err(invalid("invalid host collection profile")) when profile is Err(_)
      }
      if "retired" in row {
        let retirement = try {
          let fields = row.get("retired")?.require(Map[Any])?
          let _ = time_number(fields.get("atMs")?)?
          let _ = fields.get("reason")?.require(Str)?
        }
        return Err(invalid("invalid host retirement")) when retirement is Err(_)
      } else if !host.revoked {
        if let Ok(freshness) = row.get("freshness") {
          if let Ok(fields) = freshness.require(Map[Any]) {
            if let Ok(raw_state) = fields.get("state") {
              let parsed = try { state(raw_state.require()?)? }
              return Err(invalid("invalid host freshness")) when parsed is Err(_)
            }
          }
        }
      }
      yield host.last
    }
  }
}

## Parse the incumbent command's bounded duration syntax.
export pure duration(value: Str) -> Result[Int, Error] {
  guard rx"^[1-9][0-9]{0,5}[smhd]$".matches(value) else {
    return Err(invalid("--timeout must be a number of seconds, minutes, hours, or days such as 90s, 30m, 2h, or 1d"))
  }
  let amount = value[..value.byte_len() - 1] as Int
  let unit = value[value.byte_len() - 1..]
  let factor = match unit { "s" => 1000, "m" => 60000, "h" => 3600000, else => 86400000 }
  let result = amount * factor
  return Err(invalid("--timeout must be at most 7d")) when result > 604800000
  Ok(result)
}

## Judge one name at a caller-supplied clock instant.
export pure judge(name: Str, roster: Roster, age: Int?, now: Int) -> Report {
  let matches = [host for host in roster.hosts if host.name == name]
  return Report(name:, state: .Missing, last: null, max_age: null) when matches.is_empty()
  if matches.len() != 1 { return Report(name:, state: .Ambiguous, last: null, max_age: null) }
  let item = matches[0]
  return Report(name:, state: .Revoked, last: item.last, max_age: null) when item.revoked
  if age == null {
    if let cadence = item.cadence { return Report(name:, state: cadence.state, last: item.last, max_age: cadence.stale_after) }
  }
  let cutoff = now - (age ?? 120000)
  let reporting = if let stamp = item.last { stamp > cutoff and stamp <= now } else { false }
  Report(name:, state: if reporting { .Reporting } else { .Stale }, last: item.last, max_age: null)
}

pure seconds(ms: Int) -> Result[Str, Error] {
  let text = json.encode(ms.float() / 1000.0)?
  Ok(if text.ends_with(".0") { text[..text.byte_len() - 2] } else { text })
}

## List cadence warnings in roster order, including ambiguous names.
export pure warnings(names: List[Str], roster: Roster) -> Result[List[Warning], Error] {
  collect {
    for host in roster.hosts {
      continue when host.name not in names
      if let cadence = host.cadence {
        if let observed = cadence.observed {
          let ratio = observed.float() / cadence.sample.float()
          if ratio > 1.5 or ratio < 1.0 / 1.5 {
            let expected = seconds(cadence.sample)?
            let actual = (observed.float() / 1000.0).round()?
            yield Warning(.CadenceMismatch, f"{host.name} is registered to sample every {expected}s but samples about every {actual}s; make its agent configuration and its registration agree")
          }
        }
      }
    }
  }
}

## Render one check report without a header.
export proc render(reports: List[Report]) -> Result[Unit, Error] {
  let rows: List[List[Str]] = collect {
    for report in reports {
      let text = display.timestamp(report.last)?
      let adjusted = if text.starts_with("+") and text.split("-")[0].byte_len() == 6 { "+0" + text[1..] } else { text }
      yield [report.name, state_text(report.state), adjusted]
    }
  }
  if !rows.is_empty() { display.table(rows) }
}
