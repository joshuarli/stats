import { sign } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';

const encode = value => Buffer.from(JSON.stringify(value)).toString('base64url');

async function github(path, token, signal, body) {
  const response = await fetch('https://api.github.com/' + path, {
    method: body ? 'POST' : 'GET', redirect: 'error', signal,
    headers: { authorization: 'Bearer ' + token, 'user-agent': 'stats-observer', 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });
  if (!response.ok) {
    await response.body?.cancel();
    throw new Error('GitHub HTTP ' + response.status);
  }
  return response.json();
}

export function actionsReader(config) {
  const tokens = new Map();
  async function renew(app) {
    const now = Math.floor(Date.now() / 1000);
    const data = encode({ alg: 'RS256', typ: 'JWT' }) + '.' + encode({ iat: now - 60, exp: now + 480, iss: app.client });
    const signature = sign('RSA-SHA256', Buffer.from(data), readFileSync(app.key)).toString('base64url');
    const result = await github('app/installations/' + app.installation + '/access_tokens', data + '.' + signature,
      AbortSignal.timeout(8000), { permissions: { actions: 'read' } });
    if (typeof result?.token !== 'string' || !result.token.trim() || result.permissions?.actions !== 'read'
        || typeof result.expires_at !== 'string' || !(Date.parse(result.expires_at) > Date.now())) throw new Error('invalid Actions grant');
    return result;
  }
  return async (repo, path, signal) => {
    const owner = repo.split('/')[0];
    const app = config[owner];
    if (!app?.repositories.includes(repo)) throw new Error('unconfigured repository');
    let entry = tokens.get(owner);
    if (!entry || entry.until <= Date.now()) {
      entry = { until: Infinity, grant: renew(app) };
      tokens.set(owner, entry);
      entry.grant.then(value => { entry.until = Date.parse(value.expires_at) - 120000; }, () => tokens.delete(owner));
    }
    const { token } = await entry.grant;
    return github('repos/' + repo + '/actions/' + path, token, signal);
  };
}

export async function queuedJobs(read, lane, labels) {
  const signal = AbortSignal.timeout(15000);
  const pending = new Map();
  for (const repo of lane.trusted_repositories) {
    async function list(path, key) {
      const rows = new Map();
      for (let page = 1, total; ; page++) {
        const result = await read(repo, path + (page === 1 ? '' : '&page=' + page), signal);
        total ??= result.total_count;
        if (!Number.isSafeInteger(total) || total < 0 || total !== result.total_count || !Array.isArray(result[key])) throw new Error('incomplete ' + key);
        for (const row of result[key]) {
          if (!Number.isSafeInteger(row.id) || rows.has(row.id)) throw new Error('invalid ' + key);
          rows.set(row.id, row);
        }
        if (rows.size === total) return rows.values();
        if (rows.size > total || result[key].length !== 100) throw new Error('incomplete ' + key);
      }
    }
    const refs = lane.trusted_refs;
    const branch = refs.length === 1 && refs[0].startsWith('refs/heads/') ? '&branch=' + encodeURIComponent(refs[0].slice(11)) : '';
    for (const status of ['queued', 'in_progress']) {
      const runs = await list('runs?status=' + status + branch + '&per_page=100', 'workflow_runs');
      for (const run of runs) {
        if (!lane.trusted_events.includes(run.event) || !lane.trusted_workflows.includes(run.path)
            || (refs.length && !refs.includes('refs/heads/' + run.head_branch))) continue;
        for (const job of await list('runs/' + run.id + '/jobs?per_page=100', 'jobs')) {
          if (job.status !== 'queued' || job.labels.length !== labels.length || !labels.every(label => job.labels.includes(label))) continue;
          if (!Number.isFinite(Date.parse(job.created_at))) throw new Error('invalid job');
          pending.set(job.id, { lane: lane.name, id: job.id, created: job.created_at });
        }
      }
    }
  }
  return [...pending.values()];
}

export function queueObserver(read) {
  const scans = new Map();
  let waiting = new Map();
  return (policy, status, now = performance.now()) => {
    if (policy) {
      const active = new Set();
      for (const lane of policy.lanes) {
        const key = JSON.stringify([lane, policy.labels]);
        active.add(key);
        if (!scans.has(key)) scans.set(key, { lane, labels: policy.labels, next: -Infinity });
      }
      for (const key of scans.keys()) if (!active.has(key)) scans.delete(key);
    }
    const counts = {}, stalled = [], blocked = new Map();
    let warming = scans.size > 0;
    let oldest = null;
    for (const scan of scans.values()) {
      const { lane, labels } = scan;
      if (now >= scan.next && !scan.running) {
        scan.next = now + 40000;
        scan.running = true;
        queuedJobs(read, lane, labels).then(jobs => { scan.jobs = jobs; scan.expires = now + 55000; },
          () => { scan.jobs = null; }).finally(() => { scan.running = false; });
      }
      const jobs = scan.expires > now ? scan.jobs : null;
      if (!jobs && (scan.jobs !== undefined || now >= scan.next)) warming = false;
      counts[lane.name] = jobs?.length ?? null;
      for (const job of jobs ?? []) {
        let reason = 'unavailable';
        if (policy && !status.reason && status.verified && !status.disconnected.includes(lane.name)) {
          if (status.active >= status.capacity) reason = 'capacity occupied';
          else {
            reason = status.assigned[lane.name] ? 'admission pending' : 'demand unseen';
            const start = waiting.get(job.id) ?? now;
            blocked.set(job.id, start);
            if (now - start >= 60000) stalled.push({ ...job, reason });
          }
        }
        if (!oldest || job.created < oldest.created) oldest = { ...job, reason };
      }
    }
    waiting = blocked;
    const known = scans.size > 0 && !Object.values(counts).includes(null);
    return { warming: warming && !known, queued: known ? Object.values(counts).reduce((a, b) => a + b, 0) : null, queued_by_lane: counts, oldest, stalled };
  };
}

export function healthServer(latest) {
  return createServer((request, response) => {
    if (request.method !== 'GET' || request.url !== '/health') return response.writeHead(404).end();
    const sample = latest();
    const down = !sample || performance.now() - sample.at > 30000 || sample.result.reason === 'controller';
    const result = sample?.result;
    const checks = {};
    const issue = (name, detail) => { checks[name] = { status: 'degraded', detail }; };
    if (down) issue('coordinator', 'missing or stale observation');
    else {
      if (result.reason === 'lanes') issue('lanes', 'configuration mismatch');
      if (result.reason === 'scheduler') issue('scheduler', 'missing, invalid or stale snapshot');
      if (result.pending) issue('registrations', result.pending + ' unconfirmed removals');
      if (!result.verified) issue('vm', 'unverified');
      for (const lane of result.disconnected ?? []) issue(lane, 'session stale');
      if (result.queued === null) {
        const unknown = Object.keys(result.queued_by_lane).filter(name => result.queued_by_lane[name] === null);
        issue('github', ('demand unknown for ' + unknown.join(', ')).slice(0, 256));
      }
      for (const job of result.stalled) issue(job.lane, job.reason);
      if (!result.ok && !Object.keys(checks).length) issue('coordinator', 'unavailable');
    }
    response.writeHead(down ? 503 : 200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
    response.end(JSON.stringify({ service: 'smolrunners-macos', status: down ? 'down' : result.ok ? 'ok' : 'degraded', checks }));
  });
}
