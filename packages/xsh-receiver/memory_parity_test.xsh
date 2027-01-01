##! Synthetic memory ingress over the real Node and XSH HTTP adapters.
use fixture
use receiver
use storage

const GATEWAY = "synthetic-gateway"
const MEDIA = "application/vnd.stats.ingest.v2"

type Frames = {valid: List[Int], bad_flags: List[Int], bad_pressure: List[Int], missing_base: List[Int], truncated: List[Int], bad_counter: List[Int], overflow: List[Int], no_swap: List[Int]}
type Reply = {status: Int, media: Str, body: Str}

# Use the production encoder, and locate the second memory head independently of
# the expected payload. The first two records must actually use swap deltas;
# the third omits memory, and the fourth must start a new absolute swap base.
proc frames() -> Result[Frames, Error] {
  let source = r"""
import assert from 'node:assert/strict';
import {encodeFrame} from './cloudflare/src/ingest/encode.ts';
const hostId = 'h_0123456789abcdef0123456789abcdef';
const bootId = '3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f';
const mem = (available, swapFree, swapIn, swapOut, pressure) => ({total:'1000', available, swapTotal:'400', swapFree, swapIn, swapOut, pressure});
const samples = [
  {seq:'1', atMs:'1793510400000', monoMs:'1000', mem:mem('600','300','100','200','warn')},
  {seq:'2', atMs:'1793510415000', monoMs:'16000', mem:mem('500','250','160','230','critical')},
  {seq:'3', atMs:'1793510430000', monoMs:'31000', uptimeMs:'31000'},
  {seq:'4', atMs:'1793510445000', monoMs:'46000', mem:mem('700','350','500','600','normal')},
];
const frame = Buffer.from(encodeFrame({hostId, bootId, samples}));
const firstEnd = encodeFrame({hostId, bootId, samples:samples.slice(0,1)}).length;
function varintEnd(pos) { while (frame[pos++] & 128) {} return pos; }
function head(pos) { for (let i=0;i<5;i++) pos=varintEnd(pos); return pos; }
const first = head(39), second = head(firstEnd);
assert.equal(frame[first], 3); assert.equal(frame[second], 7);
let pressure = second + 1;
for (let i=0;i<6;i++) pressure=varintEnd(pressure);
assert.equal(frame[pressure], 2);
const thirdEnd = encodeFrame({hostId, bootId, samples:samples.slice(0,3)}).length;
assert.equal(frame[head(thirdEnd)], 3);
function changed(offset, value) { const copy=Buffer.from(frame); copy[offset]=value; return [...copy]; }
let swap = second + 1;
for (let i=0;i<4;i++) swap=varintEnd(swap);
const replace = (start, bytes) => [...frame.subarray(0,start), ...bytes, ...frame.subarray(varintEnd(start))];
process.stdout.write(JSON.stringify({
  valid:[...frame], bad_flags:changed(second,8), bad_pressure:changed(pressure,3),
  missing_base:changed(first,7), truncated:[...frame.subarray(0,pressure)],
  bad_counter:replace(second+1,[128,0]), overflow:replace(swap,[...Array(9).fill(255),1]),
  no_swap:changed(second,4)
}));
"""
  let output = run.text --timeout=10s node --input-type=module -e $source
  json.decode(output)?.require()?
}

# This runs the incumbent Node HTTP adapter on an ephemeral loopback port,
# backed by the existing Node-migrated fixture database and frozen clock.
proc reference(database: Path, operation: Str, frame: Bytes) -> Result[Reply, Error] {
  let source = r"""
import {DatabaseSync} from 'node:sqlite';
import {InstallationCore} from './cloudflare/src/core/installation/installation.ts';
import {nodeSqlScopes} from './cloudflare/src/node/sql.ts';
import {createStatsServer} from './cloudflare/src/node/server.ts';
const [file, operation, hex] = process.argv.slice(1);
const db = new DatabaseSync(file);
const core = new InstallationCore({sql:nodeSqlScopes(db), clock:{now:()=>1793510460000}, scheduler:{pending:async()=>null, at:async()=>{}}, operations:{invocation:()=>{},operation:()=>{}}, probesServices:false}, {projects:()=>'[]',deploymentsEnabled:()=>false});
const server = createStatsServer({installation:request=>core.fetch(request), assets:async()=>new Response(null,{status:404}), transport:'tcp', auth:{kind:'gateway',secret:'synthetic-gateway'}});
await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
try {
  const origin = `http://127.0.0.1:${server.address().port}`;
  const history = operation === 'history';
  const path = history ? '/api/v1/hosts/h_0123456789abcdef0123456789abcdef/history?range=1h&kind=summary' : '/ingest/v2/batches';
  const headers = history ? {'Stats-Gateway-Secret':'synthetic-gateway','Stats-Tailnet-Identity':'user:synthetic','accept-encoding':'identity'} : {'authorization':`Bearer nft_${(operation === 'wrong' ? 'b' : 'a').repeat(43)}`, 'content-type':'application/vnd.stats.ingest.v2'};
  const response = await fetch(origin+path, history ? {headers} : {method:'POST',headers,body:Buffer.from(hex,'hex')});
  process.stdout.write(JSON.stringify({status:response.status,media:response.headers.get('content-type') ?? '',body:Buffer.from(await response.arrayBuffer()).toString('hex')}));
} finally { server.closeAllConnections(); await new Promise(resolve=>server.close(resolve)); db.close(); }
"""
  let hex = frame.hex()
  let output = run.text --timeout=10s node --input-type=module -e $source $database $operation $hex
  json.decode(output)?.require()?
}

proc native(database: Path, operation: Str, frame: Bytes) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  let request = if operation == "history" {
    bytes.from_text(f"GET /api/v1/hosts/{fixture.HOST}/history?range=1h&kind=summary HTTP/1.1\r\nHost: localhost\r\nStats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\nAccept-Encoding: identity\r\n\r\n")
  } else {
    let token = if operation == "wrong" { "nft_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" } else { fixture.TOKEN }
    let length = frame.len()
    let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: {MEDIA}\r\nContent-Length: {length}\r\n\r\n"
    bytes.concat([bytes.from_text(header), frame])
  }
  client.send(request, timeout: 2s)
  receiver.serve(server, database, GATEWAY, fixture.NOW)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  client.close()
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  let lines = (output[..end] as Str).split("\r\n")
  let status = lines[0].split(" ")[1] as Int
  var media = ""
  for line in lines {
    if line.lower().starts_with("content-type: ") { media = line[14..] }
  }
  Ok(Reply(status:, media:, body: output[end + 4..].hex()))
}

proc compare(native_db: Path, node_db: Path, operation: Str, frame: Bytes) -> Result[Reply, Error] {
  let expected = reference(node_db, operation, frame)?
  let actual = native(native_db, operation, frame)?
  assert fixture.snapshot(native_db)? == fixture.snapshot(node_db)?
  if actual != expected { test.fail(f"{operation}: Node {expected.status} {expected.media} {expected.body}; XSH {actual.status} {actual.media} {actual.body}") }
  Ok(actual)
}

test memory_http_parity_accept_replay_and_history {
  let cases = frames()?
  let valid = bytes.from_ints(cases.valid)?
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native_db = fixture.setup(native_root)?
      let node_db = fixture.setup(node_root)?
      let before = fixture.snapshot(native_db)?
      let wrong = compare(native_db, node_db, "wrong", valid)?
      assert wrong.status == 401
      assert fixture.snapshot(native_db)? == before
      let accepted = compare(native_db, node_db, "post", valid)?
      assert accepted.status == 200 and accepted.media == "application/vnd.stats.ingest-ack.v2"
      assert accepted.body == "5354413202040000"
      let stored = fixture.snapshot(native_db)?
      let rows = storage.history(native_db, fixture.HOST)?
      assert rows.len() == 4
      assert rows[0].payload == """{"atMs":"1793510400000","mem":{"available":"600","pressure":"warn","swapFree":"300","swapIn":"100","swapOut":"200","swapTotal":"400","total":"1000"},"monoMs":"1000","seq":"1"}"""
      assert rows[1].payload == """{"atMs":"1793510415000","mem":{"available":"500","pressure":"critical","swapFree":"250","swapIn":"160","swapOut":"230","swapTotal":"400","total":"1000"},"monoMs":"16000","seq":"2"}"""
      assert rows[1].delta == """{"intervalMs":15000,"swap":{"swapIn":"60","swapOut":"30"},"disks":{},"nets":{}}"""
      assert rows[2].payload == """{"atMs":"1793510430000","monoMs":"31000","seq":"3","uptimeMs":"31000"}"""
      assert rows[3].payload == """{"atMs":"1793510445000","mem":{"available":"700","pressure":"normal","swapFree":"350","swapIn":"500","swapOut":"600","swapTotal":"400","total":"1000"},"monoMs":"46000","seq":"4"}"""
      assert rows[3].delta == """{"intervalMs":15000,"disks":{},"nets":{}}"""
      let history = compare(native_db, node_db, "history", b"")?
      assert history.status == 200 and history.media == "application/vnd.stats.history.v1"
      assert history.body.starts_with("53544331")
      let replay = compare(native_db, node_db, "post", valid)?
      assert replay.status == 200 and replay.body == "5354413202000400"
      let after_replay = fixture.snapshot(native_db)?
      assert after_replay.samples == stored.samples and after_replay.rollups == stored.rollups
      assert compare(native_db, node_db, "history", b"")? == history
    }
  }
}

proc malformed_parity(data: List[Int]) {
  let valid = bytes.from_ints(frames()?.valid)?
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native_db = fixture.setup(native_root)?
      let node_db = fixture.setup(node_root)?
      assert compare(native_db, node_db, "post", valid)?.status == 200
      let before = fixture.snapshot(native_db)?
      let candidate = bytes.from_ints(data)?
      let expected = reference(node_db, "post", candidate)?
      let actual = native(native_db, "post", candidate)?
      assert fixture.snapshot(native_db)? == before
      assert fixture.snapshot(node_db)? == before
      assert expected.status == 400 and actual.status == 400
      if actual != expected { test.fail(f"Node {expected.status} {expected.media} {expected.body}; XSH {actual.status} {actual.media} {actual.body}") }
      assert actual == expected
    }
  }
}

test memory_http_parity_rejects_reserved_flags_without_writes {
  malformed_parity(frames()?.bad_flags)
}

test memory_http_parity_rejects_invalid_pressure_without_writes {
  malformed_parity(frames()?.bad_pressure)
}

test memory_http_parity_rejects_missing_swap_base_without_writes {
  malformed_parity(frames()?.missing_base)
}

test memory_http_parity_rejects_noncanonical_counter_without_writes {
  malformed_parity(frames()?.bad_counter)
}

test memory_http_parity_rejects_overflow_without_writes {
  malformed_parity(frames()?.overflow)
}

test memory_http_parity_rejects_delta_without_swap {
  malformed_parity(frames()?.no_swap)
}

test memory_http_parity_rejects_truncated_memory_without_writes {
  malformed_parity(frames()?.truncated)
}
