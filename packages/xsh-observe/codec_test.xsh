use observe_codec
use observe_frames
use observe_model
use test_support

pure field(obj: Map[Any], key: Str) -> Any { obj.get(key) ?? null }

proc manifest_body(base: Map[Any], item: Map[Any]) -> Result[Str, Error] {
  if "text" in item {
    let text = observe_model.text_of(field(item, "text"))
    if text == null { return Err(observe_model.StoreError.Invalid("case text missing")) }
    return Ok(text ?? "")
  }
  if "body" in item { return Ok(json.encode(field(item, "body"))?) }
  let patches = observe_model.list_of(field(item, "events"))
  if patches == null { return Err(observe_model.StoreError.Invalid("case events missing")) }
  var events: List[Any] = []
  for raw in patches ?? [] {
    let patch = observe_model.map_of(raw) ?? {}
    var merged: Map[Any] = {}
    for key in base.keys() { merged[key] = field(base, key) }
    for key in patch.keys() { merged[key] = field(patch, key) }
    events += [merged]
  }
  var root: Map[Any] = {events: events}
  Ok(json.encode(root)?)
}

proc decoder_code(service: Str, text: Str, now_ms: Int) -> Str {
  match observe_codec.decode_batch(text, service, now_ms) {
    Ok(_) => ""
    Err(observe_model.DecodeError.Refused {code, ..}) => code
    Err(_) => "other"
  }
}

test golden_batches_round_trip_canonically {
  for name in ["golden.json", "golden-error.json", "golden-delivery.json", "golden-producer.json", "golden-producer-intervals.json", "golden-parent.json"] {
    let text = (p"fixtures/observe-ingest" / name).read_text()?
    let decoded = observe_codec.decode_batch(text, "tansu", 1793966400000)?
    assert observe_codec.encode_batch(decoded) == text.trim(), name
  }
  let valid = observe_codec.decode_batch(p"fixtures/observe-ingest/golden.json".read_text()?, "tansu", 1793966400000)?
  assert valid.events.len() == 2
  let first = valid.events[0]
  assert first.eventId == "01J8Z9K4Q7Y6V5X3W2T1S0R9P8"
  assert (first.work.get("bytes") ?? 0) == 1200
  assert (valid.events[1].work.get("results") ?? 0) == 3
}

test malformed_manifest_cases_are_rejected_whole {
  let manifest = json.decode(p"fixtures/observe-ingest/manifest.json".read_text()?)?.require(Map[Any])?
  let service = observe_model.text_of(field(manifest, "service")) ?? ""
  let now_ms = observe_model.int_of(field(manifest, "nowMs")) ?? 0
  let base = observe_model.map_of(field(manifest, "base")) ?? {}
  let cases = observe_model.list_of(field(manifest, "cases")) ?? []
  for raw in cases {
    let item = observe_model.map_of(raw) ?? {}
    let name = observe_model.text_of(field(item, "name")) ?? ""
    let expected = observe_model.text_of(field(item, "code")) ?? ""
    let body = manifest_body(base, item)?
    assert decoder_code(service, body, now_ms) == expected, f"{name}: {body}"
  }
}

test batch_limits_and_work_bounds {
  let manifest = json.decode(p"fixtures/observe-ingest/manifest.json".read_text()?)?.require(Map[Any])?
  let service = observe_model.text_of(field(manifest, "service")) ?? ""
  let now_ms = observe_model.int_of(field(manifest, "nowMs")) ?? 0
  let base = observe_model.map_of(field(manifest, "base")) ?? {}
  var events: List[Any] = []
  for index in range(observe_model.MAX_EVENTS) {
    var item: Map[Any] = {}
    for key in base.keys() { item[key] = field(base, key) }
    item["eventId"] = f"event-{observe_model.pad_number(index, 3)}"
    events += [item]
  }
  let at_limit: Map[Any] = {events: events}
  assert decoder_code(service, json.encode(at_limit)?, now_ms) == ""
  events += [{eventId: "event-over", schemaVersion: 1, atMs: now_ms - 1000, operation: "note.save", outcome: "ok", durationMs: 1, work: {}, release: "r1", service: "tansu"}]
  let over: Map[Any] = {events: events}
  assert decoder_code(service, json.encode(over)?, now_ms) == "too_many_events"
  let long_work = json.encode({events: [test_support.make_event("long-work", now_ms - 1000, work: {aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa: 1})]})?
  assert decoder_code(service, long_work, now_ms) == "invalid_work"
}

test interval_fixtures_round_trip_and_histogram_edges {
  let manifest = json.decode(p"fixtures/observe-ingest/intervals.json".read_text()?)?.require(Map[Any])?
  let service = observe_model.text_of(field(manifest, "service")) ?? ""
  let now_ms = observe_model.int_of(field(manifest, "nowMs")) ?? 0
  let scenarios = observe_model.list_of(field(manifest, "scenarios")) ?? []
  for scenario_raw in scenarios {
    let scenario = observe_model.map_of(scenario_raw) ?? {}
    let steps = observe_model.list_of(field(scenario, "steps")) ?? []
    for step_raw in steps {
      let step = observe_model.map_of(step_raw) ?? {}
      var relative = observe_model.text_of(field(step, "batch"))
      if relative == null { relative = observe_model.text_of(field(scenario, "batch")) }
      let path = p"fixtures/observe-ingest" / (relative ?? "")
      let text = path.read_text()?
      let decoded = observe_codec.decode_batch(text, service, now_ms)?
      assert observe_codec.encode_batch(decoded) == text.trim(), relative ?? ""
    }
  }
  let malformed = observe_model.list_of(field(manifest, "malformed")) ?? []
  for raw in malformed {
    let item = observe_model.map_of(raw) ?? {}
    let frame = field(item, "frame")
    let expected = observe_model.text_of(field(item, "code")) ?? ""
    let body = json.encode({events: [], intervals: [frame]})?
    assert decoder_code(service, body, now_ms) == expected, observe_model.text_of(field(item, "name")) ?? ""
  }
  let histogram = observe_model.map_of(field(manifest, "histogram")) ?? {}
  let edges = observe_model.list_of(field(histogram, "edges")) ?? []
  for raw in edges {
    let edge = observe_model.map_of(raw) ?? {}
    let ms = observe_model.safe_int(field(edge, "ms")) ?? 0
    let bucket = observe_model.safe_int(field(edge, "bucket")) ?? 0
    let upper = observe_model.safe_int(field(edge, "upperBoundMs")) ?? 0
    assert (observe_frames.histogram_bucket(ms)?) == bucket, f"bucket {ms}"
    assert (observe_frames.histogram_upper_bound(bucket)?) == upper, f"upper {bucket}"
  }
  assert observe_frames.histogram_bucket(-1) is Err(_)
  assert observe_frames.histogram_upper_bound(104) is Err(_)
}

test log4_histogram_merge_and_percentiles {
  let text = p"fixtures/observe-ingest/intervals/histogram-edges.json".read_text()?
  let batch = observe_codec.decode_batch(text, "tansu", 1793966400000)?
  let buckets = batch.intervals[0].series[0].buckets
  var target: Map[Int] = {}
  let merged = observe_frames.merge_histogram(target, buckets)?
  let merged2 = observe_frames.merge_histogram(merged, [[20, 1], [4, 1]])?
  assert (merged2.get("0") ?? 0) == 1
  assert (merged2.get("4") ?? 0) == 2
  assert (merged2.get("20") ?? 0) == 2
  assert (observe_frames.histogram_percentile(merged2, 0.5)?) == 14
  assert (observe_frames.histogram_percentile(merged2, 0.95)?) == 80
  assert (observe_frames.histogram_percentile({}, 0.5)?) == null
}
