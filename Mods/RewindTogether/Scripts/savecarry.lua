--[[
    Rewind Together - tapes in a guest's hands when the host saves

    WHAT WAS WRONG (3 Dec 2026 audit, F17; bp full-20261203, proven by
    reading). The host's save writes every tape through Cartridge_Base Save
    (@3528): its place, "InHand = Currently in Hand" (@4386) and
    "SimulatedPhysics = Simulated Physics" (@4258). On load the tape's
    construction script sends anything saved InHand to rent storage
    (@237 BooleanOR(Out for Rent, InHand) -> @298 Send to Rent Storage). A
    tape a guest was carrying when the host saved came back "rented out".
    (The host's own hands do the same in the game alone - vanilla, left be.)

    WHERE IT GOES INSTEAD: loose at the guest's feet, which is what the game
    makes of a tape saved InHand=false, SimulatedPhysics=true (PickupActor
    ReceiveBeginPlay @3508 turns physics on, and it falls from where the
    guest held it). "Back on its shelf" is not possible: Pickup tells the
    shelf the tape is gone (@1099) and nothing keeps the slot.

    HOW (host only, Blueprint hooks - never an engine function, PROJECT.md):
      * "Save Game Step - Weather" runs one tick before the cartridge step
        (Core_Gamemode Init Save Game Step R4728 -> R4792). Then, for each
        tape attached to a guest's pawn, the two RAW properties are set:
        Currently in Hand = false, Simulated Physics = true. Property writes
        only - Toggle Simulate Physic would really drop it. Neither property
        replicates (no flags, PickupActor.txt:30, :41): the guests see nothing.
      * Again after every guest window and every host tick while the save
        runs (a tape picked up mid-save gets Currently in Hand from Pickup).
      * "Save Game Step - Console Base" is called when the cartridge loop is
        done (L28975): each tape still in the same guest's hands gets its
        values back. A save that never gets there is undone after UNDO_AFTER.
    NOT YET SEEN IN THE GAME: that these two hooks fire when the ubergraph
    calls them (the mod's other Blueprint hooks do), and the reload count
    (the in-game plan: save with a guest carrying 3 tapes, reload, count).

    Nothing engine is kept across ticks: tapes by path, found again.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")

local SaveCarry = {}

local GM         = "/Game/VideoStore/core/gamemode/Core_Gamemode.Core_Gamemode_C"
local STEP_OPEN  = GM .. ":Save Game Step - Weather"
local STEP_CLOSE = GM .. ":Save Game Step - Console Base"
local CART       = "/Game/VideoStore/asset/prop/vhs/Cartridge_Base.Cartridge_Base_C"
local OP         = "saving the tapes in a guest's hands as loose, not rented out"
local OP_HOOK    = "watching the host's save (Core_Gamemode save steps)"
local IN_HAND    = "Currently in Hand"
local PHYSICS    = "Simulated Physics"
local UNDO_AFTER = 15.0      -- s: a save that never reached its console step
local RETRY      = 10.0

local hooked, nextTry = {}, 0
local open = nil             -- { at, tapes = { [path] = { pawn, hand, phys } } } while a save runs
local stats = { saves = 0, flipped = 0, restored = 0 }

local function isTape(o)
    local cls = UE.staticFind(CART)
    if not (UE.alive(o) and UE.valid(cls)) then return false end
    local ok, yes = pcall(function() return o:IsA(cls) end)
    return ok and yes == true
end

local function parentOf(o)
    local p = nil
    pcall(function() p = o:GetAttachParentActor() end)
    return p
end

--- Each tape in a guest pawn's hands or stack: { tape, pawn }.
local function guestTapes()
    local out = {}
    for _, pc in ipairs(UE.GetAllPlayerControllers() or {}) do
        if UE.alive(pc) and not UE.IsLocalController(pc) then
            local pawn = UE.TryGet(pc, "Pawn")
            if UE.alive(pawn) then
                local function add(a)
                    if isTape(a) and UE.sameObject(parentOf(a), pawn) then out[#out + 1] = { tape = a, pawn = pawn } end
                end
                add(UE.TryGet(pawn, "Object Hold"))
                local stack = UE.TryGet(pawn, "Objects Inventory")
                if stack then
                    pcall(function() stack:ForEach(function(_, e) pcall(add, e:get()) end) end)
                end
            end
        end
    end
    return out
end

--- A remembered tape a guest put down on something (a shelf, another
--- hand) while the save runs: its physics flag back as it was. Shelving
--- never writes it (Shelve_Container: only Toggle Currently in Hand(false),
--- @457), so our "true" would stay and the tape would fall off the shelf on
--- every later load. A tape thrown (attached to nothing) was set by the
--- game's Throw (physics on) - left alone. Returns true when it is settled.
local function settle(path, was)
    local tape = UE.findObject(path)
    if not UE.alive(tape) then return true end
    local parent = parentOf(tape)
    if not UE.valid(parent) then return true end                         -- thrown: the game's
    local pawn = was.pawn and UE.findObject(was.pawn) or nil
    if UE.alive(pawn) and UE.sameObject(parent, pawn) then return false end   -- still the guest's
    if was.phys ~= nil then UE.TrySet(tape, PHYSICS, was.phys) end
    return true
end

--- While a save runs: every guest-held tape saved as not in hand, falling.
local function flip()
    if not open then return end
    for path, was in pairs(open.tapes) do
        if not was.done and settle(path, was) then was.done = true end
    end
    for _, e in ipairs(guestTapes()) do
        local path = UE.pathOf(e.tape)
        if path then
            if open.tapes[path] and open.tapes[path].done then open.tapes[path] = nil end   -- picked up again
            if not open.tapes[path] then
                open.tapes[path] = { pawn = UE.pathOf(e.pawn),
                                     hand = UE.TryGet(e.tape, IN_HAND), phys = UE.TryGet(e.tape, PHYSICS) }
            end
            local changed = false
            if UE.TryGet(e.tape, IN_HAND) ~= false then changed = UE.TrySet(e.tape, IN_HAND, false) or changed end
            if UE.TryGet(e.tape, PHYSICS) ~= true then changed = UE.TrySet(e.tape, PHYSICS, true) or changed end
            if changed then stats.flipped = stats.flipped + 1 end
        end
    end
end

--- The save is written: each tape still in the same guest's hands as it was.
local function restore(why)
    if not open then return end
    local tapes = open.tapes
    open = nil
    local n = 0
    for path, was in pairs(tapes) do
        local tape = UE.findObject(path)
        local pawn = was.pawn and UE.findObject(was.pawn) or nil
        if not was.done and UE.alive(tape) and not (UE.alive(pawn) and UE.sameObject(parentOf(tape), pawn)) then
            settle(path, was)       -- shelved or thrown meanwhile
        elseif not was.done and UE.alive(tape) then
            if was.hand ~= nil then UE.TrySet(tape, IN_HAND, was.hand) end
            if was.phys ~= nil then UE.TrySet(tape, PHYSICS, was.phys) end
            n = n + 1
        end
    end
    stats.restored = stats.restored + n
    if n > 0 then Log.info("save carry: %d guest-held tape(s) saved as loose, back in hand (%s)", n, why) end
end

local function onOpen()
    if not UE.IsServer() or UE.IsStandalone() then return end
    open = { at = os.clock(), tapes = {} }
    stats.saves = stats.saves + 1
    flip()
end

local function hookAll()
    for path, fn in pairs({ [STEP_OPEN] = onOpen, [STEP_CLOSE] = function() restore("save done") end }) do
        if not hooked[path] and UE.valid(StaticFindObject(path)) then
            local ok, err = pcall(RegisterHook, path, function() Safety.guard(OP, fn) end)
            if ok then hooked[path] = true
            else Log.warn("%s: could not hook %s (%s)", OP_HOOK, path, tostring(err)) end
        end
    end
end

--- From HostGuard.wrap, after each guest window: a tape the window picked up.
function SaveCarry.afterWindow()
    if open then Safety.guard(OP, flip) end
end

--- From main.lua's server tick.
function SaveCarry.tick(now)
    if not UE.IsServer() or UE.IsStandalone() then return end
    if now >= nextTry then
        nextTry = now + RETRY
        Safety.guard(OP_HOOK, hookAll)
    end
    if open then
        if os.clock() - open.at > UNDO_AFTER then Safety.guard(OP, restore, "the save never finished")
        else Safety.guard(OP, flip) end
    end
end

function SaveCarry.report()
    local n = 0
    for _ in pairs(hooked) do n = n + 1 end
    return ("save carry: %d of 2 save steps watched, %d save(s), %d guest-held tape(s) saved loose, %d back in hand%s")
        :format(n, stats.saves, stats.flipped, stats.restored, open and ", a save running" or "")
end

function SaveCarry.reset()
    if open then pcall(restore, "reset") end
    open, nextTry = nil, 0
end

SaveCarry._onOpen, SaveCarry._restore, SaveCarry._open = onOpen, restore, function() return open end   -- tests
SaveCarry._paths = { open = STEP_OPEN, close = STEP_CLOSE }
return SaveCarry
