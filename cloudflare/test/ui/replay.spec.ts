import { existsSync, readdirSync, readFileSync } from "node:fs";
import { expect, test, type Page, type Route, type TestInfo } from "./fixtures";
import { fulfillHistory } from "./history-route";

const captureDirectory = new URL("./captures", import.meta.url).pathname;
const captureFile = (name: string, file: string): string => `${captureDirectory}/${name}/${file}`;

interface HostCapture {
  readonly name: string;
  readonly hostId: string;
  readonly capturedAtMs: number;
  readonly system: boolean;
}

interface CaptureMeta {
  readonly hostId?: unknown;
  readonly capturedAtMs?: unknown;
  readonly system?: unknown;
}

function readCapture(name: string, file: string): unknown {
  return JSON.parse(readFileSync(captureFile(name, file), "utf8"));
}

function captureMeta(name: string): CaptureMeta {
  return readCapture(name, "capture.json") as CaptureMeta;
}

function hostCaptures(): HostCapture[] {
  return readdirSync(captureDirectory, { withFileTypes: true })
    .filter(entry => entry.isDirectory() && existsSync(captureFile(entry.name, "capture.json")))
    .flatMap(entry => {
      const meta = captureMeta(entry.name);
      return typeof meta.hostId === "string"
        ? [{ name: entry.name, hostId: meta.hostId, capturedAtMs: Number(meta.capturedAtMs), system: meta.system === true }]
        : [];
    });
}

function capturedKind(name: string, range: string, kind: string): unknown {
  return readCapture(name, `${kind}-${range}.json`);
}

function fulfillCapture(route: Route, name: string, file: string, history: boolean) {
  return history ? fulfillHistory(route, JSON.parse(readFileSync(captureFile(name, file), "utf8"))) : route.fulfill({ path: captureFile(name, file), contentType: "application/json" });
}

async function freeze(page: Page, capturedAtMs: number): Promise<void> {
  await page.clock.setFixedTime(capturedAtMs);
  await page.addInitScript(() => {
    document.addEventListener("DOMContentLoaded", () => {
      const style = document.createElement("style");
      style.textContent = "*, *::before, *::after { animation: none !important; transition: none !important; caret-color: transparent !important; } .topbar { position: static !important; } .charts > .widget[id] { scroll-margin-top: 0 !important; }";
      document.head.appendChild(style);
    });
  });
}

function pause(ms: number): Promise<void> {
  return new Promise(resolve => setTimeout(resolve, ms));
}

interface Latency { readonly baseMs: number; readonly jitterMs: number }

const NO_LATENCY: Latency = { baseMs: 0, jitterMs: 0 };

function latencyFor(url: string, latency: Latency): number {
  let hash = 2166136261;
  for (let index = 0; index < url.length; index += 1) hash = Math.imul(hash ^ url.charCodeAt(index), 16777619) >>> 0;
  return latency.baseMs + (latency.jitterMs === 0 ? 0 : hash % latency.jitterMs);
}

async function replay(page: Page, capture: HostCapture, latency: Latency = NO_LATENCY): Promise<void> {
  await freeze(page, capture.capturedAtMs);
  await page.route("**/api/v1/**", async route => {
    await pause(latencyFor(route.request().url(), latency));
    const url = new URL(route.request().url());
    if (url.pathname === "/api/v1/projects") return route.fulfill({ json: [] });
    const kind = url.searchParams.get("kind") ?? "summary";
    const kindsParam = url.searchParams.get("kinds");
    const kinds = kindsParam === null ? null : kindsParam.split(",");
    const range = url.searchParams.get("range");
    const fromMs = Number(url.searchParams.get("from"));
    const toMs = Number(url.searchParams.get("to"));
    const emptyHistory = (entry: string) => ({
      hostId: capture.hostId,
      kind: entry,
      fromMs,
      toMs,
      resolution: "raw",
      stepMs: 15_000,
      ...(entry === "summary" ? { points: [] } : { series: [] })
    });
    if (range === null && url.pathname.endsWith("/history")) {
      if (kinds !== null) return fulfillHistory(route, { hostId: capture.hostId, histories: Object.fromEntries(kinds.map(entry => [entry, emptyHistory(entry)])) });
      return fulfillHistory(route, emptyHistory(kind));
    }
    if (kinds !== null) {
      return fulfillHistory(route, { hostId: capture.hostId, histories: Object.fromEntries(kinds.map(entry => [entry, capturedKind(capture.name, range ?? "1h", entry)])) });
    }
    if (url.pathname.endsWith("/system") && !capture.system) return route.fulfill({ status: 404, json: { error: { code: "not_found", message: "no system details for host" } } });
    const file = url.pathname === "/api/v1/hosts" ? "hosts.json" : url.pathname.endsWith("/system") ? "system.json" : `${kind}-${range ?? "1h"}.json`;
    return fulfillCapture(route, capture.name, file, url.pathname.endsWith("/history"));
  });
}

for (const capture of hostCaptures()) {
  for (const range of ["1h", "24h", "7d"]) {
    test(`${capture.name} host page, ${range}`, { tag: "@mobile" }, async ({ page }) => {
      await replay(page, capture);
      await page.goto("/");
      await page.getByRole("main").getByRole("link", { name: capture.name }).click();
      await expect(page.getByRole("heading", { name: capture.name })).toBeVisible();
      await page.getByRole("button", { name: range, exact: true }).click();
      await expect(page.getByRole("button", { name: range, exact: true })).toHaveAttribute("aria-pressed", "true");
      await expect(page.getByRole("heading", { name: "Filesystems" })).toBeVisible();
      await page.waitForLoadState("networkidle");
      await page.mouse.move(0, 0);
      if (!capture.system) {
        await page.getByRole("button", { name: "About Host information" }).click();
        await expect(page.getByRole("dialog", { name: "Host information" })).toContainText("This host has not reported system details.");
        await page.getByRole("dialog").getByRole("button", { name: "Close" }).click();
        await page.mouse.move(0, 0);
      }
      const regions = [
        ["tiles", page.getByRole("region", { name: "Host summary" })] as const,
        ["charts", page.getByRole("region", { name: "Charts" })] as const
      ];
      for (const [file, region] of regions) {
        await expect(region).toHaveScreenshot(`${capture.name}-${range}-${file}.webp`);
      }
    });
  }
}

const LAYOUT_SHIFT_BUDGET = 0.01;
const LAYOUT_LATENCY: Latency = { baseMs: 300, jitterMs: 1500 };

interface LayoutShiftRecord { readonly value: number; readonly sources: string[] }

declare global {
  interface Window {
    layoutShift: { total: number; records: LayoutShiftRecord[] };
  }
}

const apiRequests = new WeakMap<Page, { inFlight: number }>();

async function trackLayoutShift(page: Page): Promise<void> {
  const requests = { inFlight: 0 };
  apiRequests.set(page, requests);
  const isApi = (url: string) => url.includes("/api/v1/");
  page.on("request", request => { if (isApi(request.url())) requests.inFlight += 1; });
  page.on("requestfinished", request => { if (isApi(request.url())) requests.inFlight -= 1; });
  page.on("requestfailed", request => { if (isApi(request.url())) requests.inFlight -= 1; });
  await page.addInitScript(() => {
    const layoutShift: { total: number; records: { value: number; sources: string[] }[] } = { total: 0, records: [] };
    Object.defineProperty(window, "layoutShift", { value: layoutShift });
    const describe = (node: Node | null): string => {
      if (node === null) return "(removed)";
      if (!(node instanceof Element)) return node.nodeName.toLowerCase();
      const classes = typeof node.className === "string" ? node.className.trim().split(/\s+/u).filter(Boolean).map(name => `.${name}`).join("") : "";
      return `${node.nodeName.toLowerCase()}${classes}`;
    };
    new PerformanceObserver(list => {
      for (const entry of list.getEntries() as (PerformanceEntry & { readonly value: number; readonly hadRecentInput: boolean; readonly sources: readonly { readonly node: Node | null; readonly previousRect: DOMRectReadOnly; readonly currentRect: DOMRectReadOnly }[] })[]) {
        if (entry.hadRecentInput) continue;
        layoutShift.total += entry.value;
        layoutShift.records.push({
          value: entry.value,
          sources: entry.sources.map(source => `${describe(source.node)} y ${Math.round(source.previousRect.y)}→${Math.round(source.currentRect.y)} h ${Math.round(source.previousRect.height)}→${Math.round(source.currentRect.height)}`)
        });
      }
    }).observe({ type: "layout-shift", buffered: true });
  });
}

async function settleApiRequests(page: Page): Promise<void> {
  const requests = apiRequests.get(page);
  if (requests === undefined) throw new Error("layout tracking was not installed");
  let quiet = 0;
  while (quiet < 3) {
    await page.waitForTimeout(200);
    quiet = requests.inFlight === 0 ? quiet + 1 : 0;
  }
}

async function expectStableLayout(page: Page, testInfo: TestInfo, name: string): Promise<void> {
  await expect(page.locator(".ui-skeleton")).toHaveCount(0);
  await settleApiRequests(page);
  const { total, records } = await page.evaluate(() => window.layoutShift);
  testInfo.annotations.push({ type: "layout-shift", description: `${name} ${testInfo.project.name} ${total.toFixed(4)}` });
  const culprits = records.map(record => `${record.value.toFixed(4)}: ${record.sources.join("; ")}`).join("\n");
  expect(total, `${name} cumulative layout shift\n${culprits}`).toBeLessThanOrEqual(LAYOUT_SHIFT_BUDGET);
}

test("the fleet page keeps its layout while its data arrives", { tag: "@mobile" }, async ({ page }, testInfo) => {
  const host = hostCaptures().find(entry => entry.name === "lisa");
  if (host === undefined) throw new Error("no lisa capture");
  await trackLayoutShift(page);
  await replay(page, host, LAYOUT_LATENCY);
  await page.goto("/");
  await expect(page.getByRole("table", { name: "Fleet hosts" }).getByRole("link", { name: host.name })).toBeVisible();
  await expectStableLayout(page, testInfo, "fleet");
});

test("a host page keeps its layout while its data arrives", { tag: "@mobile" }, async ({ page }, testInfo) => {
  const host = hostCaptures().find(entry => entry.name === "lisa");
  if (host === undefined) throw new Error("no lisa capture");
  await trackLayoutShift(page);
  await replay(page, host, LAYOUT_LATENCY);
  await page.goto(`/#/host/${host.hostId}`);
  await expect(page.getByRole("heading", { name: host.name, level: 1 })).toBeVisible();
  await expect(page.getByRole("region", { name: "Charts" })).toBeVisible();
  await expectStableLayout(page, testInfo, "host");
});




for (const capture of hostCaptures().filter(entry => ['lisa', 'm1-max', 'sentry', 'threadripper'].includes(entry.name))) {
  test(`${capture.name} host tables keep tokens readable and scroll within cards @mobile`, async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await replay(page, capture);
    await page.goto(`/#/host/${capture.hostId}`);
    const tables = page.locator('.charts.host table.data-table');
    await expect(tables.first()).toBeVisible();
    await expect(page.locator('.ui-skeleton')).toHaveCount(0);
    const bounds = await tables.evaluateAll(nodes => nodes.map(table => {
      const scroll = table.closest('.table-scroll')!;
      const box = scroll.getBoundingClientRect();
      return { left: box.left, right: box.right, viewport: window.innerWidth, scrollable: scroll.scrollWidth > scroll.clientWidth, whiteSpace: [...table.querySelectorAll('td')].every(cell => getComputedStyle(cell).whiteSpace === 'nowrap') };
    }));
    for (const bound of bounds) {
      expect(bound.left).toBeGreaterThanOrEqual(0);
      expect(bound.right).toBeLessThanOrEqual(bound.viewport);
      expect(bound.whiteSpace).toBe(true);
    }
    expect(bounds.some(bound => bound.scrollable)).toBe(true);
    const labels = await page.locator('.tile-label .health').evaluateAll(nodes => nodes.map(node => ({ right: node.getBoundingClientRect().right, container: node.closest('.strip-cell')!.getBoundingClientRect().right })));
    for (const label of labels) expect(label.right).toBeLessThanOrEqual(label.container);
  });
}
