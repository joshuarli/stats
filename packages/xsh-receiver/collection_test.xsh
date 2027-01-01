use collection

type Case = {raw: Str, accepted: Bool, interval: Int?}

test collection_profiles_match_node_validation {
  let source = r"""
import {parseCollection} from './cloudflare/src/collection.ts';
import {readFileSync} from 'node:fs';
const cases = [
  {profile:'persistent'}, {profile:'economical'}, {profile:'ephemeral'},
  {profile:'persistent', sampleIntervalMs:20000, uploadIntervalMs:25000, requestTimeoutMs:100, maxQueueSamples:2, families:['uptime','cpu']},
  {profile:'persistent', sampleIntervalMs:3595000, uploadIntervalMs:3600000, maxQueueSamples:1},
  {}, null, [], {profile:'bad'}, {profile:'persistent',extra:1}, {profile:'persistent', sampleIntervalMs:14999},
  {profile:'persistent', uploadIntervalMs:19999}, {profile:'persistent', requestTimeoutMs:30001},
  {profile:'persistent', maxQueueSamples:1}, {profile:'persistent', families:[]},
  {profile:'persistent', families:['disks']}, {profile:'persistent', families:['cpu','cpu']},
  {profile:'persistent', families:['cpu','unknown']}, {profile:'persistent', sampleIntervalMs:null},
  {profile:'persistent', sampleIntervalMs:15000.5}, {profile:'persistent', sampleIntervalMs:15000, uploadIntervalMs:20000}
];
for (const entry of JSON.parse(readFileSync('fixtures/collection/settings.json', 'utf8')).agent) cases.push({profile:'persistent', ...entry.settings});
process.stdout.write(JSON.stringify(cases.map(value => {const result=parseCollection(value); return {raw:JSON.stringify(value), accepted:result.ok, interval:result.ok ? result.collection.sampleIntervalMs : null};})));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  for item in cases {
    let decoded = collection.interval(item.raw)
    let accepted = decoded is Ok(_)
    assert accepted == item.accepted
    if item.accepted { assert decoded? == item.interval }
  }
  assert collection.interval(null)? == null
}

test partial_threshold_matches_node_rollup {
  let source = r"""
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const results=[];
for (const interval of [null,15000,20001,60000,120000,3595000]) for (const span of [60000,3600000]) {
  const full = interval === null ? span : Math.max(1, Math.floor(span / interval)) * interval;
  const threshold = Math.ceil(full * 0.8);
  for (const coverage of [0,threshold-1,threshold,threshold+1]) {
    const rows=[]; let remaining=coverage;
    do { const amount=Math.min(remaining,interval ?? remaining); rows.push({sample:{seq:'1',atMs:'1',monoMs:'1'},delta:{intervalMs:amount,disks:{},nets:{}}}); remaining-=amount; } while (remaining>0);
    results.push({interval,span,coverage,partial:rollupFromRaw(rows,0,span,interval).partial});
  }
}
process.stdout.write(JSON.stringify(results));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[PartialCase])?
  for item in cases { assert collection.partial(item.coverage, item.span, item.interval) == item.partial }
}

type PartialCase = {interval: Int?, span: Int, coverage: Int, partial: Bool}
