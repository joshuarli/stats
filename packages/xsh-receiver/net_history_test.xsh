use fixture
use history_data
use history_frame
use net_history

type Column = {name: Str, values: List[Str?]}
type Series = {id: Str, name: Str?, columns: List[Column]}
type Group = {step_ms: Int, series: List[Series]}
type Case = {raw: List[history_data.Row]?, rolled: List[Str]?, interval: Int, expected: Group}

pure signature(group: history_frame.Group) -> Result[Group, Error] {
  let series: List[Series] = collect {
    for item in group.series {
      let columns: List[Column] = collect {
        for col in item.columns {
          let values: List[Str?] = collect {
            for value in col.values { yield if value == null { null } else { bytes.pack_float(value, "binary64", "little")?.hex() } }
          }
          yield Column(name: col.name, values:)
        }
      }
      yield Series(id: item.id, name: item.name, columns:)
    }
  }
  Ok(Group(step_ms: group.step_ms, series:))
}

proc oracle(database: Path?) -> Result[List[Case], Error] {
  let source = r"""
import {readFileSync} from 'node:fs';
import {DatabaseSync} from 'node:sqlite';
import {computeDelta} from './cloudflare/src/delta.ts';
import {rowPoints,pointsFromRows,rollupPoints,rollupFromRaw,combineRollups} from './cloudflare/src/aggregate.ts';
import {hostHistoryColumns} from './cloudflare/src/history-frame.ts';
const fields=['rxBytes','txBytes','rxPackets','txPackets','rxDrops','txDrops','rxErrors','txErrors'];
const net=(id,n,tx=true)=>Object.fromEntries([['id',id],...fields.filter(k=>tx||k!=='txDrops').map(k=>[k,String(n)])]);
const linux=JSON.parse(readFileSync('fixtures/v2/sources/linux-normal.json')).samples;
const synthetic=[
 {seq:'1',atMs:'15000',monoMs:'15000',nets:[net('eth0',0),net('eth1',0,false)]},
 {seq:'2',atMs:'30000',monoMs:'30000',nets:[net('eth0',15),net('eth1',30,false)]},
 {seq:'3',atMs:'45000',monoMs:'45000',nets:[net('eth0',27,false)]},
 {seq:'4',atMs:'60000',monoMs:'60000',nets:[net('eth0',1,false),net('eth1',2)]},
 {seq:'5',atMs:'75000',monoMs:'75000',nets:[net('eth0',0),net('eth1',0)]},
 {seq:'6',atMs:'90000',monoMs:'90000',nets:[net('eth0','18446744073709551615'),net('eth1',1)]}
];
const makeRows=samples=>samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i?Number(sample.monoMs)-Number(samples[i-1].monoMs):0)}));
const encodedRows=rows=>rows.map(({sample,delta})=>({at_ms:Number(sample.atMs),payload:JSON.stringify(sample),delta:JSON.stringify(delta)}));
function expected(series,interval) {
 const stride=Math.max(1,Math.ceil(Math.max(0,...series.map(s=>s.points.length))/900));
 const sliced=series.map(s=>({...s,points:s.points.filter((_,i)=>i%stride===0)}));
 const result=hostHistoryColumns({hostId:'host',range:'1h',kind:'nets',fromMs:0,toMs:10000000,resolution:'raw',stepMs:interval*stride,series:sliced});
 const hex=n=>{const b=Buffer.alloc(8);b.writeDoubleLE(n);return b.toString('hex')};
 return {step_ms:interval*stride,series:result.series.map(s=>({id:s.metadata.id,name:s.metadata.name??null,columns:s.rows.columns.map(c=>({name:c.name,values:Array.from(c.values,(v,i)=>c.validity===null||(c.validity[i>>3]&(1<<(i&7)))?hex(v):null)}))}))};
}
const cases=[];
for(const samples of [[],linux,synthetic]) {
 const rows=makeRows(samples), series=pointsFromRows(rows.map(rowPoints),'nets');
 cases.push({raw:encodedRows(rows),rolled:null,interval:15000,expected:expected(series,15000)});
}
const dense=Array.from({length:902},(_,i)=>({sample:{seq:String(i),atMs:String(15000+i*15000),monoMs:String(i*15000)},delta:{intervalMs:15000,disks:{},nets:{eth0:net('eth0',i,i%2===0),...(i%3===0?{eth1:net('eth1',i)}:{})}}}));
cases.push({raw:encodedRows(dense),rolled:null,interval:15000,expected:expected(pointsFromRows(dense.map(rowPoints),'nets'),15000)});
const base={v:1,bucketMs:60000,samples:1,coverageMs:6000,partial:true,gauges:{uptimeMs:{sum:18446744073709552000,count:1}},psi:{},disks:{},nets:{},filesystems:{}};
const r1={...base,nets:{eth0:{rxBytes:'18446744073709551615000000000000000000',txBytes:'18446744073709551615',rxPackets:'7',txPackets:'8',rxDrops:'3',txDrops:'2',rxErrors:'4',txErrors:'5',coveredMs:'3000'},eth1:{rxBytes:'1'}}};
const r2={...base,bucketMs:120000,coverageMs:0,nets:{eth0:{rxBytes:'20',txBytes:'30',txDrops:'1'},eth2:{rxErrors:'1',coveredMs:'0'}}};
const r3=rollupFromRaw(makeRows(synthetic),180000,60000,null);
const r4=combineRollups([r3,r3],0,3600000,null);
for(const payloads of [[],[r1,r2],[r3,r4]]) cases.push({raw:null,rolled:payloads.map(JSON.stringify),interval:60000,expected:expected(rollupPoints(payloads,'nets'),60000)});
if(process.argv[1]) {
 const db=new DatabaseSync(process.argv[1],{readOnly:true});
 try {
  const records=db.prepare('SELECT at_ms,delta,payload FROM samples WHERE host_id=? ORDER BY at_ms,mono_ms').all('h_0123456789abcdef0123456789abcdef');
  const rows=records.map(r=>({sample:JSON.parse(r.payload),delta:JSON.parse(r.delta)}));
  cases.push({raw:records,rolled:null,interval:15000,expected:expected(pointsFromRows(rows.map(rowPoints),'nets'),15000)});
  const payloads=db.prepare("SELECT payload FROM rollups WHERE host_id=? AND resolution='1m' ORDER BY bucket_ms").all('h_0123456789abcdef0123456789abcdef').map(r=>r.payload);
  cases.push({raw:null,rolled:payloads,interval:60000,expected:expected(rollupPoints(payloads.map(JSON.parse),'nets'),60000)});
 } finally {db.close()}
}
process.stdout.write(JSON.stringify(cases));
"""
  let output = if let path = database { run.text node --input-type=module -e $source $path } else { run.text node --input-type=module -e $source }
  json.decode(output)?.require()
}

test raw_and_rolled_network_columns_match_node {
  let cases = oracle(null)?
  assert cases.len() == 7
  for item in cases {
    let source: history_data.Source = if let raw = item.raw { .Raw(raw) } else { .Rolled(item.rolled ?? []) }
    let result = net_history.project(source, item.interval)?
    let actual = signature(result)?
    if actual != item.expected { test.fail(f"actual {json.encode(actual)?}; expected {json.encode(item.expected)?}") }
  }
}

test persisted_node_rows_match_the_network_projection {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let _ = fixture.oracle(.LinuxIngest, database)?
    let cases = oracle(database)?
    assert cases.len() == 9
    for i in [7, 8] {
      let item = cases[i]
      let source: history_data.Source = if let raw = item.raw { .Raw(raw) } else { .Rolled(item.rolled ?? []) }
      assert signature(net_history.project(source, item.interval)?)? == item.expected
    }
  }
}

test malformed_network_values_fail_closed {
  let payload = r"""{"atMs":"15000"}"""
  for delta in [
    r"""{"intervalMs":1,"nets":{"eth0":{"id":"eth0","rxBytes":"-1","rxPackets":"0","rxDrops":"0","rxErrors":"0","txBytes":"0","txPackets":"0","txErrors":"0"}}}""",
    r"""{"intervalMs":1,"nets":{"eth0":{"id":"wrong","rxBytes":"1","rxPackets":"0","rxDrops":"0","rxErrors":"0","txBytes":"0","txPackets":"0","txErrors":"0"}}}""",
    r"""{"intervalMs":1,"nets":{"eth0":{"id":"eth0","rxBytes":"1","rxPackets":"0","rxDrops":"0","rxErrors":"0","txBytes":"0","txPackets":"0","txErrors":"0","txDrops":null}}}""",
    r"""{"intervalMs":1,"nets":null}""",
    "not json"
  ] {
    let row = history_data.Row(at_ms: 15000, delta:, payload:)
    assert net_history.project(.Raw([row]), 15000) is Err(_)
  }
  for row in [
    r"""{"bucketMs":60000,"coverageMs":1,"nets":{"eth0":{"rxBytes":"01"}}}""",
    r"""{"bucketMs":60000,"coverageMs":1,"nets":{"eth0":{"txDrops":null}}}""",
    r"""{"bucketMs":60000,"coverageMs":1,"nets":{"eth0":{"future":"1"}}}""",
    r"""{"bucketMs":60000,"coverageMs":-1,"nets":{}}"""
  ] { assert net_history.project(.Rolled([row]), 60000) is Err(_) }
  assert net_history.project(.Raw([]), 0) is Err(_)
  let row = r"""{"bucketMs":60000,"coverageMs":1,"nets":{"eth0":{"rxBytes":"1"}}}"""
  assert net_history.project(.Rolled([row for _ in range(901)]), 9007199254740991) is Err(_)
}
