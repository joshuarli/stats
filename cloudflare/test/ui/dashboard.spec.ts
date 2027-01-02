import { expect, test, type Page } from "./fixtures";
import { fulfillHistory } from "./history-route";

function omit(value: object, key: string): object {
  return Object.fromEntries(Object.entries(value).filter(([name]) => name !== key));
}

const hostId = "h_0123456789abcdef0123456789abcdef";
const now = Date.now();

function summary(range: string, empty = false, accelerator = false) {
  const length = empty ? 0 : 12;
  const step = range === "30d" ? 3_600_000 : range === "7d" ? 60_000 : 15_000;
  return {
    hostId, range, kind: "summary", fromMs: now - step * length, toMs: now,
    resolution: range === "30d" ? "1h" : range === "7d" ? "1m" : "raw", stepMs: step,
    points: Array.from({ length }, (_, index) => ({
      atMs: now - (length - index) * step,
      coverageMs: step,
      partial: false,
      uptimeMs: 3_600_000 + index * step,
      cpuCount: 32,
      cpu: { user: index >= 8 ? 93 : 8 + index, system: 3, idle: 80, iowait: 1, steal: 0 },
      load: { one: 0.4 + index / 100, five: 0.5, fifteen: 0.6 },
      mem: { total: 8_589_934_592, available: 4_294_967_296 - index * 1_000_000, swapUsed: 0, swapInBytesPerSec: 4096 * index, swapOutBytesPerSec: 8192 },
      psi: { cpu: { some10: 1.2, some60: 0.8, some300: 0.4 }, memory: { some10: 0.1, some60: 0.05, some300: 0.02, full10: 0.05, full60: 0.03, full300: 0.01 }, io: { some10: 0.3, some60: 0.2, some300: 0.1 } },
      ...(accelerator ? { gpu: { busyPct: 20 + index }, power: { gpuWatts: 0.6 + index / 10, ...(index % 4 === 0 ? { systemWatts: 14.8 } : {}) } } : {})
    }))
  };
}

function disks(range: string, empty = false, latency = false) {
  return { hostId, range, kind: "disks", fromMs: now - 3_600_000, toMs: now, resolution: "raw", stepMs: 15_000, series: empty ? [] : [{ id: "8:0", name: "sda", points: Array.from({ length: 6 }, (_, index) => ({ atMs: now - (6 - index) * 15_000, readBytesPerSec: 1_000_000 + index * 1000, writeBytesPerSec: 500_000, readsPerSec: 20, writesPerSec: 10, busyPct: 4, ...(latency ? { readLatencyMs: 0.5, writeLatencyMs: 260, queueDepth: 2.5 } : {}) })) }] };
}

function nets(range: string, empty = false) {
  return { hostId, range, kind: "nets", fromMs: now - 3_600_000, toMs: now, resolution: "raw", stepMs: 15_000, series: empty ? [] : [{ id: "eth0", points: Array.from({ length: 6 }, (_, index) => ({ atMs: now - (6 - index) * 15_000, rxBytesPerSec: 200_000 + index * 1000, txBytesPerSec: 100_000, rxPacketsPerSec: 100, txPacketsPerSec: 80, rxDropsPerSec: 0, txDropsPerSec: 0, rxErrorsPerSec: 0, txErrorsPerSec: 0 })) }] };
}

function manyNets(range: string) {
  const ids = ["eth0", ...Array.from({ length: 12 }, (_, index) => `veth${index.toString(16).padStart(7, "0")}`), "veth-drops"];
  return { hostId, range, kind: "nets", fromMs: now - 3_600_000, toMs: now, resolution: "raw", stepMs: 15_000, series: ids.map((id, device) => ({ id, points: Array.from({ length: 6 }, (_, index) => ({ atMs: now - (6 - index) * 15_000, rxBytesPerSec: device === 0 ? 2_000_000 : device === ids.length - 1 ? 0 : 1_000 * (ids.length - device), txBytesPerSec: 100, rxPacketsPerSec: 100, txPacketsPerSec: 80, rxDropsPerSec: device === ids.length - 1 ? 1 : 0, txDropsPerSec: 0, rxErrorsPerSec: 0, txErrorsPerSec: 0 })) })) };
}

function filesystems(range: string, empty = false) {
  return { hostId, range, kind: "filesystems", fromMs: now - 3_600_000, toMs: now, resolution: "raw", stepMs: 15_000, series: empty ? [] : [{ id: "/", points: [{ atMs: now - 15_000, total: 100_000_000_000, available: 40_000_000_000 }, { atMs: now, total: 100_000_000_000, available: 39_000_000_000 }] }] };
}

function block(range: string, empty = false) {
  return { hostId, range, kind: "block", fromMs: now - 3_600_000, toMs: now, resolution: "raw", stepMs: 15_000, series: empty ? [] : [{ id: "block", points: [{ atMs: now - 15_000, count: 110, totalUs: 600_000, minUs: 1_500, maxUs: 45_000, p50Us: 5_000, p95Us: 25_000, p99Us: 45_000 }, { atMs: now, count: 90, totalUs: 500_000, minUs: 1_200, maxUs: 40_000, p50Us: 4_000, p95Us: 20_000, p99Us: 40_000 }] }] };
}

const projectCollector = { fresh: { lastRunAtMs: now - 60_000, lastSuccessAtMs: now - 60_000, lastError: null, stale: false }, stale: { lastRunAtMs: now - 20 * 60_000, lastSuccessAtMs: now - 20 * 60_000, lastError: null, stale: true } } as const;

const probeTargets = [{ name: "crates", url: "https://crates.example.com/" }, { name: "npm", url: "https://npm.example.com/" }];

const PROJECT_BUCKETS = ["stuff-mycrates", "stuff-mynpm", "stuff-mypypi"];

const NAMESPACES = ["b25c2595ba784bb1bd51a87a3e87c62b"];

const DATABASES = ["9870c4da-3758-4f0c-ab6d-2372eb34009b"];

function projects(collector: keyof typeof projectCollector, withProbes: boolean, buckets: readonly string[], durableObjectNamespaces: readonly string[], d1Databases: readonly string[]) {
  return [{
    id: "stuff", name: "stuff", worker: "stuff", workerBilling: "requests-and-cpu", buckets, durableObjectNamespaces, d1Databases, probes: withProbes ? probeTargets : [],
    collector: projectCollector[collector],
    latestDeployment: { status: "available", deployment: deploymentHistory().deployments[0], versions: deploymentHistory().versions }
  }];
}

const PROJECT_STEP = 300_000;
const PROJECT_POINTS = 12;

interface ProjectWindow {
  readonly fromMs: number;
  readonly toMs: number;
  readonly scale: number;
}

function projectHistory(kind: string, range: string, spike: boolean, probeDown: boolean, buckets: readonly string[], objectStorageBytes: number | null, window?: ProjectWindow, missingD1Written = false, partialWorkerCpu = false, partialR2Storage = false, missingD1Storage = false) {
  const fromMs = window === undefined ? now - PROJECT_POINTS * PROJECT_STEP : Math.floor(window.fromMs / PROJECT_STEP) * PROJECT_STEP;
  const toMs = window?.toMs ?? now;
  const points = Math.max(1, Math.ceil((toMs - fromMs) / PROJECT_STEP));
  const base = window === undefined ? { projectId: "stuff", range, fromMs, toMs, stepMs: PROJECT_STEP } : { projectId: "stuff", fromMs, toMs, stepMs: PROJECT_STEP };
  const scale = window?.scale ?? (range === "24h" ? 2 : 1);
  if (kind === "collector") {
    return { ...base, kind, runs: Array.from({ length: points }, (_, index) => ({ atMs: fromMs + index * PROJECT_STEP, ok: true, detail: "ok", rowsRead: 4_000_000, durationMs: 900 })) };
  }
  const column = (value: (index: number) => number | null) => Array.from({ length: points }, (_, index) => value(index));
  const hot = (index: number) => spike && window === undefined && index >= points - 4;
  if (kind === "worker") {
    return {
      ...base, kind,
      series: [
        { metric: "worker.invocations", values: column(() => 1000 * scale) },
        { metric: "worker.cpuMsSum", values: column(index => (partialWorkerCpu && index === points - 1 ? null : 3000 * scale)) },
        { metric: "worker.cpuMsMax", values: column(() => 12 * scale) },
        { metric: "worker.status.2xx", values: column(index => (hot(index) ? 920 : 1000) * scale) },
        { metric: "worker.status.3xx", values: column(() => 0) },
        { metric: "worker.status.4xx", values: column(() => 0) },
        { metric: "worker.status.5xx", values: column(index => (hot(index) ? 80 : 0) * scale) },
        { metric: "worker.status.other", values: column(() => 0) }
      ]
    };
  }
  if (kind === "routes") {
    return {
      ...base, kind,
      series: [
        { metric: "route.POST /ingest.invocations", values: column(() => 70 * scale) },
        { metric: "route.POST /ingest.cpuMsSum", values: column(() => 1260 * scale) },
        { metric: "route.GET /api/v1/projects.invocations", values: column(() => 90 * scale) },
        { metric: "route.GET /api/v1/projects.cpuMsSum", values: column(() => 150 * scale) }
      ]
    };
  }
  if (kind === "durable-objects") {
    return {
      ...base, kind,
      series: [
        { metric: "do.invocations", values: column(() => 400 * scale) },
        { metric: "do.errors", values: column(() => 0) },
        { metric: "do.cpuMsSum", values: column(() => 4000 * scale) },
        { metric: "do.cpuMsMax", values: column(() => 38) },
        { metric: "do.wallMsSum", values: column(() => 12_000 * scale) },
        { metric: "do.storageBytes", values: column(() => objectStorageBytes) }
      ]
    };
  }
  if (kind === "d1") {
    return {
      ...base, kind,
      series: [
        { metric: "d1.queries", values: column(() => 300) },
        { metric: "d1.rowsRead", values: column(() => 50_000_000) },
        { metric: "d1.rowsWritten", values: column(() => missingD1Written ? null : 100_000) },
        ...(missingD1Storage ? [] : [{ metric: `d1.${DATABASES[0]}.storageBytes`, values: column(index => (index % 3 === 0 ? 245_923_840 : null)) }])
      ]
    };
  }
  if (kind === "d1-statements") {
    const statement = (name: string, queries: number, rowsRead: number, rowsWritten: number) => [
      { metric: `d1q.${name}.queries`, values: column(() => queries) },
      { metric: `d1q.${name}.rowsRead`, values: column(() => rowsRead) },
      { metric: `d1q.${name}.rowsWritten`, values: column(() => missingD1Written ? null : rowsWritten) }
    ];
    return {
      ...base, kind,
      series: [
        ...statement("SELECT * FROM big_read", 100, 50_000_000, 0),
        ...statement("INSERT INTO log VALUES (?)", 100, 0, 10_000),
        ...statement("UPDATE hot SET a = ?", 100, 0, 90_000)
      ]
    };
  }
  if (kind === "probes") {
    return {
      ...base, kind,
      series: probeTargets.flatMap(target => [
        { metric: `probe.${target.name}.up`, values: column(index => (probeDown && target.name === "npm" && index >= points - 3 ? 0 : 1)) },
        { metric: `probe.${target.name}.ms`, values: column(() => 85 * scale) }
      ])
    };
  }
  return {
    ...base, kind,
    series: buckets.flatMap((bucket, bucketIndex) => [
      { metric: `r2.${bucket}.ops.success`, values: column(() => 500 * scale) },
      { metric: `r2.${bucket}.ops.userError`, values: column(() => 40 * scale) },
      { metric: `r2.${bucket}.ops.other`, values: column(() => 0) },
      ...(partialR2Storage && bucketIndex > 0 ? [] : [
        { metric: `r2.${bucket}.storageBytes`, values: column(index => (index % 3 === 0 ? 300_000_000 * scale : null)) },
        { metric: `r2.${bucket}.objects`, values: column(index => (index % 3 === 0 ? 1200 * scale : null)) }
      ])
    ])
  };
}

const DEPLOYMENT_ID = "0b7f4c3e-1d2a-4b5c-8d9e-0f1a2b3c4d5e";
const DEPLOYED_VERSION = "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d";
const EARLIER_DEPLOYMENT_ID = "1c8a5d4f-2e3b-4c6d-9e0f-1a2b3c4d5e6f";
const EARLIER_VERSION = "8a7b6c5d-4e3f-4a2b-8c1d-0e9f8a7b6c5d";
const DEPLOYED_AT = Math.floor((now - 2 * 86_400_000) / 300_000) * 300_000 + 60_000;

function deploymentHistory() {
  return {
    projectId: "stuff", worker: "stuff", enabled: true,
    sync: { lastAttemptAtMs: now - 60_000, lastSuccessAtMs: now - 60_000, error: null, truncated: false },
    deployments: [
      { id: DEPLOYMENT_ID, atMs: DEPLOYED_AT, source: "wrangler", message: "ship cache", versions: [{ id: DEPLOYED_VERSION, percentage: 100 }], deferred: false },
      { id: EARLIER_DEPLOYMENT_ID, atMs: DEPLOYED_AT - 86_400_000, source: "wrangler", message: null, versions: [{ id: EARLIER_VERSION, percentage: 100 }], deferred: false }
    ],
    versions: [{ id: DEPLOYED_VERSION, tag: "v42", message: null }, { id: EARLIER_VERSION, tag: "v41", message: null }]
  };
}

function deploymentComparison(window: "1h" | "6h" | "24h") {
  const duration = { "1h": 3_600_000, "6h": 21_600_000, "24h": 86_400_000 }[window];
  const end = Math.floor(DEPLOYED_AT / 300_000) * 300_000;
  const start = end + 600_000;
  return {
    deploymentId: DEPLOYMENT_ID, window,
    before: { fromMs: end - duration, toMs: end }, after: { fromMs: start, toMs: start + duration },
    readyAtMs: start + duration + 2_700_000, beforeInvocations: 12_000, afterInvocations: 11_800,
    spec: { before: { deploymentId: null, versionIds: [], fromMs: end - duration, toMs: end }, after: { deploymentId: DEPLOYMENT_ID, versionIds: [], fromMs: start, toMs: start + duration }, scope: null, measurementRevision: { measurement: 1, observeFilter: 1, pricing: "2026-11-05" } },
    reasons: window === "24h" ? ["Another deployment overlaps the comparison windows."] : [],
    reasonCodes: window === "24h" ? ["overlap"] : [], deferredObjects: false, analyticsInvocations: { before: [], after: [] },
    warnings: ["Heuristic signals, not significance tests or proof of causation."],
    metrics: [{ metric: "worker.cpu", label: "Worker CPU / invocation", unit: "ms", before: 2, after: 1.5, delta: -0.5, deltaPercent: -25, verdict: window === "24h" ? "confounded" : "improved" }]
  };
}

async function mock(page: Page, options: { online?: boolean; empty?: boolean; emptyRanges?: readonly string[]; system?: boolean; collector?: keyof typeof projectCollector; spike?: boolean; probes?: boolean; probeDown?: boolean; bucketless?: boolean; durableObjects?: boolean; objectStorageBytes?: number; d1?: boolean; missingD1Written?: boolean; missingD1Storage?: boolean; partialWorkerCpu?: boolean; partialR2Storage?: boolean; accelerator?: boolean; diskLatency?: boolean; manyNets?: boolean; staleGap?: boolean; readonly quietHosts?: number; sparse?: boolean; unreported?: boolean; baselineScale?: number; unavailable?: boolean } = {}): Promise<string[]> {
  const buckets = options.bucketless === true ? [] : PROJECT_BUCKETS;
  const namespaces = options.durableObjects === true ? NAMESPACES : [];
  const databases = options.d1 === true ? DATABASES : [];
  const requests: string[] = [];
  await page.route("**/api/v1/**", async route => {
    const url = new URL(route.request().url());
    requests.push(url.pathname + url.search);
    const range = url.searchParams.get("range") ?? "1h";
    const kind = url.searchParams.get("kind") ?? "summary";
    const kinds = url.searchParams.get("kinds");
    const projectPath = /^\/api\/v1\/projects\/stuff\/history$/u.exec(url.pathname);
    if (projectPath !== null) {
      const from = url.searchParams.get("from");
      const to = url.searchParams.get("to");
      const window = from === null || to === null ? undefined : {
        fromMs: Number(from), toMs: Number(to),
        scale: (Number(to) - Number(from) > 6 * 3_600_000 && Number(to) - Number(from) <= 24 * 3_600_000 ? 2 : 1) * (Number(to) < now - 90 * 60_000 ? options.baselineScale ?? 1 : 1)
      };
      const body = (entry: string) => projectHistory(entry, range, options.spike === true, options.probeDown === true, buckets, options.objectStorageBytes ?? null, window, options.missingD1Written === true, options.partialWorkerCpu === true, options.partialR2Storage === true, options.missingD1Storage === true);
      if (kinds !== null) return fulfillHistory(route, { projectId: "stuff", histories: Object.fromEntries(kinds.split(",").map(entry => [entry, body(entry)])) });
      return fulfillHistory(route, body(kind));
    }
    if (url.pathname === "/api/v1/projects/stuff/deployments") return route.fulfill({ json: deploymentHistory() });
    if (url.pathname === `/api/v1/projects/stuff/deployments/${DEPLOYMENT_ID}/comparison`) return route.fulfill({ json: deploymentComparison(({ "6h": "6h", "24h": "24h" } as const)[url.searchParams.get("window") ?? ""] ?? "1h") });
    if (url.pathname === "/api/v1/projects") return route.fulfill({ json: projects(options.collector ?? "fresh", options.probes === true, buckets, namespaces, databases) });
    if (url.pathname === "/api/v1/hosts") {
      return route.fulfill({ json: { hosts: [{ hostId, name: "alpha", createdAtMs: now - 100_000, revoked: false, lastReceivedAtMs: options.online === false ? now - 120_000 : now - 5_000, online: options.online !== false }, ...Array.from({ length: options.quietHosts ?? 0 }, (_, index) => ({ hostId: `h_${index.toString(16).padStart(32, "f")}`, name: `quiet-${index}`, createdAtMs: now - 100_000, revoked: false, lastReceivedAtMs: now - 86_400_000, online: false }))] } });
    }
    if (url.pathname.endsWith("/system")) {
      if (options.system === false) return route.fulfill({ status: 404, json: { error: { code: "not_found", message: "no system details for host" } } });
      return route.fulfill({ json: { hostId, reportedAtMs: now - 60_000, system: { agent: "0.1.0", hostname: "alpha-box", os: "Alpine Linux edge", kernel: "7.2.9-2-stable", arch: "x86_64", cpu: { model: "AMD Ryzen 9 9950X 16-Core Processor", threads: 32, cores: 16, sockets: 1, maxMhz: 5756 } } } });
    }
    const empty = options.empty === true || options.emptyRanges?.includes(range) === true;
    const historyBody = (kind: string): unknown => {
      if (kind === "disks") {
        const body = disks(range, empty, options.diskLatency === true);
        if (options.unreported !== true || !("series" in body)) return body;
        return { ...body, series: body.series.map(entry => ({ ...entry, points: entry.points.map(point => omit(point, "busyPct")) })) };
      }
      if (kind === "nets") return options.manyNets === true ? manyNets(range) : nets(range, empty);
      if (kind === "filesystems") return filesystems(range, empty);
      if (kind === "block") return block(range, empty);
      const body = summary(range, empty, options.accelerator === true);
      const from = url.searchParams.get("from");
      const to = url.searchParams.get("to");
      if (from !== null && to !== null) {
        return { ...body, fromMs: Number(from), toMs: Number(to), points: body.points.slice(0, 4).map((point, index) => ({ ...point, atMs: Number(to) - (4 - index) * 15_000 })) };
      }
      if (options.staleGap === true && !empty) {
        return { ...body, fromMs: now - 3_600_000, toMs: now, points: body.points.map((point, index) => ({ ...point, atMs: now - 3_600_000 + (index + 1) * 15_000 })) };
      }
      if (options.sparse === true && !empty) {
        const at = [now - 50 * 60_000, now - 50 * 60_000 + 15_000, now - 10 * 60_000];
        return { ...body, fromMs: now - 3_600_000, toMs: now, points: at.map((atMs, index) => ({ ...body.points[index]!, atMs })) };
      }
      if (options.unreported === true) return { ...body, points: body.points.map(point => omit(point, "psi")) };
      return body;
    };
    if (kinds !== null) {
      const volume = url.searchParams.get("volume") === "1" ? {
        volume: {
          uptimeMs: "4500000",
          window: { diskReadBytes: url.searchParams.has("from") ? "1024" : "4096", netRxBytes: "8192" },
          sinceBoot: { diskReadBytes: "16384", netRxBytes: "32768" },
          boundaryLimited: false
        }
      } : {};
      return fulfillHistory(route, { hostId, ...volume, histories: Object.fromEntries(kinds.split(",").map(kind => [kind, historyBody(kind)])) });
    }
    return fulfillHistory(route, historyBody(kind));
  });
  return requests;
}

test("fleet and host views render charts, ranges, and keyboard controls", { tag: "@mobile" }, async ({ page }, testInfo) => {
  const requests = await mock(page);
  await page.goto("/");
  const fleetTable = page.getByRole("table", { name: "Fleet hosts" });
  await expect(fleetTable.getByRole("link", { name: "alpha" })).toBeVisible();
  await expect(fleetTable.locator(".status-dot").first()).toHaveAttribute("title", "online");
  await expect(fleetTable).toContainText("AMD Ryzen 9 9950X");
  const alphaCells = fleetTable.getByRole("row", { name: /alpha/ }).getByRole("cell");
  await expect(alphaCells.nth(1)).toContainText("30.7of 32 cores96%");
  await expect(alphaCells.nth(2)).toHaveText("Not reported");
  await expect(alphaCells.nth(6)).toContainText("36.3 GiBfree of 93.1 GiB");
  await expect(fleetTable).not.toContainText("PSI some10");
  const totals = page.getByRole("region", { name: "All hosts" });
  await expect(totals).toContainText("30.7 of 32 cores");
  await expect(totals).toContainText("Critical");
  const cpuSpark = page.getByRole("img", { name: "alpha CPU" });
  await expect(cpuSpark).toBeVisible();
  const cpuStroke = await cpuSpark.locator(".spark-line").evaluate(node => getComputedStyle(node).stroke);
  expect(cpuStroke).toContain("spark-stroke-");
  const hotness = await cpuSpark.locator(".spark-stop-critical, .spark-stop-base").evaluateAll(nodes => nodes.map(node => getComputedStyle(node).stopColor));
  expect(hotness[0]).not.toBe(hotness.at(-1));
  await expect(page.getByRole("img", { name: "alpha memory" })).toBeVisible();
  await expect(page.getByRole("img", { name: "alpha load" })).toBeVisible();
  const diskSpark = page.getByRole("img", { name: "alpha disk traffic" });
  await expect(diskSpark.locator(".spark-line")).toHaveCount(2);
  await expect(diskSpark.locator(".spark-line").nth(0)).toHaveClass(/viz-blue/);
  await expect(diskSpark.locator(".spark-line").nth(1)).toHaveClass(/viz-aqua/);
  const netSpark = page.getByRole("img", { name: "alpha network traffic" });
  await expect(netSpark.locator(".spark-line")).toHaveCount(2);
  await expect(netSpark.locator(".spark-line").nth(0)).toHaveClass(/viz-blue/);
  await expect(netSpark.locator(".spark-line").nth(1)).toHaveClass(/viz-aqua/);
  await page.screenshot({ path: testInfo.outputPath("fleet.png"), fullPage: true });

  await fleetTable.getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("heading", { name: "alpha" })).toBeVisible();
  await page.getByRole("button", { name: "About Host information" }).click();
  const system = page.getByRole("dialog", { name: "Host information" });
  await expect(system).toContainText("AMD Ryzen 9 9950X 16-Core Processor");
  await expect(system).toContainText("16 cores · 32 threads · 1 socket · up to 5.76 GHz");
  await expect(system).toContainText("Alpine Linux edge");
  await expect(system).toContainText("kernel 7.2.9-2-stable · x86_64");
  await expect(system).toContainText("alpha-box");
  await expect(system).toContainText("8 GiB");
  await page.keyboard.press("Escape");
  await expect(system).toHaveCount(0);
  await expect(page.getByLabel("Host metadata")).toHaveCount(0);
  const cpuCell = page.getByRole("button", { name: /^CPU: .*Jump to chart/ });
  await expect(cpuCell).toHaveClass(/is-critical/);
  await expect(cpuCell.locator(".health-word")).toHaveCount(0);
  const cpuChart = page.getByRole("img", { name: /CPU;/ });
  await expect(cpuChart).toBeVisible();
  await expect(cpuChart).toHaveAttribute("tabindex", "0");
  await cpuChart.focus();
  await page.keyboard.press("ArrowLeft");
  await expect(page.locator(".chart-tip").first()).toBeVisible();
  await expect(page.getByRole("button", { name: "1h" })).toHaveAttribute("aria-pressed", "true");
  const load = await page.evaluate(() => Math.round(performance.getEntriesByType("navigation")[0]?.duration ?? 0));
  console.log(`dashboard load ${load} ms`);

  for (const range of ["6h", "24h", "7d", "30d"]) {
    await page.getByRole("button", { name: range }).click();
    await expect(page.getByRole("button", { name: range })).toHaveAttribute("aria-pressed", "true");
    expect(requests.some(request => request.includes(`range=${range}`))).toBe(true);
  }
  await page.getByRole("button", { name: "24h" }).focus();
  await page.keyboard.press("Enter");
  await expect(page.getByRole("button", { name: "24h" })).toHaveAttribute("aria-pressed", "true");
  await expect(page.getByRole("table", { name: "Disk activity" })).toContainText("sda");
  await expect(page.getByRole("table", { name: "Network activity" })).toContainText("eth0");
  await expect(page.getByRole("table", { name: "Filesystem capacity" })).toContainText("Mount");
  for (const panel of ["CPU pressure", "Memory pressure", "I/O pressure"]) await expect(page.getByText(panel)).toBeVisible();
  const pressureWindow = page.getByRole("group", { name: "Pressure average window" });
  await expect(pressureWindow.getByRole("button")).toHaveCount(3);
  await expect(pressureWindow.getByRole("button", { name: "5 min" })).toHaveAttribute("aria-pressed", "true");
  await expect(page.getByText("CPU pressure, 5 min average")).toBeVisible();
  await expect(page.locator(".pressure-summary").first()).toHaveText("24h mean 0.4% · peak 0.4%");
  await pressureWindow.getByRole("button", { name: "1 min" }).click();
  await expect(pressureWindow.getByRole("button", { name: "1 min" })).toHaveAttribute("aria-pressed", "true");
  await expect(page.getByText("CPU pressure, 1 min average")).toBeVisible();
  await expect(page.locator(".pressure-summary").first()).toHaveText("24h mean 0.8% · peak 0.8%");
  await expect(page.getByRole("heading", { name: "Pressure" })).toHaveCount(0);
  await expect(page.getByRole("heading", { name: "Full stalls" })).toHaveCount(0);
  for (const title of ["CPU", "Load", "Memory", "Disk", "Network", "Filesystems"]) {
    await expect(page.getByRole("heading", { name: title })).toBeVisible();
  }
  await expect(page.getByRole("heading", { name: "Block latency" })).toBeVisible();
  await expect(page.getByRole("img", { name: /Block latency;/ })).toBeVisible();
  await expect(page.getByRole("heading", { name: "Power" })).toHaveCount(0);
  await expect(page.getByRole("img", { name: /GPU busy;/ })).toHaveCount(0);
  await expect(page.getByRole("heading", { name: "GPU" })).toHaveCount(0);
  await expect(page.locator(".host-foot #gpu")).toHaveText("GPU utilization is not reported by this host.");
  await page.screenshot({ path: testInfo.outputPath("host.png"), fullPage: true });
});

test("the network table collapses churn behind a show-all control", async ({ page }) => {
  await mock(page, { manyNets: true });
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  const table = page.getByRole("table", { name: "Network activity" });
  await expect(table).toContainText("eth0");
  await expect(table).toContainText("veth-drops");
  await expect(table.locator("tbody tr")).toHaveCount(8);
  const more = page.getByRole("button", { name: "Show all 14 interfaces" });
  await expect(more).toHaveAttribute("aria-expanded", "false");
  await more.click();
  await expect(table.locator("tbody tr")).toHaveCount(14);
  const fewer = page.getByRole("button", { name: "Show fewer interfaces" });
  await expect(fewer).toHaveAttribute("aria-expanded", "true");
  await fewer.click();
  await expect(table.locator("tbody tr")).toHaveCount(8);
});

test("a host that reports disk latency charts it beside throughput and lists it per device", async ({ page }) => {
  await mock(page, { diskLatency: true });
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("img", { name: /Disk read latency;/ })).toBeVisible();
  await expect(page.getByRole("img", { name: /Disk write latency;/ })).toBeVisible();
  await expect(page.getByRole("img", { name: /Disk queue depth;/ })).toBeVisible();
  const row = page.getByRole("table", { name: "Disk activity" }).getByRole("row", { name: /sda/ });
  await expect(row).toContainText("0.5 ms");
  await expect(row).toContainText("260 ms");
  await expect(row).toContainText("2.5");
});

test("a host without disk latency shows no latency or queue panels", async ({ page }) => {
  await mock(page);
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("table", { name: "Disk activity" })).toContainText("sda");
  await expect(page.getByRole("img", { name: /Disk write latency;/ })).toHaveCount(0);
  await expect(page.getByRole("columnheader", { name: "Queue" })).toHaveCount(0);
});

test("a host that reports gpu and power shows a dedicated GPU widget, status tile and Power widget", async ({ page }) => {
  await mock(page, { accelerator: true });
  await page.goto("/");
  const fleet = page.getByRole("table", { name: "Fleet hosts" });
  await expect(fleet.getByRole("img", { name: "alpha GPU" })).toBeVisible();
  await expect(fleet.getByRole("row", { name: /alpha/ }).getByRole("cell").nth(2)).toContainText(/\d+%busy/);
  await fleet.getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("heading", { name: "Power" })).toBeVisible();
  await expect(page.getByRole("img", { name: /Power;/ })).toBeVisible();
  await expect(page.getByRole("img", { name: /GPU busy;/ })).toBeVisible();
  await expect(page.locator("#gpu").getByRole("img", { name: /GPU busy;/ })).toBeVisible();
  await expect(page.locator("#cpu").getByRole("img", { name: /GPU busy;/ })).toHaveCount(0);
  await expect(page.getByRole("button", { name: /^GPU: .*Jump to chart/ })).toBeVisible();
});

test("the host page reads every history kind in one request", async ({ page }) => {
  const requests = await mock(page);
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("heading", { name: "CPU" })).toBeVisible();
  const hostHistory = () => requests.filter(request => request.startsWith(`/api/v1/hosts/${hostId}/history`));
  await expect.poll(() => requests.some(request => request.includes("range=1h&kinds=summary,disks,nets,filesystems"))).toBe(true);
  await expect.poll(() => hostHistory().some(request => request.includes("range=1h&kinds=summary,disks,nets,filesystems,block"))).toBe(true);
  expect(hostHistory().filter(request => request.includes("range=1h&kind="))).toHaveLength(0);
});

test("a bad period is marked on the strip and explained on chart hover", async ({ page }) => {
  await mock(page);
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("button", { name: /^CPU: .*Jump to chart/u })).toHaveClass(/is-critical/);
  const plot = page.locator(".chart", { has: page.getByRole("img", { name: /^CPU;/ }) }).locator(".u-over");
  await plot.scrollIntoViewIfNeeded();
  const box = await plot.boundingBox();
  if (box === null) throw new Error("chart plot has no box");
  await page.mouse.move(box.x + box.width * 0.85, box.y + box.height / 2);
  const chart = page.locator(".chart", { has: page.getByRole("img", { name: /^CPU;/ }) });
  const episode = chart.locator(".chart-tip-episode");
  await expect(episode).toBeVisible();
  await expect(episode).toContainText("Critical");
  await expect(episode).toContainText("ongoing");
  await page.mouse.move(box.x + box.width * 0.1, box.y + box.height / 2);
  await expect(chart.locator(".chart-tip-episode")).toHaveCount(0);
});

test("a host that stopped sending leaves its mini graphs short of the right edge", async ({ page }) => {
  await mock(page, { staleGap: true });
  await page.goto("/");
  const spark = page.getByRole("img", { name: "alpha CPU" });
  const line = spark.locator(".spark-line");
  await expect(line).toBeVisible();
  const xs = [...((await line.getAttribute("d")) ?? "").matchAll(/[ML]([\d.]+),/gu)].map(match => Number(match[1]));
  expect(xs.length).toBeGreaterThan(0);
  expect(Math.max(...xs)).toBeLessThan(40);
  const gaps = await spark.locator(".spark-gap").evaluateAll(nodes => nodes.map(node => Number(node.getAttribute("width"))));
  expect(Math.max(...gaps)).toBeGreaterThan(100);
});

test("a sparse fleet spark breaks across the hole instead of bridging it", async ({ page }) => {
  await mock(page, { sparse: true });
  await page.goto("/");
  const spark = page.getByRole("img", { name: "alpha CPU" });
  const path = await spark.locator(".spark-line").getAttribute("d");
  expect(path?.split(" M").length).toBe(2);
  const xs = [...(path ?? "").matchAll(/[ML]([\d.]+),/gu)].map(match => Number(match[1]));
  expect(Math.max(...xs)).toBeLessThan(150);
});

test("metrics the host never sends are not offered a wider range", async ({ page }) => {
  await mock(page, { unreported: true });
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  const absent = page.locator(".strip-absent");
  await expect(absent.getByText("Not reported")).toBeVisible();
  await expect(absent.getByRole("button", { name: "Pressure" })).toBeVisible();
  await expect(absent.getByRole("button", { name: "Disk busy" })).toBeVisible();
  await expect(absent.getByRole("button", { name: "GPU", exact: true })).toBeVisible();
  await expect(page.getByRole("button", { name: "Show 24h" })).toHaveCount(0);
  await expect(page.getByText("does not report disk busy time")).toBeVisible();
});

test("an empty range offers the nearest wider range that has a sample", async ({ page }) => {
  await mock(page, { emptyRanges: ["1h"] });
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByText("No samples were accepted in this range.")).toBeVisible();
  await page.getByRole("button", { name: "Show 6h" }).click();
  await expect(page.getByRole("img", { name: /CPU;/ })).toBeVisible();
});

test("missing and stale data never become zero", async ({ page }) => {
  await mock(page, { online: false, empty: true, system: false });
  await page.goto("/");
  await expect(page.getByRole("table", { name: "Fleet hosts" })).toHaveCount(0);
  const away = page.getByRole("group", { name: "Hosts not reporting" });
  await expect(away).toContainText("stale");
  await away.getByRole("link", { name: "alpha" }).click();
  await expect(page.getByText("No samples were accepted in this range.")).toBeVisible();
  await page.getByRole("button", { name: "About Host information" }).click();
  await expect(page.getByRole("dialog", { name: "Host information" })).toContainText("This host has not reported system details.");
});

test("host summary rebuilds after an empty range becomes populated", async ({ page }) => {
  const options = { empty: true };
  await mock(page, options);
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByText("No samples were accepted in this range.")).toBeVisible();
  options.empty = false;
  await page.getByRole("button", { name: "Refresh" }).click();
  await expect(page.getByRole("img", { name: /CPU;/ })).toBeVisible();
  await expect(page.getByText("No samples were accepted in this range.")).toHaveCount(0);
});

test("search filters the fleet and the status chips narrow it", async ({ page }) => {
  await mock(page, { quietHosts: 10 });
  await page.goto("/");
  const table = page.getByRole("table", { name: "Fleet hosts" });
  await expect(table).toContainText("alpha");

  const search = page.getByRole("searchbox", { name: "Search hosts" });
  await search.fill("no-such-host");
  await expect(page.getByText("No hosts match this view.")).toBeVisible();
  await expect(table).toHaveCount(0);
  await search.fill("alpha");
  await expect(table).toContainText("alpha");

  const filters = page.getByRole("group", { name: "Filter by status" });
  const revoked = filters.getByRole("button", { name: /^revoked/u });
  await expect(filters.getByRole("button", { name: /^online/u })).toContainText("1");
  await revoked.click();
  await expect(revoked).toHaveAttribute("aria-pressed", "true");
  await expect(page.getByText("No hosts match this view.")).toBeVisible();
  await revoked.click();
  await expect(revoked).toHaveAttribute("aria-pressed", "false");
  await expect(table).toContainText("alpha");
  await expect(page.getByText("provisioned")).toHaveCount(0);
  await expect(page.getByRole("complementary")).toHaveCount(0);
});

test("a fleet that fits one page has no search or filters", async ({ page }) => {
  await mock(page, { quietHosts: 3 });
  await page.goto("/");
  await expect(page.getByRole("group", { name: "Hosts not reporting" }).getByRole("link")).toHaveCount(3);
  await expect(page.getByRole("searchbox", { name: "Search hosts" })).toHaveCount(0);
  await expect(page.getByRole("group", { name: "Filter by status" })).toHaveCount(0);
});

test("CPU and load share a fleet column and sort separately", async ({ page }) => {
  await mock(page);
  await page.goto("/");
  const table = page.getByRole("table", { name: "Fleet hosts" });
  const header = table.getByRole("columnheader", { name: "CPU" });
  const cpu = header.getByRole("button", { name: "CPU" }), load = header.getByRole("button", { name: "Load" });
  await expect(header).not.toHaveAttribute("aria-sort");
  const unsorted = await load.boundingBox();
  await load.click();
  await expect(header).toHaveAttribute("aria-sort", "ascending");
  await expect(load).toHaveAttribute("aria-pressed", "true");
  await expect(cpu).toHaveAttribute("aria-pressed", "false");
  await cpu.click();
  await expect(cpu).toHaveAttribute("aria-pressed", "true");
  expect(await load.boundingBox()).toEqual(unsorted);
  await expect(load).toHaveAttribute("aria-pressed", "false");
});

test("returning from a host keeps the fleet search, status and sort", async ({ page }) => {
  await mock(page, { quietHosts: 10 });
  await page.goto("/");
  const search = page.getByRole("searchbox", { name: "Search hosts" });
  await search.fill("alpha");
  const online = page.getByRole("group", { name: "Filter by status" }).getByRole("button", { name: /^online/u });
  await online.click();
  const table = page.getByRole("table", { name: "Fleet hosts" });
  await table.getByRole("button", { name: "Host", exact: true }).click();
  await table.getByRole("button", { name: "Host", exact: true }).click();
  await expect(table.getByRole("columnheader", { name: "Host" })).toHaveAttribute("aria-sort", "descending");
  await expect(table.getByRole("columnheader", { name: "CPU" })).not.toHaveAttribute("aria-sort");
  await table.getByRole("link", { name: "alpha" }).click();
  await expect(page).toHaveURL(/#\/host\//u);
  await page.goBack();
  await expect(search).toHaveValue("alpha");
  await expect(online).toHaveAttribute("aria-pressed", "true");
  await expect(table.getByRole("columnheader", { name: "Host" })).toHaveAttribute("aria-sort", "descending");
  await expect(table.getByRole("link", { name: "alpha" })).toBeFocused();
  await table.getByRole("link", { name: "alpha" }).click();
  const hosts = page.getByRole("navigation", { name: "Primary" }).getByRole("link", { name: "Hosts" });
  await hosts.click();
  await expect(search).toHaveValue("alpha");
  await expect(hosts).toBeFocused();
});

test("returning from a host keeps the fleet page", async ({ page }) => {
  await mock(page);
  const hosts = Array.from({ length: 12 }, (_, index) => ({
    hostId: `h_${index.toString(16).padStart(32, "0")}`,
    name: `host-${index.toString().padStart(2, "0")}`,
    createdAtMs: now - 100_000,
    revoked: false,
    lastReceivedAtMs: now - 5_000,
    online: true
  }));
  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts } }));
  await page.goto("/");
  await page.getByRole("button", { name: "Next page" }).click();
  const table = page.getByRole("table", { name: "Fleet hosts" });
  await expect(table.getByRole("link", { name: "host-10" })).toBeVisible();
  await table.getByRole("link", { name: "host-10" }).click();
  await expect(page).toHaveURL(/#\/host\//u);
  await page.goBack();
  await expect(page.getByText("Page 2 of 2")).toBeVisible();
  await expect(table.getByRole("link", { name: "host-10" })).toBeFocused();
});

test("dragging a chart zooms the time window, and escape returns to live", async ({ page }) => {
  const requests = await mock(page);
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("heading", { name: "Block latency" })).toBeVisible();
  const diskRead = page.locator("#disk").getByTitle(/^Since boot/u);
  await expect(diskRead).toHaveText("4 KiB read, — written");
  await expect(diskRead).toHaveAttribute("title", "Since boot: 16 KiB read, — written");
  await expect(page.getByText("Uptime 1 h 15 min")).toBeVisible();
  await page.waitForLoadState("networkidle");
  const plot = page.locator(".chart-plot .u-over").first();
  await expect(plot).toBeVisible();
  await plot.scrollIntoViewIfNeeded();
  const box = await plot.boundingBox();
  if (box === null) throw new Error("chart plot has no box");
  await expect(page.getByRole("button", { name: /Reset/ })).toHaveCount(0);

  await page.mouse.move(box.x + box.width * 0.3, box.y + box.height / 2);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width * 0.7, box.y + box.height / 2, { steps: 6 });
  await page.mouse.up();

  await expect(page.getByLabel("Visible time window")).toContainText(/\d+s$/);
  await expect(page.getByRole("button", { name: /Reset/ })).toBeVisible();
  await expect(page.getByRole("button", { name: /Back to live/ })).toBeVisible();
  await expect(page.getByRole("button", { name: "1h" })).toHaveAttribute("aria-pressed", "false");
  await expect.poll(() => requests.some(request => /[?&]from=\d+&to=\d+&kinds=summary,/u.test(request) && !request.includes("range="))).toBe(true);

  await expect(diskRead).toHaveText("1 KiB read, — written");

  await page.keyboard.press("Escape");
  await expect(diskRead).toHaveText("4 KiB read, — written");
  await expect(page.getByRole("button", { name: /Reset/ })).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Live" })).toHaveAttribute("aria-pressed", "true");
});

test("clicking the range button of a zoomed window leaves the zoom", async ({ page }) => {
  await mock(page);
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("heading", { name: "Block latency" })).toBeVisible();
  await page.waitForLoadState("networkidle");
  const plot = page.locator(".chart-plot .u-over").first();
  await plot.scrollIntoViewIfNeeded();
  const box = await plot.boundingBox();
  if (box === null) throw new Error("chart plot has no box");
  await page.mouse.move(box.x + box.width * 0.3, box.y + box.height / 2);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width * 0.7, box.y + box.height / 2, { steps: 6 });
  await page.mouse.up();
  await expect(page.getByRole("button", { name: /Reset/ })).toBeVisible();
  await page.getByRole("button", { name: "1h", exact: true }).click();
  await expect(page.getByRole("button", { name: /Reset/ })).toHaveCount(0);
  await expect(page.getByRole("button", { name: "1h", exact: true })).toHaveAttribute("aria-pressed", "true");
});

test("legend rows isolate and restore series", async ({ page }) => {
  await mock(page);
  await page.goto("/");
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  const cpuLegend = page.locator(".chart", { has: page.getByRole("img", { name: /CPU;/ }) }).locator(".chart-legend");
  await expect(cpuLegend).toContainText("iowait");
  const userRow = cpuLegend.getByRole("row", { name: /Show only user/u });
  await userRow.locator("td").nth(1).click();
  await expect(cpuLegend.getByRole("button", { name: "Show only user" })).toHaveAttribute("aria-pressed", "true");
  await expect(cpuLegend.getByRole("button", { name: "Show only system" })).toHaveAttribute("aria-pressed", "false");
  await userRow.locator("td").nth(3).click();
  await expect(cpuLegend.getByRole("button", { name: "Show only system" })).toHaveAttribute("aria-pressed", "true");
});

test("the fleet fits desktop viewports without horizontal scrolling", async ({ page }) => {
  await mock(page);
  for (const width of [1280, 1024, 900]) {
    await page.setViewportSize({ width, height: 800 });
    await page.goto("/");
    await expect(page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" })).toBeVisible();
    const region = page.getByRole("region", { name: "Fleet hosts table" });
    expect(await region.evaluate(element => element.scrollWidth - element.clientWidth), `${width}px`).toBeLessThanOrEqual(1);
  }
});

test("mobile pages confine dense data to local scroll areas", { tag: "@mobile-only" }, async ({ page }, testInfo) => {
  await mock(page);
  const pageOverflow = () => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  for (const width of [390, 320]) {
    await page.setViewportSize({ width, height: 844 });
    await page.goto("/");
    const hosts = page.getByRole("table", { name: "Fleet hosts" });
    await expect(hosts.getByRole("link", { name: "alpha" })).toBeVisible();
    const fleetScroll = page.getByRole("region", { name: "Fleet hosts table" });
    expect(await fleetScroll.evaluate(element => element.scrollWidth > element.clientWidth)).toBe(true);
    expect(await hosts.locator("th").first().evaluate(element => getComputedStyle(element).position)).toBe("sticky");
    await expect.poll(pageOverflow).toBeLessThanOrEqual(1);

    await page.goto(`/#/host/${hostId}`);
    await expect(page.getByRole("heading", { name: "alpha", level: 1 })).toBeVisible();
    await expect(page.getByRole("img", { name: /CPU;/u })).toBeVisible();
    await expect(page.getByRole("group", { name: "Time range" })).toBeVisible();
    await expect.poll(pageOverflow).toBeLessThanOrEqual(1);
    if (width === 320) {
      const legend = page.getByRole("region", { name: "CPU series statistics" });
      expect(await legend.evaluate(element => element.scrollWidth > element.clientWidth)).toBe(true);
    }
  }
  await page.screenshot({ path: testInfo.outputPath("mobile.png"), fullPage: true });
});

test("an explicit range in a hash navigation updates the active telemetry scope", async ({ page }) => {
  await mock(page);
  await page.goto(`/#/host/${hostId}?range=6h`);
  await expect(page.getByRole("button", { name: "6h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await page.evaluate(() => { window.location.hash = "#/services?range=24h"; });
  await expect(page.getByRole("button", { name: "24h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await expect(page).toHaveURL(/[?&]range=24h(&|$)/u);
  await page.goBack();
  await expect(page.getByRole("button", { name: "6h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await expect(page).toHaveURL(/[?&]range=6h(&|$)/u);
  await page.evaluate(() => { window.location.hash = "#/?range=7d"; });
  await expect(page.getByRole("button", { name: "7d", exact: true })).toHaveAttribute("aria-pressed", "true");
  await expect(page).toHaveURL(/[?&]range=7d(&|$)/u);
  await page.getByRole("navigation", { name: "Primary" }).getByRole("link", { name: "Services" }).click();
  await expect(page.getByRole("button", { name: "7d", exact: true })).toHaveAttribute("aria-pressed", "true");
  await expect(page).toHaveURL(/[?&]range=7d(&|$)/u);
});

test("browser history restores the default telemetry range", async ({ page }) => {
  await mock(page);
  await page.goto("/");
  await expect(page).toHaveURL(/#\/$/u);
  await expect(page.getByRole("table", { name: "Fleet hosts" })).toBeVisible();
  await expect(page.getByRole("button", { name: "1h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await page.evaluate(() => { window.location.hash = "#/?range=24h"; });
  await expect(page.getByRole("button", { name: "24h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await page.goBack();
  await expect(page.getByRole("button", { name: "1h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await expect(page).not.toHaveURL(/range=/u);
  await page.goForward();
  await expect(page.getByRole("button", { name: "24h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await page.getByRole("navigation", { name: "Primary" }).getByRole("link", { name: "Services" }).click();
  await expect(page).toHaveURL(/#\/services\?range=24h/u);
  await page.goBack();
  await expect(page.getByRole("button", { name: "24h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await page.evaluate(() => { window.location.hash = "#/"; });
  await expect(page.getByRole("button", { name: "1h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await page.getByRole("navigation", { name: "Primary" }).getByRole("link", { name: "Services" }).click();
  await page.getByRole("button", { name: "24h", exact: true }).click();
  await page.goBack();
  await expect(page.getByRole("button", { name: "1h", exact: true })).toHaveAttribute("aria-pressed", "true");
  await page.goForward();
  await expect(page.getByRole("button", { name: "24h", exact: true })).toHaveAttribute("aria-pressed", "true");
});

for (const pageName of ["fleet", "host"] as const) {
  test(`a failed host-directory refresh on the ${pageName} page is reported, not hidden by a later history refresh`, async ({ page }) => {
    await mock(page);
    await page.goto(pageName === "fleet" ? "/" : `/#/host/${hostId}`);
    await expect(page.getByRole("heading", { name: "alpha" }).or(page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" })).first()).toBeVisible();
    await page.route("**/api/v1/hosts", route => route.abort("failed"));
    await page.route("**/api/v1/hosts/*/history*", async route => {
      await new Promise(resolve => setTimeout(resolve, 400));
      await route.fallback();
    });
    await page.getByRole("button", { name: "Refresh" }).click();
    await page.waitForTimeout(900);
    await expect(page.locator(".notice-warn, .ui-error-state").first()).toBeVisible();
  });
}

test("primary navigation reaches hosts and services and the host switcher follows the route", async ({ page }) => {
  await mock(page);
  await page.goto("/");
  const nav = page.getByRole("navigation", { name: "Primary" });
  await expect(nav.getByRole("link", { name: "Hosts" })).toHaveAttribute("aria-current", "page");
  await expect(page.getByRole("table", { name: "Fleet hosts" })).toBeVisible();
  await expect(page.getByRole("table", { name: "Services" })).toHaveCount(0);
  await expect(page.getByRole("heading", { name: "Fleet", level: 1 })).toHaveCount(0);
  await expect(page.locator(".breadcrumb")).toHaveCount(0);
  await expect(page.getByText(/^\d+ hosts?$/u)).toHaveCount(0);

  await nav.getByRole("link", { name: "Services" }).click();
  await expect(page).toHaveURL(/#\/services$/u);
  await expect(nav.getByRole("link", { name: "Services" })).toHaveAttribute("aria-current", "page");
  await expect(page.locator(".breadcrumb")).toHaveCount(0);

  await nav.getByRole("link", { name: "Hosts" }).click();
  await expect(page.getByRole("table", { name: "Fleet hosts" })).toBeVisible();
  await page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: "alpha" }).click();
  await expect(page.getByRole("heading", { name: "alpha", level: 1 })).toBeVisible();
  await expect(page.locator(".breadcrumb").getByRole("combobox", { name: "Switch host" })).toBeVisible();
  await expect(nav.getByRole("link", { name: "Hosts" })).toHaveAttribute("aria-current", "page");
});

const FULL_PAGES: ReadonlyArray<{ readonly name: string; readonly path: string; readonly options: Parameters<typeof mock>[1]; readonly expandable: string }> = [
  { name: "host", path: `/#/host/${hostId}`, options: { accelerator: true }, expandable: "memory" }
];

async function openPage(page: Page, path: string, options: Parameters<typeof mock>[1]): Promise<void> {
  await mock(page, options);
  await page.goto(path);
  await expect(page.locator(".charts > .widget").first()).toBeVisible();
  await expect(page.locator(".chart-empty, .ui-skeleton")).toHaveCount(0);
}

for (const { name, path, options, expandable } of FULL_PAGES) {
  test(`the ${name} page keeps every widget's collapse control on the same right inset`, async ({ page }) => {
    await openPage(page, path, options);
    const insets = await page.locator(".widget").evaluateAll(widgets => widgets.map(widget => {
      const button = widget.querySelector(".ui-panel-collapse")?.getBoundingClientRect();
      return button === undefined ? null : Math.round((widget.getBoundingClientRect().right - button.right) * 10) / 10;
    }));
    expect(new Set(insets.filter(inset => inset !== null)).size).toBe(1);
  });

  test(`the ${name} page does not scroll sideways at any supported width`, async ({ page }) => {
    await mock(page, options);
    for (const width of [320, 390, 768, 1024, 1440]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(path);
      await expect(page.locator(".charts > .widget").first()).toBeVisible();
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth), `${width}px`).toBeLessThanOrEqual(1);
    }
  });

  test(`expanding a widget on the ${name} page leaves every other widget where it was`, async ({ page }) => {
    await openPage(page, path, options);
    const positions = () => page.locator(`.charts > .widget:not(#${expandable})`).evaluateAll(widgets => widgets.map(entry => {
      const rect = entry.getBoundingClientRect();
      return { id: entry.id, x: Math.round(rect.x), y: Math.round(rect.y + window.scrollY), width: Math.round(rect.width) };
    }));
    const before = await positions();
    await page.locator(`#${expandable} .ui-panel-expand`).click();
    await expect(page.locator(`#${expandable}.ui-panel-expanded`)).toBeVisible();
    expect(await positions()).toEqual(before);
    await page.keyboard.press("Escape");
    await expect(page.locator(`#${expandable}.ui-panel-expanded`)).toHaveCount(0);
    expect(await positions()).toEqual(before);
  });

  test(`collapsing a widget on the ${name} page moves none of its header controls and centers its title`, async ({ page }) => {
    await openPage(page, path, options);
    const headerBoxes = () => page.locator(".widget[id]").evaluateAll(widgets => widgets.map(widget => {
      const box = (selector: string) => {
        const rect = widget.querySelector(selector)?.getBoundingClientRect();
        return rect === undefined ? null : { x: rect.x - widget.getBoundingClientRect().x, y: rect.y - widget.getBoundingClientRect().y, height: rect.height };
      };
      return { id: widget.id, title: box("h2"), expand: box(".ui-panel-expand"), collapse: box(".ui-panel-collapse") };
    }));
    const before = await headerBoxes();
    const ids = before.map(entry => entry.id);
    for (const id of ids) await page.locator(`#${id} .ui-panel-collapse`).click();
    const after = await headerBoxes();
    expect(after).toEqual(before);
    const margins = await page.locator(".widget.ui-panel-collapsed").evaluateAll(widgets => widgets.map(widget => {
      const widgetRect = widget.getBoundingClientRect();
      const title = widget.querySelector("h2")?.getBoundingClientRect();
      return title === undefined ? null : Math.abs((title.top - widgetRect.top) - (widgetRect.bottom - title.bottom));
    }));
    expect(margins.length).toBe(ids.length);
    for (const margin of margins) expect(margin).toBeLessThanOrEqual(1);
  });
}

test("no element id repeats on a page and no widget id repeats across pages, because collapse state is stored by id", async ({ page }) => {
  const widgetIds: string[] = [];
  for (const { path, options } of FULL_PAGES) {
    await page.goto("about:blank");
    await openPage(page, path, options);
    const ids = await page.locator("[id]").evaluateAll(elements => elements.map(element => element.id));
    expect(ids.filter((id, index) => ids.indexOf(id) !== index)).toEqual([]);
    widgetIds.push(...await page.locator(".widget[id]").evaluateAll(widgets => widgets.map(widget => widget.id)));
    await page.unrouteAll({ behavior: "wait" });
  }
  expect(widgetIds.filter((id, index) => widgetIds.indexOf(id) !== index)).toEqual([]);
});
