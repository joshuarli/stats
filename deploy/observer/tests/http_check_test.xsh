use http-check as http_check

# Route verdicts below were recorded once from observer.mjs httpCheck under
# Node 26.13.1 at revision c7a90118. The mock server and assertions are XSH.
const SERVER = r"""
let log_path = fp"{args[0]}"
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
var held: List[TcpConnection] = []
loop {
  let accepted = listener.accept(timeout: 50ms)
  match accepted {
    Ok(connection) => {
      let part = connection.recv(4096, timeout: 2s)
      match part {
        Ok(chunk) => {
          if chunk.is_empty() {
            let _ = connection.close()
          } else {
            let head = net.parse_request_head(chunk) ?? null
            let target = if head == null { "" } else { head.target }
            let previous = if log_path.exists()? { log_path.read_text()? } else { "" }
            log_path.write(previous + target + "\n")
            if target == "/close" {
              let _ = connection.close()
            } else if target == "/stall" {
              held += [connection]
            } else if target == "/body" {
              let wire = "HTTP/1.1 200 OK\r\ncontent-length: 1000\r\nConnection: close\r\n\r\n"
              let _ = connection.send(bytes.from_text(wire), timeout: 2s)
              held += [connection]
            } else {
              let status = if target == "/redirect" { "302 Found" } else if target == "/304" { "304 Not Modified" } else if target == "/404" { "404 Not Found" } else if target == "/503" { "503 Service Unavailable" } else { target[1..] + " Synthetic" }
              let location = if target == "/redirect" { "Location: /follow\r\n" } else { "" }
              let wire = f"HTTP/1.1 {status}\r\n{location}Content-Length: 0\r\nConnection: close\r\n\r\n"
              let _ = connection.send(bytes.from_text(wire), timeout: 2s)
              let _ = connection.close()
            }
          }
        },
        Err(_) => { let _ = connection.close() },
      }
    },
    Err(NetError.Timeout) => (),
    Err(_) => { break },
  }
}
"""

test local_http_status_matches_recorded_reference {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let log = dir / "requests.log"
  let script = dir / "server.xsh"
  script.write(SERVER)
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, script, log]), lifetime: 60s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let line = server.read_stdout_line(128, timeout: 10s)? else { fail "server did not start" }
  let origin = f"http://127.0.0.1:{line as Str as Int}"
  let routes = ["/200", "/204", "/299", "/redirect", "/304", "/404", "/503", "/close", "/stall", "/body"]
  let expected = [true, true, true, false, false, false, false, false, false, true]
  for index in range(routes.len()) {
    let started = time.monotonic()?
    let verdict = http_check.check(origin + routes[index], timeout: 15s)?
    let elapsed = (time.monotonic()? - started) / 1000000
    assert verdict.ok == expected[index], routes[index]
    if routes[index] == "/stall" {
      assert elapsed >= 14000 and elapsed <= 60000, f"stall timeout was {elapsed} ms"
    }
  }
  let lines = log.read_text()?.split("\n")
  for route in routes { assert route in lines, f"missing request for {route}" }
  assert !("/follow" in lines)
}

test non_loopback_inputs_fail_before_connecting {
  for url in ["http://localhost:1/", "http://127.0.0.2:1/", "http://127.0.0.1.example:1/", "http://127.0.0.1@127.0.0.2:1/", "http://127.0.0.1:0/", "http://127.0.0.1:65536/", "https://127.0.0.1:443/", "http://127.0.0.1:80\\@example.test/"] {
    let result = http_check.check(url, timeout: 100ms)?
    assert !result.ok
  }
  let zero = http_check.check("http://127.0.0.1:1/", timeout: 0s)?
  let long = http_check.check("http://127.0.0.1:1/", timeout: 16s)?
  assert !zero.ok and !long.ok
}
