#!/usr/bin/env python3
"""Assert that a Mach-O binary carries LC_CODE_SIGNATURE.

    python3 test/verify-macho-signature.py zig-out/bin/statusline

arm64 macOS will not exec an unsigned binary — the kernel rejects it before
anything of ours runs, and the user gets a bare SIGKILL. Zig's linker ad-hoc
signs during the link, which is why this project ships without a signing
identity, but "the toolchain does it for us" is exactly the kind of assumption
that should be checked by a machine rather than discovered by a user.

Walks the load commands rather than grepping for the 0xfade0cc0 magic: the
signature lives at the end of the file, and a byte sequence appearing
somewhere in a 400KB binary proves nothing about the header.
"""

import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM_64 = 0xCFFAEDFE  # byte-swapped, i.e. big-endian file
LC_CODE_SIGNATURE = 0x1D
HEADER_SIZE = 32


def has_signature(path):
    with open(path, "rb") as f:
        data = f.read()

    if len(data) < HEADER_SIZE:
        raise ValueError(f"{path}: too short to be a Mach-O")

    (magic,) = struct.unpack_from("<I", data, 0)
    if magic == MH_MAGIC_64:
        endian = "<"
    elif magic == MH_CIGAM_64:
        endian = ">"
    else:
        raise ValueError(f"{path}: not a 64-bit Mach-O (magic {magic:#010x})")

    (ncmds,) = struct.unpack_from(endian + "I", data, 16)
    off = HEADER_SIZE
    for _ in range(ncmds):
        if off + 8 > len(data):
            raise ValueError(f"{path}: load commands run past end of file")
        cmd, size = struct.unpack_from(endian + "II", data, off)
        if cmd == LC_CODE_SIGNATURE:
            return True
        if size == 0:
            raise ValueError(f"{path}: zero-length load command at {off}")
        off += size
    return False


def main():
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} <mach-o binary>")
    path = sys.argv[1]
    try:
        signed = has_signature(path)
    except (OSError, ValueError) as e:
        sys.exit(f"verify-macho-signature: {e}")
    if not signed:
        sys.exit(f"verify-macho-signature: {path} has no LC_CODE_SIGNATURE")
    print(f"{path}: LC_CODE_SIGNATURE present")


if __name__ == "__main__":
    main()
