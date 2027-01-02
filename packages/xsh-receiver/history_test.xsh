use fixture

type EnergyRow = {payload: Str, delta: Str}

test gpu_and_power_history_matches_node [fs, process, error] {
  tempdir dir {
    let database = dir / "energy.sqlite"
    let generator = r"""
import {readFileSync} from 'node:fs'; import {computeDelta} from './cloudflare/src/delta.ts';
const files=['gpu-power','linux-power']; const cases=[]; let at=3601000;
for(const file of files) { const samples=JSON.parse(readFileSync(`fixtures/v2/sources/${file}.json`)).samples; for(let i=0;i<samples.length;i++){const s={...samples[i],atMs:String(at)}; cases.push({payload:JSON.stringify(s),delta:JSON.stringify(computeDelta(i?samples[i-1]:undefined,s,1000))});at+=1000;} }
for(const [sample,delta] of [[{services:[{name:'web',cpuUsec:'10'}],unavailable:['gpu']},{intervalMs:1000,disks:{},nets:{}}],[{cpu:{user:'1',system:'2',idle:'3',total:'6'},gpu:{active:'4',total:'8'}},{intervalMs:1000,cpu:{user:'1',system:'1',idle:'1',total:'3'},gpu:{active:'1',total:'3'},power:{cpuNj:'1',gpuNj:'18446744073709551615',systemMwSum:'1001',systemReadings:'2',batteryMwSum:'3333',batteryReadings:'3'},disks:{},nets:{}}],[{gpu:{active:'0',total:'0'}},{intervalMs:0,gpu:{active:'0',total:'0'},power:{cpuNj:'1',systemMwSum:'0',systemReadings:'0'},disks:{},nets:{}}]]) {cases.push({payload:JSON.stringify({...sample,atMs:String(at)}),delta:JSON.stringify(delta)});at+=1000;}
process.stdout.write(JSON.stringify(cases));
"""
    let generated = run.text node --input-type=module -e $generator
    let rows = json.decode(generated)?.require(List[EnergyRow])?
    with db = sqlite.open(database)? {
      let _ = db.execute("CREATE TABLE stats_maintenance (id INTEGER PRIMARY KEY, state TEXT)")?
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, delta TEXT, payload TEXT)")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
      for i in range(rows.len()) {
        let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3601000 + i * 1000, i, rows[i].delta, rows[i].payload])?
      }
    }
    let source = r"""
import {DatabaseSync} from 'node:sqlite'; import {rowPoints} from './cloudflare/src/aggregate.ts'; import {hostHistoryColumns,encodeHostHistory} from './cloudflare/src/history-frame.ts'; const db=new DatabaseSync(process.argv[1],{readOnly:true}); const rows=db.prepare('SELECT payload,delta FROM samples WHERE host_id=? ORDER BY at_ms,mono_ms').all('host'); const points=rows.map(row=>rowPoints({sample:JSON.parse(row.payload),delta:JSON.parse(row.delta)}).summary); process.stdout.write(Buffer.from(encodeHostHistory(hostHistoryColumns({hostId:'host',range:'1h',kind:'summary',fromMs:15000,toMs:3615000,resolution:'raw',stepMs:15000,points}))).toString('hex'));
"""
    let expected = run.text node --input-type=module -e $source $database
    assert fixture.read_history(database, "host", 3615000)?.hex() == expected
    with db = sqlite.open(database)? {
      for invalid in ["""{"gpu":null}""", """{"power":{"cpuNj":null}}""", """{"services":null}""", """{"unavailable":null}"""] {
        let _ = db.execute("UPDATE samples SET payload = ? WHERE mono_ms = 0", [invalid])?
        assert fixture.read_history(database, "host", 3615000) is Err(_)
      }
      let _ = db.execute("UPDATE samples SET payload = ? WHERE mono_ms = 0", [rows[0].payload])?
      for invalid in ["""{"intervalMs":1,"gpu":null}""", """{"intervalMs":1,"gpu":{"active":"1","total":"-1"}}""", """{"intervalMs":1,"power":{"systemMwSum":"1"}}"""] {
        let _ = db.execute("UPDATE samples SET delta = ? WHERE mono_ms = 0", [invalid])?
        assert fixture.read_history(database, "host", 3615000) is Err(_)
      }
    }
  }
}

test psi_history_matches_node_from_sql {
  tempdir dir {
    let database = dir / "psi.sqlite"
    let fixture_source = r"""import {readFileSync} from 'node:fs'; process.stdout.write(JSON.stringify(['linux-normal','linux-normal-system'].map((name,i)=>JSON.stringify({atMs:String(3605000+i*1000),psi:JSON.parse(readFileSync(`fixtures/v2/sources/${name}.json`)).samples[0].psi}))));"""
    let fixture_json = run.text node --input-type=module -e $fixture_source
    let fixtures = json.decode(fixture_json)?.require(List[Str])?
    with db = sqlite.open(database)? {
      let _ = db.execute("CREATE TABLE stats_maintenance (id INTEGER PRIMARY KEY, state TEXT)")?
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, delta TEXT, payload TEXT)")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
      let values = [
        """{"atMs":"3601000","psi":{"cpu":{"some10":"0.01","some60":"2.50","some300":"999999.99","total":"18446744073709551615"}}}""",
        """{"atMs":"3602000"}""",
        """{"atMs":"3603000","psi":{"memory":{"some10":"1.23","some60":"0.00","some300":"10.10","total":"2","full10":"0.01","full60":"0.02","full300":"0.03","fullTotal":"3"},"io":{"some10":"0.00","some60":"1.00","some300":"2.00","total":"4"}}}""",
        """{"atMs":"3604000","psi":{"cpu":{"some10":"9.99","some60":"8.88","some300":"7.77","total":"0","full10":"3.00","full60":"2.00","full300":"1.00","fullTotal":"0"},"io":{"some10":"3.00","some60":"2.00","some300":"1.00","total":"1"}}}""",
      ]
      for i in range(values.len()) {
        let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3601000 + i * 1000, i, """{"intervalMs":1000,"disks":{},"nets":{}}""", values[i]])?
      }
      for i in range(fixtures.len()) {
        let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3605000 + i * 1000, 4 + i, """{"intervalMs":1000,"disks":{},"nets":{}}""", fixtures[i]])?
      }
    }
    let source = r"""
import {DatabaseSync} from 'node:sqlite'; import {rowPoints} from './cloudflare/src/aggregate.ts'; import {hostHistoryColumns,encodeHostHistory} from './cloudflare/src/history-frame.ts';
const db=new DatabaseSync(process.argv[1],{readOnly:true}); const rows=db.prepare('SELECT payload,delta FROM samples WHERE host_id=? ORDER BY at_ms,mono_ms').all('host');
const points=rows.map(row=>rowPoints({sample:JSON.parse(row.payload),delta:JSON.parse(row.delta)}).summary);
process.stdout.write(Buffer.from(encodeHostHistory(hostHistoryColumns({hostId:'host',range:'1h',kind:'summary',fromMs:15000,toMs:3615000,resolution:'raw',stepMs:15000,points}))).toString('hex'));
"""
    let expected = run.text node --input-type=module -e $source $database
    assert fixture.read_history(database, "host", 3615000)?.hex() == expected
    with db = sqlite.open(database)? {
      for invalid in ["""{"psi":null}""", """{"psi":{}}""", """{"psi":{"cpu":null}}""", """{"psi":{"cpu":{"some10":"1.00","some60":"0.00","some300":"0.00","total":"0","full10":"0.00"}}}"""] {
        let _ = db.execute("UPDATE samples SET payload = ? WHERE mono_ms = 0", [invalid])?
        assert fixture.read_history(database, "host", 3615000) is Err(_)
      }
    }
  }
}

proc setup(database: Path) {
  with db = sqlite.open(database)? {
    let _ = db.execute("CREATE TABLE stats_maintenance (id INTEGER PRIMARY KEY, state TEXT)")?
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, delta TEXT, payload TEXT)")?
    let _ = db.execute("INSERT INTO hosts VALUES (?, ?)", ["host", "{\"sampleIntervalMs\":1000}"])?
    let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3601000, 1, "{\"intervalMs\":0,\"disks\":{},\"nets\":{}}", "{}"])?
    let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3602000, 2, "{\"intervalMs\":2000,\"cpu\":{\"user\":\"1\",\"system\":\"1\",\"idle\":\"1\",\"total\":\"3\"},\"disks\":{},\"nets\":{}}", "{\"cpuCount\":8}"])?
    let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["other", 3602000, 2, "{}", "{}"])?
  }
}

pure f64(data: Bytes, offset: Int) -> Result[Float, Error] {
  bytes.unpack_float(data, offset, "binary64", "little")
}

test test_summary_columns_and_coverage {
  tempdir dir {
    let database = dir / "test.sqlite"
    setup(database)
    let frame = fixture.read_history(database, "host", 3615000)?
    assert frame[..4] == b"STC1"
    let metadata_length = bytes.unpack_le(frame, 4, offset: 8)?
    let data = (16 + metadata_length + 7) / 8 * 8
    assert f64(frame, data)? == 3601000.0
    assert f64(frame, data + 8)? == 3602000.0
    assert f64(frame, data + 16)? == 0.0
    assert f64(frame, data + 24)? == 1000.0
    assert bytes.unpack_le(frame, 1, offset: data + 40)? == 2
    assert f64(frame, data + 56)? == 8.0
    assert bytes.unpack_le(frame, 1, offset: data + 64)? == 2
    assert bytes.unpack_le(frame, 1, offset: data + 73)? == 1
    assert bytes.unpack_le(frame, 1, offset: data + 80)? == 2
    assert f64(frame, data + 96)? == 33.333
    assert fixture.read_history(database, "missing", 3615000) is Err(_)
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE samples SET payload = ? WHERE host_id = ? AND mono_ms = ?", ["{\"load\":{}}", "host", 2])?
    }
    assert fixture.read_history(database, "host", 3615000) is Err(_)
  }
}

test load_history_matches_node_from_sql {
  tempdir dir {
    let database = dir / "load.sqlite"
    with db = sqlite.open(database)? {
      let _ = db.execute("CREATE TABLE stats_maintenance (id INTEGER PRIMARY KEY, state TEXT)")?
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, delta TEXT, payload TEXT)")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
      let delta = """{"intervalMs":1000,"disks":{},"nets":{}}"""
      let values = [
        """{"atMs":"3601000","load":{"one":"0.000","five":"0.001","fifteen":"999999.999"}}""",
        """{"atMs":"3602000"}""",
        """{"atMs":"3603000","load":{"one":"1.234","five":"0.000","fifteen":"12.500"}}""",
      ]
      for i in range(values.len()) {
        let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3601000 + i * 1000, i, delta, values[i]])?
      }
    }
    let source = r"""
import {DatabaseSync} from 'node:sqlite';
import {rowPoints} from './cloudflare/src/aggregate.ts';
import {hostHistoryColumns, encodeHostHistory} from './cloudflare/src/history-frame.ts';
const db = new DatabaseSync(process.argv[1], {readOnly: true});
const rows = db.prepare('SELECT payload, delta FROM samples WHERE host_id = ? ORDER BY at_ms, mono_ms').all('host');
const points = rows.map(row => rowPoints({sample: JSON.parse(row.payload), delta: JSON.parse(row.delta)}).summary);
const frame = encodeHostHistory(hostHistoryColumns({hostId: 'host', range: '1h', kind: 'summary', fromMs: 15000, toMs: 3615000, resolution: 'raw', stepMs: 15000, points}));
process.stdout.write(Buffer.from(frame).toString('hex'));
"""
    let expected = run.text node --input-type=module -e $source $database
    assert fixture.read_history(database, "host", 3615000)?.hex() == expected
    with db = sqlite.open(database)? {
      for payload in [
        """{"load":{}}""",
        """{"load":null}""",
        """{"load":{"one":"1","five":"0.000","fifteen":"0.000"}}""",
        """{"load":{"one":"1.0000","five":"0.000","fifteen":"0.000"}}""",
        """{"load":{"one":"-1.000","five":"0.000","fifteen":"0.000"}}""",
        """{"load":{"one":"1000000.000","five":"0.000","fifteen":"0.000"}}""",
        """{"load":{"one":"01.000","five":"0.000","fifteen":"0.000"}}""",
        """{"load":{"one":"0.000","five":"0.000","fifteen":"0.000","other":1}}""",
        """{"mem":{}}""",
      ] {
        let _ = db.execute("UPDATE samples SET payload = ? WHERE mono_ms = 0", [payload])?
        assert fixture.read_history(database, "host", 3615000) is Err(_)
      }
      let _ = db.execute("UPDATE samples SET payload = json_object('atMs', CAST(at_ms AS TEXT))")?
    }
    let no_load_expected = run.text node --input-type=module -e $source $database
    assert fixture.read_history(database, "host", 3615000)?.hex() == no_load_expected
  }
}

test memory_history_matches_node_from_sql {
  tempdir dir {
    let database = dir / "memory.sqlite"
    with db = sqlite.open(database)? {
      let _ = db.execute("CREATE TABLE stats_maintenance (id INTEGER PRIMARY KEY, state TEXT)")?
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, delta TEXT, payload TEXT)")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
      let values = [
        """{"atMs":"3601000","mem":{"total":"18446744073709551615","available":"9007199254740993","swapTotal":"9007199254740993","swapFree":"9007199254740992","swapIn":"2","swapOut":"3","pressure":"normal"}}""",
        """{"atMs":"3602000"}""",
        """{"atMs":"3603000","mem":{"total":"4096","available":"7","swapTotal":"100","swapFree":"99","pressure":"warn"}}""",
        """{"atMs":"3604000","mem":{"total":"0","available":"1","swapTotal":"1","swapFree":"9","pressure":"critical"}}""",
        """{"atMs":"3605000","mem":{"total":"1","available":"1","swapTotal":"0","swapFree":"0"}}""",
      ]
      let deltas = [
        """{"intervalMs":1000,"swap":{"swapIn":"18446744073709551615","swapOut":"1"},"disks":{},"nets":{}}""",
        """{"intervalMs":1000,"disks":{},"nets":{}}""",
        """{"intervalMs":3000,"swap":{"swapIn":"1","swapOut":"2"},"disks":{},"nets":{}}""",
        """{"intervalMs":0,"swap":{"swapIn":"8","swapOut":"9"},"disks":{},"nets":{}}""",
        """{"intervalMs":16000,"swap":{"swapIn":"1","swapOut":"2"},"disks":{},"nets":{}}""",
      ]
      for i in range(values.len()) {
        let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3601000 + i * 1000, i, deltas[i], values[i]])?
      }
    }
    let source = r"""
import {DatabaseSync} from 'node:sqlite';
import {rowPoints} from './cloudflare/src/aggregate.ts';
import {hostHistoryColumns, encodeHostHistory} from './cloudflare/src/history-frame.ts';
const db = new DatabaseSync(process.argv[1], {readOnly: true});
const rows = db.prepare('SELECT payload, delta FROM samples WHERE host_id = ? ORDER BY at_ms, mono_ms').all('host');
const points = rows.map(row => rowPoints({sample: JSON.parse(row.payload), delta: JSON.parse(row.delta)}).summary);
const frame = encodeHostHistory(hostHistoryColumns({hostId: 'host', range: '1h', kind: 'summary', fromMs: 15000, toMs: 3615000, resolution: 'raw', stepMs: 15000, points}));
process.stdout.write(Buffer.from(frame).toString('hex'));
"""
    let expected = run.text node --input-type=module -e $source $database
    assert fixture.read_history(database, "host", 3615000)?.hex() == expected
    with db = sqlite.open(database)? {
      for invalid in [
        """{"mem":null}""",
        """{"mem":{"total":"01","available":"0","swapTotal":"0","swapFree":"0"}}""",
        """{"mem":{"total":"18446744073709551616","available":"0","swapTotal":"0","swapFree":"0"}}""",
        """{"mem":{"total":"1","available":"0","swapTotal":"0","swapFree":"0","pressure":"unknown"}}""",
        """{"mem":{"total":"1","available":"0","swapTotal":"0","swapFree":"0","pressure":null}}""",
        """{"mem":{"total":"1","available":"0","swapTotal":"0","swapFree":"0","swapIn":null}}""",
        """{"mem":{"total":"1","available":"0","swapTotal":"0","swapFree":"0","extra":true}}""",
      ] {
        let _ = db.execute("UPDATE samples SET payload = ? WHERE mono_ms = 0", [invalid])?
        assert fixture.read_history(database, "host", 3615000) is Err(_)
      }
      let _ = db.execute("UPDATE samples SET payload = json_object('atMs', CAST(at_ms AS TEXT))")?
      for invalid in ["""{"intervalMs":0,"swap":null}""", """{"intervalMs":0,"swap":{"swapIn":"-1","swapOut":"0"}}"""] {
        let _ = db.execute("UPDATE samples SET delta = ? WHERE mono_ms = 0", [invalid])?
        assert fixture.read_history(database, "host", 3615000) is Err(_)
      }
      let _ = db.execute("UPDATE samples SET delta = '{\"intervalMs\":1000,\"disks\":{},\"nets\":{}}'")?
    }
    let no_memory = run.text node --input-type=module -e $source $database
    assert fixture.read_history(database, "host", 3615000)?.hex() == no_memory
  }
}
