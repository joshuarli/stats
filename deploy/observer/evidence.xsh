##! Durable observer JSONL journals and bounded evidence rotation.

const ROTATE_BYTES = 67108864
const ROTATED_LIMIT = 12
const RESERVE_BYTES = 536870912

## Rotation stops before changing the journal when a limit fails.
export error EvidenceError = Exhausted | InvalidLimit

# Keep the descriptor through the write and sync, as Node's appendFileSync does.
# redirect_fd opens with O_CREAT|O_APPEND and applies the umask to mode 0600.
proc write_line(file: Path, line: Str) {
  let fd = unix.open_fd(p"/dev/null")?
  defer { unix.close_fd(fd) }
  unix.redirect_fd(fd, file, write: true, append: true, mode: 0o600)
  unix.write_all_fd(fd, bytes.from_text(line))
  unix.fsync_fd(fd)
}

## Append one JSON value, syncing its descriptor and then its containing directory.
export proc append_durable(file: Path, record: Any) -> Result[Unit, Error] {
  let lock = fs.lock(file.dirname())?
  defer fs.unlock(lock)
  let line = json.encode(record)? + "\n"
  write_line(file, line)
  fs.fsync(file.dirname())
}

proc timestamp(ms: Int) -> Result[Str, Error] {
  time.format_ms(ms, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)?
}

# Compare without overflowing i64, including on filesystems larger than i64 bytes.
pure below_reserve(blocks: Int, size: Int, reserve: Int) -> Bool {
  guard reserve > 0 else { return false }
  return true when blocks <= 0 or size <= 0
  blocks < reserve / size or (blocks == reserve / size and reserve % size != 0)
}

## Rotate before appending when the current file has reached the byte threshold.
export proc append_rotating(file: Path, record: Any, rotate_bytes = ROTATE_BYTES, rotated_limit = ROTATED_LIMIT, reserve_bytes = RESERVE_BYTES) -> Result[Unit, Error] {
  rotate(file, record, null, rotate_bytes:, rotated_limit:, reserve_bytes:)
}

## Clock-injected form for deterministic offline rotation fixtures.
export proc append_rotating_at(file: Path, record: Any, now_ms: Int, rotate_bytes = ROTATE_BYTES, rotated_limit = ROTATED_LIMIT, reserve_bytes = RESERVE_BYTES) -> Result[Unit, Error] {
  rotate(file, record, now_ms, rotate_bytes:, rotated_limit:, reserve_bytes:)
}

proc rotate(file: Path, record: Any, now_ms: Int?, rotate_bytes: Int, rotated_limit: Int, reserve_bytes: Int) {
  return Err(EvidenceError.InvalidLimit("rotated limit must be positive")) if rotated_limit < 1 or rotated_limit > 9007199254740991
  let dir = file.dirname()
  let lock = fs.lock(dir)?
  defer fs.unlock(lock)
  let stats = fs.statvfs(dir)?
  return Err(EvidenceError.Exhausted("evidence volume below its reserve")) if below_reserve(stats.blocks_available, stats.block_size, reserve_bytes)
  var size = 0
  match fs.stat(file, follow_symlinks: true) {
    Ok(info) => { size = info.size }
    Err(e) => { guard e.errno == 2 else { return Err(e) } }
  }
  if size >= rotate_bytes {
    # Node slices the full lexical path by dirname.length + 1, including
    # its peculiar result for a basename or a file directly below '/'.
    let full = file.display()
    let full_base = if full.ends_with(".jsonl") { full[0..full.count_chars() - 6] } else { full }
    let start = dir.display().count_chars() + 1
    let lookup_base = if start < full_base.count_chars() { full_base[start..] } else { "" }
    var rotated: List[Str] = [
      entry.name
      for entry in fs.children(dir)?
      if entry.name.starts_with(lookup_base + "-") and entry.name.ends_with(".jsonl")
    ]
    rotated = rotated |> sort()
    while rotated.len() >= rotated_limit {
      (dir / rotated[0]).unlink()
      rotated = rotated[1..]
    }
    let rotated_at = timestamp(now_ms ?? time.now())?
    let compact = rotated_at.replace("-", with: "").replace(":", with: "").replace(".", with: "")
    var full_target = f"{full_base}-{compact}.jsonl"
    var target_lookup = if start < full_target.count_chars() { full_target[start..] } else { "" }
    while target_lookup in rotated {
      full_target = full_target[0..full_target.count_chars() - 6] + "0.jsonl"
      target_lookup = if start < full_target.count_chars() { full_target[start..] } else { "" }
    }
    let sha256 = hash.sha256(file)?.hex()
    file.rename(to: fp"{full_target}", overwrite: true)
    let at = timestamp(now_ms ?? time.now())?
    # Preserve the incumbent checkpoint's property order: it is itself hashed
    # on the next rotation.
    let checkpoint = "{\"at\":" + json.encode(at)? + ",\"checkpoint\":{\"rotatedTo\":" + json.encode(target_lookup)? + ",\"bytes\":" + f"{size}" + ",\"sha256\":" + json.encode(sha256)? + "}}\n"
    write_line(file, checkpoint)
    fs.fsync(dir)
  }
  write_line(file, json.encode(record)? + "\n")
  fs.fsync(dir)
}
