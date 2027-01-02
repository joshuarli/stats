
export type ProbeFetch = (url: string, init: { readonly method: "GET"; readonly redirect: "manual"; readonly signal: AbortSignal }) => Promise<{
  readonly status: number;
  readonly body: { cancel(): Promise<void>; getReader?(options: { mode: "byob" }): ReadableStreamBYOBReader } | null;
}>;
