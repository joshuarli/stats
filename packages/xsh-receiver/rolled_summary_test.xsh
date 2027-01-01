use rolled_summary

type Case = {payload: Str, expected: rolled_summary.Point}

test minute_and_hour_points_match_node {
  let source = r"""
import { readFileSync } from 'node:fs';
import { computeDelta } from './cloudflare/src/delta.ts';
import { rollupFromRaw, combineRollups, rollupPoints } from './cloudflare/src/aggregate.ts';
const payloads=[];
for (const name of ['linux-normal','macos-normal','zero-values','u64-boundaries']) {
  const samples=JSON.parse(readFileSync(`fixtures/v2/sources/${name}.json`)).samples;
  const rows=samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i ? Number(sample.monoMs)-Number(samples[i-1].monoMs) : 0)}));
  const minute=rollupFromRaw(rows,60000,60000,null);
  if (minute) { payloads.push(minute); payloads.push(combineRollups([minute,minute],0,3600000,null)); }
}
const base={v:1,bucketMs:60000,samples:4,coverageMs:3000,partial:true,gauges:{},psi:{},disks:{},nets:{},filesystems:{}};
const g=(sum,count)=>({sum,count});
payloads.push(base,
 {...base,cpu:{user:'100',system:'25',idle:'75',total:'200',iowait:'5',steal:'7'},swap:{swapIn:'8192',swapOut:'4096',coveredMs:2000},gpu:{active:'20',total:'50'},power:{cpuNj:'9000000000',cpuCoveredMs:3000,gpuNj:'2000000000',gpuCoveredMs:1000,batteryMwSum:'6000',batteryReadings:'2',systemMwSum:'9000',systemReadings:'3'},gauges:{'load.one':g(7,2),'load.five':g(2,2),'load.fifteen':g(1,2),'mem.total':g(4000,2),'mem.available':g(1400,2),'mem.swapUsed':g(800,2),'mem.pressureWarnPct':g(100,2),'mem.pressureCriticalPct':g(100,4),cpuCount:g(5,2),uptimeMs:g(10001,2)},psi:{cpu:{some10:g(5,2),some60:g(3,2),some300:g(1,2)},memory:{some10:g(10,2),some60:g(8,2),some300:g(6,2),full10:g(4,2),full60:g(2,2),full300:g(1,2)}}},
 {...base,cpu:{user:'0',system:'0',idle:'0',total:'0'},gpu:{active:'0',total:'0'},power:{cpuNj:'0',cpuCoveredMs:0,systemMwSum:'0',systemReadings:'0'},swap:{swapIn:'0',swapOut:'0',coveredMs:0},gauges:{'load.one':g(1,0),'mem.total':g(1,0),cpuCount:g(1,0),uptimeMs:g(1,0)}},
 {...base,cpu:{user:'18446744073709551615',system:'1',idle:'2',total:'36893488147419103230'},gauges:{'load.one':g(3,2),'mem.total':g(10,1),'mem.pressureWarnPct':g(0,1)},psi:{io:{some10:g(5,2),full10:g(1,2)}}});
const group=x=>x==null?null:Object.fromEntries(['some10','some60','some300','full10','full60','full300'].map(k=>[k,x[k]??null]));
const keys=(x,n)=>x==null?null:Object.fromEntries(n.map(k=>[k,x[k]??null]));
const normalize=p=>({atMs:p.atMs,coverageMs:p.coverageMs,partial:p.partial,cpu:keys(p.cpu,['user','system','idle','iowait','steal']),load:keys(p.load,['one','five','fifteen']),mem:p.mem==null?null:{...keys(p.mem,['total','available','swapUsed','swapInBytesPerSec','swapOutBytesPerSec']),pressure:keys(p.mem.pressure,['warnPct','criticalPct'])},psi:p.psi==null?null:{cpu:group(p.psi.cpu),memory:group(p.psi.memory),io:group(p.psi.io)},gpu:keys(p.gpu,['busyPct']),power:keys(p.power,['cpuWatts','batteryWatts','gpuWatts','systemWatts']),cpuCount:p.cpuCount??null,uptimeMs:p.uptimeMs??null});
const cases=payloads.map(payload=>({payload:JSON.stringify(payload),expected:normalize(rollupPoints([payload],'summary')[0])}));
const encoded=JSON.stringify(cases,(key,value)=>typeof value==='number'&&!['atMs','coverageMs','cpuCount'].includes(key)?`__float:${value}`:value);
process.stdout.write(encoded.replace(/"__float:([^"]+)"/g,(_,value)=>value.includes('e')?value:value+'e0'));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  assert cases.len() >= 10
  for scenario in cases {
    let result = rolled_summary.point(scenario.payload)
    if result is Err(_) { test.fail(f"payload: {scenario.payload}") }
    let actual = result?
    if actual != scenario.expected { test.fail(f"payload: {scenario.payload}; actual: {json.encode(actual)?}; expected: {json.encode(scenario.expected)?}") }
  }
}

test malformed_summary_fields_fail_closed {
  let prefix = """{"v":1,"bucketMs":60000,"samples":1,"coverageMs":1000,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}"""
  for field in [""","cpu":null""", ""","cpu":{"user":"bad","system":"0","idle":"0","total":"1"}""", ""","swap":{"swapIn":"1","swapOut":"2","coveredMs":-1}""", ""","gpu":{"active":"01","total":"1"}""", ""","power":{"cpuNj":"1","cpuCoveredMs":-1}"""] {
    assert rolled_summary.point(prefix + field + "}") is Err(_)
  }
  assert rolled_summary.point("not json") is Err(_)
  let base = rolled_summary.point(prefix + "}")?
  let with_string = rolled_summary.point(prefix + r""", "ignored": "escaped \" 18446744073709551615"}""")?
  assert base == with_string
}
