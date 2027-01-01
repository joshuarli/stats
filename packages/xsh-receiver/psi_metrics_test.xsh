use psi_metrics

type Case = {input: Str, expected: Str}

test canonical_psi_matches_node [fs, process, error] {
  let source = r"""
import {encodeFrame} from './cloudflare/src/ingest/encode.ts'; import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {canonicalJson} from './cloudflare/src/protocol.ts'; import {readdirSync,readFileSync} from 'node:fs';
const result=[]; const group={some10:'0.01',some60:'2.00',some300:'999999.99',total:'18446744073709551615'};
const variants=[{cpu:group},{memory:{...group,full10:'1.00',full60:'2.00',full300:'3.00',fullTotal:'9'}},{io:group,cpu:group},{cpu:{...group,some10:'1000000.00'}},{cpu:{...group,total:'18446744073709551616'}},{cpu:null},{}];
for (const name of readdirSync('fixtures/v2/sources').filter(x=>x.endsWith('.json'))) for (const s of JSON.parse(readFileSync(`fixtures/v2/sources/${name}`)).samples ?? []) if(s.psi) variants.push(s.psi);
for (const psi of variants) { try {const b={hostId:'h_0123456789abcdef0123456789abcdef',bootId:'3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f',samples:[{seq:'1',atMs:'2',monoMs:'3',psi}]}; const r=decodeFrame(encodeFrame(b)); if(!r.ok) {result.push({input:JSON.stringify(psi),expected:'invalid'});continue;} const s=validateSample(r.batch.samples[0]); result.push({input:JSON.stringify(psi),expected:s.ok?canonicalJson(s.sample.psi):'invalid'});} catch {result.push({input:JSON.stringify(psi),expected:'invalid'});} }
process.stdout.write(JSON.stringify(result));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  assert cases.len() > 4
  for item in cases {
    let raw = json.decode(item.input)?
    let value = raw.require_exact(psi_metrics.Psi)?
    let fields = raw.require(Record)?
    let valid = psi_metrics.valid(value, fields)?
    assert (if valid { psi_metrics.encode(value)? } else { "invalid" }) == item.expected
  }
}

test malformed_groups_fail_closed [error] {
  let cases = ["{}", "{\"cpu\":null}", "{\"cpu\":{\"some10\":\"0.00\",\"some60\":\"0.00\",\"some300\":\"0.00\",\"total\":\"0\",\"full10\":\"1.00\"}}", "{\"cpu\":{\"some10\":\"1000000.00\",\"some60\":\"0.00\",\"some300\":\"0.00\",\"total\":\"0\"}}", "{\"cpu\":{\"some10\":\"0.00\",\"some60\":\"0.00\",\"some300\":\"0.00\",\"total\":\"18446744073709551616\"}}"]
  for text in cases {
    let raw = json.decode(text)?
    let value = raw.require_exact(psi_metrics.Psi)?
    let fields = raw.require(Record)?
    assert !psi_metrics.valid(value, fields)?
  }
}

test node_delta_omits_psi_even_for_changed_totals [process, error] {
  let source = "import {computeDelta} from './cloudflare/src/delta.ts'; const group=t=>({some10:'0.00',some60:'0.00',some300:'0.00',total:t}); for(const [a,b] of [['1','2'],['2','1'],['18446744073709551614','18446744073709551615']]) if ('psi' in computeDelta({psi:{cpu:group(a)}},{psi:{cpu:group(b)}},1)) process.exit(1);"
  run node --input-type=module -e $source
}
