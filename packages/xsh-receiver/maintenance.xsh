##! Enforce the installation maintenance fence in the caller's SQLite transaction.
use meter

enum State: Str { Fenced = "fenced", Importing = "importing" }
type Row = {state: State}
## Maintenance denial classified by the stored state.
export error Denied = Importing | Fenced

## Reads the fence on the same transaction snapshot as the protected operation.
export proc check(db: SqliteDb, write: Bool, tally: SqliteDb? = null) -> Result[Unit, Error] {
  let rows = meter.rows(db, tally, "SELECT state FROM stats_maintenance WHERE id = 1", [])?.require(List[Row])?
  if !rows.is_empty() {
    return Err(Denied.Importing("an import is in progress")) when rows[0].state == .Importing
    return Err(Denied.Fenced("writes are paused for maintenance")) when write
  }
}
