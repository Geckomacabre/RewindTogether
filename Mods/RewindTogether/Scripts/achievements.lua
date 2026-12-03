--[[
    Rewind Together - an achievement a guest earns is the guest's too

    THE GAME'S ACHIEVEMENTS (bp full-20261203 Achievement): a library of
    static functions - "Unlock Steam Achievement(Name)", "Increase Progress
    Of Steam Stats(Stat, Value)", "Set Progress Of Steam Achievement(Stat,
    Name, Value)" - each a SteamProUserStats call for the LOCAL Steam user
    (@91-@474). A guest's action runs on the host (guestinput.lua's window),
    so what it earned went to the host's Steam account only.

    DECIDED (coordinator, 3 Dec 2026): the host keeps them as the store's
    milestones, exactly as now - never unlocked twice there for a guest. And
    the guest whose own action earned it gets it on ITS Steam account too:
    its own game runs the same library call, locally.

    HOW: on the host a Blueprint hook on those three (never an engine
    function - PROJECT.md) notes, while a window is open for a guest
    (Native.playingAs), what was earned and sends it to that guest. Outside a
    window it is the host's own: nothing is sent. The guest calls the same
    function on the library's default object; Steam ignores an achievement
    already unlocked, and the stats are this player's own progress.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")

local Ach = {}

local LIB = "/Game/VideoStore/core/blueprint/achievement/Achievement"
local CDO = LIB .. ".Default__Achievement_C"
local FNS = {
    unlock = LIB .. ".Achievement_C:Unlock Steam Achievement",
    stat   = LIB .. ".Achievement_C:Increase Progress Of Steam Stats",
    set    = LIB .. ".Achievement_C:Set Progress Of Steam Achievement",
}
local OP_HOOK = "watching the store's achievements for a guest's share"
local OP_DO   = "unlocking a guest's achievement on its own Steam account"
local RETRY   = 10.0

local hooked, nextTry = {}, 0
local stats = { sent = 0, done = 0 }

local function num(p)
    local v = nil
    pcall(function() v = p:get() end)
    return tonumber(v)
end

local function forward(kind, a, b, c)
    local pc = require("native").playingAs()
    if not pc then return end                 -- the host's own
    local f = { k = kind, a = tostring(num(a) or ""), b = tostring(num(b) or ""), c = tostring(num(c) or "") }
    if f.a == "" then return end
    if require("rpcchan").sendTo(pc, "ach", f) then stats.sent = stats.sent + 1 end
end

local function hookAll()
    for kind, path in pairs(FNS) do
        if not hooked[path] and UE.valid(StaticFindObject(path)) then
            local ok, err = pcall(RegisterHook, path, function(_, a, b, c)
                Safety.guard(OP_HOOK, forward, kind, a, b, c)
            end)
            if ok then hooked[path] = true
            else Log.warn("%s: could not hook %s (%s)", OP_HOOK, kind, tostring(err)) end
        end
    end
end

--- Guest: the host's game says this player's action earned it.
local function onAch(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    local a, b, c = tonumber(f.a), tonumber(f.b), tonumber(f.c)
    if not a then return end
    local lib = UE.staticFind(CDO)
    if not UE.valid(lib) then lib = UE.load(CDO) end
    if not UE.valid(lib) then return end
    local w = UE.GetWorld()
    local ok = pcall(function()
        if f.k == "unlock" then
            lib["Unlock Steam Achievement"](lib, a, w)
        elseif f.k == "stat" and b then
            lib["Increase Progress Of Steam Stats"](lib, a, b, w)
        elseif f.k == "set" and b and c then
            lib["Set Progress Of Steam Achievement"](lib, a, b, c, w)
        else
            error("unknown")
        end
    end)
    if ok then
        stats.done = stats.done + 1
        Log.info("achievements: the host's store gave this player its share (%s %d)", f.k, a)
    end
end

--- Host, from main.lua's tick: the hooks, once the library is loaded.
function Ach.tick(now)
    if not UE.IsServer() or UE.IsStandalone() or now < nextTry then return end
    nextTry = now + RETRY
    Safety.guard(OP_HOOK, hookAll)
end

function Ach.report()
    local n = 0
    for _ in pairs(hooked) do n = n + 1 end
    return ("achievements: %d of 3 watched, %d sent to the guest who earned them, %d done here"):format(n, stats.sent, stats.done)
end

function Ach.reset() nextTry = 0 end

function Ach.init()
    Safety.guard(OP_DO, function()
        require("rpcchan").on("ach", function(f) Log.guard("an achievement from the host", onAch, f) end)
    end)
end

Ach._forward, Ach._onAch = forward, onAch        -- tests
return Ach
