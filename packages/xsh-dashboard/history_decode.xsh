##! Decode and validate STC1 host history frames for the dashboard.
##! Mirrors the binary schema in docs/binary-history.md without Node.

## One decoded history table with an integer time axis and numeric columns.
export type Table = {rows: Int, times: List[Int], columns: Map[List[Float?]], complete: Bool}
## One device series in a device history family.
export type Series = {id: Str, name: Str?, table: Table}
## One decoded history family from a frame or bundle.
export type History = {kind: Str, range: Str?, fromMs: Int, toMs: Int, resolution: Str, stepMs: Int, table: Table, series: List[Series]}
## Decimal byte totals kept as exact strings.
export type Volume = {window: Map[Str], sinceBoot: Map[Str], boundaryLimited: Bool, uptimeMs: Str?}
## A decoded host history bundle with optional byte volume metadata.
export type Bundle = {hostId: Str, histories: Map[History], volume: Volume?}

type ColumnData = {name: Str, values: List[Float?], hasBitmap: Bool, type: Str}
type DescriptorColumn = {name: Str, type: Str, nullable: Bool, ref: Int}
type DescriptorTable = {name: Str, rows: Int, columns: List[DescriptorColumn]}
type DecodedTable = {name: Str, rows: Int, columns: List[ColumnData]}
type WindowFields = {fromMs: Int, toMs: Int, resolution: Str, stepMs: Int, range: Str?}
type SingleResult = {history: History, used: List[Str]}

const SAFE_INTEGER = 9007199254740991
const MAX_FRAME = 33554432
const MAX_DESCRIPTOR = 4194304
const MAX_TABLES = 16384
const MAX_COLUMNS = 131072
const MAX_ROWS = 16384
const MAX_NAME = 512
const HOST_KINDS = ["summary", "disks", "nets", "filesystems", "block"]
const RANGES = ["1h", "6h", "24h", "7d", "30d"]

const SUMMARY_SCHEMA: Map[Str] = {
  atMs: "number", coverageMs: "number", partial: "boolean", cpuCount: "number", uptimeMs: "number",
  cpu: "object", "cpu.user": "number", "cpu.system": "number", "cpu.idle": "number", "cpu.iowait": "number", "cpu.steal": "number",
  load: "object", "load.one": "number", "load.five": "number", "load.fifteen": "number",
  mem: "object", "mem.total": "number", "mem.available": "number", "mem.swapUsed": "number",
  "mem.swapInBytesPerSec": "number", "mem.swapOutBytesPerSec": "number",
  "mem.pressure": "object", "mem.pressure.warnPct": "number", "mem.pressure.criticalPct": "number",
  psi: "object",
  "psi.cpu": "object", "psi.cpu.some10": "number", "psi.cpu.some60": "number", "psi.cpu.some300": "number",
  "psi.cpu.full10": "number", "psi.cpu.full60": "number", "psi.cpu.full300": "number",
  "psi.memory": "object", "psi.memory.some10": "number", "psi.memory.some60": "number", "psi.memory.some300": "number",
  "psi.memory.full10": "number", "psi.memory.full60": "number", "psi.memory.full300": "number",
  "psi.io": "object", "psi.io.some10": "number", "psi.io.some60": "number", "psi.io.some300": "number",
  "psi.io.full10": "number", "psi.io.full60": "number", "psi.io.full300": "number",
  gpu: "object", "gpu.busyPct": "number",
  power: "object", "power.gpuWatts": "number", "power.systemWatts": "number", "power.cpuWatts": "number", "power.batteryWatts": "number"
}
const DISK_SCHEMA: Map[Str] = {
  atMs: "number", readBytesPerSec: "number", writeBytesPerSec: "number", readsPerSec: "number",
  writesPerSec: "number", busyPct: "number", readLatencyMs: "number", writeLatencyMs: "number", queueDepth: "number"
}
const NET_SCHEMA: Map[Str] = {
  atMs: "number", rxBytesPerSec: "number", txBytesPerSec: "number", rxPacketsPerSec: "number", txPacketsPerSec: "number",
  rxDropsPerSec: "number", txDropsPerSec: "number", rxErrorsPerSec: "number", txErrorsPerSec: "number"
}
const FILESYSTEM_SCHEMA: Map[Str] = {atMs: "number", total: "number", available: "number"}
const BLOCK_SCHEMA: Map[Str] = {
  atMs: "number", count: "number", totalUs: "number", minUs: "number", maxUs: "number",
  p50Us: "number", p95Us: "number", p99Us: "number"
}

const REQUIRED_GROUPS: Map[List[Str]] = {
  cpu: ["user", "system", "idle"],
  load: ["one", "five", "fifteen"],
  mem: ["total", "available", "swapUsed"],
  "mem.pressure": ["warnPct", "criticalPct"],
  "psi.cpu": ["some10", "some60", "some300"],
  "psi.memory": ["some10", "some60", "some300"],
  "psi.io": ["some10", "some60", "some300"],
  gpu: ["busyPct"]
}
const PAIRED_FIELDS: List[List[Str]] = [
  ["mem.swapInBytesPerSec", "mem.swapOutBytesPerSec"],
  ["psi.cpu.full10", "psi.cpu.full60", "psi.cpu.full300"],
  ["psi.memory.full10", "psi.memory.full60", "psi.memory.full300"],
  ["psi.io.full10", "psi.io.full60", "psi.io.full300"]
]

## An empty table used where a summary or device table does not exist.
export pure empty_table() -> Table {
  Table(rows: 0, times: [], columns: {}, complete: true)
}

pure exact_keys(map: Record, allowed: List[Str], what: Str) -> Result[Unit, Error] {
  for key in map.keys() {
    if key not in allowed { fail f"invalid {what}" }
  }
  Ok(())
}

pure bool_field(map: Record, key: Str) -> Result[Bool, Error] {
  map.get(key)?.require(Bool)
}

pure int_field(map: Record, key: Str) -> Result[Int, Error] {
  let value = map.get(key)?
  match value.require(Int) {
    Ok(found) => return Ok(found)
    Err(_) => {}
  }
  let found = value.require(Float)?
  let rounded = found.round()?
  if rounded.float() != found { fail f"invalid {key}" }
  Ok(rounded)
}

pure string_field(map: Record, key: Str) -> Result[Str, Error] {
  let value = map.get(key)?.require(Str)?
  if value == "" { fail f"invalid {key}" }
  Ok(value)
}

pure parse_descriptor_column(raw: Any, index: Int) -> Result[DescriptorColumn, Error] {
  let map = raw.require(Record)?
  let name = string_field(map, "name")?
  if name.count_chars() > MAX_NAME { fail "invalid column name" }
  let kind = string_field(map, "type")?
  if kind != "f64" and kind != "u8" { fail "invalid column type" }
  if "ref" in map {
    exact_keys(map, ["name", "type", "ref"], "column descriptor")?
    let reference = int_field(map, "ref")?
    if reference < 0 or reference >= index { fail "invalid column reference" }
    return Ok(DescriptorColumn(name:, type: kind, nullable: false, ref: reference))
  }
  exact_keys(map, ["name", "type", "nullable"], "column descriptor")?
  let nullable = bool_field(map, "nullable")?
  Ok(DescriptorColumn(name:, type: kind, nullable:, ref: -1))
}

pure parse_tables(root: Record) -> Result[List[DescriptorTable], Error> {
  exact_keys(root, ["metadata", "tables"], "descriptor")?
  let raw_tables = root.get("tables")?.require(List[Any])?
  if raw_tables.len() > MAX_TABLES { fail "too many tables" }
  var names: List[Str] = []
  var total_columns = 0
  var tables: List[DescriptorTable] = []
  for raw_table in raw_tables {
    let table_map = raw_table.require(Record)?
    exact_keys(table_map, ["name", "rows", "columns"], "table descriptor")?
    let name = string_field(table_map, "name")?
    if name in names { fail "duplicate table name" }
    names += [name]
    let rows = int_field(table_map, "rows")?
    if rows < 0 or rows > MAX_ROWS { fail "invalid row count" }
    let raw_columns = table_map.get("columns")?.require(List[Any])?
    var columns: List[DescriptorColumn] = []
    var column_names: List[Str] = []
    for raw_column in raw_columns {
      total_columns = total_columns + 1
      if total_columns > MAX_COLUMNS { fail "too many columns" }
      let column = parse_descriptor_column(raw_column, total_columns - 1)?
      if column.name in column_names { fail "duplicate column name" }
      column_names += [column.name]
      columns += [column]
    }
    tables += [DescriptorTable(name:, rows:, columns:)]
  }
  Ok(tables)
}

pure padding_zero(frame: Bytes, start: Int, count: Int) -> Result[Unit, Error] {
  for i in range(count) {
    let byte = frame.byte_at(start + i) ?? -1
    if byte != 0 { fail "nonzero frame padding" }
  }
  Ok()
}

pure decode_payload(frame: Bytes, tables: List[DescriptorTable], start: Int) -> Result[List[DecodedTable], Error] {
  var cursor = start
  var all_columns: List[ColumnData] = []
  var column_rows: List[Int] = []
  var decoded_tables: List[DecodedTable] = []
  for table in tables {
    var columns: List[ColumnData] = []
    for column in table.columns {
      let index = all_columns.len()
      if column.ref >= 0 {
        if column.ref >= index { fail "invalid column reference" }
        let prior = all_columns[column.ref]
        if prior.type != column.type or column_rows[column.ref] != table.rows { fail "incompatible column reference" }
        let reused = ColumnData(name: column.name, values: prior.values, hasBitmap: prior.hasBitmap, type: prior.type)
        all_columns += [reused]
        column_rows += [table.rows]
        columns += [reused]
        continue
      }
      var mask: List[Int] = []
      if column.nullable {
        let mask_len = (table.rows + 7) / 8
        if cursor + mask_len > frame.len() { fail "history frame is truncated" }
        for i in range(mask_len) { mask += [frame.byte_at(cursor + i) ?? 0] }
        cursor = cursor + mask_len
        let bitmap_pad = (8 - mask_len % 8) % 8
        if cursor + bitmap_pad > frame.len() { fail "history frame is truncated" }
        padding_zero(frame, cursor, bitmap_pad)?
        cursor = cursor + bitmap_pad
        if table.rows % 8 != 0 and mask_len > 0 {
          if mask[mask_len - 1].word_shr(table.rows % 8) != 0 { fail "unused validity bits are set" }
        }
      }
      let width = if column.type == "f64" { 8 } else { 1 }
      let value_size = table.rows * width
      if cursor + value_size > frame.len() { fail "history frame is truncated" }
      var values: List[Float?] = []
      if column.type == "f64" {
        if column.nullable {
          var offset = cursor
          for row in range(table.rows) {
            let found = bytes.unpack_float(frame, offset, "binary64", "little")?
            if found != found or found > 1.7976931348623157e308 or found < -1.7976931348623157e308 { fail "non-finite history value" }
            let set = mask[row / 8].bit_and(1.word_shl(row % 8)) != 0
            if set { values += [found] } else {
              if found != 0.0 { fail "absent value slot is not zero" }
              values += [null]
            }
            offset = offset + 8
          }
        } else {
          var offset = cursor
          for _ in range(table.rows) {
            let found = bytes.unpack_float(frame, offset, "binary64", "little")?
            if found != found or found > 1.7976931348623157e308 or found < -1.7976931348623157e308 { fail "non-finite history value" }
            values += [found]
            offset = offset + 8
          }
        }
      } else if column.nullable {
        var offset = cursor
        for row in range(table.rows) {
          let found = (frame.byte_at(offset) ?? 0).float()
          let set = mask[row / 8].bit_and(1.word_shl(row % 8)) != 0
          if set { values += [found] } else {
            if found != 0.0 { fail "absent value slot is not zero" }
            values += [null]
          }
          offset = offset + 1
        }
      } else {
        values = [(frame.byte_at(cursor + row) ?? 0).float() for row in range(table.rows)]
      }
      cursor = cursor + value_size
      let value_pad = (8 - value_size % 8) % 8
      if cursor + value_pad > frame.len() { fail "history frame is truncated" }
      padding_zero(frame, cursor, value_pad)?
      cursor = cursor + value_pad
      let data = ColumnData(name: column.name, values:, hasBitmap: column.nullable, type: column.type)
      all_columns += [data]
      column_rows += [table.rows]
      columns += [data]
    }
    decoded_tables += [DecodedTable(name: table.name, rows: table.rows, columns: columns)]
  }
  if cursor != frame.len() { fail "trailing bytes in history frame" }
  Ok(decoded_tables)
}

pure subset(left: ColumnData, right: ColumnData?, rows: Int) -> Result[Unit, Error] {
  guard let other = right else { fail "missing dependent point field" }
  if !other.hasBitmap { return Ok(()) }
  let values = left.values
  let others = other.values
  for row in range(rows) {
    if values[row] != null and others[row] == null { fail "inconsistent point presence" }
  }
  Ok(())
}

pure schema_of(kind: Str) -> Result[Map[Str], Error] {
  match kind {
    "summary" => Ok(SUMMARY_SCHEMA)
    "disks" => Ok(DISK_SCHEMA)
    "nets" => Ok(NET_SCHEMA)
    "filesystems" => Ok(FILESYSTEM_SCHEMA)
    "block" => Ok(BLOCK_SCHEMA)
    else => fail "unknown host history kind"
  }
}

pure required_fields(kind: Str) -> Result[List[Str], Error] {
  match kind {
    "summary" => Ok(["atMs", "coverageMs", "partial"])
    "disks" => Ok(["atMs", "readBytesPerSec", "writeBytesPerSec", "readsPerSec", "writesPerSec"])
    "nets" => Ok(["atMs", "rxBytesPerSec", "txBytesPerSec", "rxPacketsPerSec", "txPacketsPerSec", "rxDropsPerSec", "rxErrorsPerSec", "txErrorsPerSec"])
    "filesystems" => Ok(["atMs", "total", "available"])
    "block" => Ok(["atMs", "count", "totalUs", "minUs", "maxUs", "p50Us", "p95Us", "p99Us"])
    else => fail "unknown host history kind"
  }
}

pure last_dot(name: Str) -> Int {
  var last = name.find(".") ?? -1
  var next = name.find(".", last + 1)
  while next != null {
    last = next ?? last
    next = name.find(".", last + 1)
  }
  last
}

pure validate_table(kind: Str, raw: DecodedTable) -> Result[Table, Error] {
  let schema = schema_of(kind)?
  let required = required_fields(kind)?
  var by_name: Map[ColumnData] = {}
  var complete = true
  for column in raw.columns {
    guard let field = schema.get(column.name) else { fail "unknown point field" }
    let expected_type = if field == "number" { "f64" } else { "u8" }
    if column.type != expected_type { fail "invalid point column" }
    if column.hasBitmap { complete = false }
    by_name[column.name] = column
  }
  var times: List[Int] = []
  for column in raw.columns {
    let field = schema.get(column.name)?
    if "." in column.name {
      let dot = last_dot(column.name)
      let parent = column.name[..dot]
      guard let parent_column = by_name.get(parent) ?? null else { fail "missing dependent point field" }
      subset(column, parent_column, raw.rows)?
    }
    if field == "object" {
      for child in REQUIRED_GROUPS.get(column.name) ?? [] {
        let full = column.name + "." + child
        let child_column = by_name.get(full) ?? null
        subset(column, child_column, raw.rows)?
      }
    }
    if column.name == "atMs" {
      if column.hasBitmap {
        for value in column.values {
          guard let found = value else { continue }
          let rounded = found.round()?
          if rounded.float() != found or rounded < 0 or rounded > SAFE_INTEGER { fail "invalid timestamp" }
        }
      } else {
        for value in column.values {
          let found = value ?? 0.0
          let rounded = found.round()?
          if rounded.float() != found or rounded < 0 or rounded > SAFE_INTEGER { fail "invalid timestamp" }
          times += [rounded]
        }
      }
    } else if field == "object" {
      if column.hasBitmap {
        for value in column.values {
          if let found = value { if found != 1.0 { fail "invalid presence value" } }
        }
      } else {
        for value in column.values {
          if (value ?? 0.0) != 1.0 { fail "invalid presence value" }
        }
      }
    } else if field == "boolean" {
      if column.hasBitmap {
        for value in column.values {
          if let found = value { if found != 0.0 and found != 1.0 { fail "invalid boolean value" } }
        }
      } else {
        for value in column.values {
          let found = value ?? 0.0
          if found != 0.0 and found != 1.0 { fail "invalid boolean value" }
        }
      }
    }
  }
  for pair in PAIRED_FIELDS {
    var present = false
    for field in pair { if field in by_name { present = true } }
    if !present { continue }
    for field in pair {
      guard let column = by_name.get(field) ?? null else { fail "missing paired point field" }
      for other in pair {
        if other == field { continue }
        let other_column = by_name.get(other) ?? null
        subset(column, other_column, raw.rows)?
      }
    }
  }
  if raw.rows > 0 {
    for field in required {
      guard let column = by_name.get(field) ?? null else { fail "missing required point field" }
      if column.hasBitmap { fail "missing required point field" }
    }
  }
  var columns: Map[List[Float?]] = {}
  for column in raw.columns {
    columns[column.name] = column.values
  }
  Ok(Table(rows: raw.rows, times:, columns:, complete:))
}

pure parse_window(metadata: Record, kind: Str, host_id: Str) -> Result[WindowFields, Error] {
  let id = metadata.get("hostId")?.require(Str)?
  if id != host_id { fail "history host mismatch" }
  let from_ms = int_field(metadata, "fromMs")?
  let to_ms = int_field(metadata, "toMs")?
  let step_ms = int_field(metadata, "stepMs")?
  if from_ms < 0 or to_ms < 0 or step_ms <= 0 or from_ms > to_ms { fail "invalid history window" }
  if to_ms > SAFE_INTEGER or step_ms > SAFE_INTEGER { fail "invalid history window" }
  let resolution = string_field(metadata, "resolution")?
  if resolution != "raw" and resolution != "1m" and resolution != "1h" { fail "invalid history resolution" }
  let actual_kind = string_field(metadata, "kind")?
  if actual_kind != kind { fail "history kind mismatch" }
  var range_value: Str? = null
  if "range" in metadata {
    let found = string_field(metadata, "range")?
    if found not in RANGES { fail "invalid history range" }
    range_value = found
  }
  Ok(WindowFields(fromMs: from_ms, toMs: to_ms, resolution: resolution, stepMs: step_ms, range: range_value))
}

pure single_history(node: Record, tables: Map[DecodedTable], used_before: List[Str], host_id: Str) -> Result[SingleResult, Error] {
  let form = string_field(node, "form")?
  if form != "points" and form != "series" { fail "invalid history layout" }
  exact_keys(node, ["form", "metadata", "series"], "history node")?
  let metadata = node.get("metadata")?.require(Record)?
  let kind = string_field(metadata, "kind")?
  if kind not in HOST_KINDS { fail "unknown host history kind" }
  if (form == "points") != (kind == "summary") { fail "incorrect point layout" }
  let window = parse_window(metadata, kind, host_id)?
  let raw_series = node.get("series")?.require(List[Any])?
  if form == "points" and raw_series.len() != 1 { fail "invalid summary tables" }
  var series: List[Series] = []
  var used = used_before
  var summary_table = empty_table()
  for raw_entry in raw_series {
    let entry = raw_entry.require(Record)?
    exact_keys(entry, ["metadata", "table"], "series entry")?
    let table_name = string_field(entry, "table")?
    if table_name in used { fail "invalid table reference" }
    guard let raw_table = tables.get(table_name) ?? null else { fail "invalid table reference" }
    used += [table_name]
    let meta = entry.get("metadata")?.require(Record)?
    var id = ""
    var name: Str? = null
    if form == "series" {
      id = string_field(meta, "id")?
      if "name" in meta {
        let found = meta.get("name")?.require(Str)?
        if found == "" { fail "invalid series name" }
        name = found
      }
    }
    let table = validate_table(kind, raw_table)?
    if kind == "summary" { summary_table = table }
    series += [Series(id:, name:, table:)]
  }
  let history = History(kind:, range: window.range, fromMs: window.fromMs, toMs: window.toMs, resolution: window.resolution, stepMs: window.stepMs, table: if kind == "summary" { summary_table } else { empty_table() }, series: if kind == "summary" { [] } else { series })
  Ok(SingleResult(history:, used:))
}

pure parse_totals(value: Any) -> Result[Map[Str], Error] {
  let map = value.require(Record)?
  let allowed = ["diskReadBytes", "diskWriteBytes", "netRxBytes", "netTxBytes"]
  exact_keys(map, allowed, "volume totals")?
  var totals: Map[Str] = {}
  for key in map.keys() {
    let item = map.get(key)?
    let text = item.require(Str)?
    if !rx"\A(0|[1-9][0-9]*)\z".matches(text) { fail "invalid decimal count" }
    totals[key] = text
  }
  Ok(totals)
}

pure parse_volume(value: Any) -> Result[Volume, Error] {
  let map = value.require(Record)?
  exact_keys(map, ["window", "sinceBoot", "boundaryLimited", "uptimeMs"], "volume")?
  let window = parse_totals(map.get("window")?)?
  let since_boot = parse_totals(map.get("sinceBoot")?)?
  let boundary_limited = bool_field(map, "boundaryLimited")?
  var uptime: Str? = null
  if "uptimeMs" in map {
    let text = map.get("uptimeMs")?.require(Str)?
    if !rx"\A(0|[1-9][0-9]*)\z".matches(text) { fail "invalid uptime" }
    uptime = text
  }
  Ok(Volume(window:, sinceBoot: since_boot, boundaryLimited: boundary_limited, uptimeMs: uptime))
}

## Decode and validate one bundled STC1 host history frame.
export pure decode_bundle(frame: Bytes) -> Result[Bundle, Error] {
  if frame.len() < 16 { fail "history frame is truncated" }
  if frame[..4] != b"STC1" { fail "history frame magic is not STC1" }
  let version = bytes.unpack_le(frame, 2, offset: 4)?
  if version != 1 { fail "unsupported history frame version" }
  if bytes.unpack_le(frame, 2, offset: 6)? != 0 { fail "reserved history flags are set" }
  let descriptor_len = bytes.unpack_le(frame, 4, offset: 8)?
  let frame_len = bytes.unpack_le(frame, 4, offset: 12)?
  if descriptor_len > MAX_DESCRIPTOR or frame_len > MAX_FRAME or frame_len != frame.len() { fail "invalid history frame length" }
  if 16 + descriptor_len > frame_len { fail "history frame is truncated" }
  let descriptor_text = frame[16..16 + descriptor_len].utf8()?
  let descriptor = json.decode(descriptor_text)?.require(Record)?
  let tables = parse_tables(descriptor)?
  let metadata = descriptor.get("metadata")?.require(Record)?
  exact_keys(metadata, ["format", "node"], "history metadata")?
  if string_field(metadata, "format")? != "stats-history" { fail "unknown history format" }
  let body_start_raw = 16 + descriptor_len
  let body_start = body_start_raw + (8 - body_start_raw % 8) % 8
  if body_start > frame_len { fail "history frame is truncated" }
  padding_zero(frame, body_start_raw, body_start - body_start_raw)?
  let decoded_tables = decode_payload(frame, tables, body_start)?
  var table_map: Map[DecodedTable] = {}
  for table in decoded_tables { table_map[table.name] = table }
  let node = metadata.get("node")?.require(Record)?
  let form = string_field(node, "form")?
  if form != "bundle" { fail "expected a history bundle" }
  exact_keys(node, ["form", "metadata", "entries"], "bundle node")?
  let bundle_meta = node.get("metadata")?.require(Record)?
  exact_keys(bundle_meta, ["hostId", "volume"], "bundle metadata")?
  let host_id = string_field(bundle_meta, "hostId")?
  var volume: Volume? = null
  if "volume" in bundle_meta { volume = parse_volume(bundle_meta.get("volume")?)? }
  let raw_entries = node.get("entries")?.require(List[Any])?
  var names: List[Str] = []
  var used: List[Str] = []
  var histories: Map[History] = {}
  for raw_entry in raw_entries {
    let entry = raw_entry.require(Record)?
    exact_keys(entry, ["name", "node"], "bundle entry")?
    let name = string_field(entry, "name")?
    if name in names { fail "duplicate history kind" }
    if name not in HOST_KINDS { fail "invalid bundled history kind" }
    names += [name]
    let entry_node = entry.get("node")?.require(Record)?
    let decoded = single_history(entry_node, table_map, used, host_id)?
    used = decoded.used
    let history = decoded.history
    if history.kind != name { fail "history bundle identity or kind mismatch" }
    histories[name] = history
  }
  if used.len() != decoded_tables.len() { fail "unreferenced table" }
  Ok(Bundle(hostId: host_id, histories:, volume:))
}
