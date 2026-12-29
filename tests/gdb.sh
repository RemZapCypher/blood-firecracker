#!/bin/bash
# Debugs a two-vCPU guest with a real GDB, from its first instruction to user space. Same images as
# tests/boot.sh.
set -u
cd "$(dirname "$0")/.."
command -v gdb > /dev/null || { echo "skip gdb: not installed"; exit 0; }
G=${GUEST_DIR:-$HOME/.cache/firecracker-guest}
K=${KERNEL_VERSION:-6.1.188}
T=$(mktemp -d); VMM=; trap 'kill $PIDS $VMM 2>/dev/null; rm -rf "$T"' EXIT
FAILED=0
is() { if [[ "$2" == $3 ]]; then echo "ok   $1"; else echo "FAIL $1: got <$2>, want <$3>"; FAILED=1; fi; }
cat > "$T/config" <<J
{"boot-source":{"kernel_image_path":"$G/vmlinux-$K","initrd_path":"$G/initramfs.cpio","boot_args":"console=ttyS0 reboot=k panic=1 nokaslr"},
 "machine-config":{"vcpu_count":2,"mem_size_mib":256,"gdb_socket_path":"$T/gdb"},"drives":[]}
J
mkfifo "$T/in" "$T/commands"
sleep 60 > "$T/in" & PIDS=$!
sleep 60 > "$T/commands" & PIDS="$PIDS $!"
${FC:-build/firecracker} --no-api --config-file "$T/config" < "$T/in" > "$T/log" 2>&1 & VMM=$!
for _ in $(seq 50); do [ -S "$T/gdb" ] && break; sleep 0.05; done
gdb -q -nx -iex 'set debuginfod enabled off' -iex 'set pagination off' -iex 'set confirm off' "$G/vmlinux-$K" < "$T/commands" > "$T/out" 2>&1 & GDB=$!; PIDS="$PIDS $GDB"
# g COMMAND...: has GDB run commands, and prints what they print. wait_for waits for the
# last one sent.
echo 0 > "$T/n"
wait_for() { local N; N=$(cat "$T/n"); for _ in $(seq 100); do grep -q "end-$N\$" "$T/out" && break; sleep 0.05; done; sed -n "/begin-$N\$/,/end-$N\$/p" "$T/out" | sed '1d;$d'; }
send() { local N; N=$(($(cat "$T/n") + 1)); echo $N > "$T/n"; { echo "echo begin-$N\\n"; printf '%s\n' "$@"; echo "echo end-$N\\n"; } > "$T/commands"; }
g() { send "$@"; wait_for; }

g "target remote $T/gdb" > /dev/null
is "stopped before the kernel runs" "$(g 'print $rip < 0x10000000')" '*= 1'
is "each vCPU is a thread" "$(g 'info threads')" '*vCPU 0*vCPU 1*'
g 'hbreak start_kernel' > /dev/null
is "hardware breakpoint" "$(g continue)" '*Thread 1 hit Breakpoint 1, *start_kernel*'
is "backtrace" "$(g bt)" '*#1*x86_64_start_reservations*'
is "segment register" "$(g 'print/x $cs')" '*= 0x10'
g 'set $before = $rip' stepi > /dev/null
is "one step is one instruction" "$(g 'print $rip - $before > 0 && $rip - $before < 16')" '*= 1'
is "read memory" "$(g 'x/s (char*)&linux_banner')" "*Linux version $K*"
is "write memory" "$(g 'set $was = {long}&linux_banner' 'set {long}&linux_banner = 1234567' 'print {long}&linux_banner' 'set {long}&linux_banner = $was')" '*= 1234567'
is "write a register" "$(g 'set $old = $rax' 'set $rax = 0x1122334455667788' 'print/x $rax' 'set $rax = $old')" '*= 0x1122334455667788'
is "unmapped memory is refused" "$(g 'x/x 0x123456789000')" '*Cannot access memory*'
g delete 'break kernel_init' > /dev/null
is "software breakpoint" "$(g continue)" '*hit Breakpoint 2, *kernel_init*'
is "memory under it reads as it was" "$(g 'print *(unsigned char*)kernel_init == 0xcc')" '*= 0'
g delete 'break do_exit' > /dev/null
is "breakpoint on either vCPU" "$(g continue)" '*hit Breakpoint 3, *do_exit*'
is "going on past it" "$(g continue)" '*hit Breakpoint 3, *do_exit*'
g delete > /dev/null
send continue
for _ in $(seq 100); do grep -aq BusyBox "$T/log" && break; sleep 0.05; done; sleep 0.3
echo "echo al''ive" > "$T/in"; sleep 0.3
is "the guest reaches its shell" "$(grep -ac '^alive' "$T/log")" 1
is "its own breakpoint instructions work" "$(grep -acE 'int3|Oops|BUG:|WARNING:' "$T/log")" 0
kill -INT $GDB
is "interrupt" "$(wait_for)" '*SIGINT*'
echo "echo fro''zen" > "$T/in"; sleep 0.3
is "a stopped guest does nothing" "$(grep -ac '^frozen' "$T/log")" 0
send continue; sleep 0.4
is "and goes on after" "$(grep -ac '^frozen' "$T/log")" 1
kill -INT $GDB; wait_for > /dev/null
g detach > /dev/null
for _ in $(seq 40); do kill -0 $VMM 2>/dev/null || break; sleep 0.05; done
wait $VMM; is "the microVM ends with the debugger" "$?" 0
[ $FAILED = 0 ] || { grep -aE "int3|Oops|BUG:|WARNING:" "$T/log"; tail -40 "$T/out"; grep -av '^\[ ' "$T/log" | tail -8; }
exit $FAILED
