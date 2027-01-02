use fixture
use history_window
use node_control

test control_creates_exclusively_and_refuses_unsafe_paths {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let dir = scratch.host_path()?
    let token = dir / "token"
    let db = dir / "host.db"
    token.write("nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", mode: 0o600)
    let _ = node_control.call(.Setup, db)?
    assert node_control.call(.Setup, db) is Err(_)
    assert node_control.call(.History, db) is Ok(_)
    let escaped = dir / "link.db"
    escaped.symlink(to: db)
    assert node_control.call(.History, escaped) is Err(_)
    let escape_dir = dir / "outside"
    escape_dir.symlink(to: p"/etc")
    assert node_control.call(.Setup, escape_dir / "stats-fixture.sqlite") is Err(_)
    token.write("not-a-synthetic-token", mode: 0o600)
    assert node_control.call(.History, db) is Err(_)
    token.write("nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", mode: 0o644)
    assert node_control.call(.History, db) is Err(_)
    token.unlink()
    token.symlink(to: db)
    assert node_control.call(.History, db) is Err(_)
    assert node_control.prepare_token(dir) is Err(_)
    assert db.is_file()?
  }
  assert node_control.call(.Setup, p"/etc/stats-fixture.sqlite") is Err(_)
  assert node_control.prepare_token(p"/etc") is Err(_)
}

test oracle_commands_are_closed_and_reject_unsupported_facts {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let dir = scratch.host_path()?
    node_control.prepare_token(dir)
    let db = dir / "host.db"
    assert fixture.oracle(.Setup, db)? == b"setup: ok\n"
    assert fixture.oracle(.Seed, db)? == b"seed: ok\n"
    assert fixture.oracle(.Replay, db)? == b"replay: ok\n"
    assert fixture.oracle(.History, db, .Original) is Err(_)
  }
}

test history_control_preserves_response_and_closed_query {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    let hour = node_control.history_response(database, .Hour, fixture.NOW)?
    assert hour.status == 200 and hour.media == "application/vnd.stats.history.v1"
    assert hour.body == node_control.history(database)?
    let six = node_control.history_response(database, .SixHours, fixture.NOW)?
    let shifted = node_control.history_response(database, .SixHours, fixture.NOW + 15000)?
    assert six.status == 200 and six.media == hour.media
    assert shifted.status == 200 and shifted.body != six.body
    let missing = node_control.history_response(database, .Day, fixture.NOW, host: .Missing)?
    assert missing.status == 404 and !missing.body.is_empty()
    for input in [
      r"""{"range":"12h","host":"h_0123456789abcdef0123456789abcdef"}""",
      r"""{"range":"1h","host":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}""",
      r"""{"range":"1h","host":"h_0123456789abcdef0123456789abcdef","extra":1}""",
      "not json"
    ] { assert node_control.call(.History, database, input, fixture.NOW) is Err(_) }
  }
}
