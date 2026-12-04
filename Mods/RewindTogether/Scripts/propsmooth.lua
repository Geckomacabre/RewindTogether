--[[
    Rewind Together - things the host moves glide on a guest's screen too

    REPORTED (live, 3 Dec 2026, the player on a guest): "when they place tapes
    and other stuff down its still laggy" - a customer laying things on the
    counter, and each scanned thing sliding to the bag.

    MEASURED, both games recorded every frame (01:25-01:27, 3 Dec): on the
    host each placed thing moved every 11-13 ms; on the guest every 112-123
    ms (p90 ~330 ms), in 5-9 jumps of more than 25 cm each. A prop reaches a
    guest ten times a second at most (Config.PropNetUpdateFrequency), and
    the engine draws a replicated prop where its last update put it - it
    smooths characters, never props. Sending it more often from the host
    (machines.lua) needs the host's own glide to be found, and the customer's
    drop (BTTask_DropProductAtCheckOut) was not: a probe on PickupActor's
    "Move object to locations" saw 0 calls through four placings (01:27).
    The guest's side does not depend on finding it.

    MEASURED (01:27:15, the host's recording): a placing is a glide of about
    0.45 s from the customer's basket up onto the counter, and a scan one of
    about 0.65 s to the bag; the basket is 1.6 m from the checkout. So the
    things in a basket by a checkout are followed while the basket still
    holds them (one read a frame: still attached?), and glided from their
    first update after it lets go.

    So the guest draws the glide itself. When an update from the host moves
    a thing, the guest moves it from where it is on the screen to where the
    host said, at the frame rate, over the time the updates actually come
    apart - so it arrives as the next update does, about one update behind
    the host, and ends exactly where the host's last update put it. It snaps,
    with no glide, when the thing jumped more than SNAP (put somewhere else),
    when it is attached to something (a hand, a basket, a socket - the thing
    it is attached to moves it), and when the guest's own game is moving it
    (its own timeline playing, or a throw of the guest's in flight).

    HOW, MEASURED in this UE4SS build (3 Dec, on the guest):
      - Writing the root's RelativeLocation property moves nothing on the
        screen by itself; SetAbsolute(false, false, false) after it - three
        bools, no struct argument (which UE4SS leaks a little of, ue.lua) -
        puts the root and the mesh there (mesh z 72.0 -> 72.5 -> 72.0 back).
        A PickupActor's root is a plain DefaultSceneRoot with the mesh under
        it (thrown.lua), and nothing on a guest writes it but the host's
        updates - which this never fights: an update lands, the next frame
        reads it as the new end of the glide.
      - Which things: 490 PickupActors in the store, 358 loose within 15 m of
        the guest (shelved tapes are not attached to their shelf) - reading
        all of them is 14 ms, a frame and a half. One sphere query around
        each place things glide (the checkouts, the return desk, the other
        players) finds the few that matter in well under a millisecond, a
        few times a second.
      - Reading one thing (found by its path, its root, where it is) costs
        about 33 us, so a frame does the moving ones first and stops at
        FRAME_BUDGET.
    Nothing here holds an object across frames (PROJECT.md 5): each frame
    finds each thing again by its path; only numbers are kept.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")

local PropSmooth = {}

local SPHERES_EVERY = 0.5     -- s: look again for things near the places they glide
local MACHINE_REACH = 300.0   -- cm around a checkout or the return desk
local PLAYER_REACH  = 250.0   -- cm around another player (what they put down)
local VIEW_RANGE    = 1500.0  -- cm: places farther from the guest's view are not looked at
local SNAP          = 200.0   -- cm: a jump this long is a thing put somewhere else
local MOVED         = 0.05    -- cm: closer than this to what was drawn is no update
local GAP_MIN, GAP_MAX = 0.016, 0.25  -- s: the time one glide step takes, measured, capped
local GAP_FIRST     = 0.1     -- s: before any gap is measured (props: 10 updates a second)
local FRAME_EVERY   = 0.004   -- s: the frame hook runs once a frame, whichever pawn ticks
local FRAME_BUDGET  = 800     -- us of a frame for this; the rest waits a frame
local MAX_TRACKED   = 48
local PLAYER_MAX    = 12      -- of those, near another player (shelved tapes are loose: 358 within 15 m)
local SPHERE_OP     = "finding the things near the checkouts (guest)"
local OWN_FOR       = 0.3     -- s a thing the guest's own game moves is left alone

--[[
    1.9.7: A REAL CONNECTION. REPORTED (live, 4 Dec 2026, 1.9.6, the friend on
    a guest over the internet): "when things get placed on the counter it's
    still laggy". 1.9.6 glided each step over the average gap between updates
    and stopped dead at each one: with 30-60 ms of jitter every late update
    left the thing standing still until it came, then hurried it on - a
    stutter at every other step.

    Now a jitter buffer. Each update is kept with the time it arrived; the
    thing is drawn where the updates say it was a little in the past - the
    average gap plus two of its deviations, measured from the updates
    themselves (for all things: the deviation is the connection's) - so the
    next update is nearly always in before it is needed. It never goes past
    the last update (no guessing ahead, so no overshoot to come back from).
    When no update has come for longer than the gaps ever are, the thing has
    come to rest: what is left of the glide plays SETTLE_RATE times as fast
    and it ends exactly where the host's last update put it.
]]
local SETTLE_RATE   = 4.0     -- how much faster the rest of a glide plays once the thing is at rest
local MAX_BEHIND    = 0.35    -- s: further behind the last update than this, it plays twice as fast
local DELAY_MIN, DELAY_MAX = 0.04, 0.30
local KEEP          = 8       -- updates kept per thing
local net = { mean = GAP_FIRST, dev = 0.02, n = 0 }

local FRAME_HOOK = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:ReceiveTick"
local PICKUP     = "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C"
local KSL        = "/Script/Engine.Default__KismetSystemLibrary"
local OWN_TIMELINES = { "Timeline Move Animation", "Timeline Move Animations", "Timeline Move Object to Player Hand" }
local MACHINES   = { "CheckOut_C", "Return_C" }
-- Not these: the return desk's tape case (a PickupActor) is placed by
-- mirror.lua - its own animations on this screen, its tape put where the
-- host's is - and a glide of its root under that is a second hand on it.
local NOT_THESE  = { videotape_FullDetail_C = true }
-- Only the till's counter is for scanning (forCounter).
local COUNTER    = "CheckOut_C"
local OBJECT_TYPES = { 0, 1, 2, 3, 4, 5 }   -- static, dynamic, pawn, physics body, vehicle, destructible

local cfg = nil
-- path -> { x,y,z, p,yw,r  (drawn), tx,ty,tz, tp,tyw,tr (the host's latest),
--           sx,sy,sz, sp,syw,sr (where the glide step started), t0, dur,
--           gliding, held, byPlayer, lastUpd, gap, ownUntil, seen }
local tracked, count, playerCount = {}, 0, 0
local order = {}              -- the paths, the gliding ones looked at first
local nextSpheres, lastFrame, lastFrameWall = 0, -1, 0
local hooked, hookNext = nil, 0
local stats = { glides = 0, steps = 0, snaps = 0, attached = 0, own = 0, frames = 0,
                maxFrameMs = 0, sumUs = 0, overBudget = 0, found = 0, spheres = 0 }

-- os.clock() resolves a millisecond on Windows - the whole budget. The
-- performance counter in microseconds (RewindNative, through prof.lua) when
-- it is there.
local function us() return require("prof").clock() end

function PropSmooth.init(config) cfg = config end

local function on()
    return not (cfg and cfg.SmoothProps == false) and PropSmooth._on ~= false
end

local function vec(v)
    if v == nil then return nil end
    local ok, x, y, z = pcall(function() return v.X, v.Y, v.Z end)
    if ok and type(x) == "number" then return x, y, z end
    return nil
end

local function rot(v)
    local r = v and UE.rot(v)
    if r then return r.Pitch or 0, r.Yaw or 0, r.Roll or 0 end
    return 0, 0, 0
end

local function wrap(a) return (a + 180.0) % 360.0 - 180.0 end
local function lerpAngle(a, b, t) return a + wrap(b - a) * t end

local function attached(root)
    local p = UE.TryGet(root, "AttachParent")
    return UE.valid(p)
end

--- Is the guest's own game moving it? (A glide its own game started - the
--- guest's own scan, say - or a throw of the guest's in flight.)
local function ownMove(a)
    local ok, busy = pcall(function() return require("carrysync").busy() end)
    if ok and busy then return true end
    for _, name in ipairs(OWN_TIMELINES) do
        local tl = UE.TryGet(a, name)
        if UE.valid(tl) then
            local ok2, playing = pcall(function() return tl:IsPlaying() end)
            if ok2 and playing == true then return true end
        end
    end
    return false
end

--[[
    A CUSTOMER'S THINGS ON THE COUNTER ARE FOR SCANNING, NOT FOR TAKING.
    MEASURED (01:51, 3 Dec, the player's own clicks at the till): each click
    on a thing on the counter put it in the guest's hand for 100-190 ms (63
    cm away), then the host's state put it back - on the host it never left
    the counter, it was scanned. PickupActor's Pickup (@869-@937) tells the
    checkout first (Pick Up Interface Event Triggered - the scan), then picks
    the thing up only if "can be Interact with" AND "can be Pick Up". Read on
    both games (01:53:44-48, every thing on the counter, 4-5 a game): "can
    be Pick Up" false on the host, true on the guest - the customer's drop
    sets it on the host and it does not travel. So on a guest a thing that
    comes out of a customer's basket, or that the host glides, by a checkout
    gets it off too.
]]
local NO_PICKUP = "can be Pick Up"
local function forCounter(a, st)
    if st.byPlayer or st.counter or not st.atTill then return end
    st.counter = true
    if UE.TryGet(a, NO_PICKUP) == true then
        UE.TrySet(a, NO_PICKUP, false)
        stats.counter = (stats.counter or 0) + 1
    end
end

local function forget(path)
    local st = tracked[path]
    if st then
        tracked[path], count = nil, count - 1
        if st.byPlayer then playerCount = playerCount - 1 end
    end
end

--- Follow one more thing. A thing near another player gives way: at most
--- PLAYER_MAX of those, and one at rest is let go to make room for a thing
--- by a machine.
local function track(path, x, y, z, p, yw, r, now, held, byPlayer)
    if tracked[path] then return tracked[path] end
    if byPlayer and playerCount >= PLAYER_MAX then return nil end
    if count >= MAX_TRACKED then
        if byPlayer then return nil end
        for other, st in pairs(tracked) do
            if st.byPlayer and not st.gliding then forget(other) break end
        end
        if count >= MAX_TRACKED then return nil end
    end
    local st = { x = x, y = y, z = z, p = p, yw = yw, r = r,
                 tx = x, ty = y, tz = z, tp = p, tyw = yw, tr = r,
                 gliding = false, held = held == true, byPlayer = byPlayer == true,
                 lastUpd = -1e9, ownUntil = -1e9, seen = now, extra = 0 }
    tracked[path] = st
    count = count + 1
    if st.byPlayer then playerCount = playerCount + 1 end
    order[#order + 1] = path
    return st
end

local function put(root, x, y, z, p, yw, r)
    UE.TrySet(root, "RelativeLocation", { X = x, Y = y, Z = z })
    UE.TrySet(root, "RelativeRotation", { Pitch = p, Yaw = yw, Roll = r })
    pcall(function() root:SetAbsolute(false, false, false) end)
end

local function clamp(v, lo, hi) if v < lo then return lo elseif v > hi then return hi end return v end

--- The gaps between one thing's updates while it moves: the connection's.
local function noteGap(gap)
    if gap <= 0 or gap > 0.4 then return end
    net.n = net.n + 1
    local err = gap - net.mean
    net.mean = clamp(net.mean + err * 0.125, GAP_MIN, GAP_MAX)
    net.dev = clamp(net.dev + (math.abs(err) - net.dev) * 0.25, 0.0, 0.2)
end
local function delay() return clamp(net.mean + 2.0 * net.dev, DELAY_MIN, DELAY_MAX) end
local function restAfter() return net.mean + 3.0 * net.dev + 0.03 end

--- A thing the host put away, out of the guest's hands: no longer drawn here.
local function stopFollowing(path, st, why)
    stats[why] = (stats[why] or 0) + 1
    forget(path)
end

--- One thing, one frame. Returns false when it is no longer followed.
local function step(path, st, now)
    -- valid, not alive: a frame's look must stay cheap, and a thing being
    -- destroyed is still whole until it is collected - which StaticFindObject
    -- would not find. Writing its root's properties is no call into it.
    local a = StaticFindObject(path)
    if not UE.valid(a) then forget(path) return false end
    local root = UE.TryGet(a, "RootComponent")
    if not UE.valid(root) then forget(path) return false end
    -- GHOSTS (1.9.7). The host hid it (rented, sold, bagged): a glide must
    -- not go on drawing it, nor leave it where the glide had got to.
    if UE.TryGet(a, "bHidden") == true then stopFollowing(path, st, "hidden") return false end
    local dt = clamp(now - (st.lastNow or now), 0.0, 0.1)
    st.lastNow = now
    if st.held or st.gliding then
        if attached(root) then
            -- In a basket or a hand (or taken into one mid-glide): what holds
            -- it moves it. Watched for the moment it lets go.
            if st.gliding then stats.attached = stats.attached + 1 end
            st.held, st.gliding, st.q = true, false, nil
            return true
        end
    end
    local x, y, z = vec(UE.TryGet(root, "RelativeLocation"))
    if not x then return true end
    -- Out for rent, a tape waits at the world's origin on the host.
    if math.abs(x) < 1 and math.abs(y) < 1 and math.abs(z) < 1 then stopFollowing(path, st, "origin") return false end
    if st.held then
        -- Let go: from here on the updates are the host's glide. Where it is
        -- now is where it starts (where the basket held it on this screen).
        st.held = false
        st.x, st.y, st.z = x, y, z
        st.p, st.yw, st.r = rot(UE.TryGet(root, "RelativeRotation"))
        st.tx, st.ty, st.tz, st.tp, st.tyw, st.tr = st.x, st.y, st.z, st.p, st.yw, st.r
        st.lastUpd, st.q = now, nil
        stats.letGo = (stats.letGo or 0) + 1
        forCounter(a, st)
        return true
    end
    local dx, dy, dz = x - st.x, y - st.y, z - st.z
    if dx * dx + dy * dy + dz * dz > MOVED * MOVED then
        -- Not where it was drawn: an update from the host (or the guest's
        -- own game) moved it.
        local p, yw, r = rot(UE.TryGet(root, "RelativeRotation"))
        local jump = math.sqrt(dx * dx + dy * dy + dz * dz)
        local isHeld = attached(root)
        if now < st.ownUntil or jump > SNAP or isHeld or ownMove(a) then
            if isHeld then
                st.held = true
            elseif now >= st.ownUntil and jump <= SNAP then
                stats.own = stats.own + 1
                st.ownUntil = now + OWN_FOR
            elseif jump > SNAP then
                stats.snaps = stats.snaps + 1
            end
            st.x, st.y, st.z, st.p, st.yw, st.r = x, y, z, p, yw, r
            st.tx, st.ty, st.tz, st.tp, st.tyw, st.tr = x, y, z, p, yw, r
            st.gliding, st.lastUpd, st.q = false, now, nil
            return true
        end
        if st.gliding and st.q then
            noteGap(now - st.lastUpd)
        else
            -- A new glide, from where it is drawn: as if that had come one
            -- gap before this update.
            if not st.gliding then stats.glides = stats.glides + 1 end
            st.q = { { t = now - net.mean, x = st.x, y = st.y, z = st.z, p = st.p, yw = st.yw, r = st.r } }
            st.extra, st.rt = 0, nil
        end
        forCounter(a, st)
        local q = st.q
        -- Stamped when it came - but two that came close together (one held
        -- up, the next not) were sent a gap apart: drawn a gap apart too, or
        -- the thing would dart between them.
        local at = math.max(now, q[#q].t + 0.6 * net.mean)
        q[#q + 1] = { t = at, x = x, y = y, z = z, p = p, yw = yw, r = r }
        if #q > KEEP then table.remove(q, 1) end
        st.tx, st.ty, st.tz, st.tp, st.tyw, st.tr = x, y, z, p, yw, r
        st.lastUpd, st.gliding = now, true
        stats.steps = stats.steps + 1
    end
    if st.gliding and st.q then
        local q = st.q
        local last = q[#q]
        local resting = now - st.lastUpd > restAfter()
        -- The play head: where the updates said it was, a buffer's worth ago.
        if resting then
            st.extra = st.extra + dt * (SETTLE_RATE - 1.0)
        elseif now - delay() + st.extra < last.t - MAX_BEHIND then
            st.extra = st.extra + dt                     -- far behind: twice as fast
        elseif st.extra > 0 then
            st.extra = math.max(0.0, st.extra - dt * 0.25)   -- ahead after a settle: a little slower, never back
        end
        -- Never back: the buffer grows when the gaps do, and a play head
        -- that followed it back would draw the thing going backwards.
        local rt = math.max(now - delay() + st.extra, (st.rt or -1e9) + dt * 0.5)
        st.rt = rt
        if rt >= last.t then
            st.x, st.y, st.z, st.p, st.yw, st.r = last.x, last.y, last.z, last.p, last.yw, last.r
            if resting then
                -- At rest: exactly where the host's last update put it.
                st.gliding, st.q = false, nil
                stats.settles = (stats.settles or 0) + 1
            else
                stats.waits = (stats.waits or 0) + 1     -- the buffer ran dry: it waits, it does not guess
            end
        else
            local i = 1
            while i < #q and q[i + 1].t <= rt do i = i + 1 end
            local A, B = q[i], q[i + 1] or q[i]
            local t = 0.0
            if B ~= A and B.t > A.t then t = clamp((rt - A.t) / (B.t - A.t), 0.0, 1.0) end
            if rt < A.t then t = 0.0 end
            st.x = A.x + (B.x - A.x) * t
            st.y = A.y + (B.y - A.y) * t
            st.z = A.z + (B.z - A.z) * t
            st.p = lerpAngle(A.p, B.p, t)
            st.yw = lerpAngle(A.yw, B.yw, t)
            st.r = lerpAngle(A.r, B.r, t)
            -- What is behind the play head is done with.
            for _ = 2, i do table.remove(q, 1) end
        end
        put(root, st.x, st.y, st.z, st.p, st.yw, st.r)
    end
    return true
end

function PropSmooth._frame(now)
    now = now or os.clock()
    if count == 0 or not on() then return end
    if now - lastFrame < FRAME_EVERY then return end
    lastFrame, lastFrameWall = now, os.clock()
    stats.frames = stats.frames + 1
    local t0 = us()
    -- The gliding ones first; the others while the frame's share lasts -
    -- and the ones that did not get a look go first next frame.
    local glided, skipped, looked = {}, {}, {}
    for _, path in ipairs(order) do
        local st = tracked[path]
        if st and st.gliding then
            if step(path, st, now) then glided[#glided + 1] = path end
        end
    end
    local over = false
    for _, path in ipairs(order) do
        local st = tracked[path]
        if st and not st.gliding then
            if over or us() - t0 > FRAME_BUDGET then
                over = true
                skipped[#skipped + 1] = path
            elseif step(path, st, now) then
                looked[#looked + 1] = path
            end
        end
    end
    if over then stats.overBudget = stats.overBudget + 1 end
    local keep = glided
    for _, path in ipairs(skipped) do keep[#keep + 1] = path end
    for _, path in ipairs(looked) do keep[#keep + 1] = path end
    order = keep
    local spent = us() - t0
    stats.sumUs = stats.sumUs + spent
    if spent / 1000 > stats.maxFrameMs then stats.maxFrameMs = spent / 1000 end
end

--- Everything mid-glide to where the host's last update put it (switching off).
function PropSmooth._settle()
    for path, st in pairs(tracked) do
        if st.gliding then
            pcall(function()
                local a = StaticFindObject(path)
                local root = UE.valid(a) and UE.TryGet(a, "RootComponent") or nil
                if UE.valid(root) and not attached(root) then
                    put(root, st.tx, st.ty, st.tz, st.tp, st.tyw, st.tr)
                end
            end)
        end
    end
    tracked, count, playerCount, order = {}, 0, 0, {}
end

local function hookFrames(now)
    if now < hookNext then return end
    hookNext = now + 5.0
    local f = StaticFindObject(FRAME_HOOK)
    local addr = nil
    if UE.valid(f) then pcall(function() addr = f:GetAddress() end) end
    if not addr or addr == hooked then return end
    local ok = pcall(function()
        RegisterHook(FRAME_HOOK, function()
            if count == 0 then return end
            local okF, err = pcall(PropSmooth._frame, us() / 1e6)
            if not okF then
                PropSmooth._on = false
                PropSmooth._settle()
                Log.warn("props gliding on this screen switched off after an error: %s", tostring(err))
            end
        end)
    end)
    if ok then hooked = addr end
end

--- The things near one place: one engine query.
local function near(ks, cls, ctx, x, y, z, reach, now, found, byPlayer, atTill)
    local out = {}
    Safety.guard(SPHERE_OP, function()
        ks:SphereOverlapActors(ctx, { X = x, Y = y, Z = z }, reach, OBJECT_TYPES, cls, {}, out)
    end)
    stats.spheres = stats.spheres + 1
    local list = {}
    pcall(function()
        for i = 1, #out do
            local o = out[i]
            pcall(function() o = o:get() end)
            list[#list + 1] = o
        end
    end)
    UE.releaseOut(out)
    for _, a in ipairs(list) do
        if UE.alive(a) and UE.TryGet(a, "bHidden") ~= true and not NOT_THESE[UE.ClassNameOf(a) or ""] then
            local root = UE.TryGet(a, "RootComponent")
            -- Held: in a basket by the checkout (or another player's hand) -
            -- followed for the moment it is let go. Not what the guest holds.
            local held = UE.valid(root) and attached(root)
            local mine = false
            if held then
                pcall(function() mine = UE.sameObject(UE.TryGet(root, "AttachParent"):GetOwner(), UE.GetPawn()) end)
            end
            if UE.valid(root) and not mine then
                local path = UE.pathOf(a)
                if path then
                    found[path] = true
                    local st = tracked[path]
                    if not st then
                        local ax, ay, az = vec(UE.TryGet(root, "RelativeLocation"))
                        if ax then
                            local p, yw, r = rot(UE.TryGet(root, "RelativeRotation"))
                            st = track(path, ax, ay, az, p, yw, r, now, held, byPlayer)
                            if st then stats.found = stats.found + 1 end
                        end
                    end
                    if st then
                        st.seen = now
                        if atTill then st.atTill = true end
                    end
                end
            end
        end
    end
end

--- Guest, from main.lua's tick: where things glide, and what is there.
function PropSmooth.tickGuest(now)
    if not UE.IsClient() or not on() then return end
    hookFrames(now)
    -- The frame hook is a pawn's tick. Should it stop (a pawn gone, ticks
    -- switched off), a thing mid-glide would stay where the glide had got to
    -- - a ghost. This tick moves them on instead.
    if count > 0 and os.clock() - lastFrameWall > 0.15 then
        stats.fallback = (stats.fallback or 0) + 1
        local okF = pcall(PropSmooth._frame, us() / 1e6)
        if not okF then PropSmooth._on = false PropSmooth._settle() end
    end
    if now < nextSpheres then return end
    nextSpheres = now + SPHERES_EVERY
    local ks, cls = StaticFindObject(KSL), StaticFindObject(PICKUP)
    if not (UE.valid(ks) and UE.valid(cls)) then return end
    local pc = UE.GetPlayerController()
    local cam = UE.valid(pc) and UE.TryGet(pc, "PlayerCameraManager") or nil
    local cx, cy, cz = nil, nil, nil
    if UE.valid(cam) then pcall(function() cx, cy, cz = vec(cam:GetCameraLocation()) end) end
    if not cx then return end
    local found = {}
    local function at(actor, reach, atTill)
        local x, y, z = nil, nil, nil
        pcall(function() x, y, z = vec(actor:K2_GetActorLocation()) end)
        if not x then return end
        local dx, dy, dz = x - cx, y - cy, z - cz
        if dx * dx + dy * dy + dz * dz > VIEW_RANGE * VIEW_RANGE then return end
        near(ks, cls, actor, x, y, z, reach, now, found, reach == PLAYER_REACH, atTill)
    end
    for _, short in ipairs(MACHINES) do
        for _, m in ipairs(UE.findAll(short) or {}) do
            if UE.alive(m) then at(m, MACHINE_REACH, short == COUNTER) end
        end
    end
    local mine = UE.GetPawn()
    for _, p in ipairs(UE.findAll("Player_Character_C") or {}) do
        if UE.alive(p) and not UE.sameObject(p, mine) then at(p, PLAYER_REACH) end
    end
    -- What is no longer near any of those places, and not gliding, is let go.
    for path, st in pairs(tracked) do
        if not found[path] and not st.gliding then forget(path) end
    end
    local keep = {}
    for _, path in ipairs(order) do if tracked[path] then keep[#keep + 1] = path end end
    order = keep
end

function PropSmooth.reset()
    tracked, count, playerCount, order = {}, 0, 0, {}
    nextSpheres, lastFrame, lastFrameWall = 0, -1, 0
    net.mean, net.dev, net.n = GAP_FIRST, 0.02, 0
end

function PropSmooth.stats() return stats end
function PropSmooth.statusLines()
    return { ("props gliding on this screen: updates %.0f ms apart +/- %.0f ms, drawn %.0f ms behind; %d settled, %d waits; %d hidden, %d at the origin let go")
        :format(net.mean * 1000, net.dev * 1000, delay() * 1000, stats.settles or 0, stats.waits or 0, stats.hidden or 0, stats.origin or 0),
             ("props gliding on this screen: %d followed, %d glides (%d steps), %d let go (%d for scanning only), %d snapped, %d taken, %d own; a frame %.3f ms on average, %.2f ms at most, %d over budget")
        :format(count, stats.glides, stats.steps, stats.letGo or 0, stats.counter or 0, stats.snaps, stats.attached, stats.own,
                stats.frames > 0 and stats.sumUs / stats.frames / 1000 or 0, stats.maxFrameMs, stats.overBudget) }
end
PropSmooth._tracked = function() return tracked end
PropSmooth._track = track
PropSmooth._net = function() return net end

return PropSmooth
