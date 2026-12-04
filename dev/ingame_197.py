"""
The 1.9.7 in-game check, automated: about ten minutes against a running host
and guest (both with the dev bridge on), instead of 45 minutes of play.

    py dev/ingame_197.py                 # run everything (host = slot A, guest = slot B)
    py dev/ingame_197.py --list          # what it checks, and what stays MANUAL
    py dev/ingame_197.py --dry-run       # the whole run against fakes (no game): parsing and report
    py dev/ingame_197.py --only doors,tapeart
    py dev/ingame_197.py --host A --guest B --prof-secs 300

Setup (dev/coop_test.py): the host's game with its save loaded and hosting
(rt.host), one guest joined with `py dev/coop_test.py guest-only`, both with
Binaries\\Win64\\RewindTogether.devbridge present.

What it does, in this order:
  1. `rt.prof start` on the host, and notes where both logs end.
  2. Every independent check in parallel (one bridge question at a time per
     game; log and file checks alongside), each with its own timeout.
  3. The few host-side actions the mod has a command for (the share-log
     request and its F3 answer, a replication fast pass), and what they log.
  4. After --prof-secs, `rt.prof` on the host: no passes of 8 ms or more,
     and passes per second about the frame rate.
  5. A screenshot of each window at the key checks and at the end, and a
     summary: PASS / FAIL / MANUAL with the evidence.
Reports and screenshots go to %RT_REPORTS% (default dev/runs/ingame-197)/<time>/.

SAFE BY DESIGN: the bridge Lua here only reads (positions, visibility,
material parents, door flags, widget texts, the camera). No transform or
physics writes, no hooks, nothing written to a save. The only things it makes
the game do are the mod's own commands: rt.prof, rt.sharelog ask (host),
sharelog.accept() (the guest's F3), and a replication fast pass (the same as
a new day's). Whatever only an eye can judge is MANUAL, with a screenshot.
Exit code: 1 if any check FAILED.
"""
import argparse
import concurrent.futures as cf
import json
import os
import re
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bridge  # noqa: E402

WIN64 = bridge.WIN64
LOG = os.path.join(WIN64, "RewindTogether.log")
REPORTS = os.environ.get("RT_REPORTS", os.path.join(os.path.dirname(os.path.abspath(__file__)), "runs", "ingame-197"))


# ----------------------------------------------------------------- results --

PASS, FAIL, MANUAL, SKIP = "PASS", "FAIL", "MANUAL", "SKIP"


class Result:
    def __init__(self, status, evidence, shots=None):
        self.status, self.evidence, self.shots = status, evidence, shots or []


def lua(code):
    """A snippet for one bridge line: comments and newlines out."""
    lines = []
    for l in code.strip().splitlines():
        l = l.strip()
        if l and not l.startswith("--"):
            lines.append(l)
    return "lua " + " ".join(lines)


# ------------------------------------------------------------------ games --

class Games:
    """The two running games: bridge questions (one at a time per game), logs
    and screenshots."""

    def __init__(self, host, guest, outdir):
        self.host, self.guest, self.outdir = host, guest, outdir
        self.locks = {host: threading.Lock(), guest: threading.Lock()}
        self.log_start = os.path.getsize(LOG) if os.path.exists(LOG) else 0
        self._pids = None

    def ask(self, slot, line, timeout=30):
        """The bridge's answer lines (">>>"/"<<<" markers dropped)."""
        with self.locks[slot]:
            try:
                text = bridge.send(slot, [line], timeout=timeout)
            except SystemExit as e:          # bridge.send gives up with SystemExit
                raise TimeoutError(str(e))
        out = []
        for l in text.splitlines():
            if l.startswith(">>> ") or l.startswith("<<< "):
                continue
            out.append(l)
        return out

    def value(self, slot, code, timeout=30):
        """The first `return` value of a Lua snippet, as a string."""
        lines = self.ask(slot, lua(code), timeout)
        for l in lines:
            if l.startswith("=> "):
                return l[3:]
        raise RuntimeError("no value from %s: %s" % (slot, " | ".join(lines)[:300]))

    def data(self, slot, code, timeout=30):
        """A snippet that returns a JSON-ish "k=v;k=v" string, as a dict."""
        v = self.value(slot, code, timeout)
        out = {}
        for part in v.split(";"):
            if "=" in part:
                k, _, val = part.partition("=")
                out[k.strip()] = val
        return out

    def slots(self):
        return bridge.slots()

    def log_lines(self, slot, since_start=False):
        if not os.path.exists(LOG):
            return []
        with open(LOG, encoding="utf-8", errors="replace") as fh:
            if since_start:
                fh.seek(self.log_start)
            text = fh.read()
        tag = "[RewindTogether:%s]" % slot
        return [l for l in text.splitlines() if tag in l]

    def wait_log(self, slot, pattern, timeout, since_start=True):
        rx = re.compile(pattern)
        t0 = time.time()
        while True:
            for l in self.log_lines(slot, since_start):
                if rx.search(l):
                    return l
            if time.time() - t0 >= timeout:
                return None
            time.sleep(1.0)

    def pids(self):
        if self._pids is None:
            try:
                import coop_test
                self._pids = coop_test.pids()
            except Exception:
                self._pids = []
        return self._pids

    def shot(self, name):
        """Each window to <outdir>/<name>-host.png and -guest.png. Paths taken."""
        got = []
        p = self.pids()
        if not p:
            return got
        try:
            import gw
        except BaseException:          # universal-modder missing: no screenshots, not a failure
            return got
        for who, pid in (("host", p[0]), ("guest", p[-1])):
            if who == "guest" and len(p) < 2:
                continue
            path = os.path.join(self.outdir, "%s-%s.png" % (name, who))
            try:
                gw.win.shot(path, hwnd=gw.hwnd(pid))
                got.append(path)
            except Exception:
                pass
        return got

    def file_exists(self, path):
        return os.path.exists(path) and os.path.getsize(path) > 0


# ------------------------------------------------------------------- Lua --
# Everything below only reads. Each returns "k=v;k=v".

LUA_MODE = '''
local UE = require("ue")
return "mode=" .. UE.NetModeName() .. ";pawn=" .. tostring(UE.alive(UE.GetPawn()))
'''

LUA_FPS = '''
local UE = require("ue")
local dt = UE.GetGameplayStatics():GetWorldDeltaSeconds(UE.GetWorld())
return "dt=" .. tostring(dt)
'''

LUA_EXPANSION = '''
local UE = require("ue")
local m = UE.findFirst("StoreExpansion_Machine_C")
local wc = m and UE.TryGet(m, "Widget")
local ok, w = false, nil
if UE.valid(wc) then ok, w = UE.TryCall(wc, "GetUserWidgetObject") end
if not (ok and UE.valid(w)) then return "rooms=nowidget" end
local function txt(o, f)
  local t = UE.TryGet(o, f)
  local s = nil
  if UE.valid(t) then pcall(function() s = t:GetText():ToString() end) end
  return s or "?"
end
local out = {}
for _, f in ipairs({"UI_StoreExpansion_Sector_A","UI_StoreExpansion_Sector_B","UI_StoreExpansion_Sector_C",
  "UI_StoreExpansion_Sector_Adult","UI_StoreExpansion_Sector_Northest_L","UI_StoreExpansion_Sector_Northest_R",
  "UI_StoreExpansion_Sector_ExtraStorage","UI_StoreExpansion_Sector_MagicScoop"}) do
  local s = UE.TryGet(w, f)
  if UE.valid(s) then
    out[#out+1] = f:gsub("UI_StoreExpansion_Sector_", "") .. "=" .. txt(s, "txt_name"):gsub("[;=|]", " ") .. "|" .. txt(s, "txt_Price"):gsub("[;=|]", " ")
  end
end
local un = 0
for _, e in ipairs(UE.findAll("StoreExpansion_C") or {}) do if UE.TryGet(e, "Unlocked") == true then un = un + 1 end end
out[#out+1] = "unlocked=" .. un
return table.concat(out, ";")
'''

# The material each tape's product asks for (tapeart.lua's own table) against
# the parent of what it wears now. Read only: TapeArt._wanted reads.
LUA_TAPEART = '''
local UE = require("ue")
local T = require("tapeart")
local n, wrong, waiting, holo, ex = 0, 0, 0, 0, ""
for _, a in ipairs(UE.findAll("Cartridge_Base_C") or {}) do
  if UE.alive(a) and UE.TryGet(a, "bHidden") ~= true then
    local ok, want = pcall(T._wanted, a)
    if ok and want then
      n = n + 1
      for _, w in ipairs(want) do
        if w.path:lower():find("holo") then holo = holo + 1 end
        local mi = UE.TryGet(a, w.prop)
        local par = UE.valid(mi) and UE.TryGet(mi, "Parent") or nil
        local p = UE.valid(par) and UE.pathOf(par) or "none"
        if p ~= w.path then
          wrong = wrong + 1
          if ex == "" then ex = (UE.ClassNameOf(a) .. " " .. w.prop .. " " .. tostring(p)):gsub("[;=]", " ") end
        end
      end
    elseif ok then waiting = waiting + 1 end
  end
end
local s = T.stats()
return ("tapes=%d;wrong=%d;waiting=%d;holo=%d;fixed=%d;failed=%d;example=%s"):format(n, wrong, waiting, holo,
  (s.vhs or 0) + (s.games or 0), s.failed or 0, ex)
'''

LUA_DOORS = '''
local D = require("doors")
return "doors=" .. table.concat(D._hostStates(), "|")
'''

LUA_MARKS = '''
local QM = require("questmarks")
return "marks=" .. table.concat(QM._hostMarks(), "|")
'''

LUA_GHOSTS = '''
local R = require("reconcile")
local s = R._stats()
local line = (R.report()[1] or ""):gsub("[;=]", " ")
return ("moved=%d;hidden=%d;shown=%d;looks=%d;line=%s"):format(s.moved or 0, s.hidden or 0, s.shown or 0, s.looks or 0, line)
'''

# Other players' pawns must not tick here (their look-at changed this
# player's crosshair), and this player's crosshair is shown.
LUA_CROSSHAIR = '''
local UE = require("ue")
local mine = UE.GetPawn()
local others, ticking = 0, 0
for _, p in ipairs(UE.findAll("Player_Character_C") or {}) do
  if UE.alive(p) and not UE.sameObject(p, mine) then
    others = others + 1
    local ok, on = pcall(function() return p:IsActorTickEnabled() end)
    if ok and on == true then ticking = ticking + 1 end
  end
end
local hud = FindFirstOf("UI_Player_Interface_C")
local ch = UE.valid(hud) and UE.TryGet(hud, "UI_Player_Crosshair") or nil
local vis = "?"
if UE.valid(ch) then local ok, v = pcall(function() return ch:IsVisible() end) if ok then vis = tostring(v) end end
return ("others=%d;ticking=%d;crosshair=%s"):format(others, ticking, vis)
'''

LUA_TOOLKEYS = '''
local UE = require("ue")
local hud = FindFirstOf("UI_Player_Interface_C")
if not UE.valid(hud) then return "hud=none" end
local out = {"hud=yes"}
for _, f in ipairs({"UI_Player_Tool-Build", "UI_Player_Tool-Move", "UI_Player_Tool-Mesh"}) do
  local b = UE.TryGet(hud, f)
  local k = UE.valid(b) and UE.TryGet(b, "InputKey") or nil
  local s = "?"
  if UE.valid(k) then pcall(function() s = k:GetText():ToString() end) end
  out[#out+1] = f:gsub("UI_Player_Tool%-", "") .. "=" .. s
end
return table.concat(out, ";")
'''

LUA_CAMERA = '''
local UE = require("ue")
local pc, pawn = UE.GetPlayerController(), UE.GetPawn()
local cm = UE.alive(pc) and UE.TryGet(pc, "PlayerCameraManager") or nil
local cam, feet, half = nil, nil, nil
pcall(function() cam = UE.vec(cm:GetCameraLocation()) end)
pcall(function() feet = UE.vec(pawn:K2_GetActorLocation()) end)
local cap = UE.alive(pawn) and UE.TryGet(pawn, "CapsuleComponent") or nil
if UE.valid(cap) then half = UE.TryGet(cap, "CapsuleHalfHeight") end
if not (cam and feet) then return "camera=none" end
return ("camZ=%.1f;actorZ=%.1f;eye=%.1f;half=%s"):format(cam.Z, feet.Z, cam.Z - feet.Z, tostring(half))
'''

LUA_ERRORS_SAFETY = '''
local S = require("safety")
local list = S.blockedList()
local names = {}
for _, e in ipairs(list) do names[#names+1] = tostring(e.op):gsub("[;=|]", " ") end
return "blocked=" .. #list .. ";ops=" .. table.concat(names, "|")
'''

LUA_SHARELOG_ACCEPT = 'return tostring(require("sharelog").accept())'


# ----------------------------------------------------------------- checks --

CHECKS = []


def check(key, title, plan, timeout=60, phase="parallel"):
    def deco(fn):
        CHECKS.append({"key": key, "title": title, "plan": plan, "timeout": timeout, "phase": phase, "fn": fn})
        return fn
    return deco


def kv(d, k, default=None):
    return d.get(k, default)


@check("session", "both games up: host ListenServer, guest Client, both with a pawn", "setup", 30, "first")
def c_session(g):
    h, gu = g.data(g.host, LUA_MODE), g.data(g.guest, LUA_MODE)
    ok = h.get("mode") == "ListenServer" and gu.get("mode") == "Client" \
        and h.get("pawn") == "true" and gu.get("pawn") == "true"
    return Result(PASS if ok else FAIL, "host %s, guest %s" % (h, gu))


@check("world", "the guest's store is the host's (tapes, boxes, shelves, decorations, NPCs, money/day/clock)",
       "Ghosts: bought boxes land visibly on the guest; no ghosts", 120)
def c_world(g):
    import worldcheck
    host = worldcheck.snapshot(g.host) if not DRY else FAKE_WORLD
    guest = worldcheck.snapshot(g.guest) if not DRY else FAKE_WORLD
    bad, lines = [], []
    for k in worldcheck.KINDS:
        hh, gg = host["pos"][k], guest["pos"][k]
        if not hh and not gg:
            continue
        paired, worst, only_h, only_g = worldcheck.pair(hh, gg, 40.0)
        lines.append("%s %d/%d paired %d worst %.0fcm" % (worldcheck.NAMES[k], len(hh), len(gg), paired, worst))
        # A tape or two in a customer's hand mid-step: 1% slack.
        if only_h + only_g > max(1, len(hh) // 100):
            bad.append("%s: %d only on host, %d only on guest" % (worldcheck.NAMES[k], only_h, only_g))
    hs, gs = dict(host["state"]), dict(guest["state"])
    for k in ("Money", "Level", "XP", "Day", "Weekday", "Season", "Weather"):
        if hs.get(k) != gs.get(k):
            bad.append("%s host %s guest %s" % (k, hs.get(k), gs.get(k)))
    lines.append("NPCs %d/%d" % (host["npc"], guest["npc"]))
    return Result(FAIL if bad else PASS, "; ".join(bad + lines))


@check("fastpass", "replication fast pass logged (guest: 'fast pass (...) done - fixed', host: 'replication: fast pass')",
       "Ghosts: fast pass lines after join and a new day", 90, "actions")
def c_fastpass(g):
    gl = g.wait_log(g.guest, r"fast pass \(.*\) done - fixed", 0, since_start=False)
    hl = g.wait_log(g.host, r"replication: fast pass", 0, since_start=False)
    if not (gl and hl):
        # The mod's own fast pass (what a new day starts), then the logs again.
        g.ask(g.host, lua('require("replication").hostBurst("ingame_197") return "ok"'))
        g.ask(g.guest, lua('require("replication").guestBurst("ingame_197") return "ok"'))
        gl = gl or g.wait_log(g.guest, r"fast pass \(.*\) done - fixed", 45)
        hl = hl or g.wait_log(g.host, r"replication: fast pass", 45)
    ev = "guest: %s | host: %s" % ((gl or "no line")[-160:], (hl or "no line")[-160:])
    if gl and hl:
        return Result(PASS, ev)
    # Both lines only appear when something needed fixing: no line is not a fault by itself.
    return Result(MANUAL, ev + " - nothing needed fixing this session? Check again after a new day")


@check("ghosts", "ghost check counts in the guest's status and hides nothing legitimate",
       "Ghosts: 'Ghost check (guest)' counts", 30)
def c_ghosts(g):
    d = g.data(g.guest, LUA_GHOSTS)
    looks = int(d.get("looks", "0") or 0)
    hidden_now = re.search(r"\((\d+) hidden now\)", d.get("line", ""))
    hidden_now = int(hidden_now.group(1)) if hidden_now else -1
    ev = "looks %d, %s" % (looks, d.get("line", ""))
    if looks <= 0:
        return Result(FAIL, ev + " - the check has not run on the guest")
    if hidden_now > 0:
        return Result(MANUAL, ev + " - is each one hidden really a ghost? (screenshot)", g.shot("ghosts"))
    return Result(PASS, ev)


@check("expansion", "expansion board: all 8 rooms named and priced on the guest, the same as the host",
       "Ghosts: the expansion board", 60)
def c_expansion(g):
    h, gu = g.data(g.host, LUA_EXPANSION), g.data(g.guest, LUA_EXPANSION)
    shots = g.shot("expansion")
    if gu.get("rooms") == "nowidget" or h.get("rooms") == "nowidget":
        return Result(FAIL, "no board widget: host %s guest %s" % (h, gu), shots)
    rooms = [k for k in h if k not in ("unlocked",)]
    bad = []
    for r in rooms:
        gv = gu.get(r, "missing")
        if "Text Block" in gv or "9999" in gv or gv != h[r]:
            bad.append("%s host '%s' guest '%s'" % (r, h[r], gv))
    if len(rooms) < 8:
        bad.append("only %d rooms on the host's board" % len(rooms))
    if h.get("unlocked") != gu.get("unlocked"):
        bad.append("unlocked host %s guest %s" % (h.get("unlocked"), gu.get("unlocked")))
    ev = "; ".join(bad) if bad else "; ".join("%s %s" % (r, gu[r]) for r in rooms) + "; unlocked %s" % gu.get("unlocked")
    return Result(FAIL if bad else PASS, ev, shots)


@check("tapeart", "tape art: 're-dressed N tape(s)' with N>0, and every tape on its product's material parent",
       "Tapes: tape art re-dressed N; holo tapes; cartridges not black", 90)
def c_tapeart(g):
    line = g.wait_log(g.guest, r"tape art: re-dressed (\d+) tape", 0, since_start=False)
    n = int(re.search(r"re-dressed (\d+)", line).group(1)) if line else 0
    d = g.data(g.guest, LUA_TAPEART, timeout=60)
    shots = g.shot("holo-tapes")
    wrong, tapes = int(d.get("wrong", "0")), int(d.get("tapes", "0"))
    ev = "log N=%d; %s" % (n, ", ".join("%s %s" % (k, d[k]) for k in ("tapes", "wrong", "waiting", "holo", "fixed", "failed", "example") if k in d))
    if tapes == 0:
        return Result(FAIL, ev + " - no tapes read", shots)
    if n <= 0 or wrong > max(1, tapes // 100):
        return Result(FAIL, ev, shots)
    return Result(PASS, ev + " (the shimmer itself: MANUAL, see the screenshot)", shots)


@check("doors", "doors: each synced door open / half open on the guest as on the host",
       "Doors 1-2: the back door's crack and swing, front-door swings", 45)
def c_doors(g):
    def parse(s):
        out = {}
        for e in s.split("|"):
            p = e.split(";")
            if len(p) == 4:
                out[";".join(p[:3])] = p[3][:2]       # open, half open
        return out
    def read(slot):
        return parse(g.value(slot, LUA_DOORS).partition("doors=")[2])
    h, gu = read(g.host), read(g.guest)
    shots = g.shot("doors")
    if not h:
        return Result(FAIL, "no synced door read on the host", shots)
    bad = ["%s host %s guest %s" % (k, v, gu.get(k, "missing")) for k, v in h.items() if gu.get(k) != v]
    ev = "%d door(s): %s" % (len(h), "; ".join(bad) if bad else ", ".join("%s=%s" % kv_ for kv_ in sorted(h.items())))
    # A door mid-swing differs for a moment: read again before calling it.
    if bad:
        time.sleep(3)
        h, gu = read(g.host), read(g.guest)
        bad = ["%s host %s guest %s" % (k, v, gu.get(k, "missing")) for k, v in h.items() if gu.get(k) != v]
    return Result(FAIL if bad else PASS, ev if not bad else "; ".join(bad), shots)


@check("marks", "phone reservation markers: the same on the guest as on the host",
       "Tapes: the phone reservation marker", 45)
def c_marks(g):
    def read(slot):
        return [m for m in g.value(slot, LUA_MARKS).partition("marks=")[2].split("|") if m]
    h, gu = read(g.host), read(g.guest)
    shots = g.shot("phone-marker")
    if not h:
        return Result(MANUAL, "no reservation marker on the host right now (guest %d) - wait for a phone call" % len(gu), shots)
    return Result(PASS if sorted(h) == sorted(gu) else FAIL, "host %s guest %s" % (h, gu), shots)


@check("crosshair", "other players' pawns do not tick here (their look-at moved my crosshair); crosshair shown",
       "Crosshair fix", 30)
def c_crosshair(g):
    h, gu = g.data(g.host, LUA_CROSSHAIR), g.data(g.guest, LUA_CROSSHAIR)
    bad = []
    for who, d in (("host", h), ("guest", gu)):
        if int(d.get("others", "0")) < 1:
            bad.append("%s sees no other player's pawn" % who)
        if int(d.get("ticking", "0")) > 0:
            bad.append("%s: %s other pawn(s) still tick" % (who, d.get("ticking")))
    if gu.get("crosshair") == "false":
        bad.append("the guest's crosshair is hidden")
    return Result(FAIL if bad else PASS, "; ".join(bad) or "host %s; guest %s" % (h, gu))


@check("toolkeys", "E/V/B tool labels on the guest's HUD (not 'None')",
       "Worker 1: E/V/B labels on the guest", 30)
def c_toolkeys(g):
    gu = g.data(g.guest, LUA_TOOLKEYS)
    h = g.data(g.host, LUA_TOOLKEYS)
    if gu.get("hud") != "yes":
        return Result(FAIL, "no HUD widget on the guest")
    keys = {k: v for k, v in gu.items() if k != "hud"}
    bad = [k for k, v in keys.items() if v in ("None", "?", "")]
    return Result(FAIL if bad else PASS, "guest %s; host %s" % (keys, {k: v for k, v in h.items() if k != "hud"}))


@check("camera", "camera height above the feet, both players (the tall/short and ease judgement: by eye)",
       "Worker 1: camera height", 30)
def c_camera(g):
    h, gu = g.data(g.host, LUA_CAMERA), g.data(g.guest, LUA_CAMERA)
    if "eye" not in h or "eye" not in gu:
        return Result(FAIL, "camera not read: host %s guest %s" % (h, gu))
    ev = "host eye %s cm (half height %s), guest eye %s cm (half height %s)" % (
        h["eye"], h.get("half"), gu["eye"], gu.get("half"))
    # The actor's origin is the capsule's middle: the eye is a little above it.
    sane = all(-20 < float(d["eye"]) < 150 for d in (h, gu))
    return Result(MANUAL if sane else FAIL, ev + ("" if sane else " - out of any sane range"))


@check("safety", "nothing switched off after a crash (rt.safety), both games", "all", 30)
def c_safety(g):
    h, gu = g.data(g.host, LUA_ERRORS_SAFETY), g.data(g.guest, LUA_ERRORS_SAFETY)
    bad = int(h.get("blocked", "0")) + int(gu.get("blocked", "0"))
    return Result(FAIL if bad else PASS, "host %s; guest %s" % (h, gu))


@check("sharelog", "share log: the host asks, the guest answers (F3), the host writes RewindTogether.guest-<name>.log",
       "Worker 1: sharelog (rt.sharelog ask, F3, the host file)", 60, "actions")
def c_sharelog(g):
    asked = " ".join(g.ask(g.host, "rt.sharelog ask"))
    if "asked every guest" not in asked:
        return Result(FAIL, "host: " + asked[:200])
    if not g.wait_log(g.guest, r"share log: the host asked for your log", 15):
        return Result(FAIL, "the guest never logged the host's request")
    acc = g.value(g.guest, LUA_SHARELOG_ACCEPT)
    line = g.wait_log(g.host, r"share log: .* is sending their log - (.+)$", 20)
    if not line:
        return Result(FAIL, "the guest accepted (%s) but the host logged no file" % acc)
    path = re.search(r"is sending their log - (.+)$", line).group(1).strip()
    full = path if os.path.isabs(path) else os.path.join(WIN64, path)
    t0 = time.time()
    while time.time() - t0 < 20 and not g.file_exists(full):
        time.sleep(1)
    return Result(PASS if g.file_exists(full) else FAIL, "%s (%s)" % (full, "written" if g.file_exists(full) else "missing or empty"))


@check("errors", "no [ERROR] line in either log during the run", "all", 20, "last")
def c_errors(g):
    bad = []
    for slot in (g.host, g.guest):
        errs = [l for l in g.log_lines(slot, since_start=True) if "[ERROR]" in l]
        if errs:
            bad.append("%s: %d, first: %s" % (slot, len(errs), errs[0][-200:]))
    return Result(FAIL if bad else PASS, "; ".join(bad) or "none")


# What only play or an eye can judge: listed with a screenshot of how it looks now.
MANUALS = [
    ("Crosshair fix", "host walks/turns/crouches, carries a tape and a box, flashlight: body turns smoothly, head follows, items in hands"),
    ("Crosshair fix", "host at the calendar/computer/catalogue: the guest's crosshair does not change (and the reverse)"),
    ("Crosshair fix", "host carries furniture in build mode: the guest sees it in the hand, no placement ghost"),
    ("Doors 1", "dealer day (Tue/Thu): the back door opens a crack with the knock, wide when clicked, shuts when he leaves"),
    ("Doors 3", "at closing the guest sees the 'close the store' prompt; its click closes the store (host log 'guest actions: ...Door_FrontDoor_C (open: true -> false)')"),
    ("Doors 4-6", "summary: the guest gets a cursor, Continue moves both to the XP page, New Day starts both, banner on both, dealer popup on the host; the XP animation does not fight"),
    ("Ghosts", "the counter glide feels smooth through netsim (150 ms, 40 ms jitter, 2% loss)"),
    ("Ghosts", "buying a room turns it on for every guest"),
    ("Tapes", "holo tapes shimmer; game cartridges are not black (see holo-tapes screenshots)"),
    ("Tapes", "the phone marker clears when anyone takes the tape; no blank quest-tracker line flashes"),
    ("Tapes", "rewinder: both cases, the tape goes in, sits there and comes out on the guest"),
    ("Worker 1", "sign colours; 40 fast money clicks; sunglasses NPCs; camera ease at machines; single player reset"),
]


# --------------------------------------------------------------------- prof --

PROF_RX = re.compile(r"(\d+) s(?: \(stopped\))?: (\d+) passes, ([\d.]+) ms of the mod per second; "
                     r"passes of 8 ms or more: (\d+), of 16 ms or more: (\d+), the longest ([\d.]+) ms")


def prof_check(g, fps_samples):
    lines = g.ask(g.host, "rt.prof", timeout=30)
    head = next((l for l in lines if PROF_RX.search(l)), None)
    if not head:
        return Result(FAIL, "no rt.prof report: " + " | ".join(lines[:3]))
    m = PROF_RX.search(head)
    secs, passes, mss, o8, o16, longest = int(m[1]), int(m[2]), float(m[3]), int(m[4]), int(m[5]), float(m[6])
    pps = passes / max(1, secs)
    fps = (len(fps_samples) / sum(fps_samples)) if fps_samples and sum(fps_samples) > 0 else 0
    top = [l.strip()[:110] for l in lines if " ms/s " in l][:5]
    ev = "%d s, %.1f ms/s, %d passes (%.0f/s), fps ~%.0f, >=8ms %d, longest %.1f ms; top: %s" % (
        secs, mss, passes, pps, fps, o8, longest, " / ".join(top))
    bad = []
    if o8 > 0:
        bad.append("%d pass(es) of 8 ms or more" % o8)
    if fps > 0 and abs(pps - fps) > 0.2 * fps:
        bad.append("passes/s %.0f is not about the frame rate %.0f" % (pps, fps))
    return Result(FAIL if bad else PASS, ("; ".join(bad) + " - " if bad else "") + ev)


# --------------------------------------------------------------------- runs --

DRY = False
FAKE_WORLD = {"mode": "x", "npc": 4, "state": [("Money", "100"), ("Day", "3")],
              "pos": {"Cartridge_Base_C": [(0.0, 0.0, 0.0), (100.0, 0.0, 0.0)], "MovingBox_C": [], "Shelve_C": [(5.0, 5.0, 0.0)],
                      "Decoration_C": [], "PosterFrame_C": [], "Standees_C": []}}


class FakeGames(Games):
    """--dry-run: canned answers in the games' own formats, so every parser and
    the report run without a game. Each run gets one door different on purpose
    (a FAIL to see) and everything else matching."""

    ANSWERS = [
        ("NetModeName", None),
        ("GetWorldDeltaSeconds", "dt=0.0166"),
        ("StoreExpansion_Machine_C", "A=Back room|$1,500;B=Office|$2,500;C=Arcade|$750;Adult=Adult|$3,000;"
                                     "Northest_L=North L|$4,000;Northest_R=North R|$4,000;ExtraStorage=Storage|$1,000;"
                                     "MagicScoop=Scoop|$2,000;unlocked=2"),
        ("tapeart", "tapes=480;wrong=0;waiting=3;holo=21;fixed=212;failed=0;example="),
        ("doors", None),
        ("questmarks", "marks=1210;-1400;180"),
        ("reconcile", "moved=2;hidden=0;shown=0;looks=40;line=Ghost check (guest): 2 put where the host has them, 0 hidden (0 hidden now), 0 shown again"),
        ("IsActorTickEnabled", "others=1;ticking=0;crosshair=true"),
        ("InputKey", "hud=yes;Build=B;Move=V;Mesh=E"),
        ("GetCameraLocation", "camZ=230.0;actorZ=96.0;eye=134.0;half=96"),
        ("blockedList", "blocked=0;ops="),
        ("sharelog\").accept", "true"),
        ("hostBurst", "ok"), ("guestBurst", "ok"),
    ]

    def __init__(self, host, guest, outdir):
        super().__init__(host, guest, outdir)
        self.log = []
        self.t0 = time.time()

    def ask(self, slot, line, timeout=30):
        time.sleep(0.05)
        if line == "rt.prof":
            return ["%d s: %d passes, 18.0 ms of the mod per second; passes of 8 ms or more: 0, of 16 ms or more: 0, "
                    "the longest 3.1 ms" % (300, 300 * 60),
                    "World.tickHost                              2.00 ms/s  avg      30 us  max    1.1 ms  >=4ms x0   >=8ms x0   (x18000)"]
        if line.startswith("rt.prof start"):
            return ["Profiling the mod's tick."]
        if line == "rt.sharelog ask":
            self.log.append("[RewindTogether:%s] [INFO] share log: the host asked for your log - press F3 within 30 s to share it" % self.guest)
            return ["share log: asked every guest"]
        for needle, ans in self.ANSWERS:
            if needle in line:
                if needle == "NetModeName":
                    ans = "mode=%s;pawn=true" % ("ListenServer" if slot == self.host else "Client")
                if needle == "doors":
                    ans = "doors=10;20;0;101-|30;40;0;%s" % ("0011" if slot == self.host else "1011")
                if needle == "sharelog\").accept":
                    self.log.append("[RewindTogether:%s] [INFO] share log: Guest is sending their log - %s"
                                    % (self.host, os.path.join(self.outdir, "RewindTogether.guest-Guest.log")))
                    open(os.path.join(self.outdir, "RewindTogether.guest-Guest.log"), "w").write("fake\n")
                return ["=> " + ans]
        return ["error: the fake has no answer for this"]

    def slots(self):
        return [self.host, self.guest]

    def log_lines(self, slot, since_start=False):
        base = ["[RewindTogether:%s] [INFO] guest: fast pass (joined) done - fixed Cartridge_Base 3" % self.guest,
                "[RewindTogether:%s] [INFO] replication: fast pass (new day) patched Cartridge_Base 3" % self.host,
                "[RewindTogether:%s] [INFO] tape art: re-dressed 212 tape(s) on the material their product asks for (190 VHS, 22 games), 0 failed" % self.guest]
        tag = "[RewindTogether:%s]" % slot
        return [l for l in base + self.log if tag in l]

    def pids(self):
        return []


def main(argv):
    global DRY
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default="A")
    ap.add_argument("--guest", default="B")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--only", default="")
    ap.add_argument("--prof-secs", type=float, default=240.0,
                    help="seconds of rt.prof before the report (the checks run meanwhile)")
    ap.add_argument("--workers", type=int, default=6)
    a = ap.parse_args(argv)

    if a.list:
        for c in CHECKS:
            print("  %-10s %-8s %3ds  %s\n             plan: %s" % (c["key"], c["phase"], c["timeout"], c["title"], c["plan"]))
        print("  %-10s %-8s       %s" % ("prof", "end", "rt.prof: no passes of 8 ms or more, passes/s about fps"))
        print("\n  MANUAL (screenshots taken, judged by eye):")
        for sec, what in MANUALS:
            print("    [%s] %s" % (sec, what))
        return 0

    DRY = a.dry_run
    if DRY:
        a.prof_secs = min(a.prof_secs, 3.0)
    outdir = os.path.join(REPORTS, time.strftime("%Y%m%d-%H%M%S") + ("-dry" if DRY else ""))
    os.makedirs(outdir, exist_ok=True)
    g = (FakeGames if DRY else Games)(a.host.upper(), a.guest.upper(), outdir)

    if not DRY:
        live = g.slots()
        if g.host not in live or g.guest not in live:
            print("need live bridge slots %s and %s (live: %s) - see the setup in --help" % (g.host, g.guest, live))
            return 2

    only = set(x.strip() for x in a.only.split(",") if x.strip())
    todo = [c for c in CHECKS if not only or c["key"] in only]
    results = {}
    t_start = time.time()
    report = []

    def emit(key, title, r):
        results[key] = r
        line = "%-6s %-10s %s\n         %s" % (r.status, key, title, r.evidence)
        if r.shots:
            line += "\n         screenshots: " + ", ".join(os.path.basename(s) for s in r.shots)
        print(line, flush=True)
        report.append({"key": key, "title": title, "status": r.status, "evidence": r.evidence, "shots": r.shots})

    def run(c):
        try:
            return c["fn"](g)
        except Exception as e:
            return Result(FAIL, "%s: %s" % (type(e).__name__, str(e)[:300]))

    def run_phase(phase, workers):
        cs = [c for c in todo if c["phase"] == phase]
        if not cs:
            return
        with cf.ThreadPoolExecutor(max_workers=workers) as ex:
            futs = {ex.submit(run, c): c for c in cs}
            for c, f in [(futs[f], f) for f in futs]:
                try:
                    r = f.result(timeout=max(1, c["timeout"] - (time.time() - t_phase)))
                except cf.TimeoutError:
                    r = Result(FAIL, "timed out after %d s" % c["timeout"])
                emit(c["key"], c["title"], r)

    print("== Rewind Together 1.9.7 in-game check: host %s, guest %s%s ==" % (g.host, g.guest, " (DRY RUN)" if DRY else ""))
    prof = not only or "prof" in only
    if prof:
        print("rt.prof start on the host:", " ".join(g.ask(g.host, "rt.prof start"))[:100])
    fps = []

    def sample_fps():
        try:
            dt = float(g.data(g.host, LUA_FPS).get("dt", "0"))
            if dt > 0:
                fps.append(dt)
        except Exception:
            pass

    for phase, workers in (("first", 1), ("parallel", a.workers), ("actions", 2)):
        t_phase = time.time()
        sample_fps()
        run_phase(phase, workers)
        if phase == "first" and results.get("session") and results["session"].status == FAIL and not only:
            print("the session is not up: stopping here")
            break

    if prof:
        # The profile runs over the checks and then over plain play.
        while time.time() - t_start < a.prof_secs:
            sample_fps()
            time.sleep(min(10.0, max(0.5, a.prof_secs - (time.time() - t_start))))
        emit("prof", "rt.prof on the host: no passes of 8 ms or more, passes/s about the frame rate", prof_check(g, fps))

    t_phase = time.time()
    run_phase("last", 1)

    shots = g.shot("summary")
    print("\n== MANUAL (judged by eye; screenshots in %s) ==" % outdir)
    for sec, what in MANUALS:
        print("  [%s] %s" % (sec, what))
        report.append({"key": "manual", "title": "[%s] %s" % (sec, what), "status": MANUAL, "evidence": "", "shots": shots})

    counts = {}
    for r in results.values():
        counts[r.status] = counts.get(r.status, 0) + 1
    took = time.time() - t_start
    print("\n== summary: %s - %.0f s ==" % (", ".join("%s %d" % kv_ for kv_ in sorted(counts.items())), took))
    for k, r in results.items():
        if r.status != PASS:
            print("  %-6s %s" % (r.status, k))
    with open(os.path.join(outdir, "report.json"), "w", encoding="utf-8") as fh:
        json.dump({"host": g.host, "guest": g.guest, "seconds": took, "counts": counts, "checks": report}, fh, indent=1)
    print("report:", os.path.join(outdir, "report.json"))
    return 1 if counts.get(FAIL) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
