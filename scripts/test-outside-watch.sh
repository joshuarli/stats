#!/bin/sh
# Drive outside-watch.sh with fake curl and gh: outage start, repeat, recovery.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/outside-watch.XXXXXX")
trap 'rm -rf "$work"' EXIT
cat > "$work/curl" <<'EOF'
#!/bin/sh
for url; do :; done
host=${url#https://}
case " $DOWN " in *" ${host%%.*} "*) exit 22 ;; esac
echo '{"service":"stats","status":"ok"}'
EOF
cat > "$work/gh" <<'EOF'
#!/bin/sh
if [ "$1 $2" = "issue list" ]; then printf '%s' "$OPEN"; else echo "gh $1 $2" >> "$CALLS"; fi
EOF
chmod +x "$work/curl" "$work/gh"

check() {
  name=$1 want_rc=$2 want_calls=$3 down=$4 open=$5
  : > "$work/calls"
  rc=0
  DOWN=$down OPEN=$open CALLS="$work/calls" WATCH_PAUSE_S=0 PATH="$work:$PATH" sh scripts/outside-watch.sh >/dev/null || rc=$?
  calls=$(tr '\n' ';' < "$work/calls")
  if [ "$rc" != "$want_rc" ] || [ "$calls" != "$want_calls" ]; then
    echo "outside-watch: $name: exit $rc, calls '$calls'; want $want_rc, '$want_calls'" >&2
    exit 1
  fi
}

check healthy 0 '' '' ''
check 'outage starts' 1 'gh label create;gh issue create;' 'npm oci' ''
check 'outage continues' 0 '' 'npm' 7
check recovery 0 'gh issue close;' '' 7
check 'everything down' 1 'gh label create;gh issue create;' 'stats crates npm pypi oci' ''
echo 'outside-watch tests passed'
