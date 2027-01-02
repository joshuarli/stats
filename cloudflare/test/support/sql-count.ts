import { DatabaseSync } from "node:sqlite";

/**
 * What the databases of one file have executed. `meter` is total_changes() reads, `control` is exec() calls (transaction control and DDL),
 * `transactions` the exec() calls that begin one, and `rows` the rows INSERT, UPDATE and DELETE statements changed
 * (the driver's count: rows a trigger changes are not included).
 */
export interface SqlCounts {
  prepares: number;
  statements: number;
  meter: number;
  control: number;
  transactions: number;
  rows: number;
}

export interface SqlCounter {
  /** Counts since the last reset, summed over the databases whose file the predicate accepts (all by default; an in-memory database has file ""). */
  counts(accept?: (file: string) => boolean): SqlCounts;
  reset(): void;
}

const METHODS = ["get", "all", "run", "iterate"] as const;
const emptyCounts = (): SqlCounts => ({ prepares: 0, statements: 0, meter: 0, control: 0, transactions: 0, rows: 0 });
let installed: SqlCounter | undefined;

/**
 * Counts every prepare and execution on DatabaseSync, by database file. Exact and repeatable: it counts calls, not time.
 * Shared by bench/sql-executions.ts and the self-observation budget test. It patches the prototype for the life of the process.
 */
export function installSqlCounter(): SqlCounter {
  if (installed !== undefined) return installed;
  const prototype = DatabaseSync.prototype as unknown as Record<"prepare" | "exec", unknown>;
  const prepare = Reflect.get(prototype, "prepare") as (this: DatabaseSync, sql: string) => Record<string, unknown>;
  const exec = Reflect.get(prototype, "exec") as (this: DatabaseSync, sql: string) => unknown;
  const files = new WeakMap<DatabaseSync, string>();
  const byFile = new Map<string, SqlCounts>();
  const countsOf = (db: DatabaseSync): SqlCounts => {
    let file = files.get(db);
    if (file === undefined) {
      file = String((prepare.call(db, "PRAGMA database_list").all as () => { file: string }[])()[0]?.file ?? "");
      files.set(db, file);
    }
    let counts = byFile.get(file);
    if (counts === undefined) byFile.set(file, counts = emptyCounts());
    return counts;
  };
  prototype.prepare = function (this: DatabaseSync, sql: string) {
    const counts = countsOf(this);
    counts.prepares += 1;
    const statement = prepare.call(this, sql);
    const meter = /total_changes/u.test(sql);
    for (const method of METHODS) {
      const original = (statement[method] as (...params: unknown[]) => unknown).bind(statement);
      statement[method] = (...params: unknown[]) => {
        if (meter) counts.meter += 1; else counts.statements += 1;
        const result = original(...params);
        if (method === "run") counts.rows += Number((result as { changes: number | bigint }).changes);
        return result;
      };
    }
    return statement;
  };
  prototype.exec = function (this: DatabaseSync, sql: string) {
    const counts = countsOf(this);
    counts.control += 1;
    if (/^\s*begin\b/iu.test(sql)) counts.transactions += 1;
    return exec.call(this, sql);
  };
  installed = {
    counts(accept = () => true) {
      const total = emptyCounts();
      for (const [file, counts] of byFile) if (accept(file)) for (const key of Object.keys(total) as (keyof SqlCounts)[]) total[key] += counts[key];
      return total;
    },
    reset() { byFile.clear(); }
  };
  return installed;
}
