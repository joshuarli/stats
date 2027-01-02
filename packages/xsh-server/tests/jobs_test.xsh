use jobs
use metrics
use runtime
use schema
use support

type CountRow = {n: Int}
type VersionRow = {version: Int}
type ProbeRow = {status: Str, reason: Str?, checks: Str}
type RoundRow = {completed_at_ms: Int}
type SampleRow = {at_ms: Int, payload: Str}

test retention_removes_expired_rows_and_bumps_history {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let database = directory / "stats.sqlite"
    let _ = schema.initialize(database)?
    let now = 1793510460000
    let old = now - 10 * 86400000
    let older = now - 40 * 86400000
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", [support.HOST, "synthetic", "00", old])?
      let _ = db.execute("INSERT INTO host_history_versions (host_id, version) VALUES (?, 1)", [support.HOST])?
      let _ = db.execute("INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload) VALUES (?, 'b', '1', ?, ?, 1, 0, '{}', '{}')", [support.HOST, old, old])?
      let _ = db.execute("INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload) VALUES (?, 'b', '2', ?, ?, 2, 0, '{}', '{}')", [support.HOST, now, now])?
      let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, 0, 0, '{}')", [support.HOST, old])?
      let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, 0, 0, '{}')", [support.HOST, now])?
      let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1h', ?, 0, 0, '{}')", [support.HOST, older])?
      let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1h', ?, 0, 0, '{}')", [support.HOST, old])?
      let _ = db.execute("INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES ('p', 'm', ?, 1.0)", [old])?
      let _ = db.execute("INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES ('p', 'm', ?, 1.0)", [now])?
      let _ = db.execute("INSERT INTO project_hours (project, metric, hour_ms, value) VALUES ('p', 'm', ?, 1.0)", [older])?
      let _ = db.execute("INSERT INTO service_deployments (service, marker_id, id, at_ms, host_ids, payload) VALUES ('svc', 'm1', 'd1', ?, '[]', '{}')", [older])?
      let _ = db.execute("INSERT INTO service_deployments (service, marker_id, id, at_ms, host_ids, payload) VALUES ('svc', 'm2', 'd2', ?, '[]', '{}')", [old])?
      let _ = db.execute("INSERT INTO service_probe_transitions (service, at_ms, status, http_status, reason) VALUES ('svc', ?, 'ok', 200, NULL)", [old])?
      let _ = db.execute("INSERT INTO service_probe_transitions (service, at_ms, status, http_status, reason) VALUES ('svc', ?, 'down', 500, 'bad')", [old + 1000])?
      jobs.retain(db, database, now)?
      let samples = sqlite.rows(db, "SELECT COUNT(*) AS n FROM samples")?.require(List[CountRow])?
      assert samples[0].n == 1
      let minutes = sqlite.rows(db, "SELECT COUNT(*) AS n FROM rollups WHERE resolution = '1m'")?.require(List[CountRow])?
      assert minutes[0].n == 1
      let hours = sqlite.rows(db, "SELECT COUNT(*) AS n FROM rollups WHERE resolution = '1h'")?.require(List[CountRow])?
      assert hours[0].n == 1
      let versions = sqlite.rows(db, "SELECT version FROM host_history_versions WHERE host_id = ?", [support.HOST])?.require(List[VersionRow])?
      assert versions[0].version == 2
      let projects = sqlite.rows(db, "SELECT COUNT(*) AS n FROM project_samples")?.require(List[CountRow])?
      assert projects[0].n == 1
      let project_hours = sqlite.rows(db, "SELECT COUNT(*) AS n FROM project_hours")?.require(List[CountRow])?
      assert project_hours[0].n == 0
      let deployments = sqlite.rows(db, "SELECT COUNT(*) AS n FROM service_deployments")?.require(List[CountRow])?
      assert deployments[0].n == 1
      let transitions = sqlite.rows(db, "SELECT COUNT(*) AS n FROM service_probe_transitions")?.require(List[CountRow])?
      assert transitions[0].n == 1
    }
  }
}

test probe_round_records_down_result_and_round_time {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let database = directory / "stats.sqlite"
    let _ = schema.initialize(database)?
    let _ = support.add_service(directory, "svc", "http://127.0.0.1:1/health")?
    let now = 1793510460000
    with db = sqlite.open(database, mode: .ReadWrite)? {
      jobs.collect_probes(db, database, now)?
      let rounds = sqlite.rows(db, "SELECT completed_at_ms FROM service_probe_round WHERE id = 1")?.require(List[RoundRow])?
      assert rounds.len() == 1 and rounds[0].completed_at_ms == now
      let probes = sqlite.rows(db, "SELECT status, reason, checks FROM service_probe_results WHERE service = 'svc'")?.require(List[ProbeRow])?
      assert probes.len() == 1 and probes[0].status == "down" and probes[0].reason == "connection error" and probes[0].checks == "[]"
      let points = sqlite.rows(db, "SELECT COUNT(*) AS n FROM project_samples WHERE project = 'service:svc'")?.require(List[CountRow])?
      assert points[0].n == 3
      let transitions = sqlite.rows(db, "SELECT COUNT(*) AS n FROM service_probe_transitions WHERE service = 'svc'")?.require(List[CountRow])?
      assert transitions[0].n == 1
    }
  }
}

test runtime_sampling_checkpoint_and_metrics_series {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let database = directory / "stats.sqlite"
    let metrics_database = directory / "metrics.sqlite"
    let state_path = directory / ".state"
    let _ = schema.initialize(database)?
    let _ = metrics.initialize(metrics_database)?
    let _ = runtime.create_state(state_path)?
    let identity = runtime.Identity(release: "test-release", sourceCommit: "abcdef0", node: "xsh", schemas: runtime.Schemas(installation: 16, applicationEvents: 1, observations: null))
    let start_time_ms = time.now()
    with installation = sqlite.open(database, mode: .ReadWrite)? {
      with metric_store = sqlite.open(metrics_database, mode: .ReadWrite)? {
        var state = metrics.fresh()
        state = jobs.sample(state_path, database, metrics_database, metric_store, identity, start_time_ms, state)?
        assert state.trimmed
        let rows = sqlite.rows(metric_store, "SELECT at_ms, payload FROM native_runtime_samples ORDER BY at_ms DESC LIMIT 1")?.require(List[SampleRow])?
        assert rows.len() == 1
        let payload = json.decode(rows[0].payload)?.require(Map[Any])?
        let stored = payload.get("identity")?.require(Map[Any])?
        assert stored.get("release")?.require(Str)? == "test-release"
        let families = payload.get("families")?.require(Map[Any])?
        assert "rss_bytes" in families and "sqlite_statements" in families
        jobs.checkpoint(state_path, database, metrics_database, installation, metric_store)?
        let snapshot = runtime.snapshot_json(state_path, database, metrics_database, identity, start_time_ms)?
        let root_value = json.decode(snapshot)?.require(Map[Any])?
        let sqlite_state = root_value.get("sqlite")?.require(Map[Any])?
        let install = sqlite_state.get("installation")?.require(Map[Any])?
        let checkpoint_value = install.get("checkpoint") ?? null
        assert checkpoint_value.require(Map[Any]) is Ok(_)
        let from_ms = rows[0].at_ms - 1000
        let series = metrics.series_json(metrics_database, "rss_bytes", from_ms, rows[0].at_ms + 1000)?
        let series_value = json.decode(series)?.require(Map[Any])?
        let points = series_value.get("points")?.require(List[Any])?
        assert points.len() == 1
      }
    }
    let expiry_database = directory / "expiry.sqlite"
    let _ = metrics.initialize(expiry_database)?
    with metric_store = sqlite.open(expiry_database, mode: .ReadWrite)? {
      var state = metrics.fresh()
      let base = 1700000000000
      state = metrics.record(metric_store, base, r"""{"identity":null,"families":{"rss_bytes":1}}""", state)?
      state = metrics.record(metric_store, base + 90000000, r"""{"identity":null,"families":{"rss_bytes":2}}""", state)?
      let expired = sqlite.rows(metric_store, "SELECT COUNT(*) AS n FROM native_runtime_samples WHERE at_ms = ?", [base])?.require(List[CountRow])?
      let kept = sqlite.rows(metric_store, "SELECT COUNT(*) AS n FROM native_runtime_samples WHERE at_ms = ?", [base + 90000000])?.require(List[CountRow])?
      assert expired[0].n == 0 and kept[0].n == 1
    }
  }
}
