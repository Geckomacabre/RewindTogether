--[[
    Rewind Together - the store's doors as the host's: open or shut, usable

    REPORTED (1.9.6, the player on a guest): "friend says he can't close the
    door to start the next day". What a guest's game does with the front
    door, read off the dump (full-20261203):

      * The front door (Door_FrontDoor_C) is only usable from closing time:
        its "Timer Event Find Actor to Bind" (bp/Door_FrontDoor.txt @381-@1127)
        binds it to the GameMode's weather (Time is Update, Day Shift end) and
        open sign, and those make it interactable and show its "close the
        store" prompt (Weather Day Shift End Event @1132: Set Interactable(true),
        Toggle 3D Widget(true)). That timer starts from a GetGameMode, which a
        guest does not have: on a guest's copy it never binds. The door never
        became usable there and its prompt never showed - the guest was never
        told the store could be closed, and its own click did nothing.
      * (Inferred, not measured.) The door stands open all day on the host
        (Core_Gamemode "End of the day" @7149 opens it for the next morning;
        customers swing it). A door's swing is a timer of its own (Door_C
        Toggle Door @3061), not replicated; mirror.lua plays each swing as it
        happens since 6d5560f, but a guest who joined after the last one has
        its door where its own game left it (its level's Start Open, @1667).
        A guest's click is replayed on the host from the guest's camera
        (guestinput.lua): aimed at a door that is shut on its screen and open
        on the host's, it can go through the host's doorway and hit nothing.
      * Nothing in the mod refused it: a guest's click on the front door is
        replayed on the host as any other, and the host's door closes and ends
        the day natively (Door Close -> Core_Gamemode "End of the day", bound in
        Bind Gatherer Actors @33245). Only while the host's summary is up is a
        guest's press dropped (guestinput.lua dayIsOver): the door is usable
        again by then and a second close would end the day twice.

    WHAT THIS DOES

      * HOST: once a second, the state of the doors the day drives - the
        front door(s) and the dealer's back door: open, half open, usable,
        prompt shown - to the guests when it changes, and every few seconds
        anyway (a guest who just joined).
      * GUEST: its copy of each door (the nearest of the class, within 40 cm)
        is put the same way, through the door's own functions: Toggle Door
        swings it with its sounds and does nothing where it already is,
        Set Interactable and Toggle 3D Widget give it the host's prompt and
        context menu. A guest's own click on it then goes to the host (where
        its Interaction closes the store natively), from a door that is where
        the host's is.

    The coiling back-alley door is left out: its Toggle Door destroys its
    meshes (an expansion that was bought, worldsync's).
]]

local Log  = require("log")
local UE   = require("ue")
local Chan = require("rpcchan")

local Doors = {}

local DOOR_C   = "Door_C"
local MSG      = "doors"
local TICK     = 1.0       -- s: the host looks
local AGAIN    = 5.0       -- s: the host sends anyway
local NEAR     = 40.0      -- cm
local HALF     = 25.0      -- the dealer's "slightly open" (bp/BlackMarket.txt @4579)
local MAX      = 24
local SKIP     = { Door_BackAlley_Coiling_C = true }
-- Only the doors whose state the store's day drives on the host alone (the
-- weather, the open sign, the dealer). Not Door_Adult: it opens by itself for
-- whoever walks in, on each machine (bp/Door_Adult.txt @15-@327); the other
-- doors open by a click, which is replayed on the host and mirrored.
local SYNCED   = { Door_FrontDoor_C = true, ["Door_Electronics-FrontDoor_C"] = true, Door_Backstore_C = true }
-- Their own short names, so a list of one class is GetAllActorsOfClass (mirror.lua's lines carry them).
local CLASSES  = {
    Door_FrontDoor_C  = "/Game/VideoStore/asset/prop/Door/Door_FrontDoor.Door_FrontDoor_C",
    Door_Backstore_C  = "/Game/VideoStore/asset/prop/Door/Door_Backstore.Door_Backstore_C",
}

local stats = { sent = 0, received = 0, swung = 0, usable = 0, prompts = 0, missed = 0 }
local nextHost, lastSig, lastSent = 0, nil, -1e9
local placeOf = {}         -- full name -> "x;y;z" (a door never moves)

local function bit(v) return v == true and "1" or "0" end

local function widgetShown(d)
    local w = UE.TryGet(d, "Widget3D")
    if not UE.valid(w) then return nil end
    local ok, v = pcall(function() return w:IsVisible() end)
    if not ok then return nil end
    return v == true
end

--- Host: "x;y;z;OHIW" per door (open, half open, interactable, prompt), sorted.
function Doors._hostStates()
    local out = {}
    for _, d in ipairs(UE.findAll(DOOR_C) or {}) do
        if UE.alive(d) and SYNCED[UE.ClassNameOf(d) or ""] then
            local name = nil
            pcall(function() name = d:GetFullName() end)
            local place = name and placeOf[name]
            if not place then
                local at = nil
                pcall(function() at = UE.vec(d:K2_GetActorLocation()) end)
                if at then
                    place = ("%.0f;%.0f;%.0f"):format(at.X, at.Y, at.Z)
                    if name then placeOf[name] = place end
                end
            end
            if place then
                local shown = widgetShown(d)
                out[#out + 1] = place .. ";" .. bit(UE.TryGet(d, "Open")) .. bit(UE.TryGet(d, "Half Open"))
                    .. bit(UE.TryGet(d, "Interactable")) .. (shown == nil and "-" or bit(shown))
            end
        end
        if #out >= MAX then break end
    end
    table.sort(out)
    return out
end

function Doors.tickHost(now)
    if not UE.IsServer() or UE.IsStandalone() then return end
    if now < nextHost then return end
    nextHost = now + TICK
    if not Chan.isReady() then return end
    local list = Doors._hostStates()
    local sig = table.concat(list, "|")
    if sig == lastSig and now - lastSent < AGAIN then return end
    local f = { n = tostring(#list) }
    for i, s in ipairs(list) do f["d" .. i] = s end
    if Chan.broadcast(MSG, f) > 0 then
        lastSig, lastSent = sig, now
        stats.sent = stats.sent + 1
    end
end

local function nearestDoor(at)
    local best, bestD = nil, NEAR
    for _, d in ipairs(UE.findAll(DOOR_C) or {}) do
        local v = nil
        pcall(function() v = UE.vec(d:K2_GetActorLocation()) end)
        if v then
            local dx, dy, dz = v.X - at.X, v.Y - at.Y, v.Z - at.Z
            local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
            if dist < bestD then best, bestD = d, dist end
        end
    end
    return best
end

--- A door ajar (Half Open) made shut-in-state, as Door_C Interaction does
--- before it opens it wide (bp/Door.txt @70-@117). Returns true when it was ajar.
function Doors.unhalf(d)
    if UE.TryGet(d, "Half Open") ~= true then return false end
    UE.TrySet(d, "Half Open", false)
    UE.TrySet(d, "Open", false)
    UE.TrySet(d, "Full close", false)
    return true
end

--- Guest: one door put as the host's.
function Doors._apply(entry)
    local x, y, z, o, h, i, w = tostring(entry):match("^(%-?%d+);(%-?%d+);(%-?%d+);([01])([01])([01])([01%-])$")
    if not x then return end
    local d = nearestDoor({ X = tonumber(x), Y = tonumber(y), Z = tonumber(z) })
    if not d or not SYNCED[UE.ClassNameOf(d) or ""] then stats.missed = stats.missed + 1 return end
    local open, half = o == "1", h == "1"
    -- Ajar here, wide open on the host (the dealer's door clicked open):
    -- the door's own Interaction first forgets the crack (@84-@106), or
    -- Toggle Door would find it open already and do nothing (@3061).
    if open and not half then Doors.unhalf(d) end
    if (UE.TryGet(d, "Open") == true) ~= open then
        -- Its own swing, sounds and all; a door already there does nothing (@3061).
        if UE.TryCall(d, "Toggle Door", open, (open and half) and HALF or 0.0) then stats.swung = stats.swung + 1 end
    end
    local usable = i == "1"
    if (UE.TryGet(d, "Interactable") == true) ~= usable then
        if UE.TryCall(d, "Set Interactable", usable) then stats.usable = stats.usable + 1 end
    end
    if w ~= "-" then
        local shown = widgetShown(d)
        if shown ~= nil and shown ~= (w == "1") then
            if UE.TryCall(d, "Toggle 3D Widget", w == "1") then stats.prompts = stats.prompts + 1 end
        end
    end
end

local function onDoors(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    stats.received = stats.received + 1
    for k = 1, math.min(tonumber(f.n) or 0, MAX) do
        local e = f["d" .. k]
        if e then Doors._apply(e) end
    end
end

function Doors.stats() return stats end

function Doors.reset()
    nextHost, lastSig, lastSent, placeOf = 0, nil, -1e9, {}
end

function Doors.init()
    for short, path in pairs(CLASSES) do UE.knowClass(short, path, true) end
    Chan.on(MSG, function(f) Log.guard("the host's doors", onDoors, f) end)
end

Doors._onDoors = onDoors
return Doors
