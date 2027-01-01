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
    assert service_detail.response(database, "/api/v1/services/web", NOW) is Err(_)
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
