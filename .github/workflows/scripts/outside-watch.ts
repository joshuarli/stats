const LABEL = "outside-watch";
const MAX_BYTES = 64 * 1024 * 1024;

interface Issue { readonly number: number }
interface Repo { readonly owner: string; readonly repo: string }
export interface Octokit {
  readonly rest: {
    readonly issues: {
      listForRepo(params: Repo & { state: "open"; labels: string; per_page: number }): Promise<{ readonly data: readonly Issue[] }>;
      create(params: Repo & { title: string; body: string; labels: string[] }): Promise<{ readonly data: Issue }>;
      createComment(params: Repo & { issue_number: number; body: string }): Promise<unknown>;
      update(params: Repo & { issue_number: number; state: "closed" }): Promise<unknown>;
    };
  };
}
export interface Core { info(message: string): void; setFailed(message: string): void }
interface Target { readonly name: string; readonly url: string; readonly healthy: (body: string) => boolean }

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === "object" && value !== null && !Array.isArray(value);
const catalog = (name: string): Target => ({ name, url: `https://${name}.17166969.xyz/current/catalog.json`, healthy: body => isObject(JSON.parse(body)) });

export const TARGETS: readonly Target[] = [
  {
    name: "stats", url: "https://stats.17166969.xyz/health",
    healthy: body => {
      const value: unknown = JSON.parse(body);
      return isObject(value) && value["service"] === "stats" && (value["status"] === "ok" || value["status"] === "degraded");
    },
  },
  catalog("crates"), catalog("npm"), catalog("pypi"),
  { name: "oci", url: "https://oci.17166969.xyz/v2/", healthy: () => true },
];

async function failure(target: Target, get: typeof fetch): Promise<string | null> {
  try {
    const response = await get(target.url, { signal: AbortSignal.timeout(15_000) });
    if (!response.ok) { await response.body?.cancel(); return `HTTP ${response.status}`; }
    if (Number(response.headers.get("content-length") ?? 0) > MAX_BYTES) { await response.body?.cancel(); return "oversized body"; }
    return target.healthy(await response.text()) ? null : "unexpected body";
  } catch (cause) {
    return cause instanceof Error ? cause.name : "unreadable";
  }
}

/** Probe production and keep one open issue per outage. Only the run that opens the issue fails. */
export async function outsideWatch({ github, core, repo, runUrl, get = fetch, attempts = 3, pauseMs = 40_000 }: {
  readonly github: Octokit; readonly core: Core; readonly repo: Repo; readonly runUrl: string;
  readonly get?: typeof fetch; readonly attempts?: number; readonly pauseMs?: number;
}): Promise<void> {
  let failed = TARGETS.map(target => ({ target, reason: "" }));
  for (let attempt = 1; ; attempt += 1) {
    const results = await Promise.all(failed.map(async ({ target }) => ({ target, reason: await failure(target, get) })));
    failed = results.flatMap(({ target, reason }) => reason === null ? [] : [{ target, reason }]);
    if (failed.length === 0 || attempt >= attempts) break;
    await new Promise(resolve => setTimeout(resolve, pauseMs));
  }

  const open = (await github.rest.issues.listForRepo({ ...repo, state: "open", labels: LABEL, per_page: 1 })).data[0];
  if (failed.length === 0) {
    core.info("every production endpoint answered");
    if (open === undefined) return;
    await github.rest.issues.createComment({ ...repo, issue_number: open.number, body: "Every endpoint answers again." });
    await github.rest.issues.update({ ...repo, issue_number: open.number, state: "closed" });
    return;
  }

  const names = failed.map(({ target }) => target.name).join(", ");
  if (open !== undefined) {
    core.info(`issue ${open.number} already records an outage; not answering now: ${names}`);
    return;
  }
  const lines = failed.map(({ target, reason }) => `- ${target.name}: ${reason} (${target.url})`).join("\n");
  const created = await github.rest.issues.create({
    ...repo, labels: [LABEL], title: `Production does not answer: ${names}`,
    body: `@joshuarli these endpoints failed ${attempts} checks in a row from a GitHub runner:\n\n${lines}\n\nIf all of them fail, look at Threadripper or the Cloudflare tunnel first. This issue closes itself when every endpoint answers.\n\nRun: ${runUrl}`,
  });
  core.setFailed(`production does not answer: ${names}; opened issue ${created.data.number}`);
}
