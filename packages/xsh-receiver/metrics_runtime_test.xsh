##! Native metrics store, runtime snapshot, and aggregate health.
use health_check
use metrics_store
use runtime
use schema

const NOW = 1793510460000

test metric_store_records_and_reads_series {
  with db = sqlite.memory()? {
    metrics_store.initialize(db)?
    var state = metrics_store.default_state()
    let identity1 = r"""{"node":"xsh","release":"r1","sourceCommit":"abc","schemas":{"applicationEvents":1,"installation":16,"observations":null}}"""
    let payload1 = f"{{\"identity\":{identity1},\"families\":{{\"rss_bytes\":100,\"sqlite_statements\":{{\"installation\":5}}}}}}"
    state = metrics_store.record(db, state, 10000, payload1)?
    let payload2 = r"""{"identity":null,"families":{"rss_bytes":200}}"""
    state = metrics_store.record(db, state, 20000, payload2)?
    let series = json.decode(metrics_store.series_json(db, "rss_bytes", 0, 30000)?)?.require(Map[Any])?
    assert series.get("family")?.require(Str)? == "rss_bytes"
    assert series.get("identities")?.require(List[Any])?.len() == 2
    let points = series.get("points")?.require(List[Map[Any]])?
    assert points.len() == 2
    assert points[0].get("value")?.require(Int)? == 100 and points[1].get("value")?.require(Int)? == 200
    assert points[1].get("identity")?.require(Int)? == 1
    let statements = json.decode(metrics_store.series_json(db, "sqlite_statements", 0, 30000)?)?.require(Map[Any])?
    let statement_points = statements.get("points")?.require(List[Map[Any]])?
    assert statement_points.len() == 2
    assert statement_points[0].get("value")?.require(Map[Any])?.get("installation")?.require(Int)? == 5
    assert statement_points[1].get("value")? == null
    assert metrics_store.series_json(db, "unknown_family", 0, 30000) is Err(metrics_store.MetricError.UnknownFamily {..})

    let health = metrics_store.handle(db, "GET", "/health")?
    assert health.status == 200 and health.body.decode_lossy() == r"""{"status":"ok"}"""
    assert metrics_store.handle(db, "GET", "/native")?.status == 400
    assert metrics_store.handle(db, "GET", "/native?family=rss_bytes&from=0")?.status == 400
    assert metrics_store.handle(db, "GET", "/native?family=unknown&from=0&to=1")?.status == 400
    assert metrics_store.handle(db, "GET", "/native?family=rss_bytes&from=5&to=1")?.status == 400
    assert metrics_store.handle(db, "GET", "/native?family=rss_bytes&from=-1&to=1")?.status == 400
    let read = metrics_store.handle(db, "GET", "/native?family=rss_bytes&from=0&to=30000")?
    assert read.status == 200
    assert json.encode(json.decode(read.body.decode_lossy())?)? == json.encode(json.decode(metrics_store.series_json(db, "rss_bytes", 0, 30000)?)?)?
    assert metrics_store.handle(db, "POST", "/native?family=rss_bytes&from=0&to=1")?.status == 404
    assert metrics_store.handle(db, "GET", "/other")?.status == 404
  }
}

test metric_store_trims_overflow_and_expires_hourly {
  with db = sqlite.memory()? {
    metrics_store.initialize(db)?
    let _ = db.execute("BEGIN")?
    for i in range(8650) {
      let _ = db.execute("INSERT INTO native_runtime_samples VALUES (?, '{}')", [i * 1000])?
    }
    let _ = db.execute("COMMIT")?
    var state = metrics_store.default_state()
    state = metrics_store.record(db, state, 9000000, "{}")?
    let rows = sqlite.rows(db, "SELECT count(*) AS n, min(at_ms) AS oldest, max(at_ms) AS newest FROM native_runtime_samples")?
    assert rows[0].get("n")?.require(Int)? == 8640
    assert rows[0].get("newest")?.require(Int)? == 9000000
    assert rows[0].get("oldest")?.require(Int)? == 11000
    state = metrics_store.record(db, state, 9010000, "{}")?
    let grown = sqlite.rows(db, "SELECT count(*) AS n FROM native_runtime_samples")?
    assert grown[0].get("n")?.require(Int)? == 8641

    # Expiry deletes rows older than a day once the hour interval passes.
    let _ = db.execute("DELETE FROM native_runtime_samples")?
    let _ = db.execute("INSERT INTO native_runtime_samples VALUES (?, '{}'), (?, '{}')", [NOW - 90000000, NOW])?
    let fresh_state = metrics_store.StoreState(trimmed: true, expiredAt: NOW)
    let next_state = metrics_store.record(db, fresh_state, NOW + 3600000, "{}")?
    let remaining = sqlite.rows(db, "SELECT at_ms FROM native_runtime_samples ORDER BY at_ms")?
    assert remaining.len() == 2
    assert remaining[0].get("at_ms")?.require(Int)? == NOW
    assert remaining[1].get("at_ms")?.require(Int)? == NOW + 3600000
    assert next_state.expiredAt == NOW + 3600000
  }
}

test runtime_snapshot_and_native_payload {
  let process = runtime.measure_process(NOW)
  assert process.cpuUserUs >= 0 and process.cpuSystemUs >= 0 and process.rssBytes >= 0
  assert process.startTimeMs > 0
  let identity = json.decode(r"""{"release":"r1","sourceCommit":"abc","node":"xsh","schemas":{"installation":16,"applicationEvents":1,"observations":null}}""")?
  let db_state = runtime.SqliteState(name: "installation", statements: 3, statementUs: 40, transactions: 1, transactionUs: 20, busy: 0, mainBytes: 4096, walBytes: null, checkpoint: runtime.CheckpointInfo(busy: 0, log: 2, checkpointed: 2), retentionLatenessMs: null)
  let snapshot = runtime.make_snapshot(NOW, identity, process, 2, 1, 512, [db_state], runtime.TelemetryInfo(admitted: 3, sent: 2, dropped: 1, retries: 0, queueHigh: 4), 0)
  let rendered = json.decode(runtime.snapshot_json(snapshot)?)?.require(Map[Any])?
  assert rendered.get("atMs")?.require(Int)? == NOW
  assert rendered.get("activeRequests")?.require(Int)? == 2
  assert rendered.get("inflightStreams")?.require(Int)? == 1
  assert rendered.get("responseBytes")?.require(Int)? == 512
  let rendered_process = rendered.get("process")?.require(Map[Any])?
  assert rendered_process.get("startTimeMs")?.require(Int)? == process.startTimeMs
  assert rendered.get("sqlite")?.require(Map[Any])?.get("installation")?.require(Map[Any])?.get("statements")?.require(Int)? == 3
  let telemetry = rendered.get("telemetry")?.require(Map[Any])?
  assert telemetry.get("admitted")?.require(Int)? == 3 and telemetry.get("queueHigh")?.require(Int)? == 4
  let payload = json.decode(runtime.native_payload(snapshot)?)?.require(Map[Any])?
  let payload_identity = payload.get("identity")?.require(Map[Any])?
  assert payload_identity.get("processStartMs")?.require(Int)? == process.startTimeMs
  let families = payload.get("families")?.require(Map[Any])?
  assert families.get("rss_bytes")?.require(Int)? == process.rssBytes
  assert families.get("active_requests")?.require(Int)? == 2
  assert families.get("sqlite_statements")?.require(Map[Any])?.get("installation")?.require(Int)? == 3
  assert families.get("sqlite_wal_bytes")?.require(Map[Any])?.get("installation")? == null
  assert families.get("telemetry_admitted")?.require(Int)? == 3

  with db = sqlite.memory()? {
    metrics_store.initialize(db)?
    let state = runtime.sample_snapshot(db, metrics_store.default_state(), snapshot)?
    let points = json.decode(metrics_store.series_json(db, "rss_bytes", NOW - 1000, NOW + 1000)?)?.require(Map[Any])?.get("points")?.require(List[Map[Any]])?
    assert points.len() == 1
    assert points[0].get("value")?.require(Int)? == process.rssBytes
    let _ = state
  }
}

test aggregate_health_reports_probe_freshness_and_metrics_store {
  with installation = sqlite.memory()? {
    schema.initialize(installation)?
    with metrics = sqlite.memory()? {
      metrics_store.initialize(metrics)?
      let waiting = health_check.response(installation, metrics, NOW, "rev-1")?
      assert waiting.status == 200 and waiting.cache_control == "no-store"
      let body = json.decode(waiting.body.decode_lossy())?.require(Map[Any])?
      assert body.get("status")?.require(Str)? == "degraded"
      assert body.get("release")?.require(Str)? == "rev-1"
      assert body.get("checks")?.require(Map[Any])?.get("probes")?.require(Map[Any])?.get("detail")?.require(Str)? == "probe round stale"
      let _ = installation.execute("INSERT INTO service_probe_round (id, completed_at_ms) VALUES (1, ?)", [NOW - 1000])?
      let healthy = health_check.response(installation, metrics, NOW)?
      assert healthy.status == 200
      assert json.decode(healthy.body.decode_lossy())?.require(Map[Any])?.get("status")?.require(Str)? == "ok"
      let _ = installation.execute("UPDATE service_probe_round SET completed_at_ms = ? WHERE id = 1", [NOW - 200000])?
      let stale = health_check.response(installation, metrics, NOW)?
      assert json.decode(stale.body.decode_lossy())?.require(Map[Any])?.get("status")?.require(Str)? == "degraded"
      let down = health_check.response(installation, null, NOW)?
      assert down.status == 503
      assert json.decode(down.body.decode_lossy())?.require(Map[Any])?.get("status")?.require(Str)? == "down"
      assert health_check.response(installation, metrics, NOW, "bad release") is Err(_)
    }
  }
}
