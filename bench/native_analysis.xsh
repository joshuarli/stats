##! Evaluate native soak evidence without contacting the deployment.
const HOUR = 3600000
type Fields = Map[Any]
type Actor = {states: Map[Int], truncated: Bool}
type Process = {startedAt: Str, oomKilled: Bool}
type Row = {atMs: Int, rss: Int, database: Int, counters: Map[Int], gauges: Map[Int]}
type Writes = {accepted: Int}
type App = {databaseBytes: Int, cleanupBacklog: Int, liveInvocations: Int, writes: Writes}
type Producer = {queued: Int, sent: Int, dropped: Int}

pure number(row: Fields, key: Str) -> Int {
  match row.get(key) { Ok(value) => value.require(Int) ?? -1, Err(_) => -1 }
}

pure text(row: Fields, key: Str) -> Str {
  match row.get(key) { Ok(value) => value.require(Str) ?? "", Err(_) => "" }
}

proc sample(row: Fields) -> Result[Row, Error] {
  let resources = row.get("resources")?.require(Fields)?
  let app = row.get("application")?.require(App)?
  let bridge = row.get("bridge")?.require(Fields)?.get("producer")?.require(Producer)?
  let actors = row.get("actors")?.require(Map[Actor])?
  var gauges: Map[Int] = {cleanupBacklog: app.cleanupBacklog, bridgeQueued: bridge.queued}
  for name in actors.keys() {
    var count = 0
    let states = actors.get(name)?.states
    for key in states.keys() { count += states.get(key)? }
    gauges = gauges.set("actors:" + name, count)
  }
  let counters: Map[Int] = {liveInvocations: app.liveInvocations, accepted: app.writes.accepted,
    bridgeSent: bridge.sent, bridgeDropped: bridge.dropped}
  Ok(Row(atMs: row.get("atMs")?.require(Int)?, rss: resources.get("rssBytes")?.require(Int)?,
    database: app.databaseBytes, counters: counters, gauges: gauges))
}

proc median(values: List[Int]) -> Result[Float, Error] {
  fail "missing comparison window" if values.is_empty()
  let sorted = values |> sort() |> collect()
  Ok((sorted[(values.len() - 1) / 2].float() + sorted[values.len() / 2].float()) / 2.0)
}

proc compare(samples: List[Row], base: Fields, gaps: List[Str]) -> Result[Fields, Error] {
  let anchor = samples[0].atMs
  let retained = [s for s in samples if s.atMs - anchor >= 6 * HOUR]
  let prior = [s.rss for s in retained if s.atMs - anchor < 12 * HOUR]
  let final = [s for s in retained if s.atMs - anchor >= 12 * HOUR and s.atMs - anchor <= 24 * HOUR]
  if prior.is_empty() or final.is_empty() { return Ok(base.set("causes", ["missing comparison windows"])) }
  let old = median(prior)?
  let current = median([s.rss for s in final])?
  fail "zero baseline" if old == 0.0
  let change = current / old - 1.0
  let stable = change >= -0.05 and change <= 0.05
  let rss = {precedingSixHourMedianBytes: old, finalTwelveHourMedianBytes: current, relativeChange: change, pass: stable}
  var names = ["cleanupBacklog", "bridgeQueued"]
  var extra: Map[Bool] = {}
  for s in final {
    for key in s.gauges.keys() {
      if key.starts_with("actors:") { extra = extra.set(key, true) }
    }
  }
  names = names + (extra.keys() |> sort() |> collect())
  var trends: Fields = {}
  var growing: List[Str] = []
  for name in names {
    var medians: List[Float] = []
    var slope = 0.0
    for i in range(12) {
      let start = anchor + (12 + i) * HOUR
      let middle = median([s.gauges.get(name)? for s in final if s.atMs >= start and s.atMs < start + HOUR])?
      medians = medians.push(middle)
      slope += (i.float() - 5.5) * middle
    }
    # Sum of squared deviations of 0..11 from their mean is 143.
    slope = slope / 143.0
    trends = trends.set(name, {hourlyMedians: medians, slopePerHour: slope, noUpwardTrendDemonstrated: slope <= 0.0})
    if slope > 0.0 { growing = growing.push("upward hourly median trend: " + name) }
  }
  var causes: List[Str] = []
  var traffic: Fields = {}
  for name in ["liveInvocations", "accepted", "bridgeSent", "bridgeDropped"] {
    let first = retained[0].counters.get(name)?
    var previous = first
    var reset = false
    for s in retained {
      let value = s.counters.get(name)?
      if value < previous { reset = true }
      previous = value
    }
    traffic = traffic.set(name, {delta: previous - first, counterRegression: reset})
    if reset { causes = causes.push("counter regression: " + name) }
  }
  if !stable { causes = causes.push("RSS median outside 5 percent bound") }
  causes = causes + growing
  let measured = causes.is_empty()
  if !gaps.is_empty() { causes = causes.push("unobserved queue or lifecycle coverage remains") }
  let verdict = if !stable { "fail" } else if causes.is_empty() { "pass" } else { "blocked" }
  let database = {afterWarmup: retained[0].database, final: retained[retained.len() - 1].database}
  Ok(base.set("state", verdict).set("causes", causes).set("measuredPlateauPass", measured)
    .set("rss", rss).set("trends", trends).set("traffic", traffic).set("retainedDatabaseBytes", database))
}

proc metrics(samples: List[Fields], base: Fields, gaps: List[Str]) -> Result[Fields, Error] {
  let rows = [sample(s)? for s in samples]
  compare(rows, base, gaps)
}

pure fields_of(row: Fields, key: Str) -> Fields {
  let empty: Fields = {}
  match row.get(key) { Ok(value) => value.require(Fields) ?? empty, Err(_) => empty }
}

## Analyze the captured records in order. Missing evidence always blocks acceptance.
export proc analyze(records: List[Map[Any]]) -> Result[Map[Any], Error] {
  if records.is_empty() or text(records[0], "kind") != "start" {
    return Ok({state: "blocked", causes: ["missing start record"]})
  }
  let start = records[0]
  let samples = [row for row in records if text(row, "kind") == "sample"]
  let ends = [row for row in records if text(row, "kind") == "end"]
  var issues: Map[Bool] = {}
  if !rx"^stats:[a-f0-9]{12}$".matches(text(start, "image")) or number(start, "version") <= 0 or
      number(start, "samplerPid") <= 0 or !rx"^[a-f0-9]{64}$".matches(text(start, "scriptSha256")) {
    issues = issues.set("missing or invalid collector or deployment identity", true)
  }
  let gaps = match start.get("gaps") { Ok(value) => value.require(List[Str]) ?? [""], Err(_) => [""] }
  if "" in gaps { issues = issues.set("missing or invalid coverage declaration", true) }
  if ends.len() != 1 or text(records[records.len() - 1], "kind") != "end" or (ends[0].get("complete") ?? false) != true {
    issues = issues.set("collection not complete", true)
  }
  if !ends.is_empty() and (number(ends[0], "completedSamples") != samples.len() or number(ends[0], "degradedSamples") != 0) {
    issues = issues.set("completion counts or unavailable groups", true)
  }
  if samples.len() != number(start, "samples") { issues = issues.set("sample count or sequence mismatch", true) }
  let interval = if "intervalSeconds" in start { number(start, "intervalSeconds") } else { 60 }
  var previous = -1
  var identity: Str? = null
  for i in range(samples.len()) {
    let s = samples[i]
    if number(s, "index") != i { issues = issues.set("sample count or sequence mismatch", true) }
    for key in ["resources", "actors", "application", "bridge"] {
      if "error" in s or !(key in s) or "unavailable" in fields_of(s, key) or s.get(key)?.require(Fields) is Err(_) {
        issues = issues.set("sample error or unavailable group", true)
      }
    }
    let actors = fields_of(s, "actors")
    for name in actors.keys() {
      if (fields_of(actors, name).get("truncated") ?? false) == true {
        issues = issues.set("truncated actor population", true)
      }
    }
    let resources: Any = fields_of(s, "resources")
    match resources.require(Process) {
      Ok(info) => {
        if info.startedAt == "" { issues = issues.set("missing application process identity", true) }
        if info.oomKilled or (identity != null and identity != info.startedAt) { issues = issues.set("application restart or OOM", true) }
        identity = info.startedAt
      }
      Err(_) => issues = issues.set("missing application process identity", true)
    }
    let at = number(s, "atMs")
    if at <= previous { issues = issues.set("nonmonotonic sample timestamps", true) }
    previous = at
    if let Ok(delay) = s.get("latenessSeconds") {
      let seconds = match delay.require(Int) { Ok(value) => value.float(), Err(_) => delay.require(Float) ?? -1.0 }
      if seconds < 0.0 or seconds > interval.float() { issues = issues.set("sample delayed by more than one interval", true) }
    }
  }
  if samples.is_empty() or previous - number(samples[0], "atMs") < 24 * HOUR {
    issues = issues.set("less than 24 hours observed", true)
  }
  let deployment: Fields = {image: start.get("image") ?? null, version: start.get("version") ?? null}
  let base: Fields = {state: "blocked", causes: issues.keys() |> sort() |> collect(), samples: samples.len(),
    deployment: deployment, coverageGaps: start.get("gaps") ?? null, warmupHours: 6}
  if !issues.is_empty() { return Ok(base) }
  match metrics(samples, base, gaps) {
    Ok(report) => Ok(report)
    Err(_) => Ok(base.set("causes", ["missing or invalid required metric"]))
  }
}
