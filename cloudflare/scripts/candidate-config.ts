const renames: readonly (readonly [RegExp, string])[] = [
  [/\bbindings\.analytics\(/gu, "bindings.analyticsSql("]
];

export function migrateCandidateConfig(source: string): string {
  return renames.reduce((text, [pattern, replacement]) => text.replace(pattern, replacement), source);
}
