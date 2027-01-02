use schema
use snapshot

const NOW = 1793510460000
const EMPTY_SHA = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

proc exported(source: SqliteDb) -> Result[Any, Error] {
  snapshot.ensure_tables(source)?
  let _ = snapshot.set_fence(source, true)?
  let text = snapshot.export_manifest(source, "installation", NOW, null)?
  json.decode(text)
}

proc add_observe(manifest: Any, rows: Int) -> Result[Any, Error] {
  let map = manifest.require(Map[Any])?
  let tables = map.get("tables")?.require(List[Any])?
  let entry = {
    name: "observe_issues",
    sql: "CREATE TABLE observe_issues (fingerprint TEXT PRIMARY KEY)",
    columns: ["fingerprint"],
    key: ["fingerprint"],
    rows: rows,
    sha256: EMPTY_SHA
  }
  var combined: List[Any] = []
  var placed = false
  for table in tables {
    let name = table.require(Map[Any])?.get("name")?.require(Str)?
    if !placed and name > "observe_issues" { combined += [entry]; placed = true }
    combined += [table]
  }
  if !placed { combined += [entry] }
  Ok(map.set("tables", combined))
}

test service_probe_round_rows_are_imported {
  with source = sqlite.memory()? {
    with target = sqlite.memory()? {
      schema.initialize(source)?
      schema.initialize(target)?
      let _ = source.execute("INSERT INTO service_probe_round (id, completed_at_ms) VALUES (1, 123)")?
      let _ = target.execute("INSERT INTO service_probe_round (id, completed_at_ms) VALUES (1, 999)")?
      let manifest = exported(source)?
      snapshot.begin_import(target, manifest, "installation")?
      let page = json.decode(snapshot.export_page(source, "service_probe_round", null, 2000)?)?.require(Map[Any])?
      let rows = page.get("rows")?
      let body = json.decode(f"{{\"table\":\"service_probe_round\",\"offset\":0,\"rows\":{json.encode(rows)?}}}")?
      let _ = snapshot.import_rows_body(target, body)?
      let _ = snapshot.finish_import(target, "installation")?
      let actual = sqlite.rows(target, "SELECT completed_at_ms FROM service_probe_round")?.require(List[Map[Any]])?
      assert actual.len() == 1 and actual[0].get("completed_at_ms")?.require(Int)? == 123
    }
  }
}

test legacy_empty_observe_tables_are_ignored_but_nonempty_refused {
  with source = sqlite.memory()? {
    with target = sqlite.memory()? {
      schema.initialize(source)?
      schema.initialize(target)?
      let manifest = exported(source)?
      let empty = add_observe(manifest, 0)?
      snapshot.begin_import(target, empty, "installation")?
      let empty_body = json.decode(r"""{"table":"observe_issues","offset":0,"rows":[]}""")?
      let _ = snapshot.import_rows_body(target, empty_body)?
      let _ = snapshot.finish_import(target, "installation")?
      let left = sqlite.rows(target, "SELECT name FROM sqlite_master WHERE name = 'observe_issues'")?
      assert left.is_empty()

      with other = sqlite.memory()? {
        schema.initialize(other)?
        let nonempty = add_observe(manifest, 1)?
        assert snapshot.begin_import(other, nonempty, "installation") is Err(_)
      }
    }
  }
}
