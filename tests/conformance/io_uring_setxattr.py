"""Sets an extended attribute through io_uring, which seccomp does not see.

Usage: io_uring_setxattr.py <path> <name> <value>

Exits non-zero unless the kernel reports success, so that a guest without
io_uring fails the e2e-output-xattr fixture instead of turning it into a
test of nothing. aarch64 only (system call numbers).
"""

import ctypes
import mmap
import struct
import sys

SYS_IO_URING_SETUP = 425
SYS_IO_URING_ENTER = 426
IORING_OP_SETXATTR = 42
IORING_ENTER_GETEVENTS = 1
IORING_OFF_SQ_RING = 0
IORING_OFF_CQ_RING = 0x8000000
IORING_OFF_SQES = 0x10000000
PARAMS_SIZE = 120
SQ_OFF = 40  # struct io_sqring_offsets within io_uring_params
CQ_OFF = 80  # struct io_cqring_offsets within io_uring_params
SQE_SIZE = 64
CQE_SIZE = 16


def main(path, name, value):
    libc = ctypes.CDLL(None, use_errno=True)
    libc.syscall.restype = ctypes.c_long

    params = ctypes.create_string_buffer(PARAMS_SIZE)
    fd = libc.syscall(ctypes.c_long(SYS_IO_URING_SETUP), ctypes.c_long(1), params)
    if fd < 0:
        sys.exit(f"io_uring_setup: errno {ctypes.get_errno()}")
    sq_entries, cq_entries = struct.unpack_from("<II", params, 0)
    sq_tail, sq_array = (struct.unpack_from("<I", params, SQ_OFF + i)[0] for i in (4, 24))
    cq_head, cq_mask, cqes = (struct.unpack_from("<I", params, CQ_OFF + i)[0] for i in (0, 8, 20))

    sq = mmap.mmap(fd, sq_array + 4 * sq_entries, offset=IORING_OFF_SQ_RING)
    cq = mmap.mmap(fd, cqes + CQE_SIZE * cq_entries, offset=IORING_OFF_CQ_RING)
    sqes = mmap.mmap(fd, SQE_SIZE * sq_entries, offset=IORING_OFF_SQES)

    bufs = [ctypes.create_string_buffer(s) for s in (path, name, value)]
    path_p, name_p, value_p = (ctypes.addressof(b) for b in bufs)
    # struct io_uring_sqe: opcode, fd, off (value), addr (name), len, xattr
    # flags, user_data, addr3 (path).
    sqe = bytearray(SQE_SIZE)
    struct.pack_into("<BBHiQQII", sqe, 0, IORING_OP_SETXATTR, 0, 0, 0,
                     value_p, name_p, len(value), 0)
    struct.pack_into("<Q", sqe, 48, path_p)
    sqes[0:SQE_SIZE] = bytes(sqe)
    struct.pack_into("<I", sq, sq_array, 0)
    tail = struct.unpack_from("<I", sq, sq_tail)[0]
    struct.pack_into("<I", sq, sq_tail, tail + 1)

    n = libc.syscall(ctypes.c_long(SYS_IO_URING_ENTER), ctypes.c_long(fd),
                     ctypes.c_long(1), ctypes.c_long(1),
                     ctypes.c_long(IORING_ENTER_GETEVENTS), None, ctypes.c_long(0))
    if n != 1:
        sys.exit(f"io_uring_enter submitted {n}: errno {ctypes.get_errno()}")
    head = struct.unpack_from("<I", cq, cq_head)[0]
    res = struct.unpack_from("<i", cq, cqes + CQE_SIZE * (head & cq_mask) + 8)[0]
    if res != 0:
        sys.exit(f"IORING_OP_SETXATTR returned {res}")


if __name__ == "__main__":
    main(*(a.encode() for a in sys.argv[1:4]))
