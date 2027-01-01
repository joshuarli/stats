use service_detail
use transport

const NOW = 1793510460000
const NODE = p"/opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node"
const SETUP = "packages/xsh-receiver/oracle/service_list.mts"
type Reference = {status: Int, media: Str, body: Any}
type History = {deployments: List[Any], markers: List[Any]}
type Transitions = {service: Str, retentionMs: Int, limit: Int, transitions: List[Any]}

proc node(argv: List[Str]) -> Result[Str, Error] {
  let output = process.capture(process.command_argv(NODE, argv, env_clear: true, timeout: 30s))?
  fail f"Node oracle failed: {output.stderr as Str}" unless output.status.ok
  output.stdout as Str
}

proc setup(root: FsRoot) -> Result[Path, Error] {
  let database = root.host_path()? / "services.db"
  with file = fs.open_file(database, create: true, exclusive: true)? { database.chmod(0o600) }
  let _ = node([NODE.display(), SETUP, "setup", database.display(), f"{NOW}", ""])?
  database
}

proc reference(database: Path, target: Str, now_ms: Int) -> Result[Reference, Error] {
  let script = r"""
import { DatabaseSync } from 'node:sqlite';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [file, target, now] = process.argv.slice(1);
if (!target.startsWith('/api/v1/services/')) throw Error('target');
const db = new DatabaseSync(file, {readOnly: true});
try {
 const core = new InstallationCore({sql:nodeSqlScopes(db),clock:{now:()=>Number(now)},scheduler:{pending:async()=>null,at:async()=>{}},operations:{invocation:()=>{},operation:()=>{}},probesServices:false},{projects:()=> '[]',deploymentsEnabled:()=>false});
 const response = await core.fetch(new Request('http://127.0.0.1' + target.slice('/api/v1'.length)));
 process.stdout.write(JSON.stringify({status:response.status,media:response.headers.get('content-type'),body:await response.json()}));
} finally { db.close(); }
"""
  let result = node([NODE.display(), "--input-type=module", "-e", script, database.display(), target, f"{now_ms}"])?
  json.decode(result)?.require()
}

proc compare(database: Path, target: Str, now_ms = NOW) -> Result[transport.Response, Error] {
  let expected = reference(database, target, now_ms)?
  let actual = service_detail.response(database, target, now_ms)?
  assert actual.status == expected.status
  assert actual.media == expected.media and actual.retry_after_seconds == null
  let decoded = json.decode(actual.body as Str)?
  if json.encode(decoded)? != json.encode(expected.body)? {
    test.fail(f"{target}: got {json.encode(decoded)?}, Node {json.encode(expected.body)?}")
  }
  actual
}

proc add_service(db: SqliteDb, name: Str) {
  let _ = db.execute("INSERT INTO services(name,token_hash,host_ids,health_url,unit,created_at_ms) VALUES (?,'synthetic','[]','http://127.0.0.1/health',NULL,1)", [name])?
}

test queries_and_missing_service_precedence {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? { add_service(db, "web") }
    for endpoint in ["deployments", "health/transitions"] {
      for query in ["", "?", "?&", "?&&", "?x=1", "?x=1&x=2", "?=", "?%FF=x", "?ignored"] {
        let suffix = f"{endpoint}{query}"
        assert compare(database, f"/api/v1/services/missing/{suffix}")?.status == 404
        let response = compare(database, f"/api/v1/services/web/{suffix}")?
        assert response.status == (if query in ["", "?", "?&", "?&&"] { 200 } else { 400 })
      }
    }
    assert compare(database, "/api/v1/services/missing")?.status == 404
    for query in ["", "?", "?ignored=1&x=2"] {
      assert compare(database, f"/api/v1/services/web{query}")?.status == 200
    }
    assert service_detail.response(database, "/api/v1/services/web/deployments", 9007199254740992) is Err(_)
    assert service_detail.response(root.host_path()? / "missing.db", "/api/v1/services/web/deployments", NOW) is Err(_)
  }
}

test marker_retention_ties_and_pages {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      add_service(db, "web")
      add_service(db, "other")
      let _ = db.execute("BEGIN")?
      for i in range(1005) {
        let id = f"marker-{i}"
        let payload = f"{{\"id\":{json.encode(id)?},\"atMs\":{i},\"versions\":[]}}"
        let _ = db.execute("INSERT INTO service_deployments(service,marker_id,id,at_ms,host_ids,payload) VALUES ('web',?,?,?,'[\"synthetic\"]',?)", [id, id, NOW - 2592000000 + i / 2, payload])?
      }
      let _ = db.execute("INSERT INTO service_deployments(service,marker_id,id,at_ms,host_ids,payload) VALUES ('web','expired','expired',?,'[]','{\"id\":\"expired\"}'),('other','other','other',?,'[]','{\"id\":\"other\"}')", [NOW - 2592000001, NOW])?
      let _ = db.execute("COMMIT")?
    }
    let actual = compare(database, "/api/v1/services/web/deployments")?
    let history = json.decode(actual.body as Str)?.require(History)?
    assert history.deployments.len() == 1000 and history.markers.len() == 1000
    assert json.encode(history.deployments[0])? == r"""{"atMs":1004,"id":"marker-1004","versions":[]} """.trim()
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DELETE FROM service_deployments WHERE service = 'web' AND marker_id NOT IN ('expired','marker-0','marker-1')")?
    }
    let short = compare(database, "/api/v1/services/web/deployments")?
    let remaining = json.decode(short.body as Str)?.require(History)?
    assert remaining.deployments.len() == 2
    assert json.encode(remaining.deployments[0])? == r"""{"atMs":1,"id":"marker-1","versions":[]} """.trim()
  }
}

test cutoff_rounding_and_json_shapes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      add_service(db, "web")
      let _ = db.execute("BEGIN")?
      for clock in [-9007199254740991, 9007199254740991] {
        for offset in range(9) {
          let stamp = clock - 2592000000 + offset - 4
          let id = f"id-{clock}-{offset}"
          let _ = db.execute("INSERT INTO service_deployments(service,marker_id,id,at_ms,host_ids,payload) VALUES ('web',?,?,?,'[]','{}')", [id, id, stamp])?
        }
      }
      let _ = db.execute("COMMIT")?
    }
    for clock in [-9007199254740991, -9007199254740990, 9007199254740990, 9007199254740991] {
      assert compare(database, "/api/v1/services/web/deployments", clock)?.status == 200
    }
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO service_deployments(service,marker_id,id,at_ms,host_ids,payload) VALUES ('web','null','null',?,'[]','null')", [NOW])?
    }
    assert compare(database, "/api/v1/services/web/deployments")?.status == 500
  }
}

test transition_order_bound_and_old_rows {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      add_service(db, "web")
      let _ = db.execute("BEGIN")?
      for i in range(205) {
        let status = if i % 2 == 0 { "ok" } else { "down" }
        let _ = db.execute("INSERT INTO service_probe_transitions(service,at_ms,status,http_status,reason) VALUES ('web',?,?,?,?)", [i, status, if i % 2 == 0 { 200 } else { null }, if i % 2 == 0 { null } else { "synthetic" }])?
      }
      let _ = db.execute("COMMIT")?
    }
    let result = compare(database, "/api/v1/services/web/health/transitions")?
    let body = json.decode(result.body as Str)?.require(Transitions)?
    assert body.service == "web" and body.retentionMs == 604800000 and body.limit == 200
    assert body.transitions.len() == 200
    assert json.encode(body.transitions[0])? == r"""{"atMs":204,"httpStatus":200,"reason":null,"status":"ok"}"""
    assert json.encode(body.transitions[199])? == r"""{"atMs":5,"httpStatus":null,"reason":"synthetic","status":"down"}"""
  }
}

test database_failure_responses {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      add_service(db, "web")
      let _ = db.execute("UPDATE services SET host_ids = '{'")?
    }
    for endpoint in ["deployments", "health/transitions"] {
      assert compare(database, f"/api/v1/services/web/{endpoint}?bad=1")?.status == 500
    }
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE services SET host_ids = '[]'")?
      let _ = db.execute("INSERT INTO service_probe_results(service,status,http_status,latency_ms,at_ms,checks,reason) VALUES ('web','ok',200,0,1,'{',NULL)")?
    }
    assert compare(database, "/api/v1/services/web/deployments")?.status == 500
    assert compare(database, "/api/v1/services/web/health/transitions")?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DELETE FROM service_probe_results")?
      let _ = db.execute("INSERT INTO service_deployments(service,marker_id,id,at_ms,host_ids,payload) VALUES ('web','bad','bad',?,'[]','{')", [NOW])?
    }
    assert compare(database, "/api/v1/services/web/deployments")?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE service_deployments SET payload = '{\"id\":42}', host_ids = '{'")?
    }
    assert compare(database, "/api/v1/services/web/deployments")?.status == 500
    assert compare(database, "/api/v1/services/web/deployments?invalid=1")?.status == 400
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE service_deployments SET host_ids = '[]'")?
    }
    assert compare(database, "/api/v1/services/web/deployments")?.status == 200
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TABLE service_deployments")?
      let _ = db.execute("DROP TABLE service_probe_transitions")?
    }
    assert compare(database, "/api/v1/services/web/deployments")?.status == 500
    assert compare(database, "/api/v1/services/web/health/transitions")?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE services SET health_url = NULL")?
      let _ = db.execute("DROP TABLE service_probe_results")?
    }
    assert compare(database, "/api/v1/services/web/deployments?invalid=1")?.status == 400
    assert compare(database, "/api/v1/services/missing/health/transitions")?.status == 404
  }
}

test service_detail_and_health_match_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO services(name,token_hash,host_ids,health_url,unit,created_at_ms,expected_producers,lifecycle) VALUES ('web','synthetic',' [\"h_1\", \"h_2\"] ','http://127.0.0.1/health','req.s',1,3,'continuous'),('finite','synthetic','[]',NULL,NULL,2,NULL,'finite')")?
      let _ = db.execute("INSERT INTO service_probe_results(service,status,http_status,latency_ms,at_ms,checks,reason) VALUES ('web','degraded',503,9,123,?, 'synthetic')", [r"""{"b":[{"status":"degraded"}],"a":null}"""])?
      let _ = db.execute("BEGIN")?
      let bucket = (NOW / 300000) * 300000
      for i in range(13) {
        let at = bucket - i * 300000
        let _ = db.execute("INSERT INTO project_samples(project,metric,bucket_ms,value) VALUES ('service:web','probe.health.up',?,?),('service:web','probe.health.ms',?,?)", [at, if i % 3 == 0 { 0 } else { 1 }, at, i])?
      }
      let hour = (NOW / 3600000) * 3600000
      for i in range(12) {
        let at = hour - i * 3600000
        let _ = db.execute("INSERT INTO project_hours(project,metric,hour_ms,value) VALUES ('service:web','probe.health.up',?,?),('service:web','probe.health.ms',?,?)", [at, 1, at, 2 + i])?
      }
      let _ = db.execute("COMMIT")?
    }
    let detail = compare(database, "/api/v1/services/web?ignored=1")?
    assert json.encode(json.decode(detail.body as Str)?)? == json.encode(json.decode(r"""{"name":"web","hostIds":["h_1","h_2"],"healthUrl":"http://127.0.0.1/health","unit":"req.s","expectedProducers":3,"createdAtMs":1,"health":{"status":"degraded","httpStatus":503,"ms":9,"atMs":123,"checks":{"b":[{"status":"degraded"}],"a":null},"reason":"synthetic"}}""")?)?
    let finite = compare(database, "/api/v1/services/finite")?
    assert json.encode(json.decode(finite.body as Str)?)? == json.encode(json.decode(r"""{"name":"finite","hostIds":[],"healthUrl":null,"unit":null,"lifecycle":"finite","createdAtMs":2,"health":{"status":"unprobed"}}""")?)?
    for query in [
      f"?fromMs={NOW - 3600000}&toMs={NOW}",
      f"?toMs={NOW}&fromMs={NOW - 86400000}",
      f"?fromMs={NOW - 2592000000}&toMs={NOW}",
      f"?fromMs={NOW - 8 * 86400000}&toMs={NOW}",
    ] {
      let _ = compare(database, f"/api/v1/services/web/health{query}")?
    }
    for query in [
      "", "?", "?fromMs=1", f"?fromMs={NOW}&toMs={NOW}", f"?fromMs={NOW + 1}&toMs={NOW}",
      f"?fromMs={NOW - 1}&toMs={NOW}&x=1", f"?fromMs={NOW - 1}&fromMs={NOW - 2}&toMs={NOW}",
      "?fromMs=&toMs=", "?fromMs=1.5&toMs=2", "?fromMs=9007199254740992&toMs=9007199254740993",
      "?fromMs=1_0&toMs=2", "?fromMs=NaN&toMs=2", "?fromMs=0x10&toMs=0x20",
    ] {
      assert compare(database, f"/api/v1/services/web/health{query}")?.status == 400
    }
    assert compare(database, "/api/v1/services/missing/health?fromMs=1&toMs=2")?.status == 404
    assert compare(database, "/api/v1/services/web/health?fromMs=https://x&toMs=2")?.status == 400
  }
}
