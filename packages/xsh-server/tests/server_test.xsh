use support

const HOST_LIST = r"""{"hosts":[{"hostId":"h_0123456789abcdef0123456789abcdef","name":"synthetic","createdAtMs":1793510000000,"revoked":false,"lastReceivedAtMs":null,"online":false}]}"""
type CountRow = {n: Int}

proc header(reply: support.Reply, name: Str) -> Str? {
  if name.lower() in reply.headers { reply.headers.get(name.lower()) ?? null } else { null }
}

proc post_ingest(port: Int, token: Str, frame: Bytes) -> Result[support.Reply, Error] {
  let lines = [f"Authorization: Bearer {token}", "Content-Type: application/vnd.stats.ingest.v2"]
  support.request_tcp(port, support.http_request("POST", "/ingest/v2/batches", lines, frame))
}

test tailscale_server_routes_assets_ingest_history_and_shutdown {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory, {APPLICATION_EVENTS_RELEASE: "test-release"})?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let port = started.port
    let login = [f"Tailscale-User-Login: {support.LOGIN}"]
    let health = support.request_tcp(port, support.http_request("GET", "/health", [], b""))?
    assert health.status == 200
    assert header(health, "content-type") == "application/json"
    assert header(health, "cache-control") == "no-store"
    assert header(health, "content-security-policy") != null
    assert "\"service\":\"stats\"" in health.body.utf8()?
    assert "\"installation\":{\"status\":\"ok\"}" in health.body.utf8()?

    let denied = support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", [], b""))?
    assert denied.status == 401
    assert "\"code\":\"unauthorized\"" in denied.body.utf8()?
    let hosts = support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", login, b""))?
    assert hosts.status == 200
    assert hosts.body == bytes.from_text(HOST_LIST)
    assert header(hosts, "vary") == "Accept-Encoding"
    assert header(hosts, "content-encoding") == null
    let compressed = support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", [@login, "Accept-Encoding: gzip, br"], b""))?
    assert compressed.status == 200
    assert header(compressed, "content-encoding") == "gzip"
    assert compression.decompress(compressed.body, .Gzip, max_bytes: 1048576)? == hosts.body
    let missing = support.request_tcp(port, support.http_request("GET", f"/api/v1/hosts/{support.HOST}/latest", login, b""))?
    assert missing.status == 404
    assert missing.body == p"packages/xsh-server/fixtures/host_missing.json".read_bytes()?

    let frame = support.minimal_frame(time.now())?
    let accepted = post_ingest(port, support.TOKEN, frame)?
    assert accepted.status == 200
    assert header(accepted, "content-type") == "application/vnd.stats.ingest-ack.v2"
    assert accepted.body == p"packages/xsh-server/fixtures/ingest_ack.bin".read_bytes()?
    let duplicate = post_ingest(port, support.TOKEN, frame)?
    assert duplicate.status == 200
    assert duplicate.body == p"packages/xsh-server/fixtures/ingest_ack_duplicate.bin".read_bytes()?
    let latest = support.request_tcp(port, support.http_request("GET", f"/api/v1/hosts/{support.HOST}/latest", login, b""))?
    assert latest.status == 200 and support.HOST in latest.body.utf8()?

    let history_path = f"/api/v1/hosts/{support.HOST}/history?range=1h&kind=summary"
    let history = support.request_tcp(port, support.http_request("GET", history_path, [@login, "Accept-Encoding: identity"], b""))?
    assert history.status == 200
    assert header(history, "content-type") == "application/vnd.stats.history.v1"
    assert header(history, "etag") != null and header(history, "vary") == "Accept-Encoding"
    let etag = header(history, "etag") ?? ""
    let gzip = support.request_tcp(port, support.http_request("GET", history_path, [@login, "Accept-Encoding: gzip"], b""))?
    assert gzip.status == 200 and header(gzip, "content-encoding") == "gzip"
    assert compression.decompress(gzip.body, .Gzip, max_bytes: 8388608)? == history.body
    let unchanged = support.request_tcp(port, support.http_request("GET", history_path, [@login, f"If-None-Match: {etag}"], b""))?
    assert unchanged.status == 304 and unchanged.body.is_empty()
    assert header(unchanged, "etag") == etag and header(unchanged, "vary") == "Accept-Encoding"

    let services = support.request_tcp(port, support.http_request("GET", "/api/v1/services", login, b""))?
    assert services.status == 200 and services.body == b"{\"services\":[]}"
    let gone = support.request_tcp(port, support.http_request("POST", "/ingest/v1/batches", [], b""))?
    assert gone.status == 410 and "\"code\":\"gone\"" in gone.body.utf8()?
    let unknown = support.request_tcp(port, support.http_request("GET", "/api/v1/unknown", login, b""))?
    assert unknown.status == 404 and "\"code\":\"not_found\"" in unknown.body.utf8()?
    let projects = support.request_tcp(port, support.http_request("GET", "/api/v1/projects", login, b""))?
    assert projects.status == 404
    let host_detail = support.request_tcp(port, support.http_request("GET", f"/api/v1/hosts/{support.HOST}", login, b""))?
    assert host_detail.status == 200 and support.HOST in host_detail.body.utf8()?
    let page = support.request_tcp(port, support.http_request("GET", "/", login, b""))?
    assert page.status == 200 and header(page, "content-type") == "text/html; charset=utf-8" and "synthetic" in page.body.utf8()?
    let page_denied = support.request_tcp(port, support.http_request("GET", "/", [], b""))?
    assert page_denied.status == 401
    let host_page = support.request_tcp(port, support.http_request("GET", f"/host/{support.HOST}", login, b""))?
    assert host_page.status == 200 and support.HOST in host_page.body.utf8()?
    let asset_missing = support.request_tcp(port, support.http_request("GET", "/assets/missing.js", login, b""))?
    assert asset_missing.status == 404
    let cross = support.request_tcp(port, support.http_request("POST", "/api/v1/admin/hosts", [@login, "Content-Type: application/json", "Origin: https://evil.example"], b"{\"name\":\"csrf\"}"))?
    assert cross.status == 403 and "\"code\":\"forbidden\"" in cross.body.utf8()?
    let text = support.request_tcp(port, support.http_request("POST", "/api/v1/admin/hosts", [@login, "Content-Type: text/plain"], b"{}"))?
    assert text.status == 415 and "\"code\":\"unsupported_media_type\"" in text.body.utf8()?

    let runtime = support.request_tcp(port, support.http_request("GET", "/api/v1/runtime", login, b""))?
    assert runtime.status == 200
    let runtime_json = json.decode(runtime.body.utf8()?)?.require(Map[Any])?
    let identity = runtime_json.get("identity")?.require(Map[Any])?
    assert identity.get("release")?.require(Str)? == "test-release"
    let process_info = runtime_json.get("process")?.require(Map[Any])?
    assert process_info.get("startTimeMs")?.require(Int)? > 0
    let schemas = identity.get("schemas")?.require(Map[Any])?
    assert schemas.get("installation")?.require(Int)? == 16

    var saw_sample = false
    for _ in range(50) {
      let query = f"/api/observe/stats-infra/metrics/native?family=rss_bytes&from=0&to={time.now() + 10000}"
      let series = support.request_tcp(port, support.http_request("GET", query, login, b""))?
      if series.status == 200 {
        let value = json.decode(series.body.utf8()?)?.require(Map[Any])?
        let points = value.get("points")?.require(List[Any])?
        if !points.is_empty() { saw_sample = true; break }
      }
      time.sleep(50ms)?
    }
    assert saw_sample, "runtime sampler never stored a point"
    let unknown_metric = support.request_tcp(port, support.http_request("GET", "/api/observe/stats-infra/metrics/native?family=unknown&from=0&to=10", login, b""))?
    assert unknown_metric.status == 400 and "\"code\":\"unknown_family\"" in unknown_metric.body.utf8()?

    let code = support.stop(started, "SIGTERM")?
    assert code == 0
    let logs = support.output(started)
    assert "\"event\":\"stopping\",\"signal\":\"SIGTERM\"" in logs
    assert "\"event\":\"stopped\"" in logs
    assert !(support.TOKEN in logs)
    assert !(directory / ".stats-server-state").exists()?

    let again = support.start_tcp(directory, {}, "restart")?
    defer { let _ = again.child.cancel(signal: "KILL", kill_after: 0ms) }
    let latest_again = support.request_tcp(again.port, support.http_request("GET", f"/api/v1/hosts/{support.HOST}/latest", login, b""))?
    assert latest_again.status == 200
    assert support.stop(again, "SIGINT")? == 0
  }
}

test gateway_mode_checks_secret_and_identity {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let secret = directory / "secret"
    secret.write("shared-secret\n", mode: 0o600)
    let started = support.start_tcp(directory, {STATS_AUTH: "gateway", STATS_GATEWAY_SECRET_FILE: secret.display()})?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let port = started.port
    assert support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", [], b""))?.status == 401
    assert support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", [f"Tailscale-User-Login: {support.LOGIN}"], b""))?.status == 401
    assert support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", ["Stats-Gateway-Secret: wrong", "Stats-Tailnet-Identity: user:owner@example.com"], b""))?.status == 401
    assert support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", ["Stats-Gateway-Secret: shared-secret", "Stats-Tailnet-Identity: owner@example.com"], b""))?.status == 401
    let good = support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", ["Stats-Gateway-Secret: shared-secret", "Stats-Tailnet-Identity: user:owner@example.com"], b""))?
    assert good.status == 200 and good.body == bytes.from_text(HOST_LIST)
    let frame = support.minimal_frame(time.now())?
    let ingested = post_ingest(port, support.TOKEN, frame)?
    assert ingested.status == 200
    assert support.stop(started, "SIGTERM")? == 0
  }
}

test concurrent_ingest_and_reads_write_without_loss {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let port = started.port
    let now = time.now()
    let login = [f"Tailscale-User-Login: {support.LOGIN}"]
    let outcomes = [0, 1, 2, 3] |> par-map(jobs: 4) { |index|
      let frame = support.minimal_frame(now + index * 1000, mono_ms: 900000000 + index * 15000, seq: 900000 + index)?
      let accepted = post_ingest(port, support.TOKEN, frame)?
      let listed = support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", login, b""))?
      accepted.status == 200 and listed.status == 200
    } |> collect()
    assert outcomes |> all { . }
    with db = sqlite.open(directory / "stats.sqlite", mode: .ReadOnly)? {
      let rows = sqlite.rows(db, "SELECT COUNT(*) AS n FROM samples WHERE host_id = ?", [support.HOST])?.require(List[CountRow])?
      assert rows[0].n == 4
      let check = db.query("PRAGMA integrity_check")?.rows[0][0].require(Str)?
      assert check == "ok"
    }
    let history = support.request_tcp(port, support.http_request("GET", f"/api/v1/hosts/{support.HOST}/history?range=1h", login, b""))?
    assert history.status == 200 and !history.body.is_empty()
    assert support.stop(started, "SIGTERM")? == 0
  }
}

test stalled_clients_do_not_block_others_and_sigterm_drains {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let port = started.port
    let stalled = net.connect("127.0.0.1", port, timeout: 2s)?
    defer { let _ = stalled.close() }
    let head = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {support.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: 100\r\n\r\nx"
    let _ = stalled.send(bytes.from_text(head), timeout: 2s)?
    let login = [f"Tailscale-User-Login: {support.LOGIN}"]
    let statuses = [0, 1, 2, 3] |> par-map(jobs: 4) { |_|
      support.request_tcp(port, support.http_request("GET", "/api/v1/hosts", login, b""))?.status
    } |> collect()
    assert statuses == [200, 200, 200, 200]
    assert support.stop(started, "SIGTERM")? == 0
    assert "\"event\":\"stopped\"" in support.output(started)
  }
}

test sigterm_stops_accepting_and_finishes_an_in_flight_request {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let port = started.port
    let frame = support.minimal_frame(time.now())?
    let client = net.connect("127.0.0.1", port, timeout: 2s)?
    defer { let _ = client.close() }
    let head = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {support.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {frame.len()}\r\n\r\n"
    let first = frame[..8]
    let rest = frame[8..]
    let _ = client.send(bytes.concat([bytes.from_text(head), first]), timeout: 2s)?
    let _ = process.kill(started.child.pid, "SIGTERM")?
    var refused = false
    for _ in range(30) {
      time.sleep(25ms)?
      match net.connect("127.0.0.1", port, timeout: 100ms) {
        Ok(connection) => { let _ = connection.close() }
        Err(_) => { refused = true; break }
      }
    }
    assert refused, "server accepted a new connection after SIGTERM"
    let _ = client.send(rest, timeout: 2s)?
    var raw = b""
    while true {
      let chunk = client.recv(65536, timeout: 6s)?
      break when chunk.is_empty()
      raw = bytes.concat([raw, chunk])
    }
    let reply = support.parse_reply(raw)?
    assert reply.status == 200 and reply.body == p"packages/xsh-server/fixtures/ingest_ack.bin".read_bytes()?
    let waited = process.wait_timeout([started.child], 12s)?
    guard let finished = waited else { fail "server did not exit after draining" }
    assert finished.status.exited() and finished.status.exit_code()? == 0
  }
}

test configuration_failures_and_duplicate_server_refusals {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let missing_data = support.failing_child(directory, {STATS_AUTH: "tailscale"}, "no-data")?
    assert missing_data.code == 2 and "STATS_DATA_DIR is required" in missing_data.output
    let missing_auth = support.failing_child(directory, {STATS_DATA_DIR: directory.display()}, "no-auth")?
    assert missing_auth.code == 2 and "STATS_AUTH is required" in missing_auth.output
    let bad_listen = support.failing_child(directory, {STATS_DATA_DIR: directory.display(), STATS_AUTH: "tailscale", STATS_LISTEN: "localhost:18791"}, "bad-listen")?
    assert bad_listen.code == 2 and "STATS_LISTEN" in bad_listen.output
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let second = support.failing_child(directory, {STATS_DATA_DIR: directory.display(), STATS_LISTEN: "127.0.0.1:0", STATS_AUTH: "tailscale"}, "second")?
    assert second.code == 2 and "is in use by another server" in second.output
    assert support.request_tcp(started.port, support.http_request("GET", "/health", [], b""))?.status == 200
    assert support.stop(started, "SIGINT")? == 0
  }
}

test unix_socket_mode_auth_and_cleanup {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let socket = directory / "s.sock"
    let started = support.start_unix(directory, socket)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let info = socket.metadata()?
    assert socket.kind()? == "socket" and info.mode % 512 == 384
    assert support.request_unix(socket, support.http_request("GET", "/health", [], b""))?.status == 200
    assert support.request_unix(socket, support.http_request("GET", "/api/v1/hosts", [], b""))?.status == 401
    let hosts = support.request_unix(socket, support.http_request("GET", "/api/v1/hosts", [f"Tailscale-User-Login: {support.LOGIN}"], b""))?
    assert hosts.status == 200 and hosts.body == bytes.from_text(HOST_LIST)
    let other_root = fs.tempdir_in(p".work/tmp")?
    let other = other_root.host_path()?
    let _ = support.seed(other)?
    let live = support.failing_child(other, {STATS_DATA_DIR: other.display(), STATS_AUTH: "tailscale", STATS_LISTEN: f"unix:{socket.display()}"}, "live")?
    assert live.code == 2 and "is in use by another server" in live.output
    assert support.stop(started, "SIGTERM")? == 0
    assert !socket.exists()?

    let killed = support.start_unix(directory, socket, {}, "killed")
    let _ = process.kill(killed.child.pid, "SIGKILL")?
    let waited = process.wait_timeout([killed.child], 5s)?
    guard waited != null else { fail "killed child did not exit" }
    assert socket.exists()?
    let replacement = support.start_unix(directory, socket, {}, "replacement")?
    defer { let _ = replacement.child.cancel(signal: "KILL", kill_after: 0ms) }
    assert support.request_unix(socket, support.http_request("GET", "/health", [], b""))?.status == 200
    assert support.stop(replacement, "SIGTERM")? == 0
    assert !socket.exists()?
  }
}

test idle_connections_do_not_hold_up_requests {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let idle = [net.connect("127.0.0.1", started.port, timeout: 2s)? for _ in range(24)]
    defer { for connection in idle { let _ = connection.close() } }
    let before = time.monotonic()?
    assert support.request_tcp(started.port, support.http_request("GET", "/health", [], b""))?.status == 200
    assert time.monotonic()? - before < 2000000000
    assert support.stop(started, "SIGTERM")? == 0
  }
}

test bare_line_feeds_cannot_add_request_headers {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let smuggled = f"GET /api/v1/hosts HTTP/1.1\r\nHost: localhost\r\nX-Note: a\nTailscale-User-Login: {support.LOGIN}\r\n\r\n"
    assert support.request_tcp(started.port, bytes.from_text(smuggled))?.status == 400
    assert support.stop(started, "SIGTERM")? == 0
  }
}

test invalid_and_oversized_framing_is_refused_and_service_continues {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let head = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {support.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\n"
    for framing in [
      "Content-Length: 65537\r\n\r\n",
      "Transfer-Encoding: chunked\r\n\r\n10001\r\n",
      "Transfer-Encoding: chunked\r\n\r\nfffffffffffffffffffffffff\r\n",
    ] {
      let reply = support.request_tcp(started.port, bytes.from_text(head + framing))?
      assert reply.status == 413 and "\"code\":\"too_large\"" in reply.body.utf8()?
    }
    let accumulated = bytes.concat([bytes.from_text(head + "Transfer-Encoding: chunked\r\n\r\n10000\r\n"), b"z".repeat(65536)?, b"\r\n1\r\n"])
    assert support.request_tcp(started.port, accumulated)?.status == 413
    for framing in [
      "Content-Length: 65537\r\nTransfer-Encoding: chunked\r\n\r\n",
      "Transfer-Encoding: gzip\r\n\r\n",
      "Transfer-Encoding: chunked\r\n\r\ng\r\n",
    ] {
      let reply = support.request_tcp(started.port, bytes.from_text(head + framing))?
      assert reply.status == 400 and header(reply, "content-security-policy") != null
    }
    assert support.request_tcp(started.port, support.http_request("GET", "/health", [], b""))?.status == 200
    assert support.stop(started, "SIGTERM")? == 0
  }
}

test internal_failures_hide_details_and_roll_back {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let frame = support.minimal_frame(time.now())?
    with db = sqlite.open(directory / "stats.sqlite", busy_timeout: 5s)? {
      let _ = db.execute("CREATE TRIGGER abort_rollup BEFORE INSERT ON rollups BEGIN SELECT RAISE(ABORT, 'private detail'); END")?
      let failed = post_ingest(started.port, support.TOKEN, frame)?
      assert failed.status == 500
      assert failed.body == b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}"
      assert sqlite.rows(db, "SELECT COUNT(*) AS n FROM samples", [])?.require(List[CountRow])?[0].n == 0
      let _ = db.execute("DROP TRIGGER abort_rollup")?
    }
    let retried = post_ingest(started.port, support.TOKEN, frame)?
    assert retried.status == 200 and retried.body == p"packages/xsh-server/fixtures/ingest_ack.bin".read_bytes()?
    assert support.stop(started, "SIGTERM")? == 0
  }
}

test rate_limited_hosts_are_told_when_to_retry {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = support.seed(directory)?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let frame = support.minimal_frame(time.now())?
    for _ in range(6) { assert post_ingest(started.port, support.TOKEN, frame)?.status == 200 }
    let limited = post_ingest(started.port, support.TOKEN, frame)?
    assert limited.status == 429 and header(limited, "retry-after") == "60"
    assert support.stop(started, "SIGTERM")? == 0
  }
}
