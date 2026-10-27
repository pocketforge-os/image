#!/usr/bin/env python3
"""Replace one file in the named FAT32 boot-resource GPT partition.

The operation is intentionally narrower than mounting and copying into the
filesystem: it copies the raw image, locates the existing short-name entry,
reuses its cluster chain, changes only the file bytes and directory size, and
verifies the resulting file digest.  The replacement must fit the existing
allocation; when it uses fewer clusters, the unused tail is returned to the
free pool in both FAT copies.
"""

from __future__ import annotations

import argparse
import hashlib
import shutil
import struct
from pathlib import Path


SECTOR = 512


def u16(buf: bytes, off: int) -> int:
    return struct.unpack_from("<H", buf, off)[0]


def u32(buf: bytes, off: int) -> int:
    return struct.unpack_from("<I", buf, off)[0]


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def partition_start(stream, wanted: str) -> int:
    stream.seek(SECTOR)
    header = stream.read(SECTOR)
    if header[0:8] != b"EFI PART":
        raise ValueError("input is not a GPT image")
    entry_lba = struct.unpack_from("<Q", header, 72)[0]
    entry_count = u32(header, 80)
    entry_size = u32(header, 84)
    for index in range(entry_count):
        stream.seek(entry_lba * SECTOR + index * entry_size)
        entry = stream.read(entry_size)
        if not any(entry[0:16]):
            continue
        name = entry[56:128].decode("utf-16le").rstrip("\0")
        if name == wanted:
            return struct.unpack_from("<Q", entry, 32)[0]
    raise ValueError(f"GPT partition not found: {wanted!r}")


def fat_layout(stream, partition_lba: int) -> tuple[int, int, int, int, int]:
    base = partition_lba * SECTOR
    stream.seek(base)
    boot = stream.read(SECTOR)
    if boot[510:512] != b"\x55\xaa":
        raise ValueError("boot-resource is not a FAT volume")
    bytes_per_sector = u16(boot, 11)
    sectors_per_cluster = boot[13]
    reserved = u16(boot, 14)
    fats = boot[16]
    sectors_per_fat = u32(boot, 36)
    root_cluster = u32(boot, 44)
    if bytes_per_sector != SECTOR or not sectors_per_cluster or fats != 2:
        raise ValueError("unsupported FAT32 layout")
    fat_start = base + reserved * SECTOR
    data_start = base + (reserved + fats * sectors_per_fat) * SECTOR
    cluster_bytes = sectors_per_cluster * SECTOR
    return fat_start, data_start, cluster_bytes, sectors_per_fat * SECTOR, root_cluster


def fat_chain(stream, fat_start: int, cluster: int, fat_bytes: int) -> list[int]:
    chain = []
    seen = set()
    while 2 <= cluster < 0x0FFFFFF8:
        if cluster in seen:
            raise ValueError("FAT cluster loop")
        seen.add(cluster)
        chain.append(cluster)
        if len(chain) * 4 >= fat_bytes:
            raise ValueError("FAT chain exceeds FAT")
        stream.seek(fat_start + cluster * 4)
        cluster = u32(stream.read(4), 0) & 0x0FFFFFFF
    if not chain or cluster < 0x0FFFFFF8:
        raise ValueError("FAT chain is not terminated")
    return chain


def find_entry(stream, data_start: int, cluster_bytes: int, fat_start: int,
               fat_bytes: int, root_cluster: int, short_name: bytes) -> tuple[int, int, list[int]]:
    for cluster in fat_chain(stream, fat_start, root_cluster, fat_bytes):
        offset = data_start + (cluster - 2) * cluster_bytes
        stream.seek(offset)
        directory = stream.read(cluster_bytes)
        for pos in range(0, len(directory), 32):
            entry = directory[pos:pos + 32]
            first = entry[0]
            if first == 0x00:
                break
            if first in (0xE5,) or entry[11] == 0x0F:
                continue
            if entry[0:11].upper() == short_name:
                first_cluster = (u16(entry, 20) << 16) | u16(entry, 26)
                return offset + pos, u32(entry, 28), fat_chain(
                    stream, fat_start, first_cluster, fat_bytes
                )
    raise ValueError(f"FAT short-name entry not found: {short_name!r}")


def read_file(stream, data_start: int, cluster_bytes: int, chain: list[int], size: int) -> bytes:
    result = bytearray()
    for cluster in chain:
        stream.seek(data_start + (cluster - 2) * cluster_bytes)
        result.extend(stream.read(cluster_bytes))
    return bytes(result[:size])


def write_fat_entry(stream, fat_start: int, fat_bytes: int, cluster: int, value: int) -> None:
    """Update one cluster entry in both mirrored FATs."""
    for mirror in (fat_start, fat_start + fat_bytes):
        stream.seek(mirror + cluster * 4)
        stream.write(struct.pack("<I", value))


def short_name(name: str) -> bytes:
    stem, dot, suffix = name.upper().partition(".")
    if not dot or not stem or not suffix or len(stem) > 8 or len(suffix) > 3:
        raise ValueError(f"not an 8.3 filename: {name!r}")
    return f"{stem:<8}{suffix:<3}".encode("ascii")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--replacement", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--partition", default="boot-resource")
    parser.add_argument("--file", default="dtb.bin")
    args = parser.parse_args()

    if args.input.resolve() == args.output.resolve():
        raise SystemExit("output must differ from input")
    replacement = args.replacement.read_bytes()
    shutil.copyfile(args.input, args.output)

    with args.output.open("r+b") as stream:
        start_lba = partition_start(stream, args.partition)
        fat_start, data_start, cluster_bytes, fat_bytes, root_cluster = fat_layout(
            stream, start_lba
        )
        wanted_name = short_name(args.file)
        entry_offset, old_size, chain = find_entry(
            stream, data_start, cluster_bytes, fat_start, fat_bytes, root_cluster, wanted_name
        )
        capacity = len(chain) * cluster_bytes
        needed = (len(replacement) + cluster_bytes - 1) // cluster_bytes
        if len(replacement) > capacity:
            raise SystemExit(
                f"replacement too large: {len(replacement)} > allocated {capacity} bytes"
            )
        for index, cluster in enumerate(chain[:needed]):
            chunk = replacement[index * cluster_bytes:(index + 1) * cluster_bytes]
            stream.seek(data_start + (cluster - 2) * cluster_bytes)
            stream.write(chunk)
        write_fat_entry(stream, fat_start, fat_bytes, chain[needed - 1], 0x0FFFFFFF)
        for cluster in chain[needed:]:
            write_fat_entry(stream, fat_start, fat_bytes, cluster, 0)
        stream.seek(entry_offset + 28)
        stream.write(struct.pack("<I", len(replacement)))
        stream.flush()

        stream.seek(data_start + (chain[0] - 2) * cluster_bytes)
        actual = bytearray()
        for cluster in chain:
            stream.seek(data_start + (cluster - 2) * cluster_bytes)
            actual.extend(stream.read(cluster_bytes))
        actual = bytes(actual[:len(replacement)])
        if actual != replacement:
            raise SystemExit("replacement read-back mismatch")

    print(f"input_raw_sha256={sha256(args.input)}")
    print(f"replacement_sha256={hashlib.sha256(replacement).hexdigest()}")
    print(f"output_raw_sha256={sha256(args.output)}")
    print(f"partition={args.partition} file={args.file} old_size={old_size} new_size={len(replacement)}")
    return 0


if __name__ == "__main__":
    main()
