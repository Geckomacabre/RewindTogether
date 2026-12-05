"""Build the release zip: dist/RewindTogether-<version>.zip

    py dev/package.py            # stage into dist/RewindTogether-<version>/ and zip it
    py dev/package.py --check    # only the checks below: writes nothing, downloads nothing

Refuses to package (and --check reports) when:
    mod.json, net.lua and VERSION.txt disagree on the version;
    launcher/dist/RewindTogetherLauncher.exe is not stamped with that version, or is older
    than the launcher's source (run launcher/publish.ps1 first);
    native/RewindNative.dll is missing or older than RewindNative.cpp (run build.bat);
    a require("x") in Scripts has no Scripts/x.lua (an untracked or forgotten module);
    config.lua is a tester's (UseSteamP2P = true), or a listed file is missing.

What goes in (the launcher installs the mod from the copy next to it; see
launcher/README.md, "Before a public release"):

    RewindTogetherLauncher.exe
    Mods/RewindTogether/mod.json, Scripts/*.lua, native/RewindNative.dll
    Mods/UE4SS/UE4SS_v<pinned>/ - the exact UE4SS build the launcher
    installs, unmodified but UNPACKED (Nexus blocks a zip inside a zip),
    plus its LICENSE (MIT). The launcher installs from it with no
    download; the zip is fetched once into dist/cache/ and checked
    against the sha256 pinned in Core/Ue4ssSetup.cs
    README.md, HOW TO PLAY - START HERE.txt, VERSION.txt
    Extras/ - the two port tools the README and the mod's own messages
    name (nobody needs them for Steam joining, so they stay out of sight)
    Source/RewindNative/ - the native helper's source, so nobody has to
    trust a DLL they cannot read

What stays out: dev/, test/, the launcher's source, the 1.6 installer and
tunnel (superseded by the launcher), the old Engine.ini profiles (the mod
sets the net driver and port at runtime), MODLOG.md and PROJECT.md, and
anything from the game.
"""
import hashlib
import json
import os
import re
import shutil
import sys
import urllib.request
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MOD = os.path.join(ROOT, "Mods", "RewindTogether")

FILES = [
    ("launcher/dist/RewindTogetherLauncher.exe", "RewindTogetherLauncher.exe"),
    ("LICENSE", "LICENSE.txt"),
    ("README.md", "README.md"),
    ("HOW TO PLAY - START HERE.txt", "HOW TO PLAY - START HERE.txt"),
    ("VERSION.txt", "VERSION.txt"),
    ("OPEN PORT FOR FRIENDS - Double click me.bat", "Extras/OPEN PORT FOR FRIENDS - Double click me.bat"),
    ("Enable-DirectHosting.ps1", "Extras/Enable-DirectHosting.ps1"),
    ("Disable-DirectHosting.bat", "Extras/Disable-DirectHosting.bat"),
    ("CHECK CONNECTION - Double click me.bat", "Extras/CHECK CONNECTION - Double click me.bat"),
    ("Check-Connection.ps1", "Extras/Check-Connection.ps1"),
    ("native/RewindNative/RewindNative.cpp", "Source/RewindNative/RewindNative.cpp"),
    ("native/RewindNative/build.bat", "Source/RewindNative/build.bat"),
]


def fail(msg):
    print("PACKAGE FAILED: " + msg)
    sys.exit(1)


EXTRAS_README = """You do not need anything in this folder to play.

HOST and JOIN in RewindTogetherLauncher.exe connect friends through Steam:
no IP addresses, no ports, nothing to open on your router.

These tools are only for playing WITHOUT Steam's connection (Join by address):

  OPEN PORT FOR FRIENDS - Double click me.bat
      On the HOST's PC: opens UDP 27015 in Windows Firewall and asks the
      router to forward it (UPnP). Disable-DirectHosting.bat undoes it.

  CHECK CONNECTION - Double click me.bat
      Shows your address and checks the game really is listening.
"""


def ue4ss_pin():
    """The pinned UE4SS zip, as the launcher knows it (one source of truth)."""
    cs = open(os.path.join(ROOT, "launcher", "RewindTogether.Launcher", "Core", "Ue4ssSetup.cs"), encoding="utf-8").read()
    def const(name):
        m = re.search(r"const\s+\w+\s+" + name + r"\s*=\s*\"?([^\";]+)\"?;", cs)
        if not m:
            fail("cannot read " + name + " from Ue4ssSetup.cs")
        return m.group(1)
    return const("PinnedFileName"), const("PinnedUrl"), const("PinnedSha256"), int(const("PinnedSize").replace("_", ""))


def fetch_ue4ss():
    """Downloads the pinned UE4SS zip once into dist/cache/ and verifies it. Returns its path."""
    name, url, sha, size = ue4ss_pin()
    cache = os.path.join(ROOT, "dist", "cache")
    os.makedirs(cache, exist_ok=True)
    path = os.path.join(cache, name)
    if not (os.path.isfile(path) and os.path.getsize(path) == size and sha256(path) == sha):
        print(f"fetch   {url}")
        part = path + ".part"
        try:
            with urllib.request.urlopen(url, timeout=60) as r, open(part, "wb") as f:
                shutil.copyfileobj(r, f)
        except OSError as e:
            fail(f"could not download {name} ({e}). Put the file in {cache} by hand and run again.")
        if os.path.getsize(part) != size or sha256(part) != sha:
            os.remove(part)
            fail(f"{name} from GitHub is not the pinned build (size or sha256 differ) - nothing was packaged")
        os.replace(part, path)
    return path


def exe_version(path):
    """The ProductVersion a .NET publish stamps into the exe's version resource ("1.9.5+<sha>" ->
    "1.9.5"), or None. A single-file exe also carries the version resources of the native .NET
    DLLs it bundles, so only a version block that names the launcher itself counts."""
    with open(path, "rb") as f:
        head = f.read(32 << 20)
    key = "ProductVersion".encode("utf-16-le") + b"\0\0"
    own = "RewindTogetherLauncher".encode("utf-16-le")
    i = head.find(key)
    while i >= 0 and own not in head[max(0, i - 2048):i + 2048]:
        i = head.find(key, i + 2)
    if i < 0:
        return None
    j = i + len(key)
    while head[j:j + 2] == b"\0\0":
        j += 2
    k = j
    while k + 1 < len(head) and head[k:k + 2] != b"\0\0":
        k += 2
    try:
        value = head[j:k].decode("utf-16-le")
    except UnicodeDecodeError:
        return None
    m = re.match(r"\s*([0-9]+(?:\.[0-9]+)*(?:-[0-9A-Za-z.-]+)?)", value)
    return m.group(1) if m else None


def newest(paths):
    """(mtime, path) of the newest file under the given files/folders."""
    best = (0.0, None)
    for p in paths:
        if os.path.isfile(p):
            best = max(best, (os.path.getmtime(p), p))
        for dirpath, dirnames, files in os.walk(p):
            dirnames[:] = [d for d in dirnames if d not in ("bin", "obj")]
            for f in files:
                full = os.path.join(dirpath, f)
                best = max(best, (os.path.getmtime(full), full))
    return best


def missing_requires():
    """require("x") in Scripts with no Scripts/x.lua: the module would be missing in the zip."""
    scripts = os.path.join(MOD, "Scripts")
    have = {n[:-4] for n in os.listdir(scripts) if n.endswith(".lua")}
    missing = set()
    for n in sorted(os.listdir(scripts)):
        if n.endswith(".lua"):
            text = open(os.path.join(scripts, n), encoding="utf-8").read()
            for mod in re.findall(r"""\brequire\s*\(?\s*["']([\w.]+)["']""", text):
                if mod not in have:
                    missing.add(f"{mod} (required by {n})")
    return sorted(missing)


def check(version):
    """Everything that makes a zip wrong, as a list of problems (empty = fine). Reads only."""
    problems = []
    cfg = open(os.path.join(MOD, "Scripts", "config.lua"), encoding="utf-8").read()
    if re.search(r"^\s*Config\.UseSteamP2P\s*=\s*true", cfg, re.M):
        problems.append("config.lua has UseSteamP2P = true - not the shipped default")

    dll = os.path.join(MOD, "native", "RewindNative.dll")
    cpp = os.path.join(ROOT, "native", "RewindNative", "RewindNative.cpp")
    if not os.path.isfile(dll):
        problems.append("native/RewindNative.dll is missing - run native\\RewindNative\\build.bat")
    elif os.path.getmtime(cpp) > os.path.getmtime(dll):
        problems.append("native/RewindNative.dll is older than RewindNative.cpp - run native\\RewindNative\\build.bat")

    exe = os.path.join(ROOT, "launcher", "dist", "RewindTogetherLauncher.exe")
    if os.path.isfile(exe):
        stamped = exe_version(exe)
        if stamped != version:
            problems.append(f"RewindTogetherLauncher.exe is stamped {stamped}, not {version} - run launcher\\publish.ps1")
        src_time, src = newest([os.path.join(ROOT, "launcher", "RewindTogether.Launcher")])
        if src and src_time > os.path.getmtime(exe):
            problems.append(f"RewindTogetherLauncher.exe is older than its source ({os.path.relpath(src, ROOT)}) - run launcher\\publish.ps1")

    for name in missing_requires():
        problems.append("Scripts has no module " + name)

    for src, _ in FILES:
        if not os.path.isfile(os.path.join(ROOT, src)):
            problems.append("missing " + src)
    return problems


def versions():
    mod_json = json.load(open(os.path.join(MOD, "mod.json"), encoding="utf-8"))
    net = open(os.path.join(MOD, "Scripts", "net.lua"), encoding="utf-8").read()
    m = re.search(r'Net\.VERSION\s*=\s*"([^"]+)"', net)
    ver_txt = open(os.path.join(ROOT, "VERSION.txt"), encoding="utf-8").read()
    v = re.search(r"Version:\s*([0-9][0-9.]*)", ver_txt)
    return mod_json.get("version"), m and m.group(1), v and v.group(1)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    args = sys.argv[1:]
    if any(a not in ("--check",) for a in args):
        fail("usage: py dev/package.py [--check]")
    only_check = "--check" in args

    mod_v, net_v, txt_v = versions()
    if not (mod_v and mod_v == net_v == txt_v):
        fail(f"versions disagree: mod.json {mod_v}, net.lua {net_v}, VERSION.txt {txt_v}")
    version = mod_v

    problems = check(version)
    if only_check:
        name, _, sha, size = ue4ss_pin()
        cached = os.path.join(ROOT, "dist", "cache", name)
        have = os.path.isfile(cached) and os.path.getsize(cached) == size and sha256(cached) == sha
        print(f"version {version} (mod.json, net.lua, VERSION.txt agree)")
        print(f"ue4ss   {name}: " + ("cached and verified" if have else "not cached - packaging downloads it once"))
        luas = [n for n in os.listdir(os.path.join(MOD, "Scripts")) if n.endswith(".lua")]
        print(f"mod     Mods/RewindTogether: mod.json, {len(luas)} Scripts/*.lua, native/RewindNative.dll")
        for _, dst in FILES:
            print(f"        {dst}")
        for p in problems:
            print("PROBLEM " + p)
        print("check: " + ("OK - nothing written" if not problems else f"{len(problems)} problem(s) - nothing written"))
        sys.exit(1 if problems else 0)
    if problems:
        fail("; ".join(problems))
    dll = os.path.join(MOD, "native", "RewindNative.dll")

    stage = os.path.join(ROOT, "dist", f"RewindTogether-{version}")
    if os.path.isdir(stage):
        shutil.rmtree(stage)
    os.makedirs(stage)

    for src, dst in FILES:
        s = os.path.join(ROOT, src)
        if not os.path.isfile(s):
            fail("missing " + src)
        d = os.path.join(stage, dst)
        os.makedirs(os.path.dirname(d), exist_ok=True)
        shutil.copy2(s, d)

    target = os.path.join(stage, "Mods", "RewindTogether")
    os.makedirs(os.path.join(target, "Scripts"))
    os.makedirs(os.path.join(target, "native"))
    shutil.copy2(os.path.join(MOD, "mod.json"), target)
    for name in sorted(os.listdir(os.path.join(MOD, "Scripts"))):
        if name.endswith(".lua"):
            shutil.copy2(os.path.join(MOD, "Scripts", name), os.path.join(target, "Scripts"))
    shutil.copy2(dll, os.path.join(target, "native"))

    # UE4SS, unmodified, UNPACKED: Nexus blocks an archive inside an archive (its scanner cannot
    # look inside). The launcher checks UE4SS.dll's and dwmapi.dll's sha256 before installing.
    ue4ss_zip = fetch_ue4ss()
    ue4ss_dir = os.path.join(stage, "Mods", "UE4SS")
    unpacked = os.path.join(ue4ss_dir, ue4ss_pin()[0][:-len(".zip")])
    os.makedirs(unpacked)
    with zipfile.ZipFile(ue4ss_zip) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            dest = os.path.normpath(os.path.join(unpacked, info.filename))
            if not dest.startswith(unpacked + os.sep):
                fail("unsafe path in the UE4SS zip: " + info.filename)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with z.open(info) as src, open(dest, "wb") as dst:
                shutil.copyfileobj(src, dst)
        with z.open("ue4ss/LICENSE") as src, open(os.path.join(ue4ss_dir, "LICENSE.txt"), "wb") as dst:
            shutil.copyfileobj(src, dst)

    # Notepad-friendly line ends, like the other .txt files in the zip.
    with open(os.path.join(stage, "Extras", "README.txt"), "w", encoding="utf-8", newline="\r\n") as f:
        f.write(EXTRAS_README)

    zpath = stage + ".zip"
    if os.path.exists(zpath):
        os.remove(zpath)
    with zipfile.ZipFile(zpath, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for dirpath, _, files in os.walk(stage):
            for f in sorted(files):
                full = os.path.join(dirpath, f)
                z.write(full, os.path.join(f"RewindTogether-{version}", os.path.relpath(full, stage)))

    print(f"staged  {stage}")
    print(f"zip     {zpath}  ({os.path.getsize(zpath):,} bytes)")
    print(f"sha256  {sha256(zpath)}")
    with zipfile.ZipFile(zpath) as z:
        nested = [n for n in z.namelist() if n.lower().endswith((".zip", ".7z", ".rar"))]
    if nested:
        fail("an archive inside the release zip (Nexus blocks these): " + ", ".join(nested))
    for rel in ("RewindTogetherLauncher.exe", "Mods/RewindTogether/native/RewindNative.dll",
                "Mods/UE4SS/" + ue4ss_pin()[0][:-len(".zip")] + "/ue4ss/UE4SS.dll"):
        print(f"        {rel}  {sha256(os.path.join(stage, rel))[:16]}")


if __name__ == "__main__":
    main()
