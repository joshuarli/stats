##! Fixture parity against databases and responses recorded from the Node reference.
use routes
use schema
use transport

# Fixtures under packages/xsh-receiver/fixtures were recorded once from the
# production Node 26.13.1 receiver with package scripts by running:
#   node packages/xsh-receiver/oracle/route_fixtures.mts
# They contain a Node-migrated database, Node route responses and row dumps.
# xsh-created.sqlite was created by XSH schema creation and the XSH export/import
# routes over node-seed.sqlite, then read by the same Node recorder to produce
# xsh-created-routes.json. These tests never run Node.

const NOW = 1793510460000
const H1 = "h_0123456789abcdef0123456789abcdef"
const H2 = "h_11111111111111111111111111111111"
const H4 = "h_33333333333333333333333333333333"
type FixtureRoute = {method: Str, path: Str, status: Int, media: Str, body: Any}
type TableInfo = {name: Str, sql: Str}
type NameRow = {name: Str}
type VersionRow = {version: Int}

proc test_clock() -> Int { NOW }

pure fixture_request(method: Str, target: Str, body: Bytes = b"", content_type: Str? = null, authorization: Str? = null) -> transport.Request {
  transport.Request(method:, target:, authorization:, content_type:, encoding: null, gateway_secret: null, tailnet_identity: null, body:)
}

pure public_path(path: Str) -> Str {
  if path.starts_with("/api/v1") { return path }
  if path == "/admin/maintenance" { return "/api/v1/admin/objects/installation/maintenance" }
  if path.starts_with("/admin/export/") or path.starts_with("/admin/import/") { return "/api/v1/admin/objects/installation" + path[6..] }
  if path.starts_with("/admin/hosts") or path.starts_with("/admin/services") { return "/api/v1" + path }
  "/api/v1" + path
}

proc load_routes(path: Path) -> Result[List[FixtureRoute], Error] {
  json.decode(path.read_text()?)?.require(List[FixtureRoute])?
}

proc copy_fixture(name: Str, destination: Path) -> Result[Unit, Error] {
  let source = fp"packages/xsh-receiver/fixtures/{name}"
  destination.write(source.read_bytes()?)
}

proc compare_json(actual: transport.Response, expected: FixtureRoute, label: Str) -> Result[Unit, Error] {
  if actual.status != expected.status {
    fail f"{label}: status {actual.status} != {expected.status}"
  }
  if expected.status == 204 {
    fail f"{label}: 204 body should be empty" unless actual.body.is_empty()
    return Ok(())
  }
  if expected.media != "" {
    if actual.media != expected.media {
      fail f"{label}: media {actual.media} != {expected.media}"
    }
  }
  let actual_any = if expected.media == "application/json" or expected.media == "" {
    json.decode(actual.body.decode_lossy())?
  } else {
    actual.body.hex()
  }
  let expected_any: Any = expected.body
  if json.encode(actual_any)? != json.encode(expected_any)? {
    fail f"{label}: body mismatch\nexpected {json.encode(expected_any)?}\nactual   {json.encode(actual_any)?}"
  }
  Ok(())
}

pure normalize_value(value: Any) -> Any {
  if let Ok(decimal) = value.require(Float) {
    match decimal.floor() {
      Ok(whole) => {
        if whole.float() == decimal { return whole }
      }
      Err(_) => {}
    }
  }
  value
}

proc dump_rows(db: SqliteDb) -> Result[Map[Any], Error] {
  let tables = sqlite.rows(db, "SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")?.require(List[TableInfo])?
  var result: Map[Any] = {}
  for table in tables {
    let order = if "WITHOUT ROWID" in table.sql { "" } else { " ORDER BY rowid" }
    let rows = sqlite.rows(db, f"SELECT * FROM \"{table.name}\"{order}")?
    let normalized = collect {
      for row in rows {
        var updated: Map[Any] = {}
        for key in row.keys() { updated = updated.set(key, normalize_value(row.get(key)?)) }
        yield updated
      }
    }
    result = result.set(table.name, normalized)
  }
  Ok(result)
}

test fresh_schema_matches_node_reference {
  let expected = json.decode(p"packages/xsh-receiver/fixtures/schema.json".read_text()?)?
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let actual = sqlite.rows(db, "SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name")?
    if json.encode(actual)? != json.encode(expected)? {
      test.fail(f"schema mismatch\nexpected {json.encode(expected)?}\nactual   {json.encode(actual)?}")
    }
    let versions = sqlite.rows(db, "SELECT version FROM schema_version")?
    assert versions.len() == 1 and versions[0].get("version")?.require(Int)? == 16
    let maintenance = sqlite.rows(db, "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('stats_maintenance', 'stats_import') ORDER BY name")?.require(List[NameRow])?
    assert maintenance.len() == 2
  }
}

test existing_databases_migrate_to_version_16 {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let _ = db.execute("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, 'kept', 'hash', 1)", [H1])?
    let _ = db.execute("DROP TABLE host_system")?
    let _ = db.execute("DROP TABLE project_samples")?
    let _ = db.execute("DROP TABLE project_hours")?
    let _ = db.execute("DROP TABLE collector_runs")?
    let _ = db.execute("UPDATE schema_version SET version = 2")?
    schema.migrate(db)?
    let versions = sqlite.rows(db, "SELECT version FROM schema_version")?.require(List[VersionRow])?
    assert versions[0].version == 16
    let hosts = sqlite.rows(db, "SELECT name FROM hosts")?.require(List[NameRow])?
    assert hosts[0].name == "kept"
    let tables = sqlite.rows(db, "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('host_system', 'project_samples', 'project_hours', 'collector_runs')")?
    assert tables.len() == 4
  }
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let _ = db.execute("DROP TABLE services")?
    let _ = db.execute("CREATE TABLE services (name TEXT PRIMARY KEY, token_hash TEXT NOT NULL, host_ids TEXT NOT NULL, health_url TEXT, unit TEXT, created_at_ms INTEGER NOT NULL) STRICT")?
    let _ = db.execute("INSERT INTO services (name, token_hash, host_ids, health_url, unit, created_at_ms) VALUES ('legacy', 'deploy-verifier', '[]', NULL, NULL, 1)")?
    let _ = db.execute("UPDATE schema_version SET version = 8")?
    schema.migrate(db)?
    let rows = sqlite.rows(db, "SELECT name, token_hash, ingest_token_hash, lifecycle FROM services")?
    assert rows.len() == 1 and rows[0].get("token_hash")?.require(Str)? == "deploy-verifier"
    assert rows[0].get("ingest_token_hash")? == null and rows[0].get("lifecycle")?.require(Str)? == "continuous"
  }
}

test node_database_read_routes_match_recorded_node_responses {
  let fixture_routes = load_routes(p"packages/xsh-receiver/fixtures/seed-routes.json")?
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "seed.sqlite"
    copy_fixture("node-seed.sqlite", database)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      for expected in fixture_routes {
        let target = public_path(expected.path)
        var body = b""
        var media: Str? = null
        if expected.method == "POST" and expected.path == "/admin/maintenance" {
          let state = expected.body.require(Map[Any])?.get("state")?.require(Str)?
          body = if state == "fenced" { bytes.from_text("{\"fenced\":true}") } else { bytes.from_text("{\"fenced\":false}") }
          media = "application/json"
        }
        let request = fixture_request(expected.method, target, body, media)
        let response = routes.handle(request, db, "user:synthetic", test_clock)?
        compare_json(response, expected, f"{expected.method} {expected.path}")?
      }
    }
  }
}

test xsh_created_database_reads_match_node_responses {
  let fixture_routes = load_routes(p"packages/xsh-receiver/fixtures/xsh-created-routes.json")?
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "created.sqlite"
    copy_fixture("xsh-created.sqlite", database)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      for expected in fixture_routes {
        let target = public_path(expected.path)
        let request = fixture_request(expected.method, target)
        let response = routes.handle(request, db, "user:synthetic", test_clock)?
        compare_json(response, expected, f"{expected.method} {expected.path}")?
      }
    }
  }
}

test xsh_mutations_match_recorded_node_rows {
  let expected_routes = load_routes(p"packages/xsh-receiver/fixtures/mutation-routes.json")?
  let expected_rows = json.decode(p"packages/xsh-receiver/fixtures/mutated-rows.json".read_text()?)?
  let deploy_token = "nft_" + "b".repeat(43)?
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "mutated.sqlite"
    copy_fixture("node-seed.sqlite", database)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let marker_body = bytes.from_text(f"{{\"markerId\":\"m2\",\"version\":\"v1.1.0\",\"message\":\"second\",\"hostIds\":[\"{H1}\"],\"atMs\":{NOW - 7200000}}}")
      let requests: List[transport.Request] = [
        fixture_request("PATCH", f"/api/v1/admin/hosts/{H2}", bytes.from_text(f"{{\"guestOf\":\"{H1}\"}}"), "application/json"),
        fixture_request("PATCH", f"/api/v1/admin/hosts/{H2}", bytes.from_text(r"""{"collection":{"profile":"economical"}}"""), "application/json"),
        fixture_request("POST", f"/api/v1/admin/hosts/{H2}/retire", bytes.from_text(r"""{"reason":"destroyed"}"""), "application/json"),
        fixture_request("DELETE", f"/api/v1/admin/hosts/{H2}"),
        fixture_request("POST", "/ingest/services/web/deployments", marker_body, "application/json", "Bearer " + deploy_token),
        fixture_request("PATCH", "/api/v1/admin/services/web", bytes.from_text(r"""{"unit":"web2.service","expectedProducers":3}"""), "application/json"),
        fixture_request("DELETE", "/api/v1/admin/services/job"),
        fixture_request("DELETE", f"/api/v1/admin/hosts/{H4}/purge"),
        fixture_request("GET", "/api/v1/hosts"),
        fixture_request("GET", "/api/v1/hosts/retired"),
      ]
      for index in range(requests.len()) {
        let expected = expected_routes[index]
        let response = routes.handle(requests[index], db, "user:synthetic", test_clock)?
        compare_json(response, expected, f"mutation {index} {expected.method} {expected.path}")?
      }
      let actual_rows = dump_rows(db)?
      if json.encode(actual_rows)? != json.encode(expected_rows)? {
        let expected_map = expected_rows.require(Map[Any])?
        for key in actual_rows.keys() |> sort() {
          let actual_table = actual_rows.get(key)?
          let expected_table = expected_map.get(key)?
          if json.encode(actual_table)? != json.encode(expected_table)? {
            test.fail(f"table {key} differs\nexpected {json.encode(expected_table)?}\nactual   {json.encode(actual_table)?}")
          }
        }
        test.fail("rows after XSH mutations differ from Node reference")
      }
    }
  }
}
