#!/usr/bin/env python3
"""Distribute fresh cards across a cloned 489-byte wide EBCDIC fixture."""

from __future__ import annotations

import argparse
import math
import random
from pathlib import Path


RECORD_BYTES = 489
CARD_OFFSET = 10
CARD_BYTES = 16
CHUNK_RECORDS = 8192
DEFAULT_BASE_CARD_START = 4_111_111_111_110_000
DEFAULT_NEW_CARD_START = 4_111_130_111_110_000


def card_bytes(value: int) -> bytes:
    text = f"{value:016d}"
    if len(text) != CARD_BYTES:
        raise ValueError(f"card value is not 16 digits: {value}")
    return text.encode("cp037")


def distribute_cards(
    source: Path,
    target: Path,
    rows: int,
    existing_cards: int,
    new_cards: int,
    base_card_start: int,
    new_card_start: int,
    seed: int,
    shards: int,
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
    if shards < 1 or rows % shards:
        raise ValueError("shards must divide rows exactly")
    if new_card_start <= base_card_start + existing_cards - 1:
        raise ValueError("new card range overlaps the existing card range")

    selected_rows = sorted(random.Random(seed).sample(range(rows), new_cards))
    selected = iter(enumerate(selected_rows))
    next_selected = next(selected, None)
    shard_rows = rows // shards
    shard_counts = [0] * shards

    with source.open("rb") as original, target.open("r+b") as distributed:
        chunk_start = 0
        while chunk_start < rows:
            count = min(CHUNK_RECORDS, rows - chunk_start)
            size = count * RECORD_BYTES
            original_chunk = original.read(size)
            if len(original_chunk) != size:
                raise EOFError("short read while distributing cards")
            distributed_chunk = bytearray(original_chunk)

            for row in range(chunk_start, chunk_start + count):
                offset = (row - chunk_start) * RECORD_BYTES + CARD_OFFSET
                distributed_chunk[offset : offset + CARD_BYTES] = card_bytes(
                    base_card_start + row % existing_cards
                )

            while next_selected is not None and next_selected[1] < chunk_start + count:
                card_index, row = next_selected
                offset = (row - chunk_start) * RECORD_BYTES + CARD_OFFSET
                distributed_chunk[offset : offset + CARD_BYTES] = card_bytes(
                    new_card_start + card_index
                )
                shard_counts[row // shard_rows] += 1
                next_selected = next(selected, None)

            distributed.write(distributed_chunk)
            chunk_start += count

    if next_selected is not None:
        raise ValueError("not all selected rows were patched")

    with target.open("rb") as distributed:
        for card_index, row in enumerate(selected_rows):
            distributed.seek(row * RECORD_BYTES + CARD_OFFSET)
            actual = distributed.read(CARD_BYTES)
            expected = card_bytes(new_card_start + card_index)
            if actual != expected:
                raise ValueError(f"row {row}: distributed card validation failed")

    expected_per_shard = new_cards / shards
    max_deviation = max(abs(count - expected_per_shard) for count in shard_counts)
    print(f"seed={seed} rows={rows} new_cards={new_cards}")
    print(
        f"fresh range={new_card_start:016d}.."
        f"{new_card_start + new_cards - 1:016d}"
    )
    print(f"selected row range={selected_rows[0]}..{selected_rows[-1]}")
    print(f"per-shard counts={','.join(map(str, shard_counts))}")
    print(f"maximum shard deviation={math.ceil(max_deviation)}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--target", type=Path, required=True)
    parser.add_argument("--rows", type=int, default=50_000_000)
    parser.add_argument("--existing-cards", type=int, default=1_000_000)
    parser.add_argument("--new-cards", type=int, default=500_000)
    parser.add_argument("--base-card-start", type=int, default=DEFAULT_BASE_CARD_START)
    parser.add_argument("--new-card-start", type=int, default=DEFAULT_NEW_CARD_START)
    parser.add_argument("--seed", type=int, default=20_260_822)
    parser.add_argument("--shards", type=int, default=8)
    args = parser.parse_args()
    distribute_cards(
        args.source,
        args.target,
        args.rows,
        args.existing_cards,
        args.new_cards,
        args.base_card_start,
        args.new_card_start,
        args.seed,
        args.shards,
    )


if __name__ == "__main__":
    main()
