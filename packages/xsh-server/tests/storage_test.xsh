use support

const LOGIN_HEADER = "Tailscale-User-Login: owner@example.com"
const DAY_MS = 86400000

type CountRow = {n: Int}
type Host = {hostId: Str}
type Service = {ingestToken: Str}
type Drained = {service: Str, passes: Int, deleted: Int, evicted: Int}
type Exited = {code: Int, out: Str, err: Str}
type DrainEvent = {event: Str, stores: List[Drained]}

proc post(port: Int, path: Str, credential: Str, body: Str) -> Result[support.Reply, Error] {
  support.request_tcp(port, support.http_request("POST", path, [credential, "Content-Type: application/json"], bytes.from_text(body)))
}

proc register(port: Int, name: Str) -> Result[Str, Error] {
  let host = json.decode(post(port, "/api/v1/admin/hosts", LOGIN_HEADER, f"""{{"name":"{name}-host"}}""")?.body.utf8()?)?.require(Host)?
  let created = post(port, "/api/v1/admin/services", LOGIN_HEADER, f"""{{"name":"{name}","hostIds":["{host.hostId}"],"healthUrl":"http://127.0.0.1:1/health"}}""")?
  Ok(json.decode(created.body.utf8()?)?.require(Service)?.ingestToken)
}

proc send_event(port: Int, name: Str, token: Str, id: Str) -> Result[Int, Error] {
  let event = f"""{{"schemaVersion":1,"eventId":"{id}","atMs":{time.now()},"operation":"save","outcome":"ok","durationMs":1,"work":{{}},"release":"r1","service":"{name}"}}"""
  Ok(post(port, f"/ingest/observe/v1/{name}/batches", f"Authorization: Bearer {token}", f"""{{"events":[{event}]}}""")?.status)
}

proc count(path: Path, table: Str) -> Result[Int, Error] {
  with db = sqlite.open(path, mode: .ReadOnly)? {
    sqlite.rows(db, f"SELECT COUNT(*) AS n FROM {table}")?.require(List[CountRow])?[0].n
  }
}

proc drain(directory: Path) -> Result[Exited, Error] {
  let xsh = process.which("xsh")?
  let done = process.capture(process.command_argv(xsh, [xsh.display(), "packages/xsh-server/server.xsh", "--", "drain"], env: {STATS_DATA_DIR: directory.display()}))?
  Ok(Exited(code: done.status.exit_code()?, out: done.stdout.decode_lossy(), err: done.stderr.decode_lossy()))
}

test concurrent_first_batches_share_one_new_store {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let token = register(started.port, "busy")?
    let statuses = range(8) |> par-map(jobs: 8) { |index| send_event(started.port, "busy", token, f"e-{index}")? } |> collect()
    assert statuses |> all { . == 202 }
    assert support.stop(started)? == 0
    assert count(directory / "stats.sqlite.observe/busy.sqlite", "observe_external_events")? == 8
  }
}

test drain_empties_expired_events_and_refuses_a_running_server {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let started = support.start_tcp(directory)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let token = register(started.port, "busy")?
    for index in range(3) { assert send_event(started.port, "busy", token, f"e-{index}")? == 202 }
    let refused = drain(directory)?
    assert refused.code == 2 and "in use by another server" in refused.err
    assert support.stop(started)? == 0

    let store = directory / "stats.sqlite.observe/busy.sqlite"
    with db = sqlite.open(store, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO observe_external_events (event_id, service, received_at, event_at, provenance, payload) SELECT 'old-' || event_id, service, received_at - ?, event_at - ?, provenance, payload FROM observe_external_events", [60 * DAY_MS, 60 * DAY_MS])?
    }
    let finished = drain(directory)?
    assert finished.code == 0, finished.err
    let report = json.decode(finished.out.trim())?.require(DrainEvent)?
    assert report.event == "observe_drained"
    assert report.stores == [Drained(service: "busy", passes: 1, deleted: 3, evicted: 0)], finished.out
    assert count(store, "observe_external_events")? == 3
  }
}
