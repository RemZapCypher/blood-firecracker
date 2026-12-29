#!/bin/bash
# Devices on PCI: booting with every device, hot-plug and unplug behind root ports, and snapshots of
# both. Runs in its own user and network namespace. Same images as tests/boot.sh.
set -u
[ -n "${IN_NS:-}" ] || IN_NS=1 exec unshare -Urn "$0"
cd "$(dirname "$0")/.."
G=${GUEST_DIR:-$HOME/.cache/firecracker-guest}
K=${KERNEL_VERSION:-6.1.188}
T=$(mktemp -d); trap 'kill $(cat "$T"/*/pids 2>/dev/null) 2>/dev/null; rm -rf "$T"' EXIT
FAILED=0
is() { if [[ "$2" == $3 ]]; then echo "ok   $1"; else echo "FAIL $1: got <$2>, want <$3>"; FAILED=1; fi; }
api() { curl -s -m 20 --unix-socket "$D/api" -X "$1" "http://localhost$2" ${3:+-d "$3"} -w '%{http_code}'; }
run() {
    local N; N=$(($(cat "$D/n" 2>/dev/null || echo 0) + 1)); echo $N > "$D/n"
    echo "echo beg''in$N; $1; echo; echo en''d$N" > "$D/in"
    for _ in $(seq 100); do kill -0 $VMM 2>/dev/null || break; grep -aq "^end$N" "$D/log" && break; sleep 0.1; done
    sed -n "/^begin$N/,/^end$N/p" "$D/log" | tr -d '\r' | sed '1d;$d' | sed '/^$/d' | grep -v '^\['
}
vmm() { # NAME [OPTION...]: starts a VMM with nothing configured
    D=$T/$1; shift; mkdir "$D"; mkfifo "$D/in"; sleep 100 > "$D/in" & echo $! > "$D/pids"
    ${FC:-build/firecracker} --api-sock "$D/api" "$@" < "$D/in" > "$D/log" 2>&1 & VMM=$!; echo $VMM >> "$D/pids"
    for _ in $(seq 50); do [ -S "$D/api" ] && break; sleep 0.05; done
}
root() {
    api PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"boot_args\":\"console=ttyS0 reboot=k panic=1 quiet\"}" > /dev/null
    api PUT /drives/root "{\"drive_id\":\"root\",\"path_on_host\":\"$G/ubuntu-24.04.squashfs\",\"is_root_device\":true,\"is_read_only\":true}" > /dev/null
}
start() {
    api PUT /actions '{"action_type":"InstanceStart"}'
    for _ in $(seq 200); do grep -aq 'root@ubuntu' "$D/log" && break; sleep 0.1; done; sleep 0.3
}
drive() { api PUT "/drives/$1" "{\"drive_id\":\"$1\",\"path_on_host\":\"$2\",\"is_root_device\":false$3}"; }
save() { api PATCH /vm '{"state":"Paused"}' > /dev/null; api PUT /snapshot/create "{\"snapshot_path\":\"$D/state\",\"mem_file_path\":\"$D/memory\"}"; }
load() { api PUT /snapshot/load "{\"snapshot_path\":\"$1/state\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"$1/memory\"},\"resume_vm\":true}"; }
sum() { sha256sum "$@" | cut -d' ' -f1; }
# Waits until the guest has COUNT devices behind root ports.
settle() { for _ in $(seq 50); do [ "$(run 'ls -d /sys/bus/pci/devices/0000:0[1-9]* 2>/dev/null | wc -l')" = "$1" ] && break; sleep 0.1; done; sleep 0.4; }
gone() { for _ in $(seq 100); do [[ "$(api GET /vm/config)" == *"\"$1\""* ]] || { echo yes; return; }; sleep 0.1; done; echo no; }

ip link set lo up
for n in 0 1; do ip tuntap add tap$n mode tap && ip addr add 172.16.$n.1/30 dev tap$n && ip link set tap$n up; done
head -c 16M /dev/urandom > "$T/a"; cp "$T/a" "$T/v"; head -c 24M /dev/urandom > "$T/b"; head -c 4M /dev/urandom > "$T/p"; head -c 6M /dev/urandom > "$T/q"

refusals() { # without PCI, and before boot
    vmm plain; root
    is "ports need PCI" "$(api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":128,"pcie_hotplug_ports":1}')" '*enable-pci*400'
    is "plain: start" "$(start)" 204
    is "plain: hot-plug is refused" "$(drive a "$T/a" '')" '*PCI is not enabled*400'
    is "plain: unplug is refused" "$(api DELETE /drives/root)" '*PCI is not enabled*400'
    vmm early --enable-pci
    is "too many ports" "$(api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":128,"pcie_hotplug_ports":32}')" '*at most 31*400'
    is "unplug before boot" "$(api DELETE /drives/a)" '*400'
    root; api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":128,"pcie_hotplug_ports":31}' > /dev/null
    is "a full root bus is refused" "$(api PUT /actions '{"action_type":"InstanceStart"}')" '*too many devices*400'
}
plug() {
    vmm plug --enable-pci; root
    is "machine" "$(api PUT /machine-config '{"vcpu_count":2,"mem_size_mib":512,"pcie_hotplug_ports":3}')" 204
    is "ports are reported" "$(api GET /machine-config)" '*"pcie_hotplug_ports":3*200'
    api PUT /network-interfaces/eth0 '{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:AC:10:00:02"}' > /dev/null
    api PUT /entropy '{}' > /dev/null
    api PUT /vsock "{\"guest_cid\":3,\"uds_path\":\"$T/vsock\"}" > /dev/null
    api PUT /balloon '{"amount_mib":0,"deflate_on_oom":true,"stats_polling_interval_s":1}' > /dev/null
    is "start" "$(start)" 204
    is "no virtio-mmio" "$(run 'grep -c virtio_mmio /proc/cmdline; ls /sys/bus/virtio/drivers/virtio_blk/virtio0 -d')" $'0\n*virtio0'
    is "devices on the root bus" "$(run 'ls /sys/bus/pci/devices | wc -l')" 9
    is "interrupts are MSI-X" "$(run 'grep -c "MSI.*virtio" /proc/interrupts')" '[1-9]*'
    is "network" "$(run 'ip addr add 172.16.0.2/30 dev eth0 2>/dev/null; ip link set eth0 up; ping -c 2 -i 0.2 -q 172.16.0.1 | grep -o "[0-9]* received"')" '2 received'
    api PATCH /balloon '{"amount_mib":64}' > /dev/null; sleep 1.5
    is "balloon" "$(api GET /balloon/statistics)" '*"actual_mib":64*"free_memory"*200'
    api PATCH /balloon '{"amount_mib":0}' > /dev/null
    is "entropy" "$(run 'head -c 1000 /dev/hwrng | wc -c')" 1000

    is "a second root is refused" "$(api PUT /drives/x "{\"drive_id\":\"x\",\"path_on_host\":\"$T/a\",\"is_root_device\":true}")" '*root*400'
    is "a missing file is refused" "$(drive x "$T/none" '')" '*400'
    is "and leaves nothing" "$(gone x)" yes
    is "plug a drive" "$(drive a "$T/a" ',"cache_type":"Writeback"')" 204
    is "the same id is refused" "$(drive a "$T/b" '')" '*in use*400'
    settle 1
    is "guest reads it" "$(run 'dd if=/dev/vdb bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "$(sum "$T/a")"
    is "guest writes it" "$(run 'head -c 3M /dev/urandom > /tmp/w; dd if=/tmp/w of=/dev/vdb bs=256k oflag=direct conv=fsync 2>/dev/null; sha256sum < /tmp/w | cut -d" " -f1')" "$(head -c 3M "$T/a" | sha256sum | cut -d' ' -f1)"
    is "plug an interface" "$(api PUT /network-interfaces/eth1 '{"iface_id":"eth1","host_dev_name":"tap1","guest_mac":"06:00:AC:10:01:02"}')" 204
    is "plug a pmem device" "$(api PUT /pmem/p "{\"id\":\"p\",\"path_on_host\":\"$T/p\"}")" 204
    settle 3
    is "network through it" "$(run 'ip addr add 172.16.1.2/30 dev eth1; ip link set eth1 up; ping -c 2 -i 0.2 -q 172.16.1.1 | grep -o "[0-9]* received"')" '2 received'
    is "guest reads the pmem device" "$(run 'sha256sum < /dev/pmem0 | cut -d" " -f1')" "$(sum "$T/p")"
    is "no port is left" "$(drive b "$T/b" '')" '*No PCIe root port is free*400'
    is "a device on the root bus stays" "$(api DELETE /network-interfaces/eth0)" '*not removable*400'
    is "so does the root drive" "$(api DELETE /drives/root)" '*root device*400'
    is "an unknown one is refused" "$(api DELETE /drives/zz)" '*not found*400'

    is "unplug the drive" "$(api DELETE /drives/a)" 204
    is "it goes once the guest lets go" "$(gone a)" yes
    settle 2; is "guest has no vdb" "$(run 'ls /dev/vdb 2>&1')" '*No such file*'
    is "plug another in its place" "$(drive b "$T/b" ',"io_engine":"Async"')" 204
    settle 3
    is "guest reads that one" "$(run 'dd if=/dev/vdb bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "$(sum "$T/b")"
    is "unplug the pmem device" "$(api DELETE /pmem/p)" 204; is "pmem is gone" "$(gone p)" yes
    is "plug a larger one" "$(api PUT /pmem/q "{\"id\":\"q\",\"path_on_host\":\"$T/q\",\"read_only\":true}")" 204
    settle 3
    is "guest reads the larger one" "$(run 'sha256sum < /dev/pmem0 | cut -d" " -f1')" "$(sum "$T/q")"
    is "force out an interface" "$(api DELETE /network-interfaces/eth1 '{"force":true}')" 204
    is "at once" "$([[ "$(api GET /vm/config)" == *eth1* ]] && echo no || echo yes)" yes
    settle 2
    is "the other interface lives on" "$(run 'ping -c 2 -i 0.2 -q 172.16.0.1 | grep -o "[0-9]* received"')" '2 received'

    is "save" "$(save)" 204
    local S=$D; kill -9 $VMM; wait $VMM 2>/dev/null; rm -f "$T/vsock"
    vmm again; is "load" "$(load "$S")" 204
    is "restored: root drive" "$(run 'echo 3 > /proc/sys/vm/drop_caches; ls /usr/bin | wc -l')" '[1-9]*'
    is "restored: plugged drive" "$(run 'dd if=/dev/vdb bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "$(sum "$T/b")"
    is "restored: pmem device" "$(run 'sha256sum < /dev/pmem0 | cut -d" " -f1')" "$(sum "$T/q")"
    is "restored: network" "$(run 'ping -c 2 -i 0.2 -q 172.16.0.1 | grep -o "[0-9]* received"')" '2 received'
    is "restored: plug" "$(drive c "$T/a" '')" 204
    settle 3
    is "restored: guest reads it" "$(run 'dd if=/dev/vdc bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "$(sum "$T/a")"
    is "restored: unplug" "$(api DELETE /drives/b)" 204; is "restored: it goes" "$(gone b)" yes
    is "restored: the rest lives on" "$(run 'dd if=/dev/vdc bs=1M count=1 iflag=direct 2>/dev/null | wc -c')" 1048576
}
vhost() { # a drive another process serves, plugged into a running guest
    if ! command -v qemu-storage-daemon > /dev/null; then echo "skip vhost: no qemu-storage-daemon"; return; fi
    vmm vhost --enable-pci; root
    serve() { # NAME FILE WRITABLE
        qemu-storage-daemon --blockdev driver=file,node-name=f,filename="$2",read-only=$([ $3 = on ] && echo off || echo on),locking=off \
            --export type=vhost-user-blk,id=e,addr.type=unix,addr.path="$T/$1.sock",node-name=f,writable=$3 & echo $! >> "$D/pids"
        for _ in $(seq 50); do [ -S "$T/$1.sock" ] && break; sleep 0.05; done
    }
    serve root "$G/ubuntu-24.04.squashfs" off; serve v "$T/v" on
    # A root drive served that way gives the guest memory that can be shared.
    api PUT /drives/root "{\"drive_id\":\"root\",\"socket\":\"$T/root.sock\",\"is_root_device\":true}" > /dev/null
    api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":256,"pcie_hotplug_ports":1}' > /dev/null
    is "vhost: start" "$(start)" 204
    is "vhost: plug" "$(api PUT /drives/v "{\"drive_id\":\"v\",\"socket\":\"$T/v.sock\",\"is_root_device\":false}")" 204
    settle 1
    is "vhost: guest reads it" "$(run 'dd if=/dev/vdb bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "$(sum "$T/v")"
    is "vhost: driver lets go and comes back" "$(run 'cd /sys/bus/virtio/drivers/virtio_blk; V=$(basename $(readlink -f /sys/block/vdb/device)); echo $V > unbind; echo $V > bind; cd; dd if=/dev/vdb bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "$(sum "$T/v")"
    is "vhost: unplug" "$(api DELETE /drives/v)" 204; is "vhost: it goes" "$(gone v)" yes
}
for part in ${PARTS:-refusals plug vhost}; do ($part; exit $FAILED) > "$T/out-$part" 2>&1 & P="${P:-} $!"; done
for p in $P; do wait $p || FAILED=1; done
cat "$T"/out-*
[ $FAILED = 0 ] || for f in "$T"/*/log; do echo "--- $f"; grep -av '^\[ ' "$f" | tail -8; done
exit $FAILED
