use fixture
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

test oracle_keeps_fixture_command_output_and_replay_checks {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let dir = scratch.host_path()?
    node_control.prepare_token(dir)
    let db = dir / "host.db"
    assert fixture.oracle("setup", db)? == b"setup: ok\n"
    assert fixture.oracle("seed", db)? == b"seed: ok\n"
    assert fixture.oracle("replay", db)? == b"replay: ok\n"
    assert fixture.oracle("not-a-command", db) is Err(_)
    assert fixture.oracle("history", db, .Original) is Err(_)
  }
}
