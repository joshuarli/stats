import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { queuedJobs } from './runners.mjs';

const lane = { name: 'pilot', trusted_repositories: ['owner/pilot'], trusted_workflows: ['build.yml'], trusted_refs: ['refs/heads/feature/test'], trusted_events: ['push'] };
const labels = ['mac', 'arm'];
const run = { id: 8, path: 'build.yml', event: 'push', head_branch: 'feature/test' };
const job = { id: 21, status: 'queued', labels, created_at: '2020-01-01T00:00:00Z' };
const runs = 'runs?status=queued&branch=feature%2Ftest&per_page=100';
const progress = 'runs?status=in_progress&branch=feature%2Ftest&per_page=100';
const jobs = 'runs/8/jobs?per_page=100';
const page = (path: string, key: string, rows: unknown[], total = rows.length) => ({ repo: 'owner/pilot', path, result: { total_count: total, [key]: rows } });
const baseline = () => [page(runs, 'workflow_runs', [run]), page(jobs, 'jobs', [job]), page(progress, 'workflow_runs', [])];

test('offline queue replay matches queuedJobs for selected jobs and rejects incomplete scans', async () => {
  const hundred = Array.from({ length: 100 }, (_, i) => ({ ...run, id: i + 100, event: 'other' }));
  const hundredJobs = Array.from({ length: 100 }, (_, i) => ({ ...job, id: i + 100, status: 'completed' }));
  const scenarios = [
    baseline(),
    [page(runs, 'workflow_runs', [run, { ...run, id: 9, event: 'pull_request' }, { ...run, id: 10, path: 'other' }, { ...run, id: 11, head_branch: 'other' }]), page(jobs, 'jobs', [job, { ...job, id: 22, labels: ['mac'] }, { ...job, id: 23, status: 'in_progress' }, { ...job, id: 24, labels: ['arm', 'mac'] }]), page(progress, 'workflow_runs', [run])],
    [page(runs, 'workflow_runs', [run, { ...run, id: 9 }]), page(jobs, 'jobs', [job, { ...job, id: 22 }]), page('runs/9/jobs?per_page=100', 'jobs', [{ ...job, created_at: '2099-12-31T23:59:59.123Z' }]), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', hundred, 101), page(runs + '&page=2', 'workflow_runs', [run], 101), page(jobs, 'jobs', [job]), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', [run]), page(jobs, 'jobs', hundredJobs, 101), page(jobs + '&page=2', 'jobs', [job], 101), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', [run]), page(jobs, 'jobs', hundredJobs, 101), page(jobs + '&page=2', 'jobs', [hundredJobs[0]], 101), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', [run]), page(jobs, 'jobs', [{ ...job, created_at: 'invalid' }]), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', [run]), page(jobs, 'jobs', [{ ...job, created_at: '2026-13-01T00:00:00Z' }]), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', [run, run]), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', hundred, 101), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', hundred, 101), page(runs + '&page=2', 'workflow_runs', [run], 102), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', [run]), page(jobs, 'jobs', [job, job]), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', [{ ...run, id: 9007199254740992 }]), page(progress, 'workflow_runs', [])],
    [page(runs, 'workflow_runs', [], -1), page(progress, 'workflow_runs', [])],
  ];
  const cases = scenarios.map(pages => ({ lane, pages }));
  cases.push({ lane: { ...lane, trusted_refs: [] }, pages: [page('runs?status=queued&per_page=100', 'workflow_runs', [run]), page(jobs, 'jobs', [job]), page('runs?status=in_progress&per_page=100', 'workflow_runs', [])] });
  cases.push({ lane: { ...lane, trusted_refs: ['refs/heads/café & fix'] }, pages: [page('runs?status=queued&branch=caf%C3%A9%20%26%20fix&per_page=100', 'workflow_runs', [{ ...run, head_branch: 'café & fix' }]), page(jobs, 'jobs', [job]), page('runs?status=in_progress&branch=caf%C3%A9%20%26%20fix&per_page=100', 'workflow_runs', [])] });
  const dir = mkdtempSync(resolve('.work/tmp/runner-queue-'));
  try {
    for (const { lane: selectedLane, pages } of cases) {
      const read = async (repo: string, path: string) => {
        const found = pages.find(value => value.repo === repo && value.path === path);
        if (!found) throw new Error('missing page');
        return found.result;
      };
      let expected;
      let rejected = false;
      try { expected = await queuedJobs(read, selectedLane, labels); } catch { rejected = true; }
      const file = resolve(dir, 'input.json');
      writeFileSync(file, JSON.stringify({ lane: selectedLane, labels, pages }));
      const actual = spawnSync('xsh', ['deploy/observer/runner-queue.xsh', '--', file], { encoding: 'utf8', timeout: 5000 });
      if (rejected) {
        assert.notEqual(actual.status, 0);
        assert.equal(actual.stdout, '');
      } else {
        assert.equal(actual.status, 0, actual.stderr);
        assert.deepEqual(JSON.parse(actual.stdout), expected);
      }
    }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('non-UTC date forms fail closed', async () => {
  const pages = [page(runs, 'workflow_runs', [run]), page(jobs, 'jobs', [{ ...job, created_at: '2026-01-01T01:00:00+01:00' }]), page(progress, 'workflow_runs', [])];
  const read = async (repo: string, path: string) => {
    const found = pages.find(value => value.repo === repo && value.path === path);
    if (!found) throw new Error('missing page');
    return found.result;
  };
  assert.equal((await queuedJobs(read, lane, labels)).length, 1);
  const dir = mkdtempSync(resolve('.work/tmp/runner-queue-'));
  try {
    const file = resolve(dir, 'input.json');
    writeFileSync(file, JSON.stringify({ lane, labels, pages }));
    const actual = spawnSync('xsh', ['deploy/observer/runner-queue.xsh', '--', file], { encoding: 'utf8', timeout: 5000 });
    assert.notEqual(actual.status, 0);
    assert.equal(actual.stdout, '');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
