--[[
    Rewind Together - a guest's things where the host has them (the ghost check)

    REPORTED (live, 4 Dec 2026, 1.9.6, the friend on a guest): "he's seeing
    stuff where it isn't". Several causes were found and fixed at their
    source (replication.lua's movement flags, thrown.lua's bought boxes,
    propsmooth.lua's glides), but a ghost is what is left over when any one
    of them - or one not found yet - goes wrong. So the guest also checks,
    slowly and cheaply, every PickupActor against what the host last said
    about it. Numbers only: nothing is sent, nothing is held across frames
    (each slice lists the things again), and each thing costs a few property
    reads.

    What the host last said is on the guest's copy already:
      - ReplicatedMovement.Location: where the host's last update put it.
        A copy more than FAR from that, at rest here, not attached, not being
        glided (propsmooth) or thrown by this guest (carrysync): put where
        the host has it (the engine's own OnRep_ReplicatedMovement).
      - AttachmentReplication.AttachParent: the host has it in a hand or a
        basket. A copy that is attached to nothing here is a ghost of it:
        hidden here, and shown again once the host lets go.
      - Role: a copy the guest's own game made (its Role here is Authority)
        exists on no other screen. Seen on two rounds running: hidden, its
        collision off - not destroyed, so a wrong guess costs nothing.
    Each of those needs two looks in a row, a round apart, before anything
    is done.
]]

local Log = require("log")
local UE  = require("ue")
local Budget = require("budget")

local Reconcile = {}

local CLASS      = "PickupActor_C"
local SLICE      = 40        -- things per look
local EVERY      = 0.5       -- s between looks: ~500 things in ~6 s
local FAR        = 60.0      -- cm from the host's place
local LOOK_US    = 1000      -- a look's share of the frame
-- Not these: money is tillmoney.lua's (a guest's own bills stand in for the
-- host's until they arrive), the return desk's tape case is mirror.lua's.
local EXEMPT     = { videotape_FullDetail_C = true }
local function exempt(cls) return cls == nil or EXEMPT[cls] or cls:find("Money", 1, true) ~= nil end

local cursor, nextLook = 1, 0
local cut = false            -- the last look stopped inside its slice
local suspect = {}           -- path -> { kind = "far" | "held" | "own", n = looks }
local hiddenByUs = {}        -- path -> kind (shown again when that no longer holds)
local said = {}
local stats = { looks = 0, moved = 0, hidden = 0, shown = 0 }

local function vec3(v)
    local x, y, z = nil, nil, nil
    pcall(function() x, y, z = v.X, v.Y, v.Z end)
    if type(x) == "number" then return x, y, z end
    return nil
end

local function gliding(path)
    local ok, t = pcall(function() return require("propsmooth")._tracked() end)
    local st = ok and t and t[path] or nil
    return st ~= nil and (st.gliding or st.held)
end

--- What is wrong with this copy, if anything: "far", "held", "own" or nil.
local function verdict(a, root)
    local role = tonumber(UE.TryGet(a, "Role"))
    -- Authority here and not from the level (a level's own tapes that the
    -- host's sweep made replicate keep the role they loaded with).
    if role == UE.ROLE_AUTHORITY then
        if UE.TryGet(a, "bNetStartup") == true then return nil end
        return "own"
    end
    if role ~= UE.ROLE_SIMULATED then return nil end
    local localParent = UE.TryGet(root, "AttachParent")
    if UE.valid(localParent) then return nil end              -- what holds it moves it
    local ar = UE.TryGet(a, "AttachmentReplication")
    local hostParent = ar and UE.field(ar, "AttachParent") or nil
    if UE.valid(hostParent) then return "held" end
    if UE.TryGet(a, "bReplicateMovement") ~= true then return nil end   -- replication.lua's
    local rm = UE.TryGet(a, "ReplicatedMovement")
    local hx, hy, hz = vec3(rm and UE.field(rm, "Location"))
    if not hx or (hx == 0 and hy == 0 and hz == 0) then return nil end
    local x, y, z = vec3(UE.TryGet(root, "RelativeLocation"))
    if not x then return nil end
    local dx, dy, dz = x - hx, y - hy, z - hz
    if dx * dx + dy * dy + dz * dz > FAR * FAR then return "far" end
    return nil
end

local function hide(a, on)
    pcall(function() a:SetActorHiddenInGame(on) end)
    pcall(function() a:SetActorEnableCollision(not on) end)
end

local function note(kind, cls)
    if said[kind] then return end
    said[kind] = true
    local what = { far = "was somewhere else than on the host - put where the host has it",
                   held = "lay here while the host has it in a hand or a basket - hidden until it is let go",
                   own = "existed only in this game (nothing like it on the host) - hidden" }
    Log.info("ghosts: a %s %s", tostring(cls), what[kind] or kind)
end

local function look(a, now)
    if not UE.valid(a) then return end
    local path = UE.pathOf(a)
    if not path then return end
    local cls = UE.ClassNameOf(a)
    if exempt(cls) then return end
    local root = UE.TryGet(a, "RootComponent")
    if not UE.valid(root) then return end
    local mine = hiddenByUs[path]
    if UE.TryGet(a, "bHidden") == true and not mine then suspect[path] = nil return end
    if gliding(path) then suspect[path] = nil return end
    local v = verdict(a, root)
    if mine then
        -- Hidden by this check: shown again when that is no longer so.
        if v ~= mine then
            hiddenByUs[path] = nil
            hide(a, false)
            stats.shown = stats.shown + 1
        end
        return
    end
    if not v then suspect[path] = nil return end
    local s = suspect[path]
    if not s or s.kind ~= v then suspect[path] = { kind = v, n = 1 } return end
    s.n = s.n + 1
    if s.n < 2 then return end
    suspect[path] = nil
    if v == "far" then
        if pcall(function() a:OnRep_ReplicatedMovement() end) then
            stats.moved = stats.moved + 1
            note(v, cls)
        end
    else
        hiddenByUs[path] = v
        hide(a, true)
        stats.hidden = stats.hidden + 1
        note(v, cls)
    end
end

--- Guest, from main.lua's tick.
function Reconcile.tickGuest(now)
    if not UE.IsClient() or now < nextLook then return end
    nextLook = now + EVERY
    -- This guest's own throw in flight moves things the host has not moved yet.
    local ok, busy = pcall(function() return require("carrysync").busy() end)
    if ok and busy then return end
    local list = UE.findAll(CLASS) or {}
    if cursor > #list then cursor = 1 end
    local last = math.min(#list, cursor + SLICE - 1)
    -- And never more than a share of the frame (budget.lua): what is left
    -- of the slice is the next look's.
    local over = Budget.over(LOOK_US)
    local i = cursor
    while i <= last do
        look(list[i], now)
        i = i + 1
        if over() then break end
    end
    cursor = i
    cut = i <= last
    if cut then nextLook = now end                -- the rest of this slice next tick
    stats.looks = stats.looks + 1
end

--- Fill phase (sched.lua): only while a slice is open.
function Reconcile.busy() return cut end

function Reconcile.reset()
    cut = false
    cursor, nextLook, suspect, hiddenByUs, said = 1, 0, {}, {}, {}
end

function Reconcile.report()
    local n = 0
    for _ in pairs(hiddenByUs) do n = n + 1 end
    return { ("Ghost check (guest): %d put where the host has them, %d hidden (%d hidden now), %d shown again"):format(
        stats.moved, stats.hidden, n, stats.shown) }
end

Reconcile._stats = function() return stats end

return Reconcile
