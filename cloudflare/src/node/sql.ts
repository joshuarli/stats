import { DatabaseSync, type StatementResultingChanges, type StatementSync } from "node:sqlite";
import type { SqlObservation } from "./runtime.ts";
import { SqlMeter, type SqlDatabase, type SqlRows, type SqlScopes, type SqlValue } from "../core/sql.ts";

/** How a statement's rows changed are known: not at all (it cannot write), from the driver's result, or from total_changes() read around it. */
type Metering = "none" | "result" | "delta";

const SELECT = /^\s*select\b/iu;
const DML_TARGET = /^\s*(?:insert(?:\s+or\s+\w+)?\s+into|replace\s+into|update(?:\s+or\s+\w+)?|delete\s+from)\s+(?:\w+\.)?["`[]?(\w+)/iu;
const SCHEMA_CHANGE = /\b(?:trigger|alter)\b/iu;
const TRIGGER_TABLES = "SELECT tbl_name FROM sqlite_schema WHERE type = 'trigger' UNION SELECT tbl_name FROM sqlite_temp_schema WHERE type = 'trigger'";

class Connection {
  readonly db: DatabaseSync;
  private readonly totalChanges: StatementSync;
  private depth = 0;
  /**
   * Lowercased tables with triggers, or undefined once a trigger or table was changed through the adapter. A trigger
   * changes rows beyond its statement's own count, which only total_changes() sees. Triggers created through another
   * handle after the adapter opened are not seen.
   */
  private triggered: ReadonlySet<string> | undefined;
  readonly observation: SqlObservation | undefined;

  constructor(db: DatabaseSync, observation?: SqlObservation) {
    this.db = db;
    this.observation = observation;
    this.totalChanges = db.prepare("SELECT total_changes() AS changes");
    this.triggered = this.triggerTables();
  }

  changes(): number {
    return Number((this.totalChanges.get() as { changes: number | bigint }).changes);
  }

  private triggerTables(): ReadonlySet<string> {
    return new Set((this.db.prepare(TRIGGER_TABLES).all() as { tbl_name: string }[]).map(row => row.tbl_name.toLowerCase()));
  }

  /** `ownCount` is true for run(), whose result reports the rows an INSERT, UPDATE or DELETE changed in its table. */
  metering(query: string, ownCount: boolean): Metering {
    if (SELECT.test(query)) return "none";
    const table = ownCount ? DML_TARGET.exec(query)?.[1]?.toLowerCase() : undefined;
    if (table !== undefined) return (this.triggered ??= this.triggerTables()).has(table) ? "delta" : "result";
    if (SCHEMA_CHANGE.test(query)) this.triggered = undefined;
    return "delta";
  }

  measure<T>(kind: "statement" | "transaction", fn: () => T): T {
    return this.observation === undefined ? fn() : this.observation.measure(kind, fn);
  }

  transaction<T>(fn: () => T): T {
    return this.measure("transaction", () => this.transact(fn));
  }

  private transact<T>(fn: () => T): T {
    const savepoint = `nested_${this.depth}`;
    this.db.exec(this.depth === 0 ? "BEGIN IMMEDIATE" : `SAVEPOINT ${savepoint}`);
    this.depth += 1;
    let value: T;
    try {
      value = fn();
    } catch (error) {
      this.depth -= 1;
      this.db.exec(this.depth === 0 ? "ROLLBACK" : `ROLLBACK TO ${savepoint}; RELEASE ${savepoint}`);
      throw error;
    }
    this.depth -= 1;
    this.db.exec(this.depth === 0 ? "COMMIT" : `RELEASE ${savepoint}`);
    return value;
  }

  bytes(): number {
    const pages = (this.db.prepare("PRAGMA page_count").get() as { page_count: number | bigint }).page_count;
    const size = (this.db.prepare("PRAGMA page_size").get() as { page_size: number | bigint }).page_size;
    return Number(pages) * Number(size);
  }
}

/**
 * node:sqlite reports no rows read, and counts table rows changed without index rows,
 * so `read` stays 0 and `written` counts rows changed, trigger-made changes included. Neither is a billing figure.
 */
class NodeSql implements SqlDatabase {
  private readonly connection: Connection;
  private readonly meter = new SqlMeter();

  constructor(connection: Connection) {
    this.connection = connection;
  }

  rows<T>(query: string, ...params: SqlValue[]): T[] {
    return this.metered(query, undefined, () => this.connection.db.prepare(query).all(...params) as T[]);
  }

  each<T>(query: string, params: readonly SqlValue[], visit: (row: T) => void): void {
    this.metered(query, undefined, () => { for (const row of this.connection.db.prepare(query).iterate(...params)) visit(row as T); });
  }

  run(query: string, ...params: SqlValue[]): void {
    this.metered(query, result => Number(result.changes), () => this.connection.db.prepare(query).run(...params));
  }

  /** A statement runs to completion synchronously, so the rows it changed belong to this scope however scopes interleave across awaits. */
  private metered<T>(query: string, ownCount: ((result: StatementResultingChanges) => number) | undefined, execute: () => T): T {
    const metering = this.connection.metering(query, ownCount !== undefined);
    const before = metering === "delta" ? this.connection.changes() : 0;
    let written = 0;
    try {
      const value = this.connection.measure("statement", execute);
      if (metering === "result") written = ownCount?.(value as StatementResultingChanges) ?? 0;
      return value;
    } finally {
      if (metering === "delta") written = this.connection.changes() - before;
      this.meter.record(0, written);
    }
  }

  transaction<T>(fn: () => T): T {
    return this.connection.transaction(fn);
  }

  rowsWritten(): number {
    return this.meter.rowsWritten();
  }

  total(): SqlRows {
    return this.meter.total();
  }

  databaseBytes(): number {
    return this.connection.bytes();
  }
}

export function nodeSqlScopes(db: DatabaseSync, observation?: SqlObservation): SqlScopes {
  const connection = new Connection(db, observation);
  return { open: () => new NodeSql(connection) };
}
