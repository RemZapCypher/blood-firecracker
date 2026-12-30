#!/bin/bash
# Saves a running guest and restores it several ways, checking that it carries on. Runs in its own
# user and network namespace. Same images as tests/boot.sh.
set -u
[ -n "${IN_NS:-}" ] || IN_NS=1 exec unshare -Urn "$0"
cd "$(dirname "$0")/.."
G=${GUEST_DIR:-$HOME/.cache/firecracker-guest}
K=${KERNEL_VERSION:-6.1.188}
T=$(mktemp -d); trap 'kill $VMM $HOLD $SERVER 2>/dev/null; rm -rf "$T"' EXIT
VMM=; HOLD=; SERVER=; FAILED=0; LOG=$T/log0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1: $2"; FAILED=1; }
is() { if [[ "$2" == $3 ]]; then ok "$1"; else bad "$1" "got <$2>, want <$3>"; fi; }
api() { curl -s -m 20 --unix-socket "$T/api" -X "$1" "http://localhost$2" ${3:+-d "$3"} -w '%{http_code}'; }
run() {
    local N; N=$(($(cat "$T/n" 2>/dev/null || echo 0) + 1)); echo $N > "$T/n"
    echo "echo beg''in$N; $1; echo; echo en''d$N" > "$T/in"
    for _ in $(seq 100); do kill -0 $VMM 2>/dev/null || break; grep -aq "^end$N" "$LOG" && break; sleep 0.1; done
    sed -n "/^begin$N/,/^end$N/p" "$LOG" | tr -d '\r' | sed '1d;$d'
}
# vmm NAME: starts a fresh process, logging to a file of that name.
vmm() {
    LOG=$T/$1; rm -f "$T/api" "$T/v"
    ${FC:-build/firecracker} --id test --api-sock "$T/api" < "$T/in" > "$LOG" 2>&1 & VMM=$!
    for _ in $(seq 50); do [ -S "$T/api" ] && break; sleep 0.05; done
}
end() { kill -9 $VMM; wait $VMM 2>/dev/null; }
# alive NAME: the restored guest still has its memory, network, disk, vsock, and time.
alive() {
    is "$1: memory" "$(run 'cat /tmp/mark; sha256sum < /tmp/blob')" "$MARK"$'\n'"$SUM"
    is "$1: network" "$(ping -c 3 -i 0.2 -W 2 172.16.0.2 | grep -c 'bytes from')" 3
    is "$1: drive" "$(run 'dd if=/dev/vdb bs=1M count=1 iflag=direct 2>/dev/null | sha256sum')" "$DISK"
    socat -u "OPEN:$T/one" "UNIX-LISTEN:$T/v_52" 2>/dev/null & SERVER=$!
    is "$1: vsock" "$(run 'socat -u VSOCK-CONNECT:2:52 - | sha256sum')" "$DISK"
    kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; rm -f "$T/v_52"
    is "$1: timers on both vCPUs" "$(run 'for c in 0 1; do taskset -c $c sleep 0.3 && echo $c; done')" $'0\n1'
}

ip link set lo up
for t in tap0 tap1; do ip tuntap add $t mode tap; done
ip addr add 172.16.0.1/30 dev tap0; ip link set tap0 up
head -c 32M /dev/urandom > "$T/a.img"; cp "$T/a.img" "$T/c.img"
head -c 1M "$T/a.img" > "$T/one"
DISK=$(cat "$T/one" | sha256sum)
mkfifo "$T/in"; sleep 600 > "$T/in" & HOLD=$!
cat > "$T/vm.json" <<J
{"boot-source":{"kernel_image_path":"$G/vmlinux-$K","boot_args":"console=ttyS0 reboot=k panic=1 clocksource=kvm-clock"},
 "machine-config":{"vcpu_count":2,"mem_size_mib":512,"track_dirty_pages":true},
 "drives":[{"drive_id":"root","path_on_host":"$G/ubuntu-24.04.squashfs","is_root_device":true,"is_read_only":true},
           {"drive_id":"data","path_on_host":"$T/a.img","is_root_device":false}],
 "network-interfaces":[{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:AC:10:00:02"}],
 "vsock":{"guest_cid":3,"uds_path":"$T/v"},"entropy":{},
 "balloon":{"amount_mib":0,"deflate_on_oom":true,"stats_polling_interval_s":1}}
J
${FC:-build/firecracker} --id test --api-sock "$T/api" --config-file "$T/vm.json" < "$T/in" > "$LOG" 2>&1 & VMM=$!
for _ in $(seq 150); do kill -0 $VMM 2>/dev/null || break; grep -aq 'root@ubuntu' "$LOG" && break; sleep 0.1; done; sleep 0.5
MARK=before
SUM=$(run "echo $MARK > /tmp/mark; head -c 20000000 /dev/urandom > /tmp/blob; sha256sum < /tmp/blob")
UP=$(run 'cut -d" " -f1 /proc/uptime')
full="{\"snapshot_path\":\"$T/s1\",\"mem_file_path\":\"$T/m1\"}"
is "a running guest is not saved" "$(api PUT /snapshot/create "$full")" '*400'
api PATCH /vm '{"state":"Paused"}' > /dev/null
is "full snapshot" "$(api PUT /snapshot/create "$full")" 204
is "memory file size" "$(stat -c %s "$T/m1")" 536870912
api PATCH /vm '{"state":"Resumed"}' > /dev/null
alive "saved guest"
MARK=after; run "echo $MARK > /tmp/mark" > /dev/null
api PATCH /vm '{"state":"Paused"}' > /dev/null
is "diff snapshot" "$(api PUT /snapshot/create "{\"snapshot_type\":\"Diff\",\"snapshot_path\":\"$T/s2\",\"mem_file_path\":\"$T/d2\"}")" 204
echo "     diff holds $(du -m "$T/d2" | cut -f1) MiB of $(du -m --apparent-size "$T/d2" | cut -f1)"
is "a diff is smaller than memory" "$(($(du -m "$T/d2" | cut -f1) < 400))" 1
end

cp "$T/m1" "$T/m2"
# Lay the diff's data over the full snapshot's memory.
python3 -I - "$T/d2" "$T/m2" <<'P'
import os, sys
d, m = os.open(sys.argv[1], os.O_RDONLY), os.open(sys.argv[2], os.O_WRONLY)
end, at = os.fstat(d).st_size, 0
while at < end:
    try: at = os.lseek(d, at, os.SEEK_DATA)
    except OSError: break
    stop = os.lseek(d, at, os.SEEK_HOLE)
    while at < stop:
        b = os.pread(d, min(1 << 20, stop - at), at); os.pwrite(m, b, at); at += len(b)
P

MARK=before; vmm log1
is "both memory fields are refused" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/s1\",\"mem_file_path\":\"$T/m1\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"x\"}}")" '*exclusively*400'
is "a missing snapshot is refused" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/none\",\"mem_file_path\":\"$T/m1\"}")" '*400'
wait $VMM; vmm log1
{ head -c 3000 "$T/s1"; printf X; tail -c +3002 "$T/s1"; } > "$T/broken"
is "a damaged snapshot is refused" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/broken\",\"mem_file_path\":\"$T/m1\"}")" '*checksum*400'
wait $VMM; is "a failed load ends the process" $? 1; vmm log1
is "load paused" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/s1\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"$T/m1\"},\"track_dirty_pages\":true}")" 204
is "it is paused" "$(api GET /)" '*"state":"Paused"*200'
# The guest must not see the time it spends restored but paused, not even in a snapshot of it.
is "save it again before it runs" "$(api PUT /snapshot/create "{\"snapshot_path\":\"$T/s4\",\"mem_file_path\":\"$T/m4\"}")" 204
sleep 0.7; api PATCH /vm '{"state":"Resumed"}' > /dev/null
echo "     uptime $UP when saved, $(run 'cut -d" " -f1 /proc/uptime') after 0.7 s restored and paused"
is "paused time is hidden" "$(up=$(run 'cut -d" " -f1 /proc/uptime'); echo "$up - $UP < 1.0" | bc)" 1
is "clock source" "$(run 'cat /sys/devices/system/clocksource/clocksource0/current_clocksource')" kvm-clock
alive "restored from full"
is "new generation reaches the guest" "$(run 'dmesg | grep -ci "crng reseeded due to virtual machine fork"')" '[1-9]*'
is "the balloon still reports" "$(sleep 1.2; api GET /balloon/statistics)" '*total_memory*200'
MARK=again; run "echo $MARK > /tmp/mark" > /dev/null
api PATCH /vm '{"state":"Paused"}' > /dev/null
is "diff over the file it runs from" "$(api PUT /snapshot/create "{\"snapshot_type\":\"Diff\",\"snapshot_path\":\"$T/s3\",\"mem_file_path\":\"$T/m1\"}")" 204
end; vmm log2
is "load that and resume" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/s3\",\"mem_file_path\":\"$T/m1\",\"resume_vm\":true}")" 204
alive "restored from its own diff"
end

MARK=before; vmm log5
is "load the second-hand snapshot" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/s4\",\"mem_file_path\":\"$T/m4\",\"resume_vm\":true}")" 204
is "its time carried over" "$(up=$(run 'cut -d" " -f1 /proc/uptime'); echo "$up - $UP < 1.0" | bc)" 1
alive "second-hand snapshot"
end

ip addr del 172.16.0.1/30 dev tap0; ip addr add 172.16.0.1/30 dev tap1; ip link set tap1 up
rm "$T/a.img"; cp "$T/c.img" "$T/a.img"; MARK=after; vmm log3
is "load with overrides" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/s2\",\"mem_file_path\":\"$T/m2\",\"resume_vm\":true,\"clock_realtime\":true,
 \"network_overrides\":[{\"iface_id\":\"eth0\",\"host_dev_name\":\"tap1\"}],\"drive_overrides\":[{\"drive_id\":\"data\",\"path_on_host\":\"$T/c.img\"}],
 \"vsock_override\":{\"uds_path\":\"$T/v\"}}")" 204
alive "merged diff, overrides"
is "the wall clock caught up" "$(d=$(($(date +%s) - $(run 'date +%s'))); echo $((d > -2 && d < 3)))" 1
end

if [ -w /dev/userfaultfd ]; then
    python3 -I tests/support/uffd.py "$T/uffd" "$T/m2" > "$T/faults" 2>&1 & U=$!
    for _ in $(seq 50); do [ -S "$T/uffd" ] && break; sleep 0.05; done
    vmm log4
    is "load through a page fault handler" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/s2\",\"mem_backend\":{\"backend_type\":\"Uffd\",\"backend_path\":\"$T/uffd\"},\"resume_vm\":true,
 \"network_overrides\":[{\"iface_id\":\"eth0\",\"host_dev_name\":\"tap1\"}]}")" 204
    alive "page fault handler"
    end; kill $U; wait $U 2>/dev/null; is "faults served" "$(cat "$T/faults")" '[1-9][0-9][0-9]*'
else echo "skip page fault handler: /dev/userfaultfd is not writable"; fi
[ $FAILED = 0 ] || for f in "$T"/log?; do echo "--- ${f##*/}"; grep -av '^\[ ' "$f" | tail -12; done
exit $FAILED
