#!/bin/sh
set -eu

if [ -n "${IAC_ROOT:-}" ]; then
  iac=$IAC_ROOT/bin/iac
else
  iac=$(command -v iac) || iac=
fi
[ -n "$iac" ] && [ -x "$iac" ] || { echo 'Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH.' >&2; exit 1; }

case "$#:$*" in
  1:--check) exec "$iac" stats-deploy --check ;;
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
stage=$(mktemp -d "$root/.work/tmp/native-release.XXXXXX")
cleanup() { rm -rf -- "$stage"; }
interrupt() { cleanup; trap - "$1"; kill -s "$1" "$$"; }
trap cleanup EXIT
trap 'interrupt HUP' HUP
trap 'interrupt INT' INT
trap 'interrupt TERM' TERM
trap 'interrupt QUIT' QUIT
mkdir -p "$stage/bundle/cloudflare/src/node" "$stage/bundle/cloudflare/.cloudflare/output/v0/workers/default"
cp .work/tmp/node-bundle/main.mjs "$stage/bundle/cloudflare/src/node/"
cp -R cloudflare/.cloudflare/output/v0/workers/default/assets "$stage/bundle/cloudflare/.cloudflare/output/v0/workers/default/"
(cd "$stage/bundle" && find . -type f ! -name MANIFEST.sha256 -exec sha256sum {} +) > "$stage/bundle/MANIFEST.sha256"
test -s "$stage/bundle/MANIFEST.sha256"
COPYFILE_DISABLE=1 tar -cf "$stage/release.tar" -C "$stage/bundle" .

"$iac" stats-deploy --artifact "$stage/release.tar" --activator "$root/deploy/native/activate.mjs" --revision "$source_commit"
