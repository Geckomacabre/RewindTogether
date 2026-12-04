--[[
    Rewind Together - the calendar's events (Fall Harvest, Halloween, ...) on a guest

    FOUND LIVE (1.9.7 test, save 5): "props aren't syncing either". The host's
    plaza had the Fall Harvest (a gazebo, string lights, pumpkins, hay, four
    vendors, fireworks) and the guest's plaza was empty. Class diff, host vs
    guest: Event_Fall-Harvest_C 2/0, AI_Harvest-Vendor_Character_C 4/0,
    BP_Fireworks_Multi_C 1/0, StaticMeshActor +152, PointLight +7, FakeShadow_C +9.

    HOW AN EVENT COMES ABOUT (read off the dump, full-20261203)

      * The store level has an EventSystem_C. Its BeginPlay "Bind Actors"
        (bp/EventSystem.txt @2104-@2663) waits for the GameMode's Actor
        Gatherer calendar, binds its "Day Event generated" and runs it with
        today's events. A guest has no GameMode, so it waits forever (a 1 s
        Delay loop) and never runs an event.
      * "Day Event generated" (@2669) runs "Clear previous event" (destroys
        the ones it spawned), then "Spawn Event Actor" (@1637) for each of
        today's events: an Event_<Season>-<Name>_C at the world's origin, its
        "Event System Reference" set to the EventSystem. It then runs "Preload
        var of tomorrow event" (a second, Construct Only copy of tomorrow's;
        that is the host's second Event_Fall-Harvest_C) and "Do we load
        Terrace or not" (@2759: L_Store01_Terrace streamed in unless one of
        today's events sets "Unload Terrace Objects").
      * An event's BeginPlay calls its Start Event (Event_Base @10). That
        STREAMS ITS OWN SUB-LEVEL, picked by the EventSystem's "Store Level"
        (e.g. Event_Fall-Harvest Start Event @10-@404 ->
        L_Store01_Event-Fall_Harverst; Event_Base Load Event Level ->
        LoadLevelInstanceBySoftObjectPtr). All the props live in that
        sub-level: the Harvest's 92 static mesh actors, 7 point lights, 9 fake
        shadows, 4 AI_Harvest-Vendor_Character_C and its BP_Fireworks_Multi_C
        (inventory.tsv). The event's ReceiveDestroyed unloads it (Event_Base @48).
      * Fireworks and the like run on the GameMode's clock: the event binds
        its "Time is Update" / "Event Weather Minute" through GetGameMode
        (Harvest @772, MedievalFair @506, StoreBirthday @601, DemolitionDerby
        @1441, UFO @484) and then calls BP_Fireworks_Multi_C Trigger or
        Event_Winter-UFO "Start Sequencer UFO". On a guest that bind never
        happens.

    WHAT THIS DOES - the native path, no meshes sent

      * HOST: once a second, which events its EventSystem has spawned (the
        "Events Spawned" array, by class), its Store Level and whether the
        terrace is loaded; to the guests when that changes and every few
        seconds anyway (a guest who just joined).
      * GUEST: its own EventSystem is made to do what the host's did, with
        its own functions: Store Level set to the host's, "Clear previous
        event", "Spawn Event Actor" for each of the host's events, "Do we load
        Terrace or not". Each event then streams its own sub-level on the
        guest, with its props, lights and vendors at the level's own places,
        and is destroyed (its level unloaded) when the host's day moves on.
      * The clock-driven moments are the host's: its BP_Fireworks_Multi_C
        Trigger and Event_Winter-UFO "Start Sequencer UFO" are hooked
        (Blueprint functions) and played on the guest's copies.

    Vendors and other NPCs from an event's level are the guest's own copies:
    not npcsync's four classes (they are not swept), standing at their stalls
    as the level placed them.
]]

local Log  = require("log")
local UE   = require("ue")
local Chan = require("rpcchan")

local Events = {}

local MSG, FX_MSG = "events", "eventfx"
local ES       = "EventSystem_C"
local ES_PATH  = "/Game/VideoStore/asset/outside/EventSystem/EventSystem.EventSystem_C"
local TICK     = 1.0        -- s: the host looks, the guest reconciles
local AGAIN    = 5.0        -- s: the host sends anyway
local TRIES    = 3          -- per wanted state: a setup that does not take is not redone forever
local FX_NEAR  = 300.0      -- cm: the guest's fireworks stand where the host's do

-- Every event the EventSystem can spawn (Return Event Class based on Event,
-- bp/EventSystem.txt @49-@573), by its own class name -> its path. Only
-- these are ever spawned from a host's message.
local DIR = "/Game/VideoStore/asset/outside/EventSystem/Events/"
local EVENTS = {}
for _, e in ipairs({
    "fall/Event_Fall-CometInTheSKy", "Event_Fall-DemolitionDerby", "fall/Event_Fall-Friday13th",
    "fall/Event_Fall-Halloween", "fall/Event_Fall-Harvest", "fall/Event_Fall-RemembranceDay",
    "fall/Event_Fall-ScienceFair", "fall/Event_Fall-Thanksgiving",
    "spring/Event_Spring-AprilFool", "spring/Event_Spring-Easter", "spring/Event_Spring-FlowersFestivale",
    "spring/Event_Spring-Friday13th", "spring/Event_Spring-MedievalFair", "spring/Event_Spring-MovieStar",
    "spring/Event_Spring-SpringBreak",
    "summer/Event_Summer-Circus", "summer/Event_Summer-FilmNoir", "summer/Event_Summer-Friday13th",
    "summer/Event_Summer-SchoolProm", "summer/Event_Summer-StoreBirthday", "summer/Event_Summer-SummerCamp",
    "summer/Event_Summer-Western",
    "winter/Event_Winter-BlueMonday", "winter/Event_Winter-Friday13th", "winter/Event_Winter-UFO",
    "winter/Event_Winter-santaVisiting", "winter/Event_Winter-valentineDay", "winter/Event_Winter-xMasHolidays",
}) do
    local name = e:match("([^/]+)$")
    EVENTS[name .. "_C"] = DIR .. e .. "." .. name .. "_C"
end

-- The host's clock-driven moments, hooked: { function path, kind }.
local FX = {
    { "/Game/FireworksSpecialEffect/Common/BP/BP_Fireworks_Multi.BP_Fireworks_Multi_C:Trigger", "fw",
      cls = "BP_Fireworks_Multi_C", fn = "Trigger" },
    { DIR .. "winter/Event_Winter-UFO.Event_Winter-UFO_C:Start Sequencer UFO", "ufo",
      cls = "Event_Winter-UFO_C", fn = "Start Sequencer UFO" },
}

local stats = { sent = 0, received = 0, setups = 0, spawned = 0, terrace = 0, fx = 0, fxPlayed = 0, missing = 0 }
-- host
local nextHost, lastSig, lastSent = 0, nil, -1e9
local hooked, nextHook, fxQueue = {}, 0, {}
-- guest
local want = nil            -- { names = {sorted}, sig, store, terrace }
local tries = {}            -- sig -> setups attempted
local nextGuest = 0
local inited = false

--- The elements of a TArray (or a plain table in the tests), as a Lua list.
local function listOf(arr)
    local out = {}
    if type(arr) == "table" and arr.ForEach == nil then
        for _, v in ipairs(arr) do out[#out + 1] = v end
        return out
    end
    pcall(function()
        arr:ForEach(function(_, e)
            local v = e
            pcall(function() v = e:get() end)
            out[#out + 1] = v
        end)
    end)
    return out
end

--- The events an EventSystem has spawned (alive, known), sorted class names.
local function spawnedOf(es)
    local names, seen = {}, {}
    for _, a in ipairs(listOf(UE.TryGet(es, "Events Spawned"))) do
        local n = UE.alive(a) and UE.ClassNameOf(a) or nil
        if n and EVENTS[n] and not seen[n] then seen[n] = true names[#names + 1] = n end
    end
    table.sort(names)
    return names
end

local function terraceOf(es)
    return UE.valid(UE.TryGet(es, "Terrace level Loaded")) and "1" or "0"
end

--------------------------------------------------------------------------
-- Host
--------------------------------------------------------------------------

function Events._hostState()
    local es = UE.findFirst(ES)
    if not UE.valid(es) then return nil end
    return { e = table.concat(spawnedOf(es), ","), s = tostring(tonumber(UE.TryGet(es, "Store Level")) or 0),
             t = terraceOf(es) }
end

local function hookFx(now)
    if now < nextHook then return end
    nextHook = now + 5
    for _, h in ipairs(FX) do
        local path, kind = h[1], h[2]
        local f = StaticFindObject and StaticFindObject(path) or nil
        local addr = nil
        if UE.valid(f) then pcall(function() addr = f:GetAddress() end) end
        if addr and hooked[path] ~= addr then
            local ok = pcall(function()
                RegisterHook(path, function(ctx)
                    if not UE.IsServer() or #fxQueue >= 16 then return end
                    local self = ctx
                    pcall(function() self = ctx:get() end)
                    local at = nil
                    pcall(function() at = UE.vec(self:K2_GetActorLocation()) end)
                    if at then fxQueue[#fxQueue + 1] = ("%s;%.0f;%.0f;%.0f"):format(kind, at.X, at.Y, at.Z) end
                end)
            end)
            if ok then hooked[path] = addr end
        end
    end
end

local function tickHost(now)
    hookFx(now)
    if #fxQueue > 0 and Chan.isReady() then
        local f = { n = tostring(#fxQueue) }
        for i, l in ipairs(fxQueue) do f["f" .. i] = l end
        if Chan.broadcast(FX_MSG, f) > 0 then stats.fx = stats.fx + #fxQueue end
        fxQueue = {}
    end
    if now < nextHost then return end
    nextHost = now + TICK
    if not Chan.isReady() then return end
    local st = Events._hostState()
    if not st then return end
    local sig = st.e .. "|" .. st.s .. "|" .. st.t
    if sig == lastSig and now - lastSent < AGAIN then return end
    if Chan.broadcast(MSG, st) > 0 then
        if sig ~= lastSig then Log.info("events: today's on the host: %s (terrace %s)", st.e == "" and "none" or st.e, st.t) end
        lastSig, lastSent = sig, now
        stats.sent = stats.sent + 1
    end
end

--------------------------------------------------------------------------
-- Guest
--------------------------------------------------------------------------

local function onEvents(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    stats.received = stats.received + 1
    local names = {}
    for n in tostring(f.e or ""):gmatch("[^,]+") do
        if EVENTS[n] then names[#names + 1] = n end      -- only the game's own events
    end
    table.sort(names)
    local store = tonumber(f.s) or 0
    local terrace = f.t == "1" and "1" or "0"
    want = { names = names, store = store, terrace = terrace,
             sig = table.concat(names, ",") .. "|" .. store .. "|" .. terrace }
    nextGuest = 0
end

--- Guest: its EventSystem put as the host's, with its own functions.
function Events._reconcile()
    if not want then return end
    local es = UE.findFirst(ES)
    if not UE.valid(es) then return end
    local have = table.concat(spawnedOf(es), ",")
    local wantNames = table.concat(want.names, ",")
    local eventsOk = have == wantNames
    local terraceOk = terraceOf(es) == want.terrace
    if eventsOk and terraceOk then return end
    tries[want.sig] = (tries[want.sig] or 0) + 1
    if tries[want.sig] > TRIES then return end
    stats.setups = stats.setups + 1
    if not eventsOk then
        -- Which sub-level each event streams (Start Event switches on it).
        UE.TrySet(es, "Store Level", want.store)
        -- Day Event generated, as the host's ran it (@2669): the old ones
        -- (and their levels, Event_Base ReceiveDestroyed) go, today's come.
        UE.TryCall(es, "Clear previous event")
        for _, n in ipairs(want.names) do
            local cls = UE.load(EVENTS[n])
            if UE.valid(cls) and UE.TryCall(es, "Spawn Event Actor", cls) then
                stats.spawned = stats.spawned + 1
            else
                stats.missing = stats.missing + 1
            end
        end
    end
    -- The terrace, as its own function decides it from today's events (@2759).
    if UE.TryCall(es, "Do we load Terrace or not") then stats.terrace = stats.terrace + 1 end
    Log.info("events: the host's day here: %s (terrace %s)", wantNames == "" and "no event" or wantNames, want.terrace)
end

local function nearestOf(cls, at, within)
    local best, bestD = nil, within
    for _, a in ipairs(UE.findAll(cls) or {}) do
        local v = nil
        pcall(function() v = UE.vec(a:K2_GetActorLocation()) end)
        if v then
            local dx, dy, dz = v.X - at.X, v.Y - at.Y, v.Z - at.Z
            local d = math.sqrt(dx * dx + dy * dy + dz * dz)
            if d < bestD then best, bestD = a, d end
        end
    end
    return best
end

local function onFx(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    for i = 1, math.min(tonumber(f.n) or 0, 16) do
        local kind, x, y, z = tostring(f["f" .. i] or ""):match("^(%a+);(%-?%d+);(%-?%d+);(%-?%d+)$")
        for _, h in ipairs(FX) do
            if kind == h[2] then
                -- An event actor stands at the origin on both; fireworks where the level put them.
                local a = nearestOf(h.cls, { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }, FX_NEAR)
                if a and UE.TryCall(a, h.fn) then stats.fxPlayed = stats.fxPlayed + 1 end
            end
        end
    end
end

--------------------------------------------------------------------------

function Events.init()
    if inited then return end
    inited = true
    UE.knowClass(ES, ES_PATH, true)
    UE.knowClass("BP_Fireworks_Multi_C", "/Game/FireworksSpecialEffect/Common/BP/BP_Fireworks_Multi.BP_Fireworks_Multi_C", true)
    UE.knowClass("Event_Winter-UFO_C", EVENTS["Event_Winter-UFO_C"], true)
    Chan.on(MSG, function(f) Log.guard("the host's events", onEvents, f) end)
    Chan.on(FX_MSG, function(f) Log.guard("the host's event fireworks", onFx, f) end)
end

--- One phase for both sides (main.lua buildPhases, in a session).
function Events.tick(now)
    Events.init()
    if UE.IsServer() and not UE.IsStandalone() then
        tickHost(now)
    elseif UE.IsClient() then
        if want and now >= nextGuest then
            nextGuest = now + TICK
            Events._reconcile()
        end
    end
end

function Events.stats() return stats end

function Events.reset()
    nextHost, lastSig, lastSent, fxQueue, nextHook, hooked = 0, nil, -1e9, {}, 0, {}
    want, tries, nextGuest = nil, {}, 0
end

Events._onEvents, Events._onFx, Events._events = onEvents, onFx, EVENTS
return Events
