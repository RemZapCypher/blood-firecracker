"""A page fault handler for tests: serves a guest's memory from a file through userfaultfd.

Usage: uffd.py SOCKET MEMORY_FILE. Prints the number of faults it served when it is stopped."""
import fcntl, json, mmap, os, signal, socket, struct, sys, ctypes

UFFDIO_COPY, UFFDIO_ZEROPAGE, PAGE = 0xC028AA03, 0xC020AA04, 4096
served = 0


def stop(*_):
    print(served, flush=True)
    os._exit(0)


signal.signal(signal.SIGTERM, stop)
listener = socket.socket(socket.AF_UNIX)
listener.bind(sys.argv[1])
listener.listen(1)
peer, _ = listener.accept()
message, fds, _, _ = socket.recv_fds(peer, 65536, 2)
regions, uffd = json.loads(message), fds[0]
os.set_blocking(uffd, True)
with open(sys.argv[2], "rb") as f:
    memory = mmap.mmap(f.fileno(), 0, flags=mmap.MAP_PRIVATE)
base = ctypes.addressof(ctypes.c_char.from_buffer(memory))
removed = set()
while True:
    event = os.read(uffd, 32)
    if event[0] == 0x15:  # UFFD_EVENT_REMOVE
        start, end = struct.unpack_from("QQ", event, 8)
        removed.update(range(start, end, PAGE))
        continue
    if event[0] != 0x12:
        continue
    page = struct.unpack_from("Q", event, 16)[0] & -PAGE
    try:
        if page in removed:
            fcntl.ioctl(uffd, UFFDIO_ZEROPAGE, struct.pack("QQQq", page, PAGE, 0, 0))
        else:
            r = next(r for r in regions if 0 <= page - r["base_host_virt_addr"] < r["size"])
            source = base + r["offset"] + page - r["base_host_virt_addr"]
            fcntl.ioctl(uffd, UFFDIO_COPY, struct.pack("QQQQq", page, source, PAGE, 0, 0))
        served += 1
    except FileExistsError:
        pass
