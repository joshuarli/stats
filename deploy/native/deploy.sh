#!/bin/sh
set -eu

if [ -n "${IAC_ROOT:-}" ]; then
  iac=$IAC_ROOT/bin/iac
else
  iac=$(command -v iac) || iac=
fi
[ -n "$iac" ] && [ -x "$iac" ] || { echo 'Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH.' >&2; exit 1; }

case "$#:$*" in
  1:--check) exec "$iac" status stats:production ;;
  0:) ;;
  *) echo 'usage: deploy/native/deploy.sh [--check]' >&2; exit 2 ;;
esac

root=$(git rev-parse --show-toplevel)
cd "$root"
status=$(git status --porcelain --untracked-files=no)
test -z "$status" || { echo 'Commit tracked changes before deploying a receiver release.' >&2; exit 1; }
source_commit=$(git rev-parse HEAD)

pnpm --dir cloudflare build
(cd cloudflare && node scripts/bundle-node.mjs)
mkdir -p "$root/.work/tmp"
stage=$(mktemp -d "$root/.work/tmp/native-release.XXXXXX")
cleanup() { rm -rf "$stage"; }
interrupt() { cleanup; trap - "$1"; kill -s "$1" "$$"; }
trap cleanup EXIT
trap 'interrupt HUP' HUP
trap 'interrupt INT' INT
trap 'interrupt TERM' TERM
trap 'interrupt QUIT' QUIT
tree=$stage/tree
mkdir -p "$tree/cloudflare/src/node" "$tree/cloudflare/.cloudflare/output/v0/workers/default"
cp .work/tmp/node-bundle/main.mjs "$tree/cloudflare/src/node/"
chmod 0755 "$tree/cloudflare/src/node/main.mjs"
cp -R cloudflare/.cloudflare/output/v0/workers/default/assets "$tree/cloudflare/.cloudflare/output/v0/workers/default/"
printf '%s\n' "$source_commit" > "$tree/REVISION"
chmod -R a+rX,go-w "$tree"

"$iac" package stats:production --tree "$tree" --out "$stage/artifact" --revision "$source_commit" --executable cloudflare/src/node/main.mjs
"$iac" deploy stats:production --artifact "$stage/artifact" --yes

# iac deploy returns only after the release is active and /health reports
# stats-node-<commit12>, the release id the Stats node reports in its health body.
sha12=$(printf '%.12s' "$source_commit")
release="stats-node-$sha12"
marker_id="production:threadripper:$(date -u +%FT%TZ)-$(printf '%.8s' "$source_commit")"
marker_message="iac deploy $sha12"
deploy_token_file=${STATS_DEPLOY_TOKEN_FILE:-${HOME:-}/.config/stats/services/stats.json}
marker_status=0
pnpm --dir cloudflare -s statsctl deploy mark \
  --service stats \
  --version "$release" \
  --message "$marker_message" \
  --marker-id "$marker_id" \
  --token-file "$deploy_token_file" || marker_status=$?
if [ "$marker_status" -ne 0 ]; then
  echo "deploy: ERROR: marker for release $release failed (exit $marker_status); the healthy activation was left in place and was not rolled back. Record it with: pnpm --dir cloudflare -s statsctl deploy mark --service stats --version $release --message '$marker_message' --marker-id $marker_id --token-file $deploy_token_file" >&2
  exit "$marker_status"
fi
