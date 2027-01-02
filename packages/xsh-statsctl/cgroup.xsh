##! Host cgroup report decoding and the reference missing-cgroup explanations.
use display

## One service the host agent lists, measured or unreadable.
export type Entry = {name: Str, state: Str}
## The host's newest sample as it bears on cgroup service readings.
export type Report = {received: Float, stale_after: Int, retired: Int?, no_hierarchy: Bool, listed: List[Entry]}

pure finite_number(value: Any) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) { return Ok(integer.float()) }
  if let Ok(decimal) = value.require(Float) {
    fail "invalid latest host receivedAtMs" if decimal - decimal != 0.0
    return Ok(decimal)
  }
  fail "invalid latest host receivedAtMs"
}

## Validate the newest host sample used for cgroup explanations.
export pure decode_report(value: Any) -> Result[Report, Error] {
  guard let row = value.require(Map[Any]) else { fail "invalid latest host receivedAtMs" }
  guard "receivedAtMs" in row else { fail "invalid latest host receivedAtMs" }
  let received = finite_number(row.get("receivedAtMs")?)?
  let raw_stale = row.get("staleAfterMs") ?? null
  var stale_after = 45000
  if raw_stale != null {
    guard let parsed = raw_stale.require(Int) ?? null else { fail "invalid latest host staleAfterMs" }
    fail "invalid latest host staleAfterMs" if parsed <= 0 or parsed > 9007199254740991
    stale_after = parsed
  }
  var retired: Int? = null
  if "retired" in row {
    guard let retirement = row.get("retired")?.require(Map[Any]) else { fail "invalid latest host retirement" }
    let raw_at = retirement.get("atMs") ?? null
    if raw_at != null {
      guard let parsed = raw_at.require(Int) ?? null else { fail "invalid latest host retirement" }
      fail "invalid latest host retirement" if parsed < -9007199254740991 or parsed > 9007199254740991
      retired = parsed
    }
  }
  guard let sample = (row.get("sample") ?? null).require(Map[Any]) else { fail "invalid latest host sample" }
  var listed: List[Entry] = []
  if "services" in sample {
    guard let services = sample.get("services")?.require(List[Any]) else { fail "invalid latest host services" }
    for raw in services {
      guard let item = raw.require(Map[Any]) else { fail "invalid latest host service" }
      guard let name = (item.get("name") ?? null).require(Str) else { fail "invalid latest host service" }
      let unavailable = (item.get("unavailable") ?? null).require(Bool) ?? false
      listed = replace_entry(listed, Entry(name: name, state: if unavailable { "unavailable" } else { "measured" }))
    }
  }
  var no_hierarchy = false
  if "unavailable" in sample {
    guard let groups = sample.get("unavailable")?.require(List[Any]) else { fail "invalid latest host unavailable groups" }
    for group in groups {
      if (group.require(Str) ?? "") == "services" { no_hierarchy = true }
    }
  }
  Ok(Report(received: received, stale_after: stale_after, retired: retired, no_hierarchy: no_hierarchy, listed: listed))
}

pure replace_entry(entries: List[Entry], entry: Entry) -> List[Entry] {
  var found = false
  var result: List[Entry] = collect {
    for item in entries {
      if item.name == entry.name { found = true; yield entry } else { yield item }
    }
  }
  if !found { result += [entry] }
  result
}

## Whether a service manager unit names a cgroup the host agent can map.
export pure unit_names_cgroup(unit: Str) -> Bool {
  guard rx"^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$".matches(unit) else { return false }
  if unit.starts_with("openrc.") { return unit.byte_len() > 7 }
  if unit.ends_with(".scope") {
    let stem = unit[..unit.byte_len() - 6]
    return !stem.is_empty() and "@" not in stem
  }
  if unit.ends_with(".slice") {
    let stem = unit[..unit.byte_len() - 6]
    return !stem.is_empty() and !stem.starts_with("-") and !stem.ends_with("-") and "--" not in stem and "@" not in stem
  }
  if !unit.ends_with(".service") { return false }
  let stem = unit[..unit.byte_len() - 8]
  if stem.is_empty() { return false }
  let parts = stem.split("@")
  parts.len() == 1 or (parts.len() == 2 and !parts[0].is_empty())
}

pure age_text(ms: Float) -> Result[Str, Error] {
  let raw = (ms / 1000.0 + 0.5).floor()?
  let seconds = if raw < 0 { 0 } else { raw }
  return Ok(f"{seconds}s") when seconds < 120
  return Ok(f"{(seconds + 30) / 60}m") when seconds < 7200
  return Ok(f"{(seconds + 1800) / 3600}h") when seconds < 172800
  Ok(f"{(seconds + 43200) / 86400}d")
}

proc iso_from_ms(ms: Float) -> Result[Str, Error] {
  let value = if ms < 0.0 { ms.ceil()? } else { ms.floor()? }
  display.timestamp(value)
}

## Explain why a service has or lacks cgroup data on one host.
export proc status(service: Str, unit: Str?, reported: Bool?, host_present: Bool, report: Report?, now_ms: Int) -> Result[Map[Any], Error] {
  if reported == true { return Ok({state: "reported", detail: "cgroup usage reported in this window"}) }
  if !host_present { return Ok({state: "no_host", detail: "the service is not assigned to a host, so no agent reports its cgroup; assign a host and add it to that agent's services"}) }
  if reported == null { return Ok({state: "no_usage_read", detail: "the service's usage could not be read, so the reason is unknown"}) }
  guard let sample = report else { return Ok({state: "no_sample", detail: "the host's newest sample could not be read, so the reason is unknown"}) }
  if let retired = sample.retired {
    let at = display.timestamp(retired)?
    return Ok({state: "stale", detail: f"the host was retired at {at}, so it reports nothing any more"})
  }
  let age = now_ms.float() - sample.received
  if age > sample.stale_after.float() {
    let at = iso_from_ms(sample.received)?
    return Ok({state: "stale", detail: f"the host's newest sample is {age_text(age)?} old ({at}), so the host is offline or not uploading and the reason is unknown"})
  }
  if sample.no_hierarchy { return Ok({state: "not_applicable", detail: "the host agent has no cgroup v2 hierarchy to read, so no service has cgroup data on this host"}) }
  var found: Str? = null
  for entry in sample.listed { if entry.name == service { found = entry.state } }
  if let state = found {
    if state == "measured" { return Ok({state: "not_in_window", detail: "the host agent reads this service, but it reported no usage in this window"}) }
    let target = unit ?? ""
    let suffix = if unit == null { "" } else { f" and matches {target}" }
    return Ok({state: "unavailable", detail: f"the host agent lists {service} but its cgroup cannot be read; check that the unit exists on the host{suffix}"})
  }
  let names = [entry.name for entry in sample.listed] |> unique-by . |> sort()
  let lists = if names.is_empty() { "the host agent lists no services" } else { "the host agent lists only " + names.join(", ") }
  guard let unit_name = unit else {
    return Ok({state: "not_listed", detail: f"{lists}; register a unit and add {{\"name\":\"{service}\",\"unit\":UNIT}} to the agent's services"})
  }
  if !unit_names_cgroup(unit_name) {
    return Ok({state: "invalid_unit", detail: f"unit {unit_name} names no cgroup (use openrc.NAME, NAME.service, NAME.scope or NAME.slice); {lists}"})
  }
  Ok({state: "not_listed", detail: f"{lists}; add {{\"name\":\"{service}\",\"unit\":\"{unit_name}\"}} to the agent's services"})
}
