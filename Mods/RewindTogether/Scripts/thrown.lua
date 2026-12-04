--[[
    Rewind Together - things that fall land on guests' screens too

    MEASURED (15 Oct 2026, host and two guests through a lag proxy): a tape
    put down on the host lay on the host's floor, and on a guest's screen it
    hung in mid-air where it had left the hand.

    The game's own physics does that to anything thrown. PickupActor.txt,
    Toggle Simulate Physic: it is the Mesh component that simulates, not the
    actor's root (DefaultSceneRoot), and a simulating child leaves its parent
    (read off the dropped tape: simulating, attach parent none, root where the
    hand was). The actor replicates its movement, but its movement is the
    root's - which never moved. Physics only ever runs on the host, so on
    every guest a thrown tape stayed where it was let go until somebody picked
    it up. (Turning physics off puts the root on the mesh again, @255-@444;
    that is what picking it up does.)

    So the host notes what has physics on - a hook on Toggle Simulate Physic,
    rather than reading every tape in the store - and keeps each one's root on
    its mesh. The root moves, the mesh it no longer holds does not, and the
    guests' copies (whose meshes do sit on their roots) land where it landed.
]]

local Log    = require("log")
local Budget = require("budget")
local UE     = require("ue")
local Safety = require("safety")
local Chan   = require("rpcchan")

local Thrown = {}

local TOGGLE = {
    "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C:Toggle Simulate Physic",
    "/Game/VideoStore/asset/prop/movingbox/MovingBox.MovingBox_C:Toggle Simulate Physic",
}
local OP = "showing guests where thrown things land (host)"
local EVERY = 0.2            -- seconds between moves while something falls
-- Something that has come to rest keeps its physics on until it is picked up
-- again - for good, for a tape left on the floor. MEASURED: six of those, each
-- looked up five times a second, were 27 of the host's 50 path lookups a
-- second (each leaks a little in UE4SS, ue.lua). At rest: every few seconds.
local REST_EVERY = 5.0
local QUIET = 3              -- checks without a move before it counts as at rest
local NEAR = 2.0             -- cm: closer than this, the root is left alone
local MAX_FALLING = 128

local cfg = nil
local hooks = {}             -- function path -> the address it was hooked at
local nextHook, nextFollow = 0, 0
local falling = {}           -- actor path -> { at = next check, quiet = checks without a move }
local count = 0
local stats = { followed = 0, looseSent = 0, looseOn = 0, looseOff = 0, loosePasses = 0 }
local looseDirty = false     -- host: the set of loose things changed since it was last sent

local function noteToggle(ctx, onP)
    if not UE.IsServer() then return end
    local actor = ctx
    pcall(function() actor = ctx:get() end)
    local on = onP
    pcall(function() on = onP:get() end)
    local path = UE.pathOf(actor)
    if not path then return end
    if on == true then
        if not falling[path] and count < MAX_FALLING then
            falling[path], count = { at = 0, quiet = 0 }, count + 1
            looseDirty = true
        elseif falling[path] then
            falling[path].at, falling[path].quiet = 0, 0
        end
    elseif falling[path] then
        falling[path], count = nil, count - 1
        looseDirty = true
    end
end

--- Hook both, and again when the class has been loaded anew (a new world):
--- a hook belongs to the function object it was put on.
local function hookAll(now)
    if now < nextHook then return end
    nextHook = now + 5
    for _, path in ipairs(TOGGLE) do
        local f = StaticFindObject(path)
        if UE.valid(f) then
            local addr = nil
            pcall(function() addr = f:GetAddress() end)
            if addr and hooks[path] ~= addr then
                local ok = pcall(function()
                    RegisterHook(path, function(ctx, onP)
                        Log.guard("thrown things hook", noteToggle, ctx, onP)
                    end)
                end)
                if ok then
                    hooks[path] = addr
                    Log.debug("thrown things: watching %s", path:match("([^/]+)$"))
                end
            end
        end
    end
end

--- Only a mesh that is simulating and has left its actor: moving the root of
--- one still attached would carry it along, and it would never catch up.
local function loose(mesh)
    local ok, sim = pcall(function() return mesh:IsSimulatingPhysics(FName("None")) end)
    if not (ok and sim == true) then return false end
    local parent = nil
    pcall(function() parent = mesh:GetAttachParent() end)
    return not UE.valid(parent)
end

--[[
    BOUGHT FURNITURE A GUEST NEVER SAW. REPORTED (live, 4 Dec 2026, 1.9.6):
    "when we buy store furnishings he can't see them unless I interact with
    them, so movie boxes etc". Read off the dump: the catalogue's order
    (UI_Catalogue_Widget "Market - Click on Button Product Event" @40-@311)
    turns the piece into a MovingBox at the delivery spot and calls
    SetSimulatePhysics(true) and AddImpulse on the box's "MovingBox Mesh"
    itself - not the box's Toggle Simulate Physic, so the hook above never
    heard of it. The mesh left the box's root and flew off; the root, the
    only thing that replicates, stayed at the spawn point, so every guest's
    copy stood there, out of sight, until the host's pick-up put the root
    back on the mesh. And a MovingBox's mesh is "MovingBox Mesh", not "Mesh":
    follow() dropped every thrown box at its first look (found reading the
    code), so a box thrown by anybody did not land on guests either.

    So the boxes are looked at here once a second (a store has a few dozen
    at most): one whose mesh is loose is followed like a thrown tape, and is
    made to replicate at once if the sweep has not reached it yet.
]]
local BOX_CLASS = "MovingBox_C"
local BOXES_EVERY = 1.0
local nextBoxes = 0

--- The physics mesh: a PickupActor's "Mesh", a MovingBox's "MovingBox Mesh".
local function meshOf(a)
    local m = UE.TryGet(a, "Mesh")
    if UE.valid(m) then return m end
    return UE.TryGet(a, "MovingBox Mesh")
end

local boxCursor = 0               -- where the last look stopped (budget.lua)
local BOXES_US = 1000

local function watchBoxes(now)
    -- Between a round's frames, the next share of it; a new round each second.
    if boxCursor == 0 then
        if now < nextBoxes then return end
        nextBoxes = now + BOXES_EVERY
    end
    local list = UE.findAll(BOX_CLASS) or {}
    local over = Budget.over(BOXES_US)
    local i = boxCursor + 1
    local first = i
    boxCursor = 0
    while i <= #list do
        local a = list[i]
        if i > first and over() then boxCursor = i - 1 break end
        i = i + 1
        if UE.alive(a) and UE.TryGet(a, "bHidden") ~= true then
            local mesh = UE.TryGet(a, "MovingBox Mesh")
            if UE.valid(mesh) and loose(mesh) then
                local path = UE.pathOf(a)
                if path and not falling[path] and count < MAX_FALLING then
                    pcall(function() require("replication").patchActor(a) end)
                    falling[path], count = { at = 0, quiet = 0 }, count + 1
                    looseDirty = true
                    stats.boxes = (stats.boxes or 0) + 1
                end
            end
        end
    end
end

local function follow(now)
    for path, f in pairs(falling) do
      if now >= f.at then
        local a = UE.findObject(path)
        local mesh = UE.alive(a) and meshOf(a) or nil
        local root = UE.alive(a) and UE.TryGet(a, "RootComponent") or nil
        -- MEASURED: the game also drops the rented-out tapes - hidden, at the
        -- world's origin (83 of them) - with physics on. A hidden actor never
        -- reaches a guest; following those only filled the list.
        if not (UE.valid(mesh) and UE.valid(root)) or UE.sameObject(mesh, root)
                or UE.TryGet(a, "bHidden") == true or not loose(mesh) then
            -- Gone, hidden, the mesh IS the root (it replicates by itself), or
            -- held again.
            falling[path], count = nil, count - 1
            looseDirty = true
        else
            local m = UE.vec(mesh:K2_GetComponentLocation())
            local r = UE.vec(a:K2_GetActorLocation())
            local moved = false
            if m and r then
                local dx, dy, dz = m.X - r.X, m.Y - r.Y, m.Z - r.Z
                if dx * dx + dy * dy + dz * dz > NEAR * NEAR then
                    local rot = UE.rotArg(UE.rot(mesh:K2_GetComponentRotation()))
                    UE.withHit(function(hit) a:K2_SetActorLocationAndRotation(m, rot, false, hit, true) end)
                    stats.followed = stats.followed + 1
                    moved = true
                end
            end
            f.quiet = moved and 0 or (f.quiet + 1)
            -- Come to rest: where it lies now is where guests must find it.
            if f.quiet == QUIET then looseDirty = true end
            f.at = now + ((f.quiet >= QUIET) and REST_EVERY or EVERY)
        end
      end
    end
end


--[[
    A GUEST CAN PICK UP WHAT LIES LOOSE, TOO. REPORTED (2 Dec 2026, the user
    playing a guest through 150 ms and 10% loss: "so broken"). MEASURED the
    same minute with a per-frame recorder on both copies: a burst of left
    clicks on tapes lying on the floor stacked them cleanly on the host, while
    on the guest the first click did nothing, the next took a tape into the
    hand that the host had in the stack, the hand flickered empty, and a click
    with the host's tape in hand THREW it (back 0.2 s later) - every click.

    The cause: the guest's own game answers each click from its own copy of
    the world, and on it a tape lying loose cannot be clicked. The game makes
    a thrown thing solid itself (PickupActor "Toggle Simulate Physic"(true):
    SetActorEnableCollision(true), @14) - on the host, where the throw runs.
    The guest's copy never runs it: measured, loose tapes lying low, host 11
    solid and the guest 1 (its own throw). So the guest's trace went through
    the tape: nothing to pick up, and with something in hand a click on
    nothing throws it (PickupActor Throw, the game's own answer).

    So the host says where its loose things lie - the ones this file already
    follows (physics on: exactly the solid ones) and, once a session, the ones
    a save brought back loose - and each guest makes its copy at that place
    solid, and the one it made solid and the host no longer lists not solid
    again. Only collision: physics stays the host's. Never a copy this game
    threw itself (its own Toggle made that one solid, and its own pick-up
    makes it not).
]]
local LOOSE_MSG      = "lse"
local LOOSE_PER_MSG  = 24
local LOOSE_GAP      = 0.5    -- s: changes sent at most this often
local LOOSE_EVERY    = 10.0   -- s: the list again while guests are in (a lost or late one)
local LOOSE_SCAN     = 60.0   -- s: the host looks for loose things it was not told of (a save's)
local LOOSE_CM       = 8.0    -- cm: a guest's copy this near the host's place is that thing
local lz = { sentAt = 0, every = 0, scanAt = 0, lastN = 0, seq = 0,
                parts = {}, enabled = {}, sig = nil, appliedAt = -1e9 }

--- Host: things lying loose that nothing follows yet (a save restores them
--- with physics on before the hook is there). Solid, not hidden, the mesh
--- off its actor: what Toggle Simulate Physic(true) leaves.
local function scanLoose()
    for _, a in ipairs(UE.findAll("PickupActor_C") or {}) do
        if count >= MAX_FALLING then break end
        local ok, on = pcall(function() return a:GetActorEnableCollision() end)
        if ok and on == true and UE.TryGet(a, "bHidden") ~= true then
            local mesh = UE.TryGet(a, "Mesh")
            local path = UE.pathOf(a)
            if path and not falling[path] and UE.valid(mesh) and loose(mesh) then
                falling[path], count = { at = 0, quiet = 0 }, count + 1
                looseDirty = true
            end
        end
    end
end

--- Host: "x,y,z" of everything loose now, where guests have it (the root,
--- which follow() keeps on the mesh).
local function looseLines()
    local out = {}
    for path in pairs(falling) do
        local a = UE.findObject(path)
        if UE.alive(a) and UE.TryGet(a, "bHidden") ~= true then
            local at = nil
            pcall(function() at = UE.vec(a:K2_GetActorLocation()) end)
            if at and not (at.X == 0 and at.Y == 0 and at.Z == 0) then
                out[#out + 1] = ("%.1f,%.1f,%.1f"):format(at.X, at.Y, at.Z)
            end
        end
    end
    table.sort(out)
    return out
end

--- Host: the list, in parts of LOOSE_PER_MSG, numbered so a guest applies
--- only a whole one.
local function sendLoose()
    local lines = looseLines()
    lz.seq = lz.seq % 1000 + 1
    local parts = math.max(1, math.ceil(#lines / LOOSE_PER_MSG))
    for k = 1, parts do
        local fields = { s = tostring(lz.seq), k = tostring(k), of = tostring(parts) }
        local n = 0
        for i = (k - 1) * LOOSE_PER_MSG + 1, math.min(#lines, k * LOOSE_PER_MSG) do
            n = n + 1
            fields["e" .. n] = lines[i]
        end
        fields.n = tostring(n)
        Chan.broadcast(LOOSE_MSG, fields)
    end
    lz.lastN = #lines
    stats.looseSent = stats.looseSent + 1
end

--- Host: is there anything to do this tick? (Cheap: no engine calls but
--- isReady's, and that only twice a second - the guard writes its record.)
local function looseDue(now)
    local scan = now >= lz.scanAt
    local send = (looseDirty and now >= lz.sentAt + LOOSE_GAP) or (now >= lz.every and (count > 0 or lz.lastN > 0))
    if not (scan or send) then return false end
    if now < (lz.readyAt or 0) then return false end
    if not Chan.isReady() then
        lz.readyAt = now + 0.5
        -- The first guest's join: their game needs a few seconds before a list means anything.
        lz.scanAt = math.max(lz.scanAt, now + 5)
        lz.every = math.max(lz.every, now + 5)
        return false
    end
    return true
end

local function hostLoose(now)
    if now >= lz.scanAt then
        lz.scanAt = now + LOOSE_SCAN
        scanLoose()
    end
    if (looseDirty and now >= lz.sentAt + LOOSE_GAP) or (now >= lz.every and (count > 0 or lz.lastN > 0)) then
        looseDirty = false
        lz.sentAt, lz.every = now, now + LOOSE_EVERY
        sendLoose()
    end
end

--- Guest: one whole list from the host. Its copies at those places solid;
--- the ones made solid before that the host no longer lists, not solid.
local function applyLoose(want)
    local found, on, off = 0, 0, 0
    local seen = {}
    for _, a in ipairs(UE.findAll("PickupActor_C") or {}) do
        local addr = nil
        pcall(function() addr = a:GetAddress() end)
        if addr then seen[addr] = true end
        local x, y, z, held = nil, nil, nil, false
        pcall(function()
            local root = a.RootComponent
            local par = root.AttachParent
            if par ~= nil and par:IsValid() then held = true return end
            local l = root.RelativeLocation
            x, y, z = l.X, l.Y, l.Z
        end)
        local match = false
        if x and not held then
            for _, w in ipairs(want) do
                if not w.done and math.abs(x - w.X) <= LOOSE_CM and math.abs(y - w.Y) <= LOOSE_CM
                        and math.abs(z - w.Z) <= LOOSE_CM then
                    w.done, match = true, true
                    break
                end
            end
        end
        if match then
            found = found + 1
            local ok, solid = pcall(function() return a:GetActorEnableCollision() end)
            if ok and solid ~= true and pcall(function() a:SetActorEnableCollision(true) end) then
                on = on + 1
                if addr then lz.enabled[addr] = true end
            end
        elseif addr and lz.enabled[addr] then
            -- Picked up (held), or no longer loose on the host: as the game
            -- has a thing that is not thrown.
            if pcall(function() a:SetActorEnableCollision(false) end) then off = off + 1 end
            lz.enabled[addr] = nil
        end
    end
    -- Made solid by us and gone from this world since: forget.
    for addr in pairs(lz.enabled) do
        if not seen[addr] then lz.enabled[addr] = nil end
    end
    stats.loosePasses = stats.loosePasses + 1
    stats.looseOn, stats.looseOff = stats.looseOn + on, stats.looseOff + off
    if on > 0 and not lz.announced then
        lz.announced = true
        Log.info("thrown things: %d thing(s) lying loose on the host can be picked up here too", on)
    end
    Log.debug("thrown things: %d of %d loose place(s) found here, %d made solid, %d not any more", found, #want, on, off)
end

Thrown._looseOn = true       -- the dev bridge can turn it off (a before/after measurement)

local function onLoose(fields)
    if not UE.IsClient() or not Thrown._looseOn then return end
    if cfg and cfg.SyncThrownThings == false then return end
    local seq, k, of = tonumber(fields.s), tonumber(fields.k), tonumber(fields.of)
    if not (seq and k and of and k >= 1 and k <= of and of <= 64) then return end
    if lz.parts.seq ~= seq then lz.parts = { seq = seq, got = 0, of = of } end
    local P = lz.parts
    if P[k] then return end
    local list = {}
    for j = 1, tonumber(fields.n) or 0 do
        local x, y, z = (fields["e" .. j] or ""):match("^([%d%.%-]+),([%d%.%-]+),([%d%.%-]+)$")
        if x then list[#list + 1] = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z), key = fields["e" .. j] } end
    end
    P[k], P.got = list, P.got + 1
    if P.got < P.of then return end
    local want, keys = {}, {}
    for i = 1, P.of do
        for _, w in ipairs(P[i]) do want[#want + 1] = w keys[#keys + 1] = w.key end
    end
    lz.parts = {}
    -- The same list as last time, lately: nothing has changed here either
    -- (a thing picked up changes the host's list).
    local sig, now = table.concat(keys, "|"), os.clock()
    if sig == lz.sig and now - lz.appliedAt < 30 then return end
    lz.sig, lz.appliedAt = sig, now
    Safety.guard("making what lies loose on the host solid here too (guest)", applyLoose, want)
end

Chan.on(LOOSE_MSG, function(f) Log.guard("loose things", onLoose, f) end)
Thrown._onLoose, Thrown._looseLines, Thrown._scanLoose = onLoose, looseLines, scanLoose
Thrown._stats = function() return stats end

--- Host, every tick of a session.
function Thrown.tick(now)
    if not UE.IsServer() or (cfg and cfg.SyncThrownThings == false) then return end
    hookAll(now)
    if looseDue(now) then Safety.guard("telling guests what lies loose (host)", hostLoose, now) end
    Safety.guard("finding bought furniture boxes on the move (host)", watchBoxes, now)
    if count <= 0 or now < nextFollow then return end
    nextFollow = now + EVERY
    Safety.guard(OP, follow, now)
end

function Thrown.report()
    return { ("Thrown things: %d falling now (%d bought boxes found), %d moves sent to guests; loose lists %d sent, %d applied (%d made solid, %d not)")
        :format(math.max(count, 0), stats.boxes or 0, stats.followed, stats.looseSent, stats.loosePasses, stats.looseOn, stats.looseOff) }
end

--- Fill phase (sched.lua): only while a box round is open.
function Thrown.busy() return boxCursor ~= 0 end

function Thrown.reset()
    falling, count, nextFollow, nextBoxes, boxCursor = {}, 0, 0, 0, 0
    looseDirty = false
    lz = { sentAt = 0, every = 0, scanAt = 0, lastN = 0, seq = 0,
           parts = {}, enabled = {}, sig = nil, appliedAt = -1e9 }
end

function Thrown.init(config)
    cfg = config
end

return Thrown
