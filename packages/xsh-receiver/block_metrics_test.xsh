use block_metrics

type ExpectedPoint = {count: Str, totalUs: Str, minUs: Str, maxUs: Str, p50Us: Str, p95Us: Str, p99Us: Str}
type Case = {input: Str, valid: Bool, canonical: Str?, point: ExpectedPoint?}

test node_histograms_and_boundaries [process, fs, error] {
  let source = r"""
import { encodeFrame } from './cloudflare/src/ingest/encode.ts';
import { decodeFrame } from './cloudflare/src/ingest/frame.ts';
import { validateSample } from './cloudflare/src/ingest/sample.ts';
import { canonicalJson } from './cloudflare/src/protocol.ts';
import { blockPoint } from './cloudflare/src/aggregate.ts';
import { readdirSync, readFileSync } from 'node:fs';
const cases = [];
const make = (buckets, count, totalUs, minUs, maxUs) => ({buckets, count, totalUs, minUs, maxUs});
const zeros = () => Array(16).fill('0');
const add = value => {
  let valid = false, canonical = null, point = null;
  try {
    const frame = encodeFrame({hostId:'h_0123456789abcdef0123456789abcdef', bootId:'3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f', samples:[{seq:'1',atMs:'2',monoMs:'3',block:value}]});
    const result = decodeFrame(frame);
    if (result.ok) {
      const sample = validateSample(result.batch.samples[0]);
      if (sample.ok) {
        valid = true;
        canonical = canonicalJson(sample.sample.block);
        const found = blockPoint(42, sample.sample.block);
        if (found !== null) point = Object.fromEntries(Object.entries(found).filter(([k]) => k !== 'atMs').map(([k,v]) => [k, v.toExponential(17)]));
      }
    }
  } catch {}
  cases.push({input: JSON.stringify(value), valid, canonical, point});
};
add(make(zeros(), '0', '0', '0', '0'));
for (let i=0; i<16; i++) { const b=zeros(); b[i]='1'; add(make(b,'1','9000000','1','9000000')); }
for (const n of [1, 2, 19, 20, 99, 100, 101, 199, 1000]) { const b=zeros(); b[0]=String(n-1); b[15]='1'; add(make(b,String(n),'9000000','1','9000000')); }
const high=zeros(); high[0]='18446744073709551614'; high[15]='1'; add(make(high,'18446744073709551615','18446744073709551615','0','18446744073709551615'));
for (const p of [50n,95n,99n]) {
  const count=18446744073709551615n, target=(count*p+99n)/100n;
  for (const adjust of [-1n, 0n, 1n]) {
    const first=target+adjust, b=zeros(); b[0]=String(first); b[15]=String(count-first);
    add(make(b,String(count),'18446744073709551615','0','18446744073709551615'));
  }
}
const overflow=zeros(); overflow[0]='18446744073709551615'; overflow[1]='1'; add(make(overflow,'18446744073709551615','1','0','1'));
add(make(zeros(),'0','1','0','0'));
add(make(zeros(),'1','0','0','0'));
const one=zeros(); one[0]='1';
add(make(one,'1','4','3','2'));
add(make(one,'1','1','0','2'));
add(make(zeros().slice(1),'0','0','0','0'));
add(make([...zeros(),'0'],'0','0','0','0'));
add(make(zeros(),'01','0','0','0'));
add(make(zeros(),'18446744073709551616','0','0','0'));
add(make(zeros(),null,'0','0','0'));
add({...make(zeros(),'0','0','0','0'),buckets:null});
add(null);
for (const name of readdirSync('fixtures/v2/sources').filter(n => n.endsWith('.json'))) {
  const rows = JSON.parse(readFileSync(`fixtures/v2/sources/${name}`)).samples ?? [];
  for (const row of rows) if (row.block !== undefined) add(row.block);
}
process.stdout.write(JSON.stringify(cases));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  assert cases.len() > 30
  for item in cases {
    let parsed = json.decode(item.input)?.require_exact(block_metrics.Block)
    match parsed {
      Err(_) => assert !item.valid
      Ok(block) => {
        assert block_metrics.valid(block)? == item.valid
        if item.valid {
          assert block_metrics.encode(block)? == item.canonical
          let actual = block_metrics.point(42, block)?
          if item.point == null {
            assert actual == null
          } else {
            assert actual != null
            assert actual.atMs == 42
            assert actual.count == item.point.count as Float
            assert actual.totalUs == item.point.totalUs as Float
            assert actual.minUs == item.point.minUs as Float
            assert actual.maxUs == item.point.maxUs as Float
            assert actual.p50Us == item.point.p50Us as Float
            assert actual.p95Us == item.point.p95Us as Float
            assert actual.p99Us == item.point.p99Us as Float
          }
        } else {
          assert block_metrics.encode(block) is Err(_)
          assert block_metrics.point(42, block) is Err(_)
        }
      }
    }
  }
  assert block_metrics.point(42, null)? == null
}
