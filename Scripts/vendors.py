"""Convert a local Wireshark manuf snapshot to a compact, longest-prefix search table.

Source: https://www.wireshark.org/download/automated/data/manuf.gz
Keep updates manual. The source asks for at most one download a week.
"""
from pathlib import Path
import sys

names = {}
for line in Path(sys.argv[1]).read_text().splitlines():
    if not line or line.startswith("#"):
        continue
    prefix, short, *description = line.split("\t")
    address, sep, count = prefix.strip().partition("/")
    size = int(count) if sep else 24
    if size not in (24, 28, 36):
        continue
    key = address.replace(":", "").lower()[:size // 4]
    if len(key) != size // 4 or int(key[:2], 16) & 3:
        continue
    names[key] = " ".join(description).strip() or short.strip()
if len(names) < 30000:
    raise ValueError("incomplete registry")
Path("Resources/vendors.tsv").write_text("".join(f"{k}\t{v}\n" for k, v in sorted(names.items())))
