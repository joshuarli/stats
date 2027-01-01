use energy_metrics

type DeltaCase = {previous: Str, current: Str, expected: Str}
type ValidationCase = {kind: Str, input: Str, expected: Str}

test gpu_and_power_validation_matches_node [process, error] {
  let source = r"""
import {encodeFrame} from './cloudflare/src/ingest/encode.ts'; import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {canonicalJson} from './cloudflare/src/protocol.ts';
const gpu=[{active:'0',total:'18446744073709551615'},{active:'10',total:'2'},{active:'01',total:'2'},{active:'18446744073709551616',total:'2'},{active:'1'}, {active:'1',total:null}];
const power=[{cpuNj:'0'},{gpuNj:'18446744073709551615'},{batteryMwSum:'0',batteryReadings:'1'},{systemMwSum:'2',systemReadings:'3'},{cpuNj:'1',gpuNj:'2',batteryMwSum:'3',batteryReadings:'4',systemMwSum:'5',systemReadings:'6'}, {},{batteryMwSum:'1'},{systemMwSum:'1'},{gpuNj:'01'},{cpuNj:'18446744073709551616'},{gpuNj:null}];
const results=[];for(const [kind,values] of [['gpu',gpu],['power',power]]) for(const value of values){let expected='invalid'; try{const frame=encodeFrame({hostId:'h_0123456789abcdef0123456789abcdef',bootId:'3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f',samples:[{seq:'1',atMs:'2',monoMs:'3',[kind]:value}]});const decoded=decodeFrame(frame);if(decoded.ok){const sample=validateSample(decoded.batch.samples[0]);if(sample.ok) expected=canonicalJson(sample.sample[kind]);}}catch{} results.push({kind,input:JSON.stringify(value),expected});}
process.stdout.write(JSON.stringify(results));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[ValidationCase])?
  for item in cases {
    let raw = json.decode(item.input)?
    let fields = raw.require(Record)?
    let actual = if item.kind == "gpu" {
      match raw.require_exact(energy_metrics.Gpu) {
        Ok(value) => if energy_metrics.valid_gpu(value, fields) { energy_metrics.gpu_json(value)? } else { "invalid" }
        Err(_) => "invalid"
      }
    } else {
      match raw.require_exact(energy_metrics.Power) {
        Ok(value) => if energy_metrics.valid_power(value, fields) { energy_metrics.power_json(value)? } else { "invalid" }
        Err(_) => "invalid"
      }
    }
    assert actual == item.expected
  }
}

test gpu_and_power_deltas_match_node [process, fs, error] {
  let source = r"""
import {computeDelta} from './cloudflare/src/delta.ts';
import {readFileSync} from 'node:fs';
const cases=[];
const add=(a,b)=>{const delta=computeDelta(a,b,1);cases.push({previous:JSON.stringify(a),current:JSON.stringify(b),expected:JSON.stringify({...(delta.gpu===undefined?{}:{gpu:delta.gpu}),...(delta.power===undefined?{}:{power:delta.power})})});};
const both=(n)=>({gpu:{active:n,total:n},power:{cpuNj:n,batteryMwSum:n,batteryReadings:n,gpuNj:n,systemMwSum:n,systemReadings:n}});
add({},both('1')); add(both('1'),{}); add(both('0'),both('0')); add(both('1'),both('2'));
add(both('18446744073709551614'),both('18446744073709551615')); add(both('18446744073709551615'),both('0'));
for(const key of ['active','total']) add(both('1'),{...both('2'),gpu:{...both('2').gpu,[key]:'0'}});
for(const key of ['cpuNj','batteryMwSum','batteryReadings','gpuNj','systemMwSum','systemReadings']) add(both('1'),{...both('2'),power:{...both('2').power,[key]:'0'}});
for(const power of [{cpuNj:'2'},{gpuNj:'2'},{batteryMwSum:'2',batteryReadings:'2'},{systemMwSum:'2',systemReadings:'2'}]) {add(both('1'),{power});add({power},both('3'));}
const rows=JSON.parse(readFileSync('fixtures/v2/sources/gpu-power.json')).samples; for(let i=1;i<rows.length;i++) add(rows[i-1],rows[i]);
process.stdout.write(JSON.stringify(cases));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[DeltaCase])?
  assert cases.len() > 15
  for item in cases {
    let old = json.decode(item.previous)?.require(Sample)?
    let new = json.decode(item.current)?.require(Sample)?
    let gpu = energy_metrics.gpu_delta(old.gpu, new.gpu)?
    let power = energy_metrics.power_delta(old.power, new.power)?
    let gpu_text = if gpu == null { "" } else { f"\"gpu\":{energy_metrics.gpu_json(gpu)?}" }
    let power_text = if power == null { "" } else { f"\"power\":{energy_metrics.power_delta_json(power)?}" }
    let comma = if gpu != null and power != null { "," } else { "" }
    assert f"{{{gpu_text}{comma}{power_text}}}" == item.expected
  }
}

type Sample = {gpu: energy_metrics.Gpu?, power: energy_metrics.Power?}

test malformed_energy_fails_closed [error] {
  let gpu = energy_metrics.Gpu(active: "1", total: "2")
  assert energy_metrics.valid_gpu(gpu, {active: "1", total: "2"})
  assert !energy_metrics.valid_gpu(gpu, {active: "1", total: "2", extra: true})
  assert energy_metrics.gpu_delta(null, gpu)? == null
  assert energy_metrics.gpu_delta(gpu, null)? == null
  let bad_gpu = energy_metrics.Gpu(active: "18446744073709551616", total: "1")
  assert !energy_metrics.valid_gpu(bad_gpu, {active: bad_gpu.active, total: "1"})
  assert energy_metrics.gpu_delta(null, bad_gpu) is Err(_)

  let power = energy_metrics.Power(cpuNj: "0", batteryMwSum: null, batteryReadings: null, gpuNj: null, systemMwSum: null, systemReadings: null)
  assert energy_metrics.valid_power(power, {cpuNj: "0"})
  assert !energy_metrics.valid_power(power, {cpuNj: "0", gpuNj: null})
  assert !energy_metrics.valid_power(power, {cpuNj: "0", extra: "0"})
  assert energy_metrics.power_delta(null, power)? == null
  assert energy_metrics.power_delta(power, null)? == null
  let broken = energy_metrics.Power(cpuNj: null, batteryMwSum: "1", batteryReadings: null, gpuNj: null, systemMwSum: null, systemReadings: null)
  assert !energy_metrics.valid_power(broken, {batteryMwSum: "1"})
  assert energy_metrics.power_delta(null, broken) is Err(_)
  assert energy_metrics.power_json(broken) is Err(_)
  let empty = energy_metrics.Power(cpuNj: null, batteryMwSum: null, batteryReadings: null, gpuNj: null, systemMwSum: null, systemReadings: null)
  assert !energy_metrics.valid_power(empty, {})
}
