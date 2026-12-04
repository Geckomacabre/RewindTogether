--[[
    Rewind Together - player roster and nametags

    Nametags use UTextRenderComponent rather than a UMG overlay. That matters:
    the game is a Shipping build, so the usual debug-draw and PrintString paths
    are compiled out and render nothing. TextRenderComponent is ordinary
    renderable geometry that survives Shipping, and this game already ships the
    distance-field font it needs (RR_RobotoDistanceField / M_Font_Roboto), so
    we know the asset chain is present rather than hoping.

    The tag is attached to the remote pawn and re-oriented toward the local
    camera each tick, which is cheap for the handful of players a store holds.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")

local Players = {}

-- Appears verbatim in rt.safety and in the "this crashed last time" message,
-- so it is written to be read by the person playing, not by a programmer.
local RISKY_OP = "creating a floating nametag (Config.ShowNametags)"

local cfg = nil
-- pawn full name -> { label = }. The tag component itself is never kept: it
-- dies with its pawn - which a guest's game destroys whenever the host walks
-- out of network range - so it is asked of the pawn, found this tick, each time.
local tags = {}
local roster = {}        -- playerState full name -> { name = , controller = }

local NAMETAG_HEIGHT = 105.0    -- just above the character's head

--------------------------------------------------------------------------
-- Roster
--------------------------------------------------------------------------

--- Every PlayerState the engine currently knows about, host and guests.
function Players.refreshRoster()
    roster = {}
    local states = UE.findAll("PlayerState")
    if not states then return roster end

    for _, ps in ipairs(states) do
        if UE.valid(ps) then
            -- PlayerNamePrivate is an FString, and on this build that arrives
            -- as userdata - so the old tostring() here put "FString: 000001305A..."
            -- in the roster, in rt.players, and above people's heads.
            local key = ps:GetFullName()
            roster[key] = { name = UE.PlayerNameOf(ps) or "Player" }
        end
    end
    return roster
end

function Players.list()
    local out = {}
    for _, entry in pairs(roster) do out[#out + 1] = entry.name end
    table.sort(out)
    return out
end

function Players.count()
    local n = 0
    for _ in pairs(roster) do n = n + 1 end
    return n
end

--- Put the player's Steam persona on their PlayerState so it shows up
--- everywhere the engine or the game surfaces a player name.
function Players.setLocalName(name)
    if not name or name == "" then return false end
    local pc = UE.GetPlayerController()
    if not UE.valid(pc) then return false end

    -- ServerChangeName is the engine's supported rename path and works from
    -- a client, so this is correct on both host and guest.
    local ok = UE.TryCall(pc, "ServerChangeName", name)
    if not ok then
        local ps = UE.TryGet(pc, "PlayerState")
        if UE.valid(ps) then
            UE.TrySet(ps, "PlayerNamePrivate", name)
        end
    end
    Log.info("player name set to %s", name)
    return true
end

--------------------------------------------------------------------------
-- Nametags
--------------------------------------------------------------------------

local textRenderClass = nil

local function getTextRenderClass()
    if textRenderClass == nil then
        textRenderClass = StaticFindObject("/Script/Engine.TextRenderComponent")
        if not UE.valid(textRenderClass) then
            Log.warn("TextRenderComponent class not found; nametags disabled")
            textRenderClass = false
        end
    end
    return textRenderClass or nil
end

local nametagsBlocked = false

--[[
    MAKING A TAG THAT CANNOT CRASH. MEASURED (a friend's guest log, 1.9.6):
    nametags were off after a crash; "rt.safety reset", and the next three
    tries failed at once - "Tried calling a member function but the UObject
    instance is nullptr ... in method 'RegisterComponent'" - and they were
    switched off again. StaticConstructObject (UE.NewComponent) had handed
    back a Lua object that passes UE.valid around a null UObject, and the
    hand-made RegisterComponent then called into it; the crash before was
    very likely the same construction on a pawn that was not ready.

    So:
      * the pawn must have been seen for TAG_SETTLE seconds, have begun play,
        not be going away, and have a registered RootComponent - before
        anything is constructed;
      * the tag is made with the pawn's own AddComponentByClass, the engine's
        path (Blueprint "Add Component"): construct, register and attach to
        the root in one engine call, nothing half-made handed to Lua. It is
        what bodies.lua already gives these very pawns their hair and glasses
        with (measured working on host and guest);
      * what comes back is used only if it answers IsRegistered() - a null
        UObject cannot;
      * a try that gets nothing waits longer each time (TAG_BACKOFF), per
        pawn, and gives up on that pawn after TAG_MAX_TRIES; it is not a Lua
        error, so it does not count towards switching nametags off - only a
        real error inside the guard does, and the breadcrumb stays around it.
]]
local TAG_SETTLE    = 2.0      -- s a pawn is seen before it gets a tag
local TAG_BACKOFF   = { 2, 5, 15, 30, 60 }   -- s before each next try on one pawn
local TAG_MAX_TRIES = #TAG_BACKOFF + 1
local tagTry = {}              -- pawn full name -> { seen, tries, nextAt }

--- Does this component answer as a live, registered one?
local function liveComponent(c)
    if not UE.valid(c) then return false end
    local ok, reg = pcall(function() return c:IsRegistered() end)
    return ok and reg == true
end

--- Is the pawn ready for a component of ours: begun play, not going away,
--- with a registered root? (Each read guarded: a pawn can be anything here.)
local function pawnReady(pawn)
    if not UE.alive(pawn) then return false end
    local okB, begun = pcall(function() return pawn:HasActorBegunPlay() end)
    if okB and begun ~= true then return false end
    local root = UE.TryGet(pawn, "RootComponent")
    return liveComponent(root)
end

local NAMETAG_AT = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                     Translation = { X = 0.0, Y = 0.0, Z = NAMETAG_HEIGHT },
                     Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }

local function makeTag(pawn, label)
    local cls = getTextRenderClass()
    if not cls then return nil end
    if not pawnReady(pawn) then return nil end

    -- The engine call behind a breadcrumb: if the process dies in here the
    -- next launch finds the crumb, switches nametags off and says so.
    local ran, comp = Safety.guard(RISKY_OP, function()
        local c = nil
        -- (bManualAttachment false: attached to the root at the transform;
        -- bDeferredFinish false: registered before it returns.)
        pcall(function() c = pawn:AddComponentByClass(cls, false, NAMETAG_AT, false) end)
        if not liveComponent(c) then return nil end
        return c
    end)

    if not ran then
        if not nametagsBlocked then
            nametagsBlocked = true
            Log.warn("nametags are off after an earlier crash (rt.safety) - " ..
                     "everything else is unaffected")
        end
        return nil
    end
    if not liveComponent(comp) then
        Log.debug("could not make a nametag on this pawn (will try again later)")
        return nil
    end

    -- Appearance, one call at a time, so a call this build does not have
    -- cannot silently skip the ones after it.
    local function step(name, fn)
        if not pcall(fn) then Log.debug("nametag: %s is not callable here", name) end
    end
    step("K2_SetRelativeLocation", function()
        UE.withHit(function(hit)
            comp:K2_SetRelativeLocation({ X = 0, Y = 0, Z = NAMETAG_HEIGHT }, false, hit, false)
        end)
    end)
    step("SetHorizontalAlignment", function() comp:SetHorizontalAlignment(1) end)  -- EHTA_Center
    step("SetVerticalAlignment",   function() comp:SetVerticalAlignment(0) end)    -- EVRTA_TextTop
    step("SetWorldSize",           function() comp:SetWorldSize(18.0) end)
    step("SetTextRenderColor",     function()
        comp:SetTextRenderColor({ R = 255, G = 245, B = 200, A = 255 })
    end)
    step("SetText",                function() comp:SetText(label) end)

    return comp
end

--- The nametag on this pawn, for this tick, or nil: the pawn's own
--- TextRenderComponent (players never have one of their own). The second
--- result is false when the pawn could not be asked at all - then a missing
--- tag is not a reason to make another one.
local function tagOf(pawn)
    local cls = getTextRenderClass()
    if not cls then return nil, false end
    local comp = nil
    local asked = pcall(function() comp = pawn:GetComponentByClass(cls) end)
    return UE.alive(comp) and comp or nil, asked
end

--- Create/refresh a nametag above every remote player.
function Players.updateNametags(now)  -- now: tests only (os.clock otherwise)
    now = now or os.clock()
    if not cfg or not cfg.ShowNametags or cfg.SafeMode then return end
    -- Creating render components only makes sense inside a session.
    if UE.IsStandalone() then return end

    local localPawn = UE.GetPawn()
    local camLoc = nil
    local pc = UE.GetPlayerController()
    if UE.valid(pc) then
        pcall(function()
            local l, r = pc:GetPlayerViewPoint()
            camLoc = l
        end)
    end

    local pawns = UE.findAll("Player_Character_C")
    if not pawns then return end

    -- Which pawns exist right now, by name. Keeping a set of NAMES rather than
    -- a table of actors is the whole trick: the cleanup pass below then never
    -- has to ask a possibly-freed pawn whether it is still alive, which is the
    -- one thing this codebase has crashed on repeatedly.
    local present = {}

    for _, pawn in ipairs(pawns) do
        if UE.alive(pawn) and not UE.sameObject(pawn, localPawn) then
            local key = pawn:GetFullName()
            present[key] = true
            local entry = tags[key]
            local comp, asked = nil, true
            if entry then comp, asked = tagOf(pawn) end

            local try = tagTry[key]
            if not try then try = { seen = now, tries = 0, nextAt = now + TAG_SETTLE } tagTry[key] = try end
            if not comp and asked and now >= try.nextAt and try.tries < TAG_MAX_TRIES then
                -- Resolve a display name from the owning controller's state.
                local label = UE.PlayerNameOf(UE.TryGet(pawn, "PlayerState")) or "Player"

                if makeTag(pawn, label) then
                    tags[key] = { label = label }
                    try.tries, try.nextAt = 0, now
                    Log.debug("nametag created for %s", label)
                else
                    try.tries = try.tries + 1
                    try.nextAt = now + (TAG_BACKOFF[try.tries] or TAG_BACKOFF[#TAG_BACKOFF])
                    if try.tries >= TAG_MAX_TRIES then
                        Log.info("no nametag over %s: the game would not make one (%d tries)", label, try.tries)
                    end
                end
            elseif comp then
                -- Face the local camera and fade out beyond the configured range.
                if camLoc then
                    pcall(function()
                        local p = pawn:K2_GetActorLocation()
                        local dx, dy, dz = camLoc.X - p.X, camLoc.Y - p.Y, camLoc.Z - p.Z
                        local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
                        local visible = dist <= cfg.NametagMaxDistance
                        comp:SetVisibility(visible, false)
                        if visible then
                            local yaw = math.deg(math.atan(dy, dx))
                            UE.withHit(function(hit)
                                comp:K2_SetWorldRotation(
                                    { Pitch = 0.0, Yaw = yaw, Roll = 0.0 }, false, hit, false)
                            end)
                        end
                    end)
                end
            end
        end
    end

    -- Drop tags for pawns that are no longer in the world.
    --
    -- Note what this does NOT do: touch the departed pawn, or its tag. When an
    -- actor is destroyed the engine destroys its components with it, so the
    -- tag is already gone and calling DestroyComponent on it would be reaching
    -- into freed memory - which is not a Lua error and cannot be caught. (Earlier
    -- builds did exactly that, through a component kept from an earlier
    -- tick.) Absence from the name set is the entire test, and forgetting the
    -- entry is the entire cleanup.
    for key in pairs(tags) do
        if not present[key] then tags[key] = nil end
    end
    for key in pairs(tagTry) do
        if not present[key] then tagTry[key] = nil end
    end
end

--- Take every tag down: from the pawns that still exist this tick, asked
--- afresh; the rest went with their pawns.
function Players.clearNametags()
    if next(tags) then
        for _, pawn in ipairs(UE.findAll("Player_Character_C") or {}) do
            local key = nil
            pcall(function() key = pawn:GetFullName() end)
            local comp = key and tags[key] and UE.alive(pawn) and tagOf(pawn) or nil
            if comp then pcall(function() comp:K2_DestroyComponent(comp) end) end
        end
    end
    tags, tagTry = {}, {}
end

Players._tagTry = function() return tagTry end    -- tests
Players._forgetClass = function() textRenderClass = nil end    -- tests

function Players.init(config)
    cfg = config
end

return Players
