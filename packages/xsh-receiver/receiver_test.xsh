use fixture
use history_decode
use maintenance
use routes
use transport

const GATEWAY = "synthetic-gateway"

type ListedHost = {hostId: Str, online: Bool}
type Roster = {hosts: List[ListedHost]}
type MaintenanceExpected = {phase: Str, status: Int, body: Any, retry: Str?, cache: Str?}
type FencedSend = {status: Int, body: Str, contentType: Str?, text: Str?, retryAfter: Str?}

proc clock_now() -> Int { fixture.NOW }

proc exchange(database: Path, request: transport.Request, identity: Str?) -> Result[transport.Response, Error] {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    match routes.handle(request, db, identity, clock_now) {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc post_request(body: Bytes, token: Str, media: Str, content_length: Int? = null) -> transport.Request {
  transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {token}", content_type: media, encoding: null, gateway_secret: null, tailnet_identity: null, body:, content_length:)
}

proc get_request(target: Str) -> transport.Request {
  transport.Request(method: "GET", target:, authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
}

proc history_request(selection = "kind=summary") -> transport.Request {
  get_request(f"/api/v1/hosts/{fixture.HOST}/history?range=1h&{selection}")
}

proc expected_snapshot(name: Str) -> Result[fixture.Snapshot, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/receiver_test/{name}".read_text()?)?.require(fixture.Snapshot)?
}

test linux_metrics_match_node_through_replay_rollups_and_history {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(native_root)?
    let frame = p"fixtures/v2/frames/linux-normal.stb2".read_bytes()?
    let request = post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2")
    let first = exchange(native, request, null)?
    assert first.status == 200
    assert first.body == b"STA2\x02\x02\x00\x00"
    let snapshot = fixture.snapshot(native)?
    assert snapshot == expected_snapshot("linux_first.json")?
    assert "900000000" in snapshot.samples and "900015000" in snapshot.samples
    assert "uptimeMs" in snapshot.rollups and "cpuCount" in snapshot.rollups
    assert "load" in snapshot.samples and "load" in snapshot.rollups
    let replay = exchange(native, request, null)?
    assert replay.status == 200
    assert replay.body == b"STA2\x02\x00\x02\x00"
    assert fixture.snapshot(native)? == expected_snapshot("linux_replay.json")?
    assert fixture.snapshot(native)?.samples == snapshot.samples
    let summary = exchange(native, history_request(), "user:synthetic")?
    assert summary.status == 200
    assert summary.body == p"packages/xsh-receiver/fixtures/node/receiver_test/linux_summary.bin".read_bytes()?
    let bundle = exchange(native, history_request("kinds=summary,disks,nets,filesystems"), "user:synthetic")?
    assert bundle.status == 200
    assert bundle.body == p"packages/xsh-receiver/fixtures/node/receiver_test/linux_bundle.bin".read_bytes()?
    let dashboard = exchange(native, history_request("kinds=summary,disks,nets,filesystems,block&volume=1"), "user:synthetic")?
    assert dashboard.status == 200
    let decoded = history_decode.decode_bundle(dashboard.body)?
    let summary_history = decoded.histories.get("summary")?
    assert summary_history.table.rows == 2
    let block = decoded.histories.get("block")?
    assert block.series.len() == 1 and block.series[0].id == "block"
    let counts = block.series[0].table.columns.get("count")?
    assert counts.len() == 1
    guard let count = counts[0] else { fail "missing block count" }
    assert count == 110.0
    guard let volume = decoded.volume else { fail "missing dashboard volume" }
    assert volume.uptimeMs == "900015000"
    assert volume.window.get("diskReadBytes")? == "614400"
    assert volume.window.get("netRxBytes")? == "62500"
    assert volume.sinceBoot.get("diskReadBytes")? == "6144614400"
    assert volume.sinceBoot.get("netRxBytes")? == "1125062500"
  }
}

test duplicate_linux_samples_refresh_host_facts_without_changing_history {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(native_root)?
    let frame = p"fixtures/v2/frames/linux-normal-system.stb2".read_bytes()?
    let first = exchange(native, post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"), null)?
    assert first.status == 200
    assert first.body == b"STA2\x02\x02\x00\x00"
    let snapshot = fixture.snapshot(native)?
    assert snapshot == expected_snapshot("system_original.json")?
    assert snapshot.systems != "[]"
    let changed = p"packages/xsh-receiver/fixtures/node/receiver_test/changed_frame.bin".read_bytes()?
    assert changed != frame
    let replay = exchange(native, post_request(changed, fixture.TOKEN, "application/vnd.stats.ingest.v2"), null)?
    assert replay.status == 200
    assert replay.body == b"STA2\x02\x00\x02\x00"
    let after = fixture.snapshot(native)?
    assert after == expected_snapshot("system_changed.json")?
    assert after.samples == snapshot.samples and after.rollups == snapshot.rollups
    assert "threadripper-replay" in after.systems
    let history = exchange(native, history_request(), "user:synthetic")?
    assert history.status == 200
    assert history.body == p"packages/xsh-receiver/fixtures/node/receiver_test/system_changed_history.bin".read_bytes()?
  }
}

test node_replays_native_ingest_and_native_replays_node_duplicate {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let request = post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2")
    let reply = exchange(database, request, null)?
    assert reply.status == 200
    assert reply.media == "application/vnd.stats.ingest-ack.v2"
    assert reply.retry_after_seconds == null
    assert reply.body == b"STA2\x02\x01\x00\x00"
    let duplicate = exchange(database, request, null)?
    assert duplicate.status == 200 and duplicate.body == b"STA2\x02\x00\x01\x00"
    let expected = json.decode(p"packages/xsh-receiver/fixtures/node/restart_test/minimal_retried.json".read_text()?)?.require(fixture.Snapshot)?
    assert fixture.snapshot(database)? == expected
  }
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    database.write(p"packages/xsh-receiver/fixtures/node/minimal-ingested.sqlite".read_bytes()?)
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let reply = exchange(database, post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"), null)?
    assert reply.status == 200
    assert reply.body == b"STA2\x02\x00\x01\x00"
    let expected = json.decode(p"packages/xsh-receiver/fixtures/node/restart_test/minimal_retried.json".read_text()?)?.require(fixture.Snapshot)?
    assert fixture.snapshot(database)? == expected
  }
}

test node_replays_native_multi_and_history_matches_node_bytes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/partial-acceptance.stb2".read_bytes()?
    let request = post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2")
    let reply = exchange(database, request, null)?
    assert reply.status == 200
    assert reply.body.hex() == "53544132020200020101808080808080801001"
    let expected = p"packages/xsh-receiver/fixtures/node/receiver_test/partial_history.bin".read_bytes()?
    let actual = exchange(database, history_request(), "user:synthetic")?
    assert actual.status == 200
    assert actual.body == expected
    let duplicate = exchange(database, request, null)?
    assert duplicate.status == 200
    assert duplicate.body.hex() == "53544132020002020101808080808080801001"
    assert fixture.snapshot(database)? == expected_snapshot("partial_replay.json")?
  }
}

test seventh_request_matches_the_host_rate_limit_without_another_charge {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let request = post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2")
    for _ in range(6) {
      let reply = exchange(database, request, null)?
      assert reply.status == 200
      assert reply.retry_after_seconds == null
    }
    let before = fixture.snapshot(database)?
    let refused = exchange(database, request, null)?
    assert refused.status == 429
    assert refused.retry_after_seconds == 60
    assert refused.body == bytes.from_text(json.encode({error: {code: "rate_limited", message: "host request rate exceeded"}})?)
    assert fixture.snapshot(database)? == before
  }
}

test roster_queries_require_the_gateway_and_see_new_samples {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/linux-normal.stb2".read_bytes()?
    let receipt = exchange(database, post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"), null)?
    assert receipt.status == 200
    let before = fixture.snapshot(database)?
    for path in ["/api/v1/hosts", "/api/v1/services"] {
      let denied = exchange(database, get_request(path), null)?
      assert denied.status == 401
      let other = exchange(database, get_request(path + "/"), "user:synthetic")?
      assert other.status == 404
      let reply = exchange(database, get_request(path + "?ignored=1"), "user:synthetic")?
      assert reply.status == 200 and reply.media == "application/json"
      if path == "/api/v1/hosts" {
        let roster = json.decode(reply.body.decode_lossy())?.require(Roster)?
        assert roster.hosts.len() == 1
        assert roster.hosts[0].hostId == fixture.HOST and roster.hosts[0].online
      } else {
        assert reply.body == b"{\"services\":[]}"
      }
    }
    assert fixture.snapshot(database)? == before
  }
}

test gateway_reads_the_ingested_host_and_services {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/linux-normal-system.stb2".read_bytes()?
    let receipt = exchange(database, post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"), null)?
    assert receipt.status == 200
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO services(name,token_hash,host_ids,health_url,unit,created_at_ms) VALUES ('web','synthetic','[]',NULL,NULL,1)")?
    }
    let before = fixture.snapshot(database)?
    let host = f"/api/v1/hosts/{fixture.HOST}"
    for path in [f"{host}/latest", f"{host}/system", "/api/v1/services/web", "/api/v1/services/web/deployments", "/api/v1/services/web/health/transitions"] {
      assert exchange(database, get_request(path), null)?.status == 401
      assert exchange(database, get_request(path + "/"), "user:synthetic")?.status == 404
      let reply = exchange(database, get_request(path), "user:synthetic")?
      assert reply.status == 200, path
      let body = reply.body.decode_lossy()
      if path.starts_with(host) {
        assert fixture.HOST in body
        assert (if path.ends_with("/system") { "\"system\":" } else { "\"sample\":" }) in body
      } else if path == "/api/v1/projects" {
        assert "\"id\":\"alpha\"" in body and "\"collector\":" in body
      } else if path == "/api/v1/services/web" {
        assert "\"name\":\"web\"" in body and "\"health\":{\"status\":\"missing\"}" in body
      } else {
        assert (if path.ends_with("/deployments") { "\"deployments\":[]" } else { "\"transitions\":[]" }) in body
      }
    }
    let health = exchange(database, get_request(f"/api/v1/services/web/health?fromMs={fixture.NOW - 3600000}&toMs={fixture.NOW}"), "user:synthetic")?
    assert health.status == 200
    assert "\"bars\":" in health.body.decode_lossy()
    assert exchange(database, get_request("/api/v1/services/web/health?fromMs=2&toMs=1"), "user:synthetic")?.status == 400
    assert exchange(database, get_request("/api/v1/services/web/deployments?bad"), "user:synthetic")?.status == 400
    assert exchange(database, get_request("/api/v1/services/missing/health/transitions"), "user:synthetic")?.status == 404
    assert fixture.snapshot(database)? == before
  }
}

test unauthorized_and_invalid_requests_leave_database_untouched {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let before = fixture.snapshot(database)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let unauthenticated = exchange(database, history_request(), null)?
    assert unauthenticated.status == 401
    let crossed = exchange(database, history_request(), null)?
    assert crossed.status == 401
    let wrong = exchange(database, post_request(frame, GATEWAY, "application/vnd.stats.ingest.v2"), null)?
    assert wrong.status == 401
    let media = exchange(database, post_request(frame, fixture.TOKEN, "application/json"), null)?
    assert media.status == 415
    let malformed = exchange(database, post_request(b"broken", fixture.TOKEN, "application/vnd.stats.ingest.v2"), null)?
    assert malformed.status == 400
    let oversized = exchange(database, transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body: b"", content_length: 65537), null)?
    assert oversized.status == 413
    assert fixture.snapshot(database)? == before
  }
}

test maintenance_and_service_method_match_node {
  let expected_phases = json.decode(p"packages/xsh-receiver/fixtures/node/receiver_test/maintenance.json".read_text()?)?.require(List[MaintenanceExpected])?
  let fenced_send = json.decode(p"packages/xsh-receiver/fixtures/node/receiver_test/fenced_send.json".read_text()?)?.require(FencedSend)?
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    for phase in ["open", "importing", "fenced_get", "fenced_put"] {
      if phase == "importing" {
        with db = sqlite.open(database, mode: .ReadWrite)? { let _ = db.execute("INSERT INTO stats_maintenance(id, state) VALUES (1, 'importing')")? }
      }
      if phase == "fenced_get" {
        # Before changing state, every read class and an invalid history query
        # must observe the importing fence, not a stale dispatch result.
        for route in ["/hosts", "/hosts/" + fixture.HOST + "/latest", "/hosts/" + fixture.HOST + "/system", "/hosts/" + fixture.HOST + "/history?range=bogus", "/services", "/services/example", "/projects"] {
          let request = get_request(f"/api/v1{route}")
          let actual = exchange(database, request, "user:synthetic")?
          assert actual.status == 503, route
          assert "an import is in progress" in actual.body.decode_lossy()
        }
        with db = sqlite.open(database, mode: .ReadWrite)? { let _ = db.execute("UPDATE stats_maintenance SET state = 'fenced' WHERE id = 1")? }
      }
      let method = if phase == "open" or phase == "fenced_put" { "PUT" } else { "GET" }
      let path = if phase == "open" or phase == "fenced_put" { "/services/example" } else { "/hosts" }
      var chosen: MaintenanceExpected? = null
      for item in expected_phases { if item.phase == phase { chosen = item } }
      guard let expected = chosen else { fail "missing maintenance phase" }
      let request = transport.Request(method:, target: f"/api/v1{path}", authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
      let actual = exchange(database, request, "user:synthetic")?
      assert actual.status == expected.status
      assert json.encode(json.decode(actual.body.decode_lossy())?)? == json.encode(expected.body)?
      if phase == "importing" or phase == "fenced_put" {
        assert expected.retry == "60"
        assert expected.cache == "no-store"
        assert actual.retry_after_seconds == 60
        assert actual.cache_control == "no-store"
      }
    }
    let marker = transport.Request(method: "POST", target: "/api/v1/services/example/deployments", authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
    assert exchange(database, marker, "user:synthetic")?.status == 405
    let frame = p"fixtures/v2/frames/linux-normal.stb2".read_bytes()?
    let before = fixture.snapshot(database)?
    let actual = exchange(database, post_request(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"), null)?
    assert fenced_send.status == 503
    assert actual.status == 503
    assert actual.body.decode_lossy() == fenced_send.text
    assert fixture.snapshot(database)? == before
  }
}

test maintenance_checks_use_the_read_snapshot {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    with reader = sqlite.open(database, mode: .ReadWrite)? {
      let _ = reader.query("PRAGMA journal_mode=WAL")?
      reader.begin()
      maintenance.check(reader, false)
      with writer = sqlite.open(database, mode: .ReadWrite)? {
        let _ = writer.execute("INSERT INTO stats_maintenance(id, state) VALUES (1, 'importing')")?
      }
      # The original reader still sees its earlier snapshot.
      maintenance.check(reader, false)
      reader.commit()
      reader.begin()
      assert maintenance.check(reader, false) is Err(maintenance.Denied.Importing {..})
      reader.rollback()
    }
  }
}
