use block_history
use history_data
use history_frame

type Case = {rows: List[history_data.Row], payloads: List[Str], rolled: Bool, interval: Int, expected: history_frame.Group}

test block_series_match_node_points_and_columns {
  let source = r"""
import {computeDelta} from './cloudflare/src/delta.ts';
import {rowPoints, pointsFromRows, rollupPoints, rollupFromRaw, downsample} from './cloudflare/src/aggregate.ts';
import {hostHistoryColumns} from './cloudflare/src/history-frame.ts';
const block=(count, buckets, totalUs, minUs, maxUs)=>({count:String(count), buckets:buckets.map(String), totalUs:String(totalUs), minUs:String(minUs), maxUs:String(maxUs)});
const sample=(i,value)=>({seq:String(i),atMs:String(i*15000),monoMs:String(i*15000),...(value===undefined?{}:{block:value})});
const zero=block(0,Array(16).fill(0),0,0,0);
const small=block(16,Array(16).fill(1),32000000,1,5000000);
const max='18446744073709551615';
const big=block(max,[max,...Array(15).fill('0')],max,0,1);
const samples=[sample(1,undefined),sample(2,zero),sample(3,small),sample(4,big),sample(5,undefined)];
const rows=samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i?15000:0)}));
const generated=rollupFromRaw(rows,0,60000,null);
const large='36893488147419103230';
const rolled=[generated,{...generated,bucketMs:60000,block:block(large,[large,...Array(15).fill('0')],large,0,1)}, {...generated,bucketMs:120000,block:zero}, {...generated,bucketMs:180000,block:undefined}];
const dense=Array.from({length:1801},(_,i)=>({sample:sample(i+1, i%3===1?undefined:small),delta:{intervalMs:15000,disks:{},nets:{}}}));
const scenarios=[{raw:rows,rolled:false},{raw:[],rolled:false},{raw:dense,rolled:false},{payloads:rolled,rolled:true},{payloads:[],rolled:true}];
function expected(series,interval) {
 const stride=Math.max(1,...series.map(s=>downsample(s.points).stride));
 const sampled=series.map(s=>({...s,points:s.points.filter((_,i)=>i%stride===0)}));
 const out=hostHistoryColumns({hostId:'synthetic',range:'1h',kind:'block',fromMs:0,toMs:99999999,resolution:'raw',stepMs:interval*stride,series:sampled});
 return {step_ms:interval*stride,series:out.series.map(s=>({id:s.metadata.id,name:s.metadata.name??null,columns:s.rows.columns.map(c=>({name:c.name,is_byte:false,values:Array.from(c.values,(v,i)=>c.validity!==null && !(c.validity[i>>3] & (1<<(i&7)))?null:v)}))}))};
}
const cases=scenarios.map(c=>{const values=c.rolled?rollupPoints(c.payloads,'block'):pointsFromRows(c.raw.map(rowPoints),'block');return {rows:(c.raw??[]).map(({sample,delta})=>({at_ms:Number(sample.atMs),payload:JSON.stringify(sample),delta:JSON.stringify(delta)})),payloads:(c.payloads??[]).map(JSON.stringify),rolled:c.rolled,interval:15000,expected:expected(values,15000)}});
const encoded=JSON.stringify(cases,(key,value)=>typeof value==='number' && /^\d+$/.test(key)?`__float:${value}`:value);
process.stdout.write(encoded.replace(/"__float:([^"]+)"/g,(_,v)=>v.includes('e')?v:v+'e0'));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  assert cases.len() == 5
  for scenario in cases {
    let input: history_data.Source = if scenario.rolled { .Rolled(scenario.payloads) } else { .Raw(scenario.rows) }
    let actual = block_history.project(input, scenario.interval)?
    if actual != scenario.expected { test.fail(f"Node: {json.encode(scenario.expected)?}; XSH: {json.encode(actual)?}") }
  }
}

test malformed_block_inputs_fail_closed {
  let row = history_data.Row(at_ms: 1, payload: """{"atMs":"1"}""", delta: "{}")
  assert block_history.project(.Raw([row]), 0) is Err(_)
  assert block_history.project(.Raw([{...row, payload: """{"atMs":"2"}"""}]), 15000) is Err(_)
  assert block_history.project(.Raw([{...row, delta: "{"}]), 15000) is Err(_)
  for value in [
    "null",
    "{}",
    """{"buckets":[],"count":"0","totalUs":"0","minUs":"0","maxUs":"0"}""",
    """{"buckets":["0","0","0","0","0","0","0","0","0","0","0","0","0","0","0","0"],"count":"0","totalUs":"1","minUs":"0","maxUs":"0"}""",
    """{"buckets":["18446744073709551616","0","0","0","0","0","0","0","0","0","0","0","0","0","0","0"],"count":"18446744073709551616","totalUs":"1","minUs":"0","maxUs":"1"}"""
  ] {
    let payload = f"""{{"atMs":"1","block":{value}}}"""
    assert block_history.project(.Raw([{...row, payload}]), 15000) is Err(_)
  }
  for payload in ["{}", """{"v":1,"bucketMs":1,"block":null}""", """{"v":2,"bucketMs":1}""", """{"v":1,"bucketMs":-1}"""] {
    assert block_history.project(.Rolled([payload]), 15000) is Err(_)
  }
}
