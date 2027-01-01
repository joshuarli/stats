use delta
use fixture
use storage
use wire

type ReferenceCase = {previous: Str, current: Str, previous_mono_ms: Int, current_mono_ms: Int, expected: Str}

test all_interval_groups_match_node_for_golden_sources_and_shapes {
  let source = r"""
import { readdirSync, readFileSync } from 'node:fs';
import { computeDelta } from './cloudflare/src/delta.ts';
const cases=[];
const add=(previous,current,previous_mono_ms=10,current_mono_ms=20)=>cases.push({previous:JSON.stringify(previous),current:JSON.stringify(current),previous_mono_ms,current_mono_ms,expected:JSON.stringify(computeDelta(previous,current,current_mono_ms-previous_mono_ms))});
const names=readdirSync('fixtures/v2/sources').filter(name=>name.endsWith('.json'));
if(names.length===0) throw new Error('no fixture sources');
for(const name of names) {
  const samples=JSON.parse(readFileSync(`fixtures/v2/sources/${name}`)).samples??[];
  if(samples.length===0) throw new Error(`empty fixture ${name}`);
  for(const sample of samples) add(sample,sample,0,1);
  for(let i=1;i<samples.length;i++) for(const [a,b] of [[samples[i-1],samples[i]],[samples[i],samples[i-1]]]) add(a,b,Number(a.monoMs),Number(b.monoMs));
}
const groups=[['cpuNj'],['batteryMwSum','batteryReadings'],['gpuNj'],['systemMwSum','systemReadings']];
const power=(mask,n)=>Object.fromEntries(groups.flatMap((g,i)=>mask&(1<<i)?g.map(k=>[k,String(n)]):[]));
const cpu={user:'1',system:'2',idle:'3',total:'6'};
const mem={total:'10',available:'4',swapTotal:'3',swapFree:'1',swapIn:'4',swapOut:'6'};
const gpu={active:'10',total:'20'};
const services=[{name:'beta',cpuUsec:'10'},{name:'alpha',cpuUsec:'20',ioReadBytes:'1',ioWriteBytes:'2',ioReads:'3',ioWrites:'4'}];
for(let a=1;a<16;a++) for(let b=1;b<16;b++) add({cpu,mem,gpu,power:power(a,10),services},{cpu:{user:'2',system:'3',idle:'4',total:'9'},mem:{...mem,swapIn:'5',swapOut:'8'},gpu:{active:'12',total:'23'},power:power(b,12),services:[{...services[1],cpuUsec:'21',ioReadBytes:'2',ioWriteBytes:'4'}, {...services[0],cpuUsec:'13'}]});
for(const group of groups) for(const key of group) { const before=power(15,10), after=power(15,12); after[key]='0'; add({gpu,power:before,services},{gpu:{active:'12',total:'23'},power:after,services}); }
for(const key of ['gpu','power','services']) { const a={gpu,power:power(15,10),services}, b={gpu:{active:'12',total:'23'},power:power(15,12),services}; const absentA={...a}, absentB={...b}; delete absentA[key]; delete absentB[key]; add(absentA,b); add(a,absentB); }
add({gpu,power:power(15,10),services},{gpu:{active:'0',total:'23'},power:power(15,12),services:[{name:'beta',unavailable:true},services[1]]});
add({gpu,power:power(15,10),services},{gpu:{active:'12',total:'0'},power:power(15,12),services:[{name:'beta',unavailable:true},{name:'alpha',unavailable:true}]});
add({services},{services:[{...services[0],cpuUsec:'0'},{...services[1],cpuUsec:'21',ioReadBytes:'0'}]});
add({gpu,power:power(15,10),services},{gpu:{active:'12',total:'23'},power:power(15,12),services},20,20);
add({gpu:{active:'0',total:'0'},power:{cpuNj:'0'},services:[{name:'alpha',cpuUsec:'0'}]},{gpu:{active:'18446744073709551615',total:'18446744073709551615'},power:{cpuNj:'18446744073709551615'},services:[{name:'alpha',cpuUsec:'18446744073709551615'}]});
process.stdout.write(JSON.stringify(cases));
"""
  let file = module.path()
  assert file != null
  let root = file.parent().parent().parent()
  let output = cd (root) { run.text node --input-type=module -e $source }?
  let cases = json.decode(output)?.require(List[ReferenceCase])?
  assert cases.len() > 225
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}

test invalid_interval_groups_fail_closed {
  assert delta.compute("""{"gpu":{"active":"01","total":"1"}}""", "{}", 1, 2) is Err(_)
  assert delta.compute("{}", """{"power":{"cpuNj":"18446744073709551616"}}""", 1, 2) is Err(_)
  assert delta.compute("""{"services":[{"name":"alpha","cpuUsec":"0","ioReadBytes":"1"}]}""", "{}", 1, 2) is Err(_)
}

pure memory_sample(seq: Int, mono: Int, swap_in: Int, swap_out: Int) -> wire.Sample {
  let at = fixture.NOW - 1000 + mono
  let payload = f"""{{"atMs":"{at}","mem":{{"available":"10","swapFree":"4","swapIn":"{swap_in}","swapOut":"{swap_out}","swapTotal":"8","total":"20"}},"monoMs":"{mono}","seq":"{seq}"}}"""
  wire.Sample(seq: f"{seq}", at_ms: at, mono_ms: mono, payload:)
}

test memory_deltas_do_not_cross_boots {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let first = memory_sample(1, 10, 9, 19)
    let next = memory_sample(2, 20, 11, 22)
    let rebooted = memory_sample(1, 5, 50, 60)
    let prior_boot = wire.Batch(host_id: fixture.HOST, boot_id: "old", host_system: null, samples: [wire.Entry(first.seq, first), wire.Entry(next.seq, next)])
    let new_boot = wire.Batch(host_id: fixture.HOST, boot_id: "new", host_system: null, samples: [wire.Entry(rebooted.seq, rebooted)])
    assert storage.ingest(database, fixture.TOKEN, prior_boot, fixture.NOW)?.accepted == 2
    assert storage.ingest(database, fixture.TOKEN, new_boot, fixture.NOW)?.accepted == 1
    let rows = storage.history(database, fixture.HOST)?
    let old_rows = [row for row in rows if row.boot_id == "old" and row.seq == "2"]
    let new_rows = [row for row in rows if row.boot_id == "new"]
    assert old_rows.len() == 1 and new_rows.len() == 1
    assert old_rows[0].delta == """{"intervalMs":10,"swap":{"swapIn":"2","swapOut":"3"},"disks":{},"nets":{}}"""
    assert new_rows[0].delta == """{"intervalMs":0,"disks":{},"nets":{}}"""
  }
}

test swap_and_cpu_deltas_match_node_independently {
  let source = r"""
import { computeDelta } from './cloudflare/src/delta.ts';
import { readdirSync, readFileSync } from 'node:fs';
const cases = [];
const add = (previous, current, previous_mono_ms = 10, current_mono_ms = 20) => {
  cases.push({previous:JSON.stringify(previous),current:JSON.stringify(current),previous_mono_ms,current_mono_ms,expected:JSON.stringify(computeDelta(previous,current,current_mono_ms - previous_mono_ms))});
};
const cpu = {user:'1',system:'2',idle:'3',total:'6'};
const mem = {total:'20',available:'10',swapTotal:'8',swapFree:'4',swapIn:'9',swapOut:'19'};
const both = {cpu,mem};
add(both, {cpu:{user:'2',system:'3',idle:'4',total:'9'},mem:{...mem,swapIn:'10',swapOut:'21'}});
add(both, {cpu:{...cpu,user:'0'},mem:{...mem,swapIn:'10',swapOut:'21'}});
add(both, {cpu:{...cpu,user:'2'},mem:{...mem,swapIn:'8',swapOut:'21'}});
add(both, both, 20, 20);
add(both, both, 20, 10);
for (const key of ['swapIn','swapOut']) {
  const absent = {...mem}; delete absent[key];
  add({mem:absent}, {mem}); add({mem}, {mem:absent});
  add({mem:{...mem,[key]:'0'}}, {mem:{...mem,[key]:'18446744073709551615'}});
  add({mem:{...mem,[key]:'18446744073709551614'}}, {mem:{...mem,[key]:'18446744073709551615'}});
  add({mem}, {mem:{...mem,[key]:'0'}});
}
add({}, {mem}); add({mem}, {}); add({cpu}, {mem}); add({mem}, {cpu});
for (const name of readdirSync('fixtures/v2/sources').filter(name => name.endsWith('.json'))) {
  const samples = JSON.parse(readFileSync(`fixtures/v2/sources/${name}`)).samples ?? [];
  for (let i = 1; i < samples.length; i++) {
    const project = sample => ({...(sample.cpu === undefined ? {} : {cpu:sample.cpu}),...(sample.mem === undefined ? {} : {mem:sample.mem})});
    add(project(samples[i-1]),project(samples[i]),Number(samples[i-1].monoMs),Number(samples[i].monoMs));
  }
}
process.stdout.write(JSON.stringify(cases));
"""
  let file = module.path()
  assert file != null
  let root = file.parent().parent().parent()
  let output = cd (root) { run.text node --input-type=module -e $source }?
  let cases = json.decode(output)?.require(List[ReferenceCase])?
  assert cases.len() > 20
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}

test corpus_matches_node_compute_delta {
  let source = r"""
import { readdirSync, readFileSync } from 'node:fs';
import { computeDelta } from './cloudflare/src/delta.ts';
const cases = [];
for (const name of readdirSync('fixtures/v2/sources').filter(name => name.endsWith('.json'))) {
  const data = JSON.parse(readFileSync(`fixtures/v2/sources/${name}`, 'utf8'));
  const samples = data.samples ?? [];
  for (let i = 1; i < samples.length; i++) {
    for (const [a, b] of [[samples[i - 1], samples[i]], [samples[i], samples[i - 1]]]) {
      const previous = a.cpu === undefined ? {} : { cpu: a.cpu };
      const current = b.cpu === undefined ? {} : { cpu: b.cpu };
      const previous_mono_ms = Number(a.monoMs);
      const current_mono_ms = Number(b.monoMs);
      cases.push({ previous: JSON.stringify(previous), current: JSON.stringify(current), previous_mono_ms, current_mono_ms, expected: JSON.stringify(computeDelta(previous, current, current_mono_ms - previous_mono_ms)) });
    }
  }
}
process.stdout.write(JSON.stringify(cases));
"""
  let file = module.path()
  assert file != null
  let root = file.parent().parent().parent()
  let output = cd (root) { run.text node --input-type=module -e $source }?
  let cases = json.decode(output)?.require(List[ReferenceCase])?
  assert ! cases.is_empty()
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}

test synthetic_boundaries_match_node_compute_delta {
  let source = r"""
import { computeDelta } from './cloudflare/src/delta.ts';
const cases = [];
const base = { user: '100', system: '200', idle: '300', total: '600', iowait: '20', steal: '10' };
const add = (before, after, previous_mono_ms, current_mono_ms) => {
  const previous = before === null ? {} : { cpu: before };
  const current = after === null ? {} : { cpu: after };
  cases.push({ previous: JSON.stringify(previous), current: JSON.stringify(current), previous_mono_ms, current_mono_ms, expected: JSON.stringify(computeDelta(previous, current, current_mono_ms - previous_mono_ms)) });
};
for (const [a, b] of [[0, 0], [1, 0], [0, 1], [0, Number.MAX_SAFE_INTEGER], [Number.MAX_SAFE_INTEGER - 1, Number.MAX_SAFE_INTEGER]]) add(base, base, a, b);
for (const field of Object.keys(base)) {
  add(base, { ...base, [field]: (BigInt(base[field]) - 1n).toString() }, 10, 20);
  add({ ...base, [field]: '0' }, { ...base, [field]: '18446744073709551615' }, 10, 20);
  add({ ...base, [field]: '18446744073709551614' }, { ...base, [field]: '18446744073709551615' }, 10, 20);
}
for (const field of ['iowait', 'steal']) {
  const without = { ...base };
  delete without[field];
  add(base, without, 10, 20);
  add(without, base, 10, 20);
  add(without, without, 10, 20);
}
add(null, base, 10, 20);
add(base, null, 10, 20);
process.stdout.write(JSON.stringify(cases));
"""
  let file = module.path()
  assert file != null
  let root = file.parent().parent().parent()
  let output = cd (root) { run.text node --input-type=module -e $source }?
  let cases = json.decode(output)?.require(List[ReferenceCase])?
  assert cases.len() == 31
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}

test cpu_delta_preserves_u64_and_optional_fields {
  let before = """{"cpu":{"user":"9223372036854775808","system":"10","idle":"99","total":"18446744073709551600","iowait":"2"}}"""
  let after = """{"cpu":{"user":"18446744073709551615","system":"11","idle":"100","total":"18446744073709551615","iowait":"7","steal":"8"}}"""
  assert delta.compute(before, after, 100, 250)? == """{"intervalMs":150,"cpu":{"user":"9223372036854775807","system":"1","idle":"1","total":"15","iowait":"5"},"disks":{},"nets":{}}"""
}

test clock_and_counter_regressions_are_gaps {
  let before = """{"cpu":{"user":"10","system":"20","idle":"30","total":"60","steal":"7"}}"""
  let after = """{"cpu":{"user":"11","system":"21","idle":"31","total":"63","steal":"6"}}"""
  assert delta.compute(before, after, 100, 100)? == """{"intervalMs":0,"disks":{},"nets":{}}"""
  assert delta.compute(before, after, 100, 99)? == """{"intervalMs":0,"disks":{},"nets":{}}"""
  assert delta.compute(before, after, 100, 101)? == """{"intervalMs":1,"disks":{},"nets":{}}"""
}

test missing_cpu_is_a_gap {
  let cpu = """{"cpu":{"user":"1","system":"2","idle":"3","total":"6"}}"""
  assert delta.compute("{}", cpu, 1, 2)? == """{"intervalMs":1,"disks":{},"nets":{}}"""
}

test uptime_samples_match_node_delta_and_keep_cpu_gaps {
  let source = r"""
import { computeDelta } from './cloudflare/src/delta.ts';
import { validateSample } from './cloudflare/src/ingest/sample.ts';
const cpu = { user: 10n, system: 20n, idle: 30n, total: 60n };
const base = { seq: 1n, atMs: 1000n, monoMs: 100n, unavailable: 0 };
const values = [
  { ...base, cpu, uptimeMs: 18446744073709551615n },
  { ...base, seq: 2n, monoMs: 200n, uptimeMs: 0n },
  { ...base, seq: 3n, monoMs: 300n, cpu, uptimeMs: 1n },
  { ...base, seq: 4n, monoMs: 400n, cpu, uptimeMs: 2n }
].map(value => {
  const result = validateSample(value);
  if (!result.ok) throw new Error(result.message);
  return result.sample;
});
const cases = values.slice(1).map((current, i) => ({ previous: JSON.stringify(values[i]), current: JSON.stringify(current), previous_mono_ms: Number(values[i].monoMs), current_mono_ms: Number(current.monoMs), expected: JSON.stringify(computeDelta(values[i], current, 100)) }));
if (values[0].uptimeMs !== '18446744073709551615') throw new Error('uptime lost precision');
process.stdout.write(JSON.stringify(cases));
"""
  let file = module.path()
  assert file != null
  let root = file.parent().parent().parent()
  let output = cd (root) { run.text node --input-type=module -e $source }?
  let cases = json.decode(output)?.require(List[ReferenceCase])?
  assert cases.len() == 3
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}
