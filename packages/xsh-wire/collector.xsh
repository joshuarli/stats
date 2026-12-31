##! Reads what a Linux host reports, with the limits and selection rules of the Rust agent.
use batch
use parse

## A configured service and its cgroup below /sys/fs/cgroup.
export type ServiceCgroup = {name: Str, cgroup: Str}
## What a sample covers. A group that is not in `families` is left out, not marked unavailable.
export type Scope = {families: List[Str], virtual_interfaces: Bool, virtual_filesystems: Bool, services: List[ServiceCgroup]}
## Energy counter of one processor package, in microjoules.
export type Package = {name: Str, energy: Int, range: Int}
## What the power group carries from one sample to the next.
export type PowerState = {packages: List[Package], cpu_nj: Int, batteries: List[Str], milliwatts: Int, readings: Int}
## A sample and the state for the next one.
export type Reading = {sample: batch.Sample, power: PowerState}

type Discharge = {batteries: List[Str], milliwatts: Int}
type PowerReading = {power: batch.Power?, state: PowerState}

## The state before the first sample.
export const NO_POWER = PowerState(packages: [], cpu_nj: 0, batteries: [], milliwatts: 0, readings: 0)

proc text(path: Path, limit: Int) [fs] -> Str? {
  guard let content = path.read_text() else { return null }
  if content.byte_len() > limit { null } else { content }
}

proc value(path: Path) [fs] -> Int? {
  let content = text(path, 64)
  if content == null { null } else { parse.counter(content.trim()) }
}

proc names(directory: Path) [fs] -> List[Str]? {
  guard let found = try { [entry.name for entry in fs.children(directory)?] } else { return null }
  found
}

proc ticks() [fs] -> batch.Cpu? {
  let stat = text(p"/proc/stat", 262144)
  if stat == null { null } else { parse.ticks(stat) }
}

proc mem() [fs, env] -> batch.Mem? {
  let meminfo = text(p"/proc/meminfo", 65536)
  guard let units = system.execution_units() else { return null }
  if meminfo == null { null } else { parse.mem(meminfo, text(p"/proc/vmstat", 65536), units.page_size_bytes) }
}

pure thousandths(load: Float) -> Int { (((load * 65536.0).round() ?? 0) * 1000 + 32768) / 65536 }

proc load() [process] -> batch.Load? {
  guard let now = unix.load_average() else { return null }
  batch.Load(one: thousandths(now.one), five: thousandths(now.five), fifteen: thousandths(now.fifteen))
}

proc disks() [fs] -> List[batch.Disk]? {
  let devices = names(p"/sys/block")
  let diskstats = text(p"/proc/diskstats", 262144)
  return null when devices == null or diskstats == null
  parse.disks(diskstats, [
    name for name in devices if name.byte_len() <= 32 and rx"\A[A-Za-z0-9._-]+\z".matches(name) and !rx"\A(?:loop|ram|zram|fd)".matches(name)
  ])
}

proc interface(name: Str) [fs] -> batch.Net? {
  var values: List[Int] = []
  for field in ["rx_bytes", "rx_packets", "rx_dropped", "rx_errors", "tx_bytes", "tx_packets", "tx_dropped", "tx_errors"] {
    let count = value(fp"/sys/class/net/{name}/statistics/{field}")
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
  let all = names(p"/sys/class/net")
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
  let content = text(fp"/proc/pressure/{resource}", 16384)
  if content == null { null } else { parse.pressure(content) }
}

proc psi() [fs] -> batch.Psi? {
  let found = batch.Psi(cpu: pressure("cpu"), memory: pressure("memory"), io: pressure("io"))
  if found.cpu == null and found.memory == null and found.io == null { null } else { found }
}

proc filesystems(include_virtual: Bool) [fs] -> List[batch.FileSystem]? {
  let content = text(p"/proc/self/mounts", 65536)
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

proc packages(root: Path) [fs] -> List[Package] {
  var found: List[Package] = []
  var labels: List[Str] = []
  for zone in names(root) ?? [] {
    if zone.split(":").len() == 2 {
      let label = text(fp"{root}/{zone}/name", 64)
      return [] when label == null
      if label.starts_with("package-") {
        let energy = value(fp"{root}/{zone}/energy_uj")
        let range = value(fp"{root}/{zone}/max_energy_range_uj")
        return [] when label in labels or energy == null or range == null
        return [] when range == 0 or energy >= range
        labels += [label]
        found += [Package(name: zone, energy:, range:)]
      }
    }
  }
  found |> sort-by .name
}

proc discharge(root: Path) [fs] -> Discharge? {
  var milliwatts = 0
  var batteries: List[Str] = []
  for supply in names(root) ?? [] {
    let kind = text(fp"{root}/{supply}/type", 64)
    return null when kind == null
    if kind.trim() == "Battery" {
      let status = text(fp"{root}/{supply}/status", 64)
      return null when status == null
      if status.trim() == "Discharging" {
        let power = value(fp"{root}/{supply}/power_now")
        let current = value(fp"{root}/{supply}/current_now")
        let voltage = value(fp"{root}/{supply}/voltage_now")
        if power != null {
          milliwatts += power / 1000
        } else {
          return null when current == null or voltage == null or (fp"{root}/{supply}/power_now".exists() ?? true)
          milliwatts += current / 1000 * voltage / 1000000
        }
        batteries += [supply]
      }
    }
  }
  if batteries.is_empty() { null } else { Discharge(batteries: batteries |> sort(), milliwatts:) }
}

# Energy since the first reading. A counter that wraps or a changed set of packages starts again.
pure energy(state: PowerState, now: List[Package]) -> Int? {
  return null when now.is_empty()
  return 0 when state.packages.is_empty()
  return null when now.len() != state.packages.len()
  var total = state.cpu_nj
  for i in range(now.len()) {
    let before = state.packages[i]
    return null when now[i].name != before.name or now[i].range != before.range or now[i].energy < before.energy
    total += (now[i].energy - before.energy) * 1000
  }
  total
}

proc power(state: PowerState, powercap: Path, supplies: Path) [fs] -> PowerReading {
  let now = packages(powercap)
  let cpu_nj = energy(state, now)
  let drawn = discharge(supplies)
  let same = drawn != null and drawn.batteries == state.batteries
  let readings = if drawn == null { 0 } else if same { state.readings + 1 } else { 1 }
  let milliwatts = (if drawn == null { 0 } else { drawn.milliwatts }) + (if same { state.milliwatts } else { 0 })
  let next = PowerState(packages: now, cpu_nj: cpu_nj ?? 0, batteries: if drawn == null { [] } else { drawn.batteries }, milliwatts:, readings:)
  if cpu_nj == null and readings < 2 { return PowerReading(power: null, state: next) }
  let summed = readings > 1
  PowerReading(state: next, power: batch.Power(
    cpuNj: cpu_nj, batteryMwSum: if summed { milliwatts } else { null }, batteryReadings: if summed { readings } else { null },
    gpuNj: null, systemMwSum: null, systemReadings: null,
  ))
}

# A device stacked on another repeats its transfers, so every holder is left out.
proc holders(devices: List[parse.DeviceIo], root: Path) [fs] -> List[Str]? {
  var excluded: List[Str] = []
  for device in devices {
    var pending = [device.id]
    var visited: List[Str] = []
    while !pending.is_empty() {
      let current = pending[0]
      pending = pending[1..]
      if current not in visited {
        visited += [current]
        let stacked = names(fp"{root}/{current}/holders")
        return null when stacked == null or visited.len() > 256
        for holder in stacked {
          let content = text(fp"{root}/{current}/holders/{holder}/dev", 64)
          return null when content == null
          let id = parse.device_id(content.trim())
          return null when id == null or id == device.id
          excluded += [id]
          pending += [id]
        }
      }
    }
  }
  excluded
}

proc service(entry: ServiceCgroup, cgroups: Path, block_devices: Path) [fs] -> batch.Service {
  let absent = batch.Service(
    name: entry.name, unavailable: true, cpuUsec: null, memoryCurrent: null, memoryPeak: null,
    ioReadBytes: null, ioWriteBytes: null, ioReads: null, ioWrites: null,
  )
  let directory = fp"{cgroups}/{entry.cgroup}"
  let cpu_stat = text(fp"{directory}/cpu.stat", 4096)
  let usage = if cpu_stat == null { null } else { parse.cpu_usage(cpu_stat) }
  return absent when usage == null
  let current = value(fp"{directory}/memory.current")
  let io_stat = text(fp"{directory}/io.stat", 65536)
  let devices = if io_stat == null { null } else { parse.device_io(io_stat) }
  let excluded = if devices == null { null } else { holders(devices, block_devices) }
  let io = if devices == null or excluded == null { null } else { parse.total_io(devices, excluded) }
  batch.Service(
    name: entry.name, unavailable: null, cpuUsec: usage,
    memoryCurrent: current, memoryPeak: if current == null { null } else { value(fp"{directory}/memory.peak") },
    ioReadBytes: io?.read_bytes, ioWriteBytes: io?.write_bytes, ioReads: io?.reads, ioWrites: io?.writes,
  )
}

proc services(entries: List[ServiceCgroup], cgroups: Path, block_devices: Path) [fs] -> List[batch.Service]? {
  return null when text(fp"{cgroups}/cgroup.controllers", 256) == null
  [service(entry, cgroups, block_devices) for entry in entries]
}

## Takes one sample. Its clock counts time the host was suspended, which the clock of the Rust agent does not.
export proc sample(scope: Scope, before: PowerState = NO_POWER) [fs, env, process, time, error] -> Result[Reading, Error] {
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
  let drawn = if "power" in families { power(before, p"/sys/class/powercap", p"/sys/class/power_supply") } else { PowerReading(power: null, state: before) }
  let wanted = "services" in families and !scope.services.is_empty()
  let measured = if wanted { services(scope.services, p"/sys/fs/cgroup", p"/sys/dev/block") } else { null }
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
  let cpuinfo = text(p"/proc/cpuinfo", 1048576)
  return null when cpuinfo == null
  let khz = value(p"/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq") ?? 0
  let cpu_facts = parse.cpu_info(cpuinfo, if khz < 1000 { null } else { khz / 1000 })
  let hostname = parse.clean(name.nodename, 64)
  let kernel = parse.clean(name.release, 64)
  let arch = parse.clean(name.machine, 16)
  return null when cpu_facts == null or hostname == null or kernel == null or arch == null
  var os: Str? = null
  for path in [p"/etc/os-release", p"/usr/lib/os-release"] {
    let release = text(path, 16384)
    if os == null and release != null { os = parse.os_name(release) }
  }
  batch.SystemInfo(agent:, hostname:, os:, kernel:, arch:, cpu: cpu_facts)
}
