const renames: readonly (readonly [RegExp, string])[] = [
  [/\bbindings\.analytics\(/gu, "bindings.analyticsSql("],
  [/\boutput\/v0\b/gu, "output/v1"],
  [/\boutput", "v0"/gu, 'output", "v1"'],
  [/\bv0\/workers\/default\b/gu, "v1/workers/default"]
];

export function migrateCandidateSource(source: string): string {
  return renames.reduce((text, [pattern, replacement]) => text.replace(pattern, replacement), source);
}
