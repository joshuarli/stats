// Read-only independent control for an exclusively created synthetic fixture.
import { lstatSync, readFileSync, realpathSync } from 'node:fs';
import { dirname, relative, resolve } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { InstallationCore } from '../../../cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from '../../../cloudflare/src/node/sql.ts';

const [path, target, clock] = process.argv.slice(2);
if (!path || !target || target.split('?')[0] !== '/api/v1/hosts') throw new Error('invalid fixture request');
const scratch = realpathSync('.work/tmp');
const directory = realpathSync(dirname(path));
const inside = relative(scratch, directory);
if (!inside || inside.startsWith('..') || resolve(directory, inside) === directory) throw new Error('fixture directory outside scratch');
if ((lstatSync(directory).mode & 0o077) !== 0 || !lstatSync(path).isFile() || realpathSync(path) !== resolve(path)) throw new Error('invalid fixture database');
const token = resolve(directory, 'token');
if (!lstatSync(token).isFile() || (lstatSync(token).mode & 0o077) !== 0 || readFileSync(token, 'utf8').trim() !== `nft_${'a'.repeat(43)}`) throw new Error('invalid fixture token');
const now = Number(clock);
if (!Number.isSafeInteger(now)) throw new Error('invalid clock');
const db = new DatabaseSync(path, { readOnly: true });
try {
  const versions = db.prepare('SELECT version FROM schema_version').all();
  if (versions.length !== 1 || versions[0]?.version !== 16) throw new Error('unexpected fixture schema');
  const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => now }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
  const query = target.includes('?') ? target.slice(target.indexOf('?')) : '';
  const response = await core.fetch(new Request(`http://127.0.0.1/hosts${query}`));
  process.stdout.write(JSON.stringify({status: response.status, media: response.headers.get('content-type'), body: await response.json()}));
} finally { db.close(); }
