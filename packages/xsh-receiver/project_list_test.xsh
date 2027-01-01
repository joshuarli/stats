use fixture
use project_list
use transport

const NOW = 1793510460000
const NODE = p"/opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node"
const ONE = r"""{"id":"alpha","name":"Alpha","worker":"worker_1","workerBilling":"cpu-only","buckets":[],"durableObjectNamespaces":[],"d1Databases":[],"probes":[]}"""
type Reference = {status: Int, media: Str?, body: Any}

proc oracle(database: Path, projects: Str, now_ms: Int) -> Result[Reference, Error] {
  # The actual production inner handler; no socket and no inherited environment.
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [file, projects, clock] = process.argv.slice(1);
const db = new DatabaseSync(file, {readOnly: true});
try {
  const core = new InstallationCore({sql: nodeSqlScopes(db), clock: {now: () => Number(clock)}, scheduler: {pending: async () => null, at: async () => {}}, operations: {invocation: () => {}, operation: () => {}}, probesServices: false}, {projects: () => projects, deploymentsEnabled: () => false});
  const response = await core.fetch(new Request('http://127.0.0.1/projects'));
  process.stdout.write(JSON.stringify({status: response.status, media: response.headers.get('content-type'), body: await response.json()}));
} finally { db.close(); }
"""
  let argv = [NODE.display(), "--input-type=module", "-e", source, database.display(), projects, f"{now_ms}"]
  let output = process.capture(process.command_argv(NODE, argv, env_clear: true, timeout: 30s))?
  fail f"oracle failed: {output.stderr.decode_lossy()}" unless output.status.ok
  json.decode(output.stdout as Str)?.require()
}

proc compare(database: Path, projects: Str, now_ms = NOW) -> Result[transport.Response, Error] {
  let expected = oracle(database, projects, now_ms)?
  let actual = project_list.response(database, projects, now_ms)?
  assert actual.status == expected.status
  assert actual.media == expected.media and actual.retry_after_seconds == null
  assert json.encode(json.decode(actual.body as Str)?)? == json.encode(expected.body)?
  actual
}

test registry_contract {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    assert compare(database, "[]")?.status == 200
    assert compare(database, f"[{ONE}]")?.status == 200
    let full = r"""[{"id":"z-9","name":"A 🚀","worker":"9_foo-bar","workerBilling":"requests-and-cpu","buckets":["aa","9-"],"durableObjectNamespaces":["0123456789abcdef0123456789abcdef"],"d1Databases":["01234567-89ab-cdef-0123-456789abcdef"],"probes":[{"name":"ready","url":"https://127.0.0.1/health?q=ok"}]}]"""
    assert compare(database, full)?.status == 200
    let failures = ["", "{", "{}", "[null]", "[{}]", f"[{ONE},{ONE}]", f"[{ONE.replace("\"alpha\"", with: "\"Alpha\"")}]", f"[{ONE.replace("\"Alpha\"", with: "\" Alpha\"")}]", f"[{ONE.replace("\"worker_1\"", with: "\"x.y\"")}]", f"[{ONE.replace("\"cpu-only\"", with: "\"other\"")}]", f"[{ONE.replace("\"buckets\":[]", with: "\"buckets\":[\"aa\",\"aa\"]")}]", f"[{ONE.replace("\"buckets\":[]", with: "\"buckets\":[\"a\"]")}]", f"[{ONE.replace("\"probes\":[]", with: "\"probes\":[{\"name\":\"a\",\"url\":\"http://127.0.0.1/\"}]")}]", f"[{ONE.replace("\"probes\":[]", with: "\"probes\":[{\"name\":\"a\",\"url\":\"https://127.0.0.1/#fragment\"}]")}]", f"[{ONE.replace("\"probes\":[]", with: "\"probes\":[{\"name\":\"a\",\"url\":\"https://user@127.0.0.1/\"}]")}]", f"[{ONE.replace("\"id\":", with: "\"unknown\":1,\"id\":")}]", f"[{ONE.replace("\"buckets\":[]", with: "\"buckets\":null")}]" ]
    for invalid in failures { assert compare(database, invalid)?.status == 503 }
    let eight = [f"\"bucket-{i}\"" for i in range(8)]
    let valid = ONE.replace("\"buckets\":[]", with: f"\"buckets\":[{eight.join(",")}]")
    assert compare(database, f"[{valid}]")?.status == 200
    let nine = [@eight, "\"extra\""]
    let invalid = ONE.replace("\"buckets\":[]", with: f"\"buckets\":[{nine.join(",")}]")
    assert compare(database, f"[{invalid}]")?.status == 503
    let name32 = "🚀".repeat(32)?
    let name33 = "🚀".repeat(33)?
    assert compare(database, f"[{ONE.replace("Alpha", with: name32)}]")?.status == 200
    assert compare(database, f"[{ONE.replace("Alpha", with: name33)}]")?.status == 503
  }
}

test duplicate_keys_match_node_last_wins {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let cases = [
      f"[{ONE.replace("\"id\":", with: "\"id\":\"wrong\",\"id\":")}]",
      f"[{ONE.replace("\"name\":", with: "\"name\":\"Wrong\",\"\\u006eame\":")}]",
      f"[{ONE.replace("\"buckets\":[]", with: "\"buckets\":null,\"buckets\":[]")}]",
      f"[{ONE.replace("\"probes\":[]", with: "\"probes\":[{\"name\":\"a\",\"url\":\"https://127.0.0.1/\",\"name\":\"b\"}]")}]",
    ]
    for duplicate in cases {
      let result = compare(database, duplicate)?
      assert result.status == 200, duplicate
    }
    let invalid = f"[{ONE.replace("\"buckets\":[]", with: "\"buckets\":[],\"buckets\":null")}]"
    assert compare(database, invalid)?.status == 503
  }
}

test collector_deployments_and_invalid_payloads {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let config = f"[{ONE},{ONE.replace("alpha", with: "beta")} ]"
    let empty = compare(database, config)?
    assert "\"stale\":true" in empty.body as Str
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO collector_runs(at_ms,ok,detail,rows_read,duration_ms) VALUES (?,1,'ok',0,0),(?,0,'synthetic failure',0,0)", [NOW - 900000, NOW - 100])?
      let _ = db.execute("INSERT INTO project_deployments(project,worker,id,at_ms,payload) VALUES ('alpha','worker_1','old',?,?),('alpha','worker_1','z',?,?),('alpha','worker_1','a',?,?),('beta','worker_1','bad',?,?)", [NOW - 2592000001, r"""{"versions":[]}""", NOW, r"""{"id":"z","versions":[]}""", NOW, r"""{"id":"a","versions":[{"id":"v1"},{"id":"missing"},{"id":"v1"}]}""", NOW, "{"])?
      let _ = db.execute("INSERT INTO project_deployment_versions(project,worker,id,fetched_at_ms,payload) VALUES ('alpha','worker_1','v1',?,?)", [NOW, r"""{"id":"v1","label":"synthetic"}"""])?
    }
    let result = compare(database, config)?
    let body = result.body as Str
    assert "\"stale\":true" in body and "synthetic failure" in body
    assert "\"status\":\"unavailable\"" in body
    assert compare(database, config, NOW - 1)?.status == 200
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE project_deployments SET payload = ? WHERE project = 'alpha' AND id = 'a'", [r"""{"versions":null}"""])?
    }
    assert compare(database, config)?.status == 200
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TABLE project_deployments")?
    }
    assert compare(database, config)?.status == 200
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TABLE collector_runs")?
    }
    assert compare(database, config)?.status == 500
    assert compare(database, "not json")?.status == 503
    assert project_list.response(database, "[]", 9007199254740992) is Err(_)
    assert project_list.response(root.host_path()? / "missing.db", "[]", NOW) is Err(_)
  }
}
