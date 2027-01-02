##! Shared next-retention alarm for request workers and the scheduler worker.
# Offsets 216..227 are unused in the 256-byte .stats-server-state file owned by xsh-server.
const OFF_ALARM_LO = 216
const OFF_ALARM_HI = 220
const OFF_ALARM_VALID = 224
const STATE_NAME = ".stats-server-state"
const STATE_BYTES = 256
const U32 = 4294967296

type FileRow = {file: Str}
## Whether the server state file exists and its stored alarm value.
export type AlarmReading = {known: Bool, at_ms: Int?}

proc state_file(db: SqliteDb) -> Result[Path?, Error] {
  let rows = sqlite.rows(db, "SELECT file FROM pragma_database_list WHERE name = 'main'")?.require(List[FileRow])?
  if rows.is_empty() or rows[0].file == "" { return Ok(null) }
  let database = fp"{rows[0].file}"
  Ok(database.parent() / STATE_NAME)
}

## Publish the next retention alarm time, or null when no alarm is armed.
export proc write(db: SqliteDb, value: Int?) -> Result[Unit, Error] {
  guard let path = state_file(db)? else { return Ok(()) }
  guard path.exists() ?? false else { return Ok(()) }
  with file = fs.open_file(path, writable: true, create: false)? {
    with map = fs.map_shared(file, STATE_BYTES)? {
      if let at = value {
        let clamped = if at < 0 { 0 } else { at }
        let low: UInt = (clamped % U32) as UInt
        let high: UInt = (clamped / U32) as UInt
        map.store_u32(offset: OFF_ALARM_LO as UInt, value: low, order: .Release)?
        map.store_u32(offset: OFF_ALARM_HI as UInt, value: high, order: .Release)?
        map.store_u32(offset: OFF_ALARM_VALID as UInt, value: 1 as UInt, order: .Release)
      } else {
        map.store_u32(offset: OFF_ALARM_VALID as UInt, value: 0 as UInt, order: .Release)
      }
    }
  }?
  Ok(())
}

## Read the shared alarm; known is false when this database has no server state file.
export proc read(db: SqliteDb) -> Result[AlarmReading, Error] {
  guard let path = state_file(db)? else { return Ok(AlarmReading(known: false, at_ms: null)) }
  guard path.exists() ?? false else { return Ok(AlarmReading(known: false, at_ms: null)) }
  let reading = with file = fs.open_file(path, writable: true, create: false)? {
    with map = fs.map_shared(file, STATE_BYTES)? {
      let valid: Int = map.load_u32(offset: OFF_ALARM_VALID as UInt, order: .Acquire)?
      if valid == 0 {
        AlarmReading(known: true, at_ms: null)
      } else {
        let low: Int = map.load_u32(offset: OFF_ALARM_LO as UInt, order: .Acquire)?
        let high: Int = map.load_u32(offset: OFF_ALARM_HI as UInt, order: .Acquire)?
        AlarmReading(known: true, at_ms: high * U32 + low)
      }
    }?
  }?
  Ok(reading)
}
