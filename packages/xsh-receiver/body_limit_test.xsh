use fixture
use receiver

enum Framing { Length, Chunked }
type Reply = {head: Bytes, body: Bytes}
type Reference = {statuses: List[Int], ack: Str}

proc reference(database: Path) -> Result[Reference, Error] {
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { readFileSync } from 'node:fs';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const db = new DatabaseSync(process.argv[1]);
try {
  const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => 1793510460000 }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
  const send = body => core.fetch(new Request(`http://127.0.0.1:${process.argv[2]}/ingest`, { method: 'POST', headers: { authorization: `Bearer nft_${'a'.repeat(43)}`, 'content-type': 'application/vnd.stats.ingest.v2' }, body }));
  const statuses = [];
  for (const size of [65535, 65536, 65537]) statuses.push((await send(Buffer.alloc(size, 122))).status);
  const result = await send(readFileSync('fixtures/v2/frames/minimal.stb2'));
  statuses.push(result.status);
  process.stdout.write(JSON.stringify({ statuses, ack: Buffer.from(await result.arrayBuffer()).toString('hex') }));
} finally { db.close(); }
"""
  let node = process.which("node")?
  let listener = net.listen("127.0.0.1", 0)?
  let command = process.command_argv(node, [node, "--input-type=module", "-e", source, database, f"{listener.port}"], env_clear: true)
  let result = process.capture(command, max_output: 4096)?
  listener.close()
  fail "Node reference failed" unless result.status.ok
  json.decode(result.stdout as Str)?.require()
}

proc exchange(database: Path, wire: Bytes) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  client.send(wire, timeout: 2s)
  receiver.serve(server, database, "synthetic-gateway", fixture.NOW)
  var output = b""
  while output.find(b"\r\n\r\n") == null {
    let part = client.recv(65536, timeout: 2s)?
    fail "incomplete HTTP response head" when part.is_empty()
    output = bytes.concat([output, part])
  }
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  let lines = output[..end].utf8()?.split("\r\n")
  var length = -1
  for line in lines {
    if line.starts_with("Content-Length: ") { length = line[16..] as Int }
  }
  fail "missing HTTP response length" if length < 0
  while output.len() < end + 4 + length {
    let part = client.recv(65536, timeout: 2s)?
    fail "incomplete HTTP response body" when part.is_empty()
    output = bytes.concat([output, part])
  }
  server.close()
  client.close()
  listener.close()
  Reply(head: output[..end], body: output[end + 4..])
}

pure request(body: Bytes, framing: Framing, size_hex: Str) -> Bytes {
  let token = fixture.TOKEN
  let length = body.len()
  let headers = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\n"
  match framing {
    Length => bytes.concat([bytes.from_text(f"{headers}Content-Length: {length}\r\n\r\n"), body]),
    Chunked => bytes.concat([bytes.from_text(f"{headers}Transfer-Encoding: chunked\r\n\r\n{size_hex}\r\n"), body, b"\r\n0\r\n\r\n"]),
  }
}

test request_body_limit_preserves_database_and_allows_followup {
  with reference_root = fs.tempdir_in(p".work/tmp")? {
    let reference_db = fixture.setup(reference_root)?
    let expected = reference(reference_db)?
    assert expected.statuses == [400, 400, 413, 200]
    assert expected.ack == "5354413202010000"
    for framing in [Length, Chunked] {
      with root = fs.tempdir_in(p".work/tmp")? {
        let database = fixture.setup(root)?
        let before = fixture.snapshot(database)?
        for case in [{size: 65535, hex: "ffff"}, {size: 65536, hex: "10000"}, {size: 65537, hex: "10001"}] {
          let {size, hex} = case
          let body = b"z".repeat(size)?
          let reply = exchange(database, request(body, framing, hex))?
          if size <= 65536 {
            assert reply.head.starts_with(b"HTTP/1.1 400 ")
          } else {
            assert reply.head.starts_with(b"HTTP/1.1 413 ")
          }
          assert fixture.snapshot(database)? == before
        }
        let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
        let reply = exchange(database, request(frame, .Length, ""))?
        assert reply.head.starts_with(b"HTTP/1.1 200 ")
        assert reply.body == b"STA2\x02\x01\x00\x00"
        assert fixture.snapshot(database)?.samples != before.samples
        assert fixture.snapshot(database)? == fixture.snapshot(reference_db)?
      }
    }
  }
}
