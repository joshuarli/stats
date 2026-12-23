##! Take short-lived hosts through their life in local virtual machines, against a receiver of their own: create, enroll,
##! observe, run a job, retire. usr's host/alpine/vm/module.sh runs this, with usr's `guest` and Buildlib's `vm` on the
##! module path. bench/README.md has the command. Nothing here reaches production or the internet.
##! Usage: short-lived-hosts.xsh REPOSITORY WORK IMAGE ISO BUNDLE

use vmlib.vm
use guest
use vm_qemu

error LifeError = Failed(message: Str)

type Places = {repo: Path, work: Path, image: Path, iso: Path, bundle: Path, key: Path}
type Receiver = {origin: Str, handle: ProcessHandle}
type Worker = {name: Str, directory: Path, port: Int, running: vm.Guest}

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
  let handle = spawn process.command_argv(process.which("node")?, ["node", "--experimental-strip-types", (places.repo / "bench/local-receiver.ts").display(), data.display()], stdout: answer, stderr: directory / "receiver.err")?
  errdefer { let _ = handle.cancel(signal: "TERM", kill_after: 5s) }
  let limit = deadline(40)?
  while time.monotonic()? < limit {
    if answer.exists()? and "\n" in answer.read_text()? { return Ok(Receiver(origin: answer.read_text()?.trim(), handle:)) }
    time.sleep(100ms)?
  }
  Err(failed(f"the receiver did not start: {(directory / "receiver.err").read_text()?}"))
}

# Only the port for SSH leads into the guest, and nothing leads out.
proc create(places: Places, base: Path, directory: Path, name: Str, port: Int) -> Result[Worker, Error] {
  let own = directory / name
  own.mkdir()?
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
  let entry = places.repo / "cloudflare/src/cli/statsctl.ts"
  let out = run.capture --text --timeout=60s node --experimental-strip-types $entry @words --origin (receiver.origin) --json
  if !out.status.ok { return Err(failed(f"statsctl {words.join(" ")}: {out.stdout}{out.stderr}")) }
  json.decode(out.stdout)
}

type Host = {host_id: Str, state: Str?, profile: Str?, covered_ms: Int?}

proc hosts(places: Places, receiver: Receiver, words: List[Str]) -> Result[List[Host], Error] {
  let answer = statsctl(places, receiver, ["hosts"] + words)?
  Ok([Host(
    host_id: inside(found, ["hostId"])?.require(Str)?, state: inside(found, ["state"])?.require(Str?)?, profile: inside(found, ["profile", "name"])?.require(Str?)?,
    covered_ms: inside(found, ["use", "coveredMs"])?.require(Int?)?,
  ) for found in inside(answer, ["payload", "hosts"])?.require(List[Any])?])
}

# add-host.sh asks the receiver without credentials, as it does through the tailnet in production.
proc enroll(places: Places, worker: Worker, receiver: Receiver) -> Result[Str, Error] {
  let options = ssh_options(places, worker).join(" ")
  env ({STATS_URL: receiver.origin, SSH_OPTS: options}) {
    run --timeout=180s sh (places.repo / "deploy/add-host.sh") (worker.name) f"{USER}@127.0.0.1" ephemeral
  }?
  let found = hosts(places, receiver, ["--name", worker.name])?
  check(found.len() == 1 and found[0].state == "reporting" and found[0].profile == "ephemeral", f"{worker.name} is enrolled as ephemeral and reports")?
  Ok(found[0].host_id)
}

# The number of finished operations of one host that the receiver holds.
proc received(places: Places, receiver: Receiver, host: Str) -> Result[Int, Error] {
  let answer = statsctl(places, receiver, ["observe", "application", "--service", SERVICE, "--by", "operation", "--host", host, "--window", "1h"])?
  inside(answer, ["payload", "totals", "events"])?.require(Int)
}

type Count = {state: Str, answer: Str, receipts: Int}
type Counts = {configured: Bool, problem: Str, receipts: List[Count], schema: Int}

proc work(places: Places, worker: Worker, receiver: Receiver, host: Str) -> Result[Int, Error] {
  let credential = worker.directory / "service.json"
  let _ = statsctl(places, receiver, ["service", "create", "--name", SERVICE, "--lifecycle", "finite", "--host", host, "--credential-file", credential.display()])?
  let settings = worker.directory / "stats.json"
  settings.write(json.encode({endpoint: receiver.origin, service: SERVICE, host: host, token: inside(json.read(credential)?, ["ingestToken"])?.require(Str)?})?)?
  settings.chmod(0o600)?
  upload(places, worker, places.bundle, "boxes.tar")?
  let _ = ask(places, worker, f"doas rm -r /opt/boxes && doas tar -x -f boxes.tar -C / && mkdir {DATA} && touch {DATA}/.boxes-data")?
  upload(places, worker, settings, f"{DATA}/stats.json")?
  let _ = ask(places, worker, f"set -eu; export BOXES_DATA={DATA}; boxes new life --template native; boxes exec life --detach -- sh -c 'echo done'; boxes jobs wait life 1; boxes rm life --discard; until boxes receipts send && ! boxes receipts ls | grep -q pending; do sleep 1; done")?
  let counts = json.decode(ask(places, worker, f"BOXES_DATA={DATA} boxes receipts ls --json")?)?.require(Counts)?
  check(counts.problem == "" and counts.receipts.len() == 1 and counts.receipts[0].state == "acknowledged", f"{worker.name} has every receipt acknowledged")?
  Ok(counts.receipts[0].receipts)
}

proc retire(places: Places, worker: Worker, receiver: Receiver, host: Str) -> Result[Unit, Error] {
  let _ = ask(places, worker, "doas rc-service stats stop")?
  let _ = statsctl(places, receiver, ["host", "retire", "--host", host, "--reason", "worker-destroyed"])?
  let _ = ask(places, worker, "doas poweroff")
  let status = vm.wait_exit(worker.running, deadline(90)?)?
  if !status.ok { return Err(failed(f"QEMU failed while {worker.name} powered off")) }
  vm.stop(worker.running)
}

proc one_life(places: Places, base: Path, directory: Path) -> Result[Unit, Error] {
  let receiver = start_receiver(places, directory)?
  defer { let _ = receiver.handle.cancel(signal: "TERM", kill_after: 5s) }
  let worker = create(places, base, directory, "worker", 20000 + time.monotonic()? / 1000 % 40000)?
  defer { let _ = vm.stop(worker.running) }
  let tunnel = connect(places, worker, receiver)?
  defer { let _ = tunnel.cancel(signal: "TERM", kill_after: 5s) }
  let host = enroll(places, worker, receiver)?
  let sent = work(places, worker, receiver, host)?
  check(sent > 0 and received(places, receiver, host)? == sent, f"the receiver holds the {sent} operations that were acknowledged")?
  let _ = ask(places, worker, f"BOXES_DATA={DATA} boxes receipts send")?
  check(received(places, receiver, host)? == sent, "another send adds nothing")?
  retire(places, worker, receiver, host)?
  check(hosts(places, receiver, [])?.is_empty(), "no live host is left")?
  let gone = hosts(places, receiver, ["--retired", "--name", "worker"])?
  check(gone.len() == 1 and gone[0].host_id == host, "the worker is listed as retired")?
  let history = hosts(places, receiver, ["--window", "1h"])?
  check(history.len() == 1 and history[0].host_id == host and (history[0].covered_ms ?? 0) > 0, "what the retired machine did is still readable")?
  check(received(places, receiver, host)? == sent, "its operations are still readable")
}

proc main() -> Result[Unit, Error] {
  if args.len() != 5 { return Err(failed("usage: short-lived-hosts.xsh REPOSITORY WORK IMAGE ISO BUNDLE")) }
  let work = Path(args[1])
  work.mkdir(parents: true)?
  let places = Places(repo: Path(args[0]), work:, image: Path(args[2]), iso: Path(args[3]), bundle: Path(args[4]), key: work / "key")
  let base = base_disk(places)?
  let directory = fp"{(run.text mktemp -d (work / "run.XXXXXX")).trim()}"
  errdefer { eprint f"the files and logs are left in {directory}" }
  one_life(places, base, directory)?
  directory.remove()
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"short-lived-hosts: {failure.message}"
    exit 1
  }
}
