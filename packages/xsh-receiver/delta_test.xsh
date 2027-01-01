use delta

type ReferenceCase = {previous: Str, current: Str, previous_mono_ms: Int, current_mono_ms: Int, expected: Str}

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
