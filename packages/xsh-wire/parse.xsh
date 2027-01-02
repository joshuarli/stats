##! Parsers for the procfs, sysfs and cgroup text that one Linux sample reads.
##!
##! They accept and refuse the same input as the Rust agent. A result is null
##! when its group cannot be reported.
use batch

const DECIMAL = rx"\A(?:0|[1-9][0-9]*)\z"
const CONTROL = rx"[\x00-\x1f\x7f-\x{9f}]"
const AVERAGES = rx"\A(some|full) avg10=([0-9]{1,3})\.([0-9]{2}) avg60=([0-9]{1,3})\.([0-9]{2}) avg300=([0-9]{1,3})\.([0-9]{2}) total=([0-9]+)\z"
const DEVICE = rx"\A(?:0|[1-9][0-9]{0,9}):(?:0|[1-9][0-9]{0,9})\z"
const QUOTES = rx"\A[\x22']+|[\x22']+\z"
const STORED = ["ext2", "ext3", "ext4", "xfs", "btrfs", "f2fs", "vfat", "exfat", "ntfs3", "zfs", "apfs"]
const VIRTUAL = ["tmpfs", "overlay"]

## A mounted filesystem that a sample reports.
export type Mount = {path: Str, type: Str}
## The transfers of one device in io.stat.
export type DeviceIo = {id: Str, read_bytes: Int, write_bytes: Int, reads: Int, writes: Int}

## Reads a canonical decimal. Fewer than the 19 digits of Int leave room to add or scale the result.
export pure counter(text: Str, digits: Int = 19) -> Int? {
  return null unless text.byte_len() <= digits and DECIMAL.matches(text)
  let value = text.parse_uint() ?? -1
  if value < 0 { null } else { value }
}

## Collapses blanks, drops control characters and keeps at most `limit` characters.
export pure clean(text: Str, limit: Int) -> Str? {
  let printable = CONTROL.replace(text.fields().join(" "), with: "")[..limit]
  if printable == "" { null } else { printable }
}

pure after(line: Str, separator: Str) -> Str { line.split(separator)[1..].join(separator) }

## Aggregate ticks from /proc/stat. Guest time is already part of user and nice.
export pure ticks(stat: Str) -> batch.Cpu? {
  for line in stat.lines() {
    if line.starts_with("cpu ") {
      let fields = line.fields()[1..]
      return null when fields.len() < 4
      var spent: List[Int] = []
      for i in range(8) {
        let tick = if i < fields.len() { counter(fields[i], digits: 18) } else { 0 }
        return null when tick == null
        spent += [tick]
      }
      return batch.Cpu(
        user: spent[0] + spent[1], system: spent[2] + spent[5] + spent[6], idle: spent[3],
        iowait: spent[4], steal: spent[7], total: spent |> sum(),
      )
    }
  }
  null
}

pure amount(text: Str, separator: Str, key: Str, digits: Int) -> Int? {
  var found: Int? = null
  for line in text.lines() {
    if line.starts_with(key + separator) {
      let words = after(line, separator).fields()
      if !words.is_empty() { found = counter(words[0], digits:) }
    }
  }
  found
}

## Memory from /proc/meminfo, and swap traffic from /proc/vmstat where it can be read.
export pure mem(meminfo: Str, vmstat: Str?, page_size: Int) -> batch.Mem? {
  let total = amount(meminfo, ":", "MemTotal", 15)
  let available = amount(meminfo, ":", "MemAvailable", 15)
  let swap_total = amount(meminfo, ":", "SwapTotal", 15)
  let swap_free = amount(meminfo, ":", "SwapFree", 15)
  return null when total == null or available == null or swap_total == null or swap_free == null
  let pages_in = if vmstat == null { null } else { amount(vmstat, " ", "pswpin", 13) }
  let pages_out = if vmstat == null { null } else { amount(vmstat, " ", "pswpout", 13) }
  let counted = pages_in != null and pages_out != null
  batch.Mem(
    total: total * 1024, available: available * 1024, swapTotal: swap_total * 1024, swapFree: swap_free * 1024,
    swapIn: if counted { (pages_in ?? 0) * page_size } else { null },
    swapOut: if counted { (pages_out ?? 0) * page_size } else { null },
    pressure: null,
  )
}

pure disk(fields: List[Str]) -> batch.Disk? {
  let major = counter(fields[0], digits: 4)
  let minor = counter(fields[1], digits: 7)
  return null when major == null or minor == null
  return null when major > 4095 or minor > 1048575
  var values: List[Int] = []
  for i in [3, 5, 6, 7, 9, 10, 11, 12] {
    let value = counter(fields[i])
    return null when value == null
    values += [value]
  }
  let weighted = if fields.len() > 13 { counter(fields[13]) } else { null }
  return null when weighted == null and fields.len() > 13
  batch.Disk(
    id: f"{major}:{minor}", name: fields[2], reads: values[0], readSectors: values[1], readMs: values[2],
    writes: values[3], writeSectors: values[4], writeMs: values[5], inFlight: values[6], ioMs: values[7], weightedIoMs: weighted,
  )
}

## The disks of /proc/diskstats that are named in `whole`, at most 16 in the order of their ids.
export pure disks(diskstats: Str, whole: List[Str]) -> List[batch.Disk] {
  var found: Map[batch.Disk] = {}
  for line in diskstats.lines() {
    let fields = line.fields()
    if fields.len() >= 13 and fields[2] in whole {
      let entry = disk(fields)
      if entry != null { found[entry.id] = entry }
    }
  }
  found.values() |> sort-by .id |> take(16)
}

## One file of /proc/pressure.
export pure pressure(text: Str) -> batch.PsiGroup? {
  var lines: Map[List[Int]] = {}
  for line in text.lines() {
    let found = AVERAGES.captures(line)
    return null when found.is_empty()
    let part = [value.parse_uint() ?? 0 for value in found[2..8]]
    let total = counter(found[8])
    return null when total == null
    lines[found[1]] = [part[0] * 100 + part[1], part[2] * 100 + part[3], part[4] * 100 + part[5], total]
  }
  let some = lines.get("some") ?? []
  return null when some.is_empty()
  let group = batch.PsiGroup(some10: some[0], some60: some[1], some300: some[2], total: some[3], full10: null, full60: null, full300: null, fullTotal: null)
  let full = lines.get("full") ?? []
  if full.is_empty() { group } else { {...group, full10: full[0], full60: full[1], full300: full[2], fullTotal: full[3]} }
}

# The kernel escapes exactly these characters in a mount path.
pure unescape(path: Str) -> Str {
  path.replace("\\040", with: " ").replace("\\011", with: "\t").replace("\\012", with: "\n").replace("\\043", with: "#").replace("\\134", with: "\\")
}

## The filesystems of /proc/self/mounts in path order, one for each block device, at most 16.
export pure mounts(text: Str, include_virtual: Bool) -> List[Mount] {
  let kinds = if include_virtual { STORED + VIRTUAL } else { STORED }
  var by_path: Map[List[Str]] = {}
  for line in text.lines() {
    let fields = line.fields()
    if fields.len() >= 3 and fields[2] in kinds {
      let path = unescape(fields[1])
      if path.starts_with("/") and path.byte_len() <= 255 { by_path[path] = [fields[0], fields[2]] }
    }
  }
  var devices: List[Str] = []
  var found: List[Mount] = []
  for {key, value} in by_path {
    if found.len() < 16 and value[0] not in devices {
      if value[0].starts_with("/") { devices += [value[0]] }
      found += [Mount(path: key, type: value[1])]
    }
  }
  found
}

## The name of the distribution in an os-release file.
export pure os_name(release: Str) -> Str? {
  for key in ["PRETTY_NAME=", "NAME="] {
    for line in release.lines() {
      if line.starts_with(key) {
        let name = clean(QUOTES.replace(line[key.byte_len()..].trim(), with: ""), 128)
        return name when name != null
      }
    }
  }
  null
}

## The processor in /proc/cpuinfo.
export pure cpu_info(cpuinfo: Str, max_mhz: Int?) -> batch.CpuInfo? {
  var threads = 0
  var model: Str? = null
  var sockets: Map[Bool] = {}
  var cores: Map[Bool] = {}
  for thread in cpuinfo.split("\n\n") {
    var socket: Str? = null
    var core: Str? = null
    for line in thread.lines() {
      let key = line.split(":")[0].trim()
      let value = after(line, ":").trim()
      if key == "processor" { threads += 1 }
      if key == "physical id" { socket = value }
      if key == "core id" { core = value }
      if key in ["model name", "Model", "Hardware"] and model == null { model = clean(value, 128) }
    }
    if socket != null {
      sockets[socket] = true
      if core != null { cores[f"{socket} {core}"] = true }
    }
  }
  return null when threads == 0
  let core_count = cores.len()
  let socket_count = sockets.len()
  batch.CpuInfo(model:, threads:, cores: if core_count == 0 { null } else { core_count }, sockets: if socket_count == 0 { null } else { socket_count }, maxMhz: max_mhz)
}

## The CPU time of a cgroup in microseconds.
export pure cpu_usage(cpu_stat: Str) -> Int? {
  for line in cpu_stat.lines() { return counter(after(line, " ").trim()) when line.starts_with("usage_usec ") }
  null
}

## Accepts a canonical "major:minor".
export pure device_id(text: Str) -> Str? { if DEVICE.matches(text) { text } else { null } }

## The devices of a cgroup's io.stat; null when any line is unusable.
export pure device_io(io_stat: Str) -> List[DeviceIo]? {
  var devices: List[DeviceIo] = []
  for line in io_stat.lines() {
    let fields = line.fields()
    if !fields.is_empty() {
      var values: Map[Int] = {}
      for field in fields[1..] {
        let key = field.split("=")[0]
        if key in ["rbytes", "wbytes", "rios", "wios"] {
          let value = counter(after(field, "="), digits: 16)
          return null when value == null or key in values
          values[key] = value
        }
      }
      let known = devices |> any { |device| device.id == fields[0] }
      return null when device_id(fields[0]) == null or known or values.len() != 4 or devices.len() == 256
      devices += [DeviceIo(id: fields[0], read_bytes: values["rbytes"], write_bytes: values["wbytes"], reads: values["rios"], writes: values["wios"])]
    }
  }
  devices
}

## Adds up the devices that are not in `excluded`.
export pure total_io(devices: List[DeviceIo], excluded: List[Str]) -> DeviceIo {
  var total = DeviceIo(id: "", read_bytes: 0, write_bytes: 0, reads: 0, writes: 0)
  for device in devices {
    if device.id not in excluded {
      total = DeviceIo(
        id: "", read_bytes: total.read_bytes + device.read_bytes, write_bytes: total.write_bytes + device.write_bytes,
        reads: total.reads + device.reads, writes: total.writes + device.writes,
      )
    }
  }
  total
}

## The cgroup below /sys/fs/cgroup of a systemd unit, a container scope or an OpenRC service.
export pure unit_cgroup(unit: Str) -> Str? {
  return null unless unit.byte_len() <= 128 and rx"\A[A-Za-z0-9][A-Za-z0-9._@-]*\z".matches(unit)
  if unit.starts_with("openrc.") { return if unit == "openrc." { null } else { unit } }
  if unit.ends_with(".scope") {
    return null when unit == ".scope" or "@" in unit
    return (if unit.starts_with("libpod-") or unit.starts_with("machine-") { "machine.slice/" } else { "system.slice/" }) + unit
  }
  if unit.ends_with(".slice") {
    let parts = unit[..unit.byte_len() - 6].split("-")
    return null when "@" in unit or "" in parts
    return [f"{parts[..i + 1].join("-")}.slice" for i in range(parts.len())].join("/")
  }
  return null unless unit.ends_with(".service")
  let names = unit[..unit.byte_len() - 8].split("@")
  return null when names[0] == "" or names.len() > 2
  if names.len() == 1 { f"system.slice/{unit}" } else { f"system.slice/system-{names[0].replace("-", with: "\\x2d")}.slice/{unit}" }
}
