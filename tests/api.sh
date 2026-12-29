#!/bin/bash
# Drives a real guest through the API with every device attached, and checks each one. Runs in its
# own user and network namespace, so it needs no root. Same images as tests/boot.sh.
set -u
[ -n "${IN_NS:-}" ] || IN_NS=1 exec unshare -Urn "$0"
cd "$(dirname "$0")/.."
G=${GUEST_DIR:-$HOME/.cache/firecracker-guest}
K=${KERNEL_VERSION:-6.1.188}
T=$(mktemp -d); trap 'kill $VMM $HOLD $SERVER 2>/dev/null; rm -rf "$T"' EXIT
VMM=; HOLD=; SERVER=; FAILED=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1: $2"; FAILED=1; }
is() { if [[ "$2" == $3 ]]; then ok "$1"; else bad "$1" "got <$2>, want <$3>"; fi; }
api() { curl -s -m 10 --unix-socket "$T/api" -X "$1" "http://localhost$2" ${3:+-d "$3"} -w '%{http_code}'; }
# run COMMAND: types it at the guest's shell and prints what it wrote.
run() {
    local N; N=$(($(cat "$T/n" 2>/dev/null || echo 0) + 1)); echo $N > "$T/n"
    echo "echo beg''in$N; $1; echo; echo en''d$N" > "$T/in"
    for _ in $(seq 150); do kill -0 $VMM 2>/dev/null || break; grep -aq "^end$N" "$T/log" && break; sleep 0.1; done
    sed -n "/^begin$N/,/^end$N/p" "$T/log" | tr -d '\r' | sed '1d;$d'
}

ip link set lo up
ip tuntap add tap0 mode tap && ip addr add 172.16.0.1/30 dev tap0 && ip link set tap0 up
truncate -s 32M "$T/a.img"; truncate -s 48M "$T/b.img"
mkfifo "$T/in"; sleep 600 > "$T/in" & HOLD=$!
${FC:-build/firecracker} --id test --api-sock "$T/api" < "$T/in" > "$T/log" 2>&1 & VMM=$!
for _ in $(seq 50); do [ -S "$T/api" ] && break; sleep 0.05; done

is "GET / before boot" "$(api GET /)" '*"state":"Not started"*200'
is "starting without a kernel is refused" "$(api PUT /actions '{"action_type":"InstanceStart"}')" '*kernel*400'
is "logger" "$(api PUT /logger "{\"log_path\":\"$T/vmm.log\",\"level\":\"debug\",\"show_level\":true,\"show_log_origin\":true}")" 204
is "a bad log level is refused" "$(api PUT /logger '{"level":"loud"}')" '*400'
is "metrics" "$(api PUT /metrics "{\"metrics_path\":\"$T/metrics\",\"emit_id\":true,\"properties\":{\"team\":\"a\"}}")" 204
is "metrics are set once" "$(api PUT /metrics "{\"metrics_path\":\"$T/metrics\"}")" '*already initialized*400'
is "boot source" "$(api PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"boot_args\":\"console=ttyS0 reboot=k panic=1\"}")" 204
is "machine" "$(api PUT /machine-config '{"vcpu_count":2,"mem_size_mib":512}')" 204
is "root drive" "$(api PUT /drives/root "{\"drive_id\":\"root\",\"path_on_host\":\"$G/ubuntu-24.04.squashfs\",\"is_root_device\":true,\"is_read_only\":true}")" 204
is "limited drive" "$(api PUT /drives/data "{\"drive_id\":\"data\",\"path_on_host\":\"$T/a.img\",\"is_root_device\":false,\"cache_type\":\"Writeback\",\"rate_limiter\":{\"bandwidth\":{\"size\":4194304,\"refill_time\":1000}}}")" 204
is "network" "$(api PUT /network-interfaces/eth0 '{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:AC:10:00:02","mtu":1400}')" 204
is "metadata config" "$(api PUT /mmds/config '{"version":"V2","network_interfaces":["eth0"]}')" 204
is "metadata" "$(api PUT /mmds '{"meta":{"id":"vm-1","long":"'"$(head -c 9000 /dev/zero | tr '\0' x)"'"}}')" 204
is "vsock" "$(api PUT /vsock "{\"guest_cid\":3,\"uds_path\":\"$T/v\"}")" 204
is "entropy" "$(api PUT /entropy '{}')" 204
is "balloon" "$(api PUT /balloon '{"amount_mib":0,"deflate_on_oom":true,"stats_polling_interval_s":1}')" 204
is "start" "$(api PUT /actions '{"action_type":"InstanceStart"}')" 204
is "a second start is refused" "$(api PUT /actions '{"action_type":"InstanceStart"}')" '*after starting*400'
for _ in $(seq 100); do kill -0 $VMM 2>/dev/null || break; grep -aq 'root@ubuntu' "$T/log" && break; sleep 0.1; done; sleep 0.5

is "vCPUs" "$(run nproc)" 2
is "MTU reaches the guest" "$(run 'cat /sys/class/net/eth0/mtu')" 1400
is "host pings guest" "$(ping -c 3 -i 0.2 -W 2 172.16.0.2 | grep -c 'bytes from')" 3
is "entropy device" "$(run 'cat /sys/class/misc/hw_random/rng_current; head -c 100000 /dev/hwrng | wc -c')" $'virtio_rng.*\n100000'

M=http://169.254.169.254
run "ip route add 169.254.169.254 dev eth0; curl -s -m 5 -X PUT $M/latest/api/token -H 'X-metadata-token-ttl-seconds: 60' > /tmp/t" > /dev/null
is "metadata needs a token" "$(run "curl -s -m 5 -o /dev/null -w '%{http_code}' $M/meta/id")" 401
is "metadata with a token" "$(run "curl -s -m 5 -H \"X-metadata-token: \$(cat /tmp/t)\" $M/meta/id")" vm-1
is "a long metadata value" "$(run "curl -s -m 5 -H \"X-metadata-token: \$(cat /tmp/t)\" $M/meta/long | wc -c")" 9000
is "patch metadata" "$(api PATCH /mmds '{"meta":{"id":"vm-2"}}')" 204
is "20 parallel metadata reads" "$(run "for i in \$(seq 20); do echo \$(curl -s -m 5 -H \"X-metadata-token: \$(cat /tmp/t)\" $M/meta/id) & done | sort | uniq -c | xargs")" "20 vm-2"

iperf3 -s -1 -J > "$T/iperf1" 2>&1 & SERVER=$!
run 'iperf3 -c 172.16.0.1 -t 2 > /dev/null; echo $?' > "$T/up"; wait $SERVER
is "TCP guest to host" "$(cat "$T/up")" 0
iperf3 -s -1 -J > "$T/iperf2" 2>&1 & SERVER=$!
run 'iperf3 -c 172.16.0.1 -t 2 -R > /dev/null; echo $?' > "$T/down"; wait $SERVER
is "TCP host to guest" "$(cat "$T/down")" 0
python3 -I - "$T/iperf1" "$T/iperf2" <<'P'
import json, sys
for name, f, key in (("guest to host", sys.argv[1], "sum_received"), ("host to guest", sys.argv[2], "sum_sent")):
    print("     TCP %s: %.1f Gbit/s" % (name, json.load(open(f))["end"][key]["bits_per_second"] / 1e9))
P

# 12 MiB through a 4 MiB/s bucket takes about two seconds after the first bucketful.
is "drive rate limit" "$(run 'a=$(date +%s%N); dd if=/dev/zero of=/dev/vdb bs=1M count=12 oflag=direct 2>/dev/null; b=$(date +%s%N); echo $(( (b - a) / 100000000 ))')" '[12][0-9]'

head -c 3000000 /dev/urandom > "$T/blob"; sum=$(sha256sum < "$T/blob")
socat -u "OPEN:$T/blob" "UNIX-LISTEN:$T/v_52" & SERVER=$!
is "vsock guest connects to host" "$(run 'socat -u VSOCK-CONNECT:2:52 - | sha256sum')" "$sum"; wait $SERVER
run 'socat -u VSOCK-LISTEN:77 OPEN:/tmp/got,creat & sleep 0.5' > /dev/null
python3 -I - "$T/v" "$T/blob" > "$T/greeting" <<'P'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(20); s.connect(sys.argv[1])
s.sendall(b"CONNECT 77\n"); print(s.recv(32).decode().split()[0])
s.sendall(open(sys.argv[2], "rb").read()); s.shutdown(socket.SHUT_WR); s.recv(1)
P
is "vsock host greeting" "$(cat "$T/greeting")" OK
is "vsock host connects to guest" "$(run 'wait; sha256sum < /tmp/got')" "$sum"

is "balloon inflate" "$(api PATCH /balloon '{"amount_mib":100}')" 204
for _ in $(seq 40); do s=$(api GET /balloon/statistics); [[ "$s" == *'"actual_mib":100'*total_memory* ]] && break; sleep 0.1; done
is "balloon reaches its target" "$s" '*"actual_mib":100*"total_memory"*200'

is "swap a drive's file" "$(api PATCH /drives/data "{\"drive_id\":\"data\",\"path_on_host\":\"$T/b.img\"}")" 204
is "guest sees the new size" "$(run 'sleep 0.3; blockdev --getsize64 /dev/vdb')" 50331648

is "flush the metrics" "$(api PUT /actions '{"action_type":"FlushMetrics"}')" 204
python3 -I - "$T/metrics" > "$T/m.out" 2>&1 <<'P'
import json, sys
# The first line was written when the guest started, and holds what came before.
start, m = [json.loads(l) for l in open(sys.argv[1])]
m["put_api_requests"] = start["put_api_requests"]
assert m["id"] and m["properties"] == {"team": "a"}
for path in ("block.read_bytes", "block_data.write_bytes", "net.rx_bytes_count", "net.tx_packets_count", "vsock.conns_added",
             "vsock.rx_bytes_count", "balloon.inflate_count", "entropy.entropy_bytes", "uart.write_count",
             "vcpu.exit_mmio_write", "vcpu.exit_io_out", "block.write_agg.sum_us", "put_api_requests.drive_count"):
    v = m
    for k in path.split("."): v = v[k]
    if v <= 0: print(path, v)
P
is "metrics count what happened" "$(tail -n 4 "$T/m.out")" ""
is "metrics are pre-boot only" "$(api PUT /metrics "{\"metrics_path\":\"$T/x\"}")" '*after starting*400'

is "pause" "$(api PATCH /vm '{"state":"Paused"}')" 204
is "state while paused" "$(api GET /)" '*"state":"Paused"*200'
is "paused guest is silent" "$(ping -c 2 -i 0.2 -W 0.3 172.16.0.2 | grep -c 'bytes from')" 0
is "resume" "$(api PATCH /vm '{"state":"Resumed"}')" 204
is "resumed guest answers" "$(ping -c 2 -i 0.2 -W 2 172.16.0.2 | grep -c 'bytes from')" 2
for _ in $(seq 20); do api PATCH /vm '{"state":"Paused"}'; api PATCH /vm '{"state":"Resumed"}'; done > "$T/flips"
is "20 quick pauses" "$(tr -d '\n' < "$T/flips" | sed 's/204//g')" ""
is "guest still runs" "$(run 'echo alive')" alive

is "Ctrl+Alt+Del" "$(api PUT /actions '{"action_type":"SendCtrlAltDel"}')" 204
for _ in $(seq 100); do kill -0 $VMM 2>/dev/null || break; sleep 0.1; done
wait $VMM; is "guest shuts down on it" "$?" 0
# A second microVM, whose console goes to a file at a limited rate.
T2=$T/two; mkdir "$T2"
${FC:-build/firecracker} --api-sock "$T2/api" < /dev/null > /dev/null 2>&1 & SMALL=$!
for _ in $(seq 50); do [ -S "$T2/api" ] && break; sleep 0.05; done
small() { T=$T2 api "$@"; }
small PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"initrd_path\":\"$G/initramfs.cpio\",\"boot_args\":\"console=ttyS0\"}" > /dev/null
small PUT /metrics "{\"metrics_path\":\"$T2/metrics\"}" > /dev/null
is "serial output to a file" "$(small PUT /serial "{\"serial_out_path\":\"$T2/serial\",\"rate_limiter\":{\"size\":3000,\"refill_time\":600000}}")" 204
small PUT /actions '{"action_type":"InstanceStart"}' > /dev/null; sleep 2
small PUT /actions '{"action_type":"FlushMetrics"}' > /dev/null
is "the file holds what the limit allows" "$(stat -c %s "$T2/serial")" '30[0-4][0-9]'
is "the rest is dropped and counted" "$(tail -n 1 "$T2/metrics" | jq '.uart.rate_limiter_dropped_bytes > 1000')" true
kill $SMALL

is "log lines" "$(grep -cE '^[0-9-]+T[0-9:]+\.[0-9]{9} \[test:main:INFO:fc\.control\] The API server received a PUT request on "/drives/root"; status code: 204\.$' "$T/vmm.log")" 1
is "log tells the refusals and the end" "$(grep -c ':ERROR:.*refused\|exit_code=0' "$T/vmm.log")" '[3-9]'
is "metrics are flushed at the end" "$(tail -n 1 "$T/metrics" | jq -r '.latencies_us.pause_vm > 0, .patch_api_requests.instance_info_count' | head -1; wc -l < "$T/metrics")" $'true\n3'
[ $FAILED = 0 ] || { echo "--- log"; grep -av '^\[ ' "$T/log" | tail -40; }
exit $FAILED
