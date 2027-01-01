use net_metrics

type Case = {previous: Str, current: Str, expected: Str}
type ValidationCase = {input: Str, expected: Bool}

test validation_matches_node_frame [process, error] {
  let source = r"""
import {encodeFrame} from './cloudflare/src/ingest/encode.ts';
import {decodeFrame} from './cloudflare/src/ingest/frame.ts';
const net=id=>({id,rxBytes:'1',rxPackets:'2',rxDrops:'3',rxErrors:'4',txBytes:'5',txPackets:'6',txErrors:'7'});
const cases=[[net('eth0')],[net('2')],[net('__proto__')],[net('bad/name')],[net('abcdefghijklmnop')],[net('eth0'),net('eth0')],[{...net('eth0'),rxBytes:'18446744073709551616'}],[{...net('eth0'),rxBytes:'01'}],[]];
const results=cases.map(nets=>{try { const frame=encodeFrame({hostId:'h_0123456789abcdef0123456789abcdef',bootId:'3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f',samples:[{seq:'1',atMs:'2',monoMs:'3',nets}]}); return {input:JSON.stringify(nets),expected:decodeFrame(frame).ok}; } catch {return {input:JSON.stringify(nets),expected:false};}});
process.stdout.write(JSON.stringify(results));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[ValidationCase])?
  for item in cases {
    let raw = json.decode(item.input)?
    let values = raw.require_exact(List[net_metrics.Net])?
    let fields = raw.require(List[Record])?
    assert net_metrics.valid(values, fields) == item.expected
  }
}

test node_deltas_match_for_fixtures_and_edge_cases [process, fs, error] {
  let source = r"""
import {computeDelta} from './cloudflare/src/delta.ts';
import {readdirSync, readFileSync} from 'node:fs';
const result=[];
const add=(a,b)=>result.push({previous:JSON.stringify(a),current:JSON.stringify(b),expected:JSON.stringify(computeDelta({nets:a},{nets:b},1).nets)});
const n=(id,x='1',extra={})=>({id,rxBytes:x,rxPackets:x,rxDrops:x,rxErrors:x,txBytes:x,txPackets:x,txErrors:x,...extra});
add([n('eth0')],[n('eth0','2'),n('new')]);
add([n('eth0')],[n('eth0','0')]);
add([n('eth0','1',{txDrops:'2'})],[n('eth0','2')]);
add([n('eth0')],[n('eth0','2',{txDrops:'2'})]);
add([n('eth0','1',{txDrops:'4'})],[n('eth0','2',{txDrops:'3'})]);
for (const key of ['rxBytes','rxPackets','rxDrops','rxErrors','txBytes','txPackets','txErrors']) add([n('eth0')],[{...n('eth0','2'),[key]:'0'}]);
add([n('eth0','18446744073709551614')],[n('eth0','18446744073709551615')]);
add([n('10'),n('2'),n('eth0'),n('__proto__')],[n('10','2'),n('2','2'),n('eth0','2'),n('__proto__','2')]);
for (const name of readdirSync('fixtures/v2/sources').filter(x=>x.endsWith('.json'))) {
  const rows=JSON.parse(readFileSync(`fixtures/v2/sources/${name}`)).samples ?? [];
  for(let i=1;i<rows.length;i++) if(rows[i-1].nets && rows[i].nets) add(rows[i-1].nets,rows[i].nets);
}
process.stdout.write(JSON.stringify(result));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  assert cases.len() > 6
  for item in cases {
    let before = json.decode(item.previous)?.require_exact(List[net_metrics.Net])?
    let after = json.decode(item.current)?.require_exact(List[net_metrics.Net])?
    assert net_metrics.compute(before, after)? == item.expected
  }
}

test network_values_validate_and_reject_malformed [error] {
  let value = net_metrics.Net(id: "eth0", rxBytes: "0", rxPackets: "1", rxDrops: "2", rxErrors: "3", txBytes: "4", txPackets: "5", txErrors: "6", txDrops: null)
  assert net_metrics.valid([value], [{}])
  assert !net_metrics.valid([value, value], [{}, {}])
  assert !net_metrics.valid([value], [{txDrops: null}])
  assert !net_metrics.valid([value], [])
  let optional = net_metrics.Net(id: "eth0", rxBytes: "0", rxPackets: "1", rxDrops: "2", rxErrors: "3", txBytes: "4", txPackets: "5", txErrors: "6", txDrops: "7")
  assert net_metrics.valid([optional], [{txDrops: "7"}])
  assert !net_metrics.valid([optional], [{}])
  assert net_metrics.compute(null, [value])? == "{}"
  assert net_metrics.compute([value], null)? == "{}"
  assert net_metrics.compute([], [value])? == "{}"
  let bad_counter = net_metrics.Net(id: "eth0", rxBytes: "18446744073709551616", rxPackets: "1", rxDrops: "2", rxErrors: "3", txBytes: "4", txPackets: "5", txErrors: "6", txDrops: null)
  assert !net_metrics.valid([bad_counter], [{}])
  assert net_metrics.compute([value], [bad_counter]) is Err(_)
  let bad = net_metrics.Net(id: "bad/name", rxBytes: "0", rxPackets: "1", rxDrops: "2", rxErrors: "3", txBytes: "4", txPackets: "5", txErrors: "6", txDrops: null)
  assert !net_metrics.valid([bad], [{}])
}
