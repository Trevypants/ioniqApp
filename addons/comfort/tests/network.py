"""A network like the car's, for tests. It needs the right to change networks, as in a container with NET_ADMIN.

Usage: network.py make | send <number> <8 bytes>        both in hexadecimal
"""

from __future__ import annotations

import errno
import socket
import struct
import sys

NAME = "can0"


def attribute(kind: int, content: bytes) -> bytes:
    return struct.pack("HH", 4 + len(content), kind) + content + b"\0" * (-len(content) % 4)


def make() -> None:
    """What `ip link add can0 up type vcan` does."""
    link = struct.pack("BxHiII", 0, 0, 0, 1, 1) + attribute(3, NAME.encode() + b"\0")
    link += attribute(18, attribute(1, b"vcan"))
    with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 0) as kernel:
        # New link, as a request that is answered and that fails when the link is there
        kernel.send(struct.pack("IHHII", 16 + len(link), 16, 0x605, 1, 0) + link)
        (error,) = struct.unpack("i", kernel.recv(4096)[16:20])
    if error not in (0, -errno.EEXIST):
        raise OSError(-error, f"{NAME} cannot be made")


def send(number: int, content: bytes) -> None:
    with socket.socket(socket.AF_CAN, socket.SOCK_RAW, socket.CAN_RAW) as network:
        network.bind((NAME,))
        network.send(struct.pack("=IB3x8s", number, len(content), content))


if __name__ == "__main__":
    if sys.argv[1] == "make":
        make()
    else:
        send(int(sys.argv[2], 16), bytes.fromhex(sys.argv[3]))
