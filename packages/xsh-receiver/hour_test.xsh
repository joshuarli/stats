use hour

type Case = {rows: List[Str], bucket: Int, interval: Int?, expected: Str?}

test hourly_rollups_match_node_for_supported_minutes {
  let source = r"""
import {readFileSync} from 'node:fs';
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw,combineRollups} from './cloudflare/src/aggregate.ts';
const linux=JSON.parse(readFileSync('fixtures/v2/sources/linux-normal.json')).samples;
const mac=JSON.parse(readFileSync('fixtures/v2/sources/macos-normal.json')).samples;
const services=JSON.parse(readFileSync('fixtures/v2/sources/services.json')).samples;
const sample=(i)=>({...structuredClone(linux[i]),gpu:mac[i].gpu,power:mac[i].power,services:services[i].services});
const raw=[sample(0),sample(1)];
const rows=raw.map((sample,i)=>({sample,delta:computeDelta(raw[i-1],sample,i?10000:0)}));
const minute=(bucket,items=rows)=>rollupFromRaw(items,bucket,60000,null);
const full=minute(0), second=minute(60000), empty=minute(120000,[{sample:{seq:'1',atMs:'1',monoMs:'1'},delta:{intervalMs:0,disks:{},nets:{}}}]);
const big=structuredClone(full), big2=structuredClone(second);
for (const v of [big,big2]) {
  v.cpu.user='18446744073709551615999';
  v.swap.swapIn='18446744073709551615999';
  v.disks['8:0'].reads='18446744073709551615999';
  v.services['stats-node'].cpu.usec='18446744073709551615999';
  v.block.count='18446744073709551615999';
  v.block.buckets[0]='18446744073709551615999';
}
delete big2.cpu.iowait;
big.power={cpuNj:'18446744073709551615999',cpuCoveredMs:10000,batteryMwSum:'99',batteryReadings:'2'};
big2.power={gpuNj:'55',gpuCoveredMs:20000,systemMwSum:'88',systemReadings:'3'};
big.services['10']={memoryCurrent:{sum:3,count:1}};
big2.services['2']={memoryCurrent:{sum:4,count:1}};
const edge=structuredClone(empty); edge.coverageMs=2880000;
const below=structuredClone(edge); below.coverageMs--;
const subsets=[[],[full],[full,second],[empty,full,second],[second,empty,full],[big,big2],[big2,big],[edge],[below]];
const results=[];
for (const list of subsets) for (const interval of [null,10000,70000,4000000]) {
  const combined=combineRollups(list,0,3600000,interval);
  results.push({rows:list.map(JSON.stringify),bucket:0,interval,expected:combined === null ? null : JSON.stringify(combined)});
}

process.stdout.write(JSON.stringify(results));
"""
  let output = run.text node --input-type=module -e $source
  let scenarios = json.decode(output)?.require(List[Case])?
  for scenario in scenarios {
    let combined = hour.combine(scenario.rows, scenario.bucket, scenario.interval)?
    let actual = if let value = combined { value.payload } else { null }
    if actual != scenario.expected { test.fail(f"Node: {scenario.expected ?? "null"}; XSH: {actual ?? "null"}") }
  }
}

test malformed_minutes_fail_closed {
  let good = r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}"""
  let invalid = [
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{},"future":1}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{"future":{"sum":1,"count":1}},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"cpu":null,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"cpu":{"user":"1","system":"1","idle":"1","total":"1","iowait":null},"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"cpu":{"user":"1","system":"1","idle":"1","total":"1","future":"1"},"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":-1,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{"8:0":{"reads":"-1"}},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{},"services":{"x":{"future":1}}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{},"block":{"buckets":["1"],"count":"1","totalUs":"1","minUs":"1","maxUs":"1"}}"""
  ]
  for row in invalid {
    if let Ok(_) = hour.combine([good, row], 0, null) { test.fail("accepted malformed minute: " + row) }
  }
  if let Ok(_) = hour.combine([good], 0, 0) { test.fail("accepted zero cadence") }
}
