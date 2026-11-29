#!/usr/bin/env python3
"""Geckowizard: show what takes space inside a GeckoView AAR, to decide what to trim next.

Usage:
  python3 inspect-aar.py geckoview.aar
  python3 inspect-aar.py mine.aar --compare official.aar     # what did the trim save?
  python3 inspect-aar.py mine.aar --out report.md --top 40

Reads the AAR, then looks inside assets/omni.ja, classes.jar and every .so (ELF sections).
Only the Python 3 standard library is needed. Nothing is written except the optional --out file.
"""
import argparse
import collections
import io
import re
import struct
import subprocess
import sys
import tempfile
import zipfile

# (label, regex on the flattened path, what it is). Candidates only: check before removing.
HINTS = [
    ("DevTools / remote debugging", r"(^|/)(devtools|remote)/", "Only needed for remote debugging; CDP and BiDi live under remote/"),
    ("PDF viewer (pdf.js)", r"pdfjs", "Removing it means PDFs download instead of opening in the browser"),
    ("Translations (ML)", r"translations|onnx|bergamot", "On-device translation models and runtime"),
    ("Other locales", r"(localization/(?!en-US/)[a-z]{2,3}(-[A-Za-z]+)?/|chrome/(?!en-US/)[a-z]{2,3}(-[A-Za-z]+)?/locale/)", "Strings for languages other than en-US; an en-US-only build omits them"),
    ("Hyphenation dictionaries", r"hyphenation/.*\.dic$", "Line-breaking dictionaries for many languages"),
    ("Search engine config", r"search-extensions|searchplugins|search-config", "Bundled search engines; the app has its own default"),
    ("Fonts", r"\.(ttf|otf|woff2?)$", "Bundled fonts; Android system fonts cover most scripts"),
    ("Media decoders", r"libmozavcodec|libmozavutil|ffvpx|libopus|libvorbis|libdav1d|libvpx", "Software codecs; hardware decode does not need them"),
    ("Crypto / NSS", r"libnss3|libsoftokn3|libfreebl3|libnssckbi|libssl3", "Required for TLS; not a trim target"),
    ("Debug / symbols", r"\.(sym|pdb|debug)$|\.debug_|\.symtab|\.strtab", "Should be absent in a release build"),
    ("Tests / examples", r"(^|/)(test|tests|testing|gtest|mochitest)/", "Test content that slipped into the package"),
    ("Source maps and docs", r"\.(map|md|txt|html)$", "Check for stray docs and source maps"),
]


def fmt(n):
    n = float(n)
    for unit in ("B", "KB", "MB", "GB"):
        if abs(n) < 1024 or unit == "GB":
            return f"{n:,.0f} {unit}" if unit == "B" else f"{n:,.2f} {unit}"
        n /= 1024


def pct(part, whole):
    return f"{(100.0 * part / whole):5.1f}%" if whole else "   n/a"


def table(rows, headers, out):
    widths = [max(len(str(r[i])) for r in [headers] + rows) for i in range(len(headers))]
    line = lambda r: "  ".join(str(c).ljust(widths[i]) if i == 0 else str(c).rjust(widths[i]) for i, c in enumerate(r))
    out.append(line(headers))
    out.append("  ".join("-" * w for w in widths))
    out.extend(line(r) for r in rows)
    out.append("")


def list_inner(zf, name):
    """Yield (path, compressed, uncompressed) for a nested zip (omni.ja, .jar)."""
    data = zf.read(name)
    try:
        inner = zipfile.ZipFile(io.BytesIO(data))
        for sub in inner.infolist():
            if not sub.is_dir():
                yield sub.filename, sub.compress_size, sub.file_size
        return
    except zipfile.BadZipFile:
        pass
    # omni.ja has a non-standard central directory that Python rejects; `unzip -v` copes with it.
    with tempfile.NamedTemporaryFile(suffix=".zip") as tmp:
        tmp.write(data)
        tmp.flush()
        try:
            res = subprocess.run(["unzip", "-v", tmp.name], capture_output=True, text=True, check=False)
        except FileNotFoundError:
            print(f"note: cannot open {name}: install unzip (sudo apt install unzip)", file=sys.stderr)
            return
    row = re.compile(r"^\s*(\d+)\s+\S+\s+(\d+)\s+\S+\s+\S+\s+\S+\s+[0-9a-f]{8}\s+(.+)$")
    for line in res.stdout.splitlines():
        m = row.match(line)
        if m and not m.group(3).endswith("/"):
            yield m.group(3), int(m.group(2)), int(m.group(1))


def flatten(path):
    """Return {flat_path: (compressed, uncompressed)} for the AAR plus omni.ja and jar contents."""
    flat = {}
    with zipfile.ZipFile(path) as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            flat[info.filename] = (info.compress_size, info.file_size)
            if info.filename.endswith(("omni.ja", ".jar")):
                tag = info.filename.rsplit("/", 1)[-1]
                for sub_name, sub_c, sub_u in list_inner(zf, info.filename):
                    flat[f"{tag}!/{sub_name}"] = (sub_c, sub_u)
    return flat


def group(flat, keyfn, only=None):
    out = collections.OrderedDict()
    for name, (c, u) in flat.items():
        if only and not only(name):
            continue
        key = keyfn(name)
        if key is None:
            continue
        a = out.setdefault(key, [0, 0, 0])
        a[0] += c
        a[1] += u
        a[2] += 1
    return out


def rows_from(groups, top):
    items = sorted(groups.items(), key=lambda kv: -kv[1][1])[:top]
    return [[k, fmt(v[0]), fmt(v[1]), v[2]] for k, v in items]


def elf_sections(data):
    """Section name -> size for a little-endian ELF64 file; empty dict on failure."""
    if data[:4] != b"\x7fELF" or data[4] != 2:
        return {}
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
    if not shoff or not shnum:
        return {}
    secs = []
    for i in range(shnum):
        base = shoff + i * shentsize
        name, _t, _f, _a, off, size = struct.unpack_from("<IIQQQQ", data, base)
        secs.append((name, off, size))
    _, stroff, strsize = secs[shstrndx]
    strtab = data[stroff:stroff + strsize]
    result = {}
    for name, _off, size in secs:
        end = strtab.find(b"\0", name)
        result[strtab[name:end].decode("ascii", "replace")] = size
    return result


def report(path, top, out):
    flat = flatten(path)
    total_c = sum(v[0] for k, v in flat.items() if "!/" not in k)
    total_u = sum(v[1] for k, v in flat.items() if "!/" not in k)
    out.append(f"# AAR size report: {path}\n")
    out.append(f"AAR packed {fmt(total_c)}, unpacked {fmt(total_u)}, "
               f"{sum(1 for k in flat if '!/' not in k)} entries\n")

    out.append("## By top-level part (what you ship)")
    g = group(flat, lambda n: n.split("/")[0] if "/" in n else n, only=lambda n: "!/" not in n)
    table([[r[0], r[1], r[2], pct(g[r[0]][0], total_c), r[3]] for r in rows_from(g, 20)],
          ["part", "packed", "unpacked", "of AAR", "files"], out)

    out.append("## Native libraries (jni/)")
    so = {k: v for k, v in flat.items() if k.endswith(".so") and "!/" not in k}
    rows = [[k, fmt(v[0]), fmt(v[1])] for k, v in sorted(so.items(), key=lambda kv: -kv[1][1])]
    table(rows, ["library", "packed", "unpacked"], out)

    with zipfile.ZipFile(path) as zf:
        for name in sorted(so, key=lambda n: -so[n][1])[:3]:
            secs = elf_sections(zf.read(name))
            if not secs:
                continue
            out.append(f"### ELF sections: {name}")
            stripped = ".symtab" not in secs
            debug = sum(s for n, s in secs.items() if n.startswith(".debug"))
            out.append(f"symbols stripped: {'yes' if stripped else 'NO (strip it)'} | debug data: {fmt(debug)}")
            top_secs = sorted(secs.items(), key=lambda kv: -kv[1])[:10]
            table([[n, fmt(s)] for n, s in top_secs], ["section", "size"], out)

    omni = {k: v for k, v in flat.items() if k.startswith("omni.ja!/")}
    if omni:
        out.append("## omni.ja by directory (unpacked, 2 levels)")
        g = group(flat, lambda n: "/".join(n[len("omni.ja!/"):].split("/")[:2]), only=lambda n: n.startswith("omni.ja!/"))
        tot = sum(v[1] for v in omni.values())
        table([[r[0], r[1], r[2], pct(g[r[0]][1], tot), r[3]] for r in rows_from(g, top)],
              ["directory", "packed", "unpacked", "of omni", "files"], out)
        out.append("## omni.ja by file type")
        g = group(flat, lambda n: (n.rsplit(".", 1)[-1].lower() if "." in n.rsplit("/", 1)[-1] else "(none)"),
                  only=lambda n: n.startswith("omni.ja!/"))
        table(rows_from(g, 15), ["extension", "packed", "unpacked", "files"], out)

    jars = {k: v for k, v in flat.items() if k.startswith("classes.jar!/") and k.endswith(".class")}
    if jars:
        out.append("## Java classes by package (unpacked, 4 levels)")
        g = group(flat, lambda n: ".".join(n[len("classes.jar!/"):].split("/")[:-1][:4]) or "(root)",
                  only=lambda n: n.startswith("classes.jar!/") and n.endswith(".class"))
        table(rows_from(g, top), ["package", "packed", "unpacked", "classes"], out)

    out.append(f"## Largest {top} files overall (unpacked)")
    leaves = {k: v for k, v in flat.items() if not k.endswith(("omni.ja", ".jar"))}
    big = sorted(leaves.items(), key=lambda kv: -kv[1][1])[:top]
    table([[k, fmt(v[0]), fmt(v[1])] for k, v in big], ["file", "packed", "unpacked"], out)

    out.append("## Trim candidates found in this AAR (verify before removing)")
    rows = []
    for label, rx, note in HINTS:
        r = re.compile(rx)
        hit = [(k, v) for k, v in leaves.items() if r.search(k)]
        if hit:
            rows.append([label, fmt(sum(v[1] for _, v in hit)), len(hit), note])
    table(rows or [["none matched", "", "", ""]], ["candidate", "unpacked", "files", "note"], out)
    return flat


def compare(new, old, top, out):
    out.append("# Compare: mine vs reference\n")
    nu = sum(v[1] for k, v in new.items() if "!/" not in k)
    ou = sum(v[1] for k, v in old.items() if "!/" not in k)
    nc = sum(v[0] for k, v in new.items() if "!/" not in k)
    oc = sum(v[0] for k, v in old.items() if "!/" not in k)
    out.append(f"packed:   {fmt(oc)} -> {fmt(nc)}  ({fmt(nc - oc)}, {pct(nc - oc, oc).strip()})")
    out.append(f"unpacked: {fmt(ou)} -> {fmt(nu)}  ({fmt(nu - ou)}, {pct(nu - ou, ou).strip()})\n")
    names = set(new) | set(old)
    deltas = []
    for n in names:
        if n.endswith(("omni.ja", ".jar")) and "!/" not in n:
            continue
        d = new.get(n, (0, 0))[1] - old.get(n, (0, 0))[1]
        if d:
            deltas.append((n, old.get(n, (0, 0))[1], new.get(n, (0, 0))[1], d))
    out.append(f"## Biggest changes by file (top {top})")
    deltas.sort(key=lambda r: r[3])
    table([[n, fmt(o), fmt(nw), fmt(d)] for n, o, nw, d in deltas[:top]],
          ["file", "reference", "mine", "change"], out)
    out.append("## Biggest growth (should be empty or tiny)")
    growth = [r for r in reversed(deltas) if r[3] > 0][:10]
    table([[n, fmt(o), fmt(nw), fmt(d)] for n, o, nw, d in growth] or [["none", "", "", ""]],
          ["file", "reference", "mine", "change"], out)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("aar")
    ap.add_argument("--compare", metavar="REFERENCE_AAR", help="AAR to compare against (e.g. the official one)")
    ap.add_argument("--top", type=int, default=25, help="rows per table (default 25)")
    ap.add_argument("--out", help="also write the report to this file")
    args = ap.parse_args()

    out = []
    flat = report(args.aar, args.top, out)
    if args.compare:
        compare(flat, flatten(args.compare), args.top, out)
    text = "\n".join(out)
    print(text)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as fh:
            fh.write(text + "\n")
        print(f"report written to {args.out}", file=sys.stderr)


if __name__ == "__main__":
    main()
