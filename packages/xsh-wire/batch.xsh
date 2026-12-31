##! STB2 batch encoder for every metric group.
##!
##! The types have the shape of the sources in fixtures/v2/sources, with each
##! decimal string as an Int: load in thousandths, pressure averages in
##! hundredths. A counter above the signed Int range has no representation here.

const HOST = rx"\Ah_[0-9a-f]{32}\z"
const BOOT = rx"\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z"
const CONTROL = rx"[\x00-\x1f\x7f-\x{9f}]"
const MAX_BODY = 65536
const MAX_SAMPLES = 16
const MAX_ENTRIES = 16

# In the order of their bits.
const GROUPS = ["cpu", "load", "mem", "uptime", "cpuCount", "disks", "nets", "psi", "filesystems", "block", "gpu", "power", "services"]
const FILESYSTEM_TYPES = ["ext2", "ext3", "ext4", "xfs", "btrfs", "f2fs", "vfat", "exfat", "ntfs3", "zfs", "tmpfs", "overlay", "apfs"]

## Cumulative ticks.
export type Cpu = {user: Int, system: Int, idle: Int, iowait: Int?, steal: Int?, total: Int}
## Load averages in thousandths.
export type Load = {one: Int, five: Int, fifteen: Int}
## Bytes; the swap counters come together or not at all.
export type Mem = {total: Int, available: Int, swapTotal: Int, swapFree: Int, swapIn: Int?, swapOut: Int?, pressure: Str?}
## One whole disk, identified by "major:minor".
export type Disk = {
  id: Str, name: Str, reads: Int, readSectors: Int, writes: Int, writeSectors: Int,
  ioMs: Int?, readMs: Int?, writeMs: Int?, weightedIoMs: Int?, inFlight: Int?,
}
## One network interface.
export type Net = {
  id: Str, rxBytes: Int, rxPackets: Int, rxDrops: Int, rxErrors: Int,
  txBytes: Int, txPackets: Int, txDrops: Int?, txErrors: Int,
}
## Pressure stall averages in hundredths and totals in microseconds; the full fields come together.
export type PsiGroup = {some10: Int, some60: Int, some300: Int, total: Int, full10: Int?, full60: Int?, full300: Int?, fullTotal: Int?}
## Pressure of each resource the kernel reports.
export type Psi = {cpu: PsiGroup?, memory: PsiGroup?, io: PsiGroup?}
## One mounted filesystem, in bytes.
export type FileSystem = {id: Str, type: Str, total: Int, available: Int}
## Block request latency histogram.
export type Block = {buckets: List[Int], count: Int, totalUs: Int, minUs: Int, maxUs: Int}
## Cumulative GPU residency.
export type Gpu = {active: Int, total: Int}
## Cumulative energy and summed power readings; each sum comes with its count.
export type Power = {cpuNj: Int?, batteryMwSum: Int?, batteryReadings: Int?, gpuNj: Int?, systemMwSum: Int?, systemReadings: Int?}
## One service's cgroup, or `unavailable`.
export type Service = {
  name: Str, unavailable: Bool?, cpuUsec: Int?, memoryCurrent: Int?, memoryPeak: Int?,
  ioReadBytes: Int?, ioWriteBytes: Int?, ioReads: Int?, ioWrites: Int?,
}
## One sample. A group is absent when it was not asked for, and named in `unavailable` when it could not be read.
export type Sample = {
  seq: Int, atMs: Int, monoMs: Int, unavailable: List[Str]?, cpu: Cpu?, load: Load?, mem: Mem?, uptimeMs: Int?, cpuCount: Int?,
  disks: List[Disk]?, nets: List[Net]?, psi: Psi?, filesystems: List[FileSystem]?, block: Block?, gpu: Gpu?, power: Power?,
  services: List[Service]?,
}
## The processor of a host.
export type CpuInfo = {model: Str?, threads: Int, cores: Int?, sockets: Int?, maxMhz: Int?}
## Facts that do not change while a host runs.
export type SystemInfo = {agent: Str, hostname: Str, os: Str?, kernel: Str, arch: Str, cpu: CpuInfo}
## The samples of one boot of one host.
export type Batch = {hostId: Str, bootId: Str, system: SystemInfo?, samples: List[Sample]}
## An encoded batch and how many of the samples it holds, counted from the first.
export type Frame = {body: Bytes, samples: Int}

type Counters = {shape: Int, values: List[Int]}
type Named = {out: List[Int], seen: List[Str]}
type Seen = {disks: List[Str], nets: List[Str], filesystems: List[Str], services: List[Str]}
type Written = {out: List[Int], seen: Seen}

pure varint(value: Int) -> List[Int] {
  var rest = value
  var out: List[Int] = []
  loop {
    return out + [rest] if rest < 128
    out += [rest % 128 + 128]
    rest = rest / 128
  }
}

pure varints(values: List[Int]) -> List[Int] {
  var out: List[Int] = []
  for value in values { out += varint(value) }
  out
}

pure flag(value: Int?, bit: Int) -> Int { if value == null { 0 } else { bit } }

pure known(values: List[Int?]) -> List[Int] {
  var out: List[Int] = []
  for value in values { if value != null { out += [value] } }
  out
}

pure text(value: Str, max: Int, field: Str) -> Result[List[Int], Error] {
  let data = bytes.from_text(value)
  fail field if data.len() == 0 or data.len() > max
  var out = varint(data.len())
  for i in range(data.len()) { out += [data.byte_at(i) ?? 0] }
  Ok(out)
}

pure system_text(value: Str, max: Int, characters: Int, field: Str) -> Result[List[Int], Error] {
  fail field if value.count_chars() > characters or CONTROL.matches(value)
  text(value, max, field)
}

pure system_record(facts: SystemInfo) -> Result[List[Int], Error] {
  let cpu = facts.cpu
  let model = cpu.model
  let os = facts.os
  var out = [
    (if os == null { 0 } else { 1 }) + (if model == null { 0 } else { 2 }) + flag(cpu.cores, 4) + flag(cpu.sockets, 8) + flag(cpu.maxMhz, 16),
  ]
  out += system_text(facts.agent, 128, 32, "system agent")?
  out += system_text(facts.hostname, 256, 64, "system hostname")?
  if os != null { out += system_text(os, 512, 128, "system os")? }
  out += system_text(facts.kernel, 256, 64, "system kernel")?
  out += system_text(facts.arch, 64, 16, "system arch")?
  fail "system threads" if cpu.threads < 1 or cpu.threads > 4096
  out += varint(cpu.threads)
  if model != null { out += system_text(model, 512, 128, "system cpu model")? }
  let cores = cpu.cores ?? 1
  let sockets = cpu.sockets ?? 1
  let mhz = cpu.maxMhz ?? 1
  fail "system cores" if cores < 1 or cores > 4096
  fail "system sockets" if sockets < 1 or sockets > 256
  fail "system maxMhz" if mhz < 1 or mhz > 100000
  Ok(out + varints(known([cpu.cores, cpu.sockets, cpu.maxMhz])))
}

# The values to subtract, or null when the record must be absolute.
pure base(now: Counters, before: Counters?) -> List[Int]? {
  return null when before == null
  return null when before.shape != now.shape
  for i in range(now.values.len()) { return null when now.values[i] < before.values[i] }
  before.values
}

pure less(values: List[Int], from: List[Int]?) -> List[Int] {
  return values when from == null
  [values[i] - from[i] for i in range(values.len())]
}

pure record(now: Counters, before: Counters?, delta: Int, extra: Int = 0) -> List[Int] {
  let from = base(now, before)
  [now.shape + extra + (if from == null { 0 } else { delta })] + varints(less(now.values, from))
}

pure cpu_counters(cpu: Cpu) -> Counters {
  Counters(shape: flag(cpu.iowait, 1) + flag(cpu.steal, 2), values: known([cpu.user, cpu.system, cpu.idle, cpu.iowait, cpu.steal, cpu.total]))
}

pure disk_counters(disk: Disk) -> Counters {
  Counters(
    shape: flag(disk.ioMs, 1) + flag(disk.readMs, 4) + flag(disk.writeMs, 8) + flag(disk.weightedIoMs, 16),
    values: known([disk.reads, disk.readSectors, disk.writes, disk.writeSectors, disk.ioMs, disk.readMs, disk.writeMs, disk.weightedIoMs]),
  )
}

pure net_counters(net: Net) -> Counters {
  Counters(
    shape: flag(net.txDrops, 1),
    values: known([net.rxBytes, net.rxPackets, net.rxDrops, net.rxErrors, net.txBytes, net.txPackets, net.txErrors, net.txDrops]),
  )
}

pure psi_counters(group: PsiGroup) -> Counters {
  Counters(shape: flag(group.fullTotal, 1), values: known([group.total, group.fullTotal]))
}

pure power_counters(power: Power) -> Counters {
  Counters(
    shape: flag(power.gpuNj, 1) + flag(power.systemReadings, 2) + flag(power.cpuNj, 8) + flag(power.batteryReadings, 16),
    values: known([power.gpuNj, power.systemMwSum, power.systemReadings, power.cpuNj, power.batteryMwSum, power.batteryReadings]),
  )
}

pure service_counters(service: Service) -> Counters {
  Counters(
    shape: flag(service.ioReads, 1),
    values: known([service.cpuUsec, service.ioReadBytes, service.ioWriteBytes, service.ioReads, service.ioWrites]),
  )
}

pure mem_record(mem: Mem, previous: Mem?) -> Result[List[Int], Error] {
  let swapped = Counters(shape: flag(mem.swapIn, 1), values: known([mem.swapIn, mem.swapOut]))
  let before: Counters? = if previous == null { null } else { Counters(shape: flag(previous.swapIn, 1), values: known([previous.swapIn, previous.swapOut])) }
  let from = if mem.swapIn == null { null } else { base(swapped, before) }
  var level: List[Int] = []
  if mem.pressure != null {
    let index = position(["normal", "warn", "critical"], mem.pressure)
    fail "memory pressure" if index == null
    level = [index]
  }
  Ok([swapped.shape + (if level.is_empty() { 0 } else { 2 }) + (if from == null { 0 } else { 4 })]
    + varints([mem.total, mem.available, mem.swapTotal, mem.swapFree]) + varints(less(swapped.values, from)) + level)
}

pure psi_record(group: PsiGroup, before: PsiGroup?) -> List[Int] {
  let now = psi_counters(group)
  let from = base(now, if before == null { null } else { psi_counters(before) })
  let totals = less(now.values, from)
  var out = [now.shape + (if from == null { 0 } else { 2 })] + varints([group.some10, group.some60, group.some300, totals[0]])
  if group.fullTotal != null { out += varints(known([group.full10, group.full60, group.full300])) + varint(totals[1]) }
  out
}

pure service_record(service: Service, before: Service?) -> Result[List[Int], Error] {
  if service.unavailable == true { return Ok([16]) }
  fail "service has no CPU usage" if service.cpuUsec == null
  let now = service_counters(service)
  let from = base(now, if before == null or before.cpuUsec == null { null } else { service_counters(before) })
  let values = less(now.values, from)
  let head = flag(service.memoryCurrent, 1) + flag(service.memoryPeak, 2) + now.shape * 4 + (if from == null { 0 } else { 8 })
  Ok([head] + varint(values[0]) + varints(known([service.memoryCurrent, service.memoryPeak])) + varints(values[1..]))
}

pure position(items: List[Str], wanted: Str) -> Int? {
  for i in range(items.len()) { return i when items[i] == wanted }
  null
}

# A name is written out once in a frame; later uses refer to it by number.
pure reference(seen: List[Str], key: Str, definition: List[Int]) -> Named {
  let index = position(seen, key)
  if index == null { Named(out: [0] + definition, seen: seen + [key]) } else { Named(out: varint(index + 1), seen:) }
}

pure require_entries(ids: List[Str], group: Str) -> Result[Unit, Error] {
  fail group if ids.len() > MAX_ENTRIES
  for i in range(ids.len()) { fail group if ids[i] in ids[..i] }
}

pure disks_record(disks: List[Disk], previous: List[Disk]?, seen: List[Str]) -> Result[Named, Error] {
  require_entries([disk.id for disk in disks], "disks")?
  var names = seen
  var out = varint(disks.len())
  for disk in disks {
    let device = [part.parse_uint()? for part in disk.id.split(":")]
    fail "disk id" if device.len() != 2
    let named = reference(names, f"{disk.id} {disk.name}", varints(device) + text(disk.name, 32, "disk name")?)
    names = named.seen
    var before: Counters? = null
    for other in previous ?? [] { if other.id == disk.id { before = disk_counters(other) } }
    out += named.out + record(disk_counters(disk), before, 2, extra: flag(disk.inFlight, 32)) + varints(known([disk.inFlight]))
  }
  Ok(Named(out:, seen: names))
}

pure nets_record(nets: List[Net], previous: List[Net]?, seen: List[Str]) -> Result[Named, Error] {
  require_entries([net.id for net in nets], "nets")?
  var names = seen
  var out = varint(nets.len())
  for net in nets {
    let named = reference(names, net.id, text(net.id, 15, "interface name")?)
    names = named.seen
    var before: Counters? = null
    for other in previous ?? [] { if other.id == net.id { before = net_counters(other) } }
    out += named.out + record(net_counters(net), before, 2)
  }
  Ok(Named(out:, seen: names))
}

pure filesystems_record(filesystems: List[FileSystem], seen: List[Str]) -> Result[Named, Error] {
  require_entries([filesystem.id for filesystem in filesystems], "filesystems")?
  var names = seen
  var out = varint(filesystems.len())
  for filesystem in filesystems {
    let kind = position(FILESYSTEM_TYPES, filesystem.type)
    fail "filesystem type" if kind == null
    let named = reference(names, f"{filesystem.type} {filesystem.id}", text(filesystem.id, 255, "filesystem path")? + [kind])
    names = named.seen
    out += named.out + varints([filesystem.total, filesystem.available])
  }
  Ok(Named(out:, seen: names))
}

pure services_record(services: List[Service], previous: List[Service]?, seen: List[Str]) -> Result[Named, Error] {
  require_entries([service.name for service in services], "services")?
  var names = seen
  var out = varint(services.len())
  for service in services {
    let named = reference(names, service.name, text(service.name, 32, "service name")?)
    names = named.seen
    var before: Service? = null
    for other in previous ?? [] { if other.name == service.name { before = other } }
    out += named.out + service_record(service, before)?
  }
  Ok(Named(out:, seen: names))
}

pure mask(names: List[Str]) -> Result[Int, Error] {
  fail "unknown group" if names |> any { |name| name not in GROUPS }
  var out = 0
  var bit = 1
  for group in GROUPS {
    if group in names { out += bit }
    bit = bit * 2
  }
  Ok(out)
}

pure sample_record(sample: Sample, previous: Sample?, seen: Seen) -> Result[Written, Error] {
  let {cpu, load, mem, uptimeMs, cpuCount, disks, nets, psi, filesystems, block, gpu, power, services} = sample
  var groups: List[Str] = []
  if cpu != null { groups += ["cpu"] }
  if load != null { groups += ["load"] }
  if mem != null { groups += ["mem"] }
  if uptimeMs != null { groups += ["uptime"] }
  if cpuCount != null { groups += ["cpuCount"] }
  if disks != null { groups += ["disks"] }
  if nets != null { groups += ["nets"] }
  if psi != null { groups += ["psi"] }
  if filesystems != null { groups += ["filesystems"] }
  if block != null { groups += ["block"] }
  if gpu != null { groups += ["gpu"] }
  if power != null { groups += ["power"] }
  if services != null { groups += ["services"] }
  let unavailable = sample.unavailable ?? []
  fail "a group is both present and unavailable" if unavailable |> any { |name| name in groups }
  var out = varints([sample.seq, sample.atMs, sample.monoMs, mask(groups)?, mask(unavailable)?])
  var names = seen

  if cpu != null {
    let before = if previous == null or previous.cpu == null { null } else { cpu_counters(previous.cpu) }
    out += record(cpu_counters(cpu), before, 4)
  }
  if load != null { out += varints([load.one, load.five, load.fifteen]) }
  if mem != null { out += mem_record(mem, if previous == null { null } else { previous.mem })? }
  if uptimeMs != null {
    let before = if previous == null or previous.uptimeMs == null { null } else { Counters(shape: 0, values: [previous.uptimeMs]) }
    out += record(Counters(shape: 0, values: [uptimeMs]), before, 1)
  }
  if cpuCount != null { out += varint(cpuCount) }
  if disks != null {
    let written = disks_record(disks, if previous == null { null } else { previous.disks }, names.disks)?
    out += written.out
    names = {...names, disks: written.seen}
  }
  if nets != null {
    let written = nets_record(nets, if previous == null { null } else { previous.nets }, names.nets)?
    out += written.out
    names = {...names, nets: written.seen}
  }
  if psi != null {
    let now = [psi.cpu, psi.memory, psi.io]
    let before: List[PsiGroup?] = if previous == null or previous.psi == null { [null, null, null] } else { [previous.psi.cpu, previous.psi.memory, previous.psi.io] }
    var resources = 0
    var records: List[Int] = []
    for i in range(3) {
      let group = now[i]
      if group != null {
        resources += [1, 2, 4][i]
        records += psi_record(group, before[i])
      }
    }
    fail "psi has no resource" if resources == 0
    out += [resources] + records
  }
  if filesystems != null {
    let written = filesystems_record(filesystems, names.filesystems)?
    out += written.out
    names = {...names, filesystems: written.seen}
  }
  if block != null {
    fail "block buckets" if block.buckets.len() != 16
    out += varints(block.buckets) + varints([block.count, block.totalUs, block.minUs, block.maxUs])
  }
  if gpu != null {
    let before = if previous == null or previous.gpu == null { null } else { Counters(shape: 0, values: [previous.gpu.active, previous.gpu.total]) }
    out += record(Counters(shape: 0, values: [gpu.active, gpu.total]), before, 1)
  }
  if power != null {
    let now = power_counters(power)
    fail "power has no reading" if now.shape == 0
    out += record(now, if previous == null or previous.power == null { null } else { power_counters(previous.power) }, 4)
  }
  if services != null {
    let written = services_record(services, if previous == null { null } else { previous.services }, names.services)?
    out += written.out
    names = {...names, services: written.seen}
  }
  Ok(Written(out:, seen: names))
}

pure hex_ints(digits: Str) -> List[Int] {
  let values = [if c <= 57 { c - 48 } else { c - 87 } for c in [digits.byte_at(i) ?? 0 for i in range(digits.byte_len())]]
  [values[i * 2] * 16 + values[i * 2 + 1] for i in range(values.len() / 2)]
}

## Encodes the samples that fit in `cap` bytes, at most 16. A bad or oversized first sample fails;
## a later one ends the frame before it, so the caller sends it at the head of the next frame.
export pure encode(batch: Batch, delta: Bool = true, cap: Int = MAX_BODY) -> Result[Frame, Error] {
  fail "host id" unless HOST.matches(batch.hostId)
  fail "boot id" unless BOOT.matches(batch.bootId)
  fail "empty batch" if batch.samples.is_empty()
  let facts = batch.system
  let record = if facts == null { [] } else { system_record(facts)? }
  var out: List[Int] = []
  var seen = Seen(disks: [], nets: [], filesystems: [], services: [])
  var count = 0
  let room = cap - 39 - record.len()
  for sample in batch.samples |> take(MAX_SAMPLES) {
    let previous = if delta and count > 0 { batch.samples[count - 1] } else { null }
    let written = sample_record(sample, previous, seen)
    if count == 0 {
      let first = written?
      fail f"one sample needs a {39 + record.len() + first.out.len()} byte frame, over the {cap} byte cap" if first.out.len() > room
    }
    guard let next = written else { break }
    if out.len() + next.out.len() > room { break }
    out += next.out
    seen = next.seen
    count += 1
  }
  let head = [83, 84, 66, 50, 2, if facts == null { 0 } else { 1 }]
  let body = bytes.from_ints(head + hex_ints(batch.hostId[2..]) + hex_ints(batch.bootId.replace("-", with: "")) + [count] + record + out)?
  Ok(Frame(body:, samples: count))
}
