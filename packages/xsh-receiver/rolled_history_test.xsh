use fixture
use history_window
use node_control
use receiver

const SECRET = "synthetic-gateway"
type Reply = {head: Bytes, body: Bytes}
type Seed = {bucket: Int, payload: Str, resolution: Str}

proc exchange(database: Path, target: Str, now: Int, authenticated = true) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  let headers = if authenticated { f"Stats-Gateway-Secret: {SECRET}\r\nStats-Tailnet-Identity: user:synthetic\r\n" } else { "" }
  client.send(bytes.from_text(f"GET {target} HTTP/1.1\r\nHost: localhost\r\n{headers}\r\n"), timeout: 2s)
  receiver.serve(server, database, SECRET, now)
  server.close()
  var output = b""
  while true {
    let part = client.recv(65536, timeout: 2s)?
    break when part.is_empty()
    output = bytes.concat([output, part])
  }
  client.close()
  listener.close()
  guard let end = output.find(b"\r\n\r\n") else { fail "missing response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
}

proc seeds() -> Result[List[Seed], Error] {
  let source = r"""
import {readFileSync} from 'node:fs';
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const linux=JSON.parse(readFileSync('fixtures/v2/sources/linux-normal.json')).samples;
const mac=JSON.parse(readFileSync('fixtures/v2/sources/macos-normal.json')).samples;
const service=JSON.parse(readFileSync('fixtures/v2/sources/services.json')).samples;
const samples=linux.map((s,i)=>({...s,gpu:mac[i].gpu,power:mac[i].power,services:service[i].services}));
const raw=samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i?15000:0)}));
const now=1793510460000, end=Math.floor(now/15000)*15000, rows=[];
for(const [resolution,unit,count] of [['1m',60000,1001],['1h',3600000,721]]) {
 const indices=[-1,...Array.from({length:count},(_,i)=>i),...(resolution==='1m'?[1440,1441]:[])];
 for(const i of indices) {
  const bucket=Math.floor(end/unit)*unit-i*unit;
  const p=rollupFromRaw(raw,bucket,unit,null);
  if(i%3===1) { delete p.cpu; delete p.swap; delete p.gpu; delete p.power; p.gauges={};p.psi={}; }
  if(i%7===0) p.gauges.uptimeMs={sum:Number('18446744073709551615'),count:1};
  rows.push({resolution,bucket,payload:JSON.stringify(p)});
 }
}
process.stdout.write(JSON.stringify(rows));
"""
  let output = run.text node --input-type=module -e $source
  json.decode(output)?.require()
}

proc seed(database: Path, values: List[Seed], cadence: Int?) {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    if let interval = cadence {
      let profile = f"""{{"profile":"persistent","sampleIntervalMs":{interval},"uploadIntervalMs":300000,"requestTimeoutMs":10000,"maxQueueSamples":120,"families":["cpu"]}}"""
      let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", [profile, fixture.HOST])?
    }
    let _ = db.execute("BEGIN")?
    for value in values {
      let _ = db.execute("INSERT INTO rollups (host_id,resolution,bucket_ms,coverage_ms,partial,payload) VALUES (?,?,?,0,1,?)", [fixture.HOST, value.resolution, value.bucket, value.payload])?
    }
    let hour = fixture.NOW / 3600000 * 3600000
    let _ = db.execute("INSERT INTO rollup_pending_hours (host_id,hour_ms) VALUES (?,?)", [fixture.HOST, hour])?
    let _ = db.execute("COMMIT")?
  }
}

proc dense_range(range: history_window.Range) {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let control = fixture.setup(right)?
      let values = seeds()?
      seed(native, values, null)
      seed(control, values, null)
      let expected = node_control.fleet_response(control, range, fixture.NOW)?
      assert expected.status == 200
      let actual = fixture.read_history(native, fixture.HOST, fixture.NOW, range:, with_devices: true)?
      assert actual == expected.body, f"dashboard frame differs for {range}"
    }
  }
}

test dense_day_dashboard_history_matches_node_after_hour_finalization {
  let range: history_window.Range = .Day
  dense_range(range)
}
test dense_month_dashboard_history_matches_node_after_hour_finalization {
  let range: history_window.Range = .Month
  dense_range(range)
}

proc rolled_case(range: history_window.Range, cadence: Bool) {
  let values = seeds()?
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      let interval = if cadence { 120000 } else { null }
      seed(native, values, interval)
      seed(reference, values, interval)
      for clock in [fixture.NOW, fixture.NOW + 1234] {
        let label = if range == .Day { "24h" } else if range == .Week { "7d" } else { "30d" }
        let expected = node_control.history_response(reference, range, clock)?
        let target = f"/api/v1/hosts/{fixture.HOST}/history?range={label}&kind=summary"
        let actual = exchange(native, target, clock)?
        assert expected.status == 200 and expected.media == "application/vnd.stats.history.v1"
        assert actual.head.starts_with(b"HTTP/1.1 200 ")
        assert actual.head.find(b"\r\nContent-Type: application/vnd.stats.history.v1\r\n") != null
        assert actual.body == expected.body, f"frame differs: range={label}, clock={clock}, cadence={cadence}"
      }
    }
  }
}

test rolled_day_matches_real_node_through_receiver {
  let range: history_window.Range = .Day
  rolled_case(range, false)
}
test rolled_week_matches_real_node_through_receiver {
  let range: history_window.Range = .Week
  rolled_case(range, false)
}
test rolled_month_matches_real_node_through_receiver {
  let range: history_window.Range = .Month
  rolled_case(range, false)
}
test rolled_day_cadence_matches_real_node_through_receiver {
  let range: history_window.Range = .Day
  rolled_case(range, true)
}
test rolled_week_cadence_matches_real_node_through_receiver {
  let range: history_window.Range = .Week
  rolled_case(range, true)
}
test rolled_month_cadence_matches_real_node_through_receiver {
  let range: history_window.Range = .Month
  rolled_case(range, true)
}

test empty_unknown_malformed_and_hour_failure {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      let ranges: List[history_window.Range] = [.Day, .Week, .Month]
      for range in ranges {
        let label = if range == .Day { "24h" } else if range == .Week { "7d" } else { "30d" }
        let expected = node_control.history_response(reference, range, fixture.NOW + 1)?
        let target = f"/api/v1/hosts/{fixture.HOST}/history?range={label}&kind=summary"
        let actual = exchange(native, target, fixture.NOW + 1)?
        assert actual.head.starts_with(b"HTTP/1.1 200 ") and actual.body == expected.body
        assert exchange(native, target, fixture.NOW, authenticated: false)?.head.starts_with(b"HTTP/1.1 401 ")
      }
      let unknown = "h_ffffffffffffffffffffffffffffffff"
      let expected = node_control.history_response(reference, .Day, fixture.NOW, host: .Missing)?
      let actual = exchange(native, f"/api/v1/hosts/{unknown}/history?range=24h&kind=summary", fixture.NOW)?
      assert expected.status == 404 and actual.head.starts_with(b"HTTP/1.1 404 ") and actual.body == expected.body
      assert exchange(native, f"/api/v1/hosts/{fixture.HOST}/history?range=31d&kind=summary", fixture.NOW)?.head.starts_with(b"HTTP/1.1 400 ")
      let extra = exchange(native, f"/api/v1/hosts/{fixture.HOST}/history?range=24h&kind=summary&extra=1", fixture.NOW)?
      assert extra.head.starts_with(b"HTTP/1.1 200 ") and extra.body == node_control.history_response(reference, .Day, fixture.NOW)?.body
      let wrong_path = f"/api/v1/hosts/{fixture.HOST}/other/history?range=7d&kind=summary"
      assert exchange(native, wrong_path, fixture.NOW)?.head.starts_with(b"HTTP/1.1 404 ")
      let minute = fixture.NOW / 60000 * 60000
      let invalid = f"""{{"v":1,"bucketMs":{minute},"samples":1,"coverageMs":0,"partial":true,"cpu":{{"user":"bad","system":"0","idle":"0","total":"1"}},"gauges":{{}},"psi":{{}},"disks":{{}},"nets":{{}},"filesystems":{{}}}}"""
      with db = sqlite.open(native, mode: .ReadWrite)? {
        let _ = db.execute("INSERT INTO rollups (host_id,resolution,bucket_ms,coverage_ms,partial,payload) VALUES (?, '1m', ?, 0, 1, ?)", [fixture.HOST, minute, invalid])?
      }
      let bad_target = f"/api/v1/hosts/{fixture.HOST}/history?range=24h&kind=summary"
      assert exchange(native, bad_target, fixture.NOW)?.head.starts_with(b"HTTP/1.1 500 ")
      with db = sqlite.open(native, mode: .ReadWrite)? {
        let _ = db.execute("DELETE FROM rollups WHERE host_id = ?", [fixture.HOST])?
      }
      let hour = fixture.NOW / 3600000 * 3600000
      with db = sqlite.open(native, mode: .ReadWrite)? {
        let _ = db.execute("INSERT INTO rollup_pending_hours (host_id,hour_ms) VALUES (?,?)", [fixture.HOST, hour])?
        let _ = db.execute("CREATE TRIGGER reject_hour BEFORE DELETE ON rollup_pending_hours BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")?
      }
      with db = sqlite.open(reference, mode: .ReadWrite)? {
        let _ = db.execute("INSERT INTO rollup_pending_hours (host_id,hour_ms) VALUES (?,?)", [fixture.HOST, hour])?
        let _ = db.execute("CREATE TRIGGER reject_hour BEFORE DELETE ON rollup_pending_hours BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")?
      }
      let target = f"/api/v1/hosts/{fixture.HOST}/history?range=30d&kind=summary"
      let actual_error = exchange(native, target, fixture.NOW)?
      let expected_error = node_control.history_response(reference, .Month, fixture.NOW)?
      assert actual_error.head.starts_with(b"HTTP/1.1 500 ")
      assert expected_error.status == 500 and actual_error.body == expected_error.body
      with db = sqlite.open(native, mode: .ReadOnly)? {
        assert sqlite.rows(db, "SELECT hour_ms FROM rollup_pending_hours WHERE host_id = ?", [fixture.HOST])?.len() == 1
      }
      with db = sqlite.open(reference, mode: .ReadOnly)? {
        assert sqlite.rows(db, "SELECT hour_ms FROM rollup_pending_hours WHERE host_id = ?", [fixture.HOST])?.len() == 1
      }
    }
  }
}

test maximum_u64_uptime_ingest_to_long_history {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      let now = fixture.NOW
      let input = f"""{{"hostId":"{fixture.HOST}","bootId":"3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f","samples":[{{"seq":"1","atMs":"{now}","monoMs":"1","uptimeMs":"18446744073709551615"}}]}}"""
      let frame = node_control.call(.Encode, native, input)?
      assert node_control.ingest(native, frame)? == node_control.ingest(reference, frame)?
      let ranges: List[history_window.Range] = [.Day, .Month]
      for range in ranges {
        let label = if range == .Day { "24h" } else { "30d" }
        let expected = node_control.history_response(reference, range, now)?
        let target = f"/api/v1/hosts/{fixture.HOST}/history?range={label}&kind=summary"
        let actual = exchange(native, target, now)?
        assert actual.head.starts_with(b"HTTP/1.1 200 ") and actual.body == expected.body
      }
    }
  }
}
