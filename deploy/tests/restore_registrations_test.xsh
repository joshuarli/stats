use helper as h

type CountRow = {n: Int}

proc setup(db_path: Path) {
  with db = sqlite.open(db_path)? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, name TEXT NOT NULL, token_hash TEXT NOT NULL, created_at_ms INTEGER NOT NULL)")?
    let _ = db.execute("CREATE TABLE services (name TEXT PRIMARY KEY, token_hash TEXT NOT NULL, ingest_token_hash TEXT, host_ids TEXT NOT NULL, health_url TEXT, unit TEXT, created_at_ms INTEGER NOT NULL)")?
  }
}

proc sha(value: Str) -> Str {
  return hash.sha256(bytes.from_text(value)).hex()
}

test restores_verifiers_without_receiving_a_token { |ctx|
  let directory = test.temp_dir(ctx, name: "restore")?
  setup(directory / "stats.sqlite")
  let input = directory / "registrations.json"
  let host = "h_0123456789abcdef0123456789abcdef"
  input.write(json.encode({
    hosts: [{hostId: host, name: "alpha", tokenSha256: sha("host-token")}],
    services: [{name: "svc", hostIds: [host], deployTokenSha256: sha("deploy-token"), healthUrl: "https://svc.example/healthz"}],
  })?)?
  let result = h.run_script(ctx.xsh_bin, p"deploy/node/restore-registrations.xsh", [directory.display(), input.display(), "test"], {}, p".", b"")?
  assert result.code == 0, result.stderr
  with db = sqlite.open(directory / "stats.sqlite", mode: .ReadOnly)? {
    let hosts = sqlite.rows(db, "SELECT token_hash FROM hosts")?
    assert hosts[0].get("token_hash")?.require(Str)? == sha("host-token")
    let services = sqlite.rows(db, "SELECT token_hash, ingest_token_hash FROM services")?
    assert services[0].get("token_hash")?.require(Str)? == sha("deploy-token")
    assert services[0].get("ingest_token_hash")? == null
  }
  let marker_text = (directory / "RESET.json").read_text()?
  let marker = json.decode(marker_text)?.require(Map[Any])?
  assert marker.get("kind")?.require(Str)? == "installation-reset"
  assert marker.get("schemaVersion")?.require(Int)? == 1
  assert marker.get("reason")?.require(Str)? == "test"
  let unusable = marker.get("unusableTokens")?.require(List[Str])?
  assert unusable == ["svc:ingest"]
  assert !rx"[0-9a-f]{64}".matches(marker_text)
  let file_mode = (directory / "RESET.json").metadata()?.mode.bit_and(0o777)
  assert file_mode == 0o600
}

test rejects_plaintext_tokens_and_leaves_installation_empty { |ctx|
  let directory = test.temp_dir(ctx, name: "restore-plaintext")?
  setup(directory / "stats.sqlite")
  let input = directory / "registrations.json"
  let host = "h_0123456789abcdef0123456789abcdef"
  input.write(json.encode({
    hosts: [{hostId: host, name: "alpha", token: "plaintext-token-value"}],
    services: [],
  })?)?
  let result = h.run_script(ctx.xsh_bin, p"deploy/node/restore-registrations.xsh", [directory.display(), input.display(), "test"], {}, p".", b"")?
  assert result.code == 1
  assert rx"invalid host registration alpha".matches(result.stderr)
  with db = sqlite.open(directory / "stats.sqlite", mode: .ReadWrite)? {
    let rows = sqlite.rows(db, "SELECT count(*) AS n FROM hosts")?.require(List[CountRow])?
    assert rows[0].n == 0
    db.begin(mode: .Immediate)?
    db.rollback()?
  }
  let marker_path = directory / "RESET.json"
  assert !marker_path.exists()?
}

