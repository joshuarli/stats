##! Route behavior tests independent of Node.
use host_admin
use routes
use schema
use services_admin
use transport

const NOW = 1793510460000
const H2 = "h_11111111111111111111111111111111"
const H3 = "h_22222222222222222222222222222222"
const DEPLOY = "nft_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
const TOKEN = "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

type FixtureRoute = {method: Str, path: Str, status: Int, media: Str, body: Any}
type TableInfo = {name: Str, sql: Str}
type Created = {hostId: Str, token: Str}

proc clock() -> Int { NOW }

proc call(db: SqliteDb, method: Str, target: Str, body: Bytes = b"", content_type: Str? = null, authorization: Str? = null, identity: Str? = "user:synthetic") -> Result[transport.Response, Error] {
  let request = transport.Request(method:, target:, authorization:, content_type:, encoding: null, gateway_secret: null, tailnet_identity: null, body:)
  routes.handle(request, db, identity, clock)
}

proc create_host(db: SqliteDb, name: Str, collection: Str? = null) -> Result[Created, Error] {
  let body = if let extra = collection { f"{{\"name\":{json.encode(name)?},\"collection\":{extra}}}" } else { f"{{\"name\":{json.encode(name)?}}}" }
  let response = call(db, "POST", "/api/v1/admin/hosts", bytes.from_text(body), "application/json")?
  assert response.status == 201, response.body.decode_lossy()
  let value = json.decode(response.body.decode_lossy())?.require(Map[Any])?
  Ok({hostId: value.get("hostId")?.require(Str)?, token: value.get("token")?.require(Str)?})
}

pure error_code(response: transport.Response) -> Result[Str, Error] {
  json.decode(response.body.decode_lossy())?.require(Map[Any])?.get("error")?.require(Map[Any])?.get("code")?.require(Str)
}

test hosts_administration_and_validation {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let no_identity = call(db, "GET", "/api/v1/hosts", identity: null)?
    assert no_identity.status == 401 and error_code(no_identity)? == "unauthorized"
    let created = create_host(db, "alpha")?
    assert rx"\Ah_[0-9a-f]{32}\z".matches(created.hostId)
    assert rx"\Anft_[A-Za-z0-9_-]{43}\z".matches(created.token)
    let rows = sqlite.rows(db, "SELECT token_hash, name FROM hosts WHERE host_id = ?", [created.hostId])?
    assert rows.len() == 1 and rows[0].get("name")?.require(Str)? == "alpha"
    assert rows[0].get("token_hash")?.require(Str)? == host_admin.token_hash(created.token)

    let bad_name = call(db, "POST", "/api/v1/admin/hosts", bytes.from_text("{\"name\":\"\\u0000\"}"), "application/json")?
    assert bad_name.status == 400
    let invalid_json = call(db, "POST", "/api/v1/admin/hosts", bytes.from_text("notjson"), "application/json")?
    assert invalid_json.status == 400 and error_code(invalid_json)? == "invalid_request"
    let null_body = call(db, "POST", "/api/v1/admin/hosts", bytes.from_text("null"), "application/json")?
    assert null_body.status == 400
    let bad_collection = call(db, "POST", "/api/v1/admin/hosts", bytes.from_text(r"""{"name":"x","collection":{"profile":"bad"}}"""), "application/json")?
    assert bad_collection.status == 400

    let with_collection = create_host(db, "profiled", r"""{"profile":"persistent"}""")?
    let raw = sqlite.rows(db, "SELECT collection FROM hosts WHERE host_id = ?", [with_collection.hostId])?
    assert raw[0].get("collection")?.require(Str)? == r"""{"profile":"persistent","sampleIntervalMs":15000,"uploadIntervalMs":30000,"requestTimeoutMs":10000,"maxQueueSamples":16,"families":["cpu","load","mem","uptime","disks","nets","psi","filesystems","block","gpu","power","services"]}"""

    let rotated = call(db, "POST", f"/api/v1/admin/hosts/{created.hostId}/rotate")?
    assert rotated.status == 200
    let new_token = json.decode(rotated.body.decode_lossy())?.require(Map[Any])?.get("token")?.require(Str)?
    assert new_token != created.token
    let hashed = sqlite.rows(db, "SELECT token_hash FROM hosts WHERE host_id = ?", [created.hostId])?
    assert hashed[0].get("token_hash")?.require(Str)? == host_admin.token_hash(new_token)

    let missing = call(db, "POST", "/api/v1/admin/hosts/h_00000000000000000000000000000000/rotate")?
    assert missing.status == 404 and error_code(missing)? == "not_found"

    let patched = call(db, "PATCH", f"/api/v1/admin/hosts/{created.hostId}", bytes.from_text(r"""{"guestOf":null}"""), "application/json")?
    assert patched.status == 200
    let guest_refused = call(db, "PATCH", f"/api/v1/admin/hosts/{created.hostId}", bytes.from_text(f"{{\"guestOf\":\"{created.hostId}\"}}"), "application/json")?
    assert guest_refused.status == 400

    let retire_bad = call(db, "POST", f"/api/v1/admin/hosts/{created.hostId}/retire", bytes.from_text("{}"), "application/json")?
    assert retire_bad.status == 400
    let retired = call(db, "POST", f"/api/v1/admin/hosts/{created.hostId}/retire", bytes.from_text(r"""{"reason":"  destroyed "}"""), "application/json")?
    assert retired.status == 200
    let retired_body = json.decode(retired.body.decode_lossy())?.require(Map[Any])?
    assert retired_body.get("revoked")?.require(Bool)? == true
    let retired_info = retired_body.get("retired")?.require(Map[Any])?
    assert retired_info.get("reason")?.require(Str)? == "destroyed"
    let retire_again = call(db, "POST", f"/api/v1/admin/hosts/{created.hostId}/retire", bytes.from_text(r"""{"reason":"other"}"""), "application/json")?
    assert retire_again.status == 200 and json.encode(json.decode(retire_again.body.decode_lossy())?)? == json.encode(json.decode(retired.body.decode_lossy())?)?
    let rotate_retired = call(db, "POST", f"/api/v1/admin/hosts/{created.hostId}/rotate")?
    assert rotate_retired.status == 409 and error_code(rotate_retired)? == "conflict"
    let patch_retired = call(db, "PATCH", f"/api/v1/admin/hosts/{created.hostId}", bytes.from_text(r"""{"collection":null}"""), "application/json")?
    assert patch_retired.status == 409

    let live = call(db, "GET", "/api/v1/hosts")?
    assert live.status == 200
    let retired_list = call(db, "GET", "/api/v1/hosts/retired")?
    assert retired_list.status == 200
    let listed = json.decode(retired_list.body.decode_lossy())?.require(Map[Any])?
    assert listed.get("next")? == null
    assert listed.get("hosts")?.require(List[Any])?.len() == 1
    let bad_query = call(db, "GET", "/api/v1/hosts/retired?limit=0")?
    assert bad_query.status == 400

    let revoke_missing = call(db, "DELETE", "/api/v1/admin/hosts/h_00000000000000000000000000000000")?
    assert revoke_missing.status == 404
    let revoked = call(db, "DELETE", f"/api/v1/admin/hosts/{with_collection.hostId}")?
    assert revoked.status == 204
    let purged = call(db, "DELETE", f"/api/v1/admin/hosts/{with_collection.hostId}/purge")?
    assert purged.status == 204
    let gone = call(db, "GET", f"/api/v1/hosts/{with_collection.hostId}")?
    assert gone.status == 404
  }
}

test services_and_markers {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let host = create_host(db, "host-a")?
    let host_id = host.hostId
    let bad_media = call(db, "POST", "/api/v1/admin/services", bytes.from_text("{}"), "text/plain")?
    assert bad_media.status == 415
    let bad_json = call(db, "POST", "/api/v1/admin/services", bytes.from_text("{"), "application/json")?
    assert bad_json.status == 400
    let reserved = call(db, "POST", "/api/v1/admin/services", bytes.from_text(f"{{\"name\":\"stats-infra\",\"hostIds\":[\"{host_id}\"],\"healthUrl\":\"https://x.example/health\"}}"), "application/json")?
    assert reserved.status == 400
    let created = call(db, "POST", "/api/v1/admin/services", bytes.from_text(f"{{\"name\":\"web\",\"hostIds\":[\"{host_id}\"],\"healthUrl\":\"https://web.example/health\",\"unit\":\"web.service\",\"expectedProducers\":2}}"), "application/json")?
    assert created.status == 201
    let service = json.decode(created.body.decode_lossy())?.require(Map[Any])?
    let deploy_token = service.get("deployToken")?.require(Str)?
    let ingest_token = service.get("ingestToken")?.require(Str)?
    assert deploy_token != ingest_token
    assert deploy_token.starts_with("nft_") and ingest_token.starts_with("nft_")
    let stored = sqlite.rows(db, "SELECT token_hash, ingest_token_hash FROM services WHERE name = 'web'")?
    assert stored[0].get("token_hash")?.require(Str)? == host_admin.token_hash(deploy_token)
    assert stored[0].get("ingest_token_hash")?.require(Str)? == host_admin.token_hash(ingest_token)
    let duplicate = call(db, "POST", "/api/v1/admin/services", bytes.from_text(f"{{\"name\":\"web\",\"hostIds\":[\"{host_id}\"],\"healthUrl\":\"https://web.example/health\"}}"), "application/json")?
    assert duplicate.status == 409

    let finite = call(db, "POST", "/api/v1/admin/services", bytes.from_text(f"{{\"name\":\"job\",\"hostIds\":[\"{host_id}\"],\"lifecycle\":\"finite\"}}"), "application/json")?
    assert finite.status == 201
    let finite_bad = call(db, "POST", "/api/v1/admin/services", bytes.from_text(f"{{\"name\":\"job2\",\"hostIds\":[\"{host_id}\"],\"lifecycle\":\"finite\",\"expectedProducers\":1}}"), "application/json")?
    assert finite_bad.status == 400

    let patched = call(db, "PATCH", "/api/v1/admin/services/web", bytes.from_text(r"""{"unit":"web2.service","expectedProducers":3}"""), "application/json")?
    assert patched.status == 200
    let patched_body = json.decode(patched.body.decode_lossy())?.require(Map[Any])?
    assert patched_body.get("unit")?.require(Str)? == "web2.service" and patched_body.get("expectedProducers")?.require(Int)? == 3
    let cleared = call(db, "PATCH", "/api/v1/admin/services/web", bytes.from_text(r"""{"expectedProducers":null}"""), "application/json")?
    assert cleared.status == 200 and !("expectedProducers" in json.decode(cleared.body.decode_lossy())?.require(Map[Any])?)
    let clear_health = call(db, "PATCH", "/api/v1/admin/services/web", bytes.from_text(r"""{"healthUrl":null}"""), "application/json")?
    assert clear_health.status == 400
    let unprobed = call(db, "PATCH", "/api/v1/admin/services/web", bytes.from_text(r"""{"healthUrl":null,"lifecycle":"finite"}"""), "application/json")?
    assert unprobed.status == 200, unprobed.body.decode_lossy()
    let probed = call(db, "PATCH", "/api/v1/admin/services/web", bytes.from_text(r"""{"healthUrl":"https://web.example/health","lifecycle":"continuous"}"""), "application/json")?
    assert probed.status == 200, probed.body.decode_lossy()
    let missing_patch = call(db, "PATCH", "/api/v1/admin/services/missing", bytes.from_text(r"""{"unit":null}"""), "application/json")?
    assert missing_patch.status == 404

    let deployed = call(db, "POST", "/api/v1/admin/services/web/rotate")?
    assert deployed.status == 200
    let new_deploy = json.decode(deployed.body.decode_lossy())?.require(Map[Any])?.get("deployToken")?.require(Str)?
    let ingest_rotated = call(db, "POST", "/api/v1/admin/services/web/token/rotate")?
    assert ingest_rotated.status == 200
    let new_ingest = json.decode(ingest_rotated.body.decode_lossy())?.require(Map[Any])?.get("ingestToken")?.require(Str)?
    assert new_deploy != deploy_token and new_ingest != ingest_token

    let marker_body = f"{{\"markerId\":\"m1\",\"version\":\"v1\",\"message\":\"ship\\nit\",\"hostIds\":[\"{host_id}\"]}}"
    let no_token = call(db, "POST", "/ingest/services/web/deployments", bytes.from_text(marker_body), "application/json")?
    assert no_token.status == 401
    let wrong_media = call(db, "POST", "/ingest/services/web/deployments", bytes.from_text(marker_body), "text/plain", "Bearer " + new_deploy)?
    assert wrong_media.status == 415
    # Add an Origin header by constructing the request directly.
    let cross_request = transport.Request(method: "POST", target: "/ingest/services/web/deployments", authorization: "Bearer " + new_deploy, content_type: "application/json", encoding: null, gateway_secret: null, tailnet_identity: null, body: bytes.from_text(marker_body), origin: "https://evil.example", request_origin: "http://stats.internal")
    let cross = routes.handle(cross_request, db, null, clock)?
    assert cross.status == 403
    let ingest_as_deploy = call(db, "POST", "/ingest/services/web/deployments", bytes.from_text(marker_body), "application/json", "Bearer " + new_ingest)?
    assert ingest_as_deploy.status == 401
    let marked = call(db, "POST", "/ingest/services/web/deployments", bytes.from_text(marker_body), "application/json", "Bearer " + new_deploy)?
    assert marked.status == 201
    let marker = json.decode(marked.body.decode_lossy())?.require(Map[Any])?
    assert marker.get("service")?.require(Str)? == "web" and marker.get("markerId")?.require(Str)? == "m1"
    let deployment = marker.get("deployment")?.require(Map[Any])?
    assert deployment.get("message")?.require(Str)? == "ship it"
    let repeat = call(db, "POST", "/ingest/services/web/deployments", bytes.from_text(marker_body), "application/json", "Bearer " + new_deploy)?
    assert repeat.status == 200 and json.encode(json.decode(repeat.body.decode_lossy())?)? == json.encode(json.decode(marked.body.decode_lossy())?)?
    let conflict = call(db, "POST", "/ingest/services/web/deployments", bytes.from_text(f"{{\"markerId\":\"m1\",\"version\":\"v2\",\"hostIds\":[\"{host_id}\"]}}"), "application/json", "Bearer " + new_deploy)?
    assert conflict.status == 409
    let long_message = "x".repeat(9000)?
    let oversized_body = bytes.from_text(f"{{\"markerId\":\"m2\",\"version\":\"v1\",\"hostIds\":[\"{host_id}\"],\"message\":\"{long_message}\"}}")
    let oversized = call(db, "POST", "/ingest/services/web/deployments", oversized_body, "application/json", "Bearer " + new_deploy)?
    assert oversized.status == 413

    let public_marker_post = call(db, "POST", "/api/v1/services/web/deployments", bytes.from_text(marker_body), "application/json")?
    assert public_marker_post.status == 405
    let deleted = call(db, "DELETE", "/api/v1/admin/services/web")?
    assert deleted.status == 204
    let gone = call(db, "GET", "/api/v1/services/web")?
    assert gone.status == 404
    let after_delete = call(db, "POST", "/ingest/services/web/deployments", bytes.from_text(marker_body), "application/json", "Bearer " + new_deploy)?
    assert after_delete.status == 401
  }
}

test ingest_route_on_opened_database {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "ingest.sqlite"
    database.write(p"packages/xsh-receiver/fixtures/node-seed.sqlite".read_bytes()?)
    let frame = p"fixtures/v2/frames/linux-normal.stb2".read_bytes()?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let unauthorized = call(db, "POST", "/ingest/v2/batches", frame, "application/vnd.stats.ingest.v2")?
      assert unauthorized.status == 401
      let wrong_media = call(db, "POST", "/ingest/v2/batches", frame, "application/json", "Bearer " + TOKEN)?
      assert wrong_media.status == 415
      let encoded_request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: "Bearer " + TOKEN, content_type: "application/vnd.stats.ingest.v2", encoding: "gzip", gateway_secret: null, tailnet_identity: null, body: frame)
      let encoded = routes.handle(encoded_request, db, null, clock)?
      assert encoded.status == 415
      let malformed = call(db, "POST", "/ingest/v2/batches", b"broken", "application/vnd.stats.ingest.v2", "Bearer " + TOKEN)?
      assert malformed.status == 400
      let duplicate = call(db, "POST", "/ingest/v2/batches", frame, "application/vnd.stats.ingest.v2", "Bearer " + TOKEN)?
      assert duplicate.status == 200 and duplicate.media == "application/vnd.stats.ingest-ack.v2"
      assert duplicate.body.hex() == "5354413202000200"
      let wrong_token = call(db, "POST", "/ingest/v2/batches", frame, "application/vnd.stats.ingest.v2", "Bearer nft_" + "z".repeat(43)?)?
      assert wrong_token.status == 401
      let _ = db.execute("INSERT OR REPLACE INTO stats_maintenance (id, state) VALUES (1, 'importing')")?
      let fenced = call(db, "POST", "/ingest/v2/batches", frame, "application/vnd.stats.ingest.v2", "Bearer " + TOKEN)?
      assert fenced.status == 503 and fenced.retry_after_seconds == 60
      let _ = db.execute("DELETE FROM stats_maintenance")?
    }
  }
}

test maintenance_fence_and_export_import_roundtrip {
  let seed_rows = json.decode(p"packages/xsh-receiver/fixtures/seed-rows.json".read_text()?)?
  with root = fs.tempdir_in(p".work/tmp")? {
    let source_path = root.host_path()? / "source.sqlite"
    source_path.write(p"packages/xsh-receiver/fixtures/node-seed.sqlite".read_bytes()?)
    with source = sqlite.open(source_path, mode: .ReadWrite)? {
      let fenced = call(source, "POST", "/api/v1/admin/objects/installation/maintenance", bytes.from_text(r"""{"fenced":true}"""), "application/json")?
      assert fenced.status == 200 and json.encode(json.decode(fenced.body.decode_lossy())?)? == json.encode(json.decode(r"""{"object":"installation","state":"fenced"}""")?)?
      let read = call(source, "GET", "/api/v1/hosts")?
      assert read.status == 200
      let write = call(source, "POST", "/api/v1/admin/hosts", bytes.from_text(r"""{"name":"blocked"}"""), "application/json")?
      assert write.status == 503 and write.retry_after_seconds == 60

      let manifest_response = call(source, "GET", "/api/v1/admin/objects/installation/export/manifest")?
      assert manifest_response.status == 200
      let manifest_text = manifest_response.body.decode_lossy()
      let manifest = json.decode(manifest_text)?.require(Map[Any])?
      let tables = manifest.get("tables")?.require(List[Map[Any]])?

      with target = sqlite.memory()? {
        schema.initialize(target)?
        let begun = call(target, "POST", "/api/v1/admin/objects/installation/import/begin", manifest_response.body, "application/json")?
        assert begun.status == 200, begun.body.decode_lossy()
        for table in tables {
          let name = table.get("name")?.require(Str)?
          let page_response = call(source, "GET", f"/api/v1/admin/objects/installation/export/rows?table={name}&limit=2000")?
          assert page_response.status == 200
          let page = json.decode(page_response.body.decode_lossy())?.require(Map[Any])?
          let rows = page.get("rows")?
          let body = bytes.from_text(json.encode({table: name, offset: 0, rows: rows})?)
          let imported = call(target, "POST", "/api/v1/admin/objects/installation/import/rows", body, "application/json")?
          assert imported.status == 200, imported.body.decode_lossy()
        }
        let finished = call(target, "POST", "/api/v1/admin/objects/installation/import/finish", b"", "application/json")?
        assert finished.status == 200, finished.body.decode_lossy()
        let actual_rows = dump_normalized(target)?
        let expected_map = seed_rows.require(Map[Any])?
        for key in actual_rows.keys() |> sort() {
          let actual_list = [json.encode(row)? for row in actual_rows.get(key)?.require(List[Any])?] |> sort()
          let expected_list = [json.encode(row)? for row in expected_map.get(key)?.require(List[Any])?] |> sort()
          if actual_list != expected_list {
            test.fail(f"roundtrip table {key} differs: {actual_list.len()} vs {expected_list.len()}")
          }
        }
      }
      let unfenced = call(source, "POST", "/api/v1/admin/objects/installation/maintenance", bytes.from_text(r"""{"fenced":false}"""), "application/json")?
      assert unfenced.status == 200
      let bad_method = call(source, "PUT", "/api/v1/hosts")?
      assert bad_method.status == 404
      # imports block fencing
      let _ = source.execute("INSERT OR REPLACE INTO stats_maintenance (id, state) VALUES (1, 'importing')")?
      let importing_read = call(source, "GET", "/api/v1/hosts")?
      assert importing_read.status == 503 and error_code(importing_read)? == "maintenance"
      let importing_maintenance = call(source, "POST", "/api/v1/admin/objects/installation/maintenance", bytes.from_text(r"""{"fenced":false}"""), "application/json")?
      assert importing_maintenance.status == 409 and error_code(importing_maintenance)? == "maintenance"
      let _ = source.execute("DELETE FROM stats_maintenance")?
    }
  }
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

proc dump_normalized(db: SqliteDb) -> Result[Map[Any], Error] {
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
