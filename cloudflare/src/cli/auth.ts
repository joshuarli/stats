export const DEFAULT_ORIGIN = "https://stats.17166969.xyz";

function isLoopback(hostname: string): boolean {
  return hostname === "127.0.0.1" || hostname === "localhost" || hostname === "[::1]";
}

function isTailnetHost(hostname: string): boolean {
  return hostname.endsWith(".ts.net") || !hostname.includes(".") && !hostname.includes(":") && !isLoopback(hostname);
}

export function resolveOrigin(flag: string | undefined, env: NodeJS.ProcessEnv): string {
  const raw = flag ?? env["STATS_URL"] ?? DEFAULT_ORIGIN;
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    throw new TypeError(`origin is not a URL: ${raw}`);
  }
  if (url.protocol !== "https:" && !(url.protocol === "http:" && (isLoopback(url.hostname) || isTailnetHost(url.hostname)))) throw new TypeError("origin must be https, or http on loopback or the tailnet");
  if (url.username !== "" || url.password !== "" || url.pathname !== "/" || url.search !== "" || url.hash !== "") throw new TypeError("origin must be a bare scheme, host, and port");
  return url.origin;
}
