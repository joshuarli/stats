##! CPU, memory and disk use of configured services, from their cgroups.
use batch
use files
use parse

## A configured service and its cgroup below /sys/fs/cgroup.
export type ServiceCgroup = {name: Str, cgroup: Str}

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
        let stacked = files.names(fp"{root}/{current}/holders")
        return null when stacked == null or visited.len() > 256
        for holder in stacked {
          let content = files.text(fp"{root}/{current}/holders/{holder}/dev", 64)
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
  let cpu_stat = files.text(fp"{directory}/cpu.stat", 4096)
  let usage = if cpu_stat == null { null } else { parse.cpu_usage(cpu_stat) }
  return absent when usage == null
  let current = files.value(fp"{directory}/memory.current")
  let io_stat = files.text(fp"{directory}/io.stat", 65536)
  let devices = if io_stat == null { null } else { parse.device_io(io_stat) }
  let excluded = if devices == null { null } else { holders(devices, block_devices) }
  let io = if devices == null or excluded == null { null } else { parse.total_io(devices, excluded) }
  batch.Service(
    name: entry.name, unavailable: null, cpuUsec: usage,
    memoryCurrent: current, memoryPeak: if current == null { null } else { files.value(fp"{directory}/memory.peak") },
    ioReadBytes: io?.read_bytes, ioWriteBytes: io?.write_bytes, ioReads: io?.reads, ioWrites: io?.writes,
  )
}

## Reads every configured service; one without CPU accounting is reported as unavailable.
export proc measure(entries: List[ServiceCgroup], cgroups: Path, block_devices: Path) [fs] -> List[batch.Service]? {
  return null when files.text(fp"{cgroups}/cgroup.controllers", 256) == null
  [service(entry, cgroups, block_devices) for entry in entries]
}
