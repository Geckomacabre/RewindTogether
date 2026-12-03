--[[
    Rewind Together - what a guest carries is what the host says it carries

    REPORTED (16 Nov 2026, a friend over the Steam relay, 1.9.3): picking up
    tapes "bugging out", two tapes in the main hand, things ending up on the
    floor.

    MEASURED (two copies, 150 ms simulated lag): a guest's click runs twice -
    replayed on the host (guestinput.lua), which is the truth, and in the
    guest's own game, which reads the mouse itself. The guest's game decides
    against its own copy of the shelves, and a shelf slot's contents ("Object
    owning of this container") are a Blueprint variable that never replicates:
    on a guest every slot is empty. So a left click on a slot that is full on
    the host STORED the tape in the guest's game (its hand empty, the tape in
    the slot) while on the host the guest still held it. Nothing on the host
    changed, so replication never sent anything to correct it; the next clicks
    stacked further tapes on top of the wrong state.

    Every replicated actor carries the host's own record of what it is attached
    to (AActor::AttachmentReplication: parent, component, socket, offsets), and
    its replicated position (ReplicatedMovement). This module reads that record
    for anything the guest's game has on its hands, or that the host says it
    has, and once the host's answer to a press has had time to arrive, puts
    every item whose local place disagrees back where the host has it - the
    guest keeps its instant local response, and the host's result wins.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")
local Chan   = require("rpcchan")

local CarrySync = {}

local EVERY        = 0.25    -- s between looks
local SETTLE       = 1.2     -- s after the guest's last press before correcting (the host's answer over a slow relay)
local ROLE_SIMULATED = 1     -- ENetRole: what a guest's copy of an actor from the host is (3: spawned here)
local SHELF_NEAR   = 300.0   -- cm: the shelf whose slot may think it holds a tape
local WATCH_FOR    = 10.0    -- s an item stays watched after it was last on this guest's hands
local SOCKETS      = { "AttachObject Socket", "AttachObject Inventory Socket" }
-- One crash switch each (safety.lua): a crash in the newer parts must not
-- take the 1.9.4 behaviour - or each other - down with it.
local OP           = "matching what a guest carries to the host (guest)"
local OP_RECORD    = "giving a guest's game the host's record of its hand and stack (guest)"
local OP_SLOTS     = "filling a guest's shelf slots from the tapes that lie in them (guest)"
local OP_WHEEL     = "sending a guest's mouse wheel turns of the stack to the host (guest)"
local OP_TURN      = "turning a guest's stack with its mouse wheel (host)"
local OP_HANDOVER  = "keeping what a guest offers a customer in its hand until the host answers (guest)"

local cfg = nil
local nextLook = 0
local lastPress = -1e9       -- os.clock() of this guest's last press (guestinput.lua tells us)
local watched = {}           -- item path -> watch until (os.clock())
local pending = {}           -- item path -> passes in a row it disagreed
local stats = { fixed = 0, looked = 0 }
local armOffer = nil         -- "what a guest offers a customer", below: called by every look

function CarrySync.init(config) cfg = config end

--- guestinput.lua: the guest pressed something we send to the host.
function CarrySync.pressed() lastPress = os.clock() end

--[[
    THE HOST ANSWERS EACH PRESS. MEASURED (2 Dec 2026, the user stacking and
    putting away tapes on a guest through 150 ms and 10% loss, a per-frame
    recorder on both copies): the guest clicked every 0.4-0.9 s, and its hand
    and stack agreed with the host's before 25 of 35 clicks - the others
    were off by two for four clicks running, or showed an empty stack where
    the host had one or two. The record was only ever put right SETTLE after
    the LAST press, and a player who keeps clicking never stops for that long.

    So the host answers every click and wheel turn of a guest's (the press's
    number, and how many it then has in hand and stacked), right after its
    replay, and nudges what changed to replicate at once. A guest with no
    press left unanswered whose host record (replicated attachments) has the
    answer's counts is settled now - typically 0.2 s after a click on that
    link - and is put right before the next click. SETTLE stays for a press
    whose answer never comes (the host did not act on it: a talk open, a
    screen machine; or it was too late).
]]
local ANSWER_WAIT = 1.5      -- s: an answer that has not come by then is not coming
local awaiting = {}          -- press number -> when it was sent
local answer = nil           -- { h, n, at }: the last answer heard

--- guestinput.lua: a press (click) went to the host under this number.
function CarrySync.sent(seq)
    if seq then awaiting[seq] = os.clock() end
end

--- Host: after a guest's press was replayed, what that guest now holds.
function CarrySync.answer(pc, seq)
    local pawn = UE.TryGet(pc, "Pawn")
    if not UE.alive(pawn) then return end
    local hold = UE.TryGet(pawn, "Object Hold")
    local n = 0
    local stack = UE.TryGet(pawn, "Objects Inventory")
    if stack then
        pcall(function()
            stack:ForEach(function(_, e)
                local o = nil
                pcall(function() o = e:get() end)
                if UE.alive(o) then
                    n = n + 1
                    pcall(function() o:ForceNetUpdate() end)
                end
            end)
        end)
    end
    if UE.alive(hold) then pcall(function() hold:ForceNetUpdate() end) end
    pcall(function() pawn:ForceNetUpdate() end)
    Chan.sendTo(pc, "ca", { s = tostring(seq), h = UE.alive(hold) and "1" or "0", n = tostring(n) })
    stats.answers = (stats.answers or 0) + 1
end

local function onAnswer(fields)
    if not UE.IsClient() then return end
    local seq, h, n = tonumber(fields.s), tonumber(fields.h), tonumber(fields.n)
    if not (seq and h and n) then return end
    awaiting[seq] = nil
    answer = { h = h, n = n, at = os.clock() }
    stats.answered = (stats.answered or 0) + 1
    nextLook = 0                     -- look at once: the next click may be a few hundred ms off
end

--- Is every press of this guest's answered, the last answer newer than the
--- last press? (Answers that are not coming are forgotten after ANSWER_WAIT.)
local function allAnswered(now)
    for seq, at in pairs(awaiting) do
        if now - at > ANSWER_WAIT then awaiting[seq] = nil end
    end
    return next(awaiting) == nil and answer ~= nil and answer.at >= lastPress
end

--- hud.lua: is the host's answer to this guest's last press still on its way?
function CarrySync.awaitingAnswer()
    local now = os.clock()
    if now - lastPress >= SETTLE then return false end
    return not allAnswered(now)
end

local function nameOf(o)
    -- Never asked of a null object. SEEN (17 Nov 2026): the host died,
    -- "reading address 0x18", while a test snippet asked an empty hand
    -- for its name - 0x18 is where an object keeps its name, and a
    -- crash like that is no Lua error: no pcall catches it.
    if not UE.valid(o) then return nil end
    local n = nil
    pcall(function() n = o:GetFName():ToString() end)
    return n
end

--- The host's record of what `item` is attached to: parent actor, component,
--- socket name (FName), relative location and rotation. nil when unreadable.
local function hostRecord(item)
    local rep = UE.TryGet(item, "AttachmentReplication")
    if rep == nil then return nil end
    local r = {}
    pcall(function() r.parent = rep.AttachParent end)
    pcall(function() r.comp = rep.AttachComponent end)
    pcall(function() r.socket = rep.AttachSocket end)
    pcall(function() r.loc = UE.vec(rep.LocationOffset) end)
    pcall(function() r.rot = UE.rot(rep.RotationOffset) end)
    if not UE.valid(r.parent) then r.parent = nil end
    if not UE.valid(r.comp) then r.comp = nil end
    return r
end

--- Where the item is in this game: its root's attach parent and relative place.
local function localPlace(item)
    local root = UE.TryGet(item, "RootComponent")
    if not UE.valid(root) then return nil end
    local p = { root = root }
    pcall(function() p.comp = root:GetAttachParent() end)
    if not UE.valid(p.comp) then p.comp = nil end
    pcall(function() p.loc = UE.vec(root.RelativeLocation) end)
    return p
end

--- Is this the guest's copy of something the host replicates? Only those
--- have a host record to go by. What this game spawned itself - the popcorn
--- shovel and this game's own cup, the repair desk's tools - is Authority
--- here and is never touched.
local function fromHost(item)
    local role = UE.TryGet(item, "Role")
    return tonumber(role) == ROLE_SIMULATED
end

local function dist3(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--[[
    WHERE ON THE GUEST, TOO. REPORTED (17 Nov 2026, 1.9.4, the guest's
    screen): a fan of tapes in the left hand, a tape in the right, and the
    game's counter "1/10". MEASURED on two copies right after: the guest's
    game had TWO tapes on the hand socket at the same spot - the host had one
    of them in the hand and the other in the stack, hidden. 1.9.4 compared
    only whose a tape was, so a tape on the wrong one of this guest's own
    sockets was never put right. The hand, the stack and the stack's order
    (the game fans the first four out in the left hand, 5.25 cm apart, and
    hides the rest at -500 cm: Player_Character "Reorganize Inventory") must
    be the host's too. Only a tape held up to look at with F is left alone:
    the inspect view is this game's own.
]]
local HAND, STACK, INSPECT = "AttachObject Socket", "AttachObject Inventory Socket", "Inspector Object Socket"
local FAN_CM = 1.0          -- cm between the host's and this game's place in the stack's fan

--- Which of a player's places a component is: "hand", "stack", "inspect" or nil.
local function placeOf(comp)
    local n = comp and nameOf(comp)
    if n == HAND then return "hand" end
    if n == STACK then return "stack" end
    if n == INSPECT then return "inspect" end
    return nil
end

--- Does this game disagree with the host about whose it is, or, when it is
--- this guest's, about where on the guest: the hand or the stack, and the
--- place in the stack. `me`: this pawn's name.
local function disagrees(host, here, me)
    local hostMine = host.parent ~= nil and nameOf(host.parent) == me
    local owner = nil
    if here.comp then pcall(function() owner = here.comp:GetOwner() end) end
    local hereMine = owner ~= nil and nameOf(owner) == me
    if hostMine ~= hereMine then return true end
    if not hostMine then return false end
    local hp, lp = placeOf(host.comp), placeOf(here.comp)
    if lp == "inspect" then return false end          -- held up to look at (F): this game's own
    if hp ~= lp then return true end
    if hp == "stack" and host.loc and here.loc and dist3(host.loc, here.loc) > FAN_CM then return true end
    return false
end

--- The slot of the shelf nearest `at` in this game that thinks it holds
--- `item`: forget it there. (Through the shelf's own list - listing every
--- Shelve_Container_C is a walk of every object, 155 ms, measured in 1.9.2.)
local function forgetInSlots(item, at)
    if not at then return end
    local name = nameOf(item)
    local best, bd = nil, SHELF_NEAR * SHELF_NEAR
    for _, shelf in ipairs(UE.findAll("Shelve_C") or {}) do
        local l = nil
        pcall(function() l = UE.vec(shelf:K2_GetActorLocation()) end)
        if l then
            local d = (l.X - at.X) ^ 2 + (l.Y - at.Y) ^ 2
            if d < bd then best, bd = shelf, d end
        end
    end
    if not best then return end
    local slots = UE.TryGet(best, "All Selve Containers")
    if not slots then return end
    pcall(function()
        slots:ForEach(function(_, e)
            local c = nil
            pcall(function() c = e:get() end)
            local o = UE.valid(c) and UE.TryGet(c, "Object owning of this container") or nil
            if UE.valid(o) and nameOf(o) == name then
                UE.TrySet(c, "Object owning of this container", nil)
            end
        end)
    end)
end

--- Put the item where the host has it.
local function restore(item, host, here)
    local wasInSlot = here.comp == nil
    local at = nil
    pcall(function() at = UE.vec(item:K2_GetActorLocation()) end)
    if host.comp then
        -- What this game threw is still "thrown" here: physics on its mesh,
        -- which has left the actor and lies on the floor, solid. MEASURED
        -- (17 Nov 2026): put back on the hand like that, the same tape could be
        -- picked up off the floor again - in the hand AND in the stack. The
        -- game's own switch puts the mesh back on the actor first.
        if UE.TryGet(item, "Simulated Physics") == true then
            pcall(function() item["Toggle Simulate Physic"](item, false) end)
        end
        local ok = pcall(function()
            item:K2_AttachToComponent(host.comp, host.socket or FName("None"), 0, 0, 0, false)   -- KeepRelative
        end)
        if not ok then return false end
        if host.loc and host.rot then
            pcall(UE.withHit, function(hit)
                here.root:K2_SetRelativeLocationAndRotation(host.loc, UE.rotArg(host.rot), false, hit, true)
            end)
        end
    else
        pcall(function() item:K2_DetachFromActor(1, 1, 1) end)                                     -- KeepWorld
        -- This game's own Pickup set the raw "Currently in Hand" (it does not
        -- replicate). Left true on a tape lying loose, this game treats it as
        -- held: SEEN (3 Dec 2026, 150 ms lag) - a guest's click on a floor tape
        -- the host never gave it left this copy flagged, and every later click
        -- on it did nothing. Loose on the host means not in anybody's hand.
        if UE.TryGet(item, "Currently in Hand") == true then UE.TrySet(item, "Currently in Hand", false) end
        local rm = UE.TryGet(item, "ReplicatedMovement")
        local at, rot = nil, nil
        pcall(function() at = UE.vec(rm.Location) end)
        pcall(function() rot = UE.rot(rm.Rotation) end)
        if at then
            pcall(UE.withHit, function(hit)
                item:K2_SetActorLocationAndRotation(at, UE.rotArg(rot or { Pitch = 0, Yaw = 0, Roll = 0 }), false, hit, true)
            end)
        end
    end
    if wasInSlot then forgetInSlots(item, at) end
    return true
end

--[[
    LOOSE ON BOTH, IN DIFFERENT PLACES. REPORTED (16 Nov 2026, 1.9.4, the
    guest's own recording): a tape floating above a shelf at an angle, one on
    the floor beside it, one crooked over a slot - while the guest stacked and
    put away tapes. Nothing was on the wrong person, so the owner check above
    never fired; the guest's log showed instead "N actor(s) were ignoring the
    host's movement updates" (replication.lua's sweep, which reaches each
    class only every ~14 s, and then applies only what comes next). The
    guest's own game had put a tape away or let go of it in its own place;
    the host put it elsewhere and sent that once; this game did not apply it,
    and nothing more was ever sent for a tape at rest.

    ReplicatedMovement on this game holds the host's last place for the actor
    whether or not it was applied, so for anything this guest handled lately
    that lies loose here and loose on the host, a place more than a few cm
    from it is put right with the engine's own OnRep_ReplicatedMovement (the
    flag switched on first: it returns at once without it).
]]
local LOOSE_CM  = 5.0       -- cm from the host's place that still counts as the same
local looseMiss = {}        -- item path -> looks in a row it lay elsewhere
local looseAnnounced = false

--- Put a loose item where the host last said it lies. True when it moved it.
local function snapLoose(item, path)
    local rm = UE.TryGet(item, "ReplicatedMovement")
    local hl, hr, cur = nil, nil, nil
    pcall(function() hl = UE.vec(rm.Location) end)
    pcall(function() hr = UE.rot(rm.Rotation) end)
    pcall(function() cur = UE.vec(item:K2_GetActorLocation()) end)
    -- Nothing ever received is all zeros: the world origin, not a place.
    if not (hl and cur) or (hl.X == 0 and hl.Y == 0 and hl.Z == 0) then looseMiss[path] = nil return false end
    if dist3(cur, hl) <= LOOSE_CM then looseMiss[path] = nil return false end
    looseMiss[path] = (looseMiss[path] or 0) + 1
    if looseMiss[path] < 2 then return false end     -- two looks in a row
    looseMiss[path] = nil
    if UE.TryGet(item, "bReplicateMovement") == false then UE.TrySet(item, "bReplicateMovement", true) end
    forgetInSlots(item, cur)
    local moved = pcall(function() item:OnRep_ReplicatedMovement() end)
    local now = nil
    pcall(function() now = UE.vec(item:K2_GetActorLocation()) end)
    if not (moved and now and dist3(now, hl) <= LOOSE_CM) then
        pcall(UE.withHit, function(hit)
            item:K2_SetActorLocationAndRotation(hl, UE.rotArg(hr or { Pitch = 0, Yaw = 0, Roll = 0 }), false, hit, true)
        end)
    end
    Log.debug("carrying: %s moved %.0f cm to where the host has it", path, dist3(cur, hl))
    return true
end

--[[
    THE GAME'S OWN RECORD. Where the tapes hang is half of it. The guest's
    game also keeps what is in the hand ("Object Hold") and the stack
    ("Objects Inventory", in order) in Blueprint variables that never
    replicate, and its counter (UI_InventoryHand: 1 + the stack, of the
    maximum + 1), the mouse wheel's scroll through the stack and its own
    answer to the next click all read them. MEASURED: the host's guest held
    1 + 6, this game listed 1 + 0 and showed "1/10". Once the host's answer
    has had time to arrive, both become the host's: the hand is what the host
    has on the hand socket, the stack what it has on the stack socket, in the
    fan's order (nearest the hand first; the hidden ones keep this game's
    order, which nothing shows). Nothing is touched while this game holds
    something of its own (the popcorn shovel) or is inspecting with F.
]]
local HIDDEN_Z = -400.0     -- cm: the game hides stack entries past the fourth at -500
local mirrorWant = nil      -- what the last look wanted the record to become
local slotsAnnounced = false

--- The game's "n/10" counter is UI_InventoryHand, a child of the HUD
--- (UI_Player_Interface "UI_InventoryHand", header dump). Found through the
--- HUD each time: never kept from one look to the next, and never by a walk
--- of every object (PROJECT.md 5). Called directly, with its argument even
--- when that is nil: UE.TryCall's argument list drops a nil, and "Update
--- Inventory(Actor)" would be called with no argument at all.
local function refreshCounter(hold)
    local hud = require("hud").find()
    local w = hud and UE.TryGet(hud, "UI_InventoryHand") or nil
    if not UE.valid(w) then return false end
    return (pcall(function() w["Update Inventory"](w, hold) end))
end

--- The hand and the stack as the host has them on this pawn, from the items
--- looked at; nil when the host's record cannot be trusted to say.
local function hostHands(items, me)
    local hold, fan, hidden = nil, {}, {}
    for path, item in pairs(items) do
        if fromHost(item) then
            local host = hostRecord(item)
            if host and host.parent and nameOf(host.parent) == me then
                local hp = placeOf(host.comp)
                if hp == "hand" then
                    if hold then return nil end                       -- two in the hand: wait for the next record
                    hold = item
                elseif hp == "stack" then
                    local e = { item = item, path = path, loc = host.loc }
                    if host.loc and host.loc.Z > HIDDEN_Z then fan[#fan + 1] = e else hidden[#hidden + 1] = e end
                end
            end
        end
    end
    table.sort(fan, function(a, b) return a.loc.Y > b.loc.Y end)    -- index 0 nearest the hand (Y -5.25 per entry)
    return hold, fan, hidden
end

local function mirrorRecord(pawn, items, me, quick)
    if UE.TryGet(pawn, "In Inspector") == true then return end
    local localHold = UE.TryGet(pawn, "Object Hold")
    if UE.alive(localHold) and not fromHost(localHold) then return end   -- this game's own (the shovel)
    local stack = UE.TryGet(pawn, "Objects Inventory")
    if stack == nil then return end
    local current, own = {}, false
    local ok = pcall(function()
        stack:ForEach(function(_, e)
            local o = nil
            pcall(function() o = e:get() end)
            if UE.alive(o) and not fromHost(o) then own = true end
            current[#current + 1] = UE.alive(o) and UE.pathOf(o) or "?"
        end)
    end)
    if not ok or own then return end
    local hold, fan, hidden = hostHands(items, me)
    if fan == nil then return end
    -- The hidden ones in this game's order, then any new to it.
    local rank = {}
    for i, p in ipairs(current) do rank[p] = i end
    table.sort(hidden, function(a, b)
        local ra, rb = rank[a.path] or 1e9, rank[b.path] or 1e9
        if ra ~= rb then return ra < rb end
        return a.path < b.path
    end)
    local want = {}
    for _, e in ipairs(fan) do want[#want + 1] = e end
    for _, e in ipairs(hidden) do want[#want + 1] = e end

    local holdRight = (hold == nil and not UE.alive(localHold))
        or (hold ~= nil and UE.alive(localHold) and UE.pathOf(localHold) == UE.pathOf(hold))
    local stackRight = #want == #current
    for i, e in ipairs(want) do if current[i] ~= e.path then stackRight = false end end
    if holdRight and stackRight then mirrorWant = nil return end
    -- Two looks in a row wanting the same, as for the items themselves.
    local parts = { hold and UE.pathOf(hold) or "-" }
    for _, e in ipairs(want) do parts[#parts + 1] = e.path end
    local sig = table.concat(parts, "|")
    -- (Not when the host has answered the last press and its record here
    -- has the answer's counts: that record is the answer.)
    if sig ~= mirrorWant and not quick then mirrorWant = sig return end
    mirrorWant = nil

    if not holdRight then
        -- The game's own setter: the variable, the "in hand" panel, the socket.
        -- It snaps the item onto the hand; the host's offset goes back after.
        -- Called directly: UE.TryCall's argument list drops a nil (an empty
        -- hand), and the setter would get no argument at all.
        pcall(function() pawn["Set Object Hold"](pawn, hold) end)
        if hold == nil and UE.alive(UE.TryGet(pawn, "Object Hold")) then
            UE.TrySet(pawn, "Object Hold", nil)                              -- the variable at least
        end
        local host = hold and hostRecord(hold) or nil
        local root = hold and UE.TryGet(hold, "RootComponent") or nil
        if host and host.loc and host.rot and UE.valid(root) then
            pcall(UE.withHit, function(hit)
                root:K2_SetRelativeLocationAndRotation(host.loc, UE.rotArg(host.rot), false, hit, true)
            end)
        end
    end
    if not stackRight then
        pcall(function()
            stack:Empty()
            for i, e in ipairs(want) do stack[i] = e.item end
        end)
    end
    refreshCounter(hold)
    stats.records = (stats.records or 0) + 1
    if stats.records == 1 then
        Log.info("carrying: this game's record of the hand and the stack differed from the host's - now the host's (%d stacked)", #want)
    end
    Log.debug("carrying: hand %s, %d stacked - as the host has them", hold and nameOf(hold) or "empty", #want)
end

--[[
    THE SHELVES' OWN RECORD. MEASURED (17 Nov 2026, two copies, 150 ms):
    with this guest's hands right, a right-click on a full slot still went
    wrong for a second and a half - the guest's game, whose slots are all
    empty (what a slot holds is a Blueprint variable that never replicates),
    put the tape in hand INTO the slot, over the tape the host has there,
    while the host stacked that tape. Then this module put it back. A tape
    on a shelf lies exactly where its slot is (0.00 cm, measured on the host's
    shelves), and this game sees every tape where it lies. So for the shelves
    around this guest, a slot holds the loose tape lying at it, and no other:
    the guest's game then answers a click on it as the host will. From where
    things lie in THIS game, not from the host's last word: a tape this game
    just took or put away is where this game put it until the host's answer
    comes, so the slots and the hands always tell the same story.
]]
local SLOT_CM      = 8.0     -- cm: a loose tape this near a slot lies in it (slots are 18 cm apart)
local SLOTS_AROUND = 320.0   -- cm from this guest to a shelf's origin (the hand reaches 180 cm from the camera)
local SLOTS_MAX    = 6       -- the nearest few
local SHELF_REACH  = 160.0   -- cm from a shelf's origin to its farthest slot, and then some
local KEEP_CM      = 30.0    -- cm: what a slot lists, lying loose this near it (and in no other slot), stays listed
local SLOTS_TICK   = 0.5     -- s between passes
local TAPES_EVERY  = 4       -- passes: one reads tapes, the others what the slots list
local SLICES       = 2       -- the tapes are read half at a time (each one every 4 s)
local SCAN_MOVE    = 50.0    -- cm this guest walks before the shelves around it are looked for again
local SCAN_EVERY   = 3.0     -- s, standing still
local SHELF_AGAIN  = 5.0     -- s a shelf's place is trusted for
local STRIKES      = 2       -- checks in a row a listed tape must lie elsewhere before its slot forgets it

--- An object's address: a cheap identity (UE4SS hands back a fresh wrapper
--- per read, and full names cost a string each).
local function addressOf(o)
    local a = nil
    pcall(function() a = o:GetAddress() end)
    if a == nil then pcall(function() a = o:GetFullName() end) end
    return a
end

--- A tape's place as numbers - x, y, z, and whether it is on someone - off
--- its properties, in one protected call and nothing else. MEASURED (17 Nov
--- 2026, a guest, 396 tapes): 2.8 ms for all of them this way, 4.8 ms through
--- K2_GetActorLocation, 8.2 ms through UE.TryGet / UE.valid / UE.vec - and a
--- pass that read them that way took 15-30 ms, once a second.
local function rawPlace(t)
    local root = t.RootComponent
    local par = root.AttachParent
    if par ~= nil and par:IsValid() then return nil, nil, nil, true end
    local l = root.RelativeLocation
    return l.X, l.Y, l.Z, false
end

--- What a slot lists, and where that lies: the tape (or nil), x, y, z, on someone.
local function rawRecord(c)
    local cur = c["Object owning of this container"]
    if cur == nil or not cur:IsValid() then return nil end
    return cur, rawPlace(cur)
end

--[[
    NOTHING OF THE ENGINE'S IS KEPT FROM ONE PASS TO THE NEXT. The first
    version kept the list of tapes, the shelves and their slot components for
    four seconds, to save fetching them. A Lua reference does not keep an
    engine object alive (PROJECT.md 5; the 1.7.0 guest crashes were exactly
    this): a tape a customer rents is destroyed, garbage collection frees it,
    and the kept reference then points at whatever is there next. So every
    pass asks for what it touches afresh, and what is kept between passes is
    numbers and names only: where each shelf stands (by its address, for a few
    seconds), which ones this guest stands by, and where their slots are.

    AND NEVER MUCH AT ONCE. MEASURED (17 Nov 2026, a guest, 134 shelves, 396
    tapes): everything in one pass was 7 ms on average and 19 at worst, a hitch
    a player feels. Piece by piece: the list of tapes 1.9 ms, half their
    places 1.25 ms, the list of shelves 0.45 ms, one shelf's 30 slots and what
    they list 0.35 ms. So the work goes in turns, twice a second: one pass in
    four reads half the tapes (which lie in which slot - what somebody else
    put there; ~3 ms, every 2 s), the others look at what the slots themselves
    list (the shelf this guest is looking at, and one other; ~1 ms), and the
    shelves around are only looked for again when the guest has walked on. A
    shelf it has just come to gets everything at once: the next click may be
    on it.
]]
local shelfSeen, shelfSeenN = {}, 0   -- shelf address -> { x, y, z, again }
local slotPlaces = {}                 -- shelf path -> { n, x, y, z, yaw, at = { {X,Y,Z} or false, ... } }
local strikes = {}                    -- shelf path .. "#" .. slot -> checks in a row its tape lay elsewhere
local nearKeep = {}                   -- the shelves around: { a = address, path, e = place, places }, nearest first
local scanX, scanY, scanTime = nil, nil, -1e9
local slotsTickAt, slotPass, slotPhase, slotRound, forceFull = 0, 0, 0, 0, false
local turnErr = {}                    -- what each turn's last try failed with, if it did

local function shelfPlaceOf(shelf, a, now)
    local e = a and shelfSeen[a]
    if e and now < e.again then return e end
    local x, y, z = nil, nil, nil
    pcall(function() local l = shelf:K2_GetActorLocation() x, y, z = l.X, l.Y, l.Z end)
    if not x then return nil end
    if not e then
        if shelfSeenN > 600 then shelfSeen, shelfSeenN = {}, 0 end
        shelfSeenN = shelfSeenN + 1
    end
    -- Not all of them again in the same pass: spread over the next seconds.
    e = { x = x, y = y, z = z, again = now + SHELF_AGAIN * (0.5 + math.random() * 0.5) }
    if a then shelfSeen[a] = e end
    return e
end

--- This pass's slot components of a shelf, in the order of its own list.
local function compsOf(shelf)
    local comps = {}
    local arr = UE.TryGet(shelf, "All Selve Containers")
    if arr then
        pcall(function()
            arr:ForEach(function(_, el)
                local c = nil
                pcall(function() c = el:get() end)
                comps[#comps + 1] = UE.valid(c) and c or false
            end)
        end)
    end
    return comps
end

--- Where a shelf's slots are, in that order. Worked out once per shelf and place.
local function slotPlacesOf(shelf, path, e)
    local yaw = 0
    pcall(function() yaw = UE.rot(shelf:K2_GetActorRotation()).Yaw end)
    local p = path and slotPlaces[path] or nil
    if p and math.abs(p.x - e.x) < 0.5 and math.abs(p.y - e.y) < 0.5
       and math.abs(p.z - e.z) < 0.5 and math.abs(p.yaw - yaw) < 0.5 then
        return p.at
    end
    local out = {}
    for i, c in ipairs(compsOf(shelf)) do
        local cl = nil
        if c then pcall(function() cl = UE.vec(c:K2_GetComponentLocation()) end) end
        out[i] = cl or false
    end
    if path then slotPlaces[path] = { x = e.x, y = e.y, z = e.z, yaw = yaw, at = out } end
    return out
end

--- The slot of `places` a point lies in (within SLOT_CM), and how far off.
local function slotAt(places, x, y, z)
    local best, bd = nil, SLOT_CM
    for i, p in ipairs(places) do
        if p then
            local d = math.sqrt((p.X - x) ^ 2 + (p.Y - y) ^ 2 + (p.Z - z) ^ 2)
            if d < bd then best, bd = i, d end
        end
    end
    return best, bd
end

--- The shelves this guest stands by, looked for afresh. Returns this pass's
--- wrappers by address, and whether one of them is new here.
local function scanShelves(now, at)
    local near, byAddr = {}, {}
    for _, shelf in ipairs(UE.findAll("Shelve_C") or {}) do
        local a = addressOf(shelf)
        local e = shelfPlaceOf(shelf, a, now)
        if a and e then
            local d = (e.x - at.X) ^ 2 + (e.y - at.Y) ^ 2
            if d < SLOTS_AROUND * SLOTS_AROUND then near[#near + 1] = { shelf = shelf, a = a, e = e, d = d } end
        end
    end
    table.sort(near, function(p, q) return p.d < q.d end)
    for i = #near, SLOTS_MAX + 1, -1 do near[i] = nil end
    local was, anyNew, keep = {}, false, {}
    for _, k in ipairs(nearKeep) do was[k.a] = true end
    for i, s in ipairs(near) do
        local path = UE.pathOf(s.shelf)
        keep[i] = { a = s.a, path = path, e = s.e, places = slotPlacesOf(s.shelf, path, s.e), new = not was[s.a] }
        if keep[i].new then anyNew = true end
        byAddr[s.a] = s.shelf
    end
    nearKeep, scanX, scanY, scanTime = keep, at.X, at.Y, now
    return byAddr, anyNew
end

--- This pass's wrappers of the shelves around, by address.
local function shelvesAround()
    local want, byAddr = {}, {}
    for _, k in ipairs(nearKeep) do want[k.a] = true end
    for _, shelf in ipairs(UE.findAll("Shelve_C") or {}) do
        local a = addressOf(shelf)
        if a and want[a] then byAddr[a] = shelf end
    end
    return byAddr
end

local function mirrorSlots(now)
    local pawn = UE.GetPawn()
    if not (UE.alive(pawn) and UE.ClassNameOf(pawn) == "Player_Character_C") then return end
    local at = nil
    pcall(function() at = UE.vec(pawn:K2_GetActorLocation()) end)
    if not at then return end
    local started = os.clock()

    local full, byAddr = forceFull, nil
    forceFull = false
    if not scanX or (at.X - scanX) ^ 2 + (at.Y - scanY) ^ 2 > SCAN_MOVE * SCAN_MOVE or now - scanTime >= SCAN_EVERY then
        local anyNew = false
        byAddr, anyNew = scanShelves(now, at)
        full = full or anyNew
    end
    if #nearKeep == 0 then return end
    slotPass = slotPass + 1
    local set, cleared, read = 0, 0, 0

    local function tapesTurn()
        -- Which tape lies in which slot: the tapes whose turn it is.
        slotPhase = (slotPhase + 1) % SLICES
        local want = {}
        for k, t in ipairs(UE.findAll("Cartridge_Base_C") or {}) do
            if full or k % SLICES == slotPhase then
                local ok, x, y, z, on = pcall(rawPlace, t)
                read = read + 1
                if ok and x and not on then
                    for ni, s in ipairs(nearKeep) do
                        if (x - s.e.x) ^ 2 + (y - s.e.y) ^ 2 < SHELF_REACH * SHELF_REACH then
                            local i, d = slotAt(s.places, x, y, z)
                            if i then
                                local w = want[ni] or {}
                                want[ni] = w
                                if not w[i] or d < w[i].d then w[i] = { t = t, d = d } end
                                break
                            end
                        end
                    end
                end
            end
        end
        if next(want) then
            byAddr = byAddr or shelvesAround()
            for ni, w in pairs(want) do
                local s = nearKeep[ni]
                local shelf = byAddr[s.a]
                local comps = shelf and compsOf(shelf) or {}
                for i, e in pairs(w) do
                    local c = comps[i]
                    if c then
                        local cur = nil
                        pcall(function() cur = c["Object owning of this container"] end)
                        local curAt = UE.valid(cur) and addressOf(cur) or nil
                        if curAt == nil or curAt ~= addressOf(e.t) then
                            if UE.TrySet(c, "Object owning of this container", e.t) then set = set + 1 end
                        end
                        if s.path then strikes[s.path .. "#" .. i] = nil end
                    end
                end
            end
        end
    end

    local function recordsTurn()
        -- What the slots list: a tape now on someone, or lying in another
        -- slot, is not in this one. One lying loose somewhere else (on its way
        -- into the slot - this game's own put-away glides it there - or
        -- knocked aside) gets a second look before the slot forgets it. The
        -- shelf this guest is looking at every time, the others in turn.
        byAddr = byAddr or shelvesAround()
        local check = {}
        local looked = UE.TryGet(pawn, "ref Object Look At")
        local lookedAt = UE.valid(looked) and addressOf(looked) or nil
        slotRound = slotRound + 1
        for ni, s in ipairs(nearKeep) do
            if s.new or s.a == lookedAt or ni == slotRound % #nearKeep + 1 then check[ni] = true end
        end
        for ni, s in ipairs(nearKeep) do
            local shelf = check[ni] and byAddr[s.a] or nil
            if shelf then
                s.new = false
                for i, c in ipairs(compsOf(shelf)) do
                    local p = s.places[i]
                    if c and p then
                        local ok, cur, x, y, z, on = pcall(rawRecord, c)
                        if ok and cur then
                            local key = s.path and (s.path .. "#" .. i) or nil
                            local gone = false
                            if on then
                                gone = true
                            elseif x then
                                local d = math.sqrt((x - p.X) ^ 2 + (y - p.Y) ^ 2 + (z - p.Z) ^ 2)
                                if d <= SLOT_CM then
                                    if key then strikes[key] = nil end
                                else
                                    local other = slotAt(s.places, x, y, z)
                                    if other and other ~= i then
                                        gone = true
                                    elseif d > KEEP_CM and key then
                                        strikes[key] = (strikes[key] or 0) + 1
                                        gone = strikes[key] >= STRIKES
                                    end
                                end
                            end
                            if gone then
                                if UE.TrySet(c, "Object owning of this container", nil) then cleared = cleared + 1 end
                                if key then strikes[key] = nil end
                            end
                        end
                    end
                end
            end
        end
    end

    -- In turn, or both by a shelf this guest has just come to. Each by
    -- itself: one failing must not stop the other - and a turn whose last try
    -- failed keeps the pass counted as failed, because safety.lua forgets
    -- failures at the first success and the two alternate.
    if full or slotPass % TAPES_EVERY == 0 then
        local ok, err = pcall(tapesTurn)
        turnErr.tapes = not ok and tostring(err) or nil
    end
    if full or slotPass % TAPES_EVERY ~= 0 then
        local ok, err = pcall(recordsTurn)
        turnErr.records = not ok and tostring(err) or nil
    end

    local cost = os.clock() - started
    stats.slotPasses = (stats.slotPasses or 0) + 1
    stats.slotSum = (stats.slotSum or 0) + cost
    stats.slotCost = math.max(stats.slotCost or 0, cost)
    -- STILL OPEN in 1.9.5: rare passes of 10-18 ms, not explained. A full
    -- pass (a shelf just come to, or forceFull after every correction above)
    -- reads every tape and both turns at once, where the others read half or
    -- none; whether the long ones are those is for the game to say - so the
    -- longest of each kind is kept apart (rt.diag, "Carrying").
    if full then
        stats.slotFull = (stats.slotFull or 0) + 1
        stats.slotCostFull = math.max(stats.slotCostFull or 0, cost)
    else
        stats.slotCostPart = math.max(stats.slotCostPart or 0, cost)
    end
    if set + cleared > 0 then
        stats.slots = (stats.slots or 0) + set + cleared
        if not slotsAnnounced then
            slotsAnnounced = true
            Log.info("carrying: this game's shelf slots now hold the tapes that lie in them (%d filled, %d emptied)", set, cleared)
        end
        Log.debug("carrying: shelf slots - %d filled, %d emptied, %d shelves, %d tapes read, %.1f ms",
                  set, cleared, #nearKeep, read, cost * 1000)
    end
    if turnErr.tapes or turnErr.records then error(turnErr.tapes or turnErr.records, 0) end
end

local function look(now)
    local pawn = UE.GetPawn()
    if not (UE.alive(pawn) and UE.ClassNameOf(pawn) == "Player_Character_C") then return end
    local me = nameOf(pawn)

    -- What this game has on the hands now, and what was there lately.
    local items = {}
    for _, sname in ipairs(SOCKETS) do
        local socket = UE.TryGet(pawn, sname)
        local n = 0
        if UE.valid(socket) then pcall(function() n = socket:GetNumChildrenComponents() end) end
        for i = 0, (tonumber(n) or 0) - 1 do
            local owner = nil
            pcall(function() owner = socket:GetChildComponent(i):GetOwner() end)
            if UE.alive(owner) and not UE.sameObject(owner, pawn) then
                local path = UE.pathOf(owner)
                if path then items[path] = owner watched[path] = now + WATCH_FOR end
            end
        end
    end
    for path, untilT in pairs(watched) do
        if now > untilT then watched[path] = nil pending[path] = nil
        elseif not items[path] then
            local o = UE.findObject(path)
            if UE.alive(o) then items[path] = o else watched[path] = nil pending[path] = nil end
        end
    end

    local settled = (now - lastPress) >= SETTLE
    -- Answered (see "THE HOST ANSWERS EACH PRESS"): settled as soon as the
    -- host's record here has caught up with the answer's counts.
    local quick = false
    if not settled and allAnswered(now) then
        local hold, fan, hidden = hostHands(items, me)
        if fan ~= nil and (hold and 1 or 0) == answer.h and #fan + #hidden == answer.n then
            settled, quick = true, true
            stats.quick = (stats.quick or 0) + 1
        end
    end

    -- What this game lists as stacked counts too: a stale entry is looked at
    -- (and dropped from the list by the record below).
    local stack = UE.TryGet(pawn, "Objects Inventory")
    if stack then
        pcall(function()
            stack:ForEach(function(_, e)
                local o = nil
                pcall(function() o = e:get() end)
                local path = UE.alive(o) and UE.pathOf(o) or nil
                if path and not items[path] then items[path] = o end
            end)
        end)
    end

    for path, item in pairs(items) do
        stats.looked = stats.looked + 1
        local host = fromHost(item) and hostRecord(item) or nil
        local here = host and localPlace(item) or nil
        if host and here then
            -- On the host's hands of this guest: keep watching it.
            if host.parent and nameOf(host.parent) == me then watched[path] = now + WATCH_FOR end
            if disagrees(host, here, me) then
                pending[path] = (pending[path] or 0) + 1
                -- Two looks in a row, and the host has had time to answer the press.
                if settled and (pending[path] >= 2 or quick) and restore(item, host, here) then
                    pending[path] = nil
                    forceFull = true                      -- the slots, in full, on their next pass
                    stats.fixed = stats.fixed + 1
                    if stats.fixed == 1 then
                        Log.info("carrying: a %s was somewhere else in this game than on the host - put where the host has it",
                                 UE.ClassNameOf(item) or "thing")
                    end
                    Log.debug("carrying: %s put back as the host has it (%s)", path,
                              host.comp and ("on " .. tostring(nameOf(host.comp))) or "loose")
                end
            elseif not host.comp and not here.comp then
                pending[path] = nil
                -- Loose here and loose on the host (a shelf slot, the floor):
                -- then it must lie where the host has it.
                if settled and snapLoose(item, path) then
                    forceFull = true
                    stats.fixed = stats.fixed + 1
                    if not looseAnnounced then
                        looseAnnounced = true
                        Log.info("carrying: a %s lay somewhere else in this game than on the host - moved to the host's place",
                                 UE.ClassNameOf(item) or "thing")
                    end
                end
            else
                pending[path] = nil
            end
        end
    end

    armOffer(pawn)

    -- For the record's own guarded pass (tickGuest), this tick only.
    return { pawn = pawn, items = items, me = me, settled = settled, quick = quick }
end

--[[
    THE MOUSE WHEEL. With a stack, a turn of the wheel brings the stack's
    first tape to the hand and puts the one in hand at the back (Player_
    Character "Scroll Intenvory to set next Object Hold", tool 0 - both
    directions take the first). It is not a key, and no version sent it: a
    guest's wheel only changed its own game's hand, and the host's guest kept
    the other tape - the one a right-click then put away. The guest's game
    runs the scroll itself (instantly, now that its record is the host's);
    a hook on that function counts the turns, and the count goes to the host
    (action 25), which turns its copy as often. Counted rather than sent per
    turn: the channel used to drop repeats of an action inside 40 ms (it
    numbers presses now - rpcchan.lua - but a count still survives a lost one;
    an older count heard after a newer one is dropped there: Chan.newestOnly),
    and a quick spin is faster than that. The count is sent again a moment
    later in case both copies of the last one were lost.
]]
local ACTION_SCROLL  = 25
Chan.newestOnly(ACTION_SCROLL)
local SCROLL_FN      = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:Scroll Intenvory to set next Object Hold"
local SCROLL_WRAP    = 300   -- the count travels in a rotator's yaw (whole degrees survive)
local SCROLL_RESEND  = 0.15  -- s
local SCROLL_MAX_GAP = 10    -- more turns than this between two packets: a stale count, take one
local scrollHookedAt, nextScrollHook = nil, 0
local scrollCount, scrollSentAt, scrollResent = 0, nil, true
local lastScrollFrom = {}    -- host: guest controller -> last count applied

local function sendScroll(now)
    Chan.sendAction(ACTION_SCROLL, { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = scrollCount, Roll = 0 })
    scrollSentAt = now
end

local function onScroll(ctx)
    if not UE.IsClient() then return end
    if cfg and cfg.SyncCarrying == false then return end
    local pawn = nil
    pcall(function() pawn = ctx:get() end)
    if not (UE.alive(pawn) and UE.sameObject(pawn, UE.GetPawn())) then return end
    scrollCount = (scrollCount + 1) % SCROLL_WRAP
    lastPress = os.clock()
    scrollResent = false
    sendScroll(os.clock())
end

local function hookScroll()
    local f = StaticFindObject(SCROLL_FN)
    if not UE.valid(f) then return end
    local addr = nil
    pcall(function() addr = f:GetAddress() end)
    if not addr or addr == scrollHookedAt then return end
    local ok = pcall(function()
        RegisterHook(SCROLL_FN, function(ctx)
            Log.guard("carrying: the mouse wheel", onScroll, ctx)
        end)
    end)
    if ok then scrollHookedAt = addr end
end

--[[
    WHAT A GUEST OFFERS A CUSTOMER. REPORTED (17 Nov 2026): "I can't interact
    with customers" - a guest could not hand a customer what they had asked
    for. Read off bp/Request-QuestZone.txt and Player_Character "Trace from
    Camera for Physic": a customer's request is a zone actor on the customer,
    and a left click with something in hand asks whatever it hits to take it,
    and THROWS it when nothing does (@1968-@2176). The zone is the host's
    alone (its class does not replicate: measured, bReplicates false on every
    kind). So on a guest the click can only throw - the tape flew at the
    customer - while the host's replay of the same click asked the zone,
    which took the tape, or refused it and left it in the guest's hand
    (recorded: the guest's game threw, the host's did nothing).

    So this game does not throw what it holds at a customer at all: the
    host's answer decides - taken (it leaves the hand for the customer),
    refused (it stays, and the customer says so), or thrown after all (the
    host's throw arrives a moment later).

    HELD BACK, NOT UNDONE. A hook on a Blueprint function runs after it
    (PROJECT.md), so the throw cannot be stopped from its own hook. But the
    game's Throw returns at once for a thing whose "can be Interact with" is
    off (PickupActor @1363 - the game's own switch while a thing glides to
    the hand). So right after each of this pawn's ticks (a hook on its
    ReceiveTick), a thing of the host's in its hand has that switch off while
    the pawn aims at a customer who is waiting for what they asked for, and
    on again the moment it aims elsewhere. Nothing leaves the hand, no
    physics, no hand animation.

    AIMS AT, not "looks at". MEASURED (17 Nov 2026, two copies): with a tape
    in hand this game's pawn looks at nothing when it faces that customer -
    it is the zone the host's click hits, and the customer themself is not
    something to click once the request is on. The zone is a box round the
    customer (measured on the host: 70 x 70 x 100 cm either way from the
    customer's middle, collision on), and a customer who waits for a request
    has Current Task 7 on a guest too (BTTask_Checkout-AskingForHelp @12731;
    npcsync.lua brings it over). So the aim is tested against that box round
    each such customer, with numbers gathered four times a second.

    AT A MACHINE TOO. REPORTED (18 Nov 2026, a real mouse at the return
    desk): "taking or scanning tapes" and the rewinder's drag were "buggy".
    MEASURED: with one scanned tape in hand, a guest's click on the next tape
    in the tray made its OWN game throw the held one - loose on the desk 0.2 s
    after the click, back in the hand 1.4 s after it. At a machine the host
    works (the return desk, the popcorn and slushie machines, the snack
    shelves: machines.lua) everything a guest clicks is the host's - its own
    game has nothing in the tray, on the scanner or in the rewinder to click
    on, so a click with something in hand could only throw. So for as long as
    it sits there, what it holds is held back, wherever it aims.

    THE UNDOING is kept for a throw that got through all the same (the frame
    hook not there yet): a throw of this guest's own with such a customer in
    front of it is put back at once, as the host still has it. That hook only
    notes the throw; the undoing is the tick's, a frame or two on.

    SEEN IN THE GAME (17 Nov 2026, two copies, 150 ms, clicks sent by script
    through the mod's own click path): a guest talked to a customer with a
    reserved tape to collect and said yes; with that tape in its hand (put
    there by a test call on the host in those runs) it clicked the customer -
    the host's replay looked at the request, which took the tape from the
    guest's hand; the customer left with it in their basket, and both games
    had the guest's hand as the host had it. With the wrong tape: one wrong
    try counted, the tape still in the hand, never thrown here. Not seen with
    a real mouse. COST, measured: 23 microseconds a frame while a waiting
    customer is within five metres and something is in the hand, one test of
    a flag otherwise (what UE4SS spends calling the hook at all, and what its
    two vector calls a frame leave behind, were not measured).
]]
local THROW_FN       = "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C:Throw"
local CUSTOMER       = "AI_Client_Character_C"
local CUSTOMER_NEAR  = 280.0     -- cm from the camera (the hand reaches 180, the zone stands out from the customer)
local CUSTOMER_AHEAD = 0.78      -- cos of the widest angle off the aim that still counts
local WAITING_TASK   = 7         -- AI "Current Task" of a customer waiting for what they asked for
local ZONE_HALF      = { X = 75.0, Y = 75.0, Z = 105.0 }   -- cm: the request's box round the customer (70 / 70 / 100 measured)
local ZONE_REACH     = 230.0     -- cm along the aim: the hand's trace reaches 180, 50 more while it looks at something
local ZONES_NEAR     = 500.0     -- cm: a waiting customer further off than this cannot be aimed at within reach
local OFFER_WAIT     = 0.5       -- s a noted throw may wait for its turn
local thrown = {}                -- { path, at }: this guest's own throws, noted by the hook
local throwHookedAt = nil
local TICK_FN        = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:ReceiveTick"
local FLAG           = "can be Interact with"
CarrySync._holdBack  = true              -- tests and the dev bridge can turn it off
--- Is this guest at a machine the host works for it? (Tests put their own here.)
CarrySync._atMachine = function() return require("machines").seatedGuest() end
-- armed: this guest holds something of the host's and a waiting customer is
-- near (set by every look, 4 a second); pawnAddr: this guest's pawn, by
-- address - never the object; boxes: where those customers stand, numbers
-- only; blocked: every thing whose switch this game turned off and has not
-- given back yet, path -> address. EVERY one, not the last: MEASURED (17 Nov
-- 2026) a tape held back and then put on the stack, while the next one in the
-- hand was held back too, kept its switch off - it could not be thrown again.
-- machine: this guest sits at a machine the host works (held back wherever it aims).
local offer = { armed = false, pawnAddr = nil, boxes = nil, machine = false, blocked = {}, hookedAt = nil }

--- Does a ray from `o` along the unit vector `d` enter the request's box round
--- the point `c` within reach? (The slab test, numbers only.)
local function aimsAtBox(o, d, c)
    local t0, t1 = 0.0, ZONE_REACH
    for _, k in ipairs({ "X", "Y", "Z" }) do
        local lo, hi = c[k] - ZONE_HALF[k] - o[k], c[k] + ZONE_HALF[k] - o[k]
        if math.abs(d[k]) < 1e-6 then
            if lo > 0 or hi < 0 then return false end
        else
            local a, b = lo / d[k], hi / d[k]
            if a > b then a, b = b, a end
            if a > t0 then t0 = a end
            if b < t1 then t1 = b end
            if t0 > t1 then return false end
        end
    end
    return true
end

--- The customers waiting for what they asked for: where each stands.
--- `near`: only those within reach of this point, or nil for all of them.
local function waitingCustomers(near)
    local out = nil
    for _, npc in ipairs(UE.findAll(CUSTOMER) or {}) do
        if tonumber(UE.TryGet(npc, "Current Task")) == WAITING_TASK then
            local at = nil
            pcall(function() at = UE.vec(npc:K2_GetActorLocation()) end)
            if at and (not near or (at.X - near.X) ^ 2 + (at.Y - near.Y) ^ 2 <= ZONES_NEAR * ZONES_NEAR) then
                out = out or {}
                out[#out + 1] = { X = at.X, Y = at.Y, Z = at.Z }
            end
        end
    end
    return out
end

--- The frame hook: right after a player pawn's tick. Everything in pcall - a
--- hook callback that throws is dropped by UE4SS for good - and nothing here
--- but this pawn's own hand and camera: no lists, no lookups.
local function onOwnTick(ctx)
    if not offer.armed then return end
    pcall(function()
        local pawn = ctx
        pcall(function() pawn = ctx:get() end)
        if pawn:GetAddress() ~= offer.pawnAddr then return end
        local hold = pawn["Object Hold"]
        if not (hold and hold:IsValid()) then return end
        local customer = offer.machine
        local cam = not customer and pawn.Camera or nil
        if cam and cam:IsValid() then
            local from, fwd = UE.vec(cam:K2_GetComponentLocation()), UE.vec(cam:GetForwardVector())
            if from and fwd then
                for _, c in ipairs(offer.boxes or {}) do
                    if aimsAtBox(from, fwd, c) then customer = true break end
                end
            end
        end
        local addr = hold:GetAddress()
        if customer then
            -- Only a switch that is on (off: the game's own glide, not ours
            -- to end), and only the host's things.
            if hold[FLAG] == true and tonumber(hold.Role) == ROLE_SIMULATED then
                local path = UE.pathOf(hold)
                if path then
                    hold[FLAG] = false
                    if not offer.blocked[path] then stats.heldBack = (stats.heldBack or 0) + 1 end
                    offer.blocked[path] = addr
                end
            end
        else
            for path, a in pairs(offer.blocked) do
                if a == addr then
                    hold[FLAG] = true
                    offer.blocked[path] = nil
                    break
                end
            end
        end
    end)
end

local function hookOwnTick()
    local f = StaticFindObject(TICK_FN)
    if not UE.valid(f) then return end
    local addr = nil
    pcall(function() addr = f:GetAddress() end)
    if not addr or addr == offer.hookedAt then return end
    if pcall(RegisterHook, TICK_FN, onOwnTick) then
        offer.hookedAt = addr
        Log.debug("carrying: what this guest holds is held back while it looks at a customer (hooked to the pawn's tick)")
    end
end

--- Every look (4 a second): is there anything to hold back, and whose tick
--- is this guest's? And a thing held back that is no longer in the hand -
--- taken by the customer, thrown by the host, put on the stack - gets its
--- switch back.
armOffer = function(pawn)
    local hold = UE.TryGet(pawn, "Object Hold")
    local on = CarrySync._holdBack and offer.hookedAt ~= nil
        and UE.TryGet(pawn, "Current Tool in hand") == 0 and UE.TryGet(pawn, "In Inspector") ~= true
    -- At a machine: armed with empty hands too. A scanned tape arrives in the
    -- hand between two looks, and the next click may come before the next look.
    local machine = false
    if on then pcall(function() machine = CarrySync._atMachine() == true end) end
    local want = on and UE.alive(hold) and fromHost(hold)
    local addr, boxes = nil, nil
    if want and not machine then
        local at = nil
        pcall(function() at = UE.vec(pawn:K2_GetActorLocation()) end)
        boxes = at and waitingCustomers(at) or nil
    end
    if machine or boxes then pcall(function() addr = pawn:GetAddress() end) end
    offer.pawnAddr, offer.boxes, offer.machine = addr, boxes, machine and addr ~= nil
    offer.armed = addr ~= nil
    -- Every switch this game turned off comes back on - but for the thing in
    -- the hand while there is still somebody waiting to aim it at (that one
    -- is the frame hook's to give back, the frame the aim leaves them).
    if next(offer.blocked) ~= nil then
        local keep = offer.armed and UE.alive(hold) and UE.pathOf(hold) or nil
        for path in pairs(offer.blocked) do
            if path ~= keep then
                local o = UE.findObject(path)
                if UE.alive(o) and UE.TryGet(o, FLAG) == false then UE.TrySet(o, FLAG, true) end
                offer.blocked[path] = nil
            end
        end
    end
end

local function onThrow(ctx, playerP)
    if not UE.IsClient() then return end
    if cfg and cfg.SyncCarrying == false then return end
    local item, player = nil, nil
    pcall(function() item = ctx:get() end)
    pcall(function() player = playerP:get() end)
    if not (UE.valid(item) and UE.valid(player)) then return end
    if not UE.sameObject(player, UE.GetPawn()) then return end
    local path = UE.pathOf(item)
    if path and #thrown < 8 then thrown[#thrown + 1] = { path = path, at = os.clock() } end
end

local function hookThrow()
    local f = StaticFindObject(THROW_FN)
    if not UE.valid(f) then return end
    local addr = nil
    pcall(function() addr = f:GetAddress() end)
    if not addr or addr == throwHookedAt then return end
    local ok = pcall(function()
        RegisterHook(THROW_FN, function(ctx, playerP)
            Log.guard("carrying: a throw of this guest's own", onThrow, ctx, playerP)
        end)
    end)
    if ok then throwHookedAt = addr end
end

--- Is a customer in front of this pawn, about where it is aiming?
local function customerAhead(pawn)
    local cam = UE.TryGet(pawn, "Camera")
    if not UE.valid(cam) then return false end
    local from, fwd = nil, nil
    pcall(function() from = UE.vec(cam:K2_GetComponentLocation()) end)
    pcall(function() fwd = UE.vec(cam:GetForwardVector()) end)
    if not (from and fwd) then return false end
    -- Only one who waits for what they asked for: at anybody else a throw is
    -- a throw on the host too.
    for _, at in ipairs(waitingCustomers(nil) or {}) do
        if at then
            local dx, dy, dz = at.X - from.X, at.Y - from.Y, at.Z - from.Z
            local flat = math.sqrt(dx * dx + dy * dy)
            if flat <= CUSTOMER_NEAR and flat > 1.0 then
                -- Level with the aim: a customer's middle is below the camera,
                -- and the zone lower still.
                local fl = math.sqrt(fwd.X * fwd.X + fwd.Y * fwd.Y)
                if fl > 0.05 and (dx * fwd.X + dy * fwd.Y) / (flat * fl) >= CUSTOMER_AHEAD then return true end
            end
        end
    end
    return false
end

--- The noted throws: those with a customer in front, and still in this
--- guest's hand on the host, go back to the hand.
local function offers(now)
    local batch = thrown
    thrown = {}
    local pawn = UE.GetPawn()
    if not (UE.alive(pawn) and UE.ClassNameOf(pawn) == "Player_Character_C") then return end
    local me, ahead = nameOf(pawn), nil
    for _, t in ipairs(batch) do
        local item = now - t.at <= OFFER_WAIT and UE.findObject(t.path) or nil
        local host = UE.alive(item) and fromHost(item) and hostRecord(item) or nil
        if host and host.comp and host.parent and nameOf(host.parent) == me then
            -- Only what really left the hand here: a throw the game refused
            -- (held back, above) changed nothing.
            local here = localPlace(item)
            if here and not disagrees(host, here, me) then here = nil end
            if here and ahead == nil then ahead = customerAhead(pawn) end
            if here and ahead and restore(item, host, here) then
                -- This game's own record of the hand too, now: the host's is
                -- still what it was before the click.
                if placeOf(host.comp) == "hand" then
                    pcall(function() pawn["Set Object Hold"](pawn, item) end)
                    local root = UE.TryGet(item, "RootComponent")
                    if host.loc and host.rot and UE.valid(root) then
                        pcall(UE.withHit, function(hit)
                            root:K2_SetRelativeLocationAndRotation(host.loc, UE.rotArg(host.rot), false, hit, true)
                        end)
                    end
                end
                watched[t.path] = now + WATCH_FOR
                stats.offers = (stats.offers or 0) + 1
                if stats.offers == 1 then
                    Log.info("carrying: what this guest offers a customer stays in its hand until the host answers (the request is the host's to judge)")
                end
            end
        end
    end
end

--- main.lua's fast loop: is a throw waiting to be looked at?
function CarrySync.busy() return #thrown > 0 end

--- Guest, between ticks too: the noted throws.
function CarrySync.fast(now)
    if #thrown == 0 or not UE.IsClient() then return end
    if cfg and cfg.SyncCarrying == false then thrown = {} return end
    Safety.guard(OP_HANDOVER, offers, now)
end

--- Host (guestinput.lua, action 25): a guest turned the wheel; turn the
--- host's copy of that guest's stack as many times.
local function turnFor(pc, pawn, rot, asGuest)
    local r = UE.rot(rot)
    if not r then return end
    local count = math.floor(r.Yaw + 0.5) % 360
    local key = UE.valid(pc) and pc:GetFullName() or "?"
    local last = lastScrollFrom[key]
    local turns = last and (count - last) % SCROLL_WRAP or 1
    if turns == 0 then return end                                  -- the resend of one already applied
    if turns > SCROLL_MAX_GAP then turns = 1 end
    lastScrollFrom[key] = count
    for _ = 1, turns do
        asGuest(pc, function()
            -- The out-parameter's table is handed back (ue.lua: UE4SS keeps
            -- every one it is given, for good).
            local accepted = {}
            pawn["Scroll Intenvory to set next Object Hold"](pawn, 1.0, accepted)
            UE.releaseOut(accepted)
        end)
    end
    stats.scrolls = (stats.scrolls or 0) + turns
    if stats.scrolls == turns then
        Log.info("carrying: %s turned the stack with the mouse wheel - turned on the host too",
                 UE.PlayerNameOf(pc) or "a guest")
    end
end

function CarrySync.onGuestScroll(pc, pawn, rot, asGuest)
    Safety.guard(OP_TURN, turnFor, pc, pawn, rot, asGuest)
end

--- Guest, every tick. The time checks are out here: a guarded call writes the
--- crash record twice, and most ticks have nothing to do.
function CarrySync.tickGuest(now)
    if not UE.IsClient() then return end
    if cfg and cfg.SyncCarrying == false then return end
    if now >= nextScrollHook then
        nextScrollHook = now + 5
        Safety.guard(OP_WHEEL, hookScroll)
        Safety.guard(OP_HANDOVER, hookThrow)
        Safety.guard(OP_HANDOVER, hookOwnTick)
    end
    if not scrollResent and scrollSentAt and now - scrollSentAt >= SCROLL_RESEND then
        scrollResent = true
        sendScroll(now)
    end
    CarrySync.fast(now)
    if now >= nextLook then
        nextLook = now + EVERY
        local _, seen = Safety.guard(OP, look, now)
        if seen and seen.settled then
            Safety.guard(OP_RECORD, mirrorRecord, seen.pawn, seen.items, seen.me, seen.quick)
        end
    end
    if now >= slotsTickAt then
        slotsTickAt = now + SLOTS_TICK
        Safety.guard(OP_SLOTS, mirrorSlots, now)
    end
end

function CarrySync.reset()
    watched, pending, looseMiss, lastPress, nextLook, looseAnnounced = {}, {}, {}, -1e9, 0, false
    awaiting, answer = {}, nil
    mirrorWant = nil
    scrollSentAt, scrollResent, lastScrollFrom, nextScrollHook = nil, true, {}, 0
    shelfSeen, shelfSeenN, slotPlaces, strikes, nearKeep = {}, 0, {}, {}, {}
    scanX, scanY, scanTime = nil, nil, -1e9
    slotsTickAt, slotPass, slotPhase, slotRound, forceFull = 0, 0, 0, 0, false
    turnErr = {}
    thrown = {}
    -- The world it was in is gone: nothing to give a switch back to.
    offer.armed, offer.pawnAddr, offer.boxes, offer.machine, offer.blocked = false, nil, nil, false, {}
end

--- Tests and the dev bridge: treat `item` as handled by this guest just now.
function CarrySync._watch(item)
    local path = UE.pathOf(item)
    if path then watched[path] = os.clock() + WATCH_FOR end
    return path
end

function CarrySync.statusLines()
    local passes = stats.slotPasses or 0
    return { ("Carrying: %d thing(s) put where the host has them; hand/stack record set %d time(s); "
              .. "%d shelf slot(s) set in %d pass(es), %.1f ms each, the longest %.1f ms"
              .. " (%d full pass(es), the longest %.1f ms; of the others %.1f ms); %d wheel turn(s) for guests")
             :format(stats.fixed, stats.records or 0, stats.slots or 0, passes,
                     passes > 0 and (stats.slotSum or 0) * 1000 / passes or 0,
                     (stats.slotCost or 0) * 1000, stats.slotFull or 0, (stats.slotCostFull or 0) * 1000,
                     (stats.slotCostPart or 0) * 1000, stats.scrolls or 0),
             ("Offering a customer something (guest): held back in the hand %d time(s), a throw undone %d time(s)")
             :format(stats.heldBack or 0, stats.offers or 0) }
end

--- Tests and the dev bridge.
function CarrySync._stats() return stats end

CarrySync._disagrees = disagrees
CarrySync._restore = restore                -- tests
CarrySync._onAnswer = onAnswer
CarrySync._onThrow, CarrySync._customerAhead = onThrow, customerAhead
CarrySync._offer, CarrySync._aimsAtBox = offer, aimsAtBox

Chan.on("ca", function(f) Log.guard("carrying: the host's answer to a press", onAnswer, f) end)

return CarrySync
