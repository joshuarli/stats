#!/usr/bin/env xsh
##! A loopback Stats server with one reporting host, for onboarding a service without credentials.
##!
##! Prints one JSON line once ready, then serves until SIGINT or SIGTERM. --empty starts it without the host.
use batch
use http

const LOGIN = "owner@example.com"
const REQUEST_NS = 30000000000

type Role = {name: Str, listener: TcpListener, upstream: Int}
type Created = {hostId: Str, token: Str}

proc server_port(log: Path) -> Result[Int, Error] {
  for _ in range(500) {
    let found = rx"\x22event\x22:\x22listening\x22.*\x22port\x22:([0-9]+)".captures(log.read_text()?)
    if found.len() == 2 { return Ok(found[1] as Int) }
    time.sleep(20ms)?
  }
  fail f"the server did not start; see {log.display()}"
}

proc exchange(port: Int, raw: Bytes) -> Result[Bytes, Error] {
  let connection = net.connect("127.0.0.1", port, timeout: 5s)?
  defer { let _ = connection.close() }
  connection.send(raw, timeout: 30s)?
  var parts: List[Bytes] = []
  while true {
    let chunk = connection.recv(65536, timeout: 30s)?
    break when chunk.is_empty()
    parts += [chunk]
  }
  Ok(bytes.concat(parts))
}

proc message(method: Str, target: Str, headers: List[Str], body: Bytes) -> Bytes {
  let lines = [f"{method} {target} HTTP/1.1"] + headers + [f"Content-Length: {body.len()}", "Connection: close", "", ""]
  bytes.concat([bytes.from_text(lines.join("\r\n")), body])
}

proc posted(port: Int, path: Str, headers: List[Str], body: Bytes, expected: Int) -> Result[Bytes, Error] {
  let reply = exchange(port, message("POST", path, ["Host: localhost"] + headers, body))?
  guard let end = reply.find(b"\r\n\r\n") else { fail f"{path} did not answer" }
  let status = reply[..end].decode_lossy().fields()[1]
  fail f"{path} answered {status}" when status != f"{expected}"
  Ok(reply[end + 4..])
}

proc fixture_batch(root: Path, host_id: Str) -> Result[Bytes, Error] {
  let text = (root / "fixtures/v2/sources/linux-normal.json").read_text()?
  let whole = rx"\x22([0-9]+)\.([0-9]{2,3})\x22".replace(text, with: "\"$1$2\"")
  let source = json.decode(rx"(: |\n *)\x220*([0-9]+)\x22".replace(whole, with: "$1$2"))?.require_exact(batch.Batch)?
  let offset = time.now() - 60000 - source.samples[source.samples.len() - 1].atMs
  let samples = [{...sample, atMs: sample.atMs + offset} for sample in source.samples]
  Ok(batch.encode({...source, hostId: host_id, samples: samples})?.body)
}

proc create_host(root: Path, port: Int) -> Result[Str, Error] {
  let admin = ["Content-Type: application/json", f"Tailscale-User-Login: {LOGIN}"]
  let created = json.decode(posted(port, "/api/v1/admin/hosts", admin, b"{\"name\":\"local-host\"}", 201)?.utf8()?)?.require(Created)?
  let agent = [f"Authorization: Bearer {created.token}", "Content-Type: application/vnd.stats.ingest.v2"]
  let _ = posted(port, "/ingest/v2/batches", agent, fixture_batch(root, created.hostId)?, 200)?
  Ok(created.hostId)
}

proc healthy(request: http.Request) -> Result[http.Response, Error] {
  let named = rx"(?:^|&)service=([A-Za-z0-9._-]+)".captures(request.query ?? "")
  let service = if named.len() == 2 { named[1] } else { "local-service" }
  let report: Record = {status: "ok", service: service, checks: {}}
  Ok(http.response(200, "application/json", bytes.from_text(json.encode(report)?)))
}

# Adds the identity that Tailscale Serve asserts in production.
proc identified(request: http.Request, upstream: Int) -> Result[Bytes, Error] {
  var headers = [f"Tailscale-User-Login: {LOGIN}"]
  for {key, value} in request.headers {
    if key not in ["tailscale-user-login", "content-length", "transfer-encoding", "connection"] { headers += [f"{key}: {value}"] }
  }
  exchange(upstream, message(request.method, request.target, headers, request.body))
}

proc answer(connection: TcpConnection, role: Role) -> Result[Unit, Error] {
  defer { let _ = connection.close() }
  let wire = http.Wire(tcp: connection, fd: -1)
  let deadline = time.monotonic()? + REQUEST_NS
  let request = http.read_body(wire, http.read_head(wire, deadline, deadline)?, 8388608, deadline)?
  if role.name == "health" { return http.write_response(wire, healthy(request)?, request.method) }
  connection.send(identified(request, role.upstream)?, timeout: 30s)
}

proc serve(role: Role) -> Result[Unit, Error] {
  while true {
    if let Ok(connection) = role.listener.accept(timeout: 1s) {
      if let Err(problem) = answer(connection, role) { eprint --flush f"{role.name}: {problem.message}" }
    }
  }
}

if args.len() == 0 or args[1..] not in [[], ["--empty"]] {
  eprint "usage: xsh tools/local_stack.xsh -- DIR [--empty]"
  exit 2
}
let root = process.script_path()?.resolve()?.parent().parent()
let state = Path(args[0])
state.mkdir()?
state.chmod(0o700)?
let log = state / "server.log"
let server = process.command_argv("xsh", ["xsh", (root / "packages/xsh-server/server.xsh").display()], env: {STATS_DATA_DIR: state.resolve()?.display(), STATS_LISTEN: "127.0.0.1:0", STATS_AUTH: "tailscale"}, stdout: log, stderr: log)
let child = spawn server?

on SIGINT [process, error] { stop() }
on SIGTERM [process, error] { stop() }

proc stop() {
  process.kill(child.pid, "TERM")?
  let _ = process.wait_timeout([child], 12s)?
  exit 0
}

let port = server_port(log)?
let host_id: Str? = if args.len() == 2 { null } else { create_host(root, port)? }
let proxy = net.listen("127.0.0.1", 0)?
let health = net.listen("127.0.0.1", 0)?
let ready: Record = {
  event: "ready", statsUrl: f"http://localhost:{proxy.port}", ingestOrigin: f"http://127.0.0.1:{port}",
  hostId: host_id, healthUrl: f"http://127.0.0.1:{health.port}/health", serverPid: child.pid,
}
print --flush json.encode(ready)?
let _ = [Role(name: "proxy", listener: proxy, upstream: port), Role(name: "health", listener: health, upstream: port)] |> par-map(jobs: 2) { |role| serve(role) } |> collect()
