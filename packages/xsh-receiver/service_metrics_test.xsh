use service_metrics

type Case = {before: List[service_metrics.Service]?, after: List[service_metrics.Service]?, expected: Str?}

test service_deltas_match_node {
  let source = r"""
import { computeDelta } from './cloudflare/src/delta.ts';
import { readdirSync, readFileSync } from 'node:fs';
const measured = (name, cpu='10') => ({name,cpuUsec:cpu,memoryCurrent:'8',memoryPeak:'9',ioReadBytes:'20',ioWriteBytes:'30',ioReads:'40',ioWrites:'50'});
const a=measured('alpha'), b=measured('beta');
const next={...a,cpuUsec:'15',ioReadBytes:'21',ioWriteBytes:'32',ioReads:'44',ioWrites:'55'};
const cases=[];
const add=(before,after)=>{const result=computeDelta(before===null?{}:{services:before},after===null?{}:{services:after},10).services; cases.push({before,after,expected:result===undefined?null:JSON.stringify(result)});};
add([a,b],[{...b,cpuUsec:'11'},next]); add(null,[a]); add([a],null); add([],[]); add([a],[measured('new')]);
add([a],[{name:'alpha',unavailable:true}]); add([{name:'alpha',unavailable:true}],[a]); add([a],[{...next,cpuUsec:'9'}]);
add([a],[{...next,ioReads:'0',ioWrites:'0',memoryCurrent:'0',memoryPeak:'0'}]);
for(const field of ['cpuUsec','ioReadBytes','ioWriteBytes']) {
  add([{...a,[field]:'0'}],[{...next,[field]:'18446744073709551615'}]);
  add([{...a,[field]:'18446744073709551614'}],[{...next,[field]:'18446744073709551615'}]);
  add([a],[{...next,[field]:'0'}]);
}
for(const item of [a,next]) { const noio={...item}; for(const k of ['ioReadBytes','ioWriteBytes','ioReads','ioWrites']) delete noio[k]; if(item===a) add([noio],[next]); else add([a],[noio]); }
add([measured('constructor')],[measured('constructor','12')]);
for(const name of readdirSync('fixtures/v2/sources').filter(x=>x.endsWith('.json'))) { const values=JSON.parse(readFileSync(`fixtures/v2/sources/${name}`)).samples??[]; for(let i=1;i<values.length;i++) add(values[i-1].services??null,values[i].services??null); }
process.stdout.write(JSON.stringify(cases));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  assert cases.len() > 20
  for item in cases { assert service_metrics.compute(item.before, item.after)? == item.expected }
}

test valid_services_reject_invalid_values_and_nulls {
  let texts = [
    """[{"name":"alpha","cpuUsec":"18446744073709551615","memoryCurrent":"0","memoryPeak":"1","ioReadBytes":"1","ioWriteBytes":"2","ioReads":"3","ioWrites":"4"},{"name":"beta","unavailable":true}]""",
    """[{"name":"alpha","cpuUsec":"0"}]""",
  ]
  for text in texts {
    let raw = json.decode(text)?
    assert service_metrics.valid(raw.require_exact()?, raw.require()?)
  }
  for text in [
    """[{"name":"Alpha","cpuUsec":"0"}]""", """[{"name":"alpha","cpuUsec":"01"}]""",
    """[{"name":"alpha","cpuUsec":"18446744073709551616"}]""", """[{"name":"alpha","cpuUsec":"0","memoryPeak":"1"}]""",
    """[{"name":"alpha","cpuUsec":"0","ioReadBytes":"1"}]""", """[{"name":"alpha","cpuUsec":"0","ioReads":null}]""",
    """[{"name":"alpha","unavailable":false}]""", """[{"name":"alpha","unavailable":true,"cpuUsec":"0"}]""",
    """[{"name":"alpha","cpuUsec":null}]""", """[{"name":"alpha","cpuUsec":"0","memoryCurrent":null}]""",
    """[{"name":"alpha","cpuUsec":"0","unavailable":null}]""", """[{"name":"alpha","cpuUsec":"0","memoryPeak":null}]""",
    """[{"name":"alpha","cpuUsec":"0","ioReadBytes":null,"ioWriteBytes":null,"ioReads":null,"ioWrites":null}]""",
    """[{"name":"alpha","cpuUsec":"0"},{"name":"alpha","cpuUsec":"1"}]""",
  ] {
    let raw = json.decode(text)?
    let values = raw.require_exact(List[service_metrics.Service])?
    assert !service_metrics.valid(values, raw.require()?)
  }
}

test invalid_decoded_service_lists_fail_closed {
  for text in [
    """[{"name":"Alpha","cpuUsec":"0"}]""",
    """[{"name":"alpha","cpuUsec":"18446744073709551616"}]""",
    """[{"name":"alpha","cpuUsec":"0","ioReadBytes":"1"}]""",
    """[{"name":"alpha","unavailable":true,"cpuUsec":"0"}]""",
    """[{"name":"alpha","cpuUsec":"0"},{"name":"alpha","cpuUsec":"1"}]""",
  ] {
    let values = json.decode(text)?.require_exact(List[service_metrics.Service])?
    assert service_metrics.compute(values, values) is Err(_)
    assert service_metrics.compute(values, null) is Err(_)
  }
  let source = r"""process.stdout.write(JSON.stringify(Array.from({length:17},(_,i)=>({name:`svc-${i}`,cpuUsec:'0'}))));"""
  let output = run.text node --input-type=module -e $source
  let raw = json.decode(output)?
  let values = raw.require_exact(List[service_metrics.Service])?
  let fields = raw.require(List[Record])?
  assert service_metrics.valid(values[..16], fields[..16])
  assert !service_metrics.valid(values, fields)
  assert service_metrics.compute(values, values) is Err(_)
}
