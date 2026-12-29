# bloody-firecracker

[Firecracker](https://github.com/firecracker-microvm/firecracker), rewritten in [Blood](https://github.com/anomalyco/blood).
It boots Ubuntu 24.04 to a root shell on KVM.

This is an unofficial, incomplete port, and Blood itself is early pre-alpha. Do not use it to isolate
untrusted code: it has no jailer and no seccomp filter yet.

## What works

- x86_64 guests on Linux/KVM, 1 to 32 vCPUs
- ELF `vmlinux` (PVH and 64-bit entry) and `bzImage` kernels, with or without an initrd
- ACPI and MP tables, CPUID normalization for Intel hosts
- Serial console, i8042 reset and Ctrl+Alt+Del
- virtio-mmio block, network (TAP, with offloads), vsock, balloon with statistics, and entropy
- The metadata service (MMDS), versions 1 and 2
- Rate limiters on block, network and entropy
- The API over a Unix socket: configuration, `InstanceStart`, pause and resume, `SendCtrlAltDel`, and
  updates to drives, network interfaces and the balloon
- Snapshots: full and diff, loaded from a file or through a userfaultfd page fault handler, with
  overrides for TAPs, drives and the vsock path. The state file is this port's own format: it cannot
  be exchanged with Firecracker
- `--config-file`, with or without `--no-api`. Fields that are not supported are refused, not ignored

## Not ported yet

pmem, memory hotplug, PCI and device hotplug, CPU templates, logger and metrics, `SharedMemfd` snapshots, the
jailer, seccomp filters, gdb, vhost-user and io_uring block engines, and aarch64. Free page hinting and
reporting are missing from the balloon. On AMD hosts only the common part of CPUID normalization
applies. Guest-initiated I/O runs on the vCPU thread, not on a device thread.

## Build and run

Needs Blood 0.0.26, Clang 16 or newer, and access to `/dev/kvm`.

```sh
blood build -o build/firecracker
./build/firecracker --no-api --config-file vm.json
./build/firecracker --api-sock /tmp/fc.sock
```

```json
{
  "boot-source": { "kernel_image_path": "vmlinux", "boot_args": "console=ttyS0 reboot=k panic=1" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "rootfs.ext4", "is_root_device": true, "is_read_only": false }],
  "machine-config": { "vcpu_count": 2, "mem_size_mib": 512 }
}
```

## Test

`blood test` runs the unit tests. `tests/boot.sh` boots real guests, `tests/api.sh` drives one
through the API with every device attached, and `tests/snapshot.sh` saves and restores one. They read kernels and a root filesystem from `$GUEST_DIR`, using the images in Firecracker's CI bucket (see its getting-started guide).

## License

Apache-2.0, like Firecracker. See `LICENSE` and `NOTICE`.
