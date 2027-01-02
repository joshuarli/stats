#!/bin/sh
set -efu

id=${1:-}
case "$id" in
  ''|[!a-z]*|*[!a-z0-9-]*)
    echo "usage: scripts/capture-project.sh <project id> [range...]" >&2
    exit 2 ;;
esac
if [ "${#id}" -gt 32 ]; then
  echo "capture-project: invalid project id" >&2
  exit 2
fi
shift
ranges=${*:-1h}
for range in $ranges; do
  case "$range" in
    1h|6h|24h|7d|30d) ;;
    *) echo "capture-project: unsupported range $range" >&2; exit 2 ;;
  esac
done
here=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
base=${STATS_URL:-https://stats.17166969.xyz}
parent="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)/test/ui/captures"
out="$parent/$id"

get() {
  curl -fsS "$base$1"
}

compact_json() {
  jaq -sc 'if length == 1 then .[0] else error("expected one JSON value") end' "$@"
}

check_target() {
  if [ -L "$out" ] || { [ -e "$out" ] && [ ! -d "$out" ]; }; then
    echo "capture-project: target is not a plain directory: $out" >&2
    return 1
  fi
}

# Keep the old capture until every read and JSON write is complete. The
# transaction holds new/old rather than exposing a half-capture to preview.
check_target
projects=$(get /api/v1/projects)
projects=$(printf '%s' "$projects" | compact_json)
printf '%s' "$projects" | jaq -er --arg id "$id" '.[] | select(.id == $id) | .id' > /dev/null
mkdir -p "$parent"
transaction=$(mktemp -d "$parent/.capture-$id.XXXXXXXX")
stage="$transaction/new"
backup="$transaction/old"
published=0
caught=
cleanup() {
  status=$?
  trap - 0 HUP INT TERM
  retain=0
  if [ "$published" -eq 0 ] && [ -d "$backup" ]; then
    if [ -e "$out" ] || [ -L "$out" ] || ! mv "$backup" "$out"; then
      echo "capture-project: could not restore previous capture; retained at $backup" >&2
      retain=1
      status=1
    fi
  fi
  if [ "$retain" -eq 0 ]; then rm -rf "$transaction" || status=1; fi
  if [ -n "$caught" ]; then kill -s "$caught" "$$"; fi
  exit "$status"
}
trap cleanup 0
trap 'caught=HUP; exit 129' HUP
trap 'caught=INT; exit 130' INT
trap 'caught=TERM; exit 143' TERM
mkdir "$stage"

# POSIX sh reports only the last command in a pipeline. A failed API read
# must stop the capture even when jaq would accept zero input.
capture_json() {
  case "$2" in
    */*) echo "capture-project: invalid capture file name: $2" >&2; return 1 ;;
  esac
  node "$here/api.mjs" "$1" > "$transaction/response.json" || return $?
  compact_json "$transaction/response.json" > "$stage/$2"
}

printf '%s\n' "$projects" > "$stage/projects.json"
kinds='worker routes r2 probes collector'
namespaces=$(printf '%s' "$projects" | jaq -er --arg id "$id" '.[] | select(.id == $id) | .durableObjectNamespaces | length')
if [ "$namespaces" -gt 0 ]; then
  kinds="$kinds durable-objects"
fi
for range in $ranges; do
  for kind in $kinds; do
    capture_json "/projects/$id/history?range=$range&kind=$kind" "$kind-$range.json"
  done
done
if [ "$id" = stats ]; then
  capture_json "/projects/$id/deployments" deployments.json
  capture_json /api/observe/stats/health observe-health.json
  capture_json "/api/observe/stats/traces?limit=100" observe-traces.json
  traces=$(jaq -r '.items[].traceId // empty' "$stage/observe-traces.json")
  for trace in $traces; do
    capture_json "/api/observe/stats/traces/$trace" "observe-trace-$trace.json"
  done
  open=$(node "$here/api.mjs" "/api/observe/stats/issues?state=open&limit=100")
  resolved=$(node "$here/api.mjs" "/api/observe/stats/issues?state=resolved&limit=100")
  jaq -nc --argjson open "$open" --argjson resolved "$resolved" '{items: ($open.items + $resolved.items), next: null}' > "$stage/observe-issues.json"
  issues=$(jaq -r '.items[].fingerprint' "$stage/observe-issues.json")
  for issue in $issues; do
    capture_json "/api/observe/stats/issues/$issue/occurrences?limit=100" "observe-occurrences-$issue.json"
  done
fi
jaq -n --arg id "$id" --argjson capturedAtMs "$(($(date +%s) * 1000))" '{projectId: $id, capturedAtMs: $capturedAtMs}' > "$stage/capture.json"

# These ordinary renames are not a concurrent-reader or crash-atomic swap.
check_target
if [ -d "$out" ]; then mv "$out" "$backup"; fi
if [ -e "$out" ] || [ -L "$out" ]; then
  echo "capture-project: target appeared during publication: $out" >&2
  exit 1
fi
mv "$stage" "$out"
published=1
rm -rf "$transaction"
trap - 0 HUP INT TERM
echo "captured $id into $out"
