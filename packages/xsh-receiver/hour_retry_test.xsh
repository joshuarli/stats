use fixture
use history
use node_control
use storage
use wire

type Oracle = {status: Int, body: Str, media: Str?}
type Hour = {bucket_ms: Int, coverage_ms: Int, partial: Int, payload: Str}
type Version = {host_id: Str, version: Int}

# This opens and closes the production InstallationCore on every read.
proc node_history(database: Path, range: history.Range) -> Result[Oracle, Error] {
  node_control.validate(database)
  let label = if range == .Day { "24h" } else if range == .Week { "7d" } else if range == .Month { "30d" } else { fail "unsupported test range" }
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
} finally { db.close() }
"""
  let clock = f"{fixture.NOW}"
  let output = run.text node --input-type=module -e $source $database $label $clock ${fixture.HOST}
  json.decode(output)?.require()?
}

proc hours(database: Path) -> Result[List[Hour], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT bucket_ms, coverage_ms, partial, payload FROM rollups WHERE host_id = ? AND resolution = '1h' ORDER BY bucket_ms", [fixture.HOST])?.require(List[Hour])?
  }?
}

proc native_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let result = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  wire.ack(result.accepted, result.duplicates, result.rejected)?
}

# Read each writer's database with the other implementation, then compare state.
proc compare_history(native: Path, reference: Path, range: history.Range) -> Result[Bytes, Error] {
  let expected = node_history(native, range)?
  let actual = history.summary(reference, fixture.HOST, fixture.NOW, range:)?
  assert expected.status == 200 and expected.media == "application/vnd.stats.history.v1"
  assert actual.hex() == expected.body
  let own_node = node_history(reference, range)?
  let own_native = history.summary(native, fixture.HOST, fixture.NOW, range:)?
  assert own_node.status == 200 and own_node.media == expected.media
  assert own_node.body == expected.body and own_native == actual
  assert fixture.snapshot(native)? == fixture.snapshot(reference)?
  actual
}

test late_sample_rebuilds_finalized_hour_and_duplicate_retry_is_stable {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      let hour = fixture.NOW / 3600000 * 3600000 - 10800000
      let first = hour + 30000
      let late = hour + 60000
      let third = hour + 120000
      let other = hour + 3630000
      let boot = "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f"
      let initial = f"""{{"hostId":"{fixture.HOST}","bootId":"{boot}","samples":[{{"seq":"1","atMs":"{first}","monoMs":"1000","uptimeMs":"1000","cpuCount":4}},{{"seq":"3","atMs":"{third}","monoMs":"3000","uptimeMs":"3000","cpuCount":8}},{{"seq":"4","atMs":"{other}","monoMs":"4000","uptimeMs":"4000","cpuCount":2}}]}}"""
      let insertion = f"""{{"hostId":"{fixture.HOST}","bootId":"{boot}","samples":[{{"seq":"2","atMs":"{late}","monoMs":"2000","uptimeMs":"2000","cpuCount":16}}]}}"""
      let initial_frame = node_control.call(.Encode, native, initial)?
      let late_frame = node_control.call(.Encode, native, insertion)?
      assert native_ingest(native, initial_frame)? == node_control.ingest(reference, initial_frame)?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      let before_frame = compare_history(native, reference, .Month)?
      let before_hours = hours(native)?
      assert before_hours.len() == 2 and before_hours[0].bucket_ms == hour and before_hours[1].bucket_ms == hour + 3600000
      assert fixture.snapshot(native)?.pending == "[]"

      # Both writers reopen the finalized databases. The late sample changes the
      # middle minute and its successor, and queues the finalized hour again.
      assert native_ingest(native, late_frame)? == b"STA2\x02\x01\x00\x00"
      assert node_control.ingest(reference, late_frame)? == b"STA2\x02\x01\x00\x00"
      let queued = fixture.snapshot(native)?
      assert queued == fixture.snapshot(reference)? and queued.pending != "[]"
      let after_frame = compare_history(native, reference, .Month)?
      let after_hours = hours(native)?
      assert before_frame != after_frame
      assert after_hours.len() == 2 and after_hours[0] != before_hours[0] and after_hours[1] == before_hours[1]
      assert fixture.snapshot(native)?.pending == "[]"
      let _ = compare_history(native, reference, .Day)?
      let _ = compare_history(native, reference, .Week)?

      # Swap writers after another reopen and replay the already accepted frame.
      let before_retry = fixture.snapshot(native)?
      assert node_control.ingest(native, late_frame)? == b"STA2\x02\x00\x01\x00"
      assert native_ingest(reference, late_frame)? == b"STA2\x02\x00\x01\x00"
      let retried = fixture.snapshot(native)?
      assert retried == fixture.snapshot(reference)?
      assert retried.samples == before_retry.samples and retried.rollups == before_retry.rollups and retried.pending == before_retry.pending
      let prior_versions = json.decode(before_retry.versions)?.require(List[Version])?
      let versions = json.decode(retried.versions)?.require(List[Version])?
      assert prior_versions.len() == 1 and versions.len() == 1
      assert versions[0].host_id == prior_versions[0].host_id and versions[0].version == prior_versions[0].version + 1
      assert compare_history(native, reference, .Month)? == after_frame
      assert hours(native)? == after_hours
    }
  }
}
