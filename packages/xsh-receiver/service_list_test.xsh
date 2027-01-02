use service_list
use transport

const NOW = 1793510460000
const ORACLE = "packages/xsh-receiver/oracle/service_list.mts"
type Reference = {status: Int, media: Str, body: Any}
type Service = {name: Str, hostIds: List[Str], latestDeployment: Any, health: Any}
type Body = {services: List[Service]}

proc oracle(action: Str, database: Path, query = "") -> Result[Str, Error] {
  let argv = [process.which("node")?.display(), ORACLE, action, database.display(), f"{NOW}", query]
  let output = process.capture(process.command_argv(process.which("node")?, argv, env_clear: true, timeout: 30s))?
  fail "Node service oracle failed" unless output.status.ok
  output.stdout as Str
}

proc setup(root: FsRoot) -> Result[Path, Error] {
  let database = root.host_path()? / "services.db"
  with file = fs.open_file(database, create: true, exclusive: true)? { database.chmod(0o600) }
  let _ = oracle("setup", database)?
  database
}

proc compare(database: Path, query = "") -> Result[transport.Response, Error] {
  let expected = json.decode(oracle("read", database, query)?)?.require(Reference)?
  let actual = service_list.response(database, f"/api/v1/services{query}", NOW)?
  assert actual.status == expected.status
  assert actual.media == expected.media and actual.retry_after_seconds == null
  let decoded = json.decode(actual.body as Str)?
  assert json.encode(decoded)? == json.encode(expected.body)?
  actual
}

test empty_and_query_parameters {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    for query in ["", "?", "?ignored=1&ignored=2", "?x=%FF&other=a?b"] {
      let result = compare(database, query)?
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
    let result = compare(database, "?unused=yes")?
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
    let expired = compare(database)?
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
    let fallback = compare(database)?
    assert fallback.status == 200
    let service = json.decode(fallback.body as Str)?.require(Body)?.services[0]
    assert json.encode(service.latestDeployment)? == r"""{"status":"unavailable"}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE services SET host_ids = '{'")?
    }
    assert compare(database)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE services SET host_ids = '[]'")?
      let _ = db.execute("INSERT INTO service_probe_results(service,status,http_status,latency_ms,at_ms,checks,reason) VALUES ('web','ok',200,0,1,'{',NULL)")?
    }
    assert compare(database)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TABLE service_probe_results")?
    }
    assert compare(database)?.status == 500
  }
}

test transport_handoff_on_loopback {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let listener = net.listen("127.0.0.1", 0)?
    let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
    let server = listener.accept(timeout: 2s)?
    client.send(b"GET /api/v1/services?ignored=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", timeout: 2s)
    let request = transport.read_request(server)?
    assert request.method == "GET"
    let response = service_list.response(database, request.target, NOW)?
    transport.respond(server, response)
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
    let result = compare(database)?
    let rows = json.decode(result.body as Str)?.require(Body)?.services
    assert [row.name for row in rows] == (names |> sort())
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TABLE service_deployments")?
    }
    let fallback = compare(database)?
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
