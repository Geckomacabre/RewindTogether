--[[
    Rewind Together - the store's tutorials and quests, for every player

    THE QUESTS ARE THE STORE'S. One store, one save: whoever does the work,
    the store's quest moves on (the coordinator's decision, 3 Dec 2026). Only
    the host's GameMode makes quests (Quest_Manager), so a guest's actions
    replayed on the host advance them there, as before.

    WHAT WAS WRONG (bp full-20261203):
      * A tutorial popup is a Popup_C actor that Quest_Base "Create a PopUp"
        spawns (Quest_Base @147-@188): its BeginPlay makes the UI_Popup
        widget with no owning player, adds it to the viewport - on the host,
        the HOST's screen - and gives player 0 the mouse (Popup @983-@1494).
        Caused by a guest, it popped up in the host's face; inside a guest's
        replay window it also took input from the guest's remote controller,
        so the host could not even click it (hostguard.lua).
      * Three causes reach the host outside any window:
          - Quest_Base_TriggerZone broadcasts "Player overlap the trigger" on
            ANY overlap (@34-@10): a guest walking into the PickUpMovies or
            GoToBlackMarket zone advanced the host's tutorial and popped the
            popup on the host.
          - The flyers' popup comes after Delays (Quest_AccessFlyers @1126,
            0.2 s steps), so after the guest's replayed click has returned.
          - Any Delay inside a quest (Quest_ReturnBox... R1260).
      * A guest never saw the quest list: Quest_UI widgets are made by the
        host's quests for the host's HUD only, and hud.lua hid the guest's
        own panel (it showed the guest's local, wrong quests).

    WHAT THIS DOES
      * HOST: a popup goes to whoever caused it. Inside a guest window
        hostguard.lua closes it (its own OK, as that guest) and calls
        Tut.sendPopup. Outside a window, a popup that appears while a guest
        cause is fresh (CAUSE_FOR) - that guest's pawn entered a quest
        trigger zone the host's pawn is not in, or the guest clicked the
        flyers - is closed on the host with its own OK, as the host (its Set
        UI mode was the host's), and sent to that guest. No recorded guest
        cause: it is the host's, untouched.
      * GUEST: the game's own Popup_C, spawned here (deferred, Title,
        Description, Popup Class and OK Button set before its BeginPlay,
        exactly what Quest_Base sets) - the same popup, on this screen, with
        this player's own mouse. If that cannot be made, the words as a
        notice.
      * HOST -> GUESTS: the quest list as the host's HUD shows it (each
        Quest_UI line: name, objective, n / of, progress bar), once a second
        when it changes and every few seconds anyway. GUEST: the HUD's own
        quest panel shows those lines, in Quest_UI widgets of the game's own
        (Quest_UI and Quest_Global-Interface_UI read nothing of the GameMode
        or the player - bp Quest_UI, Quest_Global-Interface_UI), and the
        guest's own local quest lines are taken out of it.

    Nothing engine is kept across ticks: popups and widgets are remembered by
    address or path, looked up again each time.
]]

local ZONE_C    = "Quest_Base_TriggerZone_C"
local ZONE_PATH = "/Game/VideoStore/core/blueprint/quest/Quest_Base_TriggerZone.Quest_Base_TriggerZone_C"
local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")
local Chan   = require("rpcchan")

local Tut = {}

local POPUP_PATH = "/Game/VideoStore/core/blueprint/popup/Popup.Popup_C"
local QUEST_UI   = "/Game/VideoStore/core/blueprint/quest/Quest_UI.Quest_UI_C"
local WBL_PATH   = "/Script/UMG.Default__WidgetBlueprintLibrary"
local OP_HOST    = "sending a tutorial popup to the guest who caused it"
local OP_GUEST   = "showing the host's tutorial popup on this screen"
local OP_LIST    = "the store's quest list on a guest"
local CAUSE_FOR  = 4.0      -- s: a quest's Delays after a guest's step (flyers: a few 0.2 s)
local TICK       = 0.25     -- s: host's look for new popups and zone entries
local LIST_EVERY = 1.0      -- s: the quest list, when it changed
local LIST_AGAIN = 5.0      -- s: ...and anyway (a guest that just joined)
local TEXT_MAX   = 400

local cfg = nil
local stats = { sent = 0, hostClosed = 0, shown = 0, notices = 0, lists = 0, lines = 0 }
-- host
local causes = {}           -- { pc = full name, at = os.clock(), why }
local seen = {}             -- popup id -> true: looked at (the host's, or handled)
local inZone = {}           -- zone id .. "|" .. pawn id -> true
local nextTick, nextList, lastSig, lastSent = 0, 0, nil, -1e9
-- guest
local list = nil            -- the host's quest lines, newest
local ours = {}             -- path of a Quest_UI we made -> true
local nextApply, applied = 0, nil

local function idOf(o)
    local id = nil
    pcall(function() id = o:GetAddress() end)
    if id == nil then id = UE.pathOf(o) end
    return id
end

local function textOf(t)
    if t == nil then return "" end
    local s = nil
    pcall(function() s = t:ToString() end)
    if type(s) ~= "string" then return "" end
    return s
end

local function clip(s)
    if #s > TEXT_MAX then return s:sub(1, TEXT_MAX - 3) .. "..." end
    return s
end

local function blockText(block)
    if not UE.valid(block) then return "" end
    local t = nil
    pcall(function() t = block:GetText() end)
    return textOf(t)
end

--------------------------------------------------------------------------
-- Host: a popup to the player who caused it
--------------------------------------------------------------------------

--- What Quest_Base gives a popup at its spawn, as plain strings.
function Tut.popupFields(p)
    local title = textOf(UE.TryGet(p, "Title"))
    local desc = textOf(UE.TryGet(p, "Description"))
    -- The key the quest looked up on a guest's controller inside a window
    -- (QueryKeysMappedToAction on player 0: "Design Tool (None)"). The
    -- popup's rich text wraps it: "(<number>None</>)" - seen in the game.
    for _, pat in ipairs({ "%s*%(None%)", "%s*%(<[^>]*>None</>%)" }) do
        title = title:gsub(pat, "")
        desc = desc:gsub(pat, "")
    end
    local cls = UE.TryGet(p, "Popup Class")
    local okVisible = UE.TryGet(p, "OK Button Visible")
    return { ti = clip(title), de = clip(desc), cls = UE.pathOf(cls) or "",
             ok = okVisible == false and "0" or "1" }
end

--- Send this popup to the guest (pc) - its own game shows the same one.
function Tut.sendPopup(pc, p)
    local f = Tut.popupFields(p)
    if f.ti == "" and f.de == "" then return false end
    seen[idOf(p) or 0] = true
    local sent = false
    pcall(function() sent = Chan.sendTo(pc, "popup", f) end)
    if sent then stats.sent = stats.sent + 1 end
    return sent
end

--- A popup hostguard.lua handled inside a window: not looked at again.
function Tut.handled(p) seen[idOf(p) or 0] = true end

--- A guest did something that may pop a tutorial up a little later. at:
--- when (os.clock(), main.lua's "now"), this moment if not given.
function Tut.noteCause(pc, why, at)
    if not (UE.IsServer() and UE.valid(pc)) then return end
    local name = nil
    pcall(function() name = pc:GetFullName() end)
    if not name then return end
    causes[#causes + 1] = { pc = name, at = at or os.clock(), why = why }
    if #causes > 16 then table.remove(causes, 1) end
end

local function pcByName(name)
    for _, pc in ipairs(UE.GetAllPlayerControllers() or {}) do
        local n = nil
        pcall(function() n = pc:GetFullName() end)
        if n == name and UE.alive(pc) then return pc end
    end
    return nil
end

local function freshCause(now)
    for i = #causes, 1, -1 do
        local c = causes[i]
        if now - c.at <= CAUSE_FOR then return c end
    end
    return nil
end

--- Quest trigger zones a guest's pawn has just walked into (the host's pawn
--- not in it too: then it is the host's step as much as the guest's).
local function lookAtZones(hostPawn, now)
    local pawns = {}
    for _, p in ipairs(UE.findAll("Player_Character_C") or {}) do
        if UE.alive(p) and not UE.sameObject(p, hostPawn) then
            local pc = UE.TryGet(p, "Controller")
            if UE.alive(pc) and not UE.IsLocalController(pc) then pawns[#pawns + 1] = { pawn = p, pc = pc } end
        end
    end
    local now_in = {}
    UE.knowClass(ZONE_C, ZONE_PATH)    -- by path: a store may have none for a while (ue.lua classFor gives up)
    for _, z in ipairs(UE.findAll(ZONE_C) or {}) do
        local cube = UE.alive(z) and UE.TryGet(z, "Cube") or nil
        if UE.valid(cube) then
            local zid = idOf(z)
            local hostIn = false
            if UE.alive(hostPawn) then pcall(function() hostIn = cube:IsOverlappingActor(hostPawn) end) end
            for _, g in ipairs(pawns) do
                local inside = false
                pcall(function() inside = cube:IsOverlappingActor(g.pawn) end)
                if inside == true then
                    local key = tostring(zid) .. "|" .. tostring(idOf(g.pawn))
                    now_in[key] = true
                    if not inZone[key] and hostIn ~= true then Tut.noteCause(g.pc, "zone", now) end
                end
            end
        end
    end
    inZone = now_in
end

--- New popups outside any window: a fresh guest cause makes them the guest's.
local function lookAtPopups(now)
    for _, p in ipairs(UE.findAllFresh("Popup_C") or {}) do
        local id = UE.alive(p) and idOf(p) or nil
        if id ~= nil and not seen[id] then
            seen[id] = true
            local c = freshCause(now)
            local pc = c and pcByName(c.pc) or nil
            if pc and Tut.sendPopup(pc, p) then
                -- Its own OK, as the host: its Set UI mode went to the host's
                -- controller, which the close puts back; "Popup close" is the
                -- quest's next step.
                local w = UE.TryGet(p, "Popup Widget")
                Safety.guard(OP_HOST, function() p["Clicked OK_Event"](p) end)
                if UE.valid(w) then pcall(function() w:RemoveFromParent() end) end
                stats.hostClosed = stats.hostClosed + 1
                Log.info("tutorials: a popup a guest caused (%s) went to that guest's screen", c.why or "?")
            end
        end
    end
end

--- The quest lines the host's HUD shows, in order.
local function hostLines()
    local gm = UE.GetGameMode()
    local hud = UE.valid(gm) and UE.TryGet(gm, "UI Game Interface") or nil
    local panel = UE.valid(hud) and UE.TryGet(hud, "Quest_Global-Interface_UI") or nil
    local box = UE.valid(panel) and UE.TryGet(panel, "VBOX_Quest") or nil
    if not UE.valid(box) then return nil end
    local n = 0
    pcall(function() n = box:GetChildrenCount() end)
    local lines = {}
    for i = 0, (tonumber(n) or 0) - 1 do
        local q = nil
        pcall(function() q = box:GetChildAt(i) end)
        if UE.valid(q) and UE.ClassNameOf(q) == "Quest_UI_C" then
            local o = UE.TryGet(q, "Quest-Objectif_UI")
            local bar = UE.TryGet(q, "ProgressBar")
            local pct = UE.valid(bar) and tonumber(UE.TryGet(bar, "Percent")) or 0
            lines[#lines + 1] = { n = blockText(UE.TryGet(q, "txt_Questname")),
                                  o = blockText(UE.valid(o) and UE.TryGet(o, "txt_objectifName") or nil),
                                  p = blockText(UE.valid(o) and UE.TryGet(o, "txt_progression") or nil),
                                  b = blockText(UE.valid(o) and UE.TryGet(o, "txt_objectif") or nil),
                                  c = ("%.3f"):format(pct or 0) }
        end
    end
    return lines
end

local function payloadOf(lines)
    local f = { n = tostring(#lines) }
    for i, l in ipairs(lines) do
        f["n" .. i], f["o" .. i], f["p" .. i], f["b" .. i], f["c" .. i] = clip(l.n), clip(l.o), l.p, l.b, l.c
    end
    return f
end

local function signature(f)
    local keys = {}
    for k in pairs(f) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. f[k] end
    return table.concat(parts, "\1")
end

local function sendList(now)
    local lines = hostLines()
    if not lines then return end
    local f = payloadOf(lines)
    local sig = signature(f)
    if sig == lastSig and now - lastSent < LIST_AGAIN then return end
    for _, pc in ipairs(UE.GetAllPlayerControllers() or {}) do
        if UE.alive(pc) and not UE.IsLocalController(pc) then
            pcall(function() Chan.sendTo(pc, "quests", f) end)
        end
    end
    lastSig, lastSent = sig, now
    stats.lists = stats.lists + 1
end

--- Host, from hostguard.lua's tick (never inside a window).
function Tut.tickHost(now)
    if not UE.IsServer() or UE.IsStandalone() then return end
    if cfg and cfg.GuestTutorials == false then return end
    if now >= nextTick then
        nextTick = now + TICK
        Safety.guard(OP_HOST, lookAtZones, UE.GetPawn(), now)
        Safety.guard(OP_HOST, lookAtPopups, now)
    end
    if now >= nextList and Chan.isReady() then
        nextList = now + LIST_EVERY
        Safety.guard(OP_LIST, sendList, now)
    end
end

--------------------------------------------------------------------------
-- Guest: the popup, the list
--------------------------------------------------------------------------

local function notice(f)
    local text = (f.ti ~= "" and f.de ~= "") and (f.ti .. ": " .. f.de) or (f.ti .. f.de)
    text = text:gsub("<[^>]*>", "")
    if text ~= "" then
        require("hud").notice(clip(text), false, 8)
        stats.notices = stats.notices + 1
    end
end

local function spawnPopup(f)
    local cls = UE.staticFind(POPUP_PATH)
    if not UE.valid(cls) then cls = UE.load(POPUP_PATH) end
    local gs, w = UE.GetGameplayStatics(), UE.GetWorld()
    if not (UE.valid(cls) and UE.valid(gs) and UE.valid(w)) then return false end
    local widgetCls = nil
    if f.cls and f.cls ~= "" then
        widgetCls = UE.staticFind(f.cls)
        if not UE.valid(widgetCls) then widgetCls = UE.load(f.cls) end
    end
    -- No widget class: Popup_C's BeginPlay makes nothing (its ClassCast
    -- fails, @2218) - better the words as a notice.
    if not UE.valid(widgetCls) then return false end
    local xform = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                    Translation = { X = 0.0, Y = 0.0, Z = -10000.0 },
                    Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
    local a = nil
    pcall(function() a = gs:BeginDeferredActorSpawnFromClass(w, cls, xform, 1, nil, 0) end)
    if not UE.valid(a) then return false end
    pcall(function() a:SetReplicates(false) end)          -- this screen only
    UE.setText(a, "Title", f.ti or "")
    UE.setText(a, "Description", f.de or "")
    UE.TrySet(a, "OK Button Visible", f.ok ~= "0")
    UE.TrySet(a, "Popup Class", widgetCls)
    pcall(function() gs:FinishSpawningActor(a, xform, 0) end)
    local w2 = UE.TryGet(a, "Popup Widget")
    return UE.valid(w2)
end

local function onPopup(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    f.ti, f.de = f.ti or "", f.de or ""
    local ran, ok = Safety.guard(OP_GUEST, spawnPopup, f)
    if ran and ok then
        stats.shown = stats.shown + 1
        Log.info("tutorials: the host's tutorial popup is on this screen")
    else
        notice(f)
    end
end

local function onQuests(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    local n = tonumber(f.n) or 0
    local lines = {}
    for i = 1, math.min(n, 12) do
        lines[i] = { n = f["n" .. i] or "", o = f["o" .. i] or "", p = f["p" .. i] or "",
                     b = f["b" .. i] or "", c = tonumber(f["c" .. i]) or 0 }
    end
    list = lines
    nextApply = 0
end

local function setBlock(block, s)
    if not UE.valid(block) then return end
    if blockText(block) ~= s then pcall(function() block:SetText(FText(s)) end) end
end

local function fill(q, l)
    setBlock(UE.TryGet(q, "txt_Questname"), l.n)
    local o = UE.TryGet(q, "Quest-Objectif_UI")
    if UE.valid(o) then
        setBlock(UE.TryGet(o, "txt_objectifName"), l.o)
        setBlock(UE.TryGet(o, "txt_progression"), l.p)
        setBlock(UE.TryGet(o, "txt_objectif"), l.b)
    end
    local bar = UE.TryGet(q, "ProgressBar")
    if UE.valid(bar) then pcall(function() bar:SetPercent(l.c) end) end
end

local function apply()
    local hud = require("hud").find()
    local panel = hud and UE.TryGet(hud, "Quest_Global-Interface_UI") or nil
    local box = UE.valid(panel) and UE.TryGet(panel, "VBOX_Quest") or nil
    if not UE.valid(box) then return end
    pcall(function() panel:SetVisibility(3) end)     -- SelfHitTestInvisible: shown, never in the way
    -- What is in the box now: ours stay (in order), the guest's own go.
    local mine = {}
    local n = 0
    pcall(function() n = box:GetChildrenCount() end)
    local others = {}
    for i = 0, (tonumber(n) or 0) - 1 do
        local c = nil
        pcall(function() c = box:GetChildAt(i) end)
        if UE.valid(c) then
            if ours[UE.pathOf(c) or ""] then mine[#mine + 1] = c else others[#others + 1] = c end
        end
    end
    for _, c in ipairs(others) do pcall(function() c:RemoveFromParent() end) end
    local want = list or {}
    -- Too many: the last ones go.
    for i = #mine, #want + 1, -1 do
        local c = mine[i]
        ours[UE.pathOf(c) or ""] = nil
        pcall(function() c:RemoveFromParent() end)
        mine[i] = nil
    end
    -- Too few: the game's own line widget, through the panel's own Add.
    if #mine < #want then
        local lib, cls = UE.findObject(WBL_PATH), UE.staticFind(QUEST_UI)
        if not UE.valid(cls) then cls = UE.load(QUEST_UI) end
        if not (lib and UE.valid(cls)) then return end
        for _ = #mine + 1, #want do
            local q = nil
            pcall(function() q = lib:Create(UE.GetWorld(), cls, UE.GetPlayerController()) end)
            if not UE.valid(q) then break end
            if not UE.TryCall(panel, "Add Quest to UI", q) then pcall(function() box:AddChild(q) end) end
            ours[UE.pathOf(q) or ""] = true
            mine[#mine + 1] = q
        end
    end
    for i, l in ipairs(want) do
        if mine[i] then fill(mine[i], l) end
    end
    stats.lines = #want
end

--- Guest, from main.lua's tick.
function Tut.tickGuest(now)
    if not UE.IsClient() then return end
    if cfg and cfg.GuestTutorials == false then return end
    if list == nil or now < nextApply then return end
    nextApply = now + LIST_EVERY
    Safety.guard(OP_LIST, apply)
end

--- Is the quest panel the store's (hud.lua: then it is not hidden)?
function Tut.listOn() return not (cfg and cfg.GuestTutorials == false) end

function Tut.report()
    return ("tutorials: %d popup(s) sent to the guest who caused them (%d closed on the host outside a window), " ..
            "%d shown here, %d as a notice; %d quest list(s) sent, %d line(s) shown here")
        :format(stats.sent, stats.hostClosed, stats.shown, stats.notices, stats.lists, stats.lines)
end

function Tut.reset()
    causes, seen, inZone = {}, {}, {}
    nextTick, nextList, lastSig, lastSent = 0, 0, nil, -1e9
    list, ours, nextApply, applied = nil, {}, 0, nil
end

function Tut.init(config)
    cfg = config
    Chan.on("popup", function(f) Log.guard("a tutorial popup from the host", onPopup, f) end)
    Chan.on("quests", function(f) Log.guard("the store's quest list", onQuests, f) end)
end

Tut._stats = function() return stats end
Tut._onPopup, Tut._onQuests = onPopup, onQuests     -- tests
Tut._causes = function() return causes end
return Tut
