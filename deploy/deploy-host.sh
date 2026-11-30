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

iac_scope=stats
iac_host=$name
iac_scope=${iac_scope:-}
iac_host=${iac_host:-}
[ -n "$iac_scope" ] || { printf 'iac: no scope selected\n' >&2; exit 1; }
if [ -n "${IAC_ROOT:-}" ]; then iac=$IAC_ROOT/bin/iac; else iac=$(command -v iac) || iac=; fi
[ -n "$iac" ] && [ -x "$iac" ] || { printf 'iac: set IAC_ROOT to a checkout with bin/iac, or put iac on PATH\n' >&2; exit 1; }
inventory=$("$iac" inventory --json) || { printf 'iac: cannot read the inventory\n' >&2; exit 1; }
printf '%s\n' "$inventory" | jaq -e '.schema == 1' >/dev/null || { printf 'iac: the inventory schema is not 1\n' >&2; exit 1; }
if [ -n "$iac_host" ]; then printf '%s\n' "$inventory" | jaq -e --arg scope "$iac_scope" --arg host "$iac_host" ".schema == 1 and any(.scopes[]; .id == \$scope and any(.hosts[]; . == \$host)) and any(.hosts[]; .id == \$host)" >/dev/null || { printf 'iac: the inventory does not describe host %s in scope %s\n' "$iac_host" "$iac_scope" >&2; exit 1; }; fi
if [ -z "$iac_host" ]; then printf '%s\n' "$inventory" | jaq -e --arg scope "$iac_scope" ".schema == 1 and any(.scopes[]; .id == \$scope)" >/dev/null || { printf 'iac: the inventory does not describe scope %s\n' "$iac_scope" >&2; exit 1; }; fi

manifest_hosts=$(jaq -r '.hosts | keys | sort | join(" ")' "$manifest")
scope_hosts=$(printf '%s\n' "$inventory" | jaq -r '.scopes[] | select(.id == "stats") | .hosts | sort | join(" ")')
if [ "$manifest_hosts" != "$scope_hosts" ]; then
  echo "deploy: $manifest disagrees with iac's stats scope; update the projection" >&2
  exit 1
fi

field() {
  printf '%s\n' "$inventory" | jaq -r --arg host "$name" --arg field "$1" ".hosts[] | select(.id == \$host) | .[\$field] // \"\""
}

label=$name
transport=$(field transport)
init=$(field init)
elevate=$(field elevate)
rust_target=$(jaq -er --arg host "$name" ".hosts[\$host].target" "$manifest")

if [ -z "$transport" ]; then
  echo "deploy: iac has no transport for '$name'" >&2
  exit 1
fi

case "$init" in
  systemd|openrc) ;;
  *) echo "deploy: $name has unsupported init '$init'" >&2; exit 2 ;;
esac
case "$elevate" in
  sudo|doas) ;;
  root|none) elevate= ;;
  *) echo "deploy: $name has unsupported elevation '$elevate'" >&2; exit 2 ;;
esac
ssh_config=
case "$transport" in
  ssh)
    ssh_target=$(field ssh)
    [ -n "$ssh_target" ] || { echo "deploy: iac has no ssh target for '$name'" >&2; exit 1; }
    ;;
  ssh_config)
    ssh_target=$(field ssh_host)
    ssh_config=$(field ssh_config)
    [ -n "$ssh_target" ] && [ -n "$ssh_config" ] || { echo "deploy: iac has no ssh_config transport for '$name'" >&2; exit 1; }
    case "$ssh_config" in
      \~/*) ssh_config=$HOME/${ssh_config#\~/} ;;
    esac
    ;;
  guest_ssh) ;;
  *) echo "deploy: $name has unsupported transport '$transport'" >&2; exit 2 ;;
esac

if [ "$transport" = guest_ssh ]; then
  placement=$(field placement)
  [ -n "$placement" ] || { echo "deploy: iac has no placement for '$name'" >&2; exit 1; }
  if ! printf '%s\n' "$inventory" | jaq -e --arg scope "$iac_scope" --arg host "$placement" "any(.hosts[]; .id == \$host) and any(.scopes[]; .id == \$scope and any(.hosts[]; . == \$host))" >/dev/null; then
    echo "deploy: iac places '$name' on '$placement', which is not in scope $iac_scope" >&2
    exit 1
  fi
fi

case "$init" in
  systemd)
    unit_source="$repo/agent/contrib/systemd/stats.service"
    unit_path=/etc/systemd/system/stats.service
    unit_mode=0644
    ;;
  openrc)
    unit_source="$repo/agent/contrib/openrc/stats"
    unit_path=/etc/init.d/stats
    unit_mode=0755
    ;;
esac

mkdir -p "$repo/.work/tmp"
work=$(mktemp -d "$repo/.work/tmp/stats-host.XXXXXX")
remote_tmp=
cleanup() {
  if [ -n "$remote_tmp" ]; then
    remote "rm -f '$remote_tmp'" >/dev/null 2>&1 || true
  fi
}
finish() {
  cleanup
  rm -rf "$work"
}
reraise() {
  trap - 0 "$1"
  finish
  kill -s "$1" $$
}
trap finish 0
trap 'reraise HUP' 1
trap 'reraise INT' 2
trap 'reraise TERM' 15

base=${STATS_URL:-https://stats.17166969.xyz}
host_id=
baseline=

api_receipt() {
  # shellcheck disable=SC2016
  curl -fsS "$base/api/v1/hosts" | jaq --arg id "$host_id" -er '[.hosts[] | select(.hostId == $id)][0].lastReceivedAtMs // 0'
}

prepare_receipt() {
  host_id=$(remote "$elevate cat /etc/stats/agent.json" | jaq -er '.hostId') || {
    echo "$label: cannot read the agent hostId" >&2
    exit 1
  }
  api_receipt >/dev/null || {
    echo "$label: cannot read /api/v1/hosts; run it from a tailnet device" >&2
    exit 1
  }
}

take_baseline() {
  baseline=$(api_receipt) || {
    echo "$label: cannot read /api/v1/hosts; run it from a tailnet device" >&2
    exit 1
  }
}

wait_for_upload() {
  deadline=$(( $(date +%s) + 90 ))
  while :; do
    current=$(api_receipt) || current=
    if [ -n "$current" ] && [ "$current" -gt "$baseline" ]; then
      return 0
    fi
    now=$(date +%s)
    if [ "$now" -ge "$deadline" ]; then
      echo "$label: no fresh receipt for $host_id within 90s" >&2
      return 1
    fi
    sleep 5
  done
}

ssh_opts=${SSH_OPTS:--o BatchMode=yes -o ConnectTimeout=10}
# shellcheck disable=SC2086,SC2029
remote() {
  case "$transport" in
    ssh) timeout 120 ssh $ssh_opts -- "$ssh_target" "$@" ;;
    ssh_config) timeout 120 ssh $ssh_opts -F "$ssh_config" -- "$ssh_target" "$@" ;;
    guest_ssh) sh "$repo/deploy/native/guest-ssh.sh" "$@" ;;
  esac
}

if [ -z "$elevate" ]; then
  uid=$(remote 'id -u')
  if [ "$uid" != 0 ]; then
    echo "$label: the configured guest transport must log in as root" >&2
    exit 1
  fi
fi

hash_file() {
  sha256sum "$1" | cut -d' ' -f1
}


is_active() {
  case "$init" in
    systemd) remote "$elevate systemctl is-active --quiet stats" ;;
    openrc) remote "$elevate /sbin/rc-service stats status >/dev/null 2>&1" ;;
  esac
}

active=0
if is_active; then
  active=1
fi

if [ "$mode" = "--rollback" ]; then
  if ! remote "$elevate test -x /usr/local/bin/stats.prev"; then
    echo "$label: /usr/local/bin/stats.prev is missing; nothing to roll back to" >&2
    exit 1
  fi
  prepare_receipt
  echo "$label: restoring the previous agent"
  remote "$elevate install -m 0755 -o root -g root /usr/local/bin/stats.prev /usr/local/bin/stats.new"
  remote "$elevate mv -f /usr/local/bin/stats.new /usr/local/bin/stats"
  case "$init" in
    systemd) remote "$elevate systemctl restart stats" ;;
    openrc) remote "$elevate /sbin/rc-service stats restart >/dev/null" ;;
  esac
  take_baseline
  if ! is_active; then
    echo "$label: service did not become active after rollback" >&2
    exit 1
  fi
  wait_for_upload || exit 1
  echo "$label: rolled back"
  exit 0
fi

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

local_hash=$(hash_file "$artifact")
remote_hash=$(remote 'if [ -f /usr/local/bin/stats ]; then sha256sum /usr/local/bin/stats | cut -d" " -f1; fi')
binary_changed=0
if [ "$remote_hash" != "$local_hash" ]; then
  binary_changed=1
fi

if ! remote "if [ -f '$unit_path' ]; then cat '$unit_path'; fi" > "$work/unit"; then
  echo "$label: cannot read $unit_path" >&2
  exit 1
fi
unit_changed=0
if ! cmp -s "$work/unit" "$unit_source"; then
  unit_changed=1
fi

if ! remote "$elevate test -f /etc/stats/agent.json"; then
  echo "$label: /etc/stats/agent.json is missing; provision the agent first" >&2
  exit 1
fi

if [ "$binary_changed" -eq 0 ] && [ "$unit_changed" -eq 0 ] && [ "$active" -eq 1 ]; then
  prepare_receipt
  take_baseline
  wait_for_upload || exit 1
  echo "$label: unchanged"
  exit 0
fi

prepare_receipt

if [ "$binary_changed" -eq 1 ]; then
  echo "$label: installing agent $version"
  remote_tmp=$(remote 'mktemp /tmp/stats.XXXXXX')
  remote "cat > '$remote_tmp'" < "$artifact"
  remote "if [ -f /usr/local/bin/stats ]; then $elevate install -m 0755 -o root -g root /usr/local/bin/stats /usr/local/bin/stats.prev; fi"
  remote "$elevate install -m 0755 -o root -g root '$remote_tmp' /usr/local/bin/stats.new"
  remote "$elevate mv -f /usr/local/bin/stats.new /usr/local/bin/stats"
  remote "rm -f '$remote_tmp'"
  remote_tmp=
fi

if [ "$unit_changed" -eq 1 ]; then
  echo "$label: installing $init unit"
  remote "$elevate tee '$unit_path' >/dev/null" < "$unit_source"
  remote "$elevate chmod '$unit_mode' '$unit_path'"
fi

case "$init" in
  systemd)
    if [ "$unit_changed" -eq 1 ]; then
      remote "$elevate systemctl daemon-reload"
    fi
    remote "$elevate systemctl enable stats >/dev/null"
    if [ "$binary_changed" -eq 1 ] || [ "$unit_changed" -eq 1 ]; then
      remote "$elevate systemctl restart stats"
    elif [ "$active" -eq 0 ]; then
      remote "$elevate systemctl start stats"
    fi
    ;;
  openrc)
    remote "$elevate touch /var/log/stats.log"
    remote "$elevate chown stats:stats /var/log/stats.log"
    remote "$elevate chmod 0640 /var/log/stats.log"
    remote "$elevate /sbin/rc-update add stats default >/dev/null"
    if [ "$binary_changed" -eq 1 ] || [ "$unit_changed" -eq 1 ]; then
      remote "$elevate /sbin/rc-service stats restart >/dev/null"
    elif [ "$active" -eq 0 ]; then
      remote "$elevate rm -f /run/stats.pid"
      remote "$elevate /sbin/rc-service stats start >/dev/null"
    fi
    ;;
esac

take_baseline
if ! is_active; then
  echo "$label: service did not become active" >&2
  exit 1
fi
wait_for_upload || exit 1

echo "$label: deployed"
