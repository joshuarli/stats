##! Take short-lived hosts through their life in local virtual machines, against a receiver of their own: create, enroll,
##! observe, run a job, retire. usr's host/alpine/vm/module.sh runs this, with usr's `guest` and Buildlib's `vm` on the
##! module path. bench/README.md has the command. Nothing here reaches production or the internet.
##! Usage: short-lived-hosts.xsh REPOSITORY WORK IMAGE ISO BUNDLE [identity | failures | churn]
##! It also runs itself as the controller that the failures kill: ... controller DIRECTORY ORIGIN STEP

use vmlib.vm
use guest
use vm_qemu

error LifeError = Failed(message: Str)

type Places = {repo: Path, work: Path, image: Path, iso: Path, bundle: Path, key: Path}
type Receiver = {origin: Str, server: Str, handle: ProcessHandle?}
type Ready = {statsUrl: Str, serverPid: Int}
type Worker = {name: Str, directory: Path, port: Int, running: vm.Guest}

# What a controller does to one worker, in order.
const STEPS = ["created", "connected", "enrolled", "worked", "stopped", "retired"]
const NEVER = "never"
const NAME = "worker"

const USER = "josh"
const SERVICE = "boxes"
const DATA = "/home/josh/boxes-data"

pure failed(message: Str) -> Error {
  LifeError.Failed(message)
}

proc deadline(seconds: Int) -> Result[Int, Error] {
  Ok(time.monotonic()? + seconds * 1000000000)
}

proc check(holds: Bool, what: Str) -> Result[Unit, Error] {
  if !holds { return Err(failed(what)) }
  print --flush f"ok    {what}"
  Ok()
}

# No password opens the image and its own key is not used here, so the disk authorizes a throwaway key. It is written from
# the installer image, which reads the disk as another machine would.
proc authorize(places: Places, disk: Path) -> Result[Unit, Error] {
  let work = places.work / "authorize"
  work.mkdir(parents: true)?
  let share = work / "share"
  share.mkdir(parents: true)?
  fp"{places.key}.pub".copy(to: share / "key.pub", overwrite: true)?
  let config = vm.qemu_config(vm.host_target()?)?
  let firmware = vm.firmware(config)?
  let _ = vm_qemu.prepare_vars_store(firmware, work)?
  run qemu-img create -q -f qcow2 (work / "disk.qcow2") 1M
  let rig = guest.Rig(work:, arch: config.target.arch, config:, firmware:, mirror: "", root_password: "", user_password: "", nic: "none", devices: [
    "-device", "virtio-scsi-pci",
    "-drive", f"file={vm.qemu_option_value(disk.display())},format=qcow2,if=none,id=image",
    "-device", "scsi-hd,drive=image",
    "-drive", f"file={vm.qemu_option_value(places.iso.display())},if=none,id=iso,media=cdrom,readonly=on",
    "-device", "scsi-cd,drive=iso,bootindex=0",
  ])
  let running = retry [1s] { guest.boot(rig)? }?
  errdefer { let _ = vm.stop(running) }
  guest.login(rig)?
  guest.mount_share(rig)?
  guest.must(rig, "modprobe xfs")?
  guest.must(rig, f"mount /dev/sda3 /mnt && cat /media/share/key.pub >> /mnt/home/{USER}/.ssh/authorized_keys && umount /mnt")?
  guest.poweroff(rig, running)
}

# The disk that every worker's own disk lies over. Made once for each image.
proc base_disk(places: Places) -> Result[Path, Error] {
  let base = places.work / "base.qcow2"
  let made_from = places.work / "base.image"
  if base.exists()? and made_from.exists()? and made_from.read_text()? == places.image.display() { return Ok(base) }
  run tar -x -z -f (places.image / "disk.tar.gz") -C (places.work)
  places.key.remove()?
  run ssh-keygen -q -t ed25519 -N "" -C throwaway -f (places.key)
  let raw = places.work / "disk.raw"
  let fresh = places.work / "base.new"
  run qemu-img create -q -f qcow2 -b $raw -F raw $fresh
  authorize(places, fresh)?
  fresh.rename(to: base)?
  made_from.write(places.image.display())?
  Ok(base)
}

proc start_receiver(places: Places, directory: Path) -> Result[Receiver, Error] {
  let data = directory / "receiver"
  data.mkdir()?
  let answer = directory / "receiver.out"
  let handle = spawn process.command_argv(process.which("xsh")?, ["xsh", (places.repo / "tools/local_stack.xsh").display(), "--", data.display(), "--empty"], stdout: answer, stderr: directory / "receiver.err")?
  errdefer { let _ = handle.cancel(signal: "TERM", kill_after: 5s) }
  let limit = deadline(40)?
  while time.monotonic()? < limit {
    if answer.exists()? and "\n" in answer.read_text()? {
      let ready = json.decode(answer.read_text()?)?.require(Ready)?
      return Ok(Receiver(origin: ready.statsUrl, server: f"{ready.serverPid}", handle:))
    }
    time.sleep(100ms)?
  }
  Err(failed(f"the receiver did not start: {(directory / "receiver.err").read_text()?}"))
}

# Only the port for SSH leads into the guest, and nothing leads out.
proc create(places: Places, base: Path, own: Path, name: Str) -> Result[Worker, Error] {
  own.mkdir()?
  let port = 20000 + time.monotonic()? / 1000 % 40000
  let disk = own / "disk.qcow2"
  run qemu-img create -q -f qcow2 -b $base -F qcow2 $disk
  let config = vm.qemu_config(vm.host_target()?)?
  let firmware = vm.firmware(config)?
  let vars = vm_qemu.prepare_vars_store(firmware, own)?
  let console = own / "console.log"
  let argv = [
    config.qemu.display(), "-M", "pc,accel=kvm", "-vga", "none", "-display", "none", "-cpu", config.target.cpu, "-smp", "1", "-m", "512",
    "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={vm.qemu_option_value(firmware.code.display())}",
    "-drive", f"if=pflash,format=raw,unit=1,file={vm.qemu_option_value(vars.display())}",
    "-device", "virtio-scsi-pci",
    "-drive", f"file={vm.qemu_option_value(disk.display())},format=qcow2,if=none,id=boot",
    "-device", "scsi-hd,drive=boot,bootindex=0",
    "-netdev", f"user,id=net,restrict=on,hostfwd=tcp:127.0.0.1:{port}-:22", "-device", "virtio-net-pci,netdev=net",
  ] + vm.console_argv(own / "serial.sock", console)?
  let running = vm.start(config.qemu, argv, console, own / "qemu.log")?
  errdefer { let _ = vm.stop(running) }
  let started = time.monotonic()?
  let seen = vm.watch(running, "login:", ["Kernel panic"], started, started + 180000000000)?
  print --flush f"ok    {name} boots in {seen.elapsed_ms} ms"
  Ok(Worker(name:, directory: own, port:, running:))
}

pure ssh_options(places: Places, worker: Worker) -> List[Str] {
  ["-F", "none", "-i", places.key.display(), "-o", f"Port={worker.port}", "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new", "-o", f"UserKnownHostsFile={worker.directory / "known_hosts"}"]
}

proc ask(places: Places, worker: Worker, command: Str) -> Result[Str, Error] {
  let options = ssh_options(places, worker)
  let out = run.capture --text --timeout=120s ssh @options f"{USER}@127.0.0.1" $command
  if !out.status.ok { return Err(failed(f"{worker.name}: {command}\n{out.stdout}{out.stderr}")) }
  Ok(out.stdout.trim())
}

proc upload(places: Places, worker: Worker, source: Path, name: Str) -> Result[Unit, Error] {
  let options = ssh_options(places, worker)
  run --timeout=120s scp -q -p @options $source f"{USER}@127.0.0.1:{name}"
  Ok()
}

proc wait_for(places: Places, worker: Worker, command: Str, what: Str) -> Result[Unit, Error] {
  let limit = deadline(60)?
  while ask(places, worker, command) is Err(_) {
    if time.monotonic()? >= limit { return Err(failed(f"{worker.name} {what}")) }
    time.sleep(500ms)?
  }
  Ok()
}

# The receiver answers on the guest's own loopback, the only place where the agent and boxes accept plain HTTP.
proc connect(places: Places, worker: Worker, receiver: Receiver) -> Result[ProcessHandle, Error] {
  wait_for(places, worker, "true", "does not answer over SSH")?
  let _ = ask(places, worker, "doas sed -i 's/^AllowTcpForwarding.*/AllowTcpForwarding remote/' /etc/ssh/sshd_config && doas rc-service sshd reload")?
  time.sleep(1s)?
  wait_for(places, worker, "true", "does not answer after sshd was reloaded")?
  let port = receiver.origin.split(":")[-1]
  let argv = ["ssh"] + ssh_options(places, worker) + ["-o", "ExitOnForwardFailure=yes", "-N", "-R", f"{port}:localhost:{port}", f"{USER}@127.0.0.1"]
  let tunnel = spawn process.command_argv(process.which("ssh")?, argv, stdout: worker.directory / "tunnel.log", stderr: worker.directory / "tunnel.err")?
  errdefer { let _ = tunnel.cancel(signal: "TERM", kill_after: 5s) }
  wait_for(places, worker, f"curl -fsS {receiver.origin}/health", "does not reach the receiver")?
  Ok(tunnel)
}

pure inside(value: Any, keys: List[Str]) -> Result[Any, Error] {
  var found = value
  for key in keys {
    if found == null { return Ok(null) }
    found = found.require(Map[Any])?.get(key) ?? null
  }
  Ok(found)
}

proc statsctl(places: Places, receiver: Receiver, words: List[Str]) -> Result[Any, Error] {
  let entry = places.repo / "packages/xsh-statsctl/statsctl.xsh"
  let out = run.capture --text --timeout=60s xsh $entry -- @words --origin (receiver.origin) --json
  if !out.status.ok { return Err(failed(f"statsctl {words.join(" ")}: {out.stdout}{out.stderr}")) }
  json.decode(out.stdout)
}

type Host = {host_id: Str, state: Str?, profile: Str?, covered_ms: Int?, last_ms: Int?}

proc hosts(places: Places, receiver: Receiver, words: List[Str]) -> Result[List[Host], Error] {
  let answer = statsctl(places, receiver, ["hosts"] + words)?
  Ok([Host(
    host_id: inside(found, ["hostId"])?.require(Str)?, state: inside(found, ["state"])?.require(Str?)?, profile: inside(found, ["profile", "name"])?.require(Str?)?,
    covered_ms: inside(found, ["use", "coveredMs"])?.require(Int?)?, last_ms: inside(found, ["lastReceivedAtMs"])?.require(Int?)?,
  ) for found in inside(answer, ["payload", "hosts"])?.require(List[Any])?])
}

proc one_host(places: Places, receiver: Receiver, host: Str, words: List[Str]) -> Result[Host, Error] {
  let found = [item for item in hosts(places, receiver, words)? if item.host_id == host]
  if found.len() != 1 { return Err(failed(f"{host} is listed {found.len()} times by hosts {words.join(" ")}")) }
  Ok(found[0])
}

proc reaches_state(places: Places, receiver: Receiver, host: Str, state: Str, seconds: Int) -> Result[Unit, Error] {
  let limit = deadline(seconds)?
  var seen = one_host(places, receiver, host, [])?.state
  while seen != state {
    if time.monotonic()? >= limit { return Err(failed(f"{host} is {seen ?? "unknown"} and not {state} after {seconds} s")) }
    time.sleep(1s)?
    seen = one_host(places, receiver, host, [])?.state
  }
  check(true, f"the host reads {state}")
}

proc post(receiver: Receiver, method: Str, path: Str, body: Str) -> Result[Str, Error] {
  let answer = run.text --timeout=30s curl -fsS -X $method -H "content-type: application/json" --data $body f"{receiver.origin}/api/v1/admin/hosts{path}"
  Ok(answer)
}

proc register(receiver: Receiver, name: Str) -> Result[Str, Error] {
  inside(json.decode(post(receiver, "POST", "", json.encode({name: name, collection: {profile: "ephemeral"}})?)?)?, ["hostId"])?.require(Str)
}

proc retire(places: Places, receiver: Receiver, host: Str) -> Result[Unit, Error] {
  let _ = statsctl(places, receiver, ["host", "retire", "--host", host, "--reason", "worker-destroyed"])?
  Ok()
}

# add-host.xsh asks the receiver without credentials, as it does through the tailnet in production.
proc add_host(places: Places, worker: Worker, receiver: Receiver) -> Result[Bool, Error] {
  let options = ssh_options(places, worker).join(" ")
  let out = env ({STATS_URL: receiver.origin, SSH_OPTS: options}) {
    run.capture --text --timeout=180s xsh (places.repo / "deploy/add-host.xsh") -- (worker.name) f"{USER}@127.0.0.1" ephemeral
  }?
  print --flush f"{out.stdout}{out.stderr}".trim()
  Ok(out.status.ok)
}

proc enroll(places: Places, worker: Worker, receiver: Receiver) -> Result[Str, Error] {
  if !add_host(places, worker, receiver)? { return Err(failed(f"{worker.name} was not enrolled")) }
  let found = hosts(places, receiver, ["--name", worker.name])?
  check(found.len() == 1 and found[0].state == "reporting" and found[0].profile == "ephemeral", f"{worker.name} is enrolled as ephemeral and reports")?
  Ok(found[0].host_id)
}

proc operations(places: Places, receiver: Receiver, words: List[Str]) -> Result[Any, Error] {
  statsctl(places, receiver, ["observe", "application", "--service", SERVICE, "--by", "operation", "--window", "1h"] + words)
}

# The number of finished operations of one host that the receiver holds. It answers null, not zero, for a host that sent none.
proc received(places: Places, receiver: Receiver, host: Str) -> Result[Int, Error] {
  Ok(inside(operations(places, receiver, ["--host", host])?, ["payload", "totals", "events"])?.require(Int?)? ?? 0)
}

# Let a host report for the service, which is made for the first one, and return the service's token.
proc allow(places: Places, receiver: Receiver, directory: Path, host: Str) -> Result[Str, Error] {
  let credential = directory / "service.json"
  let listed = directory / "service.hosts"
  if credential.exists()? {
    let all = listed.read_text()?.lines() + [host]
    let _ = statsctl(places, receiver, ["service", "update", "--service", SERVICE, "--host", all.join(",")])?
    listed.write(all.join("\n"))?
  } else {
    let _ = statsctl(places, receiver, ["service", "create", "--name", SERVICE, "--lifecycle", "finite", "--host", host, "--credential-file", credential.display()])?
    listed.write(host)?
  }
  inside(json.read(credential)?, ["ingestToken"])?.require(Str)
}

proc install_boxes(places: Places, worker: Worker, receiver: Receiver, host: Str, token: Str) -> Result[Unit, Error] {
  let settings = worker.directory / "stats.json"
  settings.write(json.encode({endpoint: receiver.origin, service: SERVICE, host: host, token: token})?)?
  settings.chmod(0o600)?
  upload(places, worker, places.bundle, "boxes.tar")?
  let _ = ask(places, worker, f"doas rm -r /opt/boxes && doas tar -x -f boxes.tar -C / && mkdir {DATA} && touch {DATA}/.boxes-data")?
  upload(places, worker, settings, f"{DATA}/stats.json")
}

proc in_boxes(places: Places, worker: Worker, command: Str) -> Result[Str, Error] {
  ask(places, worker, f"set -eu; export BOXES_DATA={DATA}; {command}")
}

type Count = {state: Str, answer: Str, receipts: Int}
type Counts = {configured: Bool, problem: Str, receipts: List[Count], schema: Int}

# The worker's own account of its receipts in one state.
proc receipts(places: Places, worker: Worker, state: Str) -> Result[Int, Error] {
  let counts = json.decode(in_boxes(places, worker, "boxes receipts ls --json")?)?.require(Counts)?
  if counts.problem != "" { return Err(failed(counts.problem)) }
  Ok([count.receipts for count in counts.receipts if count.state == state] |> sum())
}

const SEND = "until boxes receipts send && ! boxes receipts ls | grep -q pending; do sleep 1; done"

# One environment and one job in it, which makes three operations.
proc work(places: Places, worker: Worker) -> Result[Unit, Error] {
  let _ = in_boxes(places, worker, f"boxes new life --template native; boxes exec life --detach -- sh -c 'echo done'; boxes jobs wait life 1; boxes rm life --discard; {SEND}")?
  Ok()
}

proc power_off(places: Places, worker: Worker) -> Result[Unit, Error] {
  let _ = ask(places, worker, "doas poweroff")
  let status = vm.wait_exit(worker.running, deadline(90)?)?
  if !status.ok { return Err(failed(f"QEMU failed while {worker.name} powered off")) }
  vm.stop(worker.running)
}

proc reach(step: Str, last: Str) -> Result[Unit, Error] {
  if step != last { return Ok() }
  print --flush f"the controller is killed once the worker is {step}"
  run sh -c "kill -9 \$PPID"
  Err(failed("the controller survived its own SIGKILL"))
}

# One worker from beginning to end. The controller dies after the step LAST.
proc life(places: Places, base: Path, receiver: Receiver, directory: Path, own: Path, last: Str) -> Result[Str, Error] {
  let worker = create(places, base, own, NAME)?
  defer { let _ = vm.stop(worker.running) }
  reach("created", last)?
  let tunnel = connect(places, worker, receiver)?
  defer { let _ = tunnel.cancel(signal: "TERM", kill_after: 5s) }
  reach("connected", last)?
  let host = enroll(places, worker, receiver)?
  reach("enrolled", last)?
  install_boxes(places, worker, receiver, host, allow(places, receiver, directory, host)?)?
  work(places, worker)?
  check(receipts(places, worker, "acknowledged")? == 3 and received(places, receiver, host)? == 3, "the receiver holds the 3 operations that were acknowledged")?
  reach("worked", last)?
  let _ = ask(places, worker, "doas rc-service stats stop")?
  reach("stopped", last)?
  retire(places, receiver, host)?
  reach("retired", last)?
  power_off(places, worker)?
  Ok(host)
}

# The receiver is this controller's own, and its machines end with it, so every live host is left from a controller that died.
proc controller(places: Places, base: Path, directory: Path, receiver: Receiver, last: Str) -> Result[Unit, Error] {
  for left in hosts(places, receiver, [])? {
    retire(places, receiver, left.host_id)?
    print --flush f"retired {left.host_id}, which an earlier controller left"
  }
  let _ = life(places, base, receiver, directory, directory / last, last)?
  Ok()
}

proc readable(places: Places, receiver: Receiver, host: Str, count: Int) -> Result[Unit, Error] {
  let _ = one_host(places, receiver, host, ["--retired", "--limit", "500"])?
  check((one_host(places, receiver, host, ["--window", "1h"])?.covered_ms ?? 0) > 0, "what the retired machine did is still readable")?
  check(received(places, receiver, host)? == count, f"its {count} operations are still readable")
}

proc identity(places: Places, base: Path, directory: Path, receiver: Receiver) -> Result[Unit, Error] {
  let first = create(places, base, directory / "first", NAME)?
  defer { let _ = vm.stop(first.running) }
  let before = connect(places, first, receiver)?
  defer { let _ = before.cancel(signal: "TERM", kill_after: 5s) }
  let host = enroll(places, first, receiver)?
  let token = allow(places, receiver, directory, host)?
  install_boxes(places, first, receiver, host, token)?
  work(places, first)?
  let boot = ask(places, first, "cat /proc/sys/kernel/random/boot_id")?
  let last_ms = one_host(places, receiver, host, [])?.last_ms ?? 0
  let _ = ask(places, first, "doas reboot")
  let limit = deadline(120)?
  while (ask(places, first, "cat /proc/sys/kernel/random/boot_id") ?? boot) == boot {
    if time.monotonic()? >= limit { return Err(failed("the worker did not come back from its reboot")) }
    time.sleep(1s)?
  }
  let rebooted = time.now()
  let after = connect(places, first, receiver)?
  defer { let _ = after.cancel(signal: "TERM", kill_after: 5s) }
  while (one_host(places, receiver, host, [])?.last_ms ?? 0) <= rebooted {
    if time.monotonic()? >= limit { return Err(failed("the worker did not report after its reboot")) }
    time.sleep(1s)?
  }
  check(rebooted > last_ms and hosts(places, receiver, [])?.len() == 1, "after a reboot the machine reports under the same host ID")?
  let _ = in_boxes(places, first, SEND)?
  check(received(places, receiver, host)? == 3, "a send after the reboot adds nothing")?

  first.running.handle.cancel(signal: "KILL", kill_after: 1s)?
  let second = create(places, base, directory / "second", NAME)?
  defer { let _ = vm.stop(second.running) }
  let tunnel = connect(places, second, receiver)?
  defer { let _ = tunnel.cancel(signal: "TERM", kill_after: 5s) }
  check(!add_host(places, second, receiver)?, "a new machine does not take over the registration of a dead one with its name")?
  check([found.host_id for found in hosts(places, receiver, [])?] == [host], "the refusal registers nothing")?
  retire(places, receiver, host)?
  let other = enroll(places, second, receiver)?
  check(other != host, "a new machine with the same name gets another host ID")?
  install_boxes(places, second, receiver, other, allow(places, receiver, directory, other)?)?
  work(places, second)?
  check(received(places, receiver, other)? == 3, "the new machine has only its own operations")?
  readable(places, receiver, host, 3)
}

proc failures(places: Places, base: Path, directory: Path, receiver: Receiver) -> Result[Unit, Error] {
  let silent = register(receiver, "silent")?
  check(one_host(places, receiver, silent, [])?.state == "awaiting-first-observation", "a host that never reported awaits its first observation")?
  check((one_host(places, receiver, silent, ["--window", "1h"])?.covered_ms ?? 0) == 0, "and no use is claimed for it")?

  # The first controller also has to retire the silent host, as if the answer to its registration had been lost.
  for step in STEPS + [NEVER] {
    let out = directory / f"{step}.log"
    let words = [places.repo.display(), places.work.display(), places.image.display(), places.iso.display(), places.bundle.display(), "controller", directory.display(), f"{receiver.origin} {receiver.server}", step]
    let ran = run.capture --text --timeout=600s (p"/proc/self/exe".resolve()?) (process.script_path()?) -- @words
    out.write(f"{ran.stdout}{ran.stderr}")?
    if step == NEVER {
      check(ran.status.ok, f"a controller that is not killed finishes: {if ran.status.ok { "exit 0" } else { ran.stderr }}")?
    } else {
      check(!ran.status.ok and f"the controller is killed once the worker is {step}" in ran.stdout, f"a controller dies once the worker is {step}")?
    }
    time.sleep(1s)?
    let left = run.capture --text pgrep -f f"file={directory / step}"
    check(left.stdout == "", "no virtual machine is left")?
  }
  check(hosts(places, receiver, [])?.is_empty(), "the last controller leaves no live host")?
  let ended = hosts(places, receiver, ["--retired"])?
  check(ended.len() == 6 and silent in [found.host_id for found in ended], "each registration was retired once")?
  let counts = [received(places, receiver, found.host_id)? for found in ended if found.host_id != silent]
  check([count for count in counts if count == 3].len() == 4 and (counts |> sum()) == 12, "4 workers got to work, and none of their 12 operations counts twice")?

  let worker = create(places, base, directory / "cut", NAME)?
  defer { let _ = vm.stop(worker.running) }
  let tunnel = connect(places, worker, receiver)?
  defer { let _ = tunnel.cancel(signal: "TERM", kill_after: 5s) }
  let host = enroll(places, worker, receiver)?
  install_boxes(places, worker, receiver, host, allow(places, receiver, directory, host)?)?
  let _ = in_boxes(places, worker, "for i in 1 2 3 4 5; do boxes new life --template native; boxes rm life --discard; done")?
  # The server is stopped while the request is on its way, so it stores the events after the answer can no longer arrive.
  run kill -STOP (receiver.server)
  let _ = in_boxes(places, worker, "boxes receipts send >/dev/null 2>&1 </dev/null & sleep 3")?
  tunnel.cancel(signal: "TERM", kill_after: 5s)?
  run kill -CONT (receiver.server)
  let limit = deadline(30)?
  while received(places, receiver, host)? < 10 and time.monotonic()? < limit { time.sleep(1s)? }
  check(received(places, receiver, host)? == 10 and receipts(places, worker, "pending")? == 10, "the connection breaks after 10 operations are stored and before the worker knows")?
  let again = connect(places, worker, receiver)?
  defer { let _ = again.cancel(signal: "TERM", kill_after: 5s) }
  let _ = in_boxes(places, worker, SEND)?
  check(received(places, receiver, host)? == 10 and receipts(places, worker, "acknowledged")? == 10, "sent again, none of them counts twice")?

  again.cancel(signal: "TERM", kill_after: 5s)?
  let _ = in_boxes(places, worker, "boxes new lost --template native; boxes rm lost --discard; boxes receipts send || true")?
  check(receipts(places, worker, "pending")? == 2, "2 more operations stay on the worker without a connection")?
  worker.running.handle.cancel(signal: "KILL", kill_after: 1s)?
  let answer = operations(places, receiver, ["--host", host])?
  check(inside(answer, ["payload", "totals", "events"])?.require(Int)? == 10 and inside(answer, ["payload", "undelivered"])? == null and inside(answer, ["coverage", "delivery"])?.require(Str)? == "not proven", "what the killed machine did not send is reported as unknown, not as zero")?
  reaches_state(places, receiver, host, "stale", 60)?
  reaches_state(places, receiver, host, "offline", 90)?
  retire(places, receiver, host)?
  readable(places, receiver, host, 10)?

  let refused = create(places, base, directory / "refused", NAME)?
  defer { let _ = vm.stop(refused.running) }
  let link = connect(places, refused, receiver)?
  defer { let _ = link.cancel(signal: "TERM", kill_after: 5s) }
  let revoked = enroll(places, refused, receiver)?
  let _ = post(receiver, "DELETE", f"/{revoked}", "")?
  let at_ms = one_host(places, receiver, revoked, [])?.last_ms
  wait_for(places, refused, "doas grep -q 'credential rejected' /var/log/stats.log", "does not log that its token is refused")?
  let found = one_host(places, receiver, revoked, [])?
  check(found.state == "revoked" and found.last_ms == at_ms, "a revoked token is refused, and the host reads revoked")?
  retire(places, receiver, revoked)?
  check(hosts(places, receiver, [])?.is_empty(), "no live host is left")
}

proc churn(places: Places, base: Path, directory: Path, receiver: Receiver) -> Result[Unit, Error] {
  var workers: List[Worker] = []
  var tunnels: List[ProcessHandle] = []
  defer { for worker in workers { let _ = vm.stop(worker.running) } }
  defer { for tunnel in tunnels { let _ = tunnel.cancel(signal: "TERM", kill_after: 5s) } }
  for name in ["left", "middle", "right"] {
    let worker = create(places, base, directory / name, name)?
    workers += [worker]
    tunnels += [connect(places, worker, receiver)?]
  }
  var together: List[Str] = []
  for worker in workers {
    let host = enroll(places, worker, receiver)?
    install_boxes(places, worker, receiver, host, allow(places, receiver, directory, host)?)?
    together += [host]
  }
  for worker in workers { work(places, worker)? }
  let live = hosts(places, receiver, [])?
  check(live.len() == 3 and [found for found in live if found.state != "reporting"].is_empty(), "3 machines report at once")?
  for host in together {
    check(received(places, receiver, host)? == 3, "each has its own 3 operations")?
    retire(places, receiver, host)?
  }
  for worker in workers { power_off(places, worker)? }

  var real = together
  for number in range(20) {
    let own = directory / f"life-{number}"
    real += [life(places, base, receiver, directory, own, NEVER)?]
    own.remove()?
  }
  check((real |> unique-by .).len() == 23, "20 machines in turn with one name have 20 host IDs")?
  for number in range(300) {
    let host = register(receiver, "synthetic")?
    let _ = post(receiver, "POST", f"/{host}/retire", "{\"reason\": \"synthetic\"}")?
  }
  check(hosts(places, receiver, [])?.is_empty(), "no live host is left")?
  check(hosts(places, receiver, ["--retired", "--limit", "500"])?.len() == 323, "323 retired hosts are listed, 300 of them only registrations")?
  # One list reads the use of at most 50 hosts, so ask by name.
  let history = [found for name in [NAME, "left", "middle", "right"] for found in hosts(places, receiver, ["--window", "1h", "--name", name])?]
  check([host for host in real if [found for found in history if found.host_id == host and (found.covered_ms ?? 0) > 0].len() != 1].is_empty(), "what each of the 23 machines did is still readable")?
  check(inside(operations(places, receiver, [])?, ["payload", "totals", "events"])?.require(Int)? == 69, "the 23 machines have 69 operations, 3 each")
}

proc scenario(places: Places, base: Path, name: Str) -> Result[Unit, Error] {
  print --flush f"== {name}"
  let directory = fp"{(run.text mktemp -d (places.work / "run.XXXXXX")).trim()}"
  errdefer { eprint f"the files and logs of {name} are left in {directory}" }
  let receiver = start_receiver(places, directory)?
  defer { if let handle = receiver.handle { let _ = handle.cancel(signal: "TERM", kill_after: 5s) } }
  match name {
    "identity" => identity(places, base, directory, receiver)?
    "failures" => failures(places, base, directory, receiver)?
    else => churn(places, base, directory, receiver)?
  }
  directory.remove()
}

proc main() -> Result[Unit, Error] {
  let names = ["identity", "failures", "churn"]
  let told = args[5..]
  if args.len() < 5 or !(told.is_empty() or (told.len() == 1 and told[0] in names) or (told.len() == 4 and told[0] == "controller")) {
    return Err(failed("usage: short-lived-hosts.xsh REPOSITORY WORK IMAGE ISO BUNDLE [identity | failures | churn]"))
  }
  let work = Path(args[1])
  work.mkdir(parents: true)?
  let places = Places(repo: Path(args[0]), work:, image: Path(args[2]), iso: Path(args[3]), bundle: Path(args[4]), key: work / "key")
  let base = base_disk(places)?
  if told.len() == 4 {
    let words = told[2].split(" ")
    return controller(places, base, Path(told[1]), Receiver(origin: words[0], server: words[1], handle: null), told[3])
  }
  for name in if told.is_empty() { names } else { told } { scenario(places, base, name)? }
  Ok()
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"short-lived-hosts: {failure.message}"
    exit 1
  }
}
