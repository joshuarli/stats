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
  0:|1:--rollback|2:--rollback\ *) ;;
  *) echo 'usage: deploy/native/deploy.sh [--check | --rollback [RELEASE]]' >&2; exit 2 ;;
esac

root=$(git rev-parse --show-toplevel)
cd "$root"

# The first commit whose receiver keeps observe_frame_digests (722d6e1). A release that does not contain it
# exports no such table, rejects an export that has one, and has no trigger to maintain it.
digests_commit=722d6e1b25f12d2dad63d82f063c55a1358efe68
guest_data_dir=${STATS_GUEST_DATA_DIR:-/var/lib/stats-node/main}

if [ "${1:-}" = --rollback ]; then
  release=${2:-}
  case "$release" in
    '')
      status_json=$("$iac" status stats:production --json)
      target=$(jaq -r '.rollback_to // empty' <<EOF
$status_json
EOF
      ) ;;
    *[!A-Za-z0-9._-]*) echo "rollback: invalid release $release" >&2; exit 2 ;;
    *) target=$release ;;
  esac
  [ -n "$target" ] || { echo 'rollback: iac reports no verified previous release.' >&2; exit 1; }
  # An unknown commit counts as older: dropping the digests is harmless for a release that has them, because it rebuilds them at its first open.
  keeps_digests=
  case "${target#stats-node-}" in
    *[!0-9a-f]*|'') ;;
    *)
      if commit=$(git rev-parse --verify --quiet "${target#stats-node-}^{commit}") && git merge-base --is-ancestor "$digests_commit" "$commit"; then
        keeps_digests=1
      fi ;;
  esac
  if [ -n "$keeps_digests" ]; then
    echo "rollback: $target keeps frame digests; the stores are not changed"
  else
    echo "rollback: $target predates frame digests; stopping stats-node.main and dropping them from every observation store"
    sh deploy/native/guest-ssh.sh 'rc-service stats-node.main stop'
    if ! sh deploy/native/guest-ssh.sh "doas -u stats-node env STATS_DATA_DIR=$guest_data_dir node --input-type=module -" < deploy/native/drop-frame-digests.mjs; then
      echo "rollback: ERROR: the digests were not dropped, so iac rollback did not run. stats-node.main may be stopped: rerun deploy/native/deploy.sh --rollback, or start it with: sh deploy/native/guest-ssh.sh 'rc-service stats-node.main start'" >&2
      exit 1
    fi
  fi
  if [ -n "$release" ]; then exec "$iac" rollback stats:production "$release" --yes; fi
  exec "$iac" rollback stats:production --yes
fi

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
