##! One experimental CPU batch to a local Stats installation.
use ack
use cpu_batch
use linux_cpu

on SIGINT [process, io, error] { interrupted("INT")? }
on SIGTERM [process, io, error] { interrupted("TERM")? }

proc interrupted(signal: Str) [process, io, error] {
  eprint "interrupted; accepted samples remain on the server"
  process.set_signal_action(signal, "default")
  # XSH routes process.kill on this PID back into the active hook.
  unix.exec(process.command_argv("/bin/kill", ["kill", f"-{signal}", f"{process.current_pid()?}"]))
}

cli main(port: Int, host: Str, token_file: Path) [fs, net, time, process, error, io] {
  guard port >= 1 and port <= 65535 and rx"^h_[0-9a-f]{32}$".matches(host) else { fail "expected port and host ID" }
  let name: RelPath = fp"{token_file.name()}".require()?
  let file = fs.open_root(token_file.parent())?.read_regular(name, max_bytes: 128)?
  guard file.uid == applet.current_euid() and file.mode % 64 == 0 else { fail "expected private token file" }
  let token = (file.data.utf8() ?? "").trim()
  guard rx"^nft_[A-Za-z0-9_-]{43}$".matches(token) else { fail "invalid host token" }
  let boot = p"/proc/sys/kernel/random/boot_id".read_text()?.trim()
  let first = linux_cpu.sample()?
  time.sleep(15s)
  let second = linux_cpu.sample()?
  let frame = cpu_batch.encode(cpu_batch.Batch(hostId: host, bootId: boot, samples: [first, second]))?
  guard let response = net.request({
    method: "POST", url: f"http://127.0.0.1:{port}/ingest/v2/batches",
    headers: [{name: "Authorization", value: f"Bearer {token}"}, {name: "Content-Type", value: "application/vnd.stats.ingest.v2"}],
    body: frame, timeout: 5s, redirects: 0, redirect_limit: "return", max_body_bytes: 65536,
  }) else { fail "ingest transport failed" }
  guard response.status == 200 else { fail f"ingest returned HTTP {response.status}" }
  guard response.headers |> any { |h| h.name.lower() == "content-type" and h.value == "application/vnd.stats.ingest-ack.v2" } else {
    fail "expected STA2 response"
  }
  let receipt = ack.decode(response.body, [first.seq, second.seq])?
  guard receipt.accepted == 2 else { fail f"accepted {receipt.accepted} of 2 CPU samples" }
  print f"{host}: accepted 2 CPU samples"
}
