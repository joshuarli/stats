import { DatabaseSync } from "node:sqlite";
import type { SqlStatements, SqlValue } from "../../src/core/sql.ts";
import { initializeStore } from "../../src/observe/core/store.ts";

export interface TestDatabase extends SqlStatements {
  readonly db: DatabaseSync;
  failOnRun: ((query: string) => boolean) | null;
}

export function database(): TestDatabase {
  const store = wrap(new DatabaseSync(":memory:"));
  initializeStore(store);
  return store;
}

export function wrap(db: DatabaseSync): TestDatabase {
  let written = 0;
  const store: TestDatabase = {
    db,
    failOnRun: null,
    rows<T>(query: string, ...params: SqlValue[]): T[] {
      return db.prepare(query).all(...params) as T[];
    },
    run(query: string, ...params: SqlValue[]): void {
      if (store.failOnRun?.(query) === true) throw new Error("injected write failure");
      written += Number(db.prepare(query).run(...params).changes);
    },
    rowsWritten(): number {
      return written;
    },
    transaction<T>(fn: () => T): T {
      db.exec("BEGIN");
      try {
        const value = fn();
        db.exec("COMMIT");
        return value;
      } catch (error) {
        db.exec("ROLLBACK");
        throw error;
      }
    }
  };
  return store;
}

export const T0 = Date.UTC(2026, 10, 3, 12);
export const H = 3_600_000;
export const D = 24 * H;
