use filesystem_metrics

type Case = {input: Str, expected: Bool}
type Gauge = {id: Str, total: Str, available: Str, count: Int}
type RollupCase = {samples: List[Str?], expected: List[Gauge]}
type CanonicalCase = {values: Str, expected: Str}

const VALID = r"""import {encodeFrame} from './cloudflare/src/ingest/encode.ts'; import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; const fs=(id='/',type='ext4',total='1',available='2')=>({id,type,total,available}); const cases=[[fs()],[fs('/mnt','apfs','18446744073709551615','0')],[fs('bad')],[fs('/a\0b')],[fs('/'+ 'x'.repeat(255))],[fs('/','bad')],[fs('/'),fs('/')],[fs('/','ext4','01')],[fs('/','ext4','18446744073709551616')],[],[fs('/','ext4',null)]]; const result=cases.map(filesystems=>{try {let f=encodeFrame({hostId:'h_0123456789abcdef0123456789abcdef',bootId:'3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f',samples:[{seq:'1',atMs:'2',monoMs:'3',filesystems}]});return {input:JSON.stringify(filesystems),expected:decodeFrame(f).ok}} catch {return {input:JSON.stringify(filesystems),expected:false}}}); process.stdout.write(JSON.stringify(result));"""

const ROLLUP = r"""import {rollupFromRaw} from './cloudflare/src/aggregate.ts'; import {readFileSync,readdirSync} from 'node:fs'; const f=(id,total,available)=>({id,type:'ext4',total,available}); const sets=[[ [f('/','1','2')],null,[f('/','3','4'),f('/new','5','6')] ],[ [f('/','18446744073709551615','0')],[f('/','18446744073709551615','1')] ],[[],null,[]]]; for(const name of readdirSync('fixtures/v2/sources').filter(x=>x.endsWith('.json'))){const rows=JSON.parse(readFileSync(`fixtures/v2/sources/${name}`)).samples??[];sets.push(rows.map(r=>r.filesystems??null));} const result=sets.map(samples=>{const rows=samples.map(filesystems=>({sample:filesystems===null?{}:{filesystems},delta:{intervalMs:1,disks:{},nets:{}}}));const p=rollupFromRaw(rows,0,60000);return {samples:samples.map(s=>s===null?null:JSON.stringify(s)),expected:Object.entries(p.filesystems).map(([id,v])=>({id,total:String(v.total.sum),available:String(v.available.sum),count:v.total.count}))}});process.stdout.write(JSON.stringify(result));"""

test wire_validation_matches_node [process, error] {
  let text = run.text node --input-type=module -e $VALID
  let cases = json.decode(text)?.require(List[Case])?
  for item in cases {
    assert filesystem_metrics.decode(item.input) is Ok(_) == item.expected
  }
}

test gauges_match_node [process, fs, error] {
  let text = run.text node --input-type=module -e $ROLLUP
  let cases = json.decode(text)?.require(List[RollupCase])?
  assert cases.len() > 10
  for item in cases {
    let samples: List[List[filesystem_metrics.Filesystem]?] = collect {
      for sample in item.samples {
        if sample == null { yield null } else { yield filesystem_metrics.decode(sample)? }
      }
    }
    let actual = filesystem_metrics.gauges(samples)?
    assert actual.len() == item.expected.len()
    for i in range(actual.len()) {
      assert actual[i].id == item.expected[i].id
      assert actual[i].total == item.expected[i].total as Float
      assert actual[i].available == item.expected[i].available as Float
      assert actual[i].count == item.expected[i].count
    }
  }
}

test canonical_sample_matches_node [process, fs, error] {
  let source = r"""import {encodeFrame} from './cloudflare/src/ingest/encode.ts'; import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {readFileSync,readdirSync} from 'node:fs'; const sets=[[{id:'/é\n',type:'apfs',total:'18446744073709551615',available:'0'}],[]]; for(const name of readdirSync('fixtures/v2/sources').filter(x=>x.endsWith('.json'))) for(const sample of JSON.parse(readFileSync(`fixtures/v2/sources/${name}`)).samples??[]) if(sample.filesystems) sets.push(sample.filesystems); const cases=sets.map(filesystems=>{const frame=encodeFrame({hostId:'h_0123456789abcdef0123456789abcdef',bootId:'3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f',samples:[{seq:'1',atMs:'2',monoMs:'3',filesystems}]});const decoded=decodeFrame(frame); if(!decoded.ok)throw Error(decoded.code);const result=validateSample(decoded.batch.samples[0]);if(!result.ok)throw Error(result.message);return {values:JSON.stringify(result.sample.filesystems),expected:JSON.stringify(result.sample.filesystems)}}); process.stdout.write(JSON.stringify(cases));"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[CanonicalCase])?
  assert cases.len() > 10
  for item in cases { assert filesystem_metrics.canonical(filesystem_metrics.decode(item.values)?)? == item.expected }
}

test reject_malformed_and_excess_samples [error] {
  let valid = filesystem_metrics.Filesystem(id: "/", type: .Ext4, total: "18446744073709551615", available: "0")
  assert filesystem_metrics.decode(filesystem_metrics.canonical([valid])?) is Ok(_)
  assert filesystem_metrics.gauges([null, [valid], null])?.len() == 1
  assert filesystem_metrics.gauges([[valid, valid]]) is Err(_)
  let bad = filesystem_metrics.Filesystem(id: "/", type: .Ext4, total: "18446744073709551616", available: "0")
  assert filesystem_metrics.canonical([bad]) is Err(_)
  assert filesystem_metrics.gauges([[bad]]) is Err(_)
  assert filesystem_metrics.decode("""[{"id":"/","type":"ext4","total":"1"}]""") is Err(_)
  assert filesystem_metrics.decode("""[{"id":"/","type":"ext4","total":"1","available":null}]""") is Err(_)
  assert filesystem_metrics.decode("""[{"id":"/","type":"ext4","total":"1","available":"0","unknown":1}]""") is Err(_)
  let many = [filesystem_metrics.Filesystem(id: f"/{i}", type: .Xfs, total: "0", available: "0") for i in range(17)]
  assert filesystem_metrics.canonical(many[..16]) is Ok(_)
  assert filesystem_metrics.canonical(many) is Err(_)
}
