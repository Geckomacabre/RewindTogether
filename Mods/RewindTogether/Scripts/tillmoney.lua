--[[
    Rewind Together - a guest's own bills and coins at the till

    REPORTED (17 Nov 2026, a friend over the Steam relay): counting change at
    the till "felt wrong" and was "very laggy" on the guest's screen.

    WHY (read off bp/CheckOut.txt, "Event - Player click on money with Left
    Click", @3313). A click on a stack in the drawer spawns one bill or coin at
    the stack and THEN asks for the GameMode - to take its value out of the
    store's money - before anything else. A guest has no GameMode (it lives on
    the host), so on a guest the event stops right there: the new bill is left
    lying on its stack, never added to the till's list, never slid onto the
    counter - and still solid, so the next click on that stack hits it instead
    of the stack. All the guest ever saw of its own click was the HOST's bill:
    made on the host when the click got there, sent back, and its 0.4 s slide
    drawn from a handful of position updates. Late, and in jumps.

    WHAT THIS DOES. The guest's own game finishes its own click, with the
    game's own functions, at once: the bill left on the stack is put on the
    till's list, the change counted so far and the drawer's display follow,
    and the bill slides onto the counter with the game's own animation
    (Money_Base "Move object to locations", the three waypoints and timings of
    @4170-@4645) and sounds. That bill is this guest's twin of the host's.
    When the host's own arrives it is hidden here - the twin already lies
    where it will lie - and from then on they go together: the host's taken
    back or cleared away takes the twin with it; a twin the host never made a
    bill for (the click was lost, or the store could not pay it) is taken off
    again. A right click (take one back) already runs on the guest as far as
    its slide; its display is brought up to date here.

    The store's money is the host's: nothing here touches it. The host's
    numbers still arrive (guestinput.lua, "till") and always win; they are
    only held back for a moment after a click of this guest's own, so an
    answer sent before the click cannot flick the display back.

    Nothing of the engine's is kept between frames: twins and the host's
    copies are remembered by path (PROJECT.md 5).
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")

local TillMoney = {}

local OP          = "a guest's own bills and coins at the till (guest)"
local LEFT        = ":Event - Player click on money with Left Click"
local RIGHT       = ":Event - Player click on money with Right Click"
local TABLE_LIST  = "Array of Spawned Money on table ref"
local STASH_LIST  = "Array Money Base ref"
local ROLE_OWN    = 3        -- ENetRole: made by this game (1: this game's copy of the host's)
local NEAR_STACK  = 2.0      -- cm: the bill the game left on a stack lies exactly on it
local UP          = 8.0      -- cm the slide lifts a bill (@4266, @4490)
local LEGS        = { 0.1, 0.2, 0.1 }   -- s: up, across, down (@4383)
local SLIDE       = 0.4      -- s in all
local TWIN_WAIT   = 2.5      -- s a twin waits for the host's own bill before it counts as refused
local COPY_WAIT   = 1.5      -- s the host's copy stays hidden after its twin is gone
local HOLD        = 0.35     -- s after a click the host's older numbers wait

local cfg = nil
local twins = {}             -- { path, cls, at, landAt, landed, copy = path of the host's }
local orphanCopies = {}      -- path of a hidden copy whose twin is gone -> when it is shown again
local hooked = {}            -- function path -> the address it was hooked at
local nextHook = 0
local lastClick = -1e9
local stats = { slides = 0, paired = 0, refused = 0, cleared = 0 }

function TillMoney.init(config) cfg = config end

local function on() return UE.IsClient() and not (cfg and cfg.GuestTillMoney == false) end

local function addressOf(o)
    local a = nil
    pcall(function() a = o:GetAddress() end)
    if a == nil then pcall(function() a = o:GetFullName() end) end
    return a
end

--- A TArray property's entries, as this frame's objects.
local function entries(arr)
    local out = {}
    if arr == nil then return out end
    pcall(function()
        arr:ForEach(function(_, e)
            local o = nil
            pcall(function() o = e:get() end)
            if UE.valid(o) then out[#out + 1] = o end
        end)
    end)
    return out
end

--- The till's own list of what lies on the counter, without `gone`.
local function dropFromList(co, gone)
    local arr = UE.TryGet(co, TABLE_LIST)
    if arr == nil then return end
    local goneAt = addressOf(gone)
    local keep = {}
    for _, o in ipairs(entries(arr)) do
        if addressOf(o) ~= goneAt then keep[#keep + 1] = o end
    end
    pcall(function()
        arr:Empty()
        for i, o in ipairs(keep) do arr[i] = o end
    end)
end

--- The drawer's little display, and whether it may be shut, from this game's
--- own numbers ("Check if Payback Money is correct..." also draws the host's
--- kind of key hints; the flag is all a guest needs of it).
local function redraw(co)
    local got, due = tonumber(UE.TryGet(co, "Actual Payback")), tonumber(UE.TryGet(co, "Money to Payback"))
    if got and due then UE.TrySet(co, "User can close the Cash Drawer", got >= due) end
    pcall(function() co["Refresh Display"](co) end)
end

local function transformOf(T, lift)
    return { Rotation    = { X = T.Rotation.X, Y = T.Rotation.Y, Z = T.Rotation.Z, W = T.Rotation.W },
             Translation = { X = T.Translation.X, Y = T.Translation.Y, Z = T.Translation.Z + (lift or 0) },
             Scale3D     = { X = T.Scale3D.X, Y = T.Scale3D.Y, Z = T.Scale3D.Z } }
end

--- The bill the game's own click left lying on `stack`: this game's own, on
--- neither of the till's lists, exactly there. Also the paths of the host's
--- bills and coins already about at the click (see "ONLY ONE MADE AFTER THE
--- CLICK", sweep).
local function leftOn(co, stack)
    local at = nil
    pcall(function() at = UE.vec(stack:K2_GetActorLocation()) end)
    if not at then return nil end
    local listed = {}
    for _, o in ipairs(entries(UE.TryGet(co, STASH_LIST))) do listed[addressOf(o) or o] = true end
    for _, o in ipairs(entries(UE.TryGet(co, TABLE_LIST))) do listed[addressOf(o) or o] = true end
    local best, bd, hosts = nil, NEAR_STACK, {}
    for _, m in ipairs(UE.findAll("Money_Base_C") or {}) do
        if tonumber(UE.TryGet(m, "Role")) == ROLE_OWN then
            if not listed[addressOf(m) or m] then
                local l = nil
                pcall(function() l = UE.vec(m:K2_GetActorLocation()) end)
                if l then
                    local d = math.sqrt((l.X - at.X) ^ 2 + (l.Y - at.Y) ^ 2 + (l.Z - at.Z) ^ 2)
                    if d < bd then best, bd = m, d end
                end
            end
        else
            local path = UE.pathOf(m)
            if path then hosts[path] = true end
        end
    end
    return best, hosts
end

--- The game's own left click on a stack has just run, as far as it gets on a
--- guest. Finish it.
local function finishLeft(co, stack)
    UE.beginFrame()                                   -- the bill is newer than anything looked up this frame
    local bill, before = leftOn(co, stack)
    if not bill then return end
    local list = UE.TryGet(co, TABLE_LIST)
    if list == nil then return end
    local n = #entries(list)
    if not pcall(function() list[n + 1] = bill end) then return end
    local out = {}
    pcall(function() co["Adjust Payback Money value"](co, bill, true, out) end)
    UE.releaseOut(out)
    redraw(co)
    pcall(function() bill:SetActorEnableCollision(false) end)

    -- The slide: up off the stack, across to where the next one lies, down.
    local from, rest = nil, {}
    pcall(function() from = stack:GetTransform() end)
    pcall(function() co["Return Stack Height"](co, rest) end)
    if from and rest.Translation and rest.Rotation and rest.Scale3D then
        local path = { transformOf(from, UP), transformOf(rest, UP), transformOf(rest) }
        pcall(function()
            bill["Move object to locations"](bill, bill, path, { LEGS[1], LEGS[2], LEGS[3] }, { X = 1.0, Y = 1.0, Z = 1.0 })
        end)
        pcall(function() bill["Play Moving Sound"](bill) end)
    end
    UE.releaseOut(rest)

    local now = os.clock()
    twins[#twins + 1] = { path = UE.pathOf(bill), cls = UE.ClassNameOf(bill), at = now, landAt = now + SLIDE,
                          before = before }
    lastClick = now
    stats.slides = stats.slides + 1
    if stats.slides == 1 then
        Log.info("till: this guest's own bills and coins slide onto the counter at once (the host's copy is swapped in unseen)")
    end
end

--- The game's own right click took one back as far as its slide and its
--- count; the display is what it did not get to.
local function finishRight(co)
    redraw(co)
    lastClick = os.clock()
end

local function arg(p)
    local o = p
    pcall(function() o = p:get() end)
    return o
end

local function onLeft(ctx, moneyP)
    if not on() then return end
    local co, stack = arg(ctx), arg(moneyP)
    if UE.valid(co) and UE.valid(stack) then Safety.guard(OP, finishLeft, co, stack) end
end

local function onRight(ctx)
    if not on() then return end
    local co = arg(ctx)
    if UE.valid(co) then Safety.guard(OP, finishRight, co) end
end

--- The till's class, by walking up from the till itself (a store's till may
--- be a child class).
local function tillClassPath(co)
    local cls = nil
    pcall(function() cls = co:GetClass() end)
    for _ = 1, 8 do
        if not UE.valid(cls) then return nil end
        local name = nil
        pcall(function() name = cls:GetFName():ToString() end)
        if name == "CheckOut_C" then
            local full = nil
            pcall(function() full = cls:GetFullName() end)
            return full and (full:match("^%S+%s+(.+)$") or full) or nil
        end
        local up = nil
        pcall(function() up = cls:GetSuperStruct() end)
        cls = up
    end
    return nil
end

local function hookTill()
    local co = UE.findFirst("CheckOut_C")
    local class = UE.alive(co) and tillClassPath(co) or nil
    if not class then return end
    for suffix, fn in pairs({ [LEFT] = onLeft, [RIGHT] = onRight }) do
        local path = class .. suffix
        local f = StaticFindObject(path)
        local addr = nil
        if UE.valid(f) then pcall(function() addr = f:GetAddress() end) end
        if addr and hooked[path] ~= addr then
            local ok = pcall(function()
                RegisterHook(path, function(ctx, p)
                    Log.guard("till money (the game's own click)", fn, ctx, p)
                end)
            end)
            if ok then hooked[path] = addr end
        end
    end
end

--[[
    ONLY ONE MADE AFTER THE CLICK. 1.9.5 as first written paired a twin with
    any of the host's bills of its kind that no twin had yet - including one
    that already lay on the counter when this guest clicked (the host's own
    counting, or another guest's, or a stack of the drawer if the host's
    stacks reach a guest as copies). That one was hidden, and the real copy,
    arriving a moment later, stayed in view beside the twin: two bills where
    the host has one, and one of the host's gone from this screen. (Found
    reading the code, 2 Dec 2026; not seen in the game.) So each twin
    remembers which of the host's bills and coins were already about at its
    click (paths: numbers and names only), and is only paired with a newer one.
]]

--- The host's copy of a bill, of class `cls`, that no twin has yet and that
--- was not about yet when the twin's click was made (`before`, paths).
local function unpairedCopy(cls, byPath, before)
    local taken = {}
    for _, t in ipairs(twins) do if t.copy then taken[t.copy] = true end end
    for path in pairs(orphanCopies) do taken[path] = true end
    for path, m in pairs(byPath) do
        if not taken[path] and not (before and before[path])
           and tonumber(UE.TryGet(m, "Role")) ~= ROLE_OWN and UE.ClassNameOf(m) == cls then
            return m, path
        end
    end
    return nil
end

local function hide(o, hidden)
    if UE.TryGet(o, "bHidden") ~= hidden then pcall(function() o:SetActorHiddenInGame(hidden) end) end
end

local function sweep(now)
    local co = nil
    local keep = {}
    -- Every bill and coin about, this frame's, by path: one listing, instead
    -- of a lookup per path (each of those leaves a little memory behind in
    -- UE4SS, ue.lua - and this runs many times a second during a sale).
    local byPath = {}
    for _, m in ipairs(UE.findAll("Money_Base_C") or {}) do
        local path = UE.alive(m) and UE.pathOf(m) or nil
        if path then byPath[path] = m end
    end
    for _, t in ipairs(twins) do
        local bill = byPath[t.path]
        local copy = t.copy and byPath[t.copy] or nil
        if not UE.alive(bill) then
            -- Taken back here (the game's own right click destroys it at the end
            -- of its slide). The host's copy goes the same way a moment later;
            -- one that does not is shown again.
            if UE.alive(copy) then orphanCopies[t.copy] = now + COPY_WAIT end
        elseif t.copy and not UE.alive(copy) then
            -- The host took its bill back, or cleared the counter: the twin too.
            co = co or UE.findFirst("CheckOut_C")
            if UE.alive(co) then dropFromList(co, bill) end
            pcall(function() bill:K2_DestroyActor() end)
            stats.cleared = stats.cleared + 1
        elseif not t.copy and now - t.at > TWIN_WAIT then
            -- The host never made a bill for it: the click was lost on the way,
            -- or the store could not pay it. Off the counter again; the host's
            -- numbers put the display right.
            co = co or UE.findFirst("CheckOut_C")
            if UE.alive(co) then dropFromList(co, bill) end
            pcall(function() bill:K2_DestroyActor() end)
            stats.refused = stats.refused + 1
            Log.debug("till: a %s the host did not put on the counter was taken off again", tostring(t.cls))
        else
            if not t.copy then
                local m, path = unpairedCopy(t.cls, byPath, t.before)
                if m then
                    t.copy = path
                    stats.paired = stats.paired + 1
                    -- The host switches its bill's collision off (@4137); that
                    -- does not travel, and a hidden copy must not stop a click.
                    pcall(function() m:SetActorEnableCollision(false) end)
                end
                copy = m
            end
            if UE.alive(copy) then hide(copy, true) end
            if not t.landed and now >= t.landAt then
                t.landed = true
                pcall(function() bill["Play Deposit Sound"](bill) end)
            end
            keep[#keep + 1] = t
        end
    end
    twins = keep
    for path, untilT in pairs(orphanCopies) do
        local copy = byPath[path]
        if not UE.alive(copy) then
            orphanCopies[path] = nil
        elseif now >= untilT then
            hide(copy, false)
            orphanCopies[path] = nil
        end
    end
end

function TillMoney.busy() return #twins > 0 or next(orphanCopies) ~= nil end

--- main.lua's fast loop: is a twin still waiting for the host's bill? That
--- one is hidden the moment it appears, not a tick later (it arrives in the
--- middle of its own slide, a quarter of a second behind the twin).
function TillMoney.waiting()
    local now = os.clock()
    for _, t in ipairs(twins) do
        if not t.copy and now - t.at < 1.0 then return true end
    end
    return false
end

--- guestinput.lua: the host's numbers wait a moment after this guest's own click.
function TillMoney.holding() return (os.clock() - lastClick) < HOLD end

--- Guest, every tick, and between ticks while a bill is on its way.
function TillMoney.tickGuest(now)
    if not on() then return end
    if now >= nextHook then
        nextHook = now + 5
        Safety.guard(OP, hookTill)
    end
    if TillMoney.busy() then Safety.guard(OP, sweep, now) end
end

--- Leaving the session: what was hidden is shown again; the rest starts over.
function TillMoney.reset()
    for _, t in ipairs(twins) do
        local copy = t.copy and UE.findObject(t.copy) or nil
        if UE.alive(copy) then hide(copy, false) end
    end
    for path in pairs(orphanCopies) do
        local copy = UE.findObject(path)
        if UE.alive(copy) then hide(copy, false) end
    end
    twins, orphanCopies, lastClick, nextHook = {}, {}, -1e9, 0
end

function TillMoney.statusLines()
    return { ("Till money (guest): %d slide(s) of this game's own, %d matched to the host's, %d taken off again, %d cleared with the host's")
             :format(stats.slides, stats.paired, stats.refused, stats.cleared) }
end

-- Tests and the dev bridge.
TillMoney._finishLeft, TillMoney._finishRight, TillMoney._hookTill = finishLeft, finishRight, hookTill
function TillMoney._stats() return stats end
function TillMoney._twins() return twins end

return TillMoney
