use observe_model
use observe_schema
use observe_store
use observe_telemetry
use observe_routes
use test_support

const T0 = 1793707200000
type SchemaRow = {type: Str, name: Str}

proc zero_monotonic() -> Int { 0 }

proc schema_names(db: SqliteDb) -> Result[List[Str], Error] {
  let rows = sqlite.rows(db, "SELECT type, name FROM sqlite_master ORDER BY type, name")?.require(List[SchemaRow])?
  var names: List[Str] = []
  for row in rows { names += [f"{row.type}:{row.name}"] }
  Ok(names)
}

proc canonical(value: Any) -> Result[Str, Error] {
  Ok(json.encode(value)?)
}

proc operations_value_text(window: observe_store.ExternalOperationsWindow) -> Result[Str, Error] {
  var root: Map[Any] = {fromMs: window.fromMs, toMs: window.toMs, operations: window.operations}
  if let frames = window.frames { root["frames"] = frames }
  Ok(json.encode(root)?)
}

## Goldens and SQLite fixtures under packages/xsh-observe/fixtures were recorded once
## from the reference TypeScript store before and after migration and node-store operations.
test previous_release_store_migrates_to_the_fresh_schema {
  let golden = json.decode(p"packages/xsh-observe/fixtures/previous-store-golden.json".read_text()?)?.require(Map[Any])?
  let expected_schema = observe_model.list_of(golden.get("schemaNames") ?? null) ?? []
  let expected_migrated = observe_model.list_of(golden.get("migratedSchemaNames") ?? null) ?? []
  let expected_retention = golden.get("retention") ?? null
  let expected_summary = golden.get("summary") ?? null
  let expected_operations = golden.get("operations") ?? null
  with dir = fs.tempdir_in(p".work/tmp")? {
    let target = dir.host_path()? / "previous.sqlite"
    target.write(p"packages/xsh-observe/fixtures/previous-store.sqlite".read_bytes()?)?
    with db = sqlite.open(target, mode: .ReadWrite)? {
      observe_schema.initialize_store(db)?
      let names = schema_names(db)?
      assert names.len() == expected_migrated.len(), "migrated schema object count"
      for index in range(expected_migrated.len()) {
        assert names[index] == (observe_model.text_of(expected_migrated[index]) ?? ""), f"schema {index}: {names[index]}"
      }
      let retention = sqlite.rows(db, "SELECT service, events, payload_bytes, removed_through FROM observe_external_retention ORDER BY service")?
      assert canonical(retention)? == canonical(expected_retention)?, "retention rows"
      let summary = observe_telemetry.read_application_summary(db, "stats", T0, null, null)?
      assert canonical(summary)? == canonical(expected_summary)?, "summary"
      let operations = observe_telemetry.summarize_external_operations(db, "stats", T0, null, null)?
      assert (operations_value_text(operations)?) == (canonical(expected_operations)?), "operations"
      let before = canonical(summary)?
      # A second initialization is a no-op.
      observe_schema.initialize_store(db)?
      let again = observe_telemetry.read_application_summary(db, "stats", T0, null, null)?
      assert canonical(again)? == before, "second initialize changed data"
    }
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let names = schema_names(db)?
    assert names.len() == expected_schema.len(), "fresh schema object count"
    for index in range(expected_schema.len()) {
      assert names[index] == (observe_model.text_of(expected_schema[index]) ?? ""), f"fresh schema {index}: {names[index]}"
    }
  }
}

proc query_of(target: Str) -> Result[List[observe_routes.QueryParam], Error] {
  let parts = target.split("?")
  if parts.len() < 2 { return Ok([]) }
  var params: List[observe_routes.QueryParam] = []
  for item in parts[1].split("&") {
    if item == "" { continue }
    let kv = item.split("=")
    let key = kv[0].percent_decode(plus_as_space: true) ?? kv[0]
    let value = if kv.len() > 1 { kv[1..].join("=").percent_decode(plus_as_space: true) ?? kv[1..].join("=") } else { "" }
    params += [observe_routes.QueryParam(key:, value:)]
  }
  Ok(params)
}

test node_created_store_reads_identically_through_xsh_routes {
  let golden = json.decode(p"packages/xsh-observe/fixtures/node-store-golden.json".read_text()?)?.require(Map[Any])?
  let T = observe_model.int_of(golden.get("T") ?? null) ?? 0
  let steps = observe_model.list_of(golden.get("steps") ?? null) ?? []
  with dir = fs.tempdir_in(p".work/tmp")? {
    let target = dir.host_path()? / "node-current.sqlite"
    target.write(p"packages/xsh-observe/fixtures/node-current-store.sqlite".read_bytes()?)?
    with db = sqlite.open(target, mode: .ReadWrite)? {
      observe_schema.initialize_store(db)?
      for raw in steps {
        let step = observe_model.map_of(raw) ?? {}
        let label = observe_model.text_of(step.get("label") ?? null) ?? ""
        let target_text = observe_model.text_of(step.get("target") ?? null) ?? ""
        let status = observe_model.int_of(step.get("status") ?? null) ?? 0
        let body = step.get("body") ?? null
        let request = observe_routes.ParsedRequest(method: "GET", path: target_text.split("?")[0], query: query_of(target_text)?, content_type: null, content_length: null, body: "")
        let clock = observe_routes.RouteClock(nowMs: T, monotonic: zero_monotonic)
        let registration = observe_routes.ServiceRegistration(name: "tansu", expectedProducers: null, finite: false)
        let response = observe_routes.handle(request, db, registration, clock)?
        assert response.status == status, f"{label}: status {response.status} != {status} {response.body ?? ""}"
        let expected_text = json.encode(body)?
        let actual_text = json.encode(json.decode(response.body ?? "")?)? 
        let expected_normalized = json.encode(json.decode(expected_text)?)?
        assert actual_text == expected_normalized, f"{label}: body mismatch"
      }
    }
  }
}
