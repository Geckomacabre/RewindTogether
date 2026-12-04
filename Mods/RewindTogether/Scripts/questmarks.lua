--[[
    Rewind Together - the quests' "go here" markers on a guest's screen

    REPORTED (1.9.6, host + one guest): "phone works but doesnt show where
    icon over the movie for him to grab, it does show it as reserved".

    HOW THE GAME SHOWS IT (bp full-20261203)

      * A phone reservation (Telephone "Generating A Quest For Reservation
        Movie", @9057) spawns a Quest-Repeatable_Phone_PickUp-Reservation_C,
        a Quest_Base_C. Its "Find the Movie Reserved" (@40-@1471) finds the
        tape by GUID in the GameMode's Actor Gatherer and calls Quest_Base
        "Place Quest Location Alert" with a point 10 cm beside it: that moves
        the quest's own WidgetComponent "Quest Location Alert"
        (Quest_LocationAlert_UI) there and makes it visible (Quest_Base
        @0-@52). Picking the tape up (Picked up Event) or the tape going away
        completes the quest and the quest actor with its marker goes.
      * Every quest with a "go here" marker does the same, through the same
        function: the return box, the return desk, the computer, catalogue,
        calendar, flyers, staff book, telephone, black and electronics
        market, the open sign, ... (27 Quest_* classes call it).
      * Quests are made by the host's GameMode only and are not replicated
        (tutorials.lua), so a guest has none of these actors: the tape shows
        as reserved (its Error, repairs/mirror) but nothing marks it.

    WHAT THIS DOES

      * HOST: every half second, the place of every visible "Quest Location
        Alert" of every Quest_Base_C; to the guests when that changes, and
        every few seconds anyway (a guest who just joined).
      * GUEST: one plain Quest_Base_C of its own per marker, spawned at the
        place (not replicated, this screen only), and the game's own Place
        Quest Location Alert on it - the same widget, at the same spot. One
        the host no longer lists is destroyed. A plain Quest_Base_C's BeginPlay
        only makes its tracker line (Create UI); tutorials.lua takes any line
        not the host's out of the guest's panel. The guest's own local quests'
        markers (the wrong ones, as their tracker lines were) are hidden.

    Nothing engine is kept across ticks: our markers are remembered by path.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")
local Chan   = require("rpcchan")

local QM = {}

local QUEST_C    = "Quest_Base_C"
local QUEST_PATH = "/Game/VideoStore/core/blueprint/quest/Quest_Base.Quest_Base_C"
local ALERT      = "Quest Location Alert"
local MSG        = "qmarks"
local OP_SPAWN   = "showing a quest's marker on a guest (questmarks.lua)"
local TICK       = 0.5      -- s: host looks, guest reconciles
local AGAIN      = 5.0      -- s: the host sends the list anyway
local MAX_MARKS  = 16
local SAME       = 20.0     -- cm: a marker within this of a wanted place is that place's
local MAX_SPAWNS = 3        -- per wanted place: a marker that does not show up is not spawned forever

local stats = { sent = 0, received = 0, spawned = 0, removed = 0, hidden = 0 }
-- host
local nextHost, lastSig, lastSent = 0, nil, -1e9
-- guest
local want = nil            -- { {x, y, z}, ... } from the host, newest
local mine = {}             -- path of a marker actor we spawned -> { x, y, z }
local spawns = {}           -- "x;y;z" of a wanted place -> markers spawned for it
local nextGuest = 0

local function vecOf(v)
    local t = UE.vec(v)
    if not t then return nil end
    return { x = t.X, y = t.Y, z = t.Z }
end

local function isVisible(comp)
    local ok, v = pcall(function() return comp:IsVisible() end)
    return ok and v == true
end

--- Host: the visible markers, as "x;y;z" strings (whole cm), sorted.
function QM._hostMarks()
    local out = {}
    for _, q in ipairs(UE.findAll(QUEST_C) or {}) do
        if UE.alive(q) then
            local comp = UE.TryGet(q, ALERT)
            if UE.valid(comp) and isVisible(comp) then
                local loc = nil
                pcall(function() loc = vecOf(comp:K2_GetComponentLocation()) end)
                if loc then out[#out + 1] = ("%.0f;%.0f;%.0f"):format(loc.x, loc.y, loc.z) end
            end
        end
        if #out >= MAX_MARKS then break end
    end
    table.sort(out)
    return out
end

function QM.tickHost(now)
    if not UE.IsServer() or UE.IsStandalone() then return end
    if now < nextHost then return end
    nextHost = now + TICK
    local marks = QM._hostMarks()
    local sig = table.concat(marks, "|")
    if sig == lastSig and now - lastSent < AGAIN then return end
    local f = { n = tostring(#marks) }
    for i, m in ipairs(marks) do f["m" .. i] = m end
    Chan.broadcast(MSG, f)
    lastSig, lastSent = sig, now
    stats.sent = stats.sent + 1
end

local function onMarks(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    local n = math.min(tonumber(f.n) or 0, MAX_MARKS)
    local list = {}
    for i = 1, n do
        local x, y, z = tostring(f["m" .. i] or ""):match("^(%-?%d+);(%-?%d+);(%-?%d+)$")
        if x then list[#list + 1] = { x = tonumber(x), y = tonumber(y), z = tonumber(z) } end
    end
    want = list
    nextGuest = 0
    stats.received = stats.received + 1
end

local function near(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
    return dx * dx + dy * dy + dz * dz <= SAME * SAME
end

local function spawnMarker(p)
    local cls = UE.staticFind(QUEST_PATH)
    if not UE.valid(cls) then cls = UE.load(QUEST_PATH) end
    local gs, w = UE.GetGameplayStatics(), UE.GetWorld()
    if not (UE.valid(cls) and UE.valid(gs) and UE.valid(w)) then return nil end
    local xform = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                    Translation = { X = p.x, Y = p.y, Z = p.z },
                    Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
    local a = nil
    pcall(function() a = gs:BeginDeferredActorSpawnFromClass(w, cls, xform, 1, nil, 0) end)
    if not UE.valid(a) then return nil end
    pcall(function() a:SetReplicates(false) end)          -- this screen only
    pcall(function() gs:FinishSpawningActor(a, xform, 0) end)
    if not UE.TryCall(a, "Place Quest Location Alert", { X = p.x, Y = p.y, Z = p.z }) then
        pcall(function() a:K2_DestroyActor() end)
        return nil
    end
    return a
end

local function reconcile()
    local quests = UE.findAll(QUEST_C) or {}
    local wanted = want or {}
    local covered = {}
    -- Only the places still wanted keep their spawn count.
    local keys = {}
    for i, w in ipairs(wanted) do keys[i] = ("%d;%d;%d"):format(w.x, w.y, w.z) end
    local kept = {}
    for _, k in ipairs(keys) do kept[k] = spawns[k] end
    spawns = kept
    local alive = {}
    for _, q in ipairs(quests) do
        if UE.alive(q) then
            local path = UE.pathOf(q)
            local at = path and mine[path]
            if at then
                alive[path] = true
                local keep = false
                for i, w in ipairs(wanted) do
                    if not covered[i] and near(at, w) then covered[i], keep = true, true break end
                end
                if not keep then
                    pcall(function() q:K2_DestroyActor() end)
                    mine[path] = nil
                    stats.removed = stats.removed + 1
                end
            else
                -- The guest's own (local, wrong) quest: its marker is not the store's.
                local comp = UE.TryGet(q, ALERT)
                if UE.valid(comp) and isVisible(comp) then
                    pcall(function() comp:SetVisibility(false, false) end)
                    stats.hidden = stats.hidden + 1
                end
            end
        end
    end
    -- Ours that are gone by themselves are forgotten.
    for path in pairs(mine) do if not alive[path] then mine[path] = nil end end
    for i, w in ipairs(wanted) do
        if not covered[i] and (spawns[keys[i]] or 0) < MAX_SPAWNS then
            spawns[keys[i]] = (spawns[keys[i]] or 0) + 1
            local ran, a = Safety.guard(OP_SPAWN, spawnMarker, w)
            if ran and a then
                local path = UE.pathOf(a)
                if path then mine[path] = { x = w.x, y = w.y, z = w.z } end
                stats.spawned = stats.spawned + 1
            end
        end
    end
end

function QM.tickGuest(now)
    if not UE.IsClient() then return end
    if want == nil or now < nextGuest then return end
    nextGuest = now + TICK
    reconcile()
end

function QM.stats() return stats end

function QM.reset()
    -- Ours go with the session (best effort: the world may be going too).
    if next(mine) then
        for _, q in ipairs(UE.findAll(QUEST_C) or {}) do
            local path = UE.alive(q) and UE.pathOf(q)
            if path and mine[path] then pcall(function() q:K2_DestroyActor() end) end
        end
    end
    nextHost, lastSig, lastSent = 0, nil, -1e9
    want, mine, spawns, nextGuest = nil, {}, {}, 0
end

function QM.init()
    -- A short name ue.lua does not know is learned from a live object of
    -- exactly that class - and the host has only subclasses of it.
    UE.knowClass(QUEST_C, QUEST_PATH, true)
    Chan.on(MSG, function(f) Log.guard("the host's quest markers", onMarks, f) end)
end

QM._onMarks = onMarks
return QM
