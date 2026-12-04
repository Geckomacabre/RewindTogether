--[[
    Rewind Together - popcorn, slushies and cotton candy for a guest

    MEASURED (live, 16 Oct 2026, two copies). Worked the way the return desk
    is (machines.lua: the host sits the guest down at ITS machine and replays
    the guest's clicks and drags there), the popcorn machine goes half way:
    the guest's drag on the kettle lever poured the host's popcorn (fullness
    0 -> 1.0). The other half cannot work like that. The shovel
    (Popcorn-Shovel_C, spawned by the shovel holder's Pickup) follows the
    LOCAL mouse on every tick - DeprojectMousePositionToWorld or a trace from
    player 0's camera manager, bp/Popcorn-Shovel.txt @1585 - and scoops on
    its own input binding; and a full cup goes to player 0 a tick later
    (PopcornMachine "PopcornCup is full_Event" @4857: DelayUntilNextTick,
    then Give Cup to player), outside any window in which the host answers
    for a guest. On the host the shovel would follow the host's mouse and the
    cup would land in the host's hands. The slushie and cotton-candy machines
    are built the same way (a cup or stick picked up by player 0 at the end:
    SlushMachine "Move Cup To The Player Hand" @309, CottonCandyMachine "Give
    Cotton Stick to player" @4463), and none of the three uses anything of
    the store's: no stock, no saved state but bought and the popcorn level.

    So a guest makes them on its own screen, where its game is the
    single-player game it was built as (the machines bought and powered on
    the guest: worldsync.lua), and the host makes the results real:

      * The popcorn level. The host sends each machine's level; a guest's
        copy follows it, except while that guest works the machine - then the
        guest's copy is the one that changes (the kettle pours, the shovel
        takes), and the guest sends it (action 17) and the host's follows.
      * The product. The guest's game gives its own cup or stick to its own
        pawn - made on the guest, which nobody else can see or sell. Seen in
        the guest's hands, it is put away and the host is told what it was
        (action 18: which, how full, which flavour or colour); the host makes
        one, fills and flavours it the product's own way, and puts it in the
        guest's hands as the guest - a real, replicated product, sold like
        any other.
      * How full, which flavour: none of it replicates (MEASURED: the cup the
        host put in a guest's hands, full there, read 0 on the guest and
        showed empty). The host sends what each player holds, and what stands
        in the machines (by place: there it stands in the same spot on every
        copy); a guest's copies are filled and flavoured to match. Products
        in anybody else's hands (a customer's) are shown full.
      * While a guest works a machine, the host's own products standing in it
        (replicated) are hidden on the guest's screen: they stand exactly
        where the guest's own do.

    The clicks a guest makes at these machines stay on the guest's screen
    (guestinput.lua: LOCAL_PLAY), and the host does not sit the guest down
    (machines.lua).
]]

local Log  = require("log")
local UE   = require("ue")
local Chan = require("rpcchan")

local Conc = {}

local ACTION_FILL  = 17      -- an older guest's absolute level (before 1.9.6)
local ACTION_GIVE  = 18
local ACTION_DELTA = 26      -- the change since its last report: Yaw = 100 + change x 100
local SETTLE       = 1.0     -- s: a guest with no change of its own this long takes the host's level

local POPCORN = "PopcornMachine_C"
local LEVEL   = "Popcorn Fullness Normalize"
local FILL    = "Fill Percentage Alpha"

-- What a guest's game can hand it. `kind` is its number on the wire; fill
-- and flavour are the product's own (its function adds to the fill).
local PRODUCTS = {
    PopcornCup_C = { kind = 1, label = "a cup of popcorn", fill = "Fill Popcorn",
                     class = "/Game/VideoStore/asset/prop/Popcorn/PopcornCup.PopcornCup_C",
                     machine = "PopcornMachine_C" },
    SlushCup_C = { kind = 2, label = "a slushie", fill = "Fill Slush", flavour = "Flavour", setFlavour = "Set Flavour",
                   class = "/Game/VideoStore/asset/prop/Slush/SlushCup.SlushCup_C",
                   machine = "SlushMachine_C",
                   -- Fill Slush caps the cup at 1.02, not 1, and only a cup over
                   -- 1 shows its straw (bp/SlushCup.txt @46, @761-@813): the
                   -- knob held to the end of its pour leaves it there.
                   full = 1.02,
                   -- Sat at with one in hand, the machine fills that one again.
                   reuses = true },
    CottonCandy_Stick_C = { kind = 3, label = "a cotton candy", fill = "Fill CottonCandy", flavour = "Color",
                            setFlavour = "Set Color",
                            class = "/Game/VideoStore/asset/prop/CottonCandy/CottonCandy_Stick.CottonCandy_Stick_C",
                            machine = "CottonCandyMachine_C" },
}
local BY_KIND, MACHINES = {}, {}
for cls, p in pairs(PRODUCTS) do
    p.cls = cls
    BY_KIND[p.kind] = p
    MACHINES[p.machine] = p
end

local SEND_EVERY   = 1.0      -- host: levels, products, hands - to guests
local RESEND       = 4.0      -- host: again, unchanged (a guest who just joined)
local REPORT_EVERY = 0.3      -- guest: its popcorn level while it works the machine
local HANDS_EVERY  = 0.25     -- guest: a product of its own in its hands?
local HELD_EVERY   = 0.5      -- guest: products in hands nobody described, shown full
local GIVE_ONCE    = 2.0      -- host: one product per guest per this long (an action arrives twice)
local NEAR         = 150.0    -- cm: a machine named by its place is the nearest within this
local IN_MACHINE   = 90.0     -- cm: a product "in" a machine
local MATCH        = 40.0     -- cm: the guest's copy of a product in a machine is the nearest within this

-- The wire carries the product in the rotator's yaw (kind x 60 + fill x 50)
-- and its flavour in the pitch: a rotator crosses the network as three
-- angles in 0..360 (FRotator::NetSerialize), so every value stays below that.
local KIND_STEP, FILL_SPAN = 60.0, 50.0

local ROLE_AUTHORITY = 3      -- an actor made on this machine (not one the host sent)
-- A guest's action 18 for the product ALREADY in its hands (one of the host's
-- it took back into the machine, which reuses the cup in hand: SlushMachine
-- @5789-@5938): its flavour + REFILL in the pitch, and the host dresses the one
-- the guest holds instead of making another.
local REFILL = 180
local HELD_NEAR = 400.0       -- cm: a product in a staff member's or customer's hands, a second later

--- The most a product's own fill function lets it hold (1 but the slushie's).
local function fullOf(p) return p.full or 1.0 end
local function clampFill(p, v) return math.max(0.0, math.min(fullOf(p), tonumber(v) or 0.0)) end

local stats = { levelsSent = 0, levelsTaken = 0, given = 0, standIns = 0, hidden = 0, shown = 0 }

--------------------------------------------------------------------------
-- Shared
--------------------------------------------------------------------------

local function placeOf(actor)
    local v = nil
    pcall(function() v = UE.vec(actor:K2_GetActorLocation()) end)
    return v
end

local function distance(a, b)
    if not (a and b) then return math.huge end
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function nameOf(actor)
    if not UE.valid(actor) then return nil end     -- a null object's name is a crash, not an error (carrysync.lua)
    local n = nil
    pcall(function() n = actor:GetFName():ToString() end)
    return n
end

local function attached(actor)
    local parent = nil
    pcall(function() parent = actor:GetAttachParentActor() end)
    return UE.valid(parent)
end

local function roleOf(actor) return tonumber(UE.TryGet(actor, "Role")) end

--- A product in a staff member's or customer's hands: attached, but not to a
--- player and not to a machine (the slushie machine has two cups of its own
--- as child actors, attached to it).
local function inOthersHands(item)
    local parent = nil
    pcall(function() parent = item:GetAttachParentActor() end)
    if not UE.valid(parent) then return false end
    local cls = UE.ClassNameOf(parent) or ""
    return cls ~= "Player_Character_C" and not MACHINES[cls] and UE.TryGet(item, "Stocked in Machine") ~= true
end

local function machineNear(cls, loc)
    local best, bestD = nil, NEAR
    for _, m in ipairs(UE.findAll(cls) or {}) do
        if UE.alive(m) then
            local d = distance(placeOf(m), loc)
            if d < bestD then best, bestD = m, d end
        end
    end
    return best
end

local function levelOf(m) return tonumber(UE.TryGet(m, LEVEL)) end

--- Bring a popcorn machine's level to `want` the machine's own way (its pile
--- grows or shrinks, its outline follows: Update Popcorn Fillness, by the change).
local function setLevel(m, want)
    local cur = levelOf(m)
    if not cur or math.abs(want - cur) < 0.004 then return false end
    return (UE.TryCall(m, "Update Popcorn Fillness", want - cur))
end

--- A product as {kind, fill, flavour}, or nil.
local function describe(item)
    local p = PRODUCTS[UE.ClassNameOf(item) or ""]
    if not p then return nil end
    return { p = p, fill = tonumber(UE.TryGet(item, FILL)) or 0.0,
             flavour = p.flavour and tonumber(UE.TryGet(item, p.flavour)) or 0 }
end

--- Show a product as full and of the flavour given, the product's own way.
local function dress(item, p, fill, flavour)
    local changed = false
    if p.setFlavour and flavour and tonumber(UE.TryGet(item, p.flavour)) ~= flavour then
        -- The property as well: a cotton candy's Set Color only paints it
        -- (the machine writes Color itself, CottonCandyMachine @5896), and a
        -- customer who wants blue checks Color.
        UE.TrySet(item, p.flavour, flavour)
        pcall(function() item[p.setFlavour](item, flavour) end)
        changed = true
    end
    local cur = tonumber(UE.TryGet(item, FILL)) or 0.0
    if math.abs(cur - fill) >= 0.01 then
        UE.TrySet(item, FILL, 0.0)
        pcall(function() item[p.fill](item, fill) end)
        changed = true
    end
    return changed
end

--- What hangs on a pawn's hand socket (replication puts it there), or nil.
local function heldBy(pawn)
    local socket = UE.TryGet(pawn, "AttachObject Socket")
    if not UE.valid(socket) then return nil end
    local n = 0
    pcall(function() n = socket:GetNumChildrenComponents() end)
    for i = 0, (tonumber(n) or 0) - 1 do
        local owner = nil
        pcall(function() owner = socket:GetChildComponent(i):GetOwner() end)
        if UE.alive(owner) and not UE.sameObject(owner, pawn) then return owner end
    end
    return nil
end

local function playerIdOf(pawn)
    local ps = UE.TryGet(pawn, "PlayerState")
    return UE.valid(ps) and tonumber(UE.TryGet(ps, "PlayerId")) or nil
end

--------------------------------------------------------------------------
-- Host
--------------------------------------------------------------------------

local hostNext, lastSig, lastAt = 0, nil, 0
local givenAt = {}            -- guest controller name -> when it was last given something

function Conc.tickHost(now)
    if not UE.IsServer() or now < hostNext then return end
    hostNext = now + SEND_EVERY
    if not Chan.isReady() then return end
    local fields, sig = {}, {}
    local n = 0
    for _, m in ipairs(UE.findAll(POPCORN) or {}) do
        local name, v = UE.alive(m) and nameOf(m) or nil, levelOf(m)
        if name and v then
            n = n + 1
            fields["m" .. n], fields["v" .. n] = name, ("%.3f"):format(v)
            sig[#sig + 1] = name .. "=" .. fields["v" .. n]
        end
    end
    fields.n = tostring(n)
    -- Products standing loose (in a machine) and in players' hands.
    local k, h = 0, 0
    for cls, p in pairs(PRODUCTS) do
        for _, item in ipairs(UE.findAll(cls) or {}) do
            if UE.alive(item) and not attached(item) then
                local at, d = placeOf(item), describe(item)
                if at and d then
                    k = k + 1
                    fields["c" .. k] = ("%d;%.0f,%.0f,%.0f;%.3f;%d"):format(p.kind, at.X, at.Y, at.Z, d.fill, d.flavour)
                    sig[#sig + 1] = fields["c" .. k]
                end
            end
        end
    end
    -- In anybody else's hands - a staff member's, a customer's. A staff member
    -- serving a slushie spawns one filled and flavoured as the customer asked
    -- (BTTask_Staff_GoToCheckout @16521-@16871), none of which replicates: its
    -- place, a second later, is enough to find it among the few there are.
    local a = 0
    for cls, p in pairs(PRODUCTS) do
        for _, item in ipairs(UE.findAll(cls) or {}) do
            if UE.alive(item) and inOthersHands(item) then
                local at, d = placeOf(item), describe(item)
                if at and d then
                    a = a + 1
                    fields["a" .. a] = ("%d;%.0f,%.0f,%.0f;%.3f;%d"):format(p.kind, at.X, at.Y, at.Z, d.fill, d.flavour)
                    -- Not its place: a staff member walking is not news.
                    sig[#sig + 1] = ("a%d;%.3f;%d"):format(p.kind, d.fill, d.flavour)
                end
            end
        end
    end
    for _, pawn in ipairs(UE.findAll("Player_Character_C") or {}) do
        local item = UE.alive(pawn) and UE.TryGet(pawn, "Object Hold") or nil
        local d = UE.alive(item) and describe(item) or nil
        local id = d and playerIdOf(pawn) or nil
        if id then
            h = h + 1
            fields["h" .. h] = ("%d;%d;%.3f;%d"):format(id, d.p.kind, d.fill, d.flavour)
            sig[#sig + 1] = fields["h" .. h]
        end
    end
    fields.k, fields.h, fields.a = tostring(k), tostring(h), tostring(a)
    if n + k + h + a == 0 then return end
    local s = table.concat(sig, ";")
    if s ~= lastSig or (now - lastAt) > RESEND then
        if Chan.broadcast("conc", fields) > 0 then
            lastSig, lastAt = s, now
            stats.levelsSent = stats.levelsSent + 1
        end
    end
end

local function spawnAt(path, loc)
    local gs, w = UE.GetGameplayStatics(), UE.GetWorld()
    local cls = UE.staticFind(path)
    if not UE.valid(cls) and LoadAsset then pcall(function() cls = LoadAsset(path) end) end
    if not (UE.valid(gs) and UE.valid(w) and UE.valid(cls)) then return nil end
    local xform = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                    Translation = { X = loc.X, Y = loc.Y, Z = loc.Z },
                    Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
    local a = nil
    -- AlwaysSpawn (1): it goes straight into a hand.
    pcall(function() a = gs:BeginDeferredActorSpawnFromClass(w, cls, xform, 1, nil, 0) end)
    if not UE.valid(a) then return nil end
    pcall(function() gs:FinishSpawningActor(a, xform, 0) end)
    return UE.valid(a) and a or nil
end

--- A guest's game handed it a product: make a real one, in its hands.
local function give(pc, pawn, p, fill, flavour, refill)
    local key = pc:GetFullName()
    local now = os.clock()
    if givenAt[key] and (now - givenAt[key]) < GIVE_ONCE then return end
    givenAt[key] = now
    if refill then
        -- The host's product the guest took back into its machine: the same
        -- one, filled and flavoured as the guest's machine left it.
        local held = UE.TryGet(pawn, "Object Hold")
        if UE.alive(held) and UE.ClassNameOf(held) == p.cls then
            dress(held, p, fill, flavour)
            stats.refilled = (stats.refilled or 0) + 1
            hostNext = 0             -- everyone hears it on the next tick
            Log.info("concessions: %s topped up %s in their hands", UE.PlayerNameOf(pc) or "a guest", p.label)
            return
        end
        -- Not in its hands any more: a new one, as a guest's first.
    end
    local at = placeOf(pawn)
    if not at then return end
    local item = spawnAt(p.class, { X = at.X, Y = at.Y, Z = at.Z + 40.0 })
    if not item then
        Log.warn("concessions: could not make %s for %s", p.label, UE.PlayerNameOf(pc) or "a guest")
        return
    end
    -- What the machine does to a finished product before it hands it over
    -- (Give Cup to player @5404, Give Cotton Stick to player @4397), on one
    -- no machine is listening to: out of the machine, filled, flavoured,
    -- free to be picked up.
    UE.TrySet(item, "Stocked in Machine", false)
    dress(item, p, fill, flavour)
    UE.TrySet(item, "can be Interact with", true)
    pcall(function() item["Set can be pick up"](item, true, {}) end)
    pcall(function() item:SetActorEnableCollision(true) end)
    local held = require("guestinput").asGuest(pc, function() item:Pickup(pawn) end)
    stats.given = stats.given + 1
    Log.info("concessions: %s made %s - it is in their hands%s", UE.PlayerNameOf(pc) or "a guest", p.label,
             held and "" or " (the pick-up did not run)")
end

--- Host: guest actions 17 and 18 (guestinput.lua routes them here).
function Conc.onGuest(pc, pawn, what, loc, rot)
    if not UE.IsServer() then return end
    local r = UE.rot(rot)
    if not r then return end
    local yaw = r.Yaw % 360.0
    if what == "concDelta" then
        -- F19 (3 Dec 2026 audit): the host owns the level. A guest's report is
        -- what ITS pours and scoops changed since its last one, added to the
        -- host's level as it is now - the host's own scoops, and another
        -- guest's, are kept, not overwritten by the last report. Each action
        -- is acted on once (rpcchan.lua numbers them), so a change is never
        -- added twice.
        local m = machineNear(POPCORN, UE.vec(loc))
        local cur = m and levelOf(m) or nil
        if cur then
            local want = math.max(0.0, math.min(1.0, cur + (yaw / 100.0 - 1.0)))
            if setLevel(m, want) then stats.levelsTaken = stats.levelsTaken + 1 end
            hostNext = 0             -- everyone hears the new level on the next tick
        end
    elseif what == "concFill" then
        -- An older guest (before 1.9.6) sends its absolute level: last
        -- writer wins, as it always did with that version.
        local m = machineNear(POPCORN, UE.vec(loc))
        if m and setLevel(m, math.max(0.0, math.min(1.0, yaw / 100.0))) then
            stats.levelsTaken = stats.levelsTaken + 1
        end
    elseif what == "concGive" then
        local kind = math.floor((yaw + 0.5) / KIND_STEP)
        local p = BY_KIND[kind]
        if not p then return end
        local fill = clampFill(p, (yaw - kind * KIND_STEP) / FILL_SPAN)
        local pitch = math.floor((r.Pitch % 360.0) + 0.5)
        local refill = pitch >= REFILL
        give(pc, pawn, p, fill, refill and pitch - REFILL or pitch, refill)
    end
end

--------------------------------------------------------------------------
-- Guest
--------------------------------------------------------------------------

local reportNext, handsNext, heldNext = 0, 0, 0
local working = nil           -- { at, obj, popcorn, sent, changedAt } the machine this guest works, while it does
                              -- (sent: the level last reconciled with the host - reported, or taken from it)
local guestNow = 0            -- the guest's clock, as tickGuest last saw it
local hidden = {}             -- full names of the host's products hidden here
local described = {}          -- player id -> { kind, fill, flavour } the host says they hold
local othersHeld = {}         -- full names of products in a staff member's / customer's hands the host described
local hostHeld = nil          -- { key, kind, at } the host's product last seen in this guest's hands
local refilling = nil         -- { key, kind, untilAt } a top-up sent, until the host's word agrees

--- The concession machine this guest's own game sits at, or nil.
local function myMachine()
    local m = require("guestinput").machine()
    if m and m.at and MACHINES[m.name] then return m end
    return nil
end

local function onConc(fields)
    if not UE.IsClient() then return end
    local mine = myMachine()
    for i = 1, tonumber(fields.n) or 0 do
        local name, v = fields["m" .. i], tonumber(fields["v" .. i] or "")
        if name and v then
            for _, m in ipairs(UE.findAll(POPCORN) or {}) do
                if UE.alive(m) and nameOf(m) == name then
                    if not (mine and distance(mine.at, placeOf(m)) < 1.0) then
                        setLevel(m, v)
                    elseif working and working.popcorn and working.sent then
                        -- The one this guest is working: the host's level is
                        -- the truth (F19). Taken once the guest has made no
                        -- change of its own for SETTLE and has nothing unsent -
                        -- mid-pour the guest's screen stays as it is, and the
                        -- next quiet moment heals a lost change, the host's
                        -- clamp, or another player's scoop.
                        local here = levelOf(m)
                        if here and math.abs(here - working.sent) <= 0.004
                                and (guestNow - (working.changedAt or 0)) >= SETTLE then
                            setLevel(m, v)
                            working.sent = levelOf(m) or v
                        end
                    end
                end
            end
        end
    end
    -- The host's products standing in machines, as they are there.
    for i = 1, tonumber(fields.k) or 0 do
        local kind, x, y, z, fill, flavour =
            (fields["c" .. i] or ""):match("^(%d+);([%d%.%-]+),([%d%.%-]+),([%d%.%-]+);([%d%.]+);(%d+)$")
        local p = kind and BY_KIND[tonumber(kind)]
        if p then
            local at, best, bestD = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }, nil, MATCH
            for _, item in ipairs(UE.findAll(p.cls) or {}) do
                if UE.alive(item) and roleOf(item) ~= ROLE_AUTHORITY and not attached(item) then
                    local d = distance(placeOf(item), at)
                    if d < bestD then best, bestD = item, d end
                end
            end
            if best and dress(best, p, tonumber(fill), tonumber(flavour)) then stats.shown = stats.shown + 1 end
        end
    end
    -- What staff members and customers hold: the nearest of the kind in
    -- somebody's (not a player's) hands.
    othersHeld = {}
    for i = 1, tonumber(fields.a) or 0 do
        local kind, x, y, z, fill, flavour =
            (fields["a" .. i] or ""):match("^(%d+);([%d%.%-]+),([%d%.%-]+),([%d%.%-]+);([%d%.]+);(%d+)$")
        local p = kind and BY_KIND[tonumber(kind)]
        if p then
            local at, best, bestD = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }, nil, HELD_NEAR
            for _, item in ipairs(UE.findAll(p.cls) or {}) do
                if UE.alive(item) and roleOf(item) ~= ROLE_AUTHORITY and inOthersHands(item) then
                    local d = distance(placeOf(item), at)
                    if d < bestD then best, bestD = item, d end
                end
            end
            if best then
                local key = nil
                pcall(function() key = best:GetFullName() end)
                if key then othersHeld[key] = true end
                if dress(best, p, tonumber(fill), tonumber(flavour)) then stats.shown = stats.shown + 1 end
            end
        end
    end
    -- What each player holds.
    described = {}
    for i = 1, tonumber(fields.h) or 0 do
        local id, kind, fill, flavour = (fields["h" .. i] or ""):match("^(%-?%d+);(%d+);([%d%.]+);(%d+)$")
        if id then
            described[tonumber(id)] = { kind = tonumber(kind), fill = tonumber(fill), flavour = tonumber(flavour) }
        end
    end
end

--- The host's products in somebody's hands: as the host says, or full.
local function showHeld()
    for _, pawn in ipairs(UE.findAll("Player_Character_C") or {}) do
        local item = UE.alive(pawn) and heldBy(pawn) or nil
        local p = item and roleOf(item) ~= ROLE_AUTHORITY and PRODUCTS[UE.ClassNameOf(item) or ""] or nil
        local key = nil
        if p and (refilling or (hostHeld and hostHeld.away)) then pcall(function() key = item:GetFullName() end) end
        local d = p and described[playerIdOf(pawn) or -1] or nil
        if p and hostHeld and hostHeld.away and key == hostHeld.key then
            -- Back from this guest's machine, not yet told to the host
            -- (checkHands): the host's word is older than what it shows.
        elseif p and refilling and key == refilling.key and guestNow < refilling.untilAt
                and not (d and d.kind == p.kind and math.abs(d.fill - (tonumber(UE.TryGet(item, FILL)) or 0)) < 0.01
                         and (p.flavour == nil or d.flavour == tonumber(UE.TryGet(item, p.flavour)))) then
            -- This guest's own top-up, on its way to the host: left as it is.
        elseif p then
            if d and d.kind == p.kind then
                if dress(item, p, d.fill, d.flavour) then stats.shown = stats.shown + 1 end
            elseif dress(item, p, fullOf(p), nil) then
                stats.shown = stats.shown + 1
            end
        end
    end
    -- In anybody else's hands (a customer's) the host did not describe: full -
    -- they only leave a machine so.
    for cls, p in pairs(PRODUCTS) do
        for _, item in ipairs(UE.findAll(cls) or {}) do
            local key = nil
            pcall(function() key = item:GetFullName() end)
            if UE.alive(item) and roleOf(item) ~= ROLE_AUTHORITY and inOthersHands(item) and not othersHeld[key or ""]
                    and (tonumber(UE.TryGet(item, FILL)) or 0) < 0.99 then
                if dress(item, p, fullOf(p), nil) then
                    stats.shown = stats.shown + 1
                end
            end
        end
    end
end

--- The change since the level last agreed with the host goes to the host
--- (F19): not the level itself, so the host's own scoops are kept.
local function report(at, v)
    local d = v - (working.sent or v)
    if Chan.sendAction(ACTION_DELTA, at, { Pitch = 0.0, Yaw = 100.0 + d * 100.0, Roll = 0.0 }) > 0 then
        working.sent = v
        working.changedAt = guestNow
    end
end

--- The host's products standing in this machine: hidden here while the
--- guest works it (its own stand in the same spots), shown again after.
local function hideHostProducts(at, hide)
    for cls in pairs(PRODUCTS) do
        for _, item in ipairs(UE.findAll(cls) or {}) do
            if UE.alive(item) and roleOf(item) ~= ROLE_AUTHORITY then
                local key = nil
                pcall(function() key = item:GetFullName() end)
                -- Not the host's cup this guest brought in to fill again.
                if key and hide and not attached(item) and distance(placeOf(item), at) < IN_MACHINE
                        and not hidden[key] and not (hostHeld and hostHeld.key == key) then
                    pcall(function() item:SetActorHiddenInGame(true) end)
                    hidden[key] = true
                    stats.hidden = stats.hidden + 1
                elseif key and not hide and hidden[key] then
                    pcall(function() item:SetActorHiddenInGame(false) end)
                    hidden[key] = nil
                end
            end
        end
    end
    if not hide then hidden = {} end
end

--- A product the guest's own game put in its hands: put away, made for real
--- on the host.
local function checkHands()
    local pawn = UE.GetPawn()
    if not UE.alive(pawn) then return end
    local hold = UE.TryGet(pawn, "Object Hold")
    if not UE.alive(hold) then return end
    local d = describe(hold)
    if not d then return end
    if roleOf(hold) ~= ROLE_AUTHORITY then
        -- The host's, the real one. Back from this guest's machine changed
        -- (the slushie machine reuses the cup in hand, SlushMachine
        -- @5789-@5938): the host is told, and dresses its own the same way.
        if myMachine() then return end    -- still at it: the cup may not be done
        local key = nil
        pcall(function() key = hold:GetFullName() end)
        if not (key and hostHeld and hostHeld.key == key and hostHeld.away) then
            hostHeld = key and { key = key, kind = d.p.kind } or nil
            return
        end
        hostHeld.away = nil              -- back in this guest's hands
        local mine = described[playerIdOf(pawn) or -1]
        if mine and mine.kind == d.p.kind and math.abs(mine.fill - d.fill) < 0.01
                and (d.p.flavour == nil or mine.flavour == d.flavour) then
            return                       -- unchanged by the machine
        end
        local at = placeOf(pawn)
        if not at then return end
        local yaw = d.p.kind * KIND_STEP + clampFill(d.p, d.fill) * FILL_SPAN
        local sent = Chan.sendAction(ACTION_GIVE, at, { Pitch = REFILL + (d.flavour or 0), Yaw = yaw, Roll = 0.0 })
        refilling = { key = key, kind = d.p.kind, untilAt = guestNow + 3.0 }
        stats.refills = (stats.refills or 0) + 1
        Log.info("concessions: %s topped up - %s", d.p.label,
                 sent > 0 and "the host's is being filled the same" or "COULD NOT REACH THE HOST")
        return
    end
    local at = placeOf(pawn)
    if not at then return end
    local yaw = d.p.kind * KIND_STEP + clampFill(d.p, d.fill) * FILL_SPAN
    local sent = Chan.sendAction(ACTION_GIVE, at, { Pitch = d.flavour or 0, Yaw = yaw, Roll = 0.0 })
    pcall(function() pawn["Set Object Hold"](pawn, nil) end)
    pcall(function() hold:K2_DestroyActor() end)
    stats.standIns = stats.standIns + 1
    Log.info("concessions: %s made - %s", d.p.label,
             sent > 0 and "the host is putting the real one in your hands" or "COULD NOT REACH THE HOST")
end

function Conc.tickGuest(now)
    if not UE.IsClient() then return end
    guestNow = now
    if now >= handsNext then
        handsNext = now + HANDS_EVERY
        checkHands()
    end
    if now >= heldNext then
        heldNext = now + HELD_EVERY
        showHeld()
    end
    local mine = myMachine()
    if mine then
        if not (working and distance(working.at, mine.at) < 1.0) then
            -- What the guest's copy shows on sitting down is the host's level
            -- (onConc kept it): the changes are counted from there.
            working = { at = mine.at, obj = mine.obj, popcorn = mine.name == POPCORN,
                        sent = UE.alive(mine.obj) and levelOf(mine.obj) or nil, changedAt = now }
            hideHostProducts(mine.at, true)
            -- Sat down with the host's product of this machine in hand: the
            -- machine takes it back in (checkHands sends what it becomes).
            local p = MACHINES[mine.name]
            if hostHeld and p and p.reuses and hostHeld.kind == p.kind then hostHeld.away = true end
        end
        if working.popcorn and now >= reportNext then
            reportNext = now + REPORT_EVERY
            local v = UE.alive(mine.obj) and levelOf(mine.obj) or nil
            if v and working.sent == nil then working.sent = v          -- the level only now readable
            elseif v and math.abs(v - working.sent) > 0.004 then report(mine.at, v) end
        end
    elseif working then
        -- Up from the machine: the level as it was left, then the host's products back.
        if working.popcorn then
            local v = UE.alive(working.obj) and levelOf(working.obj) or nil
            if v and working.sent and math.abs(v - working.sent) > 0.004 then report(working.at, v) end
        end
        hideHostProducts(working.at, false)
        working = nil
    end
end

--------------------------------------------------------------------------

function Conc.report()
    return { ("Concessions: host sent %d update(s), took %d level(s) from guests, made %d product(s); "
              .. "guest put away %d stand-in(s), hid %d of the host's, showed %d as on the host")
              :format(stats.levelsSent, stats.levelsTaken, stats.given, stats.standIns, stats.hidden, stats.shown) }
end

function Conc.reset()
    hostNext, lastSig, lastAt, givenAt = 0, nil, 0, {}
    reportNext, handsNext, heldNext, working, hidden, described = 0, 0, 0, nil, {}, {}
    othersHeld, hostHeld, refilling = {}, nil, nil
    guestNow = 0
end

function Conc.init()
    Chan.on("conc", function(f) Log.guard("concessions", onConc, f) end)
end

-- For the tests.
Conc._stats = function() return stats end
Conc._products = PRODUCTS
Conc._onConc = onConc

return Conc
