##! Child-process and loopback HTTP helpers for server tests.
use schema

## Synthetic fixture host.
export const HOST = "h_0123456789abcdef0123456789abcdef"
## Synthetic fixture host token, used only by local tests.
export const TOKEN = "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
## Synthetic Tailscale login asserted by local tests.
export const LOGIN = "owner@example.com"

## One parsed loopback HTTP response.
export type Reply = {status: Int, headers: Map[Str], body: Bytes}
## One running server child with its captured logs.
export type Started = {child: ProcessHandle, out: Path, err: Path, port: Int, socket: Path?, directory: Path}
type Launched = {child: ProcessHandle, out: Path, err: Path}
type ExitResult = {code: Int?, output: Str}
## A started server with its measured spawn-to-listening time.
export type TimedStart = {started: Started, startup_ms: Float}

## Create or open a database the way the server does.
export proc create_database(path: Path) -> Result[SqliteDb, Error] {
  let db = sqlite.open(path, mode: .Create)?
  let _ = db.query("PRAGMA journal_mode = WAL")?
  Ok(db)
}

## Create or reuse the migrated fixture database and synthetic host row.
export proc seed(directory: Path) -> Result[Unit, Error] {
  with db = create_database(directory / "stats.sqlite")? {
    schema.initialize(db)?
    let token_hash = hash.sha256(bytes.from_text(TOKEN)).hex()
    let _ = db.execute("INSERT OR IGNORE INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", [HOST, "synthetic", token_hash, 1793510000000])?
    let _ = db.execute("INSERT OR IGNORE INTO host_history_versions (host_id, version) VALUES (?, 1)", [HOST])?
  }
  Ok(())
}

## Encode an unsigned LEB128 value that fits in i63.
export pure varint(value: Int) -> List[Int] {
  var remaining = value
  var out: List[Int] = []
  while true {
    let byte = remaining % 128
    remaining = remaining / 128
    if remaining > 0 {
      out += [byte + 128]
    } else {
      out += [byte]
      break
    }
  }
  out
}

proc host_bytes(host_id: Str) -> Result[Bytes, Error] {
  let hex = host_id[2..]
  let digits = "0123456789abcdef"
  let values: List[Int] = collect {
    for i in range(16) {
      guard let hi = digits.find(hex[i * 2..i * 2 + 1].lower()) else { fail "invalid host id" }
      guard let lo = digits.find(hex[i * 2 + 1..i * 2 + 2].lower()) else { fail "invalid host id" }
      yield hi * 16 + lo
    }
  }
  bytes.from_ints(values)
}

## Build a minimal STB2 frame for one host around fresh timestamps by patching the golden frame.
export proc frame_for(host_id: Str, at_ms: Int, mono_ms: Int = 900000000, seq: Int = 900000) -> Result[Bytes, Error] {
  let golden = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let encoded = varint(seq) + varint(at_ms) + varint(mono_ms)
  Ok(bytes.concat([golden[..6], host_bytes(host_id)?, golden[22..39], bytes.from_ints(encoded)?, golden[53..]]))
}

## Build a minimal STB2 frame for the synthetic fixture host.
export proc minimal_frame(at_ms: Int, mono_ms: Int = 900000000, seq: Int = 900000) -> Result[Bytes, Error] {
  frame_for(HOST, at_ms, mono_ms: mono_ms, seq: seq)
}

proc base_env() [env] -> Result[Map[Bytes], Error] {
  var values: Map[Bytes] = {}
  values["PATH"] = bytes.from_text(e"PATH" ?? "")
  values["TMPDIR"] = bytes.from_text(e"TMPDIR" ?? ".work/tmp")
  values["HOME"] = bytes.from_text(e"HOME" ?? "")
  values["XDG_CACHE_HOME"] = bytes.from_text(e"XDG_CACHE_HOME" ?? (e"HOME" ?? ""))
  Ok(values)
}

proc launch(directory: Path, label: Str, values: Map[Str]) [env, process, error] -> Result[Launched, Error] {
  let out = directory / f"{label}.out"
  let err = directory / f"{label}.err"
  var environment = base_env()?
  for {key, value} in values { environment[key] = bytes.from_text(value) }
  let xsh = process.which("xsh")?
  let argv = [xsh.display(), "packages/xsh-server/server.xsh"]
  let command = process.command_argv(xsh, argv, env: environment, env_clear: true, stdout: out, stderr: err)
  let child = spawn command?
  Ok(Launched(child: child, out: out, err: err))
}

proc wait_listening(log: Path, port_expected: Bool) [time, fs, error] -> Result[Int, Error] {
  for _ in range(500) {
    let text = match log.read_text() {
      Ok(value) => value
      Err(_) => ""
    }
    if "\"event\":\"listening\"" in text {
      if !port_expected { return Ok(0) }
      let captures = rx"""\"port\":([0-9]+)""".captures(text)
      if captures.len() == 2 {
        guard let port = captures[1].parse_int() else { fail "invalid listening port" }
        return Ok(port)
      }
    }
    time.sleep(20ms)?
  }
  fail "server did not report a listening address"
}

proc tcp_env(directory: Path, extra: Map[Str]) -> Map[Str] {
  var values: Map[Str] = {STATS_DATA_DIR: directory.display(), STATS_LISTEN: "127.0.0.1:0", STATS_AUTH: "tailscale"}
  for {key, value} in extra { values[key] = value }
  values
}

## Start one loopback server child.
export proc start_tcp(directory: Path, extra: Map[Str] = {}, label: Str = "server") [env, fs, process, time, io, error] -> Result[Started, Error] {
  let launched = launch(directory, label, tcp_env(directory, extra))?
  let port = wait_listening(launched.out, true)?
  Ok(Started(child: launched.child, out: launched.out, err: launched.err, port:, socket: null, directory:))
}

## Start one loopback server child and report spawn-to-listening milliseconds.
export proc start_tcp_timed(directory: Path, extra: Map[Str] = {}, label: Str = "server") [env, fs, process, time, io, error] -> Result[TimedStart, Error] {
  let before = time.monotonic()?
  let launched = launch(directory, label, tcp_env(directory, extra))?
  var port = 0
  for _ in range(5000) {
    let text = match launched.out.read_text() {
      Ok(value) => value
      Err(_) => ""
    }
    if "\"event\":\"listening\"" in text {
      let captures = rx"""\"port\":([0-9]+)""".captures(text)
      if captures.len() == 2 {
        guard let parsed = captures[1].parse_int() else { fail "invalid listening port" }
        port = parsed
        break
      }
    }
    time.sleep(1ms)?
  }
  if port == 0 { fail "server did not report a listening port" }
  let elapsed = (time.monotonic()? - before).float() / 1000000.0
  Ok(TimedStart(started: Started(child: launched.child, out: launched.out, err: launched.err, port:, socket: null, directory:), startup_ms: elapsed))
}

## Start one Unix-socket server child.
export proc start_unix(directory: Path, socket: Path, extra: Map[Str] = {}, label: Str = "server") [env, fs, process, time, io, error] -> Result[Started, Error] {
  var values = tcp_env(directory, extra)
  values["STATS_LISTEN"] = f"unix:{socket.display()}"
  let launched = launch(directory, label, values)?
  let _ = wait_listening(launched.out, false)?
  Ok(Started(child: launched.child, out: launched.out, err: launched.err, port: 0, socket:, directory:))
}

## Read both captured logs of a started child.
export proc output(started: Started) -> Str {
  let out = match started.out.read_text() { Ok(value) => value, Err(_) => "" }
  let err = match started.err.read_text() { Ok(value) => value, Err(_) => "" }
  out + err
}

## Signal a child and wait for its exit, returning the normal exit code or null.
export proc stop(started: Started, signal: Str = "SIGTERM") [process, error] -> Result[Int?, Error] {
  let _ = process.kill(started.child.pid, signal)?
  let waited = process.wait_timeout([started.child], 12s)?
  guard let finished = waited else { fail "server did not exit" }
  if finished.status.exited() { Ok(finished.status.exit_code()?) } else { Ok(null) }
}

## Spawn a child expected to fail during configuration.
export proc failing_child(directory: Path, values: Map[Str], label: Str = "bad") [env, fs, process, time, io, error] -> Result[ExitResult, Error] {
  let launched = launch(directory, label, values)?
  let waited = process.wait_timeout([launched.child], 8s)?
  guard let finished = waited else { fail "configuration child did not exit" }
  let out = match launched.out.read_text() { Ok(value) => value, Err(_) => "" }
  let err = match launched.err.read_text() { Ok(value) => value, Err(_) => "" }
  let code: Int? = if finished.status.exited() { finished.status.exit_code()? } else { null }
  Ok(ExitResult(code: code, output: out + err))
}

## Parse a complete HTTP/1.1 response.
export proc parse_reply(raw: Bytes) -> Result[Reply, Error] {
  guard let end = raw.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  let head = raw[..end]
  let lines = head.split(b"\r\n")
  guard !lines.is_empty() else { fail "empty HTTP response head" }
  let status_parts = lines[0].utf8()?.split(" ")
  guard status_parts.len() >= 2 else { fail "invalid status line" }
  guard let status = status_parts[1].parse_int() else { fail "invalid status code" }
  var headers: Map[Str] = {}
  for line in lines[1..] {
    if let colon = line.find(b":") {
      let name = line[..colon].utf8()?.trim().lower()
      let value = line[colon + 1..].utf8()?.trim()
      headers[name] = value
    }
  }
  Ok(Reply(status:, headers:, body: raw[end + 4..]))
}

## Send raw request bytes over loopback TCP and read the response until close.
export proc request_tcp(port: Int, raw: Bytes) [net, error] -> Result[Reply, Error] {
  let connection = net.connect("127.0.0.1", port, timeout: 5s)?
  connection.send(raw, timeout: 5s)?
  var raw_reply = b""
  while true {
    let chunk = connection.recv(65536, timeout: 10s)?
    break when chunk.is_empty()
    raw_reply = bytes.concat([raw_reply, chunk])
  }
  let _ = connection.close()
  parse_reply(raw_reply)
}

## Send raw request bytes over a Unix socket and read the response until close.
export proc request_unix(socket: Path, raw: Bytes) [net, time, process, error] -> Result[Reply, Error] {
  let descriptor = unix.connect_stream(socket, 5s)?
  defer { let _ = unix.close_fd(descriptor) }
  unix.write_all_fd(descriptor, raw)?
  var raw_reply = b""
  while true {
    let ready = unix.poll_fd(descriptor, ["readable"], timeout_ms: 10000)?
    fail "unix response timed out" when ready.is_empty()
    let chunk = unix.read_fd(descriptor, 65536)?
    break when chunk.is_empty()
    raw_reply = bytes.concat([raw_reply, chunk])
  }
  parse_reply(raw_reply)
}

## Build one HTTP/1.1 request message.
export pure http_request(method: Str, path: Str, headers: List[Str], body: Bytes) -> Bytes {
  let has_host = headers |> any { .lower().starts_with("host:") }
  var head = f"{method} {path} HTTP/1.1\r\n"
  if !has_host { head += "Host: localhost\r\n" }
  for line in headers { head += line + "\r\n" }
  if method == "POST" or method == "PUT" or method == "PATCH" or body.len() > 0 {
    head += f"Content-Length: {body.len()}\r\n"
  }
  head += "\r\n"
  bytes.concat([bytes.from_text(head), body])
}

## Put one JSON service row into the fixture database.
export proc add_service(directory: Path, name: Str, health_url: Str? = null) -> Result[Unit, Error] {
  with db = sqlite.open(directory / "stats.sqlite", mode: .ReadWrite)? {
    let _ = db.execute("INSERT OR REPLACE INTO services (name, token_hash, host_ids, health_url, unit, created_at_ms) VALUES (?, ?, ?, ?, NULL, ?)", [name, hash.sha256(bytes.from_text("service-token")).hex(), "[]", health_url, 1])?
  }
  Ok(())
}
