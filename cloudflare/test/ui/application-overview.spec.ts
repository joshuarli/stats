import type { Page } from "@playwright/test";
import { expect, test } from "./fixtures";

const now = Date.UTC(2026, 10, 5, 12);
const MINUTE = 60_000;

interface Fixture { readonly id: string; readonly minutesAgo: number; readonly operation: string; readonly status: number; readonly ms: number }

const EVENTS: readonly Fixture[] = [
  ...Array.from({ length: 18 }, (_, index) => ({ id: `read-${index}`, minutesAgo: 50 - index * 2, operation: "http.get.notes", status: 200, ms: 10 + index })),
  { id: "missing-note", minutesAgo: 12, operation: "http.get.notes", status: 404, ms: 8 },
  { id: "slow-write", minutesAgo: 8, operation: "http.post.notes", status: 201, ms: 4200 },
  { id: "broken-write", minutesAgo: 5, operation: "http.post.notes", status: 503, ms: 30 }
];

async function openOverview(page: Page, options: { readonly events?: readonly Fixture[]; readonly openIssues?: number; readonly failEvents?: () => boolean; readonly held?: number } = {}): Promise<string[]> {
  const events = options.events ?? EVENTS;
  const reads: string[] = [];
  await page.clock.install({ time: now });
  await page.route("**/api/v1/hosts", route => route.fulfill({ json: { hosts: [] } }));
  await page.route("**/api/v1/services", route => route.fulfill({ json: { services: [{ name: "stats", hostIds: [], healthUrl: null, unit: null, createdAtMs: now }] } }));
  await page.route("**/api/v1/capabilities", route => route.fulfill({ json: { projectSource: "services", analyticsCollection: false, cloudflareDeployments: false, tailEvents: false, applicationEvents: true } }));
  await page.route(/\/api\/observe\/stats\/issues/u, route => route.fulfill({ json: { items: [], next: null } }));
  await page.route(/\/api\/observe\/stats\/external(?:\/telemetry\/summary)?\?/u, route => {
    const url = new URL(route.request().url()), fromMs = Number(url.searchParams.get("from")), toMs = Number(url.searchParams.get("to"));
    const inside = events.map(event => ({ ...event, atMs: now - event.minutesAgo * MINUTE })).filter(event => event.atMs >= fromMs && event.atMs < toMs);
    if (url.pathname.endsWith("/external")) {
      reads.push(url.search);
      if (options.failEvents?.() === true) return route.fulfill({ status: 503, json: { error: { code: "unavailable", message: "events unavailable" } } });
      return route.fulfill({ json: { events: inside.map(event => ({ eventId: event.id, service: "stats", receivedAtMs: event.atMs, provenance: "application", event: { schemaVersion: 1, eventId: event.id, service: "stats", release: "1.0.0", atMs: event.atMs, operation: event.operation, outcome: event.status >= 500 ? "error" : "ok", durationMs: event.ms, work: { http_status: event.status } } })) } });
    }
    const totals = (group: typeof inside) => {
      const ms = group.reduce((sum, event) => sum + event.ms, 0), most = Math.max(...group.map(event => event.ms)), within = (low: number) => group.filter(event => event.status >= low && event.status < low + 100).length;
      return { events: group.length, failed: within(500), cancelled: 0, requests: group.length, requestDurationMsSum: ms, requestDurationMsMax: most, status2xx: within(200), status3xx: 0, status4xx: within(400), status5xx: within(500), durationMsSum: ms, durationMsMax: most, firstAtMs: Math.min(...group.map(event => event.atMs)), lastAtMs: Math.max(...group.map(event => event.atMs)) };
    };
    const buckets = [...new Set(inside.map(event => fromMs + Math.floor((event.atMs - fromMs) / MINUTE) * MINUTE))].map(atMs => ({ ...totals(inside.filter(event => event.atMs >= atMs && event.atMs < atMs + MINUTE)), atMs }));
    const all = inside.length === 0 ? null : { ...totals(inside), ...(options.held === undefined ? {} : { events: options.held, requests: options.held, status2xx: options.held - 2 }) };
    return route.fulfill({ json: { provenance: "application", fromMs, toMs, stepMs: MINUTE, totals: all, openIssues: options.openIssues ?? 0, buckets, operations: [], moreOperations: false } });
  });
  await page.goto("/#/service/stats");
  return reads;
}

test("@mobile the overview leads with failures and opens on the newest one", async ({ page }) => {
  await openOverview(page, { openIssues: 2 });
  const summary = page.getByRole("region", { name: "Service summary" });
  await expect(summary.getByRole("button", { name: /Failing/u })).toContainText("1 of 21");
  await expect(summary).toContainText("Requests");
  const inspector = page.locator(".event-inspect");
  await expect(inspector).toContainText("503");
  await expect(inspector).toContainText("POST notes");
  await expect(inspector).toContainText("21 of 21");
  await page.getByRole("button", { name: "Earlier event" }).click();
  await expect(inspector).toContainText("201");
  await summary.getByRole("button", { name: /Typical time/u }).click();
  await expect(inspector).toContainText("4.2 s");
  await summary.getByRole("button", { name: /Open issues/u }).click();
  await expect(page).toHaveURL(/section=errors/u);
});

test("@mobile results, operations and failures narrow the events and each other", async ({ page }) => {
  await openOverview(page);
  const chips = page.getByRole("group", { name: "Filter events" });
  const table = page.getByRole("table", { name: "Results by operation" });
  const inspector = page.locator(".event-inspect");
  await expect(chips.getByRole("button", { name: /^200/u })).toContainText("18");
  await chips.getByRole("button", { name: /^404/u }).click();
  await expect(inspector).toContainText("1 of 1");
  await expect(chips.getByRole("button", { name: /^200/u })).toContainText("18");
  await chips.getByRole("button", { name: /^404/u }).click();

  await table.getByRole("button", { name: "POST notes" }).click();
  await expect(chips.getByRole("button", { name: /^200/u })).toHaveCount(0);
  await expect(inspector).toContainText("2 of 2");
  await expect(table.getByRole("row", { name: /GET notes/u })).toBeVisible();
  await chips.getByRole("button", { name: /POST notes ×/u }).click();
  await expect(inspector).toContainText("of 21");

  const failing = page.getByRole("region", { name: "Service summary" }).getByRole("button", { name: /Failing/u });
  await failing.click();
  await expect(failing).toHaveAttribute("aria-pressed", "true");
  await expect(inspector).toContainText("1 of 1");
  await page.getByRole("region", { name: "Service summary" }).getByRole("button", { name: /Requests/u }).click();
  await expect(failing).toHaveAttribute("aria-pressed", "false");
  await expect(inspector).toContainText("of 21");
});

test("the plot is stepped with the arrow keys, and a dragged span narrows the events and zooms the page", async ({ page }) => {
  const reads = await openOverview(page);
  const inspector = page.locator(".event-inspect");
  await expect(inspector).toContainText("21 of 21");
  const plot = page.getByRole("slider", { name: /Events by time and duration/u });
  await plot.focus();
  await page.keyboard.press("ArrowLeft");
  await expect(plot).toHaveAttribute("aria-valuenow", "20");
  await expect(inspector).toContainText("20 of 21");
  const box = await plot.boundingBox();
  if (box === null) throw new Error("event plot has no box");
  await page.mouse.move(box.x + box.width * 0.7, box.y + box.height * 0.6);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width * 0.99, box.y + box.height * 0.6, { steps: 5 });
  await page.mouse.up();
  await page.mouse.move(0, 0);
  await expect(inspector).toContainText(/of [3-6](?!\d)/u);
  const before = reads.length;
  await page.getByRole("button", { name: "Zoom page here" }).click();
  await expect(page.getByRole("button", { name: /Back to live/u })).toBeVisible();
  await expect.poll(() => reads.length).toBeGreaterThan(before);
});

test("@mobile a quiet window shows no invented zeroes", async ({ page }) => {
  const reads = await openOverview(page, { events: [] });
  await expect(page.getByText("No application events in this window")).toBeVisible();
  const summary = page.getByRole("region", { name: "Service summary" });
  await expect(summary.locator(".strip-cell", { hasText: "Failing" }).locator(".tile-value")).toHaveText("—");
  await expect(summary.locator(".strip-cell", { hasText: "Typical time" }).locator(".tile-value")).toHaveText("—");
  await expect(page.locator(".event-plot")).toHaveCount(0);
  expect(reads).toHaveLength(0);
});

test("a failed event read keeps the summary, says so, and recovers on refresh", async ({ page }) => {
  let fail = true;
  await openOverview(page, { failEvents: () => fail });
  await expect(page.getByText(/^Events could not be loaded/u)).toBeVisible();
  await expect(page.getByRole("region", { name: "Service summary" })).toContainText("1 of 21");
  fail = false;
  await page.getByRole("button", { name: "Refresh", exact: true }).click();
  await expect(page.locator(".event-inspect")).toContainText("21 of 21");
  await expect(page.getByText(/^Events could not be loaded/u)).toHaveCount(0);
});

test("a window with more events than were read says which part is shown", async ({ page }) => {
  await openOverview(page, { held: 90_000 });
  await expect(page.getByText("21 of the newest 21 events; 90,000 in this window")).toBeVisible();
});
