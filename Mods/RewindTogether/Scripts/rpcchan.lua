--[[
    Rewind Together - the side-channel, over the connection we already have

    WHY THIS EXISTS

    Everything this mod cannot yet do - money, the clock, prop contents, what
    a dropped movie looks like on the other machine - needs the host to tell
    the guest something the engine does not replicate on its own. Cooked
    Blueprints cannot be given new replicated properties and cannot be given
    RPCs, so the host has to carry that data itself.

    For five versions that meant SteamCore Pro's P2P API, and 1.5.7 measured
    that it cannot work on this build:

        SteamID struct is 'SteamID' but exposes no readable fields
        a live SteamID answers to NONE of the field names this mod knows

    FSteamID wraps a uint64, UE does not support uint64 as a UPROPERTY, so the
    plugin stores it as a plain C++ member with no reflection at all. A Lua
    table can never construct one. Twenty-two argument shapes were refused
    proving it. That channel is not "not working yet", it is impossible here.

    Meanwhile the two machines have had a live, reliable, ordered UNetConnection
    between them since the guest joined.

    THE CHANNEL

    APlayerController::ClientMessage(FString S, FName Type, float MsgLifeTime)
    is declared UFUNCTION(Reliable, Client) in Engine. Every APlayerController
    in every UE build has it. Called on the SERVER against a REMOTE player's
    controller, it executes on that player's machine and hands them the string.

    That is a reliable host -> guest data channel with no new transport, no
    Steam, no ports, no configuration, and nothing for a user to type. It works
    the moment somebody joins, because it IS the join.

    The guest receives by hooking the same function. It carries UFUNCTION data
    by definition - it is an RPC - so unlike PostLogin it is hookable
    (PROJECT.md 5).

    THE OTHER DIRECTION

    Guest -> host needs a Server RPC, and the stock ones on APlayerController
    are a poor menu: ServerNotifyLoadedWorld carries an FName, and FNames are
    interned permanently, so a few per second would grow the global name table
    for the whole session and never give it back.

    ServerSetSpectatorLocation(FVector NewLoc, FRotator NewRot) is the one that
    fits. It is UFUNCTION(unreliable, server, WithValidation), it carries six
    floats, and six floats is EXACTLY the payload the guest needs to send: the
    position and direction they interacted from, so the host can re-run the
    same trace with authority. Nothing is stringified, nothing is interned.

    It is safe to borrow here because this game has no spectators - the engine
    only calls it from spectator camera code, so on this build nothing else
    ever will. The host hooks it and treats an arrival as "this guest pressed
    use, here is where they were looking".

    Unreliable is acceptable for an interaction: a keypress sends it three
    times a few frames apart, and the host ignores repeats inside a short
    window. A dropped packet costs a retry, not a desync.

    WIRE FORMAT

    P2P.encode / P2P.decode, unchanged and already round-trip tested. The
    format was never the part that failed, and reusing it means a message
    reaching a handler looks identical whichever channel carried it.
]]

local Log    = require("log")
local Budget = require("budget")
local UE     = require("ue")
local P2P    = require("steamp2p")
local Safety = require("safety")
local DevBridge = require("devbridge")

local Chan = {}

local handlers  = {}
local stats     = { sent = 0, failed = 0, received = 0 }
local hooked    = false
local hookFailed = false
local warnedNoFn = false
-- Set once a ClientMessage call has returned alive, after which the argument
-- shape is proven and no longer needs a breadcrumb around every packet.
local proven    = false

-- Renamed in 1.7.0 along with the fix below, so that a 1.6.1 install which
-- crashed here - and therefore has this operation switched off in
-- RewindTogether-disabled.txt - runs the fixed call instead of staying off.
local SEND_OP = "sending store state to a guest"

-- The FName handed to ClientMessage as its Type. The stock implementation
-- passes it to the HUD, which this game does not use for it; naming it makes
-- the traffic identifiable if it ever does surface somewhere.
local MSG_TYPE = "RewindTogether"
local msgTypeFName = nil

-- Built once and kept: an FName is interned for the life of the process, so
-- making it per packet would cost a lookup and save nothing.
local function msgTypeName()
    if not msgTypeFName then msgTypeFName = FName(MSG_TYPE) end
    return msgTypeFName
end

--------------------------------------------------------------------------
-- Sending (host)
--------------------------------------------------------------------------

--- Send one message to one player controller.
---
--- Returns true only if the call was accepted. As everywhere else in this
--- project, a dispatch is not a delivery - the guest's `received` counter is
--- the only proof, which is why rt.chan prints both sides.
function Chan.sendTo(pc, msgType, payload)
    if not UE.alive(pc) then return false end

    local str = P2P.encode(msgType, payload)

    -- Full signature first, then the short form. MsgLifeTime and Type both
    -- have defaults in C++, but a default argument is a compiler feature and
    -- does not exist by the time UE4SS is calling through reflection - so
    -- whether the short form is accepted is a property of the build.
    --
    -- The FIRST call of a session goes behind a crash breadcrumb. Handing a
    -- Lua string to an FName parameter is a marshalling step, and a bad
    -- marshalling step is a native fault, which pcall does not catch. Once one
    -- call has come back alive the shape is proven and the guard is pointless
    -- overhead on every packet after it.
    --
    -- 1.6.1 passed MSG_TYPE as a plain Lua string. MEASURED in 1.7.0 on two
    -- instances: UE4SS does not convert a string into an FName parameter, it
    -- dereferences it as one - EXCEPTION_ACCESS_VIOLATION reading 0x70 inside
    -- UE4SS, the host gone sixty seconds after the guest joined, and the
    -- breadcrumb naming exactly this call. The same call with FName(...)
    -- returns cleanly. Every other FName parameter in this mod (OpenLevel,
    -- NetDriverDefinitions) was already wrapped; this one was missed.
    --
    -- The short form pc:ClientMessage(str) is gone too: what UE4SS does with
    -- a missing argument is the same question with a worse answer.
    local function attempt()
        DevBridge.phase("ClientMessage send")
        return pcall(function() pc:ClientMessage(str, msgTypeName(), 0.0) end)
    end

    local ok
    if proven then
        ok = attempt()
    else
        local ran, result = Safety.guard(SEND_OP, attempt)
        if not ran then
            if not warnedNoFn then
                warnedNoFn = true
                Log.warn("the host->guest channel is off after an earlier crash " ..
                         "(rt.safety). Money and the clock will not sync.")
            end
            return false
        end
        ok = result
        if ok then proven = true end
    end

    if ok then
        stats.sent = stats.sent + 1
    else
        stats.failed = stats.failed + 1
        if not warnedNoFn then
            warnedNoFn = true
            Log.error("=====================================================")
            Log.error(" PlayerController:ClientMessage would not accept a call.")
            Log.error(" That is the channel money, the clock and prop state")
            Log.error(" all ride on, so none of them will sync.")
            Log.error("")
            Log.error(" Find its real signature with:")
            Log.error("   rt.funcs PlayerController message")
            Log.error("=====================================================")
        end
    end
    return ok
end

--- Send to every connected guest. Server-side; a no-op anywhere else.
function Chan.broadcast(msgType, payload)
    if not UE.IsServer() then return 0 end
    local sent = 0
    for _, pc in ipairs(UE.GetAllPlayerControllers() or {}) do
        -- Only remote ones. ClientMessage on the host's own controller just
        -- runs locally and would have the host answering its own messages.
        if UE.alive(pc) and not UE.IsLocalController(pc) then
            if Chan.sendTo(pc, msgType, payload) then sent = sent + 1 end
        end
    end
    return sent
end

--------------------------------------------------------------------------
-- Receiving (guest)
--------------------------------------------------------------------------

--[[
    NOTHING IS APPLIED INSIDE THE HOOK. Both hooks below fire while the engine
    is dispatching network packets, and MEASURED in 1.7.0: applying host data
    right there - restyling an NPC's meshes and materials - raced an engine
    worker that was evaluating those same meshes. Four guest crashes, one
    instruction ("cmp byte ptr [rax+0x89]" on a pointer the worker read twice
    and got two different answers for), and in three of them the game thread
    was inside this mod's ClientMessage hook at the moment the worker died.

    So the hooks only queue. Chan.pump(), called from the mod's own tick on
    the game thread between engine frames, does the work.
]]
local inbox = {}            -- { msgType, fields } host -> guest messages
local actionInbox = {}      -- { pc, code, loc, rot } guest -> host presses
local INBOX_MAX = 256

local function dispatch(str)
    local msgType, fields = P2P.decode(str)
    -- Not ours. The engine and the game are both entitled to use
    -- ClientMessage for their own purposes and this hook sees all of it.
    if not msgType then return end

    stats.received = stats.received + 1
    if #inbox >= INBOX_MAX then table.remove(inbox, 1) end
    inbox[#inbox + 1] = { msgType, fields }
end

local Prof = require("prof")

local function deliver(msgType, fields)
    local fn = handlers[msgType]
    if fn then
        local m = Prof.on and Prof.clock() or nil
        Log.guard("rpc channel " .. msgType, fn, fields)
        if m then Prof.lap("message " .. msgType, m) end
    else
        Log.debug("rpc channel: no handler for '%s'", msgType)
    end
end

--- Hook ClientMessage so a guest can read what the host sent.
---
--- Installed once, for everybody. On the host the hook simply never sees an
--- RT1 string, because the host does not send to itself.
function Chan.installReceiver()
    if hooked or hookFailed then return hooked end

    local ok = pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ClientMessage",
            function(_, sParam)
                DevBridge.phase("hook ClientMessage (rpcchan)")
                Log.guard("ClientMessage hook", function()
                    if sParam == nil then return end
                    local raw = sParam
                    -- UE4SS hands hook parameters over as wrappers; older
                    -- builds hand the value straight through. Accept both
                    -- rather than depending on which one this is.
                    if type(sParam) == "userdata" or type(sParam) == "table" then
                        local got, v = pcall(function() return sParam:get() end)
                        if got then raw = v end
                    end
                    local s = UE.ToStr(raw)
                    if type(s) == "string" and s ~= "" then dispatch(s) end
                end)
            end)
    end)

    if ok then
        hooked = true
        Log.info("rpc channel: listening on PlayerController::ClientMessage")
    else
        hookFailed = true
        Log.error("=====================================================")
        Log.error(" Could not hook PlayerController::ClientMessage, so this")
        Log.error(" machine cannot RECEIVE anything the host sends - money,")
        Log.error(" the clock and prop state will all stay local.")
        Log.error("=====================================================")
    end
    return hooked
end

--------------------------------------------------------------------------
-- Upstream: guest -> host, six floats
--------------------------------------------------------------------------

local upstreamHandler = nil
local upHooked, upHookFailed = false, false
local upWarned = false
local lastUpstream = 0

-- A keypress sends this many times, a few frames apart, because the RPC is
-- unreliable. The host collapses repeats inside COLLAPSE seconds so three
-- packets are one interaction.
local UPSTREAM_REPEATS = 3
local COLLAPSE = 0.35

-- Ours carry this Roll; nothing else does.
--
-- MEASURED in 1.7.0: the host counted two "interactions" on every join with
-- nobody pressing anything. A guest is briefly a SPECTATOR while it logs in,
-- and the engine's spectator code calls ServerSetSpectatorLocation by itself
-- - this game does have spectators after all, for about a second. Every one
-- of those was replayed as "the guest pressed use, here is where they were
-- looking", which runs a trace and calls into whatever Blueprint it hits.
--
-- A player's view never rolls, so the engine always sends Roll 0. FRotator
-- travels compressed to 16 bits per axis (0.0055 degrees), hence the margin.
local UPSTREAM_MARK = 77.25
local MARK_TOLERANCE = 0.05

-- Guest actions ride the same RPC with Roll = ACTION_BASE + code (1..ACTION_MAX),
-- far from both 0 and the legacy mark.
local ACTION_BASE     = 100
local ACTION_MAX      = 40
local actionHandler   = nil

--[[
    THE COPIES TRAVEL APART, AND ARE NUMBERED. The RPC is unreliable: a lost
    packet is a lost press. The two copies used to be sent one after the other
    in the same frame - and the engine puts a frame's calls in one packet, so
    one lost packet lost both. SEEN (17 Nov 2026, 1% simulated loss): a
    guest's click on a customer that the host never replayed. MEASURED
    (18 Nov, two copies of the game, 10% loss each way, 150 clicks 150 ms
    apart): 21 never reached the host.

    Now a press is sent three times in three different frames (at once, and
    about 50 and 250 ms later, from the pump the mod already runs between
    ticks), and each press carries a number so that the host can tell a late
    copy from a second press: it rides in the Roll with the code, in steps of
    0.025 degrees either side of the whole number (a rotator travels at
    0.0055 a step, as above; the nearest whole number is still the code), 32
    numbers round. The host acts on the first copy of a number it hears from a guest
    and drops the others for three seconds - long enough for a copy held up
    on the way; a guest would need ten presses a second for three seconds,
    each from the same spot at the same aim, to meet its own number again.

    NO "same action within 40 ms is one press" any more. That rule was how
    the two copies of the old scheme were told from two presses, and it went
    by when they ARRIVED: a press whose first two copies were lost arrives
    late, on top of the next press, and the rule can drop that one (shown in
    the mod's checks; with the rule still in, 2 of 150 were lost on that
    link, without it 2 of 600 - the third copy's delay was changed at the
    same time, so the run does not tell the two apart). A number is what
    tells presses apart now.

    A LATE COPY IS AN OLD PRESS. When the first two copies are lost the third
    is heard a quarter of a second on, perhaps after a newer press. For a
    click that is still the click - it is replayed, late. But some actions
    are the newest value of something, not an event: the mouse wheel's count,
    a drag's camera, "I sit at this machine" / "I got up", the turn of a
    piece of furniture, a skin or a sign chosen. An older one of those heard
    after a newer one would put the host back (the wheel: the host's count
    steps back, and the next one turns the stack again). Numbers are per
    guest, so the host knows a press that is behind the newest it has acted
    on; for the codes named with Chan.newestOnly it drops those.

    A SAMPLE SENT `once` TAKES NO NUMBER OF ITS OWN: it travels under the
    number of the press before it. A drag's camera goes thirty times a
    second; numbered, sixteen of them - half a second - would be half the
    round, and after a gap on the line that long the next samples AND the
    let-go would read as "behind" and be dropped: the host's cursor would
    never hear the button come up. Under the last press's number they are
    never behind it, the let-go (numbered, three copies) is always ahead of
    them, and a sample heard after the let-go is behind and dropped.
    Such an action is named with Chan.stream: it has no copies, so the host
    does not look for copies of it either - MEASURED, with the copy check on,
    samples from a camera that had not moved were dropped as "copies" (6
    acted on in a drag where 80 were sent), and the game's cursor hears the
    button held on every frame it is held, moving or not.
]]
local ACTION_SEQ_STEP = 0.025
local ACTION_SEQ_MOD  = 32
local ACTION_SEQ_MID  = 16               -- the number that rides as no fraction at all
local ACTION_SEQ_TOL  = 0.008
local ACTION_AGAIN    = { 0.05, 0.2 }    -- s: the second copy after the first, the third after the second
local ACTION_SEEN_FOR = 3.0              -- s a number counts as heard
local COPY_GAP        = 0.5              -- s: a copy is never this far behind the one before it AND the next number
local RESENDS_MAX     = 64
local actionSeq       = 0
local resends         = {}               -- guest: presses with copies still to send (numbers only)
local seenAction, seenCount = {}, 0      -- host: guest#code#number#aim -> when first heard
local newestOnly      = {}               -- code -> true: an older press of it, heard late, is dropped
local newestSeq       = {}               -- host: guest -> { seq, at, held, deadline }: the newest press acted on

--[[
    IN THE ORDER THEY WERE PRESSED. 1.9.5 as first written acted on each
    press as it arrived. When the first two copies of a press are lost, the
    third arrives about a quarter of a second late (the copies leave at once,
    +50 ms and +250 ms) - and if the guest clicked again in between, the host
    did the second click first: a put-away before the pick-up it followed, a
    drawer shut before the bill it was waiting for. (Worked out from the
    timings, not seen in the game: about one click in a hundred arrives that
    late at 10% loss.)

    The numbers say what came first, so the host now holds a press back while
    the one before it is missing: a press numbered two or more ahead of the
    last one acted on waits - at most HOLD_FOR, counted from the first press
    held, never pushed back by the ones after it (a drag's thirty samples a
    second would put it off for ever) - for the missing one, and then they go
    in order. A drag's sample waits too while the press it follows (its
    number) has not been acted on: the cursor must hear the button go down
    before it hears it held. When HOLD_FOR runs out, what was held goes in
    order and the missing press counts as lost; if it turns up after that it
    is behind presses already acted on, and is dropped (`late`) - replaying
    it then would be exactly the wrong order this is here to prevent. The
    guest's own game did that click; carrysync.lua puts its hands right.

    A gap costs the press after it HOLD_FOR, so nothing on the guest may use
    up a number without sending it (sendAction gives a number back when its
    first copy cannot be sent). The order is kept across a quiet spell (the
    numbers carry on); only "behind" stops counting after ACTION_SEEN_FOR, so
    a guest whose numbers started again (a hot reload) is not dropped as old.
]]
local HOLD_FOR        = 0.4              -- s: the third copy leaves ~0.28 s after the first, plus the line's jitter
local HOLD_MAX        = 32               -- presses held for one guest at most: past that they all go

--- Host and guest, at load: this action is the newest value of something
--- (see above), not an event.
function Chan.newestOnly(...)
    for _, code in ipairs({ ... }) do newestOnly[code] = true end
end

--- Host and guest, at load: this action is a stream of samples (a drag's
--- camera): each sent once under the last press's number, every one that is
--- not behind acted on.
local streams = {}
function Chan.stream(...)
    for _, code in ipairs({ ... }) do streams[code], newestOnly[code] = true, true end
end

--- Host: a press (or a stream's sample) goes to pump().
local function accept(e)
    stats.received = stats.received + 1
    if #actionInbox < INBOX_MAX then actionInbox[#actionInbox + 1] = e end
end

--- How far ahead of the last press acted on: 0 the same number, 1 the next,
--- MOD/2 or more behind.
local function ahead(st, e) return (e.seq - st.seq) % ACTION_SEQ_MOD end

--- Host: whatever held press (or sample) is next in order goes, until none is.
local function drain(st, now)
    while #st.held > 0 do
        local pick = nil
        for i, h in ipairs(st.held) do
            local d = ahead(st, h)
            if (streams[h.code] and d == 0) or (not streams[h.code] and d == 1) then pick = i break end
        end
        if not pick then break end
        local h = table.remove(st.held, pick)
        if not streams[h.code] then st.seq = h.seq end
        st.at = now
        accept(h)
    end
    if #st.held == 0 then st.deadline = nil end
end

--- Host: the missing press is not coming (HOLD_FOR is up, or too many are
--- waiting). What was held goes in the order of its numbers - a press before
--- the samples that carry its number - and the missing one counts as lost.
local function giveUp(st, now)
    local list = st.held
    st.held, st.deadline = {}, nil
    for i, h in ipairs(list) do
        h.rank = ahead(st, h) * 2 + (streams[h.code] and 1 or 0)
        h.arrived = h.arrived or i
    end
    table.sort(list, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        return a.arrived < b.arrived
    end)
    for _, h in ipairs(list) do
        if not streams[h.code] or ahead(st, h) ~= 0 then st.seq = h.seq end
        st.at = now
        h.rank, h.arrived = nil, nil
        accept(h)
    end
    stats.gaveUp = (stats.gaveUp or 0) + 1
end

--- Host: one press of a guest's, first copy, in the order it was pressed.
local function orderAction(name, e, now)
    local st = newestSeq[name]
    if not st then
        newestSeq[name] = { seq = e.seq, at = now, held = {} }
        accept(e)
        return
    end
    -- The clock went back (only ever seen in the mod's checks): nothing held
    -- may wait on a deadline that has moved into the future.
    if now < st.at then
        if #st.held > 0 then giveUp(st, now) end
        st.at = now
    end
    local d = ahead(st, e)
    if d >= ACTION_SEQ_MOD / 2 then
        if (now - st.at) >= ACTION_SEEN_FOR then
            -- Nothing acted on for a while: not an old press but numbers that
            -- started again (a hot reload on the guest). A fresh start.
            if #st.held > 0 then giveUp(st, now) end
            st.seq, st.at = e.seq, now
            accept(e)
        elseif newestOnly[e.code] then
            stats.stale = (stats.stale or 0) + 1
        else
            stats.late = (stats.late or 0) + 1
            Log.debug("rpc channel: a guest's press heard after newer ones were acted on - dropped (code %d)", e.code)
        end
        return
    end
    if d == 0 or (d == 1 and not streams[e.code]) then
        if not streams[e.code] then st.seq = e.seq end
        st.at = now
        accept(e)
        drain(st, now)
        return
    end
    -- One or more presses before this one have not arrived: it waits.
    e.arrived = (st.arrivals or 0) + 1
    st.arrivals = e.arrived
    st.held[#st.held + 1] = e
    st.deadline = st.deadline or (now + HOLD_FOR)
    stats.held = (stats.held or 0) + 1
    if #st.held > HOLD_MAX then giveUp(st, now) end
end

--- Host, from pump(): held presses whose wait is over.
local function releaseDue(now)
    for _, st in pairs(newestSeq) do
        if st.deadline and (now >= st.deadline or st.deadline - now > HOLD_FOR * 2) then giveUp(st, now) end
    end
end

--- Host: is any press held back?
local function anyHeld()
    for _, st in pairs(newestSeq) do if st.deadline then return true end end
    return false
end

--- Guest side: tell the host where we are looking.
--- Returns the number of sends that were accepted.
function Chan.sendUpstream(loc, rot)
    local pc = UE.GetPlayerController()
    if not UE.alive(pc) then return 0 end
    if not (loc and rot) then return 0 end

    local sent = 0
    for _ = 1, UPSTREAM_REPEATS do
        local ok = pcall(function()
            pc:ServerSetSpectatorLocation(
                { X = loc.X, Y = loc.Y, Z = loc.Z },
                UE.rotArg({ Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = UPSTREAM_MARK }))
        end)
        if ok then sent = sent + 1 end
    end

    if sent > 0 then
        stats.sent = stats.sent + sent
    else
        stats.failed = stats.failed + 1
        if not upWarned then
            upWarned = true
            Log.error("=====================================================")
            Log.error(" PlayerController:ServerSetSpectatorLocation would not")
            Log.error(" accept a call, so this guest cannot ask the host to")
            Log.error(" interact with anything. Picking things up will not work.")
            Log.error("")
            Log.error("   rt.funcs PlayerController spectator")
            Log.error("=====================================================")
        end
    end
    return sent
end

--- Host side: listen for it.
function Chan.installUpstreamReceiver()
    if upHooked or upHookFailed then return upHooked end

    local ok = pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ServerSetSpectatorLocation",
            function(ctx, locParam, rotParam)
                DevBridge.phase("hook ServerSetSpectatorLocation (rpcchan)")
                Log.guard("ServerSetSpectatorLocation hook", function()
                    if not (upstreamHandler or actionHandler) then return end

                    local function unwrap(p)
                        if p == nil then return nil end
                        if type(p) == "userdata" or type(p) == "table" then
                            local got, v = pcall(function() return p:get() end)
                            if got then return v end
                        end
                        return p
                    end

                    local loc, rot = unwrap(locParam), unwrap(rotParam)
                    if not (loc and rot) then return end

                    -- The engine's own spectator updates are not ours.
                    local roll = UE.field(rot, "Roll")
                    if type(roll) ~= "number" then return end

                    -- A guest action (guestinput.lua): Roll = ACTION_BASE + code,
                    -- and the press's number in the fraction.
                    local off = roll - ACTION_BASE
                    local code = math.floor(off + 0.5)
                    local seq = math.floor((off - code) / ACTION_SEQ_STEP + 0.5) + ACTION_SEQ_MID
                    if code >= 1 and code <= ACTION_MAX and seq >= 0 and seq < ACTION_SEQ_MOD
                       and math.abs(off - code - (seq - ACTION_SEQ_MID) * ACTION_SEQ_STEP) <= ACTION_SEQ_TOL then
                        if not actionHandler then return end
                        local pc = unwrap(ctx)
                        local name = UE.valid(pc) and pc:GetFullName() or "?"
                        -- Copied out of the hook's parameters: those are only
                        -- valid while the RPC is being processed.
                        local l, r = UE.vec(loc), UE.rot(rot)
                        if not (l and r) then return end
                        local now = os.clock()
                        -- A later copy of a press already heard? (Every copy of
                        -- a press is the same bytes: the same number, the same aim.)
                        local id = ("%s#%d#%d#%.2f#%.2f#%.1f#%.1f#%.1f"):format(name, code, seq,
                            tonumber(r.Pitch) or 0, tonumber(r.Yaw) or 0, l.X, l.Y, l.Z)
                        local heard = not streams[code] and seenAction[id] or nil
                        -- The numbers come round every ACTION_SEQ_MOD presses. Thirty-
                        -- two clicks on one stack of bills inside ACTION_SEEN_FOR
                        -- (2.6 s at 80 ms) brought back a number already heard with
                        -- the same aim, and every click from then on was dropped as a
                        -- "copy" (user report, 1.9.6: fast money clicks lost). The
                        -- press right after the newest one acted on cannot be a copy
                        -- of anything still in flight: that press was never acted on
                        -- or held. Copies are a quarter of a second apart, so an
                        -- earlier sighting half a second old is the older press.
                        local st0 = newestSeq[name]
                        if heard and st0 and (seq - st0.seq) % ACTION_SEQ_MOD == 1 and (now - heard) >= COPY_GAP then
                            heard = nil
                            stats.wrapped = (stats.wrapped or 0) + 1
                        end
                        if heard and (now - heard) < ACTION_SEEN_FOR then
                            stats.copies = (stats.copies or 0) + 1
                            return
                        end
                        if not heard and not streams[code] then
                            if seenCount >= 256 then
                                seenCount = 0
                                for k, t in pairs(seenAction) do
                                    if (now - t) >= ACTION_SEEN_FOR then seenAction[k] = nil else seenCount = seenCount + 1 end
                                end
                            end
                            seenCount = seenCount + 1
                        end
                        if not streams[code] then seenAction[id] = now end
                        -- In the order pressed (see "IN THE ORDER THEY WERE
                        -- PRESSED"): acted on, held back, or dropped as old.
                        -- Names and numbers only: the controller is found
                        -- again by name when the press is acted on.
                        orderAction(name, { code = code, seq = seq, loc = l, rot = r,
                                            pcName = name ~= "?" and name or nil }, now)
                        return
                    end

                    -- The pre-1.7.0 single "interact" packet (Roll 77.25) is no
                    -- longer acted on: it ran a trace and called into Blueprint
                    -- from inside this hook, and guestinput.lua replaces it.
                    if true then return end

                    -- Unreliable, sent in triplicate. One interaction.
                    local now = os.clock()
                    if (now - lastUpstream) < COLLAPSE then return end
                    lastUpstream = now

                    stats.received = stats.received + 1
                    upstreamHandler(unwrap(ctx), loc, rot)
                end)
            end)
    end)

    if ok then
        upHooked = true
        Log.info("rpc channel: listening for guest interactions on " ..
                 "PlayerController::ServerSetSpectatorLocation")
    else
        upHookFailed = true
        Log.error("could not hook ServerSetSpectatorLocation - guests will not " ..
                  "be able to interact with anything")
    end
    return upHooked
end

function Chan.onUpstream(fn) upstreamHandler = fn end

--- One copy of a press, from its numbers: fresh tables each time.
local function sendCopy(pc, p)
    -- Through UE.rotArg: a rotator built as { Pitch = .. } reaches the engine
    -- with pitch 0 on this build (ue.lua), and every action arrived on the
    -- host looking level until it did.
    return (pcall(function()
        pc:ServerSetSpectatorLocation({ X = p.x, Y = p.y, Z = p.z },
                                      UE.rotArg({ Pitch = p.pitch, Yaw = p.yaw, Roll = p.roll }))
    end))
end

--- Guest side: one action (guestinput.lua) and the camera it was aimed from.
--- The first copy goes now, the others from pump() in later frames. Returns
--- the number of sends accepted now (1, or 0). `once`: no other copies - for
--- a value sent again and again anyway (a drag's camera, thirty a second:
--- the next one is on its way before a second copy of this one would be).
function Chan.sendAction(code, loc, rot, once)
    local pc = UE.GetPlayerController()
    if not UE.alive(pc) or not (loc and rot) then return 0 end
    if code < 1 or code > ACTION_MAX then return 0 end
    once = once or streams[code] == true
    if not once then actionSeq = (actionSeq + 1) % ACTION_SEQ_MOD end
    local p = { x = loc.X, y = loc.Y, z = loc.Z, pitch = rot.Pitch, yaw = rot.Yaw,
                roll = ACTION_BASE + code + (actionSeq - ACTION_SEQ_MID) * ACTION_SEQ_STEP }
    if not sendCopy(pc, p) then
        -- Its number back: a number never sent is a gap the host would wait
        -- HOLD_FOR on before the next press (see "IN THE ORDER THEY WERE PRESSED").
        if not once then actionSeq = (actionSeq - 1) % ACTION_SEQ_MOD end
        stats.failed = stats.failed + 1
        return 0
    end
    stats.sent = stats.sent + 1
    if not once and #resends < RESENDS_MAX then
        p.left, p.next = #ACTION_AGAIN, os.clock() + ACTION_AGAIN[1]
        resends[#resends + 1] = p
    end
    return 1
end

--- Guest: the copies that are due. One copy of a press a call, so that two
--- never leave in the same frame.
local function sendDue()
    local pc = UE.GetPlayerController()
    -- No controller (the session ended, the world is changing): nothing to
    -- send them through, and they would be stale by the time there is.
    if not UE.alive(pc) then resends = {} return end
    local now, keep = os.clock(), {}
    for _, p in ipairs(resends) do
        if now >= p.next then
            if sendCopy(pc, p) then stats.sent = stats.sent + 1 end
            p.left = p.left - 1
            p.next = now + (ACTION_AGAIN[#ACTION_AGAIN - p.left + 1] or ACTION_AGAIN[#ACTION_AGAIN])
        end
        if p.left > 0 then keep[#keep + 1] = p end
    end
    resends = keep
end

--- Guest: the number the last press was sent under (carrysync.lua waits for
--- the host's answer to it).
function Chan.lastActionSeq() return actionSeq end

--- Host side: function(pc, code, loc, rot, seq) for each guest action.
function Chan.onAction(fn) actionHandler = fn end

--- Is anything queued for pump()? (main.lua's fast loop: nothing to do, no work.)
--- (A press held back for the one before it counts: its wait ends between ticks.)
function Chan.hasWork() return #inbox > 0 or #actionInbox > 0 or #resends > 0 or anyHeld() end

--- Tests: the copies of presses still to send; forget what was heard; what
--- the host holds back for a guest (by controller name).
function Chan._resends() return resends end
function Chan._queue(msgType, fields) inbox[#inbox + 1] = { msgType, fields } end   -- tests
function Chan._forgetActions() seenAction, seenCount, resends, newestSeq = {}, 0, {}, {} end
function Chan._held(name) local st = newestSeq[name] return st and st.held or {} end

--- Deliver everything the hooks queued. Game thread, from the mod's tick -
--- never from inside a hook (see the note above dispatch()).
--- What a call did not get to goes back in front of what came meanwhile.
local function keepRest(batch, from, newer)
    local rest = {}
    for k = from, #batch do rest[#rest + 1] = batch[k] end
    for _, m in ipairs(newer) do rest[#rest + 1] = m end
    return rest
end

local PUMP_US = 1000          -- a call's share of the frame (budget.lua)

function Chan.pump()
    -- MEASURED (live, 4 Dec 2026, rt.prof on the host): 2.4 ms a call on
    -- average, 9.8 ms at most - a whole batch handled in one frame. Now the
    -- messages go in order until the frame's share is used (at least one of
    -- each kind), and the rest come first next frame.
    local over = Budget.over(PUMP_US)
    if #resends > 0 then sendDue() end
    releaseDue(os.clock())
    if #inbox > 0 then
        local batch = inbox
        inbox = {}
        local i = 1
        while i <= #batch do
            deliver(batch[i][1], batch[i][2])
            if i < #batch and over() then break end
            i = i + 1
        end
        if i < #batch then inbox = keepRest(batch, i + 1, inbox) end
    end
    if #actionInbox > 0 then
        local batch = actionInbox
        actionInbox = {}
        local i = 1
        while i <= #batch do
            local a = batch[i]
            -- Re-resolve the controller by name: never hold an engine object
            -- across frames (PROJECT.md 5).
            local pc = nil
            if a.pcName then
                for _, c in ipairs(UE.GetAllPlayerControllers()) do
                    if UE.alive(c) and c:GetFullName() == a.pcName then pc = c break end
                end
            end
            if pc and actionHandler then actionHandler(pc, a.code, a.loc, a.rot, a.seq) end
            if i < #batch and over() then break end
            i = i + 1
        end
        if i < #batch then actionInbox = keepRest(batch, i + 1, actionInbox) end
    end
end

--------------------------------------------------------------------------

--- Register a handler. Same shape as P2P.on, so sync.lua can feed both.
function Chan.on(msgType, fn)
    handlers[msgType] = fn
end

function Chan.stats()
    return { sent = stats.sent, failed = stats.failed, received = stats.received,
             copies = stats.copies or 0, stale = stats.stale or 0, held = stats.held or 0,
             late = stats.late or 0, gaveUp = stats.gaveUp or 0, listening = hooked }
end

--- Is there anybody to send to? The gate sync.lua needs, and deliberately not
--- "is a transport configured" - this channel needs no configuration at all,
--- it needs a connection, and a connected guest IS the connection.
function Chan.isReady()
    if not UE.IsServer() then return hooked end
    for _, pc in ipairs(UE.GetAllPlayerControllers() or {}) do
        if UE.alive(pc) and not UE.IsLocalController(pc) then return true end
    end
    return false
end

return Chan
