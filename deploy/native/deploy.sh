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
