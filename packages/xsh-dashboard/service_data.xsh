##! Service work, health and state derived from decoded API responses.
use format
use metrics
use model

## One event result and its tone.
export type EventResult = {result: Str, tone: Str}
## One operation result share.
export type ResultShare = {result: Str, tone: Str, count: Int}
## Application work overview for the service list and overview.
export type WorkOverview = {http: Bool, events: Int, count: Int, failures: Int, mean_ms: Float?, max_ms: Float?, traffic: metrics.Track, failure_track: metrics.Track, mean_track: metrics.Track}
## Ranked service verdict.
export type ServiceState = {rank: Int, health: Str?, note: Str}

pure overview_http(data: model.ApplicationSummary) -> Bool {
  if data.totals != null { ((data.totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)).requests > 0) } else { false }
}

## Build one bucket track for application summary data.
export pure application_track(data: model.ApplicationSummary, kind: Str) -> metrics.Track {
  let http = overview_http(data)
  var by_time: Map[model.SummaryBucket] = {}
  for bucket in data.buckets { by_time[f"{bucket.atMs}"] = bucket }
  let span = data.toMs - data.fromMs
  let count = if span <= 0 { 0 } else { (span + data.stepMs - 1) / data.stepMs }
  var times: List[Int] = []
  var values: List[Float?] = []
  for i in range(count) {
    let at = data.fromMs + i * data.stepMs
    times += [at]
    let key = f"{at}"
    if key not in by_time {
      values += [null]
      continue
    }
    let bucket = by_time.get(key)?
    if kind == "traffic" {
      let measured = if http { bucket.requests } else { bucket.events }
      let remaining = data.toMs - at
      let step = if remaining < data.stepMs and remaining > 0 { remaining } else { data.stepMs }
      let denom = if step <= 0 { 1 } else { step }
      values += [measured.float() * 60000.0 / denom.float()]
    } else if kind == "failure" {
      if http {
        if bucket.requests == 0 { values += [null] } else { values += [bucket.status5xx.float()] }
      } else {
        values += [(bucket.failed - bucket.cancelled).float()]
      }
    } else {
      let measured = if http { bucket.requests } else { bucket.events }
      if measured == 0 { values += [null] } else {
        let duration = if http { bucket.requestDurationMsSum } else { bucket.durationMsSum }
        values += [duration / measured.float()]
      }
    }
  }
  metrics.Track(times:, values:)
}

## Compute application work overview from a summary.
export pure application_overview(data: model.ApplicationSummary) -> Result[WorkOverview, Error] {
  let http = overview_http(data)
  let events = if data.totals != null { (data.totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)).events } else { 0 }
  let totals = data.totals
  let failed_raw = if totals != null { (totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)).failed - (totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)).cancelled } else { 0 }
  if failed_raw < 0 { fail "cancellations exceed unsuccessful events" }
  let total_count = if http { if totals != null { (totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)).requests } else { 0 } } else { events }
  let failures = if http { if totals != null { (totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)).status5xx } else { 0 } } else { failed_raw }
  var mean_ms: Float? = null
  var max_ms: Float? = null
  if totals != null and total_count > 0 {
    let item = totals ?? model.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0.0, requestDurationMsMax: 0.0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0.0, durationMsMax: 0.0, firstAtMs: 0, lastAtMs: 0)
    let duration = if http { item.requestDurationMsSum } else { item.durationMsSum }
    mean_ms = duration / total_count.float()
    max_ms = if http { item.requestDurationMsMax } else { item.durationMsMax }
  }
  Ok(WorkOverview(http:, events:, count: total_count, failures:, mean_ms:, max_ms:, traffic: application_track(data, "traffic"), failure_track: application_track(data, "failure"), mean_track: application_track(data, "mean")))
}

## One ranked service verdict.
export pure service_state(service: model.Service, work: WorkOverview?) -> ServiceState {
  let probe = service.health
  if probe != null and (probe?.status ?? "") == "down" {
    let p = probe ?? model.ServiceHealth(status: "down", atMs: null, ms: null, httpStatus: null, reason: null, checks: [])
    let status = p.httpStatus
    var parts: List[Str] = ["down"]
    if status != null { parts += [f"answers {status ?? 0}"] }
    let reason = p.reason ?? ""
    if reason != "" and reason != f"http {status ?? 0}" { parts += [reason] }
    return ServiceState(rank: 0, health: "critical", note: parts.join(", "))
  }
  if probe != null and (probe?.status ?? "") == "degraded" {
    let p = probe ?? model.ServiceHealth(status: "degraded", atMs: null, ms: null, httpStatus: null, reason: null, checks: [])
    let labels = [f"{check.name} {check.status}" for check in p.checks]
    let note = if labels.is_empty() { "degraded" } else { labels.join(", ") }
    return ServiceState(rank: 2, health: "elevated", note:)
  }
  var failing: Str? = null
  if work != null and (work ?? WorkOverview(http: false, events: 0, count: 0, failures: 0, mean_ms: null, max_ms: null, traffic: metrics.Track(times: [], values: []), failure_track: metrics.Track(times: [], values: []), mean_track: metrics.Track(times: [], values: []))).count >= 20 {
    failing = format.failing_health((work ?? WorkOverview(http: false, events: 0, count: 0, failures: 0, mean_ms: null, max_ms: null, traffic: metrics.Track(times: [], values: []), failure_track: metrics.Track(times: [], values: []), mean_track: metrics.Track(times: [], values: []))).failures.float(), (work ?? WorkOverview(http: false, events: 0, count: 0, failures: 0, mean_ms: null, max_ms: null, traffic: metrics.Track(times: [], values: []), failure_track: metrics.Track(times: [], values: []), mean_track: metrics.Track(times: [], values: []))).count.float())
  }
  if failing == "critical" or failing == "elevated" {
    return ServiceState(rank: if failing == "critical" { 1 } else { 2 }, health: failing, note: "work is failing")
  }
  if probe != null and (probe?.status ?? "") == "ok" {
    return ServiceState(rank: 3, health: "ok", note: "up")
  }
  if work != null and (work ?? WorkOverview(http: false, events: 0, count: 0, failures: 0, mean_ms: null, max_ms: null, traffic: metrics.Track(times: [], values: []), failure_track: metrics.Track(times: [], values: []), mean_track: metrics.Track(times: [], values: []))).events > 0 {
    return ServiceState(rank: 3, health: "ok", note: "running")
  }
  ServiceState(rank: 4, health: null, note: if service.lifecycle == "finite" { "idle" } else { "no data" })
}

## Result shares as the services list and deployment summary count them.
export pure summary_shares(totals: model.ApplicationTotals) -> List[ResultShare] {
  if totals.requests > 0 {
    return [
      ResultShare(result: "2xx", tone: "blue", count: totals.status2xx),
      ResultShare(result: "3xx", tone: "aqua", count: totals.status3xx),
      ResultShare(result: "4xx", tone: "violet", count: totals.status4xx),
      ResultShare(result: "5xx", tone: "critical", count: totals.status5xx)
    ]
  }
  [ResultShare(result: "ok", tone: "blue", count: totals.events - totals.failed), ResultShare(result: "cancelled", tone: "ghost", count: totals.cancelled), ResultShare(result: "failed", tone: "critical", count: totals.failed - totals.cancelled)]
}

pure tone_rank(tone: Str) -> Int {
  match tone {
    "blue" => 0
    "aqua" => 1
    "ghost" => 2
    "violet" => 3
    "serious" => 4
    "critical" => 5
    else => 6
  }
}

## Result shares grouped from events.
export pure event_result_shares(events: List[EventResult]) -> List[ResultShare] {
  var order: List[Str] = []
  var found: Map[ResultShare] = {}
  for event in events {
    let key = event.result
    if key not in found {
      order += [key]
      found[key] = ResultShare(result: event.result, tone: event.tone, count: 0)
    }
    let current = found.get(key)?
    found[key] = ResultShare(result: current.result, tone: current.tone, count: current.count + 1)
  }
  var shares: List[ResultShare] = []
  for key in order { shares += [found.get(key)?] }
  shares
    |> sort-by(desc: true) { |share| share.count }
    |> sort-by { |share| tone_rank(share.tone) }
}

## Latest start of a window with at most capacity events, newest buckets first.
export pure newest_window_start(summary: model.ApplicationSummary, capacity: Int) -> Int {
  let ordered = summary.buckets |> sort-by(desc: true) { |bucket| bucket.atMs }
  var start = if ordered.is_empty() { summary.fromMs } else { ordered[0].atMs }
  var events = 0
  for bucket in ordered {
    events = events + bucket.events
    if events > capacity { return start }
    start = bucket.atMs
  }
  summary.fromMs
}

## Latest reported level for one resource field.
export pure latest_level(points: List[model.ResourcePoint], field: Str) -> Float? {
  var index = points.len() - 1
  while index >= 0 {
    let value = match field { "cpu" => points[index].cpuCores, "mem" => points[index].memoryBytes, else => points[index].ioBytesPerSec }
    if value != null { return value }
    index = index - 1
  }
  null
}

## Mean level for one resource field.
export pure mean_level(points: List[model.ResourcePoint], field: Str) -> Float? {
  var total = 0.0
  var count = 0
  for point in points {
    let value = match field { "cpu" => point.cpuCores, "mem" => point.memoryBytes, else => point.ioBytesPerSec }
    if let found = value { total = total + found; count = count + 1 }
  }
  if count == 0 { return null }
  total / count.float()
}

## Peak level for one resource field.
export pure peak_level(points: List[model.ResourcePoint], field: Str) -> Float? {
  var peak: Float? = null
  for point in points {
    let value = match field { "cpu" => point.cpuCores, "mem" => point.memoryBytes, else => point.ioBytesPerSec }
    if let found = value {
      if peak == null or found > (peak ?? found) { peak = found }
    }
  }
  peak
}

## Health bar state class.
export pure bar_state(bar: model.HealthBar) -> Str {
  if bar.probes == 0 { return "none" }
  if bar.up == bar.probes { return "up" }
  if bar.up == 0 { return "down" }
  "degraded"
}

## Uptime percentage across bars.
export pure health_uptime(bars: List[model.HealthBar]) -> Float? {
  var probes = 0
  var up = 0
  for bar in bars { probes = probes + bar.probes; up = up + bar.up }
  if probes == 0 { return null }
  up.float() / probes.float() * 100.0
}

## Mean latency across bars.
export pure health_mean_latency(bars: List[model.HealthBar]) -> Float? {
  var total = 0.0
  var count = 0
  for bar in bars {
    if let mean = bar.meanMs { total = total + mean; count = count + 1 }
  }
  if count == 0 { return null }
  total / count.float()
}

## Render an uptime percentage without trailing zeros where possible.
export pure uptime_text(up: Float?) -> Str {
  if up == null { return format.ONE }
  format.fixed_round(up ?? 0.0, 2) + "%"
}
