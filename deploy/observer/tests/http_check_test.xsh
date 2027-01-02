use http-check as http_check

const CHILD = r"""
use http-check as http_check
cli main(url: Str) {
  print (json.encode(http_check.check(url)?)?)
}
"""

const ORACLE = r"""
import http from 'node:http';
import {spawn} from 'node:child_process';
const child = process.argv[1];
const httpCheck = url => new Promise(resolveResult => {
  const req = http.get(url, { timeout: 15000 }, res => {
    res.resume();
    resolveResult({ ok: res.statusCode >= 200 && res.statusCode < 300 });
  });
  req.on('error', () => resolveResult({ ok: false }));
  req.setTimeout(15000, () => { req.destroy(); });
});
let followed = 0;
const requests = new Map();
const pending = new Set();
const server = http.createServer((req, res) => {
  requests.set(req.url, (requests.get(req.url) ?? 0) + 1);
  if (req.url === '/follow') { followed++; res.writeHead(204).end(); return; }
  if (req.url === '/close') { req.socket.destroy(); return; }
  if (req.url === '/stall') { pending.add(res); res.on('close', () => pending.delete(res)); return; }
  if (req.url === '/body') { pending.add(res); res.on('close', () => pending.delete(res)); res.writeHead(200, {'content-length':'1000'}); res.flushHeaders(); return; }
  if (req.url === '/redirect') { res.writeHead(302, {location:'/follow'}).end(); return; }
  res.writeHead(Number(req.url.slice(1))).end();
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const origin = `http://127.0.0.1:${server.address().port}`;
const xsh = url => new Promise((resolve, reject) => {
  const started = performance.now();
  const proc = spawn('xsh', [child, '--', url], {stdio:['ignore','pipe','pipe']});
  let stdout = '', stderr = '';
  proc.stdout.on('data', chunk => stdout += chunk);
  proc.stderr.on('data', chunk => stderr += chunk);
  proc.on('error', reject);
  proc.on('close', code => { if (code !== 0) reject(new Error(stderr)); else resolve({verdict: JSON.parse(stdout), elapsed: performance.now() - started}); });
});
try {
  const routes = ['/200', '/204', '/299', '/redirect', '/304', '/404', '/503', '/close', '/stall', '/body'];
  const expected = [true, true, true, false, false, false, false, false, false, true];
  const results = [];
  for (let i = 0; i < routes.length; i++) {
    const url = origin + routes[i];
    const [node, actual] = await Promise.all([httpCheck(url), xsh(url)]);
    if (node.ok !== expected[i] || actual.verdict.ok !== node.ok) throw new Error(`verdict mismatch at ${routes[i]}`);
    if (routes[i] === '/stall' && (actual.elapsed < 14000 || actual.elapsed > 60000)) throw new Error('incorrect timeout');
    results.push(node.ok);
    for (const response of pending) response.destroy();
  }
  if (followed !== 0) throw new Error('redirect was followed');
  for (const route of ['/redirect', '/stall', '/body']) if (requests.get(route) !== 2) throw new Error(`missing requests at ${route}`);
  console.log(JSON.stringify(results));
} finally {
  for (const response of pending) response.destroy();
  server.closeAllConnections();
  await new Promise(resolve => server.close(resolve));
}
"""

test local_http_status_matches_the_node_observer { |ctx|
  let root = test.temp_dir(ctx, name: "http-check")?
  let _ = module.load(p"deploy/observer/http-check.xsh")?
  (root / "http-check.xsh").write(p"deploy/observer/http-check.xsh".read_text()?)
  (root / "child.xsh").write(CHILD)
  let result = run.capture --text --timeout=120s node --input-type=module -e $ORACLE (root / "child.xsh")
  assert result.status.ok, result.stderr
  assert json.decode(result.stdout)?.require(List[Bool])? == [true, true, true, false, false, false, false, false, false, true]
}

test non_loopback_inputs_fail_before_connecting {
  for url in ["http://localhost:1/", "http://127.0.0.2:1/", "http://127.0.0.1.example:1/", "http://127.0.0.1@127.0.0.2:1/", "http://127.0.0.1:0/", "http://127.0.0.1:65536/", "https://127.0.0.1:443/", "http://127.0.0.1:80\\@example.test/"] {
    let result = http_check.check(url, timeout: 100ms)?
    assert !result.ok
  }
  let zero = http_check.check("http://127.0.0.1:1/", timeout: 0s)?
  let long = http_check.check("http://127.0.0.1:1/", timeout: 16s)?
  assert !zero.ok and !long.ok
}
