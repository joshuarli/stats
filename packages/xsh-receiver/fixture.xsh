##! Shared test fixtures for receiver databases, snapshots and history reads.
use history
use history_frame
use history_window

## Frozen receiver clock shared with the recorded Node reference.
export const NOW = 1793510460000
## Synthetic host provisioned in the recorded fixture database.
export const HOST = "h_0123456789abcdef0123456789abcdef"
## Synthetic bearer token for the local fixture only.
export const TOKEN = "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

## Compare named history responses on a known fixture clock.
export proc read_history(database: Path, host_id: Str, now_ms: Int, range: history_window.Range = .Hour, with_devices = false) -> Result[Bytes, Error] {
  guard let window = history_window.select(f"{range}", null, null, now_ms) else { fail "invalid history clock" }
  let selection: history.Selection = if with_devices { .Bundle([.Summary, .Disks, .Nets, .Filesystems], false) } else { .Single(.Summary) }
  history.read(database, host_id, now_ms, window, selection)
}

## Rows that either writer may change in the shared database.
export type Snapshot = {hosts: Str, samples: Str, versions: Str, rollups: Str, pending: Str, systems: Str}

## Create and migrate an isolated database from the recorded Node schema and host.
export proc setup(root: FsRoot) -> Result[Path, Error] {
  let dir = root.host_path()?
  let database = dir / "host.db"
  p"packages/xsh-receiver/fixtures/node/setup.sqlite".copy(to: database)?
  (dir / "token").write(TOKEN, mode: 0o600)
  database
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
