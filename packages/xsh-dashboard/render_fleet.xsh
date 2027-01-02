##! Render the hosts fleet list from API responses.
use charts
use format
use history_decode
use hostdata
use html
use metrics
use model
use render_common
use routes

const PAGE_SIZE = 10

pure cmp_str(left: Str, right: Str) -> Int {
  if left < right { -1 } else if left > right { 1 } else { 0 }
}

## Whether a host passes the status and text filters.
export pure host_matches(host: model.Host, params: List[routes.QueryParam]) -> Bool {
  let status_value = routes.param(params, "status") ?? ""
  let selected = [part for part in status_value.split(",") if part != ""]
  let label = format.host_status_label(host, host.lastReceivedAtMs)
  if !selected.is_empty() and label not in selected { return false }
  let query = (routes.param(params, "q") ?? "").trim().lower()
  if query != "" {
    if host.name.lower().find(query) == null and host.hostId.find(query) == null { return false }
  }
  true
}

type PlacedHosts = {rows: List[model.Host], guests: Map[List[model.Host]], away: List[model.Host]}

pure place_hosts(hosts: List[model.Host]) -> PlacedHosts {
  var online: List[model.Host] = []
  for host in hosts {
    if format.host_status_label(host, host.lastReceivedAtMs) == "online" { online += [host] }
  }
  var listed: List[Str] = [host.hostId for host in online]
  var rows: List[model.Host] = []
  var guests: Map[List[model.Host]] = {}
  var away: List[model.Host] = []
  for host in hosts {
    let label = format.host_status_label(host, host.lastReceivedAtMs)
    if label != "online" { away += [host]; continue }
    if let parent = host.guestOf {
      if parent in listed {
        if parent in guests {
          var current = guests.get(parent) ?? []
          current += [host]
          guests[parent] = current
        } else { guests[parent] = [host] }
        continue
      }
    }
    rows += [host]
  }
  PlacedHosts(rows:, guests:, away:)
}

pure sort_key(params: List[routes.QueryParam]) -> Str {
  let value = routes.param(params, "sort") ?? "size"
  if value in ["size", "name", "cpu", "gpu", "memory", "load", "diskSpace", "diskIO", "network"] { return value }
  "size"
}

pure sort_direction(params: List[routes.QueryParam]) -> Int {
  if (routes.param(params, "dir") ?? "asc") == "desc" { -1 } else { 1 }
}

pure page_number(params: List[routes.QueryParam]) -> Int {
  let raw = routes.param(params, "page") ?? "1"
  let value = raw.parse_int() ?? 1
  if value < 1 { 1 } else { value }
}

## Host IDs whose histories and systems are needed for the current list view.
export pure needed_host_ids(hosts: List[model.Host], params: List[routes.QueryParam]) -> List[Str] {
  let matching = [host for host in hosts if host_matches(host, params)]
  let placed = place_hosts(matching)
  let key = sort_key(params)
  var ordered = placed.rows
  if key == "size" or key == "name" {
    let descending = key == "name" and sort_direction(params) < 0
    var sorted = ordered
    let n = sorted.len()
    for i in range(n) {
      for j in range(0, n - i - 1) {
        let order = cmp_str(sorted[j].name, sorted[j + 1].name)
        if (order > 0 and !descending) or (order < 0 and descending) {
          let temp = sorted[j]
          sorted[j] = sorted[j + 1]
          sorted[j + 1] = temp
        }
      }
    }
    ordered = sorted
  }
  var ids: List[Str] = []
  if key not in ["size", "name"] {
    for host in ordered { ids += [host.hostId] }
    return ids
  }
  let pages = if ordered.is_empty() { 1 } else { (ordered.len() + PAGE_SIZE - 1) / PAGE_SIZE }
  let current = if page_number(params) > pages { pages } else { page_number(params) }
  let start = (current - 1) * PAGE_SIZE
  let end = if start + PAGE_SIZE > ordered.len() { ordered.len() } else { start + PAGE_SIZE }
  for i in range(start, end) { ids += [ordered[i].hostId] }
  ids
}

pure compare_host(left: model.Host, right: model.Host, machines: Map[hostdata.Machine], key: Str, direction: Int) -> Int {
  let by_name = cmp_str(left.name, right.name)
  if key == "size" { return by_name }
  if key == "name" { return by_name * direction }
  var left_value: Float? = null
  var right_value: Float? = null
  if left.hostId in machines { left_value = hostdata.headline(machines.get(left.hostId)?, key) }
  if right.hostId in machines { right_value = hostdata.headline(machines.get(right.hostId)?, key) }
  if left_value == null or right_value == null {
    if left_value == null and right_value == null { return by_name }
    if left_value == null { return 1 }
    return -1
  }
  let lv = left_value ?? 0.0
  let rv = right_value ?? 0.0
  if lv < rv { return -1 * direction }
  if lv > rv { return 1 * direction }
  by_name
}

pure sort_hosts(rows: List[model.Host], machines: Map[hostdata.Machine], params: List[routes.QueryParam]) -> List[model.Host] {
  let key = sort_key(params)
  let direction = sort_direction(params)
  var out = rows
  let n = out.len()
  for i in range(n) {
    for j in range(0, n - i - 1) {
      if compare_host(out[j], out[j + 1], machines, key, direction) > 0 {
        let temp = out[j]
        out[j] = out[j + 1]
        out[j + 1] = temp
      }
    }
  }
  out
}

pure total_of(values: List[Float?]) -> Float? {
  var total: Float? = null
  for value in values {
    if let found = value { total = (total ?? 0.0) + found }
  }
  total
}

pure share_of(part: Float?, whole: Float?) -> Float? {
  if part == null or whole == null or (whole ?? 0.0) == 0.0 { return null }
  (part ?? 0.0) / (whole ?? 1.0) * 100.0
}

pure trend_spec(label: Str, machine: hostdata.Machine, track: metrics.Track, high: Float, mirror_track: metrics.Track?, mirror_high: Float?, limits: format.Limits?) -> charts.SparkSpec {
  var tracks: List[charts.SparkTrack] = [charts.SparkTrack(values: track.values, class: "", mirror: false)]
  var low = 0.0
  if let other = mirror_track {
    tracks += [charts.SparkTrack(values: other.values, class: "viz-aqua", mirror: true)]
    low = -1.0 * (mirror_high ?? high)
  }
  let window = if machine.toMs > machine.fromMs { metrics.Zoom(fromMs: machine.fromMs, toMs: machine.toMs) } else { null }
  charts.SparkSpec(label:, tracks:, times: track.times, window:, zero_based: false, low: low, high: high, limits:, health: null, extra_class: "")
}

pure trend_html(label: Str, machine: hostdata.Machine, track: metrics.Track, high: Float, capacity: Float?, mirror_track: metrics.Track?, mirror_high: Float?, limits: format.Limits?, compact: Bool) -> Str {
  let spec = trend_spec(f"{machine.name} {label}", machine, track, high, mirror_track, mirror_high, limits)
  let spark = charts.render_sparkline(spec)
  let class_name = if compact { "trend-plot trend-plot-compact" } else { "trend-plot" }
  var well = ""
  if let cap = capacity {
    if high > 0.0 {
      let pct = cap / high * 100.0
      let clamped = if pct < 0.0 { 0.0 } else if pct > 100.0 { 100.0 } else { pct }
      well = f"<svg class=\"trend-well\" viewBox=\"0 0 100 1\" preserveAspectRatio=\"none\" aria-hidden=\"true\"><rect x=\"0\" y=\"0\" width=\"{clamped.format(precision: 2)}\" height=\"1\"></rect></svg>"
    }
  }
  f"<span class=\"{class_name}\">{well}{spark}</span>"
}

pure meter_html(value: Float?, warn: Float, bad: Float) -> Str {
  let limits = format.Limits(elevated: warn, critical: bad, direction: "above")
  let health = format.health_of(value, limits)
  let tone = if health == "critical" { " tone-bad" } else if health == "elevated" { " tone-warn" } else { "" }
  let pct = if value == null { 0.0 } else { let raw = value ?? 0.0; if raw < 0.0 { 0.0 } else if raw > 100.0 { 100.0 } else { raw } }
  f"<svg class=\"meter\" height=\"6\" viewBox=\"0 0 100 6\" preserveAspectRatio=\"none\" aria-hidden=\"true\"><rect class=\"meter-track\" x=\"0\" y=\"0\" width=\"100\" height=\"6\" rx=\"3\"></rect><rect class=\"meter-fill{tone}\" x=\"0\" y=\"0\" width=\"{pct.format(precision: 2)}\" height=\"6\" rx=\"3\"></rect></svg>"
}

pure processor_name(model_name: Str?) -> Str? {
  guard let name = model_name else { return null }
  var out = rx" \d+-Core Processor".replace(name, with: "")
  out = out.replace("(R)", with: "").replace("(TM)", with: "")
  out = rx" CPU @.*".replace(out, with: "")
  out
}

pure host_href(params: List[routes.QueryParam], host_id: Str) -> Str {
  routes.build_url("/host/" + host_id, routes.time_params(params))
}

pure host_row_html(host: model.Host, machine: hostdata.Machine?, system: model.HostSystem?, system_error: Bool, scale: hostdata.FleetScale, params: List[routes.QueryParam], guest: Bool, guests: List[model.Host], machine_error: Str?) -> Str {
  let href = host_href(params, host.hostId)
  let note = if guest { "guest, already counted" } else if system != null { processor_name(system.cpuModel) } else { null }
  var marker_logo = ""
  if system != null { marker_logo = render_common.os_logo(system.os, 14, true, false) }
  let marker_icon = if marker_logo == "" { f"<span class=\"host-mark-empty\">{render_common.icon("host", 13)}</span>" } else { marker_logo }
  let status_dot = render_common.status_dot("ok", "online")
  let marker = f"<span class=\"host-mark\">{marker_icon}{status_dot}</span>"
  let note_html = if note != null {
    f"<span class=\"entity-id entity-note\" title=\"{html.escape(host.hostId)}\">{html.escape(note ?? "")}</span>"
  } else {
    f"<span class=\"entity-id\" title=\"{html.escape(host.hostId)}\">{html.escape(host.hostId)}</span>"
  }
  let row_class = if guest { " class=\"trend-guest\"" } else { "" }
  let guest_html = if guests.is_empty() { "" } else {
    let labels = [guest_host.name for guest_host in guests]
    f"<div class=\"trend-guests\">Guests: {html.escape(labels.join(", "))}</div>"
  }
  let name_cell = f"<td><div class=\"entity-cell\"><span class=\"guest-wrap\">{marker}</span><div><a class=\"entity-name\" href=\"{html.escape(href)}\">{html.escape(host.name)}</a>{note_html}</div></div>{guest_html}</td>"
  var cells: List[Str] = [name_cell]
  if machine == null {
    let message = machine_error ?? "Metrics could not be loaded."
    cells += [f"<td colspan=\"6\"><span class=\"trend-none\">{html.escape(message)}</span></td>"]
  } else {
    let own = machine ?? hostdata.machine(host, history_decode.Bundle(hostId: host.hostId, histories: {}, volume: null))
    let cores = own.cores ?? 0.0
    let cpu_limits = if own.cores != null { format.Limits(elevated: 70.0 / 100.0 * cores, critical: 90.0 / 100.0 * cores, direction: "above") } else { null }
    let cpu_trend = trend_html("CPU", own, own.cpu.track, scale.cores, own.cores, null, null, cpu_limits, false)
    let load_trend = trend_html("load", own, own.load.track, scale.load, own.cores, null, null, format.load_limits(own.cores), true)
    cells += [f"<td>{cpu_trend}<div class=\"trend-read\"><b>{html.escape(format.count(own.cpu.now))}</b><span class=\"cell-note\">of {html.escape(format.count(own.cores))} cores</span><span class=\"trend-end\">{html.escape(format.percent(own.cpuPercent))}</span></div><div class=\"trend-minor\"><span class=\"cell-note\">Load</span><b>{html.escape(format.count(own.load.now))}</b>{load_trend}</div></td>"]
    let gpu_reported = own.gpuPercent.track.values |> any { |value| value != null }
    if !gpu_reported {
      cells += ["<td><span class=\"trend-none\">Not reported</span></td>"]
    } else {
      let gpu_trend = trend_html("GPU", own, own.gpuPercent.track, 100.0, 100.0, null, null, null, false)
      cells += [f"<td>{gpu_trend}<div class=\"trend-read\"><b>{html.escape(format.percent(own.gpuPercent.now))}</b><span class=\"cell-note\">busy</span></div></td>"]
    }
    let memory_pct = if own.memoryBytes != null and own.memory.now != null and (own.memoryBytes ?? 0.0) > 0.0 { (own.memory.now ?? 0.0) / (own.memoryBytes ?? 1.0) * 100.0 } else { null }
    let memory_trend = trend_html("memory", own, own.memory.track, scale.memory, own.memoryBytes, null, null, format.memory_used_limits(own.memoryBytes), false)
    cells += [f"<td>{memory_trend}<div class=\"trend-read\"><b>{html.escape(format.bytes_text(own.memory.now))}</b><span class=\"cell-note\">of {html.escape(format.bytes_text(own.memoryBytes))}</span><span class=\"trend-end\">{html.escape(format.percent(memory_pct))}</span></div></td>"]
    let disk_trend = trend_html("disk traffic", own, own.read.track, scale.read, null, own.write.track, scale.write, null, false)
    cells += [f"<td>{disk_trend}<div class=\"trend-read\"><b>{html.escape(format.rate(own.read.now))}</b><span class=\"cell-note\">/ {html.escape(format.rate(own.write.now))}</span></div></td>"]
    let net_trend = trend_html("network traffic", own, own.received.track, scale.received, null, own.sent.track, scale.sent, null, false)
    cells += [f"<td>{net_trend}<div class=\"trend-read\"><b>{html.escape(format.rate(own.received.now))}</b><span class=\"cell-note\">/ {html.escape(format.rate(own.sent.now))}</span></div></td>"]
    if own.diskTotal == null or own.diskUsed == null {
      cells += ["<td><span class=\"trend-none\">Not reported</span></td>"]
    } else {
      let total = own.diskTotal ?? 0.0
      let used = own.diskUsed ?? 0.0
      let used_pct = if total > 0.0 { used / total * 100.0 } else { 0.0 }
      let free = if total - used > 0.0 { total - used } else { 0.0 }
      let meter = meter_html(used_pct, 80.0, 90.0)
      let fullest = if own.fullestMount != null and own.fullestPercent != null and (own.fullestPercent ?? 0.0) >= 80.0 {
        let tone = if (own.fullestPercent ?? 0.0) >= 90.0 { "text-critical" } else { "text-elevated" }
        f"<span class=\"trend-line cell-note {tone}\">{html.escape(own.fullestMount ?? "")} {html.escape(format.percent(own.fullestPercent))} full</span>"
      } else { "" }
      cells += [f"<td><span class=\"trend-track\">{meter}</span><div class=\"trend-read\"><b>{html.escape(format.bytes_text(free))}</b><span class=\"cell-note\">free of {html.escape(format.bytes_text(total))}</span></div>{fullest}</td>"]
    }
  }
  f"<tr{row_class}>{cells.join("")}</tr>"
}

pure sort_pill_href(params: List[routes.QueryParam], key: Str, direction: Int) -> Str {
  let current_key = sort_key(params)
  let current_dir = sort_direction(params)
  var next_dir = 1
  if current_key == key { next_dir = if current_dir == 1 { -1 } else { 1 } } else { next_dir = 1 }
  var out = routes.set_param(params, "sort", if key == "size" { null } else { key })
  out = routes.set_param(out, "dir", if next_dir == 1 { null } else { "desc" })
  out = routes.set_param(out, "page", null)
  routes.build_url("/", out)
}

pure sort_header_link(params: List[routes.QueryParam], label: Str, key: Str) -> Str {
  let current_key = sort_key(params)
  let current_dir = sort_direction(params)
  let href = sort_pill_href(params, key, current_dir)
  let active = if current_key == key { "true" } else { "false" }
  let arrow = if current_key == key and current_dir < 0 { "▼" } else if current_key == key { "▲" } else { "" }
  f"<a class=\"sort-button\" href=\"{html.escape(href)}\" aria-pressed=\"{active}\">{html.escape(label)}{arrow}</a>"
}

pure paired_header(params: List[routes.QueryParam], label1: Str, key1: Str, label2: Str, key2: Str) -> Str {
  let current_key = sort_key(params)
  let direction = if sort_direction(params) < 0 { "descending" } else { "ascending" }
  let sort_attr = if current_key == key1 or current_key == key2 { f" aria-sort=\"{direction}\"" } else { "" }
  let first = sort_header_link(params, label1, key1)
  let second = sort_header_link(params, label2, key2)
  f"<th scope=\"col\"{sort_attr}><span class=\"sort-pair\">{first}{second}</span></th>"
}

pure sort_header_cell(params: List[routes.QueryParam], label: Str, key: Str) -> Str {
  let current_key = sort_key(params)
  let direction = if sort_direction(params) < 0 { "descending" } else { "ascending" }
  let sort_attr = if current_key == key { f" aria-sort=\"{direction}\"" } else { "" }
  f"<th scope=\"col\"{sort_attr}>{sort_header_link(params, label, key)}</th>"
}

pure selected_statuses(params: List[routes.QueryParam]) -> List[Str] {
  let status_value = routes.param(params, "status") ?? ""
  [part for part in status_value.split(",") if part in ["online", "stale", "offline", "unknown", "no samples", "revoked"]]
}

pure clear_filters_href(params: List[routes.QueryParam]) -> Str {
  var out = routes.drop_params(params, ["status", "q", "page"])
  routes.build_url("/", out)
}

pure status_chips_html(hosts: List[model.Host], params: List[routes.QueryParam]) -> Str {
  let selected = selected_statuses(params)
  let labels = ["online", "stale", "offline", "unknown", "no samples", "revoked"]
  var chips: List[Str] = []
  for label in labels {
    let count = [host for host in hosts if format.host_status_label(host, host.lastReceivedAtMs) == label].len()
    let shown = count > 0 or label == "online" or label == "revoked" or label in selected
    if !shown { continue }
    let tone = format.host_status_tone(label)
    let pressed = if label in selected { "true" } else { "false" }
    var next = selected
    var next_status: Str? = null
    if label in next {
      next = [item for item in next if item != label]
    } else { next += [label] }
    if !next.is_empty() { next_status = next.join(",") }
    var target = routes.set_param(params, "status", next_status)
    target = routes.set_param(target, "page", null)
    let href = routes.build_url("/", target)
    chips += [f"<a class=\"chip\" href=\"{html.escape(href)}\" aria-pressed=\"{pressed}\"><span class=\"status-dot tone-{tone}\" aria-hidden=\"true\"></span>{html.escape(label)}<span class=\"chip-count\">{count}</span></a>"]
  }
  f"<div class=\"chips\" role=\"group\" aria-label=\"Filter by status\">{chips.join("")}</div>"
}

pure page_link(params: List[routes.QueryParam], page: Int) -> Str {
  let target = routes.set_param(params, "page", if page <= 1 { null } else { f"{page}" })
  routes.build_url("/", target)
}

pure fleet_summary_html(machines: List[hostdata.Machine], all_machines: List[hostdata.Machine]) -> Str {
  let working = all_machines
  let cores = total_of([entry.cores for entry in working])
  let memory = total_of([entry.memoryBytes for entry in working])
  let cpu_used = total_of([entry.cpu.now for entry in working])
  let memory_used = total_of([entry.memory.now for entry in working])
  let disk_total = total_of([entry.diskTotal for entry in working])
  let disk_used = total_of([entry.diskUsed for entry in working])
  let disk_traffic = total_of([total_of([entry.read.now, entry.write.now]) for entry in working])
  let network = total_of([total_of([entry.received.now, entry.sent.now]) for entry in working])
  var step = 15000
  for entry in working { if entry.stepMs > step { step = entry.stepMs } }
  let cpu_track = hostdata.fleet_track([entry.cpu.track for entry in working], step)
  let memory_track = hostdata.fleet_track([entry.memory.track for entry in working], step)
  var disk_tracks: List[metrics.Track] = []
  for entry in working { disk_tracks += [entry.read.track, entry.write.track] }
  let disk_track = hostdata.fleet_track(disk_tracks, step)
  var net_tracks: List[metrics.Track] = []
  for entry in working { net_tracks += [entry.received.track, entry.sent.track] }
  let net_track = hostdata.fleet_track(net_tracks, step)
  let cpu_pct = share_of(cpu_used, cores)
  let mem_pct = share_of(memory_used, memory)
  let disk_pct = share_of(disk_used, disk_total)
  var cells: List[render_common.SummaryCell] = []
  cells += [render_common.SummaryCell(label: "CPU", value: f"{format.count(cpu_used)} of {format.count(cores)} cores", detail: most_on(working, "cpu"), health: format.health_of(cpu_pct, format.LIMITS_CPU), trend: chart_spark("All hosts, CPU", cpu_track, cores ?? 1.0), href: null)]
  cells += [render_common.SummaryCell(label: "Memory", value: format.bytes_text(memory_used), detail: f"of {format.bytes_text(memory)}", health: format.health_of(mem_pct, format.LIMITS_MEMORY), trend: chart_spark("All hosts, memory", memory_track, memory ?? 1.0), href: null)]
  let free_disk = if disk_total != null and disk_used != null { (disk_total ?? 0.0) - (disk_used ?? 0.0) } else { null }
  cells += [render_common.SummaryCell(label: "Disk space", value: format.bytes_text(free_disk), detail: f"free of {format.bytes_text(disk_total)}, {format.percent(disk_pct)} used", health: format.health_of(disk_pct, format.LIMITS_FILESYSTEM), trend: "", href: null)]
  cells += [render_common.SummaryCell(label: "Disk traffic", value: format.rate(disk_traffic), detail: most_on(working, "diskTraffic"), health: null, trend: chart_spark("All hosts, disk traffic", disk_track, 0.0), href: null)]
  cells += [render_common.SummaryCell(label: "Network", value: format.rate(network), detail: most_on(working, "network"), health: null, trend: chart_spark("All hosts, network traffic", net_track, 0.0), href: null)]
  render_common.summary_strip("All hosts", cells)
}

pure chart_spark(label: Str, track: metrics.Track, high: Float) -> Str {
  if track.times.is_empty() { return "" }
  let spec = charts.SparkSpec(label:, tracks: [charts.SparkTrack(values: track.values, class: "", mirror: false)], times: track.times, window: null, zero_based: true, low: if high > 0.0 { 0.0 } else { null }, high: if high > 0.0 { high } else { null }, limits: null, health: null, extra_class: "")
  charts.render_sparkline(spec)
}

pure metric_of(entry: hostdata.Machine, kind: Str) -> Float? {
  match kind {
    "cpu" => entry.cpu.now
    "diskTraffic" => total_of([entry.read.now, entry.write.now])
    "network" => total_of([entry.received.now, entry.sent.now])
    else => null
  }
}

pure most_on(machines: List[hostdata.Machine], kind: Str) -> Str {
  var best_name: Str? = null
  var best_value: Float? = null
  for entry in machines {
    if let value = metric_of(entry, kind) {
      if best_value == null or value > (best_value ?? value) {
        best_value = value
        best_name = entry.name
      }
    }
  }
  if best_name == null { "" } else { "most on " + (best_name ?? "") }
}

## Render the hosts list page.
export pure render_fleet(target: Str, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse]) -> Result[model.Page, Error] {
  let hosts_response = model.lookup(responses, "/api/v1/hosts")?
  let hosts_result = model.read_hosts(hosts_response)
  if hosts_result is Err(_) {
    let message = match hosts_result { Err(e) => e.message, Ok(_) => "" }
    let body = [render_common.page_header("Hosts", "", "", ""), render_common.error_state("Telemetry could not be loaded", message)]
    return Ok(render_common.html_page(200, render_common.page_shell("Hosts", "hosts", target, body, now_ms)))
  }
  let hosts = match hosts_result { Ok(found) => found, Err(_) => [] }
  let needed = needed_host_ids(hosts, params)
  var machines: Map[hostdata.Machine] = {}
  var systems: Map[model.HostSystem] = {}
  var history_errors: Map[Str] = {}
  var system_errors: Map[Bool] = {}
  let history_tail = routes.history_query(params)
  for host_id in needed {
    let history_target = f"/api/v1/hosts/{host_id}/history?{history_tail}&kinds=summary,disks,nets,filesystems"
    let history_response = model.lookup(responses, history_target)
    match history_response {
      Ok(response) => {
        match model.read_history_bundle(response) {
          Ok(bundle) => {
            let host = find_host(hosts, host_id)
            if host != null {
              machines[host_id] = hostdata.machine(host ?? model.Host(hostId: host_id, name: host_id, createdAtMs: 0, revoked: false, lastReceivedAtMs: null, online: false, freshness: null, retiredAtMs: null, retiredReason: null, guestOf: null), bundle)
            }
          }
          Err(failure) => { history_errors[host_id] = failure.message }
        }
      }
      Err(failure) => { history_errors[host_id] = failure.message }
    }
    let system_target = f"/api/v1/hosts/{host_id}/system"
    match model.lookup(responses, system_target) {
      Ok(response) => {
        match model.read_system(response) {
          Ok(found) => { if found != null { systems[host_id] = found ?? model.HostSystem(reportedAtMs: 0, agent: "", hostname: "", os: null, kernel: "", arch: "", cpuModel: null, cpuThreads: 0, cpuCores: null, cpuSockets: null, cpuMaxMhz: null) } }
          Err(failure) => { system_errors[host_id] = true }
        }
      }
      Err(_) => { system_errors[host_id] = true }
    }
  }
  let matching = [host for host in hosts if host_matches(host, params)]
  let placed = place_hosts(matching)
  let sorted = sort_hosts(placed.rows, machines, params)
  let pages = if sorted.is_empty() { 1 } else { (sorted.len() + PAGE_SIZE - 1) / PAGE_SIZE }
  let requested_page = page_number(params)
  let current_page = if requested_page > pages { pages } else { requested_page }
  let start = (current_page - 1) * PAGE_SIZE
  let end = if start + PAGE_SIZE > sorted.len() { sorted.len() } else { start + PAGE_SIZE }
  var page_hosts: List[model.Host] = []
  for i in range(start, end) { page_hosts += [sorted[i]] }
  var page_machines: List[hostdata.Machine] = []
  for host in page_hosts { if host.hostId in machines { page_machines += [machines.get(host.hostId)?] } }
  let all_machines: List[hostdata.Machine] = [machines.get(host.hostId)? for host in sorted if host.hostId in machines]
  let scale = hostdata.fleet_scale(if all_machines.is_empty() { page_machines } else { all_machines })
  var content: List[Str] = []
  content += [render_common.page_header("Hosts", "", "", "")]
  var error_messages: List[Str] = []
  for key in history_errors.keys() { error_messages += [history_errors.get(key)?] }
  if !error_messages.is_empty() {
    content += [render_common.notice("warn", "Could not load fleet metrics: " + (error_messages |> unique-by .).join(" "))]
  }
  if !system_errors.keys().is_empty() {
    content += [render_common.notice("warn", "Some host system details could not be loaded.")]
  }
  let filtered = (routes.param(params, "q") ?? "").trim() != "" or !selected_statuses(params).is_empty()
  if pages == 1 and !filtered and !page_machines.is_empty() {
    content += [fleet_summary_html(page_machines, page_machines)]
  }
  var widget_parts: List[Str] = []
  if hosts.len() > PAGE_SIZE or filtered {
    widget_parts += [f"<div class=\"table-toolbar\">{status_chips_html(hosts, params)}<span class=\"cell-note\">Every column shares one scale. Shading is each host's capacity.</span></div>"]
  }
  if sorted.is_empty() {
    if placed.away.is_empty() {
      let all_empty = hosts.is_empty()
      let action = if all_empty { "" } else { f"<a class=\"btn\" href=\"{html.escape(clear_filters_href(params))}\">Clear filters</a>" }
      widget_parts += [render_common.empty_state(if all_empty { "No telemetry hosts are provisioned." } else { "No hosts match this view." }, if all_empty { "Provision a host through the admin API to start collecting counters." } else { "Clear the search or choose another status filter." }, action)]
    }
  } else {
    widget_parts += ["<div class=\"table-scroll trend-table fleet-trends\" role=\"region\" aria-label=\"Fleet hosts table\">"]
    widget_parts += ["<table class=\"data-table\" aria-label=\"Fleet hosts\"><thead><tr>"]
    widget_parts += [sort_header_cell(params, "Host", "name")]
    widget_parts += [paired_header(params, "CPU", "cpu", "Load", "load")]
    widget_parts += [sort_header_cell(params, "GPU", "gpu")]
    widget_parts += [sort_header_cell(params, "Memory", "memory")]
    widget_parts += [sort_header_cell(params, "Disk read / write", "diskIO")]
    widget_parts += [sort_header_cell(params, "Network in / out", "network")]
    widget_parts += [sort_header_cell(params, "Disk space", "diskSpace")]
    widget_parts += ["</tr></thead><tbody>"]
    for host in page_hosts {
      let guests = if host.hostId in placed.guests { placed.guests.get(host.hostId) ?? [] } else { [] }
      let machine_value = if host.hostId in machines { machines.get(host.hostId) ?? null } else { null }
      let system_value = if host.hostId in systems { systems.get(host.hostId) ?? null } else { null }
      let error_value = if host.hostId in history_errors { history_errors.get(host.hostId) ?? null } else { null }
      widget_parts += [host_row_html(host, machine_value, system_value, host.hostId in system_errors, scale, params, false, guests, error_value)]
      for guest in guests {
        let guest_machine = if guest.hostId in machines { machines.get(guest.hostId) ?? null } else { null }
        let guest_system = if guest.hostId in systems { systems.get(guest.hostId) ?? null } else { null }
        let guest_error = if guest.hostId in history_errors { history_errors.get(guest.hostId) ?? null } else { null }
        widget_parts += [host_row_html(guest, guest_machine, guest_system, guest.hostId in system_errors, scale, params, true, [], guest_error)]
      }
    }
    widget_parts += ["</tbody></table></div>"]
    if pages > 1 {
      let from = if sorted.is_empty() { 0 } else { start + 1 }
      let to = if end < start { 0 } else { end }
      var nav: List[Str] = []
      if current_page > 1 { nav += [f"<a class=\"btn btn-small\" href=\"{html.escape(page_link(params, current_page - 1))}\">Previous</a>"] }
      if current_page < pages { nav += [f"<a class=\"btn btn-small\" href=\"{html.escape(page_link(params, current_page + 1))}\">Next</a>"] }
      widget_parts += [f"<div class=\"pagination\"><span>Showing <strong>{from}–{to}</strong> of {sorted.len()}</span><span>Page {current_page} of {pages}</span><span class=\"pagination-actions\">{nav.join("")}</span></div>"]
    }
  }
  if !placed.away.is_empty() {
    var away_sorted = placed.away
    let n = away_sorted.len()
    for i in range(n) {
      for j in range(0, n - i - 1) {
        if cmp_str(away_sorted[j].name, away_sorted[j + 1].name) > 0 {
          let temp = away_sorted[j]
          away_sorted[j] = away_sorted[j + 1]
          away_sorted[j + 1] = temp
        }
      }
    }
    var links: List[Str] = []
    for host in away_sorted {
      let label = format.host_status_label(host, host.lastReceivedAtMs)
      let tone = format.host_status_tone(label)
      let age_note = if host.lastReceivedAtMs == null { "" } else { f", {format.age(host.lastReceivedAtMs, now_ms)}" }
      links += [f"<a href=\"{html.escape(host_href(params, host.hostId))}\"><span class=\"status-dot tone-{tone}\" aria-hidden=\"true\"></span>{html.escape(host.name)} <span class=\"cell-note\">{html.escape(label)}{html.escape(age_note)}</span></a>"]
    }
    widget_parts += [f"<div class=\"fleet-away\" role=\"group\" aria-label=\"Hosts not reporting\">Not reporting{links.join("")}</div>"]
  }
  content += [render_common.widget("", "Hosts", if hosts.len() > PAGE_SIZE or filtered { "" } else { "<span class=\"cell-note\">Every column shares one scale. Shading is each host's capacity.</span>" }, "flush", widget_parts.join(""))]
  Ok(render_common.html_page(200, render_common.page_shell("Hosts", "hosts", target, content, now_ms)))
}

pure find_host(hosts: List[model.Host], host_id: Str) -> model.Host? {
  for host in hosts {
    if host.hostId == host_id { return host }
  }
  null
}
