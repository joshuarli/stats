import { actionsReader, queueObserver, healthServer } from './runners.mjs';
import { createHash, randomUUID } from 'node:crypto';
import { Agent as HttpsAgent, request as httpsRequest } from 'node:https';
import { Agent as HttpAgent, request as httpRequest } from 'node:http';
import { connect } from 'node:net';
import { appendFileSync, closeSync, fsyncSync, mkdirSync, openSync, readFileSync, readdirSync, realpathSync, renameSync, statSync, statfsSync, unlinkSync } from 'node:fs';
import { dirname, resolve, sep } from 'node:path';
import { pathToFileURL } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';

function journal(path) {
  let lines = '';
  try { lines = readFileSync(path, 'utf8'); } catch (error) { if (error.code !== 'ENOENT') throw error; }
  if (lines && !lines.endsWith('\n')) throw new Error('incomplete alert outbox');
  return lines.split('\n').filter(Boolean).map(line => JSON.parse(line));
}

export function runnerWebhook(file) {
  try {
    const url = new URL(readFileSync(file, 'utf8').trim());
    if (url.protocol === 'https:' && !url.username && !url.password && !url.hash) return url;
  } catch {}
  throw new Error('invalid runner webhook file');
}

const runnerConditions = new Set(['smolrunners', 'smolrunners-worker']);

function deliveryId(record) {
  if (typeof record?.id !== 'string' || !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/.test(record.id)
      || typeof record.at !== 'string' || !Number.isFinite(Date.parse(record.at))) throw new Error('invalid delivery record');
  return record.id;
}

export class Outbox {
  constructor(directory, webhook) {
    this.path = resolve(directory, 'alerts.jsonl');
    this.receipts = resolve(directory, 'runner-delivered.jsonl');
    this.webhook = webhook;
    this.pending = [];
    this.open = new Set();
    const delivered = new Set(journal(this.receipts).map(receipt => {
      const id = deliveryId(receipt);
      if (Object.keys(receipt).length !== 2) throw new Error('invalid runner receipt');
      return id;
    }));
    for (const record of journal(this.path)) {
      if (record.transition === 'open') this.open.add(record.condition);
      else if (record.transition === 'resolve') this.open.delete(record.condition);
      else throw new Error('invalid alert transition');
      if (record.delivery === 'unconfigured') continue;
      if (record.delivery !== 'pending' || !runnerConditions.has(record.condition)) throw new Error('invalid alert delivery');
      if (!delivered.has(deliveryId(record))) this.pending.push(record);
    }
  }
  transition(condition, failed) {
    if (this.open.has(condition) === failed) return;
    const send = this.webhook && runnerConditions.has(condition);
    const record = {
      at: new Date().toISOString(), condition, transition: failed ? 'open' : 'resolve',
      ...(send ? { delivery: 'pending', id: randomUUID() } : { delivery: 'unconfigured' }),
    };
    appendDurable(this.path, record);
    if (send) this.pending.push(record);
    if (failed) this.open.add(condition); else this.open.delete(condition);
  }
  async flush() {
    while (this.webhook && this.pending.length) {
      const { id, at, condition, transition } = this.pending[0];
      try {
        const response = await fetch(this.webhook, {
          method: 'POST', redirect: 'error', signal: AbortSignal.timeout(8000),
          headers: { 'content-type': 'application/json', 'idempotency-key': id },
          body: JSON.stringify({ id, at, condition, transition, text: condition + ' ' + transition + ' at ' + at }),
        });
        await response.body?.cancel();
        if (!response.ok) return false;
      } catch { return false; }
      appendDurable(this.receipts, { id, at: new Date().toISOString() });
      this.pending.shift();
    }
    return true;
  }
}

async function deliver(outbox) {
  for (;;) {
    const ok = await outbox.flush();
    if (!ok) console.error('runner alert delivery failed, retrying');
    await delay(ok ? 2000 : 30000);
  }
}
export const ROTATE_BYTES = 64 * 1024 * 1024;
export const ROTATED_LIMIT = 12;
export const RESERVE_BYTES = 512 * 1024 * 1024;
const CONTENT_CONCURRENCY = 4;
export class EvidenceExhausted extends Error { name = 'EvidenceExhausted'; }
function digestFile(path) { return createHash('sha256').update(readFileSync(path)).digest('hex'); }
export function appendRotating(path, record, { rotateBytes = ROTATE_BYTES, rotatedLimit = ROTATED_LIMIT, reserveBytes = RESERVE_BYTES } = {}) {
  if (!Number.isSafeInteger(rotatedLimit) || rotatedLimit < 1) throw new Error('rotated limit must be positive');
  const directory = dirname(path);
  const fs = statfsSync(directory);
  if (fs.bavail * fs.bsize < reserveBytes) throw new EvidenceExhausted('evidence volume below its reserve');
  let size = 0;
  try { size = statSync(path).size; } catch (error) { if (error.code !== 'ENOENT') throw error; }
  if (size >= rotateBytes) {
    const base = path.replace(/\.jsonl$/, '');
    const rotated = readdirSync(directory).filter(name => name.startsWith(`${base.slice(directory.length + 1)}-`) && name.endsWith('.jsonl'));
    rotated.sort();
    while (rotated.length >= rotatedLimit) unlinkSync(resolve(directory, rotated.shift()));
    let target = `${base}-${new Date().toISOString().replace(/[-:.]/g, '')}.jsonl`;
    while (rotated.includes(target.slice(directory.length + 1))) target = target.replace(/\.jsonl$/, '0.jsonl');
    const sha256 = digestFile(path);
    renameSync(path, target);
    appendDurable(path, { at: new Date().toISOString(), checkpoint: { rotatedTo: target.slice(directory.length + 1), bytes: size, sha256 } });
  }
  appendDurable(path, record);
}
export function appendDurable(path, record) {
  const fd = openSync(path, 'a', 0o600);
  try { appendFileSync(fd, `${JSON.stringify(record)}\n`); fsyncSync(fd); } finally { closeSync(fd); }
  const directory = openSync(dirname(path), 'r');
  try { fsyncSync(directory); } finally { closeSync(directory); }
}
const STATSCTL_TIMEOUT_MS = 60000;
const STATSCTL_OUTPUT_BYTES = 65536;
const INCIDENT_STATES = new Set(['incident', 'silent', 'insufficient-coverage', 'cancelling', 'unknown', 'stopped', 'idle', 'ok']);
// Runs one read-only statsctl command in this process through the statsctl bundle shipped beside the `statsctl` wrapper.
// Resolves null on a hang, a throw or a missing bundle; value is undefined for oversize or unreadable output.
async function runStatsctl(statsctl, args, timeoutMs) {
  const controller = new AbortController();
  let timer;
  const expired = new Promise(done => { timer = setTimeout(() => { controller.abort(); done(null); }, timeoutMs); });
  const run = (async () => {
    const { main } = await import(pathToFileURL(resolve(dirname(statsctl), 'statsctl.mjs')).href);
    let output = '', oversize = false;
    const stdout = text => { if (output.length + text.length <= STATSCTL_OUTPUT_BYTES) output += text; else oversize = true; };
    const code = await main([...args, '--json'], { env: process.env, signal: controller.signal, io: { stdout, stderr: () => {}, isTty: false } });
    let value;
    if (!oversize) try { value = JSON.parse(output); } catch {}
    return { code, value };
  })().catch(() => null);
  try { return await Promise.race([run, expired]); } finally { clearTimeout(timer); }
}
export async function hostsCheck(statsctl, hosts, timeoutMs = STATSCTL_TIMEOUT_MS) {
  const run = await runStatsctl(statsctl, ['check', 'hosts', '--hosts', hosts], timeoutMs);
  return run === null ? { ok: false } : { ok: run.code === 0 && Array.isArray(run.value?.payload?.hosts), result: run.value };
}
// state is null when the read failed, which says nothing about the service.
export async function incidentCheck(statsctl, service, timeoutMs = STATSCTL_TIMEOUT_MS) {
  const incident = (await runStatsctl(statsctl, ['service', 'check', '--service', service], timeoutMs))?.value?.payload?.incident;
  if (!INCIDENT_STATES.has(incident?.state)) return { state: null };
  return { state: incident.state, reason: incident.reason, operations: incident.operations?.filter(item => item.state === 'failing' || item.state === 'cancelling'), silent: incident.producers?.silent, coverage: incident.coverage };
}
// With producers missing, no failure from the rest does not show that an incident or a silence ended.
export function recordIncident(outbox, service, state) {
  if (state === null || state === 'unknown') return;
  if (state === 'incident') return outbox.transition(`incident:${service}`, true);
  if (state === 'silent') return outbox.transition(`silent:${service}`, true);
  if (state === 'insufficient-coverage') return outbox.transition(`coverage:${service}`, true);
  for (const condition of ['incident', 'silent', 'coverage']) outbox.transition(`${condition}:${service}`, false);
  outbox.transition(`cancelling:${service}`, state === 'cancelling');
}
export function parseServices(value) {
  if (value === undefined) return [];
  const services = value.split(',');
  if (new Set(services).size !== services.length || !services.every(name => /^[a-z][a-z0-9-]{0,31}$/.test(name))) throw new Error('--incident-services must be distinct service names, comma-separated');
  return services;
}
export function stateOutsideCandidate(state, candidate) {
  const statePath = realpathSync(state);
  let candidatePath;
  try { candidatePath = realpathSync(candidate); } catch (error) {
    if (error.code !== 'EACCES') throw error;
    candidatePath = resolve(candidate);
  }
  if (statePath === candidatePath || statePath.startsWith(candidatePath + sep)) throw new Error('state directory must be outside candidate stack');
  return statePath;
}
const RESERVED = new Set(['hosts', 'health', 'smolrunners']);
export function parseTargets(value, kind) {
  if (value === undefined) return [];
  const names = new Set();
  return value.split(',').map(entry => {
    const at = entry.indexOf('=');
    const name = entry.slice(0, at), target = entry.slice(at + 1);
    if (at < 1 || !/^[a-z][a-z0-9-]*$/.test(name) || RESERVED.has(name) || names.has(name)) throw new Error(`invalid --${kind} check name in ${JSON.stringify(entry)}`);
    names.add(name);
    if (kind === 'http') {
      let url;
      try { url = new URL(target); } catch { throw new Error(`invalid --http URL for ${name}`); }
      if (url.protocol !== 'https:' && url.protocol !== 'http:') throw new Error(`invalid --http URL for ${name}`);
      return [name, target];
    }
    const match = /^(.+):(\d{1,5})$/.exec(target);
    if (!match || Number(match[2]) < 1 || Number(match[2]) > 65535) throw new Error(`invalid --tcp address for ${name}`);
    return [name, { host: match[1], port: Number(match[2]) }];
  });
}
export async function httpCheck(url) {
  try { const response = await fetch(url, { signal: AbortSignal.timeout(15000), redirect: 'manual' }); return { ok: response.ok }; } catch { return { ok: false }; }
}
async function fetchDocument(url, limit, allowUnavailable = false) {
    const response = await fetch(url, { signal: AbortSignal.timeout(2000), redirect: 'manual' });
    if ((response.status !== 200 && !(allowUnavailable && response.status === 503)) || response.headers.get('content-type')?.split(';')[0]?.trim().toLowerCase() !== 'application/json' || response.body === null) {
      await response.body?.cancel();
      return null;
    }
    const reader = response.body.getReader();
    const chunks = [];
    let size = 0;
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.length;
      if (size > limit) { await reader.cancel(); return null; }
      chunks.push(value);
    }
    return { status: response.status, body: JSON.parse(Buffer.concat(chunks).toString('utf8')) };
}

export async function runnerCheck(url, observe) {
  try {
    const report = await fetchDocument(url, 65536, true);
    const { policy, scheduler, github_session: github, vm_execution: vm, ok } = report.body;
    const strings = values => Array.isArray(values) && values.every(value => typeof value === 'string' && value.length);
    const names = policy.lanes.map(lane => lane.name);
    if (!names.length || !strings(names) || new Set(names).size !== names.length
        || (observe && (!strings(policy.labels) || !policy.labels.length || policy.lanes.some(lane =>
          !strings(lane.trusted_refs) || ['trusted_repositories', 'trusted_events', 'trusted_workflows']
            .some(key => !strings(lane[key]) || !lane[key].length))))) throw new Error('invalid policy');
    const count = n => Number.isSafeInteger(n) && n >= 0;
    const matches = lanes => lanes && Object.keys(lanes).length === names.length && names.every(name => Object.hasOwn(lanes, name));
    const disconnected = names.filter(name => github.lanes[name]?.connected !== true);
    const age = Date.now() - scheduler?.sampled_at_ms;
    const valid = count(scheduler?.sampled_at_ms) && age >= 0 && age <= 30000 && Array.isArray(scheduler.active)
      && count(scheduler.max_concurrency) && scheduler.max_concurrency > 0 && count(scheduler.unconfirmed_removals)
      && matches(scheduler.assigned) && names.every(name => count(scheduler.assigned[name]));
    const reason = !matches(github.lanes) ? 'lanes' : !valid ? 'scheduler' : undefined;
    const pending = valid ? scheduler.unconfirmed_removals : null;
    const verified = vm.verified === true;
    const status = {
      ok: !reason && report.status === 200 && ok === true && github.connected === true && verified && !disconnected.length && pending === 0,
      verified, disconnected, pending, active: valid ? scheduler.active.length : null, capacity: valid ? scheduler.max_concurrency : null,
      ...(reason && { reason }),
    };
    if (observe) {
      const demand = observe(policy, { ...status, assigned: scheduler?.assigned });
      return { ...status, ...demand, warming: status.ok && demand.warming && !demand.stalled.length, ok: status.ok && demand.queued !== null && demand.stalled.length === 0 };
    }
    return reason ? { ok: false, reason } : status;
  } catch { return { ok: false, reason: 'controller' }; }
}

async function watchRunners(url, apps, port, statePath, outbox, rotatedLimit) {
  const observe = queueObserver(actionsReader(JSON.parse(readFileSync(apps, 'utf8'))));
  let latest;
  if (port) healthServer(() => latest).listen(Number(port), '127.0.0.1');
  for (;;) {
    const result = await runnerCheck(url, observe);
    if (result.reason === 'controller') Object.assign(result, observe(null, result));
    latest = { at: performance.now(), result };
    if (!result.warming) outbox.transition('smolrunners', !result.ok);
    try {
      appendRotating(resolve(statePath, 'evidence.jsonl'), { at: new Date().toISOString(), condition: 'smolrunners', ...result }, { rotatedLimit });
    } catch (error) {
      if (!(error instanceof EvidenceExhausted)) throw error;
      outbox.transition('evidence-space', true);
    }
    await delay(10000);
  }
}

export async function healthCheck(url) {
  try {
    const { body: value } = await fetchDocument(url, 4096);
    const object = x => x !== null && typeof x === 'object' && !Array.isArray(x);
    const status = x => x === 'ok' || x === 'degraded' || x === 'down';
    const checks = object(value.checks) && Object.entries(value.checks).every(([name, check]) => name.length > 0 && object(check) && status(check.status) && (check.ms === undefined || (Number.isSafeInteger(check.ms) && check.ms >= 0)) && (check.detail === undefined || (typeof check.detail === 'string' && check.detail.length <= 256)));
    return { ok: object(value) && value.service === 'stats' && (value.status === 'ok' || value.status === 'degraded') && checks && (value.release === undefined || typeof value.release === 'string') };
  } catch { return { ok: false }; }
}
export function parseContentTargets(text) {
  const targets = JSON.parse(text);
  if (!Array.isArray(targets)) throw new Error('content targets must be an array');
  const names = new Set();
  return targets.map(target => {
    if (!target || typeof target.name !== 'string' || !/^[a-z][a-z0-9.-]*$/.test(target.name) || names.has(target.name)) throw new Error('invalid content target name');
    names.add(target.name);
    const url = new URL(target.url);
    if (url.protocol !== 'https:' && url.protocol !== 'http:') throw new Error(`invalid content URL for ${target.name}`);
    if (target.sha256 !== undefined && !/^[0-9a-f]{64}$/.test(target.sha256)) throw new Error(`invalid sha256 for ${target.name}`);
    if (target.resolve !== undefined && !/^\d{1,3}(\.\d{1,3}){3}$/.test(target.resolve)) throw new Error(`invalid resolve address for ${target.name}`);
    if (target.intervalS !== undefined && (!Number.isFinite(target.intervalS) || target.intervalS <= 0)) throw new Error(`invalid interval for ${target.name}`);
    if (!['public', 'direct'].includes(target.path)) throw new Error(`content target ${target.name} needs path public or direct`);
    return { name: target.name, url: url.href, path: target.path, ...(target.sha256 ? { sha256: target.sha256 } : {}), ...(target.resolve ? { resolve: target.resolve } : {}), ...(target.intervalS === undefined ? {} : { intervalS: target.intervalS }) };
  });
}
const PATH_AGENTS = new Map();
function pathAgent(target, secure) {
  const key = `${secure ? 'https' : 'http'}:${target.path}:${target.resolve ?? ''}`;
  let agent = PATH_AGENTS.get(key);
  if (agent === undefined) {
    agent = secure ? new HttpsAgent({ keepAlive: true, maxSockets: 8 }) : new HttpAgent({ keepAlive: true, maxSockets: 8 });
    PATH_AGENTS.set(key, agent);
  }
  return agent;
}
export function contentCheck(target, timeoutMs = 120000) {
  return new Promise(resolveResult => {
    const url = new URL(target.url);
    const started = performance.now();
    const request = url.protocol === 'https:' ? httpsRequest : httpRequest;
    const lookup = target.resolve === undefined ? undefined : (_host, options, callback) => options?.all ? callback(null, [{ address: target.resolve, family: 4 }]) : callback(null, target.resolve, 4);
    let settled = false;
    const finish = result => { if (!settled) { settled = true; resolveResult({ path: target.path, ms: Math.round(performance.now() - started), ...result }); } };
    const req = request(url, { method: 'GET', agent: pathAgent(target, url.protocol === 'https:'), headers: { 'user-agent': 'stats-observer', 'accept-encoding': 'identity' }, ...(lookup ? { lookup } : {}) }, res => {
      const ttfbMs = Math.round(performance.now() - started);
      const hash = createHash('sha256');
      let bytes = 0;
      res.on('data', chunk => { bytes += chunk.length; hash.update(chunk); });
      res.on('end', () => {
        const sha256 = hash.digest('hex');
        const length = res.headers['content-length'];
        const complete = res.complete && (length === undefined || Number(length) === bytes);
        const digestOk = target.sha256 === undefined || target.sha256 === sha256;
        finish({ ok: res.statusCode === 200 && complete && digestOk, status: res.statusCode, ttfbMs, bytes, sha256, complete, digestOk,
          cache: res.headers['cf-cache-status'] ?? null, servedBy: res.headers['x-stuff-served-by'] ?? null, etag: res.headers.etag ?? null });
      });
      res.on('error', error => finish({ ok: false, status: res.statusCode, ttfbMs, bytes, error: error.code ?? error.name }));
      res.on('aborted', () => finish({ ok: false, status: res.statusCode, ttfbMs, bytes, error: 'aborted' }));
    });
    req.setTimeout(timeoutMs, () => req.destroy(Object.assign(new Error('timeout'), { code: 'ETIMEDOUT' })));
    req.on('error', error => finish({ ok: false, error: error.code ?? error.name }));
    req.end();
  });
}
async function contentLoop(statePath, targets, intervalMs, outbox, rotatedLimit) {
  let exhausted = false;
  const nextCheck = new Map();
  const largeTargets = new Set();
  for (;;) {
    const round = new Date().toISOString();
    const results = [];
    let next = 0;
    const due = targets.filter(target => (nextCheck.get(target.name) ?? 0) <= Date.now());
    await Promise.all(Array.from({ length: Math.min(CONTENT_CONCURRENCY, due.length) }, async () => {
      while (next < due.length) {
        const target = due[next++];
        const result = await contentCheck(target);
        if (result.bytes !== undefined) {
          if (result.bytes > 256 * 1024) largeTargets.add(target.name); else if (result.ok) largeTargets.delete(target.name);
        }
        nextCheck.set(target.name, Date.now() + (target.intervalS === undefined ? (largeTargets.has(target.name) ? 300000 : intervalMs) : target.intervalS * 1000));
        results.push([target, result]);
      }
    }));
    for (const [target, result] of results) {
      try {
        appendRotating(resolve(statePath, 'content.jsonl'), { at: new Date().toISOString(), round, condition: target.name, ...result }, { rotatedLimit });
        exhausted = false;
      } catch (error) {
        if (!(error instanceof EvidenceExhausted)) throw error;
        if (!exhausted) appendDurable(resolve(statePath, 'evidence.jsonl'), { at: new Date().toISOString(), condition: 'content-evidence', ok: false, exhausted: error.message });
        exhausted = true;
      }
      outbox.transition(`content:${target.name}`, !result.ok);
    }
    const nextDue = Math.min(...targets.map(target => nextCheck.get(target.name) ?? Date.now()));
    await delay(Math.max(1, Math.min(intervalMs, nextDue - Date.now())));
  }
}
export function tcpCheck({ host, port }) {
  return new Promise(resolveResult => {
    const socket = connect({ host, port, timeout: 10000 });
    const finish = ok => { socket.destroy(); resolveResult({ ok }); };
    socket.once('connect', () => finish(true));
    socket.once('timeout', () => finish(false));
    socket.once('error', () => finish(false));
  });
}
export async function main(args) {
  const config = Object.fromEntries(args.reduce((pairs, value, index) => { if (index % 2 === 0) pairs.push([value.replace(/^--/, ''), args[index + 1]]); return pairs; }, []));
  const { 'state-dir': state, 'candidate-dir': candidate, statsctl, hosts, health, 'interval-s': interval } = config;
  if (![state, candidate, statsctl, hosts, health, interval].every(Boolean) || !Number.isFinite(Number(interval)) || Number(interval) <= 0) throw new Error('all paths and options are required');
  const httpTargets = parseTargets(config.http, 'http'), tcpTargets = parseTargets(config.tcp, 'tcp');
  if (new Set([...httpTargets, ...tcpTargets].map(([name]) => name)).size !== httpTargets.length + tcpTargets.length) throw new Error('--http and --tcp check names must be distinct');
  const incidentServices = parseServices(config['incident-services']);
  const contentTargets = config['content-file'] === undefined ? [] : parseContentTargets(readFileSync(config['content-file'], 'utf8'));
  const contentInterval = Number(config['content-interval-s'] ?? '10');
  if (!Number.isFinite(contentInterval) || contentInterval <= 0) throw new Error('--content-interval-s must be positive');
  const rotatedLimit = Number(config['retained-count'] ?? ROTATED_LIMIT);
  if (!Number.isSafeInteger(rotatedLimit) || rotatedLimit < 1) throw new Error('--retained-count must be a positive integer');
  mkdirSync(state, { recursive: true, mode: 0o700 });
  const statePath = stateOutsideCandidate(state, candidate);
  const webhook = Object.hasOwn(config, 'runner-webhook-file') ? runnerWebhook(config['runner-webhook-file']) : undefined;
  const outbox = new Outbox(statePath, webhook);
  if (webhook) deliver(outbox).catch(() => { console.error('runner receipt write failed'); process.exit(1); });
  if (contentTargets.length > 0) contentLoop(statePath, contentTargets, contentInterval * 1000, outbox, rotatedLimit).catch(error => { console.error(`content loop failed: ${error.message}`); process.exit(1); });
  if (config['runner-apps']) {
    if (!config.smolrunners) throw new Error('--runner-apps requires --smolrunners');
    watchRunners(config.smolrunners, config['runner-apps'], config['runner-health-port'], statePath, outbox, rotatedLimit)
      .catch(() => { console.error('runner observation failed'); process.exit(1); });
  }
  let exhausted = false;
  const record = evidence => {
    try {
      appendRotating(resolve(statePath, 'evidence.jsonl'), { at: new Date().toISOString(), ...evidence }, { rotatedLimit });
      exhausted = false;
    } catch (error) {
      if (!(error instanceof EvidenceExhausted)) throw error;
      if (!exhausted) appendDurable(resolve(statePath, 'exhaustion.jsonl'), { at: new Date().toISOString(), condition: 'evidence', ok: false, exhausted: error.message });
      exhausted = true;
    }
  };
  for (;;) {
    const fs = statfsSync(statePath);
    outbox.transition('evidence-space', fs.bavail * fs.bsize < RESERVE_BYTES * 2);
    const checks = [['hosts', () => hostsCheck(statsctl, hosts)], ['health', () => healthCheck(health)],
      ...(config.smolrunners && !config['runner-apps'] ? [['smolrunners', () => runnerCheck(config.smolrunners)]] : []),
      ...httpTargets.map(([name, url]) => [name, () => httpCheck(url)]), ...tcpTargets.map(([name, address]) => [name, () => tcpCheck(address)])];
    for (const [condition, check] of checks) {
      const result = await check();
      record({ condition, ...result });
      outbox.transition(condition, !result.ok);
    }
    for (const service of incidentServices) {
      const result = await incidentCheck(statsctl, service);
      record({ condition: `incident:${service}`, ...result });
      recordIncident(outbox, service, result.state);
    }
    await delay(Number(interval) * 1000);
  }
}
if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(import.meta.filename)) main(process.argv.slice(2)).catch(error => { console.error(error.message); process.exit(1); });
