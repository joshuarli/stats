import { createServer, request } from "node:http";
import { decodeColumns, encodeColumns, isPresent, type ColumnView } from "../../../cloudflare/src/binary/columns.ts";

function sliceColumn(column: ColumnView, end: number | undefined, validity = column.validity): ColumnView {
  switch (column.type) {
    case "f64": return { ...column, validity, values: column.values.slice(0, end) };
    case "u64": return { ...column, validity, values: column.values.slice(0, end) };
    case "u8": return { ...column, validity, values: column.values.slice(0, end) };
  }
}

function retainValidity(validity: Uint8Array | null, rows: number): Uint8Array | null {
  if (validity === null) return null;
  const retained = validity.slice(0, Math.ceil(rows / 8));
  const partial = rows % 8;
  if (partial !== 0) retained[retained.length - 1]! &= (1 << partial) - 1;
  return retained;
}

export async function faultProxy(origin: string, mode: "body" | "missing-history" | "corrupt-history" = "body") {
  let altered = false;
  const server = createServer((incoming, outgoing) => {
    const target = new URL(incoming.url!, origin);
    const upstream = request(target, { method: incoming.method, headers: { ...incoming.headers, host: target.host } }, response => {
      const chunks: Buffer[] = [];
      response.on("error", error => outgoing.destroy(error));
      response.on("data", chunk => chunks.push(chunk));
      response.on("end", () => {
        let body = Buffer.concat(chunks);
        const headers = { ...response.headers };
        if (!altered && mode === "body" && response.statusCode === 200 && incoming.url === "/api/v1/capabilities") {
          altered = true;
          body = Buffer.from("{}");
          delete headers["content-encoding"];
          delete headers["transfer-encoding"];
          headers["content-length"] = String(body.length);
        }
        if (!altered && mode !== "body" && response.statusCode === 200 && incoming.url?.includes("/history?")) {
          try {
            const frame = decodeColumns(body);
            let corrupted = false;
            const tables = frame.tables.map(table => {
              if (table.rows < 2) throw new Error("history fault requires two rows");
              if (mode === "missing-history") return { ...table, rows: table.rows - 1, columns: table.columns.map(column => sliceColumn(column, -1, retainValidity(column.validity, table.rows - 1))) };
              return { ...table, columns: table.columns.map(column => {
                if (column.name !== "cpuCount" || column.type !== "f64" || !isPresent(column, 0)) return column;
                const original = column.values[0]!;
                const next = original + 1;
                if (next === original || !Number.isFinite(next)) return column;
                const values = column.values.slice();
                values[0] = next;
                corrupted = true;
                return { ...column, values };
              }) };
            });
            if (mode === "corrupt-history" && !corrupted) throw new Error("history corruption requires a present, mutable f64 cpuCount in the first row");
            body = Buffer.from(encodeColumns({ metadata: frame.metadata, tables }));
          } catch (error) {
            const diagnostic = Buffer.from(`history fault injection failed: ${error instanceof Error ? error.message : String(error)}`);
            outgoing.writeHead(502, { "content-type": "text/plain; charset=utf-8", "content-length": String(diagnostic.length) }).end(diagnostic);
            return;
          }
          altered = true;
          delete headers["content-encoding"];
          delete headers["transfer-encoding"];
          headers["content-length"] = String(body.length);
        }
        outgoing.writeHead(response.statusCode!, headers).end(body);
      });
    });
    upstream.on("error", error => outgoing.destroy(error));
    incoming.pipe(upstream);
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  if (address === null || typeof address === "string") throw new Error("proxy did not bind");
  return { origin: `http://127.0.0.1:${address.port}`, altered: () => altered, stop: () => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }) };
}
