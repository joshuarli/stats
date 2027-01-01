##! Test fixtures for comparing the XSH receiver with the Node service on disk.
use history
use history_frame
use history_window
use node_control

## Frozen receiver clock shared with the Node oracle.
export const NOW = 1793510460000
## Synthetic host provisioned by the Node oracle.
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

## Closed set of operations provided by the Node fixture oracle.
export enum OracleCommand { Setup, History, Seed, Replay, SeedMulti, ReplayMulti, LinuxFrame, LinuxIngest, LinuxReplay }
## Optional system facts encoded by the production Linux fixture.
export enum Facts { Absent, Original, Changed }

type Source = {samples: List[Any], system: Any?}
type Sample = {seq: Str, monoMs: Str, load: Any, mem: Any, disks: Any, nets: Any}
type Latest = {sample: Sample}
type System = {system: Any}
type DeltaRow = {delta: Str}

proc linux_source(facts: Facts) -> Result[Str, Error] {
  let path = if facts == .Absent { p"fixtures/v2/sources/linux-normal.json" } else { p"fixtures/v2/sources/linux-normal-system.json" }
  let text = path.read_text()?
  if facts == .Changed { text.replace("\"hostname\": \"threadripper\"", with: "\"hostname\": \"threadripper-replay\"") } else { text }
}

proc linux_frame(database: Path, facts: Facts) -> Result[Bytes, Error] {
  let frame = node_control.call(.Encode, database, linux_source(facts)?)?
  if facts != .Changed {
    let expected = if facts == .Absent { p"fixtures/v2/frames/linux-normal.stb2" } else { p"fixtures/v2/frames/linux-normal-system.stb2" }
    fail "Node frame differs from golden" unless frame == expected.read_bytes()?
  }
  frame
}

proc linux_sample(database: Path) {
  let source = json.decode(linux_source(.Absent)?)?.require(Source)?
  fail "missing Linux sample controls" if source.samples.len() < 2
  let before = source.samples[-2]
  let expected_raw = source.samples[-1]
  let previous = before.require(Sample)?
  let expected = expected_raw.require(Sample)?
  let result = node_control.call(.Latest, database)?.utf8()?
  let actual = json.decode(result)?.require(Latest)?.sample
  fail "Node latest sample mismatch" unless json.encode(actual.load)? == json.encode(expected.load)? and json.encode(actual.mem)? == json.encode(expected.mem)? and json.encode(actual.disks)? == json.encode(expected.disks)? and json.encode(actual.nets)? == json.encode(expected.nets)?
  let elapsed = expected.monoMs as Int - previous.monoMs as Int
  let input = f"[{json.encode(before)?},{json.encode(expected_raw)?},{elapsed}]"
  let delta = node_control.call(.Delta, database, input)?.utf8()?
  with db = sqlite.open(database, mode: .ReadOnly)? {
    let rows = sqlite.rows(db, "SELECT delta FROM samples WHERE host_id = ? AND seq = ?", [HOST, expected.seq])?.require(List[DeltaRow])?
    fail "Node stored delta mismatch" unless rows.len() == 1 and json.encode(json.decode(rows[0].delta)?)? == json.encode(json.decode(delta)?)?
  }
}

proc ingest(database: Path, frame: Bytes, expected: Str) -> Result[Bytes, Error] {
  let ack = node_control.ingest(database, frame)?
  fail "Node acknowledgment mismatch" unless ack.hex() == expected
  ack
}

proc check_system(database: Path, facts: Facts) {
  let expected = json.decode(linux_source(facts)?)?.require(Source)?.system
  let actual = json.decode(node_control.call(.System, database)?.utf8()?)?.require(System)?.system
  fail "Node system mismatch" unless json.encode(actual)? == json.encode(expected)?
}

proc replay(database: Path, frame: Bytes, first_ack: Str, duplicate_ack: Str, facts: Facts, linux: Bool) -> Result[Bytes, Error] {
  with root = fs.tempdir_in(p".work/tmp")? {
    let reference = setup(root)?
    let initial = if linux and facts != .Absent { linux_frame(reference, .Original)? } else { frame }
    let _ = ingest(reference, initial, first_ack)?
    if linux and facts != .Absent { check_system(reference, .Original) }
    if !linux or facts == .Absent {
      fail "Node reference rows differ before replay" unless snapshot(database)? == snapshot(reference)?
      let before = node_control.history(database)?
      fail "Node reference history differs before replay" unless before == node_control.history(reference)?
      let actual = ingest(database, frame, duplicate_ack)?
      let _ = ingest(reference, frame, duplicate_ack)?
      fail "Node reference rows differ after replay" unless snapshot(database)? == snapshot(reference)?
      fail "Node history changed after duplicate" unless node_control.history(database)? == before
      if linux { linux_sample(database) }
      return actual
    }
    let actual = ingest(database, frame, duplicate_ack)?
    let _ = ingest(reference, frame, duplicate_ack)?
    fail "Node reference rows differ after system replay" unless snapshot(database)? == snapshot(reference)?
    check_system(database, .Changed)
    linux_sample(database)
    fail "Node history differs after system replay" unless node_control.history(database)? == node_control.history(reference)?
    actual
  }?
}

## Run the existing Node receiver against a private fixture database.
export proc oracle(command: OracleCommand, database: Path, facts: Facts = .Absent) -> Result[Bytes, Error] {
  let linux_command = command == .LinuxFrame or command == .LinuxIngest or command == .LinuxReplay
  if facts != .Absent and !linux_command { fail "system facts unsupported for oracle command" }
  match command {
    Setup => { let _ = node_control.call(.Setup, database)?; b"setup: ok\n" },
    History => node_control.history(database)?,
    Seed => { let _ = ingest(database, p"fixtures/v2/frames/minimal.stb2".read_bytes()?, "5354413202010000")?; b"seed: ok\n" },
    Replay => { let _ = replay(database, p"fixtures/v2/frames/minimal.stb2".read_bytes()?, "5354413202010000", "5354413202000100", .Absent, false)?; b"replay: ok\n" },
    SeedMulti => { let _ = ingest(database, p"fixtures/v2/frames/partial-acceptance.stb2".read_bytes()?, "53544132020200020101808080808080801001")?; b"seed-multi: ok\n" },
    ReplayMulti => { let _ = replay(database, p"fixtures/v2/frames/partial-acceptance.stb2".read_bytes()?, "53544132020200020101808080808080801001", "53544132020002020101808080808080801001", .Absent, false)?; b"replay-multi: ok\n" },
    LinuxFrame => linux_frame(database, facts)?,
    LinuxIngest => {
      let ack = linux_frame(database, facts)? |> ingest(database, _, "5354413202020000")?
      linux_sample(database)
      ack
    },
    LinuxReplay => {
      let mode: Facts = if facts == .Absent { .Absent } else { .Changed }
      linux_frame(database, mode)? |> replay(database, _, "5354413202020000", "5354413202000200", mode, true)?
    },
  }
}

## Create and migrate an isolated database using the production schema.
export proc setup(root: FsRoot) -> Result[Path, Error] {
  let dir = root.host_path()?
  node_control.prepare_token(dir)
  let database = dir / "host.db"
  let _ = oracle(.Setup, database)?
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
