##! Render the services list from API responses.
use charts
use format
use html
use metrics
use service_data
use model
use render_common
use routes

## List summary target for a service.
export pure service_summary_target(name: Str, params: List[routes.QueryParam], now_ms: Int) -> Str {
  let range = routes.range_of(params)
  let zoom = routes.zoom_of(params)
  let bounds = routes.window_bounds(range, zoom, now_ms)
  f"/api/observe/{name}/external/telemetry/summary?from={bounds.fromMs}&to={bounds.toMs}"
}

## Health history target for a service.
export pure service_health_target(name: Str, params: List[routes.QueryParam], now_ms: Int) -> Str {
  let range = routes.range_of(params)
  let zoom = routes.zoom_of(params)
  let bounds = routes.window_bounds(range, zoom, now_ms)
  f"/api/v1/services/{name}/health?fromMs={bounds.fromMs}&toMs={bounds.toMs}"
}

## Targets loaded once the service list is known.
export pure services_round2_targets(services: List[model.Service], params: List[routes.QueryParam], now_ms: Int) -> List[Str] {
  var names: List[Str] = [service.name for service in services]
  let n = names.len()
  for i in range(n) {
    for j in range(0, n - i - 1) {
      if names[j] > names[j + 1] {
        let temp = names[j]
        names[j] = names[j + 1]
        names[j + 1] = temp
      }
    }
  }
  var targets: List[Str] = []
  for name in names { targets += [service_summary_target(name, params, now_ms)] }
  for name in names {
    var probe = false
    for service in services {
      if service.name == name and service.healthUrl != null { probe = true }
    }
    if probe { targets += [service_health_target(name, params, now_ms)] }
  }
  targets
}

pure summary_for(responses: Map[model.ApiResponse], target: Str, service: Str) -> Result[model.ApplicationSummary, Error] {
  let response = model.lookup(responses, target)?
  let value = model.read_application_summary(response)?
  let _ = service
  Ok(value)
}

pure health_for(responses: Map[model.ApiResponse], target: Str, service: Str) -> Result[model.ServiceHealthHistory, Error] {
  let response = model.lookup(responses, target)?
  model.read_service_health(response, service)
}

## Health bar strip with sparkline and state rail.
export pure health_bars_html(history: model.ServiceHealthHistory, label: Str, compact: Bool) -> Str {
  let bars = history.bars
  let up = service_data.health_uptime(bars)
  let latency = service_data.health_mean_latency(bars)
  var width = 0.0
  var count = 0
  for bar in bars {
    if let mean = bar.meanMs { width = width + mean; count = count + 1 }
  }
  let mean_text = if latency == null { "" } else { format.milliseconds(latency) + " mean" }
  var rail_parts: List[Str] = []
  for bar in bars {
    let state = service_data.bar_state(bar)
    let description = if bar.probes == 0 { f"{format.moment(bar.atMs)}: no probe results" } else {
      let lat = if bar.meanMs == null { "" } else { f", {format.milliseconds(bar.meanMs)} mean" }
      f"{format.moment(bar.atMs)}: {bar.up} of {bar.probes} probes up{lat}"
    }
    rail_parts += [f"<i class=\"{state}\" title=\"{html.escape(description)}\"></i>"]
  }
  let percent_text = if up == null { "no probe results" } else { service_data.uptime_text(up) + " of probes up" }
  let summary = if up == null { "no probes" } else { service_data.uptime_text(up) + " up" }
  let class_name = if compact { "health-bars compact" } else { "health-bars" }
  let rail_html = rail_parts.join("")
  let summary_text = if up == null { "no probes" } else { service_data.uptime_text(up) + " up" }
  let mean_span = if mean_text == "" { "" } else { f"<span class=\"cell-note\">{html.escape(mean_text)}</span>" }
  let label_text = f"{label}: {percent_text} in the selected window"
  f"<div class=\"{class_name}\"><div class=\"health-bar-strip\" role=\"img\" aria-label=\"{html.escape(label_text)}\">{rail_html}</div><div class=\"health-bar-summary\"><span>{html.escape(summary_text)}</span>{mean_span}</div></div>"
}

## Sparkline over probe mean latency with state rail, used in the services table.
export pure health_line_html(history: model.ServiceHealthHistory, label: Str) -> Str {
  let bars = history.bars
  var times: List[Int] = []
  var values: List[Float?] = []
  for bar in bars { times += [bar.atMs]; values += [bar.meanMs] }
  let up = service_data.health_uptime(bars)
  let spark = charts.render_sparkline(charts.SparkSpec(label: label + " probe time", tracks: [charts.SparkTrack(values:, class: "", mirror: false)], times:, window: null, zero_based: true, low: null, high: null, limits: null, health: null, extra_class: ""))
  var rail_parts: List[Str] = []
  for bar in bars { rail_parts += [f"<i class=\"{service_data.bar_state(bar)}\"></i>"] }
  let caption = if up == null { "no" } else { (up ?? 0.0).format(precision: 2) }
  let rail_html = rail_parts.join("")
  let label_text = f"{label}: {caption}% of probes up"
  f"<span class=\"health-line\" role=\"img\" aria-label=\"{html.escape(label_text)}\">{spark}<span class=\"health-rail\">{rail_html}</span></span>"
}

## Proportional result bar with text alternative.
export pure result_bar_html(shares: List[service_data.ResultShare]) -> Str {
  var total = 0
  for share in shares { total = total + share.count }
  var labels: List[Str] = []
  var rects: List[Str] = []
  var offset = 0.0
  for share in shares {
    if share.count <= 0 { continue }
    let pct = if total == 0 { 0.0 } else { share.count.float() / total.float() * 100.0 }
    let label = f"{share.result}: {format.count(share.count.float())} ({format.percent(pct)})"
    labels += [label]
    rects += [f"<rect class=\"result-{html.escape(share.tone)}\" x=\"{offset.format(precision: 2)}\" y=\"0\" width=\"{pct.format(precision: 2)}\" height=\"8\"><title>{html.escape(label)}</title></rect>"]
    offset = offset + pct
  }
  let summary = labels.join(", ")
  let rect_html = rects.join("")
  f"<span class=\"result-bar\" role=\"img\" aria-label=\"{html.escape(summary)}\"><svg viewBox=\"0 0 100 8\" preserveAspectRatio=\"none\" aria-hidden=\"true\">{rect_html}</svg></span>"
}

type ServiceEntry = {service: model.Service, data: model.ApplicationSummary?, work: service_data.WorkOverview?, state: service_data.ServiceState, health: model.ServiceHealthHistory?, health_error: Str?}

pure summary_count(values: List[Float?]) -> Float? {
  var total: Float? = null
  for value in values { if let found = value { total = (total ?? 0.0) + found } }
  total
}

pure services_strip_html(entries: List[ServiceEntry]) -> Str {
  var probed = 0
  var ok_count = 0
  var degraded_count = 0
  var down_count = 0
  var total_work = 0.0
  var failures = 0.0
  var issues = 0
  var issue_services = 0
  var traffic_tracks: List[metrics.Track] = []
  var failure_tracks: List[metrics.Track] = []
  for entry in entries {
    if entry.service.healthUrl != null {
      probed = probed + 1
      let status = entry.service.health?.status ?? ""
      if status == "ok" { ok_count = ok_count + 1 } else if status == "degraded" { degraded_count = degraded_count + 1 } else if status == "down" { down_count = down_count + 1 }
    }
    if entry.work != null {
      let work = entry.work ?? service_data.WorkOverview(http: false, events: 0, count: 0, failures: 0, mean_ms: null, max_ms: null, traffic: metrics.Track(times: [], values: []), failure_track: metrics.Track(times: [], values: []), mean_track: metrics.Track(times: [], values: []))
      total_work = total_work + work.count.float()
      failures = failures + work.failures.float()
      traffic_tracks += [work.traffic]
      failure_tracks += [work.failure_track]
    }
    if entry.data != null {
      let count = (entry.data ?? model.ApplicationSummary(fromMs: 0, toMs: 0, stepMs: 1, totals: null, openIssues: 0, buckets: [], operations: [], moreOperations: false)).openIssues
      issues = issues + count
      if count > 0 { issue_services = issue_services + 1 }
    }
  }
  let quiet = probed - ok_count - degraded_count - down_count
  var answer_parts: List[Str] = []
  if down_count > 0 { answer_parts += [f"{down_count} down"] }
  if degraded_count > 0 { answer_parts += [f"{degraded_count} degraded"] }
  if quiet > 0 { answer_parts += [f"{quiet} not probed yet"] }
  let answering = if answer_parts.is_empty() { "all answering" } else { answer_parts.join(", ") }
  let up_health = if down_count > 0 { "critical" } else if degraded_count > 0 { "elevated" } else if ok_count > 0 { "ok" } else { null }
  let fail_pct = if total_work == 0.0 { null } else { failures / total_work * 100.0 }
  let fail_health = if total_work == 0.0 { null } else { format.failing_health(failures, total_work) }
  let traffic_track = metrics.sum_tracks(traffic_tracks)
  let traffic_spark = if traffic_track.times.is_empty() { "" } else { charts.render_sparkline(charts.SparkSpec(label: "All work", tracks: [charts.SparkTrack(values: traffic_track.values, class: "", mirror: false)], times: traffic_track.times, window: null, zero_based: true, low: null, high: null, limits: null, health: null, extra_class: "")) }
  let failure_track = metrics.sum_tracks(failure_tracks)
  let failure_spark = if failures == 0.0 or failure_track.times.is_empty() { "" } else { charts.render_sparkline(charts.SparkSpec(label: "All failures", tracks: [charts.SparkTrack(values: failure_track.values, class: "viz-critical", mirror: false)], times: failure_track.times, window: null, zero_based: true, low: null, high: null, limits: null, health: null, extra_class: "")) }
  let cells: List[render_common.SummaryCell] = [
    render_common.SummaryCell(label: "Up", value: f"{ok_count} of {probed}", detail: answering, health: up_health, trend: "", href: null),
    render_common.SummaryCell(label: "Work", value: format.count(total_work), detail: "requests and events", health: null, trend: traffic_spark, href: null),
    render_common.SummaryCell(label: "Failing", value: format.percent(fail_pct), detail: f"{format.count(failures)} of {format.count(total_work)}", health: fail_health, trend: failure_spark, href: null),
    render_common.SummaryCell(label: "Open issues", value: format.count(issues.float()), detail: f"in {issue_services} services", health: null, trend: "", href: null)
  ]
  render_common.summary_strip("All services", cells)
}

pure state_tone(state: Str?) -> Str {
  if state == "critical" { "bad" } else if state == "elevated" { "warn" } else if state == "ok" { "ok" } else { "neutral" }
}

pure failures_per_minute(work: service_data.WorkOverview, step_ms: Int) -> List[Float?] {
  [if value == null { null } else { (value ?? 0.0) * 60000.0 / step_ms.float() } for value in work.failure_track.values]
}

pure service_row_html(entry: ServiceEntry, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse]) -> Str {
  let service = entry.service
  let state = entry.state
  let href = routes.build_url("/service/" + service.name, routes.time_params(params))
  let tone = state_tone(state.health)
  let note_class = if state.health == "critical" { " text-critical" } else if state.health == "elevated" { " text-elevated" } else { "" }
  let tones = if state.health == "critical" { "bad" } else if state.health == "elevated" { "warn" } else if state.health == "ok" { "ok" } else { "neutral" }
  var health_cell = ""
  if service.healthUrl == null {
    health_cell = "<span class=\"trend-none\">Not probed</span>"
  } else if entry.health != null {
    let history = entry.health ?? model.ServiceHealthHistory(service: service.name, fromMs: 0, toMs: 0, stepMs: 1, bars: [])
    let up = service_data.health_uptime(history.bars)
    let latency = service_data.health_mean_latency(history.bars)
    let up_text = if up == null { format.ONE } else { service_data.uptime_text(up) }
    health_cell = health_line_html(history, service.name) + f"<div class=\"trend-read\"><b>{html.escape(up_text)}</b><span class=\"cell-note\">up</span><span class=\"trend-end\">{html.escape(format.elapsed(latency))}</span></div>"
  } else {
    let message = entry.health_error ?? ""
    health_cell = f"<span class=\"trend-none\">{html.escape(message)}</span>"
  }
  var work_cells = ""
  if entry.work == null {
    let message = if entry.data != null { "No work reported" } else { "Work could not be read" }
    work_cells = f"<td colspan=\"3\"><span class=\"trend-none\">{html.escape(message)}</span></td>"
  } else {
    let work = entry.work ?? service_data.WorkOverview(http: false, events: 0, count: 0, failures: 0, mean_ms: null, max_ms: null, traffic: metrics.Track(times: [], values: []), failure_track: metrics.Track(times: [], values: []), mean_track: metrics.Track(times: [], values: []))
    let data = entry.data ?? model.ApplicationSummary(fromMs: 0, toMs: 0, stepMs: 15000, totals: null, openIssues: 0, buckets: [], operations: [], moreOperations: false)
    var tracks: List[charts.SparkTrack] = [charts.SparkTrack(values: work.traffic.values, class: "", mirror: false)]
    if work.failures > 0 {
      tracks += [charts.SparkTrack(values: failures_per_minute(work, data.stepMs), class: "viz-critical", mirror: false)]
    }
    let work_spark = charts.render_sparkline(charts.SparkSpec(label: service.name + " work", tracks:, times: work.traffic.times, window: null, zero_based: true, low: null, high: null, limits: null, health: null, extra_class: ""))
    let shares = if data.totals != null { service_data.summary_shares(data.totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)) } else { [] }
    let work_kind = if work.http { "requests" } else { "events" }
    let failure_pct = if work.count == 0 { null } else { work.failures.float() / work.count.float() * 100.0 }
    let failure_health = if work.count == 0 { null } else { format.failing_health(work.failures.float(), work.count.float()) }
    let failure_class = if state.health != "ok" and failure_health != "ok" { "text-critical" } else { "" }
    let failure_note = if work.failures == 0 { "failed" } else { f"failed, {format.count(work.failures.float())}" }
    let result_chip = result_bar_html(shares)
    let mean_spark = charts.render_sparkline(charts.SparkSpec(label: service.name + " mean time", tracks: [charts.SparkTrack(values: work.mean_track.values, class: "", mirror: false)], times: work.mean_track.times, window: null, zero_based: true, low: null, high: null, limits: null, health: null, extra_class: ""))
    let time_cell = f"<span class=\"trend-plot\">{mean_spark}</span><div class=\"trend-read\"><b>{html.escape(format.elapsed(work.mean_ms))}</b><span class=\"cell-note\">longest {html.escape(format.elapsed(work.max_ms))}</span></div>"
    work_cells = f"<td><span class=\"trend-plot\">{work_spark}</span><div class=\"trend-read\"><b>{html.escape(format.count(work.count.float()))}</b><span class=\"cell-note\">{work_kind}</span></div></td><td><span class=\"trend-track\">{result_chip}</span><div class=\"trend-read\"><b class=\"{failure_class}\">{html.escape(format.percent(failure_pct))}</b><span class=\"cell-note\">{html.escape(failure_note)}</span></div></td><td>{time_cell}</td>"
  }
  let deployed_at = if service.latestStatus == "available" and service.latestDeployment != null { (service.latestDeployment ?? model.MarkerDeployment(id: "", atMs: 0, source: "", message: null, versions: [], deferred: false)).atMs } else { null }
  let deployed_text = if deployed_at == null { format.ONE } else { format.age(deployed_at, now_ms) }
  f"<tr><td><div class=\"service-cell\"><span class=\"status-dot tone-{tones}\" aria-hidden=\"true\"></span><div><a class=\"entity-name\" href=\"{html.escape(href)}\">{html.escape(service.name)}</a><span class=\"cell-note trend-line{note_class}\">{html.escape(state.note)}</span></div></div></td><td>{health_cell}</td>{work_cells}<td><span class=\"trend-track service-deployed\">{html.escape(deployed_text)}</span></td></tr>"
}

## Render the services list page.
export pure render_services(target: Str, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse]) -> Result[model.Page, Error] {
  let list_response = model.lookup(responses, "/api/v1/services")?
  let list_result = model.read_services(list_response)
  if list_result is Err(_) {
    let message = match list_result { Err(e) => e.message, Ok(_) => "" }
    let body = [render_common.page_header("Services", "", "", ""), render_common.error_state("Telemetry could not be loaded", message)]
    return Ok(render_common.html_page(200, render_common.page_shell("Services", "services", target, body, now_ms)))
  }
  let services = match list_result { Ok(found) => found, Err(_) => [] }
  var sorted_services = services
  let n = sorted_services.len()
  for i in range(n) {
    for j in range(0, n - i - 1) {
      if sorted_services[j].name > sorted_services[j + 1].name {
        let temp = sorted_services[j]
        sorted_services[j] = sorted_services[j + 1]
        sorted_services[j + 1] = temp
      }
    }
  }
  var entries: List[ServiceEntry] = []
  var work_error: Str? = null
  for service in sorted_services {
    let summary_target = service_summary_target(service.name, params, now_ms)
    var data: model.ApplicationSummary? = null
    var work: service_data.WorkOverview? = null
    match summary_for(responses, summary_target, service.name) {
      Ok(found) => {
        data = found
        match service_data.application_overview(found) {
          Ok(overview) => { work = overview }
          Err(failure) => { if work_error == null { work_error = failure.message } }
        }
      }
      Err(failure) => { if work_error == null { work_error = failure.message } }
    }
    var history: model.ServiceHealthHistory? = null
    var health_error: Str? = null
    if service.healthUrl != null {
      let h_target = service_health_target(service.name, params, now_ms)
      match health_for(responses, h_target, service.name) {
        Ok(found) => { history = found }
        Err(failure) => { health_error = failure.message }
      }
    }
    entries += [ServiceEntry(service:, data:, work:, state: service_data.service_state(service, work), health: history, health_error:)]
  }
  let m = entries.len()
  for i in range(m) {
    for j in range(0, m - i - 1) {
      let left = entries[j]
      let right = entries[j + 1]
      let left_events = if left.work != null { (left.work ?? service_data.WorkOverview(http: false, events: 0, count: 0, failures: 0, mean_ms: null, max_ms: null, traffic: metrics.Track(times: [], values: []), failure_track: metrics.Track(times: [], values: []), mean_track: metrics.Track(times: [], values: []))).events } else { 0 }
      let right_events = if right.work != null { (right.work ?? service_data.WorkOverview(http: false, events: 0, count: 0, failures: 0, mean_ms: null, max_ms: null, traffic: metrics.Track(times: [], values: []), failure_track: metrics.Track(times: [], values: []), mean_track: metrics.Track(times: [], values: []))).events } else { 0 }
      let swap = if left.state.rank != right.state.rank { left.state.rank > right.state.rank } else if left_events != right_events { left_events < right_events } else { left.service.name > right.service.name }
      if swap {
        let temp = entries[j]
        entries[j] = entries[j + 1]
        entries[j + 1] = temp
      }
    }
  }
  var content: List[Str] = [render_common.page_header("Services", "", "", "")]
  if work_error != null {
    let message = work_error ?? ""
    content += [render_common.notice("warn", "Some work could not be read: " + message)]
  }
  if services.is_empty() {
    content += [render_common.widget("", "Services", "", "", render_common.empty_state("No services are configured.", "Create one with statsctl service create; see docs/operations.md.", ""))]
  } else {
    content += [services_strip_html(entries)]
    var rows: List[Str] = []
    for entry in entries { rows += [service_row_html(entry, params, now_ms, responses)] }
    let row_html = rows.join("")
    let body = f"<div class=\"table-scroll trend-table services-trends\" role=\"region\" aria-label=\"Services table\"><table class=\"data-table\" aria-label=\"Services\"><thead><tr><th>Service</th><th>Health check</th><th>Work</th><th>Results</th><th>Time</th><th>Deployed</th></tr></thead><tbody>{row_html}</tbody></table></div>"
    content += [render_common.widget("", "Services", "", "flush", body)]
  }
  Ok(render_common.html_page(200, render_common.page_shell("Services", "services", target, content, now_ms)))
}
