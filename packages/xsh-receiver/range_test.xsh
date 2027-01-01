use fixture
use history
use receiver

const SECRET = "synthetic-gateway"
type Reply = {head: Bytes, body: Bytes}
type Oracle = {status: Int, body: Str, media: Str?}

proc exchange(database: Path, target: Str, authenticated = true, method = "GET") -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  let headers = if authenticated { f"Stats-Gateway-Secret: {SECRET}\r\nStats-Tailnet-Identity: user:synthetic\r\n" } else { "" }
  client.send(bytes.from_text(f"{method} {target} HTTP/1.1\r\nHost: localhost\r\n{headers}\r\n"), timeout: 2s)
  receiver.serve(server, database, SECRET, fixture.NOW + 1234)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  client.close()
  listener.close()
  guard let end = output.find(b"\r\n\r\n") else { fail "missing response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
}

proc node_history(database: Path, range: Str) -> Result[Oracle, Error] {
  let source = r"""
import {DatabaseSync} from 'node:sqlite';
import {InstallationCore} from './cloudflare/src/core/installation/installation.ts';
import {nodeSqlScopes} from './cloudflare/src/node/sql.ts';
const [path,range,clock,host] = process.argv.slice(1);
const db = new DatabaseSync(path);
try {
 const core = new InstallationCore({sql:nodeSqlScopes(db),clock:{now:()=>Number(clock)},scheduler:{pending:async()=>null,at:async()=>{}},operations:{invocation:()=>{},operation:()=>{}},probesServices:false},{projects:()=> '[]',deploymentsEnabled:()=>false});
 const response = await core.fetch(new Request(`https://installation/hosts/${host}/history?range=${range}&kind=summary`));
 process.stdout.write(JSON.stringify({status:response.status,media:response.headers.get('content-type'),body:Buffer.from(await response.arrayBuffer()).toString('hex')}));
} finally {db.close()}
"""
  let clock = f"{fixture.NOW + 1234}"
  let result = run.text node --input-type=module -e $source $database $range $clock ${fixture.HOST}
  json.decode(result)?.require()
}

proc populate(database: Path, count: Int, cadence: Int?) {
  let end = fixture.NOW / 15000 * 15000
  let start = end - 21600000
  with db = sqlite.open(database, mode: .ReadWrite)? {
    if let interval = cadence {
      let settings = f"""{{"profile":"persistent","sampleIntervalMs":{interval},"uploadIntervalMs":300000,"requestTimeoutMs":10000,"maxQueueSamples":120,"families":["cpu"]}}"""
      let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", [settings, fixture.HOST])?
    }
    if count > 0 {
      let _ = db.execute("BEGIN")?
      # Include both endpoints and two rows just outside the requested window.
      for i in range(count + 2) {
        let at = if i == 0 { start - 1 } else if i == count + 1 { end + 1 } else if count == 1 { start } else { start + (i - 1) * 21600000 / (count - 1) }
        let sample = f"""{{"atMs":"{at}","cpuCount":8,"uptimeMs":"{at}"}}"""
        let delta = if i % 2 == 0 { r"""{"intervalMs":70000,"cpu":{"user":"1","system":"1","idle":"1","total":"3"},"disks":{},"nets":{}}""" } else { r"""{"intervalMs":0,"disks":{},"nets":{}}""" }
        let seq = f"{i}"
        let _ = db.execute("INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) VALUES (?,?,?,?,?,?,?,?,?)", [fixture.HOST, "synthetic", seq, at, fixture.NOW, i, 70000, delta, sample])?
      }
      let _ = db.execute("COMMIT")?
    }
  }
}

test six_hour_history_matches_node_for_empty_sparse_and_dense {
  let cadences: List[Int?] = [null, 60000]
  for count in [0, 1, 3, 900, 901, 1801] {
    for cadence in cadences {
      with root = fs.tempdir_in(p".work/tmp")? {
        let database = fixture.setup(root)?
        populate(database, count, cadence)
        let reference = node_history(database, "6h")?
        assert reference.status == 200
        assert reference.media == "application/vnd.stats.history.v1"
        let actual = history.summary(database, fixture.HOST, fixture.NOW + 1234, range: .SixHours)?
        assert actual.hex() == reference.body
        let target = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
        let reply = exchange(database, target)?
        assert reply.head.starts_with(b"HTTP/1.1 200 ")
        assert reply.head.find(b"\r\nContent-Type: application/vnd.stats.history.v1\r\n") != null
        assert reply.body == actual
      }
    }
  }
}

test six_hour_rejects_bad_paths_methods_and_unauthorized {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let valid = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
    assert exchange(database, valid, authenticated: false)?.head.starts_with(b"HTTP/1.1 401 ")
    assert exchange(database, valid, method: "POST")?.head.starts_with(b"HTTP/1.1 404 ")
    for target in [f"/api/v1/hosts/{fixture.HOST}/history?range=12h&kind=summary", f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=disks", f"/api/v1/hosts/{fixture.HOST}/extra/history?range=6h&kind=summary", f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary&extra=1", "/api/v1/hosts/invalid/history?range=6h&kind=summary"] {
      assert exchange(database, target)?.head.starts_with(b"HTTP/1.1 404 ")
    }
    assert history.summary(database, fixture.HOST, 21599999, range: .SixHours) is Err(_)
    assert history.summary(database, "missing", fixture.NOW, range: .SixHours) is Err(_)
  }
}

test six_hour_linux_metrics_and_existing_hour_match_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let _ = fixture.oracle(.LinuxIngest, database)?
    for range in ["1h", "6h"] {
      let reference = node_history(database, range)?
      let actual = if range == "1h" { history.summary(database, fixture.HOST, fixture.NOW + 1234)? } else { history.summary(database, fixture.HOST, fixture.NOW + 1234, range: .SixHours)? }
      assert reference.status == 200 and actual.hex() == reference.body
    }
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE samples SET payload = ? WHERE host_id = ?", ["{\"gpu\":null}", fixture.HOST])?
    }
    assert history.summary(database, fixture.HOST, fixture.NOW + 1234, range: .SixHours) is Err(_)
    let target = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
    assert exchange(database, target)?.head.starts_with(b"HTTP/1.1 500 ")
  }
}
