##! Render the host detail page from decoded history and service responses.
use charts
use format
use history_decode
use hostdata
use html
use metrics
use model
use render_common
use routes
use service_data

type MonitorCell = {id: Str, label: Str, anchor: Str, state: Str?, value: Float?, detail: Str, reported: Bool, format: charts.Format, limits: format.Limits?}
type MonitorSpec = {id: Str, label: Str, anchor: Str, limits: format.Limits?, tracks: List[metrics.Track], step_ms: Int, kind: charts.Format}
type ServiceResourceRow = {name: Str, points: List[model.ResourcePoint], cpu_now: Float?, cpu_mean: Float?, cpu_peak: Float?, memory_now: Float?, io_mean: Float?}
type RawSeries = charts.RawSeries
type NetDerived = {drops: List[Float?], errors: List[Float?], faults: List[Float?]}
type NetworkAnalysis = {derived: Map[NetDerived], total_rx: metrics.Track, total_tx: metrics.Track, total_rx_packets: metrics.Track, total_tx_packets: metrics.Track, drops_track: metrics.Track, errors_track: metrics.Track, fault_track: metrics.Track}

## History target URL for a host page.
export pure history_target(host_id: Str, params: List[routes.QueryParam]) -> Str {
  let tail = routes.history_query(params)
  f"/api/v1/hosts/{host_id}/history?{tail}&kinds=summary,disks,nets,filesystems,block&volume=1"
}

## System target URL for a host page.
export pure system_target(host_id: Str) -> Str {
  f"/api/v1/hosts/{host_id}/system"
}

## Host cgroup service resources target URL.
export pure resources_target(host_id: Str, params: List[routes.QueryParam], now_ms: Int) -> Str {
  let range = routes.range_of(params)
  let zoom = routes.zoom_of(params)
  let bounds = routes.window_bounds(range, zoom, now_ms)
  f"/api/v1/hosts/{host_id}/services?fromMs={bounds.fromMs}&toMs={bounds.toMs}"
}

pure psi_window(params: List[routes.QueryParam]) -> Str {
  let value = routes.param(params, "psi") ?? "300"
  if value in ["10", "60", "300"] { value } else { "300" }
}

pure psi_label(window: Str) -> Str {
  match window {
    "10" => "10 s"
    "60" => "1 min"
    else => "5 min"
  }
}

pure psi_field(group: Str, kind: Str, window: Str) -> Str {
  f"psi.{group}.{kind}{window}"
}

pure track(times: List[Int], values: List[Float?]) -> metrics.Track {
  metrics.Track(times:, values:)
}

pure raw(label: Str, color: Str, values: metrics.Track, scored: Bool = true, dashed: Bool = false, mirror: Bool = false, join_gaps: Bool = false) -> charts.RawSeries {
  charts.RawSeries(label:, color:, track: values, scored:, dashed:, mirror:, join_gaps:)
}

pure chart_html(label: Str, series: List[charts.RawSeries], step_ms: Int, kind: charts.Format, limits: format.Limits?, min: Float?, max: Float?, area: Bool, time_axis: Bool, show_stats: Bool, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  let spec = charts.build_chart(label, label, series, step_ms, kind, limits, min, max, area, time_axis, show_stats, events, zoom, frame_from, frame_to, min_zoom)
  charts.render_chart(spec)
}

pure panel_label(text: Str) -> Str {
  f"<p class=\"panel-label\">{html.escape(text)}</p>"
}

pure range_peak_text(low: Float?, high: Float?, kind: charts.Format) -> Str {
  if low == null or high == null { return "unavailable" }
  let low_value = low ?? 0.0
  let high_value = high ?? 0.0
  if low_value == high_value { return "steady" }
  "peak " + charts.format_value(kind, high_value)
}

pure pressure_panel(label: Str, group: Str, window: Str, summary: history_decode.History, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int, current_range: Str) -> Str {
  let table = summary.table
  let some_field = psi_field(group, "some", window)
  let full_field = psi_field(group, "full", window)
  let some_track = track(table.times, metrics.cells(table, some_field))
  let full_track = track(table.times, metrics.cells(table, full_field))
  let series = [raw("some", "ramp-3", some_track), raw("full", "ramp-5", full_track, scored: false)]
  let chart = chart_html(label, series, summary.stepMs, .Percent, format.LIMITS_PRESSURE, 0.0, null, true, true, false, events, zoom, frame_from, frame_to, min_zoom)
  let bounds = metrics.window_indexes(table.times, zoom)
  let stats = metrics.window_mean(metrics.cells(table, some_field), metrics.cells(table, "coverageMs"), bounds.first, bounds.last)
  let span = if zoom != null { format.duration_short((zoom ?? metrics.Zoom(fromMs: 0, toMs: 0)).toMs - (zoom ?? metrics.Zoom(fromMs: 0, toMs: 0)).fromMs) } else { current_range }
  let stat_text = if let found = stats { f"{span} mean {format.percent(found.mean)} · peak {format.percent(found.peak)}" } else { "No pressure data in this window." }
  panel_label(f"{label}, {psi_label(window)} average") + chart + f"<p class=\"pressure-summary\">{html.escape(stat_text)}</p>"
}

pure gauge_html(value: Float?, limits: format.Limits, health: Str?, kind: charts.Format) -> Str {
  let top = limits.critical * 1.25
  let share = if top <= 0.0 { 0.0 } else { let scaled = (value ?? 0.0) / top * 100.0; if scaled < 0.0 { 0.0 } else if scaled > 100.0 { 100.0 } else { scaled } }
  let elev_x = if top <= 0.0 { 0.0 } else { limits.elevated / top * 100.0 }
  let crit_x = if top <= 0.0 { 0.0 } else { limits.critical / top * 100.0 }
  let elev_w = if crit_x > elev_x { crit_x - elev_x } else { 0.0 }
  let mark_class = if health == "elevated" or health == "critical" { " health-" + (health ?? "") } else { "" }
  let title = f"elevated at {charts.format_value(kind, limits.elevated)} · critical at {charts.format_value(kind, limits.critical)}"
  f"<svg class=\"gauge\" viewBox=\"0 0 100 6\" preserveAspectRatio=\"none\" aria-hidden=\"true\"><title>{html.escape(title)}</title><rect class=\"gauge-zone\" x=\"0\" y=\"0\" width=\"{elev_x.format(precision: 2)}\" height=\"6\"></rect><rect class=\"gauge-zone gauge-elevated\" x=\"{elev_x.format(precision: 2)}\" y=\"0\" width=\"{elev_w.format(precision: 2)}\" height=\"6\"></rect><rect class=\"gauge-zone gauge-critical\" x=\"{crit_x.format(precision: 2)}\" y=\"0\" width=\"{(100.0 - crit_x).format(precision: 2)}\" height=\"6\"></rect><line class=\"gauge-mark{mark_class}\" x1=\"{share.format(precision: 2)}\" y1=\"0\" x2=\"{share.format(precision: 2)}\" y2=\"6\"></line></svg>"
}

pure analyze_network(nets: history_decode.History) -> NetworkAnalysis {
  var rx_tracks: List[metrics.Track] = []
  var tx_tracks: List[metrics.Track] = []
  var rx_packet_tracks: List[metrics.Track] = []
  var tx_packet_tracks: List[metrics.Track] = []
  var drop_tracks: List[metrics.Track] = []
  var error_tracks: List[metrics.Track] = []
  var fault_tracks: List[metrics.Track] = []
  var derived: Map[NetDerived] = {}
  var complete = true
  for entry in nets.series {
    if !entry.table.complete { complete = false }
    let times = entry.table.times
    rx_tracks += [track(times, metrics.cells(entry.table, "rxBytesPerSec"))]
    tx_tracks += [track(times, metrics.cells(entry.table, "txBytesPerSec"))]
    rx_packet_tracks += [track(times, metrics.cells(entry.table, "rxPacketsPerSec"))]
    tx_packet_tracks += [track(times, metrics.cells(entry.table, "txPacketsPerSec"))]
    let rates = metrics.net_rates(entry.table, complete)
    drop_tracks += [track(times, rates.drops)]
    error_tracks += [track(times, rates.errors)]
    fault_tracks += [track(times, rates.faults)]
    derived[entry.id] = NetDerived(drops: rates.drops, errors: rates.errors, faults: rates.faults)
  }
  NetworkAnalysis(derived:, total_rx: metrics.sum_tracks(rx_tracks, complete), total_tx: metrics.sum_tracks(tx_tracks, complete), total_rx_packets: metrics.sum_tracks(rx_packet_tracks, complete), total_tx_packets: metrics.sum_tracks(tx_packet_tracks, complete), drops_track: metrics.sum_tracks(drop_tracks, complete), errors_track: metrics.sum_tracks(error_tracks, complete), fault_track: metrics.sum_tracks(fault_tracks, complete))
}

pure build_monitors(summary: history_decode.History, disks: history_decode.History, nets: history_decode.History, filesystems: history_decode.History, network: NetworkAnalysis, zoom: metrics.Zoom?, psi_choice: Str) -> List[MonitorCell] {
  let table = summary.table
  let times = table.times
  let step = summary.stepMs
  let bounds = metrics.window_indexes(times, zoom)
  var cpu_count: Float? = null
  if bounds.last >= bounds.first and bounds.last >= 0 and bounds.last < table.rows {
    cpu_count = metrics.cells(table, "cpuCount")[bounds.last]
  }
  let cpu_tracks = [track(times, metrics.cpu_used(table))]
  let memory_tracks = [track(times, metrics.memory_used(table))]
  let gpu_tracks = [track(times, metrics.cells(table, "gpu.busyPct"))]
  let load_tracks = [track(times, metrics.cells(table, "load.one"))]
  let pressure_tracks = [
    track(times, metrics.cells(table, psi_field("cpu", "some", psi_choice))),
    track(times, metrics.cells(table, psi_field("memory", "some", psi_choice))),
    track(times, metrics.cells(table, psi_field("io", "some", psi_choice)))
  ]
  let swap_tracks = [track(times, metrics.cells(table, "mem.swapInBytesPerSec")), track(times, metrics.cells(table, "mem.swapOutBytesPerSec"))]
  var disk_busy_tracks: List[metrics.Track] = []
  for series in disks.series { disk_busy_tracks += [track(series.table.times, metrics.cells(series.table, "busyPct"))] }
  var fs_tracks: List[metrics.Track] = []
  for series in filesystems.series { fs_tracks += [track(series.table.times, metrics.used_share(series.table))] }
  let fault_sum = [network.fault_track]
  let pressure_reported = metrics.reported_track(pressure_tracks)
  let specs: List[MonitorSpec] = [
    {id: "cpu", label: "CPU", anchor: "cpu", limits: format.LIMITS_CPU, tracks: cpu_tracks, step_ms: step, kind: .Percent},
    {id: "gpu", label: "GPU", anchor: "gpu", limits: null, tracks: gpu_tracks, step_ms: step, kind: .Percent},
    {id: "memory", label: "Memory", anchor: "memory", limits: format.LIMITS_MEMORY, tracks: memory_tracks, step_ms: step, kind: .Percent},
    {id: "load", label: "Load 1m", anchor: "load", limits: format.load_limits(cpu_count), tracks: load_tracks, step_ms: step, kind: .Count},
    {id: "pressure", label: "Pressure", anchor: if pressure_reported { "memory" } else { "pressure" }, limits: format.LIMITS_PRESSURE, tracks: pressure_tracks, step_ms: step, kind: .Percent},
    {id: "swap", label: "Swap paging", anchor: "memory", limits: format.LIMITS_SWAP, tracks: swap_tracks, step_ms: step, kind: .Rate},
    {id: "disk", label: "Disk busy", anchor: "disk", limits: format.LIMITS_DISK_BUSY, tracks: disk_busy_tracks, step_ms: disks.stepMs, kind: .Percent},
    {id: "filesystem", label: "Filesystem", anchor: "filesystems", limits: format.LIMITS_FILESYSTEM, tracks: fs_tracks, step_ms: filesystems.stepMs, kind: .Percent},
    {id: "network", label: "Net faults", anchor: "network", limits: format.LIMITS_NET_FAULTS, tracks: fault_sum, step_ms: nets.stepMs, kind: .PerSecond}
  ]
  var cells: List[MonitorCell] = []
  for spec in specs {
    let windowed = metrics.window_tracks(spec.tracks, zoom)
    let aligned = metrics.align_tracks(windowed, spec.step_ms)
    let summary = metrics.worst_summary(aligned)
    let state = if spec.limits == null or (spec.limits ?? format.LIMITS_CPU).direction == "above" {
      format.health_of(summary.last, spec.limits)
    } else {
      metrics.monitor_state_aligned(aligned, spec.limits)
    }
    let reported = metrics.reported_track(spec.tracks)
    cells += [MonitorCell(id: spec.id, label: spec.label, anchor: spec.anchor, state:, value: summary.last, detail: range_peak_text(summary.low, summary.high, spec.kind), reported:, format: spec.kind, limits: spec.limits)]
  }
  cells
}

pure link_anchor(cell: MonitorCell) -> Str {
  f"<a class=\"link\" href=\"#{html.escape(cell.anchor)}\">{html.escape(cell.label)}</a>"
}

pure status_strip_html(cells: List[MonitorCell], range: Str, params: List[routes.QueryParam], host_path: Str, zoom: metrics.Zoom?, frame_from: Int, frame_to: Int) -> Str {
  var present: List[MonitorCell] = []
  var unreported: List[MonitorCell] = []
  var missing: List[MonitorCell] = []
  for cell in cells {
    if cell.value != null { present += [cell] } else if !cell.reported { unreported += [cell] } else { missing += [cell] }
  }
  let columns = present.len() + (if !unreported.is_empty() { 1 } else { 0 }) + (if !missing.is_empty() { 1 } else { 0 })
  var parts: List[Str] = []
  for cell in present {
    let state = cell.state
    let formatted = charts.format_value(cell.format, cell.value)
    let note = if state == null { "" } else { " " + format.health_label(state) + "." }
    let label = f"{cell.label}: {formatted}.{note} Jump to chart."
    let classes = if state == "elevated" or state == "critical" { "strip-cell is-" + (state ?? "") } else { "strip-cell" }
    let mark = render_common.health_mark(state, true, true)
    let gauge = if cell.limits != null and (cell.limits ?? format.LIMITS_CPU).direction == "above" { gauge_html(cell.value, cell.limits ?? format.LIMITS_CPU, state, cell.format) } else { "" }
    parts += [f"<a class=\"{classes}\" href=\"#{html.escape(cell.anchor)}\" aria-label=\"{html.escape(label)}\"><span class=\"tile-label\"><span>{html.escape(cell.label)}</span>{mark}</span><span class=\"tile-value\">{render_common.metric_value_html(formatted)}</span>{gauge}<span class=\"tile-detail\">{html.escape(cell.detail)}</span></a>"]
  }
  if !unreported.is_empty() {
    let links = [link_anchor(cell) for cell in unreported]
    let joined = links.join("")
    parts += [f"<div class=\"strip-cell strip-absent\"><span class=\"tile-label\">Not reported</span><span class=\"strip-absent-links\">{joined}</span></div>"]
  }
  if !missing.is_empty() {
    let links = [link_anchor(cell) for cell in missing]
    let joined = links.join("")
    let range_link = if range == "1h" or range == "6h" {
      let href = routes.build_url(host_path, routes.with_range(params, "24h"))
      f"<a class=\"btn btn-small strip-absent-action\" href=\"{html.escape(href)}\">Show 24h</a>"
    } else { "" }
    parts += [f"<div class=\"strip-cell strip-absent\"><span class=\"tile-label\">No data in this range</span><span class=\"strip-absent-links\">{joined}</span>{range_link}</div>"]
  }
  let all_parts = parts.join("")
  f"<section class=\"status-strip dense cols-{columns}\" aria-label=\"Host summary\">{all_parts}</section>"
}

pure decimal_bytes(text: Str?) -> Str {
  if let value = text { format.bytes_text(value.parse_float() ?? null) } else { format.ONE }
}

pure moved_meta(volume: history_decode.Volume?, in_field: Str, in_label: Str, out_field: Str, out_label: Str) -> Str {
  guard let found = volume else { return "" }
  let window_in = found.window.get(in_field) ?? null
  let window_out = found.window.get(out_field) ?? null
  let boot_in = found.sinceBoot.get(in_field) ?? null
  let boot_out = found.sinceBoot.get(out_field) ?? null
  let title = f"Since boot: {decimal_bytes(boot_in)} {in_label}, {decimal_bytes(boot_out)} {out_label}"
  let text = f"{decimal_bytes(window_in)} {in_label}, {decimal_bytes(window_out)} {out_label}"
  f"<span class=\"cell-note\" title=\"{html.escape(title)}\">{html.escape(text)}</span>"
}

pure plural_parts(count: Int, singular: Str, plural: Str) -> Str {
  if count == 1 { f"{count} {singular}" } else { f"{count} {plural}" }
}

pure system_facts_html(system: model.HostSystem?, memory_bytes: Float?) -> Str {
  if system == null {
    return "<p>This host has not reported system details. The agent sends them with its first upload after an update.</p>"
  }
  let found = system ?? model.HostSystem(reportedAtMs: 0, agent: "", hostname: "", os: null, kernel: "", arch: "", cpuModel: null, cpuThreads: 0, cpuCores: null, cpuSockets: null, cpuMaxMhz: null)
  var topology: List[Str] = []
  if let cores = found.cpuCores { topology += [plural_parts(cores, "core", "cores")] }
  topology += [plural_parts(found.cpuThreads, "thread", "threads")]
  if let sockets = found.cpuSockets { topology += [plural_parts(sockets, "socket", "sockets")] }
  if let mhz = found.cpuMaxMhz { topology += [f"up to {(mhz.float() / 1000.0).format(precision: 2)} GHz"] }
  let cpu_model = found.cpuModel ?? "unknown model"
  let os_text = found.os ?? "unknown"
  let os_logo = if found.os != null { render_common.os_logo(found.os, 12, false, false) } else { "" }
  let topology_text = topology.join(" · ")
  var out: List[Str] = ["<dl class=\"fact-list\">"]
  out += [f"<dt>CPU</dt><dd>{html.escape(cpu_model)}<span>{html.escape(topology_text)}</span></dd>"]
  out += [f"<dt>Memory</dt><dd>{html.escape(format.bytes_text(memory_bytes))}</dd>"]
  out += [f"<dt>OS</dt><dd><span class=\"system-os\">{os_logo}{html.escape(os_text)}</span><span>kernel {html.escape(found.kernel)} · {html.escape(found.arch)}</span></dd>"]
  out += [f"<dt>Hostname</dt><dd>{html.escape(found.hostname)}<span>agent {html.escape(found.agent)}</span></dd>"]
  out += ["</dl>"]
  out.join("")
}

pure capacity_html(total: Float, available: Float) -> Str {
  let used = if total - available > 0.0 { total - available } else { 0.0 }
  let ratio = if total > 0.0 { used / total * 100.0 } else { 0.0 }
  let health = format.health_of(ratio, format.LIMITS_FILESYSTEM)
  let tone = if health == "critical" { " tone-bad" } else if health == "elevated" { " tone-warn" } else { "" }
  let free = if available > 0.0 { available } else { 0.0 }
  f"<div class=\"capacity\"><svg class=\"capacity-track\" height=\"8\" viewBox=\"0 0 100 8\" preserveAspectRatio=\"none\" aria-hidden=\"true\"><rect class=\"capacity-bg\" x=\"0\" y=\"0\" width=\"100\" height=\"8\" rx=\"4\"></rect><rect class=\"capacity-fill{tone}\" x=\"0\" y=\"0\" width=\"{ratio.format(precision: 2)}\" height=\"8\" rx=\"4\"></rect></svg><div class=\"capacity-label\"><strong>{html.escape(format.percent(ratio))}</strong><span title=\"{html.escape(format.bytes_text(free))} free of {html.escape(format.bytes_text(total))}\">{html.escape(format.bytes_text(free))} free</span></div></div>"
}

pure spark_for(label: Str, times: List[Int], values: List[Float?], window: metrics.Zoom?, zero_based: Bool, low: Float?, high: Float?, limits: format.Limits?) -> Str {
  let spec = charts.SparkSpec(label:, tracks: [charts.SparkTrack(values:, class: "", mirror: false)], times:, window:, zero_based:, low:, high:, limits:, health: null, extra_class: "")
  charts.render_sparkline(spec)
}

pure top_series(series: List[history_decode.Series], field: Str) -> List[history_decode.Series] {
  series
    |> sort-by(desc: true) { |entry| metrics.peak_of(metrics.cells(entry.table, field)) ?? -1.0 }
    |> take(4)
    |> sort-by { |entry| entry.id }
}

pure active_series(series: List[history_decode.Series], step_ms: Int) -> List[history_decode.Series] {
  var latest = 0
  for entry in series {
    if !entry.table.times.is_empty() and entry.table.times[-1] > latest { latest = entry.table.times[-1] }
  }
  [entry for entry in series if !entry.table.times.is_empty() and entry.table.times[-1] >= latest - 2 * step_ms]
}

pure series_tracks(series: List[history_decode.Series], field: Str) -> List[metrics.Track] {
  var out: List[metrics.Track] = []
  for entry in series {
    out += [track(entry.table.times, metrics.cells(entry.table, field))]
  }
  out
}

pure current_row(table: history_decode.Table, zoom: metrics.Zoom?) -> Int? {
  let bounds = metrics.window_indexes(table.times, zoom)
  if bounds.last >= bounds.first and bounds.last >= 0 { bounds.last } else { null }
}

pure cell_at(table: history_decode.Table, field: Str, row: Int?) -> Float? {
  if row == null { return null }
  let index = row ?? 0
  if index < 0 or index >= table.rows { return null }
  metrics.cells(table, field)[index]
}

pure filesystems_widget(filesystems: history_decode.History, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  if filesystems.series.is_empty() {
    return render_common.widget("filesystems", "Filesystems", "", "", render_common.empty_state("No filesystem series in this range.", "", ""))
  }
  let active = active_series(filesystems.series, filesystems.stepMs)
  let charted = top_series(active, "usedShare")
  var charted_series: List[charts.RawSeries] = []
  let colors = ["blue", "aqua", "violet", "magenta"]
  var swatches: Map[Str] = {}
  for i in range(charted.len()) {
    let entry = charted[i]
    swatches[entry.id] = f"legend-swatch viz-{colors[i % 4]}"
    charted_series += [raw(entry.id, colors[i % 4], track(entry.table.times, metrics.used_share(entry.table)))]
  }
  let chart = chart_html("Filesystem usage", charted_series, filesystems.stepMs, .Percent, format.LIMITS_FILESYSTEM, 0.0, 100.0, false, true, false, events, zoom, frame_from, frame_to, min_zoom)
  let rows = active |> sort-by(desc: true) { |entry| metrics.last_cell(metrics.used_share(entry.table)) ?? -1.0 }
  var body: List[Str] = ["<div class=\"chart-columns\"><div>", chart, "</div><div class=\"table-scroll\"><table class=\"data-table compact\" aria-label=\"Filesystem capacity\"><thead><tr><th scope=\"col\"></th><th scope=\"col\">Mount</th><th scope=\"col\">Capacity</th></tr></thead><tbody>"]
  for entry in rows {
    let swatch = swatches.get(entry.id) ?? "legend-swatch unplotted"
    let total = metrics.last_value(metrics.cells(entry.table, "total"))
    let available = metrics.last_value(metrics.cells(entry.table, "available"))
    let share = metrics.last_value(metrics.used_share(entry.table))
    let health = format.health_of(share, format.LIMITS_FILESYSTEM)
    let capacity = if total != null and available != null { capacity_html(total ?? 0.0, available ?? 0.0) } else { "<span class=\"cell-note\">unavailable</span>" }
    let mark = render_common.health_mark(health, false, true)
    body += [f"<tr><td><span class=\"{swatch}\" aria-hidden=\"true\"></span></td><td><span class=\"device-name\">{html.escape(entry.id)}</span></td><td><div class=\"capacity-with-state\">{capacity}{mark}</div></td></tr>"]
  }
  body += ["</tbody></table></div></div>"]
  render_common.widget("filesystems", "Filesystems", "", "", body.join(""))
}

pure network_widget(nets: history_decode.History, analysis: NetworkAnalysis, meta: Str, params: List[routes.QueryParam], host_path: Str, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  if nets.series.is_empty() {
    return render_common.widget("network", "Network", meta, "", render_common.empty_state("No network series in this range.", "", ""))
  }
  let active = active_series(nets.series, nets.stepMs)
  var parts: List[Str] = ["<div class=\"chart-columns\"><div>"]
  parts += [chart_html("Network throughput", [raw("receive", "blue", analysis.total_rx), raw("transmit", "aqua", analysis.total_tx, mirror: true)], nets.stepMs, .Rate, null, null, null, true, false, false, events, zoom, frame_from, frame_to, min_zoom)]
  parts += [panel_label("Packets per second")]
  parts += [chart_html("Network packets", [raw("receive", "blue", analysis.total_rx_packets), raw("transmit", "aqua", analysis.total_tx_packets, mirror: true)], nets.stepMs, .PerSecond, null, null, null, true, true, false, events, zoom, frame_from, frame_to, min_zoom)]
  parts += ["</div><div>", panel_label("Drops and errors per second")]
  parts += [chart_html("Network drops and errors", [raw("drops", "serious", analysis.drops_track), raw("errors", "critical", analysis.errors_track)], nets.stepMs, .PerSecond, format.LIMITS_NET_FAULTS, 0.0, null, false, true, false, events, zoom, frame_from, frame_to, min_zoom), "</div></div>"]
  let show_all = (routes.param(params, "nets") ?? "") == "all"
  let ordered = active |> sort-by { |entry| entry.id }
  var visible = ordered
  if !show_all and ordered.len() > 8 {
    let ranked = ordered
      |> sort-by(desc: true) { |entry| {a: net_has_faults(entry, analysis.derived), b: peak_traffic(entry), c: entry.id} }
    let kept = ranked |> take(8) |> map { |entry| entry.id }
    visible = [entry for entry in ordered if entry.id in kept]
  }
  var table: List[Str] = ["<div class=\"flush-table\"><div class=\"table-scroll\"><table class=\"data-table compact\" aria-label=\"Network activity\"><thead><tr><th scope=\"col\">Interface</th><th scope=\"col\">In</th><th scope=\"col\">Out</th><th scope=\"col\">Drops</th><th scope=\"col\">Errors</th><th scope=\"col\">Trend</th></tr></thead><tbody>"]
  for entry in visible {
    let row = current_row(entry.table, zoom)
    let rx = cell_at(entry.table, "rxBytesPerSec", row)
    let tx = cell_at(entry.table, "txBytesPerSec", row)
    let info = analysis.derived.get(entry.id) ?? NetDerived(drops: [], errors: [], faults: [])
    let drops_all = info.drops
    let errors_all = info.errors
    let drops = if row != null and (row ?? 0) < drops_all.len() { drops_all[row ?? 0] } else { null }
    let errors = if row != null and (row ?? 0) < errors_all.len() { errors_all[row ?? 0] } else { null }
    let drop_text = if row == null or drops == null { "unavailable" } else { format.per_second(drops) }
    let error_text = if row == null or errors == null { "unavailable" } else { format.per_second(errors) }
    let drop_health = format.health_of(drops, format.LIMITS_NET_FAULTS)
    let error_health = format.health_of(errors, format.LIMITS_NET_FAULTS)
    let bounds = metrics.window_indexes(entry.table.times, zoom)
    var spark_values: List[Float?] = []
    var spark_times: List[Int] = []
    if bounds.last >= bounds.first {
      spark_values = metrics.cells(entry.table, "rxBytesPerSec")[bounds.first..bounds.last + 1]
      spark_times = entry.table.times[bounds.first..bounds.last + 1]
    }
    let spark = spark_for(entry.id + " receive rate", spark_times, spark_values, null, false, null, null, null)
    let name_html = if entry.name != null and entry.name != entry.id {
      let display_name = html.escape(entry.name ?? "")
      f"<span class=\"device-name\">{display_name}</span><span class=\"cell-note\">{html.escape(entry.id)}</span>"
    } else { f"<span class=\"device-name\">{html.escape(entry.id)}</span>" }
    table += [f"<tr><td>{name_html}</td><td>{html.escape(format.rate(rx))}</td><td>{html.escape(format.rate(tx))}</td><td>{html.escape(drop_text)}{render_common.health_mark(drop_health, false, false)}</td><td>{html.escape(error_text)}{render_common.health_mark(error_health, false, false)}</td><td>{spark}</td></tr>"]
  }
  table += ["</tbody></table></div>"]
  if active.len() > 8 {
    let next = routes.set_param(params, "nets", if show_all { null } else { "all" })
    let href = routes.build_url(host_path, next)
    let expanded = if show_all { "true" } else { "false" }
    let label = if show_all { "Show fewer interfaces" } else { f"Show all {active.len()} interfaces" }
    table += [f"<div class=\"table-more\"><a class=\"btn btn-small\" href=\"{html.escape(href)}\" aria-expanded=\"{expanded}\">{html.escape(label)}</a></div>"]
  }
  table += ["</div>"]
  parts += [table.join("")]
  render_common.widget("network", "Network", meta, "", parts.join(""))
}

pure peak_traffic(entry: history_decode.Series) -> Float {
  let rx = metrics.cells(entry.table, "rxBytesPerSec")
  let tx = metrics.cells(entry.table, "txBytesPerSec")
  var peak = 0.0
  for i in range(rx.len()) {
    let value = (rx[i] ?? 0.0) + (tx[i] ?? 0.0)
    if value > peak { peak = value }
  }
  peak
}

pure net_has_faults(entry: history_decode.Series, derived: Map[NetDerived]) -> Bool {
  let info = derived.get(entry.id) ?? NetDerived(drops: [], errors: [], faults: [])
  for value in info.faults {
    if value != null and (value ?? 0.0) > 0.0 { return true }
  }
  false
}

pure latency_series(devices: List[history_decode.Series], field: Str) -> List[charts.RawSeries] {
  let colors = ["blue", "aqua", "violet", "magenta"]
  var out: List[charts.RawSeries] = []
  for i in range(devices.len()) {
    let entry = devices[i]
    out += [raw(entry.name ?? entry.id, colors[i % 4], track(entry.table.times, metrics.cells(entry.table, field)))]
  }
  out
}

pure disk_widget(disks: history_decode.History, summary: history_decode.History, meta: Str, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int, psi_choice: Str, current_range: Str) -> Str {
  if disks.series.is_empty() {
    return render_common.widget("disk", "Disk", meta, "", render_common.empty_state("No disk series in this range.", "", ""))
  }
  let active = active_series(disks.series, disks.stepMs)
  let reports_busy = [entry for entry in disks.series if metrics.has(entry.table, "busyPct")].is_empty() == false
  let reports_read = [entry for entry in disks.series if metrics.has(entry.table, "readLatencyMs")].is_empty() == false
  let reports_write = [entry for entry in disks.series if metrics.has(entry.table, "writeLatencyMs")].is_empty() == false
  let reports_queue = [entry for entry in disks.series if metrics.has(entry.table, "queueDepth")].is_empty() == false
  let reports_latency_table = reports_read or reports_write
  let reports_pressure = metrics.has(summary.table, "psi.io")
  let has_devices = reports_read or reports_write or reports_queue or reports_busy or reports_pressure
  let total_read = metrics.sum_tracks(series_tracks(disks.series, "readBytesPerSec"))
  let total_write = metrics.sum_tracks(series_tracks(disks.series, "writeBytesPerSec"))
  let total_reads = metrics.sum_tracks(series_tracks(disks.series, "readsPerSec"))
  let total_writes = metrics.sum_tracks(series_tracks(disks.series, "writesPerSec"))
  var parts: List[Str] = []
  if !reports_busy { parts += [render_common.notice("info", "This host does not report disk busy time, so the busy panel is hidden.")] }
  parts += [if has_devices { "<div class=\"chart-columns\"><div>" } else { "<div><div>" }]
  parts += [chart_html("Disk throughput", [raw("read", "blue", total_read), raw("write", "aqua", total_write, mirror: true)], disks.stepMs, .Rate, null, null, null, true, false, false, events, zoom, frame_from, frame_to, min_zoom)]
  parts += [panel_label("Operations per second")]
  parts += [chart_html("Disk operations", [raw("reads", "blue", total_reads), raw("writes", "aqua", total_writes, mirror: true)], disks.stepMs, .PerSecond, null, null, null, true, true, false, events, zoom, frame_from, frame_to, min_zoom)]
  if has_devices { parts += ["</div><div>"] }
  let latency_devices = top_series(disks.series, "writeLatencyMs")
  let colors = ["blue", "aqua", "violet", "magenta"]
  if reports_read {
    parts += [panel_label("Mean read latency per device")]
    parts += [chart_html("Disk read latency", latency_series(latency_devices, "readLatencyMs"), disks.stepMs, .Milliseconds, null, 0.0, null, false, !(reports_write or reports_queue or reports_busy or reports_pressure), false, events, zoom, frame_from, frame_to, min_zoom)]
  }
  if reports_write {
    parts += [panel_label("Mean write latency per device")]
    parts += [chart_html("Disk write latency", latency_series(latency_devices, "writeLatencyMs"), disks.stepMs, .Milliseconds, null, 0.0, null, false, !(reports_queue or reports_busy or reports_pressure), false, events, zoom, frame_from, frame_to, min_zoom)]
  }
  if reports_queue {
    parts += [panel_label("Average queue depth per device")]
    parts += [chart_html("Disk queue depth", latency_series(latency_devices, "queueDepth"), disks.stepMs, .Count, null, 0.0, null, false, !(reports_busy or reports_pressure), false, events, zoom, frame_from, frame_to, min_zoom)]
  }
  let busy_devices = top_series(disks.series, "busyPct")
  if reports_busy {
    parts += [panel_label("Busy time per device")]
    var busy_series: List[charts.RawSeries] = []
    for i in range(busy_devices.len()) {
      let entry = busy_devices[i]
      busy_series += [raw(entry.name ?? entry.id, colors[i % 4], track(entry.table.times, metrics.cells(entry.table, "busyPct")))]
    }
    parts += [chart_html("Disk busy", busy_series, disks.stepMs, .Percent, format.LIMITS_DISK_BUSY, 0.0, null, false, !reports_pressure, false, events, zoom, frame_from, frame_to, min_zoom)]
  }
  if reports_pressure {
    parts += [pressure_panel("I/O pressure", "io", psi_choice, summary, events, zoom, frame_from, frame_to, min_zoom, current_range)]
  }
  parts += ["</div></div>"]
  var table: List[Str] = ["<div class=\"table-scroll flush-table\"><table class=\"data-table compact\" aria-label=\"Disk activity\"><thead><tr><th scope=\"col\">Device</th><th scope=\"col\">Read</th><th scope=\"col\">Write</th><th scope=\"col\">IOPS read / write</th>"]
  if reports_latency_table { table += ["<th scope=\"col\">Latency read / write</th>"] }
  if reports_queue { table += ["<th scope=\"col\">Queue</th>"] }
  if reports_busy { table += ["<th scope=\"col\">Busy</th><th scope=\"col\">Trend</th>"] }
  table += ["</tr></thead><tbody>"]
  for entry in active {
    let row = current_row(entry.table, zoom)
    let read = cell_at(entry.table, "readBytesPerSec", row)
    let write = cell_at(entry.table, "writeBytesPerSec", row)
    let reads = cell_at(entry.table, "readsPerSec", row)
    let writes = cell_at(entry.table, "writesPerSec", row)
    let busy = cell_at(entry.table, "busyPct", row)
    var row_html: List[Str] = [f"<tr><td><span class=\"device-name\">{html.escape(entry.name ?? entry.id)}</span><span class=\"cell-note\">{html.escape(entry.id)}</span></td><td>{html.escape(format.rate(read))}</td><td>{html.escape(format.rate(write))}</td><td>{html.escape(format.count(reads))} <span class=\"cell-note\">/ {html.escape(format.count(writes))}</span></td>"]
    if reports_latency_table {
      let rl = cell_at(entry.table, "readLatencyMs", row)
      let wl = cell_at(entry.table, "writeLatencyMs", row)
      row_html += [f"<td>{html.escape(format.milliseconds(rl))} <span class=\"cell-note\">/ {html.escape(format.milliseconds(wl))}</span></td>"]
    }
    if reports_queue {
      let queue = cell_at(entry.table, "queueDepth", row)
      row_html += [f"<td>{html.escape(format.count(queue))}</td>"]
    }
    if reports_busy {
      let health = format.health_of(busy, format.LIMITS_DISK_BUSY)
      let bounds = metrics.window_indexes(entry.table.times, zoom)
      var spark_values: List[Float?] = []
      var spark_times: List[Int] = []
      if bounds.last >= bounds.first {
        spark_values = metrics.cells(entry.table, "busyPct")[bounds.first..bounds.last + 1]
        spark_times = entry.table.times[bounds.first..bounds.last + 1]
      }
      let spark = spark_for(entry.id + " busy time", spark_times, spark_values, null, false, null, null, format.LIMITS_DISK_BUSY)
      row_html += [f"<td><div class=\"cpu-cell\"><span class=\"metric-value-small\">{html.escape(format.percent(busy))}</span>{meter_bar(busy, 70.0, 90.0)}{render_common.health_mark(health, false, false)}</div></td><td>{spark}</td>"]
    }
    row_html += ["</tr>"]
    table += [row_html.join("")]
  }
  table += ["</tbody></table></div>"]
  parts += [table.join("")]
  render_common.widget("disk", "Disk", meta, "", parts.join(""))
}

pure meter_bar(value: Float?, warn: Float, bad: Float) -> Str {
  let pct = if value == null { 0.0 } else { let scaled = value ?? 0.0; if scaled < 0.0 { 0.0 } else if scaled > 100.0 { 100.0 } else { scaled } }
  let limits = format.Limits(elevated: warn, critical: bad, direction: "above")
  let health = format.health_of(value, limits)
  let tone = if health == "critical" { " tone-bad" } else if health == "elevated" { " tone-warn" } else { "" }
  f"<svg class=\"meter\" height=\"6\" viewBox=\"0 0 100 6\" preserveAspectRatio=\"none\" aria-hidden=\"true\"><rect class=\"meter-track\" x=\"0\" y=\"0\" width=\"100\" height=\"6\" rx=\"3\"></rect><rect class=\"meter-fill{tone}\" x=\"0\" y=\"0\" width=\"{pct.format(precision: 2)}\" height=\"6\" rx=\"3\"></rect></svg>"
}

pure cpu_widget(summary: history_decode.History, events: List[charts.ChartEvent], params: List[routes.QueryParam], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  let table = summary.table
  let times = table.times
  let series = [
    raw("total", "blue", track(times, metrics.cpu_used(table))),
    raw("user", "aqua", track(times, metrics.cells(table, "cpu.user")), scored: false),
    raw("system", "violet", track(times, metrics.cells(table, "cpu.system")), scored: false),
    raw("iowait", "magenta", track(times, metrics.cells(table, "cpu.iowait")), scored: false),
    raw("steal", "ghost", track(times, metrics.cells(table, "cpu.steal")), scored: false)
  ]
  let reports_pressure = metrics.has(table, "psi")
  var parts: List[Str] = [chart_html("CPU", series, summary.stepMs, .Percent, format.LIMITS_CPU, 0.0, 100.0, true, !reports_pressure, true, events, zoom, frame_from, frame_to, min_zoom)]
  if reports_pressure {
    parts += [pressure_panel("CPU pressure", "cpu", psi_window(params), summary, events, zoom, frame_from, frame_to, min_zoom, routes.range_of(params))]
  }
  render_common.widget("cpu", "CPU", "", "", parts.join(""))
}

pure gpu_widget(summary: history_decode.History, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  let table = summary.table
  let series = [raw("busy", "magenta", track(table.times, metrics.cells(table, "gpu.busyPct")), scored: false)]
  let chart = chart_html("GPU busy", series, summary.stepMs, .Percent, null, 0.0, 100.0, true, true, false, events, zoom, frame_from, frame_to, min_zoom)
  render_common.widget("gpu", "GPU", "", "", chart)
}

pure load_widget(summary: history_decode.History, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  let table = summary.table
  let cores = metrics.last_cell(metrics.cells(table, "cpuCount"))
  let series = [
    raw("1 min", "ramp-5", track(table.times, metrics.cells(table, "load.one"))),
    raw("5 min", "ramp-3", track(table.times, metrics.cells(table, "load.five")), scored: false),
    raw("15 min", "ramp-1", track(table.times, metrics.cells(table, "load.fifteen")), scored: false)
  ]
  let chart = chart_html("Load", series, summary.stepMs, .Count, format.load_limits(cores), 0.0, null, true, true, true, events, zoom, frame_from, frame_to, min_zoom)
  render_common.widget("load", "Load", "", "", chart)
}

pure memory_widget(summary: history_decode.History, events: List[charts.ChartEvent], params: List[routes.QueryParam], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  let table = summary.table
  let times = table.times
  let total = metrics.last_cell(metrics.cells(table, "mem.total"))
  let swap_peak = metrics.peak_of(metrics.cells(table, "mem.swapUsed"))
  let scale: Float? = if total != null and (total ?? 0.0) > 0.0 {
    let peak = swap_peak ?? 0.0
    if peak > (total ?? 0.0) { peak } else { total ?? 0.0 }
  } else { null }
  let reports_psi = metrics.has(table, "psi.memory")
  let reports_level = metrics.has(table, "mem.pressure")
  var parts: List[Str] = []
  parts += [chart_html("Memory in use", [raw("RAM used", "blue", track(times, metrics.memory_used_bytes(table))), raw("swap used", "violet", track(times, metrics.cells(table, "mem.swapUsed")), scored: false)], summary.stepMs, .ByteSize, format.memory_used_limits(total), 0.0, scale, true, false, false, events, zoom, frame_from, frame_to, min_zoom)]
  parts += [panel_label("Paging to and from swap")]
  parts += [chart_html("Swap activity", [raw("swap in", "blue", track(times, metrics.cells(table, "mem.swapInBytesPerSec"))), raw("swap out", "aqua", track(times, metrics.cells(table, "mem.swapOutBytesPerSec")))], summary.stepMs, .Rate, format.LIMITS_SWAP, 0.0, null, true, !reports_psi and !reports_level, false, events, zoom, frame_from, frame_to, min_zoom)]
  if reports_level {
    parts += [panel_label("Share of time under memory pressure")]
    parts += [chart_html("Memory pressure level", [raw("warn or worse", "ramp-3", track(times, metrics.cells(table, "mem.pressure.warnPct"))), raw("critical", "ramp-5", track(times, metrics.cells(table, "mem.pressure.criticalPct")), scored: false)], summary.stepMs, .Percent, format.LIMITS_MEMORY_PRESSURE, 0.0, null, true, !reports_psi, false, events, zoom, frame_from, frame_to, min_zoom)]
  }
  if reports_psi {
    parts += [pressure_panel("Memory pressure", "memory", psi_window(params), summary, events, zoom, frame_from, frame_to, min_zoom, routes.range_of(params))]
  }
  render_common.widget("memory", "Memory", "", "", parts.join(""))
}

pure power_widget(summary: history_decode.History, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  let table = summary.table
  var series: List[charts.RawSeries] = []
  if metrics.has(table, "power.cpuWatts") { series += [raw("CPU package", "violet", track(table.times, metrics.cells(table, "power.cpuWatts")), scored: false)] }
  if metrics.has(table, "power.batteryWatts") { series += [raw("battery discharge", "magenta", track(table.times, metrics.cells(table, "power.batteryWatts")), scored: false)] }
  series += [raw("system", "blue", track(table.times, metrics.cells(table, "power.systemWatts")), scored: false, join_gaps: true)]
  series += [raw("GPU", "aqua", track(table.times, metrics.cells(table, "power.gpuWatts")), scored: false)]
  let chart = chart_html("Power", series, summary.stepMs, .Watts, null, 0.0, null, true, true, false, events, zoom, frame_from, frame_to, min_zoom)
  render_common.widget("power", "Power", "", "", chart)
}

pure block_widget(block: history_decode.History, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  let table = if block.series.is_empty() { history_decode.empty_table() } else { block.series[0].table }
  if table.rows == 0 {
    return render_common.widget("block", "Block latency", "", "", render_common.empty_state("No block latency samples in this range.", "The optional probe is not configured or reported no completions.", ""))
  }
  let last_count = metrics.last_value(metrics.cells(table, "count"))
  let last_p50 = metrics.last_value(metrics.cells(table, "p50Us"))
  let meta = f"<span class=\"cell-note\">{html.escape(format.count(last_count))} completions · p50 {html.escape(format.microseconds(last_p50))}</span>"
  let series = [
    raw("min", "ramp-1", track(table.times, metrics.cells(table, "minUs")), scored: false, dashed: true),
    raw("p50", "ramp-2", track(table.times, metrics.cells(table, "p50Us")), scored: false),
    raw("p95", "ramp-3", track(table.times, metrics.cells(table, "p95Us")), scored: false),
    raw("p99", "ramp-4", track(table.times, metrics.cells(table, "p99Us"))),
    raw("max", "ramp-5", track(table.times, metrics.cells(table, "maxUs")), scored: false, dashed: true)
  ]
  let chart = chart_html("Block latency", series, block.stepMs, .Microseconds, format.LIMITS_BLOCK_P99, 0.0, null, false, true, true, events, zoom, frame_from, frame_to, min_zoom)
  render_common.widget("block", "Block latency", meta, "", chart)
}

pure block_completions_widget(block: history_decode.History, events: List[charts.ChartEvent], zoom: metrics.Zoom?, frame_from: Int, frame_to: Int, min_zoom: Int) -> Str {
  let table = if block.series.is_empty() { history_decode.empty_table() } else { block.series[0].table }
  if table.rows == 0 {
    return render_common.widget("block-completions", "Block completions", "", "", render_common.empty_state("No block latency samples in this range.", "", ""))
  }
  let chart = chart_html("Block completions", [raw("completions", "blue", track(table.times, metrics.cells(table, "count")))], block.stepMs, .Count, null, 0.0, null, true, true, true, events, zoom, frame_from, frame_to, min_zoom)
  render_common.widget("block-completions", "Block completions", "", "", chart)
}

type ResourceRow = {name: Str, points_cpu: Float?, cpu_now: Float?, cpu_mean: Float?, cpu_peak: Float?, memory_now: Float?, io_mean: Float?}
type ResourcePoint = {atMs: Int, cpuCores: Float?, memoryBytes: Float?, ioBytesPerSec: Float?}

pure host_services_widget(resources: model.HostServiceResources, services: List[model.Service], params: List[routes.QueryParam]) -> Str {
  if resources.services.is_empty() { return "" }
  var rows: List[ServiceResourceRow] = []
  for service in resources.services {
    let row = ServiceResourceRow(name: service.name, points: service.points, cpu_now: service_data.latest_level(service.points, "cpu"), cpu_mean: service_data.mean_level(service.points, "cpu"), cpu_peak: service_data.peak_level(service.points, "cpu"), memory_now: service_data.latest_level(service.points, "mem"), io_mean: service_data.mean_level(service.points, "io"))
    rows += [row]
  }
  let sorted_rows = rows |> sort-by(desc: true) { |row| row.cpu_mean ?? -1.0 }
  let registered = [service.name for service in services]
  var table: List[Str] = ["<div class=\"table-scroll\" role=\"region\" aria-label=\"Service resource table\"><table class=\"data-table compact\" aria-label=\"Service resources\"><thead><tr><th scope=\"col\">Service</th><th scope=\"col\" class=\"numeric\">CPU now</th><th scope=\"col\" class=\"numeric\">CPU mean</th><th scope=\"col\" class=\"numeric\">CPU peak</th><th scope=\"col\" class=\"numeric\">Memory</th><th scope=\"col\" class=\"numeric\">Disk I/O mean</th></tr></thead><tbody>"]
  for row in sorted_rows {
    let label = html.escape(row.name)
    let name_html = if row.name in registered {
      let href = routes.build_url("/service/" + row.name, routes.time_params(params))
      f"<a class=\"mono\" href=\"{html.escape(href)}\">{label}</a>"
    } else { f"<span class=\"mono\">{label}</span>" }
    let cpu_now = html.escape(charts.cores_value(row.cpu_now ?? -1.0))
    let cpu_mean = html.escape(charts.cores_value(row.cpu_mean ?? -1.0))
    let cpu_peak = html.escape(charts.cores_value(row.cpu_peak ?? -1.0))
    let memory_text = html.escape(format.bytes_text(row.memory_now))
    let io_text = html.escape(format.rate(row.io_mean))
    table += [f"<tr><th scope=\"row\">{name_html}</th><td class=\"numeric\">{cpu_now}</td><td class=\"numeric\">{cpu_mean}</td><td class=\"numeric\">{cpu_peak}</td><td class=\"numeric\">{memory_text}</td><td class=\"numeric\">{io_text}</td></tr>"]
  }
  table += ["</tbody></table></div>"]
  let widget = render_common.widget("service-resources-table", "Resource use by service", "<span class=\"cell-note\">cgroup counters from the host agent; mean and peak over the selected window</span>", "flush", table.join(""))
  var charts_html: List[Str] = []
  for resource in resources.services {
    let times = [point.atMs for point in resource.points]
    let cpu_values = [point.cpuCores for point in resource.points]
    let mem_values = [point.memoryBytes for point in resource.points]
    let io_values = [point.ioBytesPerSec for point in resource.points]
    let chart = chart_html(resource.name + " CPU", [raw(resource.name, "blue", track(times, cpu_values))], resources.stepMs, .Cores, null, 0.0, null, false, true, false, [], null, resources.fromMs, resources.toMs, 60000)
    charts_html += [render_common.widget("", resource.name + " CPU", "", "", chart)]
    let mem_chart = chart_html(resource.name + " memory", [raw(resource.name, "blue", track(times, mem_values))], resources.stepMs, .ByteSize, null, 0.0, null, false, true, false, [], null, resources.fromMs, resources.toMs, 60000)
    charts_html += [render_common.widget("", resource.name + " memory", "", "", mem_chart)]
    let io_chart = chart_html(resource.name + " disk I/O", [raw(resource.name, "blue", track(times, io_values))], resources.stepMs, .Rate, null, 0.0, null, false, true, false, [], null, resources.fromMs, resources.toMs, 60000)
    charts_html += [render_common.widget("", resource.name + " disk I/O", "", "", io_chart)]
  }
  widget + "<section class=\"charts\" aria-label=\"Service resource charts\">" + charts_html.join("") + "</section>"
}

pure compute_events(summary: history_decode.History) -> List[charts.ChartEvent] {
  let table = summary.table
  let reboots = metrics.reboot_times(table.times, metrics.cells(table, "uptimeMs"))
  [charts.ChartEvent(atMs: at, label: "reboot") for at in reboots]
}

## Render the host detail page.
export pure render_host(target: Str, host_id: Str, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse]) -> Result[model.Page, Error] {
  let range = routes.range_of(params)
  let zoom = routes.zoom_of(params)
  let hosts_response = model.lookup(responses, "/api/v1/hosts")
  var hosts_error: Str? = null
  var hosts: List[model.Host] = []
  match hosts_response {
    Ok(response) => {
      match model.read_hosts(response) {
        Ok(found) => { hosts = found }
        Err(failure) => { hosts_error = failure.message }
      }
    }
    Err(failure) => { hosts_error = failure.message }
  }
  var host_record: model.Host? = null
  for host in hosts { if host.hostId == host_id { host_record = host } }
  if hosts_error == null and host_record == null {
    let href = routes.build_url("/", routes.time_params(params))
    let action = f"<a class=\"btn\" href=\"{html.escape(href)}\">Back to hosts</a>"
    let body = [render_common.page_header("Host not found", "", "", ""), render_common.empty_state("Host not found", "The host id is not in this installation, or the directory changed.", action)]
    return Ok(render_common.html_page(200, render_common.page_shell("Host not found", "hosts", target, body, now_ms)))
  }
  let host = host_record ?? model.Host(hostId: host_id, name: host_id, createdAtMs: 0, revoked: false, lastReceivedAtMs: null, online: false, freshness: null, retiredAtMs: null, retiredReason: null, guestOf: null)
  let hist_target = history_target(host_id, params)
  var history_error: Str? = null
  var bundle: history_decode.Bundle? = null
  match model.lookup(responses, hist_target) {
    Ok(response) => {
      match model.read_history_bundle(response) {
        Ok(found) => {
          let required = ["summary", "disks", "nets", "filesystems", "block"]
          var missing = false
          for kind in required { if kind not in found.histories { missing = true } }
          if missing { history_error = "The response did not match the telemetry contract." } else { bundle = found }
        }
        Err(failure) => { history_error = failure.message }
      }
    }
    Err(failure) => { history_error = failure.message }
  }
  var system: model.HostSystem? = null
  var system_error: Str? = null
  match model.lookup(responses, system_target(host_id)) {
    Ok(response) => {
      match model.read_system(response) {
        Ok(found) => { system = found }
        Err(failure) => { system_error = failure.message }
      }
    }
    Err(failure) => { system_error = failure.message }
  }
  var services: List[model.Service] = []
  match model.lookup(responses, "/api/v1/services") {
    Ok(response) => {
      match model.read_services(response) {
        Ok(found) => { services = found }
        Err(_) => {}
      }
    }
    Err(_) => {}
  }
  var resources: model.HostServiceResources? = null
  match model.lookup(responses, resources_target(host_id, params, now_ms)) {
    Ok(response) => {
      match model.read_host_resources(response, host_id) {
        Ok(found) => { resources = found }
        Err(_) => {}
      }
    }
    Err(_) => {}
  }
  let status = format.host_status_label(host, host.lastReceivedAtMs)
  var summary_opt: history_decode.History? = null
  var disks_opt: history_decode.History? = null
  var nets_opt: history_decode.History? = null
  var fs_opt: history_decode.History? = null
  var block_opt: history_decode.History? = null
  var volume: history_decode.Volume? = null
  if bundle != null {
    let loaded = bundle ?? history_decode.Bundle(hostId: host_id, histories: {}, volume: null)
    summary_opt = hostdata.family_of(loaded, "summary")
    disks_opt = hostdata.family_of(loaded, "disks")
    nets_opt = hostdata.family_of(loaded, "nets")
    fs_opt = hostdata.family_of(loaded, "filesystems")
    block_opt = hostdata.family_of(loaded, "block")
    volume = loaded.volume
  }
  let title_name = host.name
  var title_extra_parts: List[Str] = [render_common.host_badge(status)]
  if volume != null {
    let active_volume = volume ?? history_decode.Volume(window: {}, sinceBoot: {}, boundaryLimited: false, uptimeMs: null)
    if let uptime_text = active_volume.uptimeMs {
      let parsed = uptime_text.parse_int() ?? null
      if let millis = parsed {
        let uptime_label = f"Uptime {format.duration_ms(millis.float())}"
        title_extra_parts += [render_common.badge("neutral", uptime_label, false)]
      }
    }
  }
  let memory_total = if summary_opt != null { metrics.last_cell(metrics.cells((summary_opt ?? hostdata.family_of(history_decode.Bundle(hostId: host_id, histories: {}, volume: null), "summary")).table, "mem.total")) } else { null }
  let facts = system_facts_html(system, memory_total)
  let info_icon = render_common.icon("info", 12)
  let info_html = f"<details class=\"info\"><summary class=\"info-button\" aria-label=\"About Host information\">{info_icon}</summary><div class=\"info-panel\"><h3>Host information</h3><div class=\"info-body\">{facts}</div></div></details>"
  title_extra_parts += [info_html]
  var mark = ""
  if system != null { mark = render_common.os_logo(system.os, 17, true, true) }
  var content: List[Str] = [render_common.page_header(title_name, mark, title_extra_parts.join(""), "")]
  if host.retiredAtMs != null {
    let retired_reason = host.retiredReason ?? ""
    let retired_text = f"Retired {format.moment(host.retiredAtMs)}: {retired_reason}. Its history stays here until it expires."
    content += [render_common.notice("info", retired_text)]
  }
  if hosts_error != null {
    let message = hosts_error ?? ""
    content += [render_common.notice("warn", message)]
  }
  if system_error != null {
    let message = system_error ?? ""
    content += [render_common.notice("warn", "Host system details could not be loaded: " + message)]
  }
  if history_error != null or summary_opt == null {
    let message = history_error ?? "The telemetry service could not be reached."
    content += [render_common.error_state("Telemetry could not be loaded", message)]
    return Ok(render_common.html_page(200, render_common.page_shell(title_name, "hosts", target, content, now_ms)))
  }
  let summary = summary_opt ?? hostdata.family_of(history_decode.Bundle(hostId: host_id, histories: {}, volume: null), "summary")
  let disks = disks_opt ?? hostdata.family_of(history_decode.Bundle(hostId: host_id, histories: {}, volume: null), "disks")
  let nets = nets_opt ?? hostdata.family_of(history_decode.Bundle(hostId: host_id, histories: {}, volume: null), "nets")
  let filesystems = fs_opt ?? hostdata.family_of(history_decode.Bundle(hostId: host_id, histories: {}, volume: null), "filesystems")
  let block = block_opt ?? hostdata.family_of(history_decode.Bundle(hostId: host_id, histories: {}, volume: null), "block")
  let table = summary.table
  let frame_from = summary.fromMs
  let frame_to = summary.toMs
  let min_zoom = routes.min_zoom_ms(frame_from, now_ms)
  let events = compute_events(summary)
  if table.rows == 0 {
    let action = if range == "1h" or range == "6h" {
      let href = routes.build_url("/host/" + host_id, routes.with_range(params, "24h"))
      f"<a class=\"btn\" href=\"{html.escape(href)}\">Show 24h</a>"
    } else { "" }
    content += [render_common.widget("samples", "Samples", "", "", render_common.empty_state("No samples were accepted in this range.", "Gaps are not interpolated and missing values never become zero.", action))]
    return Ok(render_common.html_page(200, render_common.page_shell(title_name, "hosts", target, content, now_ms)))
  }
  let host_path = "/host/" + host_id
  let network_analysis = analyze_network(nets)
  let monitors = build_monitors(summary, disks, nets, filesystems, network_analysis, zoom, psi_window(params))
  content += [status_strip_html(monitors, range, params, host_path, zoom, frame_from, frame_to)]
  let partial_cells = metrics.cells(table, "partial")
  if partial_cells |> any { |value| value != null and (value ?? 0.0) == 1.0 } {
    content += [render_common.notice("warn", "Some buckets are partial; gaps are not interpolated.")]
  }
  let reports_pressure = metrics.has(table, "psi")
  let reports_gpu = metrics.has(table, "gpu")
  let reports_power = metrics.has(table, "power")
  if reports_pressure {
    var psi_links: List[Str] = []
    for option in [["10", "10 s"], ["60", "1 min"], ["300", "5 min"]] {
      let value = option[0]
      let label = option[1]
      let href = routes.build_url(host_path, routes.set_param(params, "psi", if value == "300" { null } else { value }))
      let pressed = if psi_window(params) == value { "true" } else { "false" }
      psi_links += [f"<a class=\"segment\" href=\"{html.escape(href)}\" aria-pressed=\"{pressed}\">{html.escape(label)}</a>"]
    }
    let psi_join = psi_links.join("")
    content += [f"<div class=\"pressure-bar\"><span class=\"pressure-bar-label\">Pressure window</span><div class=\"segmented\" role=\"group\" aria-label=\"Pressure average window\">{psi_join}</div></div>"]
  }
  var chart_parts: List[Str] = []
  chart_parts += [cpu_widget(summary, events, params, zoom, frame_from, frame_to, min_zoom)]
  if reports_gpu { chart_parts += [gpu_widget(summary, events, zoom, frame_from, frame_to, min_zoom)] }
  chart_parts += [load_widget(summary, events, zoom, frame_from, frame_to, min_zoom)]
  chart_parts += [memory_widget(summary, events, params, zoom, frame_from, frame_to, min_zoom)]
  if reports_power { chart_parts += [power_widget(summary, events, zoom, frame_from, frame_to, min_zoom)] }
  chart_parts += [filesystems_widget(filesystems, events, zoom, frame_from, frame_to, min_zoom)]
  let net_meta = moved_meta(volume, "netRxBytes", "in", "netTxBytes", "out")
  chart_parts += [network_widget(nets, network_analysis, net_meta, params, host_path, events, zoom, frame_from, frame_to, min_zoom)]
  let disk_meta = moved_meta(volume, "diskReadBytes", "read", "diskWriteBytes", "written")
  chart_parts += [disk_widget(disks, summary, disk_meta, events, zoom, frame_from, frame_to, min_zoom, psi_window(params), range)]
  let reports_block = block.series |> any { |entry| entry.table.rows > 0 }
  if reports_block {
    chart_parts += [block_widget(block, events, zoom, frame_from, frame_to, min_zoom)]
    chart_parts += [block_completions_widget(block, events, zoom, frame_from, frame_to, min_zoom)]
  }
  let chart_join = chart_parts.join("")
  content += [f"<section class=\"charts host host-rows\" aria-label=\"Charts\">{chart_join}</section>"]
  let guest_hosts = [entry for entry in hosts if entry.guestOf == host_id]
  if !guest_hosts.is_empty() {
    var links: List[Str] = []
    for entry in guest_hosts {
      let href = routes.build_url("/host/" + entry.hostId, routes.time_params(params))
      links += [f"<a class=\"link\" href=\"{html.escape(href)}\">{html.escape(entry.name)}</a>"]
    }
    let guest_join = links.join(" ")
    content += [render_common.widget("guests", "Guests", "", "", f"<div class=\"strip-absent-links\">{guest_join}</div>")]
  }
  if resources != null {
    let service_widget = host_services_widget(resources ?? model.HostServiceResources(hostId: host_id, fromMs: 0, toMs: 0, stepMs: 60000, resolution: "1m", services: []), services, params)
    if service_widget != "" { content += [service_widget] }
  }
  if !reports_gpu or !reports_pressure or !reports_block {
    var foot: List[Str] = []
    if !reports_gpu { foot += ["<span id=\"gpu\">GPU utilization is not reported by this host.</span>"] }
    if !reports_pressure { foot += ["<span id=\"pressure\">Pressure stalls are not reported by this host's kernel.</span>"] }
    if !reports_block { foot += ["<span>Block latency is not reported: this agent runs without the optional eBPF probe.</span>"] }
    let foot_join = foot.join("")
    content += [f"<p class=\"host-foot\">{foot_join}</p>"]
  }
  Ok(render_common.html_page(200, render_common.page_shell(title_name, "hosts", target, content, now_ms)))
}
