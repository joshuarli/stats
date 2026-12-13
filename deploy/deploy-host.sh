#!/bin/sh
set -eu

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
manifest="$repo/deploy/hosts.json"
name=${1:-}
if [ -z "$name" ]; then
  echo "usage: deploy/deploy-host.sh <host> [--rollback]" >&2
  exit 2
fi
mode=${2:-deploy}
case "$mode" in
  deploy|--rollback) ;;
  *) echo "deploy: unsupported mode '$mode'" >&2; exit 2 ;;
esac
[ "$#" -le 2 ] || { echo "usage: deploy/deploy-host.sh <host> [--rollback]" >&2; exit 2; }

if [ -n "${IAC_ROOT:-}" ]; then
  iac=$IAC_ROOT/bin/iac
else
  iac=$(command -v iac) || iac=
fi
[ -n "$iac" ] && [ -x "$iac" ] || { echo 'Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH.' >&2; exit 1; }

rust_target=$(jaq -er --arg host "$name" ".hosts[\$host].target" "$manifest") || {
  echo "deploy: $name is not a host in deploy/hosts.json" >&2
  exit 1
}

if [ "$mode" = "--rollback" ]; then
  exec "$iac" rollback "stats:agent-$name" --yes
fi

cd "$repo"
status=$(git status --porcelain --untracked-files=no)
test -z "$status" || { echo 'Commit tracked changes before deploying the agent.' >&2; exit 1; }
source_commit=$(git rev-parse HEAD)

version=$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$repo/agent/Cargo.toml" | head -n 1)
if [ -z "$version" ]; then
  echo "deploy: cannot read the agent version" >&2
  exit 1
fi
artifact="$repo/agent/dist/stats-$version-$rust_target"
if [ ! -f "$artifact" ]; then
  echo "deploy: missing $artifact; run make agent-build" >&2
  exit 1
fi

mkdir -p "$repo/.work/tmp"
stage=$(mktemp -d "$repo/.work/tmp/stats-host.XXXXXX")
cleanup() { rm -rf "$stage"; }
interrupt() { cleanup; trap - "$1"; kill -s "$1" "$$"; }
trap cleanup EXIT
trap 'interrupt HUP' HUP
trap 'interrupt INT' INT
trap 'interrupt TERM' TERM

tree=$stage/tree
mkdir -p "$tree"
cp "$artifact" "$tree/stats"
chmod 0755 "$tree/stats"
printf '%s\n' "$source_commit" > "$tree/REVISION"

"$iac" package "stats:agent-$name" --tree "$tree" --out "$stage/artifact" --revision "$source_commit" --executable stats
"$iac" deploy "stats:agent-$name" --artifact "$stage/artifact" --yes
