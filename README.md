# bloody-firecracker

[Firecracker](https://github.com/firecracker-microvm/firecracker), rewritten in [Blood](https://github.com/anomalyco/blood).
It boots Ubuntu 24.04 to a root shell on KVM.

This is an unofficial, incomplete port, and Blood itself is early pre-alpha. Do not use it to isolate
untrusted code: it has no jailer and no seccomp filter yet.

## What works

- x86_64 guests on Linux/KVM, 1 to 32 vCPUs
- ELF `vmlinux` (PVH and 64-bit entry) and `bzImage` kernels, with or without an initrd
- ACPI and MP tables, CPUID normalization for Intel hosts
- Serial console, i8042 reset
- virtio-mmio block devices, read-write and read-only
- `--no-api --config-file` with Firecracker's JSON format; sections that are not supported are refused

## Not ported yet

The API server, networking, vsock, balloon, entropy, pmem, memory hotplug, PCI, MMDS, rate limiters,
CPU templates, metrics, snapshots, the jailer, seccomp filters and aarch64. On AMD hosts only the common
part of CPUID normalization applies. Block I/O runs on the vCPU thread instead of a device thread.

## Build and run

Needs Blood 0.0.26, Clang 16 or newer, and access to `/dev/kvm`.

```sh
blood build -o build/firecracker
./build/firecracker --no-api --config-file vm.json
```

```json
{
  "boot-source": { "kernel_image_path": "vmlinux", "boot_args": "console=ttyS0 reboot=k panic=1" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "rootfs.ext4", "is_root_device": true, "is_read_only": false }],
  "machine-config": { "vcpu_count": 2, "mem_size_mib": 512 }
}
```

## Test

`blood test` runs the unit tests. `tests/boot.sh` boots real guests; it reads kernels and a root filesystem
from `$GUEST_DIR`, using the images in Firecracker's CI bucket (see its getting-started guide).

## License

Apache-2.0, like Firecracker. See `LICENSE` and `NOTICE`.
