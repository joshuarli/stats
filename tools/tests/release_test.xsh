use release

const SCRIPT = p".github/workflows/scripts/release-sums.xsh"

test merge_replaces_same_names_keeps_others_and_sorts {
  let published = "old  stats-a\nkept  stats-menu-bar-1\n\n"
  assert release.merge(published, {"stats-a": "new", "install.xsh": "i"}) == "i  install.xsh\nnew  stats-a\nkept  stats-menu-bar-1\n"
  assert release.merge("", {x: "d"}) == "d  x\n"
}

type Outcome = {ok: Bool, requested: Str}

proc sums(status: Int, body: Str, dir: Path) -> Result[Outcome, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  defer { let _ = listener.close() }
  let plan = process.command_argv("xsh", ["xsh", SCRIPT.display(), "--", dir.display(), "v1.2.3"], env: {GITHUB_REPOSITORY: "owner/repo", GITHUB_SERVER_URL: f"http://127.0.0.1:{listener.port}"})
  let child = process.spawn_duplex(plan, lifetime: 30s)?
  let connection = listener.accept(timeout: 20s)?
  let head = connection.recv(4096, timeout: 20s)?.decode_lossy()
  connection.send(bytes.from_text(f"HTTP/1.1 {status} X\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"), timeout: 5s)?
  connection.close()
  while child.read_stdout(4096, timeout: 20s)? != null {}
  let done = wait child?
  Ok({ok: done.ok, requested: head.lines()[0]})
}

test release_sums_hash_the_assets_and_keep_published_lines {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    (dir / "stats-x").write("abc")
    (dir / "SHA256SUMS").write("stale")
    let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let merged = sums(200, "1111  stats-menu-bar-1\n2222  stats-x\n", dir)?
    assert merged.ok
    assert merged.requested == "GET /owner/repo/releases/download/v1.2.3/SHA256SUMS HTTP/1.1"
    assert (dir / "SHA256SUMS").read_text()? == f"1111  stats-menu-bar-1\n{digest}  stats-x\n"
    assert sums(404, "", dir)?.ok
    assert (dir / "SHA256SUMS").read_text()? == f"{digest}  stats-x\n"
    assert !sums(503, "", dir)?.ok
    assert (dir / "SHA256SUMS").read_text()? == f"{digest}  stats-x\n"
  }?
}
