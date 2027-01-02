use observe_http
use observe_model

const NOW = 1793600000000

pure journey_text() -> Str {
  "{\"schemaVersion\":1,\"source\":\"range\",\"range\":\"6h\",\"cache\":false,\"outcome\":\"ok\",\"startedAtMs\":1793600000000,\"durationMs\":1500,\"trace\":{\"traceId\":\"11111111111111111111111111111111\",\"spanId\":\"2222222222222222\"},\"work\":{\"fetch_us\":1490000,\"query_us\":1400000,\"render_us\":10000},\"asset\":\"index-123.js\",\"dropped\":0}"
}

proc patched(patch_json: Str) -> Result[Any, Error] {
  let base = json.decode(journey_text())?.require(Map[Any])?
  let patch = json.decode(patch_json)?.require(Map[Any])?
  var merged: Map[Any] = {}
  for key in base.keys() { merged[key] = base.get(key) ?? null }
  for key in patch.keys() { merged[key] = patch.get(key) ?? null }
  Ok(merged)
}

test observe_dispatch_service_and_path_rules {
  assert observe_http.api_service("/api/observe/tansu/external") == "tansu"
  assert observe_http.api_service("/api/observe/usr-memories/issues") == "usr-memories"
  assert observe_http.api_service("/api/observe/Bad/external") == null
  assert observe_http.api_service("/api/observe/") == null
  assert observe_http.ingest_service("/ingest/observe/v1/tansu/batches") == "tansu"
  assert observe_http.ingest_service("/ingest/observe/v1/tansu/nope") == null
  assert observe_http.is_summary_path("/api/observe/tansu/external/telemetry/summary")
  assert !observe_http.is_summary_path("/api/observe/tansu/external/telemetry")
  assert observe_http.state_write_cap("POST", "/api/observe/tansu/issues/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef/state") == 256
  assert observe_http.state_write_cap("GET", "/api/observe/tansu/issues/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef/state") == null
  assert observe_http.state_write_cap("POST", "/api/observe/tansu/issues/bad/state") == null
  assert observe_http.cross_site_write("GET", "https://evil", "https://stats", "cross-site") == false
  assert observe_http.cross_site_write("POST", "https://evil", "https://stats", null)
  assert !observe_http.cross_site_write("POST", "https://stats", "https://stats", "same-origin")
  assert observe_http.cross_site_write("POST", null, "https://stats", "cross-site")
  assert observe_http.is_json_content_type("application/json; charset=utf-8")
  assert !observe_http.is_json_content_type("text/plain")
  assert observe_http.starts_json("application/jsonx")
  assert observe_http.accepted_coding(null) == null
  assert observe_http.accepted_coding("br, gzip") == "br"
  assert observe_http.accepted_coding("gzip") == "gzip"
  assert observe_http.accepted_coding("identity") == null
  assert observe_http.accepted_coding("br;q=0, gzip;q=0.5") == "gzip"
  assert observe_http.accepted_coding("br;q=0, *") == "gzip"
}

test server_timing_parser_is_bounded {
  let work = observe_http.read_timings("app-dispatch;dur=140.000, app-store;dur=120.125, app-query;dur=37.000, app-issues;dur=7.000, app-read;dur=44.000, app-encode;dur=0.250, secret;dur=12, app-invalid;dur=900, app-query;dur=NaN")
  assert (work.get("dispatch_us") ?? 0) == 140000
  assert (work.get("store_us") ?? 0) == 120125
  assert (work.get("query_us") ?? 0) == 37000
  assert (work.get("issues_us") ?? 0) == 7000
  assert (work.get("read_us") ?? 0) == 44000
  assert (work.get("encode_us") ?? 0) == 250
  assert work.len() == 6
  assert observe_http.read_timings("x".repeat(600)?).is_empty()
}

test browser_journey_validation_rejects_arbitrary_fields_and_bad_timings {
  let maybe = observe_http.decode_browser_journey(patched("{}")?, NOW)
  assert maybe != null
  let valid = maybe ?? observe_http.BrowserJourney(schemaVersion: 0, source: "", range: "", cache: false, outcome: "", startedAtMs: 0, durationMs: 0.0, trace: observe_http.JourneyTrace(traceId: "", spanId: ""), work: {}, asset: "", dropped: 0)
  assert valid.source == "range" and valid.range == "6h" and valid.outcome == "ok"
  assert valid.startedAtMs == NOW and valid.durationMs == 1500.0 and valid.asset == "index-123.js" and valid.dropped == 0
  assert valid.trace.traceId == "11111111111111111111111111111111" and valid.trace.spanId == "2222222222222222"
  assert (valid.work.get("fetch_us") ?? 0) == 1490000
  for patch in [
    "{\"release\":\"forged\"}",
    "{\"service\":\"other\"}",
    "{\"url\":\"secret\"}",
    "{\"source\":{}}",
    "{\"work\":{\"sql\":1}}",
    "{\"work\":{\"query_us\":-1}}",
    "{\"work\":{\"query_us\":1000000000000000}}",
    "{\"work\":{\"query_us\":1.5}}",
    "{\"trace\":{\"traceId\":\"00000000000000000000000000000000\",\"spanId\":\"2222222222222222\"}}",
    "{\"durationMs\":null}",
    "{\"startedAtMs\":0}",
    "{\"asset\":\"https://private/?token=secret\"}",
    "{\"dropped\":-1}",
  ] {
    assert observe_http.decode_browser_journey(patched(patch)?, NOW) == null, patch
  }
}
