use disk_history
use history_data
use history_frame

type Case = {rows: List[history_data.Row], payloads: List[Str], rolled: Bool, interval: Int, expected: history_frame.Group}

test disk_series_match_node_points_and_columns {
  let source = r"""
import {computeDelta} from './cloudflare/src/delta.ts';
import {rowPoints, pointsFromRows, rollupPoints, rollupFromRaw} from './cloudflare/src/aggregate.ts';
import {hostHistoryColumns} from './cloudflare/src/history-frame.ts';
const d=(id,name,reads,readSectors,writes,writeSectors,extra={})=>({id,name,reads:String(reads),readSectors:String(readSectors),writes:String(writes),writeSectors:String(writeSectors),...extra});
const s=(i,disks)=>({seq:String(i),atMs:String(i*10000),monoMs:String(i*10000),...(disks===undefined?{}:{disks})});
const samples=[
 s(1,[d('8:0','sda',10,20,30,40,{ioMs:'50',readMs:'40',writeMs:'20',weightedIoMs:'60'}),d('8:16','sdb',1,2,3,4)]),
 s(2,[d('8:0','root',15,27,33,49,{ioMs:'57',readMs:'53',writeMs:'25',weightedIoMs:'79'}),d('8:16','sdb',2,3,4,8)]),
 s(3,[d('8:0','root',15,28,35,51,{ioMs:'58',readMs:'53',writeMs:'33',weightedIoMs:'80'})]),
 s(4,[d('8:0','root',1,1,1,1,{ioMs:'1',readMs:'1',writeMs:'1',weightedIoMs:'1'})]),
 s(5,undefined),s(6,[d('8:0','root',30,35,40,45),d('8:16','sdb',2,2,2,2)]),
 s(7,[d('8:0','root',33,40,44,51),d('8:16','sdb',5,7,8,12,{ioMs:'5'})])];
const rows=samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i?10000:0)}));
const max='18446744073709551615';
const zero={sample:s(8,[]),delta:{...rows[1].delta,intervalMs:0}};
const big1=s(9,[d('259:1','nvme0',0,0,0,0,{ioMs:'0',readMs:'0',writeMs:'0',weightedIoMs:'0'})]);
const big2=s(10,[d('259:1','nvme0',max,max,max,max,{ioMs:max,readMs:max,writeMs:max,weightedIoMs:max})]);
const raw=[...rows,zero,{sample:big1,delta:computeDelta(undefined,big1,0)},{sample:big2,delta:computeDelta(big1,big2,10000)}];
const base={v:1,bucketMs:60000,samples:1,coverageMs:30000,partial:true,gauges:{},psi:{},disks:{},nets:{},filesystems:{}};
const generated=rollupFromRaw(rows,0,60000,null);
const rolled=[generated,
 {...base,disks:{'8:0':{reads:'0',readSectors:'300',writes:'7',writeSectors:'40',ioMs:'9',readMs:'8',readsTimed:'0',writeMs:'10',writesTimed:'2',weightedIoMs:'60',weightedCoveredMs:'20',coveredMs:'10000'},'8:16':{reads:'2',readSectors:'3',writes:'4',writeSectors:'5'}}},
 {...base,bucketMs:120000,coverageMs:10000,disks:{'8:0':{readSectors:max,writeSectors:max,reads:max,writes:max,ioMs:'2',readMs:'11',readsTimed:'3',weightedIoMs:'12',weightedCoveredMs:'0',coveredMs:'0'}}},
 {...base,bucketMs:180000,disks:{'8:0':{reads:'36893488147419103230',readSectors:'36893488147419103230',writes:'1',writeSectors:'2',coveredMs:'10000'}}}];
const dense=Array.from({length:902},(_,i)=>({sample:s(i+1,[]),delta:{intervalMs:1000,disks:{'8:0':d('8:0',i===901?'final':'sda',i,2,3,4)},nets:{}}}));
const scenarios=[{raw,rolled:false},{raw:[],rolled:false},{raw:dense,rolled:false},{payloads:rolled,rolled:true},{payloads:[],rolled:true}];
function expected(rows,interval) {
 const longest=Math.max(0,...rows.map(s=>s.points.length)), stride=Math.max(1,Math.ceil(longest/900));
 const sampled=rows.map(s=>({...s,points:s.points.filter((_,i)=>i%stride===0)}));
 const out=hostHistoryColumns({hostId:'synthetic',range:'1h',kind:'disks',fromMs:0,toMs:99999999,resolution:'raw',stepMs:interval*stride,series:sampled});
 return {step_ms:interval*stride,series:out.series.map(s=>({id:s.metadata.id,name:s.metadata.name??null,columns:s.rows.columns.map(c=>({name:c.name,is_byte:false,values:Array.from(c.values,(v,i)=>c.validity!==null && !(c.validity[i>>3] & (1<<(i&7)))?null:v)}))}))};
}
const cases=scenarios.map(c=>{const values=c.rolled?rollupPoints(c.payloads,'disks'):pointsFromRows(c.raw.map(rowPoints),'disks');return {rows:(c.raw??[]).map(({sample,delta})=>({at_ms:Number(sample.atMs),payload:JSON.stringify(sample),delta:JSON.stringify(delta)})),payloads:(c.payloads??[]).map(JSON.stringify),rolled:c.rolled,interval:15000,expected:expected(values,15000)}});
const encoded=JSON.stringify(cases,(key,value)=>typeof value==='number' && /^\d+$/.test(key)?`__float:${value}`:value);
process.stdout.write(encoded.replace(/"__float:([^"]+)"/g,(_,v)=>v.includes('e')?v:v+'e0'));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  assert cases.len() == 5
  for scenario in cases {
    let input: history_data.Source = if scenario.rolled { .Rolled(scenario.payloads) } else { .Raw(scenario.rows) }
    let actual = disk_history.project(input, scenario.interval)?
    if actual != scenario.expected { test.fail(f"Node: {json.encode(scenario.expected)?}; XSH: {json.encode(actual)?}") }
  }
}

test malformed_disk_inputs_fail_closed {
  let valid = history_data.Row(at_ms: 1, payload: """{"atMs":"1"}""", delta: """{"intervalMs":1,"disks":{}}""")
  assert disk_history.project(.Raw([valid]), 0) is Err(_)
  for delta in [
    """{"intervalMs":-1,"disks":{}}""",
    """{"intervalMs":1,"disks":{"8:0":null}}""",
    """{"intervalMs":1,"disks":{"8:0":{"id":"8:1","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}}}""",
    """{"intervalMs":1,"disks":{"8:0":{"id":"8:0","name":"sda","reads":"01","readSectors":"1","writes":"1","writeSectors":"1"}}}""",
    """{"intervalMs":1,"disks":{"8:0":{"id":"8:0","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1","ioMs":null}}}"""
  ] { assert disk_history.project(.Raw([{...valid, delta}]), 15000) is Err(_) }
  let base = """{"v":1,"bucketMs":0,"coverageMs":1000,"disks":{"8:0":{"reads":"bad"}}}"""
  assert disk_history.project(.Rolled([base]), 15000) is Err(_)
  assert disk_history.project(.Raw([{...valid, payload: """{"atMs":"2"}"""}]), 15000) is Err(_)
}
