import { actionsReader, healthServer, queuedJobs, queueObserver } from './runners.mjs';
import { generateKeyPairSync } from 'node:crypto';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs';
import { resolve } from 'node:path';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import { pathToFileURL } from 'node:url';
import childProcess from 'node:child_process';
import { EvidenceExhausted, Outbox, appendRotating, contentCheck, healthCheck, hostsCheck, httpCheck, incidentCheck, parseContentTargets, parseServices, parseTargets, recordIncident, runnerCheck, runnerWebhook, stateOutsideCandidate, tcpCheck } from './observer.mjs';

// The observer loads `statsctl.mjs` from the directory of its `--statsctl` path; by default this one reports no hosts and exits 0.
// A loaded module stays cached, so each distinct behavior needs its own directory.
function writeFakeStatsctl(dir: string, main = "io.stdout('{\"payload\":{\"hosts\":[]}}\\n'); return 0;") {
  mkdirSync(dir, { recursive: true });
  writeFileSync(resolve(dir, 'statsctl.mjs'), `export async function main(argv, { env, signal, io }) { ${main} }\n`);
  return resolve(dir, 'statsctl');
}

test('outbox persists, deduplicates after restart and resolves without delivery', () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  try {
    new Outbox(dir).transition('health', true);
    const restarted = new Outbox(dir);
    restarted.transition('health', true);
    restarted.transition('health', false);
    new Outbox(dir).transition('health', false);
    const records = readFileSync(resolve(dir, 'alerts.jsonl'), 'utf8').trim().split('\n').map(JSON.parse);
    assert.deepEqual(records.map(r => [r.condition, r.transition, r.delivery]), [['health', 'open', 'unconfigured'], ['health', 'resolve', 'unconfigured']]);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('state must be outside the candidate, which may be unreachable to the observer', () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  try {
    const candidate = resolve(dir, 'candidate'), state = resolve(dir, 'state'), locked = resolve(dir, 'locked');
    mkdirSync(resolve(candidate, 'state'), { recursive: true });
    mkdirSync(state);
    mkdirSync(resolve(locked, 'vm'), { recursive: true });
    assert.throws(() => stateOutsideCandidate(resolve(candidate, 'state'), candidate), /outside candidate/);
    assert.throws(() => stateOutsideCandidate(candidate, candidate), /outside candidate/);
    assert.equal(stateOutsideCandidate(state, candidate), realpathSync(state));
    assert.throws(() => stateOutsideCandidate(state, resolve(dir, 'missing')), { code: 'ENOENT' });
    chmodSync(locked, 0o000);
    try {
      assert.equal(stateOutsideCandidate(state, resolve(locked, 'vm')), realpathSync(state));
    } finally { chmodSync(locked, 0o700); }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('named checks parse strictly and report reachability', async () => {
  assert.deepEqual(parseTargets(undefined, 'http'), []);
  assert.deepEqual(parseTargets('forge=https://example.test/api/forge/v1/health', 'http'), [['forge', 'https://example.test/api/forge/v1/health']]);
  assert.deepEqual(parseTargets('forge-ssh=100.98.145.91:12222', 'tcp'), [['forge-ssh', { host: '100.98.145.91', port: 12222 }]]);
  for (const [value, kind] of [['health=https://x.test', 'http'], ['Forge=https://x.test', 'http'], ['a=ftp://x.test', 'http'], ['a=https://x.test,a=https://y.test', 'http'], ['=https://x.test', 'http'], ['ssh=host', 'tcp'], ['ssh=host:70000', 'tcp']]) {
    assert.throws(() => parseTargets(value, kind), /invalid/, value);
  }
  const server = createServer((request, response) => { response.statusCode = request.url === '/ok' ? 200 : 503; response.end(); });
  await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  try {
    assert.deepEqual(await httpCheck(`http://127.0.0.1:${port}/ok`), { ok: true });
    assert.deepEqual(await httpCheck(`http://127.0.0.1:${port}/down`), { ok: false });
    assert.deepEqual(await tcpCheck({ host: '127.0.0.1', port }), { ok: true });
  } finally { await new Promise(done => server.close(done)); }
  assert.deepEqual(await tcpCheck({ host: '127.0.0.1', port }), { ok: false });
  assert.deepEqual(await httpCheck(`http://127.0.0.1:${port}/ok`), { ok: false });
});

test('content checks verify full bodies, digests and truncation at the pinned address', async () => {
  const body = 'z'.repeat(100_000);
  const sha256 = createHash('sha256').update(body).digest('hex');
  const server = createServer((request, response) => {
    if (request.url === '/truncated') { response.writeHead(200, { 'content-length': String(body.length) }); response.write(body.slice(0, 1000)); response.destroy(); return; }
    response.writeHead(request.url === '/missing' ? 404 : 200, { 'content-length': String(body.length) });
    response.end(body);
  });
  await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  try {
    const target = (path: string, digest?: string) => ({ name: 'x', path: 'direct', url: `http://origin.test:${port}${path}`, resolve: '127.0.0.1', ...(digest ? { sha256: digest } : {}) });
    const good = await contentCheck(target('/blob', sha256));
    assert.equal(good.ok, true);
    assert.equal(good.bytes, body.length);
    assert.equal(good.path, 'direct');
    assert.equal((await contentCheck(target('/blob', '0'.repeat(64)))).ok, false);
    const truncated = await contentCheck(target('/truncated'));
    assert.equal(truncated.ok, false);
    assert.equal((await contentCheck(target('/missing'))).ok, false);
  } finally { await new Promise(done => server.close(done)); }
  for (const pin of ['"path":"public"', '"path":"public","resolve":"127.0.0.1"', '"path":"direct"', '"resolve":"127.0.0.1"']) {
    assert.throws(() => parseContentTargets(`[{"name":"a","url":"https://x.test",${pin}}]`), /needs path direct and a resolve address/, pin);
  }
  assert.throws(() => parseContentTargets('[{"name":"a","url":"https://x.test","path":"direct","resolve":"127.0.0.1","sha256":"zz"}]'), /invalid sha256/);
});

test('evidence rotates with a digest checkpoint and prunes old files', () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  try {
    const path = resolve(dir, 'content.jsonl');
    for (let index = 0; index < 4; index++) appendRotating(path, { index, pad: 'p'.repeat(100) }, { rotateBytes: 300, rotatedLimit: 2, reserveBytes: 0 });
    const rotated = readdirSync(dir).filter(name => name.startsWith('content-'));
    assert.equal(rotated.length, 1);
    const head = JSON.parse(readFileSync(path, 'utf8').split('\n')[0]!);
    assert.equal(head.checkpoint.rotatedTo, rotated[0]);
    assert.equal(head.checkpoint.sha256, createHash('sha256').update(readFileSync(resolve(dir, rotated[0]!))).digest('hex'));
    writeFileSync(resolve(dir, 'content-x.jsonl'), '');
    for (let index = 0; index < 20; index++) appendRotating(path, { index, pad: 'p'.repeat(100) }, { rotateBytes: 300, rotatedLimit: 2, reserveBytes: 0 });
    assert.ok(readdirSync(dir).filter(name => name.startsWith('content-')).length <= 2);
    assert.throws(() => appendRotating(resolve(dir, 'other.jsonl'), {}, { reserveBytes: Number.MAX_SAFE_INTEGER }), EvidenceExhausted);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('the shipped content targets are valid and none repeats another', () => {
  const targets: { url: string }[] = parseContentTargets(readFileSync('deploy/observer/stuff-content.json', 'utf8'));
  assert.equal(new Set(targets.map(target => target.url)).size, targets.length);
});

test('a content check never reuses a connection to another pinned address', async () => {
  const server = createServer((_request, response) => { response.end('ok'); });
  await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  try {
    const url = `http://origin.test:${port}/blob`;
    assert.equal((await contentCheck({ name: 'a', path: 'direct', url, resolve: '127.0.0.1' })).ok, true);
    assert.equal((await contentCheck({ name: 'b', path: 'direct', url, resolve: '127.0.0.2' }, 1000)).ok, false);
  } finally { server.closeAllConnections(); await new Promise(done => server.close(done)); }
});

test('Stats health requires the contract and rejects redirects and wrong services', async () => {
  const server = createServer((request, response) => {
    if (request.url === '/redirect') { response.writeHead(302, { location: '/ok' }); response.end(); return; }
    response.writeHead(200, { 'content-type': 'application/json' });
    response.end(JSON.stringify({ status: request.url === '/degraded' ? 'degraded' : 'ok', service: request.url === '/wrong' ? 'other' : 'stats', checks: {} }));
  });
  await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  try {
    for (const [path, ok] of [['ok', true], ['degraded', true], ['redirect', false], ['wrong', false]] as const) {
      assert.equal((await healthCheck(`http://127.0.0.1:${port}/${path}`)).ok, ok);
    }
  } finally { server.closeAllConnections(); await new Promise(done => server.close(done)); }
});

test('content target intervals are positive seconds', () => {
  assert.equal(parseContentTargets('[{"name":"a","url":"https://x.test","path":"direct","resolve":"127.0.0.1","intervalS":300}]')[0].intervalS, 300);
  assert.throws(() => parseContentTargets('[{"name":"a","url":"https://x.test","path":"direct","resolve":"127.0.0.1","intervalS":0}]'), /interval/);
});

test('main continues alert transitions when evidence reaches its reserve', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  const state = resolve(dir, 'state');
  const candidate = resolve(dir, 'candidate');
  mkdirSync(state);
  mkdirSync(candidate);
  const preload = resolve(dir, 'preload.mjs');
  writeFileSync(preload, "import fs from 'node:fs'; import { syncBuiltinESMExports } from 'node:module'; fs.statfsSync = () => ({ bavail: 0, bsize: 4096 }); syncBuiltinESMExports();\n");
  const ctl = resolve(dir, 'statsctl');
  writeFakeStatsctl(dir);
  const server = createServer((_request, response) => { response.writeHead(503); response.end(); });
  await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  const child = spawn(process.execPath, ['--import', preload, 'deploy/observer/observer.mjs', '--state-dir', state, '--candidate-dir', candidate, '--statsctl', ctl, '--hosts', 'h', '--health', `http://127.0.0.1:${port}/health`, '--interval-s', '0.05'], { stdio: 'ignore' });
  try {
    const deadline = Date.now() + 5000;
    let alerts = '';
    while (Date.now() < deadline) {
      try { alerts = readFileSync(resolve(state, 'alerts.jsonl'), 'utf8'); } catch {}
      if (alerts.includes('"health"')) break;
      await new Promise(done => setTimeout(done, 25));
    }
    assert.match(alerts, /"condition":"health","transition":"open"/);
    assert.match(alerts, /"condition":"evidence-space","transition":"open"/);
    await new Promise(done => setTimeout(done, 200));
    assert.equal(readFileSync(resolve(state, 'exhaustion.jsonl'), 'utf8').trim().split('\n').length, 1);
  } finally {
    child.kill('SIGTERM');
    await new Promise(done => child.once('exit', done));
    server.closeAllConnections();
    await new Promise(done => server.close(done));
    rmSync(dir, { recursive: true, force: true });
  }
});

test('content scheduling slows large bodies and respects target intervals', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  const state = resolve(dir, 'state'), candidate = resolve(dir, 'candidate');
  mkdirSync(state); mkdirSync(candidate);
  const ctl = resolve(dir, 'statsctl');
  writeFakeStatsctl(dir);
  const counts = new Map<string, number>();
  const server = createServer((request, response) => {
    const path = request.url!;
    counts.set(path, (counts.get(path) ?? 0) + 1);
    response.end(path === '/large' ? 'x'.repeat(300_000) : 'ok');
  });
  await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  const targets = resolve(dir, 'targets.json');
  writeFileSync(targets, JSON.stringify(['large', 'small', 'custom'].map(name => ({ name, path: 'direct', resolve: '127.0.0.1', url: `http://127.0.0.1:${port}/${name}`, ...(name === 'custom' ? { intervalS: 300 } : {}) }))));
  const child = spawn(process.execPath, ['deploy/observer/observer.mjs', '--state-dir', state, '--candidate-dir', candidate, '--statsctl', ctl, '--hosts', 'h', '--health', `http://127.0.0.1:${port}/health`, '--interval-s', '0.05', '--content-file', targets, '--content-interval-s', '0.05'], { stdio: 'ignore' });
  try {
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline && (counts.get('/small') ?? 0) < 3) await new Promise(done => setTimeout(done, 25));
    assert.ok((counts.get('/small') ?? 0) >= 3);
    assert.equal(counts.get('/large'), 1);
    assert.equal(counts.get('/custom'), 1);
  } finally {
    child.kill('SIGTERM');
    await new Promise(done => child.once('exit', done));
    server.closeAllConnections();
    await new Promise(done => server.close(done));
    rmSync(dir, { recursive: true, force: true });
  }
});

test('a main failure exits even while the content loop is active', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  const state = resolve(dir, 'state'), candidate = resolve(dir, 'candidate');
  mkdirSync(state); mkdirSync(candidate);
  const preload = resolve(dir, 'preload.mjs'), targets = resolve(dir, 'targets.json');
  writeFileSync(preload, "import fs from 'node:fs'; import { syncBuiltinESMExports } from 'node:module'; fs.statfsSync = () => { throw new Error('statfs failed'); }; syncBuiltinESMExports();\n");
  const server = createServer(() => {});
  await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  writeFileSync(targets, JSON.stringify([{ name: 'pending', path: 'direct', resolve: '127.0.0.1', url: `http://127.0.0.1:${port}/` }]));
  const child = spawn(process.execPath, ['--import', preload, 'deploy/observer/observer.mjs', '--state-dir', state, '--candidate-dir', candidate, '--statsctl', '/unused', '--hosts', 'h', '--health', `http://127.0.0.1:${port}/health`, '--interval-s', '1', '--content-file', targets], { stdio: 'ignore' });
  const timer = setTimeout(() => child.kill('SIGKILL'), 3000);
  try {
    const result = await new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(done => child.once('exit', (code, signal) => done({ code, signal })));
    assert.deepEqual(result, { code: 1, signal: null });
  } finally {
    clearTimeout(timer);
    server.closeAllConnections();
    await new Promise(done => server.close(done));
    rmSync(dir, { recursive: true, force: true });
  }
});

test('main runs when the observer is started through a release symlink', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  try {
    symlinkSync(resolve('deploy/observer'), resolve(dir, 'current'));
    const child = spawn(process.execPath, [resolve(dir, 'current/observer.mjs')], { stdio: 'ignore' });
    const code = await new Promise<number | null>(done => child.once('exit', done));
    assert.equal(code, 1);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('the hosts check runs in-process with the evidence the statsctl CLI gives, spawning nothing', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  const now = Date.now();
  const scenarios: [string, string, object][] = [
    ['fresh', 'a,b', { hosts: [{ name: 'a', revoked: false, lastReceivedAtMs: now - 5000 }, { name: 'b', revoked: false, lastReceivedAtMs: now - 7000 }] }],
    ['stale', 'a,b,c', { hosts: [{ name: 'a', revoked: false, lastReceivedAtMs: now - 5000 }, { name: 'b', revoked: false, lastReceivedAtMs: now - 3_600_000 }] }],
    ['revoked', 'a,b', { hosts: [{ name: 'a', revoked: true, lastReceivedAtMs: now - 5000 }, { name: 'b', revoked: false, lastReceivedAtMs: null }] }],
    ['malformed', 'a', { hosts: [{ name: 1 }] }]
  ];
  let body = '';
  const server = createServer((_request, response) => { response.writeHead(200, { 'content-type': 'application/json' }); response.end(body); });
  await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  const previous = process.env['STATS_URL'];
  process.env['STATS_URL'] = `http://127.0.0.1:${port}`;
  writeFileSync(resolve(dir, 'statsctl.mjs'), `export { main } from ${JSON.stringify(pathToFileURL(resolve('cloudflare/src/cli/statsctl.ts')).href)};\n`);
  const statsctl = resolve(dir, 'statsctl');
  const cli = (hosts: string) => new Promise<{ code: number | null; envelope: any }>(done => {
    const child = spawn(process.execPath, ['--experimental-strip-types', 'cloudflare/src/cli/statsctl.ts', 'check', 'hosts', '--hosts', hosts, '--json'], { stdio: ['ignore', 'pipe', 'ignore'] });
    let out = '';
    child.stdout.on('data', chunk => { out += chunk; });
    child.on('close', code => done({ code, envelope: JSON.parse(out) }));
  });
  try {
    const expected = new Map<string, { code: number | null; envelope: any }>();
    for (const [name, hosts, value] of scenarios) { body = JSON.stringify(value); expected.set(name, await cli(hosts)); }
    const spawned: string[] = [];
    const real = new Map<string, unknown>();
    for (const name of ['spawn', 'spawnSync', 'exec', 'execSync', 'execFile', 'execFileSync', 'fork'] as const) {
      real.set(name, childProcess[name]);
      (childProcess as any)[name] = () => { spawned.push(name); throw new Error(`${name} called`); };
    }
    syncBuiltinESMExports();
    try {
      for (const [name, hosts, value] of scenarios) {
        body = JSON.stringify(value);
        const oracle = expected.get(name)!;
        const result = await hostsCheck(statsctl, hosts);
        assert.equal(result.ok, oracle.code === 0 && Array.isArray(oracle.envelope.payload?.hosts), name);
        assert.deepEqual({ ...result.result, generatedAtMs: 0 }, { ...oracle.envelope, generatedAtMs: 0 }, name);
      }
    } finally {
      for (const [name, fn] of real) (childProcess as any)[name] = fn;
      syncBuiltinESMExports();
    }
    assert.deepEqual(spawned, []);
    assert.equal(expected.get('fresh')!.code, 0);
    assert.equal(expected.get('stale')!.code, 7);
  } finally {
    if (previous === undefined) delete process.env['STATS_URL']; else process.env['STATS_URL'] = previous;
    server.closeAllConnections();
    await new Promise(done => server.close(done));
    rmSync(dir, { recursive: true, force: true });
  }
});

test('an incident is recorded once, survives an unreadable or unknown state, and resolves without delivery', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  const requests: unknown[] = [];
  (globalThis as any).__incident = { requests };
  try {
    const statsctl = writeFakeStatsctl(resolve(dir, 'ctl'), 'const t = globalThis.__incident; t.requests.push(argv); io.stdout(JSON.stringify({ payload: { incident: t.incident } })); return t.code;');
    const outbox = new Outbox(dir);
    const failing = { operation: 'registry.request', state: 'failing' };
    for (const [code, state] of [[0, 'ok'], [7, 'incident'], [7, 'incident'], [0, 'unknown'], [4, undefined], [5, 'silent'], [5, 'insufficient-coverage'], [0, 'ok']] as const) {
      Object.assign((globalThis as any).__incident, { code, incident: state && { state, reason: 'why', operations: state === 'incident' ? [failing, { state: 'clear' }] : [], producers: { silent: [] } } });
      const result = await incidentCheck(statsctl, 'stuff');
      assert.equal(result.state, state ?? null);
      if (state === 'incident') assert.deepEqual(result.operations, [failing]);
      recordIncident(outbox, 'stuff', result.state);
      if (state !== 'ok') assert.ok(outbox.open.has('incident:stuff'), 'only a state that can be judged resolves an incident');
    }
    assert.deepEqual(requests[0], ['service', 'check', '--service', 'stuff', '--json']);
    const records = readFileSync(resolve(dir, 'alerts.jsonl'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
    assert.deepEqual(records.map(r => [r.condition, r.transition, r.delivery]), [
      ['incident:stuff', 'open', 'unconfigured'], ['silent:stuff', 'open', 'unconfigured'], ['coverage:stuff', 'open', 'unconfigured'],
      ['incident:stuff', 'resolve', 'unconfigured'], ['silent:stuff', 'resolve', 'unconfigured'], ['coverage:stuff', 'resolve', 'unconfigured']
    ]);
    assert.deepEqual(parseServices('stuff,tansu'), ['stuff', 'tansu']);
    for (const value of ['', 'Stuff', 'a,a']) assert.throws(() => parseServices(value), /distinct service names/);
  } finally {
    delete (globalThis as any).__incident;
    rmSync(dir, { recursive: true, force: true });
  }
});

test('a cancellation rise opens and resolves cancelling, and an unproven unknown exit 5 changes nothing', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  (globalThis as any).__incident = { requests: [] };
  try {
    const statsctl = writeFakeStatsctl(resolve(dir, 'ctl'), 'const t = globalThis.__incident; t.requests.push(argv); io.stdout(JSON.stringify({ payload: { incident: t.incident } })); return t.code;');
    const outbox = new Outbox(dir);
    const cancelling = { operation: 'registry.request', state: 'cancelling' };
    const states = [[0, 'cancelling', [cancelling]], [0, 'ok', []], [5, 'unknown', [{ operation: 'registry.request', state: 'unproven' }]]] as const;
    for (const [code, state, operations] of states) {
      Object.assign((globalThis as any).__incident, { code, incident: { state, reason: 'why', operations, producers: { silent: [] } } });
      const result = await incidentCheck(statsctl, 'stuff');
      assert.equal(result.state, state);
      if (state === 'cancelling') assert.deepEqual(result.operations, [cancelling]);
      recordIncident(outbox, 'stuff', result.state);
    }
    assert.equal(outbox.open.size, 0);
    const records = readFileSync(resolve(dir, 'alerts.jsonl'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
    assert.deepEqual(records.map(r => [r.condition, r.transition, r.delivery]), [
      ['cancelling:stuff', 'open', 'unconfigured'], ['cancelling:stuff', 'resolve', 'unconfigured']
    ]);
  } finally {
    delete (globalThis as any).__incident;
    rmSync(dir, { recursive: true, force: true });
  }
});

test('the hosts check fails closed on a hang, an oversize output, an unreadable output and a missing bundle', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  try {
    const hang = writeFakeStatsctl(resolve(dir, 'hang'), "signal.addEventListener('abort', () => { globalThis.__aborted = true; }); return new Promise(() => {});");
    const started = Date.now();
    assert.deepEqual(await hostsCheck(hang, 'a', 100), { ok: false });
    assert.ok(Date.now() - started < 2000);
    assert.equal((globalThis as any).__aborted, true);
    const oversize = writeFakeStatsctl(resolve(dir, 'oversize'), "io.stdout('{\"payload\":{\"hosts\":[],\"pad\":\"' + 'x'.repeat(70000) + '\"}}'); return 0;");
    assert.deepEqual(await hostsCheck(oversize, 'a'), { ok: false, result: undefined });
    const garbage = writeFakeStatsctl(resolve(dir, 'garbage'), "io.stdout('not json'); return 0;");
    assert.deepEqual(await hostsCheck(garbage, 'a'), { ok: false, result: undefined });
    const failing = writeFakeStatsctl(resolve(dir, 'failing'), "io.stdout('{\"payload\":{\"hosts\":[]}}'); return 7;");
    assert.equal((await hostsCheck(failing, 'a')).ok, false);
    const throwing = writeFakeStatsctl(resolve(dir, 'throwing'), "throw new Error('boom');");
    assert.deepEqual(await hostsCheck(throwing, 'a'), { ok: false });
    assert.deepEqual(await hostsCheck(resolve(dir, 'missing', 'statsctl'), 'a'), { ok: false });
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('runner observation distinguishes occupied capacity, stale evidence, lost sessions and pending cleanup', async () => {
  const scheduler = { assigned: { pilot: 1 }, active: [{ id: 7 }], max_concurrency: 1, sampled_at_ms: Date.now(), unconfirmed_removals: 0 };
  const report = { ok: true, scheduler, policy: { lanes: [{ name: 'pilot' }] }, github_session: { connected: true, lanes: { pilot: { connected: true } } }, vm_execution: { verified: true } };
  const server = createServer((_, response) => {
    response.writeHead(report.ok ? 200 : 503, { 'content-type': 'application/json' });
    response.end(JSON.stringify(report));
  });
  await new Promise<void>(ready => server.listen(0, '127.0.0.1', ready));
  const url = `http://127.0.0.1:${(server.address() as AddressInfo).port}/operationalz`;
  try {
    assert.deepEqual(await runnerCheck(url), { ok: true, verified: true, disconnected: [], pending: 0, active: 1, capacity: 1 });
    scheduler.unconfirmed_removals = 1;
    assert.equal((await runnerCheck(url)).ok, false);
    scheduler.unconfirmed_removals = 0;
    report.github_session.lanes.pilot.connected = false;
    report.ok = false;
    report.vm_execution.verified = false;
    assert.deepEqual(await runnerCheck(url), { ok: false, verified: false, disconnected: ['pilot'], pending: 0, active: 1, capacity: 1 });
    scheduler.sampled_at_ms -= 31000;
    assert.deepEqual(await runnerCheck(url), { ok: false, reason: 'scheduler' });
  } finally {
    await new Promise<void>(done => server.close(() => done()));
  }
  assert.deepEqual(await runnerCheck(url), { ok: false, reason: 'controller' });
});

const pilotLane = { name: 'pilot', trusted_repositories: ['owner/pilot'], trusted_workflows: ['build.yml'], trusted_refs: ['refs/heads/main'], trusted_events: ['push'] };
const pilotPolicy = { labels: ['mac'], lanes: [pilotLane] };
const free = { active: 0, capacity: 1, verified: true, disconnected: [], assigned: { pilot: 0 } };
const settle = () => new Promise<void>(done => setImmediate(done));
async function runs(repo: string, path: string) {
  if (repo !== 'owner/pilot') throw new Error('unavailable');
  if (path.includes('/jobs')) {
    assert.equal(path, 'runs/8/jobs?per_page=100');
    const job = { id: 21, status: 'queued', labels: ['mac'], created_at: '2026-12-18T12:00:00Z' };
    return { total_count: 3, jobs: [job, { ...job, id: 22, labels: ['linux'] }, { ...job, id: 23, status: 'in_progress' }] };
  }
  assert.match(path, /branch=main/);
  const run = { id: 8, path: 'build.yml', event: 'push', head_branch: 'main' };
  const list = path.includes('in_progress') ? [run, { ...run, id: 9, head_branch: 'fork' }, { ...run, id: 10, event: 'pull_request' }] : [];
  return { total_count: list.length, workflow_runs: list };
}

test('a malformed grant never reaches a repository and can be renewed', async t => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const key = resolve(dir, 'app.pem');
  writeFileSync(key, generateKeyPairSync('rsa', { modulusLength: 2048 }).privateKey.export({ type: 'pkcs8', format: 'pem' }), { mode: 0o600 });
  const read = actionsReader({ owner: { client: 'test', installation: 1, key, repositories: ['owner/project'] } });
  let calls = 0;
  t.mock.method(globalThis, 'fetch', async (url: string) => {
    calls++;
    if (calls === 3) {
      assert.equal(url, 'https://api.github.com/repos/owner/project/actions/runs');
      return Response.json({ total_count: 0 });
    }
    assert.equal(url, 'https://api.github.com/app/installations/1/access_tokens');
    return Response.json({ token: calls === 1 ? 42 : 'test', permissions: { actions: 'read' }, expires_at: new Date(Date.now() + 3600000).toISOString() });
  });
  await assert.rejects(read('owner/project', 'runs', t.signal), /invalid Actions grant/);
  assert.deepEqual(await read('owner/project', 'runs', t.signal), { total_count: 0 });
});

test('an incomplete scan never implies an empty queue', async () => {
  await assert.rejects(queuedJobs(async () => ({ total_count: 101, workflow_runs: [] }), pilotLane, ['mac']), /incomplete/);
  assert.deepEqual(await queuedJobs(runs, pilotLane, ['mac']), [{ lane: 'pilot', id: 21, created: '2026-12-18T12:00:00Z' }]);
});

test('occupied time resets the stall clock and unknown lanes cannot conceal delivery gaps', async () => {
  const observe = queueObserver(runs);
  const policy = { ...pilotPolicy, lanes: [pilotLane, { ...pilotLane, name: 'other', trusted_repositories: ['owner/other'] }] };
  assert.equal(observe(policy, free, 0).queued, null);
  await settle();
  assert.deepEqual(observe(policy, free, 1).queued_by_lane, { pilot: 1, other: null });
  observe(policy, free, 40000);
  await settle();
  assert.equal(observe(policy, { ...free, active: 1 }, 55000).oldest?.reason, 'capacity occupied');
  assert.equal(observe(policy, free, 60001).stalled.length, 0);
  observe(policy, free, 80000);
  await settle();
  const sample = observe(policy, free, 120001);
  assert.equal(sample.queued, null);
  assert.equal(sample.stalled[0].reason, 'demand unseen');
  assert.equal(observe(policy, { ...free, assigned: { pilot: 1 } }, 120002).stalled[0].reason, 'admission pending');
  assert.equal(observe(null, free, 120003).oldest?.reason, 'unavailable');
  await settle();
  assert.equal(observe(null, free, 220000).queued_by_lane.pilot, null);
});

test('retired scans cannot replace a changed lane and GitHub remains independent during controller loss', async () => {
  const observe = queueObserver(runs);
  observe(pilotPolicy, free, 0);
  const changed = { ...pilotPolicy, labels: ['other'] };
  observe(changed, free, 1);
  await settle();
  assert.equal(observe(changed, free, 2).queued, 0);
  observe(pilotPolicy, free, 3);
  await settle();
  assert.equal(observe(null, free, 4).queued, 1);
  observe(null, free, 61000);
  await settle();
  assert.equal(observe(null, free, 90000).queued, 1);
  assert.equal(observe(null, free, 116000).queued, null);
  await settle();
  assert.equal(observe(null, free, 116001).queued, 1);
});

test('only the redacted runner health response is served and stale samples are down', async () => {
  const sample = { at: performance.now(), result: { ok: false, verified: true, pending: 1, queued: 1, oldest: { id: 12345 }, stalled: [] } };
  const server = healthServer(() => sample);
  await new Promise<void>(ready => server.listen(0, '127.0.0.1', ready));
  const url = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  try {
    assert.equal((await fetch(url + '/other')).status, 404);
    const response = await fetch(url + '/health');
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { service: 'smolrunners-macos', status: 'degraded', checks: { registrations: { status: 'degraded', detail: '1 unconfirmed removals' } } });
    sample.at -= 31000;
    assert.equal((await fetch(url + '/health')).status, 503);
  } finally {
    await new Promise<void>(done => server.close(() => done()));
  }
});

test('a pending runner alert survives restart, retries in order and never sends unrelated transitions', async t => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const file = resolve(dir, 'url');
  writeFileSync(file, 'http://example.invalid/private');
  assert.throws(() => runnerWebhook(file), { message: 'invalid runner webhook file' });
  writeFileSync(file, 'https://example.invalid/private\n');
  const url = runnerWebhook(file);
  const calls: Array<{ id: string, condition: string, transition: string }> = [];
  t.mock.method(globalThis, 'fetch', async (target: URL, init: RequestInit) => {
    assert.equal(target, url);
    assert.equal(init.redirect, 'error');
    const body = JSON.parse(String(init.body));
    assert.equal(new Headers(init.headers).get('idempotency-key'), body.id);
    calls.push(body);
    if (calls.length === 1) throw new Error('unavailable');
    return new Response(null, { status: calls.length === 2 ? 429 : 204 });
  });
  const first = new Outbox(dir, url);
  first.transition('health', true);
  first.transition('smolrunners', true);
  first.transition('smolrunners', true);
  first.transition('smolrunners', false);
  assert.equal(await first.flush(), false);
  const restarted = new Outbox(dir, url);
  assert.equal(await restarted.flush(), false);
  restarted.transition('smolrunners-worker', true);
  assert.equal(await restarted.flush(), true);
  assert.equal(await new Outbox(dir, url).flush(), true);
  assert.deepEqual(calls.slice(0, 2), [calls[2], calls[2]]);
  assert.deepEqual(calls.slice(2).map(call => [call.condition, call.transition]), [
    ['smolrunners', 'open'], ['smolrunners', 'resolve'], ['smolrunners-worker', 'open'],
  ]);
  for (const name of ['alerts.jsonl', 'runner-delivered.jsonl']) assert.doesNotMatch(readFileSync(resolve(dir, name), 'utf8'), /private/);
});

test('later pages expose demand and duplicate rows fail the lane closed', async () => {
  const page = Array.from({ length: 100 }, (_, i) => ({ id: 100 + i, event: 'ignored' }));
  let duplicate = false;
  const read = async (repo: string, path: string) => {
    if (!path.includes('status=in_progress')) return runs(repo, path);
    if (!path.includes('&page=')) return { total_count: 101, workflow_runs: page };
    assert.match(path, /&page=2$/);
    return { total_count: 101, workflow_runs: [duplicate ? page[0] : { id: 8, event: 'push', path: 'build.yml', head_branch: 'main' }] };
  };
  assert.equal((await queuedJobs(read, pilotLane, ['mac']))[0].id, 21);
  duplicate = true;
  await assert.rejects(queuedJobs(read, pilotLane, ['mac']));
});

test('missing scheduler still learns GitHub demand and reports simultaneous session and VM loss', async t => {
  const report = {
    policy: pilotPolicy, scheduler: null, github_session: { lanes: { pilot: { connected: false } } },
    vm_execution: { verified: false }, ok: false,
  };
  t.mock.method(globalThis, 'fetch', async () => Response.json(report, { status: 503 }));
  const observe = queueObserver(runs);
  const initial = await runnerCheck('http://example.invalid', observe);
  assert.equal(initial.warming, false);
  await settle();
  const result = await runnerCheck('http://example.invalid', observe);
  assert.equal(result.reason, 'scheduler');
  assert.deepEqual(result.disconnected, ['pilot']);
  assert.equal(result.verified, false);
  assert.equal(result.queued, 1);
  assert.equal(result.oldest.reason, 'unavailable');
});

test('saved alerts cannot route unrelated conditions or invalid delivery records', t => {
  const dir = mkdtempSync(resolve('.work/tmp/observer-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const record = { at: new Date().toISOString(), condition: 'health', transition: 'open', delivery: 'pending', id: crypto.randomUUID() };
  for (const invalid of [record, { ...record, condition: 'smolrunners', id: null }]) {
    writeFileSync(resolve(dir, 'alerts.jsonl'), JSON.stringify(invalid) + '\n');
    assert.throws(() => new Outbox(dir));
  }
  writeFileSync(resolve(dir, 'alerts.jsonl'), JSON.stringify({ ...record, condition: 'smolrunners' }) + '\n');
  for (const invalid of [null, record, { id: record.id, at: 'bad' }]) {
    writeFileSync(resolve(dir, 'runner-delivered.jsonl'), JSON.stringify(invalid) + '\n');
    assert.throws(() => new Outbox(dir), /invalid (delivery record|runner receipt)/);
  }
});

test('initial demand can warm up but failed and expired observations cannot suppress alerts', async () => {
  const observe = queueObserver(runs);
  assert.equal(observe(pilotPolicy, free, 0).warming, true);
  await settle();
  assert.equal(observe(pilotPolicy, free, 1).warming, false);
  assert.equal(observe(pilotPolicy, free, 55000).warming, false);
  const failed = queueObserver(async () => { throw new Error('unavailable'); });
  failed(pilotPolicy, free, 0);
  await settle();
  assert.equal(failed(pilotPolicy, free, 1).warming, false);
});
