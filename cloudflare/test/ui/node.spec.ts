import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { expect, test } from "./fixtures";
import { encodeFrame, type SourceBatch } from "../../src/ingest/encode.ts";
import { INGEST_MEDIA_TYPE, INGEST_PATH } from "../../src/ingest/http.ts";

const NODE_LOGIN = "playwright@example.com";

const SOURCE = JSON.parse(readFileSync(join(import.meta.dirname, "../../../fixtures/v2/sources/linux-normal.json"), "utf8")) as SourceBatch;

function freshBatch(hostId: string): Uint8Array<ArrayBuffer> {
  const lastAtMs = Math.max(...SOURCE.samples.map(sample => Number(sample["atMs"])));
  const shift = Date.now() - 1000 - lastAtMs;
  return encodeFrame({ ...SOURCE, hostId, samples: SOURCE.samples.map(sample => ({ ...sample, atMs: String(Number(sample["atMs"]) + shift) })) });
}

test.use({ extraHTTPHeaders: { "Tailscale-User-Login": NODE_LOGIN } });

test("the Node target renders a host the real server stored, with projects absent rather than zero", async ({ page, request, baseURL }) => {
  const name = `node-${Date.now().toString(36)}`;
  const created = await request.post("/api/v1/admin/hosts", { data: { name } });
  expect(created.status()).toBe(201);
  const host = await created.json() as { hostId: string; token: string };
  const ingested = await fetch(`${baseURL}${INGEST_PATH}`, { method: "POST", headers: { Authorization: `Bearer ${host.token}`, "Content-Type": INGEST_MEDIA_TYPE }, body: freshBatch(host.hostId) });
  expect(ingested.status).toBe(200);

  await page.goto("/");
  const fleetTable = page.getByRole("table", { name: "Fleet hosts" });
  const row = fleetTable.getByRole("row", { name: new RegExp(name, "u") });
  await expect(row.getByRole("link", { name })).toBeVisible();
  await expect(row.locator(".status-dot")).toHaveAttribute("title", "online");
  await expect(row).toContainText("used of");

  await row.getByRole("link", { name }).click();
  await expect(page.getByRole("heading", { name })).toBeVisible();
  await expect(page.getByRole("alert")).toHaveCount(0);

  const retired = await request.post(`/api/v1/admin/hosts/${host.hostId}/retire`, { data: { reason: "worker destroyed" } });
  expect(retired.status()).toBe(200);
  await page.reload();
  await expect(page.getByRole("heading", { name })).toBeVisible();
  await expect(page.getByText(/Retired .*: worker destroyed\./u)).toBeVisible();
  await expect(page.getByText("No samples were accepted in this range.")).toHaveCount(0);
  await expect(page.getByRole("alert")).toHaveCount(0);
  await page.goto("/");
  await expect(page.getByRole("link", { name })).toHaveCount(0);

  await page.goto("/#/projects");
  await expect(page).toHaveURL(/#\/services/u);
  await expect(page.getByText("No services are configured.")).toBeVisible();
  await expect(page.getByRole("table", { name: "Projects" })).toHaveCount(0);
  await expect(page.getByRole("navigation", { name: "Primary" }).getByRole("link", { name: "Projects" })).toHaveCount(0);
  await page.goto("/#/project/stuff");
  await expect(page).toHaveURL(/#\/service\/stuff/u);
  await expect(page.getByText("Service not found")).toBeVisible();
});

test("the Node target requires a Tailscale identity and accepts another authenticated user", async ({ browser, baseURL }) => {
  for (const headers of [{}, { "Stats-Tailnet-Identity": "user:forged@example.com" }]) {
    const context = await browser.newContext({ extraHTTPHeaders: headers });
    const response = await context.request.get(`${baseURL}/`);
    expect(response.status()).toBe(401);
    expect(await response.json()).toMatchObject({ error: { code: "unauthorized" } });
    await context.close();
  }
  const context = await browser.newContext({ extraHTTPHeaders: { "Tailscale-User-Login": "another@example.com" } });
  expect((await context.request.get(`${baseURL}/`)).status()).toBe(200);
  await context.close();
});

test("the Node target serves the built lazy Errors assets intact", async ({ request, assetsDirectory }) => {
  const directory = join(assetsDirectory, "assets");
  const files = readdirSync(directory).filter(file => /^ObserveSection-.*\.(?:js|css)$/u.test(file));
  expect(files.some(file => file.endsWith(".js"))).toBe(true);
  expect(files.some(file => file.endsWith(".css"))).toBe(true);
  for (const file of files) {
    const response = await request.get(`/assets/${file}`);
    expect(response.status()).toBe(200);
    expect(response.headers()["content-type"]).toContain(file.endsWith(".css") ? "text/css" : "javascript");
    expect(await response.body()).toEqual(readFileSync(join(directory, file)));
  }
});
