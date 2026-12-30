#!/bin/sh
# Boots a disposable 2-CPU VM and runs awareness-contention.py in it against a Linux agent binary.
# Contention stays inside the VM: its memory, CPUs and disk rate are capped, and it is stopped on exit
# or after TIMEOUT seconds. Usage: awareness-contention.sh pressure|growth [CYCLES] [AGENT_BINARY]
set -eu

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
profile=${1:?usage: awareness-contention.sh pressure|growth [CYCLES] [AGENT_BINARY]}
cycles=${2:-5}
case "$cycles" in ''|0*|*[!0-9]*) echo "CYCLES must be a positive number: $cycles" >&2; exit 2 ;; esac
case "$(uname -m)" in
  arm64|aarch64) arch=aarch64 machine=virt console=ttyAMA0 ;;
  x86_64) arch=x86_64 machine=q35 console=ttyS0 ;;
  *) echo "unsupported architecture" >&2; exit 2 ;;
esac
case "$(uname -s)" in Darwin) accel=hvf ;; *) accel=kvm ;; esac
case "$profile" in
  pressure) memory=1024 ;;
  growth) memory=4096 ;;
  *) echo "unknown profile: $profile" >&2; exit 2 ;;
esac
binary=${3:-$(ls "$repo"/agent/dist/stats-*-"$arch"-unknown-linux-musl)}
image=python:3.12-alpine
work="$repo/.work/tmp/awareness-contention"
rm -rf "$work"
mkdir -p "$work"

cp "$binary" "$work/stats"
cp "$repo/bench/awareness-contention.py" "$work/guest.py"
cat >"$work/init" <<'EOF'
#!/bin/busybox sh
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
mkdir /dev/shm
mount -t tmpfs tmpfs /dev/shm
mount -t tmpfs tmpfs /run
ip link set lo up
modprobe virtio_pci
modprobe virtio_blk
set -- $(cat /proc/cmdline)
for word; do case "$word" in contention=*) arguments=${word#contention=} ;; esac; done
python3 -u /guest.py "${arguments%,*}" "${arguments#*,}" 2>&1
echo "@@exit $?"
poweroff -f
EOF

docker run --rm -v "$work:/out" "$image" sh -euc '
  mkdir /root/kernel
  cd /root/kernel
  apk fetch -q linux-virt
  tar -xzf linux-virt-*.apk 2>/dev/null
  cp boot/vmlinuz-virt /out/vmlinuz
  release=$(ls lib/modules)
  find lib/modules -name "*.ko.gz" -exec gunzip {} +
  depmod -b . "$release"
  for module in virtio_pci virtio_blk; do modprobe -D -d . -S "$release" $module 2>/dev/null || true; done >/dev/null
  mkdir -p "/lib/modules/$release/kernel/drivers"
  cp lib/modules/$release/modules.builtin* "/lib/modules/$release/"
  (cd "lib/modules/$release" && find . -name "virtio*.ko" -exec sh -c "mkdir -p /lib/modules/$release/\$(dirname {}); cp {} /lib/modules/$release/{}" \;)
  depmod "$release"
  install -m 755 /out/stats /usr/local/bin/stats
  install -m 755 /out/init /init
  install -m 644 /out/guest.py /guest.py
  mkdir -p /proc /sys /dev /run
  cd /
  { echo ./proc; echo ./sys; echo ./dev; echo ./run; find . -xdev ! -path "./root/kernel*" ! -path "./out*" ! -path "./proc/*" ! -path "./sys/*" ! -path "./dev/*"; } |
    cpio -o -H newc 2>/dev/null | gzip -1 >/out/initramfs.gz
'
qemu-img create -q -f raw "$work/disk" 1G

echo "agent: $(sha256sum "$binary")"
"qemu-system-$arch" -M "$machine" -accel "$accel" -cpu host -smp 2 -m "$memory" -nographic -no-reboot -nic none \
  -kernel "$work/vmlinuz" -initrd "$work/initramfs.gz" -append "console=$console quiet psi=1 panic=-1 contention=$profile,$cycles" \
  -drive "file=$work/disk,if=virtio,format=raw,cache=none,throttling.iops-total=2000" </dev/null >"$work/console" 2>&1 &
vm=$!
trap 'kill "$vm" 2>/dev/null || true' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
deadline=$(($(date +%s) + ${TIMEOUT:-3600}))
while kill -0 "$vm" 2>/dev/null; do
  [ "$(date +%s)" -lt "$deadline" ] || { echo "the VM exceeded its time limit" >&2; exit 1; }
  sleep 2
done
tr -d '\r' <"$work/console" | sed -n 's/^.*@@//p' | tee "$work/result.jsonl"
rm -f "$work/disk"
tail -n 1 "$work/result.jsonl" | rg -qx 'exit 0'
