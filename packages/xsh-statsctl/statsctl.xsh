##! Read the latest CPU counters through a local authenticated Stats proxy.
type Counters = {user: Str, system: Str, idle: Str, total: Str}
type Sample = {atMs: Str, seq: Str, cpu: Counters}
type Latest = {sample: Sample}

on SIGINT [process, io, error] { interrupted("INT")? }
on SIGTERM [process, io, error] { interrupted("TERM")? }

proc interrupted(signal: Str) [process, io, error] {
  eprint "interrupted; accepted samples remain on the server"
  process.set_signal_action(signal, "default")
  # XSH routes process.kill on this PID back into the active hook.
  unix.exec(process.command_argv("/bin/kill", ["kill", f"-{signal}", f"{process.current_pid()?}"]))
}

cli main(port: Int, host: Str) [net, error, io] {
  guard port > 0 and port <= 65535 and rx"^h_[0-9a-f]{32}$".matches(host) else { fail "expected port and host ID" }
  guard let reply = net.request({
    url: f"http://localhost:{port}/api/v1/hosts/{host}/latest", method: "GET",
    timeout: 5s, redirects: 0, redirect_limit: "return", max_body_bytes: 1048576,
  }) else { fail "Stats request failed" }
  guard reply.status == 200 else { fail f"Stats returned HTTP {reply.status}" }
  guard let value = json.decode(reply.body.utf8() ?? "") else { fail "invalid latest sample" }
  guard let latest = value.require(Latest) else { fail "missing CPU counters" }
  let {atMs, seq, cpu} = latest.sample
  for field in [atMs, seq, cpu.user, cpu.system, cpu.idle, cpu.total] {
    guard rx"^(0|[1-9][0-9]{0,19})$".matches(field) else { fail "invalid sample counter" }
  }
  print f"{host} at_ms={atMs} seq={seq} CPU ticks user={cpu.user} system={cpu.system} idle={cpu.idle} total={cpu.total}"
}
