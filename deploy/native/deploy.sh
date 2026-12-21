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
  guest() { sh deploy/native/guest-ssh.sh "$1"; }
  # One field of the last `iac status --json` document.
  field() { jaq "$@" <<EOF
$status_json
EOF
  }
  read_status() { status_json=$("$iac" status stats:production --json) || return 1; }

  read_status || { echo 'rollback: iac status failed; nothing was changed.' >&2; exit 1; }
  requested=${2:-}
  [ -n "$requested" ] || requested=$(field -r '.rollback_to // empty')
  # iac names a release by its 12 lowercase hex commit characters; the health body spells it stats-node-<release>.
  target=${requested#stats-node-}
  [ -n "$target" ] || { echo 'rollback: iac reports no verified previous release; nothing was changed.' >&2; exit 1; }
  case "$target" in
    *[!0-9a-f]*|-*) echo "rollback: invalid release $requested: expected 12 lowercase hex characters" >&2; exit 2 ;;
  esac
  [ "${#target}" -eq 12 ] || { echo "rollback: invalid release $requested: expected 12 lowercase hex characters" >&2; exit 2; }

  live=$(field -r '.release // empty')
  [ "${live#stats-node-}" != "$target" ] || { echo "rollback: $target is already the live release; nothing was changed." >&2; exit 1; }
  field -e --arg release "$target" "any(.recorded_releases[]?; . == \$release)" >/dev/null || { echo "rollback: iac has no verified record of release $target; nothing was changed." >&2; exit 1; }
  [ "$(field -r '.in_progress == null')" = true ] || { echo 'rollback: iac reports an interrupted run; settle it with iac settle stats:production before rolling back. Nothing was changed.' >&2; exit 1; }

  # An unknown commit counts as older: dropping the digests is harmless for a release that has them, because it rebuilds them at its first open.
  keeps_digests=
  if commit=$(git rev-parse --verify --quiet "$target^{commit}") && git merge-base --is-ancestor "$digests_commit" "$commit"; then
    keeps_digests=1
  fi

  stopped=
  # Starts the receiver again after a step failed once it was stopped. Starting a running service is a no-op, so the only thing that prevents it is an interrupted iac run, which only iac settle may resolve.
  # `$2` is "iac" when iac rollback ran and may have left one: iac status then waits on the readiness probe, so say so first. The earlier status read showed none, and the drop never involves iac.
  restart() {
    if [ "${2:-}" = iac ]; then
      echo 'rollback: checking iac status (up to ~5 min); do not interrupt, the receiver is stopped until this finishes.' >&2
      if ! read_status || [ "$(field -r '.in_progress == null')" != true ]; then
        echo "rollback: ERROR: $1. iac status is unreadable or reports an interrupted run, so the receiver was not restarted: run iac settle stats:production, then rerun this command or start it with: sh deploy/native/guest-ssh.sh 'rc-service stats-node.main start'" >&2
        return
      fi
    fi
    if guest 'rc-service stats-node.main start'; then
      echo "rollback: ERROR: $1. stats-node.main was started again; rerun this command once the cause is fixed." >&2
    else
      echo "rollback: ERROR: $1, and starting stats-node.main failed: run sh deploy/native/guest-ssh.sh 'rc-service stats-node.main start'" >&2
    fi
  }

  if [ -n "$keeps_digests" ]; then
    echo "rollback: $target keeps frame digests; the stores are not changed"
  else
    echo "rollback: $target predates frame digests; stopping stats-node.main and dropping them from every observation store"
    guest 'rc-service stats-node.main stop' || { echo 'rollback: ERROR: stats-node.main did not stop; nothing was dropped and iac rollback did not run.' >&2; exit 1; }
    stopped=1
    if ! guest "doas -u stats-node env STATS_DATA_DIR=$guest_data_dir node --input-type=module -" < deploy/native/drop-frame-digests.mjs; then
      restart 'the digests were not dropped, so iac rollback did not run'
      exit 1
    fi
  fi
  rollback_status=0
  "$iac" rollback stats:production "$target" --yes || rollback_status=$?
  if [ "$rollback_status" -ne 0 ]; then
    if [ -n "$stopped" ]; then restart "iac rollback exited $rollback_status" iac; else echo "rollback: ERROR: iac rollback exited $rollback_status; the stores were not changed." >&2; fi
    exit "$rollback_status"
  fi
  exit 0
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
