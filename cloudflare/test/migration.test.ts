import { beforeEach, describe, expect, it } from "vitest";
import { migrate } from "../src/core/installation/schema";
import { openReceiver, type Receiver } from "./support/receiver.ts";

let receiver: Receiver;
beforeEach(() => { receiver = openReceiver(); });

function schemaVersion(): number {
  return receiver.exec<{ version: number }>("SELECT version FROM schema_version LIMIT 1")[0]!.version;
}

describe("schema migrations", () => {
  it("starts a fresh store at the current version", async () => {
    const version = schemaVersion();
    expect(version).toBe(16);
  });

  it("adds host system details to a store already at the previous version without touching its hosts", async () => {
    {
      receiver.exec("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('h_0123456789abcdef0123456789abcdef', 'kept', 'hash', 1)");
      receiver.exec("DROP TABLE host_system");
      receiver.exec("UPDATE schema_version SET version = 2");
      migrate(receiver.sql);
      expect(schemaVersion()).toBe(16);
      expect(receiver.exec("SELECT name FROM hosts")).toEqual([{ name: "kept" }]);
      expect(receiver.exec("SELECT version FROM host_history_versions")).toEqual([{ version: 0 }]);
      expect(receiver.exec("SELECT count(*) AS total FROM host_system")[0]!.total).toBe(0);
    }
  });

  it("adds the project tables to a version 3 store keeping its hosts and samples", async () => {
    {
            receiver.exec("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('h_0123456789abcdef0123456789abcdef', 'kept', 'hash', 1)");
      receiver.exec("INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, payload) VALUES ('h_0123456789abcdef0123456789abcdef', 'boot', '1', 1, 1, 1, 0, '{}')");
      receiver.exec("DROP TABLE project_samples");
      receiver.exec("DROP TABLE project_hours");
      receiver.exec("DROP TABLE collector_runs");
      receiver.exec("UPDATE schema_version SET version = 3");
      migrate(receiver.sql);
      expect(schemaVersion()).toBe(16);
      expect(receiver.exec("SELECT name FROM hosts")).toEqual([{ name: "kept" }]);
      expect(receiver.exec("SELECT count(*) AS total FROM samples")[0]!.total).toBe(1);
      const tables = receiver.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('project_samples', 'project_hours', 'collector_runs')").map(row => row.name).sort();
      expect(tables).toEqual(["collector_runs", "project_hours", "project_samples"]);
    }
  });

  it("drops project history that was weighted by the mismatched sample interval and keeps every other metric", async () => {
    {
            const before = 1793565000000;
      const after = 1793566000000;
      const metrics = ["worker.invocations", "worker.status.2xx", "worker.cpuMsMax", "route.GET /x.invocations", "r2.stuff-mynpm.ops.success", "r2.stuff-mynpm.storageBytes", "d1.queries", "d1.rowsWritten", "d1q.UPDATE t.rowsRead", "do.invocations", "probe.site.up"];
      for (const metric of metrics) {
        for (const at of [before, after]) {
          receiver.exec("INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES ('p', ?, ?, 1)", metric, at);
          receiver.exec("INSERT INTO project_hours (project, metric, hour_ms, value) VALUES ('p', ?, ?, 1)", metric, at);
        }
      }
      receiver.exec("UPDATE schema_version SET version = 4");
      migrate(receiver.sql);
      const kept = (table: string, column: string, at: number) =>
        receiver.exec<{ metric: string }>(`SELECT metric FROM ${table} WHERE ${column} = ? ORDER BY metric`, at).map(row => row.metric);
      for (const [table, column] of [["project_samples", "bucket_ms"], ["project_hours", "hour_ms"]] as const) {
        expect(kept(table, column, before)).toEqual(["do.invocations", "probe.site.up", "r2.stuff-mynpm.storageBytes", "worker.cpuMsMax"]);
        expect(kept(table, column, after)).toHaveLength(metrics.length);
      }
    }
  });

  it("applies missing migrations to a store created with the previous schema", async () => {
    {
      const indexes = receiver.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'index'");
      expect(indexes.map(row => row.name)).toContain("rollups_by_expiry");
      receiver.exec("DROP TABLE rollups");
      receiver.exec("DROP INDEX samples_by_received");
      receiver.exec("UPDATE schema_version SET version = 0");
      migrate(receiver.sql);
      expect(schemaVersion()).toBe(16);
      const objects = receiver.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE name IN ('rollups', 'samples_by_received', 'rollups_by_expiry')").map(row => row.name).sort();
      expect(objects).toEqual(["rollups", "rollups_by_expiry", "samples_by_received"]);
    }
  });

  it("adds the service tables to a version 7 store without touching its hosts", async () => {
    {
            receiver.exec("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('h_0123456789abcdef0123456789abcdef', 'kept', 'hash', 1)");
      receiver.exec("DROP TABLE service_deployments");
      receiver.exec("DROP TABLE services");
      receiver.exec("UPDATE schema_version SET version = 7");
      migrate(receiver.sql);
      expect(schemaVersion()).toBe(16);
      expect(receiver.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('services', 'service_deployments') ORDER BY name").map(row => row.name)).toEqual(["service_deployments", "services"]);
      expect(receiver.exec<{ name: string }>("SELECT name FROM pragma_table_info('services') WHERE name = 'ingest_token_hash'")).toEqual([{ name: "ingest_token_hash" }]);
      expect(receiver.exec("SELECT host_id, name, token_hash FROM hosts")).toEqual([{ host_id: "h_0123456789abcdef0123456789abcdef", name: "kept", token_hash: "hash" }]);
    }
  });

  it("adds the ingestion verifier to a version 8 service without changing its deploy verifier", async () => {
    {
            receiver.exec("DROP TABLE services");
      receiver.exec(`CREATE TABLE services (
        name TEXT PRIMARY KEY,
        token_hash TEXT NOT NULL,
        host_ids TEXT NOT NULL,
        health_url TEXT,
        unit TEXT,
        created_at_ms INTEGER NOT NULL
      ) STRICT`);
      receiver.exec("INSERT INTO services (name, token_hash, host_ids, health_url, unit, created_at_ms) VALUES ('legacy', 'deploy-verifier', '[]', NULL, NULL, 1)");
      receiver.exec("UPDATE schema_version SET version = 8");
      expect(() => receiver.exec("SELECT ingest_token_hash FROM services")).toThrow(/no such column/u);
      migrate(receiver.sql);
      expect(schemaVersion()).toBe(16);
      expect(receiver.exec("SELECT name, token_hash, ingest_token_hash FROM services")).toEqual([{ name: "legacy", token_hash: "deploy-verifier", ingest_token_hash: null }]);
    }
  });

  it("adds the pending hour table to a version 9 store keeping its hour rollups", async () => {
    {
            receiver.exec("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES ('h_0123456789abcdef0123456789abcdef', '1h', 3600000, 0, 1, '{}')");
      receiver.exec("DROP TABLE rollup_pending_hours");
      receiver.exec("UPDATE schema_version SET version = 9");
      migrate(receiver.sql);
      expect(schemaVersion()).toBe(16);
      expect(receiver.exec("SELECT count(*) AS total FROM rollup_pending_hours")[0]!.total).toBe(0);
      expect(receiver.exec("SELECT resolution, bucket_ms FROM rollups")).toEqual([{ resolution: "1h", bucket_ms: 3600000 }]);
    }
  });
});
