#!/bin/bash
# The block device's options: the io_uring engine, several queues, discard, block sizes and VMDK
# images. Guests run Ubuntu. Same images as tests/boot.sh.
set -u
cd "$(dirname "$0")/.."
G=${GUEST_DIR:-$HOME/.cache/firecracker-guest}
K=${KERNEL_VERSION:-6.1.188}
T=$(mktemp -d); trap 'kill $(cat "$T"/*/pids 2>/dev/null) 2>/dev/null; rm -rf "$T"' EXIT
FAILED=0
is() { if [[ "$2" == $3 ]]; then echo "ok   $1"; else echo "FAIL $1: got <$2>, want <$3>"; FAILED=1; fi; }
# In a microVM's own directory $D: api METHOD PATH [BODY], and run COMMAND at the guest's shell.
api() { curl -s -m 20 --unix-socket "$D/api" -X "$1" "http://localhost$2" ${3:+-d "$3"} -w '%{http_code}'; }
run() {
    local N; N=$(($(cat "$D/n" 2>/dev/null || echo 0) + 1)); echo $N > "$D/n"
    echo "echo beg''in$N; $1; echo; echo en''d$N" > "$D/in"
    for _ in $(seq 100); do grep -aq "^end$N" "$D/log" && break; sleep 0.1; done
    sed -n "/^begin$N/,/^end$N/p" "$D/log" | tr -d '\r' | sed '1d;$d' | sed '/^$/d'
}
vmm() { # NAME: starts a VMM with nothing configured
    D=$T/$1; mkdir "$D"; mkfifo "$D/in"; sleep 100 > "$D/in" & echo $! > "$D/pids"
    ${FC:-build/firecracker} --api-sock "$D/api" < "$D/in" > "$D/log" 2>&1 & VMM=$!; echo $VMM >> "$D/pids"
    for _ in $(seq 50); do [ -S "$D/api" ] && break; sleep 0.05; done
}
start() { # MACHINE: configures and starts it, and waits for the shell
    api PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"initrd_path\":\"$G/initramfs.cpio\",\"boot_args\":\"console=ttyS0 reboot=k panic=1\"}" > /dev/null
    api PUT /machine-config "$1" > /dev/null
    api PUT /actions '{"action_type":"InstanceStart"}'
    for _ in $(seq 100); do grep -aq BusyBox "$D/log" && break; sleep 0.1; done; sleep 0.3
}

drive() { api PUT "/drives/$1" "{\"drive_id\":\"$1\",\"path_on_host\":\"$2\",\"is_root_device\":false$3}"; }
start() { # starts what is configured plus an Ubuntu root drive, and waits for the shell
    api PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"boot_args\":\"console=ttyS0 reboot=k panic=1 quiet\"}" > /dev/null
    api PUT /drives/root "${ROOT:-{\"drive_id\":\"root\",\"path_on_host\":\"$G/ubuntu-24.04.squashfs\",\"is_root_device\":true,\"is_read_only\":true\}}" > /dev/null
    api PUT /actions '{"action_type":"InstanceStart"}'
    for _ in $(seq 200); do grep -aq 'root@ubuntu' "$D/log" && break; sleep 0.1; done; sleep 0.3
}
count() { api PUT /actions '{"action_type":"FlushMetrics"}' > /dev/null; python3 -I - "$D/metrics" "$1" "$2" <<'P'
import json, sys
print(sum(json.loads(l).get(sys.argv[2], {}).get(sys.argv[3], 0) for l in open(sys.argv[1]) if l.strip()))
P
}
metrics() { : > "$D/metrics"; api PUT /metrics "{\"metrics_path\":\"$D/metrics\"}" > /dev/null; }
save() { api PATCH /vm '{"state":"Paused"}' > /dev/null; api PUT /snapshot/create "{\"snapshot_path\":\"$D/state\",\"mem_file_path\":\"$D/memory\"}"; }
load() { api PUT /snapshot/load "{\"snapshot_path\":\"$1/state\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"$1/memory\"},\"resume_vm\":true}"; }
sum() { sha256sum "$@" | cut -d' ' -f1; }

async() { # the io_uring engine and several queues
    head -c 64M /dev/urandom > "$T/a"; cp "$T/a" "$T/b"; head -c 32M /dev/urandom > "$T/c"
    vmm async; metrics; api PUT /machine-config '{"vcpu_count":2,"mem_size_mib":512}' > /dev/null
    is "async: more queues than vCPUs are refused" "$(drive a "$T/a" ',"num_queues":3')" '*cannot exceed*400'
    is "async: two queues" "$(drive a "$T/a" ',"io_engine":"Async","num_queues":2,"cache_type":"Writeback"')" 204
    is "async: another drive" "$(drive b "$T/b" ',"io_engine":"Async","is_read_only":true')" 204
    is "async: fewer vCPUs are refused" "$(api PATCH /machine-config '{"vcpu_count":1}')" '*cannot exceed*400'
    is "async: start" "$(start)" 204
    is "async: guest uses both queues" "$(run 'ls /sys/block/vdb/mq | wc -l')" 2
    is "async: read" "$(run 'dd if=/dev/vdb bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "$(sum "$T/a")"
    is "async: read many at once" "$(run '(for i in $(seq 0 15); do dd if=/dev/vdc of=/tmp/p$i bs=64k skip=$((i*64)) count=64 iflag=direct 2>/dev/null & done; wait); cat $(seq -f /tmp/p%.0f 0 15) | sha256sum | cut -d" " -f1')" "$(sum "$T/a")"
    is "async: write and flush" "$(run 'head -c 20M /dev/urandom > /tmp/w; dd if=/tmp/w of=/dev/vdb bs=256k oflag=direct conv=fsync 2>/dev/null; sha256sum < /tmp/w | cut -d" " -f1')" "$(head -c 20M "$T/a" | sha256sum | cut -d' ' -f1)"
    is "async: a write to a read-only drive fails" "$(run 'dd if=/tmp/w of=/dev/vdc bs=4096 count=1 oflag=direct 2>&1 | grep -c "not permitted\|error"')" 1
    is "async: counted" "$(($(count block_a read_count) > 60 && $(count block_a write_count) > 70 && $(count block_a flush_count) > 0))" 1
    is "async: replace the file" "$(api PATCH /drives/b "{\"drive_id\":\"b\",\"path_on_host\":\"$T/c\"}")" 204
    is "async: guest reads the new one" "$(run 'sleep 0.3; blockdev --getsize64 /dev/vdc; dd if=/dev/vdc bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "33554432"$'\n'"$(sum "$T/c")"
    echo '(while true; do dd if=/dev/vdb bs=1M iflag=direct 2>/dev/null | sha256sum; done > /tmp/sums) & sleep 0' > "$D/in"; sleep 0.5
    local WANT; WANT=$(sum "$T/a")
    is "async: save while reading" "$(save)" 204
    is "async: resume" "$(api PATCH /vm '{"state":"Resumed"}')" 204
    is "async: reads carry on" "$(run 'sleep 1; sort -u /tmp/sums')" "$WANT  -"
    local S=$D; kill -9 $VMM; wait $VMM 2>/dev/null
    vmm async-again; is "async: load" "$(load "$S")" 204
    is "async: reads carry on there" "$(run 'sleep 1; sort -u /tmp/sums')" "$WANT  -"
}
discard() {
    head -c 32M /dev/urandom > "$T/d"; local BEFORE; BEFORE=$(du -k "$T/d" | cut -f1)
    vmm discard; api PUT /machine-config '{"vcpu_count":2,"mem_size_mib":256}' > /dev/null
    is "discard: refused with Async" "$(drive d "$T/d" ',"discard":true,"io_engine":"Async"')" '*discard*400'
    is "discard: refused when read-only" "$(drive d "$T/d" ',"discard":true,"is_read_only":true')" '*discard*400'
    is "discard: offer it" "$(drive d "$T/d" ',"discard":true,"blk_size":4096')" 204
    is "discard: a drive without it" "$(drive e "$T/d" ',"blk_size":4096,"topology":{"physical_block_exp":1,"alignment_offset":0,"min_io_size":2,"opt_io_size":16},"is_read_only":true')" 204
    is "discard: a bad block size is refused" "$(drive f "$T/d" ',"blk_size":1000')" '*blk_size*400'
    is "discard: start" "$(start)" 204
    is "discard: block sizes" "$(run 'cd /sys/block/vdb/queue; cat logical_block_size discard_granularity; cd ../../vdc/queue; cat logical_block_size physical_block_size minimum_io_size optimal_io_size discard_max_bytes' | tr '\n' ' ')" "4096 4096 4096 8192 8192 65536 0 "
    is "discard: free 16 MiB" "$(run 'blkdiscard -o 8M -l 16M /dev/vdb && echo done')" done
    is "discard: the host has it back" "$((BEFORE - $(du -k "$T/d" | cut -f1)))" 16384
    is "discard: it reads as zeros" "$(run 'dd if=/dev/vdb bs=1M skip=8 count=16 iflag=direct 2>/dev/null | tr -d "\0" | wc -c')" 0
}
vmdk() {
    mkdir "$T/v"; head -c 3M /dev/urandom > "$T/v/one"; head -c 2M /dev/urandom > "$T/v/two"
    printf '# Disk DescriptorFile\nversion=1\ncreateType="custom"\nRW 4096 FLAT "one" 2048\nRW 2048 ZERO\nRDONLY 4096 FLAT "two" 0\n' > "$T/v/disk.vmdk"
    printf '# Disk DescriptorFile\nversion=1\nRW 8 FLAT "../a" 0\n' > "$T/v/outside.vmdk"
    vmm vmdk; api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":256}' > /dev/null
    is "vmdk: refused when writable" "$(drive v "$T/v/disk.vmdk" ',"image_format":"Vmdk"')" '*is_read_only*400'
    is "vmdk: open one" "$(drive v "$T/v/disk.vmdk" ',"image_format":"Vmdk","is_read_only":true')" 204
    is "vmdk: start" "$(start)" 204
    is "vmdk: guest reads all of it" "$(run 'dd if=/dev/vdb bs=300k 2>/dev/null | sha256sum | cut -d" " -f1')" "$( (tail -c 2M "$T/v/one"; head -c 1M /dev/zero; cat "$T/v/two") | sha256sum | cut -d' ' -f1)"
    is "vmdk: it cannot be replaced" "$(api PATCH /drives/v "{\"drive_id\":\"v\",\"path_on_host\":\"$T/d\"}")" '*VMDK*400'
    if command -v qemu-img > /dev/null; then
        qemu-img create -q -f vmdk -o subformat=monolithicFlat "$T/v/q.vmdk" 8M; cp "$T/v/one" "$T/v/part"; dd if="$T/v/part" of="$T/v/q-flat.vmdk" conv=notrunc 2>/dev/null
        vmm vmdk-qemu; api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":256}' > /dev/null
        drive v "$T/v/q.vmdk" ',"image_format":"Vmdk","is_read_only":true' > /dev/null
        is "vmdk: start with one made by QEMU" "$(start)" 204
        is "vmdk: guest reads it" "$(run 'sha256sum /dev/vdb | cut -d" " -f1')" "$(sum "$T/v/q-flat.vmdk")"
    fi
    vmm vmdk-bad; drive v "$T/v/outside.vmdk" ',"image_format":"Vmdk","is_read_only":true' > /dev/null
    is "vmdk: files elsewhere are refused" "$(start 2>&1)" '*directory of the descriptor*400'
}
vhost() {
    if ! command -v qemu-storage-daemon > /dev/null; then echo "skip vhost: no qemu-storage-daemon"; return; fi
    head -c 32M /dev/urandom > "$T/h"
    serve() { # NAME FILE WRITABLE
        qemu-storage-daemon --blockdev driver=file,node-name=f,filename="$2",read-only=$([ $3 = on ] && echo off || echo on),locking=off \
            --export type=vhost-user-blk,id=e,addr.type=unix,addr.path="$T/$1.sock",node-name=f,writable=$3 & echo $! >> "$D/pids"
        for _ in $(seq 50); do [ -S "$T/$1.sock" ] && break; sleep 0.05; done
    }
    vmm vhost; serve root "$G/ubuntu-24.04.squashfs" off; serve data "$T/h" on
    metrics; api PUT /machine-config '{"vcpu_count":2,"mem_size_mib":512}' > /dev/null
    is "vhost: other fields are refused" "$(api PUT /drives/h "{\"drive_id\":\"h\",\"socket\":\"$T/data.sock\",\"is_root_device\":false,\"is_read_only\":true}")" '*400'
    is "vhost: data drive" "$(api PUT /drives/h "{\"drive_id\":\"h\",\"socket\":\"$T/data.sock\",\"is_root_device\":false,\"cache_type\":\"Writeback\"}")" 204
    ROOT="{\"drive_id\":\"root\",\"socket\":\"$T/root.sock\",\"is_root_device\":true}"
    is "vhost: start with both drives served elsewhere" "$(start)" 204
    is "vhost: root is read-only" "$(run 'cat /sys/block/vda/ro')" 1
    is "vhost: read" "$(run 'dd if=/dev/vdb bs=1M iflag=direct 2>/dev/null | sha256sum | cut -d" " -f1')" "$(sum "$T/h")"
    is "vhost: write" "$(run 'head -c 8M /dev/urandom > /tmp/w; dd if=/tmp/w of=/dev/vdb bs=256k oflag=direct conv=fsync 2>/dev/null; sha256sum < /tmp/w | cut -d" " -f1')" "$(head -c 8M "$T/h" | sha256sum | cut -d' ' -f1)"
    is "vhost: read the configuration again" "$(api PATCH /drives/h '{"drive_id":"h"}')" 204
    is "vhost: guest lives on" "$(run 'blockdev --getsize64 /dev/vdb')" 33554432
    is "vhost: timed" "$(($(count vhost_user_block_h activate_time_us) > 0))" 1
    is "vhost: a snapshot is refused" "$(save)" '*vhost-user*400'
}
for part in async discard vmdk vhost; do ($part; exit $FAILED) > "$T/out-$part" 2>&1 & P="${P:-} $!"; done
for p in $P; do wait $p || FAILED=1; done
cat "$T"/out-*
[ $FAILED = 0 ] || for f in "$T"/*/log; do echo "--- $f"; grep -av '^\[ ' "$f" | tail -8; done
exit $FAILED
