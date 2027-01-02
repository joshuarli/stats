##! Narrow Node adapter for synthetic receiver fixtures.
use history_window

const TOKEN = "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const NOW = 1793510460000

## Production operations exposed by the control.
export enum Action { Setup, Encode, Send, History, FleetHistory, Latest, System, Delta, FinalizeHours }
type Response = {status: Int, body: Str, contentType: Str?}
## A known fixture host or a deliberately missing valid host ID.
export enum HistoryHost { Present, Missing }
## Node's complete response for a history request.
export type HistoryResponse = {status: Int, body: Bytes, media: Str?}

proc fixture_directory(directory: Path) -> Result[Path, Error] {
  with scratch = fs.open_root(p".work/tmp")? {
    with parent = fs.open_root(directory)? {
      let scratch_path = scratch.host_path()?
      let actual = parent.host_path()?
      let _ = actual.strip_prefix(scratch_path)?
      let directory_info = actual.metadata()?
      fail "fixture directory must be private" unless directory_info.mode % 0o100 == 0
      actual
    }?
  }?
}

## Create a private synthetic token in a confined fixture directory.
export proc prepare_token(directory: Path) -> Result[Unit, Error] {
  let dir = fixture_directory(directory)?
  let token_path = dir / "token"
  with file = fs.open_file(token_path, create: true, exclusive: true)? {
    token_path.write(TOKEN, mode: 0o600)
  }?
}

proc fixture_path(database: Path, create: Bool) -> Result[Path, Error] {
  let directory = fixture_directory(database.parent())?
  let name = database.name()
  fail "invalid fixture database name" if name.is_empty() or name == "." or name == ".."
  let path = directory / name
  let token_path = directory / "token"
  let info = token_path.metadata()?
  fail "invalid fixture token file" unless info.kind == "file" and info.mode % 0o100 == 0
  fail "expected synthetic fixture token" unless token_path.read_text()?.trim() == TOKEN
  if create {
    with file = fs.open_file(path, create: true, exclusive: true)? { path.chmod(0o600) }
  } else {
    let database_info = path.metadata()?
    fail "fixture database must be a regular file" unless database_info.kind == "file"
    with db = sqlite.open(path, mode: .ReadOnly)? {
      let version = db.query("SELECT version FROM schema_version")?
      fail "unexpected fixture schema" unless version.rows.len() == 1 and version.rows[0][0] == 16
    }
  }
  path
}

## Check that an existing fixture database and token are confined to scratch.
export proc validate(database: Path) -> Result[Unit, Error] {
  let _ = fixture_path(database, false)?
}

## Run one fixed production Node operation on an isolated fixture database.
export proc call(action: Action, database: Path, input = "", now = NOW) -> Result[Bytes, Error] {
  let path = fixture_path(database, action == .Setup)?
  let token = path.parent() / "token"
  let operation = match action { Setup => "setup", Encode => "encode", Send => "send", History => "history", FleetHistory => "fleet-history", Latest => "latest", System => "system", Delta => "delta", FinalizeHours => "finalize-hours" }
  let clock = f"{now}"
  let source = r"""
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { encodeFrame } from './cloudflare/src/ingest/encode.ts';
import { computeDelta } from './cloudflare/src/delta.ts';
import { tokenHash } from './cloudflare/src/auth.ts';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [operation, path, tokenPath, input, clock] = process.argv.slice(1);
const token = readFileSync(tokenPath, 'utf8').trim();
if (token !== 'nft_' + 'a'.repeat(43)) throw new Error('invalid synthetic token');
const now = Number(clock);
if (!Number.isSafeInteger(now)) throw new Error('invalid clock');
const host = 'h_0123456789abcdef0123456789abcdef';
const db = new DatabaseSync(path);
try {
  const operations = [];
  const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => now }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: value => operations.push(value) }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
  if (operation === 'setup') {
    core.initialize();
    db.prepare('INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)').run(host, 'synthetic', await tokenHash(token), now);
  } else {
    if (operation === 'encode') process.stdout.write(Buffer.from(encodeFrame(JSON.parse(input))));
    else if (operation === 'delta') { const [before, after, elapsed] = JSON.parse(input); process.stdout.write(JSON.stringify(computeDelta(before, after, elapsed))); }
    else if (operation === 'latest') process.stdout.write(JSON.stringify(await core.latest(host)));
    else if (operation === 'system') process.stdout.write(JSON.stringify(await core.system(host)));
    else if (operation === 'finalize-hours') {
      if (input !== '' && input !== host) throw new Error('unexpected host');
      const sql = nodeSqlScopes(db).open();
      const count = sql.transaction(() => core.finalizeHours(sql, input === '' ? null : host));
      process.stdout.write(String(count));
    } else if (operation === 'history' || operation === 'fleet-history') {
      const query = input === '' ? { range: '1h', host } : JSON.parse(input);
      if (!['1h','6h','24h','7d','30d'].includes(query.range) || ![host,'h_ffffffffffffffffffffffffffffffff'].includes(query.host) || Object.keys(query).length !== 2) throw new Error('unsupported history fixture');
      const kinds = operation === 'history' ? 'kind=summary' : 'kinds=summary,disks,nets,filesystems';
      const response = await core.fetch(new Request(`https://installation/hosts/${query.host}/history?range=${query.range}&${kinds}`));
      const raw = Buffer.from(await response.arrayBuffer());
      process.stdout.write(JSON.stringify({ status: response.status, body: raw.toString('hex'), contentType: response.headers.get('content-type') }));
    } else if (operation === 'send') {
      const response = await core.fetch(new Request('https://installation/ingest', { method: 'POST', headers: { authorization: `Bearer ${token}`, 'content-type': 'application/vnd.stats.ingest.v2' }, body: Buffer.from(input, 'hex') }));
      const raw = Buffer.from(await response.arrayBuffer());
      process.stdout.write(JSON.stringify({ status: response.status, body: raw.toString('hex'), contentType: response.headers.get('content-type'), text: response.status === 200 ? null : raw.toString('utf8'), retryAfter: response.headers.get('retry-after'), operations }));
    } else throw new Error('unsupported control operation');
  }
} finally { db.close(); }
"""
  let result = run.capture --bytes node --input-type=module -e $source $operation $path $token $input $clock
  fail "Node control failed" unless result.status.ok
  result.stdout
}

proc response_bytes(response: Response) -> Result[Bytes, Error] {
  fail "invalid Node response bytes" if response.body.byte_len() % 2 != 0
  let hex = "0123456789abcdef"
  let output = collect {
    for i in range(response.body.byte_len() / 2) {
      let offset = i * 2
      guard let hi = hex.find(response.body[offset..offset + 1]) else { fail "invalid Node response bytes" }
      guard let lo = hex.find(response.body[offset + 1..offset + 2]) else { fail "invalid Node response bytes" }
      yield hi * 16 + lo
    }
  }
  bytes.from_ints(output)?
}

## Invoke production ingest and validate its successful response.
export proc ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let result = call(.Send, database, frame.hex())?.utf8()?
  let response = json.decode(result)?.require(Response)?
  fail "Node ingest failed" unless response.status == 200 and response.contentType == "application/vnd.stats.ingest-ack.v2"
  response_bytes(response)?
}

## Read production summary history from a fixture database.
export proc history(database: Path) -> Result[Bytes, Error] {
  let result = call(.History, database)?.utf8()?
  let response = json.decode(result)?.require(Response)?
  fail "Node history failed" unless response.status == 200
  response_bytes(response)?
}

proc read_history(action: Action, database: Path, range: history_window.Range, now: Int, host: HistoryHost) -> Result[HistoryResponse, Error] {
  let label = if range == .Hour { "1h" } else if range == .SixHours { "6h" } else if range == .Day { "24h" } else if range == .Week { "7d" } else if range == .Month { "30d" } else { fail "unsupported history range" }
  let host_id = match host { Present => "h_0123456789abcdef0123456789abcdef", Missing => "h_ffffffffffffffffffffffffffffffff" }
  let input = json.encode({range: label, host: host_id})?
  let output = call(action, database, input, now)?.utf8()?
  let response = json.decode(output)?.require(Response)?
  Ok(HistoryResponse(response.status, response_bytes(response)?, response.contentType))
}

## Read the full production response for a supported synthetic history query.
export proc history_response(database: Path, range: history_window.Range, now = NOW, host: HistoryHost = .Present) -> Result[HistoryResponse, Error] {
  read_history(.History, database, range, now, host)
}

## Read the dashboard's fleet history bundle from the production handler.
export proc fleet_response(database: Path, range: history_window.Range, now = NOW) -> Result[HistoryResponse, Error] {
  read_history(.FleetHistory, database, range, now, .Present)
}
