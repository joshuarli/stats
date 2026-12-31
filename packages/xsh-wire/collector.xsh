##! Reads what a Linux host reports, with the limits and selection rules of the Rust agent.
use batch
use files
use parse
use power
use services

## What a sample covers. A group that is not in `families` is left out, not marked unavailable.
export type Scope = {families: List[Str], virtual_interfaces: Bool, virtual_filesystems: Bool, services: List[services.ServiceCgroup]}
## A sample and the state for the next one.
export type Reading = {sample: batch.Sample, power: power.State}

proc ticks() [fs] -> batch.Cpu? {
  let stat = files.text(p"/proc/stat", 262144)
  if stat == null { null } else { parse.ticks(stat) }
}

proc mem() [fs, env] -> batch.Mem? {
  let meminfo = files.text(p"/proc/meminfo", 65536)
  guard let units = system.execution_units() else { return null }
  if meminfo == null { null } else { parse.mem(meminfo, files.text(p"/proc/vmstat", 65536), units.page_size_bytes) }
}

pure thousandths(load: Float) -> Int { (((load * 65536.0).round() ?? 0) * 1000 + 32768) / 65536 }

proc load() [process] -> batch.Load? {
  guard let now = unix.load_average() else { return null }
  batch.Load(one: thousandths(now.one), five: thousandths(now.five), fifteen: thousandths(now.fifteen))
}

proc disks() [fs] -> List[batch.Disk]? {
  let devices = files.names(p"/sys/block")
  let diskstats = files.text(p"/proc/diskstats", 262144)
  return null when devices == null or diskstats == null
  parse.disks(diskstats, [
    name for name in devices if name.byte_len() <= 32 and rx"\A[A-Za-z0-9._-]+\z".matches(name) and !rx"\A(?:loop|ram|zram|fd)".matches(name)
  ])
}

proc interface(name: Str) [fs] -> batch.Net? {
  var values: List[Int] = []
  for field in ["rx_bytes", "rx_packets", "rx_dropped", "rx_errors", "tx_bytes", "tx_packets", "tx_dropped", "tx_errors"] {
    let count = files.value(fp"/sys/class/net/{name}/statistics/{field}")
    return null when count == null
    values += [count]
  }
  batch.Net(
    id: name, rxBytes: values[0], rxPackets: values[1], rxDrops: values[2], rxErrors: values[3],
    txBytes: values[4], txPackets: values[5], txDrops: values[6], txErrors: values[7],
  )
}

# Interfaces with a device come before virtual ones, each kind in name order.
proc nets(include_virtual: Bool) [fs] -> List[batch.Net]? {
  let all = files.names(p"/sys/class/net")
  return null when all == null
  var physical: List[Str] = []
  var virtual: List[Str] = []
  for name in all |> sort() {
    if name != "lo" and name.byte_len() <= 15 and rx"\A[A-Za-z0-9._:@-]+\z".matches(name) {
      if fp"/sys/class/net/{name}/device".exists() ?? false { physical += [name] } else { virtual += [name] }
    }
  }
  var found: List[batch.Net] = []
  for name in physical + (if include_virtual { virtual } else { [] }) {
    if found.len() < 16 {
      let net = interface(name)
      if net != null { found += [net] }
    }
  }
  found
}

proc pressure(resource: Str) [fs] -> batch.PsiGroup? {
  let content = files.text(fp"/proc/pressure/{resource}", 16384)
  if content == null { null } else { parse.pressure(content) }
}

proc psi() [fs] -> batch.Psi? {
  let found = batch.Psi(cpu: pressure("cpu"), memory: pressure("memory"), io: pressure("io"))
  if found.cpu == null and found.memory == null and found.io == null { null } else { found }
}

proc filesystems(include_virtual: Bool) [fs] -> List[batch.FileSystem]? {
  let content = files.text(p"/proc/self/mounts", 65536)
  return null when content == null
  let mounts = parse.mounts(content, include_virtual)
  var found: List[batch.FileSystem] = []
  for mount in mounts {
    if let Ok(stats) = fs.statvfs(fp"{mount.path}") {
      found += [batch.FileSystem(id: mount.path, type: mount.type, total: stats.blocks * stats.block_size, available: stats.blocks_available * stats.block_size)]
    }
  }
  if found.is_empty() and !mounts.is_empty() { null } else { found }
}

## Takes one sample. Its clock counts time the host was suspended, which the clock of the Rust agent does not.
export proc sample(scope: Scope, before: power.State = power.NONE) [fs, env, process, time, error] -> Result[Reading, Error] {
  let boot_ns = time.boottime()?
  let mono_ms = boot_ns / 1000000
  let families = scope.families
  var unavailable: List[Str] = []

  let cpu_ticks = if "cpu" in families { ticks() } else { null }
  if "cpu" in families and cpu_ticks == null { unavailable += ["cpu"] }
  let memory = if "mem" in families { mem() } else { null }
  if "mem" in families and memory == null { unavailable += ["mem"] }
  let averages = if "load" in families { load() } else { null }
  if "load" in families and averages == null { unavailable += ["load"] }
  let stored = if "disks" in families { disks() } else { null }
  if "disks" in families and stored == null { unavailable += ["disks"] }
  let networks = if "nets" in families { nets(scope.virtual_interfaces) } else { null }
  if "nets" in families and networks == null { unavailable += ["nets"] }
  let stalls = if "psi" in families { psi() } else { null }
  if "psi" in families and stalls == null { unavailable += ["psi"] }
  let mounted = if "filesystems" in families { filesystems(scope.virtual_filesystems) } else { null }
  if "filesystems" in families and mounted == null { unavailable += ["filesystems"] }
  let drawn = if "power" in families { power.measure(before, p"/sys/class/powercap", p"/sys/class/power_supply") } else { power.Reading(power: null, state: before) }
  let wanted = "services" in families and !scope.services.is_empty()
  let measured = if wanted { services.measure(scope.services, p"/sys/fs/cgroup", p"/sys/dev/block") } else { null }
  if wanted and measured == null { unavailable += ["services"] }

  Ok(Reading(power: drawn.state, sample: batch.Sample(
    seq: mono_ms / 1000, atMs: time.now(), monoMs: mono_ms, unavailable:, cpu: cpu_ticks, load: averages, mem: memory,
    # The kernel rounds uptime up to a whole second.
    uptimeMs: if "uptime" in families { (boot_ns + 999999999) / 1000000000 * 1000 } else { null },
    cpuCount: process.affinity()?.len(), disks: stored, nets: networks, psi: stalls, filesystems: mounted,
    block: null, gpu: null, power: drawn.power, services: measured,
  )))
}

## The facts a host announces once, or null when it cannot identify itself.
export proc host(agent: Str) [fs, env] -> batch.SystemInfo? {
  guard let name = system.uname() else { return null }
  let cpuinfo = files.text(p"/proc/cpuinfo", 1048576)
  return null when cpuinfo == null
  let khz = files.value(p"/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq") ?? 0
  let cpu_facts = parse.cpu_info(cpuinfo, if khz < 1000 { null } else { khz / 1000 })
  let hostname = parse.clean(name.nodename, 64)
  let kernel = parse.clean(name.release, 64)
  let arch = parse.clean(name.machine, 16)
  return null when cpu_facts == null or hostname == null or kernel == null or arch == null
  var os: Str? = null
  for path in [p"/etc/os-release", p"/usr/lib/os-release"] {
    let release = files.text(path, 16384)
    if os == null and release != null { os = parse.os_name(release) }
  }
  batch.SystemInfo(agent:, hostname:, os:, kernel:, arch:, cpu: cpu_facts)
}
