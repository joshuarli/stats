#!/bin/sh
# Probe production from outside Threadripper and keep one GitHub issue per outage.
# usage: outside-watch.sh   (needs GH_TOKEN and GH_REPO; run by outside-watch.yml)
# Exit 1 only when an outage starts, so a long outage sends one failed run.
set -eu

label=outside-watch
attempts=${WATCH_ATTEMPTS:-3}
pause=${WATCH_PAUSE_S:-40}

fetch() { curl -fsS --max-time 15 --max-filesize 67108864 "$1"; }

probe() {
  case $1 in
    stats) fetch https://stats.17166969.xyz/health | jq -e '.service == "stats" and (.status == "ok" or .status == "degraded")' ;;
    oci) fetch https://oci.17166969.xyz/v2/ ;;
    *) fetch "https://$1.17166969.xyz/current/catalog.json" | jq -e 'type == "object"' ;;
  esac >/dev/null 2>&1
}

failed='stats crates npm pypi oci'
attempt=1
while :; do
  still=
  for name in $failed; do
    probe "$name" || still="$still $name"
  done
  failed=${still# }
  [ -n "$failed" ] || break
  [ "$attempt" -lt "$attempts" ] || break
  attempt=$((attempt + 1))
  sleep "$pause"
done

open=$(gh issue list --state open --label "$label" --limit 1 --json number --jq '.[0].number // empty')

if [ -z "$failed" ]; then
  echo "all production endpoints answered"
  [ -z "$open" ] || gh issue close "$open" --comment "Every endpoint answers again."
  exit 0
fi

echo "not answering: $failed"
if [ -n "$open" ]; then
  echo "issue $open already records this outage"
  exit 0
fi
gh label create "$label" --force --description "Production outage seen from GitHub" --color B60205
gh issue create --label "$label" --title "Production does not answer: $failed" --body "@joshuarli these endpoints failed $attempts checks in a row from a GitHub runner: $failed.

If all of them fail, look at Threadripper or the Cloudflare tunnel first. This issue closes itself when every endpoint answers.

Run: ${WATCH_RUN_URL:-unknown}"
exit 1
