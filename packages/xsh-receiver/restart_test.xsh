use fixture
use storage
use wire

proc retry_minimal(database: Path) {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let first = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  assert wire.ack(first.accepted, first.duplicates, first.rejected)? == b"STA2\x02\x01\x00\x00"
  let second = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  assert wire.ack(second.accepted, second.duplicates, second.rejected)? == b"STA2\x02\x00\x01\x00"
  assert storage.history(database, fixture.HOST)?.len() == 1
  let expected = json.decode(p"packages/xsh-receiver/fixtures/node/restart_test/minimal_retried.json".read_text()?)?.require(fixture.Snapshot)?
  assert fixture.snapshot(database)? == expected
}

test interrupted_synthetic_xsh_transaction_rolls_back_before_node_retry {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let database = fixture.setup(root)?
    let before = fixture.snapshot(database)?
    let script = dir / "interrupted.xsh"
    let marker = dir / "in-transaction"
    script.write(r"""
proc main(...args: List[Str]) {
  with db = sqlite.open(Path(args[0]), mode: .ReadWrite)? {
    db.begin(mode: .Immediate)
    let _ = db.execute("UPDATE hosts SET window_count = 99 WHERE host_id = 'h_0123456789abcdef0123456789abcdef'")?
    let _ = db.execute("INSERT INTO host_history_versions (host_id, version) VALUES ('h_0123456789abcdef0123456789abcdef', 99)")?
    assert db.in_transaction()?
    Path(args[1]).write("uncommitted")
    process.kill(process.current_pid()?, "KILL")
  }?
}
""")
    let child = run.capture --text xsh $script -- $database $marker
    assert child.status.signaled() and child.status.signal_number()? == 9
    assert marker.exists()?, child.stderr
    assert marker.read_text()? == "uncommitted"
    assert fixture.snapshot(database)? == before
    retry_minimal(database)
  }
}

test interrupted_synthetic_node_transaction_rolls_back_before_xsh_retry {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let database = dir / "stats.sqlite"
    p"packages/xsh-receiver/fixtures/node/setup.sqlite".copy(to: database)?
    let before = fixture.snapshot(database)?
    let journal = fp"{database}-journal"
    p"packages/xsh-receiver/fixtures/node/restart_test/node_crash.sqlite-journal".copy(to: journal)?
    assert journal.exists()?
    assert fixture.snapshot(database)? == before
    retry_minimal(database)
  }
}
