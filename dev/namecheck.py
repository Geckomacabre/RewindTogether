"""
Which Blueprint names the mod reads are not in the game's dump?

    py dev/namecheck.py [dump folder]     # default: ~/RetroRewind-decomp/full-20261203

REPORTED (live, 4 Dec 2026, 1.9.6): five of the eight rooms on a guest's store
expansion map read the widget's design-time "Text Block / 9999$". The mod named
the rooms by the October build's field names; this build renamed five of them.
A name that is not there fails quietly (UE.TryGet returns nil), so drift like
that only shows as wrong text on somebody's screen. This lists every quoted
name the scripts read through TryGet / TryCall / TrySet, and every widget-like
name in their tables, that the dump's bp/ and widgets/ text does not contain.
Engine (C++) names are not in the dump and are listed too: read the list, do
not treat it as a failure.
"""
import glob
import os
import re
import sys

dump = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/RetroRewind-decomp/full-20261203")
here = os.path.dirname(os.path.abspath(__file__))
scripts = os.path.join(here, "..", "Mods", "RewindTogether", "Scripts")

texts = []
for pattern in ("bp/*.txt", "widgets/*.txt"):
    for path in glob.glob(os.path.join(dump, pattern)):
        with open(path, encoding="utf-8", errors="ignore") as f:
            texts.append(f.read())
if not texts:
    sys.exit("no dump at " + dump)
corpus = "\n".join(texts)

CALLS = re.compile(r'(?:TryGet|TryCall|TrySet)\([^,()]+,\s*"([^"]+)"')
WIDGETISH = re.compile(r'"((?:UI_|Txt_|txt_|Text_|btn_|Button_)[A-Za-z0-9_ -]+'
                       r'|[A-Za-z0-9 ]+_(?:WrapBox|Grid|ScrollBox|VerticalBox|HorizontalBox)[A-Za-z0-9_]*)"')

found = 0
for path in sorted(glob.glob(os.path.join(scripts, "*.lua"))):
    with open(path, encoding="utf-8") as f:
        src = f.read()
    names = set(CALLS.findall(src)) | set(WIDGETISH.findall(src))
    missing = sorted(n for n in names if n not in corpus)
    if missing:
        found += len(missing)
        print(os.path.basename(path) + ": " + ", ".join(missing))
print(f"{found} name(s) not in the dump (engine names expected among them)")
