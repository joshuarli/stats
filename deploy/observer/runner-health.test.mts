import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import type { AddressInfo } from 'node:net';
import { healthServer } from './runners.mjs';

test('offline runner health matches the JavaScript server and redacts evidence', async () => {
  const dir = mkdtempSync(resolve('.work/tmp/runner-health-'));
  const result = { ok: true, reason: '', pending: 0, verified: true, disconnected: [], queued: 0, queued_by_lane: {}, stalled: [], secret: 'private-token', oldest: { id: 12345 } };
  const cases = [
    null,
    { age: 30001, result },
    { age: 0, result: { ...result, reason: 'controller' } },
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
    writeFileSync(invalid, '{"now":0,"sample":{"at":0,"result":{}}}');
    const rejected = spawnSync('xsh', ['deploy/observer/runner-health.xsh', '--', invalid], { encoding: 'utf8', timeout: 5000 });
    assert.notEqual(rejected.status, 0);
    assert.equal(rejected.stdout, '');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
