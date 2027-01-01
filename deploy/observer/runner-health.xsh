type Stalled = {lane: Str, reason: Str}
type Runner = {ok: Bool, reason: Str?, pending: Int?, verified: Bool?, disconnected: List[Str]?, queued: Int?, queued_by_lane: Map[Int?]?, stalled: List[Stalled]?}
type Sample = {at: Int, result: Runner}
type Input = {now: Int, sample: Sample?}
type Check = {status: Str, detail: Str}
type Health = {service: Str, status: Str, checks: Map[Check]}
type Response = {status: Int, body: Health}

pure project(input: Input, queued_present: Bool, lane_order: List[Str]) -> Result[Response, Error] {
  var checks: Map[Check] = {}
  let sample = input.sample
  if sample == null {
    checks["coordinator"] = Check(status: "degraded", detail: "missing or stale observation")
    return Ok(Response(status: 503, body: Health(service: "smolrunners-macos", status: "down", checks: checks)))
  }
  let result = sample.result
  if (input.now - sample.at > 30000) or result.reason == "controller" {
    checks["coordinator"] = Check(status: "degraded", detail: "missing or stale observation")
    return Ok(Response(status: 503, body: Health(service: "smolrunners-macos", status: "down", checks: checks)))
  }
  if result.reason == "lanes" {
    checks["lanes"] = Check(status: "degraded", detail: "configuration mismatch")
  }
  if result.reason == "scheduler" {
    checks["scheduler"] = Check(status: "degraded", detail: "missing, invalid or stale snapshot")
  }
  if result.pending != null and result.pending != 0 {
    checks["registrations"] = Check(status: "degraded", detail: f"{result.pending} unconfirmed removals")
  }
  if result.verified != true {
    checks["vm"] = Check(status: "degraded", detail: "unverified")
  }
  for lane in result.disconnected ?? [] {
    checks[lane] = Check(status: "degraded", detail: "session stale")
  }
  if queued_present and result.queued == null {
    guard let queued_by_lane = result.queued_by_lane else { fail "missing queued_by_lane" }
    var unknown: List[Str] = []
    for key in lane_order {
      let value = queued_by_lane[key]
      if value == null { unknown += [key] }
    }
    let detail = "demand unknown for " + unknown.join(", ")
    checks["github"] = Check(status: "degraded", detail: detail[0..256])
  }
  guard let stalled = result.stalled else { fail "missing stalled" }
  for job in stalled {
    checks[job.lane] = Check(status: "degraded", detail: job.reason)
  }
  if !result.ok and checks.len() == 0 {
    checks["coordinator"] = Check(status: "degraded", detail: "unavailable")
  }
  let health = if result.ok { "ok" } else { "degraded" }
  Ok(Response(status: 200, body: Health(service: "smolrunners-macos", status: health, checks: checks)))
}

cli main(file: Path) {
  let text = file.read_text()?
  let input = json.decode(text)?.require(Input)?
  var queued_present = false
  var lane_order: List[Str] = []
  if input.sample != null {
    queued_present = "queued" in json.declared_keys(text, path: ["sample", "result"])?
    if queued_present and input.sample.result.queued == null and input.sample.result.queued_by_lane != null {
      lane_order = json.declared_keys(text, path: ["sample", "result", "queued_by_lane"])?
    }
  }
  print (json.encode(project(input, queued_present, lane_order)?)?)
}
