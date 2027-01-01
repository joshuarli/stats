##! STB2 filesystem group decoder.
use varint

## Structural and semantic rejection classes.
export error FilesystemError = InvalidFrame(message: Str) | InvalidBatch(message: Str)
## Filesystem types represented on the wire.
export enum FilesystemType { Ext2, Ext3, Ext4, Xfs, Btrfs, F2fs, Vfat, Exfat, Ntfs3, Zfs, Tmpfs, Overlay, Apfs }
## A filesystem dictionary entry.
export type Entry = {path: Str, kind: FilesystemType}
## The frame-local filesystem dictionary.
export type State = {entries: List[Entry]}
## Decoded canonical payload and next offset.
export type Decoded = {offset: Int, state: State, payload: Str}
## Create an empty frame dictionary.
export pure empty() -> State {
  State([])
}

## Decode one filesystem group and extend the dictionary.
export pure decode(data: Bytes, offset: Int, prior: State) -> Result[Decoded, Error] {
  let count = varint.read(data, offset) ?? { |_| return Err(FilesystemError.InvalidFrame("invalid filesystem count")) }
  if count.value.hi != 0 or count.value.lo > 16 { return Err(FilesystemError.InvalidFrame("filesystem count exceeds 16")) }
  var cursor = count.offset
  var entries = prior.entries
  var paths = []
  var fragments = []
  for _ in range(count.value.lo) {
    let ref = varint.read(data, cursor) ?? { |_| return Err(FilesystemError.InvalidFrame("invalid filesystem reference")) }
    if ref.value.hi != 0 or ref.value.lo > entries.len() { return Err(FilesystemError.InvalidFrame("invalid filesystem reference")) }
    cursor = ref.offset
    var entry = Entry("", .Ext2)
    if ref.value.lo == 0 {
      let size = varint.read(data, cursor) ?? { |_| return Err(FilesystemError.InvalidFrame("invalid filesystem path length")) }
      if size.value.hi != 0 or size.value.lo == 0 or size.value.lo > 255 { return Err(FilesystemError.InvalidFrame("invalid filesystem path length")) }
      let end = size.offset + size.value.lo
      if end >= data.len() { return Err(FilesystemError.InvalidFrame("truncated filesystem entry")) }
      let value = data[size.offset..end].utf8() ?? { |_| return Err(FilesystemError.InvalidFrame("invalid filesystem UTF-8")) }
      let tag = bytes.unpack_le(data, 1, offset: end)?
      let types: List[FilesystemType] = [.Ext2, .Ext3, .Ext4, .Xfs, .Btrfs, .F2fs, .Vfat, .Exfat, .Ntfs3, .Zfs, .Tmpfs, .Overlay, .Apfs]
      if tag >= types.len() { return Err(FilesystemError.InvalidFrame("unknown filesystem type")) }
      if !value.starts_with("/") or "\0" in value { return Err(FilesystemError.InvalidBatch("invalid filesystem path")) }
      entry = Entry(value, types[tag])
      if entry in entries { return Err(FilesystemError.InvalidFrame("duplicate filesystem definition")) }
      entries += [entry]
      cursor = end + 1
    } else {
      entry = entries[ref.value.lo - 1]
    }
    if entry.path in paths { return Err(FilesystemError.InvalidFrame("duplicate filesystem path")) }
    paths += [entry.path]
    let total = varint.read(data, cursor) ?? { |_| return Err(FilesystemError.InvalidFrame("invalid filesystem total")) }
    let available = varint.read(data, total.offset) ?? { |_| return Err(FilesystemError.InvalidFrame("invalid filesystem available")) }
    let kind_text = match entry.kind {
      Ext2 => "ext2", Ext3 => "ext3", Ext4 => "ext4", Xfs => "xfs", Btrfs => "btrfs", F2fs => "f2fs", Vfat => "vfat", Exfat => "exfat", Ntfs3 => "ntfs3", Zfs => "zfs", Tmpfs => "tmpfs", Overlay => "overlay", Apfs => "apfs",
    }
    let id = json.encode(entry.path)?
    let kind = json.encode(kind_text)?
    let total_text = varint.decimal(total.value)
    let available_text = varint.decimal(available.value)
    fragments += [f"{{\"id\":{id},\"type\":{kind},\"total\":\"{total_text}\",\"available\":\"{available_text}\"}}"]
    cursor = available.offset
  }
  Ok(Decoded(cursor, State(entries), "[" + fragments.join(",") + "]"))
}
