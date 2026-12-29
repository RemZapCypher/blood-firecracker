#!/bin/sh
# What tests/arm.sh runs as root on the emulated aarch64 host, in a directory with `firecracker`,
# the kernel `Image` and the guest's `initrd`. Needs only busybox, curl and socat.
# SHOW=1 prints the guest's log after a failure.
T=/tmp/t; mkdir -p $T; VMM=; FAILED=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1: $2"; FAILED=1; }
is() { case "$2" in $3) ok "$1";; *) bad "$1" "got <$2>, want <$3>"; [ -n "$SHOW" ] && { tail -20 $LOG; cat $T/dump_stripped.json; };; esac; }
api() { curl -s -m 60 --unix-socket $T/api -X $1 "http://localhost$2" ${3:+-d "$3"} -w '%{http_code}'; }
N=0
# say COMMAND: runs it in the guest; its output is in $OUT.
say() {
    N=$((N + 1)); echo "echo beg''in$N; $1; echo; echo en''d$N" > $T/in
    for _ in $(seq 300); do kill -0 $VMM 2>/dev/null || break; grep -aq "^end$N" $LOG && break; sleep 0.1; done
    OUT=$(sed -n "/^begin$N/,/^end$N/p" $LOG | tr -d '\r' | sed '1d;$d;/^\[ /d' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}')
}
check() { say "$2"; is "$1" "$OUT" "$3"; }
vmm() { LOG=$T/$1; shift; rm -f $T/api $T/v; ./firecracker --id test --api-sock $T/api "$@" < $T/in > $LOG 2>&1 & VMM=$!; for _ in $(seq 100); do [ -S $T/api ] && break; sleep 0.05; done; }
up() { for _ in $(seq 600); do kill -0 $VMM 2>/dev/null || break; grep -aq 'GUEST-UP' $LOG && return; sleep 0.1; done; tail -30 $LOG; bad boot "no shell"; }
end() { kill -9 $VMM; wait $VMM 2>/dev/null; }

ip link set lo up
for t in tap0 tap1; do tunctl -t $t > /dev/null; done
ip addr add 172.16.0.1/30 dev tap0; ip link set tap0 up
head -c 8388608 /dev/urandom > $T/a.img; head -c 4194304 /dev/urandom > $T/p.img
DISK=$(head -c 1048576 $T/a.img | sha256sum); PMEM=$(sha256sum < $T/p.img)
mkfifo $T/in; sleep 6000 > $T/in &

config() { cat > $T/$1.json <<J
{"boot-source":{"kernel_image_path":"Image","initrd_path":"initrd","boot_args":"console=ttyS0 reboot=k panic=1 quiet"},
 "machine-config":{"vcpu_count":2,"mem_size_mib":256,"track_dirty_pages":true},
 "drives":[{"drive_id":"data","path_on_host":"$T/a.img","is_root_device":false}],
 "network-interfaces":[{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:AC:10:00:02"}],
 "vsock":{"guest_cid":3,"uds_path":"$T/v"},"entropy":{},
 "balloon":{"amount_mib":0,"deflate_on_oom":true,"stats_polling_interval_s":1},
 "pmem":[{"id":"pm","path_on_host":"$T/p.img","root_device":false,"read_only":false}]}
J
}
devices() {
    check "$1: drive" 'head -c 1048576 /dev/vda | sha256sum' "$DISK"
    check "$1: a write to the drive" 'echo written | dd of=/dev/vda bs=512 seek=8000 conv=sync 2>/dev/null; sync; dd if=/dev/vda bs=512 skip=8000 count=1 iflag=direct 2>/dev/null | head -c 7' written
    is "$1: network" "$(ping -c 3 -W 5 172.16.0.2 | grep -c 'bytes from')" 3
    head -c 1048576 $T/a.img > $T/one; socat -u OPEN:$T/one UNIX-LISTEN:$T/v_52 2>/dev/null & S=$!
    check "$1: vsock" 'socat -u VSOCK-CONNECT:2:52 - | sha256sum' "$DISK"
    kill $S 2>/dev/null; rm -f $T/v_52
    check "$1: pmem" 'sha256sum < /dev/pmem0' "$PMEM"
    check "$1: entropy" 'cat /sys/class/misc/hw_random/rng_current; head -c 16 /dev/hwrng | wc -c' 'virtio_rng*16'
    check "$1: timers on both vCPUs" 'n() { awk "/arch_timer/ { print \$2, \$3; exit }" /proc/interrupts; }; a=$(n); for i in 1 2; do timeout 1 sh -c "while :; do :; done" & done; sleep 1.2; set -- $a $(n); echo $(($3 > $1)) $(($4 > $2))' '*1 1'
}

suite() { # mmio or pci
    config $1; FLAGS=; [ $1 = pci ] && FLAGS=--enable-pci
    vmm log-$1 $FLAGS --config-file $T/$1.json; up
    check "$1: two vCPUs" nproc 2
    devices $1
    [ $1 = pci ] && check "pci: message-signalled interrupts" 'grep -c ITS-.*MSI /proc/interrupts' '[1-9]*'
    is "$1: balloon" "$(api PATCH /balloon '{"amount_mib":64}')" 204
    sleep 4; is "$1: balloon statistics" "$(api GET /balloon/statistics)" '*"actual_mib":64*200'
    api PATCH /balloon '{"amount_mib":0}' > /dev/null
    say 'cat /dev/input/event0 | hexdump -n 24 > /tmp/key & sleep 0.5; echo'
    is "$1: power button" "$(api PUT /actions '{"action_type":"SendCtrlAltDel"}')" 204
    check "$1: the guest sees the key" 'sleep 0.5; cat /tmp/key; echo' '*0001 0074 0001 0000*'
    say 'echo before > /tmp/mark; head -c 4000000 /dev/urandom > /tmp/blob; sha256sum < /tmp/blob'; SUM=$OUT
    say 'cut -d. -f1 /proc/uptime'; UP=$OUT
    api PATCH /vm '{"state":"Paused"}' > /dev/null
    is "$1: full snapshot" "$(api PUT /snapshot/create "{\"snapshot_path\":\"$T/s1\",\"mem_file_path\":\"$T/m1\"}")" 204
    api PATCH /vm '{"state":"Resumed"}' > /dev/null
    devices "$1 saved"
    end
    vmm log-$1-2 $FLAGS
    is "$1: load" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/s1\",\"mem_file_path\":\"$T/m1\",\"track_dirty_pages\":true}")" 204
    is "$1: save before it runs" "$(api PUT /snapshot/create "{\"snapshot_path\":\"$T/s2\",\"mem_file_path\":\"$T/m2\"}")" 204
    sleep 5; is "$1: resume" "$(api PATCH /vm '{"state":"Resumed"}')" 204
    check "$1: memory" 'cat /tmp/mark; sha256sum < /tmp/blob' "before
$SUM"
    say 'cut -d. -f1 /proc/uptime'; is "$1: paused time is hidden ($UP, then $OUT)" $((OUT - UP < 5)) 1
    devices "$1 restored"
    check "$1: new generation" 'dmesg | grep -ci "crng reseeded due to virtual machine fork"' '[1-9]*'
    api PATCH /vm '{"state":"Paused"}' > /dev/null
    is "$1: diff over the file it runs from" "$(api PUT /snapshot/create "{\"snapshot_type\":\"Diff\",\"snapshot_path\":\"$T/s3\",\"mem_file_path\":\"$T/m1\"}")" 204
    end
    for n in "s2 m2 second-hand" "s3 m1 diff"; do set -- $1 $n
        vmm log-$1-$2 $FLAGS
        is "$1: load the $4 snapshot" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/$2\",\"mem_file_path\":\"$T/$3\",\"resume_vm\":true}")" 204
        check "$1: its memory" 'cat /tmp/mark; sha256sum < /tmp/blob' "before
$SUM"
        devices "$1 $4"; end
    done
}

# A guest that waits for the GDB on the other side of the second serial port; tests/arm.sh has the checks.
debug() {
    cat > $T/gdb.json <<J
{"boot-source":{"kernel_image_path":"Image","initrd_path":"initrd","boot_args":"console=ttyS0 reboot=k panic=1 quiet nokaslr"},
 "drives":[],"machine-config":{"vcpu_count":2,"mem_size_mib":256,"gdb_socket_path":"$T/gdb"}}
J
    vmm log-gdb --config-file $T/gdb.json
    for _ in $(seq 100); do [ -S $T/gdb ] && break; sleep 0.1; done; ls /dev/ttyAMA*
    socat UNIX-CONNECT:$T/gdb /dev/ttyAMA1,raw,echo=0 & echo "gdb is ready"
    up; say 'grep " T __arm64_sys_sethostname$" /proc/kallsyms | cut -d" " -f1'; echo "address 0x$OUT"
    # Calls the function that has the breakpoint, until the debugger goes away.
    for i in $(seq 60); do kill -0 $VMM 2>/dev/null || break; echo "hostname h$i; echo hostname-$i-\$(hostname)" > $T/in; sleep 1; done
    grep -a '^hostname-' $LOG | tail -1; grep -acE 'Oops|BUG:|WARNING:' $LOG
}

# CPU templates, and cpu-template-helper.
tools() {
    ln -sf firecracker cpu-template-helper; ln -sf firecracker snapshot-editor
    ./cpu-template-helper template dump --output $T/dump.json; is "dump" "$?" 0
    is "it has the CPU's registers" "$(grep -c '"addr": "0x60' $T/dump.json)" '[1-9][0-9]*'
    # ID_AA64ISAR0_EL1 without atomic instructions and with whatever else there was.
    echo '{"reg_modifiers":[{"addr":"0x603000000013c030","bitmap":"0b0000xxxxxxxxxxxxxxxxxxxx"}]}' > $T/no-atomics.json
    ./cpu-template-helper template verify --template $T/no-atomics.json; is "a template that KVM applies" "$?" 0
    ./cpu-template-helper template dump --template $T/no-atomics.json --output $T/dump2.json
    ./cpu-template-helper template strip --paths $T/dump.json $T/dump2.json
    is "only that register differs" "$(grep addr $T/dump_stripped.json)" '*0x603000000013c030"*'
    is "and in those bits" "$(grep -c 'bitmap.*0b.*x0*[01]*0*x*\"' $T/dump_stripped.json)" '[1-9]*'
    echo '{"reg_modifiers":[{"addr":"0x603000000013c030","bitmap":"0b1111xxxxxxxxxxxxxxxxxxxx"}]}' > $T/wrong.json
    ./cpu-template-helper template verify --template $T/wrong.json > $T/wrong 2>&1; is "a template that KVM refuses" "$? $(tr '\n' ' ' < $T/wrong)" '1 *'
    ./cpu-template-helper fingerprint dump --output $T/fp.json; ./cpu-template-helper fingerprint compare --prev $T/fp.json --curr $T/fp.json; is "fingerprint" "$?" 0
    cat > $T/tools.json <<J
{"boot-source":{"kernel_image_path":"Image","initrd_path":"initrd","boot_args":"console=ttyS0 reboot=k panic=1 quiet"},"drives":[],
 "cpu-config":"$T/no-atomics.json","machine-config":{"vcpu_count":2,"mem_size_mib":256}}
J
    vmm log-tools --config-file $T/tools.json; up
    check "the guest has no atomic instructions" 'grep -c atomics /proc/cpuinfo' 0
    api PATCH /vm '{"state":"Paused"}' > /dev/null
    api PUT /snapshot/create "{\"snapshot_path\":\"$T/s1\",\"mem_file_path\":\"$T/m1\"}" > /dev/null; end
    is "snapshot-editor lists the registers" "$(./snapshot-editor info-vmstate vcpu-states --vmstate-path $T/s1 | grep -c 0x603000000013c030)" 2
    vmm log-tools2; is "a snapshot keeps the template" "$(api PUT /snapshot/load "{\"snapshot_path\":\"$T/s1\",\"mem_file_path\":\"$T/m1\",\"resume_vm\":true}")" 204; end
    sed 's/"cpu-config":"[^"]*",//; s/"vcpu_count"/"cpu_template":"V1N1","vcpu_count"/' $T/tools.json > $T/v1n1.json
    is "V1N1 needs a Neoverse V1" "$(./firecracker --no-api --config-file $T/v1n1.json 2>&1 < /dev/null)" '*not permitted*'
    is "x86_64 templates are unknown" "$(sed s/V1N1/T2/ $T/v1n1.json > $T/t2.json; ./firecracker --no-api --config-file $T/t2.json 2>&1 < /dev/null)" '*unknown cpu_template*'
}

# The jailer with everything it does as root.
jail() {
    ln -sf firecracker jailer; J=/tmp/jail; mkdir -p $J; echo '+cpu +pids' > /sys/fs/cgroup/cgroup.subtree_control
    ip link add name spare type dummy 2>/dev/null
    R=$J/firecracker/one/root; mkdir -p $R; cp Image initrd $R; chown 1234:1235 $R/Image $R/initrd
    echo '{"boot-source":{"kernel_image_path":"Image","initrd_path":"initrd","boot_args":"console=ttyS0 reboot=k panic=1 quiet"},"drives":[],"machine-config":{"vcpu_count":2,"mem_size_mib":256}}' > $R/c.json
    LOG=$T/log-jail
    ./jailer --id one --exec-file ./firecracker --uid 1234 --gid 1235 --chroot-base-dir $J --cgroup-version 2 --cgroup pids.max=50 --cgroup cpu.weight=77 \
        --parent-cgroup vms --resource-limit no-file=300 -- --config-file c.json --api-sock api < $T/in > $LOG 2>&1 & VMM=$!
    up; check "jail: the guest runs" nproc 2
    is "jail: root and identity" "$(readlink /proc/$VMM/root) $(awk '/^[UG]id/{print $2, $5}' /proc/$VMM/status | tr '\n' ' ')" "* 1234 1234 1235 1235 "
    is "jail: device nodes" "$(cd $R/dev; stat -c '%n %F %t:%T %u:%g' kvm net/tun urandom | tr '\n' ' ')" "kvm character special file a:e8 1234:1235 net/tun character special file a:c8 1234:1235 urandom character special file 1:9 1234:1235 "
    is "jail: cgroup" "$(cat /sys/fs/cgroup/vms/one/pids.max /sys/fs/cgroup/vms/one/cpu.weight | tr '\n' ' ') $(grep -cx $VMM /sys/fs/cgroup/vms/one/cgroup.procs)" "50 77  1"
    is "jail: file limit" "$(awk '/open files/{print $4}' /proc/$VMM/limits)" 300
    is "jail: CPU model" "$(cat $R/sys/devices/system/cpu/cpu0/regs/identification/midr_el1)" '0x*'
    kill -9 $VMM; wait $VMM 2>/dev/null
}

for s in ${SUITES:-mmio}; do case $s in
    mmio|pci) suite $s;;
    gdb) debug;;
    *) $s;;
esac; done
[ $FAILED = 0 ] && echo ALL-OK
