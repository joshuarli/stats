##! Render the service detail page with overview, resources, deployments, errors and signals.
use charts
use format
use html
use metrics
use model
use render_common
use render_services
use routes
use service_data

## Section selected by query parameters or legacy detail links.
export pure section_of(params: List[routes.QueryParam]) -> Str {
  if let value = routes.param(params, "section") {
    if value in ["overview", "resources", "deploys", "errors", "signals"] { return value }
  }
  if routes.param(params, "deployment") != null { return "deploys" }
  if routes.param(params, "issue") != null { return "errors" }
  "overview"
}

## Issue state filter from query parameters.
export pure issue_state_of(params: List[routes.QueryParam]) -> Str {
  if (routes.param(params, "issues") ?? "") == "resolved" { "resolved" } else { "open" }
}

## Valid introduced-version filter.
export pure introduced_of(params: List[routes.QueryParam]) -> Str? {
  if let value = routes.param(params, "introduced") {
    if rx"\A[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}\z".matches(value) { return value }
  }
  null
}

## Issues list target URL.
export pure issues_target(service: Str, params: List[routes.QueryParam], limit: Int) -> Str {
  let state = issue_state_of(params)
  var target = f"/api/observe/{service}/issues?state={state}&limit={limit}"
  if let introduced = introduced_of(params) {
    target = target + "&introducedIn=" + routes.url_encode(introduced)
  }
  target
}

## Occurrences target URL for one issue fingerprint.
export pure occurrences_target(service: Str, fingerprint: Str) -> Str {
  f"/api/observe/{service}/issues/{fingerprint}/occurrences?limit=100"
}

pure newest_window_start(summary: model.ApplicationSummary, capacity: Int) -> Int {
  var ordered = summary.buckets
  let n = ordered.len()
  for i in range(n) {
    for j in range(0, n - i - 1) {
      if ordered[j].atMs < ordered[j + 1].atMs {
        let temp = ordered[j]
        ordered[j] = ordered[j + 1]
        ordered[j + 1] = temp
      }
    }
  }
  var start = if ordered.is_empty() { summary.fromMs } else { ordered[0].atMs }
  var events = 0
  for bucket in ordered {
    events = events + bucket.events
    if events > capacity { return start }
    start = bucket.atMs
  }
  summary.fromMs
}

## Events target URL computed from a summary window.
export pure events_target(service: Str, summary: model.ApplicationSummary) -> Str {
  let from = newest_window_start(summary, 5000)
  f"/api/observe/{service}/external?from={from}&to={summary.toMs}&limit=5000&frames=0"
}

## Comparison window matching the selected time range.
export pure comparison_window(range: Str) -> Str {
  match range {
    "1h" => "1h"
    "6h" => "6h"
    "24h" => "24h"
    else => "24h"
  }
}

## Deployment comparison target URL.
export pure comparison_target(service: Str, deployment_id: Str, range: Str) -> Str {
  f"/api/v1/services/{service}/deployments/{deployment_id}/comparison?window={comparison_window(range)}"
}

## Selected deployment id from history and parameters.
export pure selected_deployment(params: List[routes.QueryParam], history: model.DeploymentHistory) -> Str? {
  let requested = routes.param(params, "deployment")
  if let id = requested {
    for deployment in history.deployments {
      if deployment.id == id { return id }
    }
  }
  if history.deployments.is_empty() { return null }
  history.deployments[0].id
}

## Selected issue fingerprint from the list and parameters.
export pure selected_issue(params: List[routes.QueryParam], page: model.IssuePage) -> Str? {
  let requested = routes.param(params, "issue")
  if let id = requested {
    for issue in page.items {
      if issue.fingerprint == id { return id }
    }
  }
  if page.items.is_empty() { return null }
  page.items[0].fingerprint
}

type AppView = {id: Str, service: Str, atMs: Int, operation: Str, outcome: Str, durationMs: Int, work: Map[Float], release: Str, errorCode: Str?, message: Str?, result: Str, tone: Str, failed: Bool}
type EventResultFields = {result: Str, tone: Str, failed: Bool}
type OperationRow = {operation: Str, items: List[AppView], count: Int, failed: Int, median: Float, p95: Float, shares: List[service_data.ResultShare]}

pure event_result(record: model.AppEvent) -> EventResultFields {
  let status = if "http_status" in record.work { record.work.get("http_status") ?? null } else { null }
  let exit_code = if "exit_code" in record.work { record.work.get("exit_code") ?? null } else { null }
  let code = record.errorCode ?? ""
  let failed = record.outcome != "ok" and record.outcome != "cancelled"
  if status != null {
    let value = status ?? 0.0
    let tone = if value >= 500.0 { "critical" } else if value >= 400.0 { "violet" } else if value >= 300.0 { "aqua" } else { "blue" }
    let whole = value.round() ?? 0
    let result = if value == whole.float() { f"{whole}" } else { format.number_text(value) }
    return EventResultFields(result:, tone:, failed: value >= 500.0)
  }
  if code == "exit.memory_limit" { return EventResultFields(result: "out of memory", tone: "critical", failed:) }
  if code == "admission.refused" { return EventResultFields(result: "refused", tone: "critical", failed:) }
  if code == "exit.unrecorded" { return EventResultFields(result: "exit unknown", tone: "ghost", failed:) }
  if exit_code != null {
    let value = exit_code ?? 0.0
    let tone = if value == 0.0 { "blue" } else { "serious" }
    let exit_label = f"exit {(value.round() ?? 0)}"
    return EventResultFields(result: exit_label, tone:, failed:)
  }
  if record.outcome == "ok" { return EventResultFields(result: "ok", tone: "blue", failed: false) }
  let result = if code != "" { code } else { record.outcome }
  let tone = if record.outcome == "cancelled" { "ghost" } else { "critical" }
  EventResultFields(result:, tone:, failed:)
}

pure to_view(record: model.AppEvent) -> AppView {
  let result = event_result(record)
  AppView(id: record.id, service: record.service, atMs: record.atMs, operation: record.operation, outcome: record.outcome, durationMs: record.durationMs, work: record.work, release: record.release, errorCode: record.errorCode, message: record.diagnosticMessage, result: result.result, tone: result.tone, failed: result.failed)
}

pure operation_label(operation: Str) -> Str {
  let match_http = rx"\Ahttp\.([a-z]+)\.(.+)\z".captures(operation)
  if !match_http.is_empty() {
    return match_http[1].upper() + " " + match_http[2].replace("-", with: " ")
  }
  operation.replace(".", with: " ").replace("_", with: " ")
}

pure filter_events(events: List[AppView], params: List[routes.QueryParam]) -> List[AppView] {
  let result_filter = routes.param(params, "result")
  let operation_filter = routes.param(params, "operation")
  var out: List[AppView] = []
  for event in events {
    if result_filter != null and event.result != result_filter { continue }
    if operation_filter != null and event.operation != operation_filter { continue }
    out += [event]
  }
  out
}

pure event_shares(events: List[AppView]) -> List[service_data.ResultShare] {
  let items = [service_data.EventResult(result: event.result, tone: event.tone) for event in events]
  service_data.event_result_shares(items)
}

pure bucket_values(summary: model.ApplicationSummary, field: Str) -> List[Float?] {
  let span = summary.toMs - summary.fromMs
  let count = if span <= 0 { 0 } else { (span + summary.stepMs - 1) / summary.stepMs }
  var by_time: Map[model.SummaryBucket] = {}
  for bucket in summary.buckets { by_time[f"{bucket.atMs}"] = bucket }
  var values: List[Float?] = []
  for i in range(count) {
    let at = summary.fromMs + i * summary.stepMs
    let key = f"{at}"
    if key not in by_time { values += [null]; continue }
    let bucket = by_time.get(key)?
    if field == "events" { values += [bucket.events.float()] } else if field == "failed" { values += [bucket.failed.float()] } else if field == "2xx" { values += [if bucket.requests == 0 { null } else { bucket.status2xx.float() }] } else if field == "3xx" { values += [if bucket.requests == 0 { null } else { bucket.status3xx.float() }] } else if field == "4xx" { values += [if bucket.requests == 0 { null } else { bucket.status4xx.float() }] } else if field == "5xx" { values += [if bucket.requests == 0 { null } else { bucket.status5xx.float() }] } else if field == "mean" { values += [if bucket.events == 0 { null } else { bucket.durationMsSum / bucket.events.float() }] } else { values += [if bucket.events == 0 { null } else { bucket.durationMsMax }] }
  }
  values
}

pure grid_times(summary: model.ApplicationSummary) -> List[Int] {
  let span = summary.toMs - summary.fromMs
  let count = if span <= 0 { 0 } else { (span + summary.stepMs - 1) / summary.stepMs }
  var times: List[Int] = []
  for i in range(count) { times += [summary.fromMs + i * summary.stepMs] }
  times
}

pure raw_from_summary(label: Str, color: Str, summary: model.ApplicationSummary, field: Str, scored: Bool) -> charts.RawSeries {
  charts.RawSeries(label:, color:, track: metrics.Track(times: grid_times(summary), values: bucket_values(summary, field)), scored:, dashed: false, mirror: false, join_gaps: false)
}

pure work_chart_html(label: Str, series: List[charts.RawSeries], summary: model.ApplicationSummary, format_kind: charts.Format, zoom: metrics.Zoom?, min_zoom: Int) -> Str {
  let spec = charts.build_chart(label, label, series, summary.stepMs, format_kind, null, 0.0, null, false, true, false, [], zoom, summary.fromMs, summary.toMs, min_zoom)
  charts.render_chart(spec)
}

pure health_widget(history: model.ServiceHealthHistory, zoom: metrics.Zoom?, min_zoom: Int) -> Str {
  let bars = history.bars
  var times: List[Int] = []
  var values: List[Float?] = []
  for bar in bars { times += [bar.atMs]; values += [bar.meanMs] }
  let track = metrics.Track(times:, values:)
  let series = [charts.RawSeries(label: "probe time", color: "blue", track:, scored: true, dashed: false, mirror: false, join_gaps: false)]
  let chart = charts.render_chart(charts.build_chart("Probe time", "Probe time", series, history.stepMs, .Elapsed, null, 0.0, null, true, true, false, [], zoom, history.fromMs, history.toMs, min_zoom))
  let up = service_data.health_uptime(bars)
  let meta = if up == null { "" } else { f"<span class=\"cell-note\">{html.escape(service_data.uptime_text(up))} up</span>" }
  render_common.widget("health-check", "Health check", meta, "", chart)
}

pure event_plot_svg(events: List[AppView], summary: model.ApplicationSummary) -> Str {
  let width = 600.0
  let height = 200.0
  let bars_h = 64.0
  let dots_top = 84.0
  let span = if summary.toMs <= summary.fromMs { 1 } else { summary.toMs - summary.fromMs }
  let tones = ["blue", "aqua", "ghost", "violet", "serious", "critical"]
  var counts: Map[Int] = {}
  var bucket_totals: List[Int] = [0 for _ in range(72)]
  var max_bucket = 1
  for event in events {
    let bucket = (((event.atMs - summary.fromMs).float() / span.float()) * 72.0).floor() ?? 0
    let clamped = if bucket < 0 { 0 } else if bucket > 71 { 71 } else { bucket }
    let key = f"{clamped}:{event.tone}"
    let next = (counts.get(key) ?? 0) + 1
    counts[key] = next
    bucket_totals[clamped] = bucket_totals[clamped] + 1
    if bucket_totals[clamped] > max_bucket { max_bucket = bucket_totals[clamped] }
  }
  var max_ms = 1000.0
  var min_ms = 1000.0
  for event in events {
    let ms = event.durationMs.float()
    if ms > max_ms { max_ms = ms }
    if ms > 0.0 and ms < min_ms { min_ms = ms }
  }
  let top = max_ms.log(10.0) + 0.12
  let bottom = min_ms.log(10.0) - 0.35
  let slot = width / 72.0
  var parts: List[Str] = [f"<svg class=\"event-plot-svg\" viewBox=\"0 0 600 200\" preserveAspectRatio=\"none\" role=\"img\" aria-label=\"Events by time and duration\">"]
  for b in range(72) {
    let total = bucket_totals[b]
    if total == 0 { continue }
    var base = bars_h
    for tone in tones {
      let value = counts.get(f"{b}:{tone}") ?? 0
      if value <= 0 { continue }
      let tall = value.float() / max_bucket.float() * (bars_h - 4.0)
      parts += [f"<rect class=\"event-bucket result-{html.escape(tone)}\" x=\"{(b.float() * slot + 0.5).format(precision: 2)}\" y=\"{(base - tall).format(precision: 2)}\" width=\"{(slot - 1.5).format(precision: 2)}\" height=\"{tall.format(precision: 2)}\"></rect>"]
      base = base - tall
    }
  }
  for event in events {
    let x = ((event.atMs - summary.fromMs).float() / span.float() * width).format(precision: 2)
    let ms = event.durationMs.float()
    let log_ms = if ms > 0.0 { ms.log(10.0) } else { -3.0 }
    let y_frac = if top <= bottom { 0.5 } else { (log_ms - bottom) / (top - bottom) }
    let clamped = if y_frac < 0.0 { 0.0 } else if y_frac > 1.0 { 1.0 } else { y_frac }
    let y = dots_top + (1.0 - clamped) * (height - dots_top - 8.0)
    parts += [f"<circle class=\"event-dot result-{html.escape(event.tone)}\" cx=\"{x}\" cy=\"{y.format(precision: 2)}\" r=\"2.5\"></circle>"]
  }
  for i in range(5) {
    let _ = i
  }
  parts += ["</svg>"]
  parts.join("")
}

pure memory_html(event: AppView) -> Str {
  let used = if "peak_bytes" in event.work { event.work.get("peak_bytes") ?? null } else { null }
  let granted = if "granted_bytes" in event.work { event.work.get("granted_bytes") ?? null } else { null }
  if used == null or granted == null or (granted ?? 0.0) == 0.0 { return "" }
  let share = (used ?? 0.0) / (granted ?? 1.0)
  let tone = if share >= 0.95 { "bad" } else if share >= 0.85 { "warn" } else { "ok" }
  let pct = (share * 100.0).format(precision: 2)
  let pct_text = format.percent(share * 100.0)
  f"<div class=\"capacity\"><svg class=\"capacity-track\" height=\"8\" viewBox=\"0 0 100 8\" preserveAspectRatio=\"none\" aria-hidden=\"true\"><rect class=\"capacity-bg\" x=\"0\" y=\"0\" width=\"100\" height=\"8\" rx=\"4\"></rect><rect class=\"capacity-fill tone-{tone}\" x=\"0\" y=\"0\" width=\"{pct}\" height=\"8\" rx=\"4\"></rect></svg><div class=\"capacity-label\"><strong>{html.escape(pct_text)}</strong><span>of {html.escape(format.bytes_text(granted))} memory</span></div></div>"
}

pure amount_text(key: Str, value: Float) -> Str {
  if key.ends_with("_bytes") { return format.bytes_text(value) }
  if key.ends_with("_kib") { return format.bytes_text(value * 1024.0) }
  if key.ends_with("_ms") { return format.elapsed(value) }
  if key.ends_with("_us") { return format.elapsed(value / 1000.0) }
  format.number_text(value, 3)
}

pure fact_key(key: Str) -> Str {
  match key {
    "read_bytes" => "Read"
    "written_bytes" => "Written"
    "waited_ms" => "Queued"
    else => key.replace("_", with: " ")
  }
}

pure event_inspector_html(event: AppView, shown: List[AppView], params: List[routes.QueryParam], service: Str, index: Int) -> Str {
  let operation = event.operation
  var same: List[AppView] = []
  for item in shown { if item.operation == operation { same += [item] } }
  var slower = 0
  for item in same {
    if item.durationMs < event.durationMs { slower = slower + 1 }
  }
  let slower_pct = if same.is_empty() { 0 } else { (slower.float() * 100.0 / same.len().float()).round() ?? 0 }
  var alike = 0
  for item in shown { if item.result == event.result { alike = alike + 1 } }
  let previous_id = if index > 0 { shown[index - 1].id } else { "" }
  let next_id = if index < shown.len() - 1 { shown[index + 1].id } else { "" }
  var prev_href = routes.build_url(f"/service/{service}", routes.set_param(params, "event", if previous_id == "" { null } else { previous_id }))
  var next_href = routes.build_url(f"/service/{service}", routes.set_param(params, "event", if next_id == "" { null } else { next_id }))
  var prev_disabled = index <= 0
  var next_disabled = index >= shown.len() - 1
  var out: List[Str] = []
  out += [f"<div class=\"event-inspect-head\"><b><i class=\"result-swatch result-{html.escape(event.tone)}\"></i>{html.escape(event.result)}</b><span class=\"event-steps\">"]
  let prev_label = "Earlier event"
  let next_label = "Later event"
  if prev_disabled { out += [f"<span class=\"event-step is-disabled\" aria-label=\"{prev_label}\">‹</span>"] } else { out += [f"<a class=\"event-step\" href=\"{html.escape(prev_href)}\" aria-label=\"{prev_label}\">‹</a>"] }
  out += [f"<span class=\"cell-note\">{format.count((index + 1).float())} of {format.count(shown.len().float())}</span>"]
  if next_disabled { out += [f"<span class=\"event-step is-disabled\" aria-label=\"{next_label}\">›</span>"] } else { out += [f"<a class=\"event-step\" href=\"{html.escape(next_href)}\" aria-label=\"{next_label}\">›</a>"] }
  out += ["</span></div>"]
  let op_label = operation_label(event.operation)
  let when_text = f"{op_label}, {format.date_time(event.atMs)}"
  out += [f"<span class=\"cell-note\">{html.escape(when_text)}</span>"]
  if event.message != null {
    let msg = event.message ?? ""
    out += [f"<p class=\"event-message\">{html.escape(msg)}</p>"]
  }
  out += [memory_html(event)]
  out += ["<dl class=\"event-facts\">"]
  out += [f"<div><dt>Took</dt><dd>{html.escape(format.elapsed(event.durationMs.float()))}</dd></div>"]
  if same.len() >= 10 {
    out += [f"<div><dt>Slower than</dt><dd>{slower_pct}% of these</dd></div>"]
  }
  let skip_keys = ["requested_bytes", "http_status", "exit_code", "peak_bytes", "granted_bytes"]
  for key in event.work.keys() {
    if key in skip_keys { continue }
    let value = event.work.get(key)?
    let label = fact_key(key)
    let amount = amount_text(key, value)
    out += [f"<div><dt>{html.escape(label)}</dt><dd>{html.escape(amount)}</dd></div>"]
  }
  out += [f"<div><dt>Release</dt><dd class=\"event-release\" title=\"{html.escape(event.release)}\">{html.escape(event.release)}</dd></div>"]
  out += ["</dl>"]
  var actions: List[Str] = []
  if routes.param(params, "result") == null {
    let href = routes.build_url(f"/service/{service}", routes.set_param(params, "result", event.result))
    actions += [f"<a class=\"link\" href=\"{html.escape(href)}\">All {format.count(alike.float())} with {html.escape(event.result)}</a>"]
  }
  if routes.param(params, "operation") == null {
    let href = routes.build_url(f"/service/{service}", routes.set_param(params, "operation", event.operation))
    actions += [f"<a class=\"link\" href=\"{html.escape(href)}\">All {format.count(same.len().float())} of {html.escape(op_label)}</a>"]
  }
  let zoom_from = event.atMs - event.durationMs - 300000
  let zoom_to = event.atMs + 300000
  let zoom_target = routes.set_param(params, "from", f"{zoom_from}")
  let zoom_target2 = routes.set_param(zoom_target, "to", f"{zoom_to}")
  let zoom_href = routes.build_url(f"/service/{service}", zoom_target2)
  actions += [f"<a class=\"link\" href=\"{html.escape(zoom_href)}\">Zoom page to this event</a>"]
  let actions_join = actions.join("")
  out += [f"<div class=\"event-actions\">{actions_join}</div>"]
  out.join("")
}

pure event_table_html(events: List[AppView], summary: model.ApplicationSummary) -> Str {
  let span = summary.toMs - summary.fromMs
  var rows: List[Str] = []
  for event in events {
    rows += [f"<tr data-at=\"{event.atMs}\"><th scope=\"row\">{html.escape(format.axis_time(event.atMs, span))}</th><td>{html.escape(event.result)}</td><td>{html.escape(operation_label(event.operation))}</td><td>{html.escape(format.elapsed(event.durationMs.float()))}</td></tr>"]
  }
  let row_html = rows.join("")
  f"<details class=\"chart-data\"><summary>Event data table</summary><div class=\"table-scroll\"><table class=\"data-table compact\" aria-label=\"Events data\"><thead><tr><th scope=\"col\">Time</th><th scope=\"col\">Result</th><th scope=\"col\">Operation</th><th scope=\"col\">Duration</th></tr></thead><tbody>{row_html}</tbody></table></div></details>"
}

pure quantile(sorted: List[Float], share: Float) -> Float {
  if sorted.is_empty() { return 0.0 }
  let raw = (sorted.len().float() * share).floor() ?? 0
  let index = if raw > sorted.len() - 1 { sorted.len() - 1 } else { raw }
  sorted[index]
}

pure results_by_operation_html(events: List[AppView], params: List[routes.QueryParam], service: Str) -> Str {
  var groups: Map[List[AppView]] = {}
  var order: List[Str] = []
  for event in events {
    let key = event.operation
    if key not in groups { order += [key]; groups[key] = [] }
    var current = groups.get(key) ?? []
    current += [event]
    groups[key] = current
  }
  var rows: List[OperationRow] = []
  for key in order {
    let items = groups.get(key)?
    var times: List[Float] = [event.durationMs.float() for event in items]
    let n = times.len()
    for i in range(n) {
      for j in range(0, n - i - 1) {
        if times[j] > times[j + 1] { let t = times[j]; times[j] = times[j + 1]; times[j + 1] = t }
      }
    }
    let median = quantile(times, 0.5)
    let p95 = quantile(times, 0.95)
    let failed = [event for event in items if event.failed].len()
    let shares = event_shares(items)
    rows += [OperationRow(operation: key, items:, count: items.len(), failed:, median:, p95:, shares:)]
  }
  let m = rows.len()
  for i in range(m) {
    for j in range(0, m - i - 1) {
      let left = rows[j]
      let right = rows[j + 1]
      if right.count > left.count or (right.count == left.count and left.operation > right.operation) {
        let temp = rows[j]
        rows[j] = rows[j + 1]
        rows[j + 1] = temp
      }
    }
  }
  var body: List[Str] = []
  for row in rows {
    let op_href = routes.build_url(f"/service/{service}", routes.set_param(params, "operation", row.operation))
    let failed_html = if row.failed == 0 { "<td class=\"numeric cell-note\">0</td>" } else { f"<td class=\"numeric text-critical\">{format.count(row.failed.float())} ({html.escape(format.percent(row.failed.float() / row.count.float() * 100.0))})</td>" }
    body += [f"<tr><td><a class=\"operation-name\" href=\"{html.escape(op_href)}\">{html.escape(operation_label(row.operation))}</a></td><td>{render_services.result_bar_html(row.shares)}</td><td class=\"numeric\">{format.count(row.count.float())}</td>{failed_html}<td class=\"numeric\">{html.escape(format.elapsed(row.median))}</td><td class=\"numeric\">{html.escape(format.elapsed(row.p95))}</td></tr>"]
  }
  let content = body.join("")
  f"<div class=\"table-scroll operation-results\"><table class=\"data-table\" aria-label=\"Results by operation\"><thead><tr><th scope=\"col\">Operation</th><th scope=\"col\">Results</th><th scope=\"col\">Events</th><th scope=\"col\">Failed</th><th scope=\"col\">Median</th><th scope=\"col\">95th pct</th></tr></thead><tbody>{content}</tbody></table></div>"
}

## Render the overview section.
export pure render_overview(service: model.Service, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse], summary_response_result: Result[model.ApplicationSummary, Error]) -> Result[Str, Error] {
  let name = service.name
  let range = routes.range_of(params)
  let zoom = routes.zoom_of(params)
  let bounds = routes.window_bounds(range, zoom, now_ms)
  let min_zoom = routes.min_zoom_ms(bounds.fromMs, now_ms)
  var parts: List[Str] = []
  if summary_response_result is Err(_) {
    let message = match summary_response_result { Err(e) => e.message, Ok(_) => "" }
    parts += [render_common.notice("warn", message)]
  }
  var history: model.ServiceHealthHistory? = null
  var health_error: Str? = null
  if service.healthUrl != null {
    match model.lookup(responses, render_services.service_health_target(name, params, now_ms)) {
      Ok(response) => {
        match model.read_service_health(response, name) {
          Ok(found) => { history = found }
          Err(failure) => { health_error = failure.message }
        }
      }
      Err(failure) => { health_error = failure.message }
    }
  }
  if summary_response_result is Ok(_) {
    let summary = match summary_response_result { Ok(found) => found, Err(_) => model.ApplicationSummary(fromMs: 0, toMs: 0, stepMs: 1, totals: null, openIssues: 0, buckets: [], operations: [], moreOperations: false) }
    match service_data.application_overview(summary) {
      Ok(overview) => {
        let up = if history != null { service_data.health_uptime((history ?? model.ServiceHealthHistory(service: name, fromMs: 0, toMs: 0, stepMs: 1, bars: [])).bars) } else { null }
        let history_latency = if history != null { service_data.health_mean_latency((history ?? model.ServiceHealthHistory(service: name, fromMs: 0, toMs: 0, stepMs: 1, bars: [])).bars) } else { null }
        let fail_pct = if overview.count == 0 { null } else { overview.failures.float() / overview.count.float() * 100.0 }
        let fail_health = if overview.count == 0 { null } else { format.failing_health(overview.failures.float(), overview.count.float()) }
        var cells: List[render_common.SummaryCell] = [
          render_common.SummaryCell(label: "Failing", value: format.percent(fail_pct), detail: f"{format.count(overview.failures.float())} of {format.count(overview.count.float())}", health: fail_health, trend: "", href: null),
          render_common.SummaryCell(label: if overview.http { "Requests" } else { "Work" }, value: format.count(overview.count.float()), detail: if overview.http { "requests" } else { "events" }, health: null, trend: "", href: null),
          render_common.SummaryCell(label: "Typical time", value: format.elapsed(overview.mean_ms), detail: f"longest {format.elapsed(overview.max_ms)}", health: null, trend: "", href: null)
        ]
        if history != null {
          let up_value = if up == null { format.ONE } else { service_data.uptime_text(up) }
          cells += [render_common.SummaryCell(label: "Health check", value: up_value, detail: f"answers in {format.elapsed(history_latency)}", health: format.probe_health(up), trend: "", href: null)]
        }
        let issues_href = routes.build_url(f"/service/{name}", routes.set_param(routes.set_param(params, "section", "errors"), "issue", null))
        cells += [render_common.SummaryCell(label: "Open issues", value: format.count(summary.openIssues.float()), detail: if summary.openIssues > 0 { "review" } else { "none" }, health: null, trend: "", href: if summary.openIssues > 0 { issues_href } else { null })]
        parts += [render_common.summary_strip("Service summary", cells)]
        var events_error: Str? = null
        var records: List[AppView] = []
        if overview.events > 0 {
          let target = events_target(name, summary)
          match model.lookup(responses, target) {
            Ok(response) => {
              match model.read_application_events(response) {
                Ok(found) => { records = [to_view(record) for record in found] }
                Err(failure) => { events_error = failure.message }
              }
            }
            Err(failure) => { events_error = failure.message }
          }
        }
        if events_error != null {
          let message = events_error ?? ""
          parts += [render_common.notice("warn", "Events could not be loaded: " + message)]
        } else if overview.events == 0 {
          parts += [render_common.widget("", "Events", "", "", render_common.empty_state("No application events in this window", "Choose a wider range or wait for this service to report activity.", ""))]
        } else {
          let shown = filter_events(records, params)
          let all_count = records.len()
          let total_events = if summary.totals != null { (summary.totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)).events } else { 0 }
          let note = if all_count >= total_events { f"{format.count(shown.len().float())} events" } else { f"{format.count(shown.len().float())} of the newest {format.count(all_count.float())} events; {format.count(total_events.float())} in this window" }
          let shares = event_shares(records)
          var chips: List[Str] = []
          for share in shares {
            if share.count <= 0 { continue }
            let active_result = routes.param(params, "result")
            let next_result = if active_result == share.result { null } else { share.result }
            let href = routes.build_url(f"/service/{name}", routes.set_param(params, "result", next_result))
            let pressed = if active_result == share.result { "true" } else { "false" }
            let label = html.escape(share.result)
            let count_text = format.count(share.count.float())
            chips += [f"<a class=\"result-chip\" href=\"{html.escape(href)}\" aria-pressed=\"{pressed}\"><i class=\"result-swatch result-{html.escape(share.tone)}\"></i>{label}<span class=\"cell-note\">{count_text}</span></a>"]
          }
          let active_operation = routes.param(params, "operation")
          let active_result = routes.param(params, "result")
          if active_operation != null or active_result != null {
            if let operation = active_operation {
              let href = routes.build_url(f"/service/{name}", routes.set_param(params, "operation", null))
              let label = operation_label(operation)
              chips += [f"<a class=\"result-chip\" href=\"{html.escape(href)}\" aria-pressed=\"true\">{html.escape(label)} ×</a>"]
            }
            if let result_value = active_result {
              let href = routes.build_url(f"/service/{name}", routes.set_param(params, "result", null))
              chips += [f"<a class=\"result-chip\" href=\"{html.escape(href)}\" aria-pressed=\"true\">{html.escape(result_value)} ×</a>"]
            }
          }
          let chips_html = chips.join("")
          let plot = event_plot_svg(shown, summary)
          let selected_id = routes.param(params, "event")
          var current_index = -1
          for i in range(shown.len()) {
            if selected_id != null and shown[i].id == (selected_id ?? "") { current_index = i }
          }
          if current_index < 0 {
            for i in range(shown.len()) {
              if shown[i].failed { current_index = i }
            }
          }
          if current_index < 0 and !shown.is_empty() {
            current_index = shown.len() - 1
          }
          let inspector = if current_index >= 0 { event_inspector_html(shown[current_index], shown, params, name, current_index) } else { "<p class=\"cell-note\">Nothing matches these filters.</p>" }
          let table = event_table_html(shown, summary)
          parts += [render_common.widget("", "Events", f"<span class=\"cell-note\">{html.escape(note)}</span>", "", f"<div class=\"result-chips\" role=\"group\" aria-label=\"Filter events\">{chips_html}</div><div class=\"event-split\"><div class=\"event-plot\"><div class=\"event-plot-area\">{plot}</div></div><div class=\"event-inspect\">{inspector}</div></div>{table}")]
          let operations = results_by_operation_html(records, params, name)
          let op_events = [event for event in records if (routes.param(params, "result") == null or event.result == routes.param(params, "result")) and (routes.param(params, "operation") == null or event.operation == routes.param(params, "operation"))]
          let _ = operations
          parts += [render_common.widget("", "Results by operation", "", "flush", results_by_operation_html(op_events, params, name))]
        }
      }
      Err(failure) => { parts += [render_common.notice("warn", failure.message)] }
    }
  }
  if health_error != null {
    let message = health_error ?? ""
    parts += [render_common.notice("warn", "Health checks could not be loaded: " + message)]
  }
  if history != null {
    parts += [health_widget(history ?? model.ServiceHealthHistory(service: name, fromMs: 0, toMs: 0, stepMs: 1, bars: []), zoom, min_zoom)]
  }
  Ok(parts.join(""))
}

## Issues target used by the deployment facts line.
export pure deploy_issues_target(service: Str) -> Str {
  f"/api/observe/{service}/issues?state=open&limit=50"
}

pure version_tag(versions: List[model.VersionMeta], id: Str) -> Str {
  for version in versions {
    if version.id == id {
      if let tag = version.tag { return tag }
    }
  }
  id
}

pure deployment_title(versions: List[model.VersionMeta], deployment: model.MarkerDeployment) -> Str {
  var parts: List[Str] = []
  for version in deployment.versions {
    let tag = version_tag(versions, version.id)
    if deployment.versions.len() == 1 { parts += [tag] } else { parts += [f"{tag} {format.number_text(version.percentage, 0)}%"] }
  }
  parts.join(" / ")
}

pure rollout_window(deployments: List[model.MarkerDeployment], target: model.MarkerDeployment, now_ms: Int, min_span_ms: Int) -> metrics.Zoom {
  var replaced_at = now_ms
  for candidate in deployments {
    if candidate.atMs > target.atMs and candidate.atMs < replaced_at { replaced_at = candidate.atMs }
  }
  let end_ms = if replaced_at > target.atMs { replaced_at } else { target.atMs }
  var pad = ((end_ms - target.atMs).float() / 4.0).floor() ?? 0
  if pad < 600000 { pad = 600000 }
  if pad > 21600000 { pad = 21600000 }
  let to_ms = if now_ms < end_ms + pad { now_ms } else { end_ms + pad }
  let from_raw = target.atMs - pad
  let floor_ms = to_ms - min_span_ms
  let from_ms = if from_raw < floor_ms { from_raw } else { floor_ms }
  metrics.Zoom(fromMs: from_ms, toMs: to_ms)
}

pure figure_text(value: Float?, unit: Str) -> Str {
  if value == null { return format.ONE }
  let digits = if unit == "USD" { 6 } else { 3 }
  format.fixed_round(value ?? 0.0, digits)
}

pure unit_suffix(unit: Str) -> Str {
  if unit == "%" { "%" } else if unit == "" { "" } else { " " + unit }
}

pure signed_text(value: Float, text: Str) -> Str {
  if value > 0.0 { "+" + text } else { text }
}

pure movement_text(metric: model.MetricComparison) -> Str {
  let before = figure_text(metric.before, metric.unit)
  let after = figure_text(metric.after, metric.unit)
  before + " → " + after + unit_suffix(metric.unit)
}

pure delta_text(metric: model.MetricComparison) -> Str {
  if metric.delta == null { return "" }
  let delta_value = metric.delta ?? 0.0
  if metric.unit == "%" {
    return signed_text(delta_value, figure_text(delta_value, metric.unit)) + " pp"
  }
  if metric.deltaPercent == null {
    return signed_text(delta_value, figure_text(delta_value, metric.unit)) + unit_suffix(metric.unit)
  }
  let percent_value = metric.deltaPercent ?? 0.0
  signed_text(percent_value, format.number_text(percent_value, 1)) + "%"
}

pure verdict_class(verdict: Str) -> Str {
  match verdict {
    "improved" => "improved"
    "regressed" => "regressed"
    else => "quiet"
  }
}

pure source_label(source: model.SourceStatus) -> Str {
  if source.status == "available" { return "Ready" }
  let detail = source.detail
  if detail.find("runs no health probes") != null { return "Not probed" }
  if detail.find("no health URL") != null { return "Not set" }
  if detail.find("after window is open") != null or detail.find("reported before") != null or detail.find("reported in neither") != null or detail.find("reported after") != null { return "Collecting" }
  if detail.find("No application events") != null { return "No data yet" }
  "Unavailable"
}

pure source_display(source: Str) -> Str {
  match source {
    "hosts" => "Hosts"
    "cgroup" => "Service cgroup"
    "probe" => "Health probe"
    "application" => "Application"
    else => source
  }
}

pure comparison_sources_html(comparison: model.ServiceComparison) -> Str {
  var parts: List[Str] = [f"<span>{html.escape(comparison.window)} each side</span>"]
  for source in comparison.sources {
    let name = source_display(source.source)
    let label = source_label(source)
    let detail = source.detail
    parts += [f"<span class=\"deployment-source-pill {html.escape(source.status)}\" title=\"{html.escape(detail)}\">{html.escape(name)}: {html.escape(label)}</span>"]
  }
  parts.join("")
}

pure comparison_table_html(comparison: model.ServiceComparison) -> Str {
  var out: List[Str] = []
  out += ["<dl class=\"deployment-periods\" aria-label=\"Comparison windows\"><div><dt>Before</dt><dd>" + html.escape(format.span_text(comparison.before.fromMs, comparison.before.toMs)) + "</dd></div><div><dt>After</dt><dd>" + html.escape(format.span_text(comparison.after.fromMs, comparison.after.toMs)) + "</dd></div></dl>"]
  let sources_html = comparison_sources_html(comparison)
  out += [f"<p class=\"deployment-windows sources-line\">{sources_html}</p>"]
  out += ["<p class=\"deployment-excluded\">Time between the windows is excluded around the deployment.</p>"]
  var coverage_rows: List[Str] = []
  for source in comparison.sources {
    coverage_rows += [f"<div><dt>{html.escape(source_display(source.source))}</dt><dd>{html.escape(source.detail)}</dd></div>"]
  }
  out += ["<details class=\"deployment-coverage\"><summary>Data coverage</summary><dl>" + coverage_rows.join("") + "</dl></details>"]
  if !comparison.reasons.is_empty() {
    var waiting = !comparison.reasonCodes.is_empty()
    for code in comparison.reasonCodes {
      if code != "not-ready" and code != "unsettled" { waiting = false }
    }
    let title = if waiting { "No verdict yet" } else { "No overall verdict" }
    let detail = if waiting { "Waiting for comparison data to settle." } else { "The comparison has limitations." }
    var reasons: List[Str] = []
    for reason in comparison.reasons { reasons += [f"<li>{html.escape(reason)}</li>"] }
    let reasons_html = reasons.join("")
    out += [f"<div class=\"notice notice-warn deployment-reasons\" role=\"status\"><span><b>{html.escape(title)}</b><span>{html.escape(detail)}</span><details class=\"deployment-reason-details\"><summary>Why</summary><ul>{reasons_html}</ul></details></span></div>"]
  }
  out += ["<div class=\"table-scroll\" role=\"region\" aria-label=\"Deployment metric comparison\"><table class=\"data-table compact deployment-table\"><thead><tr><th scope=\"col\">Metric</th><th scope=\"col\" class=\"numeric\">Before → after</th></tr></thead><tbody>"]
  for metric in comparison.metrics {
    if metric.supersededBy != null { continue }
    let unavailable = metric.before == null and metric.after == null
    let movement = if unavailable { "unavailable" } else { movement_text(metric) }
    let delta = delta_text(metric)
    let delta_html = if delta == "" { "" } else { f"<span class=\"deployment-delta {verdict_class(metric.verdict)}\">({html.escape(delta)})</span>" }
    let verdict_text = metric.verdict.replace("-", with: " ")
    out += [f"<tr><th scope=\"row\">{html.escape(metric.label)}</th><td class=\"numeric\" title=\"{html.escape(verdict_text)}\">{html.escape(movement)}{delta_html}<span class=\"sr-only\">, {html.escape(verdict_text)}</span></td></tr>"]
  }
  out += ["</tbody></table></div>"]
  if !comparison.warnings.is_empty() {
    var warnings: List[Str] = []
    for warning in comparison.warnings { warnings += [f"<li>{html.escape(warning)}</li>"] }
    let summary = if comparison.warnings.len() == 1 { "1 caveat" } else { f"{comparison.warnings.len()} caveats" }
    let warnings_html = warnings.join("")
    out += [f"<details class=\"deployment-warnings\"><summary>{summary}</summary><ul>{warnings_html}</ul></details>"]
  }
  out.join("")
}

type WorkTotals = {successes: Float, failures: Float, events: Float, failure_rate: Float?, mean_duration: Float?, throughput: Float?}
type ResourceHostRow = {host_id: Str, name: Str, points: List[model.ResourcePoint], cpu_now: Float?, cpu_mean: Float?, cpu_peak: Float?, memory_now: Float?, io_mean: Float?, step_ms: Int}

pure totals_of_work(sides: List[model.WorkSide], bounds: model.Bounds?) -> WorkTotals? {
  if sides.is_empty() { return null }
  var successes = 0.0
  var failures = 0.0
  var duration = 0.0
  for side in sides {
    successes = successes + side.successes
    failures = failures + side.failures
    duration = duration + (side.meanDurationMs ?? 0.0) * side.successes
  }
  let events = successes + failures
  let minutes = if bounds == null { 0.0 } else { ((bounds ?? model.Bounds(fromMs: 0, toMs: 0)).toMs - (bounds ?? model.Bounds(fromMs: 0, toMs: 0)).fromMs).float() / 60000.0 }
  let failure_rate = if events == 0.0 { null } else { failures / events * 100.0 }
  let mean_duration = if successes == 0.0 { null } else { duration / successes }
  let throughput = if minutes == 0.0 { null } else { events / minutes }
  WorkTotals(successes:, failures:, events:, failure_rate:, mean_duration:, throughput:)
}

pure plain_number(value: Float?, digits: Int) -> Str {
  if value == null { return "unavailable" }
  format.fixed_round(value ?? 0.0, digits)
}

pure with_unit(value: Float?, unit: Str) -> Str {
  if value == null { return "unavailable" }
  plain_number(value, 1) + unit
}

pure describe_work(value: WorkTotals?) -> Str {
  if value == null { return "throughput unavailable" }
  let item = value ?? WorkTotals(successes: 0.0, failures: 0.0, events: 0.0, failure_rate: null, mean_duration: null, throughput: null)
  let failure = if item.failure_rate == null { "unavailable failure rate" } else { plain_number(item.failure_rate, 1) + "% failed" }
  let latency = if item.mean_duration == null { "unavailable mean latency" } else { plain_number(item.mean_duration, 1) + " ms mean" }
  plain_number(item.throughput, 1) + " events/min after, " + failure + ", " + latency
}

pure probe_fact_text(comparison: model.ServiceComparison?) -> Str {
  guard let found = comparison else { return "Health: not probed" }
  for source in found.sources {
    if source.source == "probe" {
      if source.status == "available" { return "Health probe data: available" }
      if source.detail.find("runs no health probes") != null { return "Health: not probed on this target" }
      if source.detail.find("no health URL") != null { return "Health: not set" }
      return "Health: collecting"
    }
  }
  "Health: not probed"
}

pure application_detail(comparison: model.ServiceComparison?) -> Str? {
  guard let found = comparison else { return null }
  for source in found.sources {
    if source.source == "application" { return source.detail }
  }
  null
}

pure measurement_text(value: model.WorkMeasurement?) -> Str {
  if value == null { return "unavailable" }
  let item = value ?? model.WorkMeasurement(key: "", total: null, complete: false, durationPerUnitMs: null, cpuPerUnit: null, ioPerUnit: null, reason: null)
  if !item.complete { return item.reason ?? "unavailable" }
  var parts: List[Str] = [format.fixed_round(item.total ?? 0.0, 1) + " units"]
  if let duration = item.durationPerUnitMs { parts += [format.fixed_round(duration, 3) + " ms/unit"] }
  if let cpu = item.cpuPerUnit { parts += [format.fixed_round(cpu, 6) + " CPU-s/unit"] }
  if let io = item.ioPerUnit { parts += [format.fixed_round(io, 3) + " B/unit"] }
  parts.join(", ")
}

pure work_timeline_svg(before: model.WorkSide, after: model.WorkSide, marker: Int) -> Str {
  var peak = 1.0
  for bucket in before.buckets {
    let total = bucket.successes + bucket.failures
    if total > peak { peak = total }
  }
  for bucket in after.buckets {
    let total = bucket.successes + bucket.failures
    if total > peak { peak = total }
  }
  var bars: List[Str] = []
  let count_b = before.buckets.len()
  let count_a = after.buckets.len()
  let max_bars = if count_b + count_a > 0 { count_b + count_a } else { 1 }
  let width = 540.0
  let slot = width / max_bars.float()
  for i in range(count_b) {
    let bucket = before.buckets[i]
    let total = bucket.successes + bucket.failures
    let height = if total <= 0.0 { 1.0 } else { total / peak * 56.0 }
    let cls = if bucket.failures > 0.0 { "service-work-bar failed" } else { "service-work-bar" }
    let text = f"{format.number_text(total, 1)} events, {format.number_text(bucket.failures, 1)} failed"
    bars += [f"<rect class=\"{cls}\" x=\"{(i.float() * slot + 0.5).format(precision: 2)}\" y=\"{(64.0 - height).format(precision: 2)}\" width=\"{(slot - 1.0).format(precision: 2)}\" height=\"{height.format(precision: 2)}\"><title>{html.escape(text)}</title></rect>"]
  }
  for i in range(count_a) {
    let bucket = after.buckets[i]
    let total = bucket.successes + bucket.failures
    let height = if total <= 0.0 { 1.0 } else { total / peak * 56.0 }
    let cls = if bucket.failures > 0.0 { "service-work-bar failed" } else { "service-work-bar" }
    let x = ((count_b + i).float() * slot + 0.5)
    let text = f"{format.number_text(total, 1)} events, {format.number_text(bucket.failures, 1)} failed"
    bars += [f"<rect class=\"{cls}\" x=\"{(x).format(precision: 2)}\" y=\"{(64.0 - height).format(precision: 2)}\" width=\"{(slot - 1.0).format(precision: 2)}\" height=\"{height.format(precision: 2)}\"><title>{html.escape(text)}</title></rect>"]
  }
  let marker_x = (count_b.float() * slot).format(precision: 2)
  let labels = f"<text class=\"service-work-label\" x=\"4\" y=\"74\">before</text><text class=\"service-work-label\" x=\"{((count_b + 1).float() * slot).format(precision: 2)}\" y=\"74\">after</text>"
  let bars_html = bars.join("")
  f"<svg class=\"service-work-chart\" viewBox=\"0 0 580 84\" role=\"img\" aria-label=\"Application events per five-minute bucket before and after the deployment marker\">{bars_html}<line class=\"service-work-marker\" x1=\"{marker_x}\" y1=\"4\" x2=\"{marker_x}\" y2=\"68\"></line>{labels}</svg>"
}

pure work_keys_html(summary: model.WorkSummary) -> Str {
  var keys: List[Str] = []
  for item in summary.before.work { if item.key not in keys { keys += [item.key] } }
  for item in summary.after.work { if item.key not in keys { keys += [item.key] } }
  if keys.is_empty() { return "<span class=\"cell-note\">no work counters</span>" }
  keys = keys |> sort()
  var parts: List[Str] = []
  for key in keys {
    var before_value: model.WorkMeasurement? = null
    var after_value: model.WorkMeasurement? = null
    for item in summary.before.work { if item.key == key { before_value = item } }
    for item in summary.after.work { if item.key == key { after_value = item } }
    let line = key + ": " + measurement_text(before_value) + " → " + measurement_text(after_value)
    parts += [f"<span>{html.escape(line)}</span>"]
  }
  let keys_html = parts.join("")
  f"<div class=\"service-work-keys\">{keys_html}</div>"
}

pure issues_block_html(issues: model.IssuePage?, unavailable: Bool) -> Str {
  if unavailable { return "<p class=\"cell-note\">issues unavailable</p>" }
  if issues == null { return "<p class=\"cell-note\">issues loading</p>" }
  let page = issues ?? model.IssuePage(items: [], next: null)
  if page.items.is_empty() { return "<p class=\"cell-note\">0 open issues</p>" }
  var items: List[Str] = []
  for i in range(page.items.len()) {
    if i >= 8 { break }
    let issue = page.items[i]
    let operation = issue.operation ?? "request"
    let line = f"<span class=\"mono\">{html.escape(operation)}</span> {html.escape(issue.name)} · {issue.occurrences} occurrences"
    items += [f"<li>{line}</li>"]
  }
  let noun = if page.items.len() == 1 { "issue" } else { "issues" }
  let items_html = items.join("")
  f"<details class=\"service-issues\"><summary>{page.items.len()} open {noun}</summary><ul>{items_html}</ul></details>"
}

pure service_work_html(comparison: model.ServiceComparison?, application_detail: Str?, work: List[model.WorkSummary], issues: model.IssuePage?, issues_unavailable: Bool) -> Str {
  if comparison == null { return render_common.widget("service-work", "Application work", "", "", "<p class=\"panel-label\">Collecting usage since the deploy…</p>") }
  if work.is_empty() {
    let message = application_detail ?? "Collecting usage since the deploy…"
    return render_common.widget("service-work", "Application work", "", "", f"<p class=\"panel-label\">{html.escape(message)}</p>")
  }
  let first = work[0]
  var body: List[Str] = []
  if !comparison.reasons.is_empty() {
    body += ["<p class=\"service-work-note\">The comparison has limitations; see the deployment comparison above for details.</p>"]
  }
  let timeline = work_timeline_svg(first.before, first.after, comparison.after.fromMs)
  var rows: List[Str] = []
  for summary in work {
    let before_events = summary.before.successes + summary.before.failures
    let after_events = summary.after.successes + summary.after.failures
    let failure_before = with_unit(summary.before.failureRate, "%")
    let failure_after = with_unit(summary.after.failureRate, "%")
    let latency = if summary.before.meanDurationMs != null and summary.after.meanDurationMs != null {
      plain_number(summary.before.meanDurationMs, 1) + " → " + plain_number(summary.after.meanDurationMs, 1) + " ms"
    } else {
      with_unit(summary.before.meanDurationMs, " ms") + " → " + with_unit(summary.after.meanDurationMs, " ms")
    }
    let events_text = format.number_text(before_events, 1) + " → " + format.number_text(after_events, 1)
    rows += [f"<tr><th scope=\"row\" class=\"mono\">{html.escape(summary.operation)}</th><td class=\"numeric\">{html.escape(events_text)}</td><td class=\"numeric\">{html.escape(failure_before)} → {html.escape(failure_after)}</td><td class=\"numeric\">{html.escape(latency)}</td></tr>"]
    rows += [f"<tr class=\"service-work-detail\"><td colspan=\"4\"><span class=\"service-work-detail-label\">Work per unit</span>{work_keys_html(summary)}</td></tr>"]
  }
  let row_join = rows.join("")
  let table = f"<div class=\"table-scroll\" role=\"region\" aria-label=\"Application operations\"><table class=\"data-table compact service-work-table\" aria-label=\"Application operations\"><thead><tr><th scope=\"col\">Operation</th><th scope=\"col\" class=\"numeric\">Events before → after</th><th scope=\"col\" class=\"numeric\">Failure before → after</th><th scope=\"col\" class=\"numeric\">Mean latency before → after</th></tr></thead><tbody>{row_join}</tbody></table></div>"
  body += [timeline, table, issues_block_html(issues, issues_unavailable)]
  render_common.widget("service-work", "Application work", "", "", body.join(""))
}

pure latest_level(points: List[model.ResourcePoint], field: Str) -> Float? {
  var index = points.len() - 1
  while index >= 0 {
    let value = match field { "cpu" => points[index].cpuCores, "mem" => points[index].memoryBytes, else => points[index].ioBytesPerSec }
    if value != null { return value }
    index = index - 1
  }
  null
}

pure mean_level(points: List[model.ResourcePoint], field: Str) -> Float? {
  var total = 0.0
  var count = 0
  for point in points {
    let value = match field { "cpu" => point.cpuCores, "mem" => point.memoryBytes, else => point.ioBytesPerSec }
    if let found = value { total = total + found; count = count + 1 }
  }
  if count == 0 { return null }
  total / count.float()
}

pure peak_level(points: List[model.ResourcePoint], field: Str) -> Float? {
  var peak: Float? = null
  for point in points {
    let value = match field { "cpu" => point.cpuCores, "mem" => point.memoryBytes, else => point.ioBytesPerSec }
    if let found = value {
      if peak == null or found > (peak ?? found) { peak = found }
    }
  }
  peak
}

pure render_resources_section(service: model.Service, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse]) -> Result[Str, Error] {
  let name = service.name
  let range = routes.range_of(params)
  let zoom = routes.zoom_of(params)
  let bounds = routes.window_bounds(range, zoom, now_ms)
  let min_zoom = routes.min_zoom_ms(bounds.fromMs, now_ms)
  var parts: List[Str] = []
  let health_url = service.healthUrl ?? "no health URL"
  var health_body = ""
  if service.healthUrl == null {
    let message = if service.lifecycle == "finite" { "This service is finite, so it is not probed. Its receipts say whether a run finished." } else { "This service has no health URL. Set one with statsctl service update --health-url." }
    health_body = f"<p class=\"cell-note\">{html.escape(message)}</p>"
  } else {
    match model.lookup(responses, render_services.service_health_target(name, params, now_ms)) {
      Ok(response) => {
        match model.read_service_health(response, name) {
          Ok(history) => { health_body = render_services.health_bars_html(history, name + " health", false) }
          Err(failure) => { health_body = render_common.notice("warn", failure.message) }
        }
      }
      Err(failure) => { health_body = render_common.notice("warn", failure.message) }
    }
  }
  let meta = f"<span class=\"cell-note mono\">{html.escape(health_url)}</span>"
  parts += [render_common.widget("service-health", "Health", meta, "", health_body)]
  var host_names: Map[Str] = {}
  match model.lookup(responses, "/api/v1/hosts") {
    Ok(response) => {
      match model.read_hosts(response) {
        Ok(hosts) => { for host in hosts { host_names[host.hostId] = host.name } }
        Err(_) => {}
      }
    }
    Err(_) => {}
  }
  var rows: List[ResourceHostRow] = []
  var resource_error: Str? = null
  var resource_from = bounds.fromMs
  var resource_to = bounds.toMs
  for host_id in service.hostIds {
    let target = f"/api/v1/hosts/{host_id}/services?fromMs={bounds.fromMs}&toMs={bounds.toMs}"
    match model.lookup(responses, target) {
      Ok(response) => {
        match model.read_host_resources(response, host_id) {
          Ok(resources) => {
            resource_from = resources.fromMs
            resource_to = resources.toMs
            for item in resources.services {
              if item.name != name { continue }
              let host_name = if host_id in host_names { host_names.get(host_id) ?? host_id } else { host_id }
              rows += [ResourceHostRow(host_id:, name: host_name, points: item.points, cpu_now: latest_level(item.points, "cpu"), cpu_mean: mean_level(item.points, "cpu"), cpu_peak: peak_level(item.points, "cpu"), memory_now: latest_level(item.points, "mem"), io_mean: mean_level(item.points, "io"), step_ms: resources.stepMs)]
            }
          }
          Err(failure) => { if resource_error == null { resource_error = failure.message } }
        }
      }
      Err(failure) => { if resource_error == null { resource_error = failure.message } }
    }
  }
  if resource_error != null {
    let message = resource_error ?? ""
    parts += [render_common.notice("warn", message)]
  }
  if !rows.is_empty() {
    let n = rows.len()
    for i in range(n) {
      for j in range(0, n - i - 1) {
        let left = rows[j].cpu_mean ?? -1.0
        let right = rows[j + 1].cpu_mean ?? -1.0
        if right > left {
          let temp = rows[j]
          rows[j] = rows[j + 1]
          rows[j + 1] = temp
        }
      }
    }
    var table_rows: List[Str] = []
    for row in rows {
      let cpu_now = html.escape(charts.cores_value(row.cpu_now ?? -1.0))
      let cpu_mean = html.escape(charts.cores_value(row.cpu_mean ?? -1.0))
      let cpu_peak = html.escape(charts.cores_value(row.cpu_peak ?? -1.0))
      let memory = html.escape(format.bytes_text(row.memory_now))
      let io = html.escape(format.rate(row.io_mean))
      table_rows += [f"<tr><th scope=\"row\"><span class=\"series-swatch series-{row.host_id.count_chars() % 8}\" aria-hidden=\"true\"></span><span class=\"mono\">{html.escape(row.name)}</span></th><td class=\"numeric\">{cpu_now}</td><td class=\"numeric\">{cpu_mean}</td><td class=\"numeric\">{cpu_peak}</td><td class=\"numeric\">{memory}</td><td class=\"numeric\">{io}</td></tr>"]
    }
    let table_rows_html = table_rows.join("")
    let table = f"<div class=\"table-scroll\" role=\"region\" aria-label=\"Service resource table\"><table class=\"data-table compact\" aria-label=\"Service resources\"><thead><tr><th scope=\"col\">Host</th><th scope=\"col\" class=\"numeric\">CPU now</th><th scope=\"col\" class=\"numeric\">CPU mean</th><th scope=\"col\" class=\"numeric\">CPU peak</th><th scope=\"col\" class=\"numeric\">Memory</th><th scope=\"col\" class=\"numeric\">Disk I/O mean</th></tr></thead><tbody>{table_rows_html}</tbody></table></div>"
    let meta_text = "<span class=\"cell-note\">cgroup counters from the host agent; mean and peak over the selected window</span>"
    parts += [render_common.widget("service-resources-table", "Resource use by service", meta_text, "flush", table)]
    var color_i = 0
    var cpu_series: List[charts.RawSeries] = []
    var memory_series: List[charts.RawSeries] = []
    var io_series: List[charts.RawSeries] = []
    for row in rows {
      let times = [point.atMs for point in row.points]
      let cpu_values = [point.cpuCores for point in row.points]
      let mem_values = [point.memoryBytes for point in row.points]
      let io_values = [point.ioBytesPerSec for point in row.points]
      let color = f"s{color_i % 8}"
      color_i = color_i + 1
      cpu_series += [charts.RawSeries(label: row.name, color:, track: metrics.Track(times:, values: cpu_values), scored: true, dashed: false, mirror: false, join_gaps: false)]
      memory_series += [charts.RawSeries(label: row.name, color:, track: metrics.Track(times:, values: mem_values), scored: true, dashed: false, mirror: false, join_gaps: false)]
      io_series += [charts.RawSeries(label: row.name, color:, track: metrics.Track(times:, values: io_values), scored: true, dashed: false, mirror: false, join_gaps: false)]
    }
    let step_ms = rows[0].step_ms
    let cpu_chart = charts.render_chart(charts.build_chart("CPU by service", "CPU cores used per service", cpu_series, step_ms, .Cores, null, 0.0, null, false, true, false, [], zoom, resource_from, resource_to, min_zoom))
    let mem_chart = charts.render_chart(charts.build_chart("Memory by service", "Memory in use per service", memory_series, step_ms, .ByteSize, null, 0.0, null, false, true, false, [], zoom, resource_from, resource_to, min_zoom))
    let io_chart = charts.render_chart(charts.build_chart("Disk I/O per service", "Disk I/O per service", io_series, step_ms, .Rate, null, 0.0, null, false, true, false, [], zoom, resource_from, resource_to, min_zoom))
    let cpu_widget = render_common.widget("service-resources-cpu", "CPU by service", "", "", cpu_chart)
    let io_label = "<p class=\"panel-label\">Disk reads and writes</p>"
    let mem_widget = render_common.widget("service-resources-memory", "Memory by service", "", "", mem_chart + io_label + io_chart)
    parts += [f"<section class=\"charts\" aria-label=\"Service resource charts\">{cpu_widget}{mem_widget}</section>"]
  } else if resource_error == null {
    let detail = "No host agent reports a cgroup service named " + name + ". Add {\"name\": \"" + name + "\", \"unit\": ...} to the services list in the agent configuration on its hosts."
    parts += [render_common.widget("", "Resource use by service", "", "", render_common.empty_state("No service resource data", detail, ""))]
  }
  Ok(parts.join(""))
}

pure render_deploys_section(service: model.Service, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse]) -> Result[Str, Error] {
  let name = service.name
  let range = routes.range_of(params)
  let zoom = routes.zoom_of(params)
  var history: model.DeploymentHistory? = null
  var history_error: Str? = null
  match model.lookup(responses, f"/api/v1/services/{name}/deployments") {
    Ok(response) => {
      match model.read_deployments(response, name) {
        Ok(found) => { history = found }
        Err(failure) => { history_error = failure.message }
      }
    }
    Err(failure) => { history_error = failure.message }
  }
  var comparison: model.ServiceComparison? = null
  var comparison_error: Str? = null
  var selected_id: Str? = null
  if history != null {
    selected_id = selected_deployment(params, history ?? model.DeploymentHistory(projectId: name, worker: name, enabled: true, deployments: [], versions: [], markers: []))
    if let id = selected_id {
      let target = comparison_target(name, id, range)
      match model.lookup(responses, target) {
        Ok(response) => {
          let window = comparison_window(range)
          match model.read_comparison(response, id, window) {
            Ok(found) => { comparison = found }
            Err(failure) => { comparison_error = failure.message }
          }
        }
        Err(failure) => { comparison_error = failure.message }
      }
    }
  }
  var issues: model.IssuePage? = null
  var issues_unavailable = false
  match model.lookup(responses, deploy_issues_target(name)) {
    Ok(response) => {
      match model.read_issues(response) {
        Ok(found) => { issues = found }
        Err(_) => { issues_unavailable = true }
      }
    }
    Err(_) => { issues_unavailable = true }
  }
  let values = if history != null { (history ?? model.DeploymentHistory(projectId: name, worker: name, enabled: true, deployments: [], versions: [], markers: [])).versions } else { [] }
  let deployments = if history != null { (history ?? model.DeploymentHistory(projectId: name, worker: name, enabled: true, deployments: [], versions: [], markers: [])).deployments } else { [] }
  var latest: model.MarkerDeployment? = null
  if !deployments.is_empty() { latest = deployments[0] }
  var marker: model.HistoryMarker? = null
  if history != null and latest != null {
    let h = history ?? model.DeploymentHistory(projectId: name, worker: name, enabled: true, deployments: [], versions: [], markers: [])
    for item in h.markers { if item.deploymentId == (latest ?? model.MarkerDeployment(id: "", atMs: 0, source: "", message: null, versions: [], deferred: false)).id { marker = item } }
  }
  let work = if comparison != null { (comparison ?? model.ServiceComparison(deploymentId: "", window: "1h", before: model.Bounds(fromMs: 0, toMs: 0), after: model.Bounds(fromMs: 0, toMs: 0), reasons: [], reasonCodes: [], warnings: [], metrics: [], sources: [], work: [], hostIds: [])).work } else { [] }
  let after_sides = [summary.after for summary in work]
  let comparison_bounds = if comparison != null { (comparison ?? model.ServiceComparison(deploymentId: "", window: "1h", before: model.Bounds(fromMs: 0, toMs: 0), after: model.Bounds(fromMs: 0, toMs: 0), reasons: [], reasonCodes: [], warnings: [], metrics: [], sources: [], work: [], hostIds: [])).after } else { null }
  let after_totals = totals_of_work(after_sides, comparison_bounds)
  let release = if latest == null { "Release: —" } else { "Release: " + deployment_title(values, latest ?? model.MarkerDeployment(id: "", atMs: 0, source: "", message: null, versions: [], deferred: false)) }
  let last_deploy = if latest == null { "Last deploy: —" } else { "Last deploy: " + format.age((latest ?? model.MarkerDeployment(id: "", atMs: 0, source: "", message: null, versions: [], deferred: false)).atMs, now_ms) }
  let host_count = service.hostIds.len()
  let host_word = if host_count == 1 { "host" } else { "hosts" }
  let host_fact = f"{host_count} {host_word}"
  let probe_fact = probe_fact_text(comparison)
  let work_fact = describe_work(after_totals)
  let issues_fact = if issues_unavailable { "Issues: unavailable" } else if issues == null { "Issues: loading" } else { let count = (issues ?? model.IssuePage(items: [], next: null)).items.len(); let issue_word = if count == 1 { "issue" } else { "issues" }; f"{count} open {issue_word}" }
  let facts = f"<p class=\"service-facts\"><span>{html.escape(host_fact)}</span><span>{html.escape(release)}</span><span>{html.escape(last_deploy)}</span><span>{html.escape(probe_fact)}</span><span>{html.escape(work_fact)}</span><span>{html.escape(issues_fact)}</span></p>"
  var rail_html = ""
  if !deployments.is_empty() {
    var items: List[Str] = []
    for deployment in deployments {
      let title = deployment_title(values, deployment)
      let href_params = routes.set_param(routes.set_param(params, "section", "deploys"), "deployment", deployment.id)
      let href = routes.build_url(f"/service/{name}", href_params)
      let selected = if selected_id == deployment.id { "true" } else { "false" }
      let item = f"<a role=\"option\" class=\"deployment-item\" href=\"{html.escape(href)}\" aria-selected=\"{selected}\"><span class=\"deployment-item-head\"><b>{html.escape(title)}</b><span>{format.age(deployment.atMs, now_ms)}</span></span></a>"
      items += [item]
    }
    let join = items.join("")
    rail_html = f"<aside class=\"deployment-rail\" aria-label=\"Deployments\"><div class=\"deployment-rail-head\"><h2>Deployments</h2></div><div class=\"deployment-list\" role=\"listbox\" aria-label=\"Deployment\">{join}</div></aside>"
  }
  var main_parts: List[Str] = []
  if history_error != null {
    let message = history_error ?? ""
    main_parts += [f"<div class=\"notice notice-warn\" role=\"status\">{html.escape(message)}</div>"]
  }
  if history != null and deployments.is_empty() {
    main_parts += ["<p class=\"panel-label\">No deployments have been recorded for this service yet.</p>"]
  }
  if latest != null {
    let dep = latest ?? model.MarkerDeployment(id: "", atMs: 0, source: "", message: null, versions: [], deferred: false)
    let title = deployment_title(values, dep)
    let message_text = dep.message ?? "None recorded"
    let marker_title = if marker != null { (marker ?? model.HistoryMarker(deploymentId: "", markerId: "", hostIds: [])).markerId } else { "" }
    let info_icon = render_common.icon("info", 12)
    let info = f"<details class=\"info\"><summary class=\"info-button\" aria-label=\"About Deployment details\">{info_icon}</summary><div class=\"info-panel\"><h3>Deployment details</h3><div class=\"info-body\"><dl class=\"fact-list\"><dt>Deployed</dt><dd>{html.escape(format.moment(dep.atMs))}</dd><dt>Source</dt><dd>{html.escape(dep.source)}</dd><dt>Message</dt><dd>{html.escape(message_text)}</dd><dt>ID</dt><dd class=\"mono\">{html.escape(dep.id)}</dd></dl></div></div></details>"
    var scope_link = ""
    if zoom == null {
      if history != null {
        let all_deployments = (history ?? model.DeploymentHistory(projectId: name, worker: name, enabled: true, deployments: [], versions: [], markers: [])).deployments
        let min_zoom = routes.min_zoom_ms(dep.atMs, now_ms)
        let window = rollout_window(all_deployments, dep, now_ms, min_zoom)
        let target_params = routes.with_zoom(routes.set_param(routes.set_param(params, "section", "deploys"), "deployment", dep.id), window)
        let href = routes.build_url(f"/service/{name}", target_params)
        scope_link = f"<a class=\"btn btn-small deployment-scope\" href=\"{html.escape(href)}\">Zoom charts to this rollout</a>"
      }
    } else {
      let target_params = routes.with_zoom(routes.set_param(params, "deployment", dep.id), null)
      let href = routes.build_url(f"/service/{name}", target_params)
      scope_link = f"<a class=\"btn btn-small deployment-scope\" href=\"{html.escape(href)}\">Show full range</a>"
    }
    let label = f"{format.moment(dep.atMs)} · {dep.source}"
    main_parts += [f"<div class=\"deployment-detail\"><div class=\"deployment-head\"><div class=\"deployment-title\"><b>{html.escape(title)}</b><span class=\"cell-note\">{html.escape(label)}</span>{info}{scope_link}</div></div>"]
    main_parts += ["<div class=\"deployment-panels\"><div class=\"deployment-panel\">"]
    if comparison_error != null {
      let message = comparison_error ?? ""
      main_parts += [f"<div class=\"notice notice-warn\" role=\"alert\">{html.escape(message)}</div>"]
    }
    if comparison != null {
      let table = comparison_table_html(comparison ?? model.ServiceComparison(deploymentId: "", window: "1h", before: model.Bounds(fromMs: 0, toMs: 0), after: model.Bounds(fromMs: 0, toMs: 0), reasons: [], reasonCodes: [], warnings: [], metrics: [], sources: [], work: [], hostIds: []))
      main_parts += [f"<div class=\"deployment-comparison\">{table}</div>"]
    } else if comparison_error == null {
      main_parts += ["<p class=\"panel-label\">Comparison unavailable.</p>"]
    }
    main_parts += ["</div></div></div>"]
  }
  let deployment_widget = render_common.widget("deployments", "Deployment", "", "", main_parts.join(""))
  let app_detail = application_detail(comparison)
  let work_html = service_work_html(comparison, app_detail, work, issues, issues_unavailable)
  let body_class = if rail_html == "" { "project-body" } else { "project-body with-rail" }
  Ok(facts + f"<div class=\"project-page\"><div class=\"{body_class}\">{rail_html}<div class=\"project-main\">{deployment_widget}{work_html}</div></div></div>")
}

pure short_version(value: Str?) -> Str {
  guard let text = value else { return "unknown" }
  if text.count_chars() > 12 { text[..8] } else { text }
}

pure version_name(value: Str?) -> Str {
  guard let text = value else { return "unknown" }
  if text.count_chars() > 12 { text[..8] } else { text }
}

pure frame_in_app(file: Str) -> Bool {
  !rx"\A(?:node:|cloudflare:|internal[/:]|native\b|<anonymous>$)".matches(file)
}

pure error_frames_html(occurrence: model.Occurrence) -> Str {
  var out: List[Str] = []
  out += ["<div class=\"frames\"><div class=\"frames-head\">"]
  out += [f"<b>{html.escape(occurrence.name)}</b>"]
  if let operation = occurrence.operation { out += [f"<span class=\"op-tag\">{html.escape(operation)}</span>"] }
  out += [f"<span class=\"cell-note\">{html.escape(occurrence.source)}</span></div>"]
  if occurrence.source != "application" {
    out += ["<p class=\"frames-message withheld\">Error code reported by the application; application telemetry carries no message or stack.</p>"]
  } else if occurrence.message == null {
    out += ["<p class=\"frames-message withheld\">Message withheld</p>"]
  } else {
    let text = occurrence.message ?? ""
    out += [f"<p class=\"frames-message\">{html.escape(text)}</p>"]
  }
  out += ["<ol class=\"frames-list\">"]
  for frame in occurrence.frames {
    let fn_name = frame.fn ?? "anonymous"
    let location = f"{frame.file}:{frame.line}:{frame.column}"
    let cls = if frame_in_app(frame.file) { " class=\"in-app\"" } else { "" }
    out += [f"<li{cls}><span class=\"frame-fn\">{html.escape(fn_name)}</span><span class=\"frame-loc\">{html.escape(location)}</span></li>"]
  }
  out += ["</ol></div>"]
  out.join("")
}

pure issue_item_html(issue: model.IssueSummary, selected: Bool, params: List[routes.QueryParam], service: Str, now_ms: Int) -> Str {
  let href = routes.build_url(f"/service/{service}", routes.set_param(params, "issue", issue.fingerprint))
  let aria_selected = if selected { "true" } else { "false" }
  let frame = issue.frame ?? "no stack"
  var parts: List[Str] = [f"<a role=\"option\" class=\"issue-item\" href=\"{html.escape(href)}\" aria-selected=\"{aria_selected}\"><span class=\"issue-item-head\"><b>{html.escape(issue.name)}</b>"]
  if let operation = issue.operation { parts += [f"<span class=\"op-tag\">{html.escape(operation)}</span>"] }
  parts += [f"<span class=\"issue-count\">{format.count(issue.occurrences.float())}</span></span><span class=\"issue-frame mono\">{html.escape(frame)}</span><span class=\"issue-when\">last {html.escape(format.age(issue.lastAtMs, now_ms))} · first {html.escape(format.age(issue.firstAtMs, now_ms))}"]
  if let version = issue.firstVersion { parts += [f" · since <span class=\"version-tag\">{html.escape(version_name(version))}</span>"] }
  parts += ["</span></a>"]
  parts.join("")
}

pure render_errors_section(service: model.Service, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse]) -> Result[Str, Error] {
  let name = service.name
  let state = issue_state_of(params)
  var page: model.IssuePage? = null
  var issues_error: Str? = null
  match model.lookup(responses, issues_target(name, params, 100)) {
    Ok(response) => {
      match model.read_issues(response) {
        Ok(found) => { page = found }
        Err(failure) => { issues_error = failure.message }
      }
    }
    Err(failure) => { issues_error = failure.message }
  }
  var occurrence_page: model.OccurrencePage? = null
  var occurrences_error: Str? = null
  var selected: Str? = null
  if page != null { selected = selected_issue(params, page ?? model.IssuePage(items: [], next: null)) }
  if let id = selected {
    match model.lookup(responses, occurrences_target(name, id)) {
      Ok(response) => {
        match model.read_occurrences(response) {
          Ok(found) => { occurrence_page = found }
          Err(failure) => { occurrences_error = failure.message }
        }
      }
      Err(failure) => { occurrences_error = failure.message }
    }
  }
  var toolbar: List[Str] = []
  var state_links: List[Str] = []
  for option in [["open", "Open"], ["resolved", "Resolved"]] {
    let value = option[0]
    let label = option[1]
    let state_params = routes.set_param(routes.set_param(params, "issues", if value == "open" { null } else { value }), "issue", null)
    let href = routes.build_url(f"/service/{name}", state_params)
    let pressed = if state == value { "true" } else { "false" }
    state_links += [f"<a class=\"segment\" href=\"{html.escape(href)}\" aria-pressed=\"{pressed}\">{html.escape(label)}</a>"]
  }
  let state_links_html = state_links.join("")
  toolbar += [f"<div class=\"segmented\" role=\"group\" aria-label=\"Issue state\">{state_links_html}</div>"]
  let current_introduced = introduced_of(params)
  var versions: List[Str] = []
  if let chosen = current_introduced { versions += [chosen] }
  if page != null {
    for issue in (page ?? model.IssuePage(items: [], next: null)).items {
      if let version = issue.firstVersion {
        if version not in versions { versions += [version] }
      }
    }
  }
  var version_links: List[Str] = []
  let any_params = routes.set_param(routes.set_param(params, "introduced", null), "issue", null)
  let any_href = routes.build_url(f"/service/{name}", any_params)
  let any_pressed = if current_introduced == null { "true" } else { "false" }
  version_links += [f"<a class=\"chip\" href=\"{html.escape(any_href)}\" aria-pressed=\"{any_pressed}\">Any version</a>"]
  for version in versions {
    let next_value = if current_introduced == version { null } else { version }
    let v_params = routes.set_param(routes.set_param(params, "introduced", next_value), "issue", null)
    let href = routes.build_url(f"/service/{name}", v_params)
    let pressed = if current_introduced == version { "true" } else { "false" }
    let label = "Introduced in " + version_name(version)
    version_links += [f"<a class=\"chip\" href=\"{html.escape(href)}\" aria-pressed=\"{pressed}\">{html.escape(label)}</a>"]
  }
  let version_links_html = version_links.join("")
  toolbar += [f"<div class=\"chips\" role=\"group\" aria-label=\"Introduced in\">{version_links_html}</div>"]
  let toolbar_join = toolbar.join("")
  let toolbar_html = f"<div class=\"observe-toolbar\">{toolbar_join}</div>"
  var body: List[Str] = [toolbar_html]
  if issues_error != null {
    let message = issues_error ?? ""
    body += [render_common.notice("warn", message)]
  }
  body += ["<div class=\"action-feedback\" data-issue-feedback tabindex=\"-1\" role=\"status\" aria-live=\"polite\" hidden></div>"]
  let issues = page
  if issues != null {
    let list = issues ?? model.IssuePage(items: [], next: null)
    if list.items.is_empty() {
      let empty_text = if state == "open" { "No open issues in the last 7 days." } else { "No resolved issues with occurrences in the last 7 days." }
      body += [f"<p class=\"panel-label observe-empty\">{html.escape(empty_text)}</p>"]
    } else {
      var issue_items: List[Str] = []
      for issue in list.items {
        issue_items += [issue_item_html(issue, issue.fingerprint == (selected ?? ""), params, name, now_ms)]
      }
      let issue_list_html = issue_items.join("")
      let list_html = f"<div class=\"issue-list\" role=\"listbox\" aria-label=\"Issues\">{issue_list_html}</div>"
      var detail_parts: List[Str] = []
      var current: model.IssueSummary? = null
      for issue in list.items { if issue.fingerprint == (selected ?? "") { current = issue } }
      if current != null {
        let issue = current ?? model.IssueSummary(fingerprint: "", name: "", operation: null, frame: null, state: state, occurrences: 0, firstAtMs: 0, lastAtMs: 0, versions: 0, firstVersion: null, lastVersion: null)
        let next_state = if issue.state == "open" { "resolved" } else { "open" }
        let action_label = if issue.state == "open" { "Resolve" } else { "Reopen" }
        detail_parts += [f"<div class=\"issue-head\"><div class=\"issue-title\"><b>{html.escape(issue.name)}</b>"]
        if let operation = issue.operation { detail_parts += [f"<span class=\"op-tag\">{html.escape(operation)}</span>"] }
        detail_parts += [f"</div><button class=\"btn btn-small\" type=\"button\" data-issue-action data-service=\"{html.escape(name)}\" data-fingerprint=\"{html.escape(issue.fingerprint)}\" data-next-state=\"{next_state}\">{html.escape(action_label)}</button></div>"]
        let first_seen_title = "The earliest retained occurrence. Retention is 7 days, so this is not proof the issue never happened earlier."
        let introduced_title = "The version of the earliest retained occurrence. Unknown when that occurrence recorded no version."
        let first_converted = short_version(issue.firstVersion)
        let versions_word = if issue.versions == 1 { "version" } else { "versions" }
        detail_parts += ["<dl class=\"issue-facts\"><div><dt>Occurrences</dt><dd>" + format.count(issue.occurrences.float()) + "</dd></div>"]
        detail_parts += [f"<div><dt><abbr title=\"{html.escape(first_seen_title)}\">First seen</abbr></dt><dd>{html.escape(format.age(issue.firstAtMs, now_ms))}</dd></div>"]
        detail_parts += [f"<div><dt>Last seen</dt><dd>{html.escape(format.age(issue.lastAtMs, now_ms))}</dd></div>"]
        var title_attr = ""
        if let version_text = issue.firstVersion {
          title_attr = f" title=\"{html.escape(version_text)}\""
        }
        detail_parts += [f"<div><dt><abbr title=\"{html.escape(introduced_title)}\">Introduced in</abbr></dt><dd{title_attr}>{html.escape(first_converted)}<span class=\"issue-fact-note\">{issue.versions} {versions_word}</span></dd></div></dl>"]
        if occurrences_error != null {
          let message = occurrences_error ?? ""
          detail_parts += [render_common.notice("warn", message)]
        }
        if occurrence_page != null {
          let occ_list = (occurrence_page ?? model.OccurrencePage(items: [], next: null)).items
          if !occ_list.is_empty() {
            detail_parts += [error_frames_html(occ_list[0])]
          }
        }
        detail_parts += ["<h3 class=\"observe-subhead\">Occurrences</h3><div class=\"table-scroll\" role=\"region\" aria-label=\"Occurrences\"><table class=\"data-table compact occurrence-table\"><thead><tr><th scope=\"col\">When</th><th scope=\"col\">Version</th><th scope=\"col\">Source</th></tr></thead><tbody>"]
        if occurrence_page != null {
          for occurrence in (occurrence_page ?? model.OccurrencePage(items: [], next: null)).items {
            let when_title = format.moment(occurrence.atMs)
            let version_text = if occurrence.version != null { short_version(occurrence.version) } else { "unknown" }
            detail_parts += [f"<tr><td title=\"{html.escape(when_title)}\">{html.escape(format.age(occurrence.atMs, now_ms))}</td><td class=\"mono cell-note\">{html.escape(version_text)}</td><td class=\"cell-note\">{html.escape(occurrence.source)}</td></tr>"]
          }
        }
        detail_parts += ["</tbody></table></div>"]
      }
      let detail_join = detail_parts.join("")
      let detail_html = f"<div class=\"issue-detail\">{detail_join}</div>"
      body += [f"<div class=\"issue-layout\">{list_html}{detail_html}</div>"]
    }
  } else if issues_error == null {
    body += ["<p class=\"panel-label observe-empty\">Loading issues…</p>"]
  }
  let meta = if page == null { "" } else { f"<span>{format.count((page ?? model.IssuePage(items: [], next: null)).items.len().float())} {html.escape(state)} · last 7 days</span>" }
  Ok(render_common.widget("issues", "Errors", meta, "", body.join("")))
}

pure signal_chart(label: Str, series: List[charts.RawSeries], summary: model.ApplicationSummary, kind: charts.Format, zoom: metrics.Zoom?, min_zoom: Int) -> Str {
  charts.render_chart(charts.build_chart(label, label, series, summary.stepMs, kind, null, 0.0, null, false, true, false, [], zoom, summary.fromMs, summary.toMs, min_zoom))
}

pure render_signals_section(service: model.Service, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse], summary_result: Result[model.ApplicationSummary, Error]) -> Result[Str, Error] {
  let _ = service
  let _ = responses
  let _ = now_ms
  if summary_result is Err(_) {
    let message = match summary_result { Err(e) => e.message, Ok(_) => "" }
    return Ok(render_common.notice("warn", message))
  }
  let summary = match summary_result { Ok(found) => found, Err(_) => model.ApplicationSummary(fromMs: 0, toMs: 0, stepMs: 1, totals: null, openIssues: 0, buckets: [], operations: [], moreOperations: false) }
  let zoom = routes.zoom_of(params)
  let bounds = routes.window_bounds(routes.range_of(params), zoom, now_ms)
  let min_zoom = routes.min_zoom_ms(bounds.fromMs, now_ms)
  let events_chart = signal_chart("Application event counts", [raw_from_summary("events", "blue", summary, "events", true), raw_from_summary("failed", "critical", summary, "failed", true)], summary, .Count, zoom, min_zoom)
  let status_chart = signal_chart("HTTP response status", [raw_from_summary("2xx", "blue", summary, "2xx", true), raw_from_summary("3xx", "aqua", summary, "3xx", true), raw_from_summary("4xx", "violet", summary, "4xx", true), raw_from_summary("5xx", "critical", summary, "5xx", true)], summary, .Count, zoom, min_zoom)
  let time_chart = signal_chart("Application event mean wall time", [raw_from_summary("mean", "blue", summary, "mean", true), raw_from_summary("maximum", "violet", summary, "max", true)], summary, .Milliseconds, zoom, min_zoom)
  let w1 = render_common.widget("", "Events", "", "", events_chart)
  let w2 = render_common.widget("", "Response status", "", "", status_chart)
  let w3 = render_common.widget("", "Wall time", "", "", time_chart)
  let note = "<p class=\"cell-note\">Missing intervals remain gaps. Wall time measures elapsed application work, including waits.</p>"
  Ok(f"<section class=\"charts\" aria-label=\"Application signals\">{w1}{w2}{w3}{note}</section>")
}

pure health_badge_text(service: model.Service) -> Str {
  if service.healthUrl == null {
    if service.lifecycle == "finite" { return "finite, no probe" }
    return "missing"
  }
  let health = service.health
  if health == null { return "health not probed yet" }
  let state = (health ?? model.ServiceHealth(status: "unprobed", atMs: null, ms: null, httpStatus: null, reason: null, checks: [])).status
  if state == "unprobed" { return "health not probed yet" }
  if state == "down" {
    let reason = (health ?? model.ServiceHealth(status: "down", atMs: null, ms: null, httpStatus: null, reason: null, checks: [])).reason ?? "health check failed"
    return "down: " + reason
  }
  state
}

pure health_badge_tone(service: model.Service) -> Str {
  if service.healthUrl == null and service.lifecycle == "finite" { return "neutral" }
  if service.healthUrl == null { return "bad" }
  let health = service.health
  if health == null { return "neutral" }
  let state = (health ?? model.ServiceHealth(status: "unprobed", atMs: null, ms: null, httpStatus: null, reason: null, checks: [])).status
  if state == "ok" { return "ok" }
  if state == "down" or state == "missing" { return "bad" }
  "neutral"
}

## Render the service detail page.
export pure render_service(target: Str, service_name: Str, params: List[routes.QueryParam], now_ms: Int, responses: Map[model.ApiResponse]) -> Result[model.Page, Error] {
  let section = section_of(params)
  var list_error: Str? = null
  var services: List[model.Service] = []
  match model.lookup(responses, "/api/v1/services") {
    Ok(response) => {
      match model.read_services(response) {
        Ok(found) => { services = found }
        Err(failure) => { list_error = failure.message }
      }
    }
    Err(failure) => { list_error = failure.message }
  }
  var found_service: model.Service? = null
  for service in services { if service.name == service_name { found_service = service } }
  if list_error == null and found_service == null {
    let back_href = routes.build_url("/services", routes.time_params(params))
    let action = f"<a href=\"{html.escape(back_href)}\">Back to services</a>"
    let body = [render_common.page_header("Service not found", "", "", ""), render_common.empty_state("Service not found", "This service is not registered.", action)]
    return Ok(render_common.html_page(200, render_common.page_shell("Service not found", "services", target, body, now_ms)))
  }
  let service = found_service ?? model.Service(name: service_name, hostIds: [], healthUrl: null, unit: null, lifecycle: "continuous", createdAtMs: 0, expectedProducers: null, latestStatus: null, latestDeployment: null, health: null)
  var content: List[Str] = []
  if list_error != null {
    let message = list_error ?? ""
    content += [render_common.notice("warn", message)]
  }
  let badge_text = health_badge_text(service)
  let badge_tone = health_badge_tone(service)
  var extra_parts: List[Str] = [render_common.badge(badge_tone, badge_text, true)]
  if service.latestStatus == "available" and service.latestDeployment != null {
    let dep = service.latestDeployment ?? model.MarkerDeployment(id: "", atMs: 0, source: "", message: null, versions: [], deferred: false)
    let title = deployment_title([], dep)
    let pill_params = routes.set_param(params, "section", "deploys")
    let pill_href = routes.build_url(f"/service/{service_name}", pill_params)
    let label = f"{title} · {format.age(dep.atMs, now_ms)}"
    extra_parts += [f"<a class=\"project-pill tone-neutral\" href=\"{html.escape(pill_href)}\">{html.escape(label)}</a>"]
  }
  content += [render_common.page_header(service_name, "", extra_parts.join(""), "")]
  var tabs: List[Str] = []
  for option in [["overview", "Overview"], ["resources", "Resources"], ["deploys", "Deployments"], ["errors", "Errors"], ["signals", "Signals"]] {
    let id = option[0]
    let label = option[1]
    let tab_params = routes.set_param(params, "section", id)
    let href = routes.build_url(f"/service/{service_name}", tab_params)
    let current = if section == id { " aria-current=\"page\"" } else { "" }
    tabs += [f"<a href=\"{html.escape(href)}\"{current}>{html.escape(label)}</a>"]
  }
  let tabs_html = tabs.join("")
  content += [f"<nav class=\"section-tabs\" aria-label=\"Service sections\">{tabs_html}</nav>"]
  var section_html = ""
  if section == "overview" or section == "signals" {
    let summary_target = render_services.service_summary_target(service_name, params, now_ms)
    let summary_result: Result[model.ApplicationSummary, Error] = match model.lookup(responses, summary_target) {
      Ok(response) => model.read_application_summary(response)
      Err(failure) => Err(failure)
    }
    if section == "overview" {
      section_html = render_overview(service, params, now_ms, responses, summary_result)?
    } else {
      section_html = render_signals_section(service, params, now_ms, responses, summary_result)?
    }
  } else if section == "resources" {
    section_html = render_resources_section(service, params, now_ms, responses)?
  } else if section == "deploys" {
    section_html = render_deploys_section(service, params, now_ms, responses)?
  } else if section == "errors" {
    section_html = render_errors_section(service, params, now_ms, responses)?
  }
  content += [f"<div class=\"project-content\">{section_html}</div>"]
  Ok(render_common.html_page(200, render_common.page_shell(service_name, "services", target, content, now_ms)))
}
