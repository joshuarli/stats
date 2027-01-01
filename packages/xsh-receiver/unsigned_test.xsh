use fixture
use receiver
use storage

const GATEWAY = "synthetic-gateway"

# The fixture supplies identities and timestamps; the production encoder and core
# independently generate and ingest the same high-counter frame.
const NODE = r"""
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import source from './fixtures/v2/sources/linux-normal.json' with { type: 'json' };
import accelerated from './fixtures/v2/sources/gpu-power.json' with { type: 'json' };
import { encodeFrame } from './cloudflare/src/ingest/encode.ts';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [action, path] = process.argv.slice(1);
const token = readFileSync(join(dirname(path), 'token'), 'utf8').trim();
const includeGpu = action === 'gpu-frame' || action === 'gpu-ingest';
const samples = source.samples.map(({seq, atMs, monoMs, cpuCount}, i) => ({
  seq, atMs, monoMs, cpuCount,
  ...(i === 0 ? {mem: source.samples[0].mem} : {}),
  ...(includeGpu && i === 0 ? {gpu: accelerated.samples[0].gpu} : {}),
  cpu: i === 0
    ? {user: '9223372036854775807', system: '9223372036854775808', idle: '18446744073709551614', iowait: '9223372036854775808', steal: '0', total: '18446744073709551614'}
    : {user: '9223372036854775808', system: '9223372036854775809', idle: '18446744073709551615', iowait: '9223372036854775809', steal: '1', total: '18446744073709551615'},
  uptimeMs: i === 0 ? '9223372036854775808' : '18446744073709551615'
}));
const frame = Buffer.from(encodeFrame({hostId: source.hostId, bootId: source.bootId, samples}));
if (action === 'frame' || action === 'gpu-frame') {
  process.stdout.write(frame);
} else {
  const db = new DatabaseSync(path);
  try {
    const core = new InstallationCore({
      sql: nodeSqlScopes(db), clock: {now: () => 1793510460000},
      scheduler: {pending: async () => null, at: async () => {}},
      operations: {invocation: () => {}, operation: () => {}}, probesServices: false
    }, {projects: () => '[]', deploymentsEnabled: () => false});
    if (action === 'ingest' || action === 'replay' || action === 'gpu-ingest') {
      const response = await core.fetch(new Request('https://installation/ingest', {
        method: 'POST', headers: {authorization: `Bearer ${token}`, 'content-type': 'application/vnd.stats.ingest.v2'}, body: frame
      }));
      assert.equal(response.status, 200);
      const ack = Buffer.from(await response.arrayBuffer());
      assert.deepEqual(ack, Buffer.from(action === 'replay' ? '5354413202000200' : '5354413202020000', 'hex'));
      const rows = db.prepare('SELECT payload FROM samples ORDER BY mono_ms').all();
      assert.equal(rows.length, 2);
      for (let i = 0; i < 2; i++) assert.deepEqual(JSON.parse(rows[i].payload), samples[i]);
      assert.deepEqual((await core.latest(source.hostId)).sample, samples[1]);
      process.stdout.write(ack);
    } else if (action === 'history') {
      const response = await core.fetch(new Request(`https://installation/hosts/${source.hostId}/history?range=1h&kind=summary`));
      assert.equal(response.status, 200);
      process.stdout.write(Buffer.from(await response.arrayBuffer()));
    } else throw new Error('unknown action');
  } finally { db.close(); }
}
"""

type Reply = {head: Bytes, body: Bytes}

proc node(action: Str, database: Path) -> Result[Bytes, Error] {
  let result = run.capture --bytes node --input-type=module -e $NODE $action $database
  if !result.status.ok { fail "Node unsigned oracle failed" }
  Ok(result.stdout)
}

proc exchange(database: Path, request: Bytes) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  client.send(request, timeout: 2s)
  receiver.serve(server, database, GATEWAY, fixture.NOW)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
}

pure post(body: Bytes) -> Bytes {
  let length = body.len()
  let token = fixture.TOKEN
  let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
  bytes.concat([bytes.from_text(header), body])
}

test high_unsigned_cpu_and_uptime_survive_authenticated_ingest_and_replay {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(native_root)?
      let reference = fixture.setup(node_root)?
      let request = node("frame", reference)? |> post(_)
      let first = exchange(native, request)?
      assert first.head.starts_with(b"HTTP/1.1 200 ")
      assert first.body == b"STA2\x02\x02\x00\x00"
      assert first.body == node("ingest", reference)?
      let native_rows = storage.history(native, fixture.HOST)?
      assert native_rows.len() == 2
      assert native_rows[0].payload == "{\"atMs\":\"1793510400000\",\"cpu\":{\"idle\":\"18446744073709551614\",\"iowait\":\"9223372036854775808\",\"steal\":\"0\",\"system\":\"9223372036854775808\",\"total\":\"18446744073709551614\",\"user\":\"9223372036854775807\"},\"cpuCount\":8,\"mem\":{\"available\":\"4294967296\",\"swapFree\":\"2147483648\",\"swapIn\":\"4096000\",\"swapOut\":\"8192000\",\"swapTotal\":\"2147483648\",\"total\":\"8589934592\"},\"monoMs\":\"900000000\",\"seq\":\"900000\",\"uptimeMs\":\"9223372036854775808\"}"
      assert native_rows[1].payload == "{\"atMs\":\"1793510415000\",\"cpu\":{\"idle\":\"18446744073709551615\",\"iowait\":\"9223372036854775809\",\"steal\":\"1\",\"system\":\"9223372036854775809\",\"total\":\"18446744073709551615\",\"user\":\"9223372036854775808\"},\"cpuCount\":8,\"monoMs\":\"900015000\",\"seq\":\"900015\",\"uptimeMs\":\"18446744073709551615\"}"
      let snapshot = fixture.snapshot(native)?
      assert snapshot == fixture.snapshot(reference)?
      let replay = exchange(native, request)?
      assert replay.head.starts_with(b"HTTP/1.1 200 ")
      assert replay.body == b"STA2\x02\x00\x02\x00"
      assert replay.body == node("replay", reference)?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      assert fixture.snapshot(native)?.samples == snapshot.samples
      # Reopen each database with the other implementation, then compare again.
      assert node("replay", native)? == b"STA2\x02\x00\x02\x00"
      let reverse = exchange(reference, request)?
      assert reverse.head.starts_with(b"HTTP/1.1 200 ")
      assert reverse.body == b"STA2\x02\x00\x02\x00"
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      assert fixture.snapshot(native)?.samples == snapshot.samples
      let history = bytes.from_text(f"GET /api/v1/hosts/{fixture.HOST}/history?range=1h&kind=summary HTTP/1.1\r\nHost: localhost\r\nStats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n\r\n")
      let actual = exchange(native, history)?
      assert actual.head.starts_with(b"HTTP/1.1 200 ")
      assert actual.body == node("history", reference)?
    }
  }
}

test gpu_in_high_unsigned_frame_matches_node_and_truncation_is_atomic {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(native_root)?
      let reference = fixture.setup(node_root)?
      let before = fixture.snapshot(native)?
      let frame = node("gpu-frame", reference)?
      let refused = exchange(native, post(frame[..frame.len() - 1]))?
      assert refused.head.starts_with(b"HTTP/1.1 400 ")
      assert fixture.snapshot(native)? == before
      let reply = exchange(native, post(frame))?
      assert reply.head.starts_with(b"HTTP/1.1 200 ")
      assert reply.body == b"STA2\x02\x02\x00\x00"
      assert reply.body == node("gpu-ingest", reference)?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
    }
  }
}
