--[[
    Rewind Together - the host's machine animations, on the guests' copies

    MEASURED (live, 16 Oct 2026, two copies): with machines.lua a guest works
    the return desk on the host - tray, scanner, rewinder, the drag that shuts
    its door, the tape back in its case - and every step lands. But the guest
    saw almost none of it: the desk's screen kept "SCAN A MOVIE TO BEGIN"
    while the host's showed the scan's result, the tape case stayed shut, the
    rewinder's door never moved, the tape never went in. Those are a machine's
    own animations - timelines on components, a material parameter, a skeletal
    case opening - which the engine does not replicate, run by the host's
    copy of the machine only.

    So the host hooks those Blueprint functions, and each call becomes a line
    to the guests: which function, the actor's class and place, the
    arguments. The guest finds its own copy (by class and nearest place: the
    level's machines and the replicated tape cases both stand where the
    host's do) and calls the same function on it. Only functions read off the
    dumps as cosmetic are on the list: timelines, sounds, materials. Each is
    named by its place in the list, never by a string built at run time (the
    UE4SS member-name cache, PROJECT.md).

    Some parts are moved by setting a component directly, which no hook sees:
    the rewinder's door follows the drag (Pick Up Cup Part - Distance Tick),
    its base shakes, the case's tape is re-attached to the door (Attach Tape
    To Door). Those few components are watched instead: their place and
    whether they show, sent when they change, five times a second at most.

    This also shows a guest what the HOST does at those machines.
]]

local Log  = require("log")
local UE   = require("ue")
local Chan = require("rpcchan")

local Mirror = {}

local P = {
    ret      = "/Game/VideoStore/asset/prop/Return/Return.Return_C",
    rewinder = "/Game/VideoStore/asset/prop/Rewinder/Rewinder.Rewinder_C",
    case     = "/Game/VideoStore/asset/prop/vhs/videotape_FullDetail.videotape_FullDetail_C",
    scanner  = "/Game/VideoStore/asset/prop/DropBox/Scanner.Scanner_C",
    dropbox  = "/Game/VideoStore/asset/prop/DropBox/DropBox.DropBox_C",
    phone    = "/Game/VideoStore/asset/prop/Telephone/Telephone.Telephone_C",
    cart     = "/Game/VideoStore/asset/prop/vhs/Cartridge_Base.Cartridge_Base_C",
    console  = "/Game/VideoStore/asset/prop/ConsoleRental/ConsoleRental_Console-Base.ConsoleRental_Console-Base_C",
    mat      = "/Game/VideoStore/asset/prop/ConsoleRental/ConsoleRental_Mat.ConsoleRental_Mat_C",
    till     = "/Game/VideoStore/asset/prop/CheckOut/MembershipMachine.MembershipMachine_C",
    door     = "/Game/VideoStore/asset/prop/Door/Door.Door_C",
    slush    = "/Game/VideoStore/asset/prop/Slush/SlushMachine.SlushMachine_C",
    knob     = "/Game/VideoStore/asset/prop/Slush/SlushMachine-Knob.SlushMachine-Knob_C",
    pump     = "/Game/VideoStore/asset/prop/Slush/SlushPump.SlushPump_C",
    ice      = "/Game/VideoStore/asset/prop/Slush/SlushMachine_Ice.SlushMachine_Ice_C",
}

-- { class path, function, argument kinds } - "b" bool, "n" number. The
-- index into this list is what travels.
local LIST = {
    { P.ret,      "Set Material Frame",                     "n" },     -- the desk's screen (bp/Return.txt @913)
    { P.rewinder, "Toggle Door",                            "b" },
    { P.rewinder, "Toggle Shake Animation",                 "b" },
    { P.rewinder, "Toggle Visilbity of VHS Tape Attached",  "b" },
    { P.case,     "Open Animation",                         "" },
    { P.case,     "Close Animation",                        "" },
    { P.case,     "Move Tape to Rewind",                    "" },
    { P.case,     "Move Tape Out of Rewind",                "" },
    { P.case,     "Move Tape in box",                       "" },
    -- (Error, Animation Time, Error type, Call End Scan Event): the last is
    -- false on a guest - the scan's end is the host's business.
    { P.scanner,  "Flash Scanner Light",                    "bnnb" },
    { P.dropbox,  "Toggle Animation Flap",                  "bn" },
    -- The phone (bp/Telephone.txt). Its calls are the host's (Phone is
    -- Ringning @31219 runs off the host's timer), so a guest never heard it
    -- ring, saw it light up and shake, or saw the handset come up when
    -- somebody answered (measured: the guest answered fine, by ear only).
    { P.phone,    "SFX - Ring",                             "" },
    { P.phone,    "SFX - Stop Ring",                        "" },
    { P.phone,    "Glow Light",                             "b" },
    { P.phone,    "Animation Shaking",                      "b" },
    { P.phone,    "Toggle Interact Icon",                   "b" },
    { P.phone,    "Toggle Phone Pick",                      "b" },
    -- A tape or a console breaking, and mended (repairs.lua): the sticker,
    -- and with the first one the puff and the sound if player 0 is near
    -- (Cartridge_Base Toggle Broken Sticker @706-@1083). A tape's state is
    -- not replicated, so a guest never saw one break at the scanner.
    { P.cart,     "Toggle Broken Sticker",                  "b" },
    { P.console,  "Toggle Broken Sticker",                  "b" },
    { P.console,  "Toggle Scan Need Sticker",               "b" },
    { P.console,  "Animation Door",                         "b" },
    -- The console rental mat's scan, on the host (its drawers and test cable).
    { P.mat,      "Set VHS Drawer Animation",               "b" },
    { P.mat,      "Set Game Drawer Animation",              "b" },
    { P.mat,      "Set Visible Test Cable",                 "bn" },
    -- REPORTED (17 Nov 2026): "the guest game doesn't have the reserved
    -- stickers on the cases". A customer who has picked a tape out reserves it
    -- (Cartridge_Base Toggle Reserved Sticker @771: a sticker component made
    -- on the spot), and a tape put up for sale wears its own - the host's
    -- copies only. At the end of the list: what travels is the place in it.
    -- The fourth word: only a change of a sticker that is really there is
    -- sent (stickerEvent, below).
    { P.cart,     "Toggle Reserved Sticker",                "b", "r" },
    { P.cart,     "Toggle Selling Sticker",                 "b", "s" },
    --[[
        THE MACHINES' OWN SOUNDS. REPORTED (live, 3 Dec 2026, the player on
        a guest): "there is no audio at the return desk", and none at the
        till. Every one of these sounds is the machine's own audio component
        played from Blueprint logic that runs where the machine is worked -
        the host - and a sound played there is not sent anywhere. Read off
        the dumps: the scanner's beep (Scanner "Play Sound Scan", called by
        Scan Product - the return desk's and the till's), the drop box's
        beep, its two doors and a tape dropping in (DropBox "SFX - ..."),
        the register's bell (MembershipMachine "sfx - Play Bell sound"), the
        rewinder starting to rewind and giving the tape back (its "Door
        Close Event - Start Rewinding" / "Stop Rewinding" play Audio_Rewinding
        and Audio_Door, among things that are the host's business: for those
        two only the sound is played on the guest - "audio" below). Each is
        played on the guest's own copy of that machine, where it stands, so
        it is as loud as it would be there; the guest's own game never runs
        any of them (the host works these machines for it), so nothing
        plays twice. The tape case's sounds were already heard: they are
        inside its Open / Close / Move animations, above.
    ]]
    { P.scanner,  "Play Sound Scan",                        "n" },
    { P.dropbox,  "SFX - Beep Indicator",                   "" },
    { P.dropbox,  "SFX - Play open outside door",           "" },
    { P.dropbox,  "SFX - Play open small inside door",      "" },
    { P.dropbox,  "SFX - Play product drop in storage",     "" },
    { P.till,     "sfx - Play Bell sound",                  "" },
    { P.rewinder, "Door Close Event - Start Rewinding",     "", nil, audio = "Audio_Rewinding" },
    { P.rewinder, "Stop Rewinding",                         "", nil, audio = "Audio_Door", sound = "sfx - Insert Tape" },
    --[[
        THE DOORS. REPORTED (1.9.6, the player on a guest): "the back door
        doesn't open on the friend's side for the tape dealer on Tuesdays and
        Thursdays". The dealer's visit is the host's BlackMarket_C: "Slightly
        open the door" calls its Back Door Reference's Toggle Door(true, 25)
        and Knock (bp/BlackMarket.txt @4579-@4625), "Force Close Door"
        Toggle Door(false, 0) (@3061), and "Toggle Door Interaction" makes it
        usable (Set Interactable, @2976). A door swings by a timer of its own
        turning its DoorAnchor component (Door_C Toggle Door @3061 -> Tick for
        door rotation -> Set Door Angle @395), with its own open, creak and
        close sounds (SFX - Open / Move / Close) - none of which the engine
        replicates, and nothing sent it: every door (the back door, the front
        door a customer opens, a door a guest opened through the host) moved
        on the host's screen only. Toggle Door is the door's own: called with
        the host's two values on the guest's copy, the guest's door swings the
        same way with its own sounds, and a door already where it is asked to
        be does nothing (@3061). Knock is the dealer's knock (PlaySoundAtLocation
        at the door). Doors that change by being bought (the coiling back-alley
        door) are worldsync's.
    ]]
    { P.door,     "Toggle Door",                            "bn" },
    { P.door,     "Knock",                                  "" },
    { P.door,     "Set Interactable",                       "b" },
    -- The front door's "close the store" prompt (Weather Day Shift End Event
    -- / Reset Door UI, bp/Door_FrontDoor.txt @1132 @1516): a guest's copy is
    -- never bound to the weather and never shows it (doors.lua).
    { P.door,     "Toggle 3D Widget",                       "b" },
    --[[
        THE SLUSHIE MACHINE. REPORTED (1.9.6): "slushie machine is broken for
        guest as well". A guest works its own copy (concessions.lua), but
        what the host does there - or a staff member - played on the host's
        copy only: the knob's press and its ice sound (SlushMachine-Knob
        Animation Press Knob / Toggle Ice Audio), the pump's stroke and its
        flavour (SlushPump Animation Pump; not its hover glow, which only
        says where the host's cursor is), the machine
        shaking with the pour (Toggle Shake Animation, with its vfx_pourICe:
        Put Ice - Start / Stop pressing Knob turn both on and off together,
        bp/SlushMachine.txt @553-@579), the ice inside (SlushMachine_Ice Toggle
        Ice), the light and the spinning top. All
        timelines, sounds and visibility of the machine's own parts. Put Ice -
        Start / Stop take the knob as an object (not sent) and fill the
        machine's "Slush Cup current use", which a guest's copy does not have:
        their parts are sent instead. The cup itself - how full, which flavour
        - is concessions.lua's. Not played on the machine the guest itself
        is working (its own game moves those parts).
    ]]
    { P.slush,    "Toggle Shake Animation",                 "b", nil, vfx = "vfx_pourICe" },
    { P.slush,    "Toggle Ice Light",                       "b" },
    { P.slush,    "Toggle Spining Decoration",              "b" },
    { P.knob,     "Animation Press Knob",                   "bn" },
    { P.knob,     "Toggle Ice Audio",                       "b" },
    { P.pump,     "Animation Pump",                         "n" },
    { P.ice,      "Toggle Ice",                             "b" },
}
-- The slushie machine's parts (above): not on the one this guest works itself.
local SLUSH_PARTS = { [P.slush] = true, [P.knob] = true, [P.pump] = true, [P.ice] = true }
local OWN_MACHINE = 300.0     -- cm: a part of the machine the guest sits at stands within this of it
-- Components watched by class: { name, "rel" | "world" }. A "world" one is
-- read and put by its world place (its parent changes on the way).
local PARTS = {
    Rewinder_C = { { "SM_Rewinder_SM_Rewinder_Door", "rel" }, { "Mesh_Base", "rel" }, { "Tape TMP", "rel" } },
    videotape_FullDetail_C = { { "Tape", "world" } },
}
local PARTS_EVERY = 0.2
-- While a guest's drag is being replayed (machines.lua says so with poke()),
-- the parts it moves are looked at on every pass of main.lua's fast pump
-- instead: the door a guest drags shut came back to it in five steps a
-- second, a fifth of a second behind its own hand on top of the connection.
local PARTS_FAST  = 0.03
local FAST_FOR    = 0.6      -- s after the last word of a drag
local fastUntil   = 0
local SEP, MAX_PER_MSG = "\t", 24
local NEAR = 40.0          -- cm: the guest's copy of an actor is the nearest of its class within this

--[[
    ONLY A STICKER THAT IS THERE. REPORTED (18 Nov 2026, the guest's screen):
    "the return desk is laggy". The game calls both Toggles with FALSE for
    every ordinary tape whenever its state is set (Cartridge_Base @321: a
    rental at the checkout, a return, every tape at load) - and 1.9.5's first
    cut sent each one. MEASURED on the guest: 73 such lines in 75 seconds of
    an open store, in bursts of 6 to 11, each costing 11 ms (the guest looks
    for its copy among 415 tapes) - freezes of 60 to 120 ms. Not one of them
    was for a tape with a sticker.

    So the host keeps which tapes it knows wear which sticker (by address: a
    number, and a stale one only costs a line), from the Toggles it sees and
    from its own list of reserved / for-sale tapes (stickerLines). "On" is
    sent once; "off" only for a tape it knows had it.
]]
local stickered = {}       -- host: tape address -> { r = true, s = true }

local function stickerEvent(kind, tape, on)
    local addr = nil
    pcall(function() addr = tape:GetAddress() end)
    if not addr then return false end
    local st = stickered[addr]
    if on == true then
        if st and st[kind] then return false end
        st = st or {}
        st[kind] = true
        stickered[addr] = st
        return true
    end
    if not (st and st[kind]) then return false end
    st[kind] = nil
    if next(st) == nil then stickered[addr] = nil end
    return true
end

local queue = {}           -- host: lines waiting for the next tick
local partsNext = 0
local partsSent = {}       -- host: key -> the last state sent
local hooked = {}          -- function path -> address hooked
local nextHook = 0
local stats = { sent = 0, played = 0, missed = 0 }

local function argOf(v)
    pcall(function() if type(v) == "userdata" and v.get then v = v:get() end end)
    return v
end

local function encodeArgs(kinds, args)
    local out = {}
    for i = 1, #kinds do
        local k, v = kinds:sub(i, i), args[i]
        if k == "b" then out[i] = (v == true) and "1" or "0"
        else out[i] = ("%.4g"):format(tonumber(v) or 0) end
    end
    return table.concat(out, ",")
end

local function hookAll(now)
    if now < nextHook then return end
    nextHook = now + 5
    for i, e in ipairs(LIST) do
        local path = e[1] .. ":" .. e[2]
        local f = StaticFindObject(path)
        local addr = nil
        if UE.valid(f) then pcall(function() addr = f:GetAddress() end) end
        if addr and hooked[path] ~= addr then
            local index, kinds, sticker = i, e[3], e[4]
            local ok = pcall(function()
                RegisterHook(path, function(ctx, a1, a2, a3, a4)
                    if not UE.IsServer() or #queue >= 200 then return end
                    local self = ctx
                    pcall(function() self = ctx:get() end)
                    -- Before anything is asked of the engine: most of these
                    -- calls are "off" for a tape that never had one.
                    if sticker and not stickerEvent(sticker, self, argOf(a1)) then return end
                    local at = nil
                    pcall(function() at = UE.vec(self:K2_GetActorLocation()) end)
                    if not at then return end
                    queue[#queue + 1] = table.concat({ tostring(index), UE.ClassNameOf(self),
                        ("%.1f,%.1f,%.1f"):format(at.X, at.Y, at.Z),
                        encodeArgs(kinds, { argOf(a1), argOf(a2), argOf(a3), argOf(a4) }) }, SEP)
                end)
            end)
            if ok then hooked[path] = addr end
        end
    end
end

--- One watched component's state, as text: place, rotation, shown.
local function partState(c, mode)
    local loc, rot = nil, nil
    if mode == "world" then
        pcall(function() loc = UE.vec(c:K2_GetComponentLocation()) end)
        pcall(function() rot = UE.rot(c:K2_GetComponentRotation()) end)
    else
        pcall(function() loc = UE.vec(UE.TryGet(c, "RelativeLocation")) end)
        pcall(function() rot = UE.rot(UE.TryGet(c, "RelativeRotation")) end)
    end
    local shown = nil
    pcall(function() shown = c:IsVisible() end)
    if not (loc and rot) then return nil end
    return ("%.1f,%.1f,%.1f;%.1f,%.1f,%.1f;%s"):format(loc.X, loc.Y, loc.Z, rot.Pitch, rot.Yaw, rot.Roll,
                                                      shown == false and "0" or "1")
end

-- A placed machine never moves: its place is read once (every engine call
-- that returns a vector leaks a little in UE4SS 3.0.1 - ue.lua).
local STILL = { Rewinder_C = true }
local placeOf = {}

local function collectParts()
    for cls, list in pairs(PARTS) do
        for _, a in ipairs(UE.findAll(cls) or {}) do
            local name = nil
            pcall(function() name = a:GetFullName() end)
            local place = STILL[cls] and name and placeOf[name] or nil
            if not place then
                local at = nil
                pcall(function() at = UE.vec(a:K2_GetActorLocation()) end)
                place = at and ("%.1f,%.1f,%.1f"):format(at.X, at.Y, at.Z) or nil
                if place and STILL[cls] and name then placeOf[name] = place end
            end
            if place then
                for k, part in ipairs(list) do
                    local c = UE.TryGet(a, part[1])
                    local st = UE.valid(c) and partState(c, part[2]) or nil
                    local key = cls .. "@" .. place .. "#" .. k
                    if st and partsSent[key] ~= st and #queue < 200 then
                        partsSent[key] = st
                        queue[#queue + 1] = table.concat({ "p" .. k, cls, place, st }, SEP)
                    end
                end
            end
        end
    end
end

--[[
    THE STICKERS THAT WERE THERE BEFORE A GUEST CAME. The two lines at the
    end of LIST send a sticker when it is put on or taken off. MEASURED
    (17 Nov 2026, two copies): that is not enough - the host showed "reserved"
    on four tapes in the store, a guest who had joined after they were
    reserved on two (the two reserved since). What a tape is - reserved, for
    sale - is its "Error" (7 and 8: Cartridge_Base @376 / @396, and measured:
    8 tapes with 7, every one with the sticker; 1 with 8, with its own), and
    Error does not replicate (a guest's copies: 0).

    So the host also sends where every reserved and for-sale tape in the
    store stands: a few seconds after a guest joins, again a little later
    (for tapes that guest had not been sent yet), and then now and again.
    The guest puts the sticker on its own copy at each place - the game's
    own Toggle, and only where the sticker is not showing already. One pass
    over the tapes on each side (4 ms measured on the host), never per tape,
    and on the guest only when the list is new to it.
]]
local ERR_RESERVED, ERR_SELLING = 7, 8
local TAPES          = "Cartridge_Base_C"
local STICKERS_EVERY = 45.0     -- s between the host's lists while guests are in
local STICKERS_AFTER = { 4.0, 15.0 }   -- s after a guest joins
local STICKER_NEAR   = 6.0      -- cm: the guest's copy of a tape stands where the host's does
local COUNT_EVERY    = 2.0
local stickers = { due = {}, nextCount = 0, guests = 0, periodic = 0, lists = {}, nLists = 0, missing = 0 }

--- Host: "x,y,z,r|s" for every reserved / for-sale tape that stands in the store.
local function stickerLines()
    local out = {}
    for _, t in ipairs(UE.findAll(TAPES) or {}) do
        local e = tonumber(UE.TryGet(t, "Error"))
        if e == ERR_RESERVED or e == ERR_SELLING then
            -- Known to wear it from now on: its "off" will be sent (stickerEvent).
            local addr = nil
            pcall(function() addr = t:GetAddress() end)
            if addr then
                local st = stickered[addr] or {}
                st[e == ERR_RESERVED and "r" or "s"] = true
                stickered[addr] = st
            end
            local at = nil
            pcall(function() at = UE.vec(t:K2_GetActorLocation()) end)
            -- Out for rent, a tape waits at the world's origin: nowhere a guest could see it.
            if at and not (at.X == 0 and at.Y == 0 and at.Z == 0) then
                out[#out + 1] = ("%.1f,%.1f,%.1f,%s"):format(at.X, at.Y, at.Z, e == ERR_RESERVED and "r" or "s")
            end
        end
    end
    return out
end

local function sendStickers()
    local lines = stickerLines()
    local i = 1
    while i <= #lines do
        local fields, n = {}, 0
        while i <= #lines and n < MAX_PER_MSG do
            n = n + 1
            fields["e" .. n] = lines[i]
            i = i + 1
        end
        fields.n = tostring(n)
        Chan.broadcast("stk", fields)
    end
    stats.stickersSent = (stats.stickersSent or 0) + #lines
end

--- Host: when is a list due? (A guest came in; or it has been a while.)
local function stickersTick(now)
    if now >= stickers.nextCount then
        stickers.nextCount = now + COUNT_EVERY
        local n = 0
        for _, pc in ipairs(UE.GetAllPlayerControllers() or {}) do
            if UE.alive(pc) and not UE.IsLocalController(pc) then n = n + 1 end
        end
        if n > stickers.guests then
            for _, after in ipairs(STICKERS_AFTER) do stickers.due[#stickers.due + 1] = now + after end
        end
        if n == 0 then stickers.due = {} end
        stickers.guests = n
    end
    if stickers.guests == 0 or not Chan.isReady() then return end
    local send = false
    for i = #stickers.due, 1, -1 do
        if now >= stickers.due[i] then table.remove(stickers.due, i) send = true end
    end
    if now >= stickers.periodic then send = true end
    if send then
        stickers.periodic = now + STICKERS_EVERY
        sendStickers()
    end
end

--- Guest: the host's list. One pass over this game's tapes (about 10 ms: it
--- reads where each of 400 stands), so only for a list that is new here - or,
--- three times at most, one whose tapes were not all here yet (a reserved
--- tape somebody is carrying stands nowhere the host's list says).
---
--- A list of more than MAX_PER_MSG places comes in several messages
--- (sendStickers), each its own list here. 1.9.5 as first written
--- remembered only the last one it had gone through, so with two messages
--- each looked new every time and every one cost the pass again (found
--- reading the code, 2 Dec 2026): each message's list is remembered now.
local function onStickers(fields)
    if not UE.IsClient() then return end
    local want, parts = {}, {}
    for j = 1, tonumber(fields.n) or 0 do
        local x, y, z, k = (fields["e" .. j] or ""):match("^([%d%.%-]+),([%d%.%-]+),([%d%.%-]+),([rs])$")
        if x then
            want[#want + 1] = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z), k = k }
            parts[#parts + 1] = fields["e" .. j]
        end
    end
    if #want == 0 then return end
    local sig, now = table.concat(parts, "|"), os.clock()
    local seen = stickers.lists[sig]
    if seen and now - seen.at < 120 and (seen.missing == 0 or seen.tries >= 3) then return end
    if not seen then
        -- A store whose stickers keep changing makes new lists: a few kept.
        if stickers.nLists >= 16 then stickers.lists, stickers.nLists = {}, 0 end
        seen = { tries = 0, missing = 0 }
        stickers.lists[sig], stickers.nLists = seen, stickers.nLists + 1
    end
    local found, put = 0, 0
    for _, t in ipairs(UE.findAll(TAPES) or {}) do
        local at = nil
        pcall(function() at = UE.vec(t:K2_GetActorLocation()) end)
        if at then
            for _, w in ipairs(want) do
                if not w.done and math.abs(at.X - w.X) <= STICKER_NEAR and math.abs(at.Y - w.Y) <= STICKER_NEAR
                   and math.abs(at.Z - w.Z) <= STICKER_NEAR then
                    w.done = true
                    found = found + 1
                    local comp = UE.TryGet(t, w.k == "r" and "Reserved Sticker" or "Selling Sticker")
                    if not (UE.valid(comp) and UE.TryGet(comp, "bVisible") == true) then
                        local fn = w.k == "r" and "Toggle Reserved Sticker" or "Toggle Selling Sticker"
                        if pcall(function() t[fn](t, true) end) then put = put + 1 end
                    end
                    break
                end
            end
        end
    end
    seen.at, seen.missing, seen.tries = now, #want - found, seen.tries + 1
    stickers.missing = 0
    for _, l in pairs(stickers.lists) do stickers.missing = stickers.missing + (l.missing or 0) end
    stats.stickerPasses = (stats.stickerPasses or 0) + 1
    stats.stickersPut = (stats.stickersPut or 0) + put
    if put > 0 and not stickers.announced then
        stickers.announced = true
        Log.info("tapes: %d reserved / for-sale sticker(s) the host's tapes had before you joined are on yours now", put)
    end
end

--- Host: what is queued, to the guests.
local function flush()
    if #queue == 0 then return end
    if not Chan.isReady() then queue = {} return end
    while #queue > 0 do
        local fields, n = {}, 0
        while #queue > 0 and n < MAX_PER_MSG do
            n = n + 1
            fields["e" .. n] = table.remove(queue, 1)
        end
        fields.n = tostring(n)
        if Chan.broadcast("anim", fields) > 0 then stats.sent = stats.sent + n end
    end
end

--- Host (machines.lua): a guest's drag is being replayed right now.
function Mirror.poke() fastUntil = os.clock() + FAST_FOR end

--- Host, main.lua's fast pump: is there a drag to keep up with?
function Mirror.busy() return os.clock() < fastUntil end

--- Host, between ticks while a drag is on: the parts it moves, as they move.
function Mirror.fast(now)
    if not UE.IsServer() or now >= fastUntil or now < partsNext then return end
    if not Chan.isReady() then return end
    partsNext = now + PARTS_FAST
    collectParts()
    stats.fastPasses = (stats.fastPasses or 0) + 1
    flush()
end

--- Host, every tick: hook what has loaded; send what was played and moved.
function Mirror.tickHost(now)
    if not UE.IsServer() then return end
    hookAll(now)
    stickersTick(now)
    -- Only while it can matter: a guest at a machine, or a tape case out
    -- (somebody is rewinding - the host too, with guests watching).
    if now >= partsNext and Chan.isReady() then
        -- Not a fifth of a second on while a drag is being kept up with:
        -- MEASURED, that left the fast pass eight looks a second, not thirty.
        partsNext = now + (now < fastUntil and PARTS_FAST or PARTS_EVERY)
        if require("machines").anySeated() or #(UE.findAll("videotape_FullDetail_C") or {}) > 0 then
            collectParts()
        end
    end
    flush()
end

local function nearest(cls, at)
    local best, bestD = nil, NEAR
    for _, o in ipairs(UE.findAll(cls) or {}) do
        local v = nil
        pcall(function() v = UE.vec(o:K2_GetActorLocation()) end)
        if v then
            local dx, dy, dz = v.X - at.X, v.Y - at.Y, v.Z - at.Z
            local d = math.sqrt(dx * dx + dy * dy + dz * dz)
            if d < bestD then best, bestD = o, d end
        end
    end
    return best
end

--- Guest: one watched component, put as the host's is.
local function applyPart(k, cls, at, st)
    local part = PARTS[cls] and PARTS[cls][k]
    if not part then return end
    local actor = nearest(cls, at)
    if not actor then stats.missed = stats.missed + 1 return end
    local lx, ly, lz, rp, ry, rr, shown =
        st:match("^([%d%.%-]+),([%d%.%-]+),([%d%.%-]+);([%d%.%-]+),([%d%.%-]+),([%d%.%-]+);([01])$")
    local c = UE.TryGet(actor, part[1])
    if not (lx and UE.valid(c)) then return end
    local loc = { X = tonumber(lx), Y = tonumber(ly), Z = tonumber(lz) }
    local rot = UE.rotArg({ Pitch = tonumber(rp), Yaw = tonumber(ry), Roll = tonumber(rr) })
    pcall(UE.withHit, function(hit)
        if part[2] == "world" then
            c:K2_SetWorldLocationAndRotation(loc, rot, false, hit, true)
        else
            c:K2_SetRelativeLocationAndRotation(loc, rot, false, hit, true)
        end
    end)
    pcall(function() c:SetVisibility(shown == "1", false) end)
    stats.played = stats.played + 1
end

--[[
    WHERE THE CASE'S TAPE GOES. REPORTED (1.9.6, the player on a guest): "he
    doesn't see the tape when doing the return desk rewinds". The tape case
    (videotape_FullDetail_C) flies its tape into the rewinder and back along
    "End Animation for Tape" (Move Tape to Rewind / Out of Rewind / in box,
    bp/videotape_FullDetail.txt @6099-@6712; the Timeline's every frame,
    @3654-@4939). That transform is an ExposeOnSpawn variable the host's drop
    box sets at the spawn - its rewinder's "VHS Tape Location"
    (bp/Scanner_Dropbox.txt @268-@340) - and it is not replicated: on the
    guest's copy it is all zeros, so the replayed move flew the tape to the
    world's origin, under the floor, whoever had put it in. The guest's copy
    is given the same place before a move is played: its own rewinder's VHS
    Tape Location (the nearest rewinder; the level's, where the host's is).
]]
local CASE_MOVES = { ["Move Tape to Rewind"] = true, ["Move Tape Out of Rewind"] = true,
                     ["Move Tape in box"] = true }
local REWINDER_NEAR = 400.0   -- cm: a desk's case spawns on its scanner, the rewinder beside it

local function plainTransform(t)
    local out = nil
    pcall(function()
        local r, l, s = t.Rotation, t.Translation, t.Scale3D
        out = { Rotation = { X = r.X, Y = r.Y, Z = r.Z, W = r.W },
                Translation = { X = l.X, Y = l.Y, Z = l.Z },
                Scale3D = { X = s.X, Y = s.Y, Z = s.Z } }
    end)
    return out
end

--- Guest: the case's "End Animation for Tape", as the host's drop box set it.
function Mirror._aimCase(case)
    local at = nil
    pcall(function() at = UE.vec(case:K2_GetActorLocation()) end)
    if not at then return false end
    local best, bestD = nil, REWINDER_NEAR
    for _, r in ipairs(UE.findAll("Rewinder_C") or {}) do
        local v = nil
        pcall(function() v = UE.vec(r:K2_GetActorLocation()) end)
        if v then
            local dx, dy, dz = v.X - at.X, v.Y - at.Y, v.Z - at.Z
            local d = math.sqrt(dx * dx + dy * dy + dz * dz)
            if d < bestD then best, bestD = r, d end
        end
    end
    local slot = best and UE.TryGet(best, "VHS Tape Location") or nil
    if not UE.valid(slot) then return false end
    local t = nil
    pcall(function() t = plainTransform(slot:K2_GetComponentToWorld()) end)
    if not t then return false end
    local ksl = UE.GetKismetSystemLibrary()
    local ok = ksl and pcall(function() ksl:SetTransformPropertyByName(case, FName("End Animation for Tape"), t) end)
    if not ok then ok = UE.TrySet(case, "End Animation for Tape", t) end
    if ok then stats.aimed = (stats.aimed or 0) + 1 end
    return ok and true or false
end

local function play(line)
    local pk, pcls, px, py, pz, pst = line:match("^p(%d+)\t([%w_%-]+)\t([%d%.%-]+),([%d%.%-]+),([%d%.%-]+)\t(.*)$")
    if pk then
        return applyPart(tonumber(pk), pcls, { X = tonumber(px), Y = tonumber(py), Z = tonumber(pz) }, pst)
    end
    local i, cls, x, y, z, args =line:match("^(%d+)\t([%w_%-]+)\t([%d%.%-]+),([%d%.%-]+),([%d%.%-]+)\t(.*)$")
    local e = LIST[tonumber(i or "")]
    if not (e and cls) then return end
    -- The coiling back-alley door's own Toggle Door destroys its meshes (an
    -- expansion bought): worldsync's, never played here (doors.lua).
    if e[1] == P.door and cls == "Door_BackAlley_Coiling_C" then return end
    local at = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
    if SLUSH_PARTS[e[1]] then
        local m = require("guestinput").machine()
        if m and m.localPlay and m.at then
            local dx, dy, dz = m.at.X - at.X, m.at.Y - at.Y, m.at.Z - at.Z
            if dx * dx + dy * dy + dz * dz <= OWN_MACHINE * OWN_MACHINE then
                stats.own = (stats.own or 0) + 1
                return
            end
        end
    end
    local actor = nearest(cls, at)
    if not actor then stats.missed = stats.missed + 1 return end
    local values, k = {}, 0
    for v in (args .. ","):gmatch("([^,]*),") do
        k = k + 1
        local kind = e[3]:sub(k, k)
        if kind == "b" then values[k] = (v == "1") elseif kind == "n" then values[k] = tonumber(v) or 0 end
    end
    if e[2] == "Flash Scanner Light" then values[4] = false end
    if e.audio then
        -- Only the sound of a host-only event (the names: literals from LIST).
        local comp = UE.TryGet(actor, e.audio)
        if not UE.valid(comp) then stats.missed = stats.missed + 1 return end
        local sound = e.sound and UE.TryGet(actor, e.sound) or nil
        if UE.valid(sound) then pcall(function() comp:SetSound(sound) end) end
        if pcall(function() comp:Play(0.0) end) then
            stats.played = stats.played + 1
            stats.sounds = (stats.sounds or 0) + 1
        end
        return
    end
    local fn = e[2]      -- a literal from LIST, never the message's text
    if e[1] == P.case and CASE_MOVES[fn] then Mirror._aimCase(actor) end
    -- A door ajar here (the dealer's crack) opened wide on the host: its
    -- Interaction forgot the crack first (bp/Door.txt @70-@117), or this copy
    -- would find itself open already and stay ajar (@3061).
    if e[1] == P.door and fn == "Toggle Door" and values[1] == true and (values[2] or 0) == 0 then
        require("doors").unhalf(actor)
    end
    if pcall(function() actor[fn](actor, table.unpack(values, 1, #e[3])) end) then
        stats.played = stats.played + 1
        if e.vfx then
            -- The machine's own effect, on and off with the shake (a literal from LIST).
            local fx = UE.TryGet(actor, e.vfx)
            if UE.valid(fx) then
                pcall(function() if values[1] then fx:Activate(false) else fx:Deactivate() end end)
            end
        end
    end
end

local function onAnim(fields)
    if not UE.IsClient() then return end
    for j = 1, tonumber(fields.n) or 0 do
        local line = fields["e" .. j]
        if line then play(line) end
    end
end

function Mirror.report()
    return { ("Machine animations: %d sent; guest: %d played, %d without a copy here"):format(
        stats.sent, stats.played, stats.missed),
             ("Tape stickers (reserved / for sale): %d place(s) sent to guests; guest: %d put on, %d tape(s) not here yet"):format(
        stats.stickersSent or 0, stats.stickersPut or 0, stickers.missing) }
end

function Mirror.reset()
    queue, partsSent, partsNext, placeOf, stickered, fastUntil = {}, {}, 0, {}, {}, 0
    stickers = { due = {}, nextCount = 0, guests = 0, periodic = 0, lists = {}, nLists = 0, missing = 0 }
end

function Mirror.init()
    -- The slushie machine's parts by their own short names (ue.lua learns the
    -- others from a live one; these are child actors of the machine).
    for _, path in ipairs({ P.knob, P.pump, P.ice }) do
        UE.knowClass(path:match("([^%.]+)$"), path, true)
    end
    Chan.on("anim", function(f) Log.guard("machine animations", onAnim, f) end)
    Chan.on("stk", function(f) Log.guard("tape stickers", onStickers, f) end)
end

-- For the tests.
Mirror._play, Mirror._queue = play, function() return queue end
Mirror._stickerLines, Mirror._onStickers, Mirror._stats = stickerLines, onStickers, function() return stats end
Mirror._stickerEvent = stickerEvent

return Mirror
