##! Route, query-option, malformed-response and escaping edge coverage.
use model
use pages
use routes

const HOST_ID = "h_00000000000000000000000000000000"
const UNKNOWN_HOST_ID = "h_ffffffffffffffffffffffffffffffff"
const SAMPLE_NOW = 1793832352000
const FINGERPRINT = "0000000000000000000000000000000000000000000000000000000000000000"

pure jstr(text: Str) -> Str { json.encode(text) ?? "\"\"" }

pure btext(text: Str) -> Bytes { bytes.from_text(text) ?? b"" }
pure ble(value: Int, width: Int) -> Bytes { bytes.pack_le(value, width) ?? b"" }
pure bfloat(value: Float) -> Bytes { bytes.pack_float(value, "binary64", "little") ?? b"" }
pure bints(values: List[Int]) -> Bytes { bytes.from_ints(values) ?? b"" }
pure bzero(length: Int) -> Bytes { bytes.zero(length) ?? b"" }

pure json_answer(status: Int, body: Str) -> model.ApiResponse {
  model.ApiResponse(status:, media: "application/json", body: btext(body))
}

pure history_answer(body: Bytes) -> model.ApiResponse {
  model.ApiResponse(status: 200, media: "application/vnd.stats.history.v1", body:)
}

pure sample_frame(host_id: Str, samples: Int) -> Bytes {
  let ms = 1793830000000
  let to_ms = ms + 60000
  let columns = if samples == 1 {
    """[{"name":"atMs","type":"f64","nullable":false},{"name":"coverageMs","type":"f64","nullable":false},{"name":"partial","type":"u8","nullable":false}]"""
  } else { "[]" }
  let summary_meta = f"""{{"hostId":"{host_id}","fromMs":{ms},"toMs":{to_ms},"stepMs":60000,"resolution":"raw","kind":"summary"}}"""
  let disks_meta = f"""{{"hostId":"{host_id}","fromMs":{ms},"toMs":{to_ms},"stepMs":60000,"resolution":"raw","kind":"disks"}}"""
  let nets_meta = f"""{{"hostId":"{host_id}","fromMs":{ms},"toMs":{to_ms},"stepMs":60000,"resolution":"raw","kind":"nets"}}"""
  let fs_meta = f"""{{"hostId":"{host_id}","fromMs":{ms},"toMs":{to_ms},"stepMs":60000,"resolution":"raw","kind":"filesystems"}}"""
  let block_meta = f"""{{"hostId":"{host_id}","fromMs":{ms},"toMs":{to_ms},"stepMs":60000,"resolution":"raw","kind":"block"}}"""
  let descriptor = f"""{{"metadata":{{"format":"stats-history","node":{{"form":"bundle","metadata":{{"hostId":"{host_id}"}},"entries":[{{"name":"summary","node":{{"form":"points","metadata":{summary_meta},"series":[{{"metadata":{{}},"table":"0"}}]}}}},{{"name":"disks","node":{{"form":"series","metadata":{disks_meta},"series":[]}}}},{{"name":"nets","node":{{"form":"series","metadata":{nets_meta},"series":[]}}}},{{"name":"filesystems","node":{{"form":"series","metadata":{fs_meta},"series":[]}}}},{{"name":"block","node":{{"form":"series","metadata":{block_meta},"series":[]}}}}]}}}},"tables":[{{"name":"0","rows":{samples},"columns":{columns}}}]}}"""
  let desc = btext(descriptor)
  let start = 16 + desc.len()
  let pad = (8 - start % 8) % 8
  let payload_len = if samples == 1 { 24 } else { 0 }
  let total = start + pad + payload_len
  let header = bytes.concat([btext("STC1"), ble(1, 2), ble(0, 2), ble(desc.len(), 4), ble(total, 4)])
  if samples == 1 {
    let payload = bytes.concat([bfloat(ms.float()), bfloat(60000.0), bints([0]), bzero(7)])
    bytes.concat([header, desc, bzero(pad), payload])
  } else {
    bytes.concat([header, desc, bzero(pad)])
  }
}

pure hosts_json(host_id: Str, name: Str, now_ms: Int) -> Str {
  f"""{{"hosts":[{{"hostId":{jstr(host_id)},"name":{jstr(name)},"createdAtMs":1,"revoked":false,"lastReceivedAtMs":{now_ms - 1000},"online":true,"freshness":{{"state":"reporting"}}}}]}}"""
}

pure empty_hosts_json() -> Str {
  """{"hosts":[]}"""
}

pure system_json(hostname: Str, os_text: Str, cpu_model: Str) -> Str {
  f"""{{"reportedAtMs":1,"system":{{"agent":"test-agent","hostname":{jstr(hostname)},"os":{jstr(os_text)},"kernel":"6.0-test","arch":"arm64","cpu":{{"threads":2,"model":{jstr(cpu_model)},"cores":2,"sockets":1,"maxMhz":3000}}}}}}"""
}

pure services_json(name: Str, health_url: Str?) -> Str {
  let health_json = if health_url == null { "null" } else { """{"status":"ok","atMs":1,"ms":5,"httpStatus":200,"reason":null,"checks":[]}""" }
  let health_url_json = if health_url == null { "null" } else { jstr(health_url ?? "") }
  f"""{{"services":[{{"name":{jstr(name)},"hostIds":["{HOST_ID}"],"healthUrl":{health_url_json},"unit":null,"lifecycle":"continuous","createdAtMs":1,"expectedProducers":1,"latestStatus":"none","health":{health_json}}}]}}"""
}

pure empty_services_json() -> Str {
  """{"services":[]}"""
}

pure host_services_json(host_id: Str, service_name: Str, include_point: Bool) -> Str {
  let points = if include_point { """[{"atMs":0,"cpuCores":1.0,"memoryBytes":1024.0,"ioBytesPerSec":0.0}]""" } else { "[]" }
  f"""{{"hostId":{jstr(host_id)},"fromMs":0,"toMs":60000,"stepMs":60000,"resolution":"1m","services":[{{"name":{jstr(service_name)},"points":{points}}}]}}"""
}

pure summary_json(with_data: Bool) -> Str {
  let totals = """{"events":1,"failed":0,"cancelled":0,"requests":1,"requestDurationMsSum":10.0,"requestDurationMsMax":10.0,"status2xx":1,"status3xx":0,"status4xx":0,"status5xx":0,"durationMsSum":10.0,"durationMsMax":10.0,"firstAtMs":1000000,"lastAtMs":1000000}"""
  if with_data {
    f"""{{"provenance":"application","fromMs":1000000,"toMs":1060000,"stepMs":60000,"totals":{totals},"openIssues":1,"buckets":[{{"atMs":1000000,"events":1,"failed":0,"cancelled":0,"requests":1,"requestDurationMsSum":10.0,"requestDurationMsMax":10.0,"status2xx":1,"status3xx":0,"status4xx":0,"status5xx":0,"durationMsSum":10.0,"durationMsMax":10.0,"firstAtMs":1000000,"lastAtMs":1000000}}],"operations":[],"moreOperations":false}}"""
  } else {
    """{"provenance":"application","fromMs":1000000,"toMs":1060000,"stepMs":60000,"openIssues":0,"buckets":[],"operations":[],"moreOperations":false}"""
  }
}

pure events_json(with_event: Bool) -> Str {
  if with_event {
    """{"events":[{"provenance":"application","eventId":"e1","service":"web","receivedAtMs":1000000,"event":{"schemaVersion":1,"eventId":"e1","atMs":1000000,"operation":"http.get.x","outcome":"ok","durationMs":10,"work":{},"release":"v1","service":"web"}}]}"""
  } else { """{"events":[]}""" }
}

pure health_json(service: Str, include_bar: Bool) -> Str {
  let bars = if include_bar { """[{"atMs":0,"probes":1,"up":1,"meanMs":5.0}]""" } else { "[]" }
  f"""{{"service":"{service}","fromMs":0,"toMs":60000,"stepMs":60000,"bars":{bars}}}"""
}

pure deployments_json(service: Str, include_deployment: Bool) -> Str {
  if include_deployment {
    f"""{{"projectId":"{service}","worker":"{service}","enabled":true,"deployments":[{{"id":"d1","atMs":1000,"source":"api","message":null,"versions":[{{"id":"v1","percentage":100.0}}],"deferred":false}}],"versions":[{{"id":"v1","tag":"v1","message":null}}],"markers":[{{"deploymentId":"d1","markerId":"m1","hostIds":["{HOST_ID}"]}}]}}"""
  } else {
    f"""{{"projectId":"{service}","worker":"{service}","enabled":true,"deployments":[],"versions":[],"markers":[]}}"""
  }
}

pure comparison_json(service: Str, deployment_id: Str, window: Str, label: Str, unit: Str, source_detail: Str) -> Str {
  f"""{{"deploymentId":{jstr(deployment_id)},"window":{jstr(window)},"before":{{"fromMs":0,"toMs":1}},"after":{{"fromMs":2,"toMs":3}},"reasons":[],"reasonCodes":[],"warnings":[],"metrics":[{{"metric":"cpu","label":{jstr(label)},"unit":{jstr(unit)},"before":1.0,"after":2.0,"delta":1.0,"deltaPercent":100.0,"verdict":"unchanged","supersededBy":null,"reason":null}}],"sources":[{{"source":"hosts","status":"available","detail":{jstr(source_detail)}}}],"work":[],"hostIds":["{HOST_ID}"]}}"""
}

pure issues_json(state: Str, include_issue: Bool) -> Str {
  if include_issue {
    f"""{{"items":[{{"fingerprint":"{FINGERPRINT}","name":"Sample error","operation":"http.get.x","frame":"sample.ts:1:1","state":"{state}","occurrences":1,"firstAtMs":1,"lastAtMs":2,"versions":1,"firstVersion":"v1","lastVersion":"v1"}}],"next":null}}"""
  } else { """{"items":[],"next":null}""" }
}

pure occurrences_json(include_occurrence: Bool) -> Str {
  if include_occurrence {
    f"""{{"items":[{{"id":1,"invocationKey":"k1","traceId":null,"atMs":1000000,"version":"v1","source":"application","operation":"http.get.x","name":"Sample error","message":"boom","frames":[]}}],"next":null}}"""
  } else { """{"items":[],"next":null}""" }
}

proc edge_answer(target: Str, scenario: Str, now_ms: Int) -> Result[model.ApiResponse, Error] {
  let parsed = routes.parse_target(target)?
  let path = parsed.path
  let params = parsed.params
  let history = path.ends_with("/history")
  let media = if history { "application/vnd.stats.history.v1" } else { "application/json" }
  if scenario == "error" {
    return Ok(model.ApiResponse(status: 503, media:, body: btext(if history { "error" } else { r"""{"error":{"code":"unavailable","message":"down"}}""" })))
  }
  if scenario == "malformed" {
    return Ok(model.ApiResponse(status: 200, media:, body: btext(if history { "not a history frame" } else { "{not json" })))
  }
  if scenario == "shape" {
    return Ok(model.ApiResponse(status: 200, media:, body: btext(if history { "not a history frame" } else { "{}" })))
  }
  let single = scenario == "single"
  if path == "/api/v1/hosts" {
    return Ok(json_answer(200, if single { hosts_json(HOST_ID, "sample-host", now_ms) } else { empty_hosts_json() }))
  }
  if path == "/api/v1/services" {
    return Ok(json_answer(200, if single { services_json("web", null) } else { empty_services_json() }))
  }
  let host_history = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/history\z".captures(path)
  if !host_history.is_empty() {
    let host_id = host_history[1]
    return Ok(history_answer(sample_frame(host_id, if single { 1 } else { 0 })))
  }
  let host_system = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/system\z".captures(path)
  if !host_system.is_empty() {
    if single {
      return Ok(json_answer(200, system_json("sample-host", "Linux", "Sample CPU")))
    }
    return Ok(model.ApiResponse(status: 404, media: "application/json", body: btext(r"""{"error":{"code":"not_found","message":"missing"}}""")))
  }
  let host_services = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/services\z".captures(path)
  if !host_services.is_empty() {
    let host_id = host_services[1]
    return Ok(json_answer(200, host_services_json(host_id, "web", single)))
  }
  let compare = rx"\A/api/v1/services/([a-z][a-z0-9-]{0,31})/deployments/([^/]+)/comparison\z".captures(path)
  if !compare.is_empty() {
    let service = compare[1]
    let deployment_id = compare[2]
    let window = routes.param(params, "window") ?? "1h"
    return Ok(json_answer(200, comparison_json(service, deployment_id, window, "CPU", "%", "ok")))
  }
  let deployments = rx"\A/api/v1/services/([a-z][a-z0-9-]{0,31})/deployments\z".captures(path)
  if !deployments.is_empty() {
    let service = deployments[1]
    return Ok(json_answer(200, deployments_json(service, single)))
  }
  let health = rx"\A/api/v1/services/([a-z][a-z0-9-]{0,31})/health\z".captures(path)
  if !health.is_empty() {
    return Ok(json_answer(200, health_json(health[1], single)))
  }
  let occurrences = rx"\A/api/observe/([a-z][a-z0-9-]{0,31})/issues/[0-9a-f]{64}/occurrences\z".captures(path)
  if !occurrences.is_empty() {
    return Ok(json_answer(200, occurrences_json(single)))
  }
  let issues = rx"\A/api/observe/([a-z][a-z0-9-]{0,31})/issues\z".captures(path)
  if !issues.is_empty() {
    let state = if (routes.param(params, "state") ?? "open") == "resolved" { "resolved" } else { "open" }
    return Ok(json_answer(200, issues_json(state, single)))
  }
  let summary = rx"\A/api/observe/([a-z][a-z0-9-]{0,31})/external/telemetry/summary\z".captures(path)
  if !summary.is_empty() {
    return Ok(json_answer(200, summary_json(single)))
  }
  let events = rx"\A/api/observe/([a-z][a-z0-9-]{0,31})/external\z".captures(path)
  if !events.is_empty() {
    return Ok(json_answer(200, events_json(single)))
  }
  Ok(model.ApiResponse(status: 404, media: "application/json", body: btext(r"""{"error":{"code":"not_found","message":"missing"}}""")))
}

proc build_edge_responses(target: Str, scenario: Str, now_ms: Int) -> Result[Map[model.ApiResponse], Error] {
  var responses: Map[model.ApiResponse] = {}
  let first = pages.needs(target, now_ms)?
  for item in first {
    responses[item] = edge_answer(item, scenario, now_ms)?
  }
  let second = pages.needs_after(target, responses, now_ms)?
  for item in second {
    if item not in responses {
      responses[item] = edge_answer(item, scenario, now_ms)?
    }
  }
  Ok(responses)
}

pure edge_targets() -> List[Str] {
  [
    "/",
    "/?range=1h",
    "/?range=6h",
    "/?range=24h",
    "/?range=7d",
    "/?range=30d",
    "/?from=1793820000000&to=1793830000000",
    "/?sort=size",
    "/?sort=name&dir=desc",
    "/?sort=cpu&dir=asc",
    "/?sort=gpu",
    "/?sort=memory",
    "/?sort=load",
    "/?sort=diskSpace",
    "/?sort=diskIO",
    "/?sort=network",
    "/?page=2",
    "/?status=online",
    "/?status=stale",
    "/?status=offline",
    "/?status=unknown",
    "/?status=no%20samples",
    "/?status=revoked",
    "/?q=sample",
    "/?q=%3Cscript%3E",
    "/services",
    "/services?range=7d",
    "/services?from=1793820000000&to=1793830000000",
    "/host/" + HOST_ID,
    "/host/" + HOST_ID + "?range=24h",
    "/host/" + HOST_ID + "?from=1793820000000&to=1793830000000",
    "/host/" + HOST_ID + "?psi=10",
    "/host/" + HOST_ID + "?psi=60",
    "/host/" + HOST_ID + "?psi=300",
    "/host/" + HOST_ID + "?nets=all",
    "/service/web",
    "/service/web?section=overview",
    "/service/web?section=resources",
    "/service/web?section=deploys",
    "/service/web?section=errors",
    "/service/web?section=signals",
    "/service/web?section=errors&issues=resolved",
    "/service/web?section=errors&introduced=v1",
    "/service/web?section=deploys&deployment=d1",
    "/service/web?section=overview&result=ok",
    "/service/web?section=overview&operation=http.get.x",
    "/service/web?section=overview&event=e1",
    "/service/web?section=errors&issue=" + FINGERPRINT,
    "/service/web?range=24h",
    "/service/web?from=1793820000000&to=1793830000000",
    "/host/" + UNKNOWN_HOST_ID,
    "/service/ghost",
    "/?range=bogus&from=x&to=-1&sort=bogus&dir=bogus&page=0&status=bogus&psi=bogus&nets=bogus",
    "/service/web?section=bogus&issues=bogus&introduced=%3Cscript%3E&deployment=nope&issue=nope&result=nope&operation=nope&event=nope"
  ]
}

test every_route_and_query_option_renders_complete_html_across_edge_responses {
  let now = SAMPLE_NOW
  for scenario in ["empty", "single", "error", "malformed", "shape"] {
    for target in edge_targets() {
      let responses = build_edge_responses(target, scenario, now)?
      let page = pages.render(target, responses, now)?
      assert page.status == 200, f"{scenario} {target}: status {page.status}"
      let text = page.body.utf8()?
      assert text.starts_with("<!doctype html>"), f"{scenario} {target}: missing doctype"
      assert text.ends_with("</html>\n"), f"{scenario} {target}: missing closing html"
      assert text.find("<title>") != null, f"{scenario} {target}: missing title"
      assert text.find("<main class=\"content\"") != null, f"{scenario} {target}: missing main"
      assert text.find("</main>") != null, f"{scenario} {target}: missing main close"
    }
  }
}

test empty_history_frame_renders_the_host_empty_state {
  var responses = build_edge_responses("/host/" + HOST_ID, "empty", SAMPLE_NOW)?
  responses["/api/v1/hosts"] = json_answer(200, hosts_json(HOST_ID, "sample-host", SAMPLE_NOW))
  responses["/api/v1/hosts/" + HOST_ID + "/system"] = json_answer(200, system_json("sample-host", "Linux", "Sample CPU"))
  let page = pages.render("/host/" + HOST_ID, responses, SAMPLE_NOW)?
  assert page.status == 200
  let text = page.body.utf8()?
  assert text.starts_with("<!doctype html>")
  assert text.ends_with("</html>\n")
  assert text.find("No samples were accepted in this range.") != null
}

test hostile_host_service_and_metric_names_are_escaped_everywhere {
  let hostile = "\"><script>alert('x')</script>&"
  var fleet_responses = build_edge_responses("/", "single", SAMPLE_NOW)?
  fleet_responses["/api/v1/hosts"] = json_answer(200, hosts_json(HOST_ID, hostile, SAMPLE_NOW))
  fleet_responses["/api/v1/hosts/" + HOST_ID + "/system"] = json_answer(200, system_json(hostile, hostile, hostile))
  let fleet_page = pages.render("/", fleet_responses, SAMPLE_NOW)?
  let fleet_text = fleet_page.body.utf8()?
  assert fleet_text.find("<script>alert") == null
  assert fleet_text.find("<img src=x") == null
  assert fleet_text.find("&lt;script&gt;alert") != null

  var service_responses = build_edge_responses("/services", "single", SAMPLE_NOW)?
  service_responses["/api/v1/services"] = json_answer(200, services_json(hostile, null))
  let service_page = pages.render("/services", service_responses, SAMPLE_NOW)?
  let service_text = service_page.body.utf8()?
  assert service_text.find("<script>alert") == null
  assert service_text.find("&lt;script&gt;alert") != null
  assert service_text.find("href=\"/service/&quot;&gt;&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;&amp;") != null

  let host_target = "/host/" + HOST_ID
  var host_responses = build_edge_responses(host_target, "single", SAMPLE_NOW)?
  host_responses["/api/v1/hosts"] = json_answer(200, hosts_json(HOST_ID, hostile, SAMPLE_NOW))
  host_responses["/api/v1/hosts/" + HOST_ID + "/system"] = json_answer(200, system_json(hostile, hostile, hostile))
  host_responses["/api/v1/services"] = json_answer(200, services_json(hostile, null))
  let resource_target = f"/api/v1/hosts/{HOST_ID}/services?fromMs={SAMPLE_NOW - 3600000}&toMs={SAMPLE_NOW}"
  host_responses[resource_target] = json_answer(200, host_services_json(HOST_ID, hostile, true))
  let host_page = pages.render(host_target, host_responses, SAMPLE_NOW)?
  let host_text = host_page.body.utf8()?
  assert host_text.find("<script>alert") == null
  assert host_text.find("&lt;script&gt;alert") != null
  assert host_text.find("href=\"/service/&quot;&gt;&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;&amp;") != null

  let deploy_target = "/service/web?section=deploys"
  var deploy_responses = build_edge_responses(deploy_target, "single", SAMPLE_NOW)?
  for key in deploy_responses.keys() {
    if key.find("/comparison?window=") != null {
      let parsed_key = routes.parse_target(key)?
      let window = routes.param(parsed_key.params, "window") ?? "1h"
      deploy_responses[key] = json_answer(200, comparison_json("web", "d1", window, hostile, hostile, hostile))
    }
  }
  let deploy_page = pages.render(deploy_target, deploy_responses, SAMPLE_NOW)?
  let deploy_text = deploy_page.body.utf8()?
  assert deploy_text.find("<script>alert") == null
  assert deploy_text.find("&lt;script&gt;alert") != null
  assert deploy_text.find("title=\"&quot;&gt;&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;&amp;\"") != null
}
