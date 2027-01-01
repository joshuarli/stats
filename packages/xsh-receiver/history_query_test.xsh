use fixture
use node_control
use receiver

type Reply = {head: Bytes, body: Bytes}
type NodeReply = {status: Int, body: Str}
const SECRET = "synthetic-gateway"

proc exchange(database: Path, target: Str, authenticated = true) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 5s)?
  let server = listener.accept(timeout: 5s)?
  let headers = if authenticated { f"Stats-Gateway-Secret: {SECRET}\r\nStats-Tailnet-Identity: user:synthetic\r\n" } else { "" }
  client.send(bytes.from_text(f"GET {target} HTTP/1.1\r\nHost: localhost\r\n{headers}\r\n"), timeout: 5s)
  receiver.serve(server, database, SECRET, fixture.NOW)
  server.close()
  var output = b""
  while true {
    let part = client.recv(65536, timeout: 5s)?
    break when part.is_empty()
    output = bytes.concat([output, part])
  }
  client.close()
  listener.close()
  guard let end = output.find(b"\r\n\r\n") else { fail "missing response head" }
  Reply(head: output[..end], body: output[end + 4..])
}

proc reference(database: Path, host: Str, query: Str) -> Result[NodeReply, Error] {
  node_control.validate(database)
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [path, host, query] = process.argv.slice(1);
const db = new DatabaseSync(path);
try {
  const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => 1793510460000 }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
  const response = await core.fetch(new Request(`https://installation/hosts/${host}/history${query}`));
  process.stdout.write(JSON.stringify({status: response.status, body: Buffer.from(await response.arrayBuffer()).toString('hex')}));
} finally { db.close(); }
"""
  let node = process.which("node")?
  let argv = [node.display(), "--input-type=module", "-e", source, database.display(), host, query]
  let result = process.capture(process.command_argv(node, argv, env_clear: true, env: {PATH: e"PATH" ?? ""}))?
  fail "Node history control failed" unless result.status.ok
  json.decode(result.stdout as Str)?.require()?
}

proc history_target(host: Str, query: Str) -> Str { f"/api/v1/hosts/{host}/history{query}" }

test history_query_matches_node_for_supported_selection {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let control = fixture.setup(right)?
      let _ = fixture.oracle(.LinuxIngest, native)?
      let _ = fixture.oracle(.LinuxIngest, control)?
      for query in ["", "?", "?kind=summary", "?range=1h", "?kind=summary&range=6h", "?range=24h&kind=summary", "?kind=summary&range=7d", "?range=30d", "?range=1h&kinds=summary,disks,nets,filesystems", "?kinds=summary%2Cdisks%2Cnets%2Cfilesystems&range=6h", "?range=24h&kinds=summary,disks,nets,filesystems", "?range=7d&kinds=summary,disks,nets,filesystems", "?range=30d&kinds=summary,disks,nets,filesystems", "?%72ange=1%68&k%69nd=summ%61ry", "?range=1h&range=6h&kind=summary&kind=disks", "?range=1h&range=%ZZ&kind=summary", "?&&kind=summary&&range=1h&",
        "?extra=1&range=6h&kind=summary", "?range=6h&trace=1&kind=summary", "?range=6h&kind=summary&extra=1", "?range=24h&kind=summary&extra=1",
        "?extra=a?b&%72ange=1h&range=6h&k%69nd=summary&kind=disks", "?%FF=ignored&range=1h&extra=%ZZ&kind=summary",
        "?range=6h&kind=disks", "?kind=nets", "?kind=filesystems", "?kind=block",
        "?from=1&to=2&kind=summary", "?kinds=summary", "?kinds=summary,disks,nets,filesystems&volume=1",
        "?from=1793510340000&to=1793510460000&kinds=block,nets,nets,summary&volume=1",
        "?from=1793510340000&to=1793510460000&kind=disks", "?kinds=block&volume=1",
        "?range=1h&kinds=summary%2Cdisks%2Cnets%2Cfilesystems%2Cblock&volume=1",
        "?range=24h&kinds=summary,disks,nets,filesystems,block&volume=1",
        "?range=7d&kinds=summary,disks,nets,filesystems,block&volume=1",
        "?range=30d&kinds=summary,disks,nets,filesystems,block&volume=1",
        "?from=1793424060000&to=1793510460000&kinds=summary,disks,block,filesystems,nets&volume=1",
      ] {
        let expected = reference(control, fixture.HOST, query)?
        let actual = exchange(native, history_target(fixture.HOST, query))?
        assert expected.status == 200
        assert actual.head.starts_with(b"HTTP/1.1 200 ")
        assert actual.body.hex() == expected.body
      }
      assert exchange(native, history_target(fixture.HOST, "?kinds=summary,disks,nets,filesystems"), authenticated: false)?.head.starts_with(b"HTTP/1.1 401 ")
      assert exchange(native, history_target(fixture.HOST, "?kind=summary"), authenticated: false)?.head.starts_with(b"HTTP/1.1 401 ")
      assert exchange(native, history_target(fixture.HOST, "?extra=1&kind=summary"), authenticated: false)?.head.starts_with(b"HTTP/1.1 401 ")
      assert exchange(native, f"/api/v1/hosts/{fixture.HOST}/history/extra?kind=summary")?.head.starts_with(b"HTTP/1.1 404 ")
    }
  }
}

test invalid_combinations_and_missing_host_match_node_status {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    for query in ["?range=12h&kind=summary", "?range=31d&kind=summary", "?range=%ZZ", "?range=%ff", "?range=1h&kind=%2", "?kinds=%ZZ", "?kinds=summary,%02", "?volume=%zz", "?from=%x&to=2", "?from=1", "?to=2", "?from=2&to=1", "?from=x&to=2", "?from=1&to=2&range=1h", "?kind=summary&kinds=summary", "?volume=1", "?kind=summary&volume=0",
      "?extra=1&range=12h&kind=summary", "?kind=summary&trace=1&kinds=summary", "?kinds=summary&volume=0&extra=1",
      "?%72ange=12h&range=1h&extra=1", "?kind=unknown&kind=summary&extra=1"] {
      let expected = reference(database, fixture.HOST, query)?
      assert expected.status == 400
      let actual = exchange(database, history_target(fixture.HOST, query))?
      assert actual.head.starts_with(b"HTTP/1.1 400 ")
      assert actual.body.hex() == expected.body
    }
    let missing = "h_ffffffffffffffffffffffffffffffff"
    for query in ["", "?kind=summary&range=1h", "?kind=summary&kinds=summary", "?volume=1", "?extra=1&range=1h&kind=summary", "?kind=summary&trace=1&kinds=summary"] {
      let expected = reference(database, missing, query)?
      assert expected.status == 404
      let actual = exchange(database, history_target(missing, query))?
      assert actual.head.starts_with(b"HTTP/1.1 404 ")
      assert actual.body.hex() == expected.body
    }
    for query in ["?extra=1&range=12h", "?range=12h&trace=1&kind=summary", "?from=2&other=1&to=1"] {
      let expected = reference(database, missing, query)?
      assert expected.status == 400
      let actual = exchange(database, history_target(missing, query))?
      assert actual.head.starts_with(b"HTTP/1.1 400 ")
      assert actual.body.hex() == expected.body
    }
  }
}
