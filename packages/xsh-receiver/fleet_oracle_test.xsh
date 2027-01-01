use fixture
use history_window
use node_control

enum Resolution: Str { Raw = "raw", Minute = "1m" }
type Decoded = {resolution: Resolution, rows: Int, summary: Bool, disks: Bool, nets: Bool, filesystems: Bool}

test production_fleet_history_decodes_raw_and_rolled_families {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    let _ = fixture.oracle(.LinuxIngest, database)?
    let source = r"""
import {readFileSync} from 'node:fs';
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const samples=JSON.parse(readFileSync('fixtures/v2/sources/linux-normal.json')).samples.map(s=>({...s,atMs:String(BigInt(s.atMs)-60000n)}));
const rows=samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i?15000:0)}));
process.stdout.write(JSON.stringify(rollupFromRaw(rows,1793510340000,60000,null)));
"""
    let payload = run.text node --input-type=module -e $source
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO rollups (host_id,resolution,bucket_ms,coverage_ms,partial,payload) VALUES (?, '1m', ?, 0, 1, ?)", [fixture.HOST, 1793510340000, payload])?
    }
    let decoder = r"""
import {readFileSync} from 'node:fs';
import {openHistory} from './cloudflare/src/binary/history.ts';
import {decodeFleetHistories} from './cloudflare/src/client/history.ts';
const h=decodeFleetHistories(openHistory(readFileSync(process.argv[1])).root);
const hasValues=t=>t.names().some(n=>n!=='atMs' && t.cells(n).some(v=>v!==null));
const hasSeries=h=>h.series.some(s=>hasValues(s.table));
process.stdout.write(JSON.stringify({resolution:h.summary.resolution,rows:h.summary.table.rows,summary:hasValues(h.summary.table),disks:hasSeries(h.disks),nets:hasSeries(h.nets),filesystems:hasSeries(h.filesystems)}));
"""
    let ranges: List[history_window.Range] = [.Hour, .Day]
    for range in ranges {
      let response = node_control.fleet_response(database, range, fixture.NOW)?
      assert response.status == 200 and response.media == "application/vnd.stats.history.v1"
      let candidate = fixture.read_history(database, fixture.HOST, fixture.NOW, range:, with_devices: true)?
      assert candidate == response.body
      let path = scratch.host_path()? / "history.stc"
      path.write(response.body)
      let text = run.text node --input-type=module -e $decoder $path
      let decoded = json.decode(text)?.require(Decoded)?
      let resolution: Resolution = if range == .Hour { .Raw } else { .Minute }
      assert decoded.resolution == resolution and decoded.rows > 0
      assert decoded.summary and decoded.disks and decoded.nets and decoded.filesystems
    }
    let summary = node_control.history_response(database, .Hour, fixture.NOW)?
    let single = scratch.host_path()? / "summary.stc"
    single.write(summary.body)
    let rejected = run.capture --text node --input-type=module -e $decoder $single
    assert !rejected.status.ok
    assert node_control.call(.FleetHistory, database, r"""{"range":"12h","host":"h_0123456789abcdef0123456789abcdef"}""") is Err(_)
    assert node_control.call(.FleetHistory, database, r"""{"range":"1h","host":"h_0123456789abcdef0123456789abcdef","extra":1}""") is Err(_)
  }
}
