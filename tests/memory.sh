#!/bin/bash
# Memory that comes and goes while a guest runs: pmem devices, memory hotplug, free page hinting and
# reporting. Small guests that run from the initramfs. Same images as tests/boot.sh.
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

ARGS="console=ttyS0 reboot=k panic=1 memhp_default_state=online_movable"
start() { # starts what is configured, and waits for the shell
    api PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"initrd_path\":\"$G/initramfs.cpio\",\"boot_args\":\"$ARGS\"}" > /dev/null
    api PUT /actions '{"action_type":"InstanceStart"}'
    wait_shell
    run 'mount -t proc p /proc; mount -t sysfs s /sys; mount -t devtmpfs d /dev' > /dev/null
}
wait_shell() { for _ in $(seq 100); do grep -aq BusyBox "$D/log" && break; sleep 0.1; done; sleep 0.3; }
# until COMMAND PATTERN: waits up to 10 s for the output to match, and prints the last of it.
until_is() { local got; for _ in $(seq 50); do got=$(eval "$1"); [[ "$got" == $2 ]] && break; sleep 0.2; done; echo "$got"; }
resident() { awk '/^Rss/ {print int($2 / 1024)}' /proc/$VMM/smaps_rollup; }
count() { api PUT /actions '{"action_type":"FlushMetrics"}' > /dev/null; python3 -I - "$D/metrics" "$1" "$2" <<'P'
import json, sys
print(sum(json.loads(l).get(sys.argv[2], {}).get(sys.argv[3], 0) for l in open(sys.argv[1]) if l.strip()))
P
}
save() { api PATCH /vm '{"state":"Paused"}' > /dev/null; api PUT /snapshot/create "{\"snapshot_type\":\"${1:-Full}\",\"snapshot_path\":\"$D/state\",\"mem_file_path\":\"$D/memory\"}"; }
load() { # FROM EXTRA
    api PUT /snapshot/load "{\"snapshot_path\":\"$1/state\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"$1/memory\"},\"resume_vm\":true$2}"
}

# --- pmem ---
head -c 3M /dev/urandom > "$T/disk"; cp "$T/disk" "$T/ro"; SUM=$(sha256sum < "$T/disk")
vmm pmem; api PUT /machine-config '{"vcpu_count":2,"mem_size_mib":128}' > /dev/null
: > "$D/metrics"; api PUT /metrics "{\"metrics_path\":\"$D/metrics\"}" > /dev/null
is "pmem without a file" "$(api PUT /pmem/a "{\"id\":\"a\",\"path_on_host\":\"$T/disk\"}"; api PUT /pmem/b '{"id":"c","path_on_host":"x"}')" '204*400'
is "read-only pmem" "$(api PUT /pmem/b "{\"id\":\"b\",\"path_on_host\":\"$T/ro\",\"read_only\":true}")" 204
is "it is in the configuration" "$(api GET /vm/config)" '*"pmem":\[{"id":"a"*"read_only":true*200'
is "start with pmem" "$(start)" 204
is "guest sees the file, filled up to 2 MiB" "$(run 'cat /sys/block/pmem0/size; head -c 3145728 /dev/pmem0 | sha256sum')" $'8192\n'"$SUM"
run 'yes marked | head -c 1048576 | dd of=/dev/pmem0 bs=4096 conv=fsync 2>/dev/null; sync' > /dev/null
is "writes reach the file" "$(head -c 1048576 "$T/disk" | sha256sum)" "$(yes marked | head -c 1048576 | sha256sum)"
is "flushes are counted" "$(($(count pmem_a queue_event_count) > 0))" 1
run 'echo x | dd of=/dev/pmem1 conv=fsync 2>/dev/null' > /dev/null
is "a read-only file keeps its content" "$(sha256sum < "$T/ro")" "$SUM"
is "change its rate limit" "$(api PATCH /pmem/a '{"id":"a","rate_limiter":{"ops":{"size":1,"refill_time":1000}}}')" 204
is "flushes still end" "$(run 'for i in 1 2 3; do echo $i | dd of=/dev/pmem0 conv=fsync 2>/dev/null; done; echo done')" done
is "save it" "$(save)" 204
S=$D; SUM=$(sha256sum < "$T/disk"); cp "$T/disk" "$T/moved"; truncate -s 5M "$T/large"
kill -9 $VMM; wait $VMM 2>/dev/null
vmm pmem-large; is "a file of another size is refused" "$(load "$S" ",\"pmem_overrides\":[{\"id\":\"a\",\"path_on_host\":\"$T/large\"}]")" '*size*400'
vmm pmem-moved; is "load it with the file elsewhere" "$(load "$S" ",\"pmem_overrides\":[{\"id\":\"a\",\"path_on_host\":\"$T/moved\"}]")" 204
is "guest reads it on" "$(run 'echo 1 > /proc/sys/kernel/printk; echo 3 > /proc/sys/vm/drop_caches; head -c 3145728 /dev/pmem0 | sha256sum')" "$SUM"
run 'echo again | dd of=/dev/pmem0 conv=fsync 2>/dev/null' > /dev/null
is "and writes to the new file" "$(head -c 5 "$T/moved") $(head -c 5 "$T/disk")" "again 3*"

vmm pmem-root
api PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"boot_args\":\"console=ttyS0 reboot=k panic=1 init=/bin/sh\"}" > /dev/null
api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":256}' > /dev/null
is "root on pmem" "$(api PUT /pmem/r "{\"id\":\"r\",\"path_on_host\":\"$G/ubuntu-24.04.squashfs\",\"root_device\":true,\"read_only\":true}")" 204
is "a second root is refused" "$(api PUT /drives/d "{\"drive_id\":\"d\",\"path_on_host\":\"$T/disk\",\"is_root_device\":true}")" '*root pmem*400'
api PUT /actions '{"action_type":"InstanceStart"}' > /dev/null
for _ in $(seq 100); do grep -aq 'Run /bin/sh' "$D/log" && break; sleep 0.1; done; sleep 0.5
is "guest runs from it" "$(run '. /etc/os-release; echo $ID')" '*ubuntu*'

# --- hotplug ---
vmm hot; api PUT /machine-config '{"vcpu_count":2,"mem_size_mib":128,"track_dirty_pages":true}' > /dev/null
: > "$D/metrics"; api PUT /metrics "{\"metrics_path\":\"$D/metrics\"}" > /dev/null
is "a bad size is refused" "$(api PUT /hotplug/memory '{"total_size_mib":100}')" '*slot size*400'
is "hotplug region" "$(api PUT /hotplug/memory '{"total_size_mib":1024}')" 204
is "start with it" "$(start)" 204
total() { run "awk '/MemTotal/ {print int(\$2 / 1024)}' /proc/meminfo"; }
BEFORE=$(total)
status() { api GET /hotplug/memory; }
is "nothing is plugged" "$(status)" '*"plugged_size_mib":0,"requested_size_mib":0}200'
is "an odd size is refused" "$(api PATCH /hotplug/memory '{"requested_size_mib":3}')" '*400'
is "ask for 512 MiB" "$(api PATCH /hotplug/memory '{"requested_size_mib":512}')" 204
is "guest plugs it" "$(until_is status '*"plugged_size_mib":512,*')" '*"plugged_size_mib":512,*'
is "guest has it" "$(($(until_is total '6*') - BEFORE))" 512
SUM=$(run 'mkdir -p /big; mount -t tmpfs -o size=400m t /big; dd if=/dev/urandom of=/big/blob bs=1M count=300 2>/dev/null; sha256sum < /big/blob')
is "guest uses it" "$SUM" '*-'
is "save it" "$(save)" 204
is "resume" "$(api PATCH /vm '{"state":"Resumed"}')" 204
run 'echo later > /big/mark' > /dev/null
is "save the difference" "$(save Diff)" 204
S=$D; kill -9 $VMM; wait $VMM 2>/dev/null
vmm hot-again; : > "$D/metrics"
is "load it" "$(load "$S" "")" 204
is "plugged memory is all there" "$(run 'cat /big/mark; sha256sum < /big/blob')" $'later\n'"$SUM"
is "status is too" "$(status)" '*"plugged_size_mib":512,"requested_size_mib":512}200'
is "ask for all of it back" "$(run 'umount /big' > /dev/null; api PATCH /hotplug/memory '{"requested_size_mib":0}')" 204
is "guest unplugs it" "$(until_is status '*"plugged_size_mib":0,*')" '*"plugged_size_mib":0,*'
is "the host has it back" "$(($(resident) < 200))" 1
is "plug some again" "$(api PATCH /hotplug/memory '{"requested_size_mib":128}'; until_is status '*"plugged_size_mib":128,*')" '204*"plugged_size_mib":128,*'

# --- hinting and reporting ---
vmm hint; api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":512}' > /dev/null
: > "$D/metrics"; api PUT /metrics "{\"metrics_path\":\"$D/metrics\"}" > /dev/null
api PUT /balloon '{"amount_mib":0,"deflate_on_oom":true,"free_page_hinting":true}' > /dev/null
is "start with hinting" "$(start)" 204
FILL='mkdir -p /big; mount -t tmpfs -o size=400m t /big; dd if=/dev/zero of=/big/blob bs=1M count=300 2>/dev/null; umount /big'
run "$FILL" > /dev/null; HAD=$(resident)
is "hinting run" "$(api PATCH /balloon/hinting/start)" 204
is "it ends by itself" "$(until_is 'api GET /balloon/hinting/status' '{"host_cmd":1,*')" '{"host_cmd":1,"guest_cmd":*}200'
is "it frees memory" "$((HAD - $(resident) > 200))" 1
is "it is counted" "$(($(count balloon free_page_hint_freed) > 200000000))" 1
is "a run without an end" "$(api PATCH /balloon/hinting/start '{"acknowledge_on_stop":false}'; until_is 'api GET /balloon/hinting/status' '*"guest_cmd":[01]}*')" '204{"host_cmd":3,"guest_cmd":[01]}200'
is "stop it" "$(api PATCH /balloon/hinting/stop; api GET /balloon/hinting/status)" '204{"host_cmd":1,*200'
is "guest lives on" "$(run 'echo alive')" alive

vmm report; api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":512}' > /dev/null
: > "$D/metrics"; api PUT /metrics "{\"metrics_path\":\"$D/metrics\"}" > /dev/null
api PUT /balloon '{"amount_mib":0,"deflate_on_oom":true,"free_page_reporting":true,"stats_polling_interval_s":1}' > /dev/null
is "start with reporting" "$(start)" 204
is "hinting is off" "$(api PATCH /balloon/hinting/start)" '*400'
run "$FILL" > /dev/null
is "freed memory comes back by itself" "$(until_is 'echo $(($(resident) < 200))' 1)" 1
is "it is counted" "$(($(count balloon free_page_report_freed) > 200000000))" 1
is "statistics still work" "$(until_is 'api GET /balloon/statistics' '*total_memory*200')" '*"total_memory"*200'
[ $FAILED = 0 ] || for f in "$T"/*/log; do echo "--- $f"; grep -av '^\[ ' "$f" | tail -8; done
exit $FAILED
