use rollups

type Entry = {payload: Str, delta: Str, mono: Int}
type Case = {rows: List[Entry], expected: Str}
type Row = {payload: Str}

test linux_rollups_match_production_node {
  let source = r"""
import fixture from './fixtures/v2/sources/linux-normal.json' with {type:'json'};
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const a=structuredClone(fixture.samples[0]), b=structuredClone(fixture.samples[1]);
const group=(v,full)=>({some10:v,some60:v,some300:v,total:'0',...(full?{full10:v,full60:v,full300:v,fullTotal:'0'}:{})});
const hist=(count,max)=>({buckets:[count,...Array(15).fill('0')],count,totalUs:max,minUs:max,maxUs:max});
const c={...structuredClone(a),seq:'3',monoMs:String(Number(b.monoMs)+1000),atMs:String(Number(b.atMs)+1000),psi:{io:group('0.01',false)},filesystems:[{id:'/new',type:'ext4',total:'18446744073709551615',available:'0'},...a.filesystems],block:hist('18446744073709551615','18446744073709551615')};
const d={...structuredClone(c),seq:'4',monoMs:String(Number(c.monoMs)+1000),atMs:String(Number(c.atMs)+1000),psi:{cpu:group('0.02',true),io:group('0.02',true)},block:hist('18446744073709551615','18446744073709551615')};
const many=Array.from({length:60},(_,i)=>({...structuredClone(c),seq:String(i+1),monoMs:String(Number(a.monoMs)+i*1000),atMs:String(Number(a.atMs)+i*1000),filesystems:[{id:'/"\\\né\u2028',type:'xfs',total:'18446744073709551615',available:'9007199254740993'}]}));
const cases=[[a,b],[b,a],[{...a,psi:{io:group('0.01',false)},filesystems:[],block:hist('0','0')},c,d],[{...a,psi:undefined,filesystems:undefined,block:undefined},b], [c,d],many];
process.stdout.write(JSON.stringify(cases.map(items=>{
 const samples=items.toSorted((x,y)=>Number(x.monoMs)-Number(y.monoMs));
 const rows=samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i?Number(sample.monoMs)-Number(samples[i-1].monoMs):0)}));
 return {rows:rows.map(({sample,delta})=>({payload:JSON.stringify(sample),delta:JSON.stringify(delta),mono:Number(sample.monoMs)})),expected:JSON.stringify(rollupFromRaw(rows,1793510400000,60000,null))};
})));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  for scenario in cases {
    with db = sqlite.memory()? {
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
      let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
      let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
      for row in scenario.rows {
        let _ = db.execute("INSERT INTO samples VALUES ('host', ?, ?, ?, ?)", [1793510400000, row.mono, row.payload, row.delta])?
      }
      db.begin()
      rollups.rebuild(db, "host", [1793510400000])
      let actual = sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?
      assert actual.len() == 1
      if actual[0].payload != scenario.expected { test.fail(f"Node: {scenario.expected}; XSH: {actual[0].payload}") }
      db.rollback()
    }
  }
}

test invalid_linux_samples_fail_closed {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let delta = """{"intervalMs":0,"disks":{},"nets":{}}"""
    for field in [
      """"psi":null""", """"psi":{}""", """"psi":{"cpu":{"some10":"1.00","some60":"1.00","some300":"1.00","total":"0","full10":"1.00"}}""",
      """"filesystems":null""", """"filesystems":[{"id":"bad","type":"ext4","total":"1","available":"1"}]""", """"filesystems":[{"id":"/","type":"ext4","total":"01","available":"1"}]""",
      """"block":null""", """"block":{"buckets":[],"count":"1","totalUs":"1","minUs":"1","maxUs":"1"}""",
    ] {
      let payload = f"""{{"seq":"1","atMs":"1","monoMs":"1","cpuCount":1,{field}}}"""
      let _ = db.execute("INSERT INTO samples VALUES ('host', 1, 1, ?, ?)", [payload, delta])?
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      assert sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?.is_empty()
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
  }
}
