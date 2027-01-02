use fixture
use receiver

type Reply = {status: Int, body: Str}

proc reference(frame: Bytes) -> Result[Reply, Error] {
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const db = new DatabaseSync(':memory:');
try {
  const core = new InstallationCore({sql: nodeSqlScopes(db), clock: {now: () => 1793510460000}, scheduler: {pending: async () => null, at: async () => {}}, operations: {invocation: () => {}, operation: () => {}}, probesServices: false}, {projects: () => '[]', deploymentsEnabled: () => false});
  core.initialize();
  const response = await core.fetch(new Request('https://installation/ingest', {method:'POST', headers:{authorization:'Bearer nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'content-type':'application/vnd.stats.ingest.v2'}, body:Buffer.from(process.argv[1], 'hex')}));
  process.stdout.write(JSON.stringify({status:response.status, body:await response.text()}));
} finally { db.close(); }
"""
  let input = frame.hex()
  let result = run.text node --input-type=module -e $source $input
  json.decode(result)?.require()?
}

proc native(database: Path, frame: Bytes) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  let length = frame.len()
  let token = fixture.TOKEN
  let headers = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
  client.send(bytes.concat([bytes.from_text(headers), frame]), timeout: 2s)
  receiver.serve(server, database, "synthetic-gateway", fixture.NOW)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  client.close()
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  let head = output[..end] as Str
  let status = head.split(" ")[1] as Int
  Ok(Reply(status:, body: output[end + 4..] as Str))
}

proc parity(frame: Bytes) {
  let expected = reference(frame)?
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let before = fixture.snapshot(database)?
    let actual = native(database, frame)?
    assert fixture.snapshot(database)? == before
    if actual != expected { test.fail(f"Node {expected.status}: {expected.body}; XSH {actual.status}: {actual.body}") }
    assert actual == expected
  }
}

test unknown_version_matches_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity(bytes.concat([frame[..4], bytes.from_ints([3])?, frame[5..]]))
}

test four_byte_header_matches_node { parity(b"STB2") }

test five_byte_header_matches_node { parity(b"STB2\x02") }

test zero_sample_count_matches_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity(bytes.concat([frame[..38], bytes.from_ints([0])?, frame[39..]]))
}

test excessive_sample_count_matches_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity(bytes.concat([frame[..38], bytes.from_ints([17])?, frame[39..]]))
}

test reserved_flags_match_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity(bytes.concat([frame[..5], bytes.from_ints([2])?, frame[6..]]))
}

test unsupported_version_precedes_truncated_header { parity(b"STB2\x03") }

test wrong_magic_precedes_unknown_version { parity(b"STB1\x03") }

test trailing_bytes_match_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity(bytes.concat([frame, b"X"]))
}
