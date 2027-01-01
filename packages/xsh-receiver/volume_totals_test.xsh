use volume_totals

type Step = {disk: Bool, first: Str?, second: Str?}
type Case = {steps: List[Step], expected: Str}

test volume_totals_match_node_bigint_and_omissions {
  let source = r"""
import {VolumeSum} from './cloudflare/src/host-volume.ts';
const inputs=[[],[{disk:true,first:'0',second:null}],
 [{disk:true,first:'18446744073709551615',second:'9007199254740993'},{disk:true,first:'18446744073709551615',second:'1'},{disk:false,first:'184467440737095516159999999999',second:'0'}],
 [{disk:false,first:null,second:'0'},{disk:true,first:null,second:'1'},{disk:false,first:'7',second:null}]];
const cases=inputs.map(steps=>{const totals=new VolumeSum();for(const s of steps){const fields={...(s.first===null?{}:{[s.disk?'readSectors':'rxBytes']:s.first}),...(s.second===null?{}:{[s.disk?'writeSectors':'txBytes']:s.second})}; if(s.disk)totals.disk(fields);else totals.net(fields);}return {steps,expected:JSON.stringify(totals.bytes())};});
process.stdout.write(JSON.stringify(cases));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  for item in cases {
    var sum = volume_totals.empty()
    for step in item.steps {
      sum = if step.disk { volume_totals.disk(sum, step.first, step.second)? } else { volume_totals.network(sum, step.first, step.second)? }
    }
    assert volume_totals.serialize(volume_totals.finish(sum)?)? == item.expected
  }
  assert volume_totals.disk(volume_totals.empty(), "-1", null) is Err(_)
  assert volume_totals.network(volume_totals.empty(), "01", null) is Err(_)
}
