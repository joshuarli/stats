use frame_error
use group_mask
use varint

type Case = {present: varint.U64, unavailable: varint.U64, present_decimal: Str, unavailable_decimal: Str, bytes: List[Int], expected: Str?, message: Str?}

# Construct synthetic STB2 frames with the Node encoder, then ask its actual
# decoder and sample normalizer for their outcomes. Invalid mask pairs replace
# only the two mask varints so rejection is tested before group parsing.
const NODE = r"""
import {encodeFrame} from './cloudflare/src/ingest/encode.ts';
import {decodeFrame, GROUP} from './cloudflare/src/ingest/frame.ts';
import {validateSample} from './cloudflare/src/ingest/sample.ts';
import {UNAVAILABLE_GROUPS} from './cloudflare/src/protocol.ts';
const names = ['cpu','load','mem','uptimeMs','cpuCount','disks','nets','psi','filesystems','block','gpu','power','services'];
const values = [
  {user:'1',system:'2',idle:'3',total:'6'}, {one:'0.000',five:'0.000',fifteen:'0.000'},
  {total:'1',available:'1',swapTotal:'0',swapFree:'0'}, '1', 1, [], [],
  {cpu:{some10:'0.00',some60:'0.00',some300:'0.00',total:'0'}}, [],
  {buckets:Array(16).fill('0'),count:'0',totalUs:'0',minUs:'0',maxUs:'0'},
  {active:'0',total:'1'}, {gpuNj:'1'}, []
];
const bits = UNAVAILABLE_GROUPS.map(n => GROUP[n]);
const base = {hostId:'h_0123456789abcdef0123456789abcdef',bootId:'3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f'};
const vi = n => { const a=[]; do { let b=Number(n&127n); n>>=7n; a.push(b|(n?128:0)); } while(n); return a; };
const limbs = n => ({hi:Number(n>>32n),lo:Number(n&0xffffffffn)});
const cases=[];
function add(p,u,frame) {
  const r=decodeFrame(frame);
  let expected=null, message=null;
  if (r.ok) {
    const s=validateSample(r.batch.samples[0]);
    if (!s.ok && s.message !== 'sample has no metric group') throw Error('invalid synthetic sample: '+s.message);
    // A frame without a metric is structurally valid, but sample validation
    // rejects it. Check its decoded mask directly rather than claiming normalization.
    expected=JSON.stringify(s.ok ? (s.sample.unavailable ?? []) : UNAVAILABLE_GROUPS.filter((_,i)=>r.batch.samples[0].unavailable & bits[i]));
  } else {
    if (r.code !== 'invalid_frame') throw Error('unexpected rejection: '+r.code);
    message=r.message;
  }
  cases.push({present:limbs(p),unavailable:limbs(u),present_decimal:String(p),unavailable_decimal:String(u),bytes:[...vi(p),...vi(u)],expected,message});
}
// Every subset of unavailable names, with all other groups present.
for (let subset=0; subset<(1<<bits.length); subset++) {
  const u=bits.reduce((v,b,i)=>v|((subset & (1<<i)) ? b : 0),0);
  const p=8191 & ~u;
  const sample={seq:'1',atMs:'2',monoMs:'3',unavailable:UNAVAILABLE_GROUPS.filter((_,i)=>subset & (1<<i))};
  names.forEach((n,i)=>{if(p & (1<<i)) sample[n]=values[i]});
  const frame=encodeFrame({...base,samples:[sample]});
  const pb=vi(BigInt(p)), ub=vi(BigInt(u));
  if (JSON.stringify([...frame.slice(42,42+pb.length+ub.length)]) !== JSON.stringify([...pb,...ub])) throw Error('encoder mask bytes differ');
  add(BigInt(p),BigInt(u),frame);
}
// Exercise absent groups as distinct from both present and unavailable.
for (let subset=0; subset<256; subset++) {
  const u=bits.reduce((v,b,i)=>v|((subset & (1<<(i%8))) ? b : 0),0);
  for (const p of [0,16,512, (8191 & ~u) & 0x1555]) {
    const sample={seq:'1',atMs:'2',monoMs:'3',unavailable:UNAVAILABLE_GROUPS.filter((_,i)=>u & bits[i])};
    names.forEach((n,i)=>{if(p & (1<<i)) sample[n]=values[i]});
    const frame=encodeFrame({...base,samples:[sample]});
    const pb=vi(BigInt(p)), ub=vi(BigInt(u));
    if (JSON.stringify([...frame.slice(42,42+pb.length+ub.length)]) !== JSON.stringify([...pb,...ub])) throw Error('encoder mask bytes differ');
    add(BigInt(p),BigInt(u),frame);
  }
}
const header=encodeFrame({...base,samples:[{seq:'1',atMs:'2',monoMs:'3',cpu:values[0]}]}).slice(0,39);
const invalid=[];
for (let i=0;i<64;i++) {
  invalid.push([1n<<BigInt(i),0n],[0n,1n<<BigInt(i)]);
  if (i<13) invalid.push([1n<<BigInt(i),1n<<BigInt(i)]);
}
invalid.push([8192n,8192n],[(1n<<64n)-1n,(1n<<64n)-1n],[1n,8192n],[8192n,1n]);
for (const [p,u] of invalid) {
  if (p<8192n && u<8192n && !(u & 528n) && !(p & u)) continue;
  add(p,u,Uint8Array.from([...header,1,2,3,...vi(p),...vi(u)]));
}
process.stdout.write(JSON.stringify(cases));
"""

test masks_match_node [process, error] {
  let output = run.text --timeout=30s node --input-type=module -e $NODE
  let cases = json.decode(output)?.require_exact(List[Case])?
  assert cases.len() == 3193
  for item in cases {
    let data = bytes.from_ints(item.bytes)?
    let present = varint.read(data, 0)?
    let unavailable = varint.read(data, present.offset)?
    assert unavailable.offset == data.len()
    assert present.value == item.present
    assert unavailable.value == item.unavailable
    assert varint.decimal(present.value) == item.present_decimal
    assert varint.decimal(unavailable.value) == item.unavailable_decimal
    assert varint.add(present.value, varint.U64(hi: 0, lo: 0))? == present.value
    match group_mask.decode(present.value, unavailable.value) {
      Ok(values) => {
        assert item.message == null
        assert item.expected != null
        assert json.encode(values)? == item.expected
        assert group_mask.valid(values) == !values.is_empty()
        assert json.decode(item.expected)?.require_exact(List[group_mask.Group])? == values
      }
      Err(frame_error.FrameError.InvalidFrame {message}) => {
        assert item.expected == null
        assert message == item.message
      }
      Err(_) => fail "wrong error family"
    }
  }
}

test storage_canonical_order_and_exact_json [error] {
  let all: List[group_mask.Group] = [.Cpu, .Load, .Mem, .Uptime, .Disks, .Nets, .Psi, .Filesystems, .Gpu, .Power, .Services]
  let encoded = """["cpu","load","mem","uptime","disks","nets","psi","filesystems","gpu","power","services"]"""
  assert json.encode(all)? == encoded
  assert json.decode(encoded)?.require_exact(List[group_mask.Group])? == all
  assert group_mask.valid(all)
  assert !group_mask.valid([])
  assert !group_mask.valid([@all, .Cpu])
  let names = ["\"cpu\"", "\"load\"", "\"mem\"", "\"uptime\"", "\"disks\"", "\"nets\"", "\"psi\"", "\"filesystems\"", "\"gpu\"", "\"power\"", "\"services\""]
  for i in range(all.len()) {
    assert group_mask.valid([all[i]])
    assert json.encode(all[i])? == names[i]
    assert json.decode(names[i])?.require_exact(group_mask.Group)? == all[i]
    assert !group_mask.valid([all[i], all[i]])
    for j in range(i) { assert !group_mask.valid([all[i], all[j]]) }
  }
  for bad in ["\"CPU\"", "\"cpuCount\"", "\"block\"", "\"unknown\"", "null", "1", "{}"] {
    assert json.decode(bad)?.require_exact(group_mask.Group) is Err(_)
  }
}

test malformed_limbs_reject_as_reserved [error] {
  let zero = varint.U64(hi: 0, lo: 0)
  for invalid in [varint.U64(hi: -1, lo: 0), varint.U64(hi: 0, lo: -1), varint.U64(hi: 0, lo: 4294967296), varint.U64(hi: 4294967296, lo: 0)] {
    assert group_mask.decode(invalid, zero) is Err(frame_error.FrameError.InvalidFrame {..})
    assert group_mask.decode(zero, invalid) is Err(frame_error.FrameError.InvalidFrame {..})
  }
  assert group_mask.decode(zero, zero)? == []
}
