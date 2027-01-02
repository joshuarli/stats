import { CLEANUP_BATCH, MAX_ISSUES, MAX_PAGE_SIZE, MAX_RETAINED_OCCURRENCES, RETENTION_MS, CLEANUP_INTERVAL_MS, EXTERNAL_EVENT_CAP } from "./limits.ts";
import { OCCURRENCE_SOURCES, type OccurrenceSource } from "./model.ts";
import { formatFrames, readFrames, type StackFrame } from "./stack.ts";
import { representativeFrame } from "./grouping.ts";
import { FRAME_DIGEST_TABLE, type FrameDigestTuple } from "../application/schema.ts";
import { evictExternalEvents, evictIntervalFrames, expireMinuteRollups, nearExternalCap, nearIntervalFrameCap, oldestMinuteRollupExpiryMs, REMOVED_THROUGH, upgradeApplicationState } from "../application/retention.ts";
import { encodeEvent, encodeIntervalFrame } from "../ingest/codec.ts";
import type { FrameCoverageSummary } from "../ingest/frames.ts";
import { MAX_BATCHES_PER_WINDOW, PROVENANCE, RATE_LIMIT_WINDOW_MS, type ApplicationFailure, type ExternalEvent, type ExternalEventRecord, type ExternalFilter, type ExternalRead, type ExternalIngest, type ExternalProducers, type ProducerPackage, type IntervalFrame, type FrameDigestRecord, type IntervalFrameRecord, type ReceivedEvent } from "../ingest/model.ts";
import type { SqlStatements, SqlValue } from "../../core/sql.ts";

const UTF8 = new TextEncoder();

export type IssueState = "open" | "resolved";

export interface CleanupResult {
  readonly deleted: number;
  readonly evicted: number;
  readonly more: boolean;
}

export interface Page<T> {
  readonly items: readonly T[];
  readonly next: string | null;
}

export interface IssueSummary {
  readonly fingerprint: string;
  readonly name: string;
  readonly operation: string | null;
  readonly frame: string | null;
  readonly state: IssueState;
  /** Every occurrence counted since the issue was first seen, whether or not its row is still retained. */
  readonly occurrences: number;
  /** How many of those occurrences are still retained and readable. */
  readonly retainedOccurrences: number;
  /** False for an issue that predates its counters: they start from the occurrences retained at that time, so they are lower bounds. */
  readonly countExact: boolean;
  readonly firstAtMs: number;
  readonly lastAtMs: number;
  readonly lastVersion: string | null;
  readonly versions: number;
  readonly firstVersion: string | null;
}

export interface Occurrence {
  readonly id: number;
  readonly invocationKey: string;
  readonly traceId: string | null;
  readonly atMs: number;
  readonly version: string | null;
  readonly source: OccurrenceSource;
  readonly operation: string | null;
  readonly name: string;
  readonly message: string | null;
  readonly frames: readonly StackFrame[];
}

const OCCURRENCE_SOURCE_CHECK = `source IN (${OCCURRENCE_SOURCES.map(source => `'${source}'`).join(", ")})`;
const OCCURRENCE_COPIED_COLUMNS = "id, invocation_key, ordinal, fingerprint, observed_at, trace_id, version, has_stack, propagated, source, operation, name, message, frames";

function occurrencesTable(name: string): string {
  return `CREATE TABLE IF NOT EXISTS ${name} (
    id INTEGER PRIMARY KEY,
    invocation_key TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    fingerprint TEXT NOT NULL,
    observed_at INTEGER NOT NULL,
    trace_id TEXT,
    version TEXT,
    has_stack INTEGER NOT NULL CHECK (has_stack IN (0, 1)),
    propagated INTEGER NOT NULL CHECK (propagated IN (0, 1)),
    source TEXT NOT NULL CHECK (${OCCURRENCE_SOURCE_CHECK}),
    operation TEXT,
    name TEXT NOT NULL,
    message TEXT,
    frames TEXT NOT NULL,
    UNIQUE (invocation_key, ordinal)
  )`;
}

const OCCURRENCE_INDEXES = [
  "CREATE INDEX IF NOT EXISTS observe_occurrences_issue ON observe_occurrences (fingerprint, observed_at)",
  "CREATE INDEX IF NOT EXISTS observe_occurrences_time ON observe_occurrences (observed_at)",
  "CREATE INDEX IF NOT EXISTS observe_occurrences_trace ON observe_occurrences (trace_id) WHERE trace_id IS NOT NULL"
];

function upgradeOccurrenceSources(db: SqlStatements): void {
  const table = db.rows<{ sql: string }>("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'observe_occurrences'")[0];
  if (table === undefined || table.sql.includes(OCCURRENCE_SOURCE_CHECK)) return;
  db.run(occurrencesTable("observe_occurrences_next"));
  db.run(`INSERT INTO observe_occurrences_next (${OCCURRENCE_COPIED_COLUMNS}) SELECT ${OCCURRENCE_COPIED_COLUMNS} FROM observe_occurrences`);
  db.run("DROP TABLE observe_occurrences");
  db.run("ALTER TABLE observe_occurrences_next RENAME TO observe_occurrences");
  for (const index of OCCURRENCE_INDEXES) db.run(index);
}

const STATEMENTS = [
  occurrencesTable("observe_occurrences"),
  ...OCCURRENCE_INDEXES,
  `CREATE TABLE IF NOT EXISTS observe_issues (
    fingerprint TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    operation TEXT,
    frame TEXT,
    state TEXT NOT NULL CHECK (state IN ('open', 'resolved')),
    state_at INTEGER NOT NULL
  ) WITHOUT ROWID`,
  `CREATE TABLE IF NOT EXISTS observe_external_events (
    service TEXT NOT NULL,
    event_id TEXT NOT NULL,
    received_at INTEGER NOT NULL,
    event_at INTEGER NOT NULL,
    provenance TEXT NOT NULL CHECK (provenance = '${PROVENANCE}'),
    payload TEXT NOT NULL,
    PRIMARY KEY (service, event_id)
  ) WITHOUT ROWID`,
  "CREATE INDEX IF NOT EXISTS observe_external_events_time ON observe_external_events (service, event_at)",
  "CREATE INDEX IF NOT EXISTS observe_external_events_event_at ON observe_external_events (event_at)",
  "CREATE INDEX IF NOT EXISTS observe_external_events_received_at ON observe_external_events (received_at)",
  "CREATE INDEX IF NOT EXISTS observe_external_events_trace ON observe_external_events (json_extract(payload, '$.trace.traceId')) WHERE json_extract(payload, '$.trace.traceId') IS NOT NULL",
  `CREATE TABLE IF NOT EXISTS observe_interval_frames (
    service TEXT NOT NULL,
    producer_id TEXT NOT NULL,
    sequence INTEGER NOT NULL,
    from_ms INTEGER NOT NULL,
    to_ms INTEGER NOT NULL,
    received_at INTEGER NOT NULL,
    payload TEXT NOT NULL,
    payload_bytes INTEGER NOT NULL,
    PRIMARY KEY (service, producer_id, sequence)
  ) WITHOUT ROWID`,
  "CREATE INDEX IF NOT EXISTS observe_interval_frames_size ON observe_interval_frames (service, payload_bytes)",
  "CREATE INDEX IF NOT EXISTS observe_interval_frames_time ON observe_interval_frames (service, from_ms, to_ms)",
  "CREATE INDEX IF NOT EXISTS observe_interval_frames_to ON observe_interval_frames (to_ms)",
  "CREATE INDEX IF NOT EXISTS observe_interval_frames_received_at ON observe_interval_frames (received_at)",
  // Partial so the planner uses it only for per-service queries: for the cross-service expiry OR it would otherwise scan it instead of seeking the received_at and to_ms indexes.
  "CREATE INDEX IF NOT EXISTS observe_interval_frames_eviction ON observe_interval_frames (service, to_ms, received_at) WHERE service IS NOT NULL",
  `CREATE TABLE IF NOT EXISTS observe_event_evidence (
    service TEXT NOT NULL,
    producer_id TEXT NOT NULL,
    sampled_out INTEGER NOT NULL CHECK (sampled_out IN (0, 1)),
    first_event_at INTEGER NOT NULL,
    last_event_at INTEGER NOT NULL,
    last_received_at INTEGER NOT NULL,
    PRIMARY KEY (service, producer_id)
  ) WITHOUT ROWID`,
  "CREATE INDEX IF NOT EXISTS observe_event_evidence_time ON observe_event_evidence (service, last_event_at)",
  "CREATE INDEX IF NOT EXISTS observe_event_evidence_received_at ON observe_event_evidence (last_received_at)",
  `CREATE TABLE IF NOT EXISTS observe_external_producers (
    service TEXT NOT NULL,
    name TEXT NOT NULL,
    version TEXT NOT NULL,
    last_seen_at INTEGER NOT NULL,
    PRIMARY KEY (service, name, version)
  ) WITHOUT ROWID`,
  `CREATE TABLE IF NOT EXISTS observe_ingest_windows (
    service TEXT NOT NULL,
    window_start INTEGER NOT NULL,
    count INTEGER NOT NULL,
    PRIMARY KEY (service, window_start)
  ) WITHOUT ROWID`
];

export function initializeStore(db: SqlStatements): void {
  const evidenceExisted = db.rows<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'observe_event_evidence'").length > 0;
  db.transaction(() => {
    for (const statement of STATEMENTS) db.run(statement);
    upgradeOccurrenceSources(db);
    if (!db.rows<{ name: string }>("PRAGMA table_info(observe_issues)").some(column => column.name === "resolved_at")) {
      db.run("ALTER TABLE observe_issues ADD COLUMN resolved_at INTEGER");
    }
    if (!db.rows<{ name: string }>("PRAGMA table_info(observe_issues)").some(column => column.name === "occurrence_total")) {
      for (const column of ["occurrence_total INTEGER", "first_seen_at INTEGER", "last_seen_at INTEGER", "counts_exact INTEGER NOT NULL DEFAULT 0"]) db.run(`ALTER TABLE observe_issues ADD COLUMN ${column}`);
      db.run(`UPDATE observe_issues SET occurrence_total = ${RETAINED_TOTAL}, first_seen_at = ${RETAINED_FIRST}, last_seen_at = ${RETAINED_LAST}`);
    }
    upgradeApplicationState(db);
    if (!evidenceExisted) {
      db.run(`INSERT INTO observe_event_evidence (service, producer_id, sampled_out, first_event_at, last_event_at, last_received_at)
        SELECT service, COALESCE(json_extract(payload, '$.delivery.id'), '') AS producer_id,
          MAX(CASE WHEN json_extract(payload, '$.delivery.id') IS NOT NULL AND json_extract(payload, '$.delivery.sampledOut') IS NOT NULL THEN 1 ELSE 0 END) AS sampled_out,
          MIN(event_at), MAX(event_at), MAX(received_at)
        FROM observe_external_events GROUP BY service, producer_id`);
    }
    // Keep the compact evidence current in the insert transaction as derived state, without adding rows to each stored event's write budget.
    db.run(`CREATE TRIGGER IF NOT EXISTS observe_event_evidence_insert AFTER INSERT ON observe_external_events
      WHEN NOT EXISTS (SELECT 1 FROM stats_maintenance WHERE state = 'importing')
      BEGIN
        INSERT INTO observe_event_evidence (service, producer_id, sampled_out, first_event_at, last_event_at, last_received_at)
        VALUES (
          NEW.service,
          COALESCE(json_extract(NEW.payload, '$.delivery.id'), ''),
          CASE WHEN json_extract(NEW.payload, '$.delivery.id') IS NOT NULL AND json_extract(NEW.payload, '$.delivery.sampledOut') IS NOT NULL THEN 1 ELSE 0 END,
          NEW.event_at, NEW.event_at, NEW.received_at
        )
        ON CONFLICT (service, producer_id) DO UPDATE SET
          sampled_out = MAX(sampled_out, excluded.sampled_out),
          first_event_at = MIN(first_event_at, excluded.first_event_at),
          last_event_at = MAX(last_event_at, excluded.last_event_at),
          last_received_at = MAX(last_received_at, excluded.last_received_at);
      END`);
  });
}

function eventIdentity(event: ExternalEvent): string {
  const identity = { ...event };
  delete identity.delivery;
  return encodeEvent(identity);
}

/** A producer package's last-seen time moves at most this often, so a steady producer adds no write to most batches. */
const PRODUCER_SEEN_GRANULARITY_MS = 5 * 60_000;
/** Distinct package versions kept per service; the oldest go first. */
const MAX_PRODUCER_VERSIONS = 16;

function recordProducer(db: SqlStatements, service: string, producer: ProducerPackage, nowMs: number): void {
  db.run(
    `INSERT INTO observe_external_producers (service, name, version, last_seen_at) VALUES (?, ?, ?, ?)
     ON CONFLICT (service, name, version) DO UPDATE SET last_seen_at = excluded.last_seen_at WHERE excluded.last_seen_at - last_seen_at >= ?`,
    service, producer.name, producer.version, nowMs, PRODUCER_SEEN_GRANULARITY_MS
  );
  db.run(
    `DELETE FROM observe_external_producers WHERE service = ? AND (name, version) NOT IN
       (SELECT name, version FROM observe_external_producers WHERE service = ? ORDER BY last_seen_at DESC, version DESC, name LIMIT ?)`,
    service, service, MAX_PRODUCER_VERSIONS
  );
}

function versionParts(version: string): { readonly numbers: readonly number[]; readonly prerelease: string } {
  const [core = "", ...prerelease] = version.split("+")[0]!.split("-");
  return { numbers: core.split(".").map(part => Number.parseInt(part, 10) || 0), prerelease: prerelease.join("-") };
}

/** Orders dotted versions numerically, with a prerelease below its release; positive when `a` is the higher. */
function compareVersions(a: string, b: string): number {
  const left = versionParts(a);
  const right = versionParts(b);
  for (let index = 0; index < Math.max(left.numbers.length, right.numbers.length); index += 1) {
    const difference = (left.numbers[index] ?? 0) - (right.numbers[index] ?? 0);
    if (difference !== 0) return difference;
  }
  if (left.prerelease === right.prerelease) return 0;
  if (left.prerelease === "") return 1;
  if (right.prerelease === "") return -1;
  return left.prerelease < right.prerelease ? -1 : 1;
}

/** The packages that sent batches within retention, newest first; versions last seen in the same window put the higher one first. An empty list means none did, which older producers never state. */
export function readExternalProducers(db: SqlStatements, service: string, nowMs: number): ExternalProducers {
  const producers = db.rows<{ name: string; version: string; last_seen_at: number }>(
    "SELECT name, version, last_seen_at FROM observe_external_producers WHERE service = ? AND last_seen_at > ?",
    service, nowMs - RETENTION_MS
  ).map(row => ({ name: row.name, version: row.version, lastSeenAtMs: row.last_seen_at }));
  return { producers: producers.sort((a, b) => b.lastSeenAtMs - a.lastSeenAtMs || compareVersions(b.version, a.version) || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0)) };
}

export function ingestExternal(db: SqlStatements, service: string, received: readonly ReceivedEvent[], nowMs: number, frames: readonly IntervalFrame[] = [], producer?: ProducerPackage): ExternalIngest {
  const windowStart = nowMs - (nowMs % RATE_LIMIT_WINDOW_MS);
  return db.transaction((): ExternalIngest => {
    const admission = db.rows<{ count: number | null; removed_through: number | null }>(
      `SELECT (SELECT count FROM observe_ingest_windows WHERE service = ? AND window_start = ?) AS count, (${REMOVED_THROUGH}) AS removed_through`, service, windowStart, service
    )[0];
    if ((admission?.count ?? 0) >= MAX_BATCHES_PER_WINDOW) return { ok: false, code: "rate_limited" };
    db.run(
      "INSERT INTO observe_ingest_windows (service, window_start, count) VALUES (?, ?, 1) ON CONFLICT (service, window_start) DO UPDATE SET count = count + 1",
      service, windowStart
    );
    const stored = db.rows<{ event_id: string; payload: string }>(
      "SELECT event_id, payload FROM observe_external_events WHERE service = ? AND event_id IN (SELECT value FROM json_each(?))",
      service, JSON.stringify(received.map(({ event }) => event.eventId))
    );
    const prior = new Map(stored.map(row => [row.event_id, row.payload]));
    for (const { event } of received) {
      const previous = prior.get(event.eventId);
      if (previous !== undefined && eventIdentity(JSON.parse(previous) as ExternalEvent) !== eventIdentity(event)) return { ok: false, code: "event_conflict" };
    }
    const storedFrames = frames.length === 0 ? [] : db.rows<{ producer_id: string; sequence: number; payload: string }>(
      `SELECT producer_id, sequence, payload FROM observe_interval_frames WHERE service = ? AND (producer_id, sequence) IN (SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]') FROM json_each(?))`,
      service, JSON.stringify(frames.map(frame => [frame.producer.id, frame.sequence]))
    );
    const priorFrames = new Map(storedFrames.map(row => [`${row.producer_id}\u0000${row.sequence}`, row.payload]));
    const incomingFrames: { readonly frame: IntervalFrame; readonly payload: string }[] = [];
    const seenFrames = new Map<string, string>();
    let duplicateFrames = 0;
    for (const frame of frames) {
      const key = `${frame.producer.id}\u0000${frame.sequence}`;
      const payload = encodeIntervalFrame(frame);
      const previous = priorFrames.get(key) ?? seenFrames.get(key);
      if (previous !== undefined) {
        if (previous !== payload) return { ok: false, code: "event_conflict" };
        duplicateFrames += 1;
        continue;
      }
      seenFrames.set(key, payload);
      incomingFrames.push({ frame, payload });
    }
    let accepted = 0;
    let duplicate = 0;
    const incoming = received.filter(({ event }) => !prior.has(event.eventId));
    const removedThrough = admission?.removed_through ?? 0;
    if (incoming.some(({ event }) => event.atMs <= removedThrough)) return { ok: false, code: "expired_event" };
    duplicate = received.length - incoming.length + duplicateFrames;
    // Workers SQLite limits statements to 100 bindings; each event uses six.
    const eventsPerStatement = 16;
    const issues: IssueTally = new Map();
    for (let offset = 0; offset < incoming.length; offset += eventsPerStatement) {
      const batch = incoming.slice(offset, offset + eventsPerStatement);
      db.run(
        `INSERT INTO observe_external_events (event_id, service, received_at, event_at, provenance, payload) VALUES ${batch.map(() => "(?, ?, ?, ?, ?, ?)").join(", ")}`,
        ...batch.flatMap(({ event }) => [event.eventId, service, nowMs, event.atMs, PROVENANCE, encodeEvent(event)])
      );
      for (const { event, failure } of batch) {
        if (failure !== null) insertApplicationOccurrence(db, issues, event, failure, Math.min(event.atMs, nowMs));
        accepted += 1;
      }
    }
    flushIssues(db, issues);
    // Each frame row uses eight bindings; keep below the Workers SQLite limit of 100.
    const framesPerStatement = 12;
    for (let offset = 0; offset < incomingFrames.length; offset += framesPerStatement) {
      const batch = incomingFrames.slice(offset, offset + framesPerStatement);
      db.run(
        `INSERT INTO observe_interval_frames (service, producer_id, sequence, from_ms, to_ms, received_at, payload, payload_bytes) VALUES ${batch.map(() => "(?, ?, ?, ?, ?, ?, ?, ?)").join(", ")}`,
        ...batch.flatMap(({ frame, payload }) => [service, frame.producer.id, frame.sequence, frame.fromMs, frame.toMs, nowMs, payload, UTF8.encode(payload).byteLength])
      );
      accepted += batch.length;
    }
    if (producer !== undefined) recordProducer(db, service, producer, nowMs);
    return { ok: true, accepted, duplicate };
  });
}

export function readExternalEvents(db: SqlStatements, service: string, nowMs: number, filter: ExternalFilter = {}): ExternalRead {
  const { fromMs, toMs } = eventWindow(nowMs, filter.fromMs, filter.toMs);
  const limit = Math.min(Math.max(filter.limit ?? 1000, 1), 5000);
  const events: readonly ExternalEventRecord[] = db.rows<{ event_id: string; service: string; received_at: number; payload: string }>(
    "SELECT event_id, service, received_at, payload FROM observe_external_events WHERE service = ? AND event_at >= ? AND event_at <= ? ORDER BY event_at, event_id LIMIT ?",
    service, fromMs, toMs, limit
  ).map(row => ({
    eventId: row.event_id,
    service: row.service,
    receivedAtMs: row.received_at,
    provenance: PROVENANCE,
    event: JSON.parse(row.payload) as ExternalEvent
  }));
  const frames = filter.frames === false ? [] : readIntervalFrames(db, service, fromMs, toMs);
  return {
    events, removedThroughMs: db.rows<{ removed_through: number }>(REMOVED_THROUGH, service)[0]?.removed_through || null,
    ...(frames.length === 0 ? {} : { frames })
  };
}

/** The frames overlapping a window; with `boundaries`, also each lifetime's newest frame that ended before it. `table` holds a row for every frame. */
function frameSelection(table: "observe_interval_frames" | typeof FRAME_DIGEST_TABLE, columns: string, service: string, fromMs: number, toMs: number, boundaries: boolean): { readonly query: string; readonly params: SqlValue[] } {
  const selector = boundaries
    ? `(to_ms > ? AND from_ms < ?)
       OR (producer_id, sequence) IN (SELECT producer_id, MAX(sequence) FROM ${table} WHERE service = ? AND to_ms <= ? GROUP BY producer_id)`
    : "to_ms > ? AND from_ms < ?";
  return {
    query: `SELECT ${columns} FROM ${table} WHERE service = ? AND (${selector}) ORDER BY from_ms, producer_id, sequence`,
    params: boundaries ? [service, fromMs, toMs, service, fromMs] : [service, fromMs, toMs]
  };
}

export function readIntervalFrames(db: SqlStatements, service: string, fromMs: number, toMs: number, boundaries = false): readonly IntervalFrameRecord[] {
  const { query, params } = frameSelection("observe_interval_frames", "service, received_at, payload", service, fromMs, toMs, boundaries);
  return db.rows<{ service: string; received_at: number; payload: string }>(query, ...params).map(row => ({
    service: row.service, receivedAtMs: row.received_at, provenance: PROVENANCE, frame: JSON.parse(row.payload) as IntervalFrame
  }));
}

interface FrameDigestRow {
  readonly producer_id: string;
  readonly sequence: number;
  readonly from_ms: number;
  readonly to_ms: number;
  readonly digest: string;
}

/** The frames `readIntervalFrames` selects, reduced to what coverage and operation totals read, without parsing any stored frame. */
export function readFrameDigests(db: SqlStatements, service: string, fromMs: number, toMs: number, boundaries = false): readonly FrameDigestRecord[] {
  const { query, params } = frameSelection(FRAME_DIGEST_TABLE, "producer_id, sequence, from_ms, to_ms, digest", service, fromMs, toMs, boundaries);
  return db.rows<FrameDigestRow>(query, ...params).map(row => {
    const [startedAtMs, final, totalRecorded, totalFailed, overflowSeries, overflowCount, overflowFailed, operations] = JSON.parse(row.digest) as FrameDigestTuple;
    return {
      frame: {
        producer: { id: row.producer_id, startedAtMs }, sequence: row.sequence, fromMs: row.from_ms, toMs: row.to_ms, final: final === 1,
        totals: { recorded: totalRecorded, failed: totalFailed },
        series: operations.map(([operation, success, count, durationMsSum, durationMsMax]) => ({ operation, outcome: success === 1 ? "ok" : "failed", count, durationMsSum, durationMsMax })),
        overflow: { series: overflowSeries, count: overflowCount, failed: overflowFailed }
      }
    };
  });
}

export interface ExternalOperationTotals {
  readonly operation: string;
  readonly events: number;
  readonly failed: number;
  readonly durationMsSum: number;
  readonly durationMsMax: number;
  readonly firstAtMs: number;
  readonly lastAtMs: number;
}

export interface ExternalOperationsWindow {
  readonly fromMs: number;
  readonly toMs: number;
  readonly operations: readonly ExternalOperationTotals[];
  readonly frames?: FrameCoverageSummary;
}

/** An issue is live while its last occurrence is inside retention, whether or not any occurrence row survives; takes the cutoff as its one parameter. */
const ISSUE_LIVE = "i.occurrence_total IS NOT 0 AND COALESCE(i.last_seen_at, (SELECT MAX(o.observed_at) FROM observe_occurrences o WHERE o.fingerprint = i.fingerprint AND o.propagated = 0), 0) > ?";

interface IssueGroup {
  readonly fingerprint: string;
  readonly name: string;
  readonly operation: string | null;
  readonly frame: string | null;
}

/** What one ingest transaction adds to each issue, written once per issue when it ends. */
interface IssueTallyEntry {
  readonly group: IssueGroup;
  readonly created: boolean;
  readonly openedAt: number;
  count: number;
  firstAt: number;
  lastAt: number;
  state: IssueState;
  stateAt: number;
}

type IssueTally = Map<string, IssueTallyEntry>;

const RETAINED = "FROM observe_occurrences o WHERE o.fingerprint = observe_issues.fingerprint AND o.propagated = 0";
const RETAINED_TOTAL = `(SELECT COUNT(*) ${RETAINED})`;
const RETAINED_FIRST = `(SELECT MIN(o.observed_at) ${RETAINED})`;
const RETAINED_LAST = `(SELECT MAX(o.observed_at) ${RETAINED})`;

/**
 * Issue counters live on the issue row, so eviction and expiry of occurrence rows never lower them. The occurrence is stored by the caller;
 * this notes it in `issues` for `flushIssues`, and returns false when the issue table is full and the group has no row.
 */
function countOccurrence(db: SqlStatements, issues: IssueTally, group: IssueGroup, observedAt: number): boolean {
  let entry = issues.get(group.fingerprint);
  if (entry === undefined) {
    const issue = db.rows<{ state: IssueState; state_at: number }>("SELECT state, state_at FROM observe_issues WHERE fingerprint = ?", group.fingerprint)[0];
    if (issue === undefined) {
      const stored = db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_issues")[0]?.n ?? 0;
      let pending = 0;
      for (const item of issues.values()) if (item.created) pending++;
      if (stored + pending >= MAX_ISSUES) return false;
    }
    entry = { group, created: issue === undefined, openedAt: observedAt, count: 0, firstAt: observedAt, lastAt: observedAt, state: issue?.state ?? "open", stateAt: issue?.state_at ?? observedAt };
    issues.set(group.fingerprint, entry);
  }
  entry.count++;
  entry.firstAt = Math.min(entry.firstAt, observedAt);
  entry.lastAt = Math.max(entry.lastAt, observedAt);
  if (!entry.created && entry.state === "resolved" && observedAt > entry.stateAt) {
    db.run("UPDATE observe_issues SET state = 'open', state_at = ? WHERE fingerprint = ?", observedAt, group.fingerprint);
    entry.state = "open";
    entry.stateAt = observedAt;
  }
  return true;
}

/**
 * Writes each issue's tally with one statement. A new issue takes its starting counters from the occurrences retained for its fingerprint,
 * and counts_exact stays 1 only when those are exactly the ones this transaction counted: rows stored while the issue table was full,
 * or left by an issue row that expired, are not part of any counter, so the counters are lower bounds.
 */
function flushIssues(db: SqlStatements, issues: IssueTally): void {
  for (const { group, created, openedAt, count, firstAt, lastAt } of issues.values()) {
    if (created) {
      db.run(
        `INSERT INTO observe_issues (fingerprint, name, operation, frame, state, state_at, occurrence_total, first_seen_at, last_seen_at, counts_exact)
         SELECT ?, ?, ?, ?, 'open', ?, COUNT(*), MIN(observed_at), MAX(observed_at), COUNT(*) = ? FROM observe_occurrences WHERE fingerprint = ? AND propagated = 0`,
        group.fingerprint, group.name, group.operation, group.frame, openedAt, count, group.fingerprint
      );
    } else if (count !== 0) {
      db.run(
        `UPDATE observe_issues SET
           occurrence_total = CASE WHEN occurrence_total IS NULL THEN ${RETAINED_TOTAL} ELSE MAX(occurrence_total + ?, 0) END,
           first_seen_at = MIN(COALESCE(first_seen_at, ${RETAINED_FIRST}, ?), ?),
           last_seen_at = MAX(COALESCE(last_seen_at, ${RETAINED_LAST}, ?), ?)
         WHERE fingerprint = ?`,
        count, firstAt, firstAt, lastAt, lastAt, group.fingerprint
      );
    }
  }
}

function insertApplicationOccurrence(db: SqlStatements, issues: IssueTally, event: ExternalEvent, failure: ApplicationFailure, observedAt: number): boolean {
  const prepared = failure.prepared;
  const frames = prepared?.frames ?? [];
  const name = prepared?.name ?? failure.code;
  db.run(
    "INSERT INTO observe_occurrences (invocation_key, ordinal, fingerprint, observed_at, trace_id, version, has_stack, propagated, source, operation, name, message, frames) VALUES (?, 0, ?, ?, ?, ?, ?, 0, 'application', ?, ?, ?, ?)",
    failure.invocationKey, failure.fingerprint, observedAt, event.trace?.traceId ?? null, event.release, frames.length > 0 ? 1 : 0, event.operation, name, prepared?.message ?? null, formatFrames(frames)
  );
  return countOccurrence(db, issues, { fingerprint: failure.fingerprint, name, operation: event.operation, frame: representativeFrame(frames) }, observedAt);
}

export function cleanup(db: SqlStatements, nowMs: number): CleanupResult {
  const cutoff = nowMs - RETENTION_MS;
  return db.transaction(() => {
    const expiredOccurrences = count(db, "SELECT COUNT(*) AS n FROM observe_occurrences WHERE observed_at <= ?", cutoff);
    db.run("DELETE FROM observe_occurrences WHERE id IN (SELECT id FROM observe_occurrences WHERE observed_at <= ? ORDER BY observed_at LIMIT ?)", cutoff, CLEANUP_BATCH);
    db.run(`DELETE FROM observe_issues WHERE COALESCE(last_seen_at, ${RETAINED_LAST}, 0) <= ?`, cutoff);
    const expiredExternal = count(db, "SELECT COUNT(*) AS n FROM (SELECT 1 FROM observe_external_events WHERE received_at <= ? OR event_at <= ? LIMIT ?)", cutoff, cutoff, CLEANUP_BATCH + 1);
    db.run(
      "DELETE FROM observe_external_events WHERE (service, event_id) IN (SELECT service, event_id FROM observe_external_events WHERE received_at <= ? OR event_at <= ? LIMIT ?)",
      cutoff, cutoff, CLEANUP_BATCH
    );
    const expiredFrames = count(db, "SELECT COUNT(*) AS n FROM (SELECT 1 FROM observe_interval_frames WHERE received_at <= ? OR to_ms <= ? LIMIT ?)", cutoff, cutoff, CLEANUP_BATCH + 1);
    db.run(
      "DELETE FROM observe_interval_frames WHERE (service, producer_id, sequence) IN (SELECT service, producer_id, sequence FROM observe_interval_frames WHERE received_at <= ? OR to_ms <= ? LIMIT ?)",
      cutoff, cutoff, CLEANUP_BATCH
    );
    const expiredEvidence = count(db, "SELECT COUNT(*) AS n FROM (SELECT 1 FROM observe_event_evidence WHERE last_received_at <= ? OR last_event_at <= ? LIMIT ?)", cutoff, cutoff, CLEANUP_BATCH + 1);
    db.run(
      "DELETE FROM observe_event_evidence WHERE (service, producer_id) IN (SELECT service, producer_id FROM observe_event_evidence WHERE last_received_at <= ? OR last_event_at <= ? LIMIT ?)",
      cutoff, cutoff, CLEANUP_BATCH
    );
    const evictedExternal = evictExternalEvents(db, nowMs);
    const evictedFrames = evictIntervalFrames(db, nowMs);
    const expiredRollups = expireMinuteRollups(db, cutoff);
    db.run("DELETE FROM observe_ingest_windows WHERE window_start < ?", nowMs - 2 * RATE_LIMIT_WINDOW_MS);
    db.run("DELETE FROM observe_external_producers WHERE last_seen_at <= ?", cutoff);
    const evictedOccurrences = evictOccurrences(db);
    const deleted = Math.min(expiredOccurrences, CLEANUP_BATCH) + Math.min(expiredExternal, CLEANUP_BATCH) + Math.min(expiredFrames, CLEANUP_BATCH) + Math.min(expiredEvidence, CLEANUP_BATCH);
    return {
      deleted, evicted: evictedOccurrences + evictedExternal.removed + evictedFrames.removed,
      more: expiredOccurrences > CLEANUP_BATCH || expiredExternal > CLEANUP_BATCH || expiredFrames > CLEANUP_BATCH || expiredEvidence > CLEANUP_BATCH || evictedExternal.more || evictedFrames.more || expiredRollups.more
    };
  });
}

function evictOccurrences(db: SqlStatements): number {
  const excess = Math.min(count(db, "SELECT COUNT(*) AS n FROM observe_occurrences") - MAX_RETAINED_OCCURRENCES, CLEANUP_BATCH);
  if (excess > 0) db.run("DELETE FROM observe_occurrences WHERE id IN (SELECT id FROM observe_occurrences ORDER BY observed_at LIMIT ?)", excess);
  return Math.max(excess, 0);
}

const OLDEST_SOURCES = [
  "SELECT MIN(observed_at) AS at FROM observe_occurrences",
  "SELECT MIN(event_at) AS at FROM observe_external_events",
  "SELECT MIN(received_at) AS at FROM observe_external_events",
  "SELECT MIN(to_ms) AS at FROM observe_interval_frames",
  "SELECT MIN(received_at) AS at FROM observe_interval_frames",
  "SELECT MIN(last_event_at) AS at FROM observe_event_evidence",
  "SELECT MIN(last_received_at) AS at FROM observe_event_evidence"
] as const;

function oldestAt(db: SqlStatements): number | null {
  return db.rows<{ at: number | null }>(`SELECT MIN(at) AS at FROM (${OLDEST_SOURCES.join(" UNION ALL ")})`)[0]?.at ?? null;
}

export function nextCleanupAt(db: SqlStatements, nowMs: number, cleaned: CleanupResult): number | null {
  if (cleaned.more) return nowMs;
  const oldest = oldestAt(db);
  const expiries = [oldest === null ? null : oldest + RETENTION_MS, oldestMinuteRollupExpiryMs(db)].filter(at => at !== null);
  const expiry = expiries.length === 0 ? null : Math.min(...expiries);
  if (expiry === null) return null;
  return nearExternalCap(db) || nearIntervalFrameCap(db) ? nowMs + EXTERNAL_EVENT_CAP.protectedMs : Math.max(expiry, nowMs + CLEANUP_INTERVAL_MS);
}

function count(db: SqlStatements, query: string, ...params: SqlValue[]): number {
  return db.rows<{ n: number }>(query, ...params)[0]?.n ?? 0;
}

const KEYSET = /^(\d{1,16})\.([0-9a-f]{1,64})$/u;

function parseCursor(cursor: string | undefined): { at: number; key: string } | null {
  if (cursor === undefined) return null;
  const match = KEYSET.exec(cursor);
  if (match === null) throw new RangeError("invalid cursor");
  return { at: Number(match[1]), key: match[2] ?? "" };
}

function pageSize(limit: number | undefined): number {
  if (limit === undefined) return MAX_PAGE_SIZE;
  if (!Number.isInteger(limit) || limit < 1) throw new RangeError("invalid page size");
  return Math.min(limit, MAX_PAGE_SIZE);
}

function page<T>(rows: readonly T[], size: number, cursorOf: (row: T) => string): Page<T> {
  const items = rows.slice(0, size);
  const last = items.at(-1);
  return { items, next: rows.length > size && last !== undefined ? cursorOf(last) : null };
}

interface IssueRow {
  fingerprint: string; name: string; operation: string | null; frame: string | null; state: IssueState;
  occurrences: number; retained: number; exact: number; first_at: number; last_at: number; last_version: string | null; versions: number; first_version: string | null;
}

export function listIssues(db: SqlStatements, nowMs: number, filter: { readonly state?: IssueState; readonly introducedIn?: string; readonly fingerprint?: string; readonly cursor?: string; readonly limit?: number } = {}): Page<IssueSummary> {
  const cutoff = nowMs - RETENTION_MS;
  const size = pageSize(filter.limit);
  const cursor = parseCursor(filter.cursor);
  const rows = db.rows<IssueRow>(
    `SELECT i.fingerprint, i.name, i.operation, i.frame, i.state, COALESCE(i.occurrence_total, COUNT(o.id)) AS occurrences, COUNT(o.id) AS retained, i.counts_exact AS exact,
       COALESCE(i.first_seen_at, MIN(o.observed_at)) AS first_at, COALESCE(i.last_seen_at, MAX(o.observed_at)) AS last_at,
       COUNT(DISTINCT o.version) AS versions,
       (SELECT l.version FROM observe_occurrences l WHERE l.fingerprint = i.fingerprint AND l.propagated = 0 AND l.observed_at > ? ORDER BY l.observed_at DESC, l.id DESC LIMIT 1) AS last_version,
       (SELECT f.version FROM observe_occurrences f WHERE f.fingerprint = i.fingerprint AND f.propagated = 0 AND f.observed_at > ? ORDER BY f.observed_at, f.id LIMIT 1) AS first_version
     FROM observe_issues i LEFT JOIN observe_occurrences o ON o.fingerprint = i.fingerprint AND o.propagated = 0 AND o.observed_at > ?
     WHERE (? IS NULL OR i.state = ?) AND (? IS NULL OR i.fingerprint = ?)
     GROUP BY i.fingerprint
     HAVING i.occurrence_total IS NOT 0 AND COALESCE(i.last_seen_at, MAX(o.observed_at), 0) > ? AND (? IS NULL OR first_version = ?) AND (? IS NULL OR last_at < ? OR (last_at = ? AND i.fingerprint < ?))
     ORDER BY last_at DESC, i.fingerprint DESC LIMIT ?`,
    cutoff, cutoff, cutoff, filter.state ?? null, filter.state ?? null, filter.fingerprint ?? null, filter.fingerprint ?? null, cutoff, filter.introducedIn ?? null, filter.introducedIn ?? null,
    cursor?.at ?? null, cursor?.at ?? null, cursor?.at ?? null, cursor?.key ?? null, size + 1
  );
  const issues = rows.map(row => ({
    fingerprint: row.fingerprint, name: row.name, operation: row.operation, frame: row.frame, state: row.state,
    occurrences: row.occurrences, retainedOccurrences: row.retained, countExact: row.exact === 1, firstAtMs: row.first_at, lastAtMs: row.last_at, lastVersion: row.last_version, versions: row.versions,
    firstVersion: row.first_version
  }));
  return page(issues, size, issue => `${issue.lastAtMs}.${issue.fingerprint}`);
}

export function latestFrames(db: SqlStatements, nowMs: number, fingerprint: string): readonly StackFrame[] {
  const row = db.rows<{ frames: string }>(
    "SELECT frames FROM observe_occurrences WHERE fingerprint = ? AND propagated = 0 AND observed_at > ? ORDER BY observed_at DESC, id DESC LIMIT 1",
    fingerprint, nowMs - RETENTION_MS
  )[0];
  return row === undefined ? [] : readFrames(row.frames);
}

export function readIssue(db: SqlStatements, nowMs: number, fingerprint: string): IssueSummary | null {
  return listIssues(db, nowMs, { fingerprint, limit: 1 }).items[0] ?? null;
}

interface OccurrenceRow {
  id: number; invocation_key: string; trace_id: string | null; observed_at: number; version: string | null;
  source: OccurrenceSource; operation: string | null; name: string; message: string | null; frames: string;
}

const OCCURRENCE_COLUMNS = "id, invocation_key, trace_id, observed_at, version, source, operation, name, message, frames";

function occurrence(row: OccurrenceRow): Occurrence {
  return {
    id: row.id, invocationKey: row.invocation_key, traceId: row.trace_id, atMs: row.observed_at, version: row.version,
    source: row.source, operation: row.operation, name: row.name, message: row.message, frames: readFrames(row.frames)
  };
}

export function issueOccurrences(db: SqlStatements, nowMs: number, fingerprint: string, filter: { readonly cursor?: string; readonly limit?: number } = {}): Page<Occurrence> {
  const size = pageSize(filter.limit);
  const cursor = parseCursor(filter.cursor);
  const rows = db.rows<OccurrenceRow>(
    `SELECT ${OCCURRENCE_COLUMNS} FROM observe_occurrences
     WHERE fingerprint = ? AND propagated = 0 AND observed_at > ? AND (? IS NULL OR observed_at < ? OR (observed_at = ? AND id < ?))
     ORDER BY observed_at DESC, id DESC LIMIT ?`,
    fingerprint, nowMs - RETENTION_MS, cursor?.at ?? null, cursor?.at ?? null, cursor?.at ?? null, cursor === null ? null : Number.parseInt(cursor.key, 16), size + 1
  );
  return page(rows.map(occurrence), size, item => `${item.atMs}.${item.id.toString(16)}`);
}

export function setIssueState(db: SqlStatements, nowMs: number, fingerprint: string, state: IssueState): boolean {
  return db.transaction(() => {
    const visible = db.rows<{ one: number }>(`SELECT 1 AS one FROM observe_issues i WHERE i.fingerprint = ? AND ${ISSUE_LIVE}`, fingerprint, nowMs - RETENTION_MS).length > 0;
    if (visible) db.run("UPDATE observe_issues SET state = ?, state_at = ?, resolved_at = CASE WHEN ? = 'resolved' THEN ? ELSE resolved_at END WHERE fingerprint = ?", state, nowMs, state, nowMs, fingerprint);
    return visible;
  });
}

export function eventWindow(nowMs: number, fromMs: number | undefined, toMs: number | undefined): { fromMs: number; toMs: number } {
  const from = Math.max(fromMs ?? nowMs - RETENTION_MS, nowMs - RETENTION_MS);
  const to = Math.min(toMs ?? nowMs, nowMs);
  if (!Number.isSafeInteger(from) || !Number.isSafeInteger(to) || from >= to) throw new RangeError("invalid time window");
  return { fromMs: from, toMs: to };
}

/** Takes the retention cutoff as its one parameter. */
export const OPEN_ISSUES = `SELECT COUNT(*) AS n FROM observe_issues i WHERE i.state = 'open' AND ${ISSUE_LIVE}`;
