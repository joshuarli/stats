import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import type { AddressInfo } from 'node:net';
import { healthServer } from './runners.mjs';
import { runnerCheck } from './observer.mjs';
import { createServer } from 'node:http';

test('offline runner health matches the JavaScript server and redacts evidence', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/runner-health-'));
  const result = { ok: true, reason: '', pending: 0, verified: true, disconnected: [], queued: 0, queued_by_lane: {}, stalled: [], secret: 'private-token', oldest: { id: 12345 } };
  const cases = [
    null,
    { age: 30001, result },
    { age: 30001, result: { ok: false } },
    { age: 0, result: { ...result, reason: 'controller' } },
    { age: 0, result: { ok: false, reason: 'controller' } },
    { age: 0, result: { ok: false, pending: null, stalled: [] } },
    { age: 0, result: { ok: false, verified: true, pending: 2, stalled: [] } },
    { age: 0, result: { ok: true, verified: true, stalled: [] } },
    { age: 0, result },
    { age: 0, result: { ...result, ok: false, reason: 'lanes', pending: 2, verified: false, disconnected: ['pilot'], queued: null, queued_by_lane: { pilot: null }, stalled: [{ lane: 'pilot', reason: 'demand unseen' }] } },
    { age: 0, result: { ...result, ok: false, reason: 'scheduler' } },
    { age: 0, result: { ...result, ok: false } },
    { age: 0, result: { ...result, ok: false, queued: null, queued_by_lane: { zulu: null, alpha: null } } },
    { age: 29900, result: { ...result, ok: false, queued: null, queued_by_lane: { ['x'.repeat(270)]: null } } },
  ];
  try {
    for (const sample of cases) {
      const server = healthServer(() => sample && { at: performance.now() - sample.age, result: sample.result });
      await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
      try {
        const response = await fetch(`http://127.0.0.1:${(server.address() as AddressInfo).port}/health`);
        const expected = { status: response.status, body: await response.json() };
        const file = resolve(dir, 'input.json');
        writeFileSync(file, JSON.stringify({ now: 0, sample: sample && { at: -sample.age, result: sample.result } }));
        const actual = spawnSync('xsh', ['deploy/observer/runner-health.xsh', '--', file], { encoding: 'utf8', timeout: 5000 });
        assert.equal(actual.status, 0, actual.stderr);
        assert.deepEqual(JSON.parse(actual.stdout), expected);
        assert.doesNotMatch(actual.stdout, /private-token|12345/);
      } finally { await new Promise<void>(done => server.close(() => done())); }
    }
    const invalid = resolve(dir, 'invalid.json');
    for (const result of [{}, { ok: false }, { ok: false, queued: null, stalled: [] }]) {
      writeFileSync(invalid, JSON.stringify({ now: 0, sample: { at: 0, result } }));
      const rejected = spawnSync('xsh', ['deploy/observer/runner-health.xsh', '--', invalid], { encoding: 'utf8', timeout: 5000 });
      assert.notEqual(rejected.status, 0);
      assert.equal(rejected.stdout, '');
    }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('runnerCheck results project without normalizing their fields', async () => {
  const report = {
    ok: true,
    policy: { labels: ['mac'], lanes: [{ name: 'pilot', trusted_refs: ['refs/heads/main'], trusted_repositories: ['owner/repo'], trusted_events: ['push'], trusted_workflows: ['build.yml'] }] },
    scheduler: { assigned: { pilot: 0 }, active: [], max_concurrency: 1, sampled_at_ms: Date.now(), unconfirmed_removals: 0 },
    github_session: { connected: true, lanes: { pilot: { connected: true } } },
    vm_execution: { verified: true },
  };
  const controller = createServer((_request, response) => { response.writeHead(200, { 'content-type': 'application/json' }); response.end(JSON.stringify(report)); });
  await new Promise<void>(done => controller.listen(0, '127.0.0.1', done));
  const dir = mkdtempSync(resolve('.work/tmp/runner-health-check-'));
  const observe = () => ({ queued: 0, stalled: [], warming: false });
  try {
    const url = `http://127.0.0.1:${(controller.address() as AddressInfo).port}/operationalz`;
    for (const scenario of ['healthy', 'pending', 'scheduler', 'lanes', 'controller']) {
      if (scenario === 'pending') report.scheduler.unconfirmed_removals = 2;
      if (scenario === 'scheduler') report.scheduler.sampled_at_ms = Date.now() - 31000;
      if (scenario === 'lanes') report.github_session.lanes = {} as typeof report.github_session.lanes;
      if (scenario === 'controller') await new Promise<void>(done => controller.close(() => done()));
      const result = await runnerCheck(url, observe);
      if (scenario === 'healthy') assert.equal(result.ok, true);
      if (scenario === 'pending') assert.equal(result.pending, 2);
      if (scenario === 'scheduler') assert.equal(result.reason, 'scheduler');
      if (scenario === 'lanes') assert.equal(result.reason, 'lanes');
      if (scenario === 'controller') assert.deepEqual(result, { ok: false, reason: 'controller' });
      const server = healthServer(() => ({ at: performance.now(), result }));
      await new Promise<void>(done => server.listen(0, '127.0.0.1', done));
      try {
        const response = await fetch(`http://127.0.0.1:${(server.address() as AddressInfo).port}/health`);
        const expected = { status: response.status, body: await response.json() };
        const file = resolve(dir, 'input.json');
        writeFileSync(file, JSON.stringify({ now: 0, sample: { at: 0, result } }));
        const actual = spawnSync('xsh', ['deploy/observer/runner-health.xsh', '--', file], { encoding: 'utf8', timeout: 5000 });
        assert.equal(actual.status, 0, actual.stderr);
        assert.deepEqual(JSON.parse(actual.stdout), expected);
      } finally { await new Promise<void>(done => server.close(() => done())); }
    }
  } finally {
    if (controller.listening) await new Promise<void>(done => controller.close(() => done()));
    rmSync(dir, { recursive: true, force: true });
  }
});
