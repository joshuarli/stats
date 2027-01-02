use jobs
use metrics_store
use observations
use probes
use schedule
use schema
use support
use worker_state

type CountRow = {n: Int}
type VersionRow = {version: Int}
type ProbeRow = {status: Str, reason: Str?, checks: Str}
type RoundRow = {completed_at_ms: Int}
type SampleRow = {payload: Str}

test retention_removes_expired_rows_and_bumps_history {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let now = 1793510460000
    let old = now - 10 * 86400000
    let older = now - 40 * 86400000
    with db = support.create_database(directory / "stats.sqlite")? {
      schema.initialize(db)?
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
      let _ = jobs.alarm(db, now)?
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
    let now = 1793510460000
    with db = support.create_database(directory / "stats.sqlite")? {
      schema.initialize(db)?
      support.add_service(directory, "svc", "http://127.0.0.1:1/health")?
      let _ = probes.collect(db, now)?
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

test due_jobs_sample_checkpoint_and_reschedule {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let subject = worker_state.Subject(
      state_path: directory / ".state", database: directory / "stats.sqlite", metrics_database: directory / "metrics.sqlite",
      observe_dir: directory / "observe", identity: {release: "test-release"}, start_time_ms: time.now(),
    )
    observations.prepare(subject.observe_dir)?
    worker_state.create_state(subject.state_path)?
    with state_file = fs.open_file(subject.state_path)? { with state_map = fs.map_shared(state_file, worker_state.STATE_BYTES)? {
      with db = support.create_database(subject.database)? { with metrics_db = support.create_database(subject.metrics_database)? {
        schema.initialize(db)?
        metrics_store.initialize(metrics_db)?
        let now = time.now()
        let first = schedule.run_due(db, metrics_db, subject, state_map, schedule.start(now), now)
        assert first.metrics.trimmed and first.sample == now + 10000 and first.retention == now + 600000
        assert schedule.next_at(first) > now
        assert worker_state.snapshot(subject)?.sqlite[0].checkpoint == null
        let later = schedule.run_due(db, metrics_db, subject, state_map, first, first.checkpoint)
        assert later.checkpoint == first.checkpoint + 60000
        assert worker_state.snapshot(subject)?.sqlite[0].checkpoint?.busy == 0
        let rows = sqlite.rows(metrics_db, "SELECT payload FROM native_runtime_samples ORDER BY at_ms")?.require(List[SampleRow])?
        assert !rows.is_empty() and "\"release\":\"test-release\"" in rows[0].payload
      } }
    } }
  }
}
