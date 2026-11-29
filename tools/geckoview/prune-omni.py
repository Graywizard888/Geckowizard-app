#!/usr/bin/env python3
"""Drop files from a Gecko omni.ja while keeping its optimised (preload) layout.

Run it through the Firefox tree's Python so mozpack is importable:
  ./mach python prune-omni.py IN.ja OUT.ja --drop REGEX [--drop REGEX ...] [--dry-run]

A plain `zip` repack would lose the preload ordering that Gecko uses to start faster, so this
uses Mozilla's own JarReader/JarWriter and copies the other entries without recompressing them.
"""
import argparse
import re
import sys

from mozpack.mozjar import JarReader, JarWriter


def fmt(n):
    return f"{n / 1048576:.2f} MB"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("--drop", action="append", default=[], metavar="REGEX",
                    help="drop entries whose path matches (re.search); repeatable")
    ap.add_argument("--dry-run", action="store_true", help="only report what would be dropped")
    args = ap.parse_args()

    drops = [re.compile(r) for r in args.drop]
    reader = JarReader(args.src)
    last_preloaded = reader.last_preloaded
    entries = list(reader)
    order = [e.filename for e in entries]

    kept, dropped = [], []
    for e in entries:
        (dropped if any(rx.search(e.filename) for rx in drops) else kept).append(e)

    saved = sum(e.uncompressed_size for e in dropped)
    saved_packed = sum(e.compressed_size for e in dropped)
    print(f"omni.ja: {len(entries)} entries, dropping {len(dropped)} "
          f"({fmt(saved)} unpacked, {fmt(saved_packed)} packed)")
    for rx in drops:
        n = sum(1 for e in dropped if rx.search(e.filename))
        print(f"  {n:5d} files  {rx.pattern}")
    if args.dry_run:
        return 0

    kept_names = {e.filename for e in kept}
    with JarWriter(file=args.dst) as out:
        for e in kept:
            out.add(e.filename, e, compress=e.compress)
        if last_preloaded:
            cut = order.index(last_preloaded) + 1
            out.preload([n for n in order[:cut] if n in kept_names])

    # Re-open to prove the result is readable and still optimised.
    check = JarReader(args.dst)
    count = sum(1 for _ in check)
    if count != len(kept):
        print(f"ERROR: wrote {len(kept)} entries but read back {count}", file=sys.stderr)
        return 1
    print(f"wrote {args.dst}: {count} entries, optimised layout: {check.is_optimized}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
