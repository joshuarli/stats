#!/bin/sh
set -eu

if [ -n "${IAC_ROOT:-}" ]; then
  iac=$IAC_ROOT/bin/iac
else
  iac=$(command -v iac) || iac=
fi
[ -n "$iac" ] && [ -x "$iac" ] || { echo 'Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH.' >&2; exit 1; }

[ "$#" -eq 0 ] || { echo 'usage: deploy/native/recovery-deploy.sh' >&2; exit 2; }

root=$(CDPATH='' cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
status=$(git status --porcelain --untracked-files=no)
test -z "$status" || { echo 'Commit tracked changes before deploying the recovery watchdog.' >&2; exit 1; }
source_commit=$(git rev-parse HEAD)

mkdir -p "$root/.work/tmp"
stage=$(mktemp -d "$root/.work/tmp/recovery-release.XXXXXX")
cleanup() { rm -rf "$stage"; }
interrupt() { cleanup; trap - "$1"; kill -s "$1" "$$"; }
trap cleanup EXIT
trap 'interrupt HUP' HUP
trap 'interrupt INT' INT
trap 'interrupt TERM' TERM

tree=$stage/tree
mkdir -p "$tree"
cp deploy/native/stats-recovery-vm-watchdog "$tree/stats-recovery-vm-watchdog"
chmod 0755 "$tree/stats-recovery-vm-watchdog"
printf '%s\n' "$source_commit" > "$tree/REVISION"

"$iac" package stats:recovery --tree "$tree" --out "$stage/artifact" --revision "$source_commit" --executable stats-recovery-vm-watchdog
"$iac" deploy stats:recovery --artifact "$stage/artifact" --yes
