use disk_metrics

type Case = {before: List[disk_metrics.Disk]?, after: List[disk_metrics.Disk]?, expected: Str}

const NODE = r"""import {computeDelta} from './cloudflare/src/delta.ts'; import {readFileSync,readdirSync} from 'node:fs'; const d=(id='8:0',name='sda',reads='10')=>({id,name,reads,readSectors:'100',writes:'20',writeSectors:'200',ioMs:'30',readMs:'40',writeMs:'50',weightedIoMs:'60',inFlight:'2'}); const cases=[]; const add=(before,after)=>cases.push({before:before??null,after:after??null,expected:JSON.stringify(computeDelta(before===null?{}:{disks:before},after===null?{}:{disks:after},10).disks)}); const a=d(), b=d('8:0','renamed','11'); b.readSectors='102'; b.writes='23'; b.writeSectors='204'; b.ioMs='35'; b.readMs='46'; b.writeMs='57'; b.weightedIoMs='68'; b.inFlight='99'; add([a],[b]); add(null,[b]); add([a],null); add([a],[d('8:1')]); add([a],[d('8:0','sda','9')]); for(const k of ['reads','readSectors','writes','writeSectors','ioMs','readMs','writeMs','weightedIoMs']) { const reset={...b,[k]:'0'}; add([a],[reset]); const x={...a,[k]:'0'},y={...b,[k]:'18446744073709551615'}; add([x],[y]); if(!['reads','readSectors','writes','writeSectors'].includes(k)) {let old={...a}; delete old[k]; add([old],[b]); let cur={...b}; delete cur[k]; add([a],[cur]);} } const z=d('8:1','sdb'); add([a,z],[{...z,reads:'12'},b]); for(const n of readdirSync('fixtures/v2/sources').filter(x=>x.endsWith('.json'))) {const ss=JSON.parse(readFileSync(`fixtures/v2/sources/${n}`)).samples??[]; for(let i=1;i<ss.length;i++) add(ss[i-1].disks??null,ss[i].disks??null);} process.stdout.write(JSON.stringify(cases));"""

test disk_deltas_match_node_and_real_fixtures {
  let raw = run.text node --input-type=module -e $NODE
  let cases = json.decode(raw)?.require(List[Case])?
  assert cases.len() > 50
  for item in cases { assert disk_metrics.delta(item.before, item.after)? == item.expected }
}

test validated_disks_refuse_invalid_data {
  let raw = json.decode("""[{"id":"8:0","name":"sda","reads":"0","readSectors":"18446744073709551615","writes":"1","writeSectors":"2","inFlight":"3"}]""")?
  let disks = raw.require_exact(List[disk_metrics.Disk])?
  let fields = raw.require(List[Record])?
  assert disk_metrics.valid(disks, fields)
  for input in [
    """[{"id":"8:0","name":"sda","reads":"18446744073709551616","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:0","name":"sda","reads":"01","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:0","name":"sda","reads":"-1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"08:0","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"4096:0","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:1048576","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:0","name":"bad/name","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:0","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"},{"id":"8:0","name":"sdb","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
  ] {
    let value = json.decode(input)?
    let invalid = value.require_exact(List[disk_metrics.Disk])?
    assert !disk_metrics.valid(invalid, value.require()?)
    assert disk_metrics.delta(invalid, invalid) is Err(_)
  }
}

test disk_optional_nulls_are_not_absence {
  let source = r"""const d={id:'8:0',name:'sda',reads:'1',readSectors:'2',writes:'3',writeSectors:'4'}; process.stdout.write(JSON.stringify(['ioMs','readMs','writeMs','weightedIoMs','inFlight'].map(k=>[{...d,[k]:null}])));"""
  let raw = run.text node --input-type=module -e $source
  for item in json.decode(raw)?.require(List[Any])? {
    assert !disk_metrics.valid(item.require_exact()?, item.require()?)
  }
}

test disk_limit_and_boundary_id {
  let source = r"""const disks=Array.from({length:17},(_,i)=>({id:`4095:${1048559+i}`,name:'d',reads:'0',readSectors:'0',writes:'0',writeSectors:'0'})); process.stdout.write(JSON.stringify(disks));"""
  let text = run.text node --input-type=module -e $source
  let raw = json.decode(text)?
  let disks = raw.require_exact(List[disk_metrics.Disk])?
  let fields = raw.require(List[Record])?
  assert disk_metrics.valid(disks[..16], fields[..16])
  assert !disk_metrics.valid(disks, fields)
  assert disk_metrics.delta(disks, disks) is Err(_)
  assert disk_metrics.canonical(disks) is Err(_)
}

type CanonicalCase = {values: List[disk_metrics.Disk], expected: Str}

test disk_canonical_matches_node_all_shapes_and_u64 {
  let source = r"""import {canonicalJson} from './cloudflare/src/protocol.ts'; const keys=['ioMs','readMs','writeMs','weightedIoMs','inFlight']; const out=[]; for(let mask=0;mask<32;mask++){const disk={id:'4095:1048575',name:'nvme0n1',reads:'18446744073709551615',readSectors:'0',writes:'18446744073709551614',writeSectors:'1'}; for(let i=0;i<keys.length;i++) if(mask&(1<<i)) disk[keys[i]]='18446744073709551615'; const values=[disk,{id:'8:0',name:'sda',reads:'1',readSectors:'2',writes:'3',writeSectors:'4'}]; out.push({values,expected:canonicalJson(values)}); } out.push({values:[],expected:'[]'}); process.stdout.write(JSON.stringify(out));"""
  let raw = run.text node --input-type=module -e $source
  let cases = json.decode(raw)?.require(List[CanonicalCase])?
  assert cases.len() == 33
  for item in cases { assert disk_metrics.canonical(item.values)? == item.expected }
}

test disk_canonical_rejects_invalid_values {
  let raw = json.decode("""[{"id":"8:0","name":"sda","reads":"18446744073709551616","readSectors":"1","writes":"1","writeSectors":"1"}]""")?
  assert disk_metrics.canonical(raw.require_exact()?) is Err(_)
}
