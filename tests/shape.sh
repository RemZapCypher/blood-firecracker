#!/bin/bash
# What a guest is made of: CPU templates, huge pages, and memory shared with another process. Small
# guests that run from the initramfs. Same images as tests/boot.sh.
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

vmm cpu
is "a broken template is refused" "$(api PUT /cpu-config '{"cpuid_modifiers":[{"leaf":"0x7","subleaf":"0x0","flags":1,"modifiers":[{"register":"ebx","bitmap":"0b2"}]}]}')" '*unknown character*400'
is "custom template" "$(api PUT /cpu-config '{"kvm_capabilities":["!56","55"],
 "cpuid_modifiers":[{"leaf":"0x7","subleaf":"0x0","flags":1,"modifiers":[{"register":"ebx","bitmap":"0bxxxxxxxxxxxxxxxxxxxxxxxxxx0xxxxx"}]}]}')" 204
is "start with it" "$(start '{"vcpu_count":1,"mem_size_mib":128}')" '*'
is "a PUT of the machine takes it away" "$(api GET /vm/config | grep -c cpu-config)" 0

vmm avx; api PUT /machine-config '{"vcpu_count":2,"mem_size_mib":128}' > /dev/null
api PUT /cpu-config '{"cpuid_modifiers":[{"leaf":"0x7","subleaf":"0x0","flags":1,"modifiers":[{"register":"ebx","bitmap":"0bxxxxxxxxxxxxxxxxxxxxxxxxxx0xxxxx"}]}],
 "msr_modifiers":[{"addr":"0x10a","bitmap":"0bxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx0"}]}' > /dev/null
api PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"initrd_path\":\"$G/initramfs.cpio\",\"boot_args\":\"console=ttyS0 reboot=k panic=1\"}" > /dev/null
is "start a templated guest" "$(api PUT /actions '{"action_type":"InstanceStart"}')" 204
for _ in $(seq 100); do grep -aq BusyBox "$D/log" && break; sleep 0.1; done; sleep 0.3
run 'mount -t proc p /proc; mount -t sysfs s /sys' > /dev/null
is "the template hides AVX2 on each vCPU" "$(run 'grep -cw avx /proc/cpuinfo; grep -cw avx2 /proc/cpuinfo' | tr '\n' ' ')" "2 0 "
if grep -q '^Not affected' /sys/devices/system/cpu/vulnerabilities/meltdown; then
    is "the template changes an MSR" "$(run 'cat /sys/devices/system/cpu/vulnerabilities/meltdown')" 'Mitigation: PTI'
fi

vmm static
is "a static template for another CPU is refused" "$(start '{"vcpu_count":1,"mem_size_mib":128,"cpu_template":"T2A"}')" '*Invalid CPU template*400'
is "an unknown static template is refused" "$(api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":128,"cpu_template":"T9"}')" '*400'
is "odd memory on huge pages is refused" "$(api PUT /machine-config '{"vcpu_count":1,"mem_size_mib":127,"huge_pages":"2M"}')" '*400'

vmm thp
is "transparent huge pages" "$(start '{"vcpu_count":1,"mem_size_mib":256,"huge_pages":"Transparent"}')" 204
is "the host uses them" "$(awk '/AnonHugePages/ {print ($2 >= 2048)}' /proc/$VMM/smaps_rollup)" 1

if [ "$(cat /proc/sys/vm/nr_hugepages)" -ge 64 ]; then
    vmm huge; is "hugetlbfs pages" "$(start '{"vcpu_count":1,"mem_size_mib":128,"huge_pages":"2M"}')" 204
    is "guest runs on them" "$(run 'echo alive')" alive
else
    vmm huge; is "hugetlbfs without reserved pages is refused" "$(start '{"vcpu_count":1,"mem_size_mib":128,"huge_pages":"2M"}')" '*cannot map guest memory*400'
fi

vmm shared
python3 -I - "$D/peer" > "$D/found" 2>&1 <<'P' &
import json, mmap, os, signal, socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(1); c, _ = s.accept()
text, fds, _, _ = socket.recv_fds(c, 65536, 4)
size = sum(r["size"] for r in json.loads(text))
print(len(fds), os.fstat(fds[0]).st_size == size, flush=True)
m = mmap.mmap(fds[0], 0)
signal.sigwait([signal.SIGUSR1]) if signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGUSR1]) is not None else None
print(m.find(b"seen-from-outside") >= 0, flush=True)
P
PEER=$!; echo $PEER >> "$D/pids"; for _ in $(seq 50); do [ -S "$D/peer" ] && break; sleep 0.05; done
is "memory shared at boot" "$(start "{\"vcpu_count\":2,\"mem_size_mib\":128,\"track_dirty_pages\":true,\"mem_backend\":{\"backend_type\":\"SharedMemfd\",\"backend_path\":\"$D/peer\"}}")" 204
run 'echo seen-from-out""side > /mark; cat /mark' > /dev/null
kill -USR1 $PEER; wait $PEER
is "the peer reads the guest's memory" "$(tr '\n' ' ' < "$D/found")" '1 True True '
api PATCH /vm '{"state":"Paused"}' > /dev/null
is "save it" "$(api PUT /snapshot/create "{\"snapshot_path\":\"$D/state\",\"mem_file_path\":\"$D/memory\"}")" 204
S=$D
if [ -w /dev/userfaultfd ]; then
    vmm again
    python3 -I tests/support/uffd.py "$D/peer" "$S/memory" > "$D/faults" 2>&1 & U=$!; echo $U >> "$D/pids"
    for _ in $(seq 50); do [ -S "$D/peer" ] && break; sleep 0.05; done
    is "load into shared memory" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$S/state\",\"mem_backend\":{\"backend_type\":\"SharedMemfd\",\"backend_path\":\"$D/peer\"},\"resume_vm\":true}")" 204
    is "it runs on" "$(run 'cat /mark')" seen-from-outside
    is "the configuration names the backend" "$(api GET /machine-config)" '*"backend_type":"SharedMemfd"*200'
else echo "skip page fault handler: /dev/userfaultfd is not writable"; fi
[ $FAILED = 0 ] || for f in "$T"/*/log; do echo "--- $f"; grep -av '^\[ ' "$f" | tail -8; done
exit $FAILED
