use fixture
use history_window
use maintenance
use node_control
use receiver

const GATEWAY = "synthetic-gateway"

type Reply = {head: Bytes, body: Bytes}
type ListedHost = {hostId: Str, online: Bool}
type Roster = {hosts: List[ListedHost]}

proc exchange(database: Path, request: Bytes, projects: Str? = null) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  client.send(request, timeout: 2s)
  receiver.serve(server, database, GATEWAY, fixture.NOW, projects)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
}

pure post(body: Bytes, token: Str, media: Str) -> Bytes {
  let length = body.len()
  let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: {media}\r\nContent-Length: {length}\r\n\r\n"
  bytes.concat([bytes.from_text(header), body])
}

pure history_request(extra: Str, selection = "kind=summary") -> Bytes {
  bytes.from_text(f"GET /api/v1/hosts/{fixture.HOST}/history?range=1h&{selection} HTTP/1.1\r\nHost: localhost\r\n{extra}\r\n")
}

test linux_metrics_match_node_through_replay_rollups_and_history {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(native_root)?
      let reference = fixture.setup(node_root)?
      let frame = fixture.oracle(.LinuxFrame, reference)?
      let request = post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2")
      let first = exchange(native, request)?
      assert first.head.starts_with(b"HTTP/1.1 200 ")
      assert first.body == fixture.oracle(.LinuxIngest, reference)?
      let snapshot = fixture.snapshot(native)?
      assert snapshot == fixture.snapshot(reference)?
      assert "900000000" in snapshot.samples and "900015000" in snapshot.samples
      assert "uptimeMs" in snapshot.rollups and "cpuCount" in snapshot.rollups
      assert "load" in snapshot.samples and "load" in snapshot.rollups
      let replay = exchange(native, request)?
      assert replay.head.starts_with(b"HTTP/1.1 200 ")
      assert replay.body == fixture.oracle(.LinuxReplay, reference)?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      assert fixture.snapshot(native)?.samples == snapshot.samples
      let summary = exchange(native, history_request(f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n"))?
      assert summary.head.starts_with(b"HTTP/1.1 200 ")
      assert summary.body == fixture.oracle(.History, reference)?
      let bundle = exchange(native, history_request(f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n", "kinds=summary,disks,nets,filesystems"))?
      let expected = node_control.fleet_response(reference, history_window.Hour, fixture.NOW)?
      assert expected.status == 200 and bundle.head.starts_with(b"HTTP/1.1 200 ")
      assert bundle.body == expected.body
      let dashboard = exchange(native, history_request(f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n", "kinds=summary,disks,nets,filesystems,block&volume=1"))?
      assert dashboard.head.starts_with(b"HTTP/1.1 200 ")
      let saved = native_root.host_path()? / "host.stc"
      saved.write(dashboard.body)
      let decode = r"""
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {openHistory} from './cloudflare/src/binary/history.ts';
import {decodeHostHistories} from './cloudflare/src/client/history.ts';
const h = decodeHostHistories(openHistory(readFileSync(process.argv[1])).root);
assert.equal(h.summary.table.rows, 2);
assert.equal(h.block.series.length, 1);
assert.equal(h.block.series[0].id, 'block');
assert.equal(h.block.series[0].table.cells('count')[0], 110);
assert.equal(h.volume.uptimeMs, '900015000');
assert.equal(h.volume.window.diskReadBytes, '614400');
assert.equal(h.volume.window.netRxBytes, '62500');
assert.equal(h.volume.sinceBoot.diskReadBytes, '6144614400');
assert.equal(h.volume.sinceBoot.netRxBytes, '1125062500');
"""
      run node --input-type=module -e $decode $saved
    }
  }
}

test duplicate_linux_samples_refresh_host_facts_without_changing_history {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(native_root)?
      let reference = fixture.setup(node_root)?
      let frame = fixture.oracle(.LinuxFrame, reference, .Original)?
      let first = exchange(native, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
      assert first.head.starts_with(b"HTTP/1.1 200 ")
      assert first.body == fixture.oracle(.LinuxIngest, reference, .Original)?
      let snapshot = fixture.snapshot(native)?
      assert snapshot == fixture.snapshot(reference)?
      assert snapshot.systems != "[]"
      let changed = fixture.oracle(.LinuxFrame, reference, .Changed)?
      assert changed != frame
      let replay = exchange(native, post(changed, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
      assert replay.head.starts_with(b"HTTP/1.1 200 ")
      assert replay.body == fixture.oracle(.LinuxReplay, reference, .Changed)?
      let after = fixture.snapshot(native)?
      assert after == fixture.snapshot(reference)?
      assert after.samples == snapshot.samples and after.rollups == snapshot.rollups
      assert "threadripper-replay" in after.systems
      let history = exchange(native, history_request(f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n"))?
      assert history.body == fixture.oracle(.History, reference)?
    }
  }
}

test node_replays_native_ingest_and_native_replays_node_duplicate {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let reply = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.head.find(b"\r\nContent-Type: application/vnd.stats.ingest-ack.v2\r\n") != null
    assert reply.head.find(b"Retry-After:") == null
    assert reply.body == b"STA2\x02\x01\x00\x00"
    let _ = fixture.oracle(.Replay, database)?
  }
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let _ = fixture.oracle(.Seed, database)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let reply = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.body == b"STA2\x02\x00\x01\x00"
    with control = fs.tempdir_in(p".work/tmp")? {
      let reference = fixture.setup(control)?
      let _ = fixture.oracle(.Seed, reference)?
      let _ = fixture.oracle(.Replay, reference)?
      assert fixture.snapshot(database)? == fixture.snapshot(reference)?
    }
  }
}

test node_replays_native_multi_and_history_matches_node_bytes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/partial-acceptance.stb2".read_bytes()?
    let reply = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.body.hex() == "53544132020200020101808080808080801001"
    let expected = fixture.oracle(.History, database)?
    let headers = f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n"
    let actual = exchange(database, history_request(headers))?
    assert actual.head.starts_with(b"HTTP/1.1 200 ")
    assert actual.body == expected
    let _ = fixture.oracle(.ReplayMulti, database)?
  }
}

test seventh_request_matches_the_host_rate_limit_without_another_charge {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let request = post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2")
    for _ in range(6) {
      let reply = exchange(database, request)?
      assert reply.head.starts_with(b"HTTP/1.1 200 ")
      assert reply.head.find(b"Retry-After:") == null
    }
    let before = fixture.snapshot(database)?
    let refused = exchange(database, request)?
    assert refused.head.starts_with(b"HTTP/1.1 429 ")
    assert refused.head.find(b"\r\nRetry-After: 60\r\n") != null
    assert refused.body == bytes.from_text(json.encode({error: {code: "rate_limited", message: "host request rate exceeded"}})?)
    assert fixture.snapshot(database)? == before
  }
}

test roster_queries_require_the_gateway_and_see_new_samples {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = fixture.oracle(.LinuxFrame, database)?
    let receipt = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert receipt.head.starts_with(b"HTTP/1.1 200 ")
    let before = fixture.snapshot(database)?
    let identity = f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n"
    for path in ["/api/v1/hosts", "/api/v1/services"] {
      let denied = exchange(database, bytes.from_text(f"GET {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {fixture.TOKEN}\r\n\r\n"))?
      assert denied.head.starts_with(b"HTTP/1.1 401 ")
      let other = exchange(database, bytes.from_text(f"GET {path}/ HTTP/1.1\r\nHost: localhost\r\n{identity}\r\n"))?
      assert other.head.starts_with(b"HTTP/1.1 404 ")
      let reply = exchange(database, bytes.from_text(f"GET {path}?ignored=1 HTTP/1.1\r\nHost: localhost\r\n{identity}\r\n"))?
      assert reply.head.starts_with(b"HTTP/1.1 200 Response\r\nContent-Type: application/json\r\n")
      if path == "/api/v1/hosts" {
        let roster = json.decode(reply.body as Str)?.require(Roster)?
        assert roster.hosts.len() == 1
        assert roster.hosts[0].hostId == fixture.HOST and roster.hosts[0].online
      } else {
        assert reply.body == b"{\"services\":[]}"
      }
    }
    assert fixture.snapshot(database)? == before
  }
}

pure get(path: Str, authenticated = true) -> Bytes {
  let headers = if authenticated { f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n" } else { "" }
  bytes.from_text(f"GET {path} HTTP/1.1\r\nHost: localhost\r\n{headers}\r\n")
}

test gateway_reads_the_ingested_host_and_configured_projects_and_services {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = fixture.oracle(.LinuxFrame, database, .Original)?
    let receipt = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert receipt.head.starts_with(b"HTTP/1.1 200 ")
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO services(name,token_hash,host_ids,health_url,unit,created_at_ms) VALUES ('web','synthetic','[]',NULL,NULL,1)")?
    }
    let before = fixture.snapshot(database)?
    let host = f"/api/v1/hosts/{fixture.HOST}"
    let projects = r"""[{"id":"alpha","name":"Alpha","worker":"alpha","workerBilling":"cpu-only","buckets":[],"durableObjectNamespaces":[],"d1Databases":[],"probes":[]}]"""
    for path in [f"{host}/latest", f"{host}/system", "/api/v1/projects", "/api/v1/services/web", "/api/v1/services/web/deployments", "/api/v1/services/web/health/transitions"] {
      assert exchange(database, get(path, false), projects)?.head.starts_with(b"HTTP/1.1 401 ")
      assert exchange(database, get(path + "/"), projects)?.head.starts_with(b"HTTP/1.1 404 ")
      let reply = exchange(database, get(path), projects)?
      assert reply.head.starts_with(b"HTTP/1.1 200 "), path
      let body = reply.body as Str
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
    let health = exchange(database, get(f"/api/v1/services/web/health?fromMs={fixture.NOW - 3600000}&toMs={fixture.NOW}"), projects)?
    assert health.head.starts_with(b"HTTP/1.1 200 ")
    assert "\"bars\":" in health.body as Str
    assert exchange(database, get("/api/v1/services/web/health?fromMs=2&toMs=1"), projects)?.head.starts_with(b"HTTP/1.1 400 ")
    assert exchange(database, get("/api/v1/projects"))?.head.starts_with(b"HTTP/1.1 503 ")
    assert exchange(database, get("/api/v1/projects"), "[]")?.body == b"[]"
    assert exchange(database, get("/api/v1/services/web/deployments?bad"))?.head.starts_with(b"HTTP/1.1 400 ")
    assert exchange(database, get("/api/v1/services/missing/health/transitions"))?.head.starts_with(b"HTTP/1.1 404 ")
    assert fixture.snapshot(database)? == before
  }
}

test unauthorized_and_invalid_requests_leave_database_untouched {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let before = fixture.snapshot(database)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let unauthenticated = exchange(database, history_request(""))?
    assert unauthenticated.head.starts_with(b"HTTP/1.1 401 ")
    let crossed = exchange(database, history_request(f"Authorization: Bearer {fixture.TOKEN}\r\nStats-Tailnet-Identity: user:synthetic\r\n"))?
    assert crossed.head.starts_with(b"HTTP/1.1 401 ")
    let wrong = exchange(database, post(frame, GATEWAY, "application/vnd.stats.ingest.v2"))?
    assert wrong.head.starts_with(b"HTTP/1.1 401 ")
    let media = exchange(database, post(frame, fixture.TOKEN, "application/json"))?
    assert media.head.starts_with(b"HTTP/1.1 415 ")
    let malformed = exchange(database, post(b"broken", fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert malformed.head.starts_with(b"HTTP/1.1 400 ")
    let oversized = exchange(database, b"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nContent-Length: 65537\r\n\r\n")?
    assert oversized.head.starts_with(b"HTTP/1.1 413 ")
    assert fixture.snapshot(database)? == before
  }
}


test maintenance_and_service_method_match_node {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    let node = process.which("node")?
    let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [file, path, method] = process.argv.slice(1);
const db = new DatabaseSync(file);
try {
 const core = new InstallationCore({sql:nodeSqlScopes(db),clock:{now:()=>1793510460000},scheduler:{pending:async()=>null,at:async()=>{}},operations:{invocation:()=>{},operation:()=>{}},probesServices:false},{projects:()=> '[]',deploymentsEnabled:()=>false});
 const response = await core.fetch(new Request('http://127.0.0.1' + path, {method}));
 console.log(JSON.stringify({status:response.status,body:await response.json(),retry:response.headers.get('retry-after'),cache:response.headers.get('cache-control')}));
} finally {db.close()}
"""
    for phase in ["open", "importing", "fenced_get", "fenced_put"] {
      if phase == "importing" {
        with db = sqlite.open(database, mode: .ReadWrite)? { let _ = db.execute("INSERT INTO stats_maintenance(id, state) VALUES (1, 'importing')")? }
      }
      if phase == "fenced_get" {
        # Before changing state, every read class and an invalid history query
        # must observe the importing fence, not a stale dispatch result.
        for route in ["/hosts", "/hosts/" + fixture.HOST + "/latest", "/hosts/" + fixture.HOST + "/system", "/hosts/" + fixture.HOST + "/history?range=bogus", "/services", "/services/example", "/projects"] {
          let request = bytes.from_text(f"GET /api/v1{route} HTTP/1.1\r\nHost: localhost\r\nStats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n\r\n")
          let actual = exchange(database, request)?
          assert (actual.head as Str).starts_with("HTTP/1.1 503 "), f"{route}: {actual.head as Str} {actual.body as Str}"
          assert "an import is in progress" in actual.body as Str
        }
        with db = sqlite.open(database, mode: .ReadWrite)? { let _ = db.execute("UPDATE stats_maintenance SET state = 'fenced' WHERE id = 1")? }
      }
      let method = if phase == "open" or phase == "fenced_put" { "PUT" } else { "GET" }
      let path = if phase == "open" or phase == "fenced_put" { "/services/example" } else { "/hosts" }
      let result = process.capture(process.command_argv(node, [node, "--input-type=module", "-e", source, database, path, method], env_clear: true))?
      assert result.status.ok, result.stderr as Str
      let expected = json.decode(result.stdout as Str)?.require(Map[Any])?
      let request = bytes.from_text(f"{method} /api/v1{path} HTTP/1.1\r\nHost: localhost\r\nStats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n\r\n")
      let actual = exchange(database, request)?
      let status = expected.get("status")?.require(Int)?
      assert (actual.head as Str).starts_with(f"HTTP/1.1 {status} ")
      assert json.encode(json.decode(actual.body as Str)?)? == json.encode(expected.get("body")?)?
      if phase == "importing" or phase == "fenced_put" {
        assert expected.get("retry")?.require(Str)? == "60"
        assert expected.get("cache")?.require(Str)? == "no-store"
        assert "Retry-After: 60\r\n" in actual.head as Str
        assert "Cache-Control: no-store\r\n" in actual.head as Str
      }
    }
    let marker = bytes.from_text(f"POST /api/v1/services/example/deployments HTTP/1.1\r\nHost: localhost\r\nStats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\nContent-Length: 0\r\n\r\n")
    assert (exchange(database, marker)?.head as Str).starts_with("HTTP/1.1 405 ")
    let frame = fixture.oracle(.LinuxFrame, database)?
    let before = fixture.snapshot(database)?
    let node_result = json.decode(node_control.call(.Send, database, frame.hex())? as Str)?.require(Map[Any])?
    let actual = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert node_result.get("status")?.require(Int)? == 503
    assert (actual.head as Str).starts_with("HTTP/1.1 503 "), f"{actual.head as Str} {actual.body as Str}"
    assert actual.body as Str == node_result.get("text")?.require(Str)?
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
