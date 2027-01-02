import { expect, test, type Page, type Route } from "./fixtures";
import { HISTORY_CONTENT_TYPE } from "../../src/binary/history";
import { fulfillHistory } from "./history-route";
import { answer, buildScenario, scenarioComparison } from "./observe-scenario";

const HOST_A = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const HOST_B = "h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const HOST_C = "h_cccccccccccccccccccccccccccccccc";
const NOW = Date.UTC(2026, 10, 6, 12, 0, 0);

interface DeferredGate {
  readonly wait: Promise<void>;
  readonly release: () => void;
}

function createGate(): DeferredGate {
  let release = () => {};
  const wait = new Promise<void>(resolve => {
    release = resolve;
  });
  return { wait, release };
}

function hostBundle(hostId: string, range: string, cpuUser: number) {
  const step = range === "30d" ? 3_600_000 : range === "7d" ? 60_000 : 15_000;
  const resolution = range === "30d" ? "1h" : range === "7d" ? "1m" : "raw";
  const length = 8;
  const fromMs = NOW - step * length;
  return {
    hostId,
    histories: {
      summary: {
        hostId,
        kind: "summary",
        fromMs,
        toMs: NOW,
        resolution,
        stepMs: step,
        points: Array.from({ length }, (_, index) => ({
          atMs: fromMs + (index + 1) * step,
          coverageMs: step,
          partial: false,
          cpuCount: 16,
          uptimeMs: 3_600_000 + index * step,
          cpu: { user: cpuUser, system: 2, idle: 100 - cpuUser - 2, iowait: 0, steal: 0 },
          load: { one: cpuUser / 10, five: 0.5, fifteen: 0.4 },
          mem: { total: 8_589_934_592, available: 4_294_967_296, swapUsed: 0, swapInBytesPerSec: 0, swapOutBytesPerSec: 0 }
        }))
      },
      disks: {
        hostId,
        kind: "disks",
        fromMs,
        toMs: NOW,
        resolution,
        stepMs: step,
        series: [{
          id: "8:0",
          name: "nvme0n1",
          points: Array.from({ length }, (_, index) => ({
            atMs: fromMs + (index + 1) * step,
            readBytesPerSec: cpuUser * 100_000,
            writeBytesPerSec: 50_000,
            readsPerSec: 10,
            writesPerSec: 5,
            busyPct: cpuUser / 2
          }))
        }]
      },
      nets: {
        hostId,
        kind: "nets",
        fromMs,
        toMs: NOW,
        resolution,
        stepMs: step,
        series: [{
          id: "eth0",
          points: Array.from({ length }, (_, index) => ({
            atMs: fromMs + (index + 1) * step,
            rxBytesPerSec: cpuUser * 10_000,
            txBytesPerSec: 20_000,
            rxPacketsPerSec: 50,
            txPacketsPerSec: 40,
            rxDropsPerSec: 0,
            txDropsPerSec: 0,
            rxErrorsPerSec: 0,
            txErrorsPerSec: 0
          }))
        }]
      },
      filesystems: {
        hostId,
        kind: "filesystems",
        fromMs,
        toMs: NOW,
        resolution,
        stepMs: step,
        series: [{
          id: "/",
          points: [
            { atMs: NOW - step, total: 100_000_000_000, available: 50_000_000_000 },
            { atMs: NOW, total: 100_000_000_000, available: 50_000_000_000 }
          ]
        }]
      },
      block: {
        hostId,
        kind: "block",
        fromMs,
        toMs: NOW,
        resolution,
        stepMs: step,
        series: []
      }
    }
  };
}

function fleetBundle(hostId: string, range: string, cpuUser: number) {
  const full = hostBundle(hostId, range, cpuUser);
  return {
    hostId,
    histories: {
      summary: full.histories.summary,
      disks: full.histories.disks,
      nets: full.histories.nets,
      filesystems: full.histories.filesystems
    }
  };
}

function projectBundle(projectId: string, invocationsPerBucket: number) {
  const stepMs = 300_000;
  const points = 12;
  const fromMs = NOW - points * stepMs;
  const toMs = NOW;
  const col = (val: number) => Array.from({ length: points }, () => val);
  return {
    projectId,
    histories: {
      worker: {
        projectId,
        kind: "worker",
        fromMs,
        toMs,
        stepMs,
        series: [
          { metric: "worker.invocations", values: col(invocationsPerBucket) },
          { metric: "worker.cpuMsSum", values: col(invocationsPerBucket * 3) },
          { metric: "worker.cpuMsMax", values: col(12) },
          { metric: "worker.status.2xx", values: col(invocationsPerBucket) },
          { metric: "worker.status.3xx", values: col(0) },
          { metric: "worker.status.4xx", values: col(0) },
          { metric: "worker.status.5xx", values: col(0) },
          { metric: "worker.status.other", values: col(0) }
        ]
      },
      routes: {
        projectId,
        kind: "routes",
        fromMs,
        toMs,
        stepMs,
        series: [
          { metric: "route.GET /api.invocations", values: col(invocationsPerBucket) },
          { metric: "route.GET /api.cpuMsSum", values: col(invocationsPerBucket * 2) }
        ]
      },
      r2: {
        projectId,
        kind: "r2",
        fromMs,
        toMs,
        stepMs,
        series: []
      },
      collector: {
        projectId,
        kind: "collector",
        fromMs,
        toMs,
        stepMs,
        runs: Array.from({ length: points }, (_, index) => ({
          atMs: fromMs + index * stepMs,
          ok: true,
          detail: "ok",
          rowsRead: 1000,
          durationMs: 200
        }))
      }
    }
  };
}

const THREE_HOSTS = [
  { hostId: HOST_A, name: "alpha-node", createdAtMs: NOW - 86_400_000, revoked: false, lastReceivedAtMs: NOW - 5_000, online: true },
  { hostId: HOST_B, name: "bravo-node", createdAtMs: NOW - 86_400_000, revoked: false, lastReceivedAtMs: NOW - 5_000, online: true },
  { hostId: HOST_C, name: "charlie-node", createdAtMs: NOW - 86_400_000, revoked: false, lastReceivedAtMs: NOW - 5_000, online: true }
];

async function installBaseRoutes(page: Page) {
  await page.clock.install({ time: NOW });
  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts: THREE_HOSTS } }));
  await page.route("**/api/v1/hosts/*/system", route => {
    const id = /\/hosts\/([^/]+)\/system/u.exec(route.request().url())?.[1] ?? HOST_A;
    const label = id === HOST_A ? "alpha" : id === HOST_B ? "bravo" : "charlie";
    return route.fulfill({
      json: {
        reportedAtMs: NOW,
        system: { agent: "0.4.0", hostname: `${label}.internal`, os: "Debian 13", kernel: "6.12.0", arch: "x86_64", cpu: { model: "EPYC", threads: 16 } }
      }
    });
  });
  await page.route("**/api/v1/services", route => route.fulfill({ json: { services: [] } }));
}

test("host A to B navigation aborts A's deferred history and renders only B", async ({ page }) => {
  await installBaseRoutes(page);
  const gateA = createGate();
  const aborted: string[] = [];
  page.on("requestfailed", req => {
    if (req.url().includes("/history")) aborted.push(new URL(req.url()).pathname);
  });

  await page.route("**/api/v1/hosts/*/history*", async route => {
    const url = new URL(route.request().url());
    if (url.pathname.includes(HOST_A)) {
      await gateA.wait;
      try {
        await fulfillHistory(route, hostBundle(HOST_A, "1h", 20));
      } catch {}
      return;
    }
    await fulfillHistory(route, hostBundle(HOST_B, "1h", 75));
  });

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.getByRole("heading", { name: "alpha-node", level: 1 })).toBeVisible();
  await expect(page.locator(".ui-skeleton").first()).toBeVisible();

  await page.evaluate(id => { window.location.hash = `#/host/${id}`; }, HOST_B);
  await expect(page.getByRole("heading", { name: "bravo-node", level: 1 })).toBeVisible();
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("77%");

  await expect.poll(() => aborted.some(path => path.includes(HOST_A))).toBe(true);
  gateA.release();
  await expect(page.getByRole("heading", { name: "bravo-node", level: 1 })).toBeVisible();
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("77%");
});

test("project A to B navigation at the same range never shows A's data under B", async ({ page }) => {
  await installBaseRoutes(page);
  const gateB = createGate();
  const aborted: string[] = [];
  page.on("requestfailed", req => {
    if (req.url().includes("/projects/")) aborted.push(new URL(req.url()).pathname);
  });

  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({
    json: [
      { id: "alpha", name: "alpha", worker: "alpha", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } },
      { id: "bravo", name: "bravo", worker: "bravo", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } }
    ]
  }));
  await page.route("**/api/v1/projects/*/deployments", route => {
    const projectId = /\/projects\/([^/]+)\/deployments/u.exec(route.request().url())?.[1] ?? "alpha";
    return route.fulfill({ json: { projectId, worker: projectId, enabled: true, sync: null, deployments: [], versions: [] } });
  });
  await page.route("**/api/v1/projects/*/history*", async route => {
    const url = new URL(route.request().url());
    if (url.pathname.includes("/projects/bravo/")) {
      await gateB.wait;
      await fulfillHistory(route, projectBundle("bravo", 5_000));
      return;
    }
    await fulfillHistory(route, projectBundle("alpha", 1_000));
  });

  await page.goto("/#/project/alpha");
  await expect(page.getByRole("heading", { name: "alpha", level: 1 })).toBeVisible();
  await expect(page.getByRole("region", { name: "Cost ledger" })).toContainText("3,000 req");

  await page.evaluate(() => { window.location.hash = "#/project/bravo"; });
  await expect(page.getByRole("heading", { name: "bravo", level: 1 })).toBeVisible();
  await expect(page.getByRole("region", { name: "Cost ledger" })).toHaveCount(0);
  await expect(page.locator(".skeleton-ledger")).toBeVisible();

  gateB.release();
  await expect(page.getByRole("region", { name: "Cost ledger" })).toContainText("15,000 req");
});

test("host A to B where B fails never shows A's data under B", async ({ page }) => {
  await installBaseRoutes(page);
  await page.route("**/api/v1/hosts/*/history*", async route => {
    const url = new URL(route.request().url());
    if (url.pathname.includes(HOST_B)) {
      await route.fulfill({ status: 500, json: { error: { code: "internal", message: "failed" } } });
      return;
    }
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 25));
  });

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.getByRole("heading", { name: "alpha-node", level: 1 })).toBeVisible();
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("27%");

  await page.evaluate(id => { window.location.hash = `#/host/${id}`; }, HOST_B);
  await expect(page.getByRole("heading", { name: "bravo-node", level: 1 })).toBeVisible();
  await expect(page.getByRole("region", { name: "Charts" })).toHaveCount(0);
  await expect(page.getByRole("alert")).toContainText("The telemetry service returned 500.");
});

test("rapid A to B to C to A navigation aborts intermediate loads and settles on A", async ({ page }) => {
  await installBaseRoutes(page);
  const gateB = createGate();
  const gateC = createGate();
  const aborted: string[] = [];
  page.on("requestfailed", req => {
    if (req.url().includes("/history")) aborted.push(new URL(req.url()).pathname);
  });

  await page.route("**/api/v1/hosts/*/history*", async route => {
    const url = new URL(route.request().url());
    if (url.pathname.includes(HOST_B)) {
      await gateB.wait;
      try { await fulfillHistory(route, hostBundle(HOST_B, "1h", 60)); } catch {}
      return;
    }
    if (url.pathname.includes(HOST_C)) {
      await gateC.wait;
      try { await fulfillHistory(route, hostBundle(HOST_C, "1h", 80)); } catch {}
      return;
    }
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 18));
  });

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.getByRole("heading", { name: "alpha-node", level: 1 })).toBeVisible();
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("20%");

  await page.evaluate(id => { window.location.hash = `#/host/${id}`; }, HOST_B);
  await expect.poll(() => page.url()).toContain(HOST_B);
  await page.evaluate(id => { window.location.hash = `#/host/${id}`; }, HOST_C);
  await expect.poll(() => page.url()).toContain(HOST_C);
  await page.evaluate(id => { window.location.hash = `#/host/${id}`; }, HOST_A);

  await expect(page.getByRole("heading", { name: "alpha-node", level: 1 })).toBeVisible();
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("20%");
  await expect.poll(() => aborted.some(path => path.includes(HOST_B))).toBe(true);
  await expect.poll(() => aborted.some(path => path.includes(HOST_C))).toBe(true);

  gateB.release();
  gateC.release();
  await expect(page.getByRole("heading", { name: "alpha-node", level: 1 })).toBeVisible();
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("20%");
});

test("a range change whose history fails never keeps the previous range's charts", async ({ page }) => {
  await installBaseRoutes(page);
  await page.route("**/api/v1/hosts/*/history*", async route => {
    const range = new URL(route.request().url()).searchParams.get("range") ?? "1h";
    if (range === "7d") {
      await route.fulfill({ status: 500, json: { error: { code: "internal", message: "failed" } } });
      return;
    }
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 25));
  });

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("27%");

  await page.getByRole("button", { name: "7d", exact: true }).click();
  await expect(page.getByRole("alert")).toContainText("The telemetry service returned 500.");
  await expect(page.getByRole("region", { name: "Charts" })).toHaveCount(0);
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toHaveCount(0);
});

test("range change while a history downloads aborts the earlier range across resolutions", async ({ page }) => {
  await installBaseRoutes(page);
  const gate7d = createGate();
  const abortedRanges: string[] = [];
  page.on("requestfailed", req => {
    const range = new URL(req.url()).searchParams.get("range");
    if (range !== null) abortedRanges.push(range);
  });

  await page.route("**/api/v1/hosts/*/history*", async route => {
    const range = new URL(route.request().url()).searchParams.get("range") ?? "1h";
    if (range === "7d") {
      await gate7d.wait;
      try { await fulfillHistory(route, hostBundle(HOST_A, "7d", 40)); } catch {}
      return;
    }
    if (range === "30d") {
      await fulfillHistory(route, hostBundle(HOST_A, "30d", 85));
      return;
    }
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 15));
  });

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("17%");

  await page.getByRole("button", { name: "7d", exact: true }).click();
  await page.getByRole("button", { name: "30d", exact: true }).click();

  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("87%");
  await expect(page.getByRole("button", { name: "30d", exact: true })).toHaveAttribute("aria-pressed", "true");
  await expect(page.getByRole("status", { name: "Visible time window" })).toContainText("Past 30 days");
  await expect.poll(() => abortedRanges).toContain("7d");
  gate7d.release();
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("87%");
});

test("live, paused, and zoomed states respect the 15-second poll boundary and document.hidden", async ({ page }) => {
  await installBaseRoutes(page);
  const perHostCalls = new Map<string, number>();
  await page.route("**/api/v1/hosts/*/history*", async route => {
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1] ?? HOST_A;
    const next = (perHostCalls.get(id) ?? 0) + 1;
    perHostCalls.set(id, next);
    const kinds = new URL(route.request().url()).searchParams.get("kinds") ?? "";
    if (kinds.includes("block")) {
      await fulfillHistory(route, hostBundle(id, "1h", 20 + next));
    } else {
      await fulfillHistory(route, fleetBundle(id, "1h", 20 + next));
    }
  });

  await page.goto("/#/");
  await expect(page.getByRole("table", { name: "Fleet hosts" })).toBeVisible();
  await expect.poll(() => [HOST_A, HOST_B, HOST_C].map(id => perHostCalls.get(id))).toEqual([1, 1, 1]);

  await page.clock.runFor(15_000);
  await expect.poll(() => [HOST_A, HOST_B, HOST_C].map(id => perHostCalls.get(id))).toEqual([2, 2, 2]);

  let historyCalls = 0;
  await page.route("**/api/v1/hosts/*/history*", async route => {
    historyCalls += 1;
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 20 + historyCalls));
  });

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();
  expect(historyCalls).toBe(1);

  await page.clock.runFor(15_000);
  await expect.poll(() => historyCalls).toBe(2);

  await page.getByRole("button", { name: /^Live/u }).click();
  await expect(page.getByRole("button", { name: /^Live/u })).toHaveAttribute("aria-pressed", "false");
  await page.clock.runFor(15_000);
  expect(historyCalls).toBe(2);

  await page.getByRole("button", { name: /^Live/u }).click();
  await expect(page.getByRole("button", { name: /^Live/u })).toHaveAttribute("aria-pressed", "true");

  await page.evaluate(() => {
    Object.defineProperty(document, "hidden", { configurable: true, get: () => true });
  });
  await page.clock.runFor(15_000);
  expect(historyCalls).toBe(2);

  await page.evaluate(() => {
    Object.defineProperty(document, "hidden", { configurable: true, get: () => false });
  });
  await page.clock.runFor(15_000);
  await expect.poll(() => historyCalls).toBe(3);

  const plot = page.locator(".chart-plot .u-over").first();
  const box = await plot.boundingBox();
  if (box === null) throw new Error("missing plot box");
  await page.mouse.move(box.x + 20, box.y + 20);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width - 20, box.y + 20, { steps: 5 });
  await page.mouse.up();
  await expect(page.getByRole("button", { name: /^Reset/u })).toBeVisible();
  const afterZoomCalls = historyCalls;

  await page.clock.runFor(15_000);
  expect(historyCalls).toBe(afterZoomCalls);
});

test("a tab returning to the foreground refreshes at once only when live data is a live interval old", async ({ page }) => {
  await installBaseRoutes(page);
  let historyCalls = 0;
  await page.route("**/api/v1/hosts/*/history*", async route => {
    historyCalls += 1;
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 20 + historyCalls));
  });
  const setHidden = (hidden: boolean) => page.evaluate(value => {
    Object.defineProperty(document, "hidden", { configurable: true, get: () => value });
    document.dispatchEvent(new Event("visibilitychange"));
  }, hidden);

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();
  expect(historyCalls).toBe(1);

  await setHidden(true);
  await setHidden(false);
  await page.waitForTimeout(250);
  expect(historyCalls).toBe(1);

  await setHidden(true);
  await page.clock.runFor(60_000);
  await page.waitForTimeout(250);
  expect(historyCalls).toBe(1);
  await setHidden(false);
  await expect.poll(() => historyCalls).toBe(2);
  await page.waitForTimeout(250);
  expect(historyCalls).toBe(2);

  await page.getByRole("button", { name: /^Live/u }).click();
  await expect(page.getByRole("button", { name: /^Live/u })).toHaveAttribute("aria-pressed", "false");
  await setHidden(true);
  await page.clock.runFor(60_000);
  await setHidden(false);
  await page.waitForTimeout(250);
  expect(historyCalls).toBe(2);
});

test("manual refresh during an automatic tick and overlapping 304 revalidation settle cleanly", async ({ page }) => {
  await installBaseRoutes(page);
  const gateRefresh = createGate();
  let callCount = 0;
  let sawIfNoneMatch = false;
  const etag = 'W/"host-a-1h-v1"';

  await page.route("**/api/v1/hosts/*/history*", async (route: Route) => {
    callCount += 1;
    if (route.request().headers()["if-none-match"] === etag) {
      sawIfNoneMatch = true;
      if (callCount === 2) await gateRefresh.wait;
      await route.fulfill({ status: 304, headers: { ETag: etag, "Cache-Control": "no-store" } });
      return;
    }
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 33));
  });

  await page.addInitScript((tag: string) => {
    const origFetch = window.fetch.bind(window);
    window.fetch = async (input, init) => {
      const response = await origFetch(input, init);
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      if (url.includes("/history") && response.status === 200) {
        const headers = new Headers(response.headers);
        headers.set("ETag", tag);
        return new Response(await response.arrayBuffer(), { status: 200, headers });
      }
      return response;
    };
  }, etag);

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("35%");
  expect(callCount).toBe(1);

  await page.clock.runFor(15_000);
  await expect.poll(() => callCount).toBe(2);
  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  gateRefresh.release();

  await expect.poll(() => sawIfNoneMatch).toBe(true);
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("35%");
  await expect(page.locator(".notice-warn")).toHaveCount(0);
});

test("malformed history frame and auth 401 during refresh surface explicit errors", async ({ page }) => {
  await installBaseRoutes(page);
  let mode: "ok" | "401" | "malformed" = "ok";

  await page.route("**/api/v1/hosts/*/history*", async route => {
    if (mode === "401") {
      await route.fulfill({ status: 401, json: { error: { code: "unauthorized", message: "unauthorized" } } });
      return;
    }
    if (mode === "malformed") {
      await route.fulfill({ status: 200, contentType: HISTORY_CONTENT_TYPE, body: "bad" });
      return;
    }
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 22));
  });

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("24%");

  mode = "401";
  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect(page.locator(".notice-warn")).toContainText("Open Stats from a device on the tailnet.");
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("24%");
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();

  mode = "malformed";
  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect(page.locator(".notice-warn")).toContainText("The response did not match the telemetry contract.");
  await expect(page.locator(".strip-cell", { hasText: "CPU" })).toContainText("24%");
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();
});

test("disposal during an active chart load aborts the load and leaves no uplot roots", async ({ page }) => {
  await installBaseRoutes(page);
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  const gate = createGate();
  let aborted = false;
  page.on("requestfailed", req => {
    if (req.url().includes("/history")) aborted = true;
  });

  await page.route("**/api/v1/hosts/*/history*", async route => {
    await gate.wait;
    try { await fulfillHistory(route, hostBundle(HOST_A, "1h", 30)); } catch {}
  });

  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.getByRole("heading", { name: "alpha-node", level: 1 })).toBeVisible();

  await page.evaluate(() => { window.location.hash = "#/services"; });
  await expect(page.getByText("No services are configured.")).toBeVisible();
  await expect.poll(() => aborted).toBe(true);

  gate.release();
  const uplotCount = await page.evaluate(() => document.querySelectorAll(".uplot").length);
  expect(uplotCount).toBe(0);
});

test("fleet refresh reports a row failure, clears it on recovery, and dedupes a shared host failure", async ({ page }) => {
  await installBaseRoutes(page);
  let failHistory = false;
  let failHosts = false;
  await page.route("**/api/v1/hosts", route => {
    if (failHosts) return route.fulfill({ status: 503, body: "unavailable" });
    return route.fulfill({ json: { hosts: THREE_HOSTS } });
  });
  await page.route("**/api/v1/hosts/*/history*", route => {
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1] ?? HOST_A;
    if (failHistory) return route.fulfill({ status: 503, body: "unavailable" });
    return fulfillHistory(route, fleetBundle(id, "1h", 25));
  });
  await page.goto("/#/");
  await expect(page.getByRole("table", { name: "Fleet hosts" })).toContainText("alpha-node");

  failHistory = true;
  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect(page.locator(".notice-warn")).toBeVisible();

  failHistory = false;
  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect(page.locator(".notice-warn")).toHaveCount(0);

  failHosts = true;
  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect(page.locator(".notice-warn")).toHaveCount(1);
});

test("fleet requests /system only on mount and manual refresh, and filtering or sorting issues no host requests", async ({ page }) => {
  await installBaseRoutes(page);
  const quiet = Array.from({ length: 10 }, (_, index) => ({ hostId: `h_${index.toString(16).padStart(32, "0")}`, name: `quiet-${index}`, createdAtMs: NOW - 86_400_000, revoked: false, lastReceivedAtMs: NOW - 86_400_000, online: false }));
  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts: [...THREE_HOSTS, ...quiet] } }));
  let systemCalls = 0;
  let historyCalls = 0;

  await page.route("**/api/v1/hosts/*/system", route => {
    systemCalls += 1;
    const id = /\/hosts\/([^/]+)\/system/u.exec(route.request().url())?.[1] ?? HOST_A;
    const label = id === HOST_A ? "alpha" : id === HOST_B ? "bravo" : "charlie";
    return route.fulfill({
      json: {
        reportedAtMs: NOW,
        system: { agent: "0.4.0", hostname: `${label}.internal`, os: "Debian 13", kernel: "6.12.0", arch: "x86_64", cpu: { model: "EPYC", threads: 16 } }
      }
    });
  });

  await page.route("**/api/v1/hosts/*/history*", async route => {
    historyCalls += 1;
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1] ?? HOST_A;
    const cpu = id === HOST_A ? 40 : id === HOST_B ? 20 : 60;
    await fulfillHistory(route, fleetBundle(id, "1h", cpu));
  });

  await page.goto("/#/");
  await expect(page.getByRole("table", { name: "Fleet hosts" })).toContainText("charlie-node");
  expect(systemCalls).toBe(3);
  expect(historyCalls).toBe(3);

  await page.getByRole("searchbox", { name: "Search hosts" }).fill("bravo");
  await expect(page.getByRole("table", { name: "Fleet hosts" }).locator("tbody tr")).toHaveCount(1);
  expect(systemCalls).toBe(3);
  expect(historyCalls).toBe(3);

  await page.getByRole("searchbox", { name: "Search hosts" }).fill("");
  await expect(page.getByRole("table", { name: "Fleet hosts" }).locator("tbody tr")).toHaveCount(3);
  expect(systemCalls).toBe(3);
  expect(historyCalls).toBe(3);

  await page.getByRole("columnheader", { name: "Host" }).getByRole("button").click();
  expect(systemCalls).toBe(3);
  expect(historyCalls).toBe(3);

  await page.clock.runFor(15_000);
  await expect.poll(() => historyCalls).toBe(6);
  expect(systemCalls).toBe(3);

  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect.poll(() => historyCalls).toBe(9);
  await expect.poll(() => systemCalls).toBe(6);
});

test("virtual machines stay folded under their host, uncounted and unread until opened @mobile", async ({ page }) => {
  await installBaseRoutes(page);
  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts: THREE_HOSTS.map(host => host.hostId === HOST_A ? host : { ...host, guestOf: HOST_A }) } }));
  const read = new Set<string>();
  await page.route("**/api/v1/hosts/*/history*", async route => {
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1] ?? HOST_A;
    read.add(id);
    const bundle = new URL(route.request().url()).searchParams.get("kinds")?.includes("block") === true ? hostBundle : fleetBundle;
    await fulfillHistory(route, bundle(id, "1h", 48));
  });
  await page.goto("/#/");
  const table = page.getByRole("table", { name: "Fleet hosts" });
  await expect(table.locator("tbody tr")).toHaveCount(1);
  await expect(page.getByRole("region", { name: "All hosts" })).toContainText("8 of 16 cores");
  expect([...read]).toEqual([HOST_A]);
  await table.getByRole("button", { name: "Show 2 guests" }).click();
  await expect(table.locator("tbody tr")).toHaveCount(3);
  await expect(table.getByRole("row", { name: /bravo-node/u })).toContainText("guest, already counted");
  await expect(page.getByRole("region", { name: "All hosts" })).toContainText("8 of 16 cores");
  await table.getByRole("button", { name: "Hide 2 guests" }).click();
  await expect(table.locator("tbody tr")).toHaveCount(1);
  await table.getByRole("link", { name: "alpha-node" }).click();
  await expect(page.getByRole("link", { name: "charlie-node", exact: true })).toBeVisible();
});

test("fleet metric sort fetches each host history once per tick and once per manual refresh", async ({ page }) => {
  await installBaseRoutes(page);
  const calls = new Map<string, number>();
  await page.route("**/api/v1/hosts/*/history*", async route => {
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1] ?? HOST_A;
    calls.set(id, (calls.get(id) ?? 0) + 1);
    await fulfillHistory(route, fleetBundle(id, "1h", id === HOST_A ? 40 : id === HOST_B ? 20 : 60));
  });
  const table = page.getByRole("table", { name: "Fleet hosts" });
  const total = () => [...calls.values()].reduce((sum, count) => sum + count, 0);
  const settle = async () => {
    await expect(table).toHaveAttribute("aria-busy", "false");
    await page.waitForTimeout(250);
  };

  await page.goto("/#/");
  await expect(table).toContainText("charlie-node");
  await table.getByRole("columnheader", { name: "CPU" }).getByRole("button", { name: "CPU" }).click();
  await settle();
  await expect(table.locator("tbody tr").first()).toContainText("bravo-node");
  expect(total()).toBe(3);

  await page.clock.runFor(15_000);
  await expect.poll(total).toBeGreaterThanOrEqual(6);
  await settle();
  expect([...calls.values()]).toEqual([2, 2, 2]);

  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect.poll(total).toBeGreaterThanOrEqual(9);
  await settle();
  expect([...calls.values()]).toEqual([3, 3, 3]);
});

test("service health bars refetch every few minutes, not on every live tick", async ({ page }) => {
  await installBaseRoutes(page);
  const names = ["alpha", "bravo", "charlie"];
  const service = (name: string) => ({ name, hostIds: [HOST_A], healthUrl: "https://example.test/health", unit: `${name}.service`, createdAtMs: NOW - 86_400_000, health: { status: "ok", atMs: NOW - 5_000, ms: 5, httpStatus: 200, reason: null, checks: [] } });
  const healthCalls: string[] = [];
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "services", analyticsCollection: false, cloudflareDeployments: false, tailEvents: false, applicationEvents: true, infraMetrics: true } }));
  await page.route("**/api/v1/services", route => route.fulfill({ json: { services: names.map(service) } }));
  await page.route(/\/api\/v1\/services\/[^/]+\/health/u, route => {
    const name = /services\/([^/]+)\/health/u.exec(route.request().url())?.[1] ?? "";
    healthCalls.push(name);
    return route.fulfill({ json: { service: name, fromMs: NOW - 3_600_000, toMs: NOW, stepMs: 300_000, bars: Array.from({ length: 12 }, (_, index) => ({ atMs: NOW - 3_600_000 + index * 300_000, probes: 5, up: 5, meanMs: 12 })) } });
  });

  await page.goto("/#/services");
  await expect(page.getByRole("table", { name: "Services" })).toContainText("charlie");
  await expect.poll(() => healthCalls.length).toBe(3);

  for (let tick = 0; tick < 20; tick += 1) await page.clock.runFor(15_000);
  await expect.poll(() => healthCalls.length).toBe(6);
  await page.waitForTimeout(250);
  expect(healthCalls).toHaveLength(6);

  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect.poll(() => healthCalls.length).toBe(9);
});

test("a live refresh reads a host's services once", async ({ page }) => {
  await installBaseRoutes(page);
  await page.route("**/api/v1/hosts/*/history*", route => fulfillHistory(route, hostBundle(HOST_A, "1h", 20)));
  let refreshes = 0;
  await page.route("**/api/v1/hosts", route => {
    refreshes += 1;
    const hosts = THREE_HOSTS.map(host => ({ ...host, lastReceivedAtMs: NOW + refreshes }));
    return route.fulfill({ json: { hosts } });
  });
  let reads = 0;
  await page.route(/\/api\/v1\/hosts\/[^/]+\/services\?/u, route => {
    reads += 1;
    return route.fulfill({ json: { fromMs: NOW - 3_600_000, toMs: NOW, stepMs: 60_000, services: [] } });
  });
  await page.goto(`/#/host/${HOST_A}`);
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();
  await expect.poll(() => reads).toBeGreaterThan(0);
  const loaded = { reads, refreshes };
  for (let tick = 1; tick <= 3; tick += 1) {
    await page.clock.runFor(15_000);
    await expect.poll(() => refreshes).toBe(loaded.refreshes + tick);
    await expect.poll(() => reads).toBeGreaterThanOrEqual(loaded.reads + tick);
  }
  expect(loaded.reads).toBe(1);
  expect(reads).toBe(4);
});

test("a direct host page load requests its history and system while the host list is still pending", async ({ page }) => {
  await installBaseRoutes(page);
  const gate = createGate();
  const requests: string[] = [];
  await page.route("**/api/v1/hosts", async route => {
    requests.push("hosts");
    await gate.wait;
    await route.fulfill({ json: { hosts: THREE_HOSTS } });
  });
  await page.route("**/api/v1/hosts/*/history*", async route => {
    requests.push("history");
    await fulfillHistory(route, hostBundle(HOST_A, "1h", 20));
  });
  page.on("request", request => { if (request.url().includes("/system")) requests.push("system"); });

  await page.goto(`/#/host/${HOST_A}`);
  await expect.poll(() => requests.filter(name => name !== "hosts").sort()).toEqual(["history", "system"]);
  await expect(page.getByRole("region", { name: "Charts" })).toHaveCount(0);
  gate.release();
  await expect(page.getByRole("heading", { name: "alpha-node", level: 1 })).toBeVisible();
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();
  expect(requests.filter(name => name === "history")).toHaveLength(1);
  expect(requests.filter(name => name === "system")).toHaveLength(1);
});

test("a host page whose id is missing from the host list reports Host not found without an error", async ({ page }) => {
  await installBaseRoutes(page);
  let historyCalls = 0;
  await page.route("**/api/v1/hosts/*/history*", route => {
    historyCalls += 1;
    return route.fulfill({ status: 404, json: { error: { code: "not_found", message: "host not found" } } });
  });
  await page.route("**/api/v1/hosts/*/system", route => route.fulfill({ status: 404, json: { error: { code: "not_found", message: "host not found" } } }));
  await page.route("**/api/v1/hosts/h_dddddddddddddddddddddddddddddddd", route => route.fulfill({ status: 404, json: { error: { code: "not_found", message: "host not found" } } }));
  await page.goto("/#/host/h_dddddddddddddddddddddddddddddddd");
  await expect(page.getByText("Host not found")).toBeVisible();
  await expect(page.getByRole("link", { name: "Back to hosts" })).toBeVisible();
  await expect(page.locator(".notice-warn")).toHaveCount(0);
  await expect(page.getByRole("alert")).toHaveCount(0);
  expect(historyCalls).toBeLessThanOrEqual(1);
});

test("a host page with a syntactically invalid id requests no host data", async ({ page }) => {
  await installBaseRoutes(page);
  const hostData: string[] = [];
  page.on("request", request => {
    const path = new URL(request.url()).pathname;
    if (/\/api\/v1\/hosts\/[^/]+\/(history|system)/u.test(path)) hostData.push(path);
  });
  await page.goto("/#/host/not-a-host");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await page.waitForTimeout(250);
  expect(hostData).toEqual([]);
});

test("fleet scheduler keeps concurrency at most 4, starts the 5th host before slow earlier hosts finish, and requests only visible page hosts", async ({ page }) => {
  await page.clock.install({ time: NOW });
  const twelveHosts = Array.from({ length: 12 }, (_, index) => {
    const hex = index.toString(16).padStart(2, "0");
    return {
      hostId: `h_${hex.repeat(16)}`,
      name: `node-${String(index + 1).padStart(2, "0")}`,
      createdAtMs: NOW - 86_400_000,
      revoked: false,
      lastReceivedAtMs: NOW - 5_000,
      online: true
    };
  });
  const slowGate = createGate();
  const seenHosts = new Set<string>();
  let inFlightHistories = 0;
  let maxInFlightHistories = 0;
  let fifthStartedWhileSlowPending = false;
  let slowPending = true;

  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts: twelveHosts } }));
  await page.route("**/api/v1/services", route => route.fulfill({ json: { services: [] } }));
  await page.route("**/api/v1/hosts/*/system", route => route.fulfill({
    json: { reportedAtMs: NOW, system: { agent: "0.4.0", hostname: "node", os: "Debian 13", kernel: "6.12.0", arch: "x86_64", cpu: { model: "EPYC", threads: 16 } } }
  }));

  await page.route("**/api/v1/hosts/*/history*", async route => {
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1] ?? twelveHosts[0]!.hostId;
    seenHosts.add(id);
    inFlightHistories += 1;
    if (inFlightHistories > maxInFlightHistories) maxInFlightHistories = inFlightHistories;
    if (id === twelveHosts[4]!.hostId && slowPending) fifthStartedWhileSlowPending = true;
    if (id === twelveHosts[0]!.hostId || id === twelveHosts[1]!.hostId || id === twelveHosts[2]!.hostId) {
      await slowGate.wait;
    }
    inFlightHistories -= 1;
    await fulfillHistory(route, fleetBundle(id, "1h", 25));
  });

  await page.goto("/#/");
  await expect.poll(() => fifthStartedWhileSlowPending).toBe(true);
  slowPending = false;
  slowGate.release();

  await expect(page.getByRole("table", { name: "Fleet hosts" }).locator("tbody tr")).toHaveCount(10);
  expect(maxInFlightHistories).toBeLessThanOrEqual(4);
  expect(seenHosts.size).toBe(10);
  expect(seenHosts.has(twelveHosts[10]!.hostId)).toBe(false);
  expect(seenHosts.has(twelveHosts[11]!.hostId)).toBe(false);
});

test("projects overview requests no from=0 or eager range history, reuses ledger histories for trends, and falls back to range history on ledger failure", async ({ page }) => {
  await installBaseRoutes(page);
  const historyUrls: string[] = [];

  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({
    json: [
      { id: "alpha", name: "alpha", worker: "alpha", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } },
      { id: "broken", name: "broken", worker: "broken", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } }
    ]
  }));
  await page.route("**/api/v1/projects/*/deployments", route => {
    const projectId = /\/projects\/([^/]+)\/deployments/u.exec(route.request().url())?.[1] ?? "alpha";
    return route.fulfill({ json: { projectId, worker: projectId, enabled: true, sync: null, deployments: [], versions: [] } });
  });
  await page.route("**/api/v1/projects/*/history*", async route => {
    const url = new URL(route.request().url());
    historyUrls.push(`${url.pathname}${url.search}`);
    if (url.pathname.includes("/projects/broken/") && url.searchParams.has("from")) {
      await route.fulfill({ status: 500, json: { error: { code: "internal", message: "ledger failed" } } });
      return;
    }
    const projectId = url.pathname.includes("/projects/broken/") ? "broken" : "alpha";
    await fulfillHistory(route, projectBundle(projectId, 500));
  });

  await page.goto("/#/projects");
  await expect(page.getByRole("table", { name: "Projects" })).toContainText("alpha");
  await expect(page.getByRole("table", { name: "Projects" })).toContainText("unavailable");

  expect(historyUrls.some(url => url.includes("from=0"))).toBe(false);
  expect(historyUrls.some(url => url.includes("range="))).toBe(false);

  const countBeforeAlphaExpand = historyUrls.length;
  await page.getByRole("button", { name: "Show alpha trends" }).click();
  await expect(page.locator(".projects-trends").first()).toBeVisible();
  expect(historyUrls.length).toBe(countBeforeAlphaExpand);

  await page.getByRole("button", { name: "Show broken trends" }).click();
  await expect.poll(() => historyUrls.some(url => url.includes("/projects/broken/history?range=1h"))).toBe(true);
  await expect(page.locator(".projects-trends")).toHaveCount(2);
});

test("a paused projects overview requests no ledger history as the wall clock rolls past a bucket", async ({ page }) => {
  await installBaseRoutes(page);
  const historyUrls: string[] = [];
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({
    json: [{ id: "alpha", name: "alpha", worker: "alpha", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } }]
  }));
  await page.route("**/api/v1/projects/*/deployments", route => route.fulfill({ json: { projectId: "alpha", worker: "alpha", enabled: true, sync: null, deployments: [], versions: [] } }));
  await page.route("**/api/v1/projects/*/history*", async route => {
    const url = new URL(route.request().url());
    historyUrls.push(`${url.pathname}${url.search}`);
    await fulfillHistory(route, projectBundle("alpha", 500));
  });

  await page.goto("/#/projects");
  await expect(page.getByRole("table", { name: "Projects" })).toContainText("/mo");
  await page.getByRole("button", { name: /^Live/u }).click();
  await expect(page.getByRole("button", { name: /^Live/u })).toHaveAttribute("aria-pressed", "false");
  const settled = historyUrls.length;
  await page.clock.runFor(10 * 60_000);
  await expect(page.getByRole("table", { name: "Projects" })).toContainText("/mo");
  expect(historyUrls.slice(settled)).toEqual([]);
});

test("closed project page defers comparison and occurrences until their sections open", async ({ page }) => {
  await installBaseRoutes(page);
  const scenario = await buildScenario(NOW);
  let comparisonCalls = 0;
  let occurrenceCalls = 0;
  let healthCalls = 0;
  let issuesCalls = 0;

  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({
    json: [
      { id: "stats", name: "stats", worker: "stats", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: ["b25c2595ba784bb1bd51a87a3e87c62b"], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } }
    ]
  }));
  await page.route("**/api/v1/projects/stats/deployments", route => route.fulfill({ json: scenario.deployments }));
  await page.route("**/api/v1/projects/stats/deployments/*/comparison*", route => {
    comparisonCalls += 1;
    const match = /\/deployments\/([^/]+)\/comparison/u.exec(route.request().url());
    const body = scenarioComparison(scenario, match?.[1] ?? "", "1h");
    return route.fulfill({ json: body ?? {} });
  });
  await page.route("**/api/v1/projects/stats/history*", route => fulfillHistory(route, projectBundle("stats", 1_000)));
  await page.route("**/api/observe/stats/**", async route => {
    const url = new URL(route.request().url());
    const path = url.pathname.slice("/api/observe/stats".length);
    if (path === "/health") healthCalls += 1;
    if (path === "/issues") issuesCalls += 1;
    if (path.endsWith("/occurrences")) occurrenceCalls += 1;
    const response = await answer(scenario, NOW, new Request(`https://observe${path}${url.search}`, { method: route.request().method() }));
    return route.fulfill({ status: response.status, contentType: response.headers.get("content-type") ?? "application/json", body: await response.text() });
  });

  await page.goto("/#/project/stats");
  await expect(page.getByRole("heading", { name: "stats", level: 1 })).toBeVisible();
  await expect(page.getByRole("region", { name: "Cost ledger" })).toBeVisible();
  await expect.poll(() => healthCalls).toBe(1);
  await expect.poll(() => issuesCalls).toBe(1);
  expect(comparisonCalls).toBe(0);
  expect(occurrenceCalls).toBe(0);

  await page.getByRole("button", { name: /Deployments/u }).click();
  await expect.poll(() => comparisonCalls).toBe(1);
  expect(occurrenceCalls).toBe(0);

  await page.getByRole("button", { name: /Errors/u }).click();
  await expect.poll(() => occurrenceCalls).toBe(1);
});

test("fleet metric sorting loads every matching host before ordering across pages @mobile", async ({ page }) => {
  await page.clock.install({ time: NOW });
  const hosts = Array.from({ length: 12 }, (_, index) => ({
    hostId: `h_${index.toString(16).padStart(2, "0").repeat(16)}`,
    name: `node-${String(index + 1).padStart(2, "0")}`,
    createdAtMs: NOW - 86_400_000,
    revoked: false,
    lastReceivedAtMs: NOW - 5_000,
    online: true
  }));
  const seen = new Set<string>();
  const offPage = createGate();
  const cancelled = new Set<string>();
  page.on("requestfailed", request => {
    if (request.url().includes("/history")) cancelled.add(new URL(request.url()).pathname);
  });
  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts } }));
  await page.route("**/api/v1/services", route => route.fulfill({ json: { services: [] } }));
  await page.route("**/api/v1/hosts/*/system", route => route.fulfill({ json: { reportedAtMs: NOW, system: { agent: "0.4.0", hostname: "node", os: "Debian 13", kernel: "6.12.0", arch: "x86_64", cpu: { model: "EPYC", threads: 16 } } } }));
  await page.route("**/api/v1/hosts/*/history*", async route => {
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1];
    if (id === undefined) throw new Error("missing host ID");
    seen.add(id);
    const index = hosts.findIndex(host => host.hostId === id);
    if (index >= 10) await offPage.wait;
    try {
      await fulfillHistory(route, fleetBundle(id, "1h", 90 - index * 5));
    } catch (error) {
      if (route.request().failure() === null) throw error;
    }
  });
  await page.goto("/#/");
  const table = page.getByRole("table", { name: "Fleet hosts" });
  await expect(table.locator("tbody tr")).toHaveCount(10);
  expect(seen.size).toBe(10);
  await table.getByRole("columnheader", { name: "CPU" }).getByRole("button", { name: "CPU" }).click();
  try {
    await expect.poll(() => seen.size).toBe(12);
    await expect(page.getByRole("status").filter({ hasText: "Loading all matching hosts for sorting" })).toBeVisible();
    await expect(table).toHaveAttribute("aria-busy", "true");
    await table.getByRole("columnheader", { name: "Host" }).getByRole("button").click();
    await expect(page.getByRole("status").filter({ hasText: "Loading all matching hosts for sorting" })).toHaveCount(0);
    await expect.poll(() => cancelled.size).toBeGreaterThan(0);
    await table.getByRole("columnheader", { name: "CPU" }).getByRole("button", { name: "CPU" }).click();
    await expect(page.getByRole("status").filter({ hasText: "Loading all matching hosts for sorting" })).toBeVisible();
  } finally {
    offPage.release();
  }
  await expect(page.getByRole("status").filter({ hasText: "Loading all matching hosts for sorting" })).toHaveCount(0);
  await expect(table).toHaveAttribute("aria-busy", "false");
  await expect(table.locator("tbody tr").first()).toContainText("node-12");
  await page.getByRole("button", { name: "Next page" }).click();
  await expect(table.locator("tbody tr")).toHaveCount(2);
  await expect(table.locator("tbody tr").last()).toContainText("node-01");
});


test("fleet metric sorting reports an off-page history failure @mobile", async ({ page }) => {
  await page.clock.install({ time: NOW });
  const hosts = Array.from({ length: 12 }, (_, index) => ({
    hostId: `h_${index.toString(16).padStart(2, "0").repeat(16)}`,
    name: `node-${String(index + 1).padStart(2, "0")}`,
    createdAtMs: NOW - 86_400_000,
    revoked: false,
    lastReceivedAtMs: NOW - 5_000,
    online: true
  }));
  let failOffPage = true;
  const failRequest = createGate();
  const otherRequest = createGate();
  const requested = new Set<string>();
  const cancelled = new Set<string>();
  page.on("requestfailed", request => {
    if (request.url().includes("/history")) cancelled.add(new URL(request.url()).pathname);
  });
  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts } }));
  await page.route("**/api/v1/services", route => route.fulfill({ json: { services: [] } }));
  await page.route("**/api/v1/hosts/*/system", route => route.fulfill({ json: { reportedAtMs: NOW, system: { agent: "0.4.0", hostname: "node", os: "Debian 13", kernel: "6.12.0", arch: "x86_64", cpu: { model: "EPYC", threads: 16 } } } }));
  await page.route("**/api/v1/hosts/*/history*", async route => {
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1];
    if (id === undefined) throw new Error("missing host ID");
    const index = hosts.findIndex(host => host.hostId === id);
    if (index >= 10 && failOffPage) {
      requested.add(id);
      if (index === 10) {
        await failRequest.wait;
        return route.fulfill({ status: 503, body: "unavailable" });
      }
      await otherRequest.wait;
      if (route.request().failure() !== null) return;
    }
    return fulfillHistory(route, fleetBundle(id, "1h", 90 - index * 5));
  });
  await page.goto("/#/");
  const table = page.getByRole("table", { name: "Fleet hosts" });
  await expect(table.locator("tbody tr")).toHaveCount(10);
  await table.getByRole("columnheader", { name: "CPU" }).getByRole("button", { name: "CPU" }).click();
  try {
    await expect.poll(() => requested.size).toBe(2);
    failRequest.release();
    await expect(page.getByRole("alert").filter({ hasText: "Could not sort all matching hosts" })).toBeVisible();
    await expect(page.getByRole("status").filter({ hasText: "Loading all matching hosts for sorting" })).toHaveCount(0);
    await expect.poll(() => [...cancelled].some(path => path.includes(hosts[11]!.hostId))).toBe(true);
  } finally {
    failRequest.release();
    otherRequest.release();
  }
  failOffPage = false;
  await table.getByRole("columnheader", { name: "Host" }).getByRole("button").click();
  await expect(page.getByText("Could not sort all matching hosts", { exact: false })).toHaveCount(0);
  await table.getByRole("columnheader", { name: "CPU" }).getByRole("button", { name: "CPU" }).click();
  await expect(table.locator("tbody tr").first()).toContainText("node-12");
  await expect(page.getByText("Could not sort all matching hosts", { exact: false })).toHaveCount(0);
});

test("changing the project range aborts the previous ledger windows", async ({ page }) => {
  await installBaseRoutes(page);
  let gate = createGate();
  const waiting: string[] = [];
  const aborted: string[] = [];
  page.on("requestfailed", request => {
    if (request.url().includes("/projects/alpha/history")) aborted.push(request.url());
  });
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({ json: [{ id: "alpha", name: "alpha", worker: "alpha", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } }] }));
  await page.route("**/api/v1/projects/alpha/deployments", route => route.fulfill({ json: { projectId: "alpha", worker: "alpha", enabled: true, sync: null, deployments: [], versions: [] } }));
  await page.route("**/api/v1/projects/alpha/history*", async route => {
    const url = new URL(route.request().url());
    const from = url.searchParams.get("from");
    const to = url.searchParams.get("to");
    if (from !== null && to !== null && Number(to) - Number(from) === 3_600_000) {
      waiting.push(route.request().url());
      await gate.wait;
      if (route.request().failure() !== null) return;
    }
    const bundle = projectBundle("alpha", 1_000);
    if (url.searchParams.get("range") === "6h") {
      bundle.histories.worker.fromMs -= 7_200_000;
      bundle.histories.worker.toMs -= 7_200_000;
    }
    await fulfillHistory(route, bundle);
  });
  await page.goto("/#/project/alpha?range=1h");
  try {
    await expect.poll(() => waiting.length).toBeGreaterThanOrEqual(2);
    await page.getByRole("button", { name: "6h", exact: true }).click();
    await expect.poll(() => aborted.filter(url => waiting.includes(url)).length).toBeGreaterThanOrEqual(2);
    await expect(page.getByRole("region", { name: "Cost ledger" })).toHaveCount(0);
    await expect(page.locator(".skeleton-ledger")).toBeVisible();
    gate.release();
    await expect(page.getByRole("region", { name: "Cost ledger" })).toBeVisible();
    gate = createGate();
    await page.getByRole("button", { name: "1h", exact: true }).click();
    await expect.poll(() => waiting.length).toBeGreaterThanOrEqual(4);
    await expect(page.getByRole("region", { name: "Cost ledger" })).toHaveCount(0);
    await expect(page.locator(".skeleton-ledger")).toBeVisible();
  } finally {
    gate.release();
  }
  await expect(page.getByRole("region", { name: "Cost ledger" })).toBeVisible();
});

test("filtering out an expanded project aborts its fallback trend request", async ({ page }) => {
  await installBaseRoutes(page);
  const gate = createGate();
  let requests = 0;
  let cancelled = false;
  page.on("requestfailed", request => {
    if (request.url().includes("/projects/broken/history?range=")) cancelled = true;
  });
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({ json: [{ id: "broken", name: "broken", worker: "broken", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } }] }));
  await page.route("**/api/v1/projects/broken/deployments", route => route.fulfill({ json: { projectId: "broken", worker: "broken", enabled: true, sync: null, deployments: [], versions: [] } }));
  await page.route("**/api/v1/projects/broken/history*", async route => {
    const url = new URL(route.request().url());
    if (url.searchParams.has("from")) return route.fulfill({ status: 500, body: "unavailable" });
    requests += 1;
    await gate.wait;
    if (route.request().failure() !== null) return;
    return fulfillHistory(route, projectBundle("broken", 500));
  });
  await page.goto("/#/projects");
  await expect(page.getByRole("table", { name: "Projects" })).toContainText("unavailable");
  try {
    await page.getByRole("button", { name: "Show broken trends" }).click();
    await expect.poll(() => requests).toBe(1);
    await page.getByRole("searchbox", { name: "Search projects" }).fill("other");
    await expect.poll(() => cancelled).toBe(true);
    expect(requests).toBe(1);
    gate.release();
    await page.getByRole("searchbox", { name: "Search projects" }).fill("");
    await expect.poll(() => requests).toBe(2);
    await expect(page.locator(".projects-trends")).toBeVisible();
  } finally {
    gate.release();
  }
});

test("projects overview renders the latest summary from the list response and issues no deployment history request", async ({ page }) => {
  await installBaseRoutes(page);
  let deploymentRequests = 0;
  page.on("request", request => { if (request.url().includes("/deployments")) deploymentRequests += 1; });
  const latestDeployment = { status: "available", deployment: { id: "00000000-0000-4000-8000-0000000000aa", atMs: NOW - 60_000, source: "api", message: null, deferred: false, versions: [{ id: "7f3a8e2b-9c1d-4e5f-6a7b-8c9d0e1f2a3b", percentage: 100 }] }, versions: [{ id: "7f3a8e2b-9c1d-4e5f-6a7b-8c9d0e1f2a3b", tag: "release", message: null }] };
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({ json: [{ id: "alpha", name: "alpha", worker: "alpha", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false }, latestDeployment }] }));
  await page.route("**/api/v1/projects/alpha/history*", route => fulfillHistory(route, projectBundle("alpha", 500)));
  await page.goto("/#/projects");
  await expect(page.getByRole("table", { name: "Projects" })).toContainText("release");
  expect(deploymentRequests).toBe(0);
});

test("fleet metric sorting fetches system details only for visible hosts", async ({ page }) => {
  await page.clock.install({ time: NOW });
  const hosts = Array.from({ length: 24 }, (_, index) => ({
    hostId: `h_${index.toString(16).padStart(2, "0").repeat(16)}`,
    name: `node-${String(index + 1).padStart(2, "0")}`,
    createdAtMs: NOW - 86_400_000,
    revoked: false,
    lastReceivedAtMs: NOW - 5_000,
    online: true
  }));
  const histories = new Set<string>();
  const systems = new Set<string>();
  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts } }));
  await page.route("**/api/v1/services", route => route.fulfill({ json: { services: [] } }));
  await page.route("**/api/v1/hosts/*/system", route => {
    const id = /\/hosts\/([^/]+)\/system/u.exec(route.request().url())?.[1];
    if (id === undefined) throw new Error("missing host ID");
    systems.add(id);
    return route.fulfill({ json: { reportedAtMs: NOW, system: { agent: "0.4.0", hostname: "node", os: "Debian 13", kernel: "6.12.0", arch: "x86_64", cpu: { model: "EPYC", threads: 16 } } } });
  });
  await page.route("**/api/v1/hosts/*/history*", async route => {
    const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1];
    if (id === undefined) throw new Error("missing host ID");
    histories.add(id);
    const index = hosts.findIndex(host => host.hostId === id);
    const bundle = fleetBundle(id, "1h", index * 2);
    if (index === 23) bundle.histories.summary.points = [];
    else for (const point of bundle.histories.summary.points) point.cpu.system = 0;
    await fulfillHistory(route, bundle);
  });
  await page.goto("/#/");
  const table = page.getByRole("table", { name: "Fleet hosts" });
  await expect(table.locator("tbody tr")).toHaveCount(10);
  expect(systems.size).toBe(10);
  await table.getByRole("columnheader", { name: "CPU" }).getByRole("button", { name: "CPU" }).click();
  await expect.poll(() => histories.size).toBe(24);
  await expect(table).toHaveAttribute("aria-busy", "false");
  expect(systems.size).toBe(10);
  await expect(table.locator("tbody tr").first()).toContainText("node-01");
  await expect(table.locator("tbody tr").first()).toContainText("0%");
  await page.getByRole("button", { name: "Next page" }).click();
  await expect(table.locator("tbody tr").first()).toContainText("node-11");
  await expect.poll(() => systems.size).toBe(20);
  await page.getByRole("button", { name: "Next page" }).click();
  await expect(table.locator("tbody tr").last()).toContainText("node-24");
  await expect.poll(() => systems.size).toBe(24);
  await table.getByRole("columnheader", { name: "CPU" }).getByRole("button", { name: "CPU" }).click();
  await expect(table.locator("tbody tr").last()).toContainText("node-24");
  await page.getByRole("button", { name: "Previous page" }).click();
  await page.getByRole("button", { name: "Previous page" }).click();
  await expect(table.locator("tbody tr").first()).toContainText("node-23");
});

test("a new settled window does not reuse an older monthly bill @mobile", async ({ page }) => {
  await installBaseRoutes(page);
  const gate = createGate();
  let waiting = false;
  let fail = true;
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({ json: [{ id: "alpha", name: "alpha", worker: "alpha", workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false } }] }));
  await page.route("**/api/v1/projects/alpha/deployments", route => route.fulfill({ json: { projectId: "alpha", worker: "alpha", enabled: true, sync: null, deployments: [], versions: [] } }));
  await page.route("**/api/v1/projects/alpha/history*", async route => {
    const url = new URL(route.request().url());
    const from = url.searchParams.get("from");
    const to = url.searchParams.get("to");
    if (from !== null && to !== null && Number(from) === Date.UTC(2026, 10, 1) && Number(to) < NOW - 3_600_000) {
      waiting = true;
      await gate.wait;
      if (route.request().failure() !== null) return;
      if (fail) return route.fulfill({ status: 503, body: "unavailable" });
    }
    const bundle = projectBundle("alpha", 1_000);
    if (url.searchParams.get("range") === "6h") {
      bundle.histories.worker.fromMs -= 7_200_000;
      bundle.histories.worker.toMs -= 7_200_000;
    }
    await fulfillHistory(route, bundle);
  });
  await page.goto("/#/project/alpha?range=1h");
  await expect(page.locator(".ledger-month")).toBeVisible();
  try {
    await page.getByRole("button", { name: "6h", exact: true }).click();
    await expect.poll(() => waiting).toBe(true);
    await expect(page.getByRole("region", { name: "Cost ledger" })).toBeVisible();
    await expect(page.locator(".ledger-month")).toHaveCount(0);
    await expect(page.getByRole("status").filter({ hasText: "Loading monthly bill" })).toBeVisible();
  } finally {
    gate.release();
  }
  await expect(page.getByRole("alert").filter({ hasText: "This month's spend could not be read" })).toBeVisible();
  await expect(page.locator(".ledger-month")).toHaveCount(0);
  fail = false;
  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect(page.getByRole("alert").filter({ hasText: "This month's spend could not be read" })).toHaveCount(0);
  await expect(page.locator(".ledger-month")).toBeVisible();
});

test("a project change does not reuse another project's monthly bill", async ({ page }) => {
  await installBaseRoutes(page);
  const gate = createGate();
  let waiting = false;
  const collector = { lastRunAtMs: NOW - 60_000, lastSuccessAtMs: NOW - 60_000, lastError: null, stale: false };
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "cloudflare", analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route("**/api/v1/projects", route => route.fulfill({ json: ["alpha", "bravo"].map(id => ({ id, name: id, worker: id, workerBilling: "requests-and-cpu", buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector })) }));
  await page.route("**/api/v1/projects/*/deployments", route => {
    const id = /\/projects\/([^/]+)\/deployments/u.exec(route.request().url())?.[1];
    if (id === undefined) throw new Error("missing project ID");
    return route.fulfill({ json: { projectId: id, worker: id, enabled: true, sync: null, deployments: [], versions: [] } });
  });
  await page.route("**/api/v1/projects/*/history*", async route => {
    const url = new URL(route.request().url());
    const id = /\/projects\/([^/]+)\/history/u.exec(url.pathname)?.[1];
    if (id === undefined) throw new Error("missing project ID");
    if (id === "bravo" && Number(url.searchParams.get("from")) === Date.UTC(2026, 10, 1)) {
      waiting = true;
      await gate.wait;
      if (route.request().failure() !== null) return;
    }
    await fulfillHistory(route, projectBundle(id, id === "alpha" ? 1_000 : 5_000));
  });
  await page.goto("/#/project/alpha?range=1h");
  await expect(page.locator(".ledger-month")).toBeVisible();
  try {
    await page.evaluate(() => { window.location.hash = "#/project/bravo?range=1h"; });
    await expect(page.getByRole("heading", { name: "bravo", level: 1 })).toBeVisible();
    await expect.poll(() => waiting).toBe(true);
    await expect(page.getByRole("region", { name: "Cost ledger" })).toBeVisible();
    await expect(page.locator(".ledger-month")).toHaveCount(0);
    await expect(page.getByRole("status").filter({ hasText: "Loading monthly bill" })).toBeVisible();
  } finally {
    gate.release();
  }
  await expect(page.locator(".ledger-month")).toBeVisible();
});

for (const view of ["fleet", "host"] as const) {
  test(`@mobile list refresh retains ${view} content while history finishes later`, async ({ page }) => {
    await installBaseRoutes(page);
    let fail = false;
    const gate = createGate();
    let arrivals = 0;
    await page.route('**/api/v1/hosts', async route => {
      await route.fulfill(fail ? { status: 503, body: 'unavailable' } : { json: { hosts: THREE_HOSTS } });
      if (fail) arrivals += 1;
    });
    await page.route('**/api/v1/hosts/*/history*', async route => {
      if (fail) await gate.wait;
      const id = /\/hosts\/([^/]+)\/history/u.exec(route.request().url())?.[1] ?? HOST_A;
      await fulfillHistory(route, view === 'fleet' ? fleetBundle(id, '1h', 25) : hostBundle(id, '1h', 25));
      if (fail) arrivals += 1;
    });
    await page.goto(view === 'fleet' ? '/#/' : `/#/host/${HOST_A}`);
    const table = view === 'fleet' ? page.getByRole('table', { name: 'Fleet hosts' }) : page.getByRole('region', { name: 'Charts' });
    await expect(table).toBeVisible();
    const original = await (view === 'fleet' ? table.locator('tbody tr').first() : table).elementHandle();
    fail = true;
    try {
      await page.getByRole('button', { name: 'Refresh', exact: true }).click();
      await expect.poll(() => arrivals).toBeGreaterThan(0);
      gate.release();
      await expect(page.locator('.notice-warn')).toHaveCount(1);
      await expect(table).toBeVisible();
      if (view === "fleet") expect(await original!.evaluate(node => node.isConnected)).toBe(true);
      fail = false;
      await page.getByRole('button', { name: 'Refresh', exact: true }).click();
      await expect(page.locator('.notice-warn')).toHaveCount(0);
      if (view === "fleet") expect(await original!.evaluate(node => node.isConnected)).toBe(true);
    } finally { gate.release(); }
  });
}

test('@mobile project list keeps expanded trends through manual and automatic refresh and failed revalidation', async ({ page }) => {
  await page.clock.install({ time: NOW });
  await installBaseRoutes(page);
  let failed = false;
  let requests = 0;
  await page.route('**/api/v1/capabilities', route => route.fulfill({ json: { projectSource: 'cloudflare', analyticsCollection: true, cloudflareDeployments: true, tailEvents: true, applicationEvents: true } }));
  await page.route('**/api/v1/projects', route => {
    requests += 1;
    return route.fulfill(failed ? { status: 503, body: 'unavailable' } : { json: [{ id: 'alpha', name: 'alpha', worker: 'alpha', workerBilling: 'requests-and-cpu', buckets: [], durableObjectNamespaces: [], d1Databases: [], probes: [], collector: { lastRunAtMs: NOW + requests, lastSuccessAtMs: NOW, lastError: null, stale: false } }] });
  });
  await page.route('**/api/v1/projects/alpha/history*', route => fulfillHistory(route, projectBundle('alpha', 500)));
  await page.goto('/#/projects');
  await page.getByRole('button', { name: 'Show alpha trends' }).click();
  const expanded = page.getByRole('button', { name: 'Hide alpha trends' });
  await expect(expanded).toBeVisible();
  const original = await expanded.elementHandle();
  await page.getByRole('button', { name: 'Refresh', exact: true }).click();
  await expect.poll(() => requests).toBe(2);
  await expect(expanded).toBeVisible();
  expect(await original!.evaluate(node => node.isConnected)).toBe(true);
  await page.clock.runFor(300_000);
  await expect.poll(() => requests).toBeGreaterThan(2);
  await expect(expanded).toBeVisible();
  failed = true;
  await page.getByRole('button', { name: 'Refresh', exact: true }).click();
  await expect(page.locator('.notice-warn')).toHaveCount(1);
  await expect(expanded).toBeVisible();
  failed = false;
  await page.getByRole('button', { name: 'Refresh', exact: true }).click();
  await expect(page.locator('.notice-warn')).toHaveCount(0);
  expect(await original!.evaluate(node => node.isConnected)).toBe(true);
});

test('@mobile Linux CPU package and battery power have separate series', async ({ page }) => {
  await installBaseRoutes(page);
  await page.route('**/api/v1/hosts/*/history*', async route => {
    const bundle = hostBundle(HOST_A, '1h', 25);
    bundle.histories.summary.points = bundle.histories.summary.points.map((point, index) => ({ ...point, ...(index === 3 ? {} : { power: { cpuWatts: 10 + index, batteryWatts: 12 } }) }));
    await fulfillHistory(route, bundle);
  });
  await page.goto(`/#/host/${HOST_A}`);
  const power = page.locator('#power');
  await expect(power).toBeVisible();
  await expect(power).toContainText('CPU package');
  await expect(power).toContainText('battery discharge');
  await expect(power.getByRole('img', { name: /^Power;/u })).toBeVisible();
});
