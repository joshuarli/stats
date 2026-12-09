const vitePlugin = "@cloudflare/vite-plugin";
const upstreamRegistry = "https://registry.npmjs.org/";
const exactVersion = /^\d+\.\d+\.\d+(?:-[\w.]+)?$/u;

export interface PackageMetadata {
  readonly version: string;
  readonly dependencies?: Readonly<Record<string, string>>;
}

type View = (name: string, selector: string, registry: string) => PackageMetadata;

export function resolveViteBeta(configuredRegistry: string, view: View) {
  function resolve(registry: string) {
    const metadata = view(vitePlugin, "beta", registry);
    if (!exactVersion.test(metadata.version)) throw new Error(`Expected an exact version from ${registry}`);
    return { metadata, registry };
  }

  try {
    return resolve(configuredRegistry);
  } catch (configuredError) {
    try {
      return resolve(upstreamRegistry);
    } catch (upstreamError) {
      throw new Error(`Cannot resolve ${vitePlugin}@beta from ${configuredRegistry} or ${upstreamRegistry}`, {
        cause: new AggregateError([configuredError, upstreamError])
      });
    }
  }
}
