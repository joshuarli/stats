##! Decode and rank service resources from the local Stats proxy.
use display
use services

## A registered service and its assigned hosts.
export type Service = {name: Str, hostIds: List[Str], unit: Str?}
## A host identity from the host list.
export type Host = {hostId: Str, name: Str}
## A host list or resource response violated its input contract.
export error UsageError = HostList | HostIdentity | Resource | Series | Time | Level
type Point = {cpu: Float?, memory: Float?}
type Series = {name: Str, points: List[Point]}
## Resource series returned for one host.
export type Resources = {host_id: Str, services: List[Series]}
enum Listing { Measured, Unreadable }
type Entry = {name: Str, listing: Listing}
## The host's most recent cgroup report.
export type Report = {received: Float, stale_after: Int, retired: Int?, no_hierarchy: Bool, listed: List[Entry]}
## A host and its optional latest report.
export type HostReport = {host_id: Str, report: Report?}
enum Cgroup { Reported, NoHost, NoSample, Stale, NotApplicable, NotInWindow, Unavailable, InvalidUnit, NotListed }
type Reason = {state: Cgroup, detail: Str}
type Placement = {service: Str, reported: Bool, cpu: Float?, peak: Float?, memory: Float?, reason: Reason}
type Group = {host_id: Str?, name: Str, cpu: Float?, memory: Float?, services: List[Placement]}

pure number(value: Any) -> Result[Float?, Error] {
  guard value != null else { return Ok(null) }
  let n = if let Ok(integer) = value.require(Int) { integer.float() } else { value.require(Float)? }
  fail "invalid resource level" if n < 0.0 or n - n != 0.0
  Ok(n)
}

pure safe_time(value: Any) -> Result[Int, Error] {
  let n = number(value)?
  fail "invalid resource time" if n == null or n > 9007199254740991.0
  let integer = n.floor()?
  fail "invalid resource time" if integer.float() != n
  Ok(integer)
}

## Validate the host names used for placement.
export pure hosts(value: Any) -> Result[List[Host], Error] {
  guard let root = value.require(Map[Any]) else { return Err(UsageError.HostList("expected a hosts array")) }
  guard let raw_hosts = root.get("hosts") else { return Err(UsageError.HostList("expected a hosts array")) }
  guard let items = raw_hosts.require(List[Any]) else { return Err(UsageError.HostList("expected a hosts array")) }
  let result: List[Host] = collect {
    for raw in items {
      guard let host = raw.require(Host) else { return Err(UsageError.HostIdentity("invalid host identity")) }
      if !rx"^h_[0-9a-f]{32}$".matches(host.hostId) { return Err(UsageError.HostIdentity("invalid host identity")) }
      yield host
    }
  }
  Ok(result)
}

## Decode and validate a host's service resources.
export pure resources(value: Any) -> Result[Resources, Error] {
  guard let root = value.require(Map[Any]) else { return Err(UsageError.Resource("invalid service resources")) }
  guard let host_id = (root.get("hostId") ?? null).require(Str) else { return Err(UsageError.Resource("invalid service resources")) }
  guard let resolution = (root.get("resolution") ?? null).require(Str) else { return Err(UsageError.Resource("invalid service resources")) }
  if resolution not in ["1m", "1h"] { return Err(UsageError.Resource("invalid service resources")) }
  guard let raw_services = (root.get("services") ?? null).require(List[Any]) else { return Err(UsageError.Resource("invalid service resources")) }
  let result: List[Series] = collect {
    for raw in raw_services {
      guard let item = raw.require(Map[Any]) else { return Err(UsageError.Series("invalid service resource series")) }
      guard let name = (item.get("name") ?? null).require(Str) else { return Err(UsageError.Series("invalid service resource series")) }
      guard let raw_points = (item.get("points") ?? null).require(List[Any]) else { return Err(UsageError.Series("invalid service resource series")) }
      let points: List[Point] = collect {
        for raw_point in raw_points {
          guard let point = raw_point.require(Map[Any]) else { return Err(UsageError.Time("invalid resource time")) }
          if safe_time(point.get("atMs") ?? null) is Err(_) { return Err(UsageError.Time("invalid resource time")) }
          guard let cpu = number(point.get("cpuCores") ?? null) else { return Err(UsageError.Level("invalid resource level")) }
          guard let memory = number(point.get("memoryBytes") ?? null) else { return Err(UsageError.Level("invalid resource level")) }
          if number(point.get("ioBytesPerSec") ?? null) is Err(_) { return Err(UsageError.Level("invalid resource level")) }
          if "cpuCores" not in point or "memoryBytes" not in point or "ioBytesPerSec" not in point { return Err(UsageError.Level("invalid resource level")) }
          yield Point(cpu:, memory:)
        }
      }
      yield Series(name:, points:)
    }
  }
  for key in ["fromMs", "toMs", "stepMs"] { if safe_time(root.get(key) ?? null) is Err(_) { return Err(UsageError.Time("invalid resource time")) } }
  Ok(Resources(host_id:, services: result))
}

## Decode the host report used only for missing-cgroup explanations.
export pure report(value: Any) -> Result[Report, Error] {
  let root = value.require(Map[Any])?
  let received_value = root.get("receivedAtMs")?
  let received = if let Ok(integer) = received_value.require(Int) { integer.float() } else { received_value.require(Float)? }
  fail "invalid receipt" if received - received != 0.0
  let stale = root.get("staleAfterMs") ?? null
  let stale_after = if stale == null { 45000 } else { safe_time(stale)? }
  fail "invalid freshness" if stale_after == 0
  var retired: Int? = null
  if let Ok(retirement) = root.get("retired") {
    let record = retirement.require(Map[Any])?
    let at = record.get("atMs")?
    if at == null { retired = null } else if let Ok(integer) = at.require(Int) {
      fail "invalid retirement" if integer < -9007199254740991 or integer > 9007199254740991
      retired = integer
    } else {
      let decimal = at.require(Float)?
      fail "invalid retirement" if decimal.abs() > 9007199254740991.0
      let integer = decimal.floor()?
      fail "invalid retirement" if integer.float() != decimal
      retired = integer
    }
  }
  let sample = root.get("sample")?.require(Map[Any])?
  let listed: List[Entry] = collect {
    if let Ok(raw) = sample.get("services") {
      for service in raw.require(List[Any])? {
        let item = service.require(Map[Any])?
        let name = item.get("name")?.require(Str)?
        let unavailable = (item.get("unavailable") ?? null).require(Bool) ?? false
        yield Entry(name:, listing: if unavailable { .Unreadable } else { .Measured })
      }
    }
  }
  var no_hierarchy = false
  if let Ok(raw) = sample.get("unavailable") {
    for item in raw.require(List[Any])? { if (item.require(Str) ?? "") == "services" { no_hierarchy = true } }
  }
  Ok(Report(received:, stale_after:, retired:, no_hierarchy:, listed:))
}

pure valid_unit(unit: Str) -> Bool {
  guard rx"^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$".matches(unit) else { return false }
  return unit.byte_len() > 7 when unit.starts_with("openrc.")
  if unit.ends_with(".scope") { let stem = unit[..unit.byte_len() - 6]; return !stem.is_empty() and "@" not in stem }
  if unit.ends_with(".slice") { let stem = unit[..unit.byte_len() - 6]; return !stem.is_empty() and !stem.starts_with("-") and !stem.ends_with("-") and "--" not in stem and "@" not in stem }
  return false unless unit.ends_with(".service")
  let stem = unit[..unit.byte_len() - 8]
  return false when stem.is_empty()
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

proc reason(service: Service, reported: Bool, host_id: Str?, host_report: Report?, now: Int) -> Result[Reason, Error] {
  return Ok(Reason(.Reported, "cgroup usage reported in this window")) when reported
  if host_id == null { return Ok(Reason(.NoHost, "the service is not assigned to a host, so no agent reports its cgroup; assign a host and add it to that agent's services")) }
  if host_report == null { return Ok(Reason(.NoSample, "the host's newest sample could not be read, so the reason is unknown")) }
  if let retired = host_report.retired { return Ok(Reason(.Stale, f"the host was retired at {display.timestamp(retired)?}, so it reports nothing any more")) }
  let age = now.float() - host_report.received
  if age > host_report.stale_after.float() {
    let at = if host_report.received < 0.0 { host_report.received.ceil()? } else { host_report.received.floor()? }
    return Ok(Reason(.Stale, f"the host's newest sample is {age_text(age)?} old ({display.timestamp(at)?}), so the host is offline or not uploading and the reason is unknown"))
  }
  if host_report.no_hierarchy { return Ok(Reason(.NotApplicable, "the host agent has no cgroup v2 hierarchy to read, so no service has cgroup data on this host")) }
  var found: Listing? = null
  for entry in host_report.listed { if entry.name == service.name { found = entry.listing } }
  if let listing = found {
    if listing is .Measured { return Ok(Reason(.NotInWindow, "the host agent reads this service, but it reported no usage in this window")) }
    let suffix = if service.unit == null { "" } else { f" and matches {service.unit}" }
    return Ok(Reason(.Unavailable, f"the host agent lists {service.name} but its cgroup cannot be read; check that the unit exists on the host{suffix}"))
  }
  let names = [entry.name for entry in host_report.listed] |> unique-by . |> sort()
  if names.len() > 1 {
    for name in names { for byte in bytes.from_text(name) { fail "unsupported cgroup name ordering" if byte > 127 } }
  }
  let lists = if names.is_empty() { "the host agent lists no services" } else { "the host agent lists only " + names.join(", ") }
  if service.unit == null { return Ok(Reason(.NotListed, f"{lists}; register a unit and add {{\"name\":\"{service.name}\",\"unit\":UNIT}} to the agent's services")) }
  let unit = service.unit
  if !valid_unit(unit) { return Ok(Reason(.InvalidUnit, f"unit {unit} names no cgroup (use openrc.NAME, NAME.service, NAME.scope or NAME.slice); {lists}")) }
  Ok(Reason(.NotListed, f"{lists}; add {{\"name\":\"{service.name}\",\"unit\":\"{unit}\"}} to the agent's services"))
}

pure label(value: Cgroup) -> Str {
  match value { Reported => "reported", NoHost => "no host assigned", NoSample => "host sample unreadable", Stale => "host sample is stale", NotApplicable => "not applicable, host has no cgroups", NotInWindow => "no usage in this window", Unavailable => "listed but unreadable", InvalidUnit => "registered unit names no cgroup", NotListed => "not listed by the host agent" }
}

pure state(value: Cgroup) -> Str {
  match value { Reported => "reported", NoHost => "no_host", NoSample => "no_sample", Stale => "stale", NotApplicable => "not_applicable", NotInWindow => "not_in_window", Unavailable => "unavailable", InvalidUnit => "invalid_unit", NotListed => "not_listed" }
}

pure optional_json(value: Float?) -> Any {
  guard value != null else { return null }
  if value.abs() <= 9007199254740991.0 {
    if let Ok(integer) = value.floor() { return integer when integer.float() == value }
  }
  value
}

pure select(data_sets: List[Resources], host_id: Str?, name: Str) -> List[Point]? {
  var found: List[Point]? = null
  if host_id != null {
    for resource in data_sets { if resource.host_id == host_id { for series in resource.services { if series.name == name { found = series.points } } } }
  }
  found
}

proc place(service: Service, host_id: Str?, data_sets: List[Resources], reports: List[HostReport], now: Int) -> Result[Placement, Error] {
  let points = select(data_sets, host_id, service.name)
  var sum = 0.0
  var count = 0
  var peak: Float? = null
  var memory: Float? = null
  if points != null {
    for point in points {
      if let cpu = point.cpu { sum += cpu; count += 1; if peak == null or cpu > peak { peak = cpu } }
      if let value = point.memory { memory = value }
    }
  }
  var host_report: Report? = null
  for item in reports { if item.host_id == host_id { host_report = item.report } }
  let reported = points != null
  let why = reason(service, reported, host_id, host_report, now)?
  Ok(Placement(service: service.name, reported:, cpu: if count == 0 { null } else { sum / count.float() }, peak:, memory:, reason: why))
}

pure ranking(value: Float?) -> Float { value ?? -1.0 }

pure sortable(name: Str) -> Bool { rx"^[a-z0-9-]+$".matches(name) }

pure verify_placement_order(rows: List[Placement]) -> Result[Unit, Error] {
  guard rows.len() >= 2 else { return Ok(()) }
  let ordered = rows |> sort-by(desc: true) ranking(.cpu) |> collect()
  for i in range(ordered.len() - 1) {
    let left = ordered[i]
    let right = ordered[i + 1]
    if ranking(left.cpu) == ranking(right.cpu) and left.service != right.service {
      fail "unsupported service tie collation" unless sortable(left.service) and sortable(right.service)
    }
  }
  Ok(())
}

pure verify_group_order(groups: List[Group]) -> Result[Unit, Error] {
  if groups.len() >= 2 {
    let ordered = groups |> sort-by(desc: true) ranking(.cpu) |> collect()
    for i in range(ordered.len() - 1) {
      let left = ordered[i]
      let right = ordered[i + 1]
      if ranking(left.cpu) == ranking(right.cpu) and left.name != right.name {
        fail "unsupported host tie collation" unless sortable(left.name) and sortable(right.name)
      }
    }
  }
  for group in groups { verify_placement_order(group.services) }
  Ok(())
}

pure bytes_text(value: Float?) -> Result[Str, Error] {
  guard value != null else { return Ok("-") }
  let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
  var n = value
  var i = 0
  while n >= 1024.0 and i < 5 { n /= 1024.0; i += 1 }
  let integer = (n * 10.0).round()?
  let whole = f"{integer / 10}"
  var grouped = ""
  for index in range(whole.byte_len()) {
    if index > 0 and (whole.byte_len() - index) % 3 == 0 { grouped += "," }
    grouped += whole[index..index + 1]
  }
  let fraction = integer % 10
  let suffix = if fraction == 0 { "" } else { f".{fraction}" }
  Ok(f"{grouped}{suffix} {units[i]}")
}

pure core_text(value: Float?) -> Result[Str, Error] {
  guard value != null else { return Ok("-") }
  display.fixed(value, 2)
}

proc render(groups: List[Group], busiest: Float, span: Str, to_ms: Int) {
  if groups.is_empty() { print "no services configured"; return }
  print f"services by host over {span} ending {display.timestamp(to_ms)?}; cpu in cores, share of the busiest service"
  var rows = [["host", "service", "cpu", "peak", "share", "memory"]]
  for group in groups {
    let count = group.services.len()
    let noun = if count == 1 { "service" } else { "services" }
    rows += [[group.name, f"{count} {noun}", core_text(group.cpu)?, "", "", bytes_text(group.memory)?]]
    let placed = group.services |> sort-by .service |> sort-by(desc: true) ranking(.cpu) |> collect()
    for row in placed {
      if row.reported {
        let share = if busiest > 0.0 and row.cpu != null { f"{(row.cpu / busiest * 100.0).round()?}%" } else { "-" }
        rows += [["", row.service, core_text(row.cpu)?, core_text(row.peak)?, share, bytes_text(row.memory)?]]
      } else { rows += [["", row.service, "no cgroup: " + label(row.reason.state), "", "", ""]] }
    }
  }
  services.table(rows)
}

## Place services and build the machine-readable result.
export proc build(services: List[Service], hosts: List[Host], data_sets: List[Resources], reports: List[HostReport], span: Str, from_ms: Int, to_ms: Int, machine: Bool) -> Result[Map[Any], Error] {
  let ids = [id for service in services for id in service.hostIds] |> unique-by . |> sort()
  var groups: List[Group] = []
  var busiest = 0.0
  for id in ids {
    var name = id
    for host in hosts { if host.hostId == id { name = host.name } }
    let placed: List[Placement] = collect { for service in services { yield place(service, id, data_sets, reports, to_ms)? when id in service.hostIds } }
    for row in placed { if row.cpu != null and row.cpu > busiest { busiest = row.cpu } }
    let cpus = [row.cpu for row in placed if row.cpu != null]
    let memories = [row.memory for row in placed if row.memory != null]
    var cpu_sum = 0.0
    for value in cpus { if value != null { cpu_sum += value } }
    var memory_sum = 0.0
    for value in memories { if value != null { memory_sum += value } }
    groups += [Group(host_id: id, name:, cpu: if cpus.is_empty() { null } else { cpu_sum }, memory: if memories.is_empty() { null } else { memory_sum }, services: placed)]
  }
  let unplaced: List[Placement] = collect { for service in services { yield place(service, null, data_sets, reports, to_ms)? when service.hostIds.is_empty() } }
  verify_group_order(groups)
  verify_placement_order(unplaced)
  let ordered = groups |> sort-by .name |> sort-by(desc: true) ranking(.cpu) |> collect()
  if !unplaced.is_empty() { groups = [@ordered, Group(host_id: null, name: "No host assigned", cpu: null, memory: null, services: unplaced)] } else { groups = ordered }
  let host_rows: List[Map[Any]] = collect {
    for group in groups {
      let rows = group.services |> sort-by .service |> sort-by(desc: true) ranking(.cpu) |> collect()
      let output: List[Map[Any]] = collect {
        for row in rows {
          let share: Float? = if busiest > 0.0 and row.cpu != null { row.cpu / busiest } else { null }
          yield {service: row.service, reported: row.reported, cgroup: {state: state(row.reason.state), detail: row.reason.detail}, cpuMeanCores: optional_json(row.cpu), cpuPeakCores: optional_json(row.peak), memoryBytes: optional_json(row.memory), cpuShareOfBusiest: optional_json(share)}
        }
      }
      yield {hostId: group.host_id, name: group.name, cpuMeanCores: optional_json(group.cpu), memoryBytes: optional_json(group.memory), services: output}
    }
  }
  let payload: Map[Any] = {window: span, fromMs: from_ms, toMs: to_ms, hosts: host_rows}
  if !machine { render(groups, busiest, span, to_ms) }
  Ok(payload)
}
