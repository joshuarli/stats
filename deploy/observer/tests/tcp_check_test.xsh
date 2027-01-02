use tcp-check as tcp_check

# Expected connection outcomes were recorded once from observer.mjs tcpCheck
# under Node 26.13.1 at revision c7a90118. The mock server is XSH.
const SERVER = r"""
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
for _ in range(2) {
  let connection = listener.accept(timeout: 10s)?
  match connection.recv(4096, timeout: 2s) {
    Ok(bytes) => {
      if bytes.is_empty() { print "closed" } else { print "open" }
      io.flush_stdout()?
    },
    Err(_) => {
      print "open"
      io.flush_stdout()?
    },
  }
  let _ = connection.close()
}
"""

test loopback_tcp_matches_recorded_reference {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let script = dir / "server.xsh"
  script.write(SERVER)
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, script]), lifetime: 30s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let line = server.read_stdout_line(128, timeout: 10s)? else { fail "server did not start" }
  let port = line as Str as Int
  assert tcp_check.check("127.0.0.1", port, timeout: 2s)?.ok == true
  assert tcp_check.check("127.0.0.1", port, timeout: 2s)?.ok == true
  let first = server.read_stdout_line(128, timeout: 5s)?
  let second = server.read_stdout_line(128, timeout: 5s)?
  assert first == b"closed" and second == b"closed"
  let status = wait server?
  assert status.ok
  assert tcp_check.check("127.0.0.1", port, timeout: 2s)?.ok == false
}

test invalid_inputs_fail_closed {
  with listener = net.listen("127.0.0.1", 0)? {
    for host in ["localhost", "127.0.0.2", "127.0.0.1.example", "::1", "127.0.0.1:80", ""] {
      assert !tcp_check.check(host, listener.port, timeout: 100ms)?.ok
    }
    for timeout in [0s, 11s] { assert !tcp_check.check("127.0.0.1", listener.port, timeout:)?.ok }
    assert listener.accept(timeout: 100ms) is Err(_)
  }
  for port in [-1, 0, 65536] { assert !tcp_check.check("127.0.0.1", port, timeout: 100ms)?.ok }
}
