import assert from "node:assert/strict";
import { test } from "node:test";
import { DatabaseSync, StatementSync } from "node:sqlite";
import { nodeSqlScopes } from "../../src/node/sql.ts";
import type { SqlDatabase, SqlScopes } from "../../src/core/sql.ts";

const TABLES = [
  "CREATE TABLE items (id INTEGER PRIMARY KEY, label TEXT NOT NULL UNIQUE, n INTEGER NOT NULL DEFAULT 0)",
  "CREATE TABLE audit (id INTEGER PRIMARY KEY, item INTEGER NOT NULL, what TEXT NOT NULL)",
  "CREATE TABLE plain (id INTEGER PRIMARY KEY, label TEXT NOT NULL UNIQUE)"
];
const TRIGGERS = [
  "CREATE TRIGGER items_inserted AFTER INSERT ON items BEGIN INSERT INTO audit (item, what) VALUES (new.id, 'insert'); END",
  "CREATE TRIGGER items_deleted AFTER DELETE ON items BEGIN INSERT INTO audit (item, what) VALUES (old.id, 'delete'); INSERT INTO audit (item, what) VALUES (old.id, 'delete-again'); END"
];

/** Where the triggers come from: none, the schema the adapter opens on, or a statement run through the adapter. */
type Triggers = "none" | "at open" | "through the adapter";

function open(triggers: Triggers): { db: DatabaseSync; scopes: SqlScopes } {
  const db = new DatabaseSync(":memory:");
  for (const table of TABLES) db.exec(table);
  if (triggers === "at open") for (const trigger of TRIGGERS) db.exec(trigger);
  const scopes = nodeSqlScopes(db);
  if (triggers === "through the adapter") {
    const sql = scopes.open();
    for (const trigger of TRIGGERS) sql.run(trigger);
  }
  return { db, scopes };
}

/** The reference: rows changed by each statement, read as total_changes() deltas around it outside the adapter. */
class Reference {
  readonly db: DatabaseSync;
  written = 0;
  constructor(db: DatabaseSync) { this.db = db; }
  private total(): number { return Number((this.db.prepare("SELECT total_changes() AS n").get() as { n: number | bigint }).n); }
  around(fn: () => void): void {
    const before = this.total();
    try { fn(); } finally { this.written += this.total() - before; }
  }
}

interface Step {
  /** The statement's rows are only countable by reading the meter. */
  readonly returning: boolean;
  readonly run: (sql: SqlDatabase, owner: string) => void;
}

const STEPS: readonly Step[] = [
  { returning: false, run: (sql, o) => sql.run("INSERT INTO items (label, n) VALUES (?, ?), (?, ?), (?, ?)", `${o}a`, 1, `${o}b`, 2, `${o}c`, 3) },
  { returning: false, run: (sql, o) => sql.run("INSERT OR IGNORE INTO items (label, n) VALUES (?, ?)", `${o}a`, 9) },
  { returning: false, run: (sql, o) => sql.run("INSERT INTO items (label, n) VALUES (?, 1) ON CONFLICT (label) DO UPDATE SET n = n + 1", `${o}b`) },
  { returning: false, run: (sql, o) => sql.run("UPDATE items SET n = n + 10 WHERE label LIKE ? AND n < ?", `${o}%`, 100) },
  { returning: false, run: sql => sql.run("UPDATE items SET n = 0 WHERE label = ?", "missing") },
  { returning: false, run: sql => { sql.rows("SELECT * FROM items"); } },
  { returning: false, run: sql => { sql.each("SELECT * FROM items", [], () => {}); } },
  { returning: true, run: (sql, o) => { sql.rows("DELETE FROM items WHERE label = ? RETURNING 1", `${o}c`); } },
  { returning: false, run: (sql, o) => sql.run("DELETE FROM items WHERE label LIKE ? AND label <> ?", `${o}%`, `${o}a`) },
  { returning: false, run: (sql, o) => sql.run("INSERT INTO items (label) VALUES (?)", `${o}d`) },
  { returning: false, run: (sql, o) => sql.run("DELETE FROM items WHERE label LIKE ?", `${o}%`) },
  { returning: false, run: (sql, o) => sql.run("INSERT INTO plain (label) VALUES (?), (?)", `${o}x`, `${o}y`) },
  { returning: false, run: (sql, o) => sql.run("DELETE FROM plain WHERE label = ?", `${o}x`) }
];

for (const triggers of ["none", "at open", "through the adapter"] as const) {
  await test(`scopes interleaved across awaits keep their own rows written, triggers ${triggers}`, async () => {
    const { db, scopes } = open(triggers);
    try {
      const sqls = [scopes.open(), scopes.open(), scopes.open()];
      const references = sqls.map(() => new Reference(db));
      // Every await yields to the other scopes, so each scope's statements interleave with theirs.
      await Promise.all(sqls.map(async (sql, index) => {
        for (const step of STEPS) {
          await Promise.resolve();
          references[index]!.around(() => { step.run(sql, `s${index}-`); });
        }
      }));
      assert.deepEqual(sqls.map(sql => sql.rowsWritten()), references.map(reference => reference.written));
      assert.deepEqual(sqls.map(sql => sql.total().written), references.map(reference => reference.written));
      assert.ok(references.every(reference => reference.written > 0));
      const audited = Number((db.prepare("SELECT COUNT(*) AS n FROM audit").get() as { n: number }).n);
      assert.equal(audited > 0, triggers !== "none");
    } finally {
      db.close();
    }
  });
}

/** Counts SELECT total_changes() executions made while `fn` runs. */
function meterReads(fn: () => void): number {
  const prototype = StatementSync.prototype as unknown as Record<"get", unknown>;
  const get = Reflect.get(prototype, "get") as (this: StatementSync, ...params: unknown[]) => unknown;
  let reads = 0;
  Reflect.set(prototype, "get", function (this: StatementSync, ...params: unknown[]) {
    if (/total_changes/u.test(this.sourceSQL)) reads += 1;
    return get.apply(this, params);
  });
  try { fn(); } finally { Reflect.set(prototype, "get", get); }
  return reads;
}

await test("only statements that can change rows beyond their own count read the row-count meter", () => {
  const { db } = open("none");
  try {
    const sql = nodeSqlScopes(db).open();
    const plain = (): void => sql.run("INSERT INTO plain (label) VALUES (?)", `p${Math.random()}`);
    assert.equal(meterReads(() => { for (const step of STEPS.filter(step => !step.returning)) step.run(sql, "s-"); }), 0, "no triggers");
    // A statement whose changed rows only the meter can count reads it before and after.
    assert.equal(meterReads(() => { sql.rows("DELETE FROM items RETURNING 1"); }), 2);
    for (const trigger of TRIGGERS) sql.run(trigger);
    assert.equal(meterReads(plain), 0, "a table without triggers beside tables with them");
    assert.equal(meterReads(() => { sql.run("INSERT INTO items (label) VALUES (?)", "x"); }), 2, "a table with triggers");
    sql.run("CREATE TRIGGER plain_inserted AFTER INSERT ON plain BEGIN INSERT INTO audit (item, what) VALUES (new.id, 'plain'); END");
    assert.equal(meterReads(plain), 2, "a trigger created through the adapter takes effect at once");
    const before = sql.rowsWritten();
    plain();
    assert.equal(sql.rowsWritten() - before, 2);
    sql.run("ALTER TABLE plain RENAME TO renamed");
    assert.equal(meterReads(() => { sql.run("INSERT INTO renamed (label) VALUES (?)", "after-rename"); }), 2, "a trigger follows its renamed table");
  } finally {
    db.close();
  }
});
