##! Per-operation accounting of actual SQLite statements and writes.

## Statement and row counts; SQLite does not report rows read.
export type Rows = {read: Int, written: Int, statements: Int}
type Parameters = List[Union[Int, Float, Str, Bytes, Bool]?]

## Initialize an isolated, non-transactional accounting handle.
export proc initialize(tally: SqliteDb) {
  let _ = tally.execute("CREATE TABLE counts (written INTEGER NOT NULL, statements INTEGER NOT NULL, received INTEGER NOT NULL)")?
  let _ = tally.execute("INSERT INTO counts VALUES (0, 0, 0)")?
}

## Record that authentication and admission reached sample validation.
export proc admit(tally: SqliteDb?, received: Int) {
  if tally != null { let _ = tally.execute("UPDATE counts SET received = ?", [received])? }
}

## Return the number of samples admitted to an operation.
export proc received(tally: SqliteDb) -> Result[Int, Error] {
  tally.query("SELECT received FROM counts")?.rows[0][0].require()?
}

pure empty() -> Rows { Rows(read: 0, written: 0, statements: 0) }

## Return this operation's counters.
export proc snapshot(tally: SqliteDb?) -> Result[Rows, Error] {
  return empty() when tally == null
  let row = sqlite.rows(tally, "SELECT 0 AS read, written, statements FROM counts")?.require(List[Rows])?
  row[0]
}

proc record(tally: SqliteDb, written: Int) {
  let _ = tally.execute("UPDATE counts SET written = written + ?, statements = statements + 1", [written])?
}

proc changes(db: SqliteDb) -> Result[Int, Error] {
  db.query("SELECT total_changes()")?.rows[0][0].require()?
}

## Execute a query and count the attempted statement, including errors.
export proc rows(db: SqliteDb, tally: SqliteDb?, sql: Str, params: Parameters) -> Result[List[Map[Any]], Error] {
  let result = sqlite.rows(db, sql, params)
  if tally != null { record(tally, 0) }
  result?
}

## Execute a write and count all changes, including trigger effects.
export proc execute(db: SqliteDb, tally: SqliteDb?, sql: Str, params: Parameters) -> Result[Int, Error] {
  guard tally != null else { return db.execute(sql, params)? }
  let before = changes(db)?
  let result = db.execute(sql, params)
  let written = changes(db)? - before
  record(tally, written)
  result?
}
