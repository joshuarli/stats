use http
use service_list
use transport

const NOW = 1793510460000
type Reference = {status: Int, media: Str, body: Any}
type Service = {name: Str, hostIds: List[Str], latestDeployment: Any, health: Any}
type Body = {services: List[Service]}

proc setup(root: FsRoot) -> Result[Path, Error] {
  let database = root.host_path()? / "services.db"
  p"packages/xsh-receiver/fixtures/node/setup.sqlite".copy(to: database)?
  database
}

proc expected(label: Str) -> Result[Reference, Error] {
  let table = json.decode(p"packages/xsh-receiver/fixtures/node/service_list_test/expected.json".read_text()?)?.require(Map[Any])?
  table.get(label)?.require(Reference)?
}

proc compare(database: Path, query: Str, label: Str) -> Result[transport.Response, Error] {
  let reference = expected(label)?
  let actual = service_list.response(database, f"/api/v1/services{query}", NOW)?
  assert actual.status == reference.status
  assert actual.media == reference.media and actual.retry_after_seconds == null
  let decoded = json.decode(actual.body as Str)?
  assert json.encode(decoded)? == json.encode(reference.body)?
  actual
}

test empty_and_query_parameters {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let queries = ["", "?", "?ignored=1&ignored=2", "?x=%FF&other=a?b"]
    for i in range(queries.len()) {
      let result = compare(database, queries[i], f"empty_{i}")?
      assert result.status == 200 and result.body as Str == r"""{"services":[]}"""
    }
    assert service_list.response(database, "/api/v1/services/other", NOW) is Err(_)
    assert service_list.response(database, "/api/v1/services", 9007199254740992) is Err(_)
    assert service_list.response(root.host_path()? / "missing.db", "/api/v1/services", NOW) is Err(_)
  }
}

test services_health_deployments_and_order {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let prefix = "0".repeat(30)?
    let hex = "0123456789abcdef"
    let hosts = [f"h_{prefix}{hex[i / 16..i / 16 + 1]}{hex[i % 16..i % 16 + 1]}" for i in range(200)]
    let host_json = json.encode(hosts)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO services(name,token_hash,host_ids,health_url,unit,created_at_ms,expected_producers,lifecycle) VALUES ('zeta','synthetic',?,NULL,NULL,3,NULL,'finite'),('alpha','synthetic',?,'http://127.0.0.1/health','a.service',1,256,'continuous'),('middle','synthetic',?,NULL,NULL,2,NULL,'continuous'),('beta','synthetic',?,'http://127.0.0.1/health',NULL,4,1,'continuous')", [host_json, host_json, host_json, host_json])?
      let _ = db.execute("INSERT INTO service_probe_results(service,status,http_status,latency_ms,at_ms,checks,reason) VALUES ('alpha','degraded',503,9,123,?, 'synthetic')", [r"""[{"name":"db","status":"down"}]"""])?
      let _ = db.execute("INSERT INTO service_deployments(service,marker_id,id,at_ms,host_ids,payload) VALUES ('alpha','old','old',?,?,?),('alpha','edge','edge',?,?,?),('alpha','tie','tie',?,?,?),('beta','broken','broken',?,?,?)", [NOW - 2592000001, "[]", r"""{"id":"old"}""", NOW - 2592000000, "[]", r"""{"id":"edge"}""", NOW - 2592000000, "[]", r"""{"id":"tie","versions":[{"id":"v1"}]}""", NOW, "[]", "{"])?
    }
    let result = compare(database, "?unused=yes", "services_all")?
    let services = json.decode(result.body as Str)?.require(Body)?.services
    assert [item.name for item in services] == ["alpha", "beta", "middle", "zeta"]
    assert services[0].hostIds == hosts
    assert json.encode(services[0].latestDeployment)? == r"""{"deployment":{"id":"tie","versions":[{"id":"v1"}]},"status":"available","versions":[]}"""
    assert json.encode(services[1].latestDeployment)? == r"""{"status":"unavailable"}"""
    assert json.encode(services[2].health)? == r"""{"status":"missing"}"""
    assert json.encode(services[3].health)? == r"""{"status":"unprobed"}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DELETE FROM service_deployments WHERE marker_id IN ('edge','tie')")?
    }
    let expired = compare(database, "", "services_expired")?
    let first = json.decode(expired.body as Str)?.require(Body)?.services[0]
    assert json.encode(first.latestDeployment)? == r"""{"status":"none"}"""
  }
}

test failure_fallback_and_internal_errors {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO services(name,token_hash,host_ids,health_url,unit,created_at_ms) VALUES ('web','synthetic','[]','http://127.0.0.1/health',NULL,1)")?
      let _ = db.execute("DROP TABLE service_deployments")?
    }
    let fallback = compare(database, "", "fallback_drop_deployments")?
    assert fallback.status == 200
    let service = json.decode(fallback.body as Str)?.require(Body)?.services[0]
    assert json.encode(service.latestDeployment)? == r"""{"status":"unavailable"}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE services SET host_ids = '{'")?
    }
    assert compare(database, "", "fallback_bad_host_ids")?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE services SET host_ids = '[]'")?
      let _ = db.execute("INSERT INTO service_probe_results(service,status,http_status,latency_ms,at_ms,checks,reason) VALUES ('web','ok',200,0,1,'{',NULL)")?
    }
    assert compare(database, "", "fallback_bad_probe")?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TABLE service_probe_results")?
    }
    assert compare(database, "", "fallback_drop_probe")?.status == 500
  }
}

test transport_handoff_on_loopback {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let listener = net.listen("127.0.0.1", 0)?
    let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
    let server = listener.accept(timeout: 2s)?
    client.send(b"GET /api/v1/services?ignored=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", timeout: 2s)
    let started = time.monotonic()?
    let wire = http.Wire(tcp: server, fd: -1)
    let pending = http.read_head(wire, started + 5000000000, started + 5000000000)?
    let request = http.read_body(wire, pending, http.MAX_BODY, started + 5000000000)?
    assert request.method == "GET"
    let response = service_list.response(database, request.target, NOW)?
    let outgoing = http.Response(status: response.status, media: if response.media == "" { null } else { response.media }, body: response.body, headers: [])
    http.write_response(wire, outgoing, request.method)?
    server.close()
    var received = b""
    while true {
      let part = client.recv(4096, timeout: 2s)?
      break when part.is_empty()
      received = bytes.concat([received, part])
    }
    assert received.starts_with(b"HTTP/1.1 200 ")
    assert received.ends_with(b"{\"services\":[]}")
    client.close()
    listener.close()
  }
}

test ordered_service_pages_and_fallback {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let names = [f"svc-{i}" for i in range(260)]
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("BEGIN")?
      for name in names {
        let _ = db.execute("INSERT INTO services(name,token_hash,host_ids,health_url,unit,created_at_ms,lifecycle) VALUES (?,'synthetic','[]',NULL,NULL,1,'finite')", [name])?
      }
      let _ = db.execute("COMMIT")?
    }
    let result = compare(database, "", "ordered_all")?
    let rows = json.decode(result.body as Str)?.require(Body)?.services
    assert [row.name for row in rows] == (names |> sort())
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TABLE service_deployments")?
    }
    let fallback = compare(database, "", "ordered_fallback")?
    let restored = json.decode(fallback.body as Str)?.require(Body)?.services
    assert [row.name for row in restored] == (names |> sort())
    assert json.encode(restored[128].latestDeployment)? == r"""{"status":"unavailable"}"""
  }
}


test unknown_stored_states_fail_closed {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO services(name,token_hash,host_ids,health_url,unit,created_at_ms,lifecycle) VALUES ('web','synthetic','[]','http://127.0.0.1/health',NULL,1,'continuous')")?
      let _ = db.execute("PRAGMA ignore_check_constraints = ON")?
      let _ = db.execute("UPDATE services SET lifecycle = 'unknown'")?
    }
    assert service_list.response(database, "/api/v1/services", NOW)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("PRAGMA ignore_check_constraints = ON")?
      let _ = db.execute("UPDATE services SET lifecycle = 'continuous'")?
      let _ = db.execute("INSERT INTO service_probe_results(service,status,http_status,latency_ms,at_ms,checks,reason) VALUES ('web','unknown',200,0,1,'[]',NULL)")?
    }
    assert service_list.response(database, "/api/v1/services", NOW)?.status == 500
  }
}
