##! Logical backup export and import for the installation object.
use schema

const EXPORT_FORMAT = "stats-export/1"
const MAX_PAGE_ROWS = 2000
const MAX_PAGE_BYTES = 4194304
const INTERNAL_TABLES = ["stats_maintenance", "stats_import", "schema_version"]
const REPLACED_TABLES = ["service_probe_round"]
const NAME_PATTERN = rx"\A[a-z_][a-z0-9_]{0,62}\z"
const IDENT = rx"\A[a-z_][a-z0-9_]{0,62}\z"

## A logical backup failure with the code and status Node maps it to.
export error SnapshotError = Incompatible(message: Str) | Conflict(message: Str) | Integrity(message: Str) | Invalid(message: Str) | Maintenance(message: Str)

## HTTP status for a snapshot error code.
export pure status_for(error: Error) -> Int {
  match error {
    SnapshotError.Incompatible {..} => 409
    SnapshotError.Conflict {..} => 409
    SnapshotError.Integrity {..} => 422
    SnapshotError.Invalid {..} => 400
    SnapshotError.Maintenance {..} => 409
    else => 500
  }
}

## Wire code for a snapshot error.
export pure code_for(error: Error) -> Str {
  match error {
    SnapshotError.Incompatible {..} => "incompatible"
    SnapshotError.Conflict {..} => "conflict"
    SnapshotError.Integrity {..} => "integrity"
    SnapshotError.Invalid {..} => "invalid"
    SnapshotError.Maintenance {..} => "maintenance"
    else => "internal"
  }
}

## Message carried by a snapshot error.
export pure message_for(error: Error) -> Str {
  match error {
    SnapshotError.Incompatible {message} => message
    SnapshotError.Conflict {message} => message
    SnapshotError.Integrity {message} => message
    SnapshotError.Invalid {message} => message
    SnapshotError.Maintenance {message} => message
    else => error.message
  }
}

type StateRow = {state: Str}
type TableRow = {name: Str, sql: Str}
type ColumnInfo = {name: Str, pk: Int}
type FoundRow = {found: Int}
type PresentRow = {present: Int}
type ImportManifest = {manifest: Str}
type ProgressRow = {table_name: Str, rows: Int}
type ImportRow = {rows: Int}
type ManifestTable = {name: Str, sql: Str, columns: List[Str], key: List[Str], rows: Int, sha256: Str}
type ManifestSchema = {sha256: Str}
type Manifest = {format: Str, object: Str, schema: ManifestSchema, exportedAtMs: Int, alarmAtMs: Int?, tables: List[ManifestTable]}
type Shape = {name: Str, sql: Str, columns: List[Str], key: List[Str], rowid: Bool}
type ValueList = List[Union[Int, Float, Str, Bytes, Bool]?]
type KeyList = List[Union[Int, Float, Str]?]

## Ensure the maintenance fence and import bookkeeping tables exist.
export proc ensure_tables(db: SqliteDb) -> Result[Unit, Error] {
  let _ = db.execute("CREATE TABLE IF NOT EXISTS stats_maintenance (id INTEGER PRIMARY KEY CHECK (id = 1), state TEXT NOT NULL CHECK (state IN ('fenced', 'importing'))) STRICT")?
  let _ = db.execute("CREATE TABLE IF NOT EXISTS stats_import (table_name TEXT PRIMARY KEY, manifest TEXT NOT NULL, rows INTEGER NOT NULL) STRICT")?
}

## Current maintenance fence state.
export proc state(db: SqliteDb) -> Result[Str, Error] {
  let rows = sqlite.rows(db, "SELECT state FROM stats_maintenance WHERE id = 1")?.require(List[StateRow])?
  if rows.is_empty() { "open" } else { rows[0].state }
}

## Open, fence, or resume writes; importing cannot be changed by fencing.
export proc set_fence(db: SqliteDb, fenced: Bool) -> Result[Str, Error] {
  ensure_tables(db)?
  let current = state(db)?
  if current == "importing" {
    return Err(SnapshotError.Maintenance("an import is in progress"))
  }
  if fenced {
    let _ = db.execute("INSERT OR REPLACE INTO stats_maintenance (id, state) VALUES (1, 'fenced')")?
    Ok("fenced")
  } else {
    let _ = db.execute("DELETE FROM stats_maintenance")?
    Ok("open")
  }
}

pure quote(name: Str) -> Result[Str, Error] {
  if !NAME_PATTERN.matches(name) {
    return Err(SnapshotError.Invalid(f"unexpected identifier {name}"))
  }
  Ok("\"" + name + "\"")
}

pure normalize_sql(definition: Str) -> Str {
  let count = definition.count_chars()
  var start = 0
  for i in range(count) {
    if definition[i..i + 1] == "(" { start = i; break }
  }
  let body = definition[start..]
  var collapsed = ""
  var pending = false
  for i in range(body.count_chars()) {
    let ch = body[i..i + 1]
    let space = ch == " " or ch == "\n" or ch == "\t" or ch == "\r"
    if space {
      pending = true
      continue
    }
    if pending {
      let last = if collapsed.is_empty() { "" } else { collapsed[collapsed.count_chars() - 1..] }
      let attached = ch == "(" or ch == ")" or ch == ","
      let after_attached = last == "(" or last == ")" or last == ","
      if !collapsed.is_empty() and !attached and !after_attached { collapsed += " " }
      pending = false
    }
    collapsed += ch
  }
  collapsed.trim()
}

proc table_list(db: SqliteDb) -> Result[List[TableRow], Error] {
  sqlite.rows(db, "SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite!_%' ESCAPE '!' AND name NOT LIKE '!_cf!_%' ESCAPE '!' ORDER BY name")?.require(List[TableRow])?
}

proc shapes(db: SqliteDb) -> Result[List[Shape], Error] {
  let tables = table_list(db)?
  var result: List[Shape] = []
  for table in tables {
    if table.name in INTERNAL_TABLES { continue }
    let quoted = quote(table.name)?
    let info = sqlite.rows(db, f"PRAGMA table_info({quoted})")?.require(List[ColumnInfo])?
    let columns = [column.name for column in info]
    for column in columns { let _ = quote(column)? }
    let primary = info |> where .pk > 0 |> sort-by .pk |> map .name
    let rowid = primary.is_empty()
    let key = if rowid { ["rowid"] } else { primary }
    result += [Shape(name: table.name, sql: table.sql, columns:, key:, rowid:)]
  }
  result
}

pure shape_by_name(shapes_list: List[Shape], name: Str) -> Result[Shape, Error] {
  for shape in shapes_list {
    if shape.name == name { return Ok(shape) }
  }
  Err(SnapshotError.Invalid(f"unknown table {name}"))
}

pure select_list(shape: Shape) -> Result[Str, Error] {
  var parts: List[Str] = []
  if shape.rowid { parts += ["rowid AS __rowid"] }
  for column in shape.columns { parts += [quote(column)?] }
  Ok(parts.join(", "))
}

pure key_columns(shape: Shape) -> Result[Str, Error] {
  if shape.rowid { return Ok("rowid") }
  var parts: List[Str] = []
  for column in shape.key { parts += [quote(column)?] }
  Ok(parts.join(", "))
}

pure after_clause(shape: Shape, after: KeyList?) -> Result[Str, Error] {
  guard let values = after else { return Ok("") }
  if values.len() != shape.key.len() {
    return Err(SnapshotError.Invalid(f"cursor for {shape.name} has {values.len()} values, not {shape.key.len()}"))
  }
  let marks: List[Str] = ["?" for _ in range(values.len())]
  Ok(f"WHERE ({key_columns(shape)?}) > ({marks.join(", ")})")
}

pure key_of(shape: Shape, row: Map[Any]) -> Result[KeyList, Error] {
  if shape.rowid {
    let value = row.get("__rowid")?
    return Ok([value.require()?])
  }
  var result: KeyList = []
  for column in shape.key {
    let value = row.get(column)?
    if value == null {
      result += [null]
    } else if let Ok(integer) = value.require(Int) {
      result += [integer]
    } else if let Ok(decimal) = value.require(Float) {
      result += [decimal]
    } else if let Ok(text) = value.require(Str) {
      result += [text]
    } else {
      return Err(SnapshotError.Integrity("unsupported key value"))
    }
  }
  Ok(result)
}

pure safe_integer(value: Int) -> Bool {
  value >= -9007199254740991 and value <= 9007199254740991
}

pure normalize_cell(table: Str, value: Any) -> Result[Any, Error] {
  if value == null { return Ok(null) }
  if let Ok(integer) = value.require(Int) {
    if !safe_integer(integer) {
      return Err(SnapshotError.Integrity(f"{table} holds an integer outside the exact JSON range"))
    }
    return Ok(integer)
  }
  if let Ok(decimal) = value.require(Float) {
    guard let whole = decimal.floor() else {
      return Err(SnapshotError.Integrity(f"{table} holds a number outside the exact JSON range"))
    }
    if whole.float() == decimal {
      if !safe_integer(whole) {
        return Err(SnapshotError.Integrity(f"{table} holds an integer outside the exact JSON range"))
      }
      return Ok(whole)
    }
    return Ok(decimal)
  }
  if let Ok(text) = value.require(Str) { return Ok(text) }
  if let Ok(data) = value.require(Bytes) { return Ok(data) }
  if let Ok(flag) = value.require(Bool) { return Ok(flag) }
  Err(SnapshotError.Invalid(f"unexpected value in {table}"))
}

pure row_values(shape: Shape, row: Map[Any]) -> Result[List[Any], Error] {
  var result: List[Any] = []
  for column in shape.columns {
    let raw = if column in row {
      row.get(column)?
    } else {
      null
    }
    result += [normalize_cell(shape.name, raw)?]
  }
  Ok(result)
}

pure row_json(table: Str, values: List[Any]) -> Result[Str, Error] {
  var normalized: List[Any] = []
  for value in values { normalized += [normalize_cell(table, value)?] }
  json.encode(normalized)
}

type RowDigest = {rows: Int, sha256: Str}
type CountRow = {n: Int}

stream digest_chunks(table: Str, shapes_list: List[Shape], db: SqliteDb) -> Stream[Bytes] {
  let shape = shape_by_name(shapes_list, table)?
  let columns = select_list(shape)?
  let keys = key_columns(shape)?
  var after: KeyList? = null
  while true {
    let clause = after_clause(shape, after)?
    var params: ValueList = []
    if let cursor = after { for value in cursor { params += [value] } }
    params += [MAX_PAGE_ROWS]
    let found = sqlite.rows(db, f"SELECT {columns} FROM {quote(shape.name)?} {clause} ORDER BY {keys} LIMIT ?", params)?
    for row in found {
      let values = row_values(shape, row)?
      yield bytes.from_text(row_json(shape.name, values)? + "\n")
    }
    if found.len() < MAX_PAGE_ROWS { break }
    after = key_of(shape, found[-1])?
  }
}

proc digest_rows(table: Str, shapes_list: List[Shape], db: SqliteDb) -> Result[RowDigest, Error] {
  let shape = shape_by_name(shapes_list, table)?
  let digest = hash.digest_stream(digest_chunks(shape.name, shapes_list, db), "sha256")?.hex()
  let counts = sqlite.rows(db, f"SELECT count(*) AS n FROM {quote(shape.name)?}")?.require(List[CountRow])?
  let rows = if counts.is_empty() { 0 } else { counts[0].n }
  Ok(RowDigest(rows:, sha256: digest))
}

## Parse the export limit as Node's Number does, then clamp it like exportPage.
export pure export_limit(text: Str?) -> Int {
  guard let raw = text else { return MAX_PAGE_ROWS }
  let trimmed = raw.trim()
  if trimmed == "" { return 1 }
  guard let parsed = trimmed.parse_float() else { return MAX_PAGE_ROWS }
  guard let whole = parsed.floor() else { return MAX_PAGE_ROWS }
  if whole < 1 { return 1 }
  if whole > MAX_PAGE_ROWS { return MAX_PAGE_ROWS }
  whole
}

pure schema_version(db: SqliteDb, shapes_list: List[Shape]) -> Result[Str, Error] {
  var text = ""
  for shape in shapes_list {
    text += f"{shape.name}\n{normalize_sql(shape.sql)}\n"
  }
  Ok(hash.sha256(bytes.from_text(text)).hex())
}

## Export the fenced installation object manifest as JSON.
export proc export_manifest(db: SqliteDb, object_name: Str, now_ms: Int, alarm_at_ms: Int?) -> Result[Str, Error] {
  if state(db)? != "fenced" {
    return Err(SnapshotError.Maintenance("export needs a fenced object"))
  }
  let shapes_list = shapes(db)?
  let tables = collect {
    for shape in shapes_list {
      let digest = digest_rows(shape.name, shapes_list, db)?
      yield f"{{\"name\":{json.encode(shape.name)?},\"sql\":{json.encode(shape.sql)?},\"columns\":{json.encode(shape.columns)?},\"key\":{json.encode(shape.key)?},\"rows\":{digest.rows},\"sha256\":{json.encode(digest.sha256)?}}}"
    }
  }
  let alarm = if let value = alarm_at_ms { f"{value}" } else { "null" }
  let schema_hash = schema_version(db, shapes_list)?
  Ok(f"{{\"format\":{json.encode(EXPORT_FORMAT)?},\"object\":{json.encode(object_name)?},\"schema\":{{\"sha256\":{json.encode(schema_hash)?}}},\"exportedAtMs\":{now_ms},\"alarmAtMs\":{alarm},\"tables\":[{tables.join(",")}]}}")
}

pure parse_cursor(value: Str?) -> Result[KeyList?, Error] {
  guard let text = value else { return Ok(null) }
  let parsed = json.decode(text)
  if parsed is Err(_) {
    return Err(SnapshotError.Invalid("after must be a JSON array"))
  }
  guard let raw = parsed?.require(List[Any]) else {
    return Err(SnapshotError.Invalid("after must be a JSON array"))
  }
  var result: KeyList = []
  for entry in raw {
    if entry == null {
      result += [null]
    } else if let Ok(integer) = entry.require(Int) {
      result += [integer]
    } else if let Ok(decimal) = entry.require(Float) {
      result += [decimal]
    } else if let Ok(text_value) = entry.require(Str) {
      result += [text_value]
    } else {
      return Err(SnapshotError.Invalid("after must be a JSON array of scalars"))
    }
  }
  Ok(result)
}

## Export one bounded page of a table as JSON.
export proc export_page(db: SqliteDb, table: Str, after_text: Str?, limit_value: Int) -> Result[Str, Error] {
  if state(db)? != "fenced" {
    return Err(SnapshotError.Maintenance("export needs a fenced object"))
  }
  let shapes_list = shapes(db)?
  let shape = shape_by_name(shapes_list, table)?
  let after = parse_cursor(after_text)?
  let bounded = if limit_value < 1 { 1 } else if limit_value > MAX_PAGE_ROWS { MAX_PAGE_ROWS } else { limit_value }
  let columns = select_list(shape)?
  let keys = key_columns(shape)?
  let clause = after_clause(shape, after)?
  var params: ValueList = []
  if let cursor = after { for value in cursor { params += [value] } }
  params += [bounded + 1]
  let found = sqlite.rows(db, f"SELECT {columns} FROM {quote(shape.name)?} {clause} ORDER BY {keys} LIMIT ?", params)?
  var rows: List[Str] = []
  var bytes = 0
  var next: KeyList? = null
  for i in range(found.len()) {
    let row = found[i]
    let values = row_values(shape, row)?
    let encoded = row_json(shape.name, values)?
    let size = encoded.count_chars()
    if i == bounded or (!rows.is_empty() and bytes + size > MAX_PAGE_BYTES) { break }
    rows += [encoded]
    bytes += size
    next = key_of(shape, row)?
  }
  var next_json = "null"
  if rows.len() < found.len() {
    if let cursor = next { next_json = json.encode(cursor)? }
  }
  Ok(f"{{\"rows\":[{rows.join(",")}],\"next\":{next_json}}}")
}

pure manifest_of(value: Any) -> Result[Manifest, Error] {
  match value.require(Manifest) {
    Ok(manifest) => Ok(manifest)
    Err(_) => Err(SnapshotError.Invalid("invalid export manifest"))
  }
}

## Validate and start an import on an empty or resumable object.
export proc begin_import(db: SqliteDb, manifest_json: Any, object_name: Str) -> Result[Unit, Error] {
  let manifest = manifest_of(manifest_json)?
  if manifest.object != object_name {
    return Err(SnapshotError.Incompatible(f"the export is for {manifest.object}, not {object_name}"))
  }
  if manifest.format != EXPORT_FORMAT {
    return Err(SnapshotError.Incompatible(f"unsupported export format {manifest.format}"))
  }
  if manifest.object.is_empty() {
    return Err(SnapshotError.Incompatible("the export names no object"))
  }
  ensure_tables(db)?
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  let current = state(db)?
  let stored_manifest = json.encode(manifest)?
  let existing = sqlite.rows(db, "SELECT manifest FROM stats_import LIMIT 1")?.require(List[ImportManifest])?
  if current == "importing" {
    if existing.is_empty() or existing[0].manifest != stored_manifest {
      return Err(SnapshotError.Conflict("a different import is in progress"))
    }
    db.commit()
    return
  }
  let shapes_list = shapes(db)?
  let names = [shape.name for shape in shapes_list]
  var expected_names: List[Str] = []
  for table in manifest.tables {
    if table.name in names {
      expected_names += [table.name]
    } else if table.name.starts_with("observe_") {
      if table.rows != 0 {
        return Err(SnapshotError.Incompatible("export tables do not match this object's tables"))
      }
    } else {
      expected_names += [table.name]
    }
  }
  if json.encode(names)? != json.encode(expected_names)? {
    return Err(SnapshotError.Incompatible("export tables do not match this object's tables"))
  }
  for shape in shapes_list {
    let matched: List[ManifestTable] = [table for table in manifest.tables if table.name == shape.name]
    if matched.is_empty() {
      return Err(SnapshotError.Incompatible(f"table {shape.name} has a different definition"))
    }
    let expected = matched[0]
    if normalize_sql(expected.sql) != normalize_sql(shape.sql) or json.encode(expected.columns)? != json.encode(shape.columns)? or json.encode(expected.key)? != json.encode(shape.key)? {
      return Err(SnapshotError.Incompatible(f"table {shape.name} has a different definition"))
    }
    if shape.name in REPLACED_TABLES { continue }
    let found = sqlite.rows(db, f"SELECT EXISTS (SELECT 1 FROM {quote(shape.name)?}) AS found")?.require(List[FoundRow])?
    if !found.is_empty() and found[0].found == 1 {
      return Err(SnapshotError.Conflict(f"import needs an empty object; {shape.name} has rows"))
    }
  }
  for name in REPLACED_TABLES {
    let table_rows = sqlite.rows(db, "SELECT 1 AS present FROM sqlite_master WHERE type = 'table' AND name = ?", [name])?.require(List[PresentRow])?
    if !table_rows.is_empty() {
      let _ = db.execute(f"DELETE FROM {quote(name)?}")?
    }
  }
  let _ = db.execute("INSERT OR REPLACE INTO stats_maintenance (id, state) VALUES (1, 'importing')")?
  for table in manifest.tables {
    let _ = db.execute("INSERT INTO stats_import (table_name, manifest, rows) VALUES (?, ?, 0)", [table.name, stored_manifest])?
  }
  db.commit()
}

## Current import offsets in table order.
export proc import_progress(db: SqliteDb) -> Result[List[ProgressRow], Error] {
  ensure_tables(db)?
  sqlite.rows(db, "SELECT table_name, rows FROM stats_import ORDER BY table_name")?.require(List[ProgressRow])?
}

## Render maintenance or import progress JSON for one object.
export proc status_json(db: SqliteDb, object_name: Str) -> Result[Str, Error] {
  let current = state(db)?
  let progress = import_progress(db)?
  let items = collect {
    for item in progress {
      yield f"{{\"table\":{json.encode(item.table_name)?},\"rows\":{item.rows}}}"
    }
  }
  Ok(f"{{\"object\":{json.encode(object_name)?},\"state\":{json.encode(current)?},\"progress\":[{items.join(",")}]}}")
}

pure rows_of(value: Any) -> Result[List[List[Union[Int, Float, Str]?]], Error> {
  guard let raw = value.require(List[Any]) else {
    return Err(SnapshotError.Invalid(f"rows must be an array of at most {MAX_PAGE_ROWS} rows"))
  }
  if raw.len() > MAX_PAGE_ROWS {
    return Err(SnapshotError.Invalid(f"rows must be an array of at most {MAX_PAGE_ROWS} rows"))
  }
  var result: List[List[Union[Int, Float, Str]?]] = []
  for entry in raw {
    guard let row = entry.require(List[Any]) else {
      return Err(SnapshotError.Invalid("each row must be an array of scalars"))
    }
    var values: List[Union[Int, Float, Str]?] = []
    for cell in row {
      if cell == null {
        values += [null]
      } else if let Ok(integer) = cell.require(Int) {
        values += [integer]
      } else if let Ok(decimal) = cell.require(Float) {
        values += [decimal]
      } else if let Ok(text) = cell.require(Str) {
        values += [text]
      } else {
        return Err(SnapshotError.Invalid("each row must be an array of scalars"))
      }
    }
    result += [values]
  }
  Ok(result)
}

## Apply one import page from its decoded request body.
export proc import_rows_body(db: SqliteDb, body: Any) -> Result[Str, Error] {
  guard let record = body.require(Map[Any]) else {
    return Err(SnapshotError.Invalid("table and offset are required"))
  }
  guard "table" in record else { return Err(SnapshotError.Invalid("table and offset are required")) }
  guard "offset" in record else { return Err(SnapshotError.Invalid("table and offset are required")) }
  guard let table = record.get("table")?.require(Str) else {
    return Err(SnapshotError.Invalid("table and offset are required"))
  }
  let offset_raw = record.get("offset")?
  var offset_value: Int? = null
  if let Ok(integer) = offset_raw.require(Int) {
    offset_value = integer
  } else if let Ok(decimal) = offset_raw.require(Float) {
    guard let whole = decimal.floor() else { return Err(SnapshotError.Invalid("offset must be a non-negative integer")) }
    if whole.float() == decimal { offset_value = whole }
  }
  guard let offset = offset_value else {
    return Err(SnapshotError.Invalid("offset must be a non-negative integer"))
  }
  guard "rows" in record else {
    return Err(SnapshotError.Invalid(f"rows must be an array of at most {MAX_PAGE_ROWS} rows"))
  }
  let rows = rows_of(record.get("rows")?)?

  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  if state(db)? != "importing" {
    return Err(SnapshotError.Maintenance("no import is in progress"))
  }
  let progress_rows = sqlite.rows(db, "SELECT rows FROM stats_import WHERE table_name = ?", [table])?.require(List[ImportRow])?
  if progress_rows.is_empty() {
    return Err(SnapshotError.Invalid(f"table {table} is not part of this import"))
  }
  let current = progress_rows[0].rows
  if !safe_integer(offset) or offset < 0 {
    return Err(SnapshotError.Invalid("offset must be a non-negative integer"))
  }
  if offset + rows.len() <= current {
    db.commit()
    return Ok(f"{{\"table\":{json.encode(table)?},\"rows\":{current}}}")
  }
  if offset > current {
    return Err(SnapshotError.Conflict(f"{table} has {current} imported rows; a page at offset {offset} would leave a gap"))
  }
  let fresh_count = current - offset
  let fresh = rows[fresh_count..]
  let shapes_list = shapes(db)?
  let shape = shape_by_name(shapes_list, table)?
  var column_list: List[Str] = []
  for column in shape.columns { column_list += [quote(column)?] }
  let columns = column_list.join(", ")
  let marks: List[Str] = ["?" for _ in range(shape.columns.len())]
  let insert = f"INSERT INTO {quote(shape.name)?} ({columns}) VALUES ({marks.join(", ")})"
  for values in fresh {
    if values.len() != shape.columns.len() {
      return Err(SnapshotError.Invalid(f"a {table} row has {values.len()} values, not {shape.columns.len()}"))
    }
    for value in values {
      if value != null {
        if let Ok(integer) = value?.require(Int) {
          let _ = normalize_cell(table, integer)?
        } else if let Ok(decimal) = value?.require(Float) {
          let _ = normalize_cell(table, decimal)?
        }
      }
    }
    var params: ValueList = []
    for value in values { params += [value] }
    let _ = db.execute(insert, params)?
  }
  let total = current + fresh.len()
  let _ = db.execute("UPDATE stats_import SET rows = ? WHERE table_name = ?", [total, table])?
  db.commit()
  Ok(f"{{\"table\":{json.encode(table)?},\"rows\":{total}}}")
}

## Verify imported digests and finish, or fail with integrity details.
export proc finish_import(db: SqliteDb, object_name: Str) -> Result[Str, Error] {
  if state(db)? != "importing" {
    return Err(SnapshotError.Maintenance("no import is in progress"))
  }
  let stored = sqlite.rows(db, "SELECT manifest FROM stats_import LIMIT 1")?.require(List[ImportManifest])?
  if stored.is_empty() {
    return Err(SnapshotError.Integrity("the import has no manifest"))
  }
  let manifest = match json.decode(stored[0].manifest)?.require(Manifest) {
    Ok(value) => value
    Err(_) => { return Err(SnapshotError.Integrity("the import has no manifest")) }
  }
  let shapes_list = shapes(db)?
  let local_names = [shape.name for shape in shapes_list]
  for table in manifest.tables {
    if table.name in INTERNAL_TABLES { continue }
    if table.name.starts_with("observe_") and !(table.name in local_names) and table.rows == 0 { continue }
    let actual = digest_rows(table.name, shapes_list, db)?
    if actual.rows != table.rows or actual.sha256 != table.sha256 {
      let got = if actual.sha256.count_chars() >= 12 { actual.sha256[0..12] } else { actual.sha256 }
      let want = if table.sha256.count_chars() >= 12 { table.sha256[0..12] } else { table.sha256 }
      return Err(SnapshotError.Integrity(f"{table.name} holds {actual.rows} rows with digest {got}, expected {table.rows} with {want}"))
    }
  }
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  let _ = db.execute("DELETE FROM stats_import")?
  let _ = db.execute("DELETE FROM stats_maintenance")?
  db.commit()
  let tables = collect {
    for table in manifest.tables {
      yield f"{{\"name\":{json.encode(table.name)?},\"rows\":{table.rows},\"sha256\":{json.encode(table.sha256)?}}}"
    }
  }
  Ok(f"{{\"object\":{json.encode(object_name)?},\"state\":\"open\",\"tables\":[{tables.join(",")}]}}")
}
