use helper as h

const COMMIT = "0123456789abcdef0123456789abcdef01234567"
const LIVE = "cafe00000001"
const PREVIOUS = "b55d8838237c"
const DIGEST_OBJECTS = ["observe_frame_digest_delete", "observe_frame_digest_insert", "observe_frame_digests"]
const LOG_FUNCTION = r"""log() { name=$1; shift; { printf '%s' "$name"; for arg; do printf ' [%s]' "$arg"; done; printf '\n'; } >> "$STUB_LOG"; }
"""
const STATUS_CALL = "iac [status] [stats:production] [--json]"
const ROLLBACK_CALL = "iac [rollback] [stats:production] [b55d8838237c] [--yes]"

type CountRow = {n: Int}
type DigestRow = {name: Str}
type RollbackResult = {code: Int, stderr: Str, stdout: Str, calls: List[Str], stores: List[Path]}
type RollbackOptions = {args: List[Str], status: Str, status_stopped: Str, status_after: Str, fail_rollback: Str, ancestor: Bool, known: Bool, hold: Bool, drop_script: Bool}
type Fixture = {data: Path, stores: List[Path]}
type CaseRow = {name: Str, options: RollbackOptions, message: Str, code: Int}

proc lines_or_empty(path: Path) -> List[Str] {
  match path.read_lines() {
    Ok(lines) => lines
    Err(_) => []
  }
}

proc digest_objects(path: Path) -> List[Str] {
  let result = with db = sqlite.open(path, mode: .ReadOnly)? {
    let rows = sqlite.rows(db, "SELECT name FROM sqlite_master WHERE name LIKE 'observe_frame_digest%' ORDER BY name")?.require(List[DigestRow])?
    var names: List[Str] = []
    for row in rows {
      names += [row.name]
    }
    names
  }?
  return result
}

proc table_count(path: Path, table: Str) -> Int {
  let result = with db = sqlite.open(path, mode: .ReadOnly)? {
    let rows = sqlite.rows(db, f"SELECT count(*) AS n FROM {table}")?.require(List[CountRow])?
    rows[0].n
  }?
  return result
}

proc digest_count(path: Path) -> Int {
  let result = with db = sqlite.open(path, mode: .ReadOnly)? {
    let rows = sqlite.rows(db, "SELECT count(*) AS n FROM observe_frame_digests")?.require(List[CountRow])?
    rows[0].n
  }?
  return result
}

proc copy_fixture(ctx, name: Str) -> Fixture {
  let directory = test.temp_dir(ctx, name: name)?
  let data = directory / "data"
  data.mkdir()?
  let _ = fs.copy_tree(p"deploy/tests/fixtures/rollback-data", data, overwrite: true, follow_symlinks: true)?
  let stores = [data / "stats.sqlite.observe/stuff.sqlite", data / "stats.sqlite.observe/stats.sqlite"]
  return {data: data, stores: stores}
}

proc run_drop(ctx, data: Path) -> h.Outcome {
  return h.run_script(ctx.xsh_bin, p"deploy/native/drop-frame-digests.xsh", [], {STATS_DATA_DIR: data.display()}, p".", b"")?
}

proc status_doc(rollback_to: Str?, in_progress: Str?, healthy: Bool) -> Str {
  let rb = if rollback_to == null { "null" } else { "\"" + (rollback_to ?? "") + "\"" }
  let ip = in_progress ?? "null"
  let he = if healthy { "true" } else { "false" }
  return "{\"release\":\"" + LIVE + "\",\"healthy\":" + he + ",\"rollback_to\":" + rb + ",\"recorded_releases\":[\"" + PREVIOUS + "\",\"3121f2890777\",\"" + LIVE + "\"],\"in_progress\":" + ip + "}"
}

proc rollback_run(ctx, options: RollbackOptions) -> RollbackResult {
  let fixture = copy_fixture(ctx, "rollback")
  let directory = fixture.data.parent()
  let tree = directory / "tree"
  let bin = directory / "bin"
  let iac_root = directory / "iac"
  let log = directory / "calls"
  for path in [tree / "deploy/native", bin, iac_root / "bin"] {
    path.mkdir()?
  }
  for name in ["deploy.xsh", "guest-ssh.xsh", "drop-frame-digests.xsh"] {
    continue when name == "drop-frame-digests.xsh" and !options.drop_script
    h.copy_file(p"deploy/native" / name, tree / "deploy/native" / name)
  }
  log.write("")?
  h.install_stub(bin, "git", LOG_FUNCTION + r"""case "$*" in
  "rev-parse --show-toplevel") printf '%s\n' "$STUB_ROOT" ;;
  "rev-parse --verify --quiet "*) log git "$@"; [ -n "${STUB_KNOWN:-}" ] || exit 1; printf '%s\n' "$STUB_COMMIT" ;;
  "merge-base --is-ancestor "*) log git "$@"; [ -n "${STUB_ANCESTOR:-}" ] ;;
  *) echo "unexpected git $*" >&2; exit 1 ;;
esac
""")
  h.install_stub(bin, "rc-service", LOG_FUNCTION + r"""log rc-service "$@"
[ "$2" != stop ] || : > "$STUB_LOG.stopped"
""")
  h.install_stub(bin, "doas", "shift 2; exec \"$@\"\n")
  h.install_stub(iac_root / "bin", "iac", LOG_FUNCTION + r"""log iac "$@"
case "$1" in
  status)
    if [ -f "$STUB_LOG.rolled" ]; then printf '%s\n' "${STUB_STATUS_AFTER:-$STUB_STATUS}"
    elif [ -f "$STUB_LOG.stopped" ]; then printf '%s\n' "${STUB_STATUS_STOPPED:-$STUB_STATUS}"
    else printf '%s\n' "$STUB_STATUS"; fi ;;
  rollback)
    : > "$STUB_LOG.rolled"
    if [ -n "${STUB_FAIL_ROLLBACK:-}" ]; then echo "simulated iac refusal" >&2; exit "$STUB_FAIL_ROLLBACK"; fi ;;
  stats-guest) sh -c "${2#--guest-command=}" ;;
esac
""")
  let env: Record = {
    PATH: h.tool_path(bin),
    IAC_ROOT: iac_root.display(),
    STUB_ROOT: tree.display(),
    STUB_COMMIT: COMMIT,
    STUB_LOG: log.display(),
    STUB_STATUS: options.status,
    STUB_STATUS_STOPPED: options.status_stopped,
    STUB_STATUS_AFTER: options.status_after,
    STUB_FAIL_ROLLBACK: options.fail_rollback,
    STATS_GUEST_DATA_DIR: fixture.data.display(),
    STUB_KNOWN: if options.known { "1" } else { "" },
    STUB_ANCESTOR: if options.ancestor { "1" } else { "" },
  }
  var holder: SqliteDb? = null
  if options.hold {
    let db = sqlite.open(fixture.stores[0], mode: .ReadWrite)?
    let _ = sqlite.rows(db, "PRAGMA locking_mode = EXCLUSIVE")?
    db.begin(mode: .Immediate)?
    holder = db
  }
  let result = h.run_script(ctx.xsh_bin, tree / "deploy/native/deploy.xsh", options.args, env, p".", b"")?
  if let db = holder {
    let _ = db.rollback()
    let _ = db.close()
  }
  var calls: List[Str] = collect {
    for line in lines_or_empty(log) {
      if line.starts_with("iac [stats-guest] [--guest-command=") {
        yield if "rc-service" in line { "guest rc-service" } else { "guest drop" }
      } else {
        yield line
      }
    }
  }
  return RollbackResult(code: result.code, stderr: result.stderr, stdout: result.stdout, calls: calls, stores: fixture.stores)
}

proc make_options(args: List[Str], status_text: Str) -> RollbackOptions {
  return RollbackOptions(
    args: args,
    status: status_text,
    status_stopped: status_doc(PREVIOUS, null, false),
    status_after: "",
    fail_rollback: "",
    ancestor: false,
    known: true,
    hold: false,
    drop_script: true,
  )
}

proc defaults(args: List[Str]) -> RollbackOptions {
  return make_options(args, status_doc(PREVIOUS, null, true))
}

test drop_frame_digests_drops_every_store_and_keeps_frames { |ctx|
  let fixture = copy_fixture(ctx, "drop-digests")
  for store in fixture.stores {
    assert digest_objects(store) == DIGEST_OBJECTS
    assert digest_count(store) == 2
  }
  let result = run_drop(ctx, fixture.data)
  assert result.code == 0, result.stderr
  let lines = result.stdout.trim().split("\n")
  let reports: List[Map[Any]] = collect {
    for line in lines {
      yield json.decode(line)?.require(Map[Any])?
    }
  }
  assert reports.len() == 3
  var stores: List[Str] = []
  var dropped: List[List[Str]] = []
  for report in reports {
    assert report.get("event")?.require(Str)? == "frame_digests_dropped"
    let store_path = Path(report.get("store")?.require(Str)?)
    stores += [store_path.relative_to(fixture.data).display()]
    dropped += [report.get("dropped")?.require(List[Str])?]
  }
  assert stores == ["stats.sqlite", "stats.sqlite.observe/stats.sqlite", "stats.sqlite.observe/stuff.sqlite"]
  assert dropped == [[], DIGEST_OBJECTS, DIGEST_OBJECTS]
  for store in fixture.stores {
    assert digest_objects(store).is_empty()
    assert table_count(store, "observe_interval_frames") == 2
  }
  let again = run_drop(ctx, fixture.data)
  assert again.code == 0, again.stderr
  for line in again.stdout.trim().split("\n") {
    assert json.decode(line)?.require(Map[Any])?.get("dropped")?.require(List[Str])? == []
  }
}

test drop_frame_digests_refuses_while_a_store_is_in_use { |ctx|
  let fixture = copy_fixture(ctx, "drop-in-use")
  with holder = sqlite.open(fixture.stores[1], mode: .ReadWrite)? {
    let _ = sqlite.rows(holder, "PRAGMA locking_mode = EXCLUSIVE")?
    holder.begin(mode: .Immediate)?
    let result = run_drop(ctx, fixture.data)
    assert result.code == 2
    assert rx"observe/stats\.sqlite is in use; stop the server first".matches(result.stderr)
    assert digest_objects(fixture.stores[0]) == DIGEST_OBJECTS
  }
}

test rollback_to_older_release_stops_drops_then_rolls_back { |ctx|
  let outcome = rollback_run(ctx, defaults(["--rollback"]))
  assert outcome.code == 0, outcome.stderr
  assert outcome.calls == [
    STATUS_CALL,
    f"git [rev-parse] [--verify] [--quiet] [{PREVIOUS}^{{commit}}]",
    "git [merge-base] [--is-ancestor] [722d6e1b25f12d2dad63d82f063c55a1358efe68] [" + COMMIT + "]",
    "guest rc-service",
    "rc-service [stats-node.main] [stop]",
    "guest drop",
    ROLLBACK_CALL,
  ]
  for store in outcome.stores {
    assert digest_objects(store).is_empty()
  }
}

test rollback_to_release_that_keeps_digests_changes_no_store { |ctx|
  var options = defaults(["--rollback"])
  options.ancestor = true
  let outcome = rollback_run(ctx, options)
  assert outcome.code == 0, outcome.stderr
  assert [line for line in outcome.calls if line.starts_with("guest") or line.starts_with("rc-service")].is_empty()
  assert outcome.calls[outcome.calls.len() - 1] == ROLLBACK_CALL
  for store in outcome.stores {
    assert digest_objects(store) == DIGEST_OBJECTS
  }
}

test named_release_normalizes_prefix_and_unknown_counts_as_older { |ctx|
  var options = defaults(["--rollback", "stats-node-3121f2890777"])
  options.known = false
  let outcome = rollback_run(ctx, options)
  assert outcome.code == 0, outcome.stderr
  assert outcome.calls[0] == STATUS_CALL
  assert [line for line in outcome.calls if line.starts_with("iac [status]")].len() == 1
  assert [line for line in outcome.calls if "merge-base" in line].is_empty()
  assert outcome.calls[outcome.calls.len() - 1] == "iac [rollback] [stats:production] [3121f2890777] [--yes]"
  for store in outcome.stores {
    assert digest_objects(store).is_empty()
  }
}

test refused_preconditions_change_nothing { |ctx|
  let interrupted = "{\"run\":\"r1\",\"steps\":[\"locked\"]}"
  let cases: List[CaseRow] = [
    CaseRow(name: "no previous", options: make_options(["--rollback"], status_doc(null, null, true)), message: "no verified previous release", code: 1),
    CaseRow(name: "no verified record", options: defaults(["--rollback", "aaaaaaaaaaaa"]), message: "no verified record of release aaaaaaaaaaaa", code: 1),
    CaseRow(name: "already live", options: defaults(["--rollback", LIVE]), message: "already the live release", code: 1),
    CaseRow(name: "already live prefixed", options: defaults(["--rollback", "stats-node-" + LIVE]), message: "already the live release", code: 1),
    CaseRow(name: "interrupted", options: make_options(["--rollback"], status_doc(PREVIOUS, interrupted, true)), message: "interrupted run", code: 1),
    CaseRow(name: "short", options: defaults(["--rollback", "b55d88"]), message: "invalid release", code: 2),
    CaseRow(name: "capitals", options: defaults(["--rollback", "B55D8838237C"]), message: "invalid release", code: 2),
    CaseRow(name: "dash", options: defaults(["--rollback", "-b55d8838237"]), message: "invalid release", code: 2),
    CaseRow(name: "shell syntax", options: defaults(["--rollback", "a b;c"]), message: "invalid release", code: 2),
  ]
  for item in cases {
    let outcome = rollback_run(ctx, item.options)
    assert outcome.code == item.code, f"{item.name}: {outcome.stderr}"
    assert item.message in outcome.stderr
    assert outcome.calls == [STATUS_CALL]
    for store in outcome.stores {
      assert digest_objects(store) == DIGEST_OBJECTS
    }
  }
}

test unreadable_drop_script_stops_nothing { |ctx|
  var options = defaults(["--rollback"])
  options.drop_script = false
  let outcome = rollback_run(ctx, options)
  assert outcome.code == 1
  assert "cannot read drop-frame-digests.xsh" in outcome.stderr
  assert [call for call in outcome.calls if "guest" in call or "[rollback]" in call].is_empty()
  for store in outcome.stores {
    assert digest_objects(store) == DIGEST_OBJECTS
  }
}

test unreadable_status_stops_nothing { |ctx|
  var options = defaults(["--rollback"])
  options.status = "not json"
  let outcome = rollback_run(ctx, options)
  assert outcome.code != 0
  assert outcome.calls == [STATUS_CALL]
  for store in outcome.stores {
    assert digest_objects(store) == DIGEST_OBJECTS
  }
}

test refusal_after_drop_restarts_receiver_and_exits_iac_status { |ctx|
  var options = defaults(["--rollback"])
  options.fail_rollback = "4"
  options.status_after = status_doc(PREVIOUS, null, false)
  let outcome = rollback_run(ctx, options)
  assert outcome.code == 4
  let tail = outcome.calls[outcome.calls.len() - 4..]
  assert tail == [ROLLBACK_CALL, STATUS_CALL, "guest rc-service", "rc-service [stats-node.main] [start]"]
  assert "iac rollback exited 4" in outcome.stderr
  assert "checking iac status (up to ~5 min)" in outcome.stderr
  assert "started again" in outcome.stderr
  for store in outcome.stores {
    assert digest_objects(store).is_empty()
  }
}

test refusal_after_drop_checks_status_before_restart { |ctx|
  let interrupted = "{\"run\":\"r1\",\"steps\":[\"stopped\"]}"
  var stopped = defaults(["--rollback"])
  stopped.fail_rollback = "4"
  stopped.status_after = status_doc(PREVIOUS, interrupted, false)
  let blocked = rollback_run(ctx, stopped)
  assert blocked.code == 4
  assert [line for line in blocked.calls if line == "rc-service [stats-node.main] [start]"].is_empty()
  assert "checking iac status (up to ~5 min)" in blocked.stderr
  assert "interrupted run" in blocked.stderr
  assert "iac settle stats:production" in blocked.stderr
  var healthy = defaults(["--rollback"])
  healthy.fail_rollback = "4"
  healthy.status_after = status_doc(PREVIOUS, null, true)
  let started = rollback_run(ctx, healthy)
  assert started.code == 4
  assert started.calls[started.calls.len() - 1] == "rc-service [stats-node.main] [start]"
}

test refusal_for_release_keeping_digests_never_touches_receiver { |ctx|
  var options = defaults(["--rollback"])
  options.ancestor = true
  options.fail_rollback = "4"
  let outcome = rollback_run(ctx, options)
  assert outcome.code == 4
  assert [line for line in outcome.calls if line.starts_with("guest") or line.starts_with("rc-service")].is_empty()
  assert "stores were not changed" in outcome.stderr
  for store in outcome.stores {
    assert digest_objects(store) == DIGEST_OBJECTS
  }
}

test store_in_use_stops_before_iac_rollback_and_restarts_receiver { |ctx|
  var options = defaults(["--rollback"])
  options.hold = true
  let outcome = rollback_run(ctx, options)
  assert outcome.code == 1
  assert "is in use; stop the server first" in outcome.stderr
  assert "iac rollback did not run" in outcome.stderr
  assert [line for line in outcome.calls if line.starts_with("iac [rollback]")].is_empty()
  let tail = outcome.calls[outcome.calls.len() - 3..]
  assert tail == ["guest drop", "guest rc-service", "rc-service [stats-node.main] [start]"]
  for store in outcome.stores {
    assert digest_objects(store) == DIGEST_OBJECTS
  }
}
