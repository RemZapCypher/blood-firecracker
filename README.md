# blood-firecracker

[Firecracker](https://github.com/firecracker-microvm/firecracker), rewritten in [Blood](https://github.com/anomalyco/blood).
It boots Ubuntu 24.04 to a root shell on KVM.

This is an unofficial, incomplete port, and Blood itself is early pre-alpha. It has a jailer and seccomp
filters, but nobody has audited it: do not use it to isolate untrusted code.

## What works

- x86_64 and aarch64 guests on Linux/KVM, 1 to 32 vCPUs. aarch64 has only run on hosts that QEMU
  emulates, never on real hardware
- On aarch64: `Image` kernels, a device tree, GICv3 with ITS or GICv2, a PL031 clock and a PL061 power
  button (`SendCtrlAltDel` presses it), custom CPU templates and V1N1. With GICv2, snapshots also keep each vCPU's
  own interrupt lines, which Firecracker leaves out; without them a restored guest gets no timer interrupts
- ELF `vmlinux` (PVH and 64-bit entry) and `bzImage` kernels, with or without an initrd
- ACPI and MP tables, CPUID normalization for Intel and AMD hosts, and CPU templates: custom ones
  (`/cpu-config`) and the built-in C3, T2, T2S, T2CL and T2A
- Transparent and 2 MiB huge pages, and guest memory shared with another process (`SharedMemfd`)
- Serial console, i8042 reset and Ctrl+Alt+Del. `/serial` sends the console to a file at a limited rate
- The logger, and metrics in Firecracker's JSON layout. Fields that nothing here counts stay 0, among
  them the seccomp, signal, MMDS and interrupt groups. The boot timer works too
- virtio-mmio block, network (TAP, with offloads), vsock, balloon (statistics, free page hinting and
  reporting), pmem, memory hotplug (virtio-mem), and entropy
- PCI (`--enable-pci`) in place of virtio-mmio, with MSI-X, and hot-plug and unplug of drives,
  network interfaces and pmem devices behind PCIe root ports, also after a restore. To run any
  test over PCI: `FC="build/firecracker --enable-pci" tests/api.sh`
- The metadata service (MMDS), versions 1 and 2
- Block devices with several queues, discard, block size and topology, read-only VMDK images (flat ones),
  and the synchronous or the io_uring engine; or served by another process over vhost-user
- Rate limiters on block, network, pmem and entropy
- The API over a Unix socket: configuration, `InstanceStart`, pause and resume, `SendCtrlAltDel`, and
  updates to drives, network interfaces, pmem devices, hotplug memory and the balloon
- Snapshots: full and diff, loaded from a file or through a userfaultfd page fault handler, with
  overrides for TAPs, drives, pmem files and the vsock path. The state file is this port's own format: it cannot
  be exchanged with Firecracker
- Seccomp filters on every thread, narrower on vCPU threads. `--seccomp-filter` takes Firecracker's JSON
  filter format directly, with an optional `action` per rule, so there is no separate `seccompiler`
- The jailer: file system root, devices, user and group, network and PID namespaces, cgroups, resource
  limits, daemonizing. In a user namespace it mounts the host's device nodes, because it cannot make any
- A GDB server for the guest (`gdb_socket_path` in the machine configuration), always built in. The guest
  waits at its first instruction until a debugger connects, and ends when it leaves
- The helper programs, which are this program under other names, like the jailer: `snapshot-editor`
  (`edit-memory rebase` and `info-vmstate`), `rebase-snap`, and `cpu-template-helper`. The last looks at a vCPU
  without starting a guest, so it needs no mock kernel; a full dump may name topology leaves that KVM itself does
  not have, which a template cannot set
- `--config-file`, with or without `--no-api`. Fields that are not supported are refused, not ignored

## Not ported yet

Device passthrough (`/device-passthrough`), and Nitro enclaves (`/enclave`): they need hardware
that was not at hand. Firecracker's development tools for Rust (`clippy-tracing`, `log-instrument`) have no use
here. Guest-initiated I/O runs on the vCPU thread, not on a device thread. On aarch64, a snapshot does not warn
that it came from a CPU of another manufacturer.

## Build and run

Needs Blood 0.0.26, Clang 16 or newer, and access to `/dev/kvm`.

```sh
blood build -o build/firecracker
./build/firecracker --no-api --config-file vm.json
./build/firecracker --api-sock /tmp/fc.sock
```

For aarch64, build with a sysroot that holds `usr/lib/aarch64-linux-musl`:

```sh
BLOOD_MUSL_SYSROOT=/path/to/sysroot blood build --target aarch64-unknown-linux-musl -o build/aarch64/firecracker
```

The jailer is the same program under another name, and needs a static build, which needs a musl sysroot:

```sh
export BLOOD_MUSL_SYSROOT=/path/to/sysroot   # holds usr/lib/x86_64-linux-musl/{crt1.o,libc.a}
blood build --target x86_64-unknown-linux-musl -o build/static/firecracker
ln -s firecracker build/static/jailer
sudo build/static/jailer --id vm-1 --exec-file build/static/firecracker --uid 123 --gid 100 -- --api-sock /run/api
```

```json
{
  "boot-source": { "kernel_image_path": "vmlinux", "boot_args": "console=ttyS0 reboot=k panic=1" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "rootfs.ext4", "is_root_device": true, "is_read_only": false }],
  "machine-config": { "vcpu_count": 2, "mem_size_mib": 512 }
}
```

## Source layout

- `src/main.blood`: the entry point, and which program a name such as `jailer` starts
- `src/api/`: the API, its HTTP server, and the configuration
- `src/vmm/`: the virtual machine, KVM, guest memory, and snapshots
- `src/arch/`: what depends on the CPU: memory layout, kernel loading, CPU templates, and what only one
  architecture needs in `x86_64/` and `aarch64/`
- `src/devices/`: PCI and the serial port, and the virtio devices with their backends in `virtio/`
- `src/mmds/`: the metadata service and its network stack
- `src/security/`: seccomp and the jailer
- `src/debug/`: the GDB server
- `src/tools/`: the helper programs
- `src/util/`: system calls, the console, logging, and metrics
- `tests/`: the unit tests in `unit.blood`, a script for each integration suite, and what those use in `support/`

Blood finds definitions by `namespace`, not by path, so files can move without changes to the code.

## Test

`blood test` runs the unit tests in `tests/unit.blood`. `tests/boot.sh` boots real guests, `tests/api.sh` drives one through the API
with every device attached, `tests/snapshot.sh` saves and restores one, `tests/shape.sh`
covers CPU templates and kinds of memory, `tests/memory.sh` pmem, hotplug, hinting and reporting,
`tests/disk.sh` the block device's options, `tests/pci.sh` PCI and hot-plug, `tests/gdb.sh` debugging, `tests/tools.sh` the helper programs, and `tests/jail.sh` boots one in a jail.
`tests/arm.sh` tests the aarch64 build in an emulated ARM host; its first lines say what it needs.

No test needs root. The jailer makes device nodes and writes cgroup limits only as root, so only `tests/arm.sh`
covers that, inside the emulated host. Nothing has run on an AMD host, on 2 MiB pages, on real ARM hardware, or with
a built-in CPU template: those need hardware or root.
The tests read kernels and a root filesystem from `$GUEST_DIR`, using the images in Firecracker's CI bucket (see
its getting-started guide).

## License

Apache-2.0, like Firecracker. See `LICENSE` and `NOTICE`.
