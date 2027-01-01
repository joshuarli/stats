use content
use targets

# Actual incumbent makes requests only to this private synthetic loopback server.
const ORACLE = r"""
import {readFileSync} from 'node:fs';
import {createServer} from 'node:http';
const cases = JSON.parse(readFileSync(process.argv[1], 'utf8'));
process.argv[1] = './deploy/observer/runner-health.xsh';
const {contentCheck} = await import('./deploy/observer/observer.mjs');
const server = createServer((req, res) => {
  const c = cases[Number(req.url.slice(1))];
  const headers = {};
  if (c.length !== null) headers['content-length'] = String(c.length);
  if (c.etag !== null) headers.etag = c.etag;
  res.writeHead(c.status, headers);
  for (const chunk of c.chunks) res.write(Buffer.from(chunk));
  if (c.abort) { res.flushHeaders(); setTimeout(() => res.destroy(), 60); }
  else res.end();
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const results = [];
try {
  for (let i = 0; i < cases.length; i++) {
    const c = cases[i];
    const target = {name:'test', path:'direct', url:`http://origin.test:${server.address().port}/${i}`, resolve:'127.0.0.1'};
    if (c.digest !== null) target.sha256 = c.digest;
    const r = await contentCheck(target, 2000);
    results.push({ok:r.ok, status:r.status, bytes:r.bytes, sha256:r.sha256 ?? null, complete:r.complete ?? null, digestOk:r.digestOk ?? null, etag:r.etag ?? null, error:r.error ?? null});
  }
} finally { await new Promise(resolve => server.close(resolve)); }
console.log(JSON.stringify(results));
"""

type Case = {status: Int, chunks: List[List[Int]], length: Int?, etag: Str?, digest: Str?, abort: Bool}

pure captured(item: Case) -> Result[content.Response, Error] {
  let chunks: List[Bytes] = collect {
    for chunk in item.chunks { yield bytes.from_ints(chunk)? }
  }
  Ok(content.Response(status: item.status, chunks:, content_length: item.length, response_complete: !item.abort, completion: if item.abort { .Aborted } else { .End }, error: null, etag: item.etag))
}

test content_matches_actual_node_on_private_loopback { |ctx|
  let root = test.temp_dir(ctx, name: "content")?
  let empty_digest = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  let abc_digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  let wrong = "0000000000000000000000000000000000000000000000000000000000000000"
  let cases: List[Case] = [
    Case(status: 200, chunks: [], length: 0, etag: null, digest: empty_digest, abort: false),
    Case(status: 200, chunks: [[97], [98, 99]], length: 3, etag: "\"v1\"", digest: abc_digest, abort: false),
    Case(status: 200, chunks: [[0, 255, 128], [13, 10]], length: null, etag: "W/\"binary\"", digest: null, abort: false),
    Case(status: 200, chunks: [[97, 98, 99]], length: 3, etag: null, digest: wrong, abort: false),
    Case(status: 404, chunks: [[97, 98, 99]], length: 3, etag: null, digest: abc_digest, abort: false),
    Case(status: 200, chunks: [[97, 98, 99]], length: 20, etag: "\"partial\"", digest: abc_digest, abort: true),
    Case(status: 503, chunks: [[0, 255]], length: 10, etag: null, digest: null, abort: true),
  ]
  let file = root / "cases.json"
  file.write(json.encode(cases)?)
  let node = run.capture --text --timeout=10s node --input-type=module -e $ORACLE $file
  assert node.status.ok, node.stderr
  let reference = json.decode(node.stdout)?.require(List[content.ContentResult])?
  let target = targets.parse_content(r"""[{"name":"test","url":"http://origin.test","path":"direct","resolve":"127.0.0.1"}]""")?[0]
  assert reference.len() == cases.len()
  for i in range(cases.len()) {
    let item = cases[i]
    let typed = targets.ContentTarget(name: target.name, url: target.url, path: target.path, resolve: target.resolve, sha256: item.digest, intervalS: target.intervalS)
    let actual = content.interpret(typed, captured(item)?)?
    assert actual == reference[i], f"Node parity case {i}"
  }
  assert reference[0].ok and reference[1].ok and reference[2].ok
  assert !reference[3].ok and !reference[4].ok and reference[5].error == "aborted" and reference[6].error == "aborted"
}

test rejects_inconsistent_or_unbounded_captures {
  let target = targets.parse_content(r"""[{"name":"test","url":"http://origin.test","path":"direct","resolve":"127.0.0.1"}]""")?[0]
  let body = bytes.from_text("abc")
  let ended = content.Response(status: 200, chunks: [body], content_length: 4, response_complete: true, completion: .End, error: null, etag: null)
  let mismatch = content.interpret(target, ended)?
  assert !mismatch.ok and mismatch.complete == false and mismatch.bytes == 3
  let incomplete = content.Response(status: 200, chunks: [body], content_length: null, response_complete: false, completion: .End, error: null, etag: null)
  let incomplete_result = content.interpret(target, incomplete)?
  assert !incomplete_result.ok
  let failed = content.Response(status: 200, chunks: [body], content_length: null, response_complete: false, completion: .Failed, error: "ECONNRESET", etag: "ignored")
  let result = content.interpret(target, failed)?
  assert !result.ok and result.bytes == 3 and result.error == "ECONNRESET" and result.sha256 == null
  let invalid = content.Response(status: 200, chunks: [body], content_length: -1, response_complete: true, completion: .End, error: null, etag: null)
  assert content.interpret(target, invalid) is Err(_)
  let invalid_event = content.Response(status: 200, chunks: [body], content_length: null, response_complete: true, completion: .Aborted, error: null, etag: null)
  assert content.interpret(target, invalid_event) is Err(_)
  let invalid_error = content.Response(status: 200, chunks: [body], content_length: null, response_complete: false, completion: .Failed, error: null, etag: null)
  assert content.interpret(target, invalid_error) is Err(_)
  let bad_status = content.Response(status: 99, chunks: [], content_length: null, response_complete: true, completion: .End, error: null, etag: null)
  assert content.interpret(target, bad_status) is Err(_)
  let huge = content.Response(status: 200, chunks: [bytes.zero(16777217)?], content_length: null, response_complete: true, completion: .End, error: null, etag: null)
  assert content.interpret(target, huge) is Err(_)
  let full = content.Response(status: 200, chunks: [bytes.zero(16777216)?], content_length: 16777216, response_complete: true, completion: .End, error: null, etag: null)
  let full_result = content.interpret(target, full)?
  assert full_result.ok and full_result.bytes == 16777216
  let blank = bytes.from_text("")
  let too_many = content.Response(status: 200, chunks: [blank for _ in range(65537)], content_length: null, response_complete: true, completion: .End, error: null, etag: null)
  assert content.interpret(target, too_many) is Err(_)
  let big_length = content.Response(status: 200, chunks: [], content_length: 9007199254740992, response_complete: true, completion: .End, error: null, etag: null)
  assert content.interpret(target, big_length) is Err(_)
  let bad_etag = content.Response(status: 200, chunks: [], content_length: null, response_complete: true, completion: .End, error: null, etag: "bad\nheader")
  assert content.interpret(target, bad_etag) is Err(_)
  let bad_target = targets.ContentTarget(name: target.name, url: target.url, path: target.path, resolve: target.resolve, sha256: "bad", intervalS: target.intervalS)
  assert content.interpret(bad_target, ended) is Err(_)
}
