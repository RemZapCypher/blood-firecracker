#!/bin/bash
# Boots real guests in parallel and checks what they did. Needs /dev/kvm, build/firecracker, and the
# Firecracker CI images (vmlinux, bzImage, ubuntu squashfs, initramfs.cpio) in $GUEST_DIR.
set -u
cd "$(dirname "$0")/.."
G=${GUEST_DIR:-$HOME/.cache/firecracker-guest}
K=${KERNEL_VERSION:-6.1.188}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
root="{\"drive_id\":\"rootfs\",\"path_on_host\":\"$G/ubuntu-24.04.squashfs\",\"is_root_device\":true,\"is_read_only\":true}"
args='"boot_args":"console=ttyS0 reboot=k panic=1"'

# guest NAME CONFIG COMMANDS: types COMMANDS at the shell, then reboots.
guest() {
    echo "$2" > "$T/$1.json"; touch "$T/$1.vmm"
    { for _ in $(seq 60); do grep -aq "${4:-root@ubuntu}" "$T/$1.log" 2>/dev/null && break; sleep 0.5; done
      sleep 1; echo "$3"; sleep 8; } | timeout 60 ${FC:-build/firecracker} --no-api --boot-timer --log-path "$T/$1.vmm" --metrics-path "$T/$1.metrics" --config-file "$T/$1.json" > "$T/$1.log" 2>&1
    echo "exit=$?" >> "$T/$1.log"
}
check() { if grep -aq -- "$3" "$T/$1.log"; then echo "ok   $2"; else echo "FAIL $2"; tail -c 1500 "$T/$1.log"; echo 1 > "$T/failed"; fi; }

truncate -s 64M "$T/data.img"
guest smp "{\"boot-source\":{\"kernel_image_path\":\"$G/vmlinux-$K\",$args},\"drives\":[{\"drive_id\":\"data\",\"path_on_host\":\"$T/data.img\",\"is_root_device\":false},$root],\"machine-config\":{\"vcpu_count\":4,\"mem_size_mib\":4096}}" \
    'echo cpus=$(nproc); mkdir /tmp/d; mkfs.ext4 -q /dev/vdb; mount /dev/vdb /tmp/d; dd if=/dev/urandom of=/tmp/d/x bs=1M count=20 2>/dev/null; echo sum=$(sha256sum < /tmp/d/x); umount /tmp/d; reboot' &
guest bz "{\"boot-source\":{\"kernel_image_path\":\"$G/bzImage-$K\",$args},\"drives\":[$root],\"machine-config\":{\"vcpu_count\":1,\"mem_size_mib\":256}}" \
    'echo cpus=$(nproc); reboot' &
guest initrd "{\"boot-source\":{\"kernel_image_path\":\"$G/vmlinux-$K\",\"initrd_path\":\"$G/initramfs.cpio\",$args},\"machine-config\":{\"vcpu_count\":1,\"mem_size_mib\":128}}" \
    'echo init=$((40+2)); mkdir -p /dev /proc; busybox devmem 0xc0000000 8 123; echo b > /proc/sysrq-trigger' 'BusyBox' &
wait

check smp "vmlinux boots with 4 vCPUs" '^cpus=4'
check smp "4 vCPU guest reboots cleanly" '^exit=0'
check bz "bzImage boots" '^cpus=1'
check bz "bzImage guest reboots cleanly" '^exit=0'
cp "$T/initrd.vmm" "$T/timer.log"; cat "$T/initrd.log" >> "$T/timer.log"; check timer "the boot timer reports" 'Guest-boot-time = *[0-9]* us [0-9]* ms'
wc -l < "$T/bz.metrics" > "$T/lines.log"; check lines "metrics come at the start and at the end" '^2$'
check initrd "initrd boots to a shell" '^init=42'
sum=$(debugfs -R 'cat /x' "$T/data.img" 2>/dev/null | sha256sum | cut -d' ' -f1)
check smp "the host sees the bytes the guest wrote" "^sum=$sum"
e2fsck -fn "$T/data.img" > /dev/null 2>&1 && echo "ok   the guest's filesystem is clean" || { echo "FAIL fsck"; echo 1 > "$T/failed"; }
[ ! -e "$T/failed" ]
