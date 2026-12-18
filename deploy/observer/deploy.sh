#!/bin/sh
set -eu

if [ -n "${IAC_ROOT:-}" ]; then
  iac=$IAC_ROOT/bin/iac
else
  iac=$(command -v iac) || iac=
fi
[ -n "$iac" ] && [ -x "$iac" ] || { echo 'Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH.' >&2; exit 1; }

[ "$#" -eq 0 ] || { echo 'usage: deploy/observer/deploy.sh' >&2; exit 2; }

root=$(CDPATH='' cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
status=$(git status --porcelain --untracked-files=no)
test -z "$status" || { echo 'Commit tracked changes before deploying the observer.' >&2; exit 1; }
source_commit=$(git rev-parse HEAD)

rm -f dist/statsctl.mjs
make --no-print-directory build-statsctl
test -f dist/statsctl.mjs || { echo 'deploy: make build-statsctl did not produce dist/statsctl.mjs' >&2; exit 1; }

mkdir -p "$root/.work/tmp"
stage=$(mktemp -d "$root/.work/tmp/observer-release.XXXXXX")
cleanup() { rm -rf "$stage"; }
interrupt() { cleanup; trap - "$1"; kill -s "$1" "$$"; }
trap cleanup EXIT
trap 'interrupt HUP' HUP
trap 'interrupt INT' INT
trap 'interrupt TERM' TERM

tree=$stage/tree
mkdir -p "$tree"
cp deploy/observer/observer.mjs deploy/observer/runners.mjs "$tree/"
cp deploy/observer/stuff-content.json "$tree/stuff-content.json"
cp dist/statsctl.mjs "$tree/statsctl.mjs"
cat > "$tree/statsctl" <<'WRAPPER'
#!/bin/sh
exec /opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node "$(dirname "$0")/statsctl.mjs" "$@"
WRAPPER
chmod 0755 "$tree/statsctl"
chmod 0644 "$tree/observer.mjs" "$tree/runners.mjs" "$tree/stuff-content.json" "$tree/statsctl.mjs"
printf '%s\n' "$source_commit" > "$tree/REVISION"

"$iac" package stats:observer --tree "$tree" --out "$stage/artifact" --revision "$source_commit" --executable statsctl
"$iac" deploy stats:observer --artifact "$stage/artifact" --yes
