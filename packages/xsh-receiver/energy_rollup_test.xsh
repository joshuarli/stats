use rollups

type Entry = {payload: Str, delta: Str, mono: Int}
type Case = {rows: List[Entry], expected: Str}
type Row = {payload: Str}

test energy_and_services_match_node_rollups {
  let source = r"""
import {readFileSync} from 'node:fs';
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const names=['macos-normal','services','services-boundaries','u64-boundaries','zero-values'];
const cases=names.map(name=>JSON.parse(readFileSync(`fixtures/v2/sources/${name}.json`)).samples.map(({seq,atMs,monoMs,gpu,power,services,cpuCount})=>({seq,atMs,monoMs,...(gpu===undefined?{}:{gpu}),...(power===undefined?{}:{power}),...(services===undefined?{}:{services}),...(cpuCount===undefined?{}:{cpuCount})})));
const linux=JSON.parse(readFileSync('fixtures/v2/sources/linux-normal.json')).samples;
const mac=JSON.parse(readFileSync('fixtures/v2/sources/macos-normal.json')).samples;
const service=JSON.parse(readFileSync('fixtures/v2/sources/services.json')).samples;
cases.push(linux.map((value,i)=>({...value,gpu:mac[i].gpu,power:mac[i].power,services:service[i].services})));
const n='18446744073709551615';
const svc=(name,n,m,io=true)=>({name,cpuUsec:n,...(m===undefined?{}:{memoryCurrent:m}),...(io?{ioReadBytes:n,ioWriteBytes:n,ioReads:n,ioWrites:n}:{})});
const sample=(i,extra)=>({seq:String(i),atMs:String(60000+i),monoMs:String(i*1000),...extra});
cases.push([
 sample(1,{gpu:{active:'0',total:'0'},power:{cpuNj:'0',batteryMwSum:'0',batteryReadings:'0',gpuNj:'0',systemMwSum:'0',systemReadings:'0'},services:[svc('zeta','0','1'),svc('constructor','0',undefined),svc('alpha','0','2')]}),
 sample(2,{gpu:{active:n,total:n},power:{cpuNj:n,batteryMwSum:n,batteryReadings:n,gpuNj:n,systemMwSum:n,systemReadings:n},services:[svc('alpha',n,'3'),svc('zeta',n,n),svc('constructor',n,'5'),svc('new','2','2')]}),
 sample(3,{gpu:{active:'0',total:'0'},power:{cpuNj:'0',batteryMwSum:'0',batteryReadings:'0',gpuNj:'0',systemMwSum:'0',systemReadings:'0'},services:[{name:'alpha',unavailable:true},svc('zeta','0',undefined,false)]}),
 sample(4,{gpu:{active:n,total:n},power:{cpuNj:n,batteryMwSum:n,batteryReadings:n,gpuNj:n,systemMwSum:n,systemReadings:n},services:[svc('zeta',n,n,false),svc('alpha','5','6')]}),
 sample(5,{power:{cpuNj:'10'},services:[]}),sample(6,{power:{cpuNj:'20',gpuNj:'50'},services:[svc('alpha','6',undefined,false)]}),
]);
cases.push(Array.from({length:60},(_,i)=>sample(i+1,{services:[svc('worker',String(i),n,false)]})));
process.stdout.write(JSON.stringify(cases.map(items=>{
 const samples=items.toSorted((a,b)=>Number(a.monoMs)-Number(b.monoMs));
 const rows=samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i?Number(sample.monoMs)-Number(samples[i-1].monoMs):0)}));
 return {rows:rows.map(({sample,delta},i)=>({payload:JSON.stringify(sample),delta:JSON.stringify(delta),mono:i})),expected:JSON.stringify(rollupFromRaw(rows,60000,60000,null))};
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
      for row in scenario.rows { let _ = db.execute("INSERT INTO samples VALUES ('host', 60000, ?, ?, ?)", [row.mono, row.payload, row.delta])? }
      db.begin()
      rollups.rebuild(db, "host", [60000])
      let actual = sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?
      assert actual.len() == 1
      if actual[0].payload != scenario.expected { test.fail(f"Node: {scenario.expected}; XSH: {actual[0].payload}") }
      db.rollback()
    }
  }
}

test invalid_energy_and_service_data_fail_without_writing {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let delta = """{"intervalMs":1,"disks":{},"nets":{}}"""
    for field in [
      """"gpu":null""", """"gpu":{"active":"18446744073709551616","total":"1"}""", """"power":null""", """"power":{"batteryMwSum":"1"}""",
      """"services":null""", """"services":[{"name":"a","cpuUsec":"01"}]""", """"services":[{"name":"a","unavailable":true,"cpuUsec":"1"}]""", """"services":[{"name":"a","cpuUsec":"1"},{"name":"a","cpuUsec":"2"}]""",
    ] {
      let payload = f"""{{"seq":"1","atMs":"1","monoMs":"1","cpuCount":1,{field}}}"""
      let _ = db.execute("INSERT INTO samples VALUES ('host', 1, 1, ?, ?)", [payload, delta])?
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      assert sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?.is_empty()
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
    let payload = """{"seq":"1","atMs":"1","monoMs":"1","cpuCount":1}"""
    for field in [
      """"gpu":null""", """"gpu":{"active":"01","total":"1"}""", """"power":{}""", """"power":{"systemMwSum":"1"}""", """"services":null""",
      """"services":{"a":{"cpuUsec":"1","ioReadBytes":"1"}}""", """"services":{"a":{"cpuUsec":"18446744073709551616"}}""", """"services":{"Bad":{"cpuUsec":"1"}}""",
    ] {
      let bad = f"""{{"intervalMs":1,"disks":{{}},"nets":{{}},{field}}}"""
      let _ = db.execute("INSERT INTO samples VALUES ('host', 1, 1, ?, ?)", [payload, bad])?
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      assert sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?.is_empty()
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
  }
}
