##! STB2 group-mask validation and canonical unavailable names.
use frame_error
use varint

## Names used by the public unavailable field, in protocol order.
export enum Group: Str {
  Cpu = "cpu", Load = "load", Mem = "mem", Uptime = "uptime", Disks = "disks", Nets = "nets",
  Psi = "psi", Filesystems = "filesystems", Gpu = "gpu", Power = "power", Services = "services",
}

const GROUPS: List[Group] = [.Cpu, .Load, .Mem, .Uptime, .Disks, .Nets, .Psi, .Filesystems, .Gpu, .Power, .Services]
const BITS = [1, 2, 4, 8, 32, 64, 128, 256, 1024, 2048, 4096]

## Decode both masks, rejecting reserved bits and groups present in both.
export pure decode(present: varint.U64, unavailable: varint.U64) -> Result[List[Group], Error] {
  if present.hi != 0 or present.lo < 0 or present.lo > 8191 {
    return Err(frame_error.FrameError.InvalidFrame("present mask sets a reserved bit"))
  }
  if unavailable.hi != 0 or unavailable.lo < 0 or unavailable.lo > 8191 or unavailable.lo / 16 % 2 == 1 or unavailable.lo / 512 % 2 == 1 {
    return Err(frame_error.FrameError.InvalidFrame("unavailable mask sets a reserved bit"))
  }
  let result: List[Group] = collect {
    for i in range(BITS.len()) {
      let bit = BITS[i]
      if unavailable.lo / bit % 2 == 1 {
        if present.lo / bit % 2 == 1 {
          return Err(frame_error.FrameError.InvalidFrame("a group is both present and unavailable"))
        }
        yield GROUPS[i]
      }
    }
  }
  Ok(result)
}

## Storage accepts a nonempty, unique list in canonical protocol order.
export pure valid(value: List[Group]) -> Bool {
  return false when value.is_empty() or value.len() > GROUPS.len()
  var previous = -1
  for item in value {
    var found = -1
    for i in range(GROUPS.len()) {
      if item == GROUPS[i] { found = i; break }
    }
    return false when found <= previous
    previous = found
  }
  true
}
