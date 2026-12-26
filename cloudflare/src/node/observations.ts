import { createHash } from "node:crypto";
import { mkdirSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import type { Clock } from "../core/ports.ts";
import type { SqlStatements, SqlValue } from "../core/sql.ts";
import type { ServiceLifecycle } from "../core/installation/services.ts";
import type { ServiceExpectation } from "../observe/application/incident.ts";
import { GROUPING_VERSION } from "../observe/core/grouping.ts";
import { createObserveService, type MaintainedService } from "../observe/core/service.ts";
import { initializeStore } from "../observe/core/store.ts";
import { SERVICE_SLUG, type ExternalEvent, type IntervalFrame, type ProducerPackage } from "../observe/ingest/model.ts";
import { TimerScheduler } from "./ports.ts";
import { checkpointSqlite, configureSqlite, scheduleCheckpoint } from "./sqlite-policy.ts";
import type { NodeRuntime } from "./runtime.ts";
import { nodeSqlScopes } from "./sql.ts";

const MAX_OPEN_STORES = 256;
const MAINTENANCE_MS = 3_600_000;
const DRAIN_PASSES_PER_COMMIT = 50;
const DRAIN_CACHE_SIZE = -65_536;

export class NodeObservations {
  private readonly stores = new Map<string, { db: DatabaseSync; sql: SqlStatements; service: MaintainedService; stopCheckpoint: () => void }>();
  private readonly scheduler: TimerScheduler;
  private readonly directory: string;

  private readonly legacy: DatabaseSync;
  private readonly clock: Clock;
  private readonly runtime: NodeRuntime | undefined;

  constructor(legacy: DatabaseSync, path: string, clock: Clock, runtime?: NodeRuntime) {
    this.legacy = legacy;
    this.clock = clock;
    this.runtime = runtime;
    this.directory = `${path}.observe`;
    mkdirSync(this.directory, { recursive: true, mode: 0o700 });
    this.scheduler = new TimerScheduler(clock, async () => this.maintain(), error => {
      console.error(JSON.stringify({ event: "observe_cleanup_failed", name: error instanceof Error ? error.name : typeof error }));
      void this.scheduler.at(clock.now() + MAINTENANCE_MS);
    }, ms => { for (const name of this.stores.keys()) this.runtime?.retention(`observe:${name}`, ms); });
    try {
      for (const file of readdirSync(this.directory)) {
        if (file.endsWith(".sqlite") && SERVICE_SLUG.test(file.slice(0, -7))) this.forService(file.slice(0, -7));
      }
      for (const row of legacy.prepare("SELECT DISTINCT service FROM observe_external_events").all() as { service: string }[]) {
        if (SERVICE_SLUG.test(row.service)) this.forService(row.service);
      }
      this.maintain();
    } catch (error) {
      this.close();
      throw error;
    }
  }

  forService(name: string): MaintainedService {
    if (!SERVICE_SLUG.test(name)) throw new RangeError("invalid observation service");
    const prior = this.stores.get(name);
    if (prior !== undefined) return prior.service;
    if (this.stores.size >= MAX_OPEN_STORES) throw new RangeError("Node supports at most 256 observation stores");
    const path = join(this.directory, `${name}.sqlite`);
    const db = new DatabaseSync(path);
    try {
      configureSqlite(db);
      const sql = nodeSqlScopes(db, this.runtime?.database(`observe:${name}`, path)).open();
      initializeStore(sql);
      this.migrate(db, name);
      const maintained = createObserveService(sql, { now: () => this.clock.now(), databaseBytes: () => sql.databaseBytes() });
      const requireOwner = (service: string): void => { if (service !== name) throw new RangeError("observation service does not own this store"); };
      const service: MaintainedService = {
        ...maintained,
        ingestExternal: (service, events, frames?: readonly IntervalFrame[], producer?: ProducerPackage) => { requireOwner(service); return maintained.ingestExternal(name, events, frames, producer); },
        externalProducers: service => { requireOwner(service); return maintained.externalProducers(name); },
        incident: service => { requireOwner(service); return maintained.incident(name, this.expectation(name)); },
        external: (service, filter) => { requireOwner(service); return maintained.external(name, filter); },
        externalOperations: (service, filter) => { requireOwner(service); return maintained.externalOperations(name, filter); },
        workloads: (service, query) => { requireOwner(service); return maintained.workloads(name, query); }
      };
      const stopCheckpoint = scheduleCheckpoint(db, result => this.runtime?.checkpoint(`observe:${name}`, result));
      this.stores.set(name, { db, sql, service, stopCheckpoint });
      void this.scheduler.at(this.clock.now());
      return service;
    } catch (error) {
      db.close();
      throw error;
    }
  }

  private expectation(service: string): ServiceExpectation {
    try {
      const row = this.legacy.prepare("SELECT * FROM services WHERE name = ?").get(service) as { expected_producers: number | null; lifecycle?: ServiceLifecycle } | undefined;
      return row === undefined ? {} : { expectedProducers: row.expected_producers, finite: row.lifecycle === "finite" };
    } catch {
      return {};
    }
  }

  private migrate(target: DatabaseSync, name: string): void {
    target.exec("CREATE TABLE IF NOT EXISTS node_observe_migration (id INTEGER PRIMARY KEY CHECK (id = 1))");
    if (target.prepare("SELECT id FROM node_observe_migration").get() !== undefined) return;
    const exists = this.legacy.prepare("SELECT name FROM sqlite_master WHERE name = 'observe_external_events'").get();
    target.exec("BEGIN IMMEDIATE");
    try {
      if (exists !== undefined) {
        const copy = (table: string, rows: Record<string, SqlValue>[]): void => {
          for (const row of rows) {
            const columns = Object.keys(row);
            target.prepare(`INSERT OR IGNORE INTO ${table} (${columns.join(",")}) VALUES (${columns.map(() => "?").join(",")})`).run(...columns.map(column => row[column]!));
          }
        };
        const events = this.legacy.prepare("SELECT * FROM observe_external_events WHERE service = ?").all(name) as Record<string, SqlValue>[];
        copy("observe_external_events", events);
        const fingerprints = new Set<string>();
        for (const row of events) {
          const event = JSON.parse(String(row["payload"])) as ExternalEvent;
          if (event.error === undefined) continue;
          fingerprints.add(createHash("sha256").update([GROUPING_VERSION, "application", name, event.operation, event.error.code].join("\u0000")).digest("hex"));
        }
        for (const fingerprint of fingerprints) {
          copy("observe_issues", this.legacy.prepare("SELECT * FROM observe_issues WHERE fingerprint = ?").all(fingerprint) as Record<string, SqlValue>[]);
          copy("observe_occurrences", this.legacy.prepare("SELECT * FROM observe_occurrences WHERE fingerprint = ? AND source = 'application'").all(fingerprint) as Record<string, SqlValue>[]);
        }
        copy("observe_ingest_windows", this.legacy.prepare("SELECT * FROM observe_ingest_windows WHERE service = ?").all(name) as Record<string, SqlValue>[]);
      }
      target.exec("INSERT INTO node_observe_migration VALUES (1); COMMIT");
    } catch (error) {
      target.exec("ROLLBACK");
      throw error;
    }
  }

  drain(): { service: string; passes: number; deleted: number; evicted: number }[] {
    const report = [];
    for (const [name, { db, sql, service }] of this.stores) {
      let passes = 0, deleted = 0, evicted = 0, more = true;
      const cache = Number(db.prepare("PRAGMA cache_size").get()!["cache_size"]);
      db.exec(`PRAGMA synchronous = NORMAL; PRAGMA cache_size = ${DRAIN_CACHE_SIZE}`);
      try {
        while (more) {
          sql.transaction(() => {
            for (let pass = 0; pass < DRAIN_PASSES_PER_COMMIT && more; pass++) {
              const { cleaned } = service.cleanup();
              passes += 1; deleted += cleaned.deleted; evicted += cleaned.evicted; more = cleaned.more;
            }
          });
          checkpointSqlite(db);
        }
      } finally {
        db.exec(`PRAGMA synchronous = FULL; PRAGMA cache_size = ${cache}`);
      }
      report.push({ service: name, passes, deleted, evicted });
    }
    return report;
  }

  private maintain(): void {
    let next = this.clock.now() + MAINTENANCE_MS;
    for (const [name, { service }] of this.stores) {
      try {
        const result = service.cleanup();
        if (result.nextAtMs !== null) next = Math.min(next, result.nextAtMs);
      } catch (error) {
        // One store that cannot remove its old rows, for example on a full disk, must not stop the others or the server's start.
        console.error(JSON.stringify({ event: "observe_cleanup_failed", service: name, name: error instanceof Error ? error.name : typeof error }));
      }
    }
    void this.scheduler.at(next);
  }

  close(): void {
    this.scheduler.stop();
    for (const { db, stopCheckpoint } of this.stores.values()) { stopCheckpoint(); db.close(); }
    this.stores.clear();
  }
}
