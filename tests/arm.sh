#!/bin/bash
# Tests the aarch64 build on any machine: QEMU emulates an ARM host with KVM, on which
# tests/support/arm-inside.sh runs guests as root. Takes the suites to run: mmio pci gicv2 tools jail gdb.
# $FC is a static aarch64 build. $ARM_DIR holds:
#   vmlinuz   an aarch64 kernel for the host, with KVM built in (Alpine's linux-virt)
#   modules/  that kernel's tun.ko, unpacked
#   root/     an aarch64 userland for the host and the guest: bin/busybox (static), usr/bin/curl,
#             usr/bin/socat, and the libraries of the last two in lib/ and usr/lib/ (Alpine's packages)
#   Image     the guest's kernel, from Firecracker's CI bucket
set -u
cd "$(dirname "$0")/.."
A=${ARM_DIR:-$HOME/.cache/firecracker-guest/aarch64}
FC=${FC:-build/aarch64/firecracker}
for f in "$A/vmlinuz" "$A/Image" "$A/root" "$A/modules/tun.ko" "$FC"; do [ -e "$f" ] || { echo "skip arm: no $f"; exit 0; }; done
command -v qemu-system-aarch64 cpio > /dev/null || { echo "skip arm: needs qemu-system-aarch64 and cpio"; exit 0; }
T=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
pack() { (cd "$1" && find . | cpio -o -H newc --quiet) > "$2"; }
userland() { mkdir -p "$1"/{dev,proc,sys,tmp,run,usr}; cp -a "$A/root/bin" "$A/root/lib" "$1/"; cp -a "$A/root/usr/bin" "$A/root/usr/lib" "$1/usr/"; ln -sf busybox "$1/bin/sh"; }

userland "$T/guest"
cat > "$T/guest/init" <<'I'
#!/bin/sh
/bin/busybox --install -s /bin; export PATH=/bin:/usr/bin PS1=
mount -t devtmpfs d /dev; mount -t proc p /proc; mount -t sysfs s /sys; mount -t tmpfs t /tmp
ip link set lo up; ip addr add 172.16.0.2/30 dev eth0; ip link set eth0 up
stty -echo; echo GUEST-UP; exec sh
I
userland "$T/host"; mkdir "$T/host/f"
cat > "$T/host/init" <<'I'
#!/bin/sh
# The jailer cannot leave the first root file system, so move to another one.
if [ ! -e /moved ]; then
    /bin/busybox mkdir /new; /bin/busybox mount -t tmpfs -o size=80% r /new
    for d in bin usr lib f init; do /bin/busybox cp -a /$d /new/; done
    /bin/busybox mkdir /new/dev /new/proc /new/sys /new/tmp /new/run; /bin/busybox touch /new/moved
    exec /bin/busybox switch_root /new /init
fi
/bin/busybox --install -s /bin; export PATH=/bin:/usr/bin
mount -t devtmpfs d /dev; mount -t proc p /proc; mount -t sysfs s /sys; mount -t tmpfs t /tmp; mount -t cgroup2 c /sys/fs/cgroup
cd /f; insmod ./tun.ko; mkdir -p /dev/net; [ -e /dev/net/tun ] || mknod /dev/net/tun c 10 200
sh ./arm-inside.sh; poweroff -f
I
chmod +x "$T/guest/init" "$T/host/init"
pack "$T/guest" "$T/host/f/initrd"
cp "$FC" "$T/host/f/firecracker"; cp "$A/Image" "$A/modules/tun.ko" tests/support/arm-inside.sh "$T/host/f/"
pack "$T/host" "$T/initramfs"

# host SUITE: one emulated machine.
host() {
    local gic=3 suite=$1; [ $1 = gicv2 ] && { gic=2; suite=mmio; }
    timeout ${LIMIT:-300} qemu-system-aarch64 -M virt,virtualization=on,gic-version=$gic -cpu cortex-a76 -smp 4 -m 3G \
        -accel tcg,thread=multi -display none -monitor none -serial stdio -serial "unix:$T/gdb-$1,server,nowait" -no-reboot \
        -kernel "$A/vmlinuz" -initrd "$T/initramfs" -append "console=ttyAMA0 panic=-1 quiet loglevel=4 SUITES=$suite" < /dev/null > "$T/log-$1" 2>&1
}

# Debugs the guest in the emulated machine from here.
debugger() {
    is() { case "$2" in $3) echo "ok   $1";; *) echo "FAIL $1: got <$2>, want <$3>";; esac; }
    until_log() { for _ in $(seq 400); do grep -aq "$1" "$T/log-gdb" 2>/dev/null && return; sleep 0.2; done; }
    until_log 'gdb is ready'; sleep 0.5; mkfifo "$T/commands"; sleep 280 > "$T/commands" &
    gdb -q -nx -iex 'set debuginfod enabled off' -iex 'set pagination off' -iex 'set confirm off' -ex 'set architecture aarch64' < "$T/commands" >> "$T/gdb-out" 2>&1 & local G=$! N=0
    g() { N=$((N + 1)); { printf '%s\n' "$@"; echo "echo end-$N\\n"; } > "$T/commands"; for _ in $(seq 200); do grep -q "end-$N\$" "$T/gdb-out" && break; sleep 0.1; done; OUT=$(grep -v '^$' "$T/gdb-out"); : > "$T/gdb-out"; }
    g "target remote $T/gdb-gdb" 'print/x $pc'; is "gdb: stopped at the first instruction" "$OUT" '*= 0x80200000*'
    g stepi 'print/x $pc'; is "gdb: step" "$OUT" '*= 0x80200004*'
    g 'info threads'; is "gdb: each vCPU is a thread" "$OUT" '*vCPU 0*vCPU 1*'
    echo continue > "$T/commands"; until_log '^address'; local A; A=$(grep -a '^address' "$T/log-gdb" | cut -d' ' -f2 | tr -d '\r')
    kill -INT $G; sleep 1; g "hbreak *$A" continue 'print/x $pc'; is "gdb: hardware breakpoint" "$OUT" "*hit Breakpoint 1*= $A*"
    g stepi "print (long)\$pc - $A"; is "gdb: step from it" "$OUT" '*= 4*'
    g 'set $old = $x9' 'set $x9 = 0x1122334455667788' 'print/x $x9' 'set $x9 = $old'; is "gdb: write a register" "$OUT" '*= 0x1122334455667788*'
    g delete "break *$A" continue 'print/x $pc'; is "gdb: software breakpoint" "$OUT" "*hit Breakpoint 2*= $A*"
    g "print *(unsigned int*)$A == 0xd4200000"; is "gdb: memory under it reads as it was" "$OUT" '*= 0*'
    g 'x/x 0x123456789000'; is "gdb: unmapped memory is refused" "$OUT" '*Cannot access memory*'
    g delete; echo continue > "$T/commands"; sleep 3; kill -INT $G; sleep 1; g 'print 1'; is "gdb: interrupt" "$OUT" '*SIGINT*'
    echo kill > "$T/commands"; sleep 0.5; kill $G
}

SUITES=${*:-mmio pci gicv2 tools jail gdb}
HOSTS=; for s in $SUITES; do host $s & HOSTS="$HOSTS $!"; done
case " $SUITES " in *" gdb "*) command -v gdb > /dev/null && { debugger > "$T/debugger" 2>&1 & HOSTS="$HOSTS $!"; };; esac
wait $HOSTS
FAILED=0
for s in $SUITES; do
    echo "== $s"; tr -d '\r' < "$T/log-$s" | grep -aE -A2 '^(ok  |FAIL)' | grep -avE '^(--|ALL-OK|\[)'
    grep -aq ALL-OK "$T/log-$s" || { FAILED=1; echo "FAIL $s: did not finish"; tail -n 5 "$T/log-$s"; }
done
[ -e "$T/debugger" ] && { cat "$T/debugger"; grep -q FAIL "$T/debugger" && FAILED=1; }
exit $FAILED
