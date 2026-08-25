#!/usr/bin/env python3
"""Patch a cloned 489-byte wide EBCDIC fixture with a disjoint card tail."""

from __future__ import annotations

import argparse
from pathlib import Path


RECORD_BYTES = 489
CARD_OFFSET = 10
CARD_BYTES = 16
DEFAULT_CARD_START = 4_111_111_111_110_000
CHUNK_RECORDS = 8192


def card_bytes(value: int) -> bytes:
    text = f"{value:016d}"
    if len(text) != CARD_BYTES:
        raise ValueError(f"card value is not 16 digits: {value}")
    return text.encode("cp037")


def patch_tail(
    source: Path,
    target: Path,
    rows: int,
    new_cards: int,
    existing_cards: int,
    card_start: int,
) -> None:
    expected_size = rows * RECORD_BYTES
    for path in (source, target):
        size = path.stat().st_size
        if size != expected_size:
            raise ValueError(f"{path}: expected {expected_size} bytes, got {size}")
    if source.resolve() == target.resolve():
        raise ValueError("source and target must be different files")
    if not 0 < new_cards < rows:
        raise ValueError("new-cards must be positive and smaller than rows")
    if existing_cards < 1:
        raise ValueError("existing-cards must be positive")

    first_new = card_start + existing_cards
    start_row = rows - new_cards
    start_offset = start_row * RECORD_BYTES

    with source.open("rb") as original, target.open("r+b") as mixed:
        original.seek(start_offset)
        mixed.seek(start_offset)
        patched = 0
        while patched < new_cards:
            count = min(CHUNK_RECORDS, new_cards - patched)
            size = count * RECORD_BYTES
            original_chunk = original.read(size)
            mixed_chunk = bytearray(mixed.read(size))
            if len(original_chunk) != size or len(mixed_chunk) != size:
                raise EOFError("short read while patching card tail")

            for index in range(count):
                offset = index * RECORD_BYTES + CARD_OFFSET
                mixed_chunk[offset : offset + CARD_BYTES] = card_bytes(
                    first_new + patched + index
                )

            for index in range(count):
                offset = index * RECORD_BYTES
                original_record = original_chunk[offset : offset + RECORD_BYTES]
                mixed_record = mixed_chunk[offset : offset + RECORD_BYTES]
                if original_record[:CARD_OFFSET] != mixed_record[:CARD_OFFSET]:
                    raise ValueError(f"row {start_row + patched + index}: prefix changed")
                if original_record[CARD_OFFSET + CARD_BYTES :] != mixed_record[CARD_OFFSET + CARD_BYTES :]:
                    raise ValueError(f"row {start_row + patched + index}: non-card bytes changed")

            mixed.seek(-size, 1)
            mixed.write(mixed_chunk)
            patched += count

    expected_first = card_bytes(first_new)
    expected_last = card_bytes(first_new + new_cards - 1)
    with target.open("rb") as mixed:
        mixed.seek(start_offset + CARD_OFFSET)
        actual_first = mixed.read(CARD_BYTES)
        mixed.seek((rows - 1) * RECORD_BYTES + CARD_OFFSET)
        actual_last = mixed.read(CARD_BYTES)
    if actual_first != expected_first or actual_last != expected_last:
        raise ValueError("patched card boundary validation failed")

    print(
        f"patched {new_cards} tail rows: existing rows={start_row}, "
        f"new cards={first_new:016d}..{first_new + new_cards - 1:016d}"
    )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--target", type=Path, required=True)
    parser.add_argument("--rows", type=int, default=50_000_000)
    parser.add_argument("--existing-cards", type=int, default=1_000_000)
    parser.add_argument("--new-cards", type=int, default=500_000)
    parser.add_argument("--card-start", type=int, default=DEFAULT_CARD_START)
    args = parser.parse_args()
    patch_tail(
        args.source,
        args.target,
        args.rows,
        args.new_cards,
        args.existing_cards,
        args.card_start,
    )


if __name__ == "__main__":
    main()