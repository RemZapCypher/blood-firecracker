#!/bin/bash
# Runs the jailer and boots a guest inside the jail. Runs in a user namespace with several users
# mapped, where the jailer mounts the host's device nodes because it cannot make its own. Needs a
# statically linked build: FC=build/static/firecracker by default.
set -u
[ -n "${IN_NS:-}" ] || IN_NS=1 exec unshare --user --map-root-user --map-auto --net --mount --pid --fork --mount-proc "$0"
cd "$(dirname "$0")/.."
G=${GUEST_DIR:-$HOME/.cache/firecracker-guest}
K=${KERNEL_VERSION:-6.1.188}
FC=$(realpath "${FC:-build/static/firecracker}")
T=$(mktemp -d); chmod 755 "$T"; trap 'umount "$T/netns" 2>/dev/null; rm -rf "$T"' EXIT; FAILED=0
ok() { echo "ok   $1"; }
is() { if [[ "$2" == $3 ]]; then ok "$1"; else echo "FAIL $1: got <$2>, want <$3>"; FAILED=1; fi; }
field() { awk -v k="$2:" '$1 == k { $1 = ""; print substr($0, 2) }' "/proc/$1/status" 2>/dev/null; }
ln -s "$FC" "$T/jailer"; J=$T/jailer; mkdir "$T/base"
R=$T/base/firecracker/vm-1/root
jail() { "$J" --id vm-1 --exec-file "$FC" --uid 123 --gid 456 --chroot-base-dir "$T/base" "$@"; }

is "a user is required" "$("$J" --id vm-1 --exec-file "$FC" --gid 1 --chroot-base-dir "$T/base" 2>&1)" '*--uid is required'
is "a bad ID is refused" "$("$J" --id ../x --exec-file "$FC" --uid 1 --gid 1 2>&1)" '*instance ID*'
is "a parent cgroup stays below its hierarchy" "$(jail --parent-cgroup ../up 2>&1)" '*invalid parent cgroup*'
is "an unknown limit is refused" "$(jail --resource-limit stack=1 2>&1)" '*unknown resource limit stack'
is "an unknown controller is refused" "$(jail --cgroup-version 2 --cgroup nothing.max=1 2>&1)" '*nothing is unavailable*'
rm -rf "$T/base/firecracker"; mkdir -p "$R"; cp "$FC" "$T/other"; ln "$T/other" "$R/firecracker"
is "a planted hard link is refused" "$(jail 2>&1)" '*must not be a hard link'
rm "$R/firecracker"; ln -s "$T/other" "$R/firecracker"
is "a planted symbolic link is refused" "$(jail 2>&1)" '*cannot open*'
rm -rf "$T/base/firecracker"

mkdir -p "$R"; cp "$G/vmlinux-$K" "$R/vmlinux"; cp "$G/ubuntu-24.04.squashfs" "$R/root.squashfs"
ip link set lo up; touch "$T/netns"; unshare --net="$T/netns" true
sleep 100 > /dev/null 9< /etc/passwd & S=$!
mkfifo "$T/in"; sleep 100 > "$T/in" & H=$!
jail --netns "$T/netns" --resource-limit no-file=99 --resource-limit fsize=1000000 -- --api-sock /run/api < "$T/in" > "$T/log" 2>&1 9< /etc/passwd & P=$!
for _ in $(seq 100); do kill -0 $P 2>/dev/null || break; [ -S "$R/run/api" ] && break; sleep 0.05; done
P=$(cat "$R/firecracker.pid")
is "the PID file" "$(cat "/proc/$P/comm")" firecracker
is "the program" "$(tr '\0' ' ' < /proc/$P/cmdline)" '/firecracker --id vm-1 --start-time-us [0-9]* --start-time-cpu-us [0-9]* --parent-cpu-time-us [0-9]* --api-sock /run/api '
is "user" "$(field $P Uid)" "123 123 123 123"
is "group" "$(field $P Gid)" "456 456 456 456"
is "no other groups" "$(field $P Groups | tr -d ' ')" ""
is "no capabilities" "$(field $P CapEff)" 0000000000000000
is "size of the environment" "$(wc -c < /proc/$P/environ)" 0
is "inherited files are closed" "$(ls -l /proc/$P/fd | grep -c passwd)" 0
is "the root directory" "$(ls /proc/$P/root/ | xargs)" "dev firecracker firecracker.pid root.squashfs run vmlinux"
is "one file system in sight" "$(awk '{print $5}' /proc/$P/mountinfo | sort | xargs)" "/ /dev/kvm /dev/net/tun /dev/urandom*"
is "network namespace" "$(readlink /proc/$P/ns/net)" "net:?$(stat -c %i "$T/netns")?"
is "open file limit" "$(awk '/Max open files/ {print $4, $5}' /proc/$P/limits)" "99 99"
is "file size limit" "$(awk '/Max file size/ {print $4, $5}' /proc/$P/limits)" "1000000 1000000"
api() { curl -s -m 10 --unix-socket "$R/run/api" -X "$1" "http://localhost$2" ${3:+-d "$3"} -w '%{http_code}'; }
is "boot source" "$(api PUT /boot-source '{"kernel_image_path":"/vmlinux","boot_args":"console=ttyS0 reboot=k panic=1"}')" 204
is "drive" "$(api PUT /drives/root '{"drive_id":"root","path_on_host":"/root.squashfs","is_root_device":true,"is_read_only":true}')" 204
is "start" "$(api PUT /actions '{"action_type":"InstanceStart"}')" 204
for _ in $(seq 100); do kill -0 $P 2>/dev/null || break; grep -aq 'root@ubuntu' "$T/log" && break; sleep 0.1; done
is "the guest boots" "$(grep -ac 'root@ubuntu' "$T/log")" '[1-9]*'
is "every thread is filtered" "$(grep -h ^Seccomp: /proc/$P/task/*/status | sort -u | tr -d '\t')" "Seccomp:2"
is "vCPU threads are filtered twice" "$(grep -h ^Seccomp_filters: /proc/$P/task/*/status | sort -u | tr -d '\t' | xargs)" "Seccomp_filters:1 Seccomp_filters:2"
is "no new privileges" "$(field $P NoNewPrivs)" 1
kill $P; wait $! 2>/dev/null; rm -rf "$T/base/firecracker"

jail --daemonize --new-pid-ns --cgroup-version 2 -- --api-sock /run/api > "$T/out" 2>&1; is "daemonize returns" $? 0
for _ in $(seq 100); do [ -S "$R/run/api" ] && break; sleep 0.05; done
P=$(cat "$R/firecracker.pid")
is "process 1 of its namespace" "$(field $P NSpid)" "$P 1"
is "its own session" "$(ps -o sid= -p "$P" | tr -d ' ')" '*'
is "standard streams" "$(readlink /proc/$P/fd/0 /proc/$P/fd/1 /proc/$P/fd/2 | sort -u)" /dev/null
is "the API answers" "$(api GET /version)" '*firecracker_version*200'
kill -9 "$P"; kill $S $H
[ $FAILED = 0 ] || tail -n 20 "$T/log"
exit $FAILED
