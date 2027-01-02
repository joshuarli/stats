use support

const LOGIN_HEADER = "Tailscale-User-Login: owner@example.com"
const JSON_HEADER = "Content-Type: application/json"
const HEALTH_URL = "http://127.0.0.1:1/health"

type Host = {hostId: Str}
type Service = {deployToken: Str, ingestToken: Str}
type Provisioned = {host_id: Str, deploy_token: Str, ingest_token: Str}
type Accepted = {accepted: Int, duplicate: Int}
type Issue = {fingerprint: Str, state: Str}
type Issues = {items: List[Issue]}
type Marker = {id: Str}
type Marked = {deployment: Marker}
type Source = {source: Str, status: Str, detail: Str}
type Comparison = {sources: List[Source]}

proc call(port: Int, method: Str, path: Str, headers: List[Str], body: Any) -> Result[support.Reply, Error] {
  let encoded = if body == null { b"" } else { bytes.from_text(json.encode(body)?) }
  support.request_tcp(port, support.http_request(method, path, headers, encoded))
}

proc admin(port: Int, method: Str, path: Str, body: Any) -> Result[support.Reply, Error] {
  call(port, method, path, [LOGIN_HEADER, JSON_HEADER], body)
}

proc read(port: Int, path: Str) -> Result[support.Reply, Error] {
  call(port, "GET", path, [LOGIN_HEADER], null)
}

proc produce(port: Int, path: Str, token: Str, body: Any) -> Result[support.Reply, Error] {
  call(port, "POST", path, [f"Authorization: Bearer {token}", JSON_HEADER], body)
}

pure text(reply: support.Reply) -> Str { reply.body.decode_lossy() }

proc provision(port: Int, name: Str) -> Result[Provisioned, Error] {
  let host_reply = admin(port, "POST", "/api/v1/admin/hosts", {name: f"{name}-host"})?
  assert host_reply.status == 201, text(host_reply)
  let host = json.decode(text(host_reply))?.require(Host)?
  let service_reply = admin(port, "POST", "/api/v1/admin/services", {name: name, hostIds: [host.hostId], healthUrl: HEALTH_URL})?
  assert service_reply.status == 201, text(service_reply)
  let service = json.decode(text(service_reply))?.require(Service)?
  Ok(Provisioned(host_id: host.hostId, deploy_token: service.deployToken, ingest_token: service.ingestToken))
}

pure event(service: Str, id: Str, at_ms: Int, failed: Bool) -> Any {
  if failed {
    {schemaVersion: 1, eventId: id, atMs: at_ms, operation: "save", outcome: "error", durationMs: 10, work: {}, release: "r1", service: service, error: {code: "db.timeout"}}
  } else {
    {schemaVersion: 1, eventId: id, atMs: at_ms, operation: "save", outcome: "ok", durationMs: 10, work: {}, release: "r1", service: service}
  }
}

test a_service_is_registered_marked_observed_and_compared {
  with root = fs.tempdir_in(p".work/tmp")? {
    let started = support.start_tcp(root.host_path()?)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let port = started.port
    let now = time.now()
    let owner = provision(port, "svc")?
    let other = admin(port, "POST", "/api/v1/admin/services", {name: "beta", hostIds: [owner.host_id], healthUrl: HEALTH_URL})?
    assert other.status == 201, text(other)

    let events = [event("svc", "ok-1", now - 1800000, false), event("svc", "bad-1", now - 50000, true)]
    let batches = "/ingest/observe/v1/svc/batches"
    let first = produce(port, batches, owner.ingest_token, {events: events})?
    assert first.status == 202, text(first)
    assert json.decode(text(first))?.require(Accepted)? == Accepted(accepted: 2, duplicate: 0)
    let replay = produce(port, batches, owner.ingest_token, {events: events})?
    assert replay.status == 200 and json.decode(text(replay))?.require(Accepted)? == Accepted(accepted: 0, duplicate: 2)
    assert produce(port, batches, owner.deploy_token, {events: events})?.status == 401
    assert call(port, "POST", batches, [LOGIN_HEADER, JSON_HEADER], {events: events})?.status == 401
    assert produce(port, batches, owner.ingest_token, {events: []})?.status == 400
    let oversized = produce(port, batches, owner.ingest_token, {padding: "x".repeat(70000)?})?
    assert oversized.status == 413, text(oversized)

    assert call(port, "GET", "/api/observe/svc/external", [], null)?.status == 401
    assert read(port, "/api/observe/absent/external")?.status == 404
    let stored = read(port, "/api/observe/svc/external")?
    assert stored.status == 200 and "\"ok-1\"" in text(stored) and "\"bad-1\"" in text(stored)

    let issues = json.decode(text(read(port, "/api/observe/svc/issues")?))?.require(Issues)?
    assert issues.items.len() == 1 and issues.items[0].state == "open"
    assert json.decode(text(read(port, "/api/observe/beta/issues")?))?.require(Issues)?.items.is_empty()
    let issue = f"issues/{issues.items[0].fingerprint}"
    assert read(port, f"/api/observe/beta/{issue}")?.status == 404
    let same_origin = [LOGIN_HEADER, JSON_HEADER, "Host: localhost", "Origin: http://localhost"]
    assert call(port, "POST", f"/api/observe/beta/{issue}/state", same_origin, {state: "resolved"})?.status == 404
    assert call(port, "POST", f"/api/observe/svc/{issue}/state", [LOGIN_HEADER, JSON_HEADER], {state: "resolved"})?.status == 403
    assert json.decode(text(read(port, f"/api/observe/svc/{issue}")?))?.require(Issue)?.state == "open"
    let resolved = call(port, "POST", f"/api/observe/svc/{issue}/state", same_origin, {state: "resolved"})?
    assert resolved.status == 204, text(resolved)
    assert json.decode(text(read(port, f"/api/observe/svc/{issue}")?))?.require(Issue)?.state == "resolved"

    let marks = "/ingest/services/svc/deployments"
    let marker = {markerId: "m1", version: "1.0.0", hostIds: [owner.host_id]}
    assert call(port, "POST", marks, [JSON_HEADER], marker)?.status == 401
    assert produce(port, marks, owner.ingest_token, marker)?.status == 401
    let marked = produce(port, marks, owner.deploy_token, marker)?
    assert marked.status == 201, text(marked)
    assert !(owner.deploy_token in text(marked)) and !(owner.ingest_token in text(marked))
    assert produce(port, marks, owner.deploy_token, marker)?.status == 200
    let id = json.decode(text(marked))?.require(Marked)?.deployment.id

    let compared = read(port, f"/api/v1/services/svc/deployments/{id}/comparison?window=1h")?
    assert compared.status == 200, text(compared)
    let application = json.decode(text(compared))?.require(Comparison)?.sources |> where { .source == "application" }
    assert application.len() == 1, text(compared)
    assert application[0].detail == "Per-work ratios are unavailable because the comparison windows are not comparable."

    for page in ["/", "/services", "/service/svc", f"/host/{owner.host_id}"] {
      let reply = read(port, page)?
      assert reply.status == 200, f"{page}: {text(reply)}"
      assert reply.headers.get("content-type")? == "text/html; charset=utf-8", page
    }
    assert support.stop(started)? == 0
    let logs = support.output(started)
    assert !(owner.deploy_token in logs) and !(owner.ingest_token in logs)
  }
}

test paused_writes_keep_producer_events_and_an_import_needs_authorization {
  with root = fs.tempdir_in(p".work/tmp")? {
    let started = support.start_tcp(root.host_path()?)?
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let port = started.port
    let owner = provision(port, "svc")?
    let backup = "/api/v1/admin/objects/installation"
    let fenced = admin(port, "POST", f"{backup}/maintenance", {fenced: true})?
    assert fenced.status == 200, text(fenced)
    let refused = admin(port, "POST", "/api/v1/admin/hosts", {name: "late"})?
    assert refused.status == 503, text(refused)
    let accepted = produce(port, "/ingest/observe/v1/svc/batches", owner.ingest_token, {events: [event("svc", "paused", time.now(), false)]})?
    assert accepted.status == 202, text(accepted)
    assert read(port, f"{backup}/export/manifest")?.status == 200
    assert read(port, "/api/v1/admin/objects/observe:svc/export/manifest")?.status == 404

    let large = {padding: "x".repeat(200000)?}
    assert call(port, "POST", f"{backup}/import/begin", [JSON_HEADER], large)?.status in [401, 413]
    let parsed = admin(port, "POST", f"{backup}/import/begin", large)?
    assert parsed.status != 413, text(parsed)
    assert admin(port, "POST", f"{backup}/maintenance", large)?.status == 413
    assert support.stop(started)? == 0
  }
}
