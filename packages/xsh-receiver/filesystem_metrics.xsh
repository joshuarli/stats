##! Canonical filesystem samples and rollup gauges.
use counters

## Invalid filesystem input.
export error FilesystemError = Invalid(message: Str)
## Filesystem kinds represented by STB2.
export enum FilesystemType { Ext2, Ext3, Ext4, Xfs, Btrfs, F2fs, Vfat, Exfat, Ntfs3, Zfs, Tmpfs, Overlay, Apfs }
## A validated filesystem sample with exact decimal byte counts.
export type Filesystem = {id: Str, kind: FilesystemType, total: Str, available: Str}
## A filesystem gauge accumulated in sample order.
export type Gauge = {id: Str, total: Float, available: Float, count: Int}
type RawFilesystem = {id: Str, type: Str, total: Str, available: Str}

pure filesystem_type(value: Str) -> FilesystemType? {
  match value {
    "ext2" => .Ext2, "ext3" => .Ext3, "ext4" => .Ext4, "xfs" => .Xfs,
    "btrfs" => .Btrfs, "f2fs" => .F2fs, "vfat" => .Vfat, "exfat" => .Exfat,
    "ntfs3" => .Ntfs3, "zfs" => .Zfs, "tmpfs" => .Tmpfs, "overlay" => .Overlay,
    "apfs" => .Apfs, else => null,
  }
}

pure valid(values: List[Filesystem]) -> Bool {
  return false when values.len() > 16
  var seen = []
  for value in values {
    return false when value.id.is_empty() or value.id.byte_len() > 255
    return false when !value.id.starts_with("/") or "\0" in value.id or value.id in seen
    return false unless counters.valid_decimal(value.total) and counters.valid_decimal(value.available)
    seen += [value.id]
  }
  true
}

## Parse and validate canonical filesystem JSON at the wire boundary.
export pure decode(input: Str) -> Result[List[Filesystem], Error] {
  let values = json.decode(input)?.require_exact(List[RawFilesystem])?
  let parsed: List[Filesystem] = collect {
    for value in values {
      let kind = filesystem_type(value.type)
      return Err(FilesystemError.Invalid("invalid filesystem type")) when kind == null
      yield Filesystem(id: value.id, kind:, total: value.total, available: value.available)
    }
  }
  fail "invalid filesystem sample" unless valid(parsed)
  Ok(parsed)
}

pure type_text(kind: FilesystemType) -> Str {
  match kind {
    Ext2 => "ext2", Ext3 => "ext3", Ext4 => "ext4", Xfs => "xfs", Btrfs => "btrfs", F2fs => "f2fs", Vfat => "vfat", Exfat => "exfat", Ntfs3 => "ntfs3", Zfs => "zfs", Tmpfs => "tmpfs", Overlay => "overlay", Apfs => "apfs",
  }
}

## Encode validated filesystems in the Node receiver's canonical field order.
export pure canonical(values: List[Filesystem]) -> Result[Str, Error] {
  fail "invalid filesystem sample" unless valid(values)
  let fields: List[Str] = collect {
    for value in values {
      let id = json.encode(value.id)?
      let kind = json.encode(type_text(value.kind))?
      yield f"{{\"id\":{id},\"type\":{kind},\"total\":\"{value.total}\",\"available\":\"{value.available}\"}}"
    }
  }
  Ok("[" + fields.join(",") + "]")
}

## Accumulate gauges using the Node receiver's number conversion and ordering.
export pure gauges(samples: List[List[Filesystem]?]) -> Result[List[Gauge], Error] {
  var result: List[Gauge] = []
  for sample in samples {
    if sample != null {
      fail "invalid filesystem sample" unless valid(sample)
      for value in sample {
        var found = false
        for i in range(result.len()) {
          let prior = result[i]
          if prior.id == value.id {
            result[i] = Gauge(id: value.id, total: prior.total + value.total as Float, available: prior.available + value.available as Float, count: prior.count + 1)
            found = true
            break
          }
        }
        if !found { result += [Gauge(id: value.id, total: value.total as Float, available: value.available as Float, count: 1)] }
      }
    }
  }
  Ok(result)
}
