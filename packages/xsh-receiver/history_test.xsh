use history

proc setup(database: Path) {
  with db = sqlite.open(database)? {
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
    let frame = history.summary(database, "host", 3615000)?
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
    assert history.summary(database, "missing", 3615000) is Err(_)
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE samples SET payload = ? WHERE host_id = ? AND mono_ms = ?", ["{\"load\":{}}", "host", 2])?
    }
    assert history.summary(database, "host", 3615000) is Err(_)
  }
}

test load_history_matches_node_from_sql {
  tempdir dir {
    let database = dir / "load.sqlite"
    with db = sqlite.open(database)? {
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
    assert history.summary(database, "host", 3615000)?.hex() == expected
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
        assert history.summary(database, "host", 3615000) is Err(_)
      }
      let _ = db.execute("UPDATE samples SET payload = json_object('atMs', CAST(at_ms AS TEXT))")?
    }
    let no_load_expected = run.text node --input-type=module -e $source $database
    assert history.summary(database, "host", 3615000)?.hex() == no_load_expected
  }
}
