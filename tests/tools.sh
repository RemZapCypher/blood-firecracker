#!/bin/bash
# The helper programs: snapshot-editor, rebase-snap and cpu-template-helper. Same images as
# tests/boot.sh.
set -u
cd "$(dirname "$0")/.."
G=${GUEST_DIR:-$HOME/.cache/firecracker-guest}
K=${KERNEL_VERSION:-6.1.188}
T=$(mktemp -d); PIDS=; trap 'kill $PIDS 2>/dev/null; rm -rf "$T"' EXIT
FAILED=0
is() { if [[ "$2" == $3 ]]; then echo "ok   $1"; else echo "FAIL $1: got <$2>, want <$3>"; FAILED=1; fi; }
FC=$(realpath "${FC:-build/firecracker}")
for name in snapshot-editor rebase-snap cpu-template-helper; do ln -s "$FC" "$T/$name"; done
PATH=$T:$PATH
cd "$T"
api() { curl -s -m 20 --unix-socket "$T/$1" -X "$2" "http://localhost$3" ${4:+-d "$4"} -w '%{http_code}'; }

# --- Rebasing, on files with known holes ---
truncate -s 8M base diff
head -c 8M /dev/urandom > base
cp base want
for at in 0 5 1000 2047; do
    dd if=/dev/urandom of=page bs=4096 count=1 status=none
    dd if=page of=diff bs=4096 seek=$at conv=notrunc status=none
    dd if=page of=want bs=4096 seek=$at conv=notrunc status=none
done
cp base base2
is "snapshot-editor rebases" "$(snapshot-editor edit-memory rebase --memory-path base --diff-path diff 2>&1; cmp base want && echo same)" same
is "rebase-snap rebases" "$(rebase-snap --base-file base2 --diff-file diff 2>&1; cmp base2 want && echo same)" '*deprecated*same'
truncate -s 1M hole; cp base before
is "a diff of nothing changes nothing" "$(snapshot-editor edit-memory rebase -m base -d hole 2>&1; cmp base before && echo same)" same
is "a missing file is reported" "$(snapshot-editor edit-memory rebase -m base -d nowhere 2>&1; echo $?)" '*cannot open nowhere*1'
is "a missing argument is reported" "$(snapshot-editor edit-memory rebase -m base 2>&1; echo $?)" '*--diff-path is required*1'

# --- A guest saved, changed and saved again: the base with the diff on top must run ---
vmm() { "$FC" --api-sock "$T/$1" < "$2" > "$T/$1.log" 2>&1 & PIDS="$PIDS $!"; for _ in $(seq 50); do [ -S "$T/$1" ] && break; sleep 0.05; done; }
mkfifo in in2; sleep 60 > in & PIDS="$PIDS $!"; sleep 60 > in2 & PIDS="$PIDS $!"
vmm a in
api a PUT /boot-source "{\"kernel_image_path\":\"$G/vmlinux-$K\",\"initrd_path\":\"$G/initramfs.cpio\",\"boot_args\":\"console=ttyS0 reboot=k panic=1\"}" > /dev/null
api a PUT /machine-config '{"vcpu_count":2,"mem_size_mib":128,"track_dirty_pages":true}' > /dev/null
api a PUT /actions '{"action_type":"InstanceStart"}' > /dev/null
for _ in $(seq 100); do grep -aq BusyBox a.log && break; sleep 0.1; done; sleep 0.3
api a PATCH /vm '{"state":"Paused"}' > /dev/null
is "save a full snapshot" "$(api a PUT /snapshot/create '{"snapshot_path":"full.state","mem_file_path":"full.mem"}')" 204
api a PATCH /vm '{"state":"Resumed"}' > /dev/null
echo 'WORD=chan''ged; echo do''ne' > in; for _ in $(seq 50); do grep -aq '^done' a.log && break; sleep 0.05; done
api a PATCH /vm '{"state":"Paused"}' > /dev/null
is "save what changed" "$(api a PUT /snapshot/create '{"snapshot_type":"Diff","snapshot_path":"diff.state","mem_file_path":"diff.mem"}')" 204
is "rebase it" "$(snapshot-editor edit-memory rebase -m full.mem -d diff.mem 2>&1; echo $?)" 0
vmm b in2
is "load the result" "$(api b PUT /snapshot/load '{"snapshot_path":"diff.state","mem_backend":{"backend_type":"File","backend_path":"full.mem"},"resume_vm":true}')" 204
echo 'echo it is $WORD' > in2; for _ in $(seq 60); do grep -aq '^it is changed' b.log && break; sleep 0.05; done
is "the guest goes on from the diff" "$(grep -ac '^it is changed' b.log)" 1

V=$("$FC" --snapshot-version)
is "snapshot version" "$V" 'v*.*.*'
is "a file's version, from firecracker" "$("$FC" --describe-snapshot full.state)" "$V"
is "a file's version, from snapshot-editor" "$(snapshot-editor info-vmstate version --vmstate-path full.state)" "$V"
is "not a snapshot" "$("$FC" --describe-snapshot diff 2>&1; echo $?)" '*not a snapshot*1'
snapshot-editor info-vmstate vcpu-states --vmstate-path full.state > cpus
is "both vCPUs are described" "$(grep -c '^vcpu ' cpus)$(grep -c '^  rip: 0xffffffff' cpus)$(grep -c 'cs: selector 0x10,' cpus)" 222
is "with their MSRs and CPUID" "$(grep -cE '^    0xc0000082: 0xffffffff' cpus) $(grep -cE '^    leaf 0x0, .*ebx 0x[1-9a-f]' cpus)" '2 2'
is "the whole state" "$(snapshot-editor info-vmstate vm-state -v full.state | grep -oE '^(config|vcpu|clock|ioapic|devices)' | sort | uniq -c | tr -s ' \n' ' ')" ' 1 clock 1 config 1 devices 1 ioapic 2 vcpu '
head -c 3000 full.state > cut
is "a damaged file is refused" "$(snapshot-editor info-vmstate vm-state -v cut 2>&1; echo $?)" '*checksum*1'

# --- CPU templates ---
is "dump the CPU" "$(cpu-template-helper template dump -o cpu.json 2>&1; echo $?)" 0
is "it is a template" "$(python3 -Ic 'import json; t=json.load(open("cpu.json")); print(len(t["cpuid_modifiers"]) > 20, len(t["msr_modifiers"]) > 20)')" 'True True'
is "it holds nothing that changes with time" "$(cpu-template-helper template dump -o again.json; cmp cpu.json again.json && echo same)" same
# Firecracker makes the topology leaves itself, so KVM does not have all of them.
python3 -Ic 'import json; t=json.load(open("cpu.json")); t["cpuid_modifiers"]=[l for l in t["cpuid_modifiers"] if l["leaf"] not in ("0xb","0x1f")]; json.dump(t, open("own.json", "w"))'
is "a guest gets what its own dump says" "$(cpu-template-helper template verify -t own.json 2>&1; echo $?)" 0
cat > no-avx2.json <<J
{"cpuid_modifiers":[{"leaf":"0x7","subleaf":"0x0","flags":1,"modifiers":[{"register":"ebx","bitmap":"0bxxxxxxxxxxxxxxxxxxxxxxxxxx0xxxxx"}]}]}
J
is "a template that works" "$(cpu-template-helper template verify --template no-avx2.json 2>&1; echo $?)" 0
sed 's/"leaf":"0x7"/"leaf":"0x1"/; s/"flags":1/"flags":0/; s/"0b[x0]*"/"0b1x1xxxxxxxxxxxxxxxxxxxxxxxxxxxxx"/' no-avx2.json > apic.json
is "one that Firecracker overrides" "$(cpu-template-helper template verify -t apic.json 2>&1; echo $?)" '*leaf=0x1, subleaf=0x0, flags=0b0, register=ebx mismatched*^*1'
is "no template to verify" "$(cpu-template-helper template verify 2>&1; echo $?)" '*not specified*1'
echo "{\"boot-source\":{\"kernel_image_path\":\"$G/vmlinux-$K\"},\"machine-config\":{\"vcpu_count\":4,\"mem_size_mib\":128},\"drives\":[]}" > vm.json
is "dump from a configuration, with a template" "$(cpu-template-helper template dump --config vm.json --template no-avx2.json --output four.json 2>&1; echo $?)" 0
is "strip what they share" "$(cpu-template-helper template strip --paths cpu.json four.json 2>&1; echo $?)" 0
is "the difference is left" "$(python3 -Ic '
import json
for f in ("cpu_stripped.json", "four_stripped.json"):
    for l in json.load(open(f))["cpuid_modifiers"]:
        for m in l["modifiers"]:
            if l["leaf"] == "0x7": print(m["register"], m["bitmap"][2:].replace("x", ""), end=" ")')" 'ebx 1 ebx 0 '

# --- Fingerprints ---
is "take a fingerprint" "$(cpu-template-helper fingerprint dump --output a.json 2>&1; echo $?)" 0
is "it names the kernel" "$(python3 -Ic 'import json; print(json.load(open("a.json"))["kernel_version"])')" "$(uname -r)"
is "it equals itself" "$(cpu-template-helper fingerprint compare --prev a.json --curr a.json 2>&1; echo $?)" 0
cpu-template-helper fingerprint dump --template no-avx2.json --output b.json
sed -i 's/"kernel_version": "/&9./' b.json
cpu-template-helper fingerprint compare -p a.json -c b.json > out 2>&1
is "what differs is shown" "$? $(grep -oE '"name": "[a-z_]*"' out | tr '\n' ' ')" '1 "name": "kernel_version" "name": "guest_cpu_config" '
is "only the fields asked for" "$(cpu-template-helper fingerprint compare -p a.json -c b.json --filters bios_version bios_revision 2>&1; echo $?)" 0
is "an unknown field is refused" "$(cpu-template-helper fingerprint compare -p a.json -c b.json -f nope 2>&1; echo $?)" '*unknown field nope*1'
is "an unknown command is refused" "$(cpu-template-helper template frob 2>&1; echo $?)" '*unknown command*1'
exit $FAILED
