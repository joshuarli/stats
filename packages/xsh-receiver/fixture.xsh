##! Test fixtures for comparing the XSH receiver with the Node service on disk.

## Frozen receiver clock shared with the Node oracle.
export const NOW = 1793510460000
## Synthetic host provisioned by the Node oracle.
export const HOST = "h_0123456789abcdef0123456789abcdef"
## Synthetic bearer token for the local fixture only.
export const TOKEN = "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

## Rows that either writer may change in the shared database.
export type Snapshot = {hosts: Str, samples: Str, versions: Str, rollups: Str, pending: Str, systems: Str}

## Optional system facts encoded by the production Linux fixture.
export enum Facts { Absent, Original, Changed }

## Run the existing Node receiver against a private fixture database.
export proc oracle(command: Str, database: Path, facts: Facts = .Absent) -> Result[Bytes, Error] {
  let token_file = database.parent() / "token"
  let args = match facts { Absent => [], Original => ["--system"], Changed => ["--changed-system"] }
  let result = run.capture --bytes node packages/xsh-receiver/oracle/oracle.ts $command $database $token_file @args
  if !result.status.ok { fail "Node oracle failed" }
  Ok(result.stdout)
}

## Create and migrate an isolated database using the production schema.
export proc setup(root: FsRoot) -> Result[Path, Error] {
  let dir = root.host_path()?
  let token_file = dir / "token"
  token_file.write(TOKEN, mode: 0o600)
  let database = dir / "host.db"
  let _ = oracle("setup", database)?
  Ok(database)
}

## Take a stable dump of the committed receiver rows.
export proc snapshot(database: Path) -> Result[Snapshot, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    let hosts = json.encode(sqlite.rows(db, "SELECT * FROM hosts ORDER BY host_id")?)?
    let samples = json.encode(sqlite.rows(db, "SELECT * FROM samples ORDER BY host_id, boot_id, seq")?)?
    let versions = json.encode(sqlite.rows(db, "SELECT * FROM host_history_versions ORDER BY host_id")?)?
    let rollups = json.encode(sqlite.rows(db, "SELECT * FROM rollups ORDER BY host_id, resolution, bucket_ms")?)?
    let pending = json.encode(sqlite.rows(db, "SELECT * FROM rollup_pending_hours ORDER BY host_id, hour_ms")?)?
    let systems = json.encode(sqlite.rows(db, "SELECT * FROM host_system ORDER BY host_id")?)?
    Snapshot(hosts:, samples:, versions:, rollups:, pending:, systems:)
  }
}
