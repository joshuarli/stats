#!/bin/sh
# Deploy the native Node server to the stats-recovery-vm guest.
set -eu

usage() {
  echo "usage: deploy/native/deploy.sh [--check] [--guest-alias NAME]" >&2
  exit 2
}

mode=deploy
guest_alias=stats-standby
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) mode=check ;;
    --guest-alias) shift; [ "$#" -gt 0 ] || usage; guest_alias=$1 ;;
    *) usage ;;
  esac
  shift
done

root=$(git rev-parse --show-toplevel)
cd "$root"

lisa=${NATIVE_DEPLOY_HOST:-josh@lisa}
remote_lisa() {
  timeout 300 ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$lisa" "$@"
}

if [ "$mode" = check ]; then
  echo "native-deploy: checking guest $guest_alias through $lisa"
  sh deploy/native/guest-ssh.sh 'cat /etc/conf.d/stats-node.main; rc-service stats-node.main status; wget -q -O - http://127.0.0.1:8080/health'
  exit 0
fi

status=$(git status --porcelain --untracked-files=no)
test -z "$status" || { echo "native-deploy: commit tracked changes first, so the release name is its content" >&2; exit 1; }
commit=$(git rev-parse --short=12 HEAD)
source_commit=$(git rev-parse HEAD)
stage="$root/.work/tmp/native-release/$commit"

pnpm --dir cloudflare build
(cd cloudflare && node scripts/bundle-node.mjs)
rm -rf "$stage"
mkdir -p "$stage/cloudflare/src/node" "$stage/cloudflare/.cloudflare/output/v0/workers/default"
cp .work/tmp/node-bundle/main.mjs "$stage/cloudflare/src/node/"
cp -R cloudflare/.cloudflare/output/v0/workers/default/assets "$stage/cloudflare/.cloudflare/output/v0/workers/default/"
(cd "$stage" && find . -type f ! -name MANIFEST.sha256 -exec sha256sum {} +) > "$stage/MANIFEST.sha256"
test -s "$stage/MANIFEST.sha256"

echo "native-deploy: staging $commit on $lisa"
archive=$(mktemp "$stage.tar.XXXXXX")
cleanup_archive() { rm -f "$archive"; }
interrupt_archive() { cleanup_archive; trap - "$1"; kill -s "$1" "$$"; }
trap cleanup_archive EXIT
trap 'interrupt_archive HUP' HUP
trap 'interrupt_archive INT' INT
trap 'interrupt_archive TERM' TERM
(cd "$stage" && COPYFILE_DISABLE=1 tar -cf "$archive" .)
remote_lisa "rm -rf ~/native-releases/$commit && mkdir -p ~/native-releases/$commit && tar -x -C ~/native-releases/$commit" < "$archive"
cleanup_archive
trap - EXIT HUP INT TERM

echo "native-deploy: activating $commit on guest $guest_alias"
remote_lisa "sh -s -- '$commit' '$source_commit'" <<'REMOTE'
set -eu
commit=$1
source_commit=$2
key=/home/josh/.local/share/stats-live-recovery/20261118/live-forward
known=/home/josh/.local/share/stats-live-recovery/20261118/known_hosts
guest() {
  ssh -o BatchMode=yes -o ConnectTimeout=15 -J threadripper -i "$key" -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=yes -o HostKeyAlias=stats-native-rehearsal \
    -o UserKnownHostsFile="$known" -p 49177 root@127.0.0.1 "$@"
}
release="/opt/stats-node/releases/$commit"
cd "$HOME/native-releases/$commit"
tar -c . | guest "mkdir -p '$release' && tar -x -C '$release'"
guest "cd '$release' && sha256sum -c MANIFEST.sha256 >/dev/null"
printf 'stats_release=%s\nstats_source_commit=%s\nstats_data=/var/lib/stats-node/main\nstats_listen=127.0.0.1:8080\n' "$commit" "$source_commit" > stats-node.main.conf
guest "cat > /etc/conf.d/stats-node.main.new" < stats-node.main.conf
guest 'mv /etc/conf.d/stats-node.main.new /etc/conf.d/stats-node.main && rc-service stats-node.main restart'
for n in 1 2 3 4 5 6 7 8 9 10; do
  if guest 'wget -q -O - http://127.0.0.1:8080/health' > health.json 2>/dev/null; then
    echo "native-deploy: $commit is ready"
    exit 0
  fi
  sleep 1
done
guest 'rc-service stats-node.main status; tail -20 /var/log/stats-node.log' >&2 || true
echo "native-deploy: health check failed for $commit" >&2
exit 1
REMOTE
