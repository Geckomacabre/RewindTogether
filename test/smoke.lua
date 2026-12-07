-- Load the mod for real against the fake engine, then drive the paths that
-- have actually broken: boot, hosting with a guest who needs a pawn, and the
-- one that crashed - a guest who is leaving.

local SCRIPTS = ...
package.path = SCRIPTS .. "/?.lua;" .. package.path

local H = require("harness")
local print = H.realprint      -- the mod captures the global one
-- A frame's share (budget.lua) never runs out here unless a case sets its own
-- clock: the fake engine is slow, and the checks must not hang on CPU speed.
require("budget").setClock(function() return 0 end)

local failures = {}
local function check(name, ok, detail)
    if ok then
        print(("  PASS  %s"):format(name))
    else
        failures[#failures + 1] = name
        print(("  FAIL  %s   %s"):format(name, tostring(detail or "")))
    end
end

local function logHas(pattern)
    for _, line in ipairs(H.log) do
        if line:find(pattern, 1, true) then return true, line end
    end
    return false
end

-- ------------------------------------------------------------ 1. loading --

print("\n-- loading every module --")
for _, m in ipairs({ "log", "safety", "ue", "steamp2p", "net", "steamjoin",
                     "replication", "players", "spawn", "overlay", "chat",
                     "sync", "inspect", "bodies", "localgm", "mainmenu", "commands" }) do
    local ok, err = pcall(require, m)
    check("require " .. m, ok, err)
end

-- ------------------------------------------------- 2. config sanity check --

print("\n-- config validation --")
local Safety = require("safety")

local bad = {
    ConfigVersion = 8,
    MaxPlayers = 99, StateSyncHz = 0, P2PChannel = 900,
    PropNetUpdateFrequency = 10, PawnNetUpdateFrequency = 30,
    JoinOnLoadDelay = 3, AutoJoinDelay = 12, NametagMaxDistance = 3000,
    Port = "27015", Transport = "steam",
    PeerSteamIds = "76561198000000102",          -- string, not a list
    JoinTarget = "  76561198000000101  ",        -- padded, and a Steam ID
    JoinOnLoad = true,
    Keys = { HostGame = "F7", QuickJoin = "NOPE" },
    -- An old config.lua's SyncedState: no longer read, must not be an error.
    SyncedState = { { object = "nonsense", property = "Money", label = "Money" } },
    LogLevel = "verbose",
}
local problems = Safety.checkConfig(bad)

check("repairs MaxPlayers",        bad.MaxPlayers == 16, bad.MaxPlayers)
check("repairs StateSyncHz",       bad.StateSyncHz == 1, bad.StateSyncHz)
check("repairs P2PChannel",        bad.P2PChannel == 255, bad.P2PChannel)
check("repairs Port",              bad.Port == 27015, bad.Port)
check("forces Transport to ip",    bad.Transport == "ip", bad.Transport)
check("wraps PeerSteamIds",        type(bad.PeerSteamIds) == "table"
                                   and bad.PeerSteamIds[1] == "76561198000000102",
                                   tostring(bad.PeerSteamIds))
check("trims JoinTarget",          bad.JoinTarget == "76561198000000101", bad.JoinTarget)
check("repairs LogLevel",          bad.LogLevel == "info", bad.LogLevel)
check("flags the bad keybind",     (function()
    for _, p in ipairs(problems) do if p:find("NOPE") then return true end end
end)(), "no mention of NOPE")
check("ignores an old SyncedState", (function()
    for _, p in ipairs(problems) do if p:find("nonsense") then return false end end
    return true
end)(), "complained about a setting that is no longer read")
check("reports several problems",  #problems >= 7, #problems)

-- --------------------------------------------------------- 3. wire format --

print("\n-- P2P wire format --")
local P2P = require("steamp2p")
local wire = P2P.encode("state", { v1 = "42|00", v2 = "a=b", t = "1" })
local mt, fields = P2P.decode(wire)
check("round-trips the type",   mt == "state", mt)
check("escapes a pipe",         fields.v1 == "42|00", fields.v1)
check("escapes an equals",      fields.v2 == "a=b", fields.v2)
check("rejects foreign data",   P2P.decode("hello world") == nil)

-- Discovery, with the Steam plugin present. This is the path that was broken
-- on both machines and that the harness could not reach until it grew stubs:
-- a throw anywhere in the reporting used to leave api.ready false forever.
local discovered = P2P.discover()
check("discovery completes",      discovered == true, tostring(discovered))
check("and reports itself ready", P2P.isReady(), "api.ready was never set")
check("no error escaped discovery", not logHas("attempt to index a nil value"),
      "the discovery report threw")
check("read the declared ID type", logHas("declared as StructProperty"),
      "never reported the parameter class")

-- -------------------------------------------------------- 4. boot the mod --

print("\n-- booting main.lua (standalone, nothing in the world) --")
-- Navigation's class default: a guest's game builds the floor map only with
-- bAllowClientSideNavigation set before the store loads (main.lua start()).
H.navCdo = H.obj("NavigationSystemV1", { __isActor = false, bAllowClientSideNavigation = false })
H.staticObjects["/Script/NavigationSystem.Default__NavigationSystemV1"] = H.navCdo
-- The checks below drive one whole tick per H.tick(): the old way
-- (Config.TickSlices = false). The slices themselves are checked on their own
-- (sched.lua, "THE TICK IN SLICES").
require("config").TickSlices = false
local ok, err = pcall(require, "main")
check("main.lua loads and starts", ok, err)
check("a tick loop was installed", #H.ticks == 1, #H.ticks)
-- Two game-thread loops under 100 ms: the key poll, and the network pump
-- between ticks (main.lua FAST_MS).
check("keys are polled on the game thread, not UE4SS's keybind thread",
      #H.polls == 2 and #H.keybinds == 0,
      ("%d poll loop(s) (key poll + network pump), %d RegisterKeyBind callback(s)"):format(#H.polls, #H.keybinds))
check("a guest's game is set to build the store's floor map (machine exits)",
      H.navCdo.bAllowClientSideNavigation == true, tostring(H.navCdo.bAllowClientSideNavigation))
check("console commands registered", H.commands["rt.help"] ~= nil)

local ticked, terr = pcall(H.tick)
check("first tick survives an empty world", ticked, terr)
for _ = 1, 5 do pcall(H.tick) end
check("five more ticks survive", true)

-- ------------------------------------------ 5. a session with a real guest --

print("\n-- listen server, guest with no pawn --")
local UE    = require("ue")
local Spawn = require("spawn")

local netConn  = H.obj("NetConnection", { __isActor = false })
local localPl  = H.obj("LocalPlayer",   { __isActor = false })

local hostPawn = H.spawn("Player_Character_C", {
    K2_GetActorLocation = function() return { X = 2037, Y = -614, Z = 136 } end,
    K2_GetActorRotation = function() return { Pitch = 0, Yaw = 0, Roll = 0 } end,
    K2_TeleportTo       = function() return true end,
})

local hostPC = H.spawn("PlayerController", {
    Player = localPl, Pawn = hostPawn,
    IsLocalController = function() return true end,
    SetViewTargetWithBlend = function() end,
    Possess = function() end,
    GetWorld = function() return H.theWorld end,
})

local guestPC = H.spawn("PlayerController", {
    Player = netConn, Pawn = nil,
    IsLocalController = function() return false end,
    SetViewTargetWithBlend = function() end,
    Possess = function() end,
    GetWorld = function() return H.theWorld end,
})

H.theWorld = H.obj("World", { __isActor = false, NetDriver = nil })
H.theWorld.NetDriver = H.obj("IpNetDriver", {
    __isActor = false, ServerConnection = nil,
    NetDriverName = { ToString = function() return "GameNetDriver" end },
    ClientConnections = { GetArrayNum = function() return 1 end },
})

H.spawn("Core_Gamemode_C", {
    HandleStartingNewPlayer = function() end,
    SpawnDefaultPawnFor     = function() return nil end,
    K2_FindPlayerStart      = function() return nil end,
})

-- The per-frame cache remembers "looked, found nothing" from the empty-world
-- ticks above; a new frame is exactly what clears it.
UE.beginFrame()

check("net mode reads as ListenServer", UE.GetNetMode() == 2, UE.GetNetMode())
check("host controller is the local one",
      UE.GetPlayerController() == hostPC, "picked the wrong controller")
check("net driver name is text, not an address",
      UE.DescribeNetDriver():find("GameNetDriver") ~= nil, UE.DescribeNetDriver())

-- The guest is live, so the ladder is allowed to work on them. Clock is
-- driven by hand so GRACE and RETRY_INTERVAL are genuinely crossed.
local clock = 1000
local function pump(n)
    for _ = 1, (n or 1) do
        clock = clock + 1.5
        UE.beginFrame()
        Spawn.tickHost(clock)
    end
end

pump(1)
check("notices a live guest with no pawn", logHas("has no pawn"), "never noticed")

pump(6)
check("ladder fires for a live guest", logHas("attempt 1/5"), "never escalated")
check("logs that the route returned", logHas("route 1 returned"),
      "no line after the route - a native crash would be unreadable")

-- ---------------------------------------- 6. THE CRASH CASE: leaving guest --

print("\n-- the crash case: the same guest, now disconnecting --")

-- Exactly the state the real log was in: UNetConnection::CleanUp has run and
-- Destroy() has been called, but FindAllOf still returns the controller.
guestPC.Player       = nil
guestPC.__destroying = true

local mark = #H.log
pump(8)

local firedLadder = false
for i = mark + 1, #H.log do
    if H.log[i]:find("attempt %d/5") then firedLadder = true end
end
check("ladder does NOT fire at a leaving guest", not firedLadder,
      "it tried to give a pawn to a controller being destroyed")
check("says they left instead", logHas("left before they could be given"),
      "no explanation logged")

-- --------------------- 6a. placing guests: arrivals only, and only on floor --
-- A UE4SS hot reload forgets spawn.lua's state, and 1.7.0's host then put a
-- guest who was at the till (collision off, movement off) beside itself: the
-- guest fell out of the world, out of network range and back, and crashed.
print("\n-- placing guests: arrivals only, never a pawn that cannot stand --")
do
    local conn = H.obj("NetConnection", { __isActor = false })
    local teleports = 0
    local function guestPawn(age, fields)
        local p = H.spawn("Player_Character_C", fields or {})
        p.GetGameTimeSinceCreation = function() return age end
        p.K2_GetActorLocation = function() return { X = 2100, Y = -600, Z = 136 } end
        p.K2_TeleportTo = function() teleports = teleports + 1 return true end
        return p
    end
    local pc2 = H.spawn("PlayerController", {
        Player = conn, Pawn = nil,
        IsLocalController = function() return false end,
        SetViewTargetWithBlend = function() end,
        Possess = function() end,
        GetWorld = function() return H.theWorld end,
    })
    local function since(m, pattern)
        for i = m + 1, #H.log do if H.log[i]:find(pattern, 1, true) then return true end end
        return false
    end

    -- After a reload: their pawn has been in the store for ten minutes.
    pc2.Pawn = guestPawn(600)
    Spawn.onSessionStart()                 -- forgets everything, as a reload does
    local m = #H.log
    pump(4)
    check("a guest who already has a pawn in the store is not moved after a reload",
          teleports == 0 and since(m, "already has a character in the store"),
          ("%d teleport(s)"):format(teleports))

    -- A real arrival: a pawn made a second ago.
    pc2.Pawn.__dead = true
    pc2.Pawn = guestPawn(1)
    Spawn.onSessionStart()
    pump(4)
    check("a new arrival is still put beside the host", teleports == 1, ("%d teleport(s)"):format(teleports))

    -- At the till: collision off.
    pc2.Pawn.__dead = true
    pc2.Pawn = guestPawn(1, { GetActorEnableCollision = function() return false end })
    Spawn.onSessionStart()
    m = #H.log
    pump(4)
    check("a pawn with its collision off is never teleported", teleports == 1 and since(m, "collision is off"),
          ("%d teleport(s)"):format(teleports))
    check("nor by rt.bring", Spawn.bringEveryone() == 0 and teleports == 1, ("%d teleport(s)"):format(teleports))

    -- Movement switched off (MOVE_None).
    pc2.Pawn.__dead = true
    pc2.Pawn = guestPawn(1, { CharacterMovement = H.obj("CharacterMovementComponent",
                                                         { __isActor = false, MovementMode = 0 }) })
    Spawn.onSessionStart()
    m = #H.log
    pump(4)
    check("nor one whose movement is switched off", teleports == 1 and since(m, "movement is switched off"),
          ("%d teleport(s)"):format(teleports))

    pc2.Pawn.__dead = true
    pc2.__dead, pc2.Player = true, nil
    H.world.objects["Player_Character_C"] = { hostPawn }
    Spawn.onSessionStart()
    UE.beginFrame()
end

-- ------------------------------------------- 6b. borrowed NPC bodies --

print("\n-- borrowing a body from an NPC --")
local Bodies = require("bodies")
local Config = require("config")

-- A donor's mesh component has a transform because it has always had a mesh
-- in it. An empty one does not: a component that has never held a mesh has
-- never had its transform set either, which is the whole reason bodies.lua has
-- to place it. Reproducing that difference is what makes the checks below
-- mean anything.
local function meshComponent(asset)
    local c
    c = H.obj("SkeletalMeshComponent", {
        __isActor              = false,
        SkeletalMeshAsset      = asset,
        AnimClass              = asset and H.obj("AnimBP_Staff_C", { __isActor = false }) or nil,
        RelativeLocation       = asset and { X = 0, Y = 0, Z = -88 }
                                       or  { X = 0, Y = 0, Z = 0 },
        RelativeRotation       = asset and { Pitch = 0, Yaw = -90, Roll = 0 }
                                       or  { Pitch = 0, Yaw = 0, Roll = 0 },
        SetSkeletalMeshAsset   = function(self, a) self.SkeletalMeshAsset = a end,
        SetAnimationMode       = function() end,
        SetComponentTickEnabled= function() end,
        SetAnimInstanceClass   = function(self, cls) self.AnimClass = cls end,
        GetAnimInstance        = function(self)
            if not self.AnimClass then return nil end
            return H.obj("AnimBP_Staff_C", { __isActor = false })
        end,

        -- UE4SS refuses to marshal the FHitResult out-parameter on some
        -- builds, and every one of these shapes is a guess about which build
        -- is running. Refuse them all: that is the worst case, it is the case
        -- the property fallback exists for, and a stub that accepts anything
        -- cannot tell a call that worked from a call that did nothing - which
        -- is precisely the bug being guarded against.
        K2_SetRelativeLocation = function() error("cannot marshal FHitResult") end,
        K2_SetRelativeRotation = function() error("cannot marshal FHitResult") end,
        SetRelativeScale3D     = function(self, s) self.RelativeScale3D = s end,

        K2_GetComponentLocation = function(self)
            return { X = 0, Y = 0, Z = (self.RelativeLocation or {}).Z or 0 }
        end,

        SetOwnerNoSee          = function() end,
        SetVisibility          = function() end,
        SetHiddenInGame        = function() end,
    })
    return c
end

-- A skeleton shared by the donor's mesh and the animations that fit it. That
-- match is the only thing making a borrowed sequence safe to play.
local sharedSkeleton = H.obj("Skeleton_Human", { __isActor = false })
H.spawn("AnimSequence", { __isActor = false, Skeleton = sharedSkeleton })
H.spawn("AnimSequence", { __isActor = false, Skeleton = sharedSkeleton })

-- An NPC to copy from (one of the store's real NPC classes), and another
-- player with an empty mesh.
H.spawn("AI_BackAlleyVendor_Character_C", { Mesh = meshComponent(
    H.obj("SkeletalMesh_Staff", { __isActor = false, Skeleton = sharedSkeleton })) })
local otherPlayerMesh = meshComponent(nil)

-- ACharacter caches the mesh offset at construction for network smoothing to
-- interpolate towards. Player_Character_C has never had a body in it, so that
-- cache is zero - and smoothing writes it back over the component every frame.
-- That is the real fault, so the fake has to have it.
local otherPlayer = H.spawn("Player_Character_C", {
    Mesh                  = otherPlayerMesh,
    BaseTranslationOffset = { X = 0, Y = 0, Z = 0 },
    BaseRotationOffset    = { X = 0, Y = 0, Z = 0, W = 1 },
    CharacterMovement     = H.obj("CharacterMovementComponent", {
        __isActor = false, NetworkSmoothingMode = 1,
    }),
})

-- One frame of UCharacterMovementComponent::SmoothClientPosition_UpdateVisuals.
local function smoothOneFrame()
    if (otherPlayer.CharacterMovement or {}).NetworkSmoothingMode == 0 then return end
    local b = otherPlayer.BaseTranslationOffset or { X = 0, Y = 0, Z = 0 }
    otherPlayerMesh.RelativeLocation = { X = b.X, Y = b.Y, Z = b.Z }
end

-- The host's own pawn gets one too, so we can prove it is left alone.
hostPawn.Mesh = meshComponent(nil)

Bodies.init(Config)
UE.beginFrame()
Bodies.tick(clock + 100)

check("dresses the other player",
      UE.valid(otherPlayerMesh.SkeletalMeshAsset), "no mesh was applied")
check("leaves your own pawn alone",
      hostPawn.Mesh.SkeletalMeshAsset == nil, "it put a body on the local player")
check("says where the body came from", logHas("borrowed from AI_BackAlleyVendor_Character_C"), "not logged")

-- 1.5.6 through 1.5.8: the body kept floating at head height. Every version
-- "fixed" it and then logged the offset it had INTENDED to apply, so the log
-- said the feet were on the floor while the player watched a man hover over
-- the counter. The engine convention is Z = -halfheight, yaw -90; nothing here
-- accepts the call shape that used to be sent unconditionally, so reaching
-- those numbers proves the fallback ran rather than that the stub was polite.
check("puts the feet on the floor even when the setter is refused",
      (otherPlayerMesh.RelativeLocation or {}).Z == -88,
      "mesh is at Z=" .. tostring((otherPlayerMesh.RelativeLocation or {}).Z))
check("faces the body the right way",
      (otherPlayerMesh.RelativeRotation or {}).Yaw == -90,
      "yaw is " .. tostring((otherPlayerMesh.RelativeRotation or {}).Yaw))
check("does not claim a placement that did not happen",
      not logHas("COULD NOT MOVE THE MESH"), "the fallback never landed it")
check("starts the animation rather than leaving a T-pose",
      logHas("animation: running"), "the body was left in its bind pose")

-- The bug rt.bodies caught on a live two-machine run: dress() applied Z-90 and
-- read Z-90 straight back off the component, and nine seconds later the same
-- component was at Z+0. The cause is network smoothing rewriting the component
-- from ACharacter's cached offset every frame.
--
-- So the test that matters is not "can the component be written" - it always
-- could - it is "does the component survive a smoothing frame". Setting the
-- component without setting the cache passes every check above and still
-- floats in game, which is exactly how this survived three versions.
check("fixes the cause, not the symptom",
      (otherPlayer.BaseTranslationOffset or {}).Z == -88,
      "BaseTranslationOffset is still Z=" ..
      tostring((otherPlayer.BaseTranslationOffset or {}).Z))
check("says so, naming the old value",
      logHas("BaseTranslationOffset set to Z-88 (was Z+0)"), "not logged")

smoothOneFrame()
check("the body is still on the floor after a smoothing frame",
      (otherPlayerMesh.RelativeLocation or {}).Z == -88,
      "smoothing put it back to Z=" .. tostring((otherPlayerMesh.RelativeLocation or {}).Z))

-- And the net underneath, for a reset this does not cover.
otherPlayer.BaseTranslationOffset = { X = 0, Y = 0, Z = 0 }
smoothOneFrame()
UE.beginFrame()
Bodies.tick(clock + 300)
smoothOneFrame()
check("recovers if the cache itself is cleared",
      (otherPlayerMesh.RelativeLocation or {}).Z == -88,
      "mesh stayed at Z=" .. tostring((otherPlayerMesh.RelativeLocation or {}).Z))

-- The borrowed body was reported "moving in a circle". The donor's animation
-- blueprint is written for a wandering pedestrian and guesses on a player
-- character; with sequences that fit the skeleton, the mod plays them off
-- measured speed instead and the blueprint stops deciding.
-- Off unless asked for. This search enumerates loaded AnimSequences, and the
-- uncapped version of it took the host's process down the instant a guest
-- joined in 1.6.0. A missing config value must never switch it back on - which
-- is the opposite of every other flag in bodies.lua, and the reason it is
-- checked with == true rather than ~= false.
check("the animation search is off by default",
      Config.DriveBodyAnimation ~= true,
      "a sweep that has already crashed the game is enabled by default")

local played = {}
otherPlayerMesh.PlayAnimation = function(_, seq) played[#played + 1] = seq end
otherPlayer.GetVelocity = function() return { X = 150, Y = 0, Z = 0 } end
Config.DriveBodyAnimation = true

-- A re-dress needs an empty mesh, the same as the first one did: dress()
-- deliberately leaves a body that already has a mesh alone.
otherPlayerMesh.SkeletalMeshAsset = nil
Bodies.retry()
UE.beginFrame(); Bodies.tick(clock + 320)     -- dresses, finds the sequences
UE.beginFrame(); Bodies.tick(clock + 321)     -- fast path: walking
check("plays a walk cycle when the player is walking", #played == 1,
      ("PlayAnimation called %d time(s)"):format(#played))
check("says it took the pose off the donor's blueprint",
      logHas("driving the animation directly"), "not logged")

otherPlayer.GetVelocity = function() return { X = 0, Y = 0, Z = 0 } end
UE.beginFrame(); Bodies.tick(clock + 322)
UE.beginFrame(); Bodies.tick(clock + 323)
check("switches to idle once, not once per tick", #played == 2,
      ("PlayAnimation called %d time(s) total"):format(#played))
Config.DriveBodyAnimation = false

-- With someone else in the session (their PlayerState is here) and no pawn
-- of theirs for 20 s, it must name the OTHER bug rather than sit quiet.
-- (Not at once: on every join the pawns arrive a few seconds after the level.)
H.world.objects["Player_Character_C"] = { hostPawn }
local savedStates = H.world.objects["PlayerState"]
H.world.objects["PlayerState"] = { H.obj("PlayerState", {}), H.obj("PlayerState", {}) }
Bodies.retry()
local m2 = #H.log
UE.beginFrame()
Bodies.tick(clock + 200)
UE.beginFrame()
Bodies.tick(clock + 225)
H.world.objects["PlayerState"] = savedStates
local said = false
for i = m2 + 1, #H.log do
    if H.log[i]:find("replication problem", 1, true) then said = true end
end
check("calls out a missing pawn as a replication problem", said, "stayed silent")

-- ------------------------- 6b'. pawns the engine destroys and makes again --
-- On a guest the host's pawn - and every NPC - is destroyed when the guest
-- leaves network range, and comes back as a NEW actor under a new name
-- (measured in 1.7.0, a guest falling out of the store and back). Nothing of
-- one poll may be kept for the next.
print("\n-- bodies: a pawn destroyed for relevancy and made again --")
do
    local walks = {}
    local realFindAllOf = FindAllOf
    _G.FindAllOf = function(name) walks[#walks + 1] = name return realFindAllOf(name) end
    local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end

    local function remotePawn()
        local mesh = meshComponent(nil)
        mesh.PlayAnimation = function() end
        local p = H.spawn("Player_Character_C", {
            Mesh = mesh,
            BaseTranslationOffset = { X = 0, Y = 0, Z = 0 },
            BaseRotationOffset    = { X = 0, Y = 0, Z = 0, W = 1 },
            CharacterMovement     = H.obj("CharacterMovementComponent", {
                __isActor = false, NetworkSmoothingMode = 1 }),
            GetVelocity = function() return { X = 150, Y = 0, Z = 0 } end,
        })
        return p, mesh
    end

    H.world.objects["Player_Character_C"] = { hostPawn }
    local first, firstMesh = remotePawn()
    local firstKey = first:GetFullName()
    Config.DriveBodyAnimation = true
    Bodies.retry()
    local t = clock + 1000
    UE.beginFrame(); Bodies.tick(t)
    local books = Bodies._books()
    check("the host's pawn is dressed", UE.valid(firstMesh.SkeletalMeshAsset) and books.dressed[firstKey] ~= nil,
          "not dressed")
    local seqs = books.anim[firstKey] and books.anim[firstKey].seqs
    check("its animations are kept by path, never as objects",
          seqs ~= nil and type(seqs.walk) == "string" and type(seqs.idle) == "string",
          seqs and type(seqs.walk) or "no sequences")

    -- Out of range: the engine destroys it.
    first.__dead = true
    H.world.objects["Player_Character_C"] = { hostPawn }
    UE.beginFrame(); Bodies.tick(t + 3)
    books = Bodies._books()
    check("a pawn that is gone is forgotten, every book",
          books.dressed[firstKey] == nil and books.placed[firstKey] == nil and books.anim[firstKey] == nil,
          "bookkeeping kept for a destroyed pawn")

    -- Back in range: the same player, a new actor, a new name.
    local second, secondMesh = remotePawn()
    UE.beginFrame(); Bodies.tick(t + 6)
    books = Bodies._books()
    check("the player's new pawn is dressed again", UE.valid(secondMesh.SkeletalMeshAsset)
          and books.dressed[second:GetFullName()] ~= nil, "the re-created pawn was left bare")
    check("and only it is in the books", count(books.dressed) == 1 and count(books.placed) == 1,
          ("%d dressed, %d placed"):format(count(books.dressed), count(books.placed)))
    local walkedComponents = false
    for _, w in ipairs(walks) do if w == "SkeletalMeshComponent" then walkedComponents = true end end
    check("finding a donor walks no list of every skeletal mesh component", not walkedComponents,
          table.concat(walks, ", "))

    -- A moment with no pawn of our own (one being replaced): nothing is dressed.
    hostPC.Pawn = nil
    Bodies.retry()
    local _, thirdMesh = remotePawn()
    UE.beginFrame(); Bodies.tick(t + 20)
    check("without a pawn of its own it dresses nobody", thirdMesh.SkeletalMeshAsset == nil,
          "a body went on while it could not tell whose pawn was whose")
    hostPC.Pawn = hostPawn

    _G.FindAllOf = realFindAllOf
    Config.DriveBodyAnimation = false
    H.world.objects["Player_Character_C"] = { hostPawn }
    Bodies.retry()
    UE.beginFrame()
end

-- ------------------------------------- 6c. a guest's local GameMode --

print("\n-- building a GameMode on a guest --")
local LocalGM = require("localgm")

-- A client is a world whose net driver HAS a ServerConnection, and a client
-- has no GameMode - that is the whole problem, so the fake must not have one.
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
H.world.objects["Core_Gamemode_C"] = {}
H.world.objects["GameModeBase"]    = {}

local builtGameMode = nil
H.spawn("GameStateBase", {
    GameModeClass = H.obj("Core_Gamemode_C", { __isActor = false }),
})

H.staticObjects["/Script/Engine.Default__GameplayStatics"] =
    H.obj("GameplayStatics", {
        __isActor = false,
        BeginDeferredActorSpawnFromClass = function()
            builtGameMode = H.obj("Core_Gamemode_C", {})
            return builtGameMode
        end,
        FinishSpawningActor = function() end,
    })

-- Opt-in since 1.7.0: off unless config.lua says GuestLocalGameMode = true.
LocalGM.init({})
UE.beginFrame()
LocalGM.tick(clock + 400)
LocalGM.tick(clock + 410)
check("is off unless asked for", builtGameMode == nil,
      "built a GameMode for a config that never mentions it - that starts a second game on the guest")

package.loaded["localgm"] = nil
LocalGM = require("localgm")
LocalGM.init({ GuestLocalGameMode = true })
UE.beginFrame()
LocalGM.tick(clock + 400)
check("waits for the level to settle before building one",
      builtGameMode == nil, "built one the instant it saw a pawn")

-- SETTLE is 5s and the pawn was first seen at 400.
UE.beginFrame()
LocalGM.tick(clock + 406)
check("builds a GameMode for a guest that has none",
      builtGameMode ~= nil, "no GameMode was built")
check("says why, in words a player can act on",
      logHas("No GameMode on this machine"), "fired silently")

builtGameMode = nil
UE.beginFrame()
LocalGM.tick(clock + 500)
check("never builds a second one", builtGameMode == nil, "built another")

-- Put the world back for the sections below.
H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["GameStateBase"] = {}
UE.beginFrame()

-- ------------------------- 6d. the channel over the game's connection --

print("\n-- host -> guest over PlayerController::ClientMessage --")
local Chan = require("rpcchan")

-- A remote player controller: on a listen server the guest's controller has a
-- Player (a UNetConnection) and is not the local one.
local sentStrings = {}
local badMsgType = nil
local rpcGuestPC = H.spawn("PlayerController", {
    Player        = H.obj("NetConnection", { __isActor = false }),
    ClientMessage = function(_, s, msgType)
        -- In the real game a Lua string here is a native access violation, not
        -- a Lua error: pcall cannot see it, the host just disappears.
        if type(msgType) ~= "table" or not msgType.__fname then
            badMsgType = type(msgType)
            return
        end
        sentStrings[#sentStrings + 1] = s
    end,
})
UE.beginFrame()

check("sends to a guest and not to the host",
      Chan.broadcast("state", { v1 = "55000" }) == 1,
      ("broadcast reached %d controller(s)"):format(#sentStrings))
check("passes the message type as an FName, never a Lua string",
      badMsgType == nil, "ClientMessage got a " .. tostring(badMsgType) ..
      " for its FName parameter - that crashes the host")
check("the payload is on the wire",
      (sentStrings[1] or ""):sub(1, 4) == "RT1|", sentStrings[1] or "<nothing sent>")

-- The receive half. The hook is what a guest runs when the host's RPC lands.
Chan.installReceiver()
check("installs a receiver on a hookable UFunction",
      H.hooks["/Script/Engine.PlayerController:ClientMessage"] ~= nil,
      "no hook was registered")

local heard = nil
Chan.on("state", function(fields) heard = fields end)
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, sentStrings[1])
Chan.pump()
check("a guest reads what the host sent", heard ~= nil and heard.v1 == "55000",
      "handler never fired with the payload")

-- Nothing may be applied inside the hook: it runs during the engine's packet
-- dispatch, where restyling NPCs raced an engine worker and crashed the
-- guest four times in 1.7.0's testing. The hook queues; pump() applies.
heard = nil
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, sentStrings[1])
check("a message is not applied inside the hook", heard == nil,
      "the handler ran during packet dispatch")
Chan.pump()
check("it is applied when the tick pumps the queue", heard ~= nil and heard.v1 == "55000",
      "pump() did not deliver it")

-- The hook sees every ClientMessage in the game, not only ours.
heard = nil
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, "You have died.")
Chan.pump()
check("ignores traffic that is not ours", heard == nil,
      "tried to parse an unrelated ClientMessage")

-- Upstream: guest -> host, over ServerSetSpectatorLocation. This is the half
-- that lets a guest pick anything up, and it never existed before - the old
-- path refused outright unless both players had typed the other's Steam ID
-- into config.lua.
local upSends = {}
hostPC.ServerSetSpectatorLocation = function(_, l, r)
    upSends[#upSends + 1] = { loc = l, rot = r }
end

check("a guest sends its aim upstream",
      Chan.sendUpstream({ X = 10, Y = 20, Z = 30 },
                        { Pitch = 5, Yaw = 90, Roll = 0 }) == 3,
      ("only %d send(s) accepted"):format(#upSends))
check("the aim survives the trip",
      (upSends[1] or {}).loc ~= nil and upSends[1].loc.X == 10
      and upSends[1].rot.Yaw == 90, "payload was mangled")

Chan.installUpstreamReceiver()
check("the host listens for it",
      H.hooks["/Script/Engine.PlayerController:ServerSetSpectatorLocation"] ~= nil,
      "no hook registered")

local interactions = 0
Chan.onUpstream(function() interactions = interactions + 1 end)
local upHook = H.hooks["/Script/Engine.PlayerController:ServerSetSpectatorLocation"]
for _ = 1, 3 do upHook(rpcGuestPC, upSends[1].loc, upSends[1].rot) end
Chan.pump()
-- 1.7.0: the pre-1.7.0 single "interact" packet (Roll 77.25) ran a trace and
-- called into Blueprint from inside the RPC hook; guestinput.lua replaces it.
check("the old single-interact packet is no longer acted on", interactions == 0,
      ("the host acted on it %d time(s)"):format(interactions))
check("our packets carry the marker", upSends[1].rot.Roll ~= 0,
      "Roll is 0 - indistinguishable from the engine's spectator sync")

-- A guest is a spectator for about a second while it logs in, and the engine
-- sends ServerSetSpectatorLocation by itself then (measured in 1.7.0). Those
-- must never be replayed as somebody pressing use.
interactions = 0
upHook(rpcGuestPC, { X = 1, Y = 2, Z = 3 }, { Pitch = 0, Yaw = 45, Roll = 0 })
Chan.pump()
check("the engine's own spectator updates are ignored", interactions == 0,
      "a spectator sync was treated as an interaction")

-- ------------------------------------- 6e. store state, host to guest --

print("\n-- store state: host to guest --")
-- Property names here are the real ones, read off the game's classes in
-- 1.7.0. The previous list named properties that do not exist, and this test
-- could not tell, because nothing checked what was actually sent.
local Sync = require("sync")
Sync.init(require("config"))     -- the rpc test above replaced the handler
sentStrings = {}
H.spawn("Core_Gamemode_C", { Money = 320960852, Level = 11, Experience = 7112,
                             ["Lifetime Experience"] = 7112, ["Store Value"] = 1089500 })
H.spawn("WeatherSystem_C", { Day = 3, Hour = 8, Minute = 15, Year = 1990, Season = 3,
                             DayTime = 1, ["Current Weather"] = 2, ["Day of the week"] = 6 })
UE.beginFrame()
Sync.tickHost(1000.0)
local wire = sentStrings[#sentStrings] or ""
check("the host sends money and the clock", wire:find("320960852", 1, true) ~= nil
      and wire:find("1990", 1, true) ~= nil, wire ~= "" and wire or "<nothing sent>")

-- Now be the guest: no GameMode, its own WeatherSystem running its own clock,
-- and a HUD widget to feed.
H.world.objects["Core_Gamemode_C"] = nil
H.world.objects["WeatherSystem_C"] = nil
local guestClock = H.spawn("WeatherSystem_C", { Day = 1, Hour = 22, Minute = 40,
    ["Stop or pause Timer - Add one minute"] = function(self) self.__stopped = true end,
    ["Update Lighting"] = function(self) self.__lit = (self.__lit or 0) + 1 end,
    ["Call Niagara System For Weather"] = function() end,
})
local hudCalls = {}
H.spawn("UI_Player_Interface_C", {
    ["Change Time"] = function(_, h, m) hudCalls.time = { h, m } end,
    ["Change Money Value"] = function(_, d, v) hudCalls.money = v end,
    ["Change Week Day"] = function(_, d) hudCalls.weekday = d end,
    ["Change XP Value"] = function(_, d, v) hudCalls.xp = v end,
})
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, wire)
Chan.pump()
check("the guest's clock shows the host's time",
      guestClock.Hour == 8 and guestClock.Minute == 15 and guestClock.Day == 3,
      ("guest clock reads day %s %s:%s"):format(tostring(guestClock.Day),
      tostring(guestClock.Hour), tostring(guestClock.Minute)))
check("the guest's own clock is stopped", guestClock.__stopped == true,
      "the guest's timer is still running and will drift")
-- The guest's own Update Lighting would fight the copied lights: its fill-
-- light lists are empty on a guest (measured), so it computes the wrong scene.
check("the guest's own lighting code is left alone", (guestClock.__lit or 0) == 0,
      "Update Lighting was called on the guest")
check("the HUD shows the host's time", hudCalls.time and hudCalls.time[1] == 8
      and hudCalls.time[2] == 15, "Change Time not called with 8:15")
check("the HUD shows the host's money", hudCalls.money == 320960852,
      tostring(hudCalls.money))
check("the HUD shows the host's XP", hudCalls.xp == 7112, tostring(hudCalls.xp))

hudCalls = {}
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, wire)
Chan.pump()
check("an unchanged value is not pushed twice", hudCalls.money == nil and hudCalls.time == nil,
      "the HUD was redrawn with identical numbers")
H.world.objects["WeatherSystem_C"] = nil
H.world.objects["UI_Player_Interface_C"] = nil
Sync.reset()

-- ------------------------------------ 6f. the store's look, host to guest --

print("\n-- store sign and expansions: host to guest --")
-- Level actors are matched by name across machines; in this fake each object
-- gets its own name, so the guest's copies are told to answer to the host's.
local World = require("worldsync")
World.init()
sentStrings = {}
local hostSign = H.spawn("StoreName_C", { Name = FText("VIDEO KING"),
    Color = { R = 1, G = 0.2, B = 0.6, A = 1 }, Size = 1.5 })
local boughtExp = H.spawn("StoreExpansion_C", { Unlocked = true })
local lockedExp = H.spawn("StoreExpansion_C", { Unlocked = false })
-- MEASURED (16 Oct 2026): on a guest the popcorn machine was Unlocked/Bought
-- false (the host's true), so a guest could not use it.
local mach = {}      -- one local: this chunk is near Lua's 200-local limit
mach.hostPopcorn = H.spawn("PopcornMachine_C", { Bought = true, Unlocked = true })
mach.hostCandy = H.spawn("CottonCandyMachine_C", { Bought = false, Unlocked = false })
UE.beginFrame()
for _ = 1, 20 do World.tickHost(2000.0) end      -- the sky and the store look are jobs over frames now (budget.lua)
local worldWire = sentStrings[#sentStrings] or ""
check("the host sends its sign and bought expansions",
      worldWire:find("VIDEO KING", 1, true) ~= nil
      and worldWire:find(boughtExp:GetFName():ToString(), 1, true) ~= nil
      and worldWire:find(lockedExp:GetFName():ToString(), 1, true) == nil,
      worldWire ~= "" and worldWire or "<nothing sent>")

check("and which of the store's machines it has bought",
      worldWire:find(mach.hostPopcorn:GetFName():ToString(), 1, true) ~= nil
      and worldWire:find(mach.hostCandy:GetFName():ToString(), 1, true) == nil, worldWire)
local boughtName, lockedName = boughtExp:GetFName():ToString(), lockedExp:GetFName():ToString()
mach.popcornName, mach.candyName = mach.hostPopcorn:GetFName():ToString(), mach.hostCandy:GetFName():ToString()
H.world.objects["StoreName_C"] = nil
H.world.objects["StoreExpansion_C"] = nil
H.world.objects["PopcornMachine_C"], H.world.objects["CottonCandyMachine_C"] = nil, nil
function mach.guestCopy(cls, name)
    local m = H.spawn(cls, { Bought = false, Unlocked = false,
        ["Make Machine Usable For Player"] = function(self, instant) self.Bought, self.Unlocked, self.__instant = true, true, instant end })
    m.GetFName = function() return FName(name) end
    return m
end
mach.guestPopcorn = mach.guestCopy("PopcornMachine_C", mach.popcornName)
mach.guestCandy = mach.guestCopy("CottonCandyMachine_C", mach.candyName)
local guestSign = H.spawn("StoreName_C", { Name = FText("RETRO REWIND"),
    ["Set StoreName Visual"] = function(self) self.__redrawn = true end })
local guestBought = H.spawn("StoreExpansion_C", { Unlocked = false,
    ["Unlock Expansion"] = function(self, instant) self.Unlocked = true self.__instant = instant end })
guestBought.GetFName = function() return FName(boughtName) end
local guestLocked = H.spawn("StoreExpansion_C", { Unlocked = false,
    ["Unlock Expansion"] = function(self) self.Unlocked = true end })
guestLocked.GetFName = function() return FName(lockedName) end

-- The guest receives it; on a server this handler deliberately does nothing,
-- so pretend to be a client for the call.
-- FText properties are written through KismetSystemLibrary SetTextPropertyByName
-- (UE.setText): a plain FText write overruns by 8 bytes on this build.
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.obj("KismetSystemLibrary", { __isActor = false,
    SetTextPropertyByName = function(_, obj, name, text) obj[name:ToString()] = text end })
UE._resetLookups()
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, worldWire)
Chan.pump()
H.theWorld.NetDriver.ServerConnection = nil
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = nil
UE._resetLookups()
UE.beginFrame()

check("the guest's sign reads the host's name",
      guestSign.Name and guestSign.Name:ToString() == "VIDEO KING" and guestSign.__redrawn == true,
      guestSign.Name and guestSign.Name:ToString() or "<nil>")
check("an expansion the host bought opens on the guest, instantly",
      guestBought.Unlocked == true and guestBought.__instant == true, "still locked")
check("one the host has not bought stays shut", guestLocked.Unlocked == false, "opened")
check("a machine the host bought is made usable on the guest - the game's own call, instantly",
      mach.guestPopcorn.Bought == true and mach.guestPopcorn.__instant == true, "still not bought")
check("one the host has not bought is left as it is", mach.guestCandy.Bought == false, "made usable")
-- User report (1.9.6): the sign's colours did not sync. A guest whose sign
-- already read the host's name (the default "RETRO REWIND" on both) never
-- got the colour or size: only a different name was applied.
guestSign.Color, guestSign.Size, guestSign.__redrawn = { R = 0.9, G = 0.9, B = 0.1, A = 1 }, 1.0, nil
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.obj("KismetSystemLibrary", { __isActor = false,
    SetTextPropertyByName = function(_, obj, name, text) obj[name:ToString()] = text end })
UE._resetLookups()
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, worldWire)
Chan.pump()
H.theWorld.NetDriver.ServerConnection = nil
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = nil
UE._resetLookups()
UE.beginFrame()
check("a sign with the same name still takes the host's colour and size",
      guestSign.Color and math.abs(guestSign.Color.R - 1) < 1e-3 and math.abs(guestSign.Color.G - 0.2) < 1e-3
      and math.abs(guestSign.Color.B - 0.6) < 1e-3 and guestSign.Size == 1.5 and guestSign.__redrawn == true,
      guestSign.Color and ("%s,%s,%s size %s"):format(guestSign.Color.R, guestSign.Color.G, guestSign.Color.B,
      tostring(guestSign.Size)) or "<nil>")
H.world.objects["StoreName_C"] = nil
H.world.objects["StoreExpansion_C"] = nil
H.world.objects["PopcornMachine_C"], H.world.objects["CottonCandyMachine_C"] = nil, nil
World.reset()

-- ------------------------------------------- 6g. NPCs, host to guest --

print("\n-- NPC looks and animation: host to guest --")
local NpcSync = require("npcsync")
NpcSync.init({})
sentStrings = {}

-- A fake engine array, as UE4SS hands TArrays of structs to Lua.
local function tarray(items)
    return { ForEach = function(_, fn) for i, v in ipairs(items) do fn(i, { get = function() return v end }) end end }
end
local function asset(path)
    local o = H.obj("Asset", { __isActor = false })
    o.GetFullName = function() return "Texture2D " .. path end   -- H.obj sets its own
    return o
end
local shirt = asset("/Game/VideoStore/asset/character/NPC_M_02/NPC_04_Shirt_M_02_bc.NPC_04_Shirt_M_02_bc")
local function mid(parentPath, texture, tint)
    return H.obj("MaterialInstanceDynamic", { __isActor = false,
        Parent = asset(parentPath),
        TextureParameterValues = tarray(texture and { { ParameterInfo = { Name = FName("Base Color") }, ParameterValue = texture } } or {}),
        VectorParameterValues = tarray(tint and { { ParameterInfo = { Name = FName("Tint - Red Channel") }, ParameterValue = tint } } or {}),
    })
end
local hostMats = {
    [0] = mid("/Game/VideoStore/asset/character/NPC_M_01/MI_Skin.MI_Skin"),
    [1] = mid("/Game/VideoStore/asset/character/NPC_M_01/MI_Tshirt.MI_Tshirt", shirt, { R = 0.9, G = 0.3, B = 0.5, A = 1 }),
}
local hostNpc = H.spawn("AI_WalkBy_Character_C", {
    ["Current Task"] = 5, ["Sub Task"] = 1, ["Pick Up Level"] = 0,
    ["Has Basket"] = false, ["Is Holding something"] = false, ["Current Emotion"] = 2,
    K2_GetActorLocation = function() return { X = 1000, Y = 2000, Z = 90 } end,
    Mesh = H.obj("SkeletalMeshComponent", { __isActor = false,
        SkeletalMesh = asset("/Game/VideoStore/asset/character/NPC_M_02/SK_CHA_M_02.SK_CHA_M_02"),
        GetMaterial = function(_, i) return hostMats[i] end,
    }),
})
UE.beginFrame()
NpcSync.tickHost(3000.0)
local npcWire, lookWire = nil, nil
for _, w in ipairs(sentStrings) do
    if w:find("|npcs|", 1, true) then npcWire = w end
    if w:find("|npca|", 1, true) then lookWire = w end
end
check("the host sends where its NPCs are and what they are doing",
      npcWire ~= nil and npcWire:find("1000", 1, true) ~= nil, npcWire or "<no npcs message>")
check("the host sends an NPC's body, clothes and tint",
      lookWire ~= nil and lookWire:find("SK_CHA_M_02", 1, true) ~= nil
      and lookWire:find("NPC_04_Shirt_M_02_bc", 1, true) ~= nil and lookWire:find("0.900", 1, true) ~= nil,
      lookWire or "<no npca message>")

-- The guest: the same NPC arrived by replication, a few units off, wearing
-- the class defaults; another one far away must not be touched.
H.world.objects["AI_WalkBy_Character_C"] = nil
local applied = { mids = {} }
local guestNpc = H.spawn("AI_WalkBy_Character_C", {
    ["Current Task"] = 0,
    K2_GetActorLocation = function() return { X = 1030, Y = 1990, Z = 90 } end,
    Mesh = H.obj("SkeletalMeshComponent", { __isActor = false,
        SetSkinnedAssetAndUpdate = function(_, m, reinit) applied.mesh = m applied.reinit = reinit end,
        GetMaterial = function() return nil end,
        CreateDynamicMaterialInstance = function(_, i, parent, name)
            applied.creates = (applied.creates or 0) + 1
            if name and name.ToString and name:ToString() ~= "None" then applied.fixedName = name:ToString() end
            local m = H.obj("MaterialInstanceDynamic", { __isActor = false,
                SetTextureParameterValue = function(_, name, tex) applied.mids[i] = { name = name, tex = tex } end,
                SetVectorParameterValue = function(_, name, c) applied.tint = c end,
            })
            return m
        end,
    }),
})
local farNpc = H.spawn("AI_WalkBy_Character_C", {
    ["Current Task"] = 0,
    K2_GetActorLocation = function() return { X = 9000, Y = 9000, Z = 90 } end,
    Mesh = H.obj("SkeletalMeshComponent", { __isActor = false,
        SetSkinnedAssetAndUpdate = function() applied.wrong = true end }),
})
H.staticObjects["/Game/VideoStore/asset/character/NPC_M_02/SK_CHA_M_02.SK_CHA_M_02"] = asset("SK_CHA_M_02")
H.staticObjects["/Game/VideoStore/asset/character/NPC_M_01/MI_Tshirt.MI_Tshirt"] = asset("MI_Tshirt")
H.staticObjects["/Game/VideoStore/asset/character/NPC_M_01/MI_Skin.MI_Skin"] = asset("MI_Skin")
H.staticObjects["/Game/VideoStore/asset/character/NPC_M_02/NPC_04_Shirt_M_02_bc.NPC_04_Shirt_M_02_bc"] = shirt

H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, lookWire or "")
Chan.pump()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, npcWire or "")
Chan.pump()
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()

check("the nearest guest NPC animates from the host's state",
      guestNpc["Current Task"] == 5 and guestNpc["Current Emotion"] == 2,
      ("task %s"):format(tostring(guestNpc["Current Task"])))
check("it wears the host NPC's body", applied.mesh ~= nil, "SetSkinnedAssetAndUpdate not called")
check("and the pose is rebuilt for the new mesh", applied.reinit == true,
      "swapped without bReinitPose - the animation worker would walk the old mesh's pose buffers")
check("and its shirt texture and colour",
      applied.mids[1] ~= nil and applied.mids[1].tex == shirt and applied.tint ~= nil
      and math.abs((applied.tint.R or 0) - 0.9) < 0.01,
      "clothing slot 1 not rebuilt")
check("an NPC nowhere near is left alone", applied.wrong ~= true and farNpc["Current Task"] == 0,
      "the far NPC was restyled")
check("material instances are never created under a fixed name", applied.fixedName == nil,
      "created one named " .. tostring(applied.fixedName) .. " - a second apply would destroy the live one in place")

-- The host re-sends every look for late joiners. Re-applying an unchanged one
-- is how 1.7.0's first version crashed a guest; it must be a no-op.
local createsBefore = applied.creates or 0
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, lookWire or "")
Chan.pump()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, npcWire or "")
Chan.pump()
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()
check("an unchanged look sent again is not applied again", (applied.creates or 0) == createsBefore,
      ("%d more material instance(s) created"):format((applied.creates or 0) - createsBefore))

-- Garbage collection frees an asset once nothing uses it, and loading it again
-- makes a NEW object. A second NPC must get the new one: handing out a cached
-- pointer to the freed one is what crashed 1.7.0's guests seven times.
shirt.__dead = true
local shirt2 = asset("/Game/VideoStore/asset/character/NPC_M_02/NPC_04_Shirt_M_02_bc.NPC_04_Shirt_M_02_bc")
H.staticObjects["/Game/VideoStore/asset/character/NPC_M_02/NPC_04_Shirt_M_02_bc.NPC_04_Shirt_M_02_bc"] = shirt2
applied.mids = {}
local secondNpc = H.spawn("AI_WalkBy_Character_C", {
    ["Current Task"] = 0,
    K2_GetActorLocation = function() return { X = 1031, Y = 1991, Z = 90 } end,
    Mesh = guestNpc.Mesh,
})
guestNpc.__dead = true          -- the first one despawned
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, npcWire or "")
Chan.pump()
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()
check("an asset freed since it was last used is never handed out again",
      applied.mids[1] ~= nil and applied.mids[1].tex == shirt2,
      applied.mids[1] and "got the freed texture" or "the second NPC was not restyled")
H.world.objects["AI_WalkBy_Character_C"] = nil
NpcSync.reset()

-- ------------------------- 6g'. what a guest's NPC never builds for itself --
-- MEASURED in 1.7.0: a guest's NPC never finishes its own start-up (Bind
-- Init waits for a GameMode, forever), so it glided with its walk frozen
-- (Character Scale 0 divides the play rate), was bald (the hair sat on the
-- capsule's centre), wore the default face, showed a thought bubble on every
-- NPC in town - and the guest's own AI Director spawned frozen extras.
do
    print("\n-- NPC size, hair, face, bubble and badge: host to guest --")
    sentStrings = {}
    UE._resetLookups()
    local P = "/Game/VideoStore/asset/character/"
    local function dyn(parentPath, vectors, scalars)
        local vec, sca = {}, {}
        for name, c in pairs(vectors or {}) do vec[#vec + 1] = { ParameterInfo = { Name = FName(name) }, ParameterValue = c } end
        for name, v in pairs(scalars or {}) do sca[#sca + 1] = { ParameterInfo = { Name = FName(name) }, ParameterValue = v } end
        return H.obj("MaterialInstanceDynamic", { __isActor = false, Parent = asset(P .. parentPath),
            TextureParameterValues = tarray({}), VectorParameterValues = tarray(vec), ScalarParameterValues = tarray(sca) })
    end
    local paths = {
        body  = P .. "NPC_M_01/SK_CHA_M_01.SK_CHA_M_01",
        skin  = "NPC_M_01/MI_CHA_M-01_Skin_01.MI_CHA_M-01_Skin_01",
        mouth = "face/MI_CHA_Face_Mouth-01.MI_CHA_Face_Mouth-01",
        eye   = "face/MI_CHA_Face_Eye-01.MI_CHA_Face_Eye-01",
        hair  = P .. "mesh/hair/NPC_Hair_M_04.NPC_Hair_M_04",
        brown = "hair/MI_CHA_Hair_Brown.MI_CHA_Hair_Brown",
        specs = P .. "NPC_Dealer/NPC_Glasses_M_01.NPC_Glasses_M_01",
        icon  = "/Game/VideoStore/asset/prop/Popcorn/T_UI_Popcorn-Request_Normal.T_UI_Popcorn-Request_Normal",
    }
    local tone = { R = 0.6, G = 0.41, B = 0.21 }
    local hostMat = {
        [0] = dyn(paths.skin),
        [5] = dyn(paths.mouth, nil, { Frame = 0.96 }),
        [6] = dyn(paths.eye, { ["Skin Tone"] = tone }),
        [7] = dyn(paths.eye, { ["Skin Tone"] = tone }),
    }
    local hairColour = dyn(paths.brown)
    local icon = asset(paths.icon)
    H.spawn("AI_Employee_Character_C", {
        ["Current Task"] = 2, ["Sub Task"] = 3, ["Pick Up Level"] = 0, ["Has Basket"] = false,
        ["Is Holding something"] = false, ["Current Emotion"] = 7,
        ["Character Scale"] = 0.996, ["Max Speed Walk Scale"] = 0.8,
        ["Eyelid Base Height"] = { X = 0.155, Y = -0.144, Z = 0.0 },
        ["Client Name"] = FText("Adam"),
        K2_GetActorLocation = function() return { X = 1734, Y = -1482, Z = 90 } end,
        Mesh = H.obj("SkeletalMeshComponent", { __isActor = false,
            SkeletalMesh = asset(paths.body),
            GetNumMaterials = function() return 8 end,
            GetMaterial = function(_, i) return hostMat[i] end }),
        Hair = H.obj("StaticMeshComponent", { __isActor = false,
            IsVisible = function() return true end,
            StaticMesh = asset(paths.hair),
            GetMaterial = function(_, i) if i == 0 then return hairColour end end }),
        -- Rolled without a beard: the host's Blueprint DESTROYS the component.
        ["Facial-Hair"] = H.obj("StaticMeshComponent", { __isActor = false, __dead = true }),
        -- Sunglasses, where a genre-2 NPC's own loader puts them: the socket
        -- plus Vec(0,1,2.5).
        ["Facial-Accesory"] = H.obj("StaticMeshComponent", { __isActor = false,
            IsVisible = function() return true end,
            StaticMesh = asset(paths.specs),
            RelativeLocation = { X = 0, Y = 1, Z = 2.5 },
            GetMaterial = function() return nil end }),
        Bubble_Anchor = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = 0, Y = 43.8, Z = 62.2 } }),
        Widget3D_QuestRequest = H.obj("WidgetComponent", { __isActor = false,
            IsVisible = function() return true end,
            GetWidget = function() return { Front = { Brush = { ResourceObject = icon } } } end }),
    })
    UE.beginFrame()
    NpcSync.tickHost(5000.0)
    local stateWire, lookWire2 = nil, nil
    for _, w in ipairs(sentStrings) do
        if w:find("|npcs|", 1, true) then stateWire = w end
        if w:find("|npca|", 1, true) then lookWire2 = w end
    end
    check("the host sends what a guest's NPC cannot work out: size, walk rate, eyelids, badge",
          lookWire2 ~= nil and lookWire2:find("cs=0.996", 1, true) ~= nil and lookWire2:find("ws=0.800", 1, true) ~= nil
          and lookWire2:find("eb=0.155,-0.144", 1, true) ~= nil and lookWire2:find("nm=Adam", 1, true) ~= nil,
          lookWire2 or "<no npca message>")
    local noBeard = lookWire2 ~= nil and (lookWire2:find("|f=|", 1, true) ~= nil or lookWire2:match("|f=$") ~= nil)
    check("and the hair with its colour, the face's materials, and no beard",
          noBeard and lookWire2:find("NPC_Hair_M_04", 1, true) ~= nil
          and lookWire2:find("MI_CHA_Hair_Brown", 1, true) ~= nil and lookWire2:find("MI_CHA_Face_Mouth-01", 1, true) ~= nil,
          lookWire2 or "<no npca message>")
    check("its state says the thought bubble is up, and with which icon",
          stateWire ~= nil and stateWire:find(",7,1," .. paths.icon, 1, true) ~= nil, stateWire or "<no npcs message>")

    -- The guest's copy: the class defaults, Role SimulatedProxy, nothing built.
    H.world.objects["AI_Employee_Character_C"] = nil
    for _, k in ipairs({ "skin", "mouth", "eye", "brown" }) do H.staticObjects[P .. paths[k]] = asset(P .. paths[k]) end
    for _, k in ipairs({ "body", "hair", "icon", "specs" }) do H.staticObjects[paths[k]] = asset(paths[k]) end
    local got = { creates = 0, params = {}, morph = {} }
    local guestMat = {}
    local function guestMid(slot, parent)
        return H.obj("MaterialInstanceDynamic", { __isActor = false, Parent = parent,
            SetTextureParameterValue = function() end,
            SetVectorParameterValue = function(_, n, c) got.params[slot .. ":" .. n:ToString()] = c end,
            SetScalarParameterValue = function(_, n, v) got.params[slot .. ":" .. n:ToString()] = v end })
    end
    local FACE = { Mouth = 5, EyeL = 6, EyeR = 7 }
    local guestStaff = H.spawn("AI_Employee_Character_C", {
        Role = 1, ["Character Scale"] = 0.0, ["Max Speed Walk Scale"] = 1.0, ["Current Task"] = 0,
        K2_GetActorLocation = function() return { X = 1736, Y = -1480, Z = 90 } end,
        K2_DestroyActor = function() got.wronglyRemoved = true end,
        Mesh = H.obj("SkeletalMeshComponent", { __isActor = false,
            SetSkinnedAssetAndUpdate = function() end,
            GetMaterialIndex = function(_, n) return FACE[n:ToString()] or -1 end,
            GetMaterial = function(_, i) return guestMat[i] end,
            CreateDynamicMaterialInstance = function(_, i, parent)
                got.creates = got.creates + 1
                guestMat[i] = guestMid(i, parent)
                return guestMat[i]
            end,
            SetWorldScale3D = function(_, v) got.scale = v end,
            SetMorphTarget = function(_, n, v) got.morph[n:ToString()] = v end }),
        Hair = H.obj("StaticMeshComponent", { __isActor = false,
            SetStaticMesh = function(_, m) got.hairMesh = m end,
            SetVisibility = function(_, v) got.hairShown = v end,
            GetMaterial = function() return nil end,
            CreateDynamicMaterialInstance = function(_, i, parent) got.hairColour = parent return guestMid("hair" .. i, parent) end }),
        ["Facial-Hair"] = H.obj("StaticMeshComponent", { __isActor = false,
            SetVisibility = function(_, v) got.beardShown = v end }),
        ["Facial-Accesory"] = H.obj("StaticMeshComponent", { __isActor = false,
            RelativeLocation = { X = 0, Y = 0, Z = 0 },
            SetStaticMesh = function(_, m) got.specsMesh = m end,
            SetVisibility = function(_, v) got.specsShown = v end,
            GetMaterial = function() return nil end,
            K2_SetRelativeLocation = function(self, v) self.RelativeLocation = v got.specsAt = v end }),
        -- The NPC's own attach snaps every piece onto the socket (relative 0).
        ["Attach Child to Skeletal"] = function(self)
            got.attached = (got.attached or 0) + 1
            local a = self["Facial-Accesory"]
            if a then a.RelativeLocation = { X = 0, Y = 0, Z = 0 } got.specsAt = a.RelativeLocation end
        end,
        Bubble_Anchor = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = 0, Y = 43.8, Z = 62.8 },
            K2_SetRelativeLocation = function(self, v) self.RelativeLocation = v got.anchorZ = v.Z end,
            K2_SetWorldRotation = function(_, r) got.turn = r end }),
        Widget3D_QuestRequest = H.obj("WidgetComponent", { __isActor = false,
            SetVisibility = function(_, v) got.bubble = v end,
            GetWidget = function() return { Front = { SetBrushFromTexture = function(_, t) got.icon = t end } } end }),
        Staff_NameSticker = H.obj("ChildActorComponent", { __isActor = false,
            ChildActor = H.obj("Staff_NameSticker_C", { ["Update Staff Name"] = function(_, n) got.badge = n end }) }),
    })
    local function deliver(...)
        H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
        UE.beginFrame()
        for _, wire in ipairs({ ... }) do
            H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, wire)
            Chan.pump()
        end
    end
    deliver(lookWire2 or "", stateWire or "")
    check("a guest's NPC gets the host's size, so its walk is no longer divided by zero",
          math.abs((guestStaff["Character Scale"] or 0) - 0.996) < 0.001 and got.scale ~= nil
          and math.abs((got.scale.X or 0) - 0.996) < 0.001 and math.abs((guestStaff["Max Speed Walk Scale"] or 0) - 0.8) < 0.001,
          ("scale %s, walk %s"):format(tostring(guestStaff["Character Scale"]), tostring(guestStaff["Max Speed Walk Scale"])))
    check("its bubble rides at the host's height, set once", math.abs((got.anchorZ or 0) - 62.2) < 0.01,
          tostring(got.anchorZ))
    check("its hair is put on, in the host's colour, and onto the head",
          got.hairMesh ~= nil and got.hairShown == true and got.hairColour ~= nil and (got.attached or 0) >= 1,
          ("mesh %s shown %s colour %s attached %s"):format(tostring(got.hairMesh), tostring(got.hairShown),
              tostring(got.hairColour), tostring(got.attached)))
    check("a beard the host's NPC was rolled without is hidden", got.beardShown == false, tostring(got.beardShown))
    check("the host sends where its sunglasses sit on the head",
          lookWire2 ~= nil and lookWire2:find("al=0.00,1.00,2.50", 1, true) ~= nil, lookWire2 or "<no npca message>")
    local at = got.specsAt or {}
    check("a guest's NPC wears its sunglasses where the host's does, not snapped into the face by the attach",
          got.specsMesh == H.staticObjects[paths.specs] and got.specsShown == true
          and math.abs((at.Y or 0) - 1) < 0.01 and math.abs((at.Z or 0) - 2.5) < 0.01,
          ("mesh %s shown %s at %s,%s,%s"):format(tostring(got.specsMesh), tostring(got.specsShown),
              tostring(at.X), tostring(at.Y), tostring(at.Z)))
    check("its mouth and face show the host's emotion",
          math.abs((got.params["5:Frame"] or -1) - 0.96) < 0.001 and math.abs((got.morph.Surprised or 9) + 0.2) < 0.001
          and math.abs((got.morph.Angry or 9) - 0.3) < 0.001,
          ("frame %s surprised %s angry %s"):format(tostring(got.params["5:Frame"]), tostring(got.morph.Surprised),
              tostring(got.morph.Angry)))
    local lid = got.params["6:Eyelid"]
    check("its eyes are open at the host's height, in its skin tone",
          lid ~= nil and math.abs(lid.R - 0.155) < 0.001 and math.abs(lid.G + 0.144) < 0.001
          and got.params["7:Eyelid"] ~= nil and got.params["6:Skin Tone"] ~= nil, lid and "" or "no eyelid set")
    check("its thought bubble is up, with the host's icon", got.bubble == true and got.icon == H.staticObjects[paths.icon],
          ("shown %s icon %s"):format(tostring(got.bubble), tostring(got.icon)))
    check("a member of staff wears the name the host gave them",
          got.badge ~= nil and got.badge.__fname == true and got.badge:ToString() == "Adam", tostring(got.badge))

    -- The host's NPC turns its bubble to its player every tick; the guest's
    -- copy has no tick of its own, so the guest turns it to the guest.
    local me = UE.vec(UE.GetPawn() and UE.GetPawn():K2_GetActorLocation())
    NpcSync.tickGuest(6000.0)
    local want = me and math.deg(math.atan(me.Y - (-1480), me.X - 1736)) or nil
    check("a bubble that is up is turned to the guest",
          want ~= nil and got.turn ~= nil and math.abs((got.turn.Yaw or 999) - want) < 0.5 and got.turn.pitch ~= nil,
          ("turned to %s, wanted %s"):format(tostring(got.turn and got.turn.Yaw), tostring(want)))

    -- The emotion changes and the bubble closes: the face is re-drawn, the
    -- look is not rebuilt.
    local createsBefore = got.creates
    local calmer = (stateWire or ""):gsub(",7,1,[^;|]*", ",1,0,")
    deliver(calmer)
    check("a new emotion re-draws only the face",
          math.abs((got.params["5:Frame"] or -1) - 0.24) < 0.001 and got.creates == createsBefore,
          ("frame %s, %d material(s) created"):format(tostring(got.params["5:Frame"]), got.creates - createsBefore))
    check("a bubble the host closes closes on the guest", got.bubble == false, tostring(got.bubble))

    -- The guest's own AI Director: its spawn timer stopped, its NPCs removed.
    UE._resetLookups()
    local timerOn, cleared, removed = true, nil, 0
    local director = H.spawn("AI_Director_C", {})
    local ksl = H.obj("KismetSystemLibrary", { __isActor = false,
        K2_IsTimerActive = function(_, o, name) return o == director and name == "Event - Timer" and timerOn end,
        K2_ClearTimer = function(_, o, name) if o == director then cleared = name timerOn = false end end })
    H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = ksl
    H.spawn("AI_WalkBy_Character_C", { Role = 3,
        K2_GetActorLocation = function() return { X = 4637, Y = -1148, Z = 200 } end,
        K2_DestroyActor = function(self) self.__dead = true removed = removed + 1 end })
    UE.beginFrame()
    NpcSync.tickGuest(6010.0)
    check("a guest stops its own AI Director spawning NPCs", cleared == "Event - Timer", tostring(cleared))
    check("and removes the NPCs its own game spawned, never the host's",
          removed == 1 and got.wronglyRemoved ~= true, ("%d removed, host's removed: %s"):format(removed, tostring(got.wronglyRemoved)))

    ksl.__dead = true
    H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = nil
    for _, cls in ipairs({ "AI_Employee_Character_C", "AI_WalkBy_Character_C", "AI_Director_C" }) do H.world.objects[cls] = nil end
    H.theWorld.NetDriver.ServerConnection = nil
    NpcSync.reset()
    UE._resetLookups()
    UE.beginFrame()
end

-- --------------------------------------- 6h. a guest's presses, upstream --

print("\n-- guest actions: guest to host --")
local actions = {}
Chan.onAction(function(pc, code, loc, rot) actions[#actions + 1] = { pc = pc, code = code, loc = loc, rot = rot } end)
upSends = {}
-- SEEN (17 Nov 2026, 1% loss): a guest's click the host never replayed. Both
-- copies of a press left in the same frame - one packet. Now: one copy at
-- once, two more in later frames, each press numbered so the host knows a
-- late copy from a second press. (In a block: the main chunk is at Lua's
-- limit of 200 locals.)
do
local sendClockWas = os.clock
local sendT = sendClockWas()
os.clock = function() return sendT end
Chan._forgetActions()
check("a guest sends an action with its camera: one copy at once",
      Chan.sendAction(2, { X = 2075, Y = -1190, Z = 156 }, { Pitch = -9, Yaw = 180, Roll = 0 }) == 1 and #upSends == 1,
      ("%d send(s) at once"):format(#upSends))
check("the action rides in Roll, away from 0 and the legacy mark: the nearest whole number is the code",
      upSends[1] and math.floor(upSends[1].rot.Roll + 0.5) == 102 and math.abs(upSends[1].rot.Roll - 102) <= 0.4,
      tostring(upSends[1] and upSends[1].rot.Roll))
Chan.pump()
check("the other copies do not leave in the same frame", #upSends == 1 and Chan.hasWork() == true,
      ("%d send(s)"):format(#upSends))
sendT = sendT + 0.06
Chan.pump()
local afterSecond = #upSends
sendT = sendT + 0.033
Chan.pump()
local afterNextFrame = #upSends
sendT = sendT + 0.07
Chan.pump()
sendT = sendT + 0.5
Chan.pump()
check("they leave one at a time, in later frames: three copies in all, each the same",
      afterSecond == 2 and afterNextFrame == 2 and #upSends == 3 and Chan.hasWork() == false
      and upSends[3].rot.Roll == upSends[1].rot.Roll and upSends[2].loc.X == 2075,
      ("%d, %d, then %d send(s)"):format(afterSecond, afterNextFrame, #upSends))
os.clock = sendClockWas
end
check("the pitch rides too, in the casing the engine reads",
      upSends[1] and upSends[1].rot.pitch == -9 and upSends[1].rot.Pitch == -9,
      upSends[1] and ("pitch=%s Pitch=%s"):format(tostring(upSends[1].rot.pitch),
                                                  tostring(upSends[1].rot.Pitch)))

for _, s_ in ipairs(upSends) do upHook(rpcGuestPC, s_.loc, s_.rot) end
Chan.pump()
check("the host decodes it once (three copies, unreliable)", #actions == 1 and actions[1].code == 2,
      ("%d action(s), code %s"):format(#actions, tostring(actions[1] and actions[1].code)))
do
    -- A copy held up on the way for two seconds is still that press, not a new one.
    local clockWas = os.clock
    local t = clockWas()
    os.clock = function() return t + 2.0 end
    upHook(rpcGuestPC, upSends[3].loc, upSends[3].rot)
    Chan.pump()
    os.clock = clockWas
    check("a copy that arrives two seconds late is not a second press", #actions == 1, ("%d action(s)"):format(#actions))
    -- The first copy lost on the way: the second is the press.
    local lone = {}
    upSends = lone
    t = t + 30
    os.clock = function() return t end
    Chan._forgetActions()
    Chan.sendAction(3, { X = 5, Y = 6, Z = 7 }, { Pitch = 1, Yaw = 2, Roll = 0 })
    t = t + 0.06
    Chan.pump()
    check("(a second copy was sent)", #lone == 2, ("%d send(s)"):format(#lone))
    if lone[2] then upHook(rpcGuestPC, lone[2].loc, lone[2].rot) end       -- lone[1] never arrives
    Chan.pump()
    os.clock = clockWas
    check("a press whose first copy is lost on the way still reaches the host, once",
          #actions == 2 and actions[2].code == 3 and actions[2].loc.X == 5,
          ("%d action(s), code %s"):format(#actions, tostring(actions[2] and actions[2].code)))
    table.remove(actions, 2)
    -- MEASURED (18 Nov 2026, 10% loss): a press whose first two copies were
    -- lost arrived late, on top of the next press of the same action - and
    -- the old "within 40 ms is one press" rule dropped that one.
    Chan._forgetActions()
    local late, nextOne = {}, {}
    t = t + 30
    os.clock = function() return t end
    upSends = late
    Chan.sendAction(1, { X = 9, Y = 9, Z = 9 }, { Pitch = 0, Yaw = 0, Roll = 0 })
    t = t + 0.06  Chan.pump()
    t = t + 0.21  Chan.pump()
    upSends = nextOne
    Chan.sendAction(1, { X = 9, Y = 9, Z = 9 }, { Pitch = 0, Yaw = 0, Roll = 0 })     -- the next click, same aim
    local before = #actions
    if late[3] and nextOne[1] then
        upHook(rpcGuestPC, late[3].loc, late[3].rot)            -- only the third copy of the first press arrives...
        t = t + 0.01
        upHook(rpcGuestPC, nextOne[1].loc, nextOne[1].rot)      -- ...ten milliseconds before the next press
    end
    Chan.pump()
    os.clock = clockWas
    check("a late copy of one press landing on top of the next press does not swallow it",
          #late == 3 and #actions - before == 2, ("%d copies, %d press(es)"):format(#late, #actions - before))
    for i = #actions, before + 1, -1 do table.remove(actions, i) end
    Chan._forgetActions()
    upSends = {}
end
do
    -- A late copy is an OLD press. For a click it is still the click; for
    -- the newest value of something (the wheel's count, a drag's camera, "I
    -- got up") an older one heard after a newer one would put the host back.
    local clockWas = os.clock
    local t = clockWas() + 200
    os.clock = function() return t end
    Chan._forgetActions()
    Chan.newestOnly(39)                               -- as carrysync.lua does for the wheel
    local function press(code, yaw)
        local got = {}
        upSends = got
        Chan.sendAction(code, { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = yaw, Roll = 0 })
        return got[1]
    end
    local older, newer = press(39, 3), press(39, 4)
    local before = #actions
    upHook(rpcGuestPC, newer.loc, newer.rot)          -- the newer count is heard first...
    t = t + 0.25
    upHook(rpcGuestPC, older.loc, older.rot)          -- ...the older one a quarter of a second late
    Chan.pump()
    check("of something's newest value, an older one heard after a newer one is dropped",
          #actions - before == 1 and actions[#actions].rot.Yaw == 4,
          ("%d action(s), yaw %s"):format(#actions - before, tostring(actions[#actions] and actions[#actions].rot.Yaw)))
    local third = press(39, 5)
    upHook(rpcGuestPC, third.loc, third.rot)
    Chan.pump()
    check("and the next one after it is acted on", #actions - before == 2 and actions[#actions].rot.Yaw == 5,
          ("%d action(s)"):format(#actions - before))
    for i = #actions, before + 1, -1 do table.remove(actions, i) end
    local firstClick, secondClick = press(1, 10), press(1, 20)
    upHook(rpcGuestPC, secondClick.loc, secondClick.rot)
    t = t + 0.25
    upHook(rpcGuestPC, firstClick.loc, firstClick.rot)
    Chan.pump()
    check("a click heard late, after a newer click, is still a click - and both are done in the order pressed",
          #actions - before == 2 and actions[before + 1].rot.Yaw == 10 and actions[before + 2].rot.Yaw == 20,
          ("%d action(s), yaw %s then %s"):format(#actions - before,
              tostring(actions[before + 1] and actions[before + 1].rot.Yaw),
              tostring(actions[before + 2] and actions[before + 2].rot.Yaw)))
    -- A drag sample heard after the release that ended the drag (machines.lua names 14-16).
    require("machines")
    local sample, release = press(16, 30), press(15, 31)
    local had = #actions
    upHook(rpcGuestPC, release.loc, release.rot)
    t = t + 0.25
    upHook(rpcGuestPC, sample.loc, sample.rot)
    Chan.pump()
    check("a drag sample heard after the release that ended the drag is not replayed",
          #actions - had == 1 and actions[#actions].code == 15, ("%d action(s)"):format(#actions - had))
    for i = #actions, before + 1, -1 do table.remove(actions, i) end
    -- REPORTED (18 Nov 2026): "the return desk is laggy". A drag's camera goes
    -- thirty times a second, each sample once: the next is on its way before
    -- a second copy of this one would be.
    Chan._forgetActions()
    local drag = {}
    upSends = drag
    Chan.sendAction(16, { X = 1, Y = 2, Z = 3 }, { Pitch = 0, Yaw = 5, Roll = 0 }, true)
    t = t + 0.5
    Chan.pump()
    check("a drag's sample is sent once, with no later copies", #drag == 1 and Chan.hasWork() == false,
          ("%d send(s)"):format(#drag))
    -- Thirty samples a second, numbered, would run through half the round of
    -- numbers in half a second: after a gap that long the let-go would read
    -- as an old press and be dropped. They travel under the last press's number.
    Chan._forgetActions()
    local stream = {}
    upSends = stream
    Chan.sendAction(1, { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = 0, Roll = 0 })           -- the press
    for i = 1, 40 do Chan.sendAction(16, { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = i, Roll = 0 }, true) end
    Chan.sendAction(15, { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = 99, Roll = 0 })         -- the let-go
    local had = #actions
    upHook(rpcGuestPC, stream[1].loc, stream[1].rot)
    upHook(rpcGuestPC, stream[2].loc, stream[2].rot)                                        -- one sample, then a gap:
    upHook(rpcGuestPC, stream[41].loc, stream[41].rot)                                      -- the last sample...
    upHook(rpcGuestPC, stream[42].loc, stream[42].rot)                                      -- ...and the let-go
    upHook(rpcGuestPC, stream[30].loc, stream[30].rot)                                      -- a sample held up on the way
    Chan.pump()
    check("after a gap in a drag the last samples and the let-go are still heard - and a sample after the let-go is not",
          #stream == 42 and #actions - had == 4 and actions[#actions].code == 15,
          ("%d sent, %d heard, last code %s"):format(#stream, #actions - had, tostring(actions[#actions] and actions[#actions].code)))
    for i = #actions, had + 1, -1 do table.remove(actions, i) end
    -- The button held with the camera still: every sample is the same six
    -- numbers, and every one of them is heard (the cursor's own event runs
    -- on each frame the button is down).
    Chan._forgetActions()
    local still = {}
    upSends = still
    Chan.sendAction(1, { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = 0, Roll = 0 })
    for _ = 1, 5 do Chan.sendAction(16, { X = 7, Y = 7, Z = 7 }, { Pitch = -10, Yaw = 45, Roll = 0 }) end
    had = #actions
    for i = 2, 6 do upHook(rpcGuestPC, still[i].loc, still[i].rot) end
    Chan.pump()
    check("samples of a drag from a camera that has not moved are all heard, not taken for copies",
          #still == 6 and #actions - had == 5, ("%d sent, %d heard"):format(#still, #actions - had))
    for i = #actions, had + 1, -1 do table.remove(actions, i) end
    local MirrorFast = require("mirror")
    local busyBefore = MirrorFast.busy()
    MirrorFast.poke()
    check("while a guest's drag is replayed the host looks at the moving parts on every pass of the fast pump",
          busyBefore == false and MirrorFast.busy() == true)
    t = t + 1.0
    check("and stops doing so a moment after the drag's last word", MirrorFast.busy() == false)
    os.clock = clockWas
    Chan._forgetActions()
    upSends = {}
end
do
    -- IN THE ORDER THEY WERE PRESSED (rpcchan.lua). STILL OPEN in 1.9.5 as
    -- first written: when the first two copies of a click were lost, its third
    -- came a quarter of a second late, and a click made in between was done
    -- first. The host now holds a press back while the one before it is missing.
    local clockWas = os.clock
    local t = clockWas() + 400
    os.clock = function() return t end
    Chan._forgetActions()
    local O = { got = {} }
    function O.press(code, yaw)
        local got = {}
        upSends = got
        Chan.sendAction(code, { X = 1, Y = 1, Z = 1 }, { Pitch = 0, Yaw = yaw, Roll = 0 })
        t = t + 0.06  Chan.pump()
        t = t + 0.25  Chan.pump()
        t = t - 0.31                       -- (the copies are made; back to the moment of the press)
        return got
    end
    function O.heard(from) local out = {} for i = from + 1, #actions do out[#out + 1] = actions[i].rot.Yaw end return table.concat(out, ",") end
    -- A press acted on first: the order goes on from it, as in a session.
    local first = O.press(1, 1)
    upHook(rpcGuestPC, first[1].loc, first[1].rot)
    Chan.pump()
    local before = #actions
    local take, put = O.press(1, 2), O.press(2, 3)        -- a pick-up, then a put-away
    check("(three copies of each press)", #take == 3 and #put == 3, ("%d and %d"):format(#take, #put))
    upHook(rpcGuestPC, put[1].loc, put[1].rot)            -- the put-away arrives; the pick-up's first two copies were lost
    Chan.pump()
    check("a press whose predecessor has not arrived is held back, not done first",
          #actions == before and Chan.hasWork() == true, "done at once: " .. O.heard(before))
    t = t + 0.25
    upHook(rpcGuestPC, take[3].loc, take[3].rot)          -- the pick-up's third copy, a quarter of a second late
    Chan.pump()
    check("when it arrives both are done, in the order pressed",
          #actions - before == 2 and actions[before + 1].rot.Yaw == 2 and actions[before + 2].rot.Yaw == 3,
          "heard " .. O.heard(before))
    check("and nothing is left held", Chan.hasWork() == false, "still held")

    -- A press lost altogether: the one after it waits HOLD_FOR, then goes.
    before = #actions
    local lost, after = O.press(1, 4), O.press(1, 5)
    upHook(rpcGuestPC, after[1].loc, after[1].rot)
    Chan.pump()
    t = t + 0.3  Chan.pump()
    check("(still waiting for it 0.3 s on)", #actions == before, "heard " .. O.heard(before))
    t = t + 0.15  Chan.pump()
    check("a press whose predecessor never comes is done 0.4 s after it arrived",
          #actions - before == 1 and actions[#actions].rot.Yaw == 5, "heard " .. O.heard(before))
    upHook(rpcGuestPC, lost[3].loc, lost[3].rot)          -- and then the lost one turns up after all
    Chan.pump()
    check("one that turns up after that is behind a press already done: dropped, not done out of order",
          #actions - before == 1 and Chan.stats().late >= 1, "heard " .. O.heard(before))
    check("and the next press after that is done at once", (function()
        local n = O.press(1, 6)
        upHook(rpcGuestPC, n[1].loc, n[1].rot)
        Chan.pump()
        return actions[#actions].rot.Yaw == 6
    end)(), "heard " .. O.heard(before))

    -- A drag: the button's press, its first two copies lost, and its samples
    -- (sent once, under the press's number) arriving first. The cursor must
    -- hear the button go down before it hears it held.
    before = #actions
    local down = O.press(1, 10)
    local samples = {}
    for i = 1, 5 do
        upSends = {}
        Chan.sendAction(16, { X = 1, Y = 1, Z = 1 }, { Pitch = 0, Yaw = 10 + i, Roll = 0 }, true)
        samples[i] = upSends[1]
    end
    for i = 1, 3 do upHook(rpcGuestPC, samples[i].loc, samples[i].rot) t = t + 0.03 Chan.pump() end
    check("a drag's samples whose press has not arrived wait for it", #actions == before, "heard " .. O.heard(before))
    upHook(rpcGuestPC, down[3].loc, down[3].rot)
    upHook(rpcGuestPC, samples[4].loc, samples[4].rot)
    Chan.pump()
    check("the press first, then its samples in the order they were sent",
          O.heard(before) == "10,11,12,13,14", "heard " .. O.heard(before))
    -- The wait is counted from the first thing held, never put off by the
    -- samples that keep coming (thirty a second).
    before = #actions
    local gone = O.press(1, 20)
    local _ = gone
    local t0 = t
    for i = 1, 20 do
        upSends = {}
        Chan.sendAction(16, { X = 1, Y = 1, Z = 1 }, { Pitch = 0, Yaw = 20 + i * 0.01, Roll = 0 }, true)
        upHook(rpcGuestPC, upSends[1].loc, upSends[1].rot)
        t = t + 0.03
        Chan.pump()
    end
    check("samples arriving all the while do not put the wait off: they go 0.4 s after the first was held",
          #actions - before == 20 and t - t0 >= 0.4, ("%d heard after %.2f s"):format(#actions - before, t - t0))

    -- A press whose first copy could not be sent gives its number back: the
    -- next press is the next number, and the host waits for nothing.
    before = #actions
    local okSend = hostPC.ServerSetSpectatorLocation
    hostPC.ServerSetSpectatorLocation = function() error("not now") end
    local refused = Chan.sendAction(1, { X = 1, Y = 1, Z = 1 }, { Pitch = 0, Yaw = 30, Roll = 0 })
    hostPC.ServerSetSpectatorLocation = okSend
    local nextOne = O.press(1, 31)
    upHook(rpcGuestPC, nextOne[1].loc, nextOne[1].rot)
    Chan.pump()
    check("a press that could not be sent uses up no number: the next one is done at once",
          refused == 0 and #actions - before == 1 and actions[#actions].rot.Yaw == 31, "heard " .. O.heard(before))
    for i = #actions, 2, -1 do table.remove(actions, i) end
    os.clock = clockWas
    Chan._forgetActions()
    upSends = {}
end
check("the camera survives the trip", actions[1] and actions[1].loc.X == 2075 and actions[1].rot.Yaw == 180,
      "location or rotation mangled")
-- Two real clicks a tenth of a second apart (counting change out of the
-- drawer) are two presses: same action, same aim, different numbers.
do
    local clockWas = os.clock
    local t = clockWas() - 10         -- behind: a later section's first click must not look like a repeat
    os.clock = function() return t end
    for _, gap in ipairs({ 0, 0.1 }) do
        t = t + gap
        upSends = {}
        Chan.sendAction(1, { X = 1, Y = 1, Z = 1 }, { Pitch = 0, Yaw = 0, Roll = 0 })
        for _, s_ in ipairs(upSends) do upHook(rpcGuestPC, s_.loc, s_.rot) end
    end
    local before = #actions
    Chan.pump()
    os.clock = clockWas
    check("two clicks a tenth of a second apart are two presses on the host", #actions - before == 2,
          ("%d press(es)"):format(#actions - before))
    for i = #actions, before + 1, -1 do table.remove(actions, i) end
end
upHook(rpcGuestPC, { X = 1, Y = 2, Z = 3 }, { Pitch = 0, Yaw = 10, Roll = 0 })
Chan.pump()
check("the engine's own spectator sync is still not an action", #actions == 1,
      ("%d action(s)"):format(#actions))

-- Without the native helper, GetPlayerController(0) would hand the guest's
-- tape to the HOST. Refusing is the only correct thing to do.
local GuestInput = require("guestinput")
local fired = 0
local guestPawnForReplay = H.spawn("Player_Character_C", {
    ["InpActEvt_Input_Secondary-Trigger_K2Node_EnhancedInputActionEvent_23"] = function() fired = fired + 1 end,
    ["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = function() fired = fired + 1 end,
    ["Look At Test"] = function() end,
})
rpcGuestPC.Pawn = guestPawnForReplay
GuestInput.init({})
UE.beginFrame()
-- Code 1 (LMB): a different action from the one above, so the double-send
-- collapse cannot be what stops it.
upHook(rpcGuestPC, { X = 10, Y = 20, Z = 30 }, { Pitch = 0, Yaw = 0, Roll = 101 })
Chan.pump()
check("with no native helper a guest's press is refused, not given to the host",
      fired == 0 and logHas("without RewindNative.dll"),
      ("the event fired %d time(s) with nothing redirecting player 0"):format(fired))
rpcGuestPC.Pawn = nil
for i, o in ipairs(H.world.objects["Player_Character_C"] or {}) do
    if o == guestPawnForReplay then table.remove(H.world.objects["Player_Character_C"], i) break end
end
UE.beginFrame()

-- -------------------- 6i. a guest's HUD: what they hold and look at --

print("\n-- guest HUD: what they hold and look at (the GameMode stand-in) --")
-- The DLL cannot run here: native\RewindNative\test_standin.cpp (run by
-- build.bat) tests its half - when it answers and when it must not. This is
-- the Lua half: the right objects, handed over by address, kept armed, stood
-- down and let go of before a map unloads, and switched off for good when a
-- run dies while it is unproven. In a block: the main chunk is at Lua's
-- limit of 200 locals.
do
local Native   = require("native")
local hudCfg   = require("config")
-- The feature on probation, as this copy's crash record says (safety.lua).
local function recordProbation()
    local file = require("safety")._state().file
    local fh = file and io.open(file, "r")
    if not fh then return nil end
    local op = nil
    for line in fh:lines() do
        if line == "end" then break end
        op = op or line:match("^probation (.+)$")
    end
    fh:close()
    return op
end
local GM_DEFAULT  = "/Game/VideoStore/core/gamemode/Core_Gamemode.Default__Core_Gamemode_C"
local UI_IFACE    = "/Game/VideoStore/core/blueprint/interface/Interface/UI_Interface.UI_Interface_C"
local HUD_LIBRARY = "/Game/VideoStore/core/blueprint/function/UI_Player_Interface.UI_Player_Interface_C"
local GETGAMEMODE = "/Script/Engine.GameplayStatics:GetGameMode"

local function addressed(className, addr)
    local o = H.obj(className, { __isActor = false })
    o.GetAddress = function() return addr end
    return o
end
local function fakeProp(name, offset, cls)
    return { GetFName = function() return FName(name) end,
             GetPropertyClass = function() return cls end,
             GetOffset_Internal = function() return offset end }
end
local function fileLine(path)
    local fh = io.open(path, "r")
    if not fh then return nil end
    local l = fh:read("l")
    fh:close()
    return l
end
local function logSince(mark, pattern)
    for i = mark + 1, #H.log do
        if H.log[i]:find(pattern, 1, true) then return true end
    end
    return false
end

-- Core_Gamemode_C's layout as the header dump has it: UberGraphFrame 0x328,
-- "UI Game Interface" 0x338.
H.staticObjects[UE.Paths.GameMode] = H.obj("BlueprintGeneratedClass", {
    __isActor = false,
    ForEachProperty = function(_, fn)
        fn(fakeProp("UberGraphFrame", 0x328))
        fn(fakeProp("Actor Gatherer", 0x330))
        fn(fakeProp("UI Game Interface", 0x338, H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })))
    end,
})
local gmDefault = addressed("Core_Gamemode_C", 0x5000)
H.staticObjects[GM_DEFAULT]  = gmDefault
H.staticObjects[UI_IFACE]    = addressed("Class", 0x6100)
H.staticObjects[HUD_LIBRARY] = addressed("BlueprintGeneratedClass", 0x6200)
H.staticObjects[GETGAMEMODE] = addressed("Function", 0x6300)

-- RewindNative.dll as the Lua side sees it.
local dll = {}
local function fakeDll(withStandIn)
    dll.arms, dll.hooks, dll.disarms, dll.armed, dll.handed, dll.reply = {}, {}, 0, false, 0, 1
    local e = {
        rt_version = function() return 2, "RewindNative (fake)" end,
        rt_hook_return = function() return 0xD8 end,
        rt_redirect_begin = function() return 0 end,
        rt_redirect_end = function() return 0 end,
        rt_unhook_all = function() return 0 end,
        rt_stats = function() return #dll.hooks, 0xD8, 0, 0 end,
        rt_read_ptr = function() return nil end,
    }
    if withStandIn then
        e.rt_hook_null = function(addr) dll.hooks[#dll.hooks + 1] = addr return 0xD8 end
        e.rt_standin_arm = function(...)
            dll.arms[#dll.arms + 1] = { ... }
            dll.armed = dll.reply == 1
            return dll.reply
        end
        e.rt_standin_disarm = function() dll.disarms = dll.disarms + 1 dll.armed = false return dll.handed end
        e.rt_standin_stats = function() return dll.armed and 1 or 0, 0, 0, dll.handed, 0 end
    end
    Native._fake(e)
end

-- A fresh hud.lua each time: what it decided in one case must not leak into
-- the next. main.lua keeps the one it booted with.
local hudT = 5000
local function freshHud()
    package.loaded["hud"] = nil
    local m = require("hud")
    m.init(hudCfg)
    return m
end
local function hudTicks(m, n, step)
    for _ = 1, n do
        hudT = hudT + step
        UE.beginFrame()
        m.tick(hudT)
    end
end
local function settled(m)
    hudTicks(m, 1, 1.0)       -- the pawn is seen
    hudTicks(m, 1, 9.0)       -- SETTLE later the HUD is found, then the stand-in
end

local guestConn = H.obj("NetConnection", { __isActor = false })
H.theWorld.NetDriver.ServerConnection = guestConn
local guestWidget = H.spawn("UI_Player_Interface_C", { GetAddress = function() return 0x7000 end })

fakeDll(true)
hudCfg.GuestHudDetails = nil          -- an old config.lua that never mentions it: on
local HudA = freshHud()
settled(HudA)
local a = dll.arms[1]
check("a guest's HUD wraps GetGameMode", dll.hooks[1] == 0x6300, tostring(dll.hooks[1]))
check("and arms the stand-in with the GameMode default, the widget, their offsets, the interface and the library",
      a ~= nil and a[1] == 0x5000 and a[2] == 0x7000 and a[3] == 0x328 and a[4] == 0x338
      and a[5] == 0x6100 and a[6] == 0x6200,
      a and table.concat(a, ", ") or "never armed")
check("the GameMode default now holds the guest's widget", gmDefault["UI Game Interface"] == guestWidget,
      tostring(gmDefault["UI Game Interface"]))
check("it is on probation while unproven", recordProbation() ~= nil, "not on probation in the record")
check("rt.native says it is armed", table.concat(Native.status(), "\n"):find("HUD stand-in: ARMED", 1, true) ~= nil,
      table.concat(Native.status(), " | "))

local armsBefore = #dll.arms
hudTicks(HudA, 3, 1.0)
check("an armed stand-in is left alone", #dll.arms == armsBefore, ("%d more arm(s)"):format(#dll.arms - armsBefore))
dll.armed = false                     -- the DLL stood down: something it relied on stopped being live
hudTicks(HudA, 3, 1.0)
check("one the DLL stood down is armed again", #dll.arms == armsBefore + 1,
      ("%d arm(s) since"):format(#dll.arms - armsBefore))

dll.handed = 40
hudTicks(HudA, 3, 1.0)
check("off probation once it has answered enough HUD calls",
      recordProbation() == nil and logHas("off probation"), "still on probation in the record")

-- What is in the guest's hands. The pick-up runs on the host; on the guest
-- only the attachment arrives (measured), so the pawn's own Set Object Hold -
-- which draws the product panel - is called to match the hand socket.
UE.beginFrame()
local myPawn = UE.GetPawn()
local handChildren, holdCalls = {}, {}
local socket = H.obj("SceneComponent", { __isActor = false,
    GetNumChildrenComponents = function() return #handChildren end,
    GetChildComponent = function(_, i) return handChildren[i + 1] end,
})
myPawn["AttachObject Socket"] = socket
myPawn["Set Object Hold"] = function(self, ...)
    holdCalls[#holdCalls + 1] = { n = select("#", ...), obj = (...) }
    self["Object Hold"] = (...)
end
local heldTape = H.spawn("videotape_C", {})
handChildren[1] = H.obj("SceneComponent", { __isActor = false, GetOwner = function() return heldTape end })
hudTicks(HudA, 2, 1.0)
check("a guest whose hand socket holds a tape has it set as the pawn's Object Hold",
      #holdCalls == 1 and holdCalls[1].obj == heldTape, ("%d call(s)"):format(#holdCalls))
hudTicks(HudA, 3, 1.0)
check("and only once while nothing changes", #holdCalls == 1, ("%d call(s)"):format(#holdCalls))
handChildren[1] = nil
hudTicks(HudA, 2, 1.0)
check("an emptied hand clears it, passing an explicit null",
      #holdCalls == 2 and holdCalls[2].obj == nil and holdCalls[2].n == 1,
      holdCalls[2] and ("%d argument(s)"):format(holdCalls[2].n) or "not cleared")
dll.armed, dll.reply = false, -2      -- stood down, and refusing for now
handChildren[1] = H.obj("SceneComponent", { __isActor = false, GetOwner = function() return heldTape end })
hudTicks(HudA, 3, 1.0)
check("without an armed stand-in the pawn is left alone", #holdCalls == 2, ("%d call(s)"):format(#holdCalls))
dll.reply = 1
hudTicks(HudA, 3, 1.0)                -- re-armed by the check
-- REPORTED (2 Dec 2026, the user playing a guest: "so broken"), MEASURED with
-- a per-frame recorder: the host's answer to a take moves two tapes, each by
-- itself - the one in hand onto the stack, the new one into the hand - and in
-- between the hand socket is empty. This emptied the guest's hand 67 ms after
-- every take, and its own game took the next click for an empty-handed one.
do
    local CS = require("carrysync")
    local clockWas, t = os.clock, 5000
    os.clock = function() return t end
    hudTicks(HudA, 1, 1.0)
    local n0 = #holdCalls
    local inHand = myPawn["Object Hold"]
    CS.pressed()
    handChildren[1] = nil
    t = t + 0.3
    hudTicks(HudA, 2, 0.3)
    check("a press on its way: an emptied hand socket does not empty the guest's hand",
          #holdCalls == n0 and myPawn["Object Hold"] == inHand, ("%d call(s)"):format(#holdCalls - n0))
    local nextTape = H.spawn("videotape_C", {})
    handChildren[1] = H.obj("SceneComponent", { __isActor = false, GetOwner = function() return nextTape end })
    t = t + 0.3
    hudTicks(HudA, 1, 0.3)
    check("nor does another tape there swap what this game has in hand", #holdCalls == n0,
          ("%d call(s)"):format(#holdCalls - n0))
    t = t + 2.0
    hudTicks(HudA, 1, 1.0)
    check("once the host's answer has had time, the hand is the host's",
          #holdCalls == n0 + 1 and holdCalls[#holdCalls].obj == nextTape, ("%d call(s)"):format(#holdCalls - n0))
    -- An empty hand here and a tape there: filled at once, press or not.
    myPawn["Object Hold"] = nil
    CS.pressed()
    t = t + 0.1
    hudTicks(HudA, 1, 0.3)
    check("but an empty hand is filled from the socket at once, even right after a press",
          #holdCalls == n0 + 2 and holdCalls[#holdCalls].obj == nextTape, ("%d call(s)"):format(#holdCalls - n0))
    t = -1e9
    CS.pressed()                       -- as if this guest had never pressed
    os.clock = clockWas
end
myPawn["AttachObject Socket"], myPawn["Set Object Hold"], myPawn["Object Hold"] = nil, nil, nil
H.world.objects["videotape_C"] = nil

local disarmsBefore = dll.disarms
H.loadMapHooks[#H.loadMapHooks]()
check("a map load stands it down before the world goes", dll.disarms == disarmsBefore + 1 and not dll.armed,
      ("%d disarm(s)"):format(dll.disarms - disarmsBefore))
check("and lets go of the widget on the GameMode default", gmDefault["UI Game Interface"] == nil,
      "the GameMode default still holds the old world's widget")

-- The host: a real GameMode, nothing to stand in for.
H.theWorld.NetDriver.ServerConnection = nil
fakeDll(true)
local HudE = freshHud()
settled(HudE)
check("the host never arms it", #dll.arms == 0 and #dll.hooks == 0, ("%d arm(s)"):format(#dll.arms))
H.theWorld.NetDriver.ServerConnection = guestConn

local mark = #H.log
fakeDll(true)
hudCfg.GuestHudDetails = false
local HudF = freshHud()
settled(HudF)
hudTicks(HudF, 3, 9.0)
check("Config.GuestHudDetails = false keeps it off", #dll.arms == 0 and #dll.hooks == 0
      and logSince(mark, "GuestHudDetails = false"), ("%d arm(s)"):format(#dll.arms))
hudCfg.GuestHudDetails = true

mark = #H.log
fakeDll(false)
local HudG = freshHud()
settled(HudG)
hudTicks(HudG, 3, 9.0)
check("an older RewindNative.dll still loads and says why there are no details",
      logSince(mark, "older than the mod") and gmDefault["UI Game Interface"] == nil,
      "no explanation, or the GameMode default was touched")
check("and says so once", (function()
    local n = 0
    for i = mark + 1, #H.log do if H.log[i]:find("older than the mod", 1, true) then n = n + 1 end end
    return n
end)() == 1, "repeated")

mark = #H.log
fakeDll(true)
dll.reply = -3                        -- the GameMode default has no event frame: cannot change
local HudH = freshHud()
settled(HudH)
check("a refusal that cannot change ends it", #dll.arms == 1 and logSince(mark, "no event frame"),
      ("%d arm(s)"):format(#dll.arms))
check("and lets go of the widget again", gmDefault["UI Game Interface"] == nil, "still pointed at the widget")
check("and does not leave it on probation", recordProbation() == nil, "left on probation")
hudTicks(HudH, 5, 30.0)
check("and never tries again", #dll.arms == 1, ("%d arm(s)"):format(#dll.arms))

-- A run that dies while the stand-in is unproven, with the engine running
-- (between ticks): nothing takes it off probation.
fakeDll(true)
local HudI = freshHud()
settled(HudI)
local op = recordProbation()
check("armed on probation", op ~= nil and dll.armed, "not armed, or not on probation")
local S6 = require("safety")
S6.phase(S6.IDLE)
-- The next launch comes long after the dead run's last write.
local deadRecord = S6._state().file
S6._forget()
do
    local fh = io.open(deadRecord, "r")
    local text = fh:read("a")
    fh:close()
    fh = io.open(deadRecord, "w")
    fh:write((text:gsub("beat %d+", "beat " .. (os.time() - 120))))
    fh:close()
end
S6.init()
S6.settle(nil)                        -- no crash-report check here: blamed as before
local crashedOp = S6._state().crashedOn
check("a run that died on probation switches it off at the next launch",
      op ~= nil and crashedOp == op and S6.isBlocked(op), tostring(crashedOp))
mark = #H.log
fakeDll(true)
local HudI2 = freshHud()
settled(HudI2)
check("and it stays off, saying why", #dll.arms == 0 and logSince(mark, "switched off after an earlier crash")
      and gmDefault["UI Game Interface"] == nil, ("%d arm(s)"):format(#dll.arms))
S6.reset()

-- Put the world back for the sections below.
Native._fake(nil)
hudCfg.GuestHudDetails = true
H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["UI_Player_Interface_C"] = nil
for _, p in ipairs({ UE.Paths.GameMode, GM_DEFAULT, UI_IFACE, HUD_LIBRARY, GETGAMEMODE }) do
    H.staticObjects[p] = nil
end
UE.beginFrame()
end

-- ------------------------------------------------- 7. crash breadcrumbs --
-- The record of what is in flight (safety.lua). What went wrong first, with two
-- copies of the game on one PC: a guest crashed inside "giving other players
-- a visible body", the host - same folder - deleted the shared breadcrumb on
-- its next guarded call, and the guest's next launch switched off the HUD
-- stand-in, which had merely been on probation.

print("\n-- crash breadcrumbs --")
do
local S = require("safety")
local BODIES  = "giving other players a visible body (Config.BorrowNpcBodies)"
local STANDIN = "showing a guest what they hold and look at (the HUD stand-in)"

local function slotFile(n) return ("RewindTogether-inflight.%d.txt"):format(n) end
local function readFile(p)
    -- Text mode: the record is written in text mode, so CRLF on Windows.
    local fh = io.open(p, "r")
    if not fh then return nil end
    local s = fh:read("a")
    fh:close()
    return s
end
local function writeFile(p, s)
    local fh = io.open(p, "wb")
    fh:write(s)
    fh:close()
end
local function clean()
    S._forget()
    for _, f in ipairs({ "RewindTogether-disabled.txt", "RewindTogether-inprogress.txt",
                         "RewindTogether-probation.txt" }) do os.remove(f) end
    for n = 1, 4 do os.remove(slotFile(n)) end
end
-- A record as a copy of the game leaves it; `beat` defaults to two minutes ago.
local function record(t)
    local lines = { "rt-inflight 1", "token " .. (t.token or "-"),
                    "beat " .. (t.beat or (os.time() - 120)), "phase " .. (t.phase or "-") }
    if t.probation then
        lines[#lines + 1] = "probation " .. t.probation
        for _, p in ipairs(t.probationPhases or {}) do lines[#lines + 1] = "probation-phase " .. p end
    end
    for _, g in ipairs(t.guards or {}) do lines[#lines + 1] = "guard " .. g end
    lines[#lines + 1] = "end"
    return table.concat(lines, "\n") .. "\n"
end
-- This process, as Safety sees it: two engine objects that live as long as
-- the process does. A new launch gets new addresses.
local gsCdo = H.staticObjects["/Script/Engine.Default__GameplayStatics"]
local gsAddress = gsCdo and gsCdo.GetAddress
local function launch(a, b)
    H.staticObjects["/Script/CoreUObject.Default__Object"] =
        H.obj("Object", { __isActor = false, GetAddress = function() return a end })
    if gsCdo then gsCdo.GetAddress = function() return b end end
    return ("%x-%x"):format(a, b)
end
local function since(m, pattern)
    for i = m + 1, #H.log do if H.log[i]:find(pattern, 1, true) then return true end end
    return false
end

clean()
launch(0x1000, 0x2000)
S.init()
local mine = S._state()
check("a copy of the game keeps its own record", mine.slot == 1 and readFile(slotFile(1)) ~= nil,
      tostring(mine.slot))

local during = nil
local ran, result = S.guard("pretend-risky", function()
    during = readFile(mine.file)
    return "done"
end)
check("guard runs and returns", ran and result == "done", tostring(result))
check("the record names it while it runs, on disk before it starts",
      during ~= nil and during:find("guard pretend-risky", 1, true) ~= nil, during)
local live = readFile(mine.file):match("^(.-)\nend\n") or ""
check("and not once it has returned", live ~= "" and not live:find("guard pretend-risky", 1, true), live)

local inner = nil
S.guard("outer op", function()
    S.guard("inner op", function() end)
    inner = readFile(mine.file)
end)
check("guards nest: an inner one returning puts the outer one back (the first version lost it)",
      inner ~= nil and inner:find("guard outer op\nend", 1, true) ~= nil, inner)

S.phase("Bodies.tick")
check("the tick phase is in the record", readFile(mine.file):find("phase Bodies.tick", 1, true) ~= nil,
      readFile(mine.file))

-- A crash inside a guard: what is on disk at that moment is what the next
-- launch reads.
local atCrash = nil
S.guard("pretend-risky", function() atCrash = readFile(mine.file) end)
clean()
writeFile(slotFile(1), (atCrash:gsub("beat %d+", "beat " .. (os.time() - 120))))
launch(0x1100, 0x2100)                        -- the next launch: a new process
local crashed = S.init()
check("detects what crashed", crashed == "pretend-risky", tostring(crashed))
check("blocks it afterwards", S.isBlocked("pretend-risky"))
local ran2 = S.guard("pretend-risky", function() error("should never run") end)
check("blocked operation does not run", ran2 == false)
S.reset()
check("reset clears the block", not S.isBlocked("pretend-risky"))

-- THE 1.7.0 INCIDENT. The host is copy 1, still running and writing its record
-- every tick; the guest was copy 2 and died dressing the host's pawn, with
-- the HUD stand-in on probation. The guest is started again.
clean()
local hostToken = ("%x-%x"):format(0x9000, 0x9100)
writeFile(slotFile(1), record({ token = hostToken, beat = os.time(), phase = "Spawn.tickHost",
                                guards = { "sending a message to the other player" } }))
writeFile(slotFile(2), record({ token = ("%x-%x"):format(0x3000, 0x3100), phase = "Bodies.tick",
                                probation = STANDIN, probationPhases = { "Hud.tick" },
                                guards = { BODIES } }))
launch(0x3200, 0x3300)
local m = #H.log
crashed = S.init()
S.report()
check("the restarted guest finds its own record, not the running host's", S._state().slot == 2,
      tostring(S._state().slot))
check("and blames what was in flight: the body, not the HUD stand-in",
      crashed == BODIES and S.isBlocked(BODIES) and not S.isBlocked(STANDIN), tostring(crashed))
check("says so", since(m, "The game crashed last time during") and since(m, BODIES), "not reported")
check("the running host's record is left alone", readFile(slotFile(1)):find(hostToken, 1, true) ~= nil,
      readFile(slotFile(1)))

-- With no guard in flight, a crash in another module's tick is not the
-- probation feature's.
clean()
writeFile(slotFile(1), record({ token = "aa-bb", phase = "Bodies.tick",
                                probation = STANDIN, probationPhases = { "Hud.tick" } }))
launch(0x4000, 0x4100)
m = #H.log
crashed = S.init()
S.report()
check("a crash in Bodies.tick with nothing in flight does not blame the stand-in on probation",
      crashed == nil and not S.isBlocked(STANDIN) and S.lastCrashPhase() == "Bodies.tick",
      tostring(crashed))
check("it reports the phase and switches nothing off",
      since(m, "running: Bodies.tick") and since(m, "nothing has"), "not reported")

clean()
writeFile(slotFile(1), record({ token = "aa-bb", phase = S.IDLE,
                                probation = STANDIN, probationPhases = { "Hud.tick" } }))
launch(0x4200, 0x4300)
S.init()
S.settle(nil)
check("between ticks, the feature on probation is the one blamed",
      S._state().crashedOn == STANDIN and S.isBlocked(STANDIN), "not blamed")

clean()
writeFile(slotFile(1), record({ token = "aa-bb", phase = "Hud.tick",
                                probation = STANDIN, probationPhases = { "Hud.tick" } }))
launch(0x4400, 0x4500)
S.init()
S.settle(nil)
check("and in the phase its own code runs in", S._state().crashedOn == STANDIN, "not blamed")

clean()
writeFile(slotFile(1), record({ token = "aa-bb", phase = S.IDLE }))
launch(0x4600, 0x4700)
check("a run that stopped between ticks with nothing in flight blames nothing (a clean exit)",
      S.init() == nil and S.lastCrashPhase() == nil and #S.blockedList() == 0, "blamed something")

-- A UE4SS hot reload: same process, new Lua state, a fresh record of its own.
clean()
local sameProcess = launch(0x5000, 0x5100)
writeFile(slotFile(1), record({ token = sameProcess, beat = os.time(), phase = "Bodies.tick",
                                probation = STANDIN, guards = { BODIES } }))
m = #H.log
crashed = S.init()
S.report()
check("a hot reload is not a crash", crashed == nil and not S.isBlocked(BODIES) and not S.isBlocked(STANDIN)
      and S._state().reloaded and S._state().slot == 1, tostring(crashed))
check("and says so", since(m, "hot reload"), "not logged")

-- An earlier build's files, after an update.
clean()
writeFile("RewindTogether-inprogress.txt", "pretend-risky\n")
writeFile("RewindTogether-probation.txt", STANDIN .. "\n")
launch(0x6000, 0x6100)
crashed = S.init()
check("an earlier build's breadcrumb is honoured once", crashed == "pretend-risky", tostring(crashed))
check("its probation file alone blames nothing, and both are gone",
      not S.isBlocked(STANDIN) and readFile("RewindTogether-inprogress.txt") == nil
      and readFile("RewindTogether-probation.txt") == nil, "left behind or blamed")

-- A crash or not. A closed window, Steam's Stop and a killed process leave
-- the same record as a crash; the witnesses are a "closed" line (written as
-- the Lua state closes in order) and the crash report the engine writes
-- before a crashing process dies (native.lua, Native.crashesSince).
local asked = nil
local function reports(n)
    return function(since, forPid) asked = { since = since, pid = forPid } return n end
end
local function lastRun(t)
    clean()
    writeFile(slotFile(1), record(t))
    return launch(0x7000, 0x7100)
end
local function closedRecord(t)
    local text = record(t):gsub("end\n$", "closed its Lua state was closed\nend\n")
    return text
end

lastRun({ token = "aa-bb", phase = S.IDLE, probation = STANDIN, probationPhases = { "Hud.tick" } })
writeFile(slotFile(1), closedRecord({ token = "aa-bb", phase = S.IDLE, probation = STANDIN }))
S.init()
S.settle(nil)
check("a run whose Lua state closed in order is not a crash, even with a feature on probation",
      not S.isBlocked(STANDIN) and S._state().cleanLast ~= nil, tostring(S._state().crashedOn))

lastRun({})
writeFile(slotFile(1), closedRecord({ token = "aa-bb", phase = S.IDLE, probation = STANDIN }))
S.init()
S.settle(reports(1))
check("unless the engine wrote a crash report after it (a crash during shutdown)",
      S.isBlocked(STANDIN), "not blamed")

lastRun({})
writeFile(slotFile(1), record({ token = "aa-bb", phase = S.IDLE, probation = STANDIN,
                                beat = 1700000000 }):gsub("token aa%-bb\n", "token aa-bb\npid 4242\n"))
S.init()
local m2 = #H.log
S.settle(reports(0))
S.report()
check("a window closed while a feature is on probation (no crash report): nothing switched off",
      not S.isBlocked(STANDIN) and since(m2, "stopped without crashing"), "blamed")
check("the engine is asked about that process, from just before its last write",
      asked ~= nil and asked.pid == 4242 and asked.since == 1700000000 - 5, asked and
      ("since %s, pid %s"):format(tostring(asked.since), tostring(asked.pid)) or "never asked")

lastRun({ token = "aa-bb", phase = S.IDLE, probation = STANDIN })
S.init()
S.settle(reports(1))
check("with a crash report, the feature on probation is blamed", S.isBlocked(STANDIN), "not blamed")

lastRun({ token = "aa-bb", phase = S.IDLE, probation = STANDIN })
S.init()
S.settle(function() return nil end)
check("when nobody can tell, it is blamed as before", S.isBlocked(STANDIN), "not blamed")

lastRun({ token = "aa-bb", phase = "Bodies.tick" })
S.init()
S.settle(reports(0))
check("a killed copy mid-tick (no crash report) is not reported as a crash",
      S.lastCrashPhase() == nil, tostring(S.lastCrashPhase()))

lastRun({ token = "aa-bb", phase = "Bodies.tick", guards = { BODIES } })
S.init()
S.settle(reports(0))
check("an operation left in flight is blamed whatever else is known",
      S.isBlocked(BODIES), "not blamed")

-- Every run that ended is judged, not only the one whose slot is taken.
clean()
writeFile(slotFile(1), record({ token = "aa-bb", guards = { "op of run one" } }))
writeFile(slotFile(3), record({ token = "cc-dd", guards = { "op of run two" } }))
launch(0x7200, 0x7300)
S.init()
check("two runs that ended are both judged", S.isBlocked("op of run one") and S.isBlocked("op of run two"),
      "only one was")
check("and the record not taken over is cleared", readFile(slotFile(3)) == nil and S._state().slot == 1,
      tostring(S._state().slot))

-- A record still being written: a running copy - or one killed seconds ago
-- and started straight again (measured: 7 s, inside the 10 s window).
local function freshForeign(alive)
    clean()
    writeFile(slotFile(1), record({ token = "ee-ff", beat = os.time(), phase = S.IDLE,
                                    probation = STANDIN }):gsub("token ee%-ff\n", "token ee-ff\npid 5150\n"))
    launch(0x7400, 0x7500)
    S.init()
    S.settle(reports(1), function(p) if p == 5150 then return alive end return nil end)
    return readFile(slotFile(1))
end
local left = freshForeign(true)
check("a fresh record of a copy that is running is left alone",
      not S.isBlocked(STANDIN) and left ~= nil and S._state().slot == 2, tostring(S._state().slot))
left = freshForeign(false)
check("one whose process is gone is judged after all (and cleared)",
      S.isBlocked(STANDIN) and left == nil, left)
left = freshForeign(nil)
check("and when nobody can say, it is left for later", not S.isBlocked(STANDIN) and left ~= nil, "judged")

-- This run's own side: the pid goes in, and so does "closed" as the Lua
-- state closes - from this init's finalizer only, never an earlier one's.
lastRun({})
S.init()
S.setPid(4242)
local liveFile = S._state().file
check("the record names this process once RewindNative says which it is",
      (readFile(liveFile) or ""):find("\npid 4242\n", 1, true) ~= nil, readFile(liveFile))
S._close()
check("closing the Lua state marks the record closed",
      (readFile(liveFile) or ""):find("\nclosed its Lua state was closed\n", 1, true) ~= nil, readFile(liveFile))
S._forget()
os.remove(liveFile)
S.init()
local newer = S._state().file
S._forget()
S._close()                                   -- the finalizer of an init that is over
check("a finalizer from an earlier init writes nothing", not (readFile(newer) or ""):find("closed", 1, true),
      readFile(newer))

local mainSrc7 = io.open(SCRIPTS .. "/main.lua", "r"):read("a")
local repairAt7 = mainSrc7:find("Native.repairNameCache()", 1, true)
local settleAt = mainSrc7:find("Safety.settle(Native.crashesSince, Native.pidAlive)", 1, true)
local reportAt = mainSrc7:find("Safety.report()", 1, true)
check("main.lua settles the last run once RewindNative is up, before reporting",
      repairAt7 and settleAt and reportAt and repairAt7 < settleAt and settleAt < reportAt,
      "not called, or out of order")

-- Put things back for the sections below: a fresh record, no token.
clean()
H.staticObjects["/Script/CoreUObject.Default__Object"] = nil
if gsCdo then gsCdo.GetAddress = gsAddress end
S.init()
end

-- ----------------------------------- 7b. UE4SS's member-name cache --
-- Measured in the guest's crash dump: UE4SS remembers member names by
-- pointers into Lua strings, and a hot reload frees them (RewindNative.cpp,
-- "THE UE4SS NAME CACHE"; its native test reproduces the crash).

print("\n-- UE4SS's member-name cache --")
do
local Native = require("native")
local purges, reply = 0, 37
local base = {
    rt_version = function() return 3, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end, rt_redirect_begin = function() return 0 end,
    rt_redirect_end = function() return 0 end, rt_unhook_all = function() return 0 end,
    rt_stats = function() return 0, 0xD8, 0, 0 end, rt_read_ptr = function() return nil end,
}
local function withCache()
    local e = {}
    for k, v in pairs(base) do e[k] = v end
    e.rt_namecache_purge = function() purges = purges + 1 return reply end
    e.rt_namecache = function() return 1, 12, 1024, 37, purges end
    return e
end
local function since(m, pattern)
    for i = m + 1, #H.log do if H.log[i]:find(pattern, 1, true) then return true end end
    return false
end

Native._fake(withCache())
local m = #H.log
local dropped = Native.repairNameCache()
check("the mod empties UE4SS's name cache and says how many names went",
      dropped == 37 and purges == 1 and since(m, "member-name cache emptied (37"), tostring(dropped))
check("rt.native shows it", table.concat(Native.status(), "\n"):find("UE4SS name cache: 12 name(s), 1024 buckets", 1, true) ~= nil,
      table.concat(Native.status(), " | "))
reply = -1
local none, why = Native.repairNameCache()
check("on a UE4SS without that cache it does nothing and says why", none == nil and why:find("no such cache", 1, true) ~= nil,
      tostring(why))
reply = -2
m = #H.log
local left, why2 = Native.repairNameCache()
check("one that does not look right is left alone, loudly", left == nil and since(m, "left alone"), tostring(why2))
reply = 5
purges = 0
getmetatable(Native._onClose).__gc()
check("as the Lua state closes (a hot reload) it is emptied again", purges == 1, ("%d purge(s)"):format(purges))

local withReports = withCache()
withReports.rt_crashes_since = function(since, p) return (since == 100 and p == 7) and 2 or -1, 0 end
withReports.rt_pid = function() return 7 end
Native._fake(withReports)
check("crash reports are counted through RewindNative, for this process",
      Native.crashesSince(100, 7) == 2 and Native.pid() == 7, tostring(Native.crashesSince(100, 7)))
check("a Crashes folder that cannot be read is 'cannot tell', not 'no crash'",
      Native.crashesSince(5, 7) == nil, tostring(Native.crashesSince(5, 7)))

Native._fake(base)
check("without those exports nobody can tell", Native.crashesSince(100, 7) == nil and Native.pid() == nil,
      "answered anyway")
local old, why3 = Native.repairNameCache()
check("an older RewindNative.dll says so", old == nil and why3:find("older than the mod", 1, true) ~= nil, tostring(why3))
Native._fake(nil)

local mainSrc = io.open(SCRIPTS .. "/main.lua", "r"):read("a")
local repairAt = mainSrc:find("Native.repairNameCache()", 1, true)
local firstInit = mainSrc:find("Net.init(Config)", 1, true)
check("main.lua repairs it before any module touches the engine",
      repairAt ~= nil and firstInit ~= nil and repairAt < firstInit, "not called, or called too late")

-- A name built at run time must outlive the call that used it.
local UEm = require("ue")
local dyn = "Dyn" .. "amic" .. "Member" .. tostring(os.time())
UEm.TryGet(H.obj("Thing", { __isActor = false }), dyn)
check("a member name built at run time is pinned when it is used", UEm._isPinned(dyn), dyn)
end

-- ------------------------------------------------------------- 8. commands --

-- ------------------------------------------ 8. the launcher's handoff --

print("\n-- launcher handoff (launch.json / status.json) --")
local Launch = require("launchfile")
local NetM   = require("net")

local parsed = Launch._parseFlat('{ "action": "join", "address": "127.0.0.1:27016", ' ..
                                 '"host_name": "Al \\"Rewind\\"", "written": 1760467200, "x": true }')
check("reads the launcher's JSON", parsed and parsed.action == "join"
      and parsed.address == "127.0.0.1:27016" and parsed.written == 1760467200
      and parsed.host_name == 'Al "Rewind"' and parsed.x == true,
      parsed and tostring(parsed.host_name) or "<nil>")
check("refuses what is not one flat object", Launch._parseFlat("[1,2]") == nil)

-- Standalone, at the main menu: a controller, no pawn, no session.
local savedDriver = H.theWorld.NetDriver
H.theWorld.NetDriver = nil
UE.beginFrame()

local joined = nil
local realJoin = NetM.join
NetM.join = function(addr) joined = addr return true end

local function writeReq(text)
    local fh = io.open("RewindTogether.launch.json", "w")
    fh:write(text)
    fh:close()
end

writeReq(('{ "action": "join", "address": "127.0.0.1:27016", "written": %d }'):format(os.time()))
Launch.tick(5000.0, 27015)
check("a launcher join happens from the main menu", joined == "127.0.0.1:27016",
      "joined " .. tostring(joined))
check("the request is used up", io.open("RewindTogether.launch.json", "r") == nil,
      "launch.json is still there - it would fire again next launch")

joined = nil
writeReq(('{ "action": "join", "address": "10.0.0.9", "written": %d }'):format(os.time() - 3600))
Launch.tick(5002.0, 27015)
check("an hour-old request is ignored", joined == nil, "joined " .. tostring(joined))

local st = io.open("RewindTogether.status.json", "r")
local stText = st and st:read("a") or ""
if st then st:close() end
local stParsed = Launch._parseFlat(stText)
check("writes a heartbeat the launcher can read", stParsed and stParsed.version == NetM.VERSION
      and type(stParsed.updated) == "number", stText ~= "" and stText or "<no status.json>")

-- Steam's own Join Game for a launcher-hosted session reaches the GAME as
-- "+rt_join <id>". That string comes from a friend's rich presence and is
-- about to be part of a command line, so it is validated hard.
local ran = {}
local realExecute = os.execute
os.execute = function(cmd) ran[#ran + 1] = cmd return true end

check("a malformed Steam ID never reaches a command line",
      Launch.askLauncherToJoin('7656119" & calc & "') == false and #ran == 0,
      ran[1] or "<nothing ran>")
os.remove("RewindTogether.launcher.txt")
check("without the launcher installed it says so instead of running anything",
      Launch.askLauncherToJoin("76561198000000102") == false and #ran == 0,
      ran[1] or "<nothing ran>")

local fakeExe = "fake-launcher-for-test.exe"
local fe = io.open(fakeExe, "wb") fe:write("x") fe:close()
local lt = io.open("RewindTogether.launcher.txt", "w") lt:write(fakeExe .. "\n") lt:close()
check("with the launcher installed it is started with --join",
      Launch.askLauncherToJoin("76561198000000102") == true and #ran == 1
      and ran[1]:find("--join 76561198000000102", 1, true) ~= nil,
      ran[1] or "<nothing ran>")
os.remove(fakeExe)
os.remove("RewindTogether.launcher.txt")
os.execute = realExecute

-- HOST with a save slot: loaded from the main menu exactly as the game's own
-- menu does it (decompiled UX_Boot_StartOption), no clicks.
local savedGm, savedGmBase = H.world.objects["Core_Gamemode_C"], H.world.objects["GameModeBase"]
H.world.objects["Core_Gamemode_C"] = nil
H.world.objects["GameModeBase"] = { H.obj("MainMenu_GameMode_C", {}) }
local gi = H.spawn("Core_GameInstance_C", { ["Save Slot"] = "" })
local opened = nil
local gsStub = H.staticObjects["/Script/Engine.Default__GameplayStatics"]
local realOpen = gsStub and gsStub.OpenLevel
if gsStub then gsStub.OpenLevel = function(_, w, name, abs, opts) opened = name and name.ToString and name:ToString() end end
UE.beginFrame()
writeReq(('{ "action": "host", "slot": "Player_Save2", "written": %d }'):format(os.time()))
Launch.tick(5004.0, 27015)
Launch.tick(5006.0, 27015)
check("a launcher HOST with a slot loads that save from the menu",
      gi["Save Slot"] == "Player_Save2" and opened == "L_Player_Store_01",
      ("slot %s, opened %s"):format(tostring(gi["Save Slot"]), tostring(opened)))

gi["Save Slot"] = ""
opened = nil
writeReq(('{ "action": "host", "slot": "../evil", "written": %d }'):format(os.time()))
Launch.tick(5010.0, 27015)
Launch.tick(5012.0, 27015)
check("a slot name the game does not have is refused", gi["Save Slot"] == "" and opened == nil,
      ("slot %s, opened %s"):format(tostring(gi["Save Slot"]), tostring(opened)))
if gsStub then gsStub.OpenLevel = realOpen end
H.world.objects["Core_Gamemode_C"], H.world.objects["GameModeBase"] = savedGm, savedGmBase
for i, o in ipairs(H.world.objects["Core_GameInstance_C"] or {}) do
    if o == gi then table.remove(H.world.objects["Core_GameInstance_C"], i) break end
end
UE.beginFrame()

NetM.join = realJoin
H.theWorld.NetDriver = savedDriver
UE.beginFrame()
os.remove("RewindTogether.status.json")

-- ------------------------------------------------ 9. keys, polled --

print("\n-- keys, read on the game thread --")
local pressed = { F6 = true }
local keyPC = H.spawn("PlayerController", {
    Player = H.obj("LocalPlayer", { __isActor = false }),
    IsLocalController = function() return true end,
    GetWorld = function() return H.theWorld end,
    IsInputKeyDown = function(_, key)
        local n = key and key.KeyName and key.KeyName:ToString()
        return pressed[n] == true
    end,
})
UE.beginFrame()
pcall(H.tick)                 -- the tick resolves the controller the poll reuses
-- Whichever local controller the tick settled on is the one the poll asks.
local resolved = UE.peekPlayerController()
check("the poll reuses the tick's controller", resolved ~= nil, "nothing resolved")
if resolved then resolved.IsInputKeyDown = keyPC.IsInputKeyDown end
local before = #H.log
H.poll()
local fired = 0
for i = before + 1, #H.log do if H.log[i]:find("---- Rewind Together", 1, true) then fired = fired + 1 end end
check("a held key fires its action", fired == 1, ("F6 fired %d time(s)"):format(fired))
before = #H.log
H.poll()
H.poll()
fired = 0
for i = before + 1, #H.log do if H.log[i]:find("---- Rewind Together", 1, true) then fired = fired + 1 end end
check("holding it does not repeat", fired == 0, ("fired again %d time(s)"):format(fired))
pressed.F6 = nil
for i, o in ipairs(H.world.objects["PlayerController"] or {}) do
    if o == keyPC then table.remove(H.world.objects["PlayerController"], i) break end
end
UE.beginFrame()

print("\n-- every console command runs without throwing --")
for name, fn in pairs(H.commands) do
    local okc, errc = pcall(fn, name, {}, nil)
    check(name, okc, errc)
end
-- 1.9.5's carrying and till-money lines were written but shown nowhere: the
-- in-game checks read them from rt.diag. (A function: 200 locals.)
;(function()
    local lines = {}
    H.commands["rt.diag"]("rt.diag", {}, { Log = function(_, t) lines[#lines + 1] = t end })
    local all = table.concat(lines, "\n")
    check("rt.diag shows the carrying and the guest's till-money lines",
          all:find("Carrying:", 1, true) ~= nil and all:find("Till money (guest):", 1, true) ~= nil,
          ("%d line(s)"):format(#lines))
end)()

-- ------------------------------------- 10. finding things without walking --

print("\n-- finding things: the engine's route --")
-- MEASURED in 1.7.0: FindAllOf and FindFirstOf cost 15-17 ms a call whatever
-- they look for, and the mod made about 40 a second - 60% of the host's game
-- thread. Everything above ran without the engine's route (the fallbacks);
-- here it is switched on, and every walk is counted.
UE._resetLookups()

local walks = {}
local realAll, realFirst = _G.FindAllOf, _G.FindFirstOf
_G.FindAllOf = function(n) walks[#walks + 1] = n return realAll(n) end
_G.FindFirstOf = function(n) walks[#walks + 1] = n return realFirst(n) end
local function walked() local n = #walks walks = {} return n end

-- Classes with a real chain, the one measured on the game:
-- videotape_C > Cartridge_Base_C > PickupActor_C > Actor.
local classByPath = {}
local function fakeClass(kind, path, super)
    local name = path:match("([^%.]+)$")
    local c = { __cdo = {} }
    c.IsValid        = function() return true end
    c.GetFName       = function() return FName(name) end
    c.GetFullName    = function() return kind .. " " .. path end
    c.GetSuperStruct = function() return super end
    c.GetCDO         = function() return c.__cdo end
    c.__cdo.IsValid  = function() return true end
    classByPath[path] = c
    return c
end
local actorCls  = fakeClass("Class", "/Script/Engine.Actor", nil)
local pcCls     = fakeClass("Class", "/Script/Engine.PlayerController", actorCls)
local pickupCls = fakeClass("BlueprintGeneratedClass", "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C", actorCls)
local cartCls   = fakeClass("BlueprintGeneratedClass", "/Game/VideoStore/asset/prop/vhs/Cartridge_Base.Cartridge_Base_C", pickupCls)
local tapeCls   = fakeClass("BlueprintGeneratedClass", "/Game/VideoStore/asset/prop/vhs/videotape.videotape_C", cartCls)
local panelCls  = fakeClass("WidgetBlueprintGeneratedClass", "/Game/UI/Panel_C.Panel_C", nil)

local function chainHas(cls, want)
    local c = cls
    while c do
        if c == want then return true end
        c = c.GetSuperStruct and c.GetSuperStruct() or nil
    end
    return false
end
local function alive(o)
    return o.IsValid(o) and o.__destroying ~= true and o.__garbage ~= true
end

local actorQueries = 0
local NULL_OBJECT = { IsValid = function() return false end }   -- what the engine hands back
local gsObj = H.staticObjects["/Script/Engine.Default__GameplayStatics"]
local savedGs = {}
local gsFns = {
    GetNumPlayerControllers = function()
        local n = 0
        for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
            if alive(pc) then n = n + 1 end
        end
        return n
    end,
    GetPlayerController = function(_, _, index)
        local i = -1
        for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
            if alive(pc) then
                i = i + 1
                if i == index then return pc end
            end
        end
        return NULL_OBJECT
    end,
    GetGameMode  = function() return NULL_OBJECT end,
    GetGameState = function() return NULL_OBJECT end,
    -- MEASURED: the out-table is filled with RemoteUnrealParam references,
    -- not actors, and UE4SS keeps a registry reference to it forever.
    GetAllActorsOfClass = function(_, _, cls, out)
        local reg = debug.getregistry()
        reg[#reg + 1] = out
        actorQueries = actorQueries + 1
        for _, list in pairs(H.world.objects) do
            for _, o in ipairs(list) do
                if o.GetClass and alive(o) and chainHas(o:GetClass(), cls) then
                    out[#out + 1] = { type = function() return "RemoteUnrealParam" end,
                                      get = function() return o end }
                end
            end
        end
    end,
    GetActorOfClass = function(_, _, cls)
        actorQueries = actorQueries + 1
        for _, list in pairs(H.world.objects) do
            for _, o in ipairs(list) do
                if o.GetClass and alive(o) and chainHas(o:GetClass(), cls) then return o end
            end
        end
        return NULL_OBJECT
    end,
}
for k, fn in pairs(gsFns) do savedGs[k] = gsObj[k] gsObj[k] = fn end
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.obj("KismetSystemLibrary", {
    __isActor = false,
    MakeSoftObjectPath = function(_, p) return { path = p } end,
    Conv_SoftObjPathToSoftObjRef = function(_, sp) return sp end,
    Conv_SoftObjectReferenceToObject = function(_, ref)
        return classByPath[ref.path] or H.byName[ref.path] or NULL_OBJECT
    end,
})
local world = H.obj("World", { __isActor = false, NetDriver = H.theWorld.NetDriver })
local worldAddress = 1000
world.GetAddress = function() return worldAddress end
local gi = H.obj("Core_GameInstance_C", { __isActor = false, GetWorld = function() return world end })
H.world.objects["GameInstance"] = { gi }

local function tape(fields)
    local o = H.spawn("videotape_C", fields or {})
    o.GetClass = function() return tapeCls end
    return o
end
local tapes = { tape(), tape(), tape() }

UE.beginFrame()
UE.GetGameInstance()                       -- the one walk on purpose: once per process
walked()
local found = UE.findAll("Cartridge_Base_C") or {}
check("subclasses are found through the engine, without a walk",
      #found == 3 and walked() == 0, ("%d found, %d walk(s)"):format(#found, #walks))
local q = actorQueries
UE.findAll("Cartridge_Base_C")
check("asking again in the same tick is free", actorQueries == q,
      ("%d more engine queries"):format(actorQueries - q))
UE.endFrame()
UE.beginFrame()
UE.findAll("Cartridge_Base_C")
check("a new tick asks the engine again", actorQueries == q + 1, "the list was kept across ticks")
local function registrySize()
    local n = 0
    for _ in pairs(debug.getregistry()) do n = n + 1 end
    return n
end
local regBefore = registrySize()
for _ = 1, 5 do
    UE.endFrame() UE.beginFrame()
    UE.findAll("Cartridge_Base_C")
end
check("the registry reference UE4SS keeps to each actor list is released",
      registrySize() == regBefore, ("%d entries more after 5 lists"):format(registrySize() - regBefore))
check("the first one is one engine call, no walk",
      UE.findFirst("Cartridge_Base_C") ~= nil and walked() == 0, ("%d walk(s)"):format(#walks))

UE.findAll("Nope_C")
local first = walked()
UE.endFrame() UE.beginFrame()
UE.findAll("Nope_C")
UE.endFrame() UE.beginFrame()
UE.findAll("Nope_C")
check("a class that does not exist is walked for once, then backed off",
      first == 1 and walked() == 0, ("%d, then %d walk(s)"):format(first, #walks))
worldAddress = 2000
UE.endFrame() UE.beginFrame()
UE.findAll("Nope_C")
check("a new world looks for it again", walked() == 1, ("%d walk(s)"):format(#walks))

local panel = H.spawn("Panel_C", { __isActor = false })
panel.GetClass = function() return panelCls end
UE.findAll("Panel_C") UE.findAll("Panel_C")
check("a non-actor class still walks, once per tick", walked() == 2,     -- learn + list
      ("%d walk(s)"):format(#walks))
H.world.objects["Panel_C"] = nil

-- Controllers come from the engine's own list.
local savedPcs = H.world.objects["PlayerController"]
H.world.objects["PlayerController"] = {}
local hostSide = H.spawn("PlayerController", {
    Player = H.obj("LocalPlayer", { __isActor = false }), Pawn = nil,
    IsLocalController = function() return false end,
    GetWorld = function() return world end,
})
local mine = H.spawn("PlayerController", {
    Player = H.obj("LocalPlayer", { __isActor = false }),
    IsLocalController = function() return true end,
    GetWorld = function() return world end,
})
UE.endFrame() UE.beginFrame()
walked()
check("the local controller comes from the engine's list",
      UE.sameObject(UE.GetPlayerController(), mine) and walked() == 0,
      ("%d walk(s)"):format(#walks))
check("so does every controller", #UE.GetAllPlayerControllers() >= 2 and walked() == 0,
      ("%d walk(s)"):format(#walks))
UE.endFrame()
check("the key poll, between ticks, asks fresh and never walks",
      UE.sameObject(UE.peekPlayerController(), mine) and walked() == 0,
      ("%d walk(s)"):format(#walks))
H.world.objects["PlayerController"] = savedPcs

-- Single player: the world has no net driver, and that is the answer.
local savedDriver = world.NetDriver
world.NetDriver = nil
UE.beginFrame()
check("single player is known without a walk", UE.GetNetMode() == 0 and walked() == 0,
      ("%d walk(s)"):format(#walks))
world.NetDriver = savedDriver

print("\n-- replication: every actor checked, not just class defaults --")
-- MEASURED in 1.7.0: a tape spawned after its class default was patched came
-- out without bReplicateMovement, and with the default patched, guests were
-- never sent the flag at all (395 of 396 tapes on a guest had it off).
local Rep = require("replication")
local repCfg = { ReplicatedClasses = { "Cartridge_Base" }, PropNetUpdateFrequency = 10,
                 PawnNetUpdateFrequency = 30 }
Rep.init(repCfg)
Rep.setActive(true)
local setRep = 0
local fresh = tape({ bReplicates = true, bReplicateMovement = false,
    GetLocalRole = function() return 3 end,
    SetReplicates = function(self, v) self.bReplicates = v setRep = setRep + 1 end,
    SetReplicateMovement = function(self, v) self.bReplicateMovement = v end,
    FlushNetDormancy = function() end,
})
H.theWorld.NetDriver.ServerConnection = nil
UE.endFrame() UE.beginFrame()
Rep.sweep()
-- It replicates already: SetReplicates is not called again (on UE 5 it would
-- reset the actor's RemoteRole - see the pawn check below).
check("the host patches an actor its class default did not reach",
      fresh.bReplicateMovement == true and setRep == 0, ("%s, %d SetReplicates"):format(tostring(fresh.bReplicateMovement), setRep))
check("bReplicateMovement never goes on a class default, so guests are sent it",
      tapeCls.__cdo.bReplicates == true and tapeCls.__cdo.bReplicateMovement == nil,
      tostring(tapeCls.__cdo.bReplicateMovement))
UE.endFrame() UE.beginFrame()
Rep.sweep()
check("a patched actor is left alone after that", setRep == 0, ("%d patches"):format(setRep))
do
-- MEASURED: a furniture box spawned in build mode carried bReplicates = true
-- and never reached the guest. SetReplicates only registers an actor with
-- the net driver when it sees the flag go from false to true, and the sweep
-- used to write the flag itself first.
local sawOff = nil
tape({ bReplicates = false, bReplicateMovement = false,
    GetLocalRole = function() return 3 end,
    SetReplicates = function(self, v)
        if sawOff == nil then sawOff = (self.bReplicates == false) end
        self.bReplicates = v
    end,
    SetReplicateMovement = function(self, v) self.bReplicateMovement = v end,
    FlushNetDormancy = function() end,
})
UE.endFrame() UE.beginFrame()
Rep.sweep()
check("SetReplicates runs while the flag is still off, so the actor is registered",
      sawOff == true, "SetReplicates saw " .. tostring(sawOff))
end
do
-- MEASURED: a guest's own pawn, once patched, was a SimulatedProxy on the
-- guest (SetReplicates(true) resets RemoteRole on UE 5): it could not walk,
-- and the host's copy never moved. And with the server not correcting the
-- guest but not taking their position either, any drift stayed.
Rep.init({ ReplicatedClasses = { "Player_Character" }, PropNetUpdateFrequency = 10, PawnNetUpdateFrequency = 30 })
local guestCtrl = H.obj("PlayerController", { __isActor = false,
    IsPlayerController = function() return true end, IsLocalController = function() return false end })
local setReps = 0
local move = H.obj("CharacterMovementComponent", { __isActor = false,
    bIgnoreClientMovementErrorChecksAndCorrection = false, bServerAcceptClientAuthoritativePosition = false })
local guestPawn = H.spawn("Player_Character_C", { bReplicates = true, bReplicateMovement = true,
    RemoteRole = 1, Controller = guestCtrl, CharacterMovement = move,
    GetLocalRole = function() return 3 end,
    SetReplicates = function(self, v) setReps = setReps + 1 self.RemoteRole = 1 end,
    SetReplicateMovement = function(self, v) self.bReplicateMovement = v end,
    FlushNetDormancy = function() end, ForceNetUpdate = function() end })
UE._resetLookups()
UE.endFrame() UE.beginFrame()
Rep.sweep()
check("a guest's pawn is not passed through SetReplicates again, and a demoted one is theirs to move again",
      setReps == 0 and guestPawn.RemoteRole == 2, ("%d SetReplicates, RemoteRole %s"):format(setReps, tostring(guestPawn.RemoteRole)))
check("and the host takes the guest's position as well as not correcting it",
      move.bIgnoreClientMovementErrorChecksAndCorrection == true and move.bServerAcceptClientAuthoritativePosition == true,
      ("ignore %s, accept %s"):format(tostring(move.bIgnoreClientMovementErrorChecksAndCorrection),
                                      tostring(move.bServerAcceptClientAuthoritativePosition)))
-- The host moves the guest (a placement): for a moment the engine checks
-- the guest again, so the guest is told; then trust returns.
Rep.beforeHostMovesGuest(guestPawn)
UE.endFrame() UE.beginFrame()
Rep.sweep()
check("a move the host makes to a guest's pawn is checked, so the guest is told of it",
      move.bIgnoreClientMovementErrorChecksAndCorrection == false and move.bServerAcceptClientAuthoritativePosition == false,
      ("ignore %s, accept %s"):format(tostring(move.bIgnoreClientMovementErrorChecksAndCorrection),
                                      tostring(move.bServerAcceptClientAuthoritativePosition)))
Rep.restoreTrust(os.clock() + 10)
check("and the guest's position is trusted again afterwards",
      move.bIgnoreClientMovementErrorChecksAndCorrection == true and move.bServerAcceptClientAuthoritativePosition == true,
      ("ignore %s, accept %s"):format(tostring(move.bIgnoreClientMovementErrorChecksAndCorrection),
                                      tostring(move.bServerAcceptClientAuthoritativePosition)))
for i, o in ipairs(H.world.objects["Player_Character_C"] or {}) do
    if o == guestPawn then table.remove(H.world.objects["Player_Character_C"], i) break end
end
Rep.init(repCfg)
UE._resetLookups()
end
do
-- MEASURED: the snack display's boxes are child actors, built by their shelf
-- on every machine; replicating the host's gave guests a second set, with
-- collision where the host had none, and customers climbed it on the guest.
local parent = H.obj("SnackShelf_C", {})
local turnedOff, patchedChild = 0, 0
local child = tape({ bReplicates = true, bReplicateMovement = false,
    GetParentActor = function() return parent end,
    GetLocalRole = function() return 3 end,
    SetReplicates = function(self, v) self.bReplicates = v if v == false then turnedOff = turnedOff + 1 end end,
    SetReplicateMovement = function(self, v) self.bReplicateMovement = v patchedChild = patchedChild + 1 end,
    FlushNetDormancy = function() end,
})
-- One class per sweep (replication.lua): a full round.
for _ = 1, #repCfg.ReplicatedClasses do UE.endFrame() UE.beginFrame() Rep.sweep() end
check("a child actor is not replicated - every machine builds its own - and is switched off if it was",
      turnedOff == 1 and child.bReplicates == false and patchedChild == 0,
      ("switched off %d, patched %d"):format(turnedOff, patchedChild))
for i, o in ipairs(H.world.objects["videotape_C"] or {}) do
    if o == child then table.remove(H.world.objects["videotape_C"], i) break end
end
end


-- The guest's own check.
local onRep = {}
local function guestTape(loc, attached)
    local t = tape({ bReplicateMovement = false,
        ReplicatedMovement = { Location = loc },
        GetAttachParentActor = function() return attached end,
        OnRep_ReplicatedMovement = function(self) onRep[#onRep + 1] = self end,
    })
    return t
end
for _, t in ipairs(H.world.objects["videotape_C"]) do t.bReplicateMovement = true end
local stale    = guestTape({ X = 1966, Y = -1190, Z = 139 })
local never    = guestTape({ X = 0, Y = 0, Z = 0 })
local inHand   = guestTape({ X = 5, Y = 5, Z = 5 }, H.obj("Player_Character_C", {}))
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
Rep._resetGuestState()
UE.endFrame() UE.beginFrame()
local fixedNow = Rep.patchGuestMovement()
check("a guest turns the flag on where it is off",
      fixedNow == 3 and stale.bReplicateMovement and never.bReplicateMovement
      and inHand.bReplicateMovement, ("%d fixed"):format(fixedNow))
check("and applies the position it dropped - only where one was sent and nothing holds it",
      #onRep == 1 and onRep[1] == stale, ("%d re-applied"):format(#onRep))
-- REPORTED (live, 3-4 Dec 2026, 1.9.6, the friend's guest log): "21 actor(s)
-- were ignoring the host's movement updates" a minute after the day start,
-- 22 a minute later - one class every 2 s, a 52 s round, each thing a ghost
-- until its class came round. Now a new day, a join, the host's hint or a
-- class whose count changed sends the guest round every class fast, and each
-- fix names its class and Role.
do
    Rep._resetGuestState()
    UE.endFrame() UE.beginFrame()
    Rep.patchGuestMovement()                          -- joined: the first look
    local late = guestTape({ X = 300, Y = 10, Z = 90 })
    late.Role = 1
    Rep.newDay()
    UE.endFrame() UE.beginFrame()
    local n = Rep.patchGuestMovement()
    local said, line = logHas("of Cartridge_Base (Role 1) were ignoring")
    check("a new day sends the guest round at once, and the fix names the class and the copy's Role",
          n == 1 and late.bReplicateMovement == true and said and line:find("fast pass: new day", 1, true) ~= nil,
          tostring(n) .. " " .. tostring(line))
    local rented = guestTape({ X = 0, Y = 0, Z = 0 })
    rented.bHidden = true
    local before = #onRep
    Rep.guestBurst("test")
    UE.endFrame() UE.beginFrame()
    Rep.patchGuestMovement()
    check("a tape the host rented out (hidden at the origin) takes the host's place too, not the shelf's",
          rented.bReplicateMovement == true and #onRep == before + 1 and onRep[#onRep] == rented,
          tostring(#onRep - before))
    -- The host: what a slice patched sends the guests the "rep" hint.
    local Chan3 = require("rpcchan")
    local bWas, sent = Chan3.broadcast, {}
    Chan3.broadcast = function(t, f) sent[#sent + 1] = t return 1 end
    H.theWorld.NetDriver.ServerConnection = nil
    local hostTape = tape({ bReplicates = true, bReplicateMovement = false,
        GetLocalRole = function() return 3 end,
        SetReplicates = function(self, v) self.bReplicates = v end,
        SetReplicateMovement = function(self, v) self.bReplicateMovement = v end,
        FlushNetDormancy = function() end })
    Rep._resetHostState()
    UE.endFrame() UE.beginFrame()
    Rep.sweep()
    local hinted = false
    for _, t in ipairs(sent) do if t == "rep" then hinted = true end end
    check("the host tells the guests to look now when it has just patched something",
          hostTape.bReplicateMovement == true and hinted, table.concat(sent, ","))
    Chan3.broadcast = bWas
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
end
H.theWorld.NetDriver.ServerConnection = nil

-- Put everything back the way the earlier sections expect it.
Rep.setActive(false)
Rep.init(require("config"))
H.world.objects["videotape_C"] = nil
H.world.objects["GameInstance"] = nil
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = nil
for k in pairs(gsFns) do gsObj[k] = savedGs[k] end
_G.FindAllOf, _G.FindFirstOf = realAll, realFirst
UE._resetLookups()
UE.beginFrame()


do
print("\n-- skins: walls and furniture in the host's look --")
-- MEASURED: a guest saw the level's default walls, ceiling, carpet and
-- counter. The numbers were replicated; nothing on a guest applied them.
local SkinSync = require("skinsync")
SkinSync.reset()
local function skinComp(m, s, loaded)
    local c = H.obj("AC_MeshSkin_C", { __isActor = false, calls = {},
        ["Current Mesh Use"] = m, ["Current Skin Use"] = s, ["Savegame data loaded"] = loaded })
    c["Load Asset"] = function(self, force) self.calls[#self.calls + 1] = "Load Asset " .. tostring(force) end
    c["Manual Load Asset"] = function(self) self.calls[#self.calls + 1] = "Manual Load Asset" end
    c["Load Material"] = function(self) self.calls[#self.calls + 1] = "Load Material" end
    return c
end
local function skinned(cls, x, y, z, m, s, loaded)
    return H.spawn(cls, { AC_MeshSkin = skinComp(m, s, loaded),
        K2_GetActorLocation = function() return { X = x, Y = y, Z = z } end })
end
local savedWalls, savedShelves = H.world.objects["Wall_C"], H.world.objects["Shelve_C"]
H.world.objects["Wall_C"], H.world.objects["Shelve_C"] = {}, {}
local hWall    = skinned("Wall_C",   1980, -1510,     0, 0, 0, true)
local hShelf   = skinned("Shelve_C", 1500, -1800,     0, 2, 3, true)
local hDisplay = skinned("Shelve_C", 1970, -1860,     0, 0, 6, true)
skinned("Shelve_C", 0, 0, -2000, 1, 1, true)                 -- packed in a box: not sent
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()
local sentBefore = #sentStrings
SkinSync.tickHost(1000)
local skinMsgs = {}
for i = sentBefore + 1, #sentStrings do
    if sentStrings[i]:find("RT1|skins", 1, true) then skinMsgs[#skinMsgs + 1] = sentStrings[i] end
end
check("the host sends every skinned object to a guest", #skinMsgs == 1
      and skinMsgs[1]:find("Wall_C;1980;-1510;0;0;0", 1, true) ~= nil
      and skinMsgs[1]:find("Shelve_C;1970;-1860;0;0;6", 1, true) ~= nil,
      skinMsgs[1] or "nothing sent")
check("but nothing packed away below the floor", skinMsgs[1] and skinMsgs[1]:find("-2000", 1, true) == nil,
      skinMsgs[1])

-- The guest: its own copies of the same objects, found by class and place.
H.world.objects["Wall_C"], H.world.objects["Shelve_C"] = {}, {}
local gWall    = skinned("Wall_C",   1980, -1510,     0, 1, 0, false)   -- the level's own value
local gShelf   = skinned("Shelve_C", 1500, -1800,     0, 2, 3, nil)     -- dressed itself at BeginPlay
local gDisplay = skinned("Shelve_C", 1970.004, -1860, 0, 0, 0, nil)     -- replicated wrong
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, skinMsgs[1])
Chan.pump()
SkinSync.tickGuest(2000)
local wc = gWall.AC_MeshSkin
check("a wall gets the host's numbers and loads them the way a save load does",
      wc["Current Mesh Use"] == 0 and wc["Current Skin Use"] == 0
      and wc["Savegame data loaded"] == false and wc.calls[1] == "Load Asset false",
      table.concat(wc.calls, ", "))
check("never Load Asset(true): that path resets the skin to 0",
      (function() for _, c in ipairs(wc.calls) do if c == "Load Asset true" then return false end end return true end)(),
      table.concat(wc.calls, ", "))
check("furniture already in the host's look is left alone", #gShelf.AC_MeshSkin.calls == 0,
      table.concat(gShelf.AC_MeshSkin.calls, ", "))
check("furniture in the wrong skin is dressed again",
      gDisplay.AC_MeshSkin["Current Skin Use"] == 6 and gDisplay.AC_MeshSkin.calls[1] == "Manual Load Asset",
      table.concat(gDisplay.AC_MeshSkin.calls, ", "))

-- Later the host re-skins the shelf (the skin tool): only that goes out, and
-- the guest reloads the materials alone.
H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["Shelve_C"] = { hShelf, hDisplay }
H.world.objects["Wall_C"] = { hWall }
hShelf.AC_MeshSkin["Current Skin Use"] = 4
UE.beginFrame()
sentBefore = #sentStrings
SkinSync.tickHost(1003)
local diff = sentStrings[#sentStrings]
check("a change goes out on its own", #sentStrings == sentBefore + 1 and diff:find("Shelve_C;1500;-1800;0;2;4", 1, true) ~= nil
      and diff:find("Wall_C", 1, true) == nil, tostring(diff))
-- MEASURED: that scan cost the host 25-58 ms of a frame every 2 s. With the
-- skin component's own loading hooked, it runs only after a change.
do
    local LM = "/Game/VideoStore/core/blueprint/AC_MeshSkin.AC_MeshSkin_C:Load Material"
    H.staticObjects[LM] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x9100 end })
    UE.beginFrame()
    SkinSync.tickHost(1006)                 -- hooks it; the hook has not fired
    hShelf.AC_MeshSkin["Current Skin Use"] = 5
    local n0 = #sentStrings
    UE.beginFrame()
    SkinSync.tickHost(1009)
    check("with the skin loads hooked, nothing is scanned or sent until one fires",
          H.hooks[LM] ~= nil and #sentStrings == n0, ("hooked %s, %d sent"):format(tostring(H.hooks[LM] ~= nil), #sentStrings - n0))
    if H.hooks[LM] then H.hooks[LM]() end
    UE.beginFrame()
    SkinSync.tickHost(1012)
    local msg = sentStrings[#sentStrings]
    check("and the next poll after one sends the change", #sentStrings == n0 + 1 and msg:find("Shelve_C;1500;-1800;0;2;5", 1, true) ~= nil,
          tostring(msg))
    hShelf.AC_MeshSkin["Current Skin Use"] = 4
    H.staticObjects[LM] = nil
end
H.world.objects["Wall_C"], H.world.objects["Shelve_C"] = { gWall }, { gShelf, gDisplay }
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, diff)
Chan.pump()
SkinSync.tickGuest(2010)
check("and the guest reloads only the materials", gShelf.AC_MeshSkin["Current Skin Use"] == 4
      and gShelf.AC_MeshSkin.calls[#gShelf.AC_MeshSkin.calls] == "Load Material",
      table.concat(gShelf.AC_MeshSkin.calls, ", "))
H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["Wall_C"], H.world.objects["Shelve_C"] = savedWalls, savedShelves
SkinSync.reset()
UE.beginFrame()
end

do
print("\n-- a guest's action and the host's HUD --")
-- MEASURED: a guest sold a standee, the store's money went up $10.00, and the
-- host's HUD kept the old total - the widget is hidden from the game for the
-- length of a replay, and Change Money skips the HUD without it. And hidden
-- means a stand-in, never nothing: with no widget Change Money answers "not
-- enough money" after taking it (a guest paid for snacks that never went on
-- the shelf, 16 Oct 2026).
local GuestInput2 = require("guestinput")
local Native = require("native")
local hudCalls = {}
-- On H, not a local: the main chunk is at Lua's 200-local limit.
H.standIn = { class = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false }), made = {}, cleared = 0,
                  during = "not called" }
local hostHud = H.obj("UI_Player_Interface_C", {
    ["Change Money Value"] = function(_, change, new) hudCalls[#hudCalls + 1] = { "money", change, new } end,
    ["Change XP Value"]    = function(_, change, new) hudCalls[#hudCalls + 1] = { "xp", change, new } end,
})
hostHud.GetClass = function() return H.standIn.class end    -- after: H.obj sets its own
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
    Create = function(_, world, cls)
        if cls ~= H.standIn.class then return nil end
        local w = H.obj("UI_Player_Interface_C", { __isActor = false,
            Overlay_Money = { ClearChildren = function() H.standIn.cleared = H.standIn.cleared + 1 end } })
        H.standIn.made[#H.standIn.made + 1] = w
        return w
    end })
local gm = H.spawn("Core_Gamemode_C", { Money = 320960852, Experience = 7112, ["UI Game Interface"] = hostHud })
local tool = 1
local seller = H.spawn("Player_Character_C", {
    ["Look At Test"] = function() end,
    ["Trace from Camera Stop looking At"] = function() end,
    ["Current Tool in hand"] = 1,
    ["InpActEvt_Input_Sell_K2Node_EnhancedInputActionEvent_0"] = function(self)
        gm.Money = gm.Money + 1000              -- Change Money, as Init Sell does it
        local w = gm["UI Game Interface"]
        H.standIn.during = (w == nil and "none") or (w == hostHud and "the host's") or "a stand-in"
        self["Current Tool in hand"] = 0       -- and Throw puts the hand tool back
    end,
    GetAddress = function() return 0x9200 end,
})
rpcGuestPC.Pawn = seller
rpcGuestPC.GetAddress = function() return 0x9100 end
hostPC.GetAddress = function() return 0x9000 end
local hostPawnForHud = H.obj("Player_Character_C", { GetAddress = function() return 0x9300 end })
local savedHostPawn = hostPC.Pawn
hostPC.Pawn = hostPawnForHud
for _, p in ipairs({ "GetPlayerController", "GetPlayerCharacter", "GetPlayerPawn", "GetPlayerCameraManager" }) do
    H.staticObjects["/Script/Engine.GameplayStatics:" .. p] = H.obj("Function", { __isActor = false,
        GetAddress = function() return 0xA000 end })
end
local windows = 0
Native._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() windows = windows + 1 return 0 end,
    rt_redirect_end = function() return 2 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
H.world.objects["Core_Gamemode_C"] = { gm }
UE.beginFrame()
upHook(rpcGuestPC, { X = 1480, Y = -1700, Z = 152 }, UE.rotArg({ Pitch = -27, Yaw = -90, Roll = 106 }))
Chan.pump()
check("a guest's sale is replayed inside a guest window", windows == 1, ("%d window(s)"):format(windows))
check("the game has a widget all the while - a copy never on screen, so Change Money says the money was there",
      H.standIn.during == "a stand-in" and #H.standIn.made >= 1 and H.standIn.cleared >= 1,
      ("during the sale: %s; %d stand-in(s), pop-ups cleared %d"):format(H.standIn.during, #H.standIn.made, H.standIn.cleared))
check("and the host's HUD is given the new total",
      gm["UI Game Interface"] == hostHud and hudCalls[1] and hudCalls[1][1] == "money"
      and hudCalls[1][2] == 1000 and hudCalls[1][3] == 320961852,
      hudCalls[1] and table.concat({ tostring(hudCalls[1][1]), tostring(hudCalls[1][2]), tostring(hudCalls[1][3]) }, " ") or "no HUD call")
check("XP that did not change is not touched", #hudCalls == 1, ("%d HUD call(s)"):format(#hudCalls))
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = nil

-- The host decides which tool the guest holds now (Throw put the hand back),
-- and tells that guest.
sentBefore = #sentStrings
GuestInput2.tickHost()
-- Not the last string: the placement preview's word follows it.
local me = ""
for i = sentBefore + 1, #sentStrings do
    if sentStrings[i]:find("RT1|me", 1, true) then me = sentStrings[i] end
end
check("the guest is told the tool its pawn holds on the host",
      #sentStrings > sentBefore and me:find("RT1|me", 1, true) ~= nil and me:find("tool=0", 1, true) ~= nil,
      tostring(me))
-- The guest's own pawn still thinks it holds the move tool.
local changed = {}
local mine = H.obj("Player_Character_C", { ["Current Tool in hand"] = 1,
    ["Change Tool"] = function(self, t) changed[#changed + 1] = t self["Current Tool in hand"] = t end })
hostPC.Pawn = mine
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, me)
Chan.pump()
check("and adopts it through the pawn's own Change Tool", changed[1] == 0 and mine["Current Tool in hand"] == 0,
      ("Change Tool called with %s"):format(tostring(changed[1])))

-- The till. MEASURED: a guest's click on the register did nothing on the
-- host (player 0's "Walking Mapping Context is Enable" is false on a remote
-- controller), and the glide into the register moves GetPlayerPawn(0) on a
-- timeline - the host, once the replay has returned.
H.theWorld.NetDriver.ServerConnection = nil
hostPC.Pawn = hostPawnForHud
-- rpcchan merges repeats of one action from one guest inside 0.12 s of
-- os.clock() (CPU time): on a fast run this section's first click fell inside
-- the window of an earlier test's. A clock that only moves when told to.
local realClock = os.clock
local fakeNow = realClock() + 100
os.clock = function() return fakeNow end
local function later() fakeNow = fakeNow + 1 end
local tillCalls = {}
local function timeline(name)
    return H.obj("TimelineComponent", { __isActor = false, playing = false,
        IsPlaying = function(self) return self.playing end,
        Stop = function(self) self.playing = false tillCalls[#tillCalls + 1] = "stop " .. name end })
end
local tlIn, tlOut = timeline("in"), timeline("out")
local till = H.spawn("MembershipMachine_C", {
    ["Player In Checkout Mode"] = false, ["Player is currently moving"] = false,
    ["Timeline Move User to Membership"] = tlIn, ["Timeline Move User out Membership"] = tlOut,
    K2_GetActorLocation = function() return { X = 1643, Y = -1557, Z = 90 } end,
    ["Toggle Checkout Mode"] = function(self, on)
        tillCalls[#tillCalls + 1] = "toggle " .. tostring(on)
        self["Player In Checkout Mode"] = on
        self["Player is currently moving"] = true
        if on then tlIn.playing = true else tlOut.playing = true end
    end,
    ["Timeline Move User to Membership__FinishedFunc"] = function(self)
        tillCalls[#tillCalls + 1] = "finish in" self["Player is currently moving"] = false end,
    ["Timeline Move User out Membership__FinishedFunc"] = function(self)
        tillCalls[#tillCalls + 1] = "finish out" self["Player is currently moving"] = false end,
})
seller["Current Tool in hand"] = 0
seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = function() end
-- MEASURED (17 Nov 2026): a guest's click on a customer at the counter began
-- the talk AND put the guest on the register, which its own game was not on.
-- The same aim at the till, but the click lands on a customer - or on what a
-- customer asked for: no till. (VERSION.txt 1.9.5 had this "not in the mod's
-- checks either".) A function of its own: the main chunk is at 200 locals.
;(function()
    local savedTest = seller["Look At Test"]
    -- (Each aimed a hair apart: one guest's same press, same aim, same number
    -- inside 3 s is a copy to rpcchan.lua - a real guest's presses are numbered.)
    for i, cls in ipairs({ "AI_Client_Character_C", "Request-QuestZone_C" }) do
        local who = H.obj(cls, { K2_GetActorLocation = function() return { X = 1600, Y = -1560, Z = 95 } end })
        seller["Look At Test"] = function(self) self["ref Object Look At"] = who end
        UE.beginFrame()
        later()
        upHook(rpcGuestPC, { X = 1470, Y = -1660, Z = 152 }, UE.rotArg({ Pitch = -12 - i * 0.1, Yaw = 31, Roll = 101 }))
        Chan.pump()
        check("a guest's click on " .. cls .. " standing at the till does not put that guest on the register",
              till["Player In Checkout Mode"] == false and #tillCalls == 0, table.concat(tillCalls, ", "))
    end
    -- REPORTED (6 Dec 2026): the guest at the return desk beside the
    -- register kept being put on it. The same aim, a click on the desk or on
    -- nothing the host could see: no till.
    for i, cls in ipairs({ "Return_C", false }) do
        local what = cls and H.obj(cls, { K2_GetActorLocation = function() return { X = 1610, Y = -1580, Z = 95 } end }) or nil
        seller["Look At Test"] = function(self) self["ref Object Look At"] = what end
        UE.beginFrame()
        later()
        upHook(rpcGuestPC, { X = 1470, Y = -1660, Z = 152 }, UE.rotArg({ Pitch = -12.5 - i * 0.1, Yaw = 31, Roll = 101 }))
        Chan.pump()
        check("a guest's click on " .. (cls or "nothing") .. " beside the till does not put that guest on the register",
              till["Player In Checkout Mode"] == false and #tillCalls == 0, table.concat(tillCalls, ", "))
    end
    seller["Look At Test"] = savedTest
    seller["ref Object Look At"] = nil
end)()
;(function()
    local savedTest = seller["Look At Test"]
    seller["Look At Test"] = function(self) self["ref Object Look At"] = till end
    UE.beginFrame()
    later()
    upHook(rpcGuestPC, { X = 1470, Y = -1660, Z = 152 }, UE.rotArg({ Pitch = -12, Yaw = 31, Roll = 101 }))
    Chan.pump()
    seller["Look At Test"] = savedTest
    seller["ref Object Look At"] = nil
end)()
check("a guest's click on the register puts that guest at the till", till["Player In Checkout Mode"] == true
      and tillCalls[1] == "toggle true", table.concat(tillCalls, ", "))
check("the glide that would drag the host is stopped, and finished as the guest",
      tillCalls[2] == "stop in" and tillCalls[3] == "finish in" and till["Player is currently moving"] == false,
      table.concat(tillCalls, ", "))
sentBefore = #sentStrings
GuestInput2.tickHost()
local told = nil
for i = sentBefore + 1, #sentStrings do if sentStrings[i]:find("RT1|me", 1, true) then told = sentStrings[i] end end
check("and the guest's own game is told to follow", told ~= nil and told:find("till=1", 1, true) ~= nil, tostring(told))

-- REPORTED (6 Dec 2026): "the move mode for guest doesnt work just makes his
-- screen blurry". The move tool's click packs furniture into a MovingBox_C
-- the game spawns without replication; it reached the guest only when the
-- sweep came round (17-28 s). Now what the click put in the guest's hands
-- is made to replicate at once.
;(function()
    local Rep3 = require("replication")
    local patchWas, eventWas = Rep3.patchActor, seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"]
    local wasHold, wasTool, wasMode = seller["Object Hold"], seller["Current Tool in hand"], till["Player In Checkout Mode"]
    local patched = {}
    Rep3.patchActor = function(a) patched[#patched + 1] = UE.ClassNameOf(a) return true end
    local box = H.obj("MovingBox_C", {})
    seller["Current Tool in hand"] = 1
    till["Player In Checkout Mode"] = false
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = function(self) self["Object Hold"] = box end
    UE.beginFrame()
    later()
    upHook(rpcGuestPC, { X = 1700, Y = -2760, Z = 102 }, UE.rotArg({ Pitch = -20.3, Yaw = 0, Roll = 101 }))
    Chan.pump()
    check("a guest's move-tool click sends the packed box to the guests at once",
          patched[1] == "MovingBox_C", table.concat(patched, ", "))
    Rep3.patchActor, seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = patchWas, eventWas
    seller["Object Hold"], seller["Current Tool in hand"], till["Player In Checkout Mode"] = wasHold, wasTool, wasMode
end)()

-- REPORTED (6 Dec 2026): a guest pulled to the register from elsewhere.
-- Told till=1 while across the store, the guest's own game does not glide
-- in: it tells the host no (action 7), which lets the register go.
do
    local wasOn, savedToggle = till["Player In Checkout Mode"], till["Toggle Checkout Mode"]
    till["Player In Checkout Mode"] = false
    local toggles = 0
    till["Toggle Checkout Mode"] = function() toggles = toggles + 1 end
    local far = H.obj("Player_Character_C", { ["Current Tool in hand"] = 0,
        K2_GetActorLocation = function() return { X = 4700, Y = -1557, Z = 90 } end })
    local pawnWas, pcWas, sendWas = hostPC.Pawn, UE.GetPlayerController, Chan.sendAction
    local codes = {}
    Chan.sendAction = function(code) codes[#codes + 1] = code return 1 end
    hostPC.Pawn = far
    UE.GetPlayerController = function() return hostPC end
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
    later(); later()
    UE.beginFrame()
    H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, told)
    Chan.pump()
    check("a guest told it is on the register while 30 m from it does not glide in, and says no (7)",
          toggles == 0 and codes[1] == 7, ("%d toggle(s), sent %s"):format(toggles, table.concat(codes, ",")))
    H.theWorld.NetDriver.ServerConnection = nil
    Chan.sendAction, UE.GetPlayerController, hostPC.Pawn = sendWas, pcWas, pawnWas
    till["Player In Checkout Mode"], till["Toggle Checkout Mode"] = wasOn, savedToggle
    UE.beginFrame()
end

-- The till's customer button (game build 26584658). From checkout mode its
-- click runs "Animation of Moving player to the Membership UI Screen", whose
-- timeline moves GetPlayerPawn(0) - on the host, the host. Not replayed.
do
    local button = H.spawn("Membership_Button-Trigger_C", {
        K2_GetActorLocation = function() return { X = 1650, Y = -1550, Z = 100 } end })
    local savedTest = seller["Look At Test"]
    local savedPress = seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"]
    local presses = 0
    seller["Look At Test"] = function(self) self["ref Object Look At"] = button end
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = function() presses = presses + 1 end
    UE.beginFrame()
    later()
    upHook(rpcGuestPC, { X = 1600, Y = -1550, Z = 150 }, UE.rotArg({ Pitch = -20, Yaw = 0, Roll = 101 }))
    Chan.pump()
    check("from checkout mode, a guest's click on the till's customer button is not replayed on the host",
          presses == 0 and till["Player In Checkout Mode"] == true,
          ("presses %d, checkout %s"):format(presses, tostring(till["Player In Checkout Mode"])))
    seller["Look At Test"] = savedTest
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = savedPress
    seller["ref Object Look At"] = nil
    for i, o in ipairs(H.world.objects["Membership_Button-Trigger_C"] or {}) do
        if o == button then table.remove(H.world.objects["Membership_Button-Trigger_C"], i) break end
    end
end

-- ONE CLICK, ONE PRESS ON THE HOST (MEASURED LIVE, 1.9.7 integration): one
-- real click from the guest window - down, 90 ms, up - on the open front
-- door at closing time was replayed on the host SIX times (closed, opened
-- again ...), so the day never ended. Modelled end to end: the guest's hooks
-- fire as measured (the press hook and its two siblings on every frame the
-- button is down, the let-go hook with them), each press goes as three
-- copies over 0-400 ms, the host takes them off the wire. One Started on the
-- host's pawn, the door shut, and the let-go never replayed.
do
    local GI = require("guestinput")
    local KSL_PATH = "/Script/Engine.Default__KismetSystemLibrary"
    local savedKsl = H.staticObjects[KSL_PATH]
    local ksl = H.obj("KismetSystemLibrary", { __isActor = false })
    local frameNo = 5000
    ksl.GetFrameCount = function() return frameNo end
    H.staticObjects[KSL_PATH] = ksl
    UE._resetLookups()
    local clockWas, pcWas = os.clock, UE.GetPlayerController
    local t = clockWas() + 100    -- (not far ahead: later sections open windows at +1000)
    os.clock = function() return t end
    local door = H.obj("Door_FrontDoor_C", { Open = true,
        K2_GetActorLocation = function() return { X = 1734, Y = -784, Z = 50 } end })
    local savedTest = seller["Look At Test"]
    local savedPress = seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"]
    local savedEnd = seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_21"]
    local wasCheckout = till["Player In Checkout Mode"]
    till["Player In Checkout Mode"] = false
    local started, completed = 0, 0
    seller["Look At Test"] = function(self) self["ref Object Look At"] = door end
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = function()
        started = started + 1
        door.Open = not door.Open                      -- the door's Interaction: a toggle
    end
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_21"] = function() completed = completed + 1 end
    UE.GetPlayerController = function() return hostPC end   -- its ServerSetSpectatorLocation is the wire
    Chan._forgetActions()
    GI._forgetPresses(); GI._endHooked(1, true)
    upSends = {}
    local sentPresses, delivered = 0, 0
    local function frame(down, letGo)
        frameNo = frameNo + 1
        UE.beginFrame()
        if down then
            -- Started (first frame) / Triggered (every frame): the hook and its siblings.
            for k = 1, 3 do
                t = t + 0.0003
                if GI._newPress(1) then
                    sentPresses = sentPresses + 1
                    Chan.sendAction(1, { X = 1700, Y = -790, Z = 150 }, { Pitch = -5, Yaw = 2, Roll = 0 })
                end
            end
            GI._release(1)                             -- the let-go hook, firing with them (measured)
        end
        if letGo then GI._release(1) end               -- Completed
        Chan.pump()                                    -- the guest's copies that are due
        while delivered < #upSends do
            delivered = delivered + 1
            upHook(rpcGuestPC, upSends[delivered].loc, upSends[delivered].rot)
        end
        Chan.pump()                                    -- the host acts
        t = t + 1 / 60 - 0.0009
    end
    for _ = 1, 6 do frame(true, false) end             -- 90 ms down at 60 fps
    frame(false, true)                                 -- up
    for _ = 1, 30 do frame(false, false) end           -- half a second: all three copies out and in
    check("one 90 ms click (hooks firing every frame, let-go too): ONE press sent, three copies on the wire",
          sentPresses == 1 and #upSends == 3, ("%d press(es), %d send(s)"):format(sentPresses, #upSends))
    check("and ONE Started on the host's pawn: the open door shut, and stays shut",
          started == 1 and door.Open == false, ("%d Started, door open %s"):format(started, tostring(door.Open)))
    check("the let-go is never replayed on the host (no Completed, no second Interaction)", completed == 0,
          ("%d Completed"):format(completed))
    seller["Look At Test"] = savedTest
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = savedPress
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_21"] = savedEnd
    seller["ref Object Look At"] = nil
    till["Player In Checkout Mode"] = wasCheckout
    GI._endHooked(1, false); GI._forgetPresses()
    Chan._forgetActions()
    upSends = {}
    os.clock, UE.GetPlayerController = clockWas, pcWas
    H.staticObjects[KSL_PATH] = savedKsl
    UE._resetLookups()
    UE.beginFrame()
end

-- The guest's own till showing its profile screen: its clicks stay there,
-- but leaving the till (action 7, sent from tickGuest) must still go out, and
-- the flag (cleared only by the screen's own exit glide) is cleared with it.
do
    local gTill = H.obj("MembershipMachine_C", { ["Player In Checkout Mode"] = true, ["Player is in UI mode"] = true })
    local savedTills = H.world.objects["MembershipMachine_C"]
    H.world.objects["MembershipMachine_C"] = { gTill }
    local Chan2 = require("rpcchan")
    local savedSend = Chan2.sendAction
    local codes = {}
    Chan2.sendAction = function(code) codes[#codes + 1] = code return 1 end
    local savedPawn, savedCam = hostPC.Pawn, hostPC.PlayerCameraManager
    hostPC.Pawn = H.obj("Player_Character_C", { GetAddress = function() return 0x7d00 end })
    hostPC.PlayerCameraManager = H.obj("PlayerCameraManager", { __isActor = false,
        GetAddress = function() return 0x7e00 end,
        GetCameraLocation = function() return { X = 1718, Y = -1486, Z = 150 } end,
        GetCameraRotation = function() return { Pitch = -20, Yaw = -127, Roll = 0 } end })
    UE._resetLookups()
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
    UE.beginFrame()
    check("a guest's own till shows its profile screen only while it is at the till",
          GuestInput2.tillScreenOpen() == true, tostring(GuestInput2.tillScreenOpen()))
    GuestInput2._onPress(1)
    check("a click on that screen is not sent to the host", #codes == 0, table.concat(codes, ","))
    GuestInput2.tickGuest()                       -- notes it is at the till
    gTill["Player In Checkout Mode"] = false      -- taken off it, the screen flag left on
    UE.beginFrame()
    GuestInput2.tickGuest()
    local sent7 = false
    for _, c in ipairs(codes) do if c == 7 then sent7 = true end end
    check("leaving the till from that screen still tells the host, and shuts the screen",
          sent7 and gTill["Player is in UI mode"] == false and GuestInput2.tillScreenOpen() == false,
          ("codes %s, ui %s"):format(table.concat(codes, ","), tostring(gTill["Player is in UI mode"])))
    gTill["Player is in UI mode"] = true          -- stale flag, not at the till
    check("a stale profile-screen flag away from the till does not swallow clicks",
          GuestInput2.tillScreenOpen() == false, tostring(GuestInput2.tillScreenOpen()))
    Chan2.sendAction = savedSend
    hostPC.Pawn, hostPC.PlayerCameraManager = savedPawn, savedCam
    H.world.objects["MembershipMachine_C"] = savedTills
    H.theWorld.NetDriver.ServerConnection = nil
    UE._resetLookups()
    UE.beginFrame()
end

-- The click itself (17 Nov 2026). Keys are polled, and the poll finds a press
-- a frame or two after the game acted on it - or, for a short click across a
-- long frame, not at all. Each press is sent from the game's own input event
-- instead (a hook, on the game thread, with the press), aimed from the pawn's
-- Camera as its own trace saw it; the poll does not send it again.
do
    local Chan2 = require("rpcchan")
    local savedSend = Chan2.sendAction
    local sends = {}
    Chan2.sendAction = function(code, loc, rot) sends[#sends + 1] = { code = code, loc = loc, rot = rot } return 2 end
    local savedPawn, savedCam = hostPC.Pawn, hostPC.PlayerCameraManager
    local savedTills = H.world.objects["MembershipMachine_C"]
    H.world.objects["MembershipMachine_C"] = nil
    local cam = H.obj("CameraComponent", { __isActor = false,
        K2_GetComponentLocation = function() return { X = 890, Y = -1250, Z = 152 } end,
        K2_GetComponentRotation = function() return { Pitch = -30, Yaw = 180, Roll = 0 } end })
    local gp = H.obj("Player_Character_C", { Camera = cam, GetAddress = function() return 0x7d10 end })
    hostPC.Pawn = gp
    hostPC.PlayerCameraManager = H.obj("PlayerCameraManager", { __isActor = false,
        GetAddress = function() return 0x7e10 end,
        GetCameraLocation = function() return { X = 895, Y = -1250, Z = 152 } end,     -- the view two frames on
        GetCameraRotation = function() return { Pitch = -30, Yaw = 174, Roll = 0 } end })
    local EV = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:"
            .. "InpActEvt_Input_Secondary-Trigger_K2Node_EnhancedInputActionEvent_23"
    H.staticObjects[EV] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x9230 end })
    UE._resetLookups()
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
    UE.beginFrame()
    GuestInput2._hookEvents()
    local hook = H.hooks[EV]
    check("a guest's game is listened to at its own input events", type(hook) == "function", type(hook))
    local realClock = os.clock
    local t0 = realClock()
    os.clock = function() return t0 end
    if hook then hook({ get = function() return gp end }) end
    check("a press is sent with the game's own event, aimed from the pawn's Camera (where its trace starts)",
          #sends == 1 and sends[1].code == 2 and sends[1].loc.X == 890 and sends[1].rot.Yaw == 180,
          ("%d send(s), X %s"):format(#sends, tostring(sends[1] and sends[1].loc.X)))
    -- MEASURED with a real mouse: the game fires the event on every frame the
    -- button is down. The frames after the first are the same press.
    local KSL_PATH = "/Script/Engine.Default__KismetSystemLibrary"
    local savedKsl = H.staticObjects[KSL_PATH]
    local ksl = savedKsl or H.obj("KismetSystemLibrary", { __isActor = false })
    local savedFrameCount, frameNo, frameAsks = ksl.GetFrameCount, 1000, 0
    ksl.GetFrameCount = function() frameAsks = frameAsks + 1 return frameNo end
    H.staticObjects[KSL_PATH] = ksl
    UE._resetLookups()
    UE.beginFrame()
    GuestInput2._forgetPresses()
    sends = {}
    -- A frame is 16 ms of the clock, and the button's three events fire in it
    -- one after another.
    local function frame(n)
        frameNo = n
        os.clock = function() return t0 + 10 + (n - 1000) * 0.016 end
        for _ = 1, 3 do hook({ get = function() return gp end }) end
    end
    if hook then for f = 1000, 1012 do frame(f) end end
    check("the game's event firing on every frame the button is down is one press, sent once",
          #sends == 1, ("%d send(s) for 39 firings"):format(#sends))
    check("and the frame is asked for once a frame, not at each of its three firings",
          frameAsks == 13, ("%d ask(s) in 13 frames"):format(frameAsks))
    -- A frame that takes a third of a second while the button is down is still
    -- the same press: frames tell, not the clock.
    if hook then
        frameNo = 1013
        os.clock = function() return t0 + 10.6 end
        hook({ get = function() return gp end })
    end
    check("a long frame while the button is down is not a second press", #sends == 1, ("%d send(s)"):format(#sends))
    if hook then
        frameNo = 1020                                     -- let go, pressed again
        os.clock = function() return t0 + 10.72 end
        hook({ get = function() return gp end })
    end
    check("and the next press, after frames without it, is sent", #sends == 2, ("%d send(s)"):format(#sends))
    ksl.GetFrameCount = savedFrameCount
    H.staticObjects[KSL_PATH] = savedKsl
    UE._resetLookups()
    UE.beginFrame()
    GuestInput2._forgetPresses()
    sends = {}
    os.clock = function() return t0 end
    if hook then hook({ get = function() return gp end }) end
    os.clock = function() return t0 + 0.04 end
    GuestInput2._onPress(2)                       -- the key poll finds the same press
    check("the key poll does not send that press again", #sends == 1, ("%d send(s)"):format(#sends))
    os.clock = function() return t0 + 1.0 end
    GuestInput2._onPress(2)                       -- a press with no event of the pawn's
    check("a press no event made is still sent by the poll, from the view",
          #sends == 2 and sends[2].loc.X == 895, ("%d send(s), X %s"):format(#sends, tostring(sends[2] and sends[2].loc.X)))
    local other = H.obj("Player_Character_C", { Camera = cam, GetAddress = function() return 0x7d20 end })
    os.clock = function() return t0 + 2.0 end
    GuestInput2._forgetPresses()
    if hook then hook({ get = function() return other end }) end
    check("another pawn's event is not this guest's press", #sends == 2, ("%d send(s)"):format(#sends))
    os.clock = realClock
    H.staticObjects[EV] = nil
    Chan2.sendAction = savedSend
    hostPC.Pawn, hostPC.PlayerCameraManager = savedPawn, savedCam
    H.world.objects["MembershipMachine_C"] = savedTills
    H.theWorld.NetDriver.ServerConnection = nil
    UE._resetLookups()
    UE.beginFrame()
end

-- The cash drawer: on the host it slid open, on a guest it stayed shut.
local hostCo = H.spawn("CheckOut_C", { ["Checkout Draw is open"] = true, ["User can close the Cash Drawer"] = false,
    ["Actual Payback"] = 0, ["Money receive"] = 2500, ["Money to Payback"] = 400, ["Total of bill"] = 2100 })
UE._resetLookups()      -- an earlier tick looked for a CheckOut_C, found none, and backed off
UE.beginFrame()
later()                 -- the drawer is looked at five times a second, not every tick
sentBefore = #sentStrings
GuestInput2.tickHost()
local tillMsg = nil
for i = sentBefore + 1, #sentStrings do if sentStrings[i]:find("RT1|till", 1, true) then tillMsg = sentStrings[i] end end
check("the host's cash drawer goes to the guests", tillMsg ~= nil and tillMsg:find("p=400", 1, true) ~= nil,
      tostring(tillMsg))
local drawerComp = H.obj("SceneComponent", { __isActor = false,
    K2_SetRelativeLocation = function(self, v) self.rel = v end })
local refreshed = 0
H.dr = { bill5 = H.obj("Money_5bucks_C", { ["can be Interact with"] = false }),
    coin25 = H.obj("Money_25pennies_C", { ["can be Interact with"] = false }), played = {}, labels = {} }
H.dr.audio = function(name) return H.obj("AudioComponent", { __isActor = false,
    Play = function() H.dr.played[#H.dr.played + 1] = name end }) end
local guestCo = H.obj("CheckOut_C", { ["Checkout Draw is open"] = false, ["cash drawer"] = drawerComp,
    ["Refresh Display"] = function() refreshed = refreshed + 1 end,
    ["Array Money Base ref"] = { ForEach = function(_, fn)
        for i, m in ipairs({ H.dr.bill5, H.dr.coin25 }) do fn(i, { get = function() return m end }) end
    end },
    ["Toggle Widge 3D Text Visiblity"] = function(_, v) H.dr.labels[#H.dr.labels + 1] = v end,
    ["Audio_Drawer-Open"] = H.dr.audio("open"), ["Audio_Drawer-Close"] = H.dr.audio("close") })
H.world.objects["CheckOut_C"] = { guestCo }
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, tillMsg or "")
Chan.pump()
check("the guest's drawer opens where the host's is, with the same numbers",
      guestCo["Checkout Draw is open"] == true and drawerComp.rel and drawerComp.rel.Y == 35
      and guestCo["Money to Payback"] == 400 and guestCo["Money receive"] == 2500 and refreshed == 1,
      ("open=%s Y=%s due=%s refreshed=%d"):format(tostring(guestCo["Checkout Draw is open"]),
       tostring(drawerComp.rel and drawerComp.rel.Y), tostring(guestCo["Money to Payback"]), refreshed))
check("with it the guest's own bills and coins can be clicked, their labels show, and the drawer's own sound plays once",
      H.dr.bill5["can be Interact with"] == true and H.dr.coin25["can be Interact with"] == true and H.dr.labels[1] == true
      and #H.dr.played == 1 and H.dr.played[1] == "open",
      ("bill %s coin %s labels %s played %s"):format(tostring(H.dr.bill5["can be Interact with"]),
       tostring(H.dr.coin25["can be Interact with"]), tostring(H.dr.labels[1]), table.concat(H.dr.played, ",")))
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, tillMsg or "")
Chan.pump()
check("the same word again plays nothing more", #H.dr.played == 1, table.concat(H.dr.played, ","))
H.dr.shut = (tillMsg or ""):gsub("o=1", "o=0")
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, H.dr.shut)
Chan.pump()
check("the host's drawer shut: the guest's money is not clickable, and the close sound plays",
      H.dr.bill5["can be Interact with"] == false and H.dr.played[2] == "close" and #H.dr.played == 2,
      ("bill %s played %s"):format(tostring(H.dr.bill5["can be Interact with"]), table.concat(H.dr.played, ",")))
H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["CheckOut_C"] = nil
UE.beginFrame()

-- W on the guest: the machine's own binding, so the host hears it as action 7.
tillCalls = {}
later()
upHook(rpcGuestPC, { X = 1718, Y = -1486, Z = 150 }, UE.rotArg({ Pitch = 0, Yaw = 180, Roll = 107 }))
Chan.pump()
check("leaving the till on the guest leaves it on the host, the same way",
      till["Player In Checkout Mode"] == false and tillCalls[1] == "toggle false"
      and tillCalls[2] == "stop out" and tillCalls[3] == "finish out", table.concat(tillCalls, ", "))

-- Action 28 (since 1.9.9): the guest's own game went onto the register. The
-- host takes that, not a guess from clicks - when the guest is beside it.
do
    local locWas = seller.K2_GetActorLocation
    seller.K2_GetActorLocation = function() return { X = 4700, Y = -1557, Z = 90 } end
    tillCalls = {}
    UE.beginFrame()
    later()
    upHook(rpcGuestPC, { X = 4700, Y = -1557, Z = 150 }, UE.rotArg({ Pitch = 1, Yaw = 180, Roll = 128 }))
    Chan.pump()
    check("a guest's game on the register 30 m from the host's is not put on it (action 28)",
          till["Player In Checkout Mode"] == false and #tillCalls == 0, table.concat(tillCalls, ", "))
    seller.K2_GetActorLocation = function() return { X = 1700, Y = -1500, Z = 90 } end
    UE.beginFrame()
    later()
    upHook(rpcGuestPC, { X = 1700, Y = -1500, Z = 150 }, UE.rotArg({ Pitch = 2, Yaw = 180, Roll = 128 }))
    Chan.pump()
    check("one beside it is: the host puts that guest at the till, its glide stopped",
          till["Player In Checkout Mode"] == true and tillCalls[1] == "toggle true" and tillCalls[2] == "stop in",
          table.concat(tillCalls, ", "))
    tillCalls = {}
    UE.beginFrame()
    later()
    upHook(rpcGuestPC, { X = 1700, Y = -1500, Z = 150 }, UE.rotArg({ Pitch = 3, Yaw = 180, Roll = 107 }))
    Chan.pump()
    check("and its 7 lets the register go again", till["Player In Checkout Mode"] == false
          and tillCalls[1] == "toggle false", table.concat(tillCalls, ", "))
    seller.K2_GetActorLocation = locWas
end

-- What the guest picked in the skin picker (action 8: place, tool, choice).
local chosen = {}
local skinWall = H.spawn("Wall_C", {
    AC_MeshSkin = H.obj("AC_MeshSkin_C", { __isActor = false, ["Current Mesh Use"] = 0, ["Current Skin Use"] = 1 }),
    K2_GetActorLocation = function() return { X = 1500, Y = -1800, Z = 0 } end,
    ["Set new Skin"] = function(_, id) chosen[#chosen + 1] = id end })
UE.beginFrame()
later()
upHook(rpcGuestPC, { X = 1500, Y = -1800, Z = 0 }, UE.rotArg({ Pitch = 3, Yaw = 4, Roll = 108 }))
Chan.pump()
check("what a guest picks in the skin picker is set on the host's copy", chosen[1] == 4, tostring(chosen[1]))

-- A guest at a machine worked by looking around (machines.lua): the return desk.
do
    local Machines = require("machines")
    local calls, cursorCalls, handed = {}, {}, {}
    local function tl(name)
        return H.obj("TimelineComponent", { __isActor = false, playing = false,
            IsPlaying = function(self) return self.playing end,
            Stop = function(self) self.playing = false calls[#calls + 1] = "stop " .. name end })
    end
    local tin, tout = tl("in"), tl("out")
    local desk = H.obj("Return_C", { ["In Machine Mode"] = false, ["Player is currently moving"] = false,
        ["Hide Cursor Interface while Using"] = false,
        ["Timeline Moving player to the SlushMachine"] = tin, ["Timeline Moving player out of SlushMachine"] = tout,
        K2_GetActorLocation = function() return { X = 900, Y = -400, Z = 90 } end,
        ["Toggle Machine"] = function(self, on)
            calls[#calls + 1] = "toggle " .. tostring(on)
            if on then
                self["In Machine Mode"], self["Player is currently moving"], tin.playing = true, true, true
            elseif not self["Player is currently moving"] then
                self["Player is currently moving"], tout.playing = true, true
            end
        end,
        ["Timeline Moving player to the SlushMachine__FinishedFunc"] = function(self)
            calls[#calls + 1] = "finish in" self["Player is currently moving"] = false end,
        ["Timeline Moving player out of SlushMachine__FinishedFunc"] = function(self)
            calls[#calls + 1] = "finish out"
            self["Player is currently moving"], self["In Machine Mode"] = false, false
        end })
    local screenMachine = H.obj("ComputerScreen_C", { ["In Machine Mode"] = false,
        ["Hide Cursor Interface while Using"] = true,
        K2_GetActorLocation = function() return { X = 2000, Y = 0, Z = 90 } end,
        ["Toggle Machine"] = function() calls[#calls + 1] = "screen machine toggled" end })
    local cursors = {}
    -- Another machine two metres from the desk, with a cursor it keeps for good.
    -- (Kept on tables already here: the main chunk is at Lua's limit of 200 locals.)
    handed.pop = {}
    cursors.popMachine = H.obj("PopcornMachine_C", { ["In Machine Mode"] = false,
        K2_GetActorLocation = function() return { X = 1100, Y = -400, Z = 90 } end })
    local savedFindAll, savedSellerAt = UE.findAll, seller.K2_GetActorLocation
    Machines._forgetPlaces()
    UE.findAll = function(short)
        if short == "MachineActor_C" then return { desk, screenMachine, cursors.popMachine } end
        if short == "Cursor-Movement_Distance_C" then return cursors end
        return savedFindAll(short)
    end
    seller.K2_GetActorLocation = function() return { X = 880, Y = -420, Z = 92 } end
    local guestKey = rpcGuestPC:GetFullName()
    local function send(roll, pitch, loc)
        UE.beginFrame()
        later()
        upHook(rpcGuestPC, loc or { X = 900, Y = -400, Z = 90 }, UE.rotArg({ Pitch = pitch or 0, Yaw = 20, Roll = roll }))
        Chan.pump()
    end

    send(114, 1)
    check("a guest sitting at the return desk is sat there on the host, the glide stopped and finished as the guest",
          desk["In Machine Mode"] == true and calls[1] == "toggle true" and calls[2] == "stop in"
          and calls[3] == "finish in" and Machines._seated()[guestKey] ~= nil, table.concat(calls, ", "))
    send(114, 1)
    check("saying so again (every few seconds) does not sit them down twice", #calls == 3, table.concat(calls, ", "))

    -- A drag: the guest's cursor hears the button go down (before the pawn,
    -- as the input stack orders them), the camera while it is held, and the
    -- release - all on the host, as the guest.
    local cur = H.obj("Cursor-Movement_Distance_C", { ["ref As Player Character"] = seller, ["Started Testing"] = false,
        K2_GetActorLocation = function() return { X = 920, Y = -380, Z = 100 } end,
        ["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_1"] = function(self)
            cursorCalls[#cursorCalls + 1] = "started" self["Started Testing"] = true end,
        ["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_0"] = function()
            cursorCalls[#cursorCalls + 1] = "held" end,
        ["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_3"] = function(self)
            cursorCalls[#cursorCalls + 1] = "done" self["Started Testing"] = false end,
        ["Force End of Main Trigger"] = function() cursorCalls[#cursorCalls + 1] = "forced" end })
    cursors[1] = cur
    local savedLmb = seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"]
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = function()
        cursorCalls[#cursorCalls + 1] = "pawn" end
    send(101, -30, { X = 880, Y = -420, Z = 150 })
    check("a guest's left click at the machine reaches its drag cursor, then the pawn",
          cursorCalls[1] == "started" and cursorCalls[2] == "pawn", table.concat(cursorCalls, ", "))
    send(116, -35, { X = 880, Y = -420, Z = 150 })
    send(115, -40, { X = 880, Y = -420, Z = 150 })
    check("held, then let go: the cursor hears both",
          cursorCalls[3] == "held" and cursorCalls[4] == "done", table.concat(cursorCalls, ", "))
    seller["InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20"] = savedLmb

    -- A cursor the desk spawned after an animation took the HOST as its player.
    local hostCur = H.obj("Cursor-Movement_Distance_C", { ["ref As Player Character"] = hostPC.Pawn,
        K2_GetActorLocation = function() return { X = 910, Y = -390, Z = 100 } end,
        ["Toggle Input"] = function(self, on)
            handed[#handed + 1] = tostring(on)
            if on then self["ref As Player Character"] = seller end     -- as the guest: player 0 is the guest
        end })
    cursors[2] = hostCur
    -- MEASURED (18 Nov 2026): a guest at the return desk was handed the POPCORN
    -- machine's cursor, 3.3 m away - anything within 4 m was taken.
    cursors[3] = H.obj("Cursor-Movement_Distance_C", { ["ref As Player Character"] = hostPC.Pawn,
        K2_GetActorLocation = function() return { X = 1150, Y = -400, Z = 100 } end,
        ["Toggle Input"] = function(_, on) handed.pop[#handed.pop + 1] = tostring(on) end })
    UE.beginFrame()
    GuestInput2.tickHost()
    check("a drag cursor the guest's machine gave the host is handed to the guest",
          handed[1] == "false" and handed[2] == "true" and hostCur["ref As Player Character"] == seller,
          table.concat(handed, ", "))
    check("another machine's cursor, though within reach of the guest's, is left with the host",
          #handed.pop == 0, table.concat(handed.pop, ", "))

    -- A machine worked with the mouse pointer: its UI is the guest's own.
    calls = {}
    send(114, 0)
    check("getting up on the guest gets them up on the host, the same way",
          desk["In Machine Mode"] == false and calls[1] == "toggle false" and calls[2] == "stop out"
          and calls[3] == "finish out" and Machines._seated()[guestKey] == nil, table.concat(calls, ", "))
    check("and the cursor it was handed goes back to the host's player: off as the guest, on again as the host",
          handed[3] == "false" and handed[4] == "true" and #handed == 4 and #handed.pop == 0, table.concat(handed, ", "))
    calls = {}
    send(114, 1, { X = 2000, Y = 0, Z = 90 })
    check("a machine worked with the mouse pointer is left to the guest's own screen",
          #calls == 0 and Machines._seated()[guestKey] == nil, table.concat(calls, ", "))

    -- Sat down, then not heard from: got up on the host.
    send(114, 1)
    calls = {}
    fakeNow = fakeNow + 11
    UE.beginFrame()
    GuestInput2.tickHost()
    check("a seated guest not heard from for 10 s is got up on the host",
          desk["In Machine Mode"] == false and calls[1] == "toggle false" and Machines._seated()[guestKey] == nil,
          table.concat(calls, ", "))

    -- A guest who LEAVES while seated, in the middle of a drag (found reading
    -- the code, 2 Dec 2026): the machine was freed, but its cursor kept the
    -- departed guest as its player - and its drag running - so the host
    -- could not drag there again. (Tables, not locals: the main chunk is at
    -- Lua's limit of 200 locals.)
    send(114, 1)
    cursors.left = H.obj("Cursor-Movement_Distance_C", { ["ref As Player Character"] = seller, ["Started Testing"] = true,
        ["Initial-Collision"] = H.obj("BoxComponent", { __isActor = false,
            SetCollisionEnabled = function(self, v) self.col = v end }),
        K2_GetActorLocation = function() return { X = 905, Y = -395, Z = 100 } end,
        ["End Trace distance Fct"] = function(self, done) self.ended = done self["Started Testing"] = false end,
        ["Toggle Input"] = function(self, on) self.toggled = on self["ref As Player Character"] = hostPC.Pawn end })
    cursors.popLeft = H.obj("Cursor-Movement_Distance_C", { ["ref As Player Character"] = seller,
        K2_GetActorLocation = function() return { X = 1150, Y = -400, Z = 100 } end,
        ["Toggle Input"] = function(self, on) self.toggled = on end })
    cursors[#cursors + 1] = cursors.left
    cursors[#cursors + 1] = cursors.popLeft
    cursors.pawnWas, rpcGuestPC.Pawn = rpcGuestPC.Pawn, nil        -- gone: no pawn, and soon no controller
    UE.beginFrame()
    GuestInput2.tickHost()
    check("a guest who leaves while seated: the machine is freed and its cursor goes back to the host",
          desk["In Machine Mode"] == false and Machines._seated()[guestKey] == nil and cursors.left.toggled == true
          and cursors.left["ref As Player Character"] == hostPC.Pawn,
          ("machine mode %s, toggled %s"):format(tostring(desk["In Machine Mode"]), tostring(cursors.left.toggled)))
    check("its drag, left running, is ended as cancelled and the cursor can be clicked again",
          cursors.left.ended == false and cursors.left["Started Testing"] == false and cursors.left["Initial-Collision"].col == 3,
          ("ended %s, collision %s"):format(tostring(cursors.left.ended), tostring(cursors.left["Initial-Collision"].col)))
    check("another machine's cursor is not touched", cursors.popLeft.toggled == nil, tostring(cursors.popLeft.toggled))
    rpcGuestPC.Pawn = cursors.pawnWas
    ;(function()     -- (a loop's own locals would go past the 200 as well)
        for i = #cursors, 1, -1 do if cursors[i] == cursors.left or cursors[i] == cursors.popLeft then table.remove(cursors, i) end end
    end)()

    UE.findAll, seller.K2_GetActorLocation = savedFindAll, savedSellerAt
    Machines.reset()
end

-- The end-of-day summary is up on the host: about 4 s in, the game makes the
-- front door usable again, and a guest shutting it would start a second end
-- of the day.
gm["End of Day Interface"] = H.obj("UI_EndOfTheDay_C", { __isActor = false, IsInViewport = function() return true end })
local rmb = 0
seller["InpActEvt_Input_Secondary-Trigger_K2Node_EnhancedInputActionEvent_23"] = function() rmb = rmb + 1 end
local windowsBefore = windows
UE.beginFrame()
later()
upHook(rpcGuestPC, { X = 1360, Y = -1250, Z = 152 }, UE.rotArg({ Pitch = -10, Yaw = 113, Roll = 102 }))
Chan.pump()
check("while the end-of-day summary is up a guest's press is not replayed",
      rmb == 0 and windows == windowsBefore, ("%d press(es) replayed"):format(rmb))
gm["End of Day Interface"] = nil

os.clock = realClock
for _, pair in ipairs({ { "MembershipMachine_C", till }, { "CheckOut_C", hostCo }, { "Wall_C", skinWall } }) do
    for i, o in ipairs(H.world.objects[pair[1]] or {}) do
        if o == pair[2] then table.remove(H.world.objects[pair[1]], i) break end
    end
end

H.theWorld.NetDriver.ServerConnection = nil
hostPC.Pawn = savedHostPawn
rpcGuestPC.Pawn = nil
H.world.objects["Core_Gamemode_C"] = {}
for i, o in ipairs(H.world.objects["Player_Character_C"] or {}) do
    if o == seller then table.remove(H.world.objects["Player_Character_C"], i) break end
end
Native._fake(nil)
GuestInput2.reset()
UE.beginFrame()
end

do
print("\n-- shelf titles and text signs --")
-- REPORTED: every shelf title on a guest read "Default Text". The shelf works
-- its title's genre out from the tapes its containers hold, and on a guest
-- they hold nothing (not replicated): genre 0, empty - the placeholder tile.
local SkinSync = require("skinsync")
SkinSync.reset()
local function title(x, y, z, g, t, e, v, yaw)
    local o = H.spawn("ShelveTitle_C", { Genre = g, ["Special Tag"] = t, ["Empty Shelf"] = e,
        ["Shelf Title Visiblity"] = v, calls = {},
        K2_GetActorLocation = function() return { X = x, Y = y, Z = z } end,
        K2_GetActorRotation = function() return { pitch = 0, Yaw = yaw or 90, Roll = 0 } end })
    o["Update Material"] = function(self, gg, tt, ee)
        self.calls[#self.calls + 1] = ("update %d %d %s"):format(gg, tt, tostring(ee))
        self.Genre, self["Special Tag"], self["Empty Shelf"] = gg, tt, ee
    end
    o["Shelve Title Visiblity"] = function(self, vv)
        self.calls[#self.calls + 1] = "visible " .. tostring(vv)
        self["Shelf Title Visiblity"] = vv
    end
    return o
end
local savedTitles = H.world.objects["ShelveTitle_C"]
H.world.objects["ShelveTitle_C"] = {}
title(1500, -1800, 210, 5, 0, false, true)        -- a drama shelf
title(1600, -1800, 210, 3, 1, true, false)        -- an empty one, its title hidden
title(1700, -1800, 210, 7, 0, false, true)
title(1700, -1800, 210, 4, 0, true, true, -90)    -- the other face of a double-sided shelf
title(0, 0, -5000, 9, 0, false, true)             -- packed in a box: not sent
-- A sign the player wrote over the snacks: its words come from the save.
local function textSign(x, y, z, words)
    local o = H.spawn("TextSign_C", { ["User Text"] = FText(words), updates = 0,
        K2_GetActorLocation = function() return { X = x, Y = y, Z = z } end,
        K2_GetActorRotation = function() return { pitch = 0, Yaw = -90, Roll = 0 } end })
    o["Update Text"] = function(self) self.updates = self.updates + 1 end
    return o
end
local savedSigns = H.world.objects["TextSign_C"]
H.world.objects["TextSign_C"] = {}
textSign(767, -1808, 184, "SNACKS")
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()
local sentBefore = #sentStrings
SkinSync.tickHost(5000)
local titlesMsg, signsMsg = nil, nil
for i = sentBefore + 1, #sentStrings do
    if sentStrings[i]:find("RT1|titles", 1, true) then titlesMsg = sentStrings[i] end
    if sentStrings[i]:find("RT1|signs", 1, true) then signsMsg = sentStrings[i] end
end
check("and every text sign's words", signsMsg ~= nil and signsMsg:find("767;-1808;184;270;SNACKS", 1, true) ~= nil,
      tostring(signsMsg))
check("the host sends every shelf title's genre, tag, emptiness and visibility",
      titlesMsg ~= nil and titlesMsg:find("1500;-1800;210;90;5;0;0;1", 1, true) ~= nil
      and titlesMsg:find("1600;-1800;210;90;3;1;1;0", 1, true) ~= nil
      and titlesMsg:find("1700;-1800;210;270;4;0;1;1", 1, true) ~= nil, tostring(titlesMsg))
check("but not the titles of shelves packed away below the floor",
      titlesMsg ~= nil and titlesMsg:find("-5000", 1, true) == nil, tostring(titlesMsg))

-- The guest: its own titles, as the guest's shelves left them.
H.world.objects["ShelveTitle_C"] = {}
local g1 = title(1500, -1800, 210, 0, 0, true, true)
local g2 = title(1600.003, -1800, 210, 0, 0, true, true)
local g3 = title(1700, -1800, 210, 7, 0, false, true)   -- happens to agree already
local g4 = title(1700, -1800, 210, 0, 0, false, true, -90)
H.world.objects["TextSign_C"] = {}
local gSign = textSign(767.002, -1808, 184, "Default Text")
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
-- FText properties are written through KismetSystemLibrary SetTextPropertyByName
-- (UE.setText): a plain FText write overruns by 8 bytes on this build.
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.obj("KismetSystemLibrary", { __isActor = false,
    SetTextPropertyByName = function(_, obj, name, text) obj[name:ToString()] = text end })
UE._resetLookups()
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, titlesMsg or "")
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, signsMsg or "")
Chan.pump()
SkinSync.tickGuest(6000)
check("a guest title is given the host's values through its own Update Material",
      g1.calls[1] == "update 5 0 false", table.concat(g1.calls, ", "))
check("an empty shelf's title stays empty, and a hidden one is hidden",
      g2.calls[1] == "update 3 1 true" and g2.calls[2] == "visible false", table.concat(g2.calls, ", "))
check("each title is dressed once even where it agrees (its own may never have run)",
      #g3.calls == 1 and g3.calls[1] == "update 7 0 false", table.concat(g3.calls, ", "))
check("the two faces of a double-sided shelf are told apart by the way they face",
      g4.calls[1] == "update 4 0 true", table.concat(g4.calls, ", "))
check("a guest's text sign says the host's words, drawn by its own Update Text",
      gSign["User Text"]:ToString() == "SNACKS" and gSign.updates == 1,
      gSign["User Text"]:ToString() .. (" (%d update(s))"):format(gSign.updates))
SkinSync.tickGuest(6020)
check("a title that still shows the host's values is left alone", #g1.calls == 1 and #g3.calls == 1,
      ("%d / %d calls"):format(#g1.calls, #g3.calls))
-- The guest's own shelf works its genre out again (a container event).
g1.Genre, g1["Empty Shelf"] = 0, true
SkinSync.tickGuest(6040)
check("one the guest's own shelf changed back is given the host's values again",
      #g1.calls == 2 and g1.calls[2] == "update 5 0 false", table.concat(g1.calls, ", "))
-- SEEN in the game (3 Dec): a sign edited on a guest (storeedits.lua) was put
-- back to the host's old words by this check, until the host's next full
-- list 30 s later. The edit now tells skinsync what is wanted there.
gSign["User Text"] = FText("BEV OPEN")
check("an edit made or applied on the guest is kept as what that sign should say",
      SkinSync.expect("TextSign_C", gSign) == true)
SkinSync.tickGuest(6100)
check("...so the next check does not put the old words back",
      gSign["User Text"]:ToString() == "BEV OPEN" and gSign.updates == 1,
      gSign["User Text"]:ToString() .. (" (%d update(s))"):format(gSign.updates))

H.theWorld.NetDriver.ServerConnection = nil
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = nil
UE._resetLookups()
H.world.objects["ShelveTitle_C"] = savedTitles
H.world.objects["TextSign_C"] = savedSigns
SkinSync.reset()
UE.beginFrame()
end

do
print("\n-- film posters --")
-- A poster's film is its "Specific SKU", from the host's save. A guest never
-- loads the save, and with SKU 0 the poster rolls a random film of its own.
local SkinSync = require("skinsync")
SkinSync.reset()
local function poster(x, y, z, sku, yaw)
    local o = H.spawn("PosterFrame_C", { ["Specific SKU"] = sku, applied = {},
        K2_GetActorLocation = function() return { X = x, Y = y, Z = z } end,
        K2_GetActorRotation = function() return { pitch = 0, Yaw = yaw, Roll = 0 } end })
    -- Game build 26584658 (the Video Game Rental update) renamed it from
    -- "Apply Material for Film based on SKU".
    o["Apply Material based on SKU"] = function(self, force)
        self.applied[#self.applied + 1] = ("%d %s"):format(self["Specific SKU"], tostring(force))
    end
    return o
end
local savedPosters = H.world.objects["PosterFrame_C"]
H.world.objects["PosterFrame_C"] = {}
poster(900, -1200, 150, 41207, 180)
poster(950, -1200, 150, 0, 180)             -- no film picked yet: nothing to say
H.theWorld.NetDriver.ServerConnection = nil
UE._resetLookups()
UE.beginFrame()
local sentBefore = #sentStrings
SkinSync.tickHost(8000)
local postersMsg = nil
for i = sentBefore + 1, #sentStrings do
    if sentStrings[i]:find("RT1|posters", 1, true) then postersMsg = sentStrings[i] end
end
check("the host sends each poster's film, by place and facing",
      postersMsg ~= nil and postersMsg:find("900;-1200;150;180;41207", 1, true) ~= nil
      and postersMsg:find("950;", 1, true) == nil, tostring(postersMsg))

-- The guest's copy of that poster, showing the film its own load rolled.
H.world.objects["PosterFrame_C"] = {}
local gp = poster(900.004, -1200, 150, 33001, 180)
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, postersMsg or "")
Chan.pump()
SkinSync.tickGuest(9000)
check("a guest's poster shows the host's film, drawn by its own Apply Material based on SKU",
      gp["Specific SKU"] == 41207 and gp.applied[1] == "41207 false", table.concat(gp.applied, ", "))
SkinSync.tickGuest(9020)
check("and is left alone while it shows it", #gp.applied == 1, ("%d apply(s)"):format(#gp.applied))

H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["PosterFrame_C"] = savedPosters
SkinSync.reset()
UE._resetLookups()
UE.beginFrame()
end

do
print("\n-- the register: its screen and the change on the counter --")
local GuestInput3 = require("guestinput")
GuestInput3.reset()
local function textBlock(s)
    return H.obj("TextBlock", { __isActor = false, Text = FText(s),
        SetText = function(self, t) self.Text = t end })
end
local function material(name)
    local m = H.obj("Material", { __isActor = false })
    m.GetFName = function() return FName(name) end
    return m
end

-- The host's machine: a customer's bill on the screen.
local hostLines = {
    H.obj("UI_Screen_ProductScan_C", { __isActor = false, Name = "RAIN WOMAN", Price = 3.5, ProductType = 1,
        txt_Tag = H.obj("MultiLineEditableText", { __isActor = false, Text = FText("NEW"), Visibility = 0 }) }),
    H.obj("UI_Screen_Checkout_Fees_C", { __isActor = false, Name = "Late fee", Price = 1.25, ["Fees Error Type"] = 2 }),
}
local hostBox = H.obj("ScrollBox", { __isActor = false,
    GetChildrenCount = function() return #hostLines end,
    GetAllChildren = function() return hostLines end })
local hostW = H.obj("UI_Screen_Membership_Widget_C", { __isActor = false,
    ScrollBox_ScanProduct = hostBox,
    WidgetSwitcher = H.obj("WidgetSwitcher", { __isActor = false, ActiveWidgetIndex = 1 }),
    ["Price Total"] = 4.75,
    ["txt_Member-name_checkoutpage"] = textBlock("Ada Lovelace"),
    ["txt_Member-Membership_checkoutpage"] = textBlock("0042"),
    txt_desktop_date = textBlock("Monday 3, Spring"),
    TextBlock_StoreName = textBlock("BLOCKBUSTED") })
local hostScreen = material("M_CheckoutScreen")
local hostTill = H.spawn("MembershipMachine_C", {
    Widget = H.obj("WidgetComponent", { __isActor = false, GetWidget = function() return hostW end }),
    LA_CashRegister_A_03 = H.obj("StaticMeshComponent", { __isActor = false,
        GetMaterial = function() return hostScreen end }) })
-- The change the guest counted: one bill on the counter, one stack in the drawer.
local function money(onTable)
    return H.spawn("Money_10bucks_C", { bReplicates = false, bReplicateMovement = false, onTable = onTable,
        GetLocalRole = function() return 3 end,
        SetReplicates = function(self, v) self.setWhileOff = (self.bReplicates == false) self.bReplicates = v end,
        SetReplicateMovement = function(self, v) self.bReplicateMovement = v end,
        FlushNetDormancy = function() end })
end
local counted, stack = money(true), money(false)
local hostCo = H.spawn("CheckOut_C", { ["Checkout Draw is open"] = true, ["User can close the Cash Drawer"] = false,
    ["Actual Payback"] = 1000, ["Money receive"] = 2500, ["Money to Payback"] = 400, ["Total of bill"] = 2100,
    ["Array of Spawned Money on table ref"] = { counted } })
H.theWorld.NetDriver.ServerConnection = nil
UE._resetLookups()
UE.beginFrame()
local sentBefore = #sentStrings
GuestInput3.tickHost()
local billMsg = nil
for i = sentBefore + 1, #sentStrings do
    if sentStrings[i]:find("RT1|bill", 1, true) then billMsg = sentStrings[i] end
end
check("the host sends the register's bill to the guests",
      billMsg ~= nil and billMsg:find("Ada Lovelace", 1, true) ~= nil
      and billMsg:find("p\tRAIN WOMAN\t3.50\t1\tNEW", 1, true) ~= nil
      and billMsg:find("f\tLate fee\t1.25\t2\t", 1, true) ~= nil, tostring(billMsg))
check("the change counted onto the counter is made to replicate - SetReplicates first",
      counted.bReplicates == true and counted.setWhileOff == true and counted.bReplicateMovement == true,
      ("bReplicates=%s set while off=%s"):format(tostring(counted.bReplicates), tostring(counted.setWhileOff)))
check("the drawer's own stacks are left alone (every machine has them)", stack.bReplicates == false,
      tostring(stack.bReplicates))
-- A guest's press at the till: the screen goes out on the next tick, not the
-- next half second (the guest saw the bill ~2 s after scanning).
do
    local clockWas = os.clock
    local t = clockWas() + 1000       -- past any window an earlier section opened
    os.clock = function() return t end
    GuestInput3.tickHost()            -- whatever was due goes now; the next look is half a second away
    hostW["txt_Member-name_checkoutpage"] = textBlock("Grace Hopper")
    local function billSince(n)
        for i = n + 1, #sentStrings do
            if sentStrings[i]:find("RT1|bill", 1, true) and sentStrings[i]:find("Grace Hopper", 1, true) then return true end
        end
        return false
    end
    local before = #sentStrings
    GuestInput3.tickHost()
    local waited = not billSince(before)
    GuestInput3._tillBurst()
    before = #sentStrings
    GuestInput3.tickHost()
    check("after a guest's press at the till, the register's screen goes out on the next tick",
          waited and billSince(before), ("held to the half second: %s, sent after the press: %s")
              :format(tostring(waited), tostring(billSince(before))))
    -- ...and between ticks (main.lua's fast loop): a scan's bill does not
    -- wait for the next 10 Hz tick (REPORTED 16 Nov 2026, "super slow").
    hostW["txt_Member-name_checkoutpage"] = textBlock("Katherine Johnson")
    local function namedSince(n, name)
        for i = n + 1, #sentStrings do
            if sentStrings[i]:find("RT1|bill", 1, true) and sentStrings[i]:find(name, 1, true) then return true end
        end
        return false
    end
    before = #sentStrings
    GuestInput3.fastHost(t)
    local fastSent = namedSince(before, "Katherine Johnson")
    t = t + 60                        -- long after the burst
    hostW["txt_Member-name_checkoutpage"] = textBlock("Dorothy Vaughan")
    before = #sentStrings
    GuestInput3.fastHost(t)
    local idleSent = namedSince(before, "Dorothy Vaughan")
    check("in the burst after a press, the fast loop sends the screen between ticks - and only then",
          fastSent and not idleSent, ("in the burst: %s, after it: %s"):format(tostring(fastSent), tostring(idleSent)))
    os.clock = clockWas
end

-- The guest's machine: the desktop page, the screensaver on.
local calls = {}
local guestLines = {}
local guestBox = H.obj("ScrollBox", { __isActor = false,
    GetChildrenCount = function() return #guestLines end,
    GetChildAt = function(_, i) return guestLines[i + 1] end,
    AddChild = function(_, line)
        calls[#calls + 1] = ("product %s %.2f %d"):format(line.Name, line.Price, line.ProductType)
        guestLines[#guestLines + 1] = line
    end })
-- The guest builds a product's line itself (no TSet parameter from Lua):
-- the widget library makes it, KismetSystemLibrary's *ByName setters fill it.
local PRODUCT_LINE = "/Game/VideoStore/asset/prop/CheckOut/UI_Screen_ProductScan.UI_Screen_ProductScan_C"
H.staticObjects[PRODUCT_LINE] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
    Create = function()
        return H.obj("UI_Screen_ProductScan_C", { __isActor = false,
            txt_Tag = H.obj("MultiLineEditableText", { __isActor = false, Visibility = 1,
                SetText = function(self, t) self.Text = t end,
                SetVisibility = function(self, v) self.Visibility = v end }) })
    end })
local function byName(_, obj, name, v) obj[name:ToString()] = v end
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.obj("KismetSystemLibrary", { __isActor = false,
    SetStringPropertyByName = byName, SetDoublePropertyByName = byName, SetBytePropertyByName = byName })
local setCalls = 0
local guestSwitcher = H.obj("WidgetSwitcher", { __isActor = false, ActiveWidgetIndex = 0 })
local guestW = H.obj("UI_Screen_Membership_Widget_C", { __isActor = false,
    ScrollBox_ScanProduct = guestBox, WidgetSwitcher = guestSwitcher,
    ["txt_Member-name_checkoutpage"] = textBlock(""), ["txt_Member-Membership_checkoutpage"] = textBlock(""),
    txt_desktop_date = textBlock(""), TextBlock_StoreName = textBlock(""),
    ["Clear Scan Product list"] = function() guestLines = {} calls[#calls + 1] = "clear" end,
    -- Never called: its tags are a TSet parameter (the guest hung once).
    ["Add Product Scanned to the list"] = function() setCalls = setCalls + 1 end,
    ["Set Price Total to interface"] = function(self, total) self.shownTotal = total end,
    ["Add Fees to the list"] = function(_, name, price, kind)
        calls[#calls + 1] = ("fee %s %.2f %d"):format(name, price, kind)
    end,
    ["Switch Widget Page"] = function(_, p) guestSwitcher.ActiveWidgetIndex = p end })
local guestScreen = material("M_Monitor_SaveScreen")
local refreshed = 0
local guestTill = H.obj("MembershipMachine_C", {
    Widget = H.obj("WidgetComponent", { __isActor = false, GetWidget = function() return guestW end }),
    LA_CashRegister_A_03 = H.obj("StaticMeshComponent", { __isActor = false,
        GetMaterial = function() return guestScreen end }),
    ["Set Rest Screen"] = function(_, rest)
        calls[#calls + 1] = "rest " .. tostring(rest)
        guestScreen = material(rest and "M_Monitor_SaveScreen" or "M_CheckoutScreen")
    end,
    ["Refresh Monitor"] = function() refreshed = refreshed + 1 end })
local savedTills = H.world.objects["MembershipMachine_C"]
H.world.objects["MembershipMachine_C"] = { guestTill }
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE._resetLookups()
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, billMsg or "")
Chan.pump()
check("the guest's screen gets the same lines, with their prices and types",
      calls[1] == "clear" and calls[2] == "product RAIN WOMAN 3.50 1" and calls[3] == "fee Late fee 1.25 2"
      and guestW.shownTotal == 4.75, table.concat(calls, ", ") .. " total " .. tostring(guestW.shownTotal))
check("and no TSet ever crosses from Lua (the game's own add-a-product function takes one)",
      setCalls == 0, ("called %d time(s)"):format(setCalls))
local tag = guestLines[1] and guestLines[1].txt_Tag
check("a product's tag line is put back as the host's line drew it",
      tag ~= nil and tag.Text ~= nil and tag.Text:ToString() == "NEW" and tag.Visibility == 0
      and guestLines[1]["Tag text"] == "NEW", tag and tostring(tag.Text and tag.Text:ToString()) or "no line")
check("the member, the page and the desktop's texts follow",
      guestSwitcher.ActiveWidgetIndex == 1
      and guestW["txt_Member-name_checkoutpage"].Text:ToString() == "Ada Lovelace"
      and guestW.TextBlock_StoreName.Text:ToString() == "BLOCKBUSTED",
      ("page %s"):format(tostring(guestSwitcher.ActiveWidgetIndex)))
check("the screen is switched on and captured again", calls[4] == "rest false" and refreshed == 1,
      table.concat(calls, ", ") .. (" refreshed=%d"):format(refreshed))
local before = #calls
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, billMsg or "")
Chan.pump()
check("the same bill again changes nothing", #calls == before and refreshed == 1,
      ("%d new call(s)"):format(#calls - before))
-- Game build 26584658: the host's screen on its new customer page (switcher
-- index 3 = page 6). Replayed as page 3 it selected nothing and was switched
-- again on every update; only pages 0-2 are mirrored.
do
    local P2Pm = require("steamp2p")
    local _, f = P2Pm.decode(billMsg or "")
    f = f or {}
    f.g = "3"
    local switched = 0
    local realSwitch = guestW["Switch Widget Page"]
    guestW["Switch Widget Page"] = function(self, p) switched = switched + 1 return realSwitch(self, p) end
    H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, P2Pm.encode("bill", f))
    Chan.pump()
    H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, P2Pm.encode("bill", f))
    Chan.pump()
    check("the host's customer page (switcher index 3) is not replayed as a page on the guest",
          switched == 0 and guestSwitcher.ActiveWidgetIndex == 1,
          ("switched %d time(s), page %s"):format(switched, tostring(guestSwitcher.ActiveWidgetIndex)))
    guestW["Switch Widget Page"] = realSwitch
end

H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["MembershipMachine_C"] = savedTills
H.staticObjects[PRODUCT_LINE] = nil
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = nil
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = nil
for _, pair in ipairs({ { "MembershipMachine_C", hostTill }, { "CheckOut_C", hostCo },
                        { "Money_10bucks_C", counted }, { "Money_10bucks_C", stack } }) do
    for i, o in ipairs(H.world.objects[pair[1]] or {}) do
        if o == pair[2] then table.remove(H.world.objects[pair[1]], i) break end
    end
end
GuestInput3.reset()
UE._resetLookups()
UE.beginFrame()
end

do
print("\n-- a customer paying: the cash in the hand, the basket put away --")
-- REPORTED: on a guest, customers handed over their basket instead of money.
local NpcSync = require("npcsync")
NpcSync.reset()
sentStrings = {}
local stash = H.spawn("Money_NPC-Stash_C", { bReplicates = false, bReplicateMovement = false,
    GetLocalRole = function() return 3 end,
    SetReplicates = function(self, v) self.setWhileOff = (self.bReplicates == false) self.bReplicates = v end,
    SetReplicateMovement = function(self, v) self.bReplicateMovement = v end,
    FlushNetDormancy = function() end })
local payer = H.spawn("AI_Client_Character_C", {
    ["Current Task"] = 4, ["Sub Task"] = 1, ["Pick Up Level"] = 0, ["Has Basket"] = false,
    ["Is Holding something"] = false, ["Current Emotion"] = 0, ["Money Stash"] = stash,
    K2_GetActorLocation = function() return { X = 1700, Y = -1500, Z = 90 } end })
local payerMesh = H.obj("SkeletalMeshComponent", { __isActor = false, VisibilityBasedAnimTickOption = 1 })
payer.Mesh = payerMesh
local walkerMesh = H.obj("SkeletalMeshComponent", { __isActor = false, VisibilityBasedAnimTickOption = 1 })
H.spawn("AI_Client_Character_C", { ["Current Task"] = 2, Mesh = walkerMesh,
    K2_GetActorLocation = function() return { X = 900, Y = -1500, Z = 90 } end })
H.theWorld.NetDriver.ServerConnection = nil
UE._resetLookups()
UE.beginFrame()
NpcSync.tickHost(5000.0)
check("the host makes the cash a customer holds out replicate - SetReplicates first",
      stash.bReplicates == true and stash.setWhileOff == true,
      ("bReplicates=%s set while off=%s"):format(tostring(stash.bReplicates), tostring(stash.setWhileOff)))
check("off the host's screen, the paying customer's bones are refreshed too (the cash where the guest sees it)",
      payerMesh.VisibilityBasedAnimTickOption == 0 and walkerMesh.VisibilityBasedAnimTickOption == 1,
      ("payer %s, a customer holding no money %s"):format(tostring(payerMesh.VisibilityBasedAnimTickOption),
                                                           tostring(walkerMesh.VisibilityBasedAnimTickOption)))
local npcWire = nil
for _, w in ipairs(sentStrings) do
    if w:find("|npcs|", 1, true) then npcWire = w end
end

-- The guest's copy of that customer still shows the basket it came in with.
H.world.objects["AI_Client_Character_C"], H.world.objects["Money_NPC-Stash_C"] = nil, nil
local toggled = {}
local guestPayer = H.spawn("AI_Client_Character_C", { ["Has Basket"] = true,
    K2_GetActorLocation = function() return { X = 1710, Y = -1505, Z = 90 } end,
    ["Toggle Visiblity Basket"] = function(self, v) toggled[#toggled + 1] = v self["Has Basket"] = v end })
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, npcWire or "")
Chan.pump()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, npcWire or "")
Chan.pump()
check("the guest's customer puts its basket away as the host's did (the game's own toggle, once)",
      #toggled == 1 and toggled[1] == false and guestPayer["Has Basket"] == false,
      ("%d toggle(s), first %s"):format(#toggled, tostring(toggled[1])))
H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["AI_Client_Character_C"] = nil
NpcSync.reset()
UE._resetLookups()
UE.beginFrame()
end

do
print("\n-- build mode: a guest's placement preview --")
-- A guest carrying packed furniture saw no preview: the pick-up ran on the
-- host, whose copy of the guest's ghost got the mesh (and is hidden there).
local GuestInput4 = require("guestinput")
local Native = require("native")
GuestInput4.reset()
local GHOST_FN = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:ReceiveTick"
local CLASS = "/Game/VideoStore/asset/prop/shelve/Shelve_Wood.Shelve_Wood_C"
local MESH = "/Game/VideoStore/asset/meshes/SM_Shelf_Wood.SM_Shelf_Wood"
local cdo = H.obj("Shelve_Wood_C", {})
local function furniture(fields)
    local o = H.spawn("Shelve_Wood_C", fields or {})
    o.GetClass = function() return { IsValid = function() return true end,
        GetFullName = function() return "BlueprintGeneratedClass " .. CLASS end,
        GetCDO = function() return cdo end } end
    return o
end
local mesh = H.obj("StaticMesh", { __isActor = false })
mesh.GetFullName = function() return "StaticMesh " .. MESH end
H.staticObjects[MESH] = mesh

-- The host: the guest's pawn carries a box with a shelf in it.
local turned = {}
local hostGhost = H.obj("GhostMesh_C", { Mesh = mesh, ["Can be place on Floor"] = true,
    ["Can be place on Wall"] = false, ["Can be place on Ceilling"] = false,
    ["Ghost Rotation"] = { Pitch = 0, Yaw = 90, Roll = 0 }, bHidden = true,
    NavCollisionZone = H.obj("ChildActorComponent", { __isActor = false, bVisible = true,
        RelativeLocation = { X = 0, Y = 5, Z = 1 }, RelativeRotation = { Pitch = 0, Yaw = 0, Roll = 0 },
        RelativeScale3D = { X = 1.5, Y = 1, Z = 1 } }),
    ["Set Rotation of Ghost"] = function(self, r)
        turned[#turned + 1] = r
        self["Ghost Rotation"] = { Pitch = UE.field(r, "Pitch"), Yaw = r.Yaw, Roll = 0 }
    end })
local packed = furniture()
local carrier = H.spawn("Player_Character_C", { Ghost = hostGhost, ["Current Tool in hand"] = 1,
    ["Object Hold"] = H.obj("MovingBox_C", { ["Objects in Inventory"] = { packed } }),
    SetActorTickEnabled = function() end, GetAddress = function() return 0x9500 end })
rpcGuestPC.Pawn = carrier
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()
local sentBefore = #sentStrings
GuestInput4.tickHost()
local ghostMsg = nil
for i = sentBefore + 1, #sentStrings do
    if sentStrings[i]:find("RT1|ghost", 1, true) then ghostMsg = sentStrings[i] end
end
check("the host tells the guest what its pick-up gave the guest's ghost there",
      ghostMsg ~= nil and ghostMsg:find("h=1", 1, true) ~= nil and ghostMsg:find(MESH, 1, true) ~= nil
      and ghostMsg:find(CLASS, 1, true) ~= nil and ghostMsg:find("p=100", 1, true) ~= nil
      and ghostMsg:find("0.00,90.00,0.00", 1, true) ~= nil, tostring(ghostMsg))

-- The guest's own pawn, its own ghost, a shelf of that class in its store.
local ghostCalls = {}
local function rec(s) ghostCalls[#ghostCalls + 1] = s end
local zoneCalls = {}
local guestGhost = H.obj("GhostMesh_C", { ["Ghost Rotation"] = { Pitch = 0, Yaw = 0, Roll = 0 },
    NavCollisionZone = H.obj("ChildActorComponent", { __isActor = false,
        K2_SetRelativeLocationAndRotation = function(_, l) zoneCalls[#zoneCalls + 1] = ("at %.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) end,
        SetRelativeScale3D = function(_, s) zoneCalls[#zoneCalls + 1] = ("scale %.1f"):format(s.X) end,
        SetVisibility = function(_, v) zoneCalls[#zoneCalls + 1] = "visible " .. tostring(v) end,
        ChildActor = nil }),
    ["Set Ghost Mesh"] = function(_, m) rec("mesh " .. (m == mesh and "the shelf's" or tostring(m))) end,
    ["Set placement"] = function(_, f, w, c) rec(("placement %s %s %s"):format(tostring(f), tostring(w), tostring(c))) end,
    ["Set Rotation of Ghost"] = function(self, r)
        rec(("rotation %.0f"):format(r.Yaw))
        self["Ghost Rotation"] = { Pitch = 0, Yaw = r.Yaw, Roll = 0 }
    end,
    ["Set Visibility of Ghost"] = function(_, v) rec("visible " .. tostring(v)) end })
local ticks = {}
local lookAtSays = true                       -- what the game's look-at trace answers
local reaches = {}
local myPawn = H.obj("Player_Character_C", { Ghost = guestGhost,
    ["Object Hold"] = H.obj("MovingBox_C", { ["Objects in Inventory"] = {} }),
    ["Current Tool in hand"] = 0, ["Hand Tool Trace - Distance"] = 180,
    GetAddress = function() return 0x7700 end,
    ["Trace from Camera for LookAt Ghost"] = function(_, box, reach, debugType, out)
        reaches[#reaches + 1] = reach
        out["Show Ghost"] = lookAtSays
    end,
    ["Ghost Tick"] = function(_, arg) ticks[#ticks + 1] = arg end })
local savedHostPawn = hostPC.Pawn
hostPC.Pawn = myPawn
local placed = furniture()                     -- the same kind of shelf, standing in the store
H.staticObjects[GHOST_FN] = H.obj("Function", { __isActor = false })
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE._resetLookups()
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, ghostMsg or "")
Chan.pump()
GuestInput4.tickGuest()
check("the guest's own ghost gets the mesh, where it may stand and the host's rotation",
      ghostCalls[1] == "mesh the shelf's" and ghostCalls[2] == "placement true false false"
      and ghostCalls[3] == "rotation 90", table.concat(ghostCalls, ", "))
check("and the footprint the host's wears", zoneCalls[1] == "at 0,5,1" and zoneCalls[2] == "scale 1.5"
      and zoneCalls[3] == "visible true", table.concat(zoneCalls, ", "))
local frameHook = H.hooks[GHOST_FN]
check("the pawn's tick is hooked for the preview", frameHook ~= nil, "no hook on ReceiveTick")
if frameHook then
    frameHook(myPawn, 0.016)
    frameHook(carrier, 0.016)                 -- another player's pawn ticking here
end
check("each frame the pawn's own Ghost Tick runs, handed the furniture's class default",
      #ticks == 1 and ticks[1] == cdo, ("%d Ghost Tick(s)"):format(#ticks))
check("after the game's own look-at question, at the hand tool's reach",
      reaches[1] == 180, tostring(reaches[1]))
-- Looking at something usable instead (a shelf's slot, the counter): the
-- host would throw the box there, so the guest sees no preview either.
lookAtSays = false
local callsBefore = #ghostCalls
if frameHook then frameHook(myPawn, 0.016) end
check("where the game would show no preview the guest's is hidden and not ticked",
      #ticks == 1 and ghostCalls[#ghostCalls] == "visible false" and #ghostCalls == callsBefore + 1,
      ("%d Ghost Tick(s), last %s"):format(#ticks, tostring(ghostCalls[#ghostCalls])))
lookAtSays = true

-- The mouse wheel turned the guest's preview (the box's Rotate ran here).
guestGhost["Ghost Rotation"] = { Pitch = 0, Yaw = 180, Roll = 0 }
local upBefore = #upSends
UE.beginFrame()
GuestInput4.tickGuest()
local sentTurn = upSends[#upSends]
check("a turn of the furniture goes to the host as action 10",
      #upSends > upBefore and sentTurn and math.floor(UE.field(sentTurn.rot, "Roll") + 0.5) == 110
      and math.abs(UE.field(sentTurn.rot, "Yaw") - 180) < 0.01,
      sentTurn and ("roll %s yaw %s"):format(tostring(UE.field(sentTurn.rot, "Roll")),
                                             tostring(UE.field(sentTurn.rot, "Yaw"))) or "nothing sent")
-- ...where it turns the host's copy of the ghost, which Throw places by.
H.theWorld.NetDriver.ServerConnection = nil
for _, p in ipairs({ "GetPlayerController", "GetPlayerCharacter", "GetPlayerPawn", "GetPlayerCameraManager" }) do
    H.staticObjects["/Script/Engine.GameplayStatics:" .. p] = H.obj("Function", { __isActor = false,
        GetAddress = function() return 0xA000 end })
end
Native._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() return 0 end,
    rt_redirect_end = function() return 0 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
UE.beginFrame()
upHook(rpcGuestPC, { X = 0, Y = 0, Z = 0 }, UE.rotArg({ Pitch = 0, Yaw = 180, Roll = 110 }))
Chan.pump()
check("the host turns the guest's ghost there", turned[1] ~= nil and math.abs(turned[1].Yaw - 180) < 0.01,
      turned[1] and tostring(turned[1].Yaw) or "not turned")

-- Put down: the host says so, the preview goes and the frames stop.
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, "RT1|ghost|h=0")
Chan.pump()
GuestInput4.tickGuest()
local n = #ticks
if frameHook then frameHook(myPawn, 0.016) end
check("when the host says the box is gone the preview is hidden and the frames stop",
      ghostCalls[#ghostCalls] == "visible false" and #ticks == n, table.concat(ghostCalls, ", "))

H.theWorld.NetDriver.ServerConnection = nil
hostPC.Pawn = savedHostPawn
rpcGuestPC.Pawn = nil
H.staticObjects[GHOST_FN], H.staticObjects[MESH] = nil, nil
for _, o in ipairs({ packed, placed }) do
    for i, x in ipairs(H.world.objects["Shelve_Wood_C"] or {}) do
        if x == o then table.remove(H.world.objects["Shelve_Wood_C"], i) break end
    end
end
for i, o in ipairs(H.world.objects["Player_Character_C"] or {}) do
    if o == carrier then table.remove(H.world.objects["Player_Character_C"], i) break end
end
Native._fake(nil)
GuestInput4.reset()
UE._resetLookups()
UE.beginFrame()
end

do
print("\n-- the end of the day on a guest's screen --")
local DayEnd = require("dayend")
DayEnd.reset()
local SUMMARY = "/Game/VideoStore/core/widget/dayUI/UI_EndOfTheDay.UI_EndOfTheDay_C"
local BANNER = "/Game/VideoStore/core/widget/dayUI/UI_NewDay.UI_NewDay_C"
local function textBlock(s)
    return H.obj("TextBlock", { __isActor = false, Text = FText(s),
        SetText = function(self, t) self.Text = t end })
end
local function panel(s)
    return H.obj("UI_Statistic_MovieRent_C", { __isActor = false, ["Text of Result"] = FText(s), shown = nil,
        ["Set Text"] = function(self) self.shown = self["Text of Result"]:ToString() end })
end

-- The host closes the store: the summary is up, and the level brought a
-- gameplay system (3) and a movie genre (5).
local UNLOCK = "/Game/VideoStore/core/widget/dayUI/UI_Statistic_Levelup_Unlock.UI_Statistic_Levelup_Unlock_C"
local POPUP = "/Game/VideoStore/core/widget/dayUI/UI_GenreUnlock.UI_GenreUnlock_C"
local hostUnlocks = {
    H.obj("UI_Statistic_Levelup_Unlock_C", { __isActor = false, ["Gameplay System"] = 3, ["Movie Genre"] = 0, ["Game Genre"] = 0 }),
    H.obj("UI_Statistic_Levelup_Unlock_C", { __isActor = false, ["Gameplay System"] = 0, ["Movie Genre"] = 5, ["Game Genre"] = 0 }),
}
local hostSummary = H.obj("UI_EndOfTheDay_C", { __isActor = false,
    IsInViewport = function() return true end,
    HorizontalBox_LevelUpUnlock = H.obj("HorizontalBox", { __isActor = false,
        GetChildrenCount = function() return #hostUnlocks end,
        GetChildAt = function(_, i) return hostUnlocks[i + 1] end }),
    UI_Statistic_MovieRent = panel("14"), UI_Statistic_EarningTotal = panel("$412.50"),
    UI_Statistic_GameRent = panel("3"), UI_Statistic_GameSold_Income = panel("$4.99"),
    txt_Date = textBlock("Friday 12, Summer"), txt_LevelName = textBlock("Video Club"),
    txt_LevelUp = H.obj("TextBlock", { __isActor = false, Visibility = 1 }),
    ProgressBar_Level = H.obj("ProgressBar", { __isActor = false, Percent = 0.4 }),
    WidgetSwitcher = H.obj("WidgetSwitcher", { __isActor = false, ActiveWidgetIndex = 0 }) })
local gm = H.spawn("Core_Gamemode_C", { ["End of Day Interface"] = hostSummary })
local savedGms = H.world.objects["Core_Gamemode_C"]
H.world.objects["Core_Gamemode_C"] = { gm }
H.theWorld.NetDriver.ServerConnection = nil
UE._resetLookups()
UE.beginFrame()
local sentBefore = #sentStrings
DayEnd.tickHost(7000)
local dayMsg = sentStrings[#sentStrings]
check("the host sends its end-of-day summary to the guests",
      #sentStrings > sentBefore and dayMsg:find("RT1|day", 1, true) ~= nil and dayMsg:find("s=1", 1, true) ~= nil
      and dayMsg:find("t1=14", 1, true) ~= nil and dayMsg:find("Friday 12, Summer", 1, true) ~= nil
      and dayMsg:find("b=0.4000", 1, true) ~= nil, tostring(dayMsg))
check("with what the level unlocked, as the summary's unlock widgets describe it",
      dayMsg:find("u=3.0.0,0.5.0", 1, true) ~= nil, tostring(dayMsg))
-- Given to the guest as a host from before 1.9.7 sends it: without "e" (which
-- buttons can be clicked), the word that it takes a guest's click.
dayMsg = dayMsg:gsub("|e=%d%d", "")

-- The guest builds the same widget and fills it in.
local made = {}
local function summaryWidget()
    local inVp = false
    local w = H.obj("UI_EndOfTheDay_C", { __isActor = false,
        UI_Statistic_MovieRent = panel(""), UI_Statistic_EarningTotal = panel(""),
        UI_Statistic_GameRent = panel("999"), UI_Statistic_GameSold_Income = panel("$9.99"),
        txt_Date = textBlock(""), txt_LevelName = textBlock(""),
        txt_LevelUp = H.obj("TextBlock", { __isActor = false, Visibility = 0,
            SetVisibility = function(self, v) self.Visibility = v end }),
        ProgressBar_Level = H.obj("ProgressBar", { __isActor = false,
            SetPercent = function(self, p) self.Percent = p end }),
        WidgetSwitcher = H.obj("WidgetSwitcher", { __isActor = false, ActiveWidgetIndex = 0,
            SetActiveWidgetIndex = function(self, i) self.ActiveWidgetIndex = i end }),
        HorizontalBox_LevelUpUnlock = H.obj("HorizontalBox", { __isActor = false, items = {}, clears = 0,
            ClearChildren = function(self) self.items = {} self.clears = self.clears + 1 end,
            AddChildToHorizontalBox = function(self, c) self.items[#self.items + 1] = c end }),
        AddToViewport = function() inVp = true end,
        IsInViewport = function() return inVp end,
        ["Close Animation and auto-destroy"] = function(self) self.closed = true inVp = false end })
    -- Game build 26584658: UX_Button_Base became UX_Button_ContinueToStats.
    for _, b in ipairs({ "UX_Button_NewDay", "UX_Button_ContinueToStats", "Button_115" }) do
        w[b] = H.obj("UX_Button_Base_C", { __isActor = false, SetIsEnabled = function(self, e) self.enabled = e end })
    end
    return w
end
local function bannerWidget()
    return H.obj("UI_NewDay_C", { __isActor = false, txt_day = textBlock(""), txt_season = textBlock(""),
        AddToViewport = function() end, Animation = function(self) self.animated = true end })
end
H.staticObjects[SUMMARY] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false, which = "summary" })
H.staticObjects[BANNER] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false, which = "banner" })
H.staticObjects[UNLOCK] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false, which = "unlock" })
H.staticObjects[POPUP] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false, which = "popup" })
local unlocksMade, popups = 0, {}
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
    Create = function(_, _, cls)
        if cls.which == "unlock" then
            unlocksMade = unlocksMade + 1
            return H.obj("UI_Statistic_Levelup_Unlock_C", { __isActor = false })
        elseif cls.which == "popup" then
            local p = H.obj("UI_GenreUnlock_C", { __isActor = false,
                AddToViewport = function(self, z) self.z = z end })
            popups[#popups + 1] = p
            return p
        end
        local w = cls.which == "summary" and summaryWidget() or bannerWidget()
        made[#made + 1] = w
        return w
    end })
-- FText properties are written through KismetSystemLibrary SetTextPropertyByName
-- (UE.setText): a plain FText write overruns by 8 bytes on this build.
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.obj("KismetSystemLibrary", { __isActor = false,
    SetTextPropertyByName = function(_, obj, name, text) obj[name:ToString()] = text end,
    SetBytePropertyByName = function(_, obj, name, v) obj[name:ToString()] = v end })
UE._resetLookups()
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, dayMsg)
Chan.pump()
local mine = made[1]
check("a guest gets the host's summary on screen, filled in through the panels' own Set Text",
      mine ~= nil and mine.UI_Statistic_MovieRent.shown == "14" and mine.UI_Statistic_EarningTotal.shown == "$412.50"
      and mine.txt_Date.Text:ToString() == "Friday 12, Summer" and mine.ProgressBar_Level.Percent == 0.4,
      mine and tostring(mine.UI_Statistic_MovieRent.shown) or "no widget")
check("and the video-game rows too, not the designer's 999 / $9.99 (seen in the game)",
      mine ~= nil and mine.UI_Statistic_GameRent.shown == "3" and mine.UI_Statistic_GameSold_Income.shown == "$4.99",
      mine and tostring(mine.UI_Statistic_GameRent.shown) or "no widget")
check("what the host's summary hides is hidden here too (\"LEVEL UP!\" when nobody levelled up)",
      mine ~= nil and mine.txt_LevelUp.Visibility == 1, mine and tostring(mine.txt_LevelUp.Visibility) or "no widget")
check("with its buttons greyed out while the host does not say it takes a guest's click (an older host)",
      mine ~= nil and mine.UX_Button_NewDay.enabled == false and mine.UX_Button_ContinueToStats.enabled == false,
      mine and tostring(mine.UX_Button_NewDay.enabled) or "no widget")
local box = mine and mine.HorizontalBox_LevelUpUnlock
local u1, u2 = box and box.items[1], box and box.items[2]
check("the guest's XP page lists the host's unlocks, each made as the summary makes it",
      box ~= nil and #box.items == 2 and u1["Gameplay System"] == 3 and u1["Movie Genre"] == 0
      and u2["Gameplay System"] == 0 and u2["Movie Genre"] == 5 and u2["Game Genre"] == 0,
      box and ("%d unlock(s)"):format(#box.items) or "no widget")
check("and a movie genre's popup goes up over the summary, with that genre",
      #popups == 1 and popups[1]["Genre Unlock"] == 5 and popups[1].z == 12,
      ("%d popup(s)"):format(#popups))
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, dayMsg)
Chan.pump()
check("the next update fills the same widget in, it does not open another", #made == 1,
      ("%d widget(s)"):format(#made))
check("nor make the unlocks or the popup again", unlocksMade == 2 and #popups == 1 and box.clears == 1,
      ("%d unlock(s), %d popup(s), %d clear(s)"):format(unlocksMade, #popups, box and box.clears or -1))

-- REPORTED (1.9.6, the player on a guest): "friend says he can't close the
-- door to start the next day either". The summary's buttons are a guest's
-- too: as usable as the host's are, and a click runs on the host as that guest.
H.dayClicks = { inits = 0, days = 0, input = {}, sends = {}, as = {} }
do
local E = H.dayClicks
local function button(on)
    return H.obj("UX_Button_Base_C", { __isActor = false, on = on,
        GetIsEnabled = function(self) return self.on end, SetIsEnabled = function(self, v) self.on = v end })
end
hostSummary.UX_Button_ContinueToStats = button(true)
hostSummary.UX_Button_NewDay = button(false)
hostSummary.WidgetSwitcher.SetActiveWidgetIndex = function(self, i) self.ActiveWidgetIndex = i end
hostSummary["Init Animation XP Fct"] = function() E.inits = E.inits + 1 end
hostSummary["Go to Next day event"] = function() E.days = E.days + 1 end
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()
sentBefore = #sentStrings
DayEnd.tickHost(7001)
local withButtons = sentStrings[#sentStrings]
check("the host says which of its summary's buttons can be clicked (Continue yes, New Day not yet)",
      #sentStrings > sentBefore and withButtons:find("e=10", 1, true) ~= nil, tostring(withButtons))
local wbl = H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"]
wbl.SetInputMode_GameAndUIEx = function(_, _, w) E.input[#E.input + 1] = w and "ui" or "ui-nil" end
wbl.SetInputMode_GameOnly = function() E.input[#E.input + 1] = "game" end
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
local guestPc = UE.GetPlayerController()
local cursorWas = guestPc and guestPc.bShowMouseCursor
E.guestPc, E.cursorWas = guestPc, cursorWas
if guestPc then guestPc.bShowMouseCursor = false end
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, withButtons)
Chan.pump()
check("a guest's Continue is usable as the host's is, New Day greyed as the host's is, with the mouse to click",
      mine.UX_Button_ContinueToStats.enabled == true and mine.UX_Button_NewDay.enabled == false
      and guestPc ~= nil and guestPc.bShowMouseCursor == true and E.input[1] == "ui",
      ("continue %s, new day %s, cursor %s, input %s"):format(tostring(mine.UX_Button_ContinueToStats.enabled),
      tostring(mine.UX_Button_NewDay.enabled), tostring(guestPc and guestPc.bShowMouseCursor), tostring(E.input[1])))
local realSendAction = Chan.sendAction
Chan.sendAction = function(code, loc, rot) E.sends[#E.sends + 1] = { code = code, x = loc.X, y = loc.Y } return 1 end
DayEnd.tickGuest(8000)
local evContinue = "/Game/VideoStore/core/widget/dayUI/UI_EndOfTheDay.UI_EndOfTheDay_C:Init Animation XP Fct"
local evNewDay = "/Game/VideoStore/core/widget/dayUI/UI_EndOfTheDay.UI_EndOfTheDay_C:Go to Next day event"
E.evContinue, E.evNewDay = evContinue, evNewDay
H.staticObjects[evContinue] = H.obj("Function", { __isActor = false, GetAddress = function() return 0xDA01 end })
H.staticObjects[evNewDay] = H.obj("Function", { __isActor = false, GetAddress = function() return 0xDA02 end })
DayEnd.tickGuest(8006)
check("the guest hooks the two events the summary's buttons run (Blueprint events of the widget)",
      H.hooks[evContinue] ~= nil and H.hooks[evNewDay] ~= nil)
H.hooks[evContinue]({ get = function() return mine end })
H.hooks[evContinue]({ get = function() return mine end })
check("a guest's Continue goes to the host once, as action 27 from page 0",
      #E.sends == 1 and E.sends[1].code == 27 and E.sends[1].x == 1 and E.sends[1].y == 0,
      ("%d send(s), code %s x %s y %s"):format(#E.sends, tostring(E.sends[1] and E.sends[1].code),
      tostring(E.sends[1] and E.sends[1].x), tostring(E.sends[1] and E.sends[1].y)))
local otherWidget = summaryWidget()
H.hooks[evNewDay]({ get = function() return otherWidget end })
check("and a summary not the host's copy sends nothing", #E.sends == 1, ("%d send(s)"):format(#E.sends))
Chan.sendAction = realSendAction

-- HOST: the click, as the game's own Accept rule has it (bp/UI_EndOfTheDay
-- @1535-@1887): only the button of the page the host's summary is on, only
-- while it is enabled there.
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()
local function asGuest(pc, fn) E.as[#E.as + 1] = pc local ok, err = pcall(fn) return ok, 0, err end
local ranContinue = DayEnd.onGuest(rpcGuestPC, { X = 1, Y = 0, Z = 0 }, asGuest)
check("the host runs a guest's Continue on its own summary, as that guest: the XP page and its count",
      ranContinue == true and hostSummary.WidgetSwitcher.ActiveWidgetIndex == 1 and E.inits == 1
      and E.as[1] == rpcGuestPC, ("ran %s, page %s, %d XP count(s)"):format(tostring(ranContinue),
      tostring(hostSummary.WidgetSwitcher.ActiveWidgetIndex), E.inits))
local again = DayEnd.onGuest(rpcGuestPC, { X = 1, Y = 0, Z = 0 }, asGuest)
check("a second Continue (two players, or a late one) does not move it on twice",
      again == false and hostSummary.WidgetSwitcher.ActiveWidgetIndex == 1 and E.inits == 1,
      ("ran %s, page %s"):format(tostring(again), tostring(hostSummary.WidgetSwitcher.ActiveWidgetIndex)))
local early = DayEnd.onGuest(rpcGuestPC, { X = 2, Y = 1, Z = 0 }, asGuest)
check("New Day before the XP has counted up (its button not yet enabled on the host) does nothing",
      early == false and E.days == 0, tostring(early))
hostSummary.UX_Button_NewDay.on = true       -- Unlock Button Continue (@6793)
local stale = DayEnd.onGuest(rpcGuestPC, { X = 2, Y = 0, Z = 0 }, asGuest)
check("a New Day clicked from another page than the host's is not taken for this one", stale == false and E.days == 0,
      tostring(stale))
local newDay = DayEnd.onGuest(rpcGuestPC, { X = 2, Y = 1, Z = 0 }, asGuest)
check("a guest starts the next day on the host: the button greyed, the game's Go to Next day event - as the host's (its morning popups stay the host's)",
      newDay == true and E.days == 1 and hostSummary.UX_Button_NewDay.on == false and #E.as == 1,
      ("ran %s, %d new day(s)"):format(tostring(newDay), E.days))
check("and only once", DayEnd.onGuest(rpcGuestPC, { X = 2, Y = 1, Z = 0 }, asGuest) == false and E.days == 1)
hostSummary.IsInViewport = function() return false end
check("with no summary up on the host a summary click is ignored",
      DayEnd.onGuest(rpcGuestPC, { X = 1, Y = 0, Z = 0 }, asGuest) == false and E.inits == 1)
hostSummary.IsInViewport = function() return true end
hostSummary.WidgetSwitcher.ActiveWidgetIndex = 0
hostSummary.UX_Button_ContinueToStats, hostSummary.UX_Button_NewDay = nil, nil
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
end

-- The host starts the next day.
H.theWorld.NetDriver.ServerConnection = nil
gm["End of Day Interface"] = nil
UE.beginFrame()
sentBefore = #sentStrings
DayEnd.tickHost(7002)
local closed = sentStrings[#sentStrings]
local hostBanner = H.spawn("UI_NewDay_C", { __isActor = false,
    txt_day = textBlock("Saturday 13"), txt_season = textBlock("Summer") })
UE.beginFrame()
DayEnd.tickHost(7004)
local banner = sentStrings[#sentStrings]
check("when the host's summary closes the guests are told at once, then given the new day",
      closed:find("s=0", 1, true) ~= nil and banner:find("nd=Saturday 13", 1, true) ~= nil,
      tostring(closed) .. " / " .. tostring(banner))
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, closed)
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, banner)
Chan.pump()
local b = made[2]
check("the guest's summary closes the game's way and the new-day banner plays",
      mine ~= nil and mine.closed == true and b ~= nil and b.animated == true
      and b.txt_day.Text:ToString() == "Saturday 13", b and tostring(b.animated) or "no banner")
check("and the guest's mouse is given back to the game",
      H.dayClicks.guestPc ~= nil and H.dayClicks.guestPc.bShowMouseCursor == false and H.dayClicks.input[#H.dayClicks.input] == "game",
      ("cursor %s, input %s"):format(tostring(H.dayClicks.guestPc and H.dayClicks.guestPc.bShowMouseCursor), tostring(H.dayClicks.input[#H.dayClicks.input])))
if H.dayClicks.guestPc then H.dayClicks.guestPc.bShowMouseCursor = H.dayClicks.cursorWas end
H.staticObjects[H.dayClicks.evContinue], H.staticObjects[H.dayClicks.evNewDay] = nil, nil
H.dayClicks = nil

-- REPORTED (16 Oct 2026): from day 2 on the guest woke up in the store. The
-- morning puts only the host at the start zone; once the host is there, the
-- guests go beside them, facing the same way.
H.theWorld.NetDriver.ServerConnection = nil
local hostPawnNow = UE.GetPawn()
local hostAt = hostPawnNow and UE.vec(hostPawnNow:K2_GetActorLocation()) or { X = 0, Y = 0, Z = 0 }
local zone = H.obj("Actor", { K2_GetActorLocation = function() return { X = hostAt.X + 50, Y = hostAt.Y, Z = hostAt.Z } end })
gm["Actor Gatherer"] = H.obj("ActorGatherer_C", { ["PlayerStart Game Zone"] = zone })
local movedTo, facedTo = nil, nil
local sleepyPawn = H.obj("Player_Character_C", {
    K2_GetActorLocation = function() return { X = 1846, Y = -1426, Z = 92 } end,
    K2_TeleportTo = function(_, loc) movedTo = loc return true end,
    GetActorEnableCollision = function() return true end,
    GetGameTimeSinceCreation = function() return 900 end,
    CharacterMovement = H.obj("CharacterMovementComponent", { __isActor = false, MovementMode = 1 }) })
local sleepyPc = H.spawn("PlayerController", { Pawn = sleepyPawn,
    IsLocalController = function() return false end,
    SetViewTargetWithBlend = function() end,
    ClientSetRotation = function(_, r) facedTo = r end })
UE._resetLookups()
UE.beginFrame()
DayEnd.tickHost(7010)
check("the new morning: a guest in the store is put beside the host at the start, facing their way",
      movedTo ~= nil and math.abs(movedTo.X - hostAt.X) < 200 and math.abs(movedTo.Y - hostAt.Y) < 200
      and facedTo ~= nil, movedTo and ("moved to %.0f,%.0f, faced %s"):format(movedTo.X, movedTo.Y,
      tostring(facedTo)) or "not moved")
movedTo = nil
UE.beginFrame()
DayEnd.tickHost(7012)
check("and only once that morning", movedTo == nil, "moved again")
for i, o in ipairs(H.world.objects["PlayerController"] or {}) do
    if o == sleepyPc then table.remove(H.world.objects["PlayerController"], i) break end
end
gm["Actor Gatherer"] = nil

H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["Core_Gamemode_C"] = savedGms
for i, o in ipairs(H.world.objects["UI_NewDay_C"] or {}) do
    if o == hostBanner then table.remove(H.world.objects["UI_NewDay_C"], i) break end
end
H.staticObjects[SUMMARY], H.staticObjects[BANNER] = nil, nil
H.staticObjects[UNLOCK], H.staticObjects[POPUP] = nil, nil
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = nil
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = nil
UE._resetLookups()
DayEnd.reset()
UE._resetLookups()
UE.beginFrame()
end

do
print("\n-- what an NPC says, on a guest's screen --")
-- The line over an NPC's head is filled by its own events, which only the
-- host's AI and store logic call.
local NpcSync = require("npcsync")
NpcSync.reset()
local P = "/Game/VideoStore/core/ai/pawn/AI_Base_Character.AI_Base_Character_C:"
local SPEAK, PERM = P .. "AI Talk about a problem", P .. "AI Toggle a permanent problem"
H.staticObjects[SPEAK] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x5100 end })
H.staticObjects[PERM] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x5200 end })
local savedClients = H.world.objects["AI_Client_Character_C"]
H.world.objects["AI_Client_Character_C"] = {}
local talker = H.spawn("AI_Client_Character_C", { ["Current Task"] = 2, ["Sub Task"] = 3, ["Pick Up Level"] = 0,
    ["Has Basket"] = true, ["Is Holding something"] = false, ["Current Emotion"] = 0,
    K2_GetActorLocation = function() return { X = 1500, Y = -1400, Z = 90 } end })
H.theWorld.NetDriver.ServerConnection = nil
UE._resetLookups()
UE.beginFrame()
local before = #sentStrings
NpcSync.tickHost(9500)
check("the host hooks the two events an NPC speaks through", H.hooks[SPEAK] ~= nil and H.hooks[PERM] ~= nil,
      "not hooked")
local stateWire = nil
for i = before + 1, #sentStrings do
    if sentStrings[i]:find("|npcs|", 1, true) then stateWire = sentStrings[i] end
end
-- A customer cannot find a film; another waits at the till.
if H.hooks[SPEAK] then H.hooks[SPEAK](talker, "Where is Rain Woman?", 2.5, nil) end
if H.hooks[PERM] then H.hooks[PERM](talker, FText("Waiting to pay"), true) end
before = #sentStrings
NpcSync.tickHost(9500.1)
local lines = {}
for i = before + 1, #sentStrings do
    if sentStrings[i]:find("|npct|", 1, true) then lines[#lines + 1] = sentStrings[i] end
end
check("what it said goes out from the host's tick, with who said it",
      #lines == 2 and lines[1]:find("Where is Rain Woman?", 1, true) ~= nil and lines[1]:find("t=2.50", 1, true) ~= nil
      and lines[2]:find("Waiting to pay", 1, true) ~= nil and lines[2]:find("v=1", 1, true) ~= nil,
      table.concat(lines, " / "))

-- The guest's copy of that customer, paired by place.
H.world.objects["AI_Client_Character_C"] = {}
local shown = {}
local speech = H.obj("Widget3D_AiSpeakInWorld_C", { __isActor = false,
    ["Set Text and Show Message"] = function(_, s, t) shown[#shown + 1] = ("say %s %.1f"):format(s, t) end,
    ["Set Text And Show Message Permanent"] = function(_, s) shown[#shown + 1] = "keep " .. s end,
    ["Start Animation Hidden Message"] = function() shown[#shown + 1] = "hide" end })
H.spawn("AI_Client_Character_C", {
    K2_GetActorLocation = function() return { X = 1510, Y = -1405, Z = 90 } end,
    Widget3D_AiSpeakInWorld = H.obj("WidgetComponent", { __isActor = false, GetWidget = function() return speech end }) })
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
for _, w in ipairs({ stateWire or "", lines[1] or "", lines[2] or "" }) do
    H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, w)
end
Chan.pump()
check("the guest's copy says it, through the same speech widget",
      shown[1] == "say Where is Rain Woman? 2.5" and shown[2] == "keep Waiting to pay", table.concat(shown, ", "))
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, lines[2] or "")
Chan.pump()
check("a permanent line said again (for late joiners) is not shown again", #shown == 2, table.concat(shown, ", "))

-- The host's customer is served: the permanent line goes.
H.theWorld.NetDriver.ServerConnection = nil
UE.beginFrame()
if H.hooks[PERM] then H.hooks[PERM](talker, FText(""), false) end
before = #sentStrings
NpcSync.tickHost(9501)
local hide = nil
for i = before + 1, #sentStrings do
    if sentStrings[i]:find("|npct|", 1, true) then hide = sentStrings[i] end
end
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, hide or "")
Chan.pump()
check("and when the host's NPC drops it, the guest's does too", shown[3] == "hide", table.concat(shown, ", "))

-- A customer handed a tape puts it in their basket on the host; the basket is
-- each game's own (it does not replicate), so on a guest the tape came loose
-- and hung in the air. The guest puts it in its own copy of that basket.
H.world.objects["AI_Client_Character_C"] = {}
local attached = {}
local container = H.obj("Shelve_Container_C", { __isActor = false })
local basketActor = H.obj("Basket_C", { Shelve_Container = container })
local customer
local handComp = H.obj("SceneComponent", { __isActor = false, AttachSocketName = FName("hand_rSocket") })
local tapeRoot = H.obj("SceneComponent", { __isActor = false, AttachSocketName = FName("hand_rSocket") })
local tape = H.obj("videotape_C", { RootComponent = tapeRoot, ["can be Interact with"] = true, bHidden = false })
tape.K2_AttachToComponent = function(self, comp, socket, a, b, c, weld)
    attached[#attached + 1] = { comp = comp, rule = a, scale = c }
    tapeRoot.AttachParent = comp
    tapeRoot.AttachSocketName = FName("None")
    return true
end
handComp.GetOwner = function() return tape end
local bodyPart = H.obj("SceneComponent", { __isActor = false, AttachSocketName = FName("hand_rSocket") })
customer = H.spawn("AI_Client_Character_C", { Role = 1,
    basket = H.obj("ChildActorComponent", { __isActor = false, ChildActor = basketActor }),
    K2_GetActorLocation = function() return { X = 1600, Y = -1250, Z = 90 } end })
bodyPart.GetOwner = function() return customer end
local mesh = H.obj("SkeletalMeshComponent", { __isActor = false, AttachChildren = { bodyPart, handComp } })
customer.Mesh = mesh
tapeRoot.AttachParent = mesh
UE.beginFrame()
NpcSync._basketPass()
check("a guest notes the tape in a customer's hand (not the customer's own parts)",
      NpcSync._handed()[UE.pathOf(tape)] ~= nil and #attached == 0,
      ("%s %d"):format(tostring(NpcSync._handed()[UE.pathOf(tape)]), #attached))
-- The host's customer put it in the host's basket: here it comes loose.
mesh.AttachChildren = { bodyPart }
tapeRoot.AttachParent = nil
UE.beginFrame()
NpcSync._basketPass(true)     -- the quick pass, a few frames on
check("loose from a customer's hand, it goes in that customer's own basket here (snapped, as on the host)",
      #attached == 1 and attached[1].comp == container and attached[1].rule == 2 and attached[1].scale == 1 and NpcSync.stats().basketed == 1,
      ("%d attached, basketed %s"):format(#attached, tostring(NpcSync.stats().basketed)))
UE.beginFrame()
NpcSync._basketPass()
check("and stays there without being put in again", #attached == 1, ("%d"):format(#attached))
tapeRoot.AttachParent = nil
UE.beginFrame()
NpcSync._basketPass()
check("taken out of the basket by the host's customer (onto the counter): let go, never put back",
      #attached == 1 and NpcSync._handed()[UE.pathOf(tape)] == nil and NpcSync.stats().basketReleased == 1,
      ("%d, released %s"):format(#attached, tostring(NpcSync.stats().basketReleased)))
-- In a hand again, then the host puts it somewhere this game can find: left to the engine.
mesh.AttachChildren = { bodyPart, handComp }
tapeRoot.AttachParent = mesh
UE.beginFrame()
NpcSync._basketPass()
tapeRoot.AttachParent = H.obj("SceneComponent", { __isActor = false })
UE.beginFrame()
NpcSync._basketPass()
mesh.AttachChildren = { bodyPart }
tapeRoot.AttachParent = nil
UE.beginFrame()
NpcSync._basketPass()
check("once the host has put it somewhere this game can find, it is not watched any more",
      #attached == 1 and NpcSync._handed()[UE.pathOf(tape)] == nil, ("%d"):format(#attached))
-- A tape that just lies loose, never in a customer's hand: untouched.
local loose = H.obj("videotape_C", { RootComponent = H.obj("SceneComponent", { __isActor = false }), ["can be Interact with"] = true })
loose.K2_AttachToComponent = function() attached[#attached + 1] = { comp = "loose" } end
UE.beginFrame()
NpcSync._basketPass()
check("a tape that was never in a customer's hand is never put in a basket", #attached == 1, ("%d"):format(#attached))
-- Hidden (rented out) before the pass: let go.
mesh.AttachChildren = { bodyPart, handComp }
tapeRoot.AttachParent = mesh
UE.beginFrame()
NpcSync._basketPass()
mesh.AttachChildren = { bodyPart }
tapeRoot.AttachParent = nil
tape.bHidden = true
UE.beginFrame()
NpcSync._basketPass()
check("a hidden one (rented out) is not put in the basket", #attached == 1 and NpcSync._handed()[UE.pathOf(tape)] == nil,
      ("%d"):format(#attached))

H.theWorld.NetDriver.ServerConnection = nil
H.world.objects["AI_Client_Character_C"] = savedClients
H.staticObjects[SPEAK], H.staticObjects[PERM] = nil, nil
NpcSync.reset()
UE._resetLookups()
UE.beginFrame()
end

do
print("\n-- a guest's conversation, on the guest's screen --")
-- REPORTED: a guest's right click on the staff member opened the talk dialog
-- on the HOST's screen. The talk is spawned on the host for the guest's pawn.
local TalkSync = require("talksync")
local GuestInput5 = require("guestinput")
local Native = require("native")
TalkSync.reset()
GuestInput5.reset()
local TP = "/Game/VideoStore/core/blueprint/talksystem/"
local BEGIN, ENDFN = TP .. "TalkSystem.TalkSystem_C:ReceiveBeginPlay", TP .. "TalkSystem.TalkSystem_C:End Talk System"
local TALK_UI, ANSWER_UI = TP .. "UI_Talk.UI_Talk_C", TP .. "UI_Talk-Answer.UI_Talk-Answer_C"
local ANSWER_FN = ANSWER_UI .. ":Button Clicked Event"
H.staticObjects[BEGIN] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x6100 end })
H.staticObjects[ENDFN] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x6200 end })
H.theWorld.NetDriver.ServerConnection = nil
UE._resetLookups()
UE.beginFrame()
TalkSync.tickHost(100)
check("the host hooks the talk system's start and end", H.hooks[BEGIN] ~= nil and H.hooks[ENDFN] ~= nil, "not hooked")

-- The host's copy of the guest's pawn, and the talk the staff member started for it.
local function textBlock(s, vis)
    return H.obj("TextBlock", { __isActor = false, Text = FText(s), Visibility = vis or 4,
        GetText = function(self) return self.Text end,
        SetText = function(self, t) self.Text = t end,
        SetVisibility = function(self, v) self.Visibility = v end })
end
local function answer(kind, num, text)
    return H.obj("UI_Talk-Answer_C", { __isActor = false, ["Answer Type"] = kind, ["Number Text"] = num,
        ["Button Text"] = text })
end
local hostAnswers = { answer(2, 1, "Sure, take the day."), answer(1, 2, "Not today.") }
local hostClicks = {}
local hostWidget = H.obj("UI_Talk_C", { __isActor = false, inVp = true,
    IsInViewport = function(self) return self.inVp end,
    RemoveFromParent = function(self) self.inVp = false end,
    txt_talk = textBlock("I'm not feeling well. Can I go home?"),
    txt_NameClient = textBlock("Adam"),
    Zone_ButtonAnswer = H.obj("VerticalBox", { __isActor = false,
        GetChildrenCount = function() return #hostAnswers end,
        GetChildAt = function(_, i) return hostAnswers[i + 1] end }),
    ["Clicked on Answer Button Event"] = function(_, kind) hostClicks[#hostClicks + 1] = kind end })
local guestPawnOnHost = H.spawn("Player_Character_C", {
    IsLocallyControlled = function() return false end,
    GetController = function() return rpcGuestPC end,
    GetAddress = function() return 0x7a00 end })
local stopped = 0
local talk = H.spawn("TalkSystem_C", { Player = guestPawnOnHost, ["Widget Talk"] = hostWidget,
    ["Force Stop LookAt"] = function() stopped = stopped + 1 end })
local savedGuestPawn = rpcGuestPC.Pawn
rpcGuestPC.Pawn = guestPawnOnHost
if H.hooks[BEGIN] then H.hooks[BEGIN](talk) end
check("a talk the host started for a guest stops turning the host's camera and leaves the host's screen",
      stopped == 1 and hostWidget.inVp == false, ("stopped %d, on screen %s"):format(stopped, tostring(hostWidget.inVp)))

-- REPORTED (17 Nov 2026): "the host game is frozen". A customer's talk begins
-- a moment after the guest's click, from the customer's own task - outside the
-- guest's replay - and the game switches player 0, the host, to dialog
-- controls (pointer on, walking keys off). Its end, inside the guest's
-- answer, frees the guest instead. The host gets its controls back at once.
do
    local savedWalk, savedCursor, savedToggle = hostPC["Walking Mapping Context is Enable"], hostPC.bShowMouseCursor,
                                                hostPC["Toggle Normal walking Mapping Context"]
    hostPC["Walking Mapping Context is Enable"], hostPC.bShowMouseCursor = true, false
    hostPC["Toggle Normal walking Mapping Context"] = function(self, on) self["Walking Mapping Context is Enable"] = on end
    UE.beginFrame()
    TalkSync._noteHost()                                   -- the host, walking, as of this tick
    local widget2 = H.obj("UI_Talk_C", { __isActor = false, inVp = true,
        IsInViewport = function(self) return self.inVp end, RemoveFromParent = function(self) self.inVp = false end })
    local talk2 = H.spawn("TalkSystem_C", { Player = guestPawnOnHost, ["Widget Talk"] = widget2, ["Force Stop LookAt"] = function() end })
    hostPC["Walking Mapping Context is Enable"], hostPC.bShowMouseCursor = false, true     -- what its BeginPlay did to player 0
    if H.hooks[BEGIN] then H.hooks[BEGIN](talk2) end
    check("a guest's talk that began outside the guest's own press gives the host its controls back",
          hostPC["Walking Mapping Context is Enable"] == true and hostPC.bShowMouseCursor == false,
          ("walking %s, pointer %s"):format(tostring(hostPC["Walking Mapping Context is Enable"]), tostring(hostPC.bShowMouseCursor)))
    -- The host in a menu (pointer on, no walking) when that talk ends outside a replay.
    hostPC["Walking Mapping Context is Enable"], hostPC.bShowMouseCursor = false, true
    UE.beginFrame()
    TalkSync._noteHost()
    hostPC["Walking Mapping Context is Enable"], hostPC.bShowMouseCursor = true, false     -- Set Player In Game Mode on player 0
    if H.hooks[ENDFN] then H.hooks[ENDFN](talk2) end
    check("and its end does not pull the host out of a menu",
          hostPC["Walking Mapping Context is Enable"] == false and hostPC.bShowMouseCursor == true,
          ("walking %s, pointer %s"):format(tostring(hostPC["Walking Mapping Context is Enable"]), tostring(hostPC.bShowMouseCursor)))
    TalkSync._drop(talk2)
    talk2.__dead = true
    for i, o in ipairs(H.world.objects["TalkSystem_C"] or {}) do
        if o == talk2 then table.remove(H.world.objects["TalkSystem_C"], i) break end
    end
    hostPC["Walking Mapping Context is Enable"], hostPC.bShowMouseCursor = savedWalk, savedCursor
    hostPC["Toggle Normal walking Mapping Context"] = savedToggle
    UE.beginFrame()
    TalkSync._noteHost()
end
local before = #sentStrings
UE.beginFrame()
TalkSync.tickHost(100.5)
local talkMsg = nil
for i = before + 1, #sentStrings do
    if sentStrings[i]:find("RT1|talk", 1, true) then talkMsg = sentStrings[i] end
end
check("and the guest is sent the line, the name and the answers",
      talkMsg ~= nil and talkMsg:find("Can I go home?", 1, true) ~= nil and talkMsg:find("Adam", 1, true) ~= nil
      and talkMsg:find("2\t1\tSure, take the day.", 1, true) ~= nil and talkMsg:find("c=2", 1, true) ~= nil,
      tostring(talkMsg))

-- The guest: the game's own dialog widget, filled in.
local calls = {}
local guestWidget = nil
local madeAnswers = {}
H.staticObjects[TALK_UI] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false, which = "talk" })
H.staticObjects[ANSWER_UI] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false, which = "answer" })
H.staticObjects[ANSWER_FN] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x6300 end })
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
    Create = function(_, _, cls)
        if cls.which == "answer" then
            local a = H.obj("UI_Talk-Answer_C", { __isActor = false })
            madeAnswers[#madeAnswers + 1] = a
            return a
        end
        guestWidget = H.obj("UI_Talk_C", { __isActor = false, inVp = false,
            AddToViewport = function(self, z) self.inVp, self.z = true, z end,
            IsInViewport = function(self) return self.inVp end,
            RemoveFromParent = function(self) self.inVp = false end,
            txt_talk = textBlock(""), txt_NameClient = textBlock("", 1),
            Zone_ButtonAnswer = H.obj("VerticalBox", { __isActor = false, items = {},
                ClearChildren = function(self) self.items = {} end,
                AddChild = function(self, c) self.items[#self.items + 1] = c end }) })
        return guestWidget
    end,
    SetInputMode_UIOnlyEx = function() calls[#calls + 1] = "ui input" end,
    SetInputMode_GameOnly = function() calls[#calls + 1] = "game input" end })
local function byName(_, obj, name, v) obj[name:ToString()] = v end
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.obj("KismetSystemLibrary", { __isActor = false,
    SetBytePropertyByName = byName, SetStringPropertyByName = byName, SetIntPropertyByName = byName })
UE._resetLookups()
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, talkMsg or "")
Chan.pump()
local items = guestWidget and guestWidget.Zone_ButtonAnswer.items or {}
check("the guest's screen shows the same dialog, its answers made as UI_Talk makes them",
      guestWidget ~= nil and guestWidget.inVp and guestWidget.txt_talk.Text:ToString() == "I'm not feeling well. Can I go home?"
      and guestWidget.txt_NameClient.Text:ToString() == "Adam" and guestWidget.txt_NameClient.Visibility == 4
      and #items == 2 and items[1]["Answer Type"] == 2 and items[1]["Button Text"] == "Sure, take the day."
      and items[2]["Number Text"] == 2, guestWidget and ("%d answer(s)"):format(#items) or "no widget")
check("with the mouse for it", calls[1] == "ui input" and hostPC.bShowMouseCursor == true,
      table.concat(calls, ", ") .. " cursor " .. tostring(hostPC.bShowMouseCursor))
-- While it is up the guest's clicks answer it; they are not store clicks.
local savedLocalPawn, savedCam = hostPC.Pawn, hostPC.PlayerCameraManager
hostPC.Pawn = H.obj("Player_Character_C", { GetAddress = function() return 0x7b00 end })
hostPC.PlayerCameraManager = H.obj("PlayerCameraManager", { __isActor = false,
    GetAddress = function() return 0x7c00 end,
    GetCameraLocation = function() return { X = 1, Y = 2, Z = 3 } end,
    GetCameraRotation = function() return { Pitch = 0, Yaw = 90, Roll = 0 } end })
local upBefore = #upSends
GuestInput5._onPress(1)
check("the guest's clicks are not sent to the host as store clicks meanwhile", #upSends == upBefore,
      ("%d sent"):format(#upSends - upBefore))
-- The guest clicks "Sure, take the day."
if H.hooks[ANSWER_FN] then H.hooks[ANSWER_FN](items[1]) end
local sent = upSends[#upSends]
check("the answer goes to the host as action 11, its type in the pitch",
      #upSends > upBefore and sent and math.floor(UE.field(sent.rot, "Roll") + 0.5) == 111
      and math.abs(UE.field(sent.rot, "Pitch") - 2) < 0.01,
      sent and ("roll %s pitch %s"):format(tostring(UE.field(sent.rot, "Roll")), tostring(UE.field(sent.rot, "Pitch")))
      or "nothing sent")

-- The host clicks the same answer on its hidden widget, as the guest.
H.theWorld.NetDriver.ServerConnection = nil
for _, p in ipairs({ "GetPlayerController", "GetPlayerCharacter", "GetPlayerPawn", "GetPlayerCameraManager" }) do
    H.staticObjects["/Script/Engine.GameplayStatics:" .. p] = H.obj("Function", { __isActor = false,
        GetAddress = function() return 0xA000 end })
end
Native._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() return 0 end,
    rt_redirect_end = function() return 0 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
UE.beginFrame()
-- (A guest the host has heard nothing from yet: see the popcorn section.)
Chan._forgetActions()
if sent then upHook(rpcGuestPC, sent.loc, sent.rot) end
Chan.pump()
check("the host answers the talk with the guest's choice", hostClicks[1] == 2, tostring(hostClicks[1]))

-- The talk ends on the host: the guest's dialog closes and the mouse goes back.
if H.hooks[ENDFN] then H.hooks[ENDFN](talk) end
before = #sentStrings
UE.beginFrame()
TalkSync.tickHost(101.5)
local endMsg = sentStrings[#sentStrings]
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, endMsg or "")
Chan.pump()
check("when it ends on the host it closes on the guest, input back to the game",
      #sentStrings > before and guestWidget and guestWidget.inVp == false and calls[#calls] == "game input"
      and not TalkSync.guestTalking(), tostring(endMsg))
upBefore = #upSends
GuestInput5._onPress(1)
check("and the guest's clicks go to the host again", #upSends > upBefore, ("%d sent"):format(#upSends - upBefore))
hostPC.Pawn, hostPC.PlayerCameraManager = savedLocalPawn, savedCam

-- A guest who leaves mid-conversation: the talk is quit on the host, so the
-- staff member is not left waiting for an answer that never comes - but only
-- while the host is just walking (ending a talk resets player 0's controls).
H.theWorld.NetDriver.ServerConnection = nil
hostWidget.inVp = true
UE.beginFrame()
if H.hooks[BEGIN] then H.hooks[BEGIN](talk) end
rpcGuestPC.__dead = true
local clicksBefore = #hostClicks
hostPC["Walking Mapping Context is Enable"], hostPC.bShowMouseCursor = false, true   -- at the register
UE.beginFrame()
TalkSync.tickHost(103)
check("a departed guest's conversation waits while the host is at the register", #hostClicks == clicksBefore,
      ("%d click(s)"):format(#hostClicks - clicksBefore))
hostPC["Walking Mapping Context is Enable"], hostPC.bShowMouseCursor = true, false
UE.beginFrame()
TalkSync.tickHost(104)
rpcGuestPC.__dead = nil
hostPC["Walking Mapping Context is Enable"] = nil
check("and is quit once the host is walking", hostClicks[#hostClicks] == 1 and #hostClicks == clicksBefore + 1,
      tostring(hostClicks[#hostClicks]))

-- A customer asking for a console noted player 0 - the host - when they
-- reached the counter, and gives the talk to that player whoever clicks them.
-- MEASURED: a guest's click opened it on the host's screen.
do
    local a = {}
    a.host = H.obj("Player_Character_C", { IsLocallyControlled = function() return true end,
        GetAddress = function() return 0x7d00 end })
    a.ai = H.obj("AI_Client_Character_C", {})
    a.task = H.spawn("BTTask_ConsoleRent-Asking_C", { __isActor = false, ["ref as AI Pawn"] = a.ai,
        ["As Player Character"] = a.host })
    a.widget = H.obj("UI_Talk_C", { __isActor = false, inVp = true,
        IsInViewport = function(self) return self.inVp end,
        RemoveFromParent = function(self) self.inVp = false end })
    a.talk = H.spawn("TalkSystem_C", { Player = a.host, ["AI talking"] = a.ai,
        ["Widget Talk"] = a.widget, ["Force Stop LookAt"] = function() end })
    UE.beginFrame()
    if H.hooks[BEGIN] then H.hooks[BEGIN](a.talk) end
    check("the host's own talk with a customer stays on the host's screen",
          a.widget.inVp == true and a.talk.Player == a.host and a.task["As Player Character"] == a.host,
          ("on screen %s"):format(tostring(a.widget.inVp)))
    a.adopted = TalkSync.stats().adopted
    a.pawn, a.cam = hostPC.Pawn, hostPC.PlayerCameraManager
    hostPC.Pawn = a.host
    hostPC.PlayerCameraManager = H.obj("PlayerCameraManager", { __isActor = false,
        GetAddress = function() return 0x7e00 end })
    Native.asPlayer(rpcGuestPC, function() if H.hooks[BEGIN] then H.hooks[BEGIN](a.talk) end end)
    hostPC.Pawn, hostPC.PlayerCameraManager = a.pawn, a.cam
    check("one begun inside a guest's click is the guest's: off the host's screen, for the guest's pawn, task and all",
          a.widget.inVp == false and a.talk.Player == guestPawnOnHost
          and a.task["As Player Character"] == guestPawnOnHost and TalkSync.stats().adopted == a.adopted + 1,
          ("on screen %s, player %s, task's %s"):format(tostring(a.widget.inVp),
              tostring(a.talk.Player == guestPawnOnHost), tostring(a.task["As Player Character"] == guestPawnOnHost)))
    check("and the window is closed after the click", Native.playingAs() == nil, "still open")
    for _, cls in ipairs({ "TalkSystem_C", "BTTask_ConsoleRent-Asking_C" }) do
        for i, o in ipairs(H.world.objects[cls] or {}) do
            if o == a.talk or o == a.task then table.remove(H.world.objects[cls], i) break end
        end
    end
end

-- The guest's side: a conversation the host stopped saying closes by itself.
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
H.hooks["/Script/Engine.PlayerController:ClientMessage"](rpcGuestPC, talkMsg or "")
Chan.pump()
local reopened = TalkSync.guestTalking()
TalkSync._ageGuest(30)
TalkSync.tickGuest()
check("a guest's conversation the host has gone quiet about closes, input back to the game",
      reopened and not TalkSync.guestTalking() and calls[#calls] == "game input",
      ("open %s, then %s"):format(tostring(reopened), tostring(TalkSync.guestTalking())))
H.theWorld.NetDriver.ServerConnection = nil
hostPC.bShowMouseCursor = nil

H.theWorld.NetDriver.ServerConnection = nil
rpcGuestPC.Pawn = savedGuestPawn
for _, cls in ipairs({ "TalkSystem_C", "Player_Character_C" }) do
    for i, o in ipairs(H.world.objects[cls] or {}) do
        if o == talk or o == guestPawnOnHost then table.remove(H.world.objects[cls], i) break end
    end
end
for _, k in ipairs({ BEGIN, ENDFN, TALK_UI, ANSWER_UI, ANSWER_FN, "/Script/UMG.Default__WidgetBlueprintLibrary",
                     "/Script/Engine.Default__KismetSystemLibrary" }) do
    H.staticObjects[k] = nil
end
hostPC.bShowMouseCursor = nil
Native._fake(nil)
TalkSync.reset()
GuestInput5.reset()
UE._resetLookups()
UE.beginFrame()
end

-- ------------------------------------------- F6 without the UE4SS window --
-- A fresh UE4SS has no console window and SafeMode (the default) keeps the
-- overlay off, so F6 used to show nothing at all. It now puts a short status in
-- the HUD's own floating message: UI_Error's Display Error, an FString.
do
local Commands = require("commands")
local Overlay = require("overlay")
local wasEnabled = Overlay.isEnabled()
local saved = H.world.objects["UI_Player_Interface_C"]
-- Every HUD widget earlier blocks made, listed or not, must look collected:
-- hud.lua finds a cached one again by its path, and UE.alive reads the
-- engine's garbage flag.
local retired = {}
for _, o in pairs(H.byName) do
    if o.__class == "UI_Player_Interface_C" and not o.__garbage then
        retired[#retired + 1] = o
        o.__dead, o.__garbage = true, true
    end
end
H.world.objects["UI_Player_Interface_C"] = nil
UE._resetLookups()
UE.beginFrame()
Overlay.setEnabled(false)

local okNoHud, shownNoHud = pcall(Commands.showStatus)
check("F6 with no HUD (the main menu) shows nothing and does not fail",
      okNoHud and shownNoHud == nil, tostring(shownNoHud))

local notices = {}
local box = H.obj("UI_Error_C", {
    ["Display Error"] = function(_, text, isError) notices[#notices + 1] = { text = text, err = isError } end,
})
local widget = H.spawn("UI_Player_Interface_C", { UI_Error = box })
UE.beginFrame()
local shown = Commands.showStatus()
local n = notices[1]
check("F6 puts the status in the HUD's own message",
      #notices == 1 and n.err == false and type(n.text) == "string"
      and n.text:find("Rewind Together", 1, true) ~= nil and n.text:find("{br}", 1, true) ~= nil,
      ("%d notice(s): %s"):format(#notices, n and tostring(n.text) or "-"))
check("F6 reports what it put on screen", n ~= nil and shown == n.text, tostring(shown))
check("F6 keeps it up for 8 s (the game's own timing is about 3)", box["Animation Time"] == 800,
      tostring(box["Animation Time"]))

Overlay.setEnabled(true)
check("with the overlay on, F6 leaves the HUD's message alone",
      Commands.showStatus() == "overlay" and #notices == 1, ("%d notice(s)"):format(#notices))

Overlay.setEnabled(wasEnabled)
widget.__dead, widget.__garbage = true, true
H.world.objects["UI_Player_Interface_C"] = saved
for _, o in ipairs(retired) do o.__dead, o.__garbage = nil, nil end
UE._resetLookups()
UE.beginFrame()
end

-- A function of its own: the main chunk is at Lua's 200-local limit.
;(function()
print("\n-- leaving a machine on a guest, the pause menu, Back to the store --")
-- REPORTED (live test, 15 Oct 2026, the guest's recording): the guest got off
-- the office computer and stood outside the map. Every machine glides the
-- player to its exit spot projected onto the navigation mesh, and to the
-- world origin when that fails - always, on a guest (guestinput.lua).
-- Self-contained: what earlier sections made is fetched again, not borrowed.
local GuestInput2 = require("guestinput")
local Chan = require("rpcchan")
local upHook = H.hooks["/Script/Engine.PlayerController:ServerSetSpectatorLocation"]
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local rpcGuestPC = nil
for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
    if pc ~= hostPC and pc.Player ~= nil and pc.IsValid(pc) then rpcGuestPC = pc break end
end
check("the fake world still has a host and a guest controller", hostPC ~= nil and rpcGuestPC ~= nil and upHook ~= nil,
      ("host %s, guest %s, hook %s"):format(tostring(hostPC ~= nil), tostring(rpcGuestPC ~= nil), tostring(upHook ~= nil)))
local upSends = {}
local savedUpSend = hostPC.ServerSetSpectatorLocation
hostPC.ServerSetSpectatorLocation = function(_, l, r) upSends[#upSends + 1] = { loc = l, rot = r } end
local realClock, realFindAll = os.clock, UE.findAll
local fakeNow = realClock() + 500
os.clock = function() return fakeNow end
local function later(s) fakeNow = fakeNow + (s or 1) end

local exitSpot = H.obj("SceneComponent", { __isActor = false,
    K2_GetComponentLocation = function() return { X = 1500, Y = -900, Z = 4 } end })
local computer = H.obj("ComputerScreen_C", { ["In Machine Mode"] = false,
    ["Hide Cursor Interface while Using"] = true,      -- worked with the mouse pointer
    ["Prefered Location where player get out of Machine"] = exitSpot })
UE.findAll = function(short)
    if short == "MachineActor_C" then return { computer } end
    return realFindAll(short)
end
local at = { X = 1450, Y = -980, Z = 92 }
local moves = {}
local me = H.obj("Player_Character_C", {
    K2_GetActorLocation = function() return at end,
    K2_SetActorLocation = function(_, loc, _, _, teleport)
        moves[#moves + 1] = { loc = loc, teleport = teleport }
        at = loc
        return true
    end,
})
local savedHostPawn2, savedGuestPawn2 = hostPC.Pawn, rpcGuestPC.Pawn
hostPC.Pawn = me
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
local function guestTick() UE.beginFrame() GuestInput2.tickGuest() later() end

guestTick()
computer["In Machine Mode"] = true
guestTick()
check("a guest sitting at a machine is noticed", GuestInput2.inMachine() == true, "not noticed")
-- W: the guest's own game glides them out - to the world origin.
computer["In Machine Mode"] = false
at = { X = 0, Y = 0, Z = 192 }
guestTick()
local m1 = moves[1]
check("a guest a machine dropped at the world origin is put back at its exit",
      #moves == 1 and m1.loc.X == 1500 and m1.loc.Y == -900 and m1.loc.Z == 96 and m1.teleport == true
      and not GuestInput2.inMachine(),
      m1 and ("%d move(s), to (%s, %s, %s)"):format(#moves, tostring(m1.loc.X), tostring(m1.loc.Y), tostring(m1.loc.Z))
         or "not moved")
moves = {}
computer["In Machine Mode"] = true
guestTick()
computer["In Machine Mode"] = false
at = { X = 1520, Y = -860, Z = 92 }
guestTick()
check("a guest who got out at the machine's exit is left alone", #moves == 0, ("%d move(s)"):format(#moves))

-- At a machine worked by looking around (the return desk) the host is told,
-- and the guest's clicks go to the host (machines.lua); at the computer, whose
-- UI is on the guest's screen, they stay there.
do
    local Machines = require("machines")
    local deskG = H.obj("Return_C", { ["In Machine Mode"] = false, ["Hide Cursor Interface while Using"] = false,
        ["Prefered Location where player get out of Machine"] = exitSpot,
        K2_GetActorLocation = function() return { X = 900, Y = -400, Z = 90 } end })
    UE.findAll = function(short)
        if short == "MachineActor_C" then return { computer, deskG } end
        return realFindAll(short)
    end
    local savedCam = hostPC.PlayerCameraManager
    hostPC.PlayerCameraManager = H.obj("PlayerCameraManager", { __isActor = false,
        GetCameraLocation = function() return { X = 880, Y = -420, Z = 150 } end,
        GetCameraRotation = function() return { Pitch = -30, Yaw = 20, Roll = 0 } end })
    local function sentSince(n, code)
        for i = n + 1, #upSends do
            local r = UE.field(upSends[i].rot, "Roll")
            if r and math.floor(r + 0.5) == 100 + code then return upSends[i] end
        end
        return nil
    end
    local before = #upSends
    deskG["In Machine Mode"] = true
    guestTick()
    local sat = sentSince(before, 14)
    check("a guest sitting at the return desk tells the host which machine",
          sat ~= nil and sat.loc.X == 900 and math.abs(UE.field(sat.rot, "Pitch") - 1) < 0.01,
          sat and ("at %s, pitch %s"):format(tostring(sat.loc.X), tostring(UE.field(sat.rot, "Pitch"))) or "nothing sent")
    before = #upSends
    GuestInput2._onPress(1)
    check("and its clicks there go to the host", sentSince(before, 1) ~= nil, ("%d sent"):format(#upSends - before))
    before = #upSends
    Machines.released()
    check("letting go of the button there is sent too", sentSince(before, 15) ~= nil,
          ("%d sent"):format(#upSends - before))
    before = #upSends
    deskG["In Machine Mode"] = false
    at = { X = 1520, Y = -860, Z = 92 }
    guestTick()
    local up = sentSince(before, 14)
    check("getting up from it is sent", up ~= nil and math.abs(UE.field(up.rot, "Pitch")) < 0.01,
          up and tostring(UE.field(up.rot, "Pitch")) or "nothing sent")
    local beforeSit = #upSends
    computer["In Machine Mode"] = true
    guestTick()
    before = #upSends
    GuestInput2._onPress(1)
    check("at the computer (its UI on the guest's screen) clicks stay there, and the host is not told",
          sentSince(before, 1) == nil and sentSince(beforeSit, 14) == nil, ("%d sent"):format(#upSends - beforeSit))
    computer["In Machine Mode"] = false
    guestTick()
    hostPC.PlayerCameraManager = savedCam
    UE.findAll = function(short)
        if short == "MachineActor_C" then return { computer } end
        return realFindAll(short)
    end
    Machines.reset()
end

-- Back to the store, on the guest: walking back on, and the host is asked.
me.SetActorEnableCollision = function(self, on) self.collides = on end
me.CharacterMovement = H.obj("CharacterMovementComponent", { __isActor = false, MovementMode = 0,
    SetMovementMode = function(self, mode) self.MovementMode = mode end })
local upBefore = #upSends
UE.beginFrame()
local asked = GuestInput2.backToStore()
local wire = upSends[#upSends]
check("Back to the store on a guest switches its walking back on and asks the host",
      asked == true and me.collides == true and me.CharacterMovement.MovementMode == 1
      and #upSends > upBefore and math.floor((UE.field(wire.rot, "Roll") or 0) + 0.5) == 112,
      ("asked=%s collides=%s mode=%s sends=%d"):format(tostring(asked), tostring(me.collides),
       tostring(me.CharacterMovement.MovementMode), #upSends - upBefore))

-- On the host: the guest goes beside the host, collision and walking on first.
H.theWorld.NetDriver.ServerConnection = nil
local hostMe = H.obj("Player_Character_C", {
    K2_GetActorLocation = function() return { X = 2000, Y = -1000, Z = 92 } end,
    K2_GetActorRotation = function() return { Pitch = 0, Yaw = 90, Roll = 0 } end })
hostPC.Pawn = hostMe
local teleported = nil
local guestOnHost = H.obj("Player_Character_C", {
    enabled = false,
    GetActorEnableCollision = function(self) return self.enabled end,
    SetActorEnableCollision = function(self, on) self.enabled = on end,
    CharacterMovement = H.obj("CharacterMovementComponent", { __isActor = false, MovementMode = 0,
        SetMovementMode = function(self, mode) self.MovementMode = mode end }),
    K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 192 } end,
    K2_TeleportTo = function(_, loc) teleported = loc return true end,
    GetAddress = function() return 0x9400 end,
})
rpcGuestPC.Pawn = guestOnHost
UE.beginFrame()
later()
upHook(rpcGuestPC, { X = 0, Y = 0, Z = 192 }, UE.rotArg({ Pitch = 0, Yaw = 0, Roll = 112 }))
Chan.pump()
check("the host puts a guest who asked beside the host, collision and walking on first",
      teleported ~= nil and math.abs(teleported.X - 2160) < 1 and math.abs(teleported.Y + 1000) < 1
      and guestOnHost.enabled == true and guestOnHost.CharacterMovement.MovementMode == 1,
      teleported and ("to (%.0f, %.0f) collision=%s mode=%s"):format(teleported.X, teleported.Y,
       tostring(guestOnHost.enabled), tostring(guestOnHost.CharacterMovement.MovementMode)) or "not moved")

-- The pause menu: our button goes in above "Return to menu".
local PauseMenu = require("pausemenu")
local ESC_CLASS = "/Game/VideoStore/core/widget/game_ui/UI_ESC-Menu.UI_ESC-Menu_C"
local BTN_CLASS = "/Game/VideoStore/core/widget/button/UX_Button_ESC.UX_Button_ESC_C"
local CLICKED = "/Game/VideoStore/core/widget/button/UX_Button_Base.UX_Button_Base_C:" ..
                "BndEvt__UX_Button_Base_Button_K2Node_ComponentBoundEvent_0_OnButtonClickedEvent__DelegateSignature"
local escCls = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
local btnCls = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
local created, nextAddr = {}, 0x7000
local function widget(kind, fields)
    nextAddr = nextAddr + 1
    local a = nextAddr
    local w = H.obj(kind, fields or {})
    w.__isActor = false
    w.GetAddress = function() return a end
    return w
end
local lib = H.obj("WidgetBlueprintLibrary", { __isActor = false,
    Create = function(_, outer, cls, owner)
        local w
        if cls == escCls then
            w = widget("UI_ESC-Menu_C", { shown = false,
                AddToViewport = function(self) self.shown = true end,
                IsInViewport = function(self) return self.shown end,
                ["Close ESC"] = function(self) self.shown = false self.closed = (self.closed or 0) + 1 end })
        elseif cls == btnCls then
            w = widget("UX_Button_ESC_C", { ["Set Text"] = function(self, t) self.text = t:ToString() end })
        end
        created[#created + 1] = { w = w, outer = outer, owner = owner }
        return w
    end })
local savedStatics = {}
for path, o in pairs({ [ESC_CLASS] = escCls, [BTN_CLASS] = btnCls, ["/Script/UMG.Default__WidgetBlueprintLibrary"] = lib,
                       [ESC_CLASS .. ":Construct"] = H.obj("Function", { __isActor = false }),
                       [CLICKED] = H.obj("Function", { __isActor = false }) }) do
    savedStatics[path] = H.staticObjects[path]
    H.staticObjects[path] = o
end
local function escMenu()
    local box = widget("VerticalBox", { kids = {} })
    box.GetChildrenCount = function(self) return #self.kids end
    box.RemoveChild = function(self, w)
        for i, k in ipairs(self.kids) do if k == w then table.remove(self.kids, i) return true end end
        return false
    end
    box.AddChild = function(self, w)
        self.kids[#self.kids + 1] = w
        return widget("VerticalBoxSlot", { SetPadding = function(slot, m) w.padTop = m.Top end })
    end
    local function child(kind, name)
        local w = widget(kind, { name = name, GetParent = function() return box end })
        box.kids[#box.kids + 1] = w
        return w
    end
    local menu = widget("UI_ESC-Menu_C", { ["Close ESC"] = function(self) self.closed = (self.closed or 0) + 1 end })
    menu.UX_Button_Resume = child("UX_Button_ESC_C", "resume")
    menu.UX_Button_Option = child("UX_Button_ESC_C", "options")
    menu.UX_Button_Quit = child("UX_Button_ESC_C", "quit")
    menu.TextBlock_lastSave = child("TextBlock", "last")
    return menu, box
end
local menu, box = escMenu()
later(10)
PauseMenu.tick(fakeNow)
check("the pause menu's build and our button's click are hooked",
      H.hooks[ESC_CLASS .. ":Construct"] ~= nil and H.hooks[CLICKED] ~= nil, "not hooked")
H.hooks[ESC_CLASS .. ":Construct"]({ get = function() return menu end })
check("nothing is added inside the hook", #box.kids == 4, ("%d children"):format(#box.kids))
PauseMenu.tick(fakeNow)
local order = {}
for _, k in ipairs(box.kids) do
    order[#order + 1] = k.name or (k.text == "Back to the store" and "back") or (k.text == "Character" and "character") or "?"
end
local charButton, ours = box.kids[3], box.kids[4]
check("\"Character\" and \"Back to the store\" go in above Return to menu, spaced like the others",
      table.concat(order, ",") == "resume,options,character,back,quit,last" and ours.text == "Back to the store"
      and charButton.padTop == 20 and ours.padTop == 20 and menu.UX_Button_Quit.padTop == 20
      and menu.TextBlock_lastSave.padTop == 10,
      table.concat(order, ",") .. " text=" .. tostring(ours and ours.text))
H.hooks[ESC_CLASS .. ":Construct"]({ get = function() return menu end })
PauseMenu.tick(fakeNow)
check("a menu built again does not get a second one", #box.kids == 6, ("%d children"):format(#box.kids))

-- Pressing it, on the host: by the register, and the menu closes.
local spotComp = H.obj("SceneComponent", { __isActor = false,
    K2_GetComponentLocation = function() return { X = 1700, Y = -1500, Z = 0 } end })
local tillHere = H.spawn("MembershipMachine_C", { PlayerLocation = spotComp })
local hostMoved = nil
hostMe.K2_SetActorLocation = function(_, loc) hostMoved = loc return true end
hostMe.SetActorEnableCollision = function() end
UE._resetLookups()
UE.beginFrame()
H.hooks[CLICKED]({ get = function() return box.kids[1] end })   -- Resume: not ours
PauseMenu.tick(fakeNow)
check("other buttons' clicks are left to the menu", hostMoved == nil and (menu.closed or 0) == 0, "acted on Resume")
H.hooks[CLICKED]({ get = function() return ours end })
PauseMenu.tick(fakeNow)
check("pressing it on the host stands the host by the register and closes the menu",
      hostMoved ~= nil and hostMoved.X == 1700 and hostMoved.Y == -1500 and hostMoved.Z == 92 and menu.closed == 1,
      hostMoved and ("to (%s, %s, %s), closed %s"):format(tostring(hostMoved.X), tostring(hostMoved.Y),
       tostring(hostMoved.Z), tostring(menu.closed)) or "not moved")
-- "Character": the menu closes, the character screen opens once it has.
local CharacterMod = require("character")
local realSoon, soon = CharacterMod.chooseSoon, 0
CharacterMod.chooseSoon = function() soon = soon + 1 end
hostMoved = nil
H.hooks[CLICKED]({ get = function() return charButton end })
PauseMenu.tick(fakeNow)
CharacterMod.chooseSoon = realSoon
check("pressing Character closes the menu and opens the character screen after it",
      soon == 1 and menu.closed == 2 and hostMoved == nil,
      ("screen asked %d time(s), closed %s, moved %s"):format(soon, tostring(menu.closed), tostring(hostMoved ~= nil)))

-- A guest's Escape: the game's own needs a GameMode; this opens the same menu.
check("Escape on the host is left to the game", (function()
    local before = #created
    PauseMenu._guestEscape()
    return #created == before
end)(), "opened one on the host")
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
hostPC.Pawn = me
UE.beginFrame()
local before = #created
PauseMenu._guestEscape()
local opened = created[#created]
check("Escape on a guest opens the game's pause menu, made for the guest's character",
      #created == before + 1 and opened.w.shown == true and opened.outer == me,
      ("%d made"):format(#created - before))
PauseMenu._guestEscape()
check("and Escape again closes it", opened.w.closed == 1 and opened.w.shown == false,
      ("closed %s"):format(tostring(opened.w.closed)))

-- Leave everything as it was.
for path, o in pairs(savedStatics) do H.staticObjects[path] = o end
for i, o in ipairs(H.world.objects["MembershipMachine_C"] or {}) do
    if o == tillHere then table.remove(H.world.objects["MembershipMachine_C"], i) break end
end
H.theWorld.NetDriver.ServerConnection = nil
hostPC.Pawn, rpcGuestPC.Pawn = savedHostPawn2, savedGuestPawn2
hostPC.ServerSetSpectatorLocation = savedUpSend
UE.findAll = realFindAll
os.clock = realClock
GuestInput2.reset()
PauseMenu.reset()
UE._resetLookups()
UE.beginFrame()
end)()

;(function()
print("\n-- popcorn, slushies, cotton candy: made on a guest's screen, real on the host --")
-- MEASURED (16 Oct 2026): the popcorn shovel follows the LOCAL mouse every
-- tick and a full cup goes to player 0 a tick later, so a guest makes them on
-- its own screen and the host makes the results real (concessions.lua).
local Conc = require("concessions")
local GuestInput3 = require("guestinput")
local Chan = require("rpcchan")
local upHook = H.hooks["/Script/Engine.PlayerController:ServerSetSpectatorLocation"]
local downHook = H.hooks["/Script/Engine.PlayerController:ClientMessage"]
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local guestPC = nil
for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
    if pc ~= hostPC and pc.Player ~= nil and pc.IsValid(pc) then guestPC = pc break end
end
local realClock, realFindAll = os.clock, UE.findAll
local realStatics, realWorld, realStaticFind = UE.GetGameplayStatics, UE.GetWorld, UE.staticFind
local fakeNow = realClock() + 900
os.clock = function() return fakeNow end
local upSends = {}
local savedUpSend = hostPC.ServerSetSpectatorLocation
hostPC.ServerSetSpectatorLocation = function(_, l, r) upSends[#upSends + 1] = { loc = l, rot = r } end
local savedHostPawn, savedGuestPawn = hostPC.Pawn, guestPC.Pawn
-- RewindNative, as the host has it: the guest's actions are answered as the guest.
local Native = require("native")
Native._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() return 0 end,
    rt_redirect_end = function() return 2 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})

local function machine(level)
    local m = H.obj("PopcornMachine_C", { ["Popcorn Fullness Normalize"] = level, ["In Machine Mode"] = false,
        ["Hide Cursor Interface while Using"] = false,
        K2_GetActorLocation = function() return { X = 1941, Y = -1426, Z = 90 } end,
        ["Update Popcorn Fillness"] = function(self, d) self["Popcorn Fullness Normalize"] = self["Popcorn Fullness Normalize"] + d end })
    m.GetFName = function() return FName("PopcornMachine_C_1") end      -- the level's name, the same on both
    return m
end
local hostMachine, guestMachine = machine(0.6), machine(0.0)
local onHost = true
local cups, pawns = {}, {}
UE.findAll = function(short)
    if short == "PopcornMachine_C" then return { onHost and hostMachine or guestMachine } end
    if short == "MachineActor_C" then return onHost and {} or { guestMachine } end
    if short == "PopcornCup_C" then return cups end
    if short == "SlushCup_C" or short == "CottonCandy_Stick_C" then return {} end
    if short == "Player_Character_C" then return pawns end
    return realFindAll(short)
end
local function asHost() onHost = true H.theWorld.NetDriver.ServerConnection = nil UE.beginFrame() end
local function asGuestMachine() onHost = false
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false }) UE.beginFrame() end

-- The host's level reaches the guest.
asHost()
sentStrings = {}
Conc.tickHost(fakeNow)
local wire = sentStrings[#sentStrings] or ""
asGuestMachine()
downHook(guestPC, wire)
Chan.pump()
check("the host's popcorn level reaches a guest's copy, the machine's own way",
      math.abs(guestMachine["Popcorn Fullness Normalize"] - 0.6) < 0.001,
      ("guest level %s, wire %s"):format(tostring(guestMachine["Popcorn Fullness Normalize"]), wire))

-- The guest works the machine: its clicks stay on its screen, its level goes to the host.
local guestPawn = H.obj("Player_Character_C", { GetAddress = function() return 0xC1 end,
    K2_GetActorLocation = function() return { X = 1791, Y = -1426, Z = 92 } end })
hostPC.Pawn = guestPawn
pawns = { guestPawn }
guestMachine["In Machine Mode"] = true
fakeNow = fakeNow + 1
GuestInput3.tickGuest()
check("a guest at the popcorn machine keeps its clicks on its own screen (the host does not sit it down)",
      GuestInput3.atScreenMachine() == true, "clicks would be sent")
guestMachine["Popcorn Fullness Normalize"] = 0.3     -- two scoops
upSends = {}
fakeNow = fakeNow + 1
UE.beginFrame()
GuestInput3.tickGuest()
local fillSend = nil
-- Since 1.9.6 (F19, the coordinator's decision) the change goes, not the
-- level: action 26, Yaw = 100 + change x 100 - here 0.6 -> 0.3, so 70.
for _, u in ipairs(upSends) do if math.floor(u.rot.Roll + 0.5) == 126 then fillSend = u end end
check("the change the guest's game made goes to the host", fillSend ~= nil and math.abs(fillSend.rot.Yaw - 70) < 0.01,
      fillSend and ("yaw %s"):format(tostring(fillSend.rot.Yaw)) or "nothing sent")
asHost()
local hostGuestPawn = H.obj("Player_Character_C", { GetAddress = function() return 0xC2 end,
    K2_GetActorLocation = function() return { X = 1791, Y = -1426, Z = 92 } end })
guestPC.Pawn = hostGuestPawn
-- One Lua plays both games here: the presses the guest's half numbered in the
-- sections above never reached this host, which reads that as presses lost
-- on the way and holds the next one back for them (rpcchan.lua, "IN THE ORDER
-- THEY WERE PRESSED"). A guest the host has heard nothing from yet.
Chan._forgetActions()
if fillSend then
    upHook(guestPC, fillSend.loc, fillSend.rot)
    Chan.pump()
end
check("and the host's machine follows it", math.abs(hostMachine["Popcorn Fullness Normalize"] - 0.3) < 0.001,
      tostring(hostMachine["Popcorn Fullness Normalize"]))

-- The guest's game hands it its own (unreal) cup: put away, the host makes a real one.
asGuestMachine()
hostPC.Pawn = guestPawn
guestMachine["In Machine Mode"] = false
local standIn = H.obj("PopcornCup_C", { Role = 3, ["Fill Percentage Alpha"] = 1.0,
    K2_DestroyActor = function(self) self.__dead = true end })
guestPawn["Object Hold"] = standIn
guestPawn["Set Object Hold"] = function(self, v) self["Object Hold"] = v end
upSends = {}
fakeNow = fakeNow + 1
UE.beginFrame()
GuestInput3.tickGuest()
local giveSend = nil
for _, u in ipairs(upSends) do if math.floor(u.rot.Roll + 0.5) == 118 then giveSend = u end end
check("a cup the guest's own game made is put away and the host is told",
      giveSend ~= nil and standIn.__dead == true and guestPawn["Object Hold"] == nil,
      ("sent %s, put away %s"):format(tostring(giveSend ~= nil), tostring(standIn.__dead)))
-- The host makes it.
asHost()
local made, picked = nil, nil
local CUP = "/Game/VideoStore/asset/prop/Popcorn/PopcornCup.PopcornCup_C"
UE.staticFind = function(path) if path == CUP then return H.obj("Class", { __isActor = false }) end return realStaticFind(path) end
UE.GetWorld = function() return H.theWorld end
UE.GetGameplayStatics = function()
    return H.obj("GameplayStatics", { __isActor = false,
        BeginDeferredActorSpawnFromClass = function()
            made = H.obj("PopcornCup_C", { ["Fill Percentage Alpha"] = 0.0,
                ["Fill Popcorn"] = function(self, a) self["Fill Percentage Alpha"] = self["Fill Percentage Alpha"] + a end,
                ["Set can be pick up"] = function() end,
                SetActorEnableCollision = function() end,
                Pickup = function(_, who) picked = who end })
            return made
        end,
        FinishSpawningActor = function() end })
end
if giveSend then
    upHook(guestPC, giveSend.loc, giveSend.rot)
    Chan.pump()
end
check("the host puts a real, full cup in the guest's hands, as the guest",
      made ~= nil and made["Fill Percentage Alpha"] == 1.0 and made["Stocked in Machine"] == false
      and picked == hostGuestPawn, made and ("fill %s, picked by guest %s"):format(tostring(made["Fill Percentage Alpha"]),
      tostring(picked == hostGuestPawn)) or "nothing made")
if giveSend then upHook(guestPC, giveSend.loc, giveSend.rot) Chan.pump() end
check("one cup, though the action arrives twice", Conc._stats().given == 1, ("%d made"):format(Conc._stats().given))

-- On the guest the real cup (the host's, replicated) shows as full as it is there.
hostGuestPawn["Object Hold"] = made
hostGuestPawn.PlayerState = H.obj("PlayerState", { __isActor = false, PlayerId = 259 })
pawns = { hostGuestPawn }
sentStrings = {}
fakeNow = fakeNow + 5
Conc.tickHost(fakeNow)
wire = sentStrings[#sentStrings] or ""
asGuestMachine()
local real = H.obj("PopcornCup_C", { Role = 1, ["Fill Percentage Alpha"] = 0.0,
    ["Fill Popcorn"] = function(self, a) self["Fill Percentage Alpha"] = self["Fill Percentage Alpha"] + a end })
local hand = H.obj("SceneComponent", { __isActor = false, GetNumChildrenComponents = function() return 1 end,
    GetChildComponent = function() return H.obj("StaticMeshComponent", { __isActor = false, GetOwner = function() return real end }) end })
guestPawn["AttachObject Socket"] = hand
guestPawn.PlayerState = H.obj("PlayerState", { __isActor = false, PlayerId = 259 })
pawns = { guestPawn }
cups = { real }
downHook(guestPC, wire)
Chan.pump()
fakeNow = fakeNow + 1
UE.beginFrame()
GuestInput3.tickGuest()
check("the guest's copy of the real cup is shown as full as the host says",
      real["Fill Percentage Alpha"] == 1.0, ("fill %s, wire %s"):format(tostring(real["Fill Percentage Alpha"]), wire))

-- Leave everything as it was.
H.theWorld.NetDriver.ServerConnection = nil
hostPC.Pawn, guestPC.Pawn = savedHostPawn, savedGuestPawn
hostPC.ServerSetSpectatorLocation = savedUpSend
UE.findAll, UE.GetGameplayStatics, UE.GetWorld, UE.staticFind = realFindAll, realStatics, realWorld, realStaticFind
os.clock = realClock
Native._fake(nil)
Conc.reset()
GuestInput3.reset()
UE._resetLookups()
UE.beginFrame()
end)()

;(function()
do
print("\n-- the store's screen machines on a guest: catalogue, expansion map, sidewalk sign, level board --")
-- MEASURED (16 Oct 2026, the research in docs/MULTIPLAYER-AUDIT.md): on a guest
-- every catalogue card stayed under its level cover and a Buy did nothing; the
-- expansion map read "Text Block" / "9999$"; a guest's sidewalk-sign pick
-- changed only its own copy. The host's own machines do the guest's choices.
local UIM = require("uimachines")
local upHook = H.hooks["/Script/Engine.PlayerController:ServerSetSpectatorLocation"]
local downHook = H.hooks["/Script/Engine.PlayerController:ClientMessage"]
local T = { ordered = {}, rooms = {}, ups = {}, real = {} }
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local guestPC = nil
for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
    if pc ~= hostPC and pc.Player ~= nil and pc.IsValid(pc) then guestPC = pc break end
end
T.real.findAll, T.real.findFirst, T.real.findObject = UE.findAll, UE.findFirst, UE.findObject
T.real.gm, T.real.clock, T.real.send = UE.GetGameMode, os.clock, hostPC.ServerSetSpectatorLocation
T.real.mirrored = require("sync").mirroredState
T.now = T.real.clock() + 7000
os.clock = function() return T.now end
hostPC.ServerSetSpectatorLocation = function(_, l, r) T.ups[#T.ups + 1] = { loc = l, rot = r } end
require("native")._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() return 0 end,
    rt_redirect_end = function() return 2 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
local function param(v) return { get = function() return v end } end
local function class(name, props)
    local c = H.obj("BlueprintGeneratedClass", { __isActor = false })
    c.GetFName = function() return FName(name) end
    local cdo = H.obj(name, { __isActor = false })
    for k, v in pairs(props) do cdo[k] = v end
    c.GetCDO = function() return cdo end
    return c
end
local function onScreen(widget, short, fields)
    local wc = H.obj("WidgetComponent", { __isActor = false, GetUserWidgetObject = function() return widget end })
    fields = fields or {}
    fields.Widget = wc
    return H.obj(short, fields)
end
T.poster = class("PosterFrame_C", { ["Unlock Level"] = 0, ["Product Price"] = 35.0 })
T.arcade = class("Arcade_A_C", { ["Unlock Level"] = 30, ["Product Price"] = 900.0 })
T.spawner = H.obj("SpawnerByType_C", { __isActor = false, ["Spawn ID Location"] = 0 })
local function catalogueWidget()
    return H.obj("UI_Catalogue_Widget_C", { __isActor = false, ["Spawner Ref"] = T.spawner,
        ["Return Catalogue Container product class"] = function() end,
        ["Return Catalogue Equipmement product class"] = function() end,
        ["Return Catalogue Decoration product class"] = function(_, out) out[1] = param(T.poster) out[2] = param(T.arcade) end,
        ["Market - Click on Button Product Event"] = function(_, card, cls, pennies)
            T.ordered[#T.ordered + 1] = { card = card, cls = cls, pennies = pennies }
            T.spawner["Spawn ID Location"] = (T.spawner["Spawn ID Location"] + 1) % 3
        end,
        ["Play Payment Sound"] = function() T.paid = (T.paid or 0) + 1 end })
end
T.hostW = catalogueWidget()
T.hostCatalogue = onScreen(T.hostW, "Catalogue_C")
-- The expansion map: room 3 is the host's "StoreExpansion_C_7".
T.expansion = H.obj("StoreExpansion_C", { Unlocked = false, Price = 500000 })
T.expansion.GetFName = function() return FName("StoreExpansion_C_7") end
T.sector = H.obj("UI_StoreExpansion_Sector_C", { __isActor = false, ["Store Expansion ID"] = 3,
    ["Store Expansion Ref"] = T.expansion })
-- REPORTED (live, 4 Dec 2026): five of the eight rooms read "Text Block /
-- 9999$" on a guest - this build's room fields are _A, _B, _C, _ExtraStorage,
-- _MagicScoop besides _Adult and _Northest_L/_R (the dump of 3 Dec 2026), and
-- only the old names were looked at. Room 7 is the extra storage, this build's.
T.expansion7 = H.obj("StoreExpansion_ExtraStorage_C", { Unlocked = false, Price = 150000 })
T.expansion7.GetFName = function() return FName("StoreExpansion_ExtraStorage_C_1") end
T.sector7 = H.obj("UI_StoreExpansion_Sector_C", { __isActor = false, ["Store Expansion ID"] = 7,
    ["Store Expansion Ref"] = T.expansion7 })
T.mapW = H.obj("UI_StoreExpansion_Widget_C", { __isActor = false, UI_StoreExpansion_Sector_3 = T.sector,
    UI_StoreExpansion_Sector_ExtraStorage = T.sector7,
    ["Click Map Button Event"] = function(_, sector, ref)
        T.rooms[#T.rooms + 1] = { sector = sector, ref = ref }
        ref.Unlocked = true
    end })
T.hostMap = onScreen(T.mapW, "StoreExpansion_Machine_C")
T.hostSign = H.obj("SidewalkSign_C", { ["Sale Type"] = 1, ["Set Sale Type"] = function(self, v) self["Sale Type"] = v end })
T.gm = H.obj("Core_Gamemode_C", { Money = 10000000, Level = 12 })
T.onHost = true
UE.GetGameMode = function() return T.onHost and T.gm or nil end
UE.findFirst = function(short)
    if short == "Catalogue_C" then return T.onHost and T.hostCatalogue or T.guestCatalogue end
    if short == "StoreExpansion_Machine_C" then return T.onHost and T.hostMap or T.guestMap end
    if short == "SidewalkSign_C" then return T.onHost and T.hostSign or T.guestSign end
    return T.real.findFirst(short)
end
UE.findAll = function(short)
    if short == "StoreExpansion_C" then
        if T.onHost then return { T.expansion, T.expansion7 } end
        return { T.guestExpansion, T.guestExpansion7 }
    end
    if short == "StoreLevel_Machine_C" then return T.onHost and {} or { T.board } end
    return T.real.findAll(short)
end
local function asHost() T.onHost = true H.theWorld.NetDriver.ServerConnection = nil UE.beginFrame() end
local function asGuest() T.onHost = false
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false }) UE.beginFrame() end
T.real.guestPawn, T.real.guestAddr, T.real.hostAddr = guestPC.Pawn, guestPC.GetAddress, hostPC.GetAddress
guestPC.GetAddress = guestPC.GetAddress or function() return 0xE300 end      -- the guest window needs both
hostPC.GetAddress = hostPC.GetAddress or function() return 0xE400 end
guestPC.Pawn = H.obj("Player_Character_C", { GetAddress = function() return 0xE200 end,
    K2_GetActorLocation = function() return { X = 2300, Y = -1550, Z = 92 } end })
T.real.hostPawn, T.real.hostCam, T.real.guestCam = hostPC.Pawn, hostPC.PlayerCameraManager, guestPC.PlayerCameraManager
hostPC.Pawn = H.obj("Player_Character_C", { GetAddress = function() return 0xE500 end })
hostPC.PlayerCameraManager, guestPC.PlayerCameraManager = nil, nil
local function act(code, x, y, z, seq)
    asHost()
    T.now = T.now + 1          -- the channel folds one guest's same action inside 0.04 s into one
    upHook(guestPC, { X = x, Y = y, Z = z }, UE.rotArg({ Pitch = seq or 0, Yaw = 0, Roll = 100 + code }))
    require("rpcchan").pump()
    UIM.tickHost(T.now)
end
local function lastAnswer()
    for i = #sentStrings, 1, -1 do if sentStrings[i]:find("uimres", 1, true) then return sentStrings[i] end end
    return ""
end

-- A guest orders the poster frame (decorations page, first card): the host's
-- own catalogue places it, and the guest is told. (A guest the host has heard
-- nothing from yet: see the popcorn section.)
sentStrings = {}
require("rpcchan")._forgetActions()
act(21, 1, 3001, 3500, 7)
check("a guest's catalogue order is placed by the host's own catalogue: that product, that price, no card made",
      #T.ordered == 1 and T.ordered[1].cls == T.poster and T.ordered[1].pennies == 3500 and T.ordered[1].card == nil,
      ("%d placed%s"):format(#T.ordered, T.ordered[1] and (", " .. tostring(T.ordered[1].pennies)) or ""))
check("and the guest hears it went through", lastAnswer():find("ok=1", 1, true) ~= nil, lastAnswer())
act(21, 1, 3001, 3500, 7)
check("the same order number again (the channel sends each twice) is not a second order", #T.ordered == 1,
      ("%d placed"):format(#T.ordered))
-- The arcade unlocks at level 30; the store is at 12.
act(21, 1, 3002, 90000, 8)
check("a product above the store's level is refused, and the guest is told why",
      #T.ordered == 1 and lastAnswer():find("level 30", 1, true) ~= nil, lastAnswer())
-- F18: no room at the delivery spot. The spawn place does not move. When
-- the game said so inside the window (hosterr), the reply is quiet; when it
-- did not, the mod's own line is the one notice.
do
    local GEq = require("guesterrors")
    local realSpoken, realOrder = GEq.spoken, T.hostW["Market - Click on Button Product Event"]
    local n = 0
    T.hostW["Market - Click on Button Product Event"] = function() n = n + 1 end      -- placed nowhere
    GEq.spoken = function() return n end      -- the game spoke once per refused click
    sentStrings = {}
    act(21, 1, 3001, 3500, 41)
    check("a catalogue order with no room, which the game explained, is answered quietly",
          n == 1 and lastAnswer():find("ok=0", 1, true) ~= nil and lastAnswer():find("q=1", 1, true) ~= nil
          and lastAnswer():find("delivery spot", 1, true) == nil, lastAnswer())
    GEq.spoken = function() return 0 end      -- the game said nothing
    sentStrings = {}
    act(21, 1, 3001, 3500, 42)
    check("...and when the game said nothing, the mod's own line is the one notice",
          lastAnswer():find("delivery spot", 1, true) ~= nil and lastAnswer():find("q=1", 1, true) == nil, lastAnswer())
    GEq.spoken, T.hostW["Market - Click on Button Product Event"] = realSpoken, realOrder
end

-- A room on the map: what a click on it does on the host's own map.
act(20, 3, 0, 0, 9)
check("a guest's room on the expansion map is bought by the host's own map, with the game's own room and expansion",
      #T.rooms == 1 and T.rooms[1].sector == T.sector and T.rooms[1].ref == T.expansion
      and lastAnswer():find("ok=1", 1, true) ~= nil, ("%d room(s); %s"):format(#T.rooms, lastAnswer()))

-- The sidewalk sign: a guest's ad is the store's ad.
act(19, 4, 0, 0, 0)
check("a guest's sidewalk-sign ad goes up on the host's sign", T.hostSign["Sale Type"] == 4,
      tostring(T.hostSign["Sale Type"]))

-- What the guests' copies need: the ad, and which expansion each room is.
asHost()
sentStrings = {}
T.now = T.now + 30
UIM.tickHost(T.now)
local state = nil
for _, s in ipairs(sentStrings) do if s:find("uim|", 1, true) then state = s end end
check("the host tells the guests its sign's ad and its map's rooms",
      state ~= nil and state:find("ss=4", 1, true) ~= nil and state:find("x3=StoreExpansion_C_7", 1, true) ~= nil
      and state:find("x7=StoreExpansion_ExtraStorage_C_1", 1, true) ~= nil,
      tostring(state))

-- The guest: the host's ad on its own sign, its own map linked to its own
-- copies of the expansions, the level board at the store's level.
T.guestSign = H.obj("SidewalkSign_C", { ["Sale Type"] = 1, ["In Machine"] = false,
    ["Set Sale Type"] = function(self, v) self["Sale Type"] = v end })
T.guestExpansion = H.obj("StoreExpansion_C", { Unlocked = false })
T.guestExpansion.GetFName = function() return FName("StoreExpansion_C_7") end
T.guestSector = H.obj("UI_StoreExpansion_Sector_C", { __isActor = false, ["Store Expansion ID"] = 3,
    ["Set Reference And Construct"] = function(self, e) self["Store Expansion Ref"] = e end })
T.guestExpansion7 = H.obj("StoreExpansion_ExtraStorage_C", { Unlocked = false })
T.guestExpansion7.GetFName = function() return FName("StoreExpansion_ExtraStorage_C_1") end
T.guestSector7 = H.obj("UI_StoreExpansion_Sector_C", { __isActor = false, ["Store Expansion ID"] = 7,
    ["Set Reference And Construct"] = function(self, e) self["Store Expansion Ref"] = e end })
T.guestMap = onScreen(H.obj("UI_StoreExpansion_Widget_C", { __isActor = false, UI_StoreExpansion_Sector_3 = T.guestSector,
    UI_StoreExpansion_Sector_ExtraStorage = T.guestSector7 }),
                      "StoreExpansion_Machine_C")
T.board = H.obj("StoreLevel_Machine_C", {
    ["Set the crossmark location"] = function(self, level, page) self.mark = { level, page } end,
    ["Update New Movie Genre Postit"] = function(self, level) self.postits = level end })
require("sync").mirroredState = function() return { Level = 12 } end
asGuest()
if state then downHook(guestPC, state) end
require("rpcchan").pump()
T.now = T.now + 5
UIM.tickGuest(T.now)
check("a guest's sidewalk sign shows the host's ad", T.guestSign["Sale Type"] == 4, tostring(T.guestSign["Sale Type"]))
check("a guest's expansion map is linked to the guest's own copy of each room's expansion, the game's own way",
      T.guestSector["Store Expansion Ref"] == T.guestExpansion,
      tostring(T.guestSector["Store Expansion Ref"]))
check("... including this build's rooms (_A, _B, _C, _ExtraStorage, _MagicScoop), not only the October build's names",
      T.guestSector7["Store Expansion Ref"] == T.guestExpansion7, tostring(T.guestSector7["Store Expansion Ref"]))
check("the level board's cross-mark and post-its are at the store's level",
      T.board.mark ~= nil and T.board.mark[1] == 12 and T.board.mark[2] == 0 and T.board.postits == 12,
      T.board.mark and ("%s, page %s"):format(tostring(T.board.mark[1]), tostring(T.board.mark[2])) or "not drawn")
-- The guest picks an ad at its own sign: sent to the host, not undone.
T.guestSign["In Machine"] = true
T.guestSign["Sale Type"] = 2
T.ups = {}
T.now = T.now + 1
UIM.tickGuest(T.now)
local adSent = nil
for _, u in ipairs(T.ups) do if math.floor(u.rot.Roll + 0.5) == 119 then adSent = u end end
check("a guest's own pick at its sign goes to the host, and stays while the host agrees",
      adSent ~= nil and math.floor(adSent.loc.X + 0.5) == 2 and T.guestSign["Sale Type"] == 2,
      adSent and tostring(adSent.loc.X) or "nothing sent")

-- A Buy on the guest's own catalogue card: an order with its page, place and price.
T.box = H.obj("WrapBox", { __isActor = false })
T.card = H.obj("UI_Catalogue_Product_C", { __isActor = false, GetParent = function() return T.box end })
T.box.GetChildIndex = function(_, c) return c == T.card and 1 or -1 end
T.guestW = catalogueWidget()
T.guestW.Decoration_WrapBox = T.box
T.guestCatalogue = onScreen(T.guestW, "Catalogue_C")
UE.findObject = function(path) if path == UE.pathOf(T.card) then return T.card end return T.real.findObject(path) end
local productHook = "/Game/VideoStore/asset/prop/catalogue/UI_Catalogue_Widget.UI_Catalogue_Widget_C:Market - Click on Button Product Event"
H.staticObjects[productHook] = H.obj("Function", { __isActor = false, GetAddress = function() return 0xE100 end })
T.now = T.now + 10
UIM.tickGuest(T.now)       -- hooks what has loaded
T.ups = {}
if H.hooks[productHook] then H.hooks[productHook]({ get = function() return T.guestW end }, param(T.card), param(T.arcade), param(90000)) end
UIM.tickGuest(T.now)
local order = nil
for _, u in ipairs(T.ups) do if math.floor(u.rot.Roll + 0.5) == 121 then order = u end end
check("a Buy on a guest's catalogue card becomes an order: decorations, second card, its price",
      order ~= nil and math.floor(order.loc.X + 0.5) == 1 and math.floor(order.loc.Y + 0.5) == 3002
      and math.floor(order.loc.Z + 0.5) == 90000,
      order and ("%s %s %s"):format(tostring(order.loc.X), tostring(order.loc.Y), tostring(order.loc.Z)) or "nothing sent")

-- The store's name: the guest's own editor writes its own sign; when it
-- closes, the sign goes to the host (one name on character.lua's route), and
-- the host's sign takes it the way its editor does.
T.font = H.obj("Font", { __isActor = false })
T.font.GetFName = function() return FName("Reglo") end
T.ui = H.obj("UI_StoreName_C", { __isActor = false, IsInViewport = function() return T.uiOpen == true end })
T.guestName = H.obj("StoreName_C", { Name = FText("Rewind Palace"), Color = { R = 0.1, G = 0.2, B = 0.3, A = 1.0 },
    ["Front Store Light Color"] = { R = 0, G = 0, B = 1, A = 1 }, ["Sign Store Light Color"] = { R = 1, G = 0, B = 0, A = 1 },
    Font = T.font, ["UI Store"] = T.ui })
T.hostName = H.obj("StoreName_C", { Name = FText("VIDEO KING"), Color = { R = 1, G = 1, B = 1, A = 1 },
    ["Set StoreName Visual"] = function(self) self.drawn = (self.drawn or 0) + 1 end })
T.realFirst2 = UE.findFirst
UE.findFirst = function(short)
    if short == "StoreName_C" then return T.onHost and T.hostName or T.guestName end
    return T.realFirst2(short)
end
T.names = {}
T.realNotify = hostPC.ServerNotifyLoadedWorld
hostPC.ServerNotifyLoadedWorld = function(_, n) T.names[#T.names + 1] = n:ToString() end
asGuest()
T.uiOpen = true
UIM.tickGuest(T.now)
check("while a guest's sign editor is up, the host's sign is not put back over it",
      UIM.holdSign() == true, "it would be")
T.uiOpen = false
UIM.tickGuest(T.now)
check("when it closes, the guest's sign goes to the host as one name: name in hex, colours, font",
      #T.names == 1 and T.names[1]:sub(1, 5) == "RTSN:" and T.names[1]:find("52657769", 1, true) ~= nil
      and T.names[1]:find("Reglo", 1, true) ~= nil, tostring(T.names[1]))
asHost()
local notify = H.hooks["/Script/Engine.PlayerController:ServerNotifyLoadedWorld"]
if notify and T.names[1] then
    notify({ get = function() return guestPC end }, { get = function() return FName(T.names[1]) end })
end
require("character").tick(T.now)
check("and the host's sign takes it as its own editor would (colour, then drawn again)",
      T.hostName.drawn == 1 and T.hostName.Color.B == 0.3, ("drawn %s, colour B %s"):format(tostring(T.hostName.drawn),
      tostring(T.hostName.Color and T.hostName.Color.B)))
hostPC.ServerNotifyLoadedWorld = T.realNotify
UE.findFirst = T.realFirst2

-- Leave everything as it was.
H.staticObjects[productHook] = nil
UIM.reset()
UE.findAll, UE.findFirst, UE.findObject, UE.GetGameMode = T.real.findAll, T.real.findFirst, T.real.findObject, T.real.gm
os.clock, hostPC.ServerSetSpectatorLocation = T.real.clock, T.real.send
require("sync").mirroredState = T.real.mirrored
guestPC.Pawn, guestPC.GetAddress, hostPC.GetAddress = T.real.guestPawn, T.real.guestAddr, T.real.hostAddr
hostPC.Pawn, hostPC.PlayerCameraManager, guestPC.PlayerCameraManager = T.real.hostPawn, T.real.hostCam, T.real.guestCam
asHost()
end

do
print("\n-- the staff book and the calendar's rewards on a guest --")
-- REQUESTED (16 Oct 2026): hiring, firing and job changes from a guest's staff
-- book, and the calendar's task-list rewards. On a guest both book pages were
-- empty and every Claim was grey; the host clicks its own unseen book's cards
-- and its own calendar row (staffbook.lua, calendar.lua say why).
local Staff, Cal = require("staffbook"), require("calendar")
local F, P, CP = Staff._F, Staff._paths, Cal._paths
local S = { ups = {}, real = {}, notes = {}, cls = {} }
local upHook = H.hooks["/Script/Engine.PlayerController:ServerSetSpectatorLocation"]
local downHook = H.hooks["/Script/Engine.PlayerController:ClientMessage"]
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local guestPC = nil
for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
    if pc ~= hostPC and pc.Player ~= nil and pc.IsValid(pc) then guestPC = pc break end
end
S.real.findFirst, S.real.findObject, S.real.gm, S.real.clock = UE.findFirst, UE.findObject, UE.GetGameMode, os.clock
S.real.send, S.real.notice = hostPC.ServerSetSpectatorLocation, require("hud").notice
S.real.machine, S.real.lib = require("guestinput").machineClass, H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"]
S.real.guestPawn, S.real.guestAddr, S.real.hostAddr = guestPC.Pawn, guestPC.GetAddress, hostPC.GetAddress
S.real.hostPawn, S.real.hostCam, S.real.guestCam = hostPC.Pawn, hostPC.PlayerCameraManager, guestPC.PlayerCameraManager
S.now = S.real.clock() + 9000
os.clock = function() return S.now end
hostPC.ServerSetSpectatorLocation = function(_, l, r) S.ups[#S.ups + 1] = { loc = l, rot = r } end
require("hud").notice = function(text, isError) S.notes[#S.notes + 1] = { text = text, err = isError } end
require("native")._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() return 0 end,
    rt_redirect_end = function() return 2 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
guestPC.GetAddress = guestPC.GetAddress or function() return 0xF300 end
hostPC.GetAddress = hostPC.GetAddress or function() return 0xF400 end
guestPC.Pawn = H.obj("Player_Character_C", { GetAddress = function() return 0xF200 end,
    K2_GetActorLocation = function() return { X = 2700, Y = -2300, Z = 92 } end })
hostPC.Pawn = H.obj("Player_Character_C", { GetAddress = function() return 0xF500 end })
hostPC.PlayerCameraManager, guestPC.PlayerCameraManager = nil, nil

local function param(v) return { get = function() return v end } end
local function list(items)          -- a TArray: Num and 1-based indexing
    return setmetatable({ items = items, GetArrayNum = function(self) return #self.items end },
                        { __index = function(self, i) return rawget(self, "items")[i] end })
end
local function box(cls)
    local b = H.obj(cls or "WrapBox", { __isActor = false, kids = {} })
    b.GetChildrenCount = function(self) return #self.kids end
    b.GetChildAt = function(self, i) return self.kids[i + 1] end
    b.GetChildIndex = function(self, c) for i, k in ipairs(self.kids) do if k == c then return i - 1 end end return -1 end
    b.ClearChildren = function(self) self.kids = {} end
    b.AddChild = function(self, c) self.kids[#self.kids + 1] = c c.GetParent = function() return self end return {} end
    b.AddChildToUniformGrid = function(self, c, r, col) self.kids[#self.kids + 1] = c c.at = { r, col } return {} end
    return b
end
local function textBlock(s)
    return H.obj("TextBlock", { __isActor = false, text = s, SetText = function(self, t) self.text = t:ToString() end,
        GetText = function(self) return FText(self.text) end })
end
local function onScreen(widget, short, fields)
    fields = fields or {}
    fields.Widget = H.obj("WidgetComponent", { __isActor = false, GetUserWidgetObject = function() return widget end })
    return H.obj(short, fields)
end
S.tex = H.obj("Texture2D", { __isActor = false })
S.tex.GetFName = function() return FName("T_UI_StaffBook_Staff-Woman_02") end
S.photoPath = P.dir .. "T_UI_StaffBook_Staff-Woman_02.T_UI_StaffBook_Staff-Woman_02"
local function staffer(name, pay, sr, sc, traits, job)
    local movie = { [Staff._MOVIE[3]] = FName("Rain Woman") }
    return { [F.name] = FText(name), [F.pay] = pay, [F.sr] = sr, [F.sc] = sc, [F.photo] = S.tex, [F.job] = job or 0,
             [F.about] = FText("Loves | old = films"),
             [F.traits] = { ForEach = function(_, fn) for _, t in ipairs(traits) do fn(param(t)) end end },
             [F.movie] = { [Staff._MOVIE[1]] = { [Staff._MOVIE[2]] = movie } } }
end
S.applicants = list({ staffer("Ann Lee", 12000, 30, 80, { 5, 2 }), staffer("Bo Diaz", 15000, 90, 40, { 1 }) })
S.hired = list({ staffer("Cy Moss", 11000, 50, 50, {}, 1) })
S.places = 2
S.gm = H.obj("Core_Gamemode_C", { Level = 11, Money = 500000, ["Actor Gatherer"] = H.obj("ActorGatherer_C", { __isActor = false,
    Market = H.obj("Market_C", { ["Potential Staff of the Day"] = S.applicants }),
    ["AI Director"] = H.obj("AI_Director_C", { ["Staff Hired"] = S.hired }) }) })

-- The host's book screen nobody sees: its pages drawn from the GameMode, each
-- card's button bound to the screen's own handlers (UI_StaffBook_Widget @40).
local function bookScreen()
    local w = H.obj("UI_StaffBook_Widget_C", { __isActor = false, Staff_WrapBox = box(), ["Staff-Folder_WrapBox"] = box("VerticalBox") })
    w["Generate Container Page"] = function(self, page)
        self.Staff_WrapBox.kids, self["Staff-Folder_WrapBox"].kids = {}, {}
        S.pages = (S.pages or 0) + 1
        if page == 2 then
            for _, s in ipairs(S.applicants.items) do
                local c = H.obj("UI_StaffBook_HireStaff_C", { __isActor = false, Staff = s,
                    UI_Catalogue_ButtonHireStaff = H.obj("UI_Catalogue_ButtonHireStaff_C", { __isActor = false }) })
                c[P.hire] = function(card, button)      -- Hire Staff- Click button Event, through the binding
                    self["Maximum Staff Hired"] = S.places
                    if button ~= nil and #S.hired.items < S.places then
                        table.insert(S.hired.items, card.Staff)
                        for i, x in ipairs(S.applicants.items) do if x == card.Staff then table.remove(S.applicants.items, i) break end end
                    end
                end
                self.Staff_WrapBox:AddChild(c)
            end
        elseif page == 5 then
            for _, s in ipairs(S.hired.items) do
                local c = H.obj("UI_StaffBook_CounterTop_C", { __isActor = false, Staff = s,
                    UI_Catalogue_Fired = H.obj("UI_Catalogue_ButtonBuy_C", { __isActor = false }) })
                c[P.fire] = function(card, button)
                    if button == nil or S.refuseFire then return end     -- (F18 case below: the game says no)
                    for i, x in ipairs(S.hired.items) do if x == card.Staff then table.remove(S.hired.items, i) break end end
                end
                c["Set Staff Job"] = function(card, job) card.Staff[F.job] = job end
                self["Staff-Folder_WrapBox"]:AddChild(c)
            end
        end
    end
    S.probe = w
    return w
end
local function card(cls)
    return H.obj(cls, { __isActor = false, Staff = {}, Text_Name = textBlock(""), Text_AboutMe = textBlock(""),
        Text_FavoriteMovie = textBlock(""), VerticalBox_GameplayTraits = box("VerticalBox"),
        ["Unlock Toggle"] = function(self, ok, level) self.unlock = { ok, level } end })
end
for k, path in pairs({ book = P.book, cv = P.cv, folder = P.folder, trait = P.trait, sector = CP.sector, empty = CP.empty }) do
    S.cls[k] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
    H.staticObjects[path] = S.cls[k]
end
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
    Create = function(_, _, cls)
        if cls == S.cls.book then return bookScreen() end
        if cls == S.cls.cv then return card("UI_StaffBook_HireStaff_C") end
        if cls == S.cls.folder then return card("UI_StaffBook_CounterTop_C") end
        if cls == S.cls.trait then return H.obj("UI_StaffBook_Txt_GameplayTraits_C", { __isActor = false }) end
        if cls == S.cls.sector then return H.obj("UI_Calendar_Sector_C", { __isActor = false }) end
        if cls == S.cls.empty then return H.obj("UI_Calendar_EmptySlot_C", { __isActor = false }) end
    end })
for _, path in ipairs({ Staff._HOOKS.hire, Staff._HOOKS.fire, Staff._HOOKS.job, CP.hook }) do
    H.staticObjects[path] = H.obj("Function", { __isActor = false, GetAddress = function() return 0xF100 end })
end

-- The calendar: the host's has claimed reward 3; its page has an empty day and
-- a new-release day (event 1).
S.claimMap = { [3] = true }
local function row(a, claimed, onHost)
    local r = H.obj("UI_Calendar-Achievement_Slot_C", { __isActor = false, Achievement = a, Reclame = claimed,
        Money = 10000, XP = 50, ["Set Claim Button State"] = function(self) self.shown = self.Reclame end })
    if onHost then
        r[CP.claim] = function(self)             -- the row's own claim (@9166-@9640)
            if self.Reclame then return end
            S.claimMap[self.Achievement], self.Reclame = true, true
            S.gm.Money = S.gm.Money + self.Money
        end
    end
    return r
end
local function calendar(onHost)
    local rows = box("ScrollBox")
    rows.kids = { row(8, false, onHost), row(3, onHost, onHost) }
    local tasks = H.obj("UI_Calendar-Achievement_C", { __isActor = false, ScrollBox_Achievement = rows })
    local grid = box("UniformGridPanel")
    if onHost then
        local slot = function(r, c) return H.obj("UniformGridSlot", { __isActor = false, Row = r, Column = c }) end
        grid.kids = { H.obj("UI_Calendar_EmptySlot_C", { __isActor = false, Slot = slot(0, 0) }),
                      H.obj("UI_Calendar_Sector_C", { __isActor = false, Slot = slot(0, 1), ["Calender Event"] = list({ 1 }) }) }
    end
    local w = H.obj("UI_Calendar_Widget_C", { __isActor = false, Txt_date = textBlock(onHost and "1991" or "25th Spring 1990"),
        Calendar_Grid = grid, ["UI_Calendar-Achievement"] = tasks,
        ["UI_Calendar-Weather"] = H.obj("UI_Calendar-Weather_C", { __isActor = false }),
        ["Init Calendar"] = function(self) self.inits = (self.inits or 0) + 1 end })
    local m = onScreen(w, "Calendar_Machine_C", {
        ["Achievement - Check which is unlock"] = function(self) self.checked = (self.checked or 0) + 1 end,
        ["Set Season Calendar Material"] = function(self, s) self.season = s end })
    if onHost then
        m["Achievement Reclame"] = { ForEach = function(_, fn) for a, v in pairs(S.claimMap) do fn(param(a), param(v)) end end }
        tasks["ref Calendar Machine"] = m
    end
    return m, w, tasks
end
S.hostCal, S.hostCalW = calendar(true)
S.guestCal, S.guestCalW, S.guestList = calendar(false)
S.weather = H.obj("WeatherSystem_C", { Day = 5, Season = 2 })
S.hostBook = H.obj("StaffBook_C", {})
S.guestW = H.obj("UI_StaffBook_Widget_C", { __isActor = false, ["Current Widget Switcher"] = 2,
    Staff_WrapBox = box(), ["Staff-Folder_WrapBox"] = box("VerticalBox") })
S.guestBook = onScreen(S.guestW, "StaffBook_C")
S.onHost = true
UE.GetGameMode = function() return S.onHost and S.gm or nil end
UE.findFirst = function(short)
    if short == "StaffBook_C" then return S.onHost and S.hostBook or S.guestBook end
    if short == "Calendar_Machine_C" then return S.onHost and S.hostCal or S.guestCal end
    if short == "WeatherSystem_C" then return S.weather end
    return S.real.findFirst(short)
end
UE.findObject = function(path)
    if path == S.photoPath then return S.tex end
    if H.byName[path] then return H.byName[path] end
    return S.real.findObject(path)
end
require("guestinput").machineClass = function() return "StaffBook_C" end
local function asHost() S.onHost = true H.theWorld.NetDriver.ServerConnection = nil UE.beginFrame() end
local function asGuest() S.onHost = false
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false }) UE.beginFrame() end
local function act(code, x, y, z, seq)
    asHost()
    S.now = S.now + 1          -- the channel folds one guest's same action inside 0.04 s into one
    upHook(guestPC, { X = x, Y = y, Z = z }, UE.rotArg({ Pitch = seq or 0, Yaw = 0, Roll = 100 + code }))
    require("rpcchan").pump()
end
local function wire(kind)
    for i = #sentStrings, 1, -1 do if sentStrings[i]:find("|" .. kind .. "|", 1, true) then return sentStrings[i] end end
    return ""
end
local function sentAction(code)
    for i = #S.ups, 1, -1 do
        local u = S.ups[i]
        if math.floor(u.rot.Roll + 0.5) == 100 + code then return u end
    end
end
local function n(v) return math.floor((tonumber(v) or -1) + 0.5) end

-- A person in the book crosses whole: texts with the channel's own separators too.
local rec = Staff._decode(Staff._encode({ name = "Cy Moss", pay = 11000, sr = 50, sc = 75, photo = "T_UI_StaffBook_Staff-Man_03",
    traits = { 1, 4 }, job = 2, about = "Loves | old = films", movie = "Rain Woman" }, true), true)
check("a staff member's card data survives the trip: pay, skills, photo, traits, job, about, movie",
      rec.name == "Cy Moss" and rec.pay == 11000 and rec.sc == 75 and rec.photo == "T_UI_StaffBook_Staff-Man_03"
      and #rec.traits == 2 and rec.traits[2] == 4 and rec.job == 2 and rec.about == "Loves | old = films"
      and rec.movie == "Rain Woman", ("%s/%s/%s/%s"):format(tostring(rec.name), tostring(rec.pay), tostring(rec.about), tostring(rec.movie)))

-- What the guests' books need, from the host's Market and AI Director.
asHost()
sentStrings = {}
Staff.tickHost(S.now)
Cal.tickHost(S.now)
S.stf, S.cal = wire("stf"), wire("cal")
check("the host tells the guests who is in its book: the applicants, the employees, the level for the cover",
      S.stf:find("na=2", 1, true) ~= nil and S.stf:find("ne=1", 1, true) ~= nil and S.stf:find("lv=1", 1, true) ~= nil
      and S.stf:find("Ann Lee", 1, true) ~= nil and S.stf:find("Rain Woman", 1, true) ~= nil, S.stf)
check("and its calendar: the rewards the store has claimed, the year, each day's events",
      S.cal:find("c=3", 1, true) ~= nil and S.cal:find("y=1991", 1, true) ~= nil and S.cal:find("0,0,;0,1,1", 1, true) ~= nil,
      S.cal)

-- A guest hires the second applicant; the list moved under the click (it is
-- now first): the host finds them by pay and clicks their card on its own book.
sentStrings = {}
act(22, 1, 1, 15000, 11)
check("a guest's hire is the host's own card clicked: the applicant hired, gone from the list",
      #S.hired.items == 2 and #S.applicants.items == 1 and S.hired.items[2][F.pay] == 15000
      and S.probe["As Core Gamemode"] == S.gm and S.probe["Staff Book Ref"] == S.hostBook,
      ("%d hired, %d applying"):format(#S.hired.items, #S.applicants.items))
check("and the guest hears it, named", wire("stfres"):find("ok=1", 1, true) ~= nil
      and wire("stfres"):find("Bo Diaz", 1, true) ~= nil and wire("stfres"):find("k=hire", 1, true) ~= nil, wire("stfres"))
act(22, 1, 1, 15000, 11)
check("the same number again (the channel sends each twice) is not a second hire", #S.hired.items == 2,
      ("%d hired"):format(#S.hired.items))
-- No places left: the game's own refusal, by the screen's staff count.
S.places = 1
act(22, 1, 1, 12000, 12)
check("a hire the game refuses says why: the second place opens at store level 20",
      #S.hired.items == 2 and wire("stfres"):find("ok=0", 1, true) ~= nil and wire("stfres"):find("e=second", 1, true) ~= nil,
      wire("stfres"))
S.places = 2
-- F18: the game's own refusal already reached the guest (guesterrors.lua's
-- hosterr, counted by GuestErrors.spoken): the book's reply only clears the
-- guest's waiting state - one notice per refusal, not two.
do
    local GEq = require("guesterrors")
    local realSpoken, calls = GEq.spoken, 0
    GEq.spoken = function() calls = calls + 1 return calls > 1 and 1 or 0 end   -- the game speaks inside the window
    S.places = 1
    sentStrings = {}
    act(22, 1, 1, 12000, 40)
    local w = wire("stfres")
    check("a refused hire the game already explained is answered quietly (one notice, not two)",
          w:find("ok=0", 1, true) ~= nil and w:find("q=1", 1, true) ~= nil and w:find("e=", 1, true) == nil, w)
    GEq.spoken = realSpoken
    S.places = 2
end
-- A job, then a fire, on the employees' page.
act(22, 4, 1, 11000, 13)
check("a guest's job change is the card's own Set Staff Job on the host", S.hired.items[1][F.job] == 2
      and wire("stfres"):find("ok=1", 1, true) ~= nil, tostring(S.hired.items[1][F.job]))
act(22, 2, 2, 15000, 14)
check("a guest letting someone go is the card's own fire button on the host",
      #S.hired.items == 1 and S.hired.items[1][F.pay] == 11000 and wire("stfres"):find("ok=1", 1, true) ~= nil,
      ("%d hired; %s"):format(#S.hired.items, wire("stfres")))
-- F18 on a path nobody traced: any refusal told after a guest window in
-- which the game spoke to that guest is quiet (staffbook.lua gameSpoke).
do
    local GEq = require("guesterrors")
    local realSpoken, calls = GEq.spoken, 0
    GEq.spoken = function() calls = calls + 1 return calls > 1 and 1 or 0 end   -- the game speaks inside the window
    S.refuseFire = true
    sentStrings = {}
    act(22, 2, 1, 11000, 43)
    local w = wire("stfres")
    check("a refused let-go the game already explained is answered quietly (any window, not just the traced ones)",
          #S.hired.items == 1 and w:find("ok=0", 1, true) ~= nil and w:find("q=1", 1, true) ~= nil, w)
    GEq.spoken = function() return 0 end
    sentStrings = {}
    act(22, 2, 1, 11000, 44)
    w = wire("stfres")
    check("...and one the game said nothing about keeps the mod's own line", w:find("ok=0", 1, true) ~= nil
          and w:find("q=1", 1, true) == nil and w:find("in the store", 1, true) ~= nil, w)
    S.refuseFire = nil
    GEq.spoken = realSpoken
end

-- The guest's book, drawn from the host's lists with the game's own cards.
asGuest()
if S.stf ~= "" then downHook(guestPC, S.stf) end
require("rpcchan").pump()
S.now = S.now + 1
Staff.tickGuest(S.now)
S.box = S.guestW.Staff_WrapBox
S.c1 = S.box.kids[1]
check("a guest's applicants page shows the host's applicants: pay and skills in the card before it is shown",
      #S.box.kids == 2 and S.c1.Staff[F.pay] == 12000 and S.c1.Staff[F.sr] == 30 and S.c1.Staff[F.photo] == S.tex,
      ("%d card(s)"):format(#S.box.kids))
check("then the name, the traits (the game's own trait lines) and the cover by the store's level",
      S.c1.Text_Name.text == "Ann Lee" and #S.c1.VerticalBox_GameplayTraits.kids == 2
      and S.c1.VerticalBox_GameplayTraits.kids[1]["Gameplay traits"] == 2 and S.c1.unlock and S.c1.unlock[1] == true
      and S.c1.unlock[2] == 6, ("%s, %d trait(s)"):format(tostring(S.c1.Text_Name.text), #S.c1.VerticalBox_GameplayTraits.kids))
S.guestW["Current Widget Switcher"] = 5
S.now = S.now + 1
Staff.tickGuest(S.now)
S.folder = S.guestW["Staff-Folder_WrapBox"]
S.f1 = S.folder.kids[1]
check("the employees page: job, about me and favourite movie",
      #S.folder.kids == 1 and S.f1.Staff[F.job] == 1 and S.f1.Text_AboutMe.text == "Loves | old = films"
      and S.f1.Text_FavoriteMovie.text == "Rain Woman", ("%d card(s)"):format(#S.folder.kids))
S.folder.kids = {}                         -- the guest's game empties the boxes on every tab switch
S.now = S.now + 1
Staff.tickGuest(S.now)
check("drawn again after the guest's own game empties the page", #S.folder.kids == 1, ("%d card(s)"):format(#S.folder.kids))
-- Clicks on the guest's cards: what, where, and the pay to check it by.
S.ups = {}
H.hooks[Staff._HOOKS.hire](param(S.box.kids[2]), param(H.obj("Button", { __isActor = false })))
Staff.tickGuest(S.now)
S.sent = sentAction(22)
check("a Hire on a guest's card is sent to the host: hire, second card, its pay",
      S.sent ~= nil and n(S.sent.loc.X) == 1 and n(S.sent.loc.Y) == 2 and n(S.sent.loc.Z) == 15000,
      S.sent and ("%s %s %s"):format(tostring(S.sent.loc.X), tostring(S.sent.loc.Y), tostring(S.sent.loc.Z)) or "nothing sent")
downHook(guestPC, P2P.encode("stfres", { ok = "1", t = "Bo Diaz is hired.", k = "hire" }))
require("rpcchan").pump()
S.ups = {}
H.hooks[Staff._HOOKS.job](param(S.folder.kids[1]), param(2))
Staff.tickGuest(S.now)
S.sent = sentAction(22)
check("a guest's job radio goes to the host as that job, for that employee",
      S.sent ~= nil and n(S.sent.loc.X) == 4 and n(S.sent.loc.Y) == 1 and n(S.sent.loc.Z) == 11000,
      S.sent and tostring(S.sent.loc.X) or "nothing sent")
S.notes = {}
downHook(guestPC, P2P.encode("stfres", { ok = "0", t = "x", e = "second" }))
require("rpcchan").pump()
check("a refused hire is told in the game's words, with the level", S.notes[1] ~= nil and S.notes[1].err == true
      and S.notes[1].text:find("20", 1, true) ~= nil, S.notes[1] and S.notes[1].text or "nothing shown")

-- The calendar: a guest claims reward 8, the host's own row pays the store.
asHost()
sentStrings = {}
S.money = S.gm.Money
act(23, 8, 0, 0, 21)
check("a guest's reward is claimed by the host's own row: the store paid, the save marked",
      S.claimMap[8] == true and S.gm.Money == S.money + 10000 and wire("calres"):find("ok=1", 1, true) ~= nil,
      wire("calres"))
act(23, 8, 0, 0, 21)
act(23, 3, 0, 0, 22)
check("never twice: not the same number again, not a reward the store already claimed",
      S.gm.Money == S.money + 10000 and wire("calres"):find("ok=0", 1, true) ~= nil, wire("calres"))

-- The guest's calendar: started like the host's, the host's page and claims on it.
asGuest()
if S.cal ~= "" then downHook(guestPC, S.cal) end
require("rpcchan").pump()
S.now = S.now + 2
Cal.tickGuest(S.now)
S.rows = S.guestList.ScrollBox_Achievement.kids
S.grid = S.guestCalW.Calendar_Grid.kids
check("a guest's calendar is started with its own weather actor, as the host's is",
      S.guestCal["Save Load"] == true and S.guestCal["Weather Actor ref"] == S.weather and S.guestCalW["Calendar Ref"] == S.guestCal
      and S.guestCalW.inits == 1 and S.guestCal.checked == 1 and S.guestCal.season == 2,
      ("inits %s, checked %s"):format(tostring(S.guestCalW.inits), tostring(S.guestCal.checked)))
check("its page is the host's: the year, and each day with the game's own cell",
      S.guestCalW.Txt_date.text == "1991" and #S.grid == 2 and S.grid[2].__class == "UI_Calendar_Sector_C"
      and S.grid[2]["Calender Event"] and S.grid[2]["Calender Event"][1] == 1 and S.grid[2].at[2] == 1,
      ("%s, %d cell(s)"):format(tostring(S.guestCalW.Txt_date.text), #S.grid))
check("the store's claimed reward shows claimed on the guest's list, the rest as the guest's Steam says",
      S.rows[2].Reclame == true and S.rows[2].shown == true and S.rows[1].Reclame == false,
      ("3: %s, 8: %s"):format(tostring(S.rows[2].Reclame), tostring(S.rows[1].Reclame)))
S.ups = {}
H.hooks[CP.hook](param(S.rows[1]))
Cal.tickGuest(S.now)
S.sent = sentAction(23)
check("a Claim on a guest's row goes to the host as that reward", S.sent ~= nil and n(S.sent.loc.X) == 8,
      S.sent and tostring(S.sent.loc.X) or "nothing sent")
downHook(guestPC, P2P.encode("calres", { ok = "1", t = "Claimed: $100 and 50 XP for the store." }))
require("rpcchan").pump()
S.now = S.now + 2
Cal.tickGuest(S.now)
check("and once the host says so, it shows claimed", S.rows[1].Reclame == true and S.rows[1].shown == true,
      tostring(S.rows[1].Reclame))

-- Leave everything as it was.
for _, path in ipairs({ P.book, P.cv, P.folder, P.trait, CP.sector, CP.empty, Staff._HOOKS.hire, Staff._HOOKS.fire,
                        Staff._HOOKS.job, CP.hook }) do H.staticObjects[path] = nil end
H.staticObjects["/Script/UMG.Default__WidgetBlueprintLibrary"] = S.real.lib
Staff.reset()
Cal.reset()
require("guestinput").machineClass, require("hud").notice = S.real.machine, S.real.notice
UE.findFirst, UE.findObject, UE.GetGameMode, os.clock = S.real.findFirst, S.real.findObject, S.real.gm, S.real.clock
hostPC.ServerSetSpectatorLocation = S.real.send
guestPC.Pawn, guestPC.GetAddress, hostPC.GetAddress = S.real.guestPawn, S.real.guestAddr, S.real.hostAddr
hostPC.Pawn, hostPC.PlayerCameraManager, guestPC.PlayerCameraManager = S.real.hostPawn, S.real.hostCam, S.real.guestCam
asHost()
end

do
print("\n-- the repair desk and the console rental on a guest --")
-- REQUESTED (16 Oct 2026): the repair desk's minigame and the console rental for
-- guests. A tape's Error is not replicated, so a guest's desk never took a
-- broken tape; the guest's desk now plays the repair and the host mends the
-- real tape. The console rental's state reaches the guest's copies.
local Repairs = require("repairs")
local R = { ups = {}, real = {}, notes = {}, onHost = true }
local upHook = H.hooks["/Script/Engine.PlayerController:ServerSetSpectatorLocation"]
local downHook = H.hooks["/Script/Engine.PlayerController:ClientMessage"]
R.CART = "/Game/VideoStore/asset/prop/vhs/Cartridge_Base.Cartridge_Base_C"
R.END = "/Game/VideoStore/asset/prop/RepairStation/RepairStation.RepairStation_C:Repair cartridge End"
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local guestPC = nil
for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
    if pc ~= hostPC and pc.Player ~= nil and pc.IsValid(pc) then guestPC = pc break end
end
R.real.findFirst, R.real.findAll, R.real.gm, R.real.clock = UE.findFirst, UE.findAll, UE.GetGameMode, os.clock
R.real.send, R.real.notice = hostPC.ServerSetSpectatorLocation, require("hud").notice
R.real.guestPawn, R.real.guestAddr, R.real.hostAddr = guestPC.Pawn, guestPC.GetAddress, hostPC.GetAddress
R.real.hostPawn = hostPC.Pawn
R.now = R.real.clock() + 11000
os.clock = function() return R.now end
hostPC.ServerSetSpectatorLocation = function(_, l, r) R.ups[#R.ups + 1] = { loc = l, rot = r } end
require("hud").notice = function(text, isError) R.notes[#R.notes + 1] = { text = text, err = isError } end
require("native")._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() return 0 end,
    rt_redirect_end = function() return 2 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
local function param(v) return { get = function() return v end } end
local function onHost(yes)
    R.onHost = yes
    H.theWorld.NetDriver.ServerConnection = (not yes) and H.obj("NetConnection", { __isActor = false }) or nil
    UE.beginFrame()
end
R.cartClass = H.obj("BlueprintGeneratedClass", { __isActor = false })
H.staticObjects[R.CART] = R.cartClass
H.staticObjects[R.END] = H.obj("Function", { __isActor = false, GetAddress = function() return 0xA240 end })
local function tape(err, addr)
    local t = H.obj("Cartridge-Tape_VHS_C", { Error = err,
        ["Product Structure"] = { BaseStructure_2_FBB12C464AE570CAFD12ED8506160683 = {
            BoxData_25_B5A798DA4F509BDCCF4B189171C1DA10 = { ProductName_14_055828B1436E5AD27BFA95AF181099DE = FName("NIGHT DRIVE") } } },
        ["Set Error"] = function(self, _, e) self.Error = e end,
        ["Toggle Broken Sticker"] = function(self, v) self.sticker = v end })
    t.IsA = function(_, c) return c == R.cartClass end
    t.GetAddress = function() return addr end
    return t
end
R.hostTape = tape(5, 0xA100)
R.guestTape = tape(0, 0xA200)
guestPC.GetAddress = guestPC.GetAddress or function() return 0xF310 end
hostPC.GetAddress = hostPC.GetAddress or function() return 0xF410 end
-- The host's copy of the guest's pawn holds the broken tape.
guestPC.Pawn = H.obj("Player_Character_C", { GetAddress = function() return 0xF210 end, ["Object Hold"] = R.hostTape,
    K2_GetActorLocation = function() return { X = 2400, Y = -1700, Z = 92 } end })
-- The guest's own pawn: the tape in its hand socket, Object Hold empty (no HUD stand-in).
R.socket = H.obj("SceneComponent", { __isActor = false,
    GetNumChildrenComponents = function() return R.inHand and 1 or 0 end,
    GetChildComponent = function() return { GetOwner = function() return R.inHand end } end })
R.inHand = R.guestTape
hostPC.Pawn = H.obj("Player_Character_C", { GetAddress = function() return 0xF510 end, ["AttachObject Socket"] = R.socket,
    ["Set Object Hold"] = function(self, o) self["Object Hold"] = o end })
R.gm = H.obj("Core_Gamemode_C", { Money = 100000, Level = 22,
    ["Change XP"] = function(self, xp) self.xp = (self.xp or 0) + xp end })
R.slot = H.obj("RepairStation-Shelve_Container_C", { __isActor = false })
R.guestDesk = H.obj("RepairStation_C", { ["In Machine Mode"] = false, ["RepairStation-Shelve_Container"] = R.slot,
    ["Destroy The Video Tape Repair Detail"] = function(self) self.destroyed = true end,
    ["Pickup The Container"] = function(self) self.picked = true R.slot["Object owning of this container"] = nil end })
R.hostDesk = H.obj("RepairStation_C", {})
-- The console rental: slot 2 holds a console; one console waiting for its scan.
local function container(owned) return H.obj("ConsoleRental_Container_C", { __isActor = false,
    ["Object owning of this container"] = owned }) end
local function station(host)
    local w = H.obj("UI_ConsoleRent-Monitor_C", { __isActor = false,
        DIV_Progression = H.obj("Overlay", { __isActor = false, IsVisible = function() return true end }),
        ["Toggle Progression Bar"] = function(self, b) self.bar = b end,
        ["Set Progression"] = function(self, p) self.progress = p end })
    local s = H.obj("ConsoleRental_Station_C", { Bought = true, ["Current Monitor Step"] = host and 1 or 0,
        ["Current Error Frame"] = 0, ["Scanning Progression"] = host and 0.45 or 0,
        Monitor_Widget = H.obj("WidgetComponent", { __isActor = false, GetUserWidgetObject = function() return w end }),
        ["Status For Monitor"] = function(self, step, force, frame) self.monitor = { step, force, frame } end,
        ["Set A Container Light"] = function(self, c, on) self.lights = self.lights or {} self.lights[c] = on end })
    for i = 0, 7 do s["ConsoleRental_Container" .. i] = container(host and i == 2 and R.hostTape or nil) end
    s.widget = w
    return s
end
R.hostStation, R.guestStation = station(true), station(false)
local function console(x, state) return H.obj("ConsoleRental_Console-Base_C", { State = state, ["is Broken"] = false,
    K2_GetActorLocation = function() return { X = x, Y = -2900, Z = 95 } end }) end
R.hostConsole, R.guestConsole = console(1500, 2), console(1500.4, 0)
UE.GetGameMode = function() return R.onHost and R.gm or nil end
UE.findFirst = function(short)
    if short == "RepairStation_C" then return R.onHost and R.hostDesk or R.guestDesk end
    if short == "ConsoleRental_Station_C" then return R.onHost and R.hostStation or R.guestStation end
    return R.real.findFirst(short)
end
UE.findAll = function(short)
    if short == "ConsoleRental_Console-Base_C" then return { R.onHost and R.hostConsole or R.guestConsole } end
    return R.real.findAll(short)
end
local function lastSent(kind)
    for i = #sentStrings, 1, -1 do if sentStrings[i]:find("|" .. kind .. "|", 1, true) then return sentStrings[i] end end
    return nil
end

-- The host says what state the tape in the guest's hand is in.
Repairs.reset()
onHost(true)
sentStrings = {}
Repairs.tickHost(R.now)
R.held = lastSent("rph")
check("the host tells a guest the tape in its hand is broken (a tape's Error is not replicated)",
      R.held ~= nil and R.held:find("e=5", 1, true) ~= nil and R.held:find("NIGHT DRIVE", 1, true) ~= nil, tostring(R.held))
R.crs = lastSent("crs")
check("and the console rental as the host has it: the monitor, the slot lights, each console",
      R.crs ~= nil and R.crs:find("s=1", 1, true) ~= nil and R.crs:find("l=00100000", 1, true) ~= nil
      and R.crs:find(",2,0", 1, true) ~= nil, tostring(R.crs))

-- The guest's copy of that tape is broken now, and in the pawn's Object Hold for its desk.
onHost(false)
if R.held then downHook(guestPC, R.held) end
if R.crs then downHook(guestPC, R.crs) end
require("rpcchan").pump()
R.now = R.now + 1
Repairs.tickGuest(R.now)
check("so the guest's own desk takes it: its copy is broken, and in the pawn's Object Hold",
      R.guestTape.Error == 5 and hostPC.Pawn["Object Hold"] == R.guestTape,
      ("error %s, hold %s"):format(tostring(R.guestTape.Error), tostring(hostPC.Pawn["Object Hold"])))
check("the guest's station shows the host's monitor, scan bar and slot lights",
      R.guestStation.monitor ~= nil and R.guestStation.monitor[1] == 1 and R.guestStation.monitor[2] == true
      and R.guestStation.widget.bar == true and math.abs((R.guestStation.widget.progress or 0) - 0.45) < 0.001
      and R.guestStation.lights ~= nil and R.guestStation.lights[R.guestStation.ConsoleRental_Container2] == true
      and R.guestStation.lights[R.guestStation.ConsoleRental_Container0] == false, "not as the host's")
check("a console waiting for its scan is one the guest's own slot and mat refuse (State 1)",
      R.guestConsole.State == 1, tostring(R.guestConsole.State))
-- A scanned one (the host's State 0) too: the guest's own shelf would take
-- it at the same click as the host's (measured), and they would hold it apart.
R.guestConsole.State = 0
R.crsWire = R.crs and R.crs:gsub(",2,0", ",0,0") or nil
if R.crsWire then downHook(guestPC, R.crsWire) end
require("rpcchan").pump()
R.now = R.now + 1
Repairs.tickGuest(R.now)
check("and so is a scanned one: the guest's copies are never ones its own shelf or mat would take",
      R.guestConsole.State == 1, tostring(R.guestConsole.State))
-- MEASURED (16 Oct 2026): a guest's console copy turned its own physics on 20 s
-- after it appeared, and its mesh stayed at the delivery spot.
R.guestConsole.Mesh = H.obj("StaticMeshComponent", { __isActor = false,
    K2_GetComponentLocation = function() return { X = 2240, Y = -2742, Z = -30 } end })
R.guestConsole["Toggle Simulate Physic"] = function(self, on) self.physics = on end
R.guestConsole.K2_SetActorLocationAndRotation = function(self, at) self.movedTo = at end
R.now = R.now + 1
Repairs.tickGuest(R.now)
check("a console copy whose mesh has left it is put back: physics off, where the host's is",
      R.guestConsole.physics == false and R.guestConsole.movedTo ~= nil and math.abs(R.guestConsole.movedTo.X - 1500) < 1,
      ("physics %s, moved %s"):format(tostring(R.guestConsole.physics), tostring(R.guestConsole.movedTo)))

-- The case a customer renting a console has put on the counter is a plain
-- Actor: the host has the engine send it, and says where its lid is.
R.case = function(roll)
    return H.obj("ConsoleRent-Case_C", { bReplicates = false,
        ["Case Top"] = H.obj("StaticMeshComponent", { __isActor = false,
            RelativeRotation = { Pitch = 0, Yaw = 0, Roll = roll },
            K2_SetRelativeRotation = function(self, r) self.RelativeRotation = { Pitch = 0, Yaw = 0, Roll = UE.field(r, "Roll") } end }),
        GetLocalRole = function() return UE.ROLE_AUTHORITY end,
        SetReplicates = function(self, on) self.bReplicates = on end,
        SetReplicateMovement = function(self, on) self.bReplicateMovement = on end,
        FlushNetDormancy = function() end,
        K2_GetActorLocation = function() return { X = 1650, Y = -1308, Z = 93 } end })
end
R.hostCase, R.guestCase, R.findAll0 = R.case(-80), R.case(0), UE.findAll
-- Every customer carries one of its own too, hidden: a child actor, built on every machine.
-- MEASURED: one not yet linked to its customer when it appears, so GetParentActor
-- cannot tell them apart. The help desk's own "Case Slot" can.
R.childCase = R.case(0)
R.childCase.K2_GetActorLocation = function() return { X = 995, Y = -1564, Z = 49 } end   -- at a customer's side
R.gm["Actor Gatherer"] = H.obj("ActorGatherer_C", { NeedHelp = H.obj("NeedHelp_C", { ["Case Slot"] = R.hostCase }) })
UE.findAll = function(short)
    if short == "ConsoleRent-Case_C" then return { R.childCase, R.onHost and R.hostCase or R.guestCase } end
    return R.findAll0(short)
end
onHost(true)
sentStrings = {}
R.now = R.now + 1
Repairs.tickHost(R.now)
R.crsCase = lastSent("crs")
check("the host has the engine send a customer's console case, and says where its lid is",
      R.hostCase.bReplicates == true and R.crsCase ~= nil and R.crsCase:find("k=1", 1, true) ~= nil
      and R.crsCase:find("1650.0,-1308.0,93.0,-80", 1, true) ~= nil,
      ("replicates %s, %s"):format(tostring(R.hostCase.bReplicates), tostring(R.crsCase)))
check("but not the case each customer carries (a child actor: every machine has its own)",
      R.childCase.bReplicates == false, tostring(R.childCase.bReplicates))
onHost(false)
if R.crsCase then downHook(guestPC, R.crsCase) end
require("rpcchan").pump()
R.now = R.now + 1
Repairs.tickGuest(R.now)
check("and the guest's copy opens as the host's is",
      math.abs((R.guestCase["Case Top"].RelativeRotation.Roll or 0) + 80) < 0.5,
      tostring(R.guestCase["Case Top"].RelativeRotation.Roll))
UE.findAll = R.findAll0

-- A click on a screen machine stays on the guest's screen even with something
-- in hand (on the host, the look-at would then be where it goes down).
R.ups = {}
hostPC.Pawn["ref Object Look At"] = H.obj("RepairStation_C", { ["Hide Cursor Interface while Using"] = true })
require("guestinput")._onPress(1)
check("a guest's click on a screen machine is not sent to the host", #R.ups == 0, ("%d sent"):format(#R.ups))
hostPC.Pawn["ref Object Look At"] = nil

-- The guest's desk finishes the repair: the host hears it and mends the real tape.
R.slot["Object owning of this container"] = R.guestTape
H.hooks[R.END](param(R.guestDesk))
R.guestTape.Error = 1                                     -- the desk's own end did that (@582)
R.ups = {}
R.now = R.now + 1
Repairs.tickGuest(R.now)
R.up = nil
for _, u in ipairs(R.ups) do if math.floor((u.rot.Roll or 0) + 0.5) == 124 then R.up = u end end
check("a repair finished on the guest's desk goes to the host (action 24)", R.up ~= nil, ("%d sent"):format(#R.ups))
onHost(true)
sentStrings = {}
if R.up then
    R.now = R.now + 1
    upHook(guestPC, R.up.loc, R.up.rot)
    require("rpcchan").pump()
end
check("the host mends the real tape in that guest's hand: Error 1, the sticker off, 2 XP",
      R.hostTape.Error == 1 and R.hostTape.sticker == false and R.gm.xp == 2,
      ("error %s, sticker %s, xp %s"):format(tostring(R.hostTape.Error), tostring(R.hostTape.sticker), tostring(R.gm.xp)))
check("and tells the guest", (lastSent("rpres") or ""):find("ok=1", 1, true) ~= nil, tostring(lastSent("rpres")))
if R.up then
    R.now = R.now + 1
    upHook(guestPC, R.up.loc, R.up.rot)
    require("rpcchan").pump()
end
check("the same repair number again does nothing more", R.gm.xp == 2, tostring(R.gm.xp))

-- An old "broken" from the host does not break the tape the guest just fixed.
onHost(false)
downHook(guestPC, require("steamp2p").encode("rph", { e = "5", p = "NIGHT DRIVE" }))
require("rpcchan").pump()
R.now = R.now + 1
Repairs.tickGuest(R.now)
check("a tape the guest just fixed is not broken again by an old word from the host", R.guestTape.Error == 1,
      tostring(R.guestTape.Error))

-- Leaving the desk mid-repair: the tape goes back in the hand, as the host has it.
R.slot["Object owning of this container"] = R.guestTape
R.guestDesk["In Machine Mode"] = true
R.now = R.now + 1
Repairs.tickGuest(R.now)
R.guestDesk["In Machine Mode"] = false
R.now = R.now + 1
Repairs.tickGuest(R.now)
R.now = R.now + 1
Repairs.tickGuest(R.now)
check("leaving the desk mid-repair puts the tape back in the guest's hands (it never left them on the host)",
      R.guestDesk.destroyed == true and R.guestDesk.picked == true, "left on the desk")

-- A customer's request zone noted player 0 (the host) when it appeared; for a
-- guest's press it notes the guest, then gets the host back.
onHost(true)
R.hostPawnObj = H.obj("Player_Character_C", { GetAddress = function() return 0xF610 end })
R.zone = H.obj("Request-QuestZone_ConsoleRental_C", { ["ref Player Character"] = R.hostPawnObj,
    K2_GetActorLocation = function() return { X = 2450, Y = -1650, Z = 95 } end })
R.realAll2 = UE.findAll
UE.findAll = function(short)
    if short == "Request-QuestZone_C" then return { R.zone } end
    return R.realAll2(short)
end
guestPC.Pawn["Look At Test"] = function(self) R.seenRef = R.zone["ref Player Character"] end
guestPC.Pawn["InpActEvt_Input_Secondary-Trigger_K2Node_EnhancedInputActionEvent_23"] = function() end
R.now = R.now + 1
-- (A guest the host has heard nothing from yet: see the popcorn section.)
require("rpcchan")._forgetActions()
upHook(guestPC, { X = 2400, Y = -1700, Z = 150 }, UE.rotArg({ Pitch = 0, Yaw = 0, Roll = 102 }))
require("rpcchan").pump()
check("a customer's request zone takes what the guest hands over from the guest, during its press",
      R.seenRef == guestPC.Pawn, tostring(R.seenRef))
-- The host's OWN pawn, whoever the zone had noted before: a request a guest
-- said yes to noted that guest when it was made (MEASURED, 17 Nov 2026), and
-- the host's own click was then checked against the guest's hands.
UE.beginFrame()
check("and has the host's own pawn after it", UE.valid(UE.GetPawn()) and R.zone["ref Player Character"] == UE.GetPawn(),
      tostring(R.zone["ref Player Character"]))
R.zone["ref Player Character"] = guestPC.Pawn          -- made inside that guest's replayed "Sure!"
local given = require("guestinput")._zonesToHost()
check("a request a guest said yes to is the host's to hand things to as well",
      given == 1 and R.zone["ref Player Character"] == UE.GetPawn(), ("%s given"):format(tostring(given)))
UE.findAll = R.realAll2

-- Leave everything as it was.
H.staticObjects[R.CART], H.staticObjects[R.END] = nil, nil
Repairs.reset()
require("hud").notice = R.real.notice
UE.findFirst, UE.findAll, UE.GetGameMode, os.clock = R.real.findFirst, R.real.findAll, R.real.gm, R.real.clock
hostPC.ServerSetSpectatorLocation = R.real.send
guestPC.Pawn, guestPC.GetAddress, hostPC.GetAddress = R.real.guestPawn, R.real.guestAddr, R.real.hostAddr
hostPC.Pawn = R.real.hostPawn
onHost(true)
end

print("\n-- choosing your character: made on the character screen, kept, worn everywhere --")
-- REQUESTED (16 Oct 2026): "can we give people the option to choose their
-- character", then "show all possible characters". A guest's choice crosses to
-- the host as a few FNames over ServerNotifyLoadedWorld (character.lua says why).
local Character = require("character")
local Creator = require("creator")
local Bodies5 = require("bodies")
local FILE = "RewindTogether.character-smoke.txt"
Character._setFile(FILE)
local realFindAll, realFindObject = UE.findAll, UE.findObject
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local guestPC = nil
for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
    if pc ~= hostPC and pc.Player ~= nil and pc.IsValid(pc) then guestPC = pc break end
end

-- The model: the game's 14 named regulars, every body's own clothes, the
-- look made by each mesh's slots BY NAME.
local presets = Creator.presets()
check("the character screen offers the game's 14 named regulars", #presets == 14,
      ("%d: %s"):format(#presets, presets[1] and presets[1].name or "-"))
local function material(path)
    local m = H.obj("MaterialInstanceConstant", { __isActor = false })
    m.GetFullName = function() return "MaterialInstanceConstant " .. path end    -- H.obj sets its own
    return m
end
local function slotsArray(names)
    return { ForEach = function(_, fn)
        for i, n in ipairs(names) do
            fn(i, { get = function() return { MaterialSlotName = FName(n),
                MaterialInterface = material("/Game/T/MI_" .. n .. ".MI_" .. n) } end })
        end
    end }
end
local bodyNames = { "Skin", "ClothTop", "ClothBottom", "ClothShoes", "Hair", "Mouth", "EyeL", "EyeR" }
local function staticMesh()
    local slots = { "ClothTop", "Hair" }
    local o = H.obj("StaticMesh", { __isActor = false,
        GetMaterialIndex = function(_, n) for i, x in ipairs(slots) do if x == n:ToString() then return i - 1 end end return -1 end,
        GetMaterial = function(_, i)
            if i >= #slots then return nil end
            return material("/Game/T/MI_Head" .. i .. ".MI_Head" .. i)
        end })
    return o
end
UE.findObject = function(path)
    if path:find("/SK_CHA_") then
        return H.obj("SkeletalMesh", { __isActor = false, Materials = slotsArray(bodyNames) })
    end
    if path:find("/mesh/hair/") or path:find("_Hair_") or path:find("Glasses") or path:find("Hat") then
        return staticMesh()
    end
    return realFindObject(path)
end
local realClassName = UE.ClassNameOf
UE.ClassNameOf = function(o)
    if type(o) == "table" and o.__class then return o.__class end
    return realClassName(o)
end
local dorothy = presets[1]
local look = Creator.compose(Creator.copy(dorothy.spec))
check("a regular's look: her body, her own clothes untinted, her hair colour on the brows",
      look ~= nil and look.m:find("SK_CHA_F_01") ~= nil and look.s1:find("NPC_Punk_Shirt_01_bc") ~= nil
      and look.s1:find("1.000,1.000,1.000", 1, true) ~= nil and look.s4:find("MI_CHA_Hair_Purple") ~= nil
      and look.cs == "0.900", look and ("m %s | s1 %s | s4 %s | cs %s"):format(look.m, look.s1, look.s4, look.cs) or "no look")
check("and her hair, its own materials slot by slot, the hair part in her colour",
      look ~= nil and (look.hm or ""):find("MI_Head0", 1, true) ~= nil and (look.hm or ""):find("MI_CHA_Hair_Purple", 1, true) ~= nil,
      look and tostring(look.hm) or "no look")
local spec = Creator.copy(dorothy.spec)
Creator.step(spec, "body", 1)
local fits = true
for _, row in ipairs({ "top", "bottom", "shoes", "hair" }) do
    local ok = false
    for _, v in ipairs(Creator.choices(spec, row)) do if v == spec[row] then ok = true end end
    fits = fits and ok
end
check("a new body keeps only what fits it (the clothes are made per body)", fits and spec.body ~= dorothy.spec.body,
      ("body %s"):format(tostring(spec.body)))
local randomOk = true
for _ = 1, 20 do
    local r = Creator.random()
    local l = Creator.compose(r)
    randomOk = randomOk and l ~= nil and (l.s1 or ""):match("^[^|]*|[^|]+|") ~= nil and Bodies5.isLook(l)
end
check("RANDOM makes characters the way the game makes passers-by - every one wearable", randomOk,
      "a random one would not dress")
local fields = Creator.toFields(spec)
local back = Creator.fromFields(fields)
check("the choices are kept with the look, and come back the same", back ~= nil and back.body == spec.body
      and back.top == spec.top and back.height == spec.height, back and back.body or "nil")
UE.ClassNameOf = realClassName

-- A guest makes one: kept, and sent to the host as a few names.
local savedCam = hostPC.PlayerCameraManager
local names = {}
local savedNotify = hostPC.ServerNotifyLoadedWorld
hostPC.ServerNotifyLoadedWorld = function(_, n) names[#names + 1] = n:ToString() end
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE.beginFrame()
Character._wear(look, Creator.copy(dorothy.spec))
local fromFile, specFromFile = Character._load()
check("DONE: the look and its choices are kept in a file for every game",
      fromFile ~= nil and fromFile.m == look.m and fromFile.s1 == look.s1 and specFromFile ~= nil
      and specFromFile.top == dorothy.spec.top, fromFile and ("file m=%s"):format(tostring(fromFile.m)) or "nothing saved")
check("and goes to the host as a few names, each short enough for one",
      #names >= 2 and names[1]:sub(1, 5) == "RTLK:" and #names[1] <= 1023,
      ("%d name(s), first %d chars"):format(#names, names[1] and #names[1] or 0))

-- The host puts them together and dresses that guest in it.
H.theWorld.NetDriver.ServerConnection = nil
guestPC.PlayerState = H.obj("PlayerState", { __isActor = false, PlayerId = 261 })
local hook = H.hooks["/Script/Engine.PlayerController:ServerNotifyLoadedWorld"]
UE.beginFrame()
for i = #names, 1, -1 do       -- in any order
    hook({ get = function() return guestPC end }, { get = function() return FName(names[i]) end })
end
Character.tick(os.clock())
local worn = Bodies5.lookOf(261)
check("the host puts the pieces together and that guest looks so to everyone",
      worn ~= nil and worn.m == look.m and worn.s1 == look.s1, worn and tostring(worn.m) or "no look for them")
hook({ get = function() return guestPC end }, { get = function() return FName("/Game/Maps/L_Player_Store_01") end })
Character.tick(os.clock())
check("a real ServerNotifyLoadedWorld is left alone", #Character._inbox() == 0, "queued")

-- One character per store. REQUESTED (16 Oct 2026): "i want it to save the
-- character i make per save".
do
    local S = { file = "RewindTogether.character-stores-smoke.txt", realGM = UE.GetGameMode }
    Character._setFile(S.file)
    os.remove(S.file)
    -- A 1.8.0 file: one look, for every game.
    local fh = io.open(S.file, "w")
    fh:write("asked=1\n")
    for k, v in pairs(look) do fh:write(k, "=", v, "\n") end
    for k, v in pairs(Creator.toFields(dorothy.spec)) do fh:write(k, "=", v, "\n") end
    fh:close()
    S.look2 = {}
    for k, v in pairs(look) do S.look2[k] = v end
    S.look2.m = look.m .. "_other"
    Character.reset()
    Character._reload()
    Character._enter("0000000a", "save 1")
    S.store, S.worn, S.asked = Character._now()
    check("a 1.8.0 character: the first time in a store it is worn while the screen asks",
          S.store == "0000000a" and S.worn ~= nil and S.worn.m == look.m and S.asked == false,
          ("store %s, worn %s, asked %s"):format(tostring(S.store), S.worn and S.worn.m or "nothing", tostring(S.asked)))
    Character._wear(S.look2, Creator.copy(dorothy.spec))
    Character._enter("0000000b", "save 2")
    S.store, S.worn, S.asked = Character._now()
    check("a second store, the first time: the character made last is worn while the screen asks",
          S.worn ~= nil and S.worn.m == S.look2.m and S.asked == false, S.worn and S.worn.m or "nothing")
    Character._wear(look, Creator.copy(dorothy.spec))
    Character._enter("0000000a", "save 1")
    S.store, S.worn, S.asked = Character._now()
    check("back in the first store: its own character, and no screen", S.worn ~= nil and S.worn.m == S.look2.m
          and S.asked == true, S.worn and S.worn.m or "nothing")
    Character.reset()
    Character._reload()
    Character._enter("0000000b", "save 2")
    S.store, S.worn, S.asked = Character._now()
    check("each store's character is in the file: the second store's own after a restart",
          S.worn ~= nil and S.worn.m == look.m and S.asked == true, S.worn and S.worn.m or "nothing")
    S.text = ""
    fh = io.open(S.file, "r")
    if fh then S.text = fh:read("a") fh:close() end
    check("the file keeps a section per store, named by its key", S.text:find("[store 0000000a]", 1, true) ~= nil
          and S.text:find("[store 0000000b]", 1, true) ~= nil and S.text:find("label=save 2", 1, true) ~= nil, S.text:sub(1, 200))
    check("a store's key is the same every time, 8 hex digits", Character._keyOf("id/Player_Save1") ==
          Character._keyOf("id/Player_Save1") and Character._keyOf("id/Player_Save1"):match("^%x%x%x%x%x%x%x%x$") ~= nil
          and Character._keyOf("id/Player_Save1") ~= Character._keyOf("id/Player_Save2"), Character._keyOf("id/Player_Save1"))

    -- The host works out its store from the GameMode's save slot and tells its guests.
    S.gm = H.obj("Core_Gamemode_C", { ["Save Slot Name"] = "Player_Save3" })
    UE.GetGameMode = function() return S.gm end
    H.theWorld.NetDriver.ServerConnection = nil
    UE.beginFrame()
    Character.reset()
    sentStrings = {}
    Character.tick(os.clock())
    S.hostStore = Character._now()
    S.wire = nil
    for _, s in ipairs(sentStrings) do if s:find("|chr|", 1, true) then S.wire = s end end
    check("the host's store is its save slot, and its guests are told which it is",
          S.hostStore ~= nil and S.wire ~= nil and S.wire:find("k=" .. S.hostStore, 1, true) ~= nil,
          ("store %s, wire %s"):format(tostring(S.hostStore), tostring(S.wire)))
    UE.GetGameMode = function() return nil end
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
    UE.beginFrame()
    Character.reset()
    if S.wire then H.hooks["/Script/Engine.PlayerController:ClientMessage"](guestPC, S.wire) end
    require("rpcchan").pump()
    Character.tick(os.clock())
    S.guestStore, S.worn, S.asked = Character._now()
    check("a guest is in the same store as its host, the first time there: the screen will ask",
          S.guestStore ~= nil and S.guestStore == S.hostStore and S.asked == false, tostring(S.guestStore))

    H.theWorld.NetDriver.ServerConnection = nil
    UE.GetGameMode = S.realGM
    UE.beginFrame()
    os.remove(S.file)
    Character._setFile(FILE)
end

-- Leave everything as it was.
os.remove(FILE)
Character._setFile("RewindTogether.character.txt")
Character.reset()
UE.findAll, UE.findObject = realFindAll, realFindObject
hostPC.PlayerCameraManager = savedCam
hostPC.ServerNotifyLoadedWorld = savedNotify
guestPC.PlayerState = nil
H.theWorld.NetDriver.ServerConnection = nil
Bodies5.reset()
UE._resetLookups()
UE.beginFrame()
end)()

;(function()
print("\n-- a guest who leaves carrying things; the 'no other pawn' warning --")
-- MEASURED (lag, rejoin and 3-player tests, 15 Oct 2026): a guest who left
-- holding a tape left it in mid-air where its hand had been; and every join
-- and every departure logged "no other player's pawn ... a replication
-- problem", which neither was.
local GuestInput3 = require("guestinput")
local Bodies2 = require("bodies")
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local guestPC = nil
for _, pc in ipairs(H.world.objects["PlayerController"] or {}) do
    if pc ~= hostPC and pc.Player ~= nil and pc.IsValid(pc) then guestPC = pc break end
end
local realClock, realFindAll = os.clock, UE.findAll
local fakeNow = realClock() + 900
os.clock = function() return fakeNow end
H.theWorld.NetDriver.ServerConnection = nil
local savedGuestPawn = guestPC.Pawn
local carrier = H.obj("Player_Character_C", {})
local function item(parent)
    return H.obj("videotape_C", { parent = parent, physics = false, inHand = true,
        GetAttachParentActor = function(self) return self.parent end,
        ["Toggle Currently in Hand"] = function(self, v) self.inHand = v end,
        ["Toggle Simulate Physic"] = function(self, v) self.physics = v end })
end
local inHand, stacked, taken = item(carrier), item(carrier), item(carrier)
carrier["Object Hold"] = inHand
carrier["Objects Inventory"] = { ForEach = function(_, fn)
    fn(1, { get = function() return stacked end })
    fn(2, { get = function() return taken end })
end }
guestPC.Pawn = carrier
UE.beginFrame() GuestInput3.tickHost()
check("what a guest carries is left alone while it is here",
      not inHand.physics and not stacked.physics and not taken.physics, "touched")
-- It leaves: the pawn goes and its things hang where they were - except one
-- the host has picked up in the meantime.
guestPC.Pawn = nil
carrier.__dead = true
inHand.parent, stacked.parent, taken.parent = nil, nil, hostPC
fakeNow = fakeNow + 2
UE._resetLookups()
UE.beginFrame() GuestInput3.tickHost()
check("what a departed guest held and stacked is put down the way the game throws",
      inHand.physics and inHand.inHand == false and stacked.physics,
      ("in hand: physics %s, in hand %s; stacked: physics %s"):format(tostring(inHand.physics),
       tostring(inHand.inHand), tostring(stacked.physics)))
check("but not something somebody else has picked up since", taken.physics == false, "dropped from the host's hand")

-- The warning: only for another player who stays without a pawn.
local me = H.obj("Player_Character_C", {})
local savedHostPawn = hostPC.Pawn
hostPC.Pawn = me
local states = { H.obj("PlayerState", {}) }
UE.findAll = function(short)
    if short == "Player_Character_C" then return { me } end
    if short == "PlayerState" then return states end
    return realFindAll(short)
end
local function warned(fromT, toT)
    local m = #H.log
    for t = fromT, toT, 2 do UE.beginFrame() Bodies2.tick(fakeNow + t) end
    for i = m + 1, #H.log do
        if H.log[i]:find("nothing to give a body to", 1, true) then return true end
    end
    return false
end
check("alone in the session: no warning about other players' pawns", not warned(0, 60), "warned")
states[2] = H.obj("PlayerState", {})
check("a player whose pawn is still on its way: no warning", not warned(70, 84), "warned within 15 s")
check("a player with no pawn for 20 s: warned", warned(86, 100), "never warned")

-- Thrown things: physics moves a tape's mesh, not the tape; the host keeps the
-- tape (its root, which replicates) on the mesh.
local Thrown = require("thrown")
Thrown.init(require("config"))
local TOGGLE = "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C:Toggle Simulate Physic"
local savedToggle = H.staticObjects[TOGGLE]
H.staticObjects[TOGGLE] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x5100 end })
local meshAt, moved = { X = 2481, Y = -2, Z = 2 }, nil
local function loose()
    return H.obj("StaticMeshComponent", { __isActor = false,
        IsSimulatingPhysics = function() return true end, GetAttachParent = function() return nil end,
        K2_GetComponentLocation = function() return meshAt end,
        K2_GetComponentRotation = function() return { Pitch = 0, Yaw = 30, Roll = 90 } end })
end
local hiddenMoved = false
local tape = H.obj("videotape_C", {
    Mesh = loose(), RootComponent = H.obj("SceneComponent", { __isActor = false }),
    K2_GetActorLocation = function() return { X = 2464, Y = 20, Z = 141 } end,
    K2_SetActorLocationAndRotation = function(_, l, r) moved = { l = l, r = r } return true end })
-- A rented-out tape: hidden at the world's origin, physics on (measured: 83).
local rented = H.obj("videotape_C", { bHidden = true,
    Mesh = loose(), RootComponent = H.obj("SceneComponent", { __isActor = false }),
    K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 0 } end,
    K2_SetActorLocationAndRotation = function() hiddenMoved = true return true end })
fakeNow = fakeNow + 200
Thrown.tick(fakeNow)
check("thrown things: Toggle Simulate Physic is hooked", H.hooks[TOGGLE] ~= nil, "not hooked")
H.hooks[TOGGLE]({ get = function() return tape end }, { get = function() return true end })
H.hooks[TOGGLE]({ get = function() return rented end }, { get = function() return true end })
fakeNow = fakeNow + 1
UE._resetLookups()
UE.beginFrame()
Thrown.tick(fakeNow)
check("a falling tape's root is put on its mesh (where guests will see it)",
      moved ~= nil and moved.l.X == 2481 and moved.l.Z == 2 and UE.field(moved.r, "Yaw") == 30,
      moved and ("to (%s, %s, %s)"):format(tostring(moved.l.X), tostring(moved.l.Y), tostring(moved.l.Z)) or "not moved")
H.hooks[TOGGLE]({ get = function() return tape end }, { get = function() return false end })
moved = nil
fakeNow = fakeNow + 1
UE.beginFrame()
Thrown.tick(fakeNow)
check("and left alone once its physics is off again", moved == nil, "moved again")
check("hidden ones (rented out) are not followed", hiddenMoved == false, "moved a hidden tape")
H.staticObjects[TOGGLE] = savedToggle
Thrown.reset()

-- REPORTED (live, 4 Dec 2026, 1.9.6): "when we buy store furnishings he
-- can't see them unless I interact with them". The catalogue's order turns
-- the piece into a MovingBox and calls SetSimulatePhysics on its "MovingBox
-- Mesh" directly (no Toggle, no hook): the root - all that replicates -
-- stayed at the spawn point. The host now finds boxes whose mesh is loose,
-- makes them replicate at once, and keeps the root on the mesh.
do
    Thrown.reset()
    local boxMoved, patchedBox = nil, false
    local Rep2 = require("replication")
    local patchWas = Rep2.patchActor
    Rep2.patchActor = function(a) patchedBox = true return true end
    meshAt = { X = 1210, Y = -840, Z = 12 }
    local box = H.spawn("MovingBox_C", { ["MovingBox Mesh"] = loose(),
        RootComponent = H.obj("SceneComponent", { __isActor = false }),
        K2_GetActorLocation = function() return { X = 1200, Y = -900, Z = 350 } end,
        K2_SetActorLocationAndRotation = function(_, l, r) boxMoved = { l = l, r = r } return true end })
    fakeNow = fakeNow + 5
    UE._resetLookups()
    UE.beginFrame()
    Thrown.tick(fakeNow)
    fakeNow = fakeNow + 1
    UE.beginFrame()
    Thrown.tick(fakeNow)
    check("a bought furniture box flying off the delivery spot is made to replicate and its root follows its mesh",
          patchedBox and boxMoved ~= nil and boxMoved.l.X == 1210 and boxMoved.l.Z == 12,
          ("patched=%s moved=%s"):format(tostring(patchedBox), boxMoved and tostring(boxMoved.l.X) or "no"))
    Rep2.patchActor = patchWas
    H.world.objects["MovingBox_C"] = nil
    Thrown.reset()
end

-- REPORTED (2 Dec 2026, a guest: "so broken"). MEASURED: a guest's own click on
-- a tape lying on the floor did nothing in its game - loose tapes are solid on
-- the host (the throw's Toggle Simulate Physic) and not on a guest, whose game
-- never runs the throw - while the host picked it up; every later click was
-- one off, and a click with the host's tape in hand threw it. The host lists
-- where its loose things lie; a guest makes its copies there solid.
do
    local Chan = require("rpcchan")
    local sent = {}
    local bcastWas, readyWas = Chan.broadcast, Chan.isReady
    Chan.broadcast = function(t, f) sent[#sent + 1] = { t = t, f = f } return 1 end
    local ready = false
    Chan.isReady = function() return ready end
    local function solidLoose(x, hidden)
        local solid = true
        return H.obj("videotape_C", { bHidden = hidden or false, Mesh = loose(),
            RootComponent = H.obj("SceneComponent", { __isActor = false }),
            GetActorEnableCollision = function() return solid end,
            K2_GetActorLocation = function() return { X = x, Y = -2800, Z = 2 } end })
    end
    local onFloor, hiddenOne = solidLoose(2460), solidLoose(0, true)
    local shelved = H.obj("videotape_C", { Mesh = loose(), RootComponent = H.obj("SceneComponent", { __isActor = false }),
        GetActorEnableCollision = function() return false end,
        K2_GetActorLocation = function() return { X = 900, Y = 0, Z = 120 } end })
    local findAllWas = UE.findAll
    UE.findAll = function(short)
        if short == "PickupActor_C" then return { onFloor, hiddenOne, shelved } end
        return findAllWas(short)
    end
    Thrown.reset()
    fakeNow = fakeNow + 1
    UE.beginFrame()
    Thrown.tick(fakeNow)
    check("loose things: before any guest is in, nothing is looked for or sent", #sent == 0, ("%d sent"):format(#sent))
    ready = true
    fakeNow = fakeNow + 1
    UE.beginFrame()
    Thrown.tick(fakeNow)
    check("nor in the first seconds of a guest's join", #sent == 0, ("%d sent"):format(#sent))
    fakeNow = fakeNow + 6
    UE.beginFrame()
    Thrown.tick(fakeNow)
    local lse = sent[#sent]
    check("the host finds what a save left lying loose (solid, not hidden) and tells the guests where",
          lse and lse.t == "lse" and lse.f.n == "1" and lse.f.e1 == "2460.0,-2800.0,2.0" and lse.f.of == "1",
          lse and (lse.t .. " n=" .. tostring(lse.f.n) .. " " .. tostring(lse.f.e1)) or "nothing sent")
    local n1 = #sent
    fakeNow = fakeNow + 1
    UE.beginFrame()
    Thrown.tick(fakeNow)
    check("and not again while nothing changes", #sent == n1, ("%d more"):format(#sent - n1))
    fakeNow = fakeNow + 11
    UE.beginFrame()
    Thrown.tick(fakeNow)
    check("but again after a while (a guest who came later, a lost one)", #sent == n1 + 1, ("%d more"):format(#sent - n1))
    -- Picked up on the host: physics off - the list changes at once.
    H.hooks[TOGGLE]({ get = function() return onFloor end }, { get = function() return false end })
    fakeNow = fakeNow + 1
    UE.beginFrame()
    Thrown.tick(fakeNow)
    check("picked up on the host: an empty list goes out", #sent == n1 + 2 and sent[#sent].f.n == "0",
          sent[#sent] and ("n=" .. tostring(sent[#sent].f.n)) or "nothing")
    UE.findAll = findAllWas
    Chan.broadcast, Chan.isReady = bcastWas, readyWas

    -- The guest's side.
    local conn = H.theWorld.NetDriver.ServerConnection
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
    UE.beginFrame()
    local collide = {}
    local function copy(x, addr, held, solid)
        local root = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = x, Y = -2800, Z = 2 },
            AttachParent = held and H.obj("SceneComponent", { __isActor = false }) or nil })
        local c = H.obj("videotape_C", { RootComponent = root, GetAddress = function() return addr end })
        c.GetActorEnableCollision = function() return collide[addr] == true or solid == true end
        c.SetActorEnableCollision = function(_, on) collide[addr] = on end
        return c
    end
    local floorCopy = copy(2462, 0xA1)          -- 2 cm from the host's place
    local farCopy = copy(3000, 0xA2)
    local heldCopy = copy(2460, 0xA3, true)     -- in a hand at the same place: not that one
    local ownThrow = copy(1000, 0xA4, false, true)
    local copies = { heldCopy, floorCopy, farCopy, ownThrow }
    UE.findAll = function(short)
        if short == "PickupActor_C" then return copies end
        return findAllWas(short)
    end
    Thrown._onLoose({ s = "7", k = "1", of = "2", n = "1", e1 = "2460.0,-2800.0,2.0" })
    check("a guest applies a list only when it has all of its parts", collide[0xA1] == nil, tostring(collide[0xA1]))
    Thrown._onLoose({ s = "7", k = "2", of = "2", n = "0" })
    check("a guest makes its copy at the host's loose place solid - not one in a hand, not one elsewhere",
          collide[0xA1] == true and collide[0xA2] == nil and collide[0xA3] == nil,
          ("%s %s %s"):format(tostring(collide[0xA1]), tostring(collide[0xA2]), tostring(collide[0xA3])))
    collide[0xA1] = "untouched"
    Thrown._onLoose({ s = "8", k = "1", of = "1", n = "1", e1 = "2460.0,-2800.0,2.0" })
    check("the same list again soon is not gone through again", collide[0xA1] == "untouched", tostring(collide[0xA1]))
    collide[0xA1] = true
    -- Picked up: the host lists it no more; the copy is in a hand here now.
    floorCopy.RootComponent.AttachParent = H.obj("SceneComponent", { __isActor = false })
    Thrown._onLoose({ s = "9", k = "1", of = "1", n = "0" })
    check("one it made solid that the host no longer lists is made not solid again",
          collide[0xA1] == false, tostring(collide[0xA1]))
    check("and what this game threw itself (solid by its own throw) is never touched", collide[0xA4] == nil,
          tostring(collide[0xA4]))
    UE.findAll = findAllWas
    H.theWorld.NetDriver.ServerConnection = conn
    UE.beginFrame()
    Thrown.reset()
end

-- MEASURED: UE4SS's StaticFindObject walks every object in the engine (11 ms),
-- and the host crashed inside that walk. Every module goes through ue.lua's.
check("StaticFindObject is ue.lua's path lookup, not UE4SS's walk", StaticFindObject == UE.staticFind,
      "still UE4SS's own")

-- The office computer (computer.lua): a product's fields cross intact, and a
-- guest's order goes through the host screen's own handler - once.
local Computer = require("computer")
Computer.init(require("config"))
local BASE_ = "BaseStructure_2_FBB12C464AE570CAFD12ED8506160683"
local BOX_ = "BoxData_25_B5A798DA4F509BDCCF4B189171C1DA10"
local GAME_ = "GameData_34_BCBD34374FEBA7FBF4BCDAA8AD713241"
local function product()
    return { [BASE_] = { [BOX_] = {}, [GAME_] = {} } }
end
local function name(s) return { ToString = function() return s end } end
local src = product()
for _, f in ipairs(Computer._FIELDS) do
    local holder = f[1] and src[BASE_][f[1]] or src[BASE_]
    if f[3] == "name" or f[3] == "str" then holder[f[2]] = name(f[2]:sub(1, 6))
    elseif f[3] == "b" then holder[f[2]] = true
    else holder[f[2]] = #f[2] end
end
local line = Computer._readProduct(src)
local dst = product()
local realFName = _G.FName
_G.FName = function(s) return name(s) end
Computer._writeProduct(dst, line)
_G.FName = realFName
check("the computer: every field of a product crosses to the guest's card", (function()
    for _, f in ipairs(Computer._FIELDS) do
        local a = (f[1] and src[BASE_][f[1]] or src[BASE_])[f[2]]
        local b = (f[1] and dst[BASE_][f[1]] or dst[BASE_])[f[2]]
        if f[3] == "name" then if not (b and b.ToString and b:ToString() == a:ToString()) then return false end
        elseif f[3] == "str" then if b ~= a:ToString() then return false end
        elseif b ~= a then return false end
    end
    return true
end)(), "a field came out different")

-- A market of one movie, the host's screen, a store with $10.00.
local SKU_ = "SKU_26_C5F25F4E49D05A4DEC2DEEAE5AEE5876"
local RAR_ = "Rarityoftheprint_21_2CE41A2E4CFBE62E26CA5AA1867213B8"
local movie = product()
movie[BASE_][BOX_][SKU_] = 4121823
movie[BASE_][RAR_] = 2
local gm = H.obj("Core_Gamemode_C", { Money = 1000 })
local handled = 0
local screenW = H.obj("UI_ScreenComputer_Widget_C", { __isActor = false,
    ["Market - Click on Button Product Event"] = function(_, card, e)
        handled = handled + 1
        if e == movie then gm.Money = gm.Money - card["Value in pennies"] end
    end })
local cs = H.spawn("ComputerScreen_C", { Widget = H.obj("WidgetComponent", { __isActor = false,
    GetUserWidgetObject = function() return screenW end }) })
local mk = H.spawn("Market_C", { ["Marketplace Movie of the Day"] = { movie, GetArrayNum = function() return 1 end } })
-- The search runs on a screen of the host's own, never shown: this one finds
-- one SKU and makes the game's SKU card for it.
local SEARCH_ = "BndEvt__UI_ScreenComputer_Widget_UI_Computer_Command_SKU_K2Node_ComponentBoundEvent_1_Committed__DelegateSignature"
local skuCard = H.obj("UI_Computer_Product-SKU_C", { __isActor = false, Product = movie,
    ["Do the Player has Unlock the Genre?"] = true,
    ["Generate Value in Pennies"] = function(_, p, out) if p == movie then out.Value = 1670 end end })
local probes = 0
local screenClass = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
local function probeScreen()
    probes = probes + 1
    local found = nil
    return H.obj("UI_ScreenComputer_Widget_C", { __isActor = false,
        [SEARCH_] = function(_, sku)
            found = (sku == 4121823) and skuCard or H.obj("UI_Computer_NoFoundProduct_C", { __isActor = false })
        end,
        Search_WrapBox = { GetChildAt = function() return found end } })
end
local paths = {
    ["/Game/VideoStore/core/blueprint/function/Movie.Default__Movie_C"] = H.obj("Movie_C", { __isActor = false,
        ["Generate Value in Pennies of Movie"] = function(_, _, _, out) out["Value in Pennies"] = 975 end }),
    ["/Script/UMG.Default__WidgetBlueprintLibrary"] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
        Create = function(_, _, cls)
            if cls == screenClass then return probeScreen() end
            return H.obj("UI_Computer_Product-Small_C", { __isActor = false })
        end }),
    ["/Game/VideoStore/asset/prop/Computer/UI/UI_Computer_Product-Small.UI_Computer_Product-Small_C"] =
        H.obj("WidgetBlueprintGeneratedClass", { __isActor = false }),
    ["/Game/VideoStore/asset/prop/Computer/UI_ScreenComputer_Widget.UI_ScreenComputer_Widget_C"] = screenClass,
}
local savedPaths = {}
for p, o in pairs(paths) do savedPaths[p] = H.staticObjects[p] H.staticObjects[p] = o end
local realGM = UE.GetGameMode
UE.GetGameMode = function() return gm end
local answers, found, sent = {}, {}, {}
local savedSendTo = Chan.sendTo
Chan.sendTo = function(_, t, f)
    if t == "cres" then answers[#answers + 1] = f end
    if t == "csku" then found[#found + 1] = f end
    sent[t] = f
    return true
end
UE._resetLookups()
UE.beginFrame()
Computer.onGuest(guestPC, { X = 1, Y = 4121823, Z = 2 }, { Pitch = 7, Yaw = 0, Roll = 0 })
check("a guest's order is bought through the host screen's own handler, at the host's price",
      handled == 1 and gm.Money == 25 and answers[1] and answers[1].ok == "1",
      ("handled %d, money %s, answer %s"):format(handled, tostring(gm.Money), tostring(answers[1] and answers[1].ok)))
Computer.onGuest(guestPC, { X = 1, Y = 4121823, Z = 2 }, { Pitch = 7, Yaw = 0, Roll = 0 })
check("the same order arriving twice is bought once", handled == 1 and gm.Money == 25,
      ("handled %d, money %s"):format(handled, tostring(gm.Money)))
Computer.onGuest(guestPC, { X = 1, Y = 4121823, Z = 2 }, { Pitch = 8, Yaw = 0, Roll = 0 })
check("an order the store cannot pay for is refused, not attempted",
      handled == 1 and answers[2] and answers[2].ok == "0", ("handled %d, answer %s"):format(handled,
      tostring(answers[2] and answers[2].ok)))
-- F18: the host's handler refuses (no room) and the game's line went to the
-- guest (guesterrors.lua): the computer's reply only clears the wait.
do
    local GEq = require("guesterrors")
    local realSpoken, realBuy = GEq.spoken, screenW["Market - Click on Button Product Event"]
    local refusals, keepMoney = 0, gm.Money
    screenW["Market - Click on Button Product Event"] = function() refusals = refusals + 1 end
    GEq.spoken = function() return refusals end
    gm.Money = 100000
    local before = #answers
    Computer.onGuest(guestPC, { X = 1, Y = 4121823, Z = 2 }, { Pitch = 40, Yaw = 0, Roll = 0 })
    local a = answers[before + 1] or {}
    check("a computer order the game refused and explained is answered quietly (one notice, not two)",
          refusals == 1 and a.ok == "0" and a.q == "1" and a.t == "", ("refused %d, ok %s q %s t %s"):format(refusals,
          tostring(a.ok), tostring(a.q), tostring(a.t)))
    GEq.spoken, screenW["Market - Click on Button Product Event"] = realSpoken, realBuy
    gm.Money = keepMoney
    while #answers > before do table.remove(answers) end     -- the checks below count answers from here
end

-- A FREE bundle (the first day's market - seen in the game): no money moves,
-- so the order is judged by the market's offer changing.
do
    local PRICE_ = "Price_3_9D992E0B47068A11C8DF34B668581079"
    local BCLS = "/Game/VideoStore/asset/prop/Computer/UI/UI_Computer_Product-Bundle.UI_Computer_Product-Bundle_C"
    local keepCls, keepBundles = H.staticObjects[BCLS], mk["Marketplace Movie Bundles of the Day"]
    H.staticObjects[BCLS] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
    local b1, b2 = { [PRICE_] = 0 }, { [PRICE_] = 0 }
    mk["Marketplace Movie Bundles of the Day"] = { b1, b2, GetArrayNum = function() return 2 end }
    local claims = 0
    screenW["Market - Click on Button Bundle Movie Event"] = function(_, _, e)
        claims = claims + 1
        if e == b1 then b2[PRICE_] = 10000 end           -- the game's next bundle stops being free
    end
    local before, keepMoney = #answers, gm.Money
    Computer.onGuest(guestPC, { X = 2, Y = 1, Z = 0 }, { Pitch = 50, Yaw = 0, Roll = 0 })
    local a = answers[before + 1] or {}
    check("a guest's free bundle the host's game handed out is answered as ordered, not as refused",
          claims == 1 and gm.Money == keepMoney and a.ok == "1", ("claims %d, ok %s, t %s"):format(claims,
          tostring(a.ok), tostring(a.t)))
    screenW["Market - Click on Button Bundle Movie Event"] = function() claims = claims + 1 end
    Computer.onGuest(guestPC, { X = 2, Y = 1, Z = 0 }, { Pitch = 51, Yaw = 0, Roll = 0 })
    a = answers[before + 2] or {}
    check("... and one the game did not hand out (nothing changed) is still refused",
          claims == 2 and a.ok == "0", ("claims %d, ok %s"):format(claims, tostring(a.ok)))
    screenW["Market - Click on Button Bundle Movie Event"] = nil
    mk["Marketplace Movie Bundles of the Day"], H.staticObjects[BCLS] = keepBundles, keepCls
    while #answers > before do table.remove(answers) end
end

-- The Search page: a guest's SKU answered from the game's own search, once.
Computer.onGuest(guestPC, { X = 5, Y = 4121823, Z = 0 }, { Pitch = 9, Yaw = 0, Roll = 0 })
Computer.onGuest(guestPC, { X = 5, Y = 4121823, Z = 0 }, { Pitch = 9, Yaw = 0, Roll = 0 })
local f1 = found[1] or {}
check("a guest's search is answered once, with the search card's movie, price and genre",
      #found == 1 and probes == 1 and f1.f == "1" and f1.p == "1670" and f1.u == "1" and f1.s == "4121823"
          and f1.l == Computer._readProduct(movie),
      ("answers %d, searches run %d, found %s, price %s"):format(#found, probes, tostring(f1.f), tostring(f1.p)))
Computer.onGuest(guestPC, { X = 5, Y = 31337, Z = 0 }, { Pitch = 10, Yaw = 0, Roll = 0 })
check("a SKU the game does not know is answered \"not found\"", found[2] and found[2].f == "0",
      tostring(found[2] and found[2].f))
-- Buying it: the host screen's own search handler, with the search's card.
local searchBuys = 0
screenW["Search - Clicked on a Product Event"] = function(_, card, p)
    searchBuys = searchBuys + 1
    if card == skuCard and p == movie then gm.Money = gm.Money - card["Value in pennies"] end
end
gm.Money = 5000
Computer.onGuest(guestPC, { X = 6, Y = 4121823, Z = 1670 }, { Pitch = 11, Yaw = 0, Roll = 0 })
Computer.onGuest(guestPC, { X = 6, Y = 4121823, Z = 1670 }, { Pitch = 11, Yaw = 0, Roll = 0 })
check("a guest's search buy goes through the host's own search handler, once, at the card's price",
      searchBuys == 1 and gm.Money == 3330 and answers[3] and answers[3].ok == "1",
      ("handled %d, money %s, answer %s"):format(searchBuys, tostring(gm.Money), tostring(answers[3] and answers[3].ok)))

-- The Data page's numbers: genres researched (+ Adult), copies owned, times rented.
local function fakeMap(t) return { ForEach = function(_, fn) for k, v in pairs(t) do fn(k, v) end end } end
gm["Actor Gatherer"] = H.obj("Actor_Gatherer_C", { __isActor = false,
    ["Research System"] = H.obj("Unlockable_System_C", { __isActor = false,
        ["Movie Genres Unlock"] = { 3, 7, GetArrayNum = function() return 2 end },
        -- Game build 26584658: the video-game genres get Data buttons too.
        ["Video Game Genres Unlock"] = { 2, 5, GetArrayNum = function() return 2 end },
        ["Adult Genre Request Enable"] = true }),
    ["Cartridge SKU Count Map"] = fakeMap({ [4121823] = 2 }),
    RentSystem = H.obj("RentSystem_C", { __isActor = false, ["Cartridge SKU Times Rented"] = fakeMap({ [4121823] = 5 }) }) })
Computer.onGuest(guestPC, { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = 0, Roll = 0 })
local dp = sent.cdata or {}
check("the Data page's genres, copies and rentals go to a guest at the computer",
      dp.g == "3,7,16" and dp.o == "4121823:2" and dp.r == "4121823:5",
      ("genres %s, owned %s, rented %s"):format(tostring(dp.g), tostring(dp.o), tostring(dp.r)))
check("and the video-game genres the store has researched",
      dp.v == "2,5", ("video-game genres %s"):format(tostring(dp.v)))
gm["Actor Gatherer"] = nil
check("a new release's standee picture is the thumbnail named after its SKU (movies only)",
      Computer._standeePath(true, "19759") == "/Game/VideoStore/asset/prop/Standees/Thumbnail/"
          .. "T_Standees_Collection_19759.T_Standees_Collection_19759"
          and Computer._standeePath(false, "19759") == nil and Computer._standeePath(true, "0") == nil,
      tostring(Computer._standeePath(true, "19759")))
Chan.sendTo = savedSendTo
UE.GetGameMode = realGM
for p, o in pairs(savedPaths) do H.staticObjects[p] = o end
for _, list in pairs({ H.world.objects["ComputerScreen_C"], H.world.objects["Market_C"] }) do
    for i = #list, 1, -1 do if list[i] == cs or list[i] == mk then table.remove(list, i) end end
end
Computer.reset()

hostPC.Pawn, guestPC.Pawn = savedHostPawn, savedGuestPawn
UE.findAll = realFindAll
os.clock = realClock
GuestInput3.reset()
UE._resetLookups()
UE.beginFrame()
end)()

;(function()
print("\n-- path lookups: one soft reference per path, made once --")
-- MEASURED (15 Oct 2026): the three-call path lookup leaked 257 bytes a call in
-- UE4SS, resolving a kept soft reference 86; classes are looked up every tick.
local made, resolved = 0, 0
local target = H.obj("BlueprintGeneratedClass", { __isActor = false })
local PATH = "/Game/VideoStore/Test/Thing.Thing_C"
local ksl = H.obj("KismetSystemLibrary", { __isActor = false,
    MakeSoftObjectPath = function(_, p) return { path = p } end,
    Conv_SoftObjPathToSoftObjRef = function(_, sp) made = made + 1 return { ref = sp.path } end,
    Conv_SoftObjectReferenceToObject = function(_, r)
        resolved = resolved + 1
        return (r.ref == PATH) and target or nil
    end })
local KSL = "/Script/Engine.Default__KismetSystemLibrary"
local savedKsl = H.staticObjects[KSL]
H.staticObjects[KSL] = ksl
UE._resetLookups()
local found = 0
for _ = 1, 5 do
    UE.beginFrame()
    if UE.findObject(PATH) == target then found = found + 1 end
    UE.endFrame()
end
check("a path's soft reference is made once and only resolved after that, frame after frame",
      found == 5 and made == 1 and resolved == 5,
      ("found %d, references made %d, resolved %d"):format(found, made, resolved))
check("StaticFindObject goes through the same kept reference",
      StaticFindObject(PATH) == target and made == 1, ("references made %d"):format(made))
H.staticObjects[KSL] = savedKsl
UE._resetLookups()
UE.beginFrame()
end)()

;(function()
print("\n-- other players' bodies: one look per player, a walk that walks, things in hands --")
-- REPORTED (15 Oct 2026): "player pawn animations and their look, some have
-- broken textured shirts". Measured: a body in the mesh's default materials,
-- bald, and its animation blueprint at Speed 0 / play rate 0 while walking.
local Bodies3 = require("bodies")
local Chan = require("rpcchan")
local P2P = require("steamp2p")
local realFindAll = UE.findAll
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local savedPawn = hostPC.Pawn
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })   -- a guest

local function named(cls, path) local o = H.obj(cls, { __isActor = false }) H.staticObjects[path] = o return o end
local BODY = "/Game/VideoStore/asset/character/Test/SK_Body.SK_Body"
local body = named("SkeletalMesh", BODY)
named("MaterialInstanceConstant", "/Game/VideoStore/asset/character/Test/MI_Top.MI_Top")
named("Texture2D", "/Game/VideoStore/asset/character/Test/T_Top.T_Top")
local HAIR = "/Game/VideoStore/asset/character/Test/SM_Hair.SM_Hair"
local hairMesh = named("StaticMesh", HAIR)
named("Class", "/Script/Engine.StaticMeshComponent")

local swapped, mids, added = nil, {}, {}
local inst = H.obj("AnimBP_Base_C", { __isActor = false, Speed = 0.0 })
local mesh = H.obj("SkeletalMeshComponent", { __isActor = false,
    GetAnimInstance = function() return inst end,
    SetSkinnedAssetAndUpdate = function(self, a) swapped = a self.SkeletalMeshAsset = a end,
    SetRelativeScale3D = function(self, v) self.sized = v end,
    GetMaterial = function() return nil end,
    GetMaterialIndex = function() return -1 end,
    CreateDynamicMaterialInstance = function(_, i, parent)
        local mid = H.obj("MaterialInstanceDynamic", { __isActor = false, Parent = parent, slot = i,
            SetTextureParameterValue = function(self, _, t) self.tex = t end,
            SetVectorParameterValue = function(self, _, c) self.tint = c end })
        mids[#mids + 1] = mid
        return mid
    end,
    SetMorphTarget = function() end })
local function socket(name)
    return H.obj("SceneComponent", { __isActor = false, name = name, RelativeLocation = { X = -80, Y = 0, Z = -20 },
        GetNumChildrenComponents = function(self) return self.kids or 0 end,
        K2_AttachToComponent = function(self, parent, sock) self.parent, self.sock = parent, sock:ToString() return true end,
        K2_SetRelativeLocation = function(self, loc) self.RelativeLocation = loc end })
end
local hand, stack = socket("hand"), socket("stack")
local me = H.obj("Player_Character_C", {})
local other = H.obj("Player_Character_C", {
    PlayerState = H.obj("PlayerState", { __isActor = false, PlayerId = 7 }),
    Mesh = mesh,
    GetVelocity = function() return { X = 300, Y = 0, Z = 0 } end,
    ["AttachObject Socket"] = hand, ["AttachObject Inventory Socket"] = stack,
    AddComponentByClass = function()
        local c = H.obj("StaticMeshComponent", { __isActor = false,
            K2_AttachToComponent = function(self, parent, sock) self.parent, self.sock = parent, sock:ToString() return true end,
            SetStaticMesh = function(self, m) self.mesh = m end,
            SetVisibility = function(self, v) self.shown = v end,
            SetCollisionEnabled = function(self, v) self.collision = v end,
            GetMaterial = function() return nil end,
            CreateDynamicMaterialInstance = function() return nil end })
        added[#added + 1] = c
        return c
    end })
hostPC.Pawn = me
UE.findAll = function(short)
    if short == "Player_Character_C" then return { me, other } end
    if short == "PlayerState" then return { other.PlayerState } end
    return realFindAll(short)
end

-- The host's look for player 7 arrives.
Chan.installReceiver()
local look = { p = "7", m = BODY,
    s1 = "/Game/VideoStore/asset/character/Test/MI_Top.MI_Top|/Game/VideoStore/asset/character/Test/T_Top.T_Top|0.5,0.2,0.1",
    h = HAIR, hm = "", f = "", a = "", cs = "0.900" }
H.hooks["/Script/Engine.PlayerController:ClientMessage"](hostPC, P2P.encode("plook", look))
Chan.pump()
local key = other:GetFullName()
Bodies3._books().dressed[key] = 3          -- a body is already on it
UE._resetLookups()
UE.beginFrame()
Bodies3.tick(os.clock() + 5000)
check("a player's body wears the host's look: its body, by the safe swap",
      swapped == body, "body " .. tostring(swapped))
local top = nil
for _, m in ipairs(mids) do if m.slot == 1 then top = m end end
check("and its shirt as a dressed material (texture and tint), not the mesh's default",
      top ~= nil and top.tex ~= nil and top.tint ~= nil and math.abs(top.tint.R - 0.5) < 1e-6,
      top and ("tex %s tint %s"):format(tostring(top.tex), tostring(top.tint)) or "no material made for the top")
local hair = added[1]
check("and hair, on the head socket, that nothing bumps into",
      hair ~= nil and hair.mesh == hairMesh and hair.sock == "HeadTop_EndSocket" and hair.parent == mesh
      and hair.shown == true and hair.collision == 0,
      hair and ("mesh %s socket %s shown %s collision %s"):format(tostring(hair.mesh), tostring(hair.sock),
      tostring(hair.shown), tostring(hair.collision)) or "no component added")
check("what they carry goes in their hands (right hand, the stack in the left)",
      hand.sock == "hand_rSocket" and stack.sock == "hand_lSocket" and hand.parent == mesh,
      ("hand %s, stack %s"):format(tostring(hand.sock), tostring(stack.sock)))
check("the borrowed animation blueprint is told how fast they walk (it cannot find out itself)",
      inst.Speed == 300 and math.abs((inst["Scale Character Play Rate"] or 0) - 300 / 144) < 1e-6
      and inst["Is Holding Something"] == false and inst["Rotation Delta Z Normalize"] == 0.5,
      ("Speed %s, rate %s, holding %s"):format(tostring(inst.Speed), tostring(inst["Scale Character Play Rate"]),
      tostring(inst["Is Holding Something"])))
-- Picking something up: the hand socket has a child, and the host's first-person
-- "bring up" timeline has moved the socket off the hand.
hand.kids, hand.RelativeLocation = 1, { X = -80, Y = 0, Z = -25 }
UE.beginFrame()
Bodies3.tick(os.clock() + 5000.5)
check("carrying: the carrying pose, and the socket stays on the hand",
      inst["Is Holding Something"] == true and hand.RelativeLocation.X == 0 and hand.RelativeLocation.Z == 0,
      ("holding %s, socket at %s,%s"):format(tostring(inst["Is Holding Something"]),
      tostring(hand.RelativeLocation.X), tostring(hand.RelativeLocation.Z)))
check("their height: the body sized as the town sizes its people, its legs stepping to it",
      mesh.sized ~= nil and math.abs(mesh.sized.Z - 0.9) < 1e-6
      and math.abs((inst["Scale Character Play Rate"] or 0) - 300 / (144 * 0.9)) < 1e-6,
      ("scale %s, rate %s"):format(mesh.sized and tostring(mesh.sized.Z) or "never set",
      tostring(inst["Scale Character Play Rate"])))
local wornBefore = #mids
UE.beginFrame()
Bodies3.tick(os.clock() + 5010)
check("the same look is not put on again every poll", #mids == wornBefore, ("%d more materials made"):format(#mids - wornBefore))

hostPC.Pawn = savedPawn
UE.findAll = realFindAll
H.theWorld.NetDriver.ServerConnection = nil
Bodies3.reset()
UE._resetLookups()
UE.beginFrame()
end)()

-- REPORTED (16 Oct 2026): "why do the player pawns move in circles". A
-- remote body faced wherever its player looked, so it spun as they looked
-- around. Now: the head follows the view, the body turns only past 60
-- degrees (or walking), every frame from the pawns' own tick.
;(function()
print("\n-- other players' bodies turn like people, not with every look --")
local Bodies4 = require("bodies")
local realFindAll, realPcs, realClock = UE.findAll, UE.GetAllPlayerControllers, os.clock
UE.beginFrame()
local hostPC = UE.GetPlayerController()
local savedPawn = hostPC.Pawn
local fake = 9000.0
os.clock = function() return fake end
local inst = H.obj("AnimBP_Base_C", { __isActor = false })
local direct = 0
local mesh = H.obj("SkeletalMeshComponent", { __isActor = false,
    RelativeRotation = { Pitch = 0, Yaw = -90, Roll = 0 },
    GetAnimInstance = function() return inst end,
    K2_SetRelativeRotation = function(self, r) direct = direct + 1 self.RelativeRotation = r end })
local root = H.obj("CapsuleComponent", { __isActor = false,
    RelativeRotation = { Pitch = 0, Yaw = 0, Roll = 0 }, RelativeLocation = { X = 100, Y = 200, Z = 90 } })
local speed = 0
local move = H.obj("CharacterMovementComponent", { __isActor = false, NetworkSimulatedSmoothRotationTime = 0.05 })
local me = H.obj("Player_Character_C", { GetAddress = function() return 0xA1 end })
local other = H.obj("Player_Character_C", { GetAddress = function() return 0xB2 end,
    Mesh = mesh, RootComponent = root, CharacterMovement = move, RemoteViewPitch = 0,
    GetVelocity = function() return { X = speed, Y = 0, Z = 0 } end })
hostPC.Pawn = me
UE.findAll = function(short)
    if short == "Player_Character_C" then return { me, other } end
    return realFindAll(short)
end
local key = other:GetFullName()
Bodies4._books().dressed[key] = 3
local HOOK = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:ReceiveTick"
-- The function object, so the turning hooks it (a new address: hooked again).
H.staticObjects[HOOK] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x5150 end })
local function bodyYaw()                   -- world yaw of the body: view + mesh offset + 90
    return (root.RelativeRotation.Yaw + mesh.RelativeRotation.Yaw + 90 + 540) % 360 - 180
end
local function frames(n, ctx)
    for _ = 1, n do
        fake = fake + 0.05
        H.hooks[HOOK]({ get = function() return ctx end })
    end
end

-- A guest: the host's pawn ticks there, and turns itself.
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE._resetLookups()
UE.beginFrame()
Bodies4.tick(fake)
check("the turning is hooked to the pawns' own tick", H.hooks[HOOK] ~= nil, "no hook")
check("and the engine's easing toward each new view yaw is off on these pawns",
      move.NetworkSimulatedSmoothRotationTime == 0.0, tostring(move.NetworkSimulatedSmoothRotationTime))
frames(1, other)
root.RelativeRotation = { Pitch = 0, Yaw = 40, Roll = 0 }
frames(3, other)
check("they look 40 degrees away: the body stays, the head looks",
      math.abs(bodyYaw()) < 0.5 and inst["Look at Player Alpha"] == 1.0
      and math.abs(inst["Look At Pos"].X - (100 + 300 * math.cos(math.rad(40)))) < 0.5,
      ("body %.1f, alpha %s, %d error(s): %s"):format(bodyYaw(), tostring(inst["Look at Player Alpha"]),
      Bodies4._turning().errors, tostring(Bodies4._turning().lastError))
      .. (function() local o = {} for a, st in pairs(Bodies4._turning().facing) do
          o[#o + 1] = ("%s live=%s rel=%s"):format(tostring(a), tostring(st.live), tostring(st.rel)) end
          return " facing: " .. table.concat(o, "; ") end)())
check("standing, the legs are told the body is not turning (0.5: at 0 they step round in a circle)",
      inst["Rotation Delta Z Normalize"] == 0.5, tostring(inst["Rotation Delta Z Normalize"]))
root.RelativeRotation = { Pitch = 0, Yaw = 100, Roll = 0 }
frames(1, other)
local midTurn, midStep = bodyYaw(), inst["Rotation Delta Z Normalize"]
frames(12, other)
check("past 60 degrees the body turns to catch up - smoothly, not at once",
      midTurn > 1 and midTurn < 99 and math.abs(bodyYaw() - 100) < 3.5,
      ("after one frame %.1f, after twelve %.1f"):format(midTurn, bodyYaw()))
check("its feet step round the way it turns while it does, and stop when it has",
      type(midStep) == "number" and midStep > 0.5 and inst["Rotation Delta Z Normalize"] == 0.5,
      ("mid-turn %s, after %s"):format(tostring(midStep), tostring(inst["Rotation Delta Z Normalize"])))
local before = direct
frames(2, other)
check("a body still turning after the view stopped is put on screen by the one direct call",
      direct > 0 and direct - before <= 2, ("%d direct call(s)"):format(direct))
speed = 200
UE.beginFrame()
Bodies4.tick(fake)
root.RelativeRotation = { Pitch = 0, Yaw = 130, Roll = 0 }
frames(4, other)
check("walking, the body turns with the view", math.abs(bodyYaw() - 130) < 0.5, ("body %.1f"):format(bodyYaw()))

-- The host: a guest's pawn does not tick there (guestinput.lua stops it), so
-- the host's own pawn's tick turns it, found through its controller.
speed = 0
H.theWorld.NetDriver.ServerConnection = nil
UE.GetAllPlayerControllers = function() return { hostPC, H.obj("PlayerController", { Pawn = other }) } end
UE._resetLookups()
UE.beginFrame()
Bodies4.tick(fake)
root.RelativeRotation = { Pitch = 0, Yaw = 175, Roll = 0 }
frames(14, me)
check("on the host, the host's own tick turns a guest's body",
      math.abs(bodyYaw() - 175) < 3.5, ("body %.1f"):format(bodyYaw()))

os.clock = realClock
H.staticObjects[HOOK] = nil
UE.GetAllPlayerControllers = realPcs
UE.findAll = realFindAll
hostPC.Pawn = savedPawn
H.theWorld.NetDriver.ServerConnection = nil
Bodies4.reset()
UE._resetLookups()
UE.beginFrame()
end)()

-- The time of day's lights and sounds on a guest (worldsync.lua): each one's
-- own handler, with the host's time of day, once per change.
;(function()
print("\n-- the time of day's lights and sounds on a guest --")
local World = require("worldsync")
local P2P = require("steamp2p")
local Chan = require("rpcchan")
local told = {}
local function listener(cls, fn)
    local o = H.obj(cls, { __isActor = false })
    o[fn] = function(_, dt) told[#told + 1] = cls .. "=" .. tostring(dt) end
    return o
end
local lamp = listener("Light_DayTimeToggle_C", "New Day Time Event")
local street = listener("Outside_Light_Base_C", "New Day Time Event")
local ambience = listener("Audio_AmbienceSystem_C", "Day Time is Update_Event")
local realFindAll = UE.findAll
UE.findAll = function(short)
    if short == "Light_DayTimeToggle_C" then return { lamp } end
    if short == "Outside_Light_Base_C" then return { street } end
    if short == "Audio_AmbienceSystem_C" then return { ambience } end
    if short == "VFX_DayTimeToggle_C" or short == "Audio_TimeOfDay_C" then return {} end
    return realFindAll(short)
end
World.reset()
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
local msg = P2P.encode("sky", { dt = "3" })
local function deliver()
    UE.beginFrame()
    H.hooks["/Script/Engine.PlayerController:ClientMessage"](UE.GetPlayerController(), msg)
    Chan.pump()
end
deliver()
check("the host's time of day reaches the guest's lamps, street lights and ambience",
      #told == 3 and told[1] == "Light_DayTimeToggle_C=3" and told[2] == "Outside_Light_Base_C=3"
      and told[3] == "Audio_AmbienceSystem_C=3", table.concat(told, ", "))
told = {}
deliver()
check("the same time of day is not told again", #told == 0, table.concat(told, ", "))

-- The televisions: the guest's movie player started as its BeginPlay would,
-- and the TV on its channel given its screen as the TV's own function does.
local tvCalls = {}
local screenMat = H.obj("MaterialInstanceDynamic", { __isActor = false })
local player = H.obj("MoviePlayer_C", { ["TV Channel"] = 2, ["Movie is Ready"] = false,
    ["Create Material for TV"] = function(self) self["Dynamic Mat Instance for TV Screen"] = screenMat end,
    ["Load a new clip"] = function(self) self["Movie is Ready"] = true end })
local tv = H.obj("BP_Television_BASE_C", { ["TV Channel"] = 2, ["TV Audio Volume"] = 0.7,
    Mesh = H.obj("StaticMeshComponent", { __isActor = false,
        SetMaterial = function(_, slot) tvCalls[#tvCalls + 1] = ("material %d"):format(slot) end }),
    ["Set Audio Volume"] = function(_, v) tvCalls[#tvCalls + 1] = ("volume %.1f"):format(v) end,
    ["Volume Visiblity"] = function() tvCalls[#tvCalls + 1] = "volume hidden" end,
    ["Set Audio Of Movie"] = function() tvCalls[#tvCalls + 1] = "sound" end })
local otherChannelTv = H.obj("BP_Television_BASE_C", { ["TV Channel"] = 5,
    Mesh = H.obj("StaticMeshComponent", { __isActor = false,
        SetMaterial = function() tvCalls[#tvCalls + 1] = "wrong TV" end }) })
local findAllTimeOfDay = UE.findAll
UE.findAll = function(short)
    if short == "MoviePlayer_C" then return { player } end
    if short == "BP_Television_BASE_C" then return { tv, otherChannelTv } end
    return findAllTimeOfDay(short)
end
UE.beginFrame()
World.guestTick(9000.0, {})
check("a guest's TV shows its channel's movie, the movie player started on the guest",
      player["Movie is Ready"] == true and tv["Movie Player ref"] == player and tvCalls[1] == "material 1"
      and tvCalls[2] == "volume 0.7" and tvCalls[3] == "volume hidden" and tvCalls[4] == "sound" and #tvCalls == 4,
      table.concat(tvCalls, ", "))
-- The machines' animations (mirror.lua): the host's call, played on the
-- guest's nearest copy of that class - and the scanner never ends a scan here.
local Mirror = require("mirror")
Mirror.init()
local played = {}
local function machinePart(cls, x, fns)
    local o = H.obj(cls, { K2_GetActorLocation = function() return { X = x, Y = 0, Z = 90 } end })
    for _, fn in ipairs(fns) do
        o[fn] = function(_, ...) played[#played + 1] = cls .. "@" .. x .. " " .. fn .. " " .. table.concat(
            (function(...) local t = {} for i, v in ipairs({ ... }) do t[i] = tostring(v) end return t end)(...), ",") end
    end
    return o
end
local nearDesk = machinePart("Return_C", 1912, { "Set Material Frame" })
local farDesk = machinePart("Return_C", 5000, { "Set Material Frame" })
local scanner = machinePart("Scanner_Dropbox_C", 1883, { "Flash Scanner Light" })
local findAllTv = UE.findAll
UE.findAll = function(short)
    if short == "Return_C" then return { farDesk, nearDesk } end
    if short == "Scanner_Dropbox_C" then return { scanner } end
    return findAllTv(short)
end
msg = P2P.encode("anim", { n = "2", e1 = "1\tReturn_C\t1910.0,2.0,90.0\t1",
                                    e2 = "10\tScanner_Dropbox_C\t1883.0,0.0,90.0\t1,0.6,3,1" })
deliver()
check("the host's machine animations play on the guest's own copy of that machine",
      played[1] == "Return_C@1912 Set Material Frame 1" and played[2] == "Scanner_Dropbox_C@1883 Flash Scanner Light true,0.6,3,false"
      and #played == 2, table.concat(played, " | "))
-- REPORTED (3 Dec 2026): no sound at the return desk or the till on a guest.
-- The machines' own sounds, played on the guest's copy: a function that only
-- plays a sound is called there; for a host-only event only its sound plays.
H.snd = { log = {} }
H.snd.scan = machinePart("Scanner_Dropbox_C", 1883, { "Play Sound Scan" })
H.snd.comp = function(name) return H.obj("AudioComponent", { __isActor = false,
    SetSound = function(_, snd) H.snd.log[#H.snd.log + 1] = name .. " sound " .. tostring(snd and snd.tag) end,
    Play = function() H.snd.log[#H.snd.log + 1] = name .. " play" end }) end
H.snd.rew = H.obj("Rewinder_C", { K2_GetActorLocation = function() return { X = 1950, Y = 0, Z = 90 } end,
    Audio_Rewinding = H.snd.comp("rewinding"), Audio_Door = H.snd.comp("door"),
    ["sfx - Insert Tape"] = H.obj("SoundWave", { __isActor = false, tag = "insert" }),
    ["Door Close Event - Start Rewinding"] = function() H.snd.log[#H.snd.log + 1] = "EVENT RAN" end,
    ["Stop Rewinding"] = function() H.snd.log[#H.snd.log + 1] = "EVENT RAN" end })
H.snd.findAll = UE.findAll
UE.findAll = function(short)
    if short == "Scanner_Dropbox_C" then return { H.snd.scan } end
    if short == "Rewinder_C" then return { H.snd.rew } end
    return H.snd.findAll(short)
end
played = {}
msg = P2P.encode("anim", { n = "3", e1 = "27	Scanner_Dropbox_C	1883.0,0.0,90.0	2",
                                    e2 = "33	Rewinder_C	1950.0,0.0,90.0	",
                                    e3 = "34	Rewinder_C	1950.0,0.0,90.0	" })
deliver()
check("the scanner's beep plays on the guest's own scanner, with the host's kind of beep",
      played[1] == "Scanner_Dropbox_C@1883 Play Sound Scan 2" and #played == 1, table.concat(played, " | "))
check("the rewinder's sounds play on the guest's rewinder - the sound only, never the host's event",
      H.snd.log[1] == "rewinding play" and H.snd.log[2] == "door sound insert" and H.snd.log[3] == "door play"
      and #H.snd.log == 3, table.concat(H.snd.log, " | "))
UE.findAll = H.snd.findAll
-- REPORTED (1.9.6): "he doesn't see the tape when doing the return desk
-- rewinds". The case's move flies its tape along "End Animation for Tape",
-- set only at the host's spawn (ExposeOnSpawn, not replicated): zeros on a
-- guest, so the tape went to the world's origin. The guest's copy is given
-- its own rewinder's VHS Tape Location before the move is played.
H.rw = { order = {}, set = {} }
H.rw.slotT = { Rotation = { X = 0, Y = 0, Z = 0.7071, W = 0.7071 }, Translation = { X = 1951, Y = 12, Z = 104 },
               Scale3D = { X = 1, Y = 1, Z = 1 } }
H.rw.rewinder = H.obj("Rewinder_C", { K2_GetActorLocation = function() return { X = 1950, Y = 0, Z = 90 } end,
    ["VHS Tape Location"] = H.obj("SceneComponent", { __isActor = false,
        K2_GetComponentToWorld = function() return H.rw.slotT end }) })
H.rw.farRewinder = H.obj("Rewinder_C", { K2_GetActorLocation = function() return { X = 9000, Y = 0, Z = 90 } end,
    ["VHS Tape Location"] = H.obj("SceneComponent", { __isActor = false,
        K2_GetComponentToWorld = function() return { Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
            Translation = { X = 9000, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } } end }) })
H.rw.case = H.obj("videotape_FullDetail_C", { K2_GetActorLocation = function() return { X = 1883, Y = 0, Z = 95 } end,
    ["End Animation for Tape"] = { Translation = { X = 0, Y = 0, Z = 0 } } })
for _, fn in ipairs({ "Move Tape to Rewind", "Move Tape Out of Rewind", "Move Tape in box" }) do
    H.rw.case[fn] = function(self)
        H.rw.order[#H.rw.order + 1] = fn .. " to " .. tostring(self["End Animation for Tape"].Translation.X)
    end
end
H.rw.ksl = H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"]
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.obj("KismetSystemLibrary", { __isActor = false,
    SetTransformPropertyByName = function(_, obj, name, t)
        if not (type(name) == "table" and name.__fname) then error("not an FName") end
        obj[name:ToString()] = t
        H.rw.set[#H.rw.set + 1] = name:ToString()
    end })
UE._resetLookups()
H.rw.findAll = UE.findAll
UE.findAll = function(short)
    if short == "Rewinder_C" then return { H.rw.farRewinder, H.rw.rewinder } end
    if short == "videotape_FullDetail_C" then return { H.rw.case } end
    return H.rw.findAll(short)
end
Mirror._play("7	videotape_FullDetail_C	1883.0,0.0,95.0	")
check("the guest's tape case is given its own rewinder's slot before the move into the rewinder is played",
      H.rw.order[1] == "Move Tape to Rewind to 1951" and H.rw.set[1] == "End Animation for Tape"
      and H.rw.case["End Animation for Tape"].Rotation.W == 0.7071, table.concat(H.rw.order, " | "))
Mirror._play("8	videotape_FullDetail_C	1883.0,0.0,95.0	")
Mirror._play("9	videotape_FullDetail_C	1883.0,0.0,95.0	")
check("... and so are the move out of the rewinder and back into the case (never the world's origin)",
      H.rw.order[2] == "Move Tape Out of Rewind to 1951" and H.rw.order[3] == "Move Tape in box to 1951",
      table.concat(H.rw.order, " | "))
-- No rewinder near the case: the move still plays, nothing is invented.
H.rw.case2 = H.obj("videotape_FullDetail_C", { K2_GetActorLocation = function() return { X = 5000, Y = 5000, Z = 95 } end,
    ["End Animation for Tape"] = { Translation = { X = 7, Y = 0, Z = 0 } } })
H.rw.case2["Move Tape to Rewind"] = function(self) H.rw.order[#H.rw.order + 1] = "far " .. self["End Animation for Tape"].Translation.X end
UE.findAll = function(short)
    if short == "Rewinder_C" then return { H.rw.farRewinder, H.rw.rewinder } end
    if short == "videotape_FullDetail_C" then return { H.rw.case2 } end
    return H.rw.findAll(short)
end
Mirror._play("7	videotape_FullDetail_C	5000.0,5000.0,95.0	")
check("a case with no rewinder near keeps what it has (the move still plays)", H.rw.order[4] == "far 7",
      table.concat(H.rw.order, " | "))
UE.findAll = H.rw.findAll
H.staticObjects["/Script/Engine.Default__KismetSystemLibrary"] = H.rw.ksl
UE._resetLookups()
-- REPORTED (17 Nov 2026): "the guest game doesn't have the reserved stickers".
-- MEASURED: the host showed it on four tapes, a guest who joined later on two.
-- The host sends where its reserved / for-sale tapes stand; the guest puts
-- the sticker on its own copy at each place.
local toggles = {}
local function tapeAt(x, err, shows)
    local t = H.obj("videotape_C", { Error = err, K2_GetActorLocation = function() return { X = x, Y = -1208, Z = 109 } end })
    if shows then t["Reserved Sticker"] = H.obj("StaticMeshComponent", { __isActor = false, bVisible = true }) end
    t["Toggle Reserved Sticker"] = function(_, on) toggles[#toggles + 1] = "r@" .. x .. " " .. tostring(on) end
    t["Toggle Selling Sticker"] = function(_, on) toggles[#toggles + 1] = "s@" .. x .. " " .. tostring(on) end
    return t
end
local stickerTapes = { tapeAt(1965, 7, true), tapeAt(1983, 7, false), tapeAt(2001, 8, false), tapeAt(2019, 0, false),
    H.obj("videotape_C", { Error = 7, K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 0 } end }) }
local findAllMachines = UE.findAll
UE.findAll = function(short)
    if short == "Cartridge_Base_C" then return stickerTapes end
    return findAllMachines(short)
end
local stickerLines = Mirror._stickerLines()
check("the host lists where its reserved and for-sale tapes stand - not the ones out for rent",
      #stickerLines == 3 and stickerLines[1] == "1965.0,-1208.0,109.0,r" and stickerLines[3] == "2001.0,-1208.0,109.0,s",
      table.concat(stickerLines, " | "))
Mirror._onStickers({ n = "3", e1 = stickerLines[1], e2 = stickerLines[2], e3 = stickerLines[3] })
check("a guest puts the sticker on its own copies - only where it is not showing already",
      #toggles == 2 and toggles[1] == "r@1983 true" and toggles[2] == "s@2001 true", table.concat(toggles, " | "))
Mirror._onStickers({ n = "3", e1 = stickerLines[1], e2 = stickerLines[2], e3 = stickerLines[3] })
check("and the same list again is not gone through again", #toggles == 2, table.concat(toggles, " | "))
-- More than 24 places come in two messages, each its own list on the guest;
-- remembering only the last one made each message look new every time, and
-- every one cost the ~10 ms pass again (found reading the code, 2 Dec 2026).
do
    local passes = function() return Mirror._stats().stickerPasses or 0 end
    local A = { n = "1", e1 = stickerLines[1] }
    local B = { n = "1", e1 = stickerLines[3] }
    local was = passes()
    Mirror._onStickers(A)
    Mirror._onStickers(B)
    local firstTwo = passes() - was
    Mirror._onStickers(A)
    Mirror._onStickers(B)
    check("a list in two messages: each gone through once, and not again when they come round again",
          firstTwo == 2 and passes() - was == 2, ("%d pass(es), then %d"):format(firstTwo, passes() - was))
end
-- REPORTED (18 Nov 2026): "the return desk is laggy". MEASURED: the game calls
-- both Toggles with false for every ordinary tape whenever its state is set,
-- each was sent, and each cost the guest 11 ms - bursts of 6 to 11 at a time.
Mirror.reset()
do
    local ev = Mirror._stickerEvent
    local plain = H.obj("videotape_C", { GetAddress = function() return 0x8801 end })
    local reserved = H.obj("videotape_C", { GetAddress = function() return 0x8802 end })
    check("a sticker taken off a tape that never had one is not sent to anybody",
          ev("r", plain, false) == false and ev("s", plain, false) == false)
    check("a sticker put on is sent, once", ev("r", reserved, true) == true and ev("r", reserved, true) == false)
    check("and taken off that tape again, it is sent - once",
          ev("r", reserved, false) == true and ev("r", reserved, false) == false)
    -- One the host's own list found (it was reserved before the hooks were there).
    Mirror.reset()
    stickerTapes[2].GetAddress = function() return 0x8803 end
    Mirror._stickerLines()
    check("a tape the host's list found reserved has its sticker's removal sent too",
          ev("r", stickerTapes[2], false) == true)
end
Mirror.reset()
UE.findAll = realFindAll
H.theWorld.NetDriver.ServerConnection = nil
World.reset()
UE.beginFrame()
end)()

-- ------------------------------------------- carrying: the host's truth --
-- MEASURED (16 Nov 2026, 150 ms lag): a guest's left click on a slot that is
-- full on the host stored the tape in the guest's own game (its slots are all
-- empty there) while the host still had it in the guest's hand. carrysync.lua
-- puts it back where the host's replicated record has it.
;(function()
print("\n-- carrying: a tape the guest's own game put away, still in hand on the host --")
local CarrySync = require("carrysync")
CarrySync.reset()
local function fname(s) return { ToString = function() return s end } end
local handSocket = H.obj("SceneComponent", { __isActor = false, children = {},
    GetNumChildrenComponents = function(self) return #self.children end,
    GetChildComponent = function(self, i) return self.children[i + 1] end })
handSocket.GetFName = function() return fname("AttachObject Socket") end     -- after H.obj, which names it
local me = H.obj("Player_Character_C", { ["AttachObject Socket"] = handSocket,
    GetFName = function() return fname("Player_Character_C_7") end })
handSocket.GetOwner = function() return me end
local attachedTo = nil
local root = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = -68.5, Y = 21, Z = 8 },
    GetAttachParent = function() return attachedTo end,
    K2_SetRelativeLocationAndRotation = function(self, loc) self.RelativeLocation = { X = loc.X, Y = loc.Y, Z = loc.Z } end })
local tape = H.obj("videotape_C", { RootComponent = root, Role = 1,       -- 1: the guest's copy of the host's tape
    K2_GetActorLocation = function() return { X = 787, Y = -1232, Z = 152 } end,
    GetFName = function() return fname("videotape_C_42") end,
    GetFullName = function() return "videotape_C /Game/Store.Store:PersistentLevel.videotape_C_42" end,
    AttachmentReplication = { AttachParent = me, AttachComponent = handSocket, AttachSocket = fname("None"),
                              LocationOffset = { X = -68.5, Y = 21, Z = 8 },
                              RotationOffset = { Pitch = 2.5, Yaw = 135, Roll = 345.5 } } })
root.GetOwner = function() return tape end
local attaches = 0
tape.K2_AttachToComponent = function(_, comp)
    attaches = attaches + 1
    attachedTo = comp
    handSocket.children = { root }
end
local slot = H.obj("Shelve_Container_C", { __isActor = false })
local function arrayOf(list) return { ForEach = function(_, fn) for i, v in ipairs(list) do fn(i, { get = function() return v end }) end end } end
local shelf = H.obj("Shelf_Movie_6Row_02_C", { ["All Selve Containers"] = arrayOf({ slot }),
    K2_GetActorLocation = function() return { X = 780, Y = -1232, Z = 0 } end })
local savedPawn = hostPC.Pawn
hostPC.Pawn = me
local realFindAll, realFindObject = UE.findAll, UE.findObject
UE.findAll = function(short)
    if short == "Shelve_Container_C" then error("listing every slot walks every object (1.9.2: 155 ms)") end
    if short == "Shelve_C" then return { shelf } end
    return realFindAll(short)
end
UE.findObject = function(path) if path and path:find("videotape_C_42", 1, true) then return tape end return realFindObject(path) end
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE._resetLookups()                                -- forget the single-player net mode an earlier tick cached
local realClock = os.clock
local t0 = realClock()
os.clock = function() return t0 end

-- In hand on both: nothing to do. (One clock, as in the game: the tick's
-- "now" is os.clock(), and so is the press time.)
local function at(dt) os.clock = function() return t0 + dt end return t0 + dt end
attachedTo = handSocket
handSocket.children = { root }
UE.beginFrame()
CarrySync.tickGuest(at(0))
CarrySync.tickGuest(at(0.3))
check("a tape in hand here and on the host is left alone", attaches == 0, ("%d re-attach(es)"):format(attaches))

-- The guest's own game stores it: loose here, in the (local) slot; on the host still in hand.
attachedTo = nil
handSocket.children = {}
slot["Object owning of this container"] = tape
at(1.0)
CarrySync.pressed()                               -- the click that did it, just now
UE.beginFrame()
CarrySync.tickGuest(at(1.3))
CarrySync.tickGuest(at(1.6))
check("not corrected while the host's answer to the press can still be on its way",
      attaches == 0, ("%d re-attach(es)"):format(attaches))
CarrySync.tickGuest(at(2.5))                      -- the host has answered by now (1.2 s)
check("a tape this game put away while the host still has it in hand goes back to the hand",
      attaches == 1 and attachedTo == handSocket, ("%d re-attach(es)"):format(attaches))
check("and this game's slot forgets it (found through its shelf, not a walk of every slot)",
      slot["Object owning of this container"] == nil, tostring(slot["Object owning of this container"]))

-- Held up to look at (F): another socket of this guest, the host's record
-- still the hand. Whose it is agrees - where on the guest is this game's own.
local inspector = H.obj("SceneComponent", { __isActor = false })
inspector.GetFName = function() return fname("Inspector Object Socket") end
inspector.GetOwner = function() return me end
attachedTo = inspector
handSocket.children = {}
CarrySync.tickGuest(at(3.0))
CarrySync.tickGuest(at(3.3))
CarrySync.tickGuest(at(3.6))
check("a tape held up to inspect (F) is left where this game put it", attaches == 1 and attachedTo == inspector,
      ("%d re-attach(es)"):format(attaches))

-- What this game spawned itself (the popcorn shovel): Authority here, no host
-- record - never touched, even with no press for a long time.
local shovelRoot = H.obj("SceneComponent", { __isActor = false, GetAttachParent = function() return handSocket end })
local shovel = H.obj("Popcorn-Shovel_C", { RootComponent = shovelRoot, Role = 3,
    GetFName = function() return fname("Popcorn-Shovel_C_1") end,
    GetFullName = function() return "Popcorn-Shovel_C /Game/Store.Store:PersistentLevel.Popcorn-Shovel_C_1" end,
    AttachmentReplication = { },
    K2_AttachToComponent = function() attaches = attaches + 100 end,
    K2_DetachFromActor = function() attaches = attaches + 1000 end })
shovelRoot.GetOwner = function() return shovel end
handSocket.children = { shovelRoot }
CarrySync.tickGuest(at(10))
CarrySync.tickGuest(at(10.3))
CarrySync.tickGuest(at(10.6))
check("what this game spawned itself (the popcorn shovel) is never touched", attaches == 1,
      ("%d move(s)"):format(attaches))

-- REPORTED (1.9.4, the guest's recording): tapes floating, on the floor,
-- crooked over a slot - loose here AND loose on the host, in different places.
-- The host's last place is in ReplicatedMovement; a tape this guest handled
-- that lies elsewhere is moved there with the engine's own OnRep.
handSocket.children = {}
local loosePlace = { X = 820, Y = -1232, Z = 152 }
local snaps = 0
local looseRoot = H.obj("SceneComponent", { __isActor = false, GetAttachParent = function() return nil end })
local loose = H.obj("videotape_C", { RootComponent = looseRoot, Role = 1, bReplicateMovement = false,
    GetFName = function() return fname("videotape_C_77") end,
    GetFullName = function() return "videotape_C /Game/Store.Store:PersistentLevel.videotape_C_77" end,
    AttachmentReplication = { },
    ReplicatedMovement = { Location = { X = 787, Y = -1232, Z = 152 }, Rotation = { Pitch = 0, Yaw = 90, Roll = 0 } },
    K2_GetActorLocation = function() return loosePlace end })
loose.OnRep_ReplicatedMovement = function(self)
    if self.bReplicateMovement ~= true then return end          -- the engine returns at once without it
    snaps = snaps + 1
    loosePlace = { X = 787, Y = -1232, Z = 152 }
end
looseRoot.GetOwner = function() return loose end
UE.findObject = function(path)
    if path and path:find("videotape_C_77", 1, true) then return loose end
    if path and path:find("videotape_C_42", 1, true) then return tape end
    return realFindObject(path)
end
CarrySync._watch(loose)
CarrySync.tickGuest(at(20))
CarrySync.tickGuest(at(20.3))
CarrySync.tickGuest(at(20.6))
check("a tape this guest handled, loose here 33 cm from where the host has it, is moved to the host's place",
      snaps == 1 and loosePlace.X == 787 and loose.bReplicateMovement == true,
      ("%d snap(s), at X %s, flag %s"):format(snaps, tostring(loosePlace.X), tostring(loose.bReplicateMovement)))
loosePlace = { X = 789, Y = -1232, Z = 152 }               -- 2 cm: the same place
CarrySync.tickGuest(at(21))
CarrySync.tickGuest(at(21.3))
CarrySync.tickGuest(at(21.6))
check("and one within a few cm of the host's place is left alone", snaps == 1, ("%d snap(s)"):format(snaps))

os.clock = realClock
UE.findAll, UE.findObject = realFindAll, realFindObject
hostPC.Pawn = savedPawn
H.theWorld.NetDriver.ServerConnection = nil
CarrySync.reset()
UE.beginFrame()
end)()

-- ------------------------------- carrying: what a guest offers a customer --
-- REPORTED (17 Nov 2026): "I can't interact with customers". A customer's
-- request is a zone only the host has, so a guest's own click with a tape in
-- hand could only throw it at the customer while the host judged the same
-- click. The guest's game now holds the tape back while it looks at a
-- customer (the game's own "can be Interact with" switch, which its Throw
-- obeys), and a throw that got through anyway is put back.
;(function()
print("\n-- carrying: what a guest offers a customer stays in its hand for the host to judge --")
local CarrySync = require("carrysync")
CarrySync.reset()
local function fname(s) return { ToString = function() return s end } end
local handSocket = H.obj("SceneComponent", { __isActor = false, children = {},
    GetNumChildrenComponents = function(self) return #self.children end,
    GetChildComponent = function(self, i) return self.children[i + 1] end })
handSocket.GetFName = function() return fname("AttachObject Socket") end
local cam = H.obj("CameraComponent", { __isActor = false,
    K2_GetComponentLocation = function() return { X = 800, Y = -1200, Z = 150 } end,
    GetForwardVector = function() return { X = 1, Y = 0, Z = 0 } end })
local holdSets = {}
local me = H.obj("Player_Character_C", { ["AttachObject Socket"] = handSocket, ["Current Tool in hand"] = 0,
    Camera = cam, GetAddress = function() return 0x5101 end,
    K2_GetActorLocation = function() return { X = 800, Y = -1200, Z = 92 } end })
me["Set Object Hold"] = function(self, o) holdSets[#holdSets + 1] = o self["Object Hold"] = o end
handSocket.GetOwner = function() return me end
local attachedTo = handSocket
local root = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = -68.5, Y = 21, Z = 8 },
    GetAttachParent = function() return attachedTo end,
    K2_SetRelativeLocationAndRotation = function(self, loc) self.RelativeLocation = { X = loc.X, Y = loc.Y, Z = loc.Z } end })
local attaches, physicsOff = 0, 0
local tape = H.obj("videotape_C", { RootComponent = root, Role = 1, ["can be Interact with"] = true,
    ["Simulated Physics"] = false, GetAddress = function() return 0x7701 end,
    K2_GetActorLocation = function() return { X = 830, Y = -1200, Z = 140 } end,
    AttachmentReplication = { AttachParent = me, AttachComponent = handSocket, AttachSocket = fname("None"),
                              LocationOffset = { X = -68.5, Y = 21, Z = 8 },
                              RotationOffset = { Pitch = 2.5, Yaw = 135, Roll = 345.5 } } })
tape.GetFullName = function() return "videotape_C /Game/Store.Store:PersistentLevel.videotape_C_51" end
tape["Toggle Simulate Physic"] = function(self, on) if not on then physicsOff = physicsOff + 1 end self["Simulated Physics"] = on end
tape.K2_AttachToComponent = function(_, comp) attaches = attaches + 1 attachedTo = comp handSocket.children = { root } end
root.GetOwner = function() return tape end
handSocket.children = { root }
me["Object Hold"] = tape
-- 150 cm ahead of the camera, waiting for what they asked for (Current Task 7).
local customer = H.spawn("AI_Client_Character_C", { ["Current Task"] = 7,
    K2_GetActorLocation = function() return { X = 950, Y = -1190, Z = 90 } end })
local aimFwd = { X = 1, Y = 0, Z = 0 }
cam.GetForwardVector = function() return aimFwd end
local shelfSlot = H.obj("Shelve_Container_C", { __isActor = false })
local TICK_FN  = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:ReceiveTick"
local THROW_FN = "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C:Throw"
H.staticObjects[TICK_FN]  = H.obj("Function", { __isActor = false, GetAddress = function() return 0x9401 end })
H.staticObjects[THROW_FN] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x9402 end })
local savedPawn = hostPC.Pawn
hostPC.Pawn = me
local realFindObject = UE.findObject
UE.findObject = function(path) if path and path:find("videotape_C_51", 1, true) then return tape end return realFindObject(path) end
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE._resetLookups()
local realClock = os.clock
local t0 = realClock()
local function at(dt) os.clock = function() return t0 + dt end return t0 + dt end
UE.beginFrame()
CarrySync.tickGuest(at(0))                       -- hooks the pawn's tick and the throw
CarrySync.tickGuest(at(0.3))                     -- and this look arms it: something of the host's is in the hand
local frame, threw = H.hooks[TICK_FN], H.hooks[THROW_FN]
check("a guest's game is listened to at its pawn's tick and at its own throws",
      type(frame) == "function" and type(threw) == "function", type(frame) .. ", " .. type(threw))
local function tick(pawn) if frame then frame({ get = function() return pawn end }) end end

local box = CarrySync._aimsAtBox
check("the aim test: a ray through the box within reach hits, one past it or too far does not",
      box({ X = 0, Y = 0, Z = 150 }, { X = 1, Y = 0, Z = 0 }, { X = 150, Y = 10, Z = 90 }) == true
      and box({ X = 0, Y = 0, Z = 150 }, { X = 0, Y = 1, Z = 0 }, { X = 150, Y = 10, Z = 90 }) == false
      and box({ X = 0, Y = 0, Z = 150 }, { X = 1, Y = 0, Z = 0 }, { X = 400, Y = 10, Z = 90 }) == false
      and box({ X = 0, Y = 0, Z = 150 }, { X = -1, Y = 0, Z = 0 }, { X = 150, Y = 10, Z = 90 }) == false)
aimFwd = { X = 0, Y = 1, Z = 0 }                 -- at a shelf beside the customer
tick(me)
check("aiming at a shelf, what the guest holds can be thrown as ever", tape["can be Interact with"] == true)
aimFwd = { X = 1, Y = 0, Z = 0 }
tick(me)
check("aiming at a customer who waits for a request, the game's own switch holds it in the hand (its Throw returns at once)",
      tape["can be Interact with"] == false)
local other = H.obj("Player_Character_C", { ["Object Hold"] = tape, Camera = cam,
    GetAddress = function() return 0x5102 end })
aimFwd = { X = 0, Y = 1, Z = 0 }
tick(other)
check("another player's tick does not give it back", tape["can be Interact with"] == false)
tick(me)
check("aiming elsewhere again, it can be thrown again - the same frame", tape["can be Interact with"] == true)
-- A customer who asked for nothing: a throw at them is a throw on the host too.
customer["Current Task"] = 9
CarrySync.tickGuest(at(0.6))                     -- the next look (four a second) sees nobody waiting
aimFwd = { X = 1, Y = 0, Z = 0 }
tick(me)
check("aiming at a customer who asked for nothing, nothing is held back", tape["can be Interact with"] == true)
customer["Current Task"] = 7
CarrySync.tickGuest(at(0.9))
aimFwd = { X = 0, Y = 1, Z = 0 }

-- The game's own glide to the hand has the switch off: not ours to end.
tape["can be Interact with"] = false
tick(me)
check("a switch the game itself turned off (a thing gliding to the hand) is not turned on by looking away",
      tape["can be Interact with"] == false)
tape["can be Interact with"] = true

-- Held back, then gone from the hand (the customer took it): the switch comes back.
aimFwd = { X = 1, Y = 0, Z = 0 }
tick(me)
check("(held back again, aimed at the customer)", tape["can be Interact with"] == false)
me["Object Hold"] = nil
CarrySync.tickGuest(at(1.2))
check("a thing held back that left the hand (the customer took it) gets its switch back",
      tape["can be Interact with"] == true, tostring(tape["can be Interact with"]))
tick(me)
check("and with an empty hand the frame hook does nothing", tape["can be Interact with"] == true)
me["Object Hold"] = tape
CarrySync.tickGuest(at(1.5))

-- MEASURED (17 Nov 2026, two copies): a tape held back, then put on the stack
-- while the next one in the hand was held back too, kept its switch off.
local tape2 = H.obj("videotape_C", { Role = 1, ["can be Interact with"] = true, GetAddress = function() return 0x7702 end })
tape2.GetFullName = function() return "videotape_C /Game/Store.Store:PersistentLevel.videotape_C_52" end
local findBoth = UE.findObject
UE.findObject = function(path) if path and path:find("videotape_C_52", 1, true) then return tape2 end return findBoth(path) end
aimFwd = { X = 1, Y = 0, Z = 0 }
tick(me)                                         -- the first tape, held back
me["Object Hold"] = tape2                        -- the game puts it on the stack and this one in the hand
tick(me)                                         -- and this one is held back too, before the next look
check("(both held back)", tape["can be Interact with"] == false and tape2["can be Interact with"] == false)
CarrySync.tickGuest(at(1.8))
check("a tape held back and then put on the stack gets its switch back, though another is held back now",
      tape["can be Interact with"] == true and tape2["can be Interact with"] == false,
      tostring(tape["can be Interact with"]) .. ", " .. tostring(tape2["can be Interact with"]))
customer["Current Task"] = 9                     -- the customer has what they wanted: nobody waits
CarrySync.tickGuest(at(2.1))
check("and when nobody waits any more, the one in the hand gets its switch back too",
      tape2["can be Interact with"] == true, tostring(tape2["can be Interact with"]))
-- REPORTED (18 Nov 2026, a real mouse at the return desk). MEASURED: with a
-- scanned tape in hand, a click on the next tape in the tray made the guest's
-- own game throw the held one. At a machine the host works nothing is thrown
-- by this game, wherever it aims - and it is armed before the tape arrives.
customer["Current Task"] = 9                     -- nobody waiting anywhere
me["Object Hold"] = nil
local realAtMachine = CarrySync._atMachine
CarrySync._atMachine = function() return true end
CarrySync.tickGuest(at(2.4))
me["Object Hold"] = tape                         -- the scanned tape arrives between two looks
aimFwd = { X = 0, Y = 1, Z = 0 }                 -- aimed at the tray, not at anybody
tick(me)
check("at a machine the host works, what a guest holds is held back wherever it aims - from the frame it arrives",
      tape["can be Interact with"] == false)
CarrySync._atMachine = function() return false end
CarrySync.tickGuest(at(2.7))
check("and got up from the machine, it can be thrown again", tape["can be Interact with"] == true)
CarrySync._atMachine = realAtMachine
aimFwd = { X = 1, Y = 0, Z = 0 }                 -- facing the customer again
customer["Current Task"] = 7
me["Object Hold"] = tape
UE.findObject = findBoth
CarrySync.tickGuest(at(3.0))

-- The click the hold-back answers: the game calls Throw, which returns at
-- once. Nothing left the hand, so nothing is "undone" (no hand animation).
if threw then threw({ get = function() return tape end }, { get = function() return me end }) end
CarrySync.fast(at(3.05))
check("a throw the game refused is left alone: nothing re-attached, the hand not set again",
      attaches == 0 and #holdSets == 0, ("%d attach(es), %d hand set(s)"):format(attaches, #holdSets))

-- A throw that got through (the frame hook not there yet): loose and
-- simulating here, still in this guest's hand on the host, a customer ahead.
attachedTo = nil
handSocket.children = {}
tape["Simulated Physics"] = true
me["Object Hold"] = nil
if threw then threw({ get = function() return tape end }, { get = function() return me end }) end
check("a throw of this guest's own is only noted by the hook", CarrySync.busy() == true and attaches == 0)
CarrySync.fast(at(3.1))
check("with a customer in front, the thing is back in the hand at once, its physics off first",
      attaches == 1 and attachedTo == handSocket and physicsOff == 1 and tape["Simulated Physics"] == false,
      ("%d attach(es), %d physics-off"):format(attaches, physicsOff))
check("and this game's own record of the hand has it again", #holdSets == 1 and holdSets[1] == tape and not CarrySync.busy(),
      ("%d hand set(s)"):format(#holdSets))

-- No customer in front: a throw is a throw.
customer.K2_GetActorLocation = function() return { X = 300, Y = -1200, Z = 90 } end      -- behind
attachedTo = nil
handSocket.children = {}
tape["Simulated Physics"] = true
if threw then threw({ get = function() return tape end }, { get = function() return me end }) end
CarrySync.fast(at(3.5))
check("with no customer in front, a throw is left to the host's answer as before", attaches == 1,
      ("%d attach(es)"):format(attaches))

-- Another player's throw is nothing of this guest's.
if threw then threw({ get = function() return tape end }, { get = function() return other end }) end
check("another player's throw is not noted", CarrySync.busy() == false)

os.clock = realClock
UE.findObject = realFindObject
hostPC.Pawn = savedPawn
H.staticObjects[TICK_FN], H.staticObjects[THROW_FN] = nil, nil
H.world.objects["AI_Client_Character_C"] = nil
H.theWorld.NetDriver.ServerConnection = nil
UE._resetLookups()
CarrySync.reset()
UE.beginFrame()
end)()

-- ------------------------------------ carrying: the hand, the stack, the slots --
-- REPORTED (17 Nov 2026, 1.9.4, the guest's screen): a fan of tapes in the
-- left hand, one in the right, the counter "1/10". MEASURED: the guest's game
-- had two tapes on the hand socket (the host: one in hand, one stacked), its
-- own record of hand and stack empty, every shelf slot empty.
;(function()
print("\n-- carrying: the guest's hand, stack, counter, wheel and shelf slots are the host's --")
local CarrySync = require("carrysync")
CarrySync.reset()
local function fname(s) return { ToString = function() return s end } end
local function socket(name)
    local s = H.obj("SceneComponent", { __isActor = false, children = {},
        GetNumChildrenComponents = function(self) return #self.children end,
        GetChildComponent = function(self, i) return self.children[i + 1] end })
    s.GetFName = function() return fname(name) end
    return s
end
local function array(list)
    local a = { items = list or {} }
    function a:ForEach(fn) for i, v in ipairs(self.items) do fn(i, { get = function() return v end }) end end
    function a:Empty() self.items = {} end
    function a:GetArrayNum() return #self.items end
    return setmetatable(a, { __newindex = function(t, k, v)
        if type(k) == "number" then rawget(t, "items")[k] = v else rawset(t, k, v) end
    end })
end
local hand, stackSock = socket("AttachObject Socket"), socket("AttachObject Inventory Socket")
local holdCalls = {}
local me = H.obj("Player_Character_C", { ["AttachObject Socket"] = hand, ["AttachObject Inventory Socket"] = stackSock,
    ["Objects Inventory"] = array({}), ["In Inspector"] = false,
    K2_GetActorLocation = function() return { X = 880, Y = -1350, Z = 92 } end })
me["Set Object Hold"] = function(self, o) holdCalls[#holdCalls + 1] = o self["Object Hold"] = o end
hand.GetOwner, stackSock.GetOwner = function() return me end, function() return me end

-- A tape of the host's: where it hangs here (`sock`, `rel`) and where the host has it.
local function tape(sock, rel, hostSock, hostRel)
    local root = H.obj("SceneComponent", { __isActor = false, RelativeLocation = rel })
    local t = H.obj("videotape_C", { RootComponent = root, Role = 1,
        AttachmentReplication = { AttachParent = me, AttachComponent = hostSock, AttachSocket = fname("None"),
                                  LocationOffset = hostRel, RotationOffset = { Pitch = 0, Yaw = 0, Roll = 0 } } })
    root.GetOwner = function() return t end
    root.attached = sock
    root.GetAttachParent = function(self) return self.attached end
    root.K2_SetRelativeLocationAndRotation = function(self, loc) self.RelativeLocation = { X = loc.X, Y = loc.Y, Z = loc.Z } end
    t.K2_GetActorLocation = function() return { X = 880, Y = -1350, Z = 160 } end
    t.K2_AttachToComponent = function(_, comp)
        if root.attached then
            local kids = root.attached.children
            for i = #kids, 1, -1 do if kids[i] == root then table.remove(kids, i) end end
        end
        root.attached = comp
        comp.children[#comp.children + 1] = root
    end
    if sock then sock.children[#sock.children + 1] = root end
    return t, root
end
local HANDPOS = { X = -68.5, Y = 21, Z = 8 }
-- A: on the hand here, stacked (hidden) on the host. B: on the hand on both. C, D: the fan on both.
local A, rootA = tape(hand, HANDPOS, stackSock, { X = 0, Y = 0, Z = -500 })
local B = tape(hand, HANDPOS, hand, HANDPOS)
local C = tape(stackSock, { X = -68.5, Y = -26.2, Z = -2.6 }, stackSock, { X = -68.5, Y = -26.2, Z = -2.6 })
local D = tape(stackSock, { X = -68.5, Y = -21.0, Z = -1.6 }, stackSock, { X = -68.5, Y = -21.0, Z = -1.6 })
me["Object Hold"] = A                                      -- this game's record: the wrong one, nothing stacked
-- The counter is the HUD's own child (UI_Player_Interface "UI_InventoryHand"):
-- reached through the HUD each time, never by listing every object of its
-- class (a walk of every object) and never kept from one look to the next.
local counted = {}
local retiredHuds, savedHuds = {}, H.world.objects["UI_Player_Interface_C"]
for _, o in pairs(H.byName) do
    if o.__class == "UI_Player_Interface_C" and not o.__garbage then
        retiredHuds[#retiredHuds + 1] = o
        o.__dead, o.__garbage = true, true
    end
end
H.world.objects["UI_Player_Interface_C"] = nil
local counter = H.obj("UI_InventoryHand_C", { __isActor = false,
    ["Update Inventory"] = function(_, ...) counted[#counted + 1] = { args = select("#", ...), hold = (...) } end })
local hudWidget = H.spawn("UI_Player_Interface_C", { UI_InventoryHand = counter })
local realFindAllOf = FindAllOf
FindAllOf = function(name)
    if name == "UI_InventoryHand_C" then error("listing every UI_InventoryHand_C walks every object (PROJECT.md 5)") end
    return realFindAllOf(name)
end
UE._resetLookups()
require("hud").find(true)

local savedPawn = hostPC.Pawn
hostPC.Pawn = me
local realFindAll = UE.findAll
local shelfAt = { X = 770, Y = -1350, Z = 0 }
local slotTape = nil                                       -- the tape lying in the shelf's slot, here
local slot = H.obj("Shelve_Container_C", { __isActor = false,
    K2_GetComponentLocation = function() return { X = 789, Y = -1314, Z = 92 } end })
local slot2 = H.obj("Shelve_Container_C", { __isActor = false,                 -- the next slot, 18 cm along
    K2_GetComponentLocation = function() return { X = 789, Y = -1332, Z = 92 } end })
local shelf = H.obj("Shelf_Movie_6Row_02_C", { K2_GetActorLocation = function() return shelfAt end,
    ["All Selve Containers"] = { ForEach = function(_, fn)
        fn(1, { get = function() return slot end })
        fn(2, { get = function() return slot2 end })
    end } })
UE.findAll = function(short)
    if short == "Shelve_Container_C" then error("listing every slot walks every object (1.9.2: 155 ms)") end
    if short == "Shelve_C" then return { shelf } end
    if short == "Cartridge_Base_C" then return slotTape and { slotTape } or {} end
    return realFindAll(short)
end
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE._resetLookups()
local realClock = os.clock
local t0 = realClock()
local function at(dt) os.clock = function() return t0 + dt end return t0 + dt end

UE.beginFrame()
CarrySync.tickGuest(at(5))
CarrySync.tickGuest(at(5.3))
check("a tape on this guest's hand that the host has in the stack goes to the stack, at the host's place",
      rootA.attached == stackSock and rootA.RelativeLocation.Z == -500 and #hand.children == 1,
      ("on %s, Z %s, %d on the hand"):format(tostring(rootA.attached and rootA.attached:GetFName():ToString()),
                                            tostring(rootA.RelativeLocation.Z), #hand.children))
CarrySync.tickGuest(at(5.6))
local inv = me["Objects Inventory"].items
check("this game's record: the host's tape in hand (through the game's own setter)",
      me["Object Hold"] == B and holdCalls[#holdCalls] == B, ("%d call(s)"):format(#holdCalls))
check("and the stack in the fan's order, nearest the hand first, the hidden one last",
      #inv == 3 and inv[1] == D and inv[2] == C and inv[3] == A,
      ("%d stacked"):format(#inv))
check("and the game's counter is told (1 + 3 of 10, as the base game shows), found through the HUD",
      #counted == 1 and counted[1].hold == B, ("%d update(s)"):format(#counted))
local calls = #holdCalls
CarrySync.tickGuest(at(6))
CarrySync.tickGuest(at(6.3))
check("a record that agrees is left alone", #holdCalls == calls and #counted == 1,
      ("%d setter call(s), %d update(s)"):format(#holdCalls - calls, #counted))


-- Held up to look at (F): the record is this game's own while it looks.
me["Object Hold"] = A
me["In Inspector"] = true
CarrySync.tickGuest(at(7))
CarrySync.tickGuest(at(7.3))
check("not while this guest inspects a tape (F)", me["Object Hold"] == A, "the record was changed")
me["In Inspector"] = false
me["Object Hold"] = B

-- Empty-handed on the host, a tape in hand in this game's record: the
-- setter is called WITH its (empty) argument, and the record is empty.
local emptyArgs = nil
local me2 = H.obj("Player_Character_C", { ["AttachObject Socket"] = socket("AttachObject Socket"),
    ["AttachObject Inventory Socket"] = socket("AttachObject Inventory Socket"),
    ["Objects Inventory"] = array({}), ["In Inspector"] = false,
    K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 92 } end })
me2["Set Object Hold"] = function(self, ...) emptyArgs = select("#", ...) self["Object Hold"] = (...) end
me2["Object Hold"] = H.obj("videotape_C", { Role = 1, AttachmentReplication = {} })
hostPC.Pawn = me2
UE.beginFrame()                                           -- forget the pawn this frame looked up
CarrySync.tickGuest(at(7.6))
CarrySync.tickGuest(at(7.9))
check("a hand empty on the host empties this game's record (the setter gets its empty argument)",
      me2["Object Hold"] == nil and emptyArgs == 1, ("args %s"):format(tostring(emptyArgs)))
check("and the counter is told with its empty argument too (a call with none is undefined in UE4SS)",
      #counted == 2 and counted[2].args == 1 and counted[2].hold == nil,
      ("%d update(s), args %s"):format(#counted, tostring(counted[2] and counted[2].args)))
hostPC.Pawn = me
UE.beginFrame()

-- The shelf beside this guest: the slot this game thinks empty holds the
-- tape lying in it; the one it lists as holding a tape now on someone, not.
local sroot = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = 789, Y = -1314, Z = 92 } })
slotTape = H.obj("videotape_C", { RootComponent = sroot, Role = 1 })
slotTape.K2_GetActorLocation = function() return sroot.RelativeLocation end
slotTape.GetAttachParentActor = function() return nil end
slot2["Object owning of this container"] = slotTape       -- this game put it in the next slot; it lies in the first
for dt = 8, 8.5, 0.25 do CarrySync.tickGuest(at(dt)) end      -- beside a shelf: the first look at it (within 0.5 s)
check("a shelf slot this game thinks empty holds the tape lying in it (as on the host)",
      slot["Object owning of this container"] == slotTape, tostring(slot["Object owning of this container"]))
check("and the next slot, 18 cm away, no longer lists that tape", slot2["Object owning of this container"] == nil,
      tostring(slot2["Object owning of this container"]))
sroot.AttachParent = hand                                 -- taken: now on someone
slotTape.GetAttachParentActor = function() return me end
for dt = 10, 11, 0.25 do CarrySync.tickGuest(at(dt)) end
check("and is empty again once that tape is on someone", slot["Object owning of this container"] == nil,
      tostring(slot["Object owning of this container"]))

-- Nothing of the engine's is kept from one pass to the next. That tape is
-- destroyed and collected (a customer rented it) and another lies in the
-- slot: a reference kept from an earlier pass would now point into freed
-- memory (the 1.7.0 guest crashes). Every touch of the dead one is counted.
local touched = {}
local gone = slotTape
for k in pairs(gone) do gone[k] = nil end
setmetatable(gone, { __index = function(_, k) touched[#touched + 1] = tostring(k) return nil end })
local nroot = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = 789, Y = -1314, Z = 92 } })
slotTape = H.obj("videotape_C", { RootComponent = nroot, Role = 1 })
slotTape.K2_GetActorLocation = function() return nroot.RelativeLocation end
slotTape.GetAttachParentActor = function() return nil end
for dt = 12, 17, 0.25 do UE.beginFrame() CarrySync.tickGuest(at(dt)) end       -- each tape's turn comes within 4 s
check("a tape destroyed since the last pass is never touched again (the list is asked for afresh)",
      #touched == 0 and slot["Object owning of this container"] == slotTape,
      ("touched %d time(s): %s"):format(#touched, table.concat(touched, ", ")))
-- STILL OPEN: rare slot passes of 10-18 ms in the game. Whether those are the
-- full passes is for the game to say: rt.diag keeps the longest of each kind apart.
check("rt.diag tells the longest full slot pass from the longest of the others",
      (CarrySync._stats().slotFull or 0) >= 1 and CarrySync.statusLines()[1]:find("full pass", 1, true) ~= nil
      and CarrySync._stats().slotCostPart ~= nil,
      CarrySync.statusLines()[1])

-- Each part has its own crash switch (safety.lua): the slot pass failing again
-- and again is switched off by itself, and the hands are still put right.
local Safety = require("safety")
local SLOT_OP = "filling a guest's shelf slots from the tapes that lie in them (guest)"
local findAllBeforeBoom = UE.findAll
UE.findAll = function(short)
    if short == "Cartridge_Base_C" then error("the slot pass fails") end
    return findAllBeforeBoom(short)
end
for dt = 18, 26, 0.5 do UE.beginFrame() CarrySync.tickGuest(at(dt)) end        -- the tapes' turn is one pass in four
UE.findAll = findAllBeforeBoom
A:K2_AttachToComponent(hand)                              -- this game puts A on the hand again; the host: stacked
for dt = 27, 28, 0.25 do UE.beginFrame() CarrySync.tickGuest(at(dt)) end
check("the slot pass failing again and again switches off only itself: the hands are still put right",
      Safety.isBlocked(SLOT_OP) and not Safety.isBlocked("matching what a guest carries to the host (guest)")
      and rootA.attached == stackSock,
      ("slots blocked %s, A on %s"):format(tostring(Safety.isBlocked(SLOT_OP)),
                                           tostring(rootA.attached and rootA.attached:GetFName():ToString())))
Safety.reset()

-- The mouse wheel: the guest's game turned its stack; the host turns its copy
-- as often - counted, so a repeat or a resend is not a second turn.
local turned = 0
local gp = H.obj("Player_Character_C", {})
gp["Scroll Intenvory to set next Object Hold"] = function() turned = turned + 1 end
local gpc = H.obj("Core_Player_Controller_C", {})
local function asGuestStub(_, fn) fn() return true, 0 end
CarrySync.onGuestScroll(gpc, gp, { Pitch = 0, Yaw = 1, Roll = 125 }, asGuestStub)
CarrySync.onGuestScroll(gpc, gp, { Pitch = 0, Yaw = 1, Roll = 125 }, asGuestStub)   -- the resend
check("a guest's turn of the wheel turns the host's copy of its stack once, a resend not again", turned == 1,
      ("%d turn(s)"):format(turned))
CarrySync.onGuestScroll(gpc, gp, { Pitch = 0, Yaw = 4, Roll = 125 }, asGuestStub)   -- two packets lost on the way
check("turns whose packets were lost are made up from the count", turned == 4, ("%d turn(s)"):format(turned))

-- MEASURED (2 Dec 2026, the user stacking and putting away on a guest through
-- 150 ms / 10% loss, clicks every 0.4-0.9 s): hand and stack agreed before 25
-- of 35 clicks - the record was only put right SETTLE (1.2 s) after the LAST
-- press, which a player who keeps clicking never gets to. The host answers
-- each press with its counts; answered, and the host's record here caught up
-- with them, the guest is put right before the next click.
do
    local Chan = require("rpcchan")
    local function wrongRecord() me["Object Hold"] = A end   -- host: B in hand, D, C, A stacked
    -- A burst: a press every 0.5 s, each answered 0.2 s later.
    local fixedAt, misses = {}, 0
    for i = 1, 6 do
        local t = 40 + (i - 1) * 0.5
        wrongRecord()
        at(t)
        CarrySync.pressed()
        CarrySync.sent(100 + i)
        CarrySync.tickGuest(at(t + 0.1))
        if me["Object Hold"] ~= A then misses = misses + 1 end      -- corrected before the answer: wrong
        at(t + 0.2)
        CarrySync._onAnswer({ s = tostring(100 + i), h = "1", n = "3" })
        CarrySync.tickGuest(at(t + 0.21))
        if me["Object Hold"] == B then fixedAt[#fixedAt + 1] = i end
    end
    check("a burst of clicks 0.5 s apart: nothing is corrected while a press is unanswered",
          misses == 0, ("%d corrected early"):format(misses))
    check("and the record is the host's 10 ms after each answer - before the next click, every time",
          #fixedAt == 6, ("%d of 6"):format(#fixedAt))
    -- An answer whose counts the replicated record here has not caught up with yet: wait.
    wrongRecord()
    at(44.0)
    CarrySync.pressed()
    CarrySync.sent(120)
    at(44.2)
    CarrySync._onAnswer({ s = "120", h = "1", n = "4" })
    CarrySync.tickGuest(at(44.21))
    CarrySync.tickGuest(at(44.5))
    check("answered, but the host's tapes have not all arrived here: left alone", me["Object Hold"] == A, "corrected")
    CarrySync.tickGuest(at(45.3))
    CarrySync.tickGuest(at(45.6))
    check("and put right SETTLE after the press all the same (two looks in a row, as before)", me["Object Hold"] == B, "never corrected")
    -- Two presses out, the answer to the first only (the second's is late or lost).
    wrongRecord()
    at(46.0)
    CarrySync.pressed() CarrySync.sent(121)
    at(46.3)
    CarrySync.pressed() CarrySync.sent(122)
    at(46.4)
    CarrySync._onAnswer({ s = "121", h = "1", n = "3" })
    CarrySync.tickGuest(at(46.45))
    check("one press answered and a later one not: still left alone (that click's own result is on its way)",
          me["Object Hold"] == A, "corrected")
    CarrySync._onAnswer({ s = "122", h = "1", n = "3" })
    CarrySync.tickGuest(at(46.6))
    check("answered too: put right", me["Object Hold"] == B, "not corrected")
    -- A press whose answer never comes (the host did not act on it) holds nothing up past SETTLE.
    wrongRecord()
    at(48.0)
    CarrySync.pressed() CarrySync.sent(123)
    CarrySync.tickGuest(at(48.5))
    check("a press with no answer: nothing before SETTLE", me["Object Hold"] == A, "corrected")
    CarrySync.tickGuest(at(49.3))
    CarrySync.tickGuest(at(49.6))
    check("and the old way after it", me["Object Hold"] == B, "not corrected")
    check("hud.lua is told a press is out, and told when it is not",
          (function() at(50.0) CarrySync.pressed() CarrySync.sent(124) return CarrySync.awaitingAnswer() end)() == true
          and (function() CarrySync._onAnswer({ s = "124", h = "1", n = "3" }) return CarrySync.awaitingAnswer() end)() == false)
    CarrySync.tickGuest(at(51.5))
    -- The host's side: the answer carries the guest pawn's counts on the host.
    local sentTo = {}
    local sendWas = Chan.sendTo
    Chan.sendTo = function(pc, t, f) sentTo[#sentTo + 1] = { pc = pc, t = t, f = f } return true end
    local forced = 0
    local function item() return H.obj("videotape_C", { ForceNetUpdate = function() forced = forced + 1 end }) end
    local hp = H.obj("Player_Character_C", { ["Object Hold"] = item(), ["Objects Inventory"] = array({ item(), item() }),
        ForceNetUpdate = function() forced = forced + 1 end })
    local gpc = H.obj("Core_Player_Controller_C", { Pawn = hp })
    CarrySync.answer(gpc, 7)
    Chan.sendTo = sendWas
    check("the host answers a guest's press with that guest's hand and stack, and sends them at once",
          #sentTo == 1 and sentTo[1].t == "ca" and sentTo[1].f.s == "7" and sentTo[1].f.h == "1" and sentTo[1].f.n == "2"
          and forced == 4, sentTo[1] and ("%s h=%s n=%s, %d forced"):format(sentTo[1].t, sentTo[1].f.h, sentTo[1].f.n, forced) or "nothing sent")
end

os.clock = realClock
UE.findAll = realFindAll
hostPC.Pawn = savedPawn
H.theWorld.NetDriver.ServerConnection = nil
FindAllOf = realFindAllOf
hudWidget.__dead, hudWidget.__garbage = true, true
H.world.objects["UI_Player_Interface_C"] = savedHuds
for _, o in ipairs(retiredHuds) do o.__dead, o.__garbage = nil, nil end
UE._resetLookups()
CarrySync.reset()
UE.beginFrame()
end)()

-- ---------------------------------------- the till: a guest's own bills --
-- REPORTED (17 Nov 2026): counting change as a guest "felt wrong" and was
-- "very laggy". The game's own click on a drawer stack spawns the bill and
-- then asks for the GameMode before anything else (bp/CheckOut.txt @3313): on
-- a guest it stops there, the bill left lying on its stack. tillmoney.lua
-- finishes the click with the game's own functions and swaps the host's bill
-- in unseen.
;(function()
print("\n-- till money: a guest's own bill slides at once; the host's copy is swapped in unseen --")
local TillMoney = require("tillmoney")
TillMoney.reset()
local function array(list)
    local a = { items = list or {} }
    function a:ForEach(fn) for i, v in ipairs(self.items) do fn(i, { get = function() return v end }) end end
    function a:Empty() self.items = {} end
    return setmetatable(a, { __newindex = function(self, k, v)
        if type(k) == "number" then rawget(self, "items")[k] = v else rawset(self, k, v) end
    end })
end
local about = {}                                           -- every bill and coin in this game
local function money(role, at)
    local m = H.obj("Money_5bucks_C", { Role = role, bHidden = false, at = at })
    m.K2_GetActorLocation = function(self) return self.at end
    m.SetActorEnableCollision = function(self, on) self.collision = on end
    m.SetActorHiddenInGame = function(self, hidden) self.bHidden = hidden end
    m.K2_DestroyActor = function(self) self.__dead = true end
    m.GetTransform = function(self)
        return { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = self.at, Scale3D = { X = 1, Y = 1, Z = 1 } }
    end
    m["Move object to locations"] = function(self, who, path, times) self.slide = { who = who, path = path, times = times } end
    m["Play Moving Sound"] = function(self) self.moved = true end
    m["Play Deposit Sound"] = function(self) self.landed = true end
    about[#about + 1] = m
    return m
end
local STACK = { X = 1708, Y = -1573, Z = 98 }
local stack = money(3, STACK)
local onTable = array({})
local displays = 0
local co = H.obj("CheckOut_C", { ["Array Money Base ref"] = array({ stack }), ["Array of Spawned Money on table ref"] = onTable,
    ["Actual Payback"] = 0, ["Money to Payback"] = 900 })
co["Adjust Payback Money value"] = function(self, _, add) self["Actual Payback"] = self["Actual Payback"] + (add and 500 or -500) end
co["Refresh Display"] = function() displays = displays + 1 end
co["Return Stack Height"] = function(_, out)
    out.Rotation, out.Translation, out.Scale3D = { X = 0, Y = 0, Z = 0, W = 1 }, { X = 1670, Y = -1519, Z = 90 }, { X = 1, Y = 1, Z = 1 }
end
local realFindAll, realFindFirst = UE.findAll, UE.findFirst
UE.findAll = function(short)
    if short == "Money_Base_C" then
        local live = {}
        for _, m in ipairs(about) do if not m.__dead then live[#live + 1] = m end end
        return live
    end
    return realFindAll(short)
end
UE.findFirst = function(short) if short == "CheckOut_C" then return co end return realFindFirst(short) end
H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
UE._resetLookups()
local realClock = os.clock
local t0 = realClock()
local function at(dt) os.clock = function() return t0 + dt end return t0 + dt end
at(0)
UE.beginFrame()

-- The game's own click, as far as it gets on a guest: a new bill on the stack.
local bill = money(3, { X = STACK.X, Y = STACK.Y, Z = STACK.Z })
TillMoney._finishLeft(co, stack)
local s = bill.slide
check("the bill the game's own click left on the stack goes on the till's list, and the change counted follows",
      onTable.items[1] == bill and co["Actual Payback"] == 500 and displays >= 1 and co["User can close the Cash Drawer"] == false,
      ("listed %s, counted %s, %d redraw(s)"):format(tostring(onTable.items[1] == bill), tostring(co["Actual Payback"]), displays))
check("it slides onto the counter with the game's own animation: up off the stack, across, down, 0.1 / 0.2 / 0.1 s",
      s ~= nil and s.who == bill and #s.path == 3 and s.path[1].Translation.Z == 106 and s.path[1].Translation.X == 1708
      and s.path[2].Translation.Z == 98 and s.path[2].Translation.X == 1670 and s.path[3].Translation.Z == 90
      and s.times[1] == 0.1 and s.times[2] == 0.2 and s.times[3] == 0.1 and bill.moved == true and bill.collision == false,
      s and ("%d waypoint(s)"):format(#s.path) or "no slide")
check("the host's older numbers wait a moment after the click, and no longer", TillMoney.holding() == true, "not held")
at(0.5)
check("and no longer than that", TillMoney.holding() == false, "still held")

-- The host's own bill arrives, in the middle of its slide: hidden here, and solid no more.
local copy = money(1, { X = 1690, Y = -1545, Z = 101 })
UE.beginFrame()
TillMoney.tickGuest(at(0.55))
check("the host's bill is hidden as it arrives - this guest's twin already lies where it will lie",
      copy.bHidden == true and copy.collision == false and bill.bHidden == false and bill.landed == true,
      ("copy hidden %s, twin landed %s"):format(tostring(copy.bHidden), tostring(bill.landed)))
-- Somebody else's bill (no twin of this guest's): left as it is.
local theirs = money(1, { X = 1660, Y = -1519, Z = 90 })
UE.beginFrame()
TillMoney.tickGuest(at(1.0))
check("a bill of the host's with no twin here (someone else's counting) stays visible", theirs.bHidden == false, "hidden")
theirs.__dead = true

-- The host takes its bill back, or clears the counter: the twin goes with it.
copy.__dead = true
UE.beginFrame()
TillMoney.tickGuest(at(1.5))
check("the host's bill gone takes the twin with it, off the till's list too",
      bill.__dead == true and #onTable.items == 0, ("twin gone %s, %d listed"):format(tostring(bill.__dead), #onTable.items))

-- A click the host never made a bill for (lost, or the store could not pay it).
local bill2 = money(3, { X = STACK.X, Y = STACK.Y, Z = STACK.Z })
UE.beginFrame()
at(2.0)
TillMoney._finishLeft(co, stack)
UE.beginFrame()
TillMoney.tickGuest(at(3.0))
check("a twin waits for the host's bill", bill2.__dead ~= true and onTable.items[1] == bill2, "taken off too soon")
UE.beginFrame()
TillMoney.tickGuest(at(5.0))
check("and is taken off the counter again when the host never makes one",
      bill2.__dead == true and #onTable.items == 0, ("gone %s, %d listed"):format(tostring(bill2.__dead), #onTable.items))

-- ONLY ONE MADE AFTER THE CLICK (found reading the code, 2 Dec 2026): a bill
-- of the host's that already lay on the counter when this guest clicked was
-- taken for the click's copy and hidden - and the real copy, arriving after,
-- stayed in view beside the twin.
local early = money(1, { X = 1660, Y = -1519, Z = 90 })        -- the host's, on the counter already
local bill3 = money(3, { X = STACK.X, Y = STACK.Y, Z = STACK.Z })
UE.beginFrame()
at(6.0)
TillMoney._finishLeft(co, stack)
UE.beginFrame()
TillMoney.tickGuest(at(6.1))
check("a bill of the host's already on the counter at the click is not taken for that click's copy",
      early.bHidden == false and bill3.__dead ~= true and TillMoney._twins()[1] and TillMoney._twins()[1].copy == nil,
      ("the earlier bill hidden %s"):format(tostring(early.bHidden)))
local copy3 = money(1, { X = 1690, Y = -1545, Z = 101 })
UE.beginFrame()
TillMoney.tickGuest(at(6.3))
check("the one the host makes after the click is, and the earlier one stays in view",
      copy3.bHidden == true and early.bHidden == false and bill3.bHidden == false,
      ("copy hidden %s, earlier hidden %s"):format(tostring(copy3.bHidden), tostring(early.bHidden)))

os.clock = realClock
UE.findAll, UE.findFirst = realFindAll, realFindFirst
H.theWorld.NetDriver.ServerConnection = nil
TillMoney.reset()
UE._resetLookups()
UE.beginFrame()
end)()

-- ------------------------------------- the native frame: off unless asked --
-- RewindNative 4 can hand UE4SS a callback for every engine tick; all it runs
-- yet is a dev probe, and it has not been recorded as run in the game. A boot
-- with config.lua saying nothing about it must not register it (main.lua).
-- (A function of its own: the main chunk is at Lua's limit of 200 locals.)
;(function()
    print("\n-- the native per-frame callback --")
    local NativeF = require("native")
    NativeF._fake({ rt_frame_stats = function() return 0, 0, 0, 0, 0, 0, 0, 0, 0 end })
    local f = NativeF.frameStats()
    check("the mod's boot does not register the native per-frame callback unless config.lua asks for it",
          f ~= nil and f.registered == false and tostring(f.why):find("NativeFrame", 1, true) ~= nil,
          f and tostring(f.why) or "no stats")
    NativeF._fake(nil)
end)()

-- REPORTED (3 Dec 2026): "check out is still glitchy when they place stuff and
-- when it gets scanned". MEASURED: on the guest the counter items moved every
-- 118-228 ms in 25 cm jumps (the host: every 11 ms) - a prop is sent ten times
-- a second. While the game glides a thing ("Move object to locations") the
-- host sends it sixty times a second, for the glide's own length, then not.
;(function()
    print("\n-- a glide, sent oftener --")
    local Machines = require("machines")
    local FN = "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C:Move object to locations"
    H.staticObjects[FN] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x5150 end })
    local FN1 = "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C:Move object to a location"
    H.staticObjects[FN1] = H.obj("Function", { __isActor = false, GetAddress = function() return 0x5151 end })
    local conn = H.theWorld.NetDriver.ServerConnection
    H.theWorld.NetDriver.ServerConnection = nil
    local clockWas, t = os.clock, 1.0e7
    os.clock = function() return t end
    local forced = 0
    local item = H.obj("Product_Snack_C", { NetUpdateFrequency = 10.0, MinNetUpdateFrequency = 2.0,
        ForceNetUpdate = function() forced = forced + 1 end })
    local findWas = UE.findObject
    UE.findObject = function(p) if p == UE.pathOf(item) then return item end return findWas(p) end
    Machines.tickHost(t)
    local hook = H.hooks[FN]
    local times = { ForEach = function(_, fn) fn(1, 0.6) fn(2, 0.5) end }
    if hook then hook(item, {}, times) end
    check("a thing the host's game glides (the counter, the scan to the bag) is sent sixty times a second",
          hook ~= nil and item.NetUpdateFrequency == 60 and item.MinNetUpdateFrequency == 30 and forced == 1,
          tostring(hook ~= nil) .. " " .. tostring(item.NetUpdateFrequency) .. " " .. forced)
    t = t + 1.0
    Machines.tickHost(t)
    local still = item.NetUpdateFrequency
    t = t + 1.0
    Machines.tickHost(t)
    check("... for the length of its glide, and then as it was",
          still == 60 and item.NetUpdateFrequency == 10.0 and item.MinNetUpdateFrequency == 2.0
          and next(Machines._gliding()) == nil, tostring(still) .. " " .. tostring(item.NetUpdateFrequency))
    -- The scanner's glide to one place (Scanner.txt @1130): its one time.
    local one = H.hooks[FN1]
    if one then one(item, item, nil, nil, {}, 0.5, {}) end
    local boosted1 = item.NetUpdateFrequency
    t = t + 0.95
    Machines.tickHost(t)
    check("... and the scanner's glide to one place, for its one time",
          one ~= nil and boosted1 == 60 and item.NetUpdateFrequency == 10.0,
          tostring(one ~= nil) .. " " .. tostring(boosted1) .. " " .. tostring(item.NetUpdateFrequency))
    H.staticObjects[FN1] = nil
    UE.findObject = findWas
    os.clock = clockWas
    H.theWorld.NetDriver.ServerConnection = conn
    H.staticObjects[FN] = nil
end)()

-- REPORTED (3 Dec 2026, a guest): "when they place tapes and other stuff down
-- its still laggy". MEASURED: the host moved each placed thing every 11-13 ms,
-- the guest every 112-123 ms in jumps of 25 cm and more - a prop reaches a
-- guest ten times a second, and the engine draws it where each update puts
-- it. The guest now draws the glide itself between the host's updates
-- (propsmooth.lua), and leaves alone what jumped, what something holds, and
-- what its own game moves.
;(function()
    print("\n-- things the host moves glide on a guest's screen --")
    local PS = require("propsmooth")
    PS.reset()
    local conn = H.theWorld.NetDriver.ServerConnection
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
    local function item(x, y, z)
        local root = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = x, Y = y, Z = z },
            RelativeRotation = { Pitch = 0, Yaw = 0, Roll = 0 }, flushes = 0 })
        root.SetAbsolute = function(self) self.flushes = self.flushes + 1 end
        return H.obj("videotape_C", { RootComponent = root, bHidden = false, ["can be Pick Up"] = true }), root
    end
    local a, root = item(100, 0, 60)
    local path = UE.pathOf(a)
    PS._track(path, 100, 0, 60, 0, 0, 0, 10.0)
    PS._tracked()[path].atTill = true
    PS._frame(10.0)
    local still = root.flushes
    root.RelativeLocation = { X = 130, Y = 0, Z = 60 }
    root.RelativeRotation = { Pitch = 0, Yaw = 20, Roll = 0 }
    PS._frame(10.1)
    local x1 = root.RelativeLocation.X
    PS._frame(10.15)
    local x2, yaw2 = root.RelativeLocation.X, root.RelativeRotation.Yaw
    PS._frame(10.21)
    local x3, yaw3 = root.RelativeLocation.X, root.RelativeRotation.Yaw
    local tEnd = nil
    for k = 1, 30 do
        PS._frame(10.21 + k * 0.016)
        if root.RelativeLocation.X == 130 and not PS._tracked()[path].gliding then tEnd = 10.21 + k * 0.016 break end
    end
    check("an update from the host is drawn as a glide from where the thing was to where the host put it, ending exactly there",
          still == 0 and x1 == 100 and x2 > 100 and x3 > x2 and x3 < 130 and yaw2 > 0 and yaw3 > yaw2
          and tEnd ~= nil and tEnd < 10.45 and root.RelativeRotation.Yaw == 20,
          ("%s %s %s %s %s end=%s"):format(tostring(still), tostring(x1), tostring(x2), tostring(x3), tostring(yaw2), tostring(tEnd)))
    PS._frame(10.5)
    local fl = root.flushes
    root.RelativeLocation = { X = 430, Y = 0, Z = 60 }
    PS._frame(10.55)
    check("a thing put somewhere else (a jump of more than 2 m) is not glided there",
          root.RelativeLocation.X == 430 and root.flushes == fl, tostring(root.flushes - fl))
    root.RelativeLocation = { X = 460, Y = 0, Z = 60 }
    PS._frame(10.6)
    root.AttachParent = H.obj("SceneComponent", { __isActor = false })
    root.RelativeLocation = { X = 5, Y = 0, Z = 0 }
    local flA = root.flushes
    PS._frame(10.62)
    PS._frame(10.65)
    check("a thing taken into a hand or a basket mid-glide is left to what holds it",
          root.RelativeLocation.X == 5 and root.flushes == flA and PS._tracked()[path].held == true,
          tostring(root.RelativeLocation.X))
    -- ... and when the basket lets go (a customer laying it on the counter),
    -- where it is is where it starts, and the next update is glided.
    root.AttachParent = nil
    root.RelativeLocation = { X = 1561, Y = -1520, Z = 60 }
    PS._frame(10.8)
    local flB = root.flushes
    root.RelativeLocation = { X = 1581, Y = -1514, Z = 78 }
    PS._frame(10.9)
    local xs = root.RelativeLocation.X
    PS._frame(10.97)
    local xm = root.RelativeLocation.X
    check("a thing a customer takes out of the basket glides up to the counter from its first update",
          root.flushes == flB + 2 and xs == 1561 and xm > 1561 and xm < 1581 and PS._tracked()[path].held == false,
          ("%s %s flushes+%d"):format(tostring(xs), tostring(xm), root.flushes - flB))
    check("... and on the guest it can be scanned there but not picked up, as on the host",
          a["can be Pick Up"] == false, tostring(a["can be Pick Up"]))
    local b, rootB = item(0, 0, 0)
    b["Timeline Move Animation"] = H.obj("TimelineComponent", { __isActor = false, IsPlaying = function() return true end })
    PS._track(UE.pathOf(b), 0, 0, 0, 0, 0, 0, 11.0)
    rootB.RelativeLocation = { X = 20, Y = 0, Z = 0 }
    PS._frame(11.0)
    check("a thing the guest's own game is moving is left to it",
          rootB.RelativeLocation.X == 20 and rootB.flushes == 0, tostring(rootB.flushes))
    -- Which things: the ones near the checkout, found by one query - not
    -- what a hand holds, not a hidden one.
    PS.reset()
    local KSL = "/Script/Engine.Default__KismetSystemLibrary"
    local PICK = "/Game/VideoStore/core/blueprint/PickupActor.PickupActor_C"
    local loose = item(1000, 0, 90)
    local held, heldRoot = item(1010, 0, 90)
    heldRoot.AttachParent = H.obj("SceneComponent", { __isActor = false, GetOwner = function() return H.byName["basket_owner"] end })
    local me = H.obj("Player_Character_C", {})
    local mineItem, mineRoot = item(1030, 0, 90)
    mineRoot.AttachParent = H.obj("SceneComponent", { __isActor = false, GetOwner = function() return me end })
    local hidden = item(1020, 0, 90)
    hidden.bHidden = true
    local asked = {}
    H.staticObjects[KSL] = H.obj("KismetSystemLibrary", { __isActor = false,
        SphereOverlapActors = function(_, ctx, at, reach, types, cls, ignore, out)
            asked[#asked + 1] = reach
            out[1], out[2], out[3], out[4] = loose, held, hidden, mineItem
            return true
        end })
    H.staticObjects[PICK] = H.obj("Class", { __isActor = false })
    local till = H.spawn("CheckOut_C", { K2_GetActorLocation = function() return { X = 1000, Y = 0, Z = 90 } end })
    local pcWas, pawnWas = UE.GetPlayerController, UE.GetPawn
    UE.GetPlayerController = function() return H.obj("PlayerController", { PlayerCameraManager = H.obj("PlayerCameraManager", {
        __isActor = false, GetCameraLocation = function() return { X = 900, Y = 0, Z = 150 } end }) }) end
    UE.GetPawn = function() return me end
    PS.tickGuest(20.0)
    local t = PS._tracked()
    check("a guest follows the things by the checkout - loose, or in a customer's basket - not a hidden one, nor its own",
          asked[1] == 300.0 and t[UE.pathOf(loose)] ~= nil and t[UE.pathOf(held)] ~= nil and t[UE.pathOf(held)].held
          and t[UE.pathOf(hidden)] == nil and t[UE.pathOf(mineItem)] == nil,
          table.concat(asked, ",") .. " asked")
    UE.GetPlayerController, UE.GetPawn = pcWas, pawnWas
    H.world.objects["CheckOut_C"] = nil
    H.staticObjects[KSL], H.staticObjects[PICK] = nil, nil
    H.theWorld.NetDriver.ServerConnection = conn
    PS.reset()
end)()

-- REPORTED (live, 4 Dec 2026, 1.9.6, the friend on a guest over the
-- internet): "when things get placed on the counter it's still laggy on the
-- friend's side". dev/netsim.py's cases, here without the game: a customer's
-- placing (0.45 s from the basket up onto the counter, 10 updates a second),
-- each update held for half the round trip plus or minus the jitter, kept in
-- order, the odd one lost (Unreal sends the newer place in the next; only a
-- lost last one comes again, a round trip late). The guest draws at 60 fps.
;(function()
    print("\n-- props over a real connection: 80-200 ms, 30-60 ms jitter, 1-3% loss --")
    local PS = require("propsmooth")
    local conn = H.theWorld.NetDriver.ServerConnection
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
    local function lcg(seed)
        local st = seed
        return function() st = (st * 1103515245 + 12345) % 2147483648 return st / 2147483648 end
    end
    local A, B = { X = 1500, Y = -1500, Z = 60 }, { X = 1580, Y = -1460, Z = 95 }
    local BA = { X = B.X - A.X, Y = B.Y - A.Y, Z = B.Z - A.Z }
    local L2 = BA.X * BA.X + BA.Y * BA.Y + BA.Z * BA.Z
    local function hostAt(t)
        local u = math.max(0, math.min(1, t / 0.45))
        return { X = A.X + BA.X * u, Y = A.Y + BA.Y * u, Z = A.Z + BA.Z * u }
    end
    local function progress(v) return ((v.X - A.X) * BA.X + (v.Y - A.Y) * BA.Y + (v.Z - A.Z) * BA.Z) / L2 end
    local function run(lagMs, jitMs, lossPct, seed, placings)
        PS.reset()
        local rnd = lcg(seed)
        local root = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = A.X, Y = A.Y, Z = A.Z },
            RelativeRotation = { Pitch = 0, Yaw = 0, Roll = 0 } })
        root.SetAbsolute = function() end
        local a = H.obj("videotape_C", { RootComponent = root, bHidden = false })
        local path = UE.pathOf(a)
        local T0 = 100.0
        PS._track(path, A.X, A.Y, A.Z, 0, 0, 0, T0)
        local m = { maxStep = 0, overshoot = 0, late = 0, stallFrac = 0, rawStep = 0, back = 0 }
        local stalls, moving = 0, 0
        for n = 0, placings - 1 do
            local base = T0 + n * 2.0
            -- Back in the basket between placings (a jump: snapped).
            if n > 0 then
                root.AttachParent = H.obj("SceneComponent", { __isActor = false })
                root.RelativeLocation = { X = 5, Y = 0, Z = 10 }     -- in the basket
                PS._frame(base - 0.3)
                root.AttachParent = nil
                root.RelativeLocation = { X = A.X, Y = A.Y, Z = A.Z }
                PS._frame(base - 0.2)
                PS._frame(base - 0.18)
            end
            local deliveries, lastAt = {}, 0
            local prev = A
            for k = 1, 5 do
                local ts = k * 0.1
                local pos = hostAt(ts)
                local at = ts + lagMs / 2000 + (rnd() * 2 - 1) * jitMs / 1000
                local lost = rnd() * 100 < lossPct
                if lost and k == 5 then at, lost = at + lagMs / 1000, false end
                at = math.max(at, lastAt + 0.0001)
                lastAt = at
                if not lost then
                    -- What the guest's screen would jump by without this.
                    local d = math.sqrt((pos.X - prev.X) ^ 2 + (pos.Y - prev.Y) ^ 2 + (pos.Z - prev.Z) ^ 2)
                    if d > m.rawStep then m.rawStep = d end
                    prev = pos
                    deliveries[#deliveries + 1] = { at = base + at, pos = pos }
                end
            end
            local lastDelivery = deliveries[#deliveries].at
            local di, latestU, last, lastU = 1, 0, { X = A.X, Y = A.Y, Z = A.Z }, 0
            local done, restOff = nil, nil
            local t = base
            while t < base + 1.3 do
                while deliveries[di] and deliveries[di].at <= t do
                    local p = deliveries[di].pos
                    root.RelativeLocation = { X = p.X, Y = p.Y, Z = p.Z }
                    latestU = progress(p)
                    di = di + 1
                end
                PS._frame(t)
                local v = root.RelativeLocation
                local d = math.sqrt((v.X - last.X) ^ 2 + (v.Y - last.Y) ^ 2 + (v.Z - last.Z) ^ 2)
                -- A frame that landed an update is the engine's jump, not the glide's.
                if d > m.maxStep and progress(v) <= latestU + 1e-9 then m.maxStep = d end
                local u = progress(v)
                if u < lastU - 1e-6 then m.back = math.max(m.back or 0, lastU - u) end
                lastU = u
                if u > latestU + 1e-6 or u > 1 + 1e-6 then m.overshoot = math.max(m.overshoot, u - latestU) end
                if u > 0.001 and u < 0.999 then
                    moving = moving + 1
                    if d < 0.01 then stalls = stalls + 1 end
                end
                if not done and v.X == B.X and v.Y == B.Y and v.Z == B.Z then done = t end
                if not restOff and done and not (PS._tracked()[path] or {}).gliding then restOff = t end
                last = { X = v.X, Y = v.Y, Z = v.Z }
                t = t + 1 / 60
            end
            local lateBy = done and (done - lastDelivery) or 99
            if lateBy > m.late then m.late = lateBy end
            if not restOff or restOff - lastDelivery > 0.5 then m.notOff = (m.notOff or 0) + 1 end
        end
        m.stallFrac = moving > 0 and stalls / moving or 1
        return m
    end
    local cases = { { 80, 30, 1, 11 }, { 150, 45, 2, 22 }, { 200, 60, 3, 33 }, { 120, 60, 3, 44 }, { 200, 30, 1, 55 } }
    local worst = { maxStep = 0, overshoot = 0, late = 0, stallFrac = 0, rawStep = 0, back = 0 }
    local lines = {}
    for _, c in ipairs(cases) do
        local m = run(c[1], c[2], c[3], c[4], 6)
        for k, v in pairs(m) do if v > (worst[k] or 0) then worst[k] = v end end
        worst.ratio = math.max(worst.ratio or 0, m.maxStep / m.rawStep)
        lines[#lines + 1] = ("%dms+/-%d %d%%: step %.1f cm (raw %.1f), over %.3f, there %.0f ms after the last update, still %.0f%%")
            :format(c[1], c[2], c[3], m.maxStep, m.rawStep, m.overshoot, m.late * 1000, m.stallFrac * 100)
    end
    for _, l in ipairs(lines) do print("     " .. l) end
    check("over 80-200 ms with 30-60 ms jitter and 1-3% loss a placed thing moves in small steps, never a raw update's jump",
          worst.ratio < 0.45, ("%.2f of a raw jump at worst"):format(worst.ratio))
    check("... never goes past where the host's latest update put it (no overshoot to come back from)",
          worst.overshoot < 1e-6, ("%.4f"):format(worst.overshoot))
    check("... and never goes backwards along its way",
          worst.back < 1e-6, ("%.4f"):format(worst.back))
    check("... and comes to rest exactly where the host put it, soon after the last update",
          worst.late < 0.30 and (worst.notOff or 0) == 0, ("%.0f ms, %d never let be"):format(worst.late * 1000, worst.notOff or 0))
    check("... standing still mid-glide on few frames (the jitter buffer covers the late ones)",
          worst.stallFrac < 0.12, ("%.0f%%"):format(worst.stallFrac * 100))
    local net = PS._net()
    check("... the buffer is sized from the gaps the updates actually came at",
          net.n > 0 and net.mean > 0.07 and net.mean < 0.14 and net.dev > 0.005, ("%.3f +/- %.3f over %d"):format(net.mean, net.dev, net.n))

    -- GHOSTS (REPORTED, 4 Dec 2026: "he's seeing stuff where it isn't"): the
    -- host hides a thing mid-glide (rented, sold, bagged) - the guest stops
    -- drawing it then and there; one put at the world's origin (out for rent)
    -- is let go.
    PS.reset()
    local root = H.obj("SceneComponent", { __isActor = false, RelativeLocation = { X = 500, Y = 0, Z = 90 },
        RelativeRotation = { Pitch = 0, Yaw = 0, Roll = 0 }, flushes = 0 })
    root.SetAbsolute = function(self) self.flushes = self.flushes + 1 end
    local g = H.obj("videotape_C", { RootComponent = root, bHidden = false })
    local gp = UE.pathOf(g)
    PS._track(gp, 500, 0, 90, 0, 0, 0, 200.0)
    root.RelativeLocation = { X = 540, Y = 0, Z = 90 }
    PS._frame(200.1)
    PS._frame(200.2)
    local mid = root.RelativeLocation.X
    g.bHidden = true
    local fl = root.flushes
    PS._frame(200.25)
    PS._frame(200.3)
    check("a thing the host hides mid-glide (rented, sold, bagged) is no longer drawn by the glide",
          PS._tracked()[gp] == nil and root.flushes == fl and root.RelativeLocation.X == mid,
          ("%s flushes+%d"):format(tostring(PS._tracked()[gp] ~= nil), root.flushes - fl))
    g.bHidden = false
    root.RelativeLocation = { X = 500, Y = 0, Z = 90 }
    PS._track(gp, 500, 0, 90, 0, 0, 0, 201.0)
    root.RelativeLocation = { X = 0, Y = 0, Z = 0 }
    fl = root.flushes
    PS._frame(201.1)
    check("... and one put at the world's origin (a tape out for rent) is let go where the host put it",
          PS._tracked()[gp] == nil and root.flushes == fl and root.RelativeLocation.X == 0, tostring(root.flushes - fl))
    -- The frame hook is a pawn's tick; with it silent, the guest's own tick
    -- moves a glide on, so nothing is left halfway.
    PS.reset()
    root.RelativeLocation = { X = 500, Y = 0, Z = 90 }
    local clock = require("prof").clock
    local t0 = clock() / 1e6
    PS._track(gp, 500, 0, 90, 0, 0, 0, t0)
    root.RelativeLocation = { X = 520, Y = 0, Z = 90 }
    PS._frame(t0)
    PS._tracked()[gp].lastUpd = t0 - 5              -- long at rest by now
    local hookWas = PS._on
    fl = root.flushes
    local fakeNow = os.clock
    local realNow = os.clock()
    os.clock = function() return realNow + 1.0 end   -- a second without a frame
    PS.tickGuest(1e9)
    os.clock = fakeNow
    check("with no frame hook running, a glide is still finished from the guest's tick (no thing left halfway)",
          root.flushes > fl and root.RelativeLocation.X == 520, ("%s flushes+%d"):format(tostring(root.RelativeLocation.X), root.flushes - fl))
    PS._on = hookWas
    PS.reset()
    H.theWorld.NetDriver.ServerConnection = conn
end)()

-- GHOSTS, WHAT IS LEFT OF THEM (REPORTED, live, 4 Dec 2026: "he's seeing
-- stuff where it isn't"). The guest checks each PickupActor against what the
-- host last said about it - numbers on its own copy, nothing sent - and after
-- two looks in a row puts a stray one where the host has it, hides one the
-- host holds in a hand while it lies here, and hides one only its own game
-- made. Hidden ones come back when the host lets go.
;(function()
    print("\n-- the guest's ghost check --")
    local R = require("reconcile")
    R.reset()
    local conn = H.theWorld.NetDriver.ServerConnection
    H.theWorld.NetDriver.ServerConnection = H.obj("NetConnection", { __isActor = false })
    local saved = H.world.objects["PickupActor_C"]
    local function thing(cls, f)
        local root = H.obj("SceneComponent", { __isActor = false, RelativeLocation = f.at })
        local a = H.obj(cls, { RootComponent = root, Role = f.role or 1, bReplicateMovement = true, bHidden = false,
            ReplicatedMovement = { Location = f.host or f.at }, AttachmentReplication = { AttachParent = f.hostParent },
            bNetStartup = f.startup })
        a.SetActorHiddenInGame = function(self, v) self.bHidden = v end
        a.SetActorEnableCollision = function(self, v) self.solid = v end
        a.OnRep_ReplicatedMovement = function(self)
            local h = self.ReplicatedMovement.Location
            self.RootComponent.RelativeLocation = { X = h.X, Y = h.Y, Z = h.Z }
        end
        return a
    end
    local stray = thing("videotape_C", { at = { X = 1500, Y = -1500, Z = 95 }, host = { X = 900, Y = 300, Z = 60 } })
    local fine  = thing("videotape_C", { at = { X = 800, Y = 200, Z = 60 } })
    local heldOnHost = thing("videotape_C", { at = { X = 1580, Y = -1460, Z = 95 },
        hostParent = H.obj("AI_Character_C", {}) })
    local ownOnly = thing("videotape_C", { at = { X = 1200, Y = -1400, Z = 95 }, role = 3 })
    local levelTape = thing("videotape_C", { at = { X = 300, Y = 40, Z = 120 }, role = 3, startup = true })
    local bill = thing("Money_Bill_C", { at = { X = 1500, Y = -1490, Z = 95 }, role = 3 })
    H.world.objects["PickupActor_C"] = { stray, fine, heldOnHost, ownOnly, levelTape, bill }
    local t = 500.0
    local function round() UE.endFrame() UE.beginFrame() R.tickGuest(t) t = t + 1 end
    round()
    check("one look is not enough to touch anything",
          stray.RootComponent.RelativeLocation.X == 1500 and heldOnHost.bHidden == false and ownOnly.bHidden == false,
          "acted on the first look")
    round()
    check("a stray copy (60 cm or more from the host's last place, at rest) is put where the host has it",
          stray.RootComponent.RelativeLocation.X == 900 and fine.RootComponent.RelativeLocation.X == 800,
          tostring(stray.RootComponent.RelativeLocation.X))
    check("a copy lying here while the host has it in a hand or a basket is hidden, collision off",
          heldOnHost.bHidden == true and heldOnHost.solid == false, tostring(heldOnHost.bHidden))
    check("a thing only this guest's game made is hidden; the level's own tapes and a guest's bills are not",
          ownOnly.bHidden == true and levelTape.bHidden == false and bill.bHidden == false,
          ("%s %s %s"):format(tostring(ownOnly.bHidden), tostring(levelTape.bHidden), tostring(bill.bHidden)))
    heldOnHost.AttachmentReplication = { AttachParent = nil }
    heldOnHost.ReplicatedMovement = { Location = { X = 1580, Y = -1460, Z = 95 } }
    round()
    check("... and shown again once the host lets go of it",
          heldOnHost.bHidden == false and heldOnHost.solid == true, tostring(heldOnHost.bHidden))
    H.world.objects["PickupActor_C"] = saved
    H.theWorld.NetDriver.ServerConnection = conn
    R.reset()
end)()

-- REPORTED (3 Dec 2026, a new store with the tutorial on, the host with a
-- friend over the internet): a guest's design-tool picker ("Materials List")
-- stayed on the host's screen, the guest's third shelf put the Design Tool
-- tutorial on the host's screen with no cursor for it, and the host saw a
-- screen effect while the guest was in the store editor. The host runs a
-- guest's action as player 0 (guestinput.lua asGuest); hostguard.lua puts
-- back what that did to the host's screen.
;(function()
    print("\n-- a guest's action leaves the host's screen as it was --")
    local HG = require("hostguard")
    local GI = require("guestinput")
    local Nat = require("native")
    local Chan2 = require("rpcchan")
    HG.reset()
    UE.endFrame()
    local saved = { server = UE.IsServer, client = UE.IsClient, pc = UE.GetPlayerController, pawn = UE.GetPawn,
                    world = UE.GetWorld, gm = UE.GetGameMode, sendTo = Chan2.sendTo }
    local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
    local KML = "/Script/Engine.Default__KismetMaterialLibrary"
    local GS = "/Script/Engine.Default__GameplayStatics"
    local UW = "/Script/UMG.UserWidget"
    local MPC = "/Game/VideoStore/core/shader/environment/MF/Designable.Designable"
    local keep = {}
    for _, p in ipairs({ WBL, KML, GS, UW, MPC }) do keep[p] = H.staticObjects[p] end

    -- The host's screen: its controller, its pawn (the hand tool), the
    -- viewport, the store's EditMode actor and the Designable parameter.
    local world = H.obj("World", { __isActor = false })
    local hostPawn = H.obj("Player_Character_C", { ["Current Tool in hand"] = 0, GetAddress = function() return 0x7100 end })
    local view = hostPawn
    local hostPC = H.obj("Core_Player_Controller_C", { bShowMouseCursor = false, ["In UI only"] = false, Pawn = hostPawn,
        GetAddress = function() return 0x7000 end,
        GetViewTarget = function() return view end,
        SetViewTargetWithBlend = function(_, t) view = t end })
    local guestPawn = H.obj("Player_Character_C", { ["Current Tool in hand"] = 0, GetAddress = function() return 0x7300 end })
    local guestPC = H.obj("Core_Player_Controller_C", { Pawn = guestPawn, GetAddress = function() return 0x7200 end })
    local viewport = {}
    local function widget(cls)
        local w = H.obj(cls, { __isActor = false })
        local id = 0x8000 + #viewport + math.random(1, 100000) * 16
        w.GetAddress = function() return id end
        w.IsInViewport = function(self) for _, v in ipairs(viewport) do if v == self then return true end end return false end
        w.AddToViewport = function(self) viewport[#viewport + 1] = self end
        w.RemoveFromParent = function(self)
            for i = #viewport, 1, -1 do if viewport[i] == self then table.remove(viewport, i) end end
        end
        return w
    end
    local hostHudShown = widget("UI_Player_Interface_C")
    hostHudShown:AddToViewport()
    local listed = 0
    H.staticObjects[UW] = H.obj("Class", { __isActor = false })
    H.staticObjects[WBL] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
        GetAllWidgetsOfClass = function(_, ctx, out, cls, top)
            listed = listed + 1
            for i, v in ipairs(viewport) do out[i] = v end
        end })
    local param = 0.0
    H.staticObjects[MPC] = H.obj("MaterialParameterCollection", { __isActor = false })
    H.staticObjects[KML] = H.obj("KismetMaterialLibrary", { __isActor = false,
        GetScalarParameterValue = function(_, ctx, c, name) return param end,
        SetScalarParameterValue = function(_, ctx, c, name, v)
            if type(name) ~= "table" or not name.__fname then error("not an FName") end
            param = v
        end })
    local isPaused = false
    H.staticObjects[GS] = H.obj("GameplayStatics", { __isActor = false,
        IsGamePaused = function() return isPaused end,
        SetGamePaused = function(_, ctx, p) isPaused = p return true end })
    local pp = H.obj("PostProcessComponent", { __isActor = false, bEnabled = false })
    local em = H.spawn("EditMode_C", { PostProcess = pp, ["Toggle EditMode"] = function(self, on) self.PostProcess.bEnabled = on end })
    UE.IsServer = function() return true end
    UE.IsClient = function() return false end
    UE.GetPlayerController = function() return hostPC end
    UE.GetPawn = function() return hostPawn end
    UE.GetWorld = function() return world end
    local tips = {}
    Chan2.sendTo = function(pc, kind, f) tips[#tips + 1] = { pc = pc, kind = kind, t = f.t, f = f } return 1 end
    local windows = 0
    Nat._fake({
        rt_version = function() return 2, "RewindNative (fake)" end,
        rt_hook_return = function() return 0xD8 end,
        rt_redirect_begin = function() windows = windows + 1 return 0 end,
        rt_redirect_end = function() return 1 end,
        rt_unhook_all = function() return 0 end,
        rt_stats = function() return 4, 0xD8, 0, 0 end,
        rt_read_ptr = function() return nil end,
    })

    -- The replay of the guest's third shelf and design tool, as the game ran
    -- it on the host: the picker on the viewport (Show Skin UI @1208), the
    -- quest's popup (Popup BeginPlay @94, Set UI mode on player 0 - which
    -- the redirect makes the guest's), the store's EditMode effect and the
    -- Designable parameter (Change Tool UI @950, Change Tool @11864), and
    -- the end of the day, which is the store's.
    local closedAs, nextQuest = nil, false
    local popupWidget = widget("UI_Popup_C")
    local endOfDay = widget("UI_EndOfTheDay_C")
    local picker = widget("UI_SkinMode_C")
    local function replay()
        picker:AddToViewport()
        endOfDay:AddToViewport()
        popupWidget:AddToViewport()
        H.spawn("Popup_C", { ["Popup Widget"] = popupWidget, Title = FText("DESIGN TOOL"),
            Description = FText("Use your <name>Design Tool</> (None) to change the look of the walls."),
            ["Clicked OK_Event"] = function(self)
                closedAs = windows
                self["Popup Widget"]:RemoveFromParent()
                nextQuest = true                      -- "Popup close" -> Create Next Quest
            end })
        em["Toggle EditMode"](em, true)
        param = 1.0
        hostPC.bShowMouseCursor = true
        hostPC["In UI only"] = true
        isPaused = true
        return true, 3, nil
    end
    local ok, swaps = HG.wrap(guestPC, replay)
    local onScreen = {}
    for _, v in ipairs(viewport) do onScreen[#onScreen + 1] = UE.ClassNameOf(v) end
    check("a widget a guest's replay put on the host's viewport is taken off (the Materials List)",
          ok == true and swaps == 3 and not picker:IsInViewport() and listed >= 2,
          table.concat(onScreen, ","))
    check("... but the store's own screens stay (the end of the day)", endOfDay:IsInViewport() and hostHudShown:IsInViewport(),
          table.concat(onScreen, ","))
    check("a tutorial popup the replay made is closed by its own OK, as the guest, so the quest goes on",
          not popupWidget:IsInViewport() and closedAs ~= nil and closedAs == windows and nextQuest,
          ("closed in window %s of %d"):format(tostring(closedAs), windows))
    check("... and the same popup goes to the guest's own screen, without the key it could not find",
          #tips == 1 and tips[1].pc == guestPC and tips[1].kind == "popup"
          and tips[1].f.ti == "DESIGN TOOL"
          and tips[1].f.de == "Use your <name>Design Tool</> to change the look of the walls."
          and tips[1].f.ok == "1",
          tips[1] and (tips[1].kind .. " " .. tostring(tips[1].f.de)) or "nothing sent")
    check("the store's edit-mode effect and the design highlight are put back for the host",
          pp.bEnabled == false and param == 0.0, ("edit %s, highlight %s"):format(tostring(pp.bEnabled), tostring(param)))
    check("the host's cursor, input mode and pause are put back",
          hostPC.bShowMouseCursor == false and hostPC["In UI only"] == false and isPaused == false,
          ("%s %s %s"):format(tostring(hostPC.bShowMouseCursor), tostring(hostPC["In UI only"]), tostring(isPaused)))

    -- Nested windows: only the outermost looks.
    listed = 0
    HG.wrap(guestPC, function() return HG.wrap(guestPC, function() return true end) end)
    check("a window inside a window is looked at once", listed == 2, ("%d listing(s)"):format(listed))

    -- What changed while the host has the move tool stays as the host had it.
    hostPawn["Current Tool in hand"] = 1
    em["Toggle EditMode"](em, true)
    HG.wrap(guestPC, function() em["Toggle EditMode"](em, false) return true end)
    check("a guest's hand tool does not switch off the host's own edit mode", pp.bEnabled == true, tostring(pp.bEnabled))

    -- Outside any replay: the effect follows the host's tool, whoever
    -- switched it.
    hostPawn["Current Tool in hand"] = 0
    pp.bEnabled, param = true, 1.0
    HG.tickHost(1000.0)
    check("the host on the hand tool never keeps a guest's edit-mode effect or highlight",
          pp.bEnabled == false and param == 0.0, ("edit %s, highlight %s"):format(tostring(pp.bEnabled), tostring(param)))
    hostPawn["Current Tool in hand"] = 2
    param = 1.0
    HG.tickHost(1001.0)
    check("... and with its own design tool the host keeps both", pp.bEnabled == true and param == 1.0,
          ("edit %s, highlight %s"):format(tostring(pp.bEnabled), tostring(param)))

    -- The guest: its own EditMode actor follows its own tool.
    UE.IsServer = function() return false end
    UE.IsClient = function() return true end
    UE.GetPawn = function() return guestPawn end
    guestPawn["Current Tool in hand"] = 1
    pp.bEnabled = false
    HG.tickGuest(2000.0)
    check("a guest in the store editor gets the edit-mode effect on its own screen", pp.bEnabled == true, tostring(pp.bEnabled))
    guestPawn["Current Tool in hand"] = 0
    HG.tickGuest(2001.0)
    check("... and loses it with the hand tool", pp.bEnabled == false, tostring(pp.bEnabled))

    -- The replay itself: a click with the design tool is the guest's own
    -- game's (it opens its own picker); the host makes none for it.
    local looked = 0
    local designer = H.obj("Player_Character_C", { ["Current Tool in hand"] = 2,
        ["Look At Test"] = function() looked = looked + 1 end,
        ["Trace from Camera Stop looking At"] = function() end })
    local designerPC = H.obj("Core_Player_Controller_C", { Pawn = designer, GetAddress = function() return 0x7400 end })
    designer.GetAddress = function() return 0x7500 end
    local before = windows
    GI._replay(designerPC, 1, { X = 0, Y = 0, Z = 150 }, UE.rotArg({ Pitch = -30, Yaw = 0, Roll = 0 }))
    check("a guest's click with the design tool is not replayed on the host (no picker there)",
          windows == before and looked == 0, ("%d window(s), looked %d"):format(windows - before, looked))
    designer["Current Tool in hand"] = 3
    GI._replay(designerPC, 1, { X = 0, Y = 0, Z = 150 }, UE.rotArg({ Pitch = -30, Yaw = 0, Roll = 0 }))
    designer["Current Tool in hand"] = 1
    GI._replay(designerPC, 1, { X = 0, Y = 0, Z = 150 }, UE.rotArg({ Pitch = -30, Yaw = 0, Roll = 0 }))
    check("... nor with the mesh tool, while a click with the move tool still is",
          windows == before + 1 and looked == 1, ("%d window(s), looked %d"):format(windows - before, looked))

    for p, o in pairs(keep) do H.staticObjects[p] = o end
    H.world.objects["Popup_C"], H.world.objects["EditMode_C"] = nil, nil
    UE.IsServer, UE.IsClient, UE.GetPlayerController, UE.GetPawn = saved.server, saved.client, saved.pc, saved.pawn
    UE.GetWorld, UE.GetGameMode, Chan2.sendTo = saved.world, saved.gm, saved.sendTo
    HG.reset()

    -- The stand-in HUD (guestinput.lua): the picker it made comes off the
    -- viewport, and a quest line it was given goes to the host's tracker.
    local box = { kids = {} }
    local line = H.obj("Quest_UI_C", { __isActor = false })
    box.kids[1] = line
    local standIn = H.obj("UI_Player_Interface_C", { __isActor = false, ["In Skin UI"] = true,
        ["Material UI"] = picker,
        ["Quest_Global-Interface_UI"] = H.obj("Quest_Global-Interface_UI_C", { __isActor = false,
            VBOX_Quest = H.obj("VerticalBox", { __isActor = false,
                GetChildrenCount = function() return #box.kids end,
                GetChildAt = function(_, i) return box.kids[i + 1] end }) }) })
    local added = {}
    local hostHud2 = H.obj("UI_Player_Interface_C", { __isActor = false,
        ["Quest_Global-Interface_UI"] = H.obj("Quest_Global-Interface_UI_C", { __isActor = false,
            ["Add Quest to UI"] = function(_, l)
                added[#added + 1] = l
                for i = #box.kids, 1, -1 do if box.kids[i] == l then table.remove(box.kids, i) end end
            end }) })
    picker:AddToViewport()
    GI._tidyStandIn(standIn, hostHud2)
    check("the stand-in's design-tool picker comes off the host's viewport and its Skin UI flag is cleared",
          not picker:IsInViewport() and standIn["In Skin UI"] == false, tostring(standIn["In Skin UI"]))
    check("a quest started inside a guest's replay is put on the host's tracker",
          #added == 1 and added[1] == line and #box.kids == 0, ("%d moved"):format(#added))
    -- SEEN in the game (3 Dec 05:40): the stand-in's box starts with the
    -- designer's sample lines; only a line the window added may move.
    local sample1, sample2 = H.obj("Quest_UI_C", { __isActor = false }), H.obj("Quest_UI_C", { __isActor = false })
    box.kids = { sample1, sample2 }
    added = {}
    local before = GI._questLines(standIn)
    local fresh = H.obj("Quest_UI_C", { __isActor = false })
    box.kids[3] = fresh                         -- the guest's action started a quest
    GI._tidyStandIn(standIn, hostHud2, before)
    check("only the quest line the guest's window added goes to the host - never the stand-in's sample lines",
          #added == 1 and added[1] == fresh and #box.kids == 2, ("%d moved"):format(#added))

    UE.endFrame()
end)()

do
print("\n-- a refusal by the host's game reaches the guest it was for --")
local GE, Native, Chan = require("guesterrors"), require("native"), require("rpcchan")
local ERR = "/Game/VideoStore/core/widget/function/UI_Function.UI_Function_C:Show Error To Player"
local HUDERR = "/Game/VideoStore/core/widget/game_ui/UI_Player_Interface.UI_Player_Interface_C:Show Error"
local savedS, savedP, savedSend, savedC = UE.IsServer, Native.playingAs, Chan.sendTo, UE.IsClient
H.staticObjects[ERR] = H.obj("Function", { __isActor = false })
local guest = H.obj("PlayerController", {})
local sent = {}
Chan.sendTo = function(pc, t, f) sent[#sent + 1] = { pc = pc, t = t, f = f }; return true end
UE.IsServer, UE.IsClient = function() return true end, function() return false end
GE._rearm()
GE.tick()
check("the error hook is made", H.hooks[ERR] ~= nil)
local function msg(s) return { get = function() return { ToString = function() return s end } end } end
Native.playingAs = function() return guest end
if H.hooks[ERR] then
    H.hooks[ERR](nil, msg("Not enough money"))
    H.hooks[ERR](nil, msg("Not enough money"))      -- the same line twice: once
end
Native.playingAs = function() return nil end
if H.hooks[ERR] then H.hooks[ERR](nil, msg("The host's own refusal")) end
check("the guest whose action it was is told, once", #sent == 1 and sent[1].pc == guest
      and sent[1].t == "hosterr" and sent[1].f.t == "Not enough money", #sent)
UE.IsServer, UE.IsClient = function() return false end, function() return true end
local Hud = require("hud")
local savedN, shown = Hud.notice, nil
Hud.notice = function(t, e) shown = { t = t, e = e } end
GE._onHostError({ t = "Not enough money" })
check("the guest's HUD shows it as an error", shown and shown.t == "Not enough money" and shown.e == true)
shown = nil
H.staticObjects[HUDERR] = H.obj("Function", { __isActor = false })
GE._rearm()
GE.tick()
check("the guest watches its own HUD's Show Error", H.hooks[HUDERR] ~= nil)
if H.hooks[HUDERR] then H.hooks[HUDERR](nil, msg("Hands full")) end     -- the guest's own HUD showed it
GE._onHostError({ t = "Hands full" })
check("a refusal the guest's own game already showed is not shown twice", shown == nil, shown and shown.t)
-- F18: every refusal line the game's own words carried to a guest is
-- counted, so the module's reply for it stays quiet. One REPEAT held back
-- reached nobody this time: not counted, the module's reply is the notice.
UE.IsServer, UE.IsClient = function() return true end, function() return false end
Native.playingAs = function() return guest end
local n0 = GE.spoken(guest)
GE._forward(msg("No room"))
GE._forward(msg("No room"))           -- held back by REPEAT: not shown, not counted
check("each refusal line sent to a guest is counted, one held back is not (so the guest still hears one)",
      GE.spoken(guest) == n0 + 1 and GE.spoken(H.obj("PlayerController", {})) == 0, GE.spoken(guest) - n0)
-- The guest: a quiet reply clears the wait and shows nothing.
UE.IsServer, UE.IsClient = function() return false end, function() return true end
shown = nil
local notes = 0
Hud.notice = function() notes = notes + 1 end
require("staffbook")._onResult({ ok = "0", t = "", q = "1" })
require("uimachines")._onResult({ ok = "0", t = "", q = "1" })
require("computer")._onResult({ ok = "0", t = "", q = "1" })
check("a quiet reply (the game already said why) shows nothing on the guest, in all three modules", notes == 0, notes)
require("uimachines")._onResult({ ok = "0", t = "No room.", })
check("...a normal one still does", notes == 1, notes)
Hud.notice = savedN
UE.IsServer, Native.playingAs, Chan.sendTo, UE.IsClient = savedS, savedP, savedSend, savedC
H.staticObjects[ERR], H.hooks[ERR], H.staticObjects[HUDERR], H.hooks[HUDERR] = nil, nil, nil, nil
end

do
print("\n-- the counter's note is read on the guest's own screen --")
local GI = require("guestinput")
local note = H.obj("Letter-Paper_C", {})
local shelf = H.obj("Shelve_C", {})
check("a click on the note is the guest's own game's, never replayed on the host",
      GI._screenMachine(note) == true)
check("a click on a shelf still goes to the host", GI._screenMachine(shelf) == false)
end

do
print("\n-- another player's flashlight and rain stay on their own screen --")
local RF = require("remotefx")
RF.reset()
H.reset()
UE.endFrame()
local savedPawn, savedSA = UE.GetPawn, UE.IsStandalone
UE.IsStandalone = function() return false end
local function pawn(addr, lightOn, rainOn)
    local light = H.obj("SpotLightComponent", { __isActor = false, vis = lightOn,
        IsVisible = function(self) return self.vis end,
        SetVisibility = function(self, v) self.vis = v end })
    local function fx(on)
        return H.obj("NiagaraComponent", { __isActor = false, on = on,
            IsActive = function(self) return self.on end,
            Deactivate = function(self) self.on = false end })
    end
    local p = H.spawn("Player_Character_C", { ["Head Flashlight"] = light, vfx_Rain = fx(rainOn), vfx_Snow = fx(false),
        GetAddress = function() return addr end, weather = 0 })
    p["Weather Update Event"] = function(self) self.weather = self.weather + 1; self.vfx_Rain.on = true end
    return p
end
local mine = pawn(0x9100, true, true)
local other = pawn(0x9200, true, true)
local third = pawn(0x9300, true, false)
UE.GetPawn = function() return mine end
RF.tick(100)
check("another player's flashlight is hidden here", other["Head Flashlight"].vis == false and third["Head Flashlight"].vis == false)
check("another player's rain is switched off here", other.vfx_Rain.on == false)
check("our own flashlight and rain are left alone", mine["Head Flashlight"].vis == true and mine.vfx_Rain.on == true)
other.vfx_Rain.on = true                      -- the weather changed: the game turned it back on
RF.tick(100.2)
check("not again before half a second", other.vfx_Rain.on == true)
RF.tick(100.6)
check("the weather turning it back on is undone again", other.vfx_Rain.on == false)
UE.GetPawn = function() return other end      -- that pawn became this copy's own
UE.endFrame()
RF.tick(101.2)
check("a pawn that becomes ours gets its flashlight back", other["Head Flashlight"].vis == true)
check("...and its weather from the game's own event", other.weather == 1 and other.vfx_Rain.on == true)
check("the pawn that is no longer ours is quietened", mine["Head Flashlight"].vis == false and mine.vfx_Rain.on == false)
UE.GetPawn = function() return nil end
local before = third["Head Flashlight"].vis
third["Head Flashlight"].vis = true
RF.tick(102)
check("no pawn of our own: nothing is touched", third["Head Flashlight"].vis == true)
UE.GetPawn, UE.IsStandalone = savedPawn, savedSA
RF.reset()
H.reset()
UE.endFrame()
end

do
print("\n-- a tutorial popup goes to the player who caused it; every guest sees the store's quests --")
local Tut, Chan3 = require("tutorials"), require("rpcchan")
Tut.reset()
H.reset()
UE.endFrame()
local keep = { server = UE.IsServer, client = UE.IsClient, sa = UE.IsStandalone, pawn = UE.GetPawn, gm = UE.GetGameMode,
               pcs = UE.GetAllPlayerControllers, isLocal = UE.IsLocalController, send = Chan3.sendTo, ready = Chan3.isReady,
               setText = UE.setText, gs = UE.GetGameplayStatics, find = UE.staticFind, load = UE.load,
               findObject = UE.findObject, world = UE.GetWorld, pc = UE.GetPlayerController }
UE.IsServer, UE.IsClient, UE.IsStandalone = function() return true end, function() return false end, function() return false end
Chan3.isReady = function() return true end
local sent = {}
Chan3.sendTo = function(pc, k, f) sent[#sent + 1] = { pc = pc, k = k, f = f } return true end
local hostPC = H.obj("Core_Player_Controller_C", { IsLocalController = function() return true end })
local guestPC = H.obj("Core_Player_Controller_C", { IsLocalController = function() return false end })
UE.IsLocalController = function(pc) return pc == hostPC end
UE.GetAllPlayerControllers = function() return { hostPC, guestPC } end
local hostPawn = H.spawn("Player_Character_C", { Controller = hostPC, GetAddress = function() return 0xC100 end })
local guestPawn = H.spawn("Player_Character_C", { Controller = guestPC, GetAddress = function() return 0xC200 end })
UE.GetPawn = function() return hostPawn end
local inside = {}
local zone = H.spawn("Quest_Base_TriggerZone_C", { GetAddress = function() return 0xC300 end,
    Cube = H.obj("BoxComponent", { __isActor = false, IsOverlappingActor = function(_, a) return inside[a] == true end }) })
local function popup(title, addr)
    local w = H.obj("UI_Popup_C", { __isActor = false, onScreen = true, RemoveFromParent = function(self) self.onScreen = false end })
    return H.spawn("Popup_C", { Title = FText(title), Description = FText("Read this."), ["OK Button Visible"] = true,
        ["Popup Class"] = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false }), ["Popup Widget"] = w,
        GetAddress = function() return addr end, closed = 0,
        ["Clicked OK_Event"] = function(self) self.closed = self.closed + 1 end })
end
-- The host's own popup, nobody else near a zone: it stays the host's.
local own = popup("THE HOST'S OWN", 0xD100)
Tut.tickHost(10)
check("a popup with no guest cause stays on the host", own.closed == 0 and #sent == 0, #sent)
-- The guest walks into a quest trigger zone; the host is not in it.
inside[guestPawn] = true
UE.endFrame()
Tut.tickHost(11)
local c = Tut._causes()
check("a guest's pawn entering a quest zone is noted as that guest's cause", #c == 1 and c[1].why == "zone", #c)
local zp = popup("PICK UP MOVIES", 0xD200)
UE.endFrame()
Tut.tickHost(11.3)
check("the popup that follows goes to that guest's screen",
      #sent == 1 and sent[1].pc == guestPC and sent[1].k == "popup" and sent[1].f.ti == "PICK UP MOVIES"
      and sent[1].f.de == "Read this." and sent[1].f.ok == "1" and sent[1].f.cls ~= "", #sent)
check("...and is closed on the host by its own OK, so the quest goes on", zp.closed == 1 and zp["Popup Widget"].onScreen == false)
check("the host's own earlier popup is still untouched", own.closed == 0)
UE.endFrame()
Tut.tickHost(11.6)
check("a staying guest is not a new cause", #Tut._causes() == 1)
-- The host is in the zone too: the step is the host's as much as the guest's.
inside[guestPawn] = false
UE.endFrame()
Tut.tickHost(12)
inside[guestPawn], inside[hostPawn] = true, true
UE.endFrame()
Tut.tickHost(12.3)
check("both in the zone: no guest cause", #Tut._causes() == 1)
-- A cause too old: the host's later popup is the host's.
local late = popup("LATER", 0xD300)
UE.endFrame()
Tut.tickHost(20)
check("a popup long after the guest's step stays on the host", late.closed == 0 and #sent == 1)
-- A popup hostguard handled inside a window is not looked at again.
Tut.noteCause(guestPC, "flyers", 20.4)
local handled = popup("HANDLED", 0xD400)
Tut.handled(handled)
UE.endFrame()
Tut.tickHost(20.5)
check("a popup handled inside a window is left alone", handled.closed == 0 and #sent == 1)

-- The quest list, as the host's HUD shows it.
local function block(s) return H.obj("TextBlock", { __isActor = false, GetText = function() return FText(s) end }) end
local function line(n, o, p, b, pct)
    return H.obj("Quest_UI_C", { __isActor = false, txt_Questname = block(n),
        ["Quest-Objectif_UI"] = H.obj("Quest-Objectif_UI_C", { __isActor = false, txt_objectifName = block(o),
            txt_progression = block(p), txt_objectif = block(b) }),
        ProgressBar = H.obj("ProgressBar", { __isActor = false, Percent = pct }) })
end
local kids = { line("PLACE SHELVES", "Shelves placed", "2", "3", 0.6667), line("OPEN THE STORE", "Open", "0", "1", 0) }
local box = H.obj("VerticalBox", { __isActor = false, GetChildrenCount = function() return #kids end,
    GetChildAt = function(_, i) return kids[i + 1] end })
local hud = H.obj("UI_Player_Interface_C", { __isActor = false,
    ["Quest_Global-Interface_UI"] = H.obj("Quest_Global-Interface_UI_C", { __isActor = false, VBOX_Quest = box }) })
UE.GetGameMode = function() return H.obj("Core_Gamemode_C", { ["UI Game Interface"] = hud }) end
sent = {}
Tut.tickHost(30)
local q = sent[#sent]
check("the store's quest list goes to the guest", q and q.pc == guestPC and q.k == "quests" and q.f.n == "2"
      and q.f.n1 == "PLACE SHELVES" and q.f.o1 == "Shelves placed" and q.f.p1 == "2" and q.f.b1 == "3"
      and q.f.c1 == "0.667" and q.f.n2 == "OPEN THE STORE", q and q.f.n)
local count = #sent
Tut.tickHost(31.1)
check("an unchanged list is not sent again within a few seconds", #sent == count)
kids[1]["Quest-Objectif_UI"].txt_progression = block("3")
Tut.tickHost(32.2)
check("a changed list is sent at once", #sent == count + 1 and sent[#sent].f.p1 == "3")

-- The guest: the popup is the game's own, spawned here.
UE.IsServer, UE.IsClient = function() return false end, function() return true end
local texts, spawned = {}, nil
UE.setText = function(o, prop, s) o[prop] = s texts[prop] = s return true end
local widgetCls = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
UE.staticFind = function(path)
    if path == "/Game/VideoStore/core/blueprint/popup/Popup.Popup_C" then return H.obj("BlueprintGeneratedClass", { __isActor = false }) end
    if path == "/Game/UI/UI_Popup.UI_Popup_C" then return widgetCls end
    return nil
end
UE.load = function() return nil end
UE.GetWorld = function() return H.obj("World", { __isActor = false }) end
UE.GetGameplayStatics = function()
    return H.obj("GameplayStatics", { __isActor = false,
        BeginDeferredActorSpawnFromClass = function() spawned = H.obj("Popup_C", { SetReplicates = function() end }) return spawned end,
        FinishSpawningActor = function(_, a)
            -- Its BeginPlay: the widget of its Popup Class, with the words set before it.
            if a["Popup Class"] == widgetCls and a.Title then a["Popup Widget"] = H.obj("UI_Popup_C", { __isActor = false }) end
        end })
end
Tut._onPopup({ ti = "FLYERS", de = "Hand them out.", cls = "/Game/UI/UI_Popup.UI_Popup_C", ok = "1" })
check("the guest's own game spawns the same popup, its words set before its BeginPlay",
      spawned and spawned.Title == "FLYERS" and spawned.Description == "Hand them out."
      and spawned["OK Button Visible"] == true and UE.valid(spawned["Popup Widget"]))
local Hud = require("hud")
local savedNotice, noticed = Hud.notice, nil
Hud.notice = function(t) noticed = t end
spawned = nil
Tut._onPopup({ ti = "ODD", de = "No widget class here.", cls = "", ok = "1" })
check("a popup that cannot be made here comes as a notice", spawned == nil and noticed == "ODD: No widget class here.", noticed)
Hud.notice = savedNotice

-- The guest: the store's lines in the HUD's own quest panel, its own lines out.
local made = {}
local gKids = {}
local function gBlock() return H.obj("TextBlock", { __isActor = false, t = "",
    GetText = function(self) return FText(self.t) end, SetText = function(self, v) self.t = v:ToString() end }) end
local mineOld = H.obj("Quest_UI_C", { __isActor = false, RemoveFromParent = function(self)
    for i = #gKids, 1, -1 do if gKids[i] == self then table.remove(gKids, i) end end end })
gKids[1] = mineOld
local gBox = H.obj("VerticalBox", { __isActor = false, GetChildrenCount = function() return #gKids end,
    GetChildAt = function(_, i) return gKids[i + 1] end })
local shown = nil
local gPanel = H.obj("Quest_Global-Interface_UI_C", { __isActor = false, VBOX_Quest = gBox,
    SetVisibility = function(_, v) shown = v end,
    ["Add Quest to UI"] = function(_, w) gKids[#gKids + 1] = w end })
local gHud = H.obj("UI_Player_Interface_C", { __isActor = false, ["Quest_Global-Interface_UI"] = gPanel })
local savedFind = Hud.find
Hud.find = function() return gHud end
local questCls = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
UE.staticFind = function(path) if path:find("Quest_UI") then return questCls end return nil end
UE.findObject = function(path)
    if path == "/Script/UMG.Default__WidgetBlueprintLibrary" then
        return H.obj("WidgetBlueprintLibrary", { __isActor = false, Create = function(_, w, cls)
            local qw = H.obj("Quest_UI_C", { __isActor = false, txt_Questname = gBlock(),
                ["Quest-Objectif_UI"] = H.obj("Quest-Objectif_UI_C", { __isActor = false,
                    txt_objectifName = gBlock(), txt_progression = gBlock(), txt_objectif = gBlock() }),
                ProgressBar = H.obj("ProgressBar", { __isActor = false, SetPercent = function(self, p) self.p = p end }) })
            qw.RemoveFromParent = function(self) for i = #gKids, 1, -1 do if gKids[i] == self then table.remove(gKids, i) end end end
            made[#made + 1] = qw
            return qw
        end })
    end
    return nil
end
Tut._onQuests(q.f)
Tut.tickGuest(40)
check("the guest's quest panel shows the store's lines in the game's own widgets",
      #gKids == 2 and gKids[1].txt_Questname.t == "PLACE SHELVES"
      and gKids[1]["Quest-Objectif_UI"].txt_progression.t == "2" and gKids[1]["Quest-Objectif_UI"].txt_objectif.t == "3"
      and math.abs((gKids[1].ProgressBar.p or 0) - 0.667) < 1e-6 and gKids[2].txt_Questname.t == "OPEN THE STORE",
      #gKids)
check("...the guest's own local quest line is taken out, and the panel is shown", shown == 3
      and gKids[1] ~= mineOld and gKids[2] ~= mineOld)
Tut._onQuests({ n = "1", n1 = "PLACE SHELVES", o1 = "Shelves placed", p1 = "3", b1 = "3", c1 = "1.000" })
Tut.tickGuest(41.5)
check("a quest done on the host leaves the guest's list too", #gKids == 1 and #made == 2
      and gKids[1]["Quest-Objectif_UI"].txt_progression.t == "3")
Hud.find = savedFind
UE.IsServer, UE.IsClient, UE.IsStandalone, UE.GetPawn, UE.GetGameMode = keep.server, keep.client, keep.sa, keep.pawn, keep.gm
UE.GetAllPlayerControllers, UE.IsLocalController, Chan3.sendTo, Chan3.isReady = keep.pcs, keep.isLocal, keep.send, keep.ready
UE.setText, UE.GetGameplayStatics, UE.staticFind, UE.load = keep.setText, keep.gs, keep.find, keep.load
UE.findObject, UE.GetWorld, UE.GetPlayerController = keep.findObject, keep.world, keep.pc
Tut.reset()
H.reset()
UE.endFrame()
end

do
print("\n-- a popup a guest's window made is closed after the host's own HUD is back --")
local GI, Nat3, Chan4, HG3 = require("guestinput"), require("native"), require("rpcchan"), require("hostguard")
HG3.reset()
require("tutorials").reset()
H.reset()
UE.endFrame()
local keep = { server = UE.IsServer, client = UE.IsClient, send = Chan4.sendTo, pc = UE.GetPlayerController }
local orderHostPC = H.obj("Core_Player_Controller_C", { GetAddress = function() return 0xE000 end })
UE.GetPlayerController = function() return orderHostPC end
local WBLp = "/Script/UMG.Default__WidgetBlueprintLibrary"
local keptWBL = H.staticObjects[WBLp]
UE.IsServer, UE.IsClient = function() return true end, function() return false end
local sent = {}
Chan4.sendTo = function(pc, k, f) sent[#sent + 1] = { pc = pc, k = k, f = f } return true end
local hudCls = H.obj("WidgetBlueprintGeneratedClass", { __isActor = false })
local hostHud = H.obj("UI_Player_Interface_C", { lines = {} })
hostHud.GetClass = function() return hudCls end
local standIns = {}
H.staticObjects[WBLp] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
    Create = function(_, world, cls)
        if cls ~= hudCls then return nil end
        local w = H.obj("UI_Player_Interface_C", { __isActor = false, lines = {} })
        standIns[#standIns + 1] = w
        return w
    end })
local gm = H.spawn("Core_Gamemode_C", { Money = 100, Experience = 5, ["UI Game Interface"] = hostHud })
local guestPC = H.obj("Core_Player_Controller_C", { GetAddress = function() return 0xE100 end })
local windows = 0
Nat3._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() windows = windows + 1 return 0 end,
    rt_redirect_end = function() return 1 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
local during = nil
GI.asGuest(guestPC, function()
    during = gm["UI Game Interface"]
    -- The third shelf: Quest_PlaceShelves pops the Design Tool popup up; its
    -- OK is "Popup close" -> Create Next Quest, whose Create UI adds the new
    -- quest's line to whatever "UI Game Interface" is at that moment.
    H.spawn("Popup_C", { Title = FText("DESIGN TOOL"), Description = FText("Use it."),
        GetAddress = function() return 0xE200 end,
        ["Clicked OK_Event"] = function(self)
            local hud = gm["UI Game Interface"]
            hud.lines[#hud.lines + 1] = "ACCESS THE COMPUTER"
            self.__dead = true
        end })
end)
check("inside the window the game had the stand-in HUD", during ~= nil and during ~= hostHud)
check("the popup's OK ran after the host's HUD was back: the next quest's line is on the host's HUD",
      #hostHud.lines == 1 and hostHud.lines[1] == "ACCESS THE COMPUTER" and #(during and during.lines or {}) == 0,
      ("host %d line(s), stand-in %d"):format(#hostHud.lines, #(during and during.lines or {})))
check("...the popup went to the guest whose window it was", sent[1] and sent[1].pc == guestPC and sent[1].k == "popup"
      and sent[1].f.ti == "DESIGN TOOL")
check("...and the game's HUD is the host's again", gm["UI Game Interface"] == hostHud)
H.staticObjects[WBLp] = keptWBL
UE.IsServer, UE.IsClient, Chan4.sendTo, UE.GetPlayerController = keep.server, keep.client, keep.send, keep.pc
HG3.reset()
require("tutorials").reset()
H.reset()
UE.endFrame()
end

do
print("\n-- a guest's office-computer order runs as that guest --")
local Comp, Nat5, HG5 = require("computer"), require("native"), require("hostguard")
HG5.reset()
H.reset()
UE.endFrame()
local keep = { server = UE.IsServer, client = UE.IsClient, pc = UE.GetPlayerController, inst = Nat5.installRedirect }
UE.IsServer, UE.IsClient = function() return true end, function() return false end
local hostPC = H.obj("Core_Player_Controller_C", { GetAddress = function() return 0xF000 end })
UE.GetPlayerController = function() return hostPC end
local guestPC = H.obj("Core_Player_Controller_C", { GetAddress = function() return 0xF100 end })
local hudCalls = {}
local hostHud = H.obj("UI_Player_Interface_C", {
    ["Change Money Value"] = function(_, d, v) hudCalls[#hudCalls + 1] = { d, v } end })
local gm = H.spawn("Core_Gamemode_C", { Money = 5000, Experience = 0, ["UI Game Interface"] = hostHud })
local windows = 0
Nat5._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() windows = windows + 1 return 0 end,
    rt_redirect_end = function() return 1 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
local as, hudDuring = "not run", nil
Comp._asGuestOrPlain(guestPC, function(pc, price)
    as = Nat5.playingAs()
    hudDuring = gm["UI Game Interface"]
    gm.Money = gm.Money - price                -- the screen's handler: Change Money
end, guestPC, 1200)
check("the order's handler runs inside that guest's window", as == guestPC and windows == 1 and hudDuring ~= hostHud,
      ("%d window(s)"):format(windows))
check("...the store's money moved and the host's HUD shows it", gm.Money == 3800 and hudCalls[1]
      and hudCalls[1][1] == -1200 and hudCalls[1][2] == 3800, #hudCalls)
Nat5.installRedirect = function() return false end
as = "not run"
Comp._asGuestOrPlain(guestPC, function() as = Nat5.playingAs() end)
check("without the native redirect the order still runs, as before (no window)", as == nil and windows == 1)
Nat5.installRedirect = keep.inst
UE.IsServer, UE.IsClient, UE.GetPlayerController = keep.server, keep.client, keep.pc
HG5.reset()
H.reset()
UE.endFrame()
end

do
print("\n-- a text sign, poster or shelf title edited on a guest's screen changes the store --")
local SE, Chr, Chan6 = require("storeedits"), require("character"), require("rpcchan")
SE.reset()
H.reset()
UE.endFrame()
local keep = { server = UE.IsServer, client = UE.IsClient, sa = UE.IsStandalone, send = Chr.sendName,
               to = Chan6.sendTo, pcs = UE.GetAllPlayerControllers, isLocal = UE.IsLocalController, fo = UE.findObject }
UE.IsServer, UE.IsClient, UE.IsStandalone = function() return false end, function() return true end, function() return false end
local names = {}
Chr.sendName = function(prefix, s) names[#names + 1] = prefix .. s return true end
local function at(x, y, z) return function() return { X = x, Y = y, Z = z } end end
local byPath = {}
local function actor(cls, x, y, z, fields)
    local a = H.spawn(cls, fields or {})
    a.K2_GetActorLocation = at(x, y, z)
    byPath[UE.pathOf(a)] = a
    return a
end
UE.findObject = function(p) return byPath[p] end
local sign = actor("TextSign_C", 100, 200, 150, { ["UI Text Command"] = H.obj("UI_Skinmode_Command_TEXT_UI_C", { __isActor = false }),
    ["User Text"] = FText("OPEN 24/7") })
local function ctx(a) return { get = function() return a end } end
SE._onCommit("text", ctx(sign))
SE.tick(1)
check("a guest's text-sign edit goes to the host with the sign's place and its text",
      #names == 1 and names[1] == "RTSE:" .. SE._encode("text", { X = 100, Y = 200, Z = 150 }, "4f50454e2032342f37"), names[1])
local closedSign = actor("TextSign_C", 0, 0, 0, { ["User Text"] = FText("LOADED") })
SE._onCommit("text", ctx(closedSign))
SE.tick(2)
check("a commit with no editor open on this screen (a load) is not an edit", #names == 1)
local poster = actor("PosterFrame_C", 300, 0, 180, { ["UI SKU Command"] = H.obj("UI_Skinmode_Command_SKU_UI_C", { __isActor = false }),
    ["Specific SKU"] = 0 })
SE._onCommit("random", ctx(poster))
poster["Specific SKU"] = 4217                -- Apply picked one (@3762)
SE.tick(3)
check("a random poster sends the SKU the game picked", names[2] and names[2]:find("^RTSE:sku|300|0|180|4217$") ~= nil, names[2])
local shelf = actor("Shelve_C", -50, 40, 0, { ["Shelve Title UI"] = H.obj("UI_Designer_ShelveTitleID_C", { __isActor = false }) })
SE._onCommit("title", ctx(shelf), { get = function() return false end })
SE.tick(4)
check("a shelf title hidden in its editor is sent hidden", names[3] and names[3]:find("^RTSE:title|%-50|40|0|0$") ~= nil, names[3])

-- The host: the same function on its own actor at that place, then every guest.
H.reset()
UE.endFrame()
UE.IsServer, UE.IsClient = function() return true end, function() return false end
local told = {}
local g1 = H.obj("Core_Player_Controller_C", {})
UE.GetAllPlayerControllers = function() return { g1 } end
UE.IsLocalController = function() return false end
Chan6.sendTo = function(pc, k, f) told[#told + 1] = { pc = pc, k = k, f = f } return true end
local got = nil
local hostSign = actor("TextSign_C", 102, 199, 151, { ["Commited Text UI"] = function(self, t) got = t:ToString() end })
SE._onGuestEdit("pc", "text|100|200|150|4f50454e2032342f37")
check("the host's sign at that place gets the guest's text through its own commit", got == "OPEN 24/7", got)
check("...and every guest is told", #told == 1 and told[1].k == "sedit" and told[1].f.k == "text" and told[1].f.v == "4f50454e2032342f37")
local applied = nil
local far = actor("PosterFrame_C", 5000, 0, 0, { ["Apply Material based on SKU"] = function() applied = "far" end })
SE._onGuestEdit("pc", "sku|300|0|180|4217")
check("an edit with no such thing at that place changes nothing", applied == nil and #told == 1)
SE._onGuestEdit("pc", "evil|1|2|3|00")
check("an edit of an unknown kind is ignored", #told == 1)

-- A guest told: the same on its copy, without sending it back.
UE.IsServer, UE.IsClient = function() return false end, function() return true end
names = {}
local gPoster = actor("PosterFrame_C", 301, 1, 180, { ["Specific SKU"] = 0,
    ["UI SKU Command"] = H.obj("UI_Skinmode_Command_SKU_UI_C", { __isActor = false }) })
gPoster["Apply Material based on SKU"] = function(self)
    -- the hook would fire here on the real game: an apply is not this screen's edit
    SE._onCommit("sku", ctx(self))
end
local SS6 = require("skinsync")
local keepExpect, expected = SS6.expect, {}
SS6.expect = function(cls, a) expected[#expected + 1] = { cls = cls, a = a } return true end
SE._onEdit({ k = "sku", x = "300", y = "0", z = "180", v = "4217" })
SE.tick(10)
check("a guest applies the host's poster edit on its copy", gPoster["Specific SKU"] == 4217)
check("...and does not send it back to the host", #names == 0, #names)
check("...and skinsync keeps that film there (not the host's older list)",
      #expected == 1 and expected[1].cls == "PosterFrame_C" and expected[1].a == gPoster, #expected)
SS6.expect = keepExpect

-- SEEN in the game (3 Dec): a guest's design-tool click on a sign gave the
-- materials list and never the text box - the sign's Init Mesh Flow begins
-- with Cast<Core_Gamemode_C>(GetGameMode), null on a guest. Modelled so: the
-- flow runs (its hook fires) and opens nothing; the skin flow opens the picker.
do
    local Hud6, GI6, Talk6 = require("hud"), require("guestinput"), require("talksync")
    local keepFind, keepTalk = Hud6.find, Talk6.guestTalking
    local quitShown = nil
    local hudW = H.obj("UI_Player_Interface_C", { __isActor = false, ["In Skin UI"] = false,
        ["Material UI"] = H.obj("UI_SkinMode_C", { __isActor = false,
            ["Toggle Quit button"] = function(self, on) quitShown = on end }) })
    Hud6.find = function() return hudW end
    local removed = 0
    local function editable(cls, x, uiName, uiCls, create, remove, extra)
        local a = actor(cls, x, 0, 100, extra or {})
        a[create] = function(self) self[uiName] = H.obj(uiCls, { __isActor = false }) end
        a[remove] = function(self) self[uiName] = nil removed = removed + 1 end
        return a
    end
    local gSign = editable("TextSign_C", 900, "UI Text Command", "UI_Skinmode_Command_TEXT_UI_C",
                           "Create Text UI Interface", "Remove Text UI", { ["User Text"] = FText("SALE") })
    local function click(a, kind, pickerOpens)
        local before = SE.beforeTrace()
        SE._onFlow(kind, ctx(a))                       -- Init Mesh Flow ran, and stopped at the cast
        if pickerOpens then hudW["In Skin UI"] = true end
        return SE.afterTrace(before)
    end
    check("a guest's design-tool click on a sign opens the sign's text box on the guest's screen",
          click(gSign, "text", true) == true and UE.valid(gSign["UI Text Command"]) and SE.editing())
    check("...with the picker's Quit button shown - the text box has the keyboard, so that is the guest's way out (seen)",
          quitShown == true)
    local reached = 0
    Talk6.guestTalking = function() reached = reached + 1 return true end
    GI6._onPress(3)
    check("...the guest's keys are text while it is open, not presses for the host", reached == 0, reached)
    SE.tick(20)
    check("...it stays open while the guest's picker is up", UE.valid(gSign["UI Text Command"]) and removed == 0)
    hudW["In Skin UI"] = false                         -- the picker quit: the HUD gave the input back
    SE.tick(21)
    check("...and is closed with the picker", gSign["UI Text Command"] == nil and removed == 1 and not SE.editing())
    GI6._onPress(3)
    check("...then the guest's presses go on as before", reached == 1, reached)
    Talk6.guestTalking = keepTalk
    hudW["In Skin UI"] = true                          -- already in the picker: the flow opens no editor
    check("a click with the picker already up opens no editor (as the game's flow)",
          click(gSign, "text", true) == false and gSign["UI Text Command"] == nil)
    hudW["In Skin UI"] = false
    check("no editor when no picker came up - the guest would have no way out of it",
          click(gSign, "text", false) == false and gSign["UI Text Command"] == nil)
    local hidden = editable("Shelve_C", 1200, "Shelve Title UI", "UI_Designer_ShelveTitleID_C",
                            "Create Shelve Title Designer UI", "Remove Shelve Title Designer UI",
                            { ["Shelve Title exist and Visible"] = false })
    check("a shelf with its title hidden opens no title editor (@6532)",
          click(hidden, "title", true) == false and hidden["Shelve Title UI"] == nil)
    hudW["In Skin UI"] = false
    -- A poster (SEEN): its Init Mesh Flow runs, but its Init Skin Flow is
    -- empty (@7521) - no picker comes up, so no film editor is opened.
    local gPoster2 = editable("PosterFrame_C", 1500, "UI SKU Command", "UI_Skinmode_Command_SKU_UI_C",
                              "Create SKU Interface", "Remove SKU Interface", { ["Specific SKU"] = 3 })
    check("a poster frame brings up no picker on a guest, so no film editor is opened (no way out of it)",
          click(gPoster2, "sku", false) == false and gPoster2["UI SKU Command"] == nil)
    hudW["In Skin UI"] = false
    local shownTitle = editable("Shelve_C", 1800, "Shelve Title UI", "UI_Designer_ShelveTitleID_C",
                                "Create Shelve Title Designer UI", "Remove Shelve Title Designer UI",
                                { ["Shelve Title exist and Visible"] = true })
    check("a shelf with its title shown opens the title editor (seen)",
          click(shownTitle, "title", true) == true and UE.valid(shownTitle["Shelve Title UI"]))
    SE.reset()
    check("leaving the session closes an editor left open", shownTitle["Shelve Title UI"] == nil and not SE.editing())

    -- The wiring: guestinput's picker trace (openSkinPicker) asks storeedits
    -- before and after it. The pawn's trace, run under the stand-in, is where
    -- the game calls the sign's Init Mesh Flow and the skin flow opens the picker.
    hudW["In Skin UI"] = false
    local wSign = editable("TextSign_C", 2100, "UI Text Command", "UI_Skinmode_Command_TEXT_UI_C",
                           "Create Text UI Interface", "Remove Text UI", { ["User Text"] = FText("NEW") })
    wSign.AC_MeshSkin = H.obj("AC_MeshSkin_C", { __isActor = false })
    local wPawn = H.obj("Player_Character_C", { ["Current Tool in hand"] = 2, ["ref Object Look At"] = wSign,
        ["Skin Tool Trace - Distance"] = 400 })
    wPawn["Trace from Camera for Mesh Tool"] = function()
        SE._onFlow("text", ctx(wSign))
        hudW["In Skin UI"] = true
    end
    local GHud = GI6._hud                          -- the hud table guestinput holds (the smoke reloads modules)
    local keepPawn, keepSFO, keepStand = UE.GetPawn, StaticFindObject, GHud.withStandInFor
    UE.GetPawn = function() return wPawn end
    StaticFindObject = function(path)
        if type(path) == "string" and path:find(":Init Skin Flow", 1, true) then return H.obj("Function", { __isActor = false }) end
        return keepSFO(path)
    end
    GHud.withStandInFor = function(_, fn) fn() return true end
    byPath["/Script/Fake.TextSign_C"] = wSign:GetClass()     -- guestinput keeps the flow class by path
    GI6._openSkinPicker()
    check("a guest's design-tool click (guestinput's picker trace) opens the sign's editor through storeedits",
          UE.valid(wSign["UI Text Command"]) and SE.editing())
    UE.GetPawn, StaticFindObject, GHud.withStandInFor = keepPawn, keepSFO, keepStand
    SE.reset()
    Hud6.find = keepFind
end
Chr.sendName, Chan6.sendTo = keep.send, keep.to
UE.IsServer, UE.IsClient, UE.IsStandalone = keep.server, keep.client, keep.sa
UE.GetAllPlayerControllers, UE.IsLocalController, UE.findObject = keep.pcs, keep.isLocal, keep.fo
SE.reset()
H.reset()
UE.endFrame()
end

do
print("\n-- the interface sounds a guest's action plays are not heard on the host --")
local HG7 = require("hostguard")
HG7.reset()
H.reset()
UE.endFrame()
local keep = { server = UE.IsServer, fo = UE.findObject }
UE.IsServer = function() return true end
local t = 100
HG7._setClock(function() return t end)
local cue = H.obj("SoundCue", { __isActor = false, VolumeMultiplier = 0.3 })
local wave = H.obj("SoundWave", { __isActor = false, Volume = 1.0 })
local EDIT = "/Game/VideoStore/asset/sfx/interface/player/sfx_interface_player_editmode_Cue.sfx_interface_player_editmode_Cue"
local FAIL = "/Engine/EditorSounds/Notifications/CompileFailed.CompileFailed"
UE.findObject = function(p) if p == EDIT then return cue elseif p == FAIL then return wave end return nil end
local during = nil
HG7.wrap(H.obj("PlayerController", {}), function() during = { cue.VolumeMultiplier, wave.Volume } end)
check("inside a guest's window the tool-switch cue and the failure sound are silent",
      during and during[1] == 0.0 and during[2] == 0.0)
check("...and stay silent just after it, while the sound plays", cue.VolumeMultiplier == 0.0 and wave.Volume == 0.0)
t = 100.5
HG7.wrap(H.obj("PlayerController", {}), function() end)    -- another window: still the first volumes kept
t = 101.0
HG7.tickHost(t)
check("a second window keeps them silent a little longer", cue.VolumeMultiplier == 0.0)
t = 101.8
HG7.tickHost(t)
check("then each gets back exactly the volume it had", cue.VolumeMultiplier == 0.3 and wave.Volume == 1.0
      and next(HG7._muted()) == nil, ("%s %s"):format(tostring(cue.VolumeMultiplier), tostring(wave.Volume)))
HG7.wrap(H.obj("PlayerController", {}), function() end)
HG7.reset()
check("leaving the session puts them back at once", cue.VolumeMultiplier == 0.3 and wave.Volume == 1.0)
HG7._setClock(nil)
UE.IsServer, UE.findObject = keep.server, keep.fo
HG7.reset()
H.reset()
UE.endFrame()
end

do
print("\n-- an achievement a guest's own action earns is the guest's too --")
local Ach, Nat8, Chan8 = require("achievements"), require("native"), require("rpcchan")
local keep = { server = UE.IsServer, client = UE.IsClient, playing = Nat8.playingAs, send = Chan8.sendTo, sf = UE.staticFind }
local sent = {}
Chan8.sendTo = function(pc, k, f) sent[#sent + 1] = { pc = pc, k = k, f = f } return true end
local guest = H.obj("PlayerController", {})
local function p(v) return { get = function() return v end } end
UE.IsServer, UE.IsClient = function() return true end, function() return false end
Nat8.playingAs = function() return nil end
Ach._forward("unlock", p(17))
check("the host's own achievement is not sent anywhere", #sent == 0)
Nat8.playingAs = function() return guest end
Ach._forward("unlock", p(17))
Ach._forward("stat", p(6), p(3))
check("one earned inside a guest's window goes to that guest", #sent == 2 and sent[1].pc == guest and sent[1].k == "ach"
      and sent[1].f.k == "unlock" and sent[1].f.a == "17" and sent[2].f.k == "stat" and sent[2].f.b == "3")
UE.IsServer, UE.IsClient = function() return false end, function() return true end
local calls = {}
local lib = H.obj("Achievement_C", { __isActor = false,
    ["Unlock Steam Achievement"] = function(_, a) calls[#calls + 1] = "unlock " .. a end,
    ["Increase Progress Of Steam Stats"] = function(_, a, b) calls[#calls + 1] = ("stat %d +%d"):format(a, b) end })
UE.staticFind = function(path) if path:find("Default__Achievement_C", 1, true) then return lib end return nil end
Ach._onAch(sent[1].f)
Ach._onAch(sent[2].f)
check("the guest's own game runs the same library call, for its own Steam", calls[1] == "unlock 17" and calls[2] == "stat 6 +3",
      table.concat(calls, ", "))
Ach._onAch({ k = "clear", a = "1" })
check("anything but an unlock or progress is refused", #calls == 2)
UE.IsServer, UE.IsClient, Nat8.playingAs, Chan8.sendTo, UE.staticFind = keep.server, keep.client, keep.playing, keep.send, keep.sf
end

do
print("\n-- three players: two guests at two machines at once, a third player refused at a taken one --")
local Mach9, Nat9, Chan9 = require("machines"), require("native"), require("rpcchan")
Mach9.reset()
H.reset()
UE.endFrame()
local keep = { server = UE.IsServer, client = UE.IsClient, pc = UE.GetPlayerController, pawn = UE.GetPawn,
               fa = UE.findAll, send = Chan9.sendTo }
UE.IsServer, UE.IsClient = function() return true end, function() return false end
local hostPawn = H.obj("Player_Character_C", { ["Current Tool in hand"] = 1, GetAddress = function() return 0x1A0 end })
local hostPC = H.obj("Core_Player_Controller_C", { Pawn = hostPawn, GetAddress = function() return 0x1A1 end })
UE.GetPlayerController, UE.GetPawn = function() return hostPC end, function() return hostPawn end
local told = {}
Chan9.sendTo = function(pc, k, f) told[#told + 1] = { pc = pc, k = k, f = f } return true end
local function machine(cls, x, playingAs)
    local tin = H.obj("TimelineComponent", { __isActor = false, IsPlaying = function() return false end, Stop = function() end })
    local m = H.obj(cls, { ["In Machine Mode"] = false, ["Player is currently moving"] = false,
        ["Hide Cursor Interface while Using"] = false,
        ["Timeline Moving player to the SlushMachine"] = tin, ["Timeline Moving player out of SlushMachine"] = tin,
        K2_GetActorLocation = function() return { X = x, Y = 0, Z = 90 } end })
    m["Toggle Machine"] = function(self, on)
        self["In Machine Mode"] = on
        self.user = Nat9.playingAs()
    end
    m["Timeline Moving player to the SlushMachine__FinishedFunc"] = function() end
    m["Timeline Moving player out of SlushMachine__FinishedFunc"] = function(self) self["In Machine Mode"] = false end
    return m
end
local desk, popcorn = machine("Return_C", 900), machine("PopcornMachine_C", 2500)
Mach9._forgetPlaces()
UE.findAll = function(short)
    if short == "MachineActor_C" then return { desk, popcorn } end
    return keep.fa(short)
end
local function guest(addr)
    local pawn = H.obj("Player_Character_C", { GetAddress = function() return addr + 1 end })
    return H.obj("Core_Player_Controller_C", { Pawn = pawn, GetAddress = function() return addr end }), pawn
end
local gA, pA = guest(0x2A0)
local gB, pB = guest(0x3A0)
Nat9._fake({
    rt_version = function() return 2, "RewindNative (fake)" end,
    rt_hook_return = function() return 0xD8 end,
    rt_redirect_begin = function() return 0 end,
    rt_redirect_end = function() return 1 end,
    rt_unhook_all = function() return 0 end,
    rt_stats = function() return 4, 0xD8, 0, 0 end,
    rt_read_ptr = function() return nil end,
})
local sit = UE.rotArg({ Pitch = 1, Yaw = 0, Roll = 0 })
Mach9.onGuest(gA, pA, "machine", { X = 900, Y = 0, Z = 90 }, sit)
Mach9.onGuest(gB, pB, "machine", { X = 2500, Y = 0, Z = 90 }, sit)
local seated = Mach9._seated()
check("two guests sit at two different machines at the same time, each as itself",
      desk["In Machine Mode"] and popcorn["In Machine Mode"] and desk.user == gA and popcorn.user == gB
      and seated[gA:GetFullName()] ~= nil and seated[gB:GetFullName()] ~= nil)
-- A third player (guest B again, getting up and walking to the desk A has).
Mach9.onGuest(gB, pB, "machine", { X = 900, Y = 0, Z = 90 }, sit)
check("a guest at a machine another guest has is refused, and the first keeps it",
      desk.user == gA and seated[gA:GetFullName()] ~= nil and seated[gB:GetFullName()] == nil)
check("...and is told, once", #told == 1 and told[1].pc == gB and told[1].k == "hosterr"
      and told[1].f.t == "Somebody else is using this machine.", #told)
Mach9.onGuest(gB, pB, "machine", { X = 900, Y = 0, Z = 90 }, sit)
check("...not again every few seconds", #told == 1)
UE.IsServer, UE.IsClient, UE.GetPlayerController, UE.GetPawn = keep.server, keep.client, keep.pc, keep.pawn
UE.findAll, Chan9.sendTo = keep.fa, keep.send
Mach9.reset()
Mach9._forgetPlaces()
H.reset()
UE.endFrame()
end

do
print("\n-- the host's pause menu does not freeze the guests' store (patch 04, F16) --")
local PM = require("pausemenu")
PM.reset()
local saved = { UE.IsServer, UE.GetAllPlayerControllers, UE.IsLocalController, UE.GetGameplayStatics, UE.GetWorld, UE.findAll }
local paused = true
local gs = H.obj("GameplayStatics", { IsGamePaused = function() return paused end,
    SetGamePaused = function(_, w, v) paused = v end })
local host, guest = H.obj("PlayerController", {}), H.obj("PlayerController", {})
local players = { host, guest }
UE.IsServer = function() return true end
UE.GetAllPlayerControllers = function() return players end
UE.IsLocalController = function(pc) return pc == host end
UE.GetGameplayStatics = function() return gs end
UE.GetWorld = function() return H.obj("World", {}) end
local menus = {}
UE.findAll = function(short) if short == "UI_ESC-Menu_C" then return menus end return saved[6](short) end
local t = 1000
local built = PM._queue()
built[#built + 1] = H.obj("UI_ESC-Menu_C", { __isActor = false })
PM.tick(t)
check("with a guest connected, the host's pause menu leaves the store running", paused == false)
players, paused = { host }, true
built = PM._queue()
built[#built + 1] = H.obj("UI_ESC-Menu_C", { __isActor = false })
t = t + 2
PM.tick(t)
check("alone, the host's pause menu still pauses", paused == true)
-- A guest joins while that menu is still open: the next check (1 s) unpauses.
menus = { H.obj("UI_ESC-Menu_C", { __isActor = false, IsInViewport = function() return true end }) }
players = { host, guest }
t = t + 2
PM.tick(t)
check("a guest who joins while the host's menu is open is not left frozen", paused == false)
-- A failed save pauses with no pause menu up (UI_Saving "Save Failed" @153):
-- that waits for its OK, as in the game.
menus, paused = {}, true
t = t + 2
PM.tick(t)
check("a pause with no pause menu on screen (a failed save) is left to the game", paused == true)
-- The "Back to the store" button switched off: the store still keeps running.
PM.init({ PauseMenuBackToStore = false })
paused = true
built = PM._queue()
built[#built + 1] = H.obj("UI_ESC-Menu_C", { __isActor = false })
t = t + 2
PM.tick(t)
check("with the pause-menu button switched off, the guests' store still keeps running", paused == false)
PM.init({})
PM.reset()
UE.IsServer, UE.GetAllPlayerControllers, UE.IsLocalController, UE.GetGameplayStatics, UE.GetWorld, UE.findAll =
    saved[1], saved[2], saved[3], saved[4], saved[5], saved[6]
end

do
print("\n-- the popcorn level: the host's, with every player's changes added (F19) --")
local Conc, GI = require("concessions"), require("guestinput")
Conc.reset()
local keep = { server = UE.IsServer, client = UE.IsClient, fa = UE.findAll, act = Chan.sendAction, mach = GI.machine }
local function popcorn(level)
    local m = H.obj("PopcornMachine_C", { ["Popcorn Fullness Normalize"] = level,
        K2_GetActorLocation = function() return { X = 1941, Y = -1426, Z = 90 } end,
        ["Update Popcorn Fillness"] = function(self, d) self["Popcorn Fullness Normalize"] = self["Popcorn Fullness Normalize"] + d end })
    m.GetFName = function() return FName("PopcornMachine_C_1") end
    return m
end
local hostM, guestM = popcorn(0.5), popcorn(0.5)
local onHost = true
UE.findAll = function(short)
    if short == "PopcornMachine_C" then return { onHost and hostM or guestM } end
    return keep.fa(short)
end
local function host() onHost = true UE.IsServer, UE.IsClient = function() return true end, function() return false end end
local function guest() onHost = false UE.IsServer, UE.IsClient = function() return false end, function() return true end end
local at = { X = 1941, Y = -1426, Z = 90 }
local sends = {}
Chan.sendAction = function(code, loc, rot) sends[#sends + 1] = { code = code, loc = loc, rot = rot } return 1 end
GI.machine = function() return { at = at, obj = guestM, name = "PopcornMachine_C" } end
local function level(m) return m["Popcorn Fullness Normalize"] end
local function toHost()
    host()
    for _, a in ipairs(sends) do Conc.onGuest(H.obj("PlayerController", {}), nil, "concDelta", a.loc, a.rot) end
    sends = {}
end
local t = 100
guest()
Conc.tickGuest(t)                                  -- sits down at 0.5
guestM["Popcorn Fullness Normalize"] = 0.8         -- pours
t = t + 0.5
Conc.tickGuest(t)
toHost()
check("a guest's pour is added to the host's level (0.5 + 0.3)", math.abs(level(hostM) - 0.8) < 0.002, level(hostM))
hostM["Popcorn Fullness Normalize"] = 0.6          -- the host scoops two cups
guest()
guestM["Popcorn Fullness Normalize"] = 0.9         -- the guest pours a little more
t = t + 0.5
Conc.tickGuest(t)
toHost()
check("the host's own scoop is kept: the guest's +0.1 makes 0.7, not 0.9", math.abs(level(hostM) - 0.7) < 0.002, level(hostM))
-- The host's level reaches the guest mid-pour: the guest's screen stays as it is.
guest()
Conc._onConc({ n = "1", m1 = "PopcornMachine_C_1", v1 = "0.700", k = "0", h = "0" })
check("mid-pour the guest keeps its own screen", math.abs(level(guestM) - 0.9) < 0.002, level(guestM))
-- A quiet second later the host's level is taken, and counted from.
t = t + 1.5
Conc.tickGuest(t)
Conc._onConc({ n = "1", m1 = "PopcornMachine_C_1", v1 = "0.700", k = "0", h = "0" })
check("after a quiet second the guest takes the host's level (0.7)", math.abs(level(guestM) - 0.7) < 0.002, level(guestM))
t = t + 0.5
Conc.tickGuest(t)
check("...and taking it is not reported back as a change of its own", #sends == 0, #sends)
-- Two guests at once: each one's change adds up on the host.
host()
local pc = H.obj("PlayerController", {})
Conc.onGuest(pc, nil, "concDelta", at, { Pitch = 0, Yaw = 100 - 20, Roll = 0 })     -- one scoops 0.2
Conc.onGuest(pc, nil, "concDelta", at, { Pitch = 0, Yaw = 100 + 10, Roll = 0 })     -- the other pours 0.1
check("two players' changes add up on the host (0.7 - 0.2 + 0.1)", math.abs(level(hostM) - 0.6) < 0.002, level(hostM))
Conc.onGuest(pc, nil, "concDelta", at, { Pitch = 0, Yaw = 100 + 90, Roll = 0 })
check("the host keeps the level within the machine (clamped at full)", math.abs(level(hostM) - 1.0) < 0.002, level(hostM))
-- A rotator that arrives as -170 (the wire's -180..180) is still +0.9.
hostM["Popcorn Fullness Normalize"] = 0.05
Conc.onGuest(pc, nil, "concDelta", at, { Pitch = 0, Yaw = 190 - 360, Roll = 0 })
check("a change sent above 180 degrees and read back negative is still the same change",
      math.abs(level(hostM) - 0.95) < 0.002, level(hostM))
UE.IsServer, UE.IsClient, UE.findAll, Chan.sendAction, GI.machine = keep.server, keep.client, keep.fa, keep.act, keep.mach
Conc.reset()
end

do
print("\n-- tapes in a guest's hands when the host saves: saved loose, not rented out (F17) --")
local SC, HG = require("savecarry"), require("hostguard")
SC.reset()
local keep = { server = UE.IsServer, sa = UE.IsStandalone, pcs = UE.GetAllPlayerControllers, loc = UE.IsLocalController,
               sf = UE.staticFind, fo = UE.findObject, clock = os.clock }
local t = 500
os.clock = function() return t end
local cart = H.obj("Class", { __isActor = false })
UE.staticFind = function(path)
    if path == "/Game/VideoStore/asset/prop/vhs/Cartridge_Base.Cartridge_Base_C" then return cart end
    return keep.sf(path)
end
local byPath = {}
local n = 0
local function obj(cls, props)
    n = n + 1
    local o = H.obj(cls, props)
    local path = "/Game/Store.Store:" .. cls .. "_" .. n
    o.GetFullName = function() return cls .. " " .. path end
    o.GetPathName = function() return path end
    byPath[path] = o
    return o
end
UE.findObject = function(path) return byPath[path] or keep.fo(path) end
local guestPawn = obj("Player_Character_C", {})
local hostPawn = obj("Player_Character_C", {})
local function tape(parent)
    return obj("videotape_C", { ["Currently in Hand"] = true, ["Simulated Physics"] = false,
        IsA = function(_, c) return c == cart end, GetAttachParentActor = function(self) return self.parent end, parent = parent })
end
local held, s1, s2 = tape(guestPawn), tape(guestPawn), tape(guestPawn)
local hostHeld = tape(hostPawn)
local function arr(items) return { ForEach = function(_, fn) for i, v in ipairs(items) do fn(i, { get = function() return v end }) end end } end
guestPawn["Object Hold"], guestPawn["Objects Inventory"] = held, arr({ s1, s2 })
hostPawn["Object Hold"] = hostHeld
local hostPC = obj("PlayerController", { Pawn = hostPawn })
local guestPC = obj("PlayerController", { Pawn = guestPawn })
UE.IsServer, UE.IsStandalone = function() return true end, function() return false end
UE.GetAllPlayerControllers = function() return { hostPC, guestPC } end
UE.IsLocalController = function(pc) return pc == hostPC end
-- The cartridge step reads the two values (Cartridge_Base Save @4258, @4386).
local function saved(tp) return { hand = tp["Currently in Hand"], phys = tp["Simulated Physics"] } end
-- Through the game's own save steps: the two Blueprint hooks.
local P = SC._paths
H.staticObjects[P.open] = H.obj("Function", { __isActor = false })
H.staticObjects[P.close] = H.obj("Function", { __isActor = false })
SC.tick(t)
check("the host's save steps are watched (Weather opens, Console Base closes)", H.hooks[P.open] ~= nil and H.hooks[P.close] ~= nil)
if H.hooks[P.open] then H.hooks[P.open](nil) end
local rec = { saved(held), saved(s1), saved(s2) }
check("while the host saves, the 3 tapes a guest carries are written as not in hand, falling (no rent storage on load)",
      rec[1].hand == false and rec[1].phys == true and rec[2].hand == false and rec[3].phys == true)
check("the host's own tape is saved as the game always did", hostHeld["Currently in Hand"] == true
      and hostHeld["Simulated Physics"] == false)
-- A tape the guest picks up while the save runs: the game's Pickup sets it in hand.
local late = tape(guestPawn)
guestPawn["Object Hold"] = late
HG.wrap(guestPC, function() late["Currently in Hand"] = true end)
check("a tape picked up in a guest window mid-save is written loose too", late["Currently in Hand"] == false
      and late["Simulated Physics"] == true)
guestPawn["Object Hold"] = held
-- One tape thrown meanwhile: the game set it, it is left alone.
s2.parent = nil
s2["Simulated Physics"] = true
-- One shelved meanwhile: the shelf writes only Currently in Hand (false).
local shelf = obj("Shelve_C", {})
s1.parent = shelf
s1["Currently in Hand"] = false
t = t + 0.1
SC.tick(t)
check("a tape the guest shelves mid-save gets its physics back at once (it would fall off the shelf on load)",
      s1["Simulated Physics"] == false and s1["Currently in Hand"] == false)
if H.hooks[P.close] then H.hooks[P.close](nil) end
check("once the save is written, the tapes still in the guest's hands are in hand again, as they were",
      held["Currently in Hand"] == true and held["Simulated Physics"] == false and SC._open() == nil)
check("...the shelved one stays as the shelf left it", s1["Currently in Hand"] == false and s1["Simulated Physics"] == false)
check("...and one thrown during the save is left as the game set it", s2["Simulated Physics"] == true
      and s2["Currently in Hand"] == false)
-- A save that never reaches its last step: undone after 15 s.
s2.parent, s1.parent, s1["Currently in Hand"] = guestPawn, guestPawn, true
SC._onOpen()
t = t + 16
SC.tick(t)
check("a save that never finished is undone after 15 s", SC._open() == nil and s1["Currently in Hand"] == true)
-- Alone (no guest): nothing to do.
UE.GetAllPlayerControllers = function() return { hostPC } end
SC._onOpen()
check("alone, the save is the game's own", hostHeld["Currently in Hand"] == true)
SC._restore("test")
UE.IsServer, UE.IsStandalone, UE.GetAllPlayerControllers, UE.IsLocalController = keep.server, keep.sa, keep.pcs, keep.loc
UE.staticFind, UE.findObject, os.clock = keep.sf, keep.fo, keep.clock
H.staticObjects[P.open], H.staticObjects[P.close], H.hooks[P.open], H.hooks[P.close] = nil, nil, nil, nil
SC.reset()
end

do
print("\n-- the host's day is over: no orders, hires or claims from a guest until the new day (F22) --")
local GI, Nat, UIMx, Stf, Calx, Rep, Comp = require("guestinput"), require("native"), require("uimachines"),
    require("staffbook"), require("calendar"), require("repairs"), require("computer")
local keep = { gm = UE.GetGameMode, ir = Nat.installRedirect, send = Chan.sendTo, server = UE.IsServer,
               u = UIMx.onGuest, s = Stf.onGuest, c = Calx.onGuest, r = Rep.onGuest }
local summaryUp = true
local gm = H.obj("Core_Gamemode_C", { ["End of Day Interface"] = H.obj("UI_EndOfTheDay_C", { __isActor = false,
    IsInViewport = function() return summaryUp end }) })
UE.GetGameMode = function() return gm end
Nat.installRedirect = function() return true end
UE.IsServer = function() return true end
local told, ran = {}, {}
Chan.sendTo = function(pc, k, f) told[#told + 1] = { k = k, f = f } return true end
UIMx.onGuest = function() ran[#ran + 1] = "uim" end
Stf.onGuest = function() ran[#ran + 1] = "staff" end
Calx.onGuest = function() ran[#ran + 1] = "cal" end
Rep.onGuest = function() ran[#ran + 1] = "repair" end
local pawn = H.obj("Player_Character_C", {})
local pc = H.obj("PlayerController", { Pawn = pawn })
local loc, rot = { X = 1, Y = 1, Z = 1 }, { Pitch = 0, Yaw = 0, Roll = 0 }
for _, code in ipairs({ 21, 22, 23 }) do GI._replay(pc, code, loc, rot) end
check("with the host's summary up, a guest's catalogue order, hire and calendar claim are not run",
      #ran == 0, table.concat(ran, ","))
check("...and each guest is told once, on that module's own reply (its wait clears)",
      #told == 3 and told[1].k == "uimres" and told[2].k == "stfres" and told[3].k == "calres"
      and told[1].f.ok == "0" and told[1].f.t:find("day is over", 1, true) ~= nil, #told)
GI._replay(pc, 24, loc, rot)
check("a repair the guest's own desk already finished is still answered", ran[1] == "repair", table.concat(ran, ","))
told = {}
Comp.onGuest(pc, { X = 1, Y = 4121823, Z = 2 }, { Pitch = 77, Yaw = 0, Roll = 0 })
check("an office-computer order is refused the same way", #told == 1 and told[1].k == "cres" and told[1].f.ok == "0"
      and told[1].f.t:find("day is over", 1, true) ~= nil, #told)
summaryUp, ran, told = false, {}, {}
GI._replay(pc, 21, loc, rot)
check("once the new day starts, a guest's order runs again", ran[1] == "uim" and #told == 0, table.concat(ran, ","))
UE.GetGameMode, Nat.installRedirect, Chan.sendTo, UE.IsServer = keep.gm, keep.ir, keep.send, keep.server
UIMx.onGuest, Stf.onGuest, Calx.onGuest, Rep.onGuest = keep.u, keep.s, keep.c, keep.r
end

do
print("\n-- a forwarded popup loses the key the guest's controller had none for, also in rich text (seen in the game) --")
local Tut = require("tutorials")
local p = H.obj("Popup_C", { Title = FText("DESIGN TOOL"),
    Description = FText("Use your <name>Design Tool</> (<number>None</>) to change the look of the walls, the floor, and the ceiling."),
    ["OK Button Visible"] = true })
local f = Tut.popupFields(p)
check("the game's own \"(<number>None</>)\" is taken out of the guest's popup",
      f.de == "Use your <name>Design Tool</> to change the look of the walls, the floor, and the ceiling.", f.de)
end

do
print("\n-- carrying: a tape the guest's own game picked up but the host left on the floor is not left flagged in hand --")
local CS = require("carrysync")
local hand = H.obj("SceneComponent", { __isActor = false })
local moved = nil
local tape = H.obj("videotape_C", { ["Currently in Hand"] = true, ["Simulated Physics"] = false,
    ReplicatedMovement = { Location = { X = 2461, Y = -2724, Z = -29 }, Rotation = { Pitch = 0, Yaw = 90, Roll = 0 } },
    K2_GetActorLocation = function() return { X = 2442, Y = -2681, Z = 150 } end,
    K2_DetachFromActor = function(self) self.detached = true end,
    K2_SetActorLocationAndRotation = function(_, at) moved = at end })
local ok = CS._restore(tape, { comp = nil }, { comp = hand, root = H.obj("SceneComponent", { __isActor = false }) })
check("put back on the floor where the host has it, and no longer \"Currently in Hand\" here (seen in the game)",
      ok == true and tape.detached == true and moved ~= nil and moved.X == 2461 and tape["Currently in Hand"] == false,
      ("ok %s, detached %s, in hand %s"):format(tostring(ok), tostring(tape.detached), tostring(tape["Currently in Hand"])))
check("... and its physics flag is the game's own (not written)", tape["Simulated Physics"] == false)
end

-- A FRAME'S SHARE (MEASURED, live, 4 Dec 2026, rt.prof on the host: 45 ms a
-- second of the host's game thread, single passes up to 27 ms - felt as mouse
-- jitter). The modules that went through a whole list in one call now stop
-- when their share of the frame (budget.lua, 1 ms) is used and go on next
-- call. Here every property read costs 20 us on a fake clock, with 100, 300
-- and 1000 tapes: each call stays near 1 ms, and the pass still reaches every
-- one. "one call, whole" is the same work with the share switched off - what
-- a call cost before.
;(function()
    print("\n-- a frame's share: one call's cost with 100, 300 and 1000 tapes (budget.lua) --")
    local Budget = require("budget")
    local Chan = require("rpcchan")
    local COST = 20                       -- us per property read
    local work, bounded = 0, true
    local seen = {}
    Budget.setClock(function() return bounded and work or 0 end)
    local was = { TryGet = UE.TryGet, findAll = UE.findAll, IsServer = UE.IsServer, IsClient = UE.IsClient,
                  pcs = UE.GetAllPlayerControllers, isLocal = UE.IsLocalController, alive = UE.alive,
                  valid = UE.valid, broadcast = Chan.broadcast }
    local lists = {}
    UE.TryGet = function(o, name, ...)
        work = work + COST
        if type(o) == "table" and o.__bench then seen[o] = true end
        return was.TryGet(o, name, ...)
    end
    UE.findAll = function(c) if lists[c] then return lists[c] end return was.findAll(c) end
    UE.alive = function(o) if type(o) == "table" and o.__bench then return true end return was.alive(o) end
    UE.valid = function(o) if type(o) == "table" and o.__bench then return true end return was.valid(o) end
    local guest = { __bench = true }
    UE.GetAllPlayerControllers = function() return { guest } end
    UE.IsLocalController = function(pc) return pc ~= guest end
    local sent = {}
    Chan.broadcast = function(t, f) sent[#sent + 1] = { t, f } return 1 end
    local LIMIT = 1000 + 400              -- the share, plus the item it was on when it ran out

    -- Run `call` until `done()`; the dearest call and how many it took.
    local function run(call, done, max)
        local worst, calls = 0, 0
        repeat
            local t0 = work
            UE.endFrame() UE.beginFrame()
            call(calls)
            calls = calls + 1
            worst = math.max(worst, work - t0)
        until done() or calls >= (max or 2000)
        return worst, calls
    end
    local function count(list) local n = 0 for _, a in ipairs(list) do if seen[a] then n = n + 1 end end return n end
    local function tapes(n, make)
        local out = {}
        for i = 1, n do out[i] = make(i) end
        return out
    end

    for _, N in ipairs({ 100, 300, 1000 }) do
        -- The host's sweep over a class of N tapes.
        local Rep = require("replication")
        local list = tapes(N, function(i)
            return H.obj("videotape_C", { __bench = true, bReplicates = true, bReplicateMovement = true })
        end)
        lists["BenchTape_C"] = list
        Rep.init({ ReplicatedClasses = { "BenchTape" }, PropNetUpdateFrequency = 10, PawnNetUpdateFrequency = 30 })
        Rep.setActive(true)
        UE.IsServer, UE.IsClient = function() return true end, function() return false end
        bounded, seen = false, {}
        local whole = run(function() Rep.sweep() end, function() return true end)
        bounded, seen = true, {}
        local worst, calls = run(function() Rep.sweep() end, function() return count(list) == N end)
        check(("sweep, %d tapes: one call %d us at most (whole: %d us), every tape reached in %d calls"):format(
                  N, worst, whole, calls),
              worst <= LIMIT and count(list) == N, ("%d of %d"):format(count(list), N))
        -- A new day's fast round at the live cost (10.8 ms for a chunk of up to 120:
        -- ~90 us an actor, about ten a call) still reaches every tape: a burst
        -- is counted in whole classes, and a cut-short one goes on next call.
        COST, seen = 90, {}
        Rep.hostBurst("bench")
        local bNow, bCalls = 0, 0
        repeat
            UE.endFrame() UE.beginFrame()
            Rep.tickHost(bNow)
            bNow, bCalls = bNow + 0.1, bCalls + 1
        until Rep._burstLeft() <= 0 or bCalls > 5000
        COST = 20
        check(("a new day's fast round, %d tapes at 90 us each: all reached before it ends (%d calls)"):format(N, bCalls),
              count(list) == N, ("%d of %d"):format(count(list), N))
        Rep.setActive(false)

        -- The guest's movement-flag pass over the same class.
        UE.IsServer, UE.IsClient = function() return false end, function() return true end
        Rep.setActive(true)
        Rep._resetGuestState()
        bounded, seen = false, {}
        local gWhole = run(function() Rep.patchGuestMovement() end, function() return true end)
        Rep._resetGuestState()
        bounded, seen = true, {}
        local clockWas = os.clock
        local tick = 1e6
        os.clock = function() tick = tick + 1 return tick end   -- every call is a new slice
        local gWorst, gCalls = run(function() Rep.patchGuestMovement() end, function() return count(list) == N end)
        os.clock = clockWas
        check(("guest movement pass, %d tapes: one call %d us at most (whole: %d us), all in %d calls"):format(
                  N, gWorst, gWhole, gCalls),
              gWorst <= LIMIT and count(list) == N, ("%d of %d"):format(count(list), N))
        Rep.setActive(false)
        Rep.init(require("config"))
        Rep._resetGuestState()
        lists["BenchTape_C"] = nil

        -- The guest's ghost check over N PickupActors.
        local R = require("reconcile")
        R.reset()
        local things = tapes(N, function(i)
            local root = H.obj("SceneComponent", { __isActor = false, __bench = true,
                RelativeLocation = { X = i, Y = 0, Z = 60 } })
            return H.obj("videotape_C", { __bench = true, RootComponent = root, Role = 1, bHidden = false,
                bReplicateMovement = true, ReplicatedMovement = { Location = { X = i, Y = 0, Z = 60 } },
                AttachmentReplication = {} })
        end)
        lists["PickupActor_C"] = things
        local t = 1e5
        bounded, seen = false, {}
        local rWhole = run(function() R.tickGuest(t) t = t + 1 end, function() return true end)
        R.reset()
        bounded, seen = true, {}
        local rWorst, rCalls = run(function() R.tickGuest(t) t = t + 1 end, function() return count(things) == N end)
        check(("ghost check, %d tapes: one look %d us at most (whole slice: %d us), all looked at in %d looks"):format(
                  N, rWorst, rWhole, rCalls),
              rWorst <= LIMIT and count(things) == N, ("%d of %d"):format(count(things), N))
        R.reset()
        lists["PickupActor_C"] = nil

        -- The host's skin scan: N shelves, every one sent, a share a call.
        local SkinSync = require("skinsync")
        SkinSync.reset()
        UE.IsServer, UE.IsClient = function() return true end, function() return false end
        local shelves = tapes(N, function(i)
            return H.obj("Shelve_C", { __bench = true,
                AC_MeshSkin = H.obj("AC_MeshSkin_C", { __isActor = false, __bench = true,
                    ["Current Mesh Use"] = i % 4, ["Current Skin Use"] = 1 }),
                K2_GetActorLocation = function() return { X = i * 10, Y = 0, Z = 0 } end })
        end)
        lists["Shelve_C"] = shelves
        local function skinsSent()
            local n = 0
            for _, m in ipairs(sent) do
                if m[1] == "skins" then for _ in pairs(m[2]) do n = n + 1 end end
            end
            return n
        end
        local now = 1e4
        bounded, sent = false, {}
        local sWhole = run(function() SkinSync.tickHost(now) now = now + 40 end, function() return skinsSent() > 0 end, 3)
        local wholeSent = skinsSent()
        SkinSync.reset()
        bounded, sent = true, {}
        local first = true
        local sWorst, sCalls = run(function()
            SkinSync.tickHost(now)
            if first then now, first = now + 40, false end      -- due once, then the job's own calls
        end, function() return skinsSent() > 0 end)
        check(("skin scan, %d shelves: one call %d us at most (whole: %d us), all %d sent after %d calls"):format(
                  N, sWorst, sWhole, skinsSent(), sCalls),
              sWorst <= LIMIT and skinsSent() == N and wholeSent == N, ("%d / %d of %d"):format(skinsSent(), wholeSent, N))
        SkinSync.reset()
        lists["Shelve_C"] = nil
    end

    -- The channel's inbox: 40 messages of 300 us each, a share a call, in order,
    -- and one that came in meanwhile after the ones left over.
    do
        local got = {}
        Chan.on("benchmsg", function(f) work = work + 300 got[#got + 1] = f.n end)
        bounded = false
        for n = 1, 40 do Chan._queue("benchmsg", { n = n }) end
        local t0 = work
        Chan.pump()
        local pWhole = work - t0
        bounded, got = true, {}
        for n = 1, 40 do Chan._queue("benchmsg", { n = n }) end
        local pWorst, pCalls, late = 0, 0, false
        repeat
            t0 = work
            Chan.pump()
            pCalls = pCalls + 1
            pWorst = math.max(pWorst, work - t0)
            if not late then Chan._queue("benchmsg", { n = 41 }) late = true end
        until #got >= 41 or pCalls > 100
        local inOrder = #got == 41
        for k = 1, #got do if got[k] ~= k then inOrder = false end end
        check(("channel, 40 messages: one pump %d us at most (whole: %d us), all in order in %d pumps"):format(
                  pWorst, pWhole, pCalls),
              pWorst <= LIMIT and inOrder, table.concat(got, ","))
        Chan.on("benchmsg", nil)
    end

    -- THE FRAME, AS SCHEDULED (sched.lua), with listings charged. MEASURED
    -- (live, 4 Dec 2026, 1.9.7 first cut: 157 ms/s, 1714 frames of 8 ms or
    -- more): the fill phases ran every frame busy or not, and the sky read
    -- called :get() on objects (~1 ms each, ue.lua UE.unwrap). Here the real
    -- scheduler runs the sliced phases at 118 frames a second for 10 s with
    -- 300 and 1000 tapes and shelves; findAll costs what it cost live (0.1 ms
    -- + 3.5 us an actor, once a frame per class - the frame cache), findFirst
    -- 0.12 ms - then 2 ms flat for each, the pessimistic case.
    for _, model in ipairs({ "live", "2ms" }) do
        for _, N in ipairs({ 300, 1000 }) do
            local Rep = require("replication")
            local SkinSync = require("skinsync")
            local World = require("worldsync")
            local Sched = require("sched")
            local tapesN = tapes(N, function(i)
                return H.obj("videotape_C", { __bench = true, bReplicates = true, bReplicateMovement = true })
            end)
            local shelvesN = tapes(N, function(i)
                return H.obj("Shelve_C", { __bench = true,
                    AC_MeshSkin = H.obj("AC_MeshSkin_C", { __isActor = false, __bench = true,
                        ["Current Mesh Use"] = i % 4, ["Current Skin Use"] = 1 }),
                    K2_GetActorLocation = function() return { X = i * 10, Y = 0, Z = 0 } end })
            end)
            lists["BenchTape_C"], lists["Shelve_C"] = tapesN, shelvesN
            local listed = {}
            local findAllBase = UE.findAll
            UE.findAll = function(c)
                local l = findAllBase(c)
                if not listed[c] then
                    listed[c] = true
                    work = work + (model == "live" and (100 + 3.5 * #(l or {})) or 2000)
                end
                return l
            end
            local findFirstWas = UE.findFirst
            UE.findFirst = function(c)
                if not listed["F:" .. c] then
                    listed["F:" .. c] = true
                    work = work + (model == "live" and 120 or 2000)
                end
                return findFirstWas(c)
            end
            UE.IsServer, UE.IsClient = function() return true end, function() return false end
            Rep.init({ ReplicatedClasses = { "BenchTape" }, PropNetUpdateFrequency = 10, PawnNetUpdateFrequency = 30 })
            Rep.setActive(true)
            SkinSync.reset() World.reset()
            local S = Sched.new({ budget = 0.001, clock = function() return work / 1e6 end })
            local function fill(fn) return function() return fn() == true end end
            local per = {}
            local function timed(name, fn)
                return function(now)
                    local t0 = work
                    fn(now)
                    local e = per[name] or { us = 0, n = 0 }
                    e.us, e.n = e.us + (work - t0), e.n + 1
                    per[name] = e
                end
            end
            S:add("World.tickHost", 0.1, timed("World", function(now) World.tickHost(now) end), nil, fill(World.busy))
            S:add("SkinSync.tickHost", 0.1, timed("SkinSync", function(now) SkinSync.tickHost(now) end), nil, fill(SkinSync.busy))
            S:add("Replication.sweep", 0.5, timed("sweep", function() Rep.sweep() end), nil, fill(Rep.busy))
            S:add("Replication.tickHost", 0.1, timed("Rep.tickHost", function(now) Rep.tickHost(now) end))
            local now, frames, worst, total, over2 = 5e4, 118 * 10, 0, 0, 0
            bounded, seen = true, {}
            local wasClock = os.clock
            os.clock = function() return now end
            for _ = 1, frames do
                local f0 = work
                listed = {}
                UE.endFrame() UE.beginFrame()
                S:frame(now)
                local d = work - f0
                worst, total = math.max(worst, d), total + d
                if d >= 2000 then over2 = over2 + 1 end
                now = now + 1 / 118
            end
            os.clock = wasClock
            local msPerS = total / 1000 / 10
            local parts = {}
            for k, e in pairs(per) do parts[#parts + 1] = ("%s %.1f ms/s (x%d)"):format(k, e.us / 1000 / 10, e.n) end
            table.sort(parts)
            print("         by phase: " .. table.concat(parts, ", ") .. (" | frames %d, total %.0f ms, work %.0f"):format(frames, total / 1000, work))
            local reached = count(tapesN)
            check(("scheduled frames (%s listings), %d tapes + %d shelves: the dearest frame %.2f ms, %.1f ms/s, %d frame(s) of 2 ms or more; sweep reached %d"):format(
                      model, N, N, worst / 1000, msPerS, over2, reached),
                  -- A frame that lists a class pays the listing (live: 0.1 ms
                  -- + 3.5 us an actor, 3.6 ms for 1000): no frame more than
                  -- 2 ms or one listing and a little, whichever is more.
                  (model ~= "live" or (worst < math.max(2000, 100 + 3.5 * N + 300) and msPerS <= 45)) and reached == N,
                  ("worst %d us, %.1f ms/s, %d over 2 ms"):format(worst, msPerS, over2))
            Rep.setActive(false) Rep.init(require("config")) Rep._resetHostState()
            SkinSync.reset() World.reset()
            UE.findAll, UE.findFirst = findAllBase, findFirstWas
            lists["BenchTape_C"], lists["Shelve_C"] = nil, nil
        end
    end

    UE.TryGet, UE.findAll, UE.IsServer, UE.IsClient = was.TryGet, was.findAll, was.IsServer, was.IsClient
    UE.GetAllPlayerControllers, UE.IsLocalController, UE.alive, UE.valid = was.pcs, was.isLocal, was.alive, was.valid
    Chan.broadcast = was.broadcast
    Budget.setClock(function() return 0 end)
end)()
do
print("\n-- holographic tapes and game cartridges on a guest (tapeart.lua) --")
-- A guest's tape is spawned by replication: its construction script picks the
-- material on rarity 0 (bp/Cartridge_Base.txt @556) before Product Structure
-- lands; a game cartridge's Create Materials runs on genre 0 (-> black).
local TapeArt = require("tapeart")
local T = { real = { findAll = UE.findAll, isClient = UE.IsClient, load = UE.load }, list = {}, client = true }
local B, BX, GD = "BaseStructure_2_FBB12C464AE570CAFD12ED8506160683", "BoxData_25_B5A798DA4F509BDCCF4B189171C1DA10",
                  "GameData_34_BCBD34374FEBA7FBF4BCDAA8AD713241"
local SKUF, RARF = "SKU_26_C5F25F4E49D05A4DEC2DEEAE5AEE5876", "Rarityoftheprint_21_2CE41A2E4CFBE62E26CA5AA1867213B8"
local GEN, HOL = "Genre_39_8F38DC364314469FC08A2AB858AC3CF8", "ColorCartridgeHolo_46_BFAE8900401A1796312A22A78236D572"
local VHS = "/Game/VideoStore/core/shader/VHS/M_VHS_Master.M_VHS_Master"
local HOLO = "/Game/VideoStore/core/shader/VHS/M_VHS_Master-Holographic.M_VHS_Master-Holographic"
local BLACK = "/Engine/EngineDebugMaterials/BlackUnlitMaterial.BlackUnlitMaterial"
local SAGA_GREEN = "/Game/VideoStore/asset/textures/T_SAGA_A_01/MI_SAGA_Green.MI_SAGA_Green"
local SAGA_COVER = "/Game/VideoStore/core/shader/VideoGame/MI_VideoGame_Master_Saga.MI_VideoGame_Master_Saga"
local GENERIC_COVER = "/Game/VideoStore/core/shader/VideoGame/M_VideoGame_Master.M_VideoGame_Master"
T.assets, T.loads = {}, 0
local function asset(path)
    if not T.assets[path] then
        T.assets[path] = H.obj("Material", { __isActor = false })
        T.assets[path].GetFullName = function() return "Material " .. path end
    end
    return T.assets[path]
end
local function mid(parentPath)
    return H.obj("MaterialInstanceDynamic", { __isActor = false, Parent = parentPath and asset(parentPath) or nil })
end
local function tape(cls, product, mats)
    local t = H.obj(cls, mats or {})
    t["Product Structure"] = product
    t.made, t.applied = {}, 0
    t.Mesh = H.obj("StaticMeshComponent", { __isActor = false,
        CreateDynamicMaterialInstance = function(_, slot, par, name)
            if not (type(name) == "table" and name.__fname and name:ToString() == "None") then error("named MID") end
            local m = H.obj("MaterialInstanceDynamic", { __isActor = false, Parent = par })
            t.made[#t.made + 1] = { slot = slot, mat = m }
            return m
        end })
    t["Apply Material"] = function(self) self.applied = self.applied + 1 end
    T.list[#T.list + 1] = t
    return t
end
local function film(sku, rarity) return { [B] = { [RARF] = rarity, [BX] = { [SKUF] = sku } } } end
local function game(sku, genre, holo) return { [B] = { [GD] = { [SKUF] = sku, [GEN] = genre, [HOL] = holo } } } end
UE.findAll = function(short) if short == "Cartridge_Base_C" then return T.list end return T.real.findAll(short) end
UE.IsClient = function() return T.client end
UE.load = function(path) T.loads = T.loads + 1 return asset(path) end

T.holo  = tape("videotape_C", film(4121823, 3), { Material = mid(VHS) })     -- built before rarity 3 came
T.plain = tape("videotape_C", film(4121824, 1), { Material = mid(VHS) })
T.good  = tape("videotape_C", film(4121825, 3), { Material = mid(HOLO) })
T.empty = tape("videotape_C", film(0, 0), { Material = mid(VHS) })            -- Product Structure not here yet
T.game  = tape("videogame_cartridge_C", game(9100, 2, 3),
               { ["Material Cartridge"] = mid(BLACK), ["Material Cover"] = mid(GENERIC_COVER) })
TapeArt.reset()
TapeArt.tickGuest(1000)
check("a guest's holographic tape on the plain master gets a new, unnamed holographic material on slot 0",
      #T.holo.made == 1 and T.holo.made[1].slot == 0 and T.holo.Material == T.holo.made[1].mat
      and T.holo.Material.Parent == asset(HOLO), ("made %d"):format(#T.holo.made))
check("... and its own Apply Material draws the film on it", T.holo.applied == 1, tostring(T.holo.applied))
check("a plain tape already on the plain master is left alone", #T.plain.made == 0 and T.plain.applied == 0)
check("a holographic tape already on the holographic master is left alone", #T.good.made == 0 and T.good.applied == 0)
check("a tape whose Product Structure has not arrived is not touched yet", #T.empty.made == 0 and T.empty.applied == 0)
check("a game cartridge gets the host's plastic (palette 3, Saga -> MI_SAGA_Green) on slot 1 and the Saga cover on slot 2",
      T.game["Material Cartridge"].Parent == asset(SAGA_GREEN) and T.game["Material Cover"].Parent == asset(SAGA_COVER)
      and #T.game.made == 2 and T.game.applied == 1,
      ("made %d, applied %d"):format(#T.game.made, T.game.applied))
-- The data lands; a pass later the waiting tape is dressed, the fixed ones are not touched again.
T.empty["Product Structure"] = film(4121826, 3)
TapeArt.tickGuest(1001)
check("once its Product Structure lands, the waiting tape is dressed holographic",
      #T.empty.made == 1 and T.empty.Material.Parent == asset(HOLO) and T.empty.applied == 1)
check("a tape already re-dressed is only read on the next pass (no second material)",
      #T.holo.made == 1 and T.holo.applied == 1 and #T.game.made == 2)
-- Genre 0 has no cartridge plastic in Create Materials: black, as on the host.
T.g0 = tape("videogame_cartridge_C", game(9101, 0, 0), { ["Material Cartridge"] = mid(SAGA_GREEN), ["Material Cover"] = mid(GENERIC_COVER) })
TapeArt.tickGuest(1002)
check("a genre-0 game cartridge comes out black like the host's (Create Materials' null pick)",
      T.g0["Material Cartridge"].Parent == asset(BLACK) and #T.g0.made == 1)
-- A rebuild that does not take is given up after a few tries.
T.stuck = tape("videotape_C", film(4121827, 3), { Material = mid(VHS) })
T.stuck.Mesh.CreateDynamicMaterialInstance = function() return nil end
for i = 1, 6 do TapeArt.tickGuest(1002 + i) end
check("a tape that cannot be re-dressed is given up on, not retried forever", TapeArt.stats().failed >= 1)
-- The inspect / repair-desk copies have their own Apply Material: never touched.
T.detail = tape("videotape_FullDetail_C", film(4121829, 3), { Material = mid(VHS) })
for i = 1, 3 do TapeArt.tickGuest(1010 + i) end
check("an inspect or repair-desk copy of a tape (its own Apply Material) is never touched",
      #T.detail.made == 0 and T.detail.applied == 0)
-- The host never does any of it.
T.client = false
T.hostTape = tape("videotape_C", film(4121828, 3), { Material = mid(VHS) })
TapeArt.reset()
TapeArt.tickGuest(2000)
check("the host does nothing (its tapes are built with their save)", #T.hostTape.made == 0 and T.hostTape.applied == 0)
UE.findAll, UE.IsClient, UE.load = T.real.findAll, T.real.isClient, T.real.load
TapeArt.reset()
end

do
print("\n-- the quests' markers on a guest (questmarks.lua) --")
-- A phone reservation's quest (Quest_Base_C) puts its "Quest Location Alert"
-- beside the tape on the host only: quests are not replicated.
local QM = require("questmarks")
local Q = { real = { findAll = UE.findAll, isClient = UE.IsClient, isServer = UE.IsServer, standalone = UE.IsStandalone,
                     gs = UE.GetGameplayStatics, world = UE.GetWorld, staticFind = UE.staticFind,
                     broadcast = require("rpcchan").broadcast },
            quests = {}, sent = {}, client = false }
local Chan = require("rpcchan")
local function alert(visible, x, y, z)
    return H.obj("WidgetComponent", { __isActor = false, vis = visible, at = { X = x, Y = y, Z = z },
        IsVisible = function(self) return self.vis end,
        SetVisibility = function(self, v) self.vis = v end,
        K2_GetComponentLocation = function(self) return self.at end })
end
local function quest(cls, comp)
    local q = H.obj(cls, { ["Quest Location Alert"] = comp })
    q.K2_DestroyActor = function(self) self.__dead = true end
    Q.quests[#Q.quests + 1] = q
    return q
end
UE.findAll = function(short)
    if short == "Quest_Base_C" then
        local out = {}
        for _, q in ipairs(Q.quests) do if not q.__dead then out[#out + 1] = q end end
        return out
    end
    return Q.real.findAll(short)
end
UE.IsClient = function() return Q.client end
UE.IsServer = function() return not Q.client end
UE.IsStandalone = function() return false end
Chan.broadcast = function(t, f) Q.sent[#Q.sent + 1] = { t = t, f = f } return 1 end
Q.cls = H.obj("BlueprintGeneratedClass", { __isActor = false })
UE.staticFind = function(path)
    if path == "/Game/VideoStore/core/blueprint/quest/Quest_Base.Quest_Base_C" then return Q.cls end
    return Q.real.staticFind(path)
end
UE.GetWorld = function() return H.obj("World", { __isActor = false }) end
UE.GetGameplayStatics = function() return H.obj("GameplayStatics", { __isActor = false,
    BeginDeferredActorSpawnFromClass = function(_, _, cls, xf)
        if cls ~= Q.cls then return nil end
        local q = quest("Quest_Base_C", alert(false, 0, 0, 0))
        q.replicates = true
        q.SetReplicates = function(self, v) self.replicates = v end
        q["Place Quest Location Alert"] = function(self, loc)
            local c = self["Quest Location Alert"]
            c.at, c.vis = { X = loc.X, Y = loc.Y, Z = loc.Z }, true
        end
        return q
    end,
    FinishSpawningActor = function(_, a) a.finished = true return a end }) end

-- HOST: the reservation's marker beside the tape; another quest's hidden one is not sent.
QM.reset()
Q.res = quest("Quest-Repeatable_Phone_PickUp-Reservation_C", alert(true, 1320.4, -1610.2, 91.6))
Q.off = quest("Quest_AccessComputer_C", alert(false, 500, 500, 100))
QM.tickHost(100)
local last = Q.sent[#Q.sent]
check("the host sends the place of every visible quest marker (the reserved tape's), not the hidden ones",
      last ~= nil and last.t == "qmarks" and last.f.n == "1" and last.f.m1 == "1320;-1610;92",
      last and (last.f.n .. " " .. tostring(last.f.m1)) or "nothing sent")
local before = #Q.sent
QM.tickHost(100.6)
check("... and not again while nothing changed (until its few-second resend)", #Q.sent == before)
QM.tickHost(106)
check("... but again after a few seconds, for a guest that just joined", #Q.sent == before + 1)

-- GUEST: one marker of its own at that place; the guest's own local quest's marker hidden.
Q.client = true
local hostMsg = last.f
Q.quests = {}
Q.local_ = quest("Quest_AccessReturnBox_C", alert(true, 10, 10, 10))
QM._onMarks(hostMsg)
QM.tickGuest(200)
local spawned = {}
for _, q in ipairs(Q.quests) do if q.finished and not q.__dead then spawned[#spawned + 1] = q end end
check("a guest shows the host's marker: its own Quest_Base_C there, not replicated, through Place Quest Location Alert",
      #spawned == 1 and spawned[1].replicates == false and spawned[1]["Quest Location Alert"].vis == true
      and spawned[1]["Quest Location Alert"].at.X == 1320 and spawned[1]["Quest Location Alert"].at.Y == -1610,
      ("%d spawned"):format(#spawned))
check("the guest's own local quest's marker is hidden (it is not the store's)", Q.local_["Quest Location Alert"].vis == false)
QM.tickGuest(201)
local count = 0
for _, q in ipairs(Q.quests) do if q.finished and not q.__dead then count = count + 1 end end
check("the next pass keeps the one marker (no second one at the same place)", count == 1, tostring(count))
-- The host's tape is picked up (by anyone): its quest ends, the list empties.
QM._onMarks({ n = "0" })
QM.tickGuest(202)
check("when the host's marker goes, the guest's goes too", spawned[1].__dead == true)
-- A guest that never heard from the host does nothing.
QM.reset()
Q.quests = {}
QM.tickGuest(300)
check("no list from the host yet: nothing spawned", #Q.quests == 0)
-- A marker the guest's actor list never shows (a lookup that misses it) is
-- not spawned again every half second without end.
QM.reset()
Q.quests = {}
local realFind = UE.findAll
local made = 0
local realGs = UE.GetGameplayStatics
UE.GetGameplayStatics = function()
    local g = realGs()
    local begin = g.BeginDeferredActorSpawnFromClass
    g.BeginDeferredActorSpawnFromClass = function(...) made = made + 1 return begin(...) end
    return g
end
UE.findAll = function(short) if short == "Quest_Base_C" then return {} end return realFind(short) end
QM._onMarks(hostMsg)
for i = 1, 12 do QM.tickGuest(400 + i) end
check("a marker its lookup never finds is spawned a few times at most, not forever", made >= 1 and made <= 3, tostring(made))
UE.findAll, UE.GetGameplayStatics = realFind, realGs
for _, q in ipairs(Q.quests) do q.__dead = true end
QM.reset()
Q.quests = {}
-- The class is registered for ue.lua's lookups (the host has only its subclasses).
QM.init()
check("Quest_Base_C is known to ue.lua's actor lists after init", UE.classKnown("Quest_Base_C"))
-- Reset destroys what this mod spawned.
QM._onMarks(hostMsg)
QM.tickGuest(301)
local mark = Q.quests[#Q.quests]
QM.reset()
check("leaving the session removes the guest's markers", mark ~= nil and mark.__dead == true)
UE.findAll, UE.IsClient, UE.IsServer, UE.IsStandalone = Q.real.findAll, Q.real.isClient, Q.real.isServer, Q.real.standalone
UE.GetGameplayStatics, UE.GetWorld, UE.staticFind, Chan.broadcast = Q.real.gs, Q.real.world, Q.real.staticFind, Q.real.broadcast
QM.reset()
end

do
print("\n-- the picture on a furniture box, on a guest (boxicons.lua) --")
-- The host's box gets its item's thumbnail on slot 1 through a dynamic
-- material (MovingBox Init Material); a guest's copy never does.
local BI = require("boxicons")
local Chan = require("rpcchan")
local B = { real = { findAll = UE.findAll, isClient = UE.IsClient, isServer = UE.IsServer, standalone = UE.IsStandalone,
                     staticFind = UE.staticFind, broadcast = Chan.broadcast },
            boxes = {}, sent = {}, client = false }
local TEX = "/Game/VideoStore/UI/Thumbnail/T_Shelf_Wood.T_Shelf_Wood"
local tex = H.obj("Texture2D", { __isActor = false })
tex.GetFullName = function() return "Texture2D " .. TEX end
local function mid(withTex)
    return H.obj("MaterialInstanceDynamic", { __isActor = false, tex = withTex,
        K2_GetTextureParameterValue = function(self, n) return self.tex end,
        SetTextureParameterValue = function(self, n, t)
            self.param, self.tex = (type(n) == "table" and n.ToString and n:ToString()) or tostring(n), t end })
end
local function box(x, y, z, m)
    local mesh = H.obj("StaticMeshComponent", { __isActor = false, slots = {},
        SetMaterial = function(self, i, mat) self.slots[i] = mat end })
    local b = H.obj("MovingBox_C", { at = { X = x, Y = y, Z = z }, ["MovingBox Mesh"] = mesh, ["MovingBox Icone Material"] = m,
        K2_GetActorLocation = function(self) return self.at end })
    b["Init Material"] = function(self) self.inits = (self.inits or 0) + 1; self["MovingBox Icone Material"] = mid(nil) end
    B.boxes[#B.boxes + 1] = b
    return b
end
UE.findAll = function(short)
    if short == "MovingBox_C" then return B.boxes end
    return B.real.findAll(short)
end
UE.IsClient = function() return B.client end
UE.IsServer = function() return not B.client end
UE.IsStandalone = function() return false end
UE.staticFind = function(path) if path == TEX then return tex end return B.real.staticFind(path) end
Chan.broadcast = function(t, f) B.sent[#B.sent + 1] = { t = t, f = f } return 1 end

-- HOST: a box holding a shelf (texture on its material) is sent; an empty one is not.
BI.reset()
box(512.3, -230.6, 20.2, mid(tex))
box(900, 900, 20, nil)
for i = 0, 3 do BI.tickHost(100 + i * 0.02) end
local last = B.sent[#B.sent]
check("the host sends a box's place and its picture's path, not an empty box",
      last ~= nil and last.t == "bxi" and last.f.n == "1" and last.f.e1 == "512;-231;20;" .. TEX,
      last and (tostring(last.f.n) .. " " .. tostring(last.f.e1)) or "nothing sent")
local before = #B.sent
for i = 0, 3 do BI.tickHost(101.5 + i * 0.02) end
check("... and not again while nothing changed", #B.sent == before)
for i = 0, 3 do BI.tickHost(112 + i * 0.02) end
check("... but again after a while, for a guest that just joined", #B.sent == before + 1)

-- GUEST: its copy of the box (a few cm off) gets the picture, the game's way.
B.client, B.boxes = true, {}
local gb = box(515, -228, 21, nil)
local far = box(2000, 2000, 20, nil)
BI._onIcons(last.f)
BI.tickGuest(200)
local m = gb["MovingBox Icone Material"]
check("a guest's box gets the host's picture: Init Material, 'Icone' set, slot 1 given the material",
      gb.inits == 1 and m ~= nil and m.tex == tex and m.param == "Icone" and gb["MovingBox Mesh"].slots[1] == m,
      ("inits %s, param %s"):format(tostring(gb.inits), tostring(m and m.param)))
check("a box nowhere near the host's place is left alone", far.inits == nil and far["MovingBox Mesh"].slots[1] == nil)
BI.tickGuest(202)
check("once per box and picture (not again every second)", gb.inits == 1)
-- The real wire: the message through the channel's own encoding.
local P2P = require("steamp2p")
local wt, wf = P2P.decode(P2P.encode("bxi", last.f))
check("a box message survives the channel's encoding (paths with / and .)",
      wt == "bxi" and wf.e1 == last.f.e1 and wf.n == last.f.n, tostring(wf and wf.e1))
-- A list in parts is applied only when whole.
BI.reset()
gb["MovingBox Icone Material"], gb.inits = nil, nil
BI._onIcons({ s = "7", k = "1", of = "2", n = "1", e1 = last.f.e1 })
BI.tickGuest(300)
check("half a list is not applied", gb.inits == nil)
BI._onIcons({ s = "7", k = "2", of = "2", n = "0" })
BI.tickGuest(302)
check("... the whole one is", gb.inits == 1)
UE.findAll, UE.IsClient, UE.IsServer, UE.IsStandalone = B.real.findAll, B.real.isClient, B.real.isServer, B.real.standalone
UE.staticFind, Chan.broadcast = B.real.staticFind, B.real.broadcast
BI.reset()
end

do
print("\n-- a shelf's model list on a guest (guestinput.lua) --")
-- Shelve_C Init Mesh Flow stops at Cast<Core_Gamemode_C> on a guest; the
-- model list is opened by entering the flow past it (@6268).
local GI = require("guestinput")
local function cls(path)
    local c = H.obj("BlueprintGeneratedClass", { __isActor = false })
    c.GetFullName = function() return "BlueprintGeneratedClass " .. path end
    return c
end
local shelveCls = cls("/Game/VideoStore/asset/prop/shelve/Shelve.Shelve_C")
local signCls = cls("/Game/VideoStore/asset/prop/sign/TextSign.TextSign_C")
local function shelf(canChange)
    local s = H.obj("Shelve_C", { entered = {} })
    s["Can I change Mesh?"] = function(self, out) out["Enter Mesh Change Mode"] = canChange end
    s.ExecuteUbergraph_Shelve = function(self, at) self.entered[#self.entered + 1] = at end
    return s
end
local s1 = shelf(true)
check("a guest's design tool on a shelf opens its model list: the flow entered at @6268",
      GI._openModelList(s1, shelveCls) == true and #s1.entered == 1 and s1.entered[1] == 6268,
      tostring(s1.entered[1]))
local s2 = shelf(false)
check("... not on a shelf whose model cannot be changed", GI._openModelList(s2, shelveCls) == false and #s2.entered == 0)
local s3 = shelf(true)
check("... and never on another kind of thing (a sign's flow has its own offsets)",
      GI._openModelList(s3, signCls) == false and #s3.entered == 0)
end

do
print("\n-- the design tool after a model pick, on a guest (guestinput.lua) --")
-- The HUD empties its lists and re-traces outside the stand-in: nothing
-- reopens and the guest is left in design mode with no picker.
local GI = require("guestinput")
local Hud = require("hud")
local realFind, realClient = Hud.find, UE.IsClient
local hud = H.obj("UI_Player_Interface_C", { __isActor = false, ["In Skin UI"] = true, quits = 0 })
hud["Quit Skin UI"] = function(self) self.quits = self.quits + 1; self["In Skin UI"] = false end
Hud.find = function() return hud end
UE.IsClient = function() return true end
local t = 1000
for i = 1, 40 do t = t + 0.11; GI._pickerWatch(t, hud) end
check("a guest left in design mode with no list gets out of it (the HUD's own Quit Skin UI)",
      hud.quits == 1 and hud["In Skin UI"] == false, tostring(hud.quits))
hud["In Skin UI"], hud.quits = true, 0
hud["Mesh UI"] = H.obj("UI_SkinMode_C", { __isActor = false })
for i = 1, 40 do t = t + 0.11; GI._pickerWatch(t, hud) end
check("... never while a list is up", hud.quits == 0)
hud["Mesh UI"], hud["In Skin UI"] = nil, false
for i = 1, 40 do t = t + 0.11; GI._pickerWatch(t, hud) end
check("... nor outside the design tool", hud.quits == 0)
-- A shelf title's editor stays up through the pick (storeedits.lua).
local SE = require("storeedits")
local realEditing = SE.editing
SE.editing = function() return true end
hud["In Skin UI"], hud.quits = true, 0
for i = 1, 40 do t = t + 0.11; GI._pickerWatch(t, hud) end
check("... and gets out with a shelf title's editor still up", hud.quits == 1, tostring(hud.quits))
SE.editing = realEditing
Hud.find, UE.IsClient = realFind, realClient
end

do
print("\n-- the doors on a guest: the dealer's back door (mirror.lua) --")
-- BlackMarket_C opens the back door a crack and knocks (Toggle Door(true, 25),
-- Knock) on the host only; a door's swing and sounds are its own timer's.
local M = require("mirror")
local Chan = require("rpcchan")
local D = { real = { isServer = UE.IsServer, isClient = UE.IsClient, ready = Chan.isReady, broadcast = Chan.broadcast,
                     findAll = UE.findAll }, sent = {}, calls = {} }
local DOOR = "/Game/VideoStore/asset/prop/Door/Door.Door_C"
for i, fn in ipairs({ "Toggle Door", "Knock", "Set Interactable" }) do
    H.staticObjects[DOOR .. ":" .. fn] = H.obj("Function", { __isActor = false, GetAddress = function() return 0xD000 + i end })
end
UE.IsServer = function() return true end
Chan.isReady = function() return true end
Chan.broadcast = function(t, f) D.sent[#D.sent + 1] = { t = t, f = f } return 1 end
M.reset()
M.tickHost(50000)
check("the host hooks the door's Toggle Door, Knock and Set Interactable",
      H.hooks[DOOR .. ":Toggle Door"] ~= nil and H.hooks[DOOR .. ":Knock"] ~= nil and H.hooks[DOOR .. ":Set Interactable"] ~= nil)
local hostDoor = H.obj("Door_Backstore_C", { K2_GetActorLocation = function() return { X = 2582, Y = -2659.5, Z = -30 } end })
local function param(v) return { get = function() return v end } end
-- (A plain value: argOf unwraps only the real build's param userdata.)
H.hooks[DOOR .. ":Set Interactable"](hostDoor, true)
H.hooks[DOOR .. ":Toggle Door"](hostDoor, true, 25)
H.hooks[DOOR .. ":Knock"](hostDoor)
M.tickHost(50000.1)
local lines = {}
for _, m in ipairs(D.sent) do
    if m.t == "anim" then for j = 1, tonumber(m.f.n) do lines[#lines + 1] = m.f["e" .. j] end end
end
check("the dealer's visit on the host goes to the guests: usable, open a crack (25), the knock",
      #lines == 3 and lines[1]:find("^37\tDoor_Backstore_C\t2582.0,%-2659.5,%-30.0\t1$") ~= nil
      and lines[2]:find("^35\tDoor_Backstore_C\t.*\t1,25$") ~= nil and lines[3]:find("^36\tDoor_Backstore_C\t") ~= nil,
      table.concat(lines, " | "))
-- GUEST: its own copy of the back door does it, with its own sounds.
UE.IsServer = function() return false end
local guestDoor = H.obj("Door_Backstore_C", { K2_GetActorLocation = function() return { X = 2582, Y = -2659.5, Z = -30 } end,
    ["Toggle Door"] = function(_, open, angle) D.calls[#D.calls + 1] = "toggle " .. tostring(open) .. "," .. tostring(angle) end,
    Knock = function() D.calls[#D.calls + 1] = "knock" end,
    ["Set Interactable"] = function(_, on) D.calls[#D.calls + 1] = "interactable " .. tostring(on) end })
local frontDoor = H.obj("Door_Backstore_C", { K2_GetActorLocation = function() return { X = 1734, Y = -784, Z = 50 } end,
    ["Toggle Door"] = function() D.calls[#D.calls + 1] = "WRONG DOOR" end })
UE.findAll = function(short)
    if short == "Door_Backstore_C" then return { frontDoor, guestDoor } end
    return D.real.findAll(short)
end
for _, l in ipairs(lines) do M._play(l) end
check("the guest's back door is made usable, swings open 25 degrees and knocks, as the host's",
      D.calls[1] == "interactable true" and D.calls[2] == "toggle true,25" and D.calls[3] == "knock" and #D.calls == 3,
      table.concat(D.calls, " | "))
-- The dealer leaves: Force Close Door.
M._play("35\tDoor_Backstore_C\t2582.0,-2659.5,-30.0\t0,0")
check("and shuts when the host's does", D.calls[4] == "toggle false,0", tostring(D.calls[4]))
-- The coiling back-alley door's own Toggle Door destroys its meshes: never played.
local coiling = H.obj("Door_BackAlley_Coiling_C", { K2_GetActorLocation = function() return { X = 10, Y = 10, Z = 0 } end,
    ["Toggle Door"] = function() D.calls[#D.calls + 1] = "COILING" end })
local realFind2 = UE.findAll
UE.findAll = function(short)
    if short == "Door_BackAlley_Coiling_C" then return { coiling } end
    return realFind2(short)
end
M._play("35\tDoor_BackAlley_Coiling_C\t10.0,10.0,0.0\t1,0")
check("the coiling back-alley door is never swung by a mirrored line (its Toggle Door destroys it)",
      #D.calls == 4, table.concat(D.calls, " | "))
UE.findAll = realFind2
-- The front door's "close the store" prompt (Toggle 3D Widget), mirrored too.
local frontGuest = H.obj("Door_FrontDoor_C", { K2_GetActorLocation = function() return { X = 1734, Y = -784, Z = 50 } end,
    ["Toggle 3D Widget"] = function(_, on) D.calls[#D.calls + 1] = "prompt " .. tostring(on) end })
UE.findAll = function(short)
    if short == "Door_FrontDoor_C" then return { frontGuest } end
    return realFind2(short)
end
M._play("38\tDoor_FrontDoor_C\t1734.0,-784.0,50.0\t1")
check("the front door's close-the-store prompt shows on the guest when the host's does",
      D.calls[5] == "prompt true", tostring(D.calls[5]))
-- The dealer's crack, then the host clicks it wide open: Interaction forgets
-- the crack (Open false) before Toggle Door(true, 0).
local ajar = H.obj("Door_Backstore_C", { K2_GetActorLocation = function() return { X = 2582, Y = -2659.5, Z = -30 } end,
    Open = true, ["Half Open"] = true,
    ["Toggle Door"] = function(self, open, angle)
        if self.Open == open then D.calls[#D.calls + 1] = "already" return end
        D.calls[#D.calls + 1] = "wide " .. tostring(open) .. "," .. ("%g"):format(angle) self.Open = open
    end })
UE.findAll = function(short)
    if short == "Door_Backstore_C" then return { ajar } end
    return realFind2(short)
end
M._play("35\tDoor_Backstore_C\t2582.0,-2659.5,-30.0\t1,0")
check("the guest's ajar back door opens wide when the host's is clicked open (not left ajar)",
      D.calls[6] == "wide true,0" and ajar["Half Open"] == false, tostring(D.calls[6]))
UE.findAll = realFind2
UE.IsServer, UE.IsClient, Chan.isReady, Chan.broadcast, UE.findAll =
    D.real.isServer, D.real.isClient, D.real.ready, D.real.broadcast, D.real.findAll
M.reset()
end

do
print("\n-- every door on a guest as the host's: open or shut, usable (doors.lua) --")
-- REPORTED (1.9.6, the player on a guest): "friend says he can't close the
-- door to start the next day". A guest's front door is never bound to the
-- weather (its BeginPlay timer needs a GameMode): never usable, no prompt.
-- And the host's front door stands open all day; a late guest's was shut, so
-- its replayed click went through the host's doorway.
local Doors = require("doors")
local Chan = require("rpcchan")
local R = { isServer = UE.IsServer, isClient = UE.IsClient, ready = Chan.isReady, broadcast = Chan.broadcast,
            findAll = UE.findAll, standalone = UE.IsStandalone }
local sent, calls = {}, {}
local function door(cls, at, st)
    return H.obj(cls, { K2_GetActorLocation = function() return at end,
        Open = st.open, ["Half Open"] = st.half, Interactable = st.usable,
        Widget3D = H.obj("WidgetComponent", { __isActor = false, IsVisible = function() return st.prompt end }),
        GetFullName = function() return cls .. " /Game/Maps/Store." .. cls .. "_1" end,
        ["Toggle Door"] = function(self, open, angle)
            if self.Open == open then return end              -- @3061
            calls[#calls + 1] = "toggle " .. tostring(open) .. "," .. ("%g"):format(angle)
            self.Open, self["Half Open"] = open, open and angle ~= 0
        end,
        ["Set Interactable"] = function(self, on) calls[#calls + 1] = "usable " .. tostring(on) self.Interactable = on end,
        ["Toggle 3D Widget"] = function(_, on) calls[#calls + 1] = "prompt " .. tostring(on) st.prompt = on end })
end
local hostDoors = {
    door("Door_FrontDoor_C", { X = 1734, Y = -784, Z = 50 }, { open = true, half = false, usable = true, prompt = true }),
    door("Door_BackAlley_Coiling_C", { X = 10, Y = 10, Z = 0 }, { open = false, half = false, usable = false, prompt = false }),
    door("Door_Adult_C", { X = 900, Y = 900, Z = 0 }, { open = true, half = false, usable = true, prompt = false }),
}
UE.IsServer, UE.IsStandalone = function() return true end, function() return false end
Chan.isReady = function() return true end
Chan.broadcast = function(t, f) sent[#sent + 1] = { t = t, f = f } return 1 end
UE.findAll = function(short) if short == "Door_C" then return hostDoors end return R.findAll(short) end
Doors.reset()
Doors.tickHost(100)
local msg = sent[#sent]
check("the host sends the day's doors: the front door open, usable, its prompt shown (not the coiling door, nor the adult door that opens itself)",
      msg ~= nil and msg.t == "doors" and msg.f.n == "1" and msg.f.d1 == "1734;-784;50;1011",
      msg and (tostring(msg.f.n) .. " " .. tostring(msg.f.d1)) or "nothing sent")
Doors.tickHost(100.5)
Doors.tickHost(101.2)
check("and not again while nothing changed (a few seconds on, it does: a guest who just joined)", #sent == 1,
      ("%d message(s)"):format(#sent))
Doors.tickHost(106.5)
check("every few seconds anyway", #sent == 2, ("%d message(s)"):format(#sent))
-- GUEST: its front door was shut, unusable, no prompt.
UE.IsServer, UE.IsClient = function() return false end, function() return true end
local guestFront = door("Door_FrontDoor_C", { X = 1734, Y = -784, Z = 50 }, { open = false, half = false, usable = false, prompt = false })
UE.findAll = function(short) if short == "Door_C" then return { guestFront } end return R.findAll(short) end
Doors._onDoors(msg.f)
check("a guest's front door is opened as the host's (its own swing), made usable, its prompt shown",
      calls[1] == "toggle true,0" and calls[2] == "usable true" and calls[3] == "prompt true" and #calls == 3,
      table.concat(calls, " | "))
Doors._onDoors(msg.f)
check("a door already as the host's is left alone", #calls == 3, table.concat(calls, " | "))
local backGuest = door("Door_Backstore_C", { X = 2582, Y = -2660, Z = -30 }, { open = false, half = false, usable = false, prompt = false })
UE.findAll = function(short) if short == "Door_C" then return { guestFront, backGuest } end return R.findAll(short) end
local before = #calls
Doors._onDoors({ n = "1", d1 = "2582;-2660;-30;1110" })
check("a half-open door (the dealer's back door) opens the same crack, 25 degrees, and is usable",
      calls[before + 1] == "toggle true,25" and calls[before + 2] == "usable true", table.concat(calls, " | ", before + 1))
-- The dealer's door, ajar here, clicked wide open on the host.
before = #calls
Doors._onDoors({ n = "1", d1 = "2582;-2660;-30;1010" })
check("a door ajar here opened wide on the host opens wide here too (the crack forgotten first, as Interaction does)",
      calls[before + 1] == "toggle true,0" and backGuest["Half Open"] == false and backGuest.Open == true,
      table.concat(calls, " | ", before + 1))
before = #calls
Doors._onDoors({ n = "1", d1 = "5000;5000;0;1011" })
check("a door the guest has no copy of nearby is left (no other door is moved)", #calls == before,
      table.concat(calls, " | ", before + 1))
UE.IsServer, UE.IsClient, Chan.isReady, Chan.broadcast, UE.findAll, UE.IsStandalone =
    R.isServer, R.isClient, R.ready, R.broadcast, R.findAll, R.standalone
Doors.reset()
end

-- --------------------------------------------------------------- verdict --

print("")
do
print("\n-- the dev bridge: no hooks on the engine's own functions --")
-- MEASURED (3 Dec 2026): a bridge snippet's hook on AudioComponent:Play froze both games.
local Bridge = require("devbridge")
local okNative, errNative = pcall(Bridge._guardedHook, "/Script/Engine.AudioComponent:Play", function() end)
check("a snippet's hook on an engine (native) function is refused",
      not okNative and tostring(errNative):find("engine's own functions", 1, true) ~= nil
      and H.hooks["/Script/Engine.AudioComponent:Play"] == nil, tostring(errNative))
local bpPath = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:ReceiveTick"
local had = H.hooks[bpPath]
local okBp = pcall(Bridge._guardedHook, bpPath, function() end)
check("a hook on a Blueprint function still goes through", okBp and H.hooks[bpPath] ~= nil, tostring(okBp))
H.hooks[bpPath] = had
end

do
print("\n-- guest HUD: the tool keys (E/V/B) follow the guest's own mapping --")
-- SEEN (1.9.6, 3 Dec 2026): a guest whose HUD was built while their own game
-- sat at the till (Checkout mapping) showed "None" on E, V and B all session:
-- the game's Refresh Mapping UI reaches the HUD only through GetGameMode.
local HudK = require("hud")
local keepPc, keepFind, keepClient = UE.GetPlayerController, HudK.find, UE.IsClient
local walk = { ["Walking Mapping Context is Enable"] = false, ["Machine Mapping Context is Enable"] = true,
               ["Design Mode Mapping Context is Enable"] = false }
local kpc = H.obj("Core_Player_Controller_C", walk)
local mapped = false          -- does the guest's subsystem have Player_Input-Mapping_Walk?
local label = nil
local function updateKeys() label = mapped and "V" or "None" end   -- Update Input Key @3736
local khud = H.obj("UI_Player_Interface_C", { __isActor = false, ["Refresh UI"] = function() updateKeys() end })
UE.GetPlayerController = function() return kpc end
HudK.find = function() return khud end
updateKeys()                  -- built at the till: Construct reads the Checkout mapping
HudK._keysTick(100)
HudK._keysTick(100.6)
check("a guest HUD built at the till shows None, as the game would there", label == "None", label)
walk["Walking Mapping Context is Enable"], walk["Machine Mapping Context is Enable"] = true, false
mapped = true                 -- the guest's own game left the till: Walk is back
HudK._keysTick(101)
check("...not re-read before the new mapping applies (a tick later)", label == "None", label)
HudK._keysTick(101.6)
check("...and the tool keys read V again once the guest has left the till", label == "V", label)
local n = HudK._keys().refreshed
HudK._keysTick(105)
check("...with no refresh while the mapping stays the same", HudK._keys().refreshed == n, HudK._keys().refreshed)
UE.GetPlayerController, HudK.find, UE.IsClient = keepPc, keepFind, keepClient
end

do
print("\n-- share log: a guest's log lines to the host, opt-in, scrubbed, rate-limited --")
local S = require("sharelog")
local Log = require("log")
local Chr = require("character")
local Chan5 = require("rpcchan")
local keep = { client = UE.IsClient, server = UE.IsServer, send = Chr.sendName, ready = Chan5.isReady,
               pcs = UE.GetAllPlayerControllers, name = UE.PlayerNameOf, dir = S._dir }
local sent = {}
UE.IsClient, UE.IsServer = function() return true end, function() return false end
Chan5.isReady = function() return true end
Chr.sendName = function(prefix, s) sent[#sent + 1] = { p = prefix, s = s } return true end
S.reset()
S.set(false)
check("a scrubbed line has no Windows path, user name or SteamID",
      not S.scrub([[load failed: C:\Users\Bob\AppData\Local\x.sav for 76561198000000001]]):find("Bob", 1, true)
      and not S.scrub([[C:\Users\Bob\x]]):find("C:", 1, true)
      and S.scrub("id 76561198000000001 left"):find("<steamid>", 1, true) ~= nil,
      S.scrub([[load failed: C:\Users\Bob\AppData\Local\x.sav for 76561198000000001]]))
do  -- with real backslashes (Check-Mod turns this file's own into slashes)
    local b = string.char(92)
    local s = S.scrub("open " .. "C:" .. b .. "Users" .. b .. "Bob" .. b .. "x.sav, then " .. b .. b .. "pc" .. b .. "share")
    check("...also with backslashes, and a UNC path", not s:find("Bob", 1, true) and not s:find(b, 1, true), s)
end
Log.warn("nobody asked for this one")
check("off by default: nothing is queued or sent", #S._queue() == 0 and #sent == 0, #S._queue())
S.set(true, "test")
Log.warn([[save failed at D:\Games\Steam\x.sav]])
Log.info("an info line")
S._batch(500)                     -- the session header first
S._batch(501)
check("on: a header, then the WARN line (not the INFO one) go to the host on the name route",
      #sent == 2 and sent[1].p == "RTLG:" and sent[1].s:match("^H%d+:") ~= nil and sent[2].s:match("^L%d+:") ~= nil,
      #sent)
local body = S._unhex(sent[2].s:match("^L%d+:(%x*)$") or "")
check("...the line is scrubbed before it leaves", body:find("save failed at <path>", 1, true) ~= nil
      and not body:find("an info line", 1, true) and not body:find("D:", 1, true), body)
-- The host writes it beside its own log, under the guest's name.
local dir = (os.getenv("TEMP") or "."):gsub("\\", "/") .. "/"
S._dir = dir
UE.IsClient, UE.IsServer = function() return false end, function() return true end
local gpc = H.obj("PlayerController", { __isActor = false })
gpc.GetFullName = function() return "PlayerController /Game/x.Guest_PC" end
UE.GetAllPlayerControllers = function() return { gpc } end
UE.PlayerNameOf = function() return "Friend" end
local path = dir .. "RewindTogether.guest-Friend.log"
os.remove(path)
S._onName("PlayerController /Game/x.Guest_PC", sent[1].s)
S._onName("PlayerController /Game/x.Guest_PC", sent[2].s)
local fh = io.open(path, "r")
local text = fh and fh:read("*a") or ""
if fh then fh:close() end
os.remove(path)
check("the host writes RewindTogether.guest-<name>.log with a session header and the guest's lines",
      text:find("Friend's log", 1, true) ~= nil and text:find("mod ", 1, true) ~= nil
      and text:find("save failed at <path>", 1, true) ~= nil, text)
-- A flood: at most LINES_PER_S lines a batch, the rest wait, the overflow is counted.
UE.IsClient, UE.IsServer = function() return true end, function() return false end
sent = {}
for i = 1, 450 do Log.warn("flood line %d", i) end
S._batch(600)
local first = S._unhex(sent[1] and sent[1].s:match("^L%d+:(%x*)$") or "")
local _, n1 = first:gsub("\n", "")
check("a flood is rate-limited: one name of at most 20 lines, the overflow counted in it",
      #sent == 1 and n1 + 1 <= 20 and first:find("not sent: over the share limit", 1, true) ~= nil
      and #sent[1].s + 5 <= 1000, ("%d name(s), %d line(s)"):format(#sent, n1 + 1))
-- Timed over many batches: os.clock ticks in whole milliseconds here.
local t0 = os.clock()
local bs = string.char(92)    -- Check-Mod turns every backslash in this file into a slash
for i = 1, 40 do Log.warn("timed line %d with C:%sUsers%sx%spath", i, bs, bs, bs) S._batch(601 + i) end
local ms = (os.clock() - t0) * 1000 / 40
check("...and a batch (with its scrubbing) costs well under a millisecond", ms < 0.5, ("%.3f ms"):format(ms))
-- The host's request: one line on the guest's screen, the key accepts.
S.set(false)
S._onAsk({ h = "0" })
check("the host asks: the guest shares only after pressing the key", S.isOn() == false and S.accept() == true
      and S.isOn() == true, tostring(S.isOn()))
check("...and the key does nothing when nobody asked", S.accept() == false)
S.set(false)
S.reset()
UE.IsClient, UE.IsServer, Chr.sendName, Chan5.isReady = keep.client, keep.server, keep.send, keep.ready
UE.GetAllPlayerControllers, UE.PlayerNameOf, S._dir = keep.pcs, keep.name, keep.dir
end

do
print("\n-- a guest: the host's pawn's look-at cannot drive this player's crosshair --")
-- User report (1.9.6): the guest's crosshair changed or hid while the host
-- was at the calendar. The host's pawn ticks on the guest (Look At Test), and
-- what it looks at calls the HUD library, which the stand-in answers for the
-- guest's HUD. Its tick is stopped on the guest, as guests' are on the host.
local GI9 = require("guestinput")
local keep = { client = UE.IsClient, server = UE.IsServer, pawn = UE.GetPawn, findAll = UE.findAll }
local function pawnStub(name)
    local p = H.obj("Player_Character_C", { __tick = true,
        SetActorTickEnabled = function(self, on) self.__tick = on self.__calls = (self.__calls or 0) + 1 end })
    p.GetFullName = function() return "Player_Character_C /Game/Map." .. name end
    return p
end
local minePawn, hostPawn = pawnStub("Mine"), pawnStub("Host")
UE.IsClient, UE.IsServer = function() return true end, function() return false end
UE.GetPawn = function() return minePawn end
UE.findAll = function(cls) if cls == "Player_Character_C" then return { minePawn, hostPawn } end return keep.findAll(cls) end
GI9.reset()
GI9._stopRemoteTicks()
check("the host's pawn stops ticking on the guest; the guest's own keeps ticking",
      hostPawn.__tick == false and minePawn.__tick == true and minePawn.__calls == nil,
      ("host %s, mine %s"):format(tostring(hostPawn.__tick), tostring(minePawn.__tick)))
GI9._stopRemoteTicks()
check("...once per pawn, not every second", hostPawn.__calls == 1, hostPawn.__calls)
check("...and the bodies' turning is then driven from the guest's own tick", GI9.remoteTicksStopped() == true)
UE.IsClient, UE.IsServer, UE.GetPawn, UE.findAll = keep.client, keep.server, keep.pawn, keep.findAll
GI9.reset()
end

do
print("\n-- fast clicks: every press reaches the host, in order, direct and over a bad line --")
-- User report (1.9.6): "if he clicks money too fast it wont register".
-- Ten clicks 80 ms apart on one stack (one aim), as at the till's drawer.
local Chan6 = require("rpcchan")
Chan6.installUpstreamReceiver()
local wireHook = H.hooks["/Script/Engine.PlayerController:ServerSetSpectatorLocation"]   -- this instance's
local clockWas = os.clock
local pcWas, pcsWas = UE.GetPlayerController, UE.GetAllPlayerControllers
UE.GetPlayerController = function() return hostPC end   -- its ServerSetSpectatorLocation is the wire (above)
UE.GetAllPlayerControllers = function() return { hostPC, rpcGuestPC } end   -- pump finds the guest by name
local function run(n, gap, aimed, lossP, base, jitter, seed)
    local t = 1000.0
    os.clock = function() return t end
    Chan6._forgetActions()
    local got = {}
    Chan6.onAction(function(_, code, loc) if code == 1 then got[#got + 1] = loc.X end end)
    local rnd = seed
    local function rand() rnd = (rnd * 1103515245 + 12345) % 2147483648 return rnd / 2147483648 end
    local wire, sendsSeen, lost = {}, 0, 0
    upSends = {}
    local pressAt = {}
    for i = 1, n do pressAt[i] = t + (i - 1) * gap end
    local nextPress, endT = 1, t + n * gap + 2.0
    while t < endT do
        if nextPress <= n and t >= pressAt[nextPress] then
            Chan6.sendAction(1, { X = aimed and nextPress or 7, Y = 0, Z = 0 }, { Pitch = -40, Yaw = 90, Roll = 0 })
            nextPress = nextPress + 1
        end
        Chan6.pump()                                   -- the guest's copies that are due (and the host's queue)
        while sendsSeen < #upSends do
            sendsSeen = sendsSeen + 1
            if rand() < lossP then lost = lost + 1 else
                wire[#wire + 1] = { at = t + base + rand() * jitter, s = upSends[sendsSeen] }
            end
        end
        local keep = {}
        table.sort(wire, function(a, b2) return a.at < b2.at end)
        for _, w in ipairs(wire) do
            if w.at <= t then wireHook(rpcGuestPC, w.s.loc, w.s.rot) else keep[#keep + 1] = w end
        end
        wire = keep
        Chan6.pump()
        t = t + 0.008                                   -- a 125 fps frame
    end
    os.clock = clockWas
    return got, lost
end
local function inOrder(got, n)
    if #got ~= n then return false end
    for i = 1, n do if got[i] ~= i then return false end end
    return true
end
local got = run(10, 0.08, true, 0, 0.0, 0.0, 1)
check("direct: 10 clicks 80 ms apart all reach the host, in order", inOrder(got, 10), table.concat(got, ","))
got = run(10, 0.08, false, 0, 0.0, 0.0, 1)
check("direct: 10 clicks on ONE stack (the same aim) are 10 presses, not copies", #got == 10, #got)
local worst = nil
for seed = 1, 40 do
    local g, lost = run(10, 0.08, true, 0.03, 0.08 + (seed % 3) * 0.06, 0.03 + (seed % 2) * 0.03, seed)
    if not inOrder(g, 10) then worst = worst or ("seed %d (lost %d copies): %s"):format(seed, lost, table.concat(g, ",")) end
end
check("netsim (80-200 ms, 30-60 ms jitter, 3% loss, 40 runs): all 10 clicks, in order", worst == nil, worst)
got = run(40, 0.08, false, 0, 0.0, 0.0, 1)
check("direct: 40 fast clicks on one stack (more than the 32 press numbers in 3 s) are all presses", #got == 40, #got)
local short = nil
for seed = 1, 10 do
    local g = run(40, 0.08, false, 0.03, 0.08 + (seed % 3) * 0.06, 0.03 + (seed % 2) * 0.03, seed)
    if #g ~= 40 then short = short or ("seed %d: %d of 40"):format(seed, #g) end
end
check("netsim: 40 fast clicks on one stack, all 40 (10 runs)", short == nil, short)
Chan6._forgetActions()
upSends = {}
UE.GetPlayerController, UE.GetAllPlayerControllers = pcWas, pcsWas
end

do
    -- CLICKS AT ANY FRAME RATE (guestinput "ONE CLICK WAS SIX PRESSES"): a
    -- firing is a new press only after a frame with none; a held button stays
    -- one press; the let-go hook decides nothing.
    local GI = require("guestinput")
    local KSL_PATH = "/Script/Engine.Default__KismetSystemLibrary"
    local savedKsl = H.staticObjects[KSL_PATH]
    local ksl = H.obj("KismetSystemLibrary", { __isActor = false })
    local frameNo = 0
    local clockWas = os.clock
    local t = 0
    os.clock = function() return t end
    local function useFrames(on)
        ksl.GetFrameCount = on and function() return frameNo end or nil
        H.staticObjects[KSL_PATH] = ksl
        UE._resetLookups()
    end
    -- clicks: list of {held frames, frames let go}; returns presses counted.
    -- `aliased`: the let-go hook fires on every held frame too (MEASURED live:
    -- these hooks do not keep the action's events apart).
    local function run(fps, clicks, withEnd, frames, aliased)
        useFrames(frames)
        GI._forgetPresses()
        GI._endHooked(1, withEnd)
        local dt, n, f = 1 / fps, 0, 1000
        local function step() f = f + 1; frameNo = f; t = 100 + (f - 1000) * dt; UE.beginFrame() end
        for _, c in ipairs(clicks) do
            for _ = 1, c[1] do
                step()
                for k = 1, 3 do t = t + (k - 1) * 0.0005; if GI._newPress(1) then n = n + 1 end end
                if aliased then GI._release(1) end
            end
            for i = 1, c[2] do step(); if i == 1 and withEnd then GI._release(1) end end
        end
        return n
    end
    local function rep(k, held, gap) local r = {} for i = 1, k do r[i] = { held, gap } end return r end
    for _, fps in ipairs({ 20, 30, 60 }) do
        -- Quickest clicks the frame count tells apart: one frame down, the
        -- let-go frame, down again the next frame.
        check(("%d fps: 10 quick clicks with a let-go frame between each are 10 presses"):format(fps),
              run(fps, rep(10, 1, 1), true, true) == 10, tostring(run(fps, rep(10, 1, 1), true, true)))
        check(("%d fps: a button held 1 s (firing every frame) is one press"):format(fps),
              run(fps, { { fps, 1 } }, true, true) == 1, tostring(run(fps, { { fps, 1 } }, true, true)))
        check(("%d fps: and one press without a frame count"):format(fps),
              run(fps, { { fps, 1 } }, true, false) == 1, tostring(run(fps, { { fps, 1 } }, true, false)))
        check(("%d fps: clicks held 3 frames each, let go 1, all counted"):format(fps),
              run(fps, rep(7, 3, 1), true, true) == 7, tostring(run(fps, rep(7, 3, 1), true, true)))
        -- THE LIVE BUG: a let-go hook firing on every held frame made every
        -- frame a press (one 90 ms click at ~60 fps: six on the host).
        local held = math.max(1, math.floor(fps * 0.09 + 0.5))
        check(("%d fps: one click held %d frames, the let-go hook firing on every frame too, is ONE press"):format(fps, held),
              run(fps, { { held, 3 } }, true, true, true) == 1, tostring(run(fps, { { held, 3 } }, true, true, true)))
        check(("%d fps: and one press that way without a frame count"):format(fps),
              run(fps, { { held, 3 } }, true, false, true) == 1, tostring(run(fps, { { held, 3 } }, true, false, true)))
    end
    check("a 15 fps hold is one press, frames or not",
          run(15, { { 15, 1 } }, true, false) == 1 and run(15, { { 15, 1 } }, true, true) == 1)
    check("and 15 fps quick clicks (down, up, down) are all counted with frames",
          run(15, rep(10, 1, 1), true, true) == 10)
    -- A missed let-go: a frame with no firing still makes a new press.
    useFrames(true)
    GI._forgetPresses(); GI._endHooked(1, true)
    frameNo, t = 2000, 200; UE.beginFrame()
    local a = GI._newPress(1)
    frameNo, t = 2002, 200.1; UE.beginFrame()
    local b = GI._newPress(1)
    check("a frame without a firing between two firings: a new press", a and b, tostring(a) .. "/" .. tostring(b))
    -- A long frame while held (no let-go, consecutive frames) stays one press.
    frameNo, t = 2003, 200.9; UE.beginFrame()
    check("a 0.8 s frame while the button is held is not a second press", not GI._newPress(1))
    -- A let-go hook firing never makes the next frame's firing a press by itself.
    GI._forgetPresses()
    frameNo, t = 3000, 300; UE.beginFrame()
    GI._newPress(1); GI._release(1)
    frameNo, t = 3001, 300.033; UE.beginFrame()
    check("a let-go hook firing between two held frames is not a new press", not GI._newPress(1))
    GI._endHooked(1, false)
    GI._forgetPresses()
    os.clock = clockWas
    H.staticObjects[KSL_PATH] = savedKsl
    UE._resetLookups()
    UE.beginFrame()
end

do
    -- EYES AT THE BODY'S HEIGHT (bodies.lua): a player's own camera follows
    -- the height they chose, on foot only, clamped.
    local B = require("bodies")
    local look = { m = "/Game/x/SK.SK", s1 = "p|/Game/t/T.T|1,1,1", cs = "1.100" }
    check("a 110 % character's eyes are 15 cm higher, an 85 % one's 22.5 cm lower",
          math.abs(B._eyeLift("1.100") - 15) < 0.01 and math.abs(B._eyeLift("0.850") + 22.5) < 0.01)
    check("a height from elsewhere is clamped (no camera into the door frames)",
          B._eyeLift("1.400") == 25 and B._eyeLift("0.600") == -40 and B._eyeLift("9") == 0 and B._eyeLift(nil) == 0)
    local set = {}
    local cam = H.obj("CameraComponent", { __isActor = false, RelativeLocation = { X = 0, Y = 0, Z = 60 },
        K2_SetRelativeLocation = function(self, v) self.RelativeLocation = v set[#set + 1] = v.Z end })
    local move = H.obj("CharacterMovementComponent", { __isActor = false, MovementMode = 1 })
    local pawn = H.obj("Player_Character_C", { Camera = cam, CharacterMovement = move,
        PlayerState = H.obj("PlayerState", { PlayerId = 4242 }) })
    B._ownEyes(pawn)
    check("without a look the camera stays at the class's 60", #set == 0, tostring(#set))
    B.chooseLook(4242, look, "test")
    B._ownEyes(pawn)
    check("a tall player's own camera rises with their body, on foot", math.abs(cam.RelativeLocation.Z - 75) < 0.01,
          tostring(cam.RelativeLocation.Z))
    B._ownEyes(pawn)
    check("and is written once, not every tick", #set == 1, tostring(#set))
    move.MovementMode = 0                       -- at a machine: the game glides the pawn
    B._ownEyes(pawn)
    check("at a machine the camera is back at 60, so the machine's view lands where the game puts it",
          math.abs(cam.RelativeLocation.Z - 60) < 0.01, tostring(cam.RelativeLocation.Z))
    move.MovementMode = 3                       -- falling counts as on foot
    look.cs = "0.850"
    B._ownEyes(pawn)
    check("a new, shorter look lowers it from the floor up", math.abs(cam.RelativeLocation.Z - 37.5) < 0.01,
          tostring(cam.RelativeLocation.Z))
    -- Eased every frame from the pawns' own tick: no pop at a machine, the
    -- same curve at any frame rate.
    local clockWas = os.clock
    local function glide(cs, fps, secs)
        look.cs = cs
        move.MovementMode = 1
        B._ownEyes(pawn)                         -- on foot, straight there
        local t0 = 500.0
        os.clock = function() return t0 end
        B._eyeFrame(pawn, t0 - 0.01)             -- a frame hook is running
        move.MovementMode = 0                    -- the machine's glide starts
        B._ownEyes(pawn, t0)
        local at, z, biggest, last = {}, cam.RelativeLocation.Z, 0, cam.RelativeLocation.Z
        local n = math.floor(secs * fps + 0.5)
        for k = 1, n do
            local t = t0 + k / fps
            B._eyeFrame(pawn, t)
            z = cam.RelativeLocation.Z
            biggest = math.max(biggest, math.abs(z - last))
            last = z
            at[k / fps] = z
        end
        os.clock = clockWas
        return at, biggest, z
    end
    local at60, big60, end60 = glide("1.100", 60, 0.6)
    local at20, big20 = glide("1.100", 20, 0.6)
    local worst = 0
    for t, z in pairs(at20) do
        local k = math.floor(t * 60 + 0.5)
        local z60 = at60[k / 60]
        if z60 then worst = math.max(worst, math.abs(z - z60)) end
    end
    check("entering a machine, 60 fps and 20 fps ease the camera down on the same curve",
          worst < 0.25 and math.abs(at60[6 / 60] - (60 + 15 * math.exp(-0.1 / 0.12))) < 0.3, ("worst %.3f cm"):format(worst))
    check("and it lands exactly on the machine's 60", end60 == 60, tostring(end60))
    local _, bigShort = glide("0.850", 60, 0.6)
    check("no step bigger than 3 cm at 60 fps (the creator's tallest and shortest)",
          big60 < 3 and bigShort < 3, ("%.2f / %.2f cm"):format(big60, bigShort))
    check("at 20 fps the steps are bigger but it is the same glide", big20 > big60, ("%.2f"):format(big20))
    -- No frame hook (none seen for a while): the 10 Hz tick eases it itself.
    look.cs = "1.100"
    move.MovementMode = 1
    B._ownEyes(pawn)
    os.clock = function() return 900.0 end
    move.MovementMode = 0
    B._ownEyes(pawn, 900.0)
    os.clock = function() return 900.1 end
    B._ownEyes(pawn, 900.1)
    local z1 = cam.RelativeLocation.Z
    os.clock = clockWas
    check("without a frame hook the 10 Hz tick eases it on the same curve",
          math.abs(z1 - (60 + 15 * math.exp(-0.1 / 0.12))) < 0.3, tostring(z1))
    move.MovementMode = 1
    B._ownEyes(pawn)                             -- 75 again
    local getPawnWas = UE.GetPawn
    UE.GetPawn = function() return pawn end
    B.reset()                                    -- the session ends
    UE.GetPawn = getPawnWas
    check("when the session ends the camera is back at 60 for single player", math.abs(cam.RelativeLocation.Z - 60) < 0.01,
          tostring(cam.RelativeLocation.Z))
end

do
    -- HOST MOUSE JITTER (reported): a guest's window must leave the host's
    -- controller alone when it changed nothing - no cursor, input-mode, view
    -- target or pause write - and the guard's own cost is measured.
    local HG = require("hostguard")
    HG.reset()
    local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
    local GS = "/Script/Engine.Default__GameplayStatics"
    local UW = "/Script/UMG.UserWidget"
    local keep = { [WBL] = H.staticObjects[WBL], [GS] = H.staticObjects[GS], [UW] = H.staticObjects[UW] }
    local saved = { server = UE.IsServer, pc = UE.GetPlayerController, pawn = UE.GetPawn, world = UE.GetWorld }
    local touched = {}
    local pawn = H.obj("Player_Character_C", { ["Current Tool in hand"] = 0, GetAddress = function() return 0x9100 end })
    local pcFields = { bShowMouseCursor = false, ["In UI only"] = false }
    local hostPC = H.obj("Core_Player_Controller_C", { Pawn = pawn, GetAddress = function() return 0x9000 end,
        GetViewTarget = function() return pawn end,
        SetViewTargetWithBlend = function() touched[#touched + 1] = "view" end })
    for k, v in pairs(pcFields) do hostPC[k] = v end
    H.staticObjects[UW] = H.obj("Class", { __isActor = false })
    H.staticObjects[WBL] = H.obj("WidgetBlueprintLibrary", { __isActor = false,
        GetAllWidgetsOfClass = function() end })
    H.staticObjects[GS] = H.obj("GameplayStatics", { __isActor = false,
        IsGamePaused = function() return false end,
        SetGamePaused = function() touched[#touched + 1] = "pause" return true end })
    UE.IsServer = function() return true end
    UE.GetPlayerController = function() return hostPC end
    UE.GetPawn = function() return pawn end
    UE.GetWorld = function() return H.obj("World", { __isActor = false }) end
    UE._resetLookups()
    UE.beginFrame()
    local before = {}
    for k, v in pairs(HG._stats()) do before[k] = v end
    local ran = false
    for _ = 1, 30 do HG.wrap(hostPC, function() ran = true end) end   -- a second of a machine drag
    local st = HG._stats()
    check("30 guest windows that change nothing touch nothing of the host's controller",
          ran and #touched == 0 and st.cursor == before.cursor and st.uiOnly == before.uiOnly
          and st.view == before.view and st.pause == before.pause
          and hostPC.bShowMouseCursor == false and hostPC["In UI only"] == false,
          table.concat(touched, ","))
    check("and the guard's own cost is counted for rt.diag",
          st.windows == before.windows + 30 and st.costMaxMs >= 0 and HG.report():find("the guard's own cost", 1, true) ~= nil,
          HG.report())
    -- A window that did change the cursor gets only that put back.
    HG.wrap(hostPC, function() hostPC.bShowMouseCursor = true end)
    check("a window that showed the cursor has only the cursor put back",
          hostPC.bShowMouseCursor == false and #touched == 0 and HG._stats().cursor == before.cursor + 1,
          table.concat(touched, ","))
    UE.IsServer, UE.GetPlayerController, UE.GetPawn, UE.GetWorld = saved.server, saved.pc, saved.pawn, saved.world
    for k, v in pairs(keep) do H.staticObjects[k] = v end
    UE._resetLookups()
    UE.beginFrame()
    HG.reset()
end

do
    -- The own camera's height (bodies.lua) on a steady frame: no write.
    local B = require("bodies")
    local writes = 0
    local cam = H.obj("CameraComponent", { __isActor = false, RelativeLocation = { X = 0, Y = 0, Z = 60 },
        K2_SetRelativeLocation = function(self, v) self.RelativeLocation = v writes = writes + 1 end })
    local pawn = H.obj("Player_Character_C", { Camera = cam,
        CharacterMovement = H.obj("CharacterMovementComponent", { __isActor = false, MovementMode = 1 }),
        PlayerState = H.obj("PlayerState", { PlayerId = 4343 }) })
    B.chooseLook(4343, { m = "/Game/x/SK.SK", s1 = "p|/Game/t/T.T|1,1,1", cs = "1.100" }, "test")
    B._ownEyes(pawn)                                   -- at 75
    writes = 0
    local clockWas = os.clock
    for k = 1, 120 do
        os.clock = function() return 700 + k / 60 end
        B._ownEyes(pawn, 700 + k / 60)
        B._eyeFrame(pawn, 700 + k / 60)
    end
    os.clock = clockWas
    check("the host's own camera at its height is not written on steady frames (2 s at 60 fps: 0 writes)",
          writes == 0, tostring(writes))
    B.reset()
end

do
    -- THE TICK IN SLICES (sched.lua): a bench on the host's measured profile
    -- (rt.prof, 1.9.6, one guest: 45.4 ms of the mod a second, passes to
    -- 27 ms). Each phase costs its measured average on a simulated clock, with
    -- its measured spikes (>= 4 ms / >= 8 ms counts, per 730 runs) at fixed
    -- runs. Before: everything in one frame every 100 ms. After: the slices,
    -- at 60 and 144 fps.
    local Sched = require("sched")
    local PROFILE = {   -- name, us average, { spike ms, every n runs }
        { "tick (menus, joining, session)", 180 }, { "Chan.pump", 60 }, { "Spawn.tick", 90 },
        { "Bodies.tick", 1607, { 9.7, 365 } }, { "RemoteFx.tick", 30 }, { "StoreEdits.tick", 30 },
        { "Character.tick", 103 }, { "LocalGM.tick", 10 }, { "World.guestTick", 10 }, { "SkinSync.tickGuest", 10 },
        { "NpcSync.tickGuest", 10 }, { "GuestInput.tickGuest", 10 }, { "Computer.tickGuest", 10 },
        { "UIM.tickGuest", 10 }, { "StaffBook.tickGuest", 10 }, { "Calendar.tickGuest", 10 },
        { "Repairs.tickGuest", 10 }, { "TalkSync.tickGuest", 10 }, { "Hud.tick", 10 }, { "CarrySync.tickGuest", 10 },
        { "TillMoney.tickGuest", 10 }, { "PropSmooth.tickGuest", 10 }, { "HostGuard.tickGuest", 10 },
        { "Tutorials.tickGuest", 10 }, { "ShareLog.tick", 10 },
        { "World.tickHost", 477, { 13.6, 182 } }, { "SkinSync.tickHost", 87, { 17.9, 243 } },
        { "NpcSync.tickHost", 229, { 8.3, 730 } }, { "Thrown.tick", 20 }, { "GuestInput.tickHost", 277 },
        { "Replication.restoreTrust", 10 }, { "DayEnd.tickHost", 10 }, { "TalkSync.tickHost", 20 },
        { "Sync.tickHost", 152 }, { "Mirror.tickHost", 153 }, { "Conc.tickHost", 40 }, { "UIM.tickHost", 70 },
        { "StaffBook.tickHost", 73 }, { "Calendar.tickHost", 76 }, { "Repairs.tickHost", 100 },
        { "HostGuard.tickHost", 30 }, { "Tutorials.tickHost", 98 }, { "Achievements.tick", 20 },
        { "SaveCarry.tick", 20 },
        { "Replication.sweep", 357, { 10.8, 146 }, 0.5 }, { "Players.refreshRoster", 200, nil, 2.0 },
        { "Players.updateNametags", 50, nil, 0.25 }, { "Overlay.tick", 10 },
    }
    local function bench(fps, whole, secs)
        local t = 0.0
        local S = Sched.new({ budget = 0.001, clock = function() return t end,
                              whole = whole and 0.1 or nil })
        local inFrame, biggest = 0, 0
        for _, ph in ipairs(PROFILE) do
            local runs = 0
            S:add(ph[1], ph[4] or 0.1, function()
                runs = runs + 1
                local cost = ph[2] / 1e6
                if ph[3] and runs % ph[3][2] == 0 then cost = ph[3][1] / 1000 end
                t = t + cost
                inFrame = inFrame + 1
                if cost > biggest then biggest = cost end
            end)
        end
        local frameDt = whole and 0.1 or 1 / fps
        -- piled: what a frame cost on top of its biggest phase - the part the
        -- scheduler decides (a phase's own spike it cannot see coming).
        local res = { max = 0, maxPiled = 0, over2 = 0, over2piled = 0, over8 = 0, total = 0, frames = 0 }
        local wall = 0.0
        while wall < secs do
            t = wall
            inFrame, biggest = 0, 0
            local t0 = t
            S:frame(wall)
            local spent = t - t0
            res.total = res.total + spent
            res.frames = res.frames + 1
            if spent > res.max then res.max = spent end
            local piled = spent - biggest
            if piled > res.maxPiled then res.maxPiled = piled end
            if spent > 0.002 then
                res.over2 = res.over2 + 1
                if biggest <= 0.001 then res.over2piled = res.over2piled + 1 end
            end
            if spent >= 0.008 then res.over8 = res.over8 + 1 end
            wall = wall + frameDt
        end
        res.perSec = res.total / secs * 1000
        res.runs = S.stats.ran
        return res
    end
    local before = bench(60, true, 60)
    local a60 = bench(60, false, 60)
    local a144 = bench(144, false, 60)
    local a30 = bench(30, false, 60)
    local function line(tag, r)
        return ("%s: %.1f ms of the mod a second; the longest frame %.2f ms, the longest with 2+ phases %.2f ms; frames over 2 ms %d (%d with 2+ phases), of 8 ms or more %d; %d phase runs")
            :format(tag, r.perSec, r.max * 1000, r.maxPiled * 1000, r.over2, r.over2piled, r.over8, r.runs)
            :gsub("the longest with 2%+ phases", "the most on top of its biggest phase")
            :gsub("with 2%+ phases%)", "made of small phases)")
    end
    print("  bench " .. line("before (whole tick, 10 Hz)", before))
    print("  bench " .. line("after, 60 fps ", a60))
    print("  bench " .. line("after, 144 fps", a144))
    print("  bench " .. line("after, 30 fps ", a30))
    check("sliced, the scheduler puts at most ~1 ms on top of a frame's biggest phase (60 and 144 fps; the whole tick: 4 ms and more)",
          a60.maxPiled <= 0.0012 and a144.maxPiled <= 0.0012 and before.maxPiled > 0.003,
          ("%.2f / %.2f ms, before %.2f"):format(a60.maxPiled * 1000, a144.maxPiled * 1000, before.maxPiled * 1000))
    check("the same work: the same phase runs and the same mod time a second as the whole tick (within 3 %)",
          math.abs(a60.runs - before.runs) <= before.runs * 0.03 and math.abs(a60.perSec - before.perSec) <= before.perSec * 0.03,
          ("runs %d / %d, %.1f / %.1f ms/s"):format(a60.runs, before.runs, a60.perSec, before.perSec))
    check("no frame of small phases goes over 2 ms; the few over 2 ms are one phase's own spike",
          a60.over2piled == 0 and a144.over2piled == 0 and a60.over2 < before.over2 / 20,
          ("%d vs %d"):format(a60.over2, before.over2))
    check("at 30 fps the budget grows and every phase still keeps its rate (97 %+ of the runs)",
          a30.runs >= before.runs * 0.97, ("%d / %d"):format(a30.runs, before.runs))
    -- Order within a period: the pump before what reads it.
    local t = 0.0
    local S = Sched.new({ budget = 0.001, clock = function() return t end })
    local order = {}
    for _, n in ipairs({ "pump", "a", "b", "c" }) do
        S:add(n, 0.1, function() order[#order + 1] = n t = t + 0.0006 end)
    end
    for f = 0, 11 do S:frame(f / 60) end
    check("phases keep their order through a period, a few a frame",
          table.concat(order, ","):sub(1, 15) == "pump,a,b,c,pump", table.concat(order, ","))
    -- Fill phases (budget.lua's long jobs): their own rate, plus what a frame
    -- leaves, and Sched.frameLeftUs tells them how much that is.
    do
        local ft = 0.0
        local F = Sched.new({ budget = 0.001, clock = function() return ft end })
        local fills, regular, sawLeft = 0, 0, nil
        F:add("light", 0.1, function() regular = regular + 1 ft = ft + 0.0001 end)
        F:add("long job", 0.1, function()
            fills = fills + 1
            local left = Sched.frameLeftUs()
            sawLeft = sawLeft or left
            ft = ft + math.min(0.0004, (left or 0) / 1e6)
        end, nil, true)
        for f = 0, 59 do ft = f / 60 F:frame(f / 60) end
        check("a fill phase runs far more often than its rate, in the frames' spare budget, and is told what is left",
              fills > 30 and regular >= 9 and regular <= 11 and sawLeft ~= nil and sawLeft <= 1000 and Sched.frameLeftUs() == nil,
              ("%d long-job runs, %d light, left %s us"):format(fills, regular, tostring(sawLeft)))
    end
    -- Config.TickSlices = false: everything at every call, as before.
    local W = Sched.new({ whole = 0.1, clock = function() return 0 end })
    local n = 0
    for _ = 1, 5 do W:add("x", 0.1, function() n = n + 1 end) end
    W:frame(1.0) W:frame(1.0)
    check("the whole tick runs every phase at every call (TickSlices = false)", n == 10, tostring(n))
end

do
    -- The repeat notice says it at the repeated line's own level.
    local L = require("log")
    local lines = L.capture(function()
        for _ = 1, 6 do L.info("conversation: a guest is talking - shown on their screen, not here") end
        L.info("something else")
        for _ = 1, 6 do L.warn("a real warning") end
        L.info("and then")
    end)
    local infoNote, warnNote = nil, nil
    for _, l in ipairs(lines) do
        if l:find("repeated 3 more times", 1, true) then
            if not infoNote then infoNote = l else warnNote = l end
        end
    end
    check("an INFO line said again gets its repeat notice at INFO, a WARN line's at WARN",
          infoNote ~= nil and infoNote:find("[INFO]", 1, true) ~= nil
          and warnNote ~= nil and warnNote:find("[WARN]", 1, true) ~= nil,
          tostring(infoNote) .. " / " .. tostring(warnNote))
end

do
    -- The REAL phase table (main.lua buildPhases), sliced, as it ships: a
    -- host in a session, 4 s of frames at 60 fps.
    local S = require("sched").main
    check("main.lua's tick is a scheduler of phases", S ~= nil and #S.list > 40, S and tostring(#S.list))
    if S then
        local savedWhole, savedOn, savedMode, savedClock = S.whole, S.onPhase, UE.GetNetMode, S.clock
        S.whole = nil
        -- Each phase costs 0.2 ms on the scheduler's clock (in the harness
        -- they cost next to nothing, which would fit them all in one frame).
        local fakeT = 0.0
        S.clock = function() return fakeT end
        UE.GetNetMode = function() return 2 end            -- a listen server
        local ran, firstAt, k = {}, {}, 0
        S.onPhase = function(n)
            k = k + 1
            ran[n] = (ran[n] or 0) + 1
            firstAt[n] = firstAt[n] or k
            fakeT = fakeT + 0.0002
            if savedOn then savedOn(n) end
        end
        local base, err, most = os.clock() + 10, nil, 0
        for f = 1, 240 do
            local before = k
            local okF, e = pcall(function()
                UE.beginFrame()
                S:frame(base + f / 60)
                UE.endFrame()
            end)
            if not okF then err = e break end
            if k - before > most then most = k - before end
        end
        local distinct = 0
        for _ in pairs(ran) do distinct = distinct + 1 end
        check("sliced, the real phases run without an error, all of them (host)",
              err == nil and distinct >= #S.list - 1 and (ran["World.tickHost"] or 0) >= 20,
              ("%s; %d of %d phases, World.tickHost x%s"):format(tostring(err), distinct, #S.list, tostring(ran["World.tickHost"])))
        check("the pump comes before the phases that read what it delivered",
              firstAt["Chan.pump"] ~= nil and firstAt["Bodies.tick"] ~= nil and firstAt["Chan.pump"] < firstAt["Bodies.tick"])
        check("and they are spread: a frame runs a slice, not the whole table",
              most < #S.list, ("at most %d phases in a frame of %d"):format(most, #S.list))
        -- The session ends: nothing of the session runs in the frames after,
        -- even before the tick phase notices.
        UE.GetNetMode = function() return 0 end
        local afterEnd = 0
        S.onPhase = function(n) if n ~= "tick (menus, joining, session)" then afterEnd = afterEnd + 1 end end
        for f = 241, 252 do pcall(function() S:frame(base + f / 60) end) end
        check("a session that ended runs none of its phases in the frames after", afterEnd == 0, tostring(afterEnd))
        S.whole, S.onPhase, UE.GetNetMode, S.clock = savedWhole, savedOn, savedMode, savedClock
    end
end

do
print("\n-- nametags: only on a ready pawn, by the engine's own Add Component, never into a dead object (players.lua) --")
-- MEASURED (a friend's guest log, 1.9.6): after "rt.safety reset" the tag
-- failed three times at once - "the UObject instance is nullptr ... in method
-- 'RegisterComponent'" - and nametags were switched off again.
local Players = require("players")
local Safety = require("safety")
local K = { findAll = UE.findAll, sa = UE.IsStandalone, pawn = UE.GetPawn, pc = UE.GetPlayerController }
local OP = "creating a floating nametag (Config.ShowNametags)"
local pawns = {}
UE.findAll = function(short) if short == "Player_Character_C" then return pawns end return K.findAll(short) end
UE.IsStandalone = function() return false end
UE.GetPawn = function() return nil end
UE.GetPlayerController = function() return nil end
local made, intoDead = 0, 0
local constructedBefore = #(H.constructCalls or {})
local function liveTag()
    local t = H.obj("TextRenderComponent", { __isActor = false })
    t.IsRegistered = function() return true end
    for _, m in ipairs({ "SetText", "SetHorizontalAlignment", "SetVerticalAlignment", "SetWorldSize",
                         "SetTextRenderColor", "K2_SetRelativeLocation", "SetVisibility", "K2_SetWorldRotation" }) do
        t[m] = function() t.calls = (t.calls or 0) + 1 end
    end
    return t
end
-- What the friend's game handed back: passes UE.valid, a null UObject behind.
local function deadTag()
    local t = H.obj("TextRenderComponent", { __isActor = false })
    t.IsRegistered = function() error("Tried calling a member function but the UObject instance is nullptr") end
    setmetatable(t, { __index = function(_, k) return function() intoDead = intoDead + 1 error("nullptr in " .. k) end end })
    return t
end
local function pawn(o)
    local root = (not o.noRoot) and H.obj("CapsuleComponent", { __isActor = false, IsRegistered = function() return true end }) or nil
    local p = H.obj("Player_Character_C", { RootComponent = root, HasActorBegunPlay = function() return true end })
    p.AddComponentByClass = function(self, cls, manual, at, deferred)
        made = made + 1
        local c = o.make()
        local okR, reg = pcall(function() return c:IsRegistered() end)
        self.attached = (okR and reg) and c or nil
        self.lastAt, self.lastManual = at, manual
        return c
    end
    p.GetComponentByClass = function(self) return self.attached end
    return p
end
H.staticObjects["/Script/Engine.TextRenderComponent"] = H.obj("Class", { __isActor = false })
Players._forgetClass()
Safety.reset()
Players.init({ ShowNametags = true, SafeMode = false, NametagMaxDistance = 2000 })
Players.clearNametags()

-- 1) A pawn without a root: nothing is constructed, ever.
pawns = { pawn({ noRoot = true, make = liveTag }) }
for i = 0, 40 do Players.updateNametags(500 + i) end
check("a pawn without a RootComponent gets no component made on it", made == 0, ("%d made"):format(made))

-- 2) The game hands back a dead object: no call into it, no crash, a later
-- try (backoff), and nametags NOT switched off.
local dead = pawn({ make = deadTag })
pawns = { dead }
Players.updateNametags(1000)
Players.updateNametags(1001)
check("a pawn just seen waits before it gets a tag", made == 0, ("%d made"):format(made))
Players.updateNametags(1002.1)
local try = Players._tagTry()[dead:GetFullName()]
check("a dead object back is never called into, and the next try waits (backoff)",
      made == 1 and intoDead == 0 and try ~= nil and try.tries == 1 and try.nextAt > 1003,
      ("%d made, %d calls into it, next at %s"):format(made, intoDead, try and tostring(try.nextAt) or "-"))
for i = 1, 6 do Players.updateNametags(1002.1 + i * 0.25) end
check("and not every tick: still one try a second and a half on", made == 1, ("%d made"):format(made))
for i = 1, 800 do Players.updateNametags(1010 + i * 0.25) end
check("it gives up on that pawn after a few spaced tries, never into the dead object",
      made == 6 and intoDead == 0, ("%d made, %d calls into it"):format(made, intoDead))
check("and nametags are not switched off (nothing back is not an error)", not Safety.isBlocked(OP))

-- 3) Success: made by the engine at the tag's height, attached to the root, its text set.
made = 0
local good = pawn({ make = liveTag })
pawns = { good }
Players.updateNametags(2000)
Players.updateNametags(2002.5)
local tag = good.attached
check("a ready pawn gets its tag: by AddComponentByClass, attached to the root at the tag's height, text set",
      made == 1 and tag ~= nil and (tag.calls or 0) >= 1 and good.lastManual == false
      and good.lastAt ~= nil and good.lastAt.Translation.Z > 50,
      ("%d made, %s"):format(made, tostring(tag)))
for i = 1, 8 do Players.updateNametags(2003 + i) end
check("and only once (the live tag is found again)", made == 1, ("%d made"):format(made))
check("and the hand-made StaticConstructObject + RegisterComponent path is never taken",
      #(H.constructCalls or {}) == constructedBefore)

UE.findAll, UE.IsStandalone, UE.GetPawn, UE.GetPlayerController = K.findAll, K.sa, K.pawn, K.pc
Players.clearNametags()
H.staticObjects["/Script/Engine.TextRenderComponent"] = nil
Players._forgetClass()
end

do
print("\n-- the slushie machine on a guest (1.9.6: \"slushie machine is broken for guest as well\") --")
local Conc, GI, M = require("concessions"), require("guestinput"), require("mirror")
local S = { keep = { server = UE.IsServer, client = UE.IsClient, fa = UE.findAll, act = Chan.sendAction, mach = GI.machine,
                     asGuest = GI.asGuest, gs = UE.GetGameplayStatics, w = UE.GetWorld, sf = UE.staticFind,
                     pawn = UE.GetPawn, ready = Chan.isReady, bc = Chan.broadcast },
            sends = {}, list = {}, calls = {} }
Conc.reset()
M.reset()
local function host() UE.IsServer, UE.IsClient = function() return true end, function() return false end end
local function guest() UE.IsServer, UE.IsClient = function() return false end, function() return true end end
-- A slushie cup, its own way: Fill Slush adds and caps at 1.02, Set Flavour paints it (bp/SlushCup.txt).
local function cup(role, fill, flavour, at, parent)
    return H.obj("SlushCup_C", { Role = role, ["Fill Percentage Alpha"] = fill, Flavour = flavour,
        K2_GetActorLocation = function() return at or { X = 0, Y = 0, Z = 0 } end,
        GetAttachParentActor = function() return parent end,
        ["Fill Slush"] = function(self, a) self["Fill Percentage Alpha"] = math.min(self["Fill Percentage Alpha"] + a, 1.02) end,
        ["Set Flavour"] = function(self, f) self.Flavour = f end,
        ["Set can be pick up"] = function() end, SetActorEnableCollision = function() end,
        Pickup = function(self, who) self.pickedBy = who end,
        K2_DestroyActor = function(self) self.__dead = true end })
end
UE.findAll = function(short) return S.list[short] or {} end
Chan.sendAction = function(code, loc, rot) S.sends[#S.sends + 1] = { code = code, rot = rot } return 1 end
GI.machine = function() return nil end
GI.asGuest = function(_, f) f() return true end
local CUP = "/Game/VideoStore/asset/prop/Slush/SlushCup.SlushCup_C"
UE.staticFind = function(path) if path == CUP then return H.obj("Class", { __isActor = false }) end return S.keep.sf(path) end
UE.GetWorld = function() return H.theWorld end
UE.GetGameplayStatics = function()
    return H.obj("GameplayStatics", { __isActor = false,
        BeginDeferredActorSpawnFromClass = function() S.made = cup(3, 0.0, 0) return S.made end,
        FinishSpawningActor = function() end })
end

-- 1. A full slushie keeps its straw: the guest's game leaves it at 1.02 (the knob held to the end).
guest()
local gPawn = H.obj("Player_Character_C", { K2_GetActorLocation = function() return { X = 10, Y = 20, Z = 90 } end,
    ["Set Object Hold"] = function(self, v) self["Object Hold"] = v end })
UE.GetPawn = function() return gPawn end
gPawn["Object Hold"] = cup(3, 1.02, 4)
Conc.tickGuest(100)
local s1 = S.sends[1]
check("a guest's full slushie goes to the host at 1.02, the straw's fill, not cut to 1 (yaw 2x60 + 1.02x50)",
      s1 ~= nil and s1.code == 18 and math.abs(s1.rot.Yaw - 171) < 0.01 and s1.rot.Pitch == 4,
      s1 and ("yaw %s pitch %s"):format(tostring(s1.rot.Yaw), tostring(s1.rot.Pitch)) or "nothing sent")
host()
local hPawn = H.obj("Player_Character_C", { K2_GetActorLocation = function() return { X = 10, Y = 20, Z = 90 } end })
local pc = H.obj("PlayerController", {})
Conc.onGuest(pc, hPawn, "concGive", { X = 10, Y = 20, Z = 90 }, s1 and s1.rot or { Pitch = 0, Yaw = 0, Roll = 0 })
check("the host's real slushie is made at 1.02 and flavour 4 - over 1, so its own Fill Slush shows the straw",
      S.made ~= nil and math.abs(S.made["Fill Percentage Alpha"] - 1.02) < 0.001 and S.made.Flavour == 4,
      S.made and ("fill %s flavour %s"):format(tostring(S.made["Fill Percentage Alpha"]), tostring(S.made.Flavour)) or "none")

-- 2. A cup taken back into the guest's machine (it reuses the cup in hand): the host's is topped up, not doubled.
guest()
S.sends = {}
local hostCup = cup(1, 0.6, 0)                 -- the host's, replicated, half full, no flavour yet
gPawn["Object Hold"] = hostCup
gPawn.PlayerState = H.obj("PlayerState", { __isActor = false, PlayerId = 7 })
Conc.tickGuest(101)                            -- seen in hand
GI.machine = function() return { at = { X = 300, Y = 0, Z = 90 }, obj = H.obj("SlushMachine_C", {}), name = "SlushMachine_C", localPlay = true } end
gPawn["Object Hold"] = nil                     -- into the machine
Conc.tickGuest(102)
check("nothing is sent while the guest is still at the machine", #S.sends == 0, #S.sends)
-- The host still says what it held before: half full, no flavour.
Conc._onConc({ n = "0", k = "0", h = "1", h1 = "7;2;0.600;0", a = "0" })
hostCup["Fill Percentage Alpha"], hostCup.Flavour = 1.02, 2
gPawn["Object Hold"] = hostCup                 -- back in hand, full, cherry - the machine not yet left
gPawn["AttachObject Socket"] = H.obj("SceneComponent", { __isActor = false, GetNumChildrenComponents = function() return 1 end,
    GetChildComponent = function() return H.obj("StaticMeshComponent", { __isActor = false, GetOwner = function() return hostCup end }) end })
Conc.tickGuest(102.6)
check("back in hand before the guest is up, the host's older word does not empty the cup again",
      math.abs(hostCup["Fill Percentage Alpha"] - 1.02) < 0.001 and hostCup.Flavour == 2 and #S.sends == 0,
      ("fill %s flavour %s sent %d"):format(tostring(hostCup["Fill Percentage Alpha"]), tostring(hostCup.Flavour), #S.sends))
GI.machine = function() return nil end
Conc.tickGuest(103)
local s2 = S.sends[1]
check("back in the guest's hands, the host's cup is topped up (pitch 180 + flavour 2), not put away",
      s2 ~= nil and s2.code == 18 and s2.rot.Pitch == 182 and math.abs(s2.rot.Yaw - 171) < 0.01 and hostCup.__dead ~= true,
      s2 and ("pitch %s yaw %s"):format(tostring(s2.rot.Pitch), tostring(s2.rot.Yaw)) or "nothing sent")
host()
local before = Conc._stats().given
local heldOnHost = cup(3, 0.6, 0)
hPawn["Object Hold"] = heldOnHost
Conc.onGuest(H.obj("PlayerController", {}), hPawn, "concGive", { X = 10, Y = 20, Z = 90 }, s2 and s2.rot or { Pitch = 0, Yaw = 0, Roll = 0 })
check("the host fills and flavours the cup in the guest's hands, and makes no second one",
      math.abs(heldOnHost["Fill Percentage Alpha"] - 1.02) < 0.001 and heldOnHost.Flavour == 2 and Conc._stats().given == before,
      ("fill %s flavour %s made %d"):format(tostring(heldOnHost["Fill Percentage Alpha"]), tostring(heldOnHost.Flavour),
      Conc._stats().given - before))
guest()
S.sends = {}
Conc.tickGuest(104)
check("...and the guest does not send it again", #S.sends == 0, #S.sends)

-- 3. A staff member's slushie: spawned filled and flavoured as the customer asked, on the host only.
host()
Chan.isReady = function() return true end
local wire = nil
Chan.broadcast = function(t, f) if t == "conc" then wire = f end return 1 end
local staff = H.obj("AI_Employee_Character_C", {})
-- The machine's own two cups are child actors attached to it: not anybody's.
local machineCup = cup(3, 0.0, 0, { X = 320, Y = 0, Z = 110 }, H.obj("SlushMachine_C", {}))
S.list = { SlushCup_C = { machineCup, cup(3, 1.0, 5, { X = 500, Y = 0, Z = 120 }, staff) } }
Conc.tickHost(5000)
check("the host sends the slushie in a staff member's hands, with its flavour",
      wire ~= nil and wire.a == "1" and wire.a1 == "2;500,0,120;1.000;5", wire and tostring(wire.a1) or "nothing sent")
guest()
local staffHere = H.obj("AI_Employee_Character_C", {})
local theirs = cup(1, 0.0, 0, { X = 620, Y = 0, Z = 120 }, staffHere)     -- walked on a little
local machineCupHere = cup(1, 0.0, 0, { X = 320, Y = 0, Z = 110 }, H.obj("SlushMachine_C", {}))
S.list = { SlushCup_C = { machineCupHere, theirs } }
if wire then Conc._onConc(wire) end
Conc.tickGuest(110)
check("the guest's copy in the staff member's hands is full and the customer's flavour (5), not uncoloured",
      math.abs(theirs["Fill Percentage Alpha"] - 1.0) < 0.001 and theirs.Flavour == 5,
      ("fill %s flavour %s"):format(tostring(theirs["Fill Percentage Alpha"]), tostring(theirs.Flavour)))
check("the machine's own cups stay as they are (not filled, not counted as a staff member's)",
      machineCupHere["Fill Percentage Alpha"] == 0.0 and machineCupHere.Flavour == 0,
      ("fill %s flavour %s"):format(tostring(machineCupHere["Fill Percentage Alpha"]), tostring(machineCupHere.Flavour)))

-- 4. What the host or a staff member does at the machine, on the guest's copy (mirror.lua).
host()
local KNOB = "/Game/VideoStore/asset/prop/Slush/SlushMachine-Knob.SlushMachine-Knob_C"
local SLUSH = "/Game/VideoStore/asset/prop/Slush/SlushMachine.SlushMachine_C"
H.staticObjects[KNOB .. ":Animation Press Knob"] = H.obj("Function", { __isActor = false, GetAddress = function() return 0xE101 end })
H.staticObjects[SLUSH .. ":Toggle Shake Animation"] = H.obj("Function", { __isActor = false, GetAddress = function() return 0xE102 end })
local sent = {}
Chan.broadcast = function(t, f) if t == "anim" then for j = 1, tonumber(f.n) do sent[#sent + 1] = f["e" .. j] end end return 1 end
M.tickHost(60000)
check("the host hooks the slushie knob's press and the machine's shake",
      H.hooks[KNOB .. ":Animation Press Knob"] ~= nil and H.hooks[SLUSH .. ":Toggle Shake Animation"] ~= nil)
local hostKnob = H.obj("SlushMachine-Knob_C", { K2_GetActorLocation = function() return { X = 300, Y = 10, Z = 130 } end })
local hostSlush = H.obj("SlushMachine_C", { K2_GetActorLocation = function() return { X = 300, Y = 0, Z = 90 } end })
if H.hooks[KNOB .. ":Animation Press Knob"] then H.hooks[KNOB .. ":Animation Press Knob"](hostKnob, true, 0.25) end
if H.hooks[SLUSH .. ":Toggle Shake Animation"] then H.hooks[SLUSH .. ":Toggle Shake Animation"](hostSlush, true) end
M.tickHost(60000.3)
check("the knob's press and the shake go to the guests as lines",
      #sent == 2 and sent[1]:find("^%d+\tSlushMachine%-Knob_C\t300.0,10.0,130.0\t1,0.25$") ~= nil
      and sent[2]:find("^%d+\tSlushMachine_C\t300.0,0.0,90.0\t1$") ~= nil, table.concat(sent, " | "))
guest()
local fx = H.obj("NiagaraComponent", { __isActor = false, Activate = function(self) self.on = true end,
    Deactivate = function(self) self.on = false end })
local gKnob = H.obj("SlushMachine-Knob_C", { K2_GetActorLocation = function() return { X = 300, Y = 10, Z = 130 } end,
    ["Animation Press Knob"] = function(_, p, t) S.calls[#S.calls + 1] = ("press %s,%s"):format(tostring(p), tostring(t)) end })
local gSlush = H.obj("SlushMachine_C", { K2_GetActorLocation = function() return { X = 300, Y = 0, Z = 90 } end,
    vfx_pourICe = fx, ["Toggle Shake Animation"] = function(_, on) S.calls[#S.calls + 1] = "shake " .. tostring(on) end })
S.list = { ["SlushMachine-Knob_C"] = { gKnob }, SlushMachine_C = { gSlush } }
for _, l in ipairs(sent) do M._play(l) end
check("the guest's knob is pressed and its machine shakes, pouring its ice, as the host's",
      S.calls[1] == "press true,0.25" and S.calls[2] == "shake true" and fx.on == true, table.concat(S.calls, " | "))
-- Not on the machine this guest works itself: its own game is moving those parts.
GI.machine = function() return { at = { X = 300, Y = 0, Z = 90 }, name = "SlushMachine_C", localPlay = true } end
local n = #S.calls
for _, l in ipairs(sent) do M._play(l) end
check("never on the slushie machine the guest is working itself", #S.calls == n, table.concat(S.calls, " | "))

UE.IsServer, UE.IsClient, UE.findAll, Chan.sendAction, GI.machine, GI.asGuest = S.keep.server, S.keep.client, S.keep.fa,
    S.keep.act, S.keep.mach, S.keep.asGuest
UE.GetGameplayStatics, UE.GetWorld, UE.staticFind, UE.GetPawn, Chan.isReady, Chan.broadcast = S.keep.gs, S.keep.w,
    S.keep.sf, S.keep.pawn, S.keep.ready, S.keep.bc
Conc.reset()
M.reset()
end

do
print("\n-- the calendar's events on a guest (1.9.7 live: the Fall Harvest only on the host) --")
local Ev = require("events")
local Chan = require("rpcchan")
local E = { keep = { server = UE.IsServer, client = UE.IsClient, sa = UE.IsStandalone, ff = UE.findFirst, fa = UE.findAll,
                     load = UE.load, ready = Chan.isReady, bc = Chan.broadcast },
            sent = {}, calls = {}, loaded = {} }
Ev.reset()
local function host() UE.IsServer, UE.IsClient = function() return true end, function() return false end end
local function guest() UE.IsServer, UE.IsClient = function() return false end, function() return true end end
UE.IsStandalone = function() return false end
Chan.isReady = function() return true end
Chan.broadcast = function(t, f) E.sent[#E.sent + 1] = { t = t, f = f } return 1 end
-- HOST: its EventSystem spawned today's Harvest; the Construct Only copy of tomorrow's is not in the list.
local harvest = H.obj("Event_Fall-Harvest_C", {})
local hostES = H.obj("EventSystem_C", { ["Events Spawned"] = { harvest }, ["Store Level"] = 2 })
host()
UE.findFirst = function(short) if short == "EventSystem_C" then return hostES end return E.keep.ff(short) end
Ev.tick(7000)
local m = E.sent[#E.sent]
check("the host sends today's events, its store level and the terrace",
      m ~= nil and m.t == "events" and m.f.e == "Event_Fall-Harvest_C" and m.f.s == "2" and m.f.t == "0",
      m and ("%s %s %s"):format(tostring(m.f.e), tostring(m.f.s), tostring(m.f.t)) or "nothing sent")
local n = #E.sent
Ev.tick(7001.5)
check("...and not again while nothing changes", #E.sent == n, #E.sent - n)
-- GUEST: its own EventSystem does what the host's did, with its own functions.
guest()
local spawned = {}
local guestES = H.obj("EventSystem_C", { ["Events Spawned"] = spawned, ["Store Level"] = 0,
    ["Clear previous event"] = function(self) E.calls[#E.calls + 1] = "clear" for i = #spawned, 1, -1 do spawned[i] = nil end end,
    ["Spawn Event Actor"] = function(self, cls)
        E.calls[#E.calls + 1] = "spawn " .. tostring(cls.path) .. " @level " .. tostring(self["Store Level"])
        spawned[#spawned + 1] = H.obj(cls.short, {})
    end,
    ["Do we load Terrace or not"] = function() E.calls[#E.calls + 1] = "terrace" end })
UE.findFirst = function(short) if short == "EventSystem_C" then return guestES end return E.keep.ff(short) end
UE.load = function(path)
    local short = path:match("%.([^%.]+)$")
    return H.obj("BlueprintGeneratedClass", { __isActor = false, path = path, short = short })
end
Ev._onEvents(m and m.f or {})
Ev.tick(7002)
check("the guest's EventSystem clears, spawns the host's Harvest from its own class at the host's store level, then sets its terrace",
      E.calls[1] == "clear"
      and E.calls[2] == "spawn /Game/VideoStore/asset/outside/EventSystem/Events/fall/Event_Fall-Harvest.Event_Fall-Harvest_C @level 2"
      and E.calls[3] == "terrace" and #E.calls == 3, table.concat(E.calls, " | "))
Ev.tick(7003.5)
check("once there, it is left alone", #E.calls == 3, table.concat(E.calls, " | "))
-- A name that is not one of the game's events is never spawned.
Ev._onEvents({ e = "Event_Fall-Harvest_C,Nuke_C", s = "2", t = "0" })
Ev.tick(7005)
check("a class that is not one of the game's events is ignored", #E.calls == 3, table.concat(E.calls, " | "))
-- The host's day moves on: no event, the terrace back.
Ev._onEvents({ e = "", s = "2", t = "1" })
Ev.tick(7006.5)
check("the next day: the guest's event goes (its level with it) and the terrace is decided again",
      E.calls[4] == "clear" and E.calls[5] == "terrace" and #spawned == 0, table.concat(E.calls, " | "))
-- A terrace that never comes is not asked for forever.
for i = 1, 6 do Ev.tick(7008 + i * 1.5) end
check("a setup that does not take is tried a few times, not every second", #E.calls <= 9, #E.calls)
-- Fireworks: the host's Trigger, played on the guest's own copy at the same place.
local fwHere = H.obj("BP_Fireworks_Multi_C", { K2_GetActorLocation = function() return { X = 5200, Y = -900, Z = 400 } end,
    Trigger = function() E.calls[#E.calls + 1] = "boom" end })
UE.findAll = function(short) if short == "BP_Fireworks_Multi_C" then return { fwHere } end return E.keep.fa(short) end
local before = #E.calls
Ev._onFx({ n = "1", f1 = "fw;5203;-898;401" })
check("the host's fireworks go off on the guest's copy", E.calls[before + 1] == "boom", table.concat(E.calls, " | "))
Ev._onFx({ n = "1", f1 = "fw;9000;9000;0" })
check("...and none far from where the host's stand", #E.calls == before + 1, #E.calls)
UE.IsServer, UE.IsClient, UE.IsStandalone, UE.findFirst, UE.findAll, UE.load, Chan.isReady, Chan.broadcast =
    E.keep.server, E.keep.client, E.keep.sa, E.keep.ff, E.keep.fa, E.keep.load, E.keep.ready, E.keep.bc
Ev.reset()
end

if #failures > 0 then
    print(("%d CHECK(S) FAILED:"):format(#failures))
    for _, f in ipairs(failures) do print("   " .. f) end
    os.exit(1)
end
print("All checks passed.")

