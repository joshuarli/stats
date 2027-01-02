##! Probe decisions, probe storage, and retention jobs.
use jobs
use probes
use rollups
use schema

const NOW = 1793510460000
const HEALTH_URL = "https://web.example/health"

pure ok_body(status: Str, service: Str = "web", checks = "{}") -> Str {
  f"{{\"status\":\"{status}\",\"service\":\"{service}\",\"checks\":{checks}}}"
}

pure response_obs(status: Int, body: Str, complete = true) -> probes.Observation {
  probes.Observation(httpStatus: status, body: bytes.from_text(body), complete:, failure: null)
}

test health_body_decoding_and_probe_decisions {
  let decoded = probes.decode_health_text(ok_body("ok", checks: r"""{"database":{"status":"degraded"}}"""), "web")
  if let value = decoded {
    assert value.status == "ok" and value.checks.len() == 1
    assert value.checks[0].name == "database" and value.checks[0].status == "degraded"
  } else { test.fail("expected decoded health") }
  let extra = probes.decode_health_text(r"""{"status":"ok","service":"web","role":"reader","checks":{"store":{"status":"ok","ms":3,"region":"a"}}}""", "web")
  if let value = extra { assert value.checks.is_empty() } else { test.fail("expected extra fields to decode") }
  assert probes.decode_health_text(ok_body("ok", service: "other"), "web") == null
  assert probes.decode_health_text(r"""{"status":"ok","service":"web"}""", "web") == null
  assert probes.decode_health_text(ok_body("weird"), "web") == null
  assert probes.decode_health_text(r"""{"status":"ok","service":"web","checks":{"x":{"status":"ok","ms":1.5}}}""", "web") == null
  assert probes.decode_health_text(r"""{"status":"ok","service":"web","checks":{"x":{"status":"ok","detail":"123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890"}}}""", "web") == null
  assert probes.decode_health_text(r"""{"status":"ok","service":"web","release":1,"checks":{}}""", "web") == null

  let ok = probes.evaluate_probe("web", response_obs(200, ok_body("ok")), 12, NOW)
  assert ok.status == "ok" and ok.reason == null and ok.httpStatus == 200 and ok.ms == 12
  let degraded = probes.evaluate_probe("web", response_obs(200, ok_body("degraded", checks: r"""{"database":{"status":"degraded"}}""")), 90, NOW)
  assert degraded.status == "degraded" and degraded.reason == null and degraded.checks.len() == 1
  let down503 = probes.evaluate_probe("web", response_obs(503, ok_body("down", checks: r"""{"database":{"status":"degraded"}}""")), 400, NOW)
  assert down503.status == "down" and down503.reason == "http 503" and down503.httpStatus == 503
  assert down503.checks.len() == 1 and down503.checks[0].name == "database"
  let redirect = probes.evaluate_probe("web", response_obs(302, "", complete: false), 1, NOW)
  assert redirect.status == "down" and redirect.reason == "http 302" and redirect.httpStatus == 302
  let wrong_name = probes.evaluate_probe("web", response_obs(200, ok_body("ok", service: "other")), 1, NOW)
  assert wrong_name.status == "down" and wrong_name.reason == "invalid body"
  let explicit_down = probes.evaluate_probe("web", response_obs(200, ok_body("down")), 1, NOW)
  assert explicit_down.status == "down" and explicit_down.reason == "reported down"
  let truncated = probes.evaluate_probe("web", response_obs(200, "x".repeat(4097)?, complete: false), 1, NOW)
  assert truncated.status == "down" and truncated.reason == "invalid body"
  let timed_out = probes.evaluate_probe("web", probes.Observation(httpStatus: null, body: null, complete: false, failure: "timeout"), 2000, NOW)
  assert timed_out.status == "down" and timed_out.reason == "timeout" and timed_out.httpStatus == null
  let offline = probes.evaluate_probe("web", probes.Observation(httpStatus: null, body: null, complete: false, failure: "connection error"), 1, NOW)
  assert offline.status == "down" and offline.reason == "connection error"
}

proc seed_service(db: SqliteDb) {
  let _ = db.execute("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('h_0123456789abcdef0123456789abcdef', 'host', 'hash', 1)")?
  let _ = db.execute("INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms) VALUES ('web', 'deploy', 'ingest', '[\"h_0123456789abcdef0123456789abcdef\"]', ?, NULL, NULL, 'continuous', 1)", [HEALTH_URL])?
}

test probe_results_aggregate_rounds_and_transitions {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    seed_service(db)
    let bucket = NOW / 300000 * 300000
    let ok = probes.evaluate_probe("web", response_obs(200, ok_body("ok")), 20, NOW)
    let degraded = probes.evaluate_probe("web", response_obs(200, ok_body("degraded", checks: r"""{"database":{"status":"degraded"}}""")), 90, NOW + 10000)
    let down = probes.evaluate_probe("web", response_obs(503, ""), 400, NOW + 20000)
    let down_again = probes.evaluate_probe("web", response_obs(503, ""), 400, NOW + 30000)
    let _ = probes.record_results(db, [probes.Observed(name: "web", url: HEALTH_URL, result: ok)], NOW)?
    let _ = probes.record_results(db, [probes.Observed(name: "web", url: HEALTH_URL, result: degraded)], NOW + 10000)?
    let _ = probes.record_results(db, [probes.Observed(name: "web", url: HEALTH_URL, result: down)], NOW + 20000)?
    let _ = probes.record_results(db, [probes.Observed(name: "web", url: HEALTH_URL, result: down_again)], NOW + 30000)?
    let points = sqlite.rows(db, "SELECT metric, value FROM project_samples WHERE project = 'service:web' ORDER BY metric")?
    var flat: Map[Any] = {}
    for row in points { flat = flat.set(row.get("metric")?.require(Str)?, row.get("value")?.require(Float)?) }
    assert flat.get("probe.health.up")?.require(Float)? == 0.0
    assert flat.get("probe.health.ms")?.require(Float)? == 400.0
    assert flat.get("probe.health.degraded")?.require(Float)? == 1.0
    let latest = sqlite.rows(db, "SELECT status, http_status, latency_ms, reason, checks FROM service_probe_results WHERE service = 'web'")?
    assert latest[0].get("status")?.require(Str)? == "down" and latest[0].get("http_status")?.require(Int)? == 503
    assert latest[0].get("reason")?.require(Str)? == "http 503"
    let hour = sqlite.rows(db, "SELECT value FROM project_hours WHERE project = 'service:web' AND metric = 'probe.health.up'")?
    assert hour[0].get("value")?.require(Float)? == 0.0
    let round = sqlite.rows(db, "SELECT completed_at_ms FROM service_probe_round WHERE id = 1")?
    assert round[0].get("completed_at_ms")?.require(Int)? == NOW + 30000
    let transitions = sqlite.rows(db, "SELECT at_ms, status, http_status, reason FROM service_probe_transitions WHERE service = 'web' ORDER BY at_ms")?
    assert transitions.len() == 3
    assert transitions[0].get("status")?.require(Str)? == "ok"
    assert transitions[1].get("status")?.require(Str)? == "degraded"
    assert transitions[2].get("http_status")?.require(Int)? == 503

    # A different URL result for the same service is ignored when its health URL changed.
    let changed_url = probes.evaluate_probe("web", response_obs(200, ok_body("ok")), 5, NOW + 40000)
    let recorded = probes.record_results(db, [probes.Observed(name: "web", url: "https://other.example/health", result: changed_url)], NOW + 40000)?
    assert recorded == 0
    let old = probes.evaluate_probe("web", response_obs(200, ok_body("ok")), 5, 1000)
    let _ = probes.record_results(db, [probes.Observed(name: "web", url: HEALTH_URL, result: old)], 1000)?
    let _ = probes.record_results(db, [probes.Observed(name: "web", url: HEALTH_URL, result: old)], 2000)?
    let _ = probes.purge_probe_transitions(db, 1000 + 604800000 + 1)?
    let _ = bucket
  }
}

test finalize_hours_and_retention_alarm {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let host = "h_0123456789abcdef0123456789abcdef"
    let _ = db.execute("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, 'host', 'hash', 1)", [host])?
    let minute_payload = r"""{"v":1,"bucketMs":3600000,"samples":1,"coverageMs":60000,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}"""
    let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', 3600000, 60000, 1, ?)", [host, minute_payload])?
    let _ = db.execute("INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES (?, 3600000)", [host])?
    assert jobs.finalize_hours_job(db, host)? == 1
    let hourly = sqlite.rows(db, "SELECT resolution, bucket_ms, coverage_ms FROM rollups WHERE resolution = '1h'")?
    assert hourly.len() == 1 and hourly[0].get("bucket_ms")?.require(Int)? == 3600000
    let pending = sqlite.rows(db, "SELECT count(*) AS n FROM rollup_pending_hours")?
    assert pending[0].get("n")?.require(Int)? == 0
    let _ = db.execute("DELETE FROM rollups WHERE resolution = '1m'")?
    let _ = db.execute("INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES (?, 3600000)", [host])?
    assert jobs.finalize_hours_job(db, host)? == 1
    let removed = sqlite.rows(db, "SELECT count(*) AS n FROM rollups WHERE resolution = '1h'")?
    assert removed[0].get("n")?.require(Int)? == 0

    # Retention removes expired rows, keeps live rows, and reports the next delay.
    let old_raw = NOW - 172800000 - 1
    let old_minute = NOW - 604800000 - 60000
    let old_hour = NOW - 2592000000 - 3600000
    let _ = db.execute("INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload) VALUES (?, 'b1', 'old', ?, ?, 0, 0, '{}', '{}')", [host, old_raw, old_raw])?
    let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, 60000, 0, '{}')", [host, old_minute])?
    let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1h', ?, 3600000, 0, '{}')", [host, old_hour])?
    let _ = db.execute("INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES ('service:web', 'probe.health.up', ?, 1)", [old_minute])?
    let _ = db.execute("INSERT INTO project_hours (project, metric, hour_ms, value) VALUES ('service:web', 'probe.health.up', ?, 1)", [old_hour])?
    let _ = db.execute("INSERT INTO service_deployments (service, marker_id, id, at_ms, host_ids, payload) VALUES ('web', 'old', 'old', ?, '[]', '{}')", [NOW - 2592000000 - 1])?
    let _ = db.execute("INSERT INTO service_probe_transitions (service, at_ms, status, http_status, reason) VALUES ('web', ?, 'ok', 200, NULL), ('web', ?, 'down', 503, 'http 503')", [NOW - 604800000 - 2000, NOW - 604800000 - 1000])?
    let report = jobs.alarm(db, NOW)?
    assert report.ran and report.raw == 1 and report.minute == 1 and report.hour == 1
    assert report.projectSamples == 1 and report.projectHours == 1 and report.expired == 5
    assert report.nextAtMs == NOW + 600000
    let remaining_samples = sqlite.rows(db, "SELECT count(*) AS n FROM samples")?
    assert remaining_samples[0].get("n")?.require(Int)? == 0
    let deployments = sqlite.rows(db, "SELECT count(*) AS n FROM service_deployments WHERE service = 'web' AND marker_id = 'old'")?
    assert deployments[0].get("n")?.require(Int)? == 0
    let transitions = sqlite.rows(db, "SELECT at_ms FROM service_probe_transitions WHERE service = 'web' ORDER BY at_ms")?
    assert transitions.len() == 1 and transitions[0].get("at_ms")?.require(Int)? == NOW - 604800000 - 1000
    let versions = sqlite.rows(db, "SELECT version FROM host_history_versions WHERE host_id = ?", [host])?
    assert versions.len() == 1 and versions[0].get("version")?.require(Int)? >= 1

    # A full backlog asks for a minute delay.
    let _ = db.execute("BEGIN")?
    for i in range(1000) {
      let _ = db.execute("INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload) VALUES (?, 'b2', ?, ?, ?, 0, 0, '{}', '{}')", [host, f"{i}", NOW - 172800000 - 10 - i, NOW - 172800000 - 10 - i])?
    }
    let _ = db.execute("COMMIT")?
    let backlog = jobs.alarm(db, NOW)?
    assert backlog.raw == 1000 and backlog.nextAtMs == NOW + 60000

    # Maintenance pauses retention.
    let _ = db.execute("INSERT OR REPLACE INTO stats_maintenance (id, state) VALUES (1, 'importing')")?
    let paused = jobs.alarm(db, NOW)?
    assert !paused.ran and paused.nextAtMs == null
    assert jobs.next_probe_at_ms(NOW) == (NOW / 60000 + 1) * 60000
    assert jobs.retention_delay_ms({raw: 0, minute: 0, hour: 0, project: 0, pendingHours: 0}) == 600000
    assert jobs.retention_delay_ms({raw: 1000, minute: 0, hour: 0, project: 0, pendingHours: 0}) == 60000
  }
}

test retention_and_hour_writes_stop_once_the_fence_is_set {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let host = "h_0123456789abcdef0123456789abcdef"
    let _ = db.execute("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, 'host', 'hash', 1)", [host])?
    let _ = db.execute("INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES (?, 3600000)", [host])?
    let _ = db.execute("INSERT INTO service_deployments (service, marker_id, id, at_ms, host_ids, payload) VALUES ('web', 'old', 'old', 1, '[]', '{}')")?
    let _ = db.execute("INSERT INTO service_probe_transitions (service, at_ms, status, http_status, reason) VALUES ('web', 1, 'ok', 200, NULL), ('web', 2, 'down', 503, 'http 503')")?
    let _ = db.execute("INSERT INTO stats_maintenance (id, state) VALUES (1, 'fenced')")?
    assert jobs.purge_service_deployments(db, NOW) is Err(_)
    assert probes.purge_probe_transitions(db, NOW) is Err(_)
    assert rollups.finalize_hours_isolated(db, null) is Err(_)
    for table in ["rollup_pending_hours", "service_deployments"] {
      assert sqlite.rows(db, f"SELECT count(*) AS n FROM {table}")?[0].get("n")?.require(Int)? == 1, table
    }
    assert sqlite.rows(db, "SELECT count(*) AS n FROM service_probe_transitions")?[0].get("n")?.require(Int)? == 2
    assert !db.in_transaction()?
  }
}
