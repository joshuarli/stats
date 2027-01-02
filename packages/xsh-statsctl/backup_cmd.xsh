##! Durable object backup export, import, fencing and verification.
use display
use outcome
use paths
use remote
use services

const BACKUP_FORMAT = "stats-backup/1"
const CHECKPOINT_FORMAT = "stats-backup-checkpoint/1"
const EXPORT_FORMAT = "stats-export/1"
const MAX_PAGE_ROWS = 2000
const MAX_PAGE_BYTES = 4194304
const IMPORT_PAGE_BYTES = 1048576
const IMPORT_PAGE_ROWS = 500
const MAX_ATTEMPTS = 6
const BACKUP_TIMEOUT_MS = 120000

type IndexData = {format: Str, export_format: Str, origin: Str, created_ms: Int, objects: List[Str]}
type ProgressData = {state: Str, progress: List[Map[Any]]}
type SavedCheckpoint = {bytes: Int, rows: Int, sha256: Str, next: Any, prefix: Bytes}

proc object_valid(name: Str) -> Bool {
  rx"^(installation|observe:[a-z][a-z0-9-]{0,31})$".matches(name)
}

proc table_valid(name: Str) -> Bool {
  rx"^[a-z_][a-z0-9_]{0,62}$".matches(name)
}

pure object_path(object: Str) -> Str { f"/api/v1/admin/objects/{object}" }
pure dir_name(object: Str) -> Str { object.replace(":", with: "-") }
pure checkpoint_name(table: Str) -> Str { f".{table}.page.json" }

proc write_exclusive(path: Path, text: Str) -> Result[Unit, Error] {
  path.write_new(text)?
  path.chmod(0o600)?
  Ok(())
}

proc write_progress(path: Path, value: Any) -> Result[Unit, Error] {
  let next = Path(path.display() + ".next")
  write_exclusive(next, (json.encode(value) ?? "") + "\n")?
  next.rename(to: path, overwrite: true)?
  Ok(())
}

proc mkdir_private(dir: Path) -> Result[Unit, Error] {
  dir.mkdir(parents: false)?
  dir.chmod(0o700)?
  Ok(())
}

proc mkdir_parents_private(dir: Path) -> Result[Unit, Error] {
  var missing: List[Path] = []
  var current = dir
  while !current.exists()? {
    missing += [current]
    let parent = current.parent()
    if parent == current { break }
    current = parent
  }
  dir.mkdir(parents: true)?
  for item in missing { item.chmod(0o700)? }
  Ok(())
}

proc read_json_text(path: Path, missing_message: Str) -> Result[Any, Error] {
  let raw = match path.read_text() {
    Ok(value) => value
    Err(_) => { return Err(remote.usage(missing_message)) }
  }
  let decoded = json.decode(raw)
  if decoded is Err(_) { return Err(remote.usage(missing_message)) }
  Ok(decoded?)
}

proc retry_delay(tries: Int) -> Int {
  let factor = match tries { 1 => 2, 2 => 4, 3 => 8, 4 => 16, 5 => 32, else => 64 }
  let raw = 500 * factor
  if raw > 30000 { 30000 } else { raw }
}

proc read_retry_get(origin: Str, path: Str, body_limit: Int, timeout_ms: Int) -> Result[Any, Error] {
  var tries = 1
  loop {
    match remote.get_json(origin, path, body_limit, timeout_ms) {
      Ok(value) => { return Ok(value) }
      Err(problem) => {
        var retryable = false
        match problem {
          remote.CliError.Failure {exit: exit_value, code: code_value, message: message_value} => {
            retryable = code_value == "network" or code_value == "timeout" or rx"^http_5[0-9][0-9]$".matches(code_value)
          }
          else => { retryable = false }
        }
        if !retryable or tries >= MAX_ATTEMPTS { return Err(problem) }
        time.sleep(time.millis(retry_delay(tries)))?
        tries += 1
      }
    }
  }
  Err(remote.transport("network", "request failed before a response"))
}

proc post_retry(origin: Str, path: Str, payload: Any, timeout_ms: Int) -> Result[Any, Error] {
  var tries = 1
  loop {
    match remote.post_json(origin, path, payload, timeout_ms) {
      Ok(value) => { return Ok(value) }
      Err(problem) => {
        var retryable = false
        match problem {
          remote.CliError.Failure {exit: exit_value, code: code_value, message: message_value} => {
            retryable = exit_value == 4 and code_value != "contract"
          }
          else => { retryable = false }
        }
        if !retryable or tries >= MAX_ATTEMPTS { return Err(problem) }
        time.sleep(time.millis(retry_delay(tries)))?
        tries += 1
      }
    }
  }
  Err(remote.transport("network", "request failed before a response"))
}

proc decode_objects(value: Any) -> Result[List[Str], Error] {
  guard let root = value.require(Map[Any]) ?? null else { return Err(remote.transport("contract", "objects list is malformed")) }
  guard let raw = root.get("objects")?.require(List[Any]) ?? null else { return Err(remote.transport("contract", "objects list is malformed")) }
  let result: List[Str] = collect {
    for item in raw {
      guard let name = item.require(Str) ?? null else { return Err(remote.transport("contract", "objects list is malformed")) }
      if !object_valid(name) { return Err(remote.transport("contract", "objects list is malformed")) }
      yield name
    }
  }
  Ok(result)
}

proc decode_manifest(value: Any) -> Result[Map[Any], Error] {
  guard let manifest = value.require(Map[Any]) ?? null else { return Err(remote.transport("contract", "export manifest is malformed")) }
  if (manifest.get("format") ?? null) != EXPORT_FORMAT { return Err(remote.transport("contract", "export manifest is malformed")) }
  if manifest.get("object")?.require(Str) is Err(_) { return Err(remote.transport("contract", "export manifest is malformed")) }
  guard let tables = manifest.get("tables")?.require(List[Any]) ?? null else { return Err(remote.transport("contract", "export manifest is malformed")) }
  for raw_table in tables {
    guard let table = raw_table.require(Map[Any]) ?? null else { return Err(remote.transport("contract", "export manifest table is malformed")) }
    guard let name = table.get("name")?.require(Str) ?? null else { return Err(remote.transport("contract", "export manifest table is malformed")) }
    if !table_valid(name) { return Err(remote.transport("contract", "export manifest table is malformed")) }
    guard let rows = table.get("rows")?.require(Int) ?? null else { return Err(remote.transport("contract", "export manifest table is malformed")) }
    if rows < 0 or rows > 9007199254740991 { return Err(remote.transport("contract", "export manifest table is malformed")) }
    guard let sha = table.get("sha256")?.require(Str) ?? null else { return Err(remote.transport("contract", "export manifest table is malformed")) }
    if !rx"^[0-9a-f]{64}$".matches(sha) { return Err(remote.transport("contract", "export manifest table is malformed")) }
  }
  Ok(manifest)
}

proc decode_page(value: Any) -> Result[Map[Any], Error] {
  guard let page = value.require(Map[Any]) ?? null else { return Err(remote.transport("contract", "export page is malformed")) }
  guard let rows = page.get("rows")?.require(List[Any]) ?? null else { return Err(remote.transport("contract", "export page is malformed")) }
  guard "next" in page else { return Err(remote.transport("contract", "export page is malformed")) }
  let next = page.get("next")?
  if next != null and next.require(List[Any]) is Err(_) { return Err(remote.transport("contract", "export page is malformed")) }
  Ok(page)
}

proc decode_progress(value: Any) -> Result[ProgressData, Error] {
  guard let progress = value.require(Map[Any]) ?? null else { return Err(remote.transport("contract", "import progress has an unknown maintenance state")) }
  guard let state = progress.get("state")?.require(Str) ?? null else { return Err(remote.transport("contract", "import progress has an unknown maintenance state")) }
  if state not in ["open", "fenced", "importing"] { return Err(remote.transport("contract", "import progress has an unknown maintenance state")) }
  guard let raw = progress.get("progress")?.require(List[Any]) ?? null else { return Err(remote.transport("contract", "import progress has invalid table offsets")) }
  let entries: List[Map[Any]] = collect {
    for item in raw {
      guard let row = item.require(Map[Any]) ?? null else { return Err(remote.transport("contract", "import progress has invalid table offsets")) }
      guard let table = row.get("table")?.require(Str) ?? null else { return Err(remote.transport("contract", "import progress has invalid table offsets")) }
      if !table_valid(table) { return Err(remote.transport("contract", "import progress has invalid table offsets")) }
      guard let rows = row.get("rows")?.require(Int) ?? null else { return Err(remote.transport("contract", "import progress has invalid table offsets")) }
      if rows < 0 or rows > 9007199254740991 { return Err(remote.transport("contract", "import progress has invalid table offsets")) }
      yield {table: table, rows: rows}
    }
  }
  Ok(ProgressData(state: state, progress: entries))
}

proc verify_receipt(value: Any, manifest: Map[Any]) -> Result[Unit, Error] {
  let object = manifest.get("object")?.require(Str)?
  let expected_tables = manifest.get("tables")?.require(List[Map[Any]])?
  let receipt_error = remote.transport("contract", f"{object} import did not confirm the object reopened")
  guard let receipt = value.require(Map[Any]) ?? null else { return Err(receipt_error) }
  if (receipt.get("object") ?? null) != object or (receipt.get("state") ?? null) != "open" {
    return Err(receipt_error)
  }
  guard let actual_tables = receipt.get("tables")?.require(List[Any]) ?? null else { return Err(receipt_error) }
  if actual_tables.len() != expected_tables.len() {
    return Err(remote.transport("contract", f"{object} import receipt does not match the backup manifest"))
  }
  for index in range(expected_tables.len()) {
    let expected = expected_tables[index]
    let actual = match actual_tables[index].require(Map[Any]) {
      Ok(row) => row
      Err(_) => { return Err(remote.transport("contract", f"{object} import receipt does not match the backup manifest")) }
    }
    if (actual.get("name") ?? null) != (expected.get("name") ?? null) or (actual.get("rows") ?? null) != (expected.get("rows") ?? null) or (actual.get("sha256") ?? null) != (expected.get("sha256") ?? null) {
      return Err(remote.transport("contract", f"{object} import receipt does not match the backup manifest"))
    }
  }
  Ok(())
}

proc list_objects(origin: Str, timeout_ms: Int) -> Result[List[Str], Error] {
  let path = "/api/v1/admin/objects"
  let data = remote.get_json(origin, path, remote.JSON_BODY_LIMIT, timeout_ms)?
  decode_objects(data)
}

proc selected(context: outcome.Context, all: List[Str]) -> Result[List[Str], Error] {
  let only = outcome.option(context, "object")
  if only == null { return Ok(all) }
  let selected_name = only ?? ""
  if selected_name not in all {
    let joined = all.join(", ")
    return Err(remote.usage(f"--object must be one of {joined}"))
  }
  Ok([selected_name])
}

proc table_lines(file: Path) -> Result[List[Str], Error] {
  let text = file.read_text()?
  if text.byte_len() == 0 { return Ok([]) }
  if !text.ends_with("\n") { return Err(remote.usage(f"{file.display()} is truncated")) }
  Ok(text[..text.byte_len() - 1].split("\n"))
}

proc rows_digest(lines: List[Str]) -> Result[Map[Any], Error] {
  var data = b""
  var rows = 0
  for line in lines {
    data = bytes.concat([data, bytes.from_text(line + "\n")])
    rows += 1
  }
  Ok({rows: rows, sha256: hash.sha256(data).hex()})
}

proc read_index(directory: Path) -> Result[IndexData, Error] {
  let shown = directory.display()
  let path = directory / Path("index.json")
  let parsed = read_json_text(path, f"{shown} has no readable index.json; the export did not finish")?
  guard let index = parsed.require(Map[Any]) ?? null else {
    return Err(remote.usage(f"{shown} is not a {BACKUP_FORMAT} backup"))
  }
  let format_value = index.get("format") ?? null
  let export_format = index.get("exportFormat") ?? null
  let raw_objects = index.get("objects")?.require(List[Any]) ?? null
  if format_value != BACKUP_FORMAT or export_format != EXPORT_FORMAT or raw_objects == null {
    return Err(remote.usage(f"{shown} is not a {BACKUP_FORMAT} backup"))
  }
  let objects: List[Str] = collect {
    for item in raw_objects {
      guard let name = item.require(Str) ?? null else { return Err(remote.usage(f"{shown} is not a {BACKUP_FORMAT} backup")) }
      if !object_valid(name) { return Err(remote.usage(f"{shown} is not a {BACKUP_FORMAT} backup")) }
      yield name
    }
  }
  Ok(IndexData(format: BACKUP_FORMAT, export_format: EXPORT_FORMAT, origin: index.get("origin")?.require(Str)? ?? "", created_ms: index.get("createdAtMs")?.require(Int)? ?? 0, objects: objects))
}

proc read_manifest(directory: Path, object: Str) -> Result[Map[Any], Error] {
  let path = directory / Path(dir_name(object)) / Path("manifest.json")
  let parsed = read_json_text(path, f"{object} has no readable manifest.json; the backup is incomplete")?
  guard let manifest = parsed.require(Map[Any]) ?? null else {
    return Err(remote.usage(f"{object} manifest is not a {EXPORT_FORMAT} manifest for that object"))
  }
  if (manifest.get("format") ?? null) != EXPORT_FORMAT or (manifest.get("object") ?? null) != object {
    return Err(remote.usage(f"{object} manifest is not a {EXPORT_FORMAT} manifest for that object"))
  }
  Ok(manifest)
}

proc verify_backup(directory: Path) -> Result[List[Map[Any]], Error] {
  let shown = directory.display()
  let index = read_index(directory)?
  let result: List[Map[Any]] = collect {
    for object in index.objects {
      let manifest = read_manifest(directory, object)?
      guard let tables = manifest.get("tables")?.require(List[Any]) ?? null else {
        return Err(remote.usage(f"{object} has no readable manifest.json; the backup is incomplete"))
      }
      var rows = 0
      for raw_table in tables {
        guard let table = raw_table.require(Map[Any]) ?? null else {
          return Err(remote.usage(f"{object} has no readable manifest.json; the backup is incomplete"))
        }
        guard let name = table.get("name")?.require(Str) ?? null else { return Err(remote.usage(f"{object} names an invalid table")) }
        if !table_valid(name) { return Err(remote.usage(f"{object} names an invalid table")) }
        let file = directory / Path(dir_name(object)) / Path(f"{name}.ndjson")
        if !file.exists()? { return Err(remote.usage(f"{object} {name} is missing from the backup")) }
        let lines = table_lines(file)?
        let digest = rows_digest(lines)?
        let actual_rows = digest.get("rows")?.require(Int)?
        let actual_sha = digest.get("sha256")?.require(Str)?
        let expected_rows = table.get("rows")?.require(Int)? ?? -1
        let expected_sha = table.get("sha256")?.require(Str)? ?? ""
        if actual_rows != expected_rows or actual_sha != expected_sha {
          return Err(remote.usage(f"{object} {name} does not match its manifest; the backup is incomplete or altered"))
        }
        rows += actual_rows
      }
      yield {object: object, rows: rows}
    }
  }
  Ok(result)
}

proc checkpoint_prefix(directory: Path, table: Str) -> Result[SavedCheckpoint?, Error] {
  let path = directory / Path(checkpoint_name(table))
  if !path.exists()? { return Ok(null) }
  let raw_checkpoint = match path.read_text() {
    Ok(value) => value
    Err(_) => { return Err(remote.usage(f"{path.display()} has an invalid export checkpoint")) }
  }
  let decoded = json.decode(raw_checkpoint)
  if decoded is Err(_) { return Err(remote.usage(f"{path.display()} has an invalid export checkpoint")) }
  guard let checkpoint = decoded?.require(Map[Any]) ?? null else {
    return Err(remote.usage(f"{path.display()} has an invalid export checkpoint"))
  }
  guard let bytes = checkpoint.get("bytes")?.require(Int) ?? null else { return Err(remote.usage(f"{path.display()} has an invalid export checkpoint")) }
  guard let rows = checkpoint.get("rows")?.require(Int) ?? null else { return Err(remote.usage(f"{path.display()} has an invalid export checkpoint")) }
  guard let sha = checkpoint.get("sha256")?.require(Str) ?? null else { return Err(remote.usage(f"{path.display()} has an invalid export checkpoint")) }
  guard "next" in checkpoint else { return Err(remote.usage(f"{path.display()} has an invalid export checkpoint")) }
  let next = checkpoint.get("next")?
  if bytes < 0 or rows < 0 or bytes > 9007199254740991 or rows > 9007199254740991 { return Err(remote.usage(f"{path.display()} has an invalid export checkpoint")) }
  if next != null and next.require(List[Any]) is Err(_) { return Err(remote.usage(f"{path.display()} has an invalid export checkpoint")) }
  let data_path = directory / Path(f"{table}.ndjson")
  let all = match data_path.read_bytes() {
    Ok(value) => value
    Err(_) => { return Err(remote.usage(f"{table} does not match its verified export checkpoint")) }
  }
  let prefix = if all.len() > bytes { all[..bytes] } else { all }
  if prefix.len() != bytes or hash.sha256(prefix).hex() != sha {
    return Err(remote.usage(f"{table} does not match its verified export checkpoint"))
  }
  Ok(SavedCheckpoint(bytes: bytes, rows: rows, sha256: sha, next: next, prefix: prefix))
}

proc snapshot_identity(manifest: Map[Any]) -> Str {
  json.encode([manifest.get("format")?, manifest.get("object")?, manifest.get("schema")?, manifest.get("alarmAtMs")?, manifest.get("tables")?]) ?? ""
}

proc export_object(origin: Str, object: Str, staging: Path, resume_from: Path?, timeout_ms: Int) -> Result[Map[Any], Error] {
  let manifest_path = f"{object_path(object)}/export/manifest"
  let raw_manifest = read_retry_get(origin, manifest_path, remote.HISTORY_BODY_LIMIT, timeout_ms)?
  let manifest = decode_manifest(raw_manifest)?
  let manifest_object = manifest.get("object")?.require(Str)?
  if manifest_object != object { return Err(remote.transport("contract", f"{object} answered with the manifest of {manifest_object}")) }
  let target = staging / Path(dir_name(object))
  mkdir_private(target)?
  var source: Path? = null
  if let previous = resume_from {
    let previous_object = previous / Path(dir_name(object))
    let saved_manifest_path = previous_object / Path("manifest.json")
    if saved_manifest_path.exists()? {
      let saved = match saved_manifest_path.read_text() {
        Ok(value) => value
        Err(_) => { return Err(remote.usage(f"{object} has no readable manifest.json; the backup is incomplete")) }
      }
      let decoded = json.decode(saved)
      if decoded is Err(_) { return Err(remote.usage(f"{object} has no readable manifest.json; the backup is incomplete")) }
      let saved_value = match decoded?.require(Map[Any]) {
        Ok(value) => value
        Err(_) => { return Err(remote.usage(f"{object} has no readable manifest.json; the backup is incomplete")) }
      }
      let saved_ident = snapshot_identity(saved_value)
      if saved_ident != snapshot_identity(manifest) {
        return Err(remote.usage(f"{object} changed since the interrupted export; start a fresh export"))
      }
      source = previous_object
    }
  }
  write_progress(target / Path("manifest.json"), manifest)?
  var total = 0
  let tables = manifest.get("tables")?.require(List[Map[Any]])?
  for table in tables {
    let table_name = table.get("name")?.require(Str)?
    var saved: SavedCheckpoint? = null
    if let previous = source { saved = checkpoint_prefix(previous, table_name)? }
    let ndjson = target / Path(f"{table_name}.ndjson")
    write_exclusive(ndjson, "")?
    var content = b""
    var rows = 0
    var byte_count = 0
    var after: Any = null
    if let found = saved {
      content = found.prefix
      rows = found.rows
      byte_count = found.bytes
      after = found.next
      ndjson.write(content, mode: 0o600)?
      write_progress(target / Path(checkpoint_name(table_name)), {bytes: byte_count, rows: rows, sha256: hash.sha256(content).hex(), next: after})?
    }
    let need_pages = saved == null or after != null
    if need_pages {
      loop {
        var query = f"table={remote.url_encode(table_name)}&limit={MAX_PAGE_ROWS}"
        if after != null { query += "&after=" + remote.url_encode(json.encode(after)?) }
        let rows_path = f"{object_path(object)}/export/rows?{query}"
        let raw_page = read_retry_get(origin, rows_path, remote.HISTORY_BODY_LIMIT, timeout_ms)?
        let page = decode_page(raw_page)?
        let page_rows = page.get("rows")?.require(List[Any])?
        var chunk = ""
        for row in page_rows { chunk += (json.encode(row) ?? "") + "\n" }
        let data = bytes.from_text(chunk)
        content = bytes.concat([content, data])
        ndjson.write(content, mode: 0o600)?
        byte_count += data.len()
        rows += page_rows.len()
        after = page.get("next")?
        write_progress(target / Path(checkpoint_name(table_name)), {bytes: byte_count, rows: rows, sha256: hash.sha256(content).hex(), next: after})?
        if after == null { break }
      }
    }
    let digest = hash.sha256(content).hex()
    let expected_rows = table.get("rows")?.require(Int)?
    let expected_sha = table.get("sha256")?.require(Str)?
    if rows != expected_rows or digest != expected_sha {
      let actual_prefix = digest[..12]
      let expected_prefix = expected_sha[..12]
      return Err(remote.failure(4, "integrity", f"{object} {table_name}: exported {rows} rows with digest {actual_prefix}, manifest says {expected_rows} with {expected_prefix}; was the object written to during export?"))
    }
    total += rows
  }
  Ok({object: object, tables: tables.len(), rows: total})
}

proc import_flush(origin: Str, object: Str, table: Str, offset: Int, batch: List[Any], done: Int, timeout_ms: Int) -> Result[Int, Error] {
  if batch.len() > 0 and offset + batch.len() > done {
    let path = f"{object_path(object)}/import/rows"
    let _ = post_retry(origin, path, {table: table, offset: offset, rows: batch}, timeout_ms)?
  }
  Ok(offset + batch.len())
}

proc import_object(origin: Str, directory: Path, object: Str, timeout_ms: Int) -> Result[Map[Any], Error] {
  let manifest = read_manifest(directory, object)?
  let begin_path = f"{object_path(object)}/import/begin"
  let begun_value = post_retry(origin, begin_path, manifest, timeout_ms)?
  let begun = match decode_progress(begun_value) {
    Ok(value) => value
    Err(problem) => { return Err(problem) }
  }
  var total_rows = 0
  let tables = manifest.get("tables")?.require(List[Map[Any]])?
  for table in tables {
    let table_name = table.get("name")?.require(Str)?
    var done = 0
    for entry in begun.progress { if (entry.get("table") ?? null) == table_name { done = entry.get("rows")?.require(Int)? } }
    var offset = 0
    var batch: List[Any] = []
    var batch_bytes = 0
    let file = directory / Path(dir_name(object)) / Path(f"{table_name}.ndjson")
    let lines = table_lines(file)?
    for line in lines {
      if batch.len() >= IMPORT_PAGE_ROWS or (batch.len() > 0 and batch_bytes + display.width(line) > IMPORT_PAGE_BYTES) {
        offset = import_flush(origin, object, table_name, offset, batch, done, timeout_ms)?
        batch = []
        batch_bytes = 0
      }
      let decoded = json.decode(line)
      if decoded is Err(_) { return Err(remote.transport("malformed_json", f"{file.display()} did not contain valid JSON")) }
      batch += [decoded?]
      batch_bytes += display.width(line)
    }
    offset = import_flush(origin, object, table_name, offset, batch, done, timeout_ms)?
    total_rows += offset
  }
  let finish_path = f"{object_path(object)}/import/finish"
  let receipt = post_retry(origin, finish_path, {}, timeout_ms)?
  verify_receipt(receipt, manifest)?
  Ok({object: object, rows: total_rows})
}

## List the durable objects a backup covers.
export proc objects(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let listed = list_objects(context.origin, remote.REQUEST_TIMEOUT_MS)?
  Ok(outcome.result({objects: listed}, listed, {}))
}

## Read maintenance state and acknowledged import offsets.
export proc status(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let all = list_objects(context.origin, remote.REQUEST_TIMEOUT_MS)?
  let chosen = selected(context, all)?
  let rows: List[Map[Any]] = collect {
    for object in chosen {
      let path = f"{object_path(object)}/import/progress"
      let data = remote.get_json(context.origin, path)?
      let progress = match decode_progress(data) {
        Ok(value) => value
        Err(problem) => { return Err(problem) }
      }
      yield {object: object, state: progress.state, progress: progress.progress}
    }
  }
  let lines: List[Str] = collect {
    for row in rows {
      let object = row.get("object")?.require(Str)?
      let state = row.get("state")?.require(Str)?
      var rows_total = 0
      for entry in row.get("progress")?.require(List[Map[Any]])? { rows_total += entry.get("rows")?.require(Int)? }
      yield f"{object}: {state}, {rows_total} acknowledged import rows"
    }
  }
  Ok(outcome.result({objects: rows}, lines, {}))
}

## Pause or resume writes on durable objects.
export proc fence(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let state = outcome.option(context, "state") ?? ""
  if state != "fenced" and state != "open" { return Err(remote.usage("--state must be fenced or open")) }
  let all = list_objects(context.origin, remote.REQUEST_TIMEOUT_MS)?
  let chosen = selected(context, all)?
  var confirmed: List[Str] = []
  var unconfirmed: List[Map[Any]] = []
  for object in chosen {
    let path = f"{object_path(object)}/maintenance"
    let answered = remote.post_json(context.origin, path, {fenced: state == "fenced"})
    match answered {
      Ok(value) => {
        guard let result = value.require(Map[Any]) ?? null else {
          let problem = remote.contract_failure(path, f"expected {object} to be {state}")
          if state == "fenced" or chosen.len() == 1 { return Err(problem) }
          let code = match problem { remote.CliError.Failure {code, ..} => code, else => "contract" }
          unconfirmed += [{object: object, code: code, detail: problem.message}]
          continue
        }
        if (result.get("object") ?? null) != object or (result.get("state") ?? null) != state {
          let problem = remote.contract_failure(path, f"expected {object} to be {state}")
          if state == "fenced" or chosen.len() == 1 { return Err(problem) }
          unconfirmed += [{object: object, code: "contract", detail: problem.message}]
          continue
        }
        confirmed += [object]
      }
      Err(problem) => {
        if state == "fenced" or chosen.len() == 1 { return Err(problem) }
        match problem {
          remote.CliError.Failure {code, message, ..} => { unconfirmed += [{object: object, code: code, detail: message}] }
          else => { return Err(problem) }
        }
      }
    }
  }
  let noun = if confirmed.len() == 1 { "object" } else { "objects" }
  var lines: List[Str] = [f"{confirmed.len()} {noun} {state}"]
  for failure_item in unconfirmed {
    let object = failure_item.get("object")?.require(Str)?
    let detail = failure_item.get("detail")?.require(Str)?
    lines += [f"unconfirmed {object}: {detail}"]
  }
  var payload: Map[Any] = {state: state, objects: confirmed}
  if !unconfirmed.is_empty() {
    payload = payload.set("unconfirmed", unconfirmed)
    return Ok(outcome.result(payload, lines, {}, 4))
  }
  Ok(outcome.result(payload, lines, {}))
}

## Export every selected durable object to a new verified backup directory.
export proc export_command(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let directory = paths.resolve(outcome.option(context, "out") ?? "")?
  let shown = directory.display()
  if directory.exists()? {
    let info = fs.stat(directory, follow_symlinks: false)?
    if info.kind == "symlink" { return Err(remote.usage(f"{shown} must be a new or empty directory")) }
    if info.kind != "dir" { return Err(remote.usage(f"{shown} must be a new or empty directory")) }
    let children = fs.children(directory)? |> collect()
    if !children.is_empty() { return Err(remote.usage(f"{shown} must be a new or empty directory")) }
  }
  let all = list_objects(context.origin, BACKUP_TIMEOUT_MS)?
  let chosen = selected(context, all)?
  let staging = Path(shown + ".partial")
  let resume = outcome.option(context, "resume-from")
  var previous: Path? = null
  if let raw_resume = resume { previous = paths.resolve(raw_resume)? }
  let checkpoint_source: Map[Any] = {format: CHECKPOINT_FORMAT, origin: context.origin, objects: chosen}
  if let previous_dir = previous {
    let previous_source = previous_dir / Path(".export-source.json")
    let source_text = match previous_source.read_text() {
      Ok(value) => value
      Err(_) => { return Err(remote.usage("--resume-from must name a partial export from this origin and object selection")) }
    }
    let decoded = json.decode(source_text.trim())
    if decoded is Err(_) { return Err(remote.usage("--resume-from must name a partial export from this origin and object selection")) }
    if (json.encode(decoded?) ?? "") != (json.encode(checkpoint_source) ?? "") {
      return Err(remote.usage("--resume-from must name a partial export from this origin and object selection"))
    }
  }
  if staging.exists()? {
    return Err(remote.usage(f"{staging.display()} already exists; use a new --out and pass it with --resume-from"))
  }
  mkdir_parents_private(staging.parent())?
  mkdir_private(staging)?
  write_progress(staging / Path(".export-source.json"), checkpoint_source)?
  var exported: List[Map[Any]] = []
  for object in chosen {
    exported += [export_object(context.origin, object, staging, previous, BACKUP_TIMEOUT_MS)?]
  }
  let index: Map[Any] = {format: BACKUP_FORMAT, exportFormat: EXPORT_FORMAT, origin: context.origin, createdAtMs: context.now, objects: chosen}
  write_exclusive(staging / Path("index.json"), (json.encode(index) ?? "") + "\n")?
  let _ = verify_backup(staging)?
  for object in chosen {
    let manifest = read_manifest(staging, object)?
    for table in manifest.get("tables")?.require(List[Map[Any]])? {
      let name = table.get("name")?.require(Str)?
      let path = staging / Path(dir_name(object)) / Path(checkpoint_name(name))
      if path.exists()? { let _ = path.remove() }
    }
  }
  let source_marker = staging / Path(".export-source.json")
  if source_marker.exists()? { let _ = source_marker.remove() }
  if directory.exists()? { directory.remove_dir()? }
  staging.rename(to: directory, overwrite: false)?
  let lines: List[Str] = collect {
    yield f"exported {exported.len()} objects to {shown}"
    for entry in exported {
      let object = entry.get("object")?.require(Str)?
      let tables = entry.get("tables")?.require(Int)?
      let rows = entry.get("rows")?.require(Int)?
      yield f"  {object}: {tables} tables, {rows} rows"
    }
  }
  Ok(outcome.result({directory: shown, objects: exported}, lines, {}))
}

## Restore a verified backup into fresh, empty durable objects.
export proc import_command(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let directory = paths.resolve(outcome.option(context, "in") ?? "")?
  let _ = verify_backup(directory)?
  let index = read_index(directory)?
  let chosen = selected(context, index.objects)?
  var imported: List[Map[Any]] = []
  for object in chosen {
    imported += [import_object(context.origin, directory, object, BACKUP_TIMEOUT_MS)?]
  }
  let lines: List[Str] = collect {
    yield f"imported {imported.len()} objects"
    for entry in imported {
      let object = entry.get("object")?.require(Str)?
      let rows = entry.get("rows")?.require(Int)?
      yield f"  {object}: {rows} rows"
    }
  }
  Ok(outcome.result({objects: imported}, lines, {}))
}
