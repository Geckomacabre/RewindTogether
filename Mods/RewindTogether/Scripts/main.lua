--[[
    Rewind Together - co-op multiplayer for Retro Rewind
    ====================================================

    Entry point. Wires the modules together and owns the tick loop.

    How this works, in one paragraph
    --------------------------------
    Retro Rewind is a single-player Unreal Engine 5.4 game, but the shipped
    binary contains the entire multiplayer stack: OnlineSubsystemSteamCore is
    the active online subsystem, SteamCoreSockets provides a relay-backed P2P
    net driver, and the player pawn derives from ACharacter, whose movement
    component already implements client prediction and server correction. The
    game simply never opens a session. This mod does: it travels the host into
    a listen server on their own save, turns on replication for the actors that
    matter, and mirrors the store simulation - which was never authored to
    replicate - over a Steam P2P side-channel that we own.

    Load order matters: config -> log -> engine helpers -> transport ->
    features -> commands.
]]

local Config      = require("config")
local Log         = require("log")
local Safety      = require("safety")

-- Check the configuration BEFORE the logger reads it, so a mistyped LogLevel
-- corrects itself rather than deciding how loudly it gets to complain about
-- itself. Nothing here writes to config.lua; it repairs values in memory and
-- reports what it did once logging is up.
Safety.checkConfig(Config)

Log.init(Config.LogLevel, Config.LogToFile)

local UE          = require("ue")
local P2P         = require("steamp2p")
local Net         = require("net")
local SteamJoin   = require("steamjoin")
local Replication = require("replication")
local Players     = require("players")
local Spawn       = require("spawn")
local Bodies      = require("bodies")
local Character   = require("character")
local Chan        = require("rpcchan")
local LocalGM     = require("localgm")
local Overlay     = require("overlay")
local Chat        = require("chat")
local Sync        = require("sync")
local Hud         = require("hud")
local CarrySync   = require("carrysync")
local TillMoney   = require("tillmoney")
local World       = require("worldsync")
local SkinSync    = require("skinsync")
local NpcSync     = require("npcsync")
local GuestInput  = require("guestinput")
local DayEnd      = require("dayend")
local TalkSync    = require("talksync")
local MainMenu    = require("mainmenu")
local PauseMenu   = require("pausemenu")
local Thrown      = require("thrown")
local Computer    = require("computer")
local Mirror      = require("mirror")
local Conc        = require("concessions")
local UIM         = require("uimachines")
local StaffBook   = require("staffbook")
local Calendar    = require("calendar")
local Repairs     = require("repairs")
local Commands    = require("commands")
local DevBridge   = require("devbridge")
local Launch      = require("launchfile")
local Native      = require("native")

--- Which part of the tick is about to run: into the crash record (safety.lua),
--- so a crash in a module's own code is put down to that module, and into the
--- dev bridge's trace when that is on.
local currentPhase = nil
local Prof = require("prof")

local function phase(name)
    currentPhase = name
    if Prof.on then Prof.phase(name) end
    DevBridge.phase(name)
    Safety.phase(name)
end

--------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------

local started        = false
local TS             = { inSession = false, sched = nil }   -- the sliced tick (buildPhases)
local lastNetMode    = -1
local lastDiscovery  = 0
local bootTime       = os.clock()
local autoJoinDone   = false

local TICK_MS          = 100     -- the phases' period (10 Hz); sub-systems rate-limit themselves
local FRAME_MS         = 1       -- the loop: every frame, a slice of the phases (sched.lua)
local FAST_MS          = 33      -- the network pump between ticks (see start())
local SWEEP_INTERVAL   = 0.5     -- seconds between replication slices (one class each): the whole list in ~14 s
local ROSTER_INTERVAL  = 2.0
local NAMETAG_INTERVAL = 0.25    -- 4 Hz is plenty and keeps FindAllOf off the hot path
local DISCOVERY_RETRY  = 3.0
local LISTEN_GRACE     = 8.0     -- seconds to wait before declaring a host attempt failed
local JOIN_GRACE       = 15.0    -- connecting crosses the internet, so allow longer

local CONNECT_POLL = 2.0     -- seconds between checks for a Steam join request

local lastPlayerCount = 0
local lastConnectPoll = 0

-- Join-on-load state. `readyAt` is when the player first appeared in a real
-- level; the travel happens a moment later so the game can settle.
local joinOnLoadDone  = false
local joinOnLoadReady = nil
local hostedThisRun   = false
local selfTestDone    = false
local lastJoinOnLoadNag = 0

--------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------

local function onEnteredSession()
    local mode = UE.NetModeName()
    Log.info("net mode changed -> %s", mode)

    Replication.setActive(true)
    Replication.sweepAll()

    -- Clear the GameMode flags that would stop an arriving player from ever
    -- being given a pawn, before anybody can arrive.
    Spawn.onSessionStart()

    if UE.IsHosting() then
        Net.state.hosting = true
        Net.state.listenRequestedAt = nil
        -- Whatever config says, someone who has started hosting must never be
        -- auto-joined into somebody else's store.
        hostedThisRun = true
        Net.onListenServerReady(Replication)

        -- Make the session visible to friends in Steam, so joining is a
        -- right-click in the friends list rather than a copied ID.
        if Config.PublishSteamPresence then
            SteamJoin.publishHosting(Net.getLocalSteamId(), "Running a video store")
        end
    elseif UE.IsClient() then
        Net.state.joined = true
        -- The join worked. Without clearing this, losing the host later was
        -- reported as "Join FAILED - nothing connected", fifteen seconds after
        -- a session that had been running fine (seen in 1.7.0's tests).
        Net.state.joinRequestedAt = nil
        Log.info("connected to host")
        Replication.sweep()
    end

    -- Publish our Steam persona so the other side sees a real name.
    local id = Net.getLocalSteamId()
    if id then
        Players.setLocalName(Net.getFriendName(id))
    end

    -- Now, while somebody is actually looking at the console, say what is
    -- still missing. Saying it at boot would be six minutes too early.
    Net.reportSetupNeeded()

    Players.clearNametags()
    Overlay.push("Rewind Together: " .. Net.statusLine())
end

--- Server-side: a guest finished logging in.
local function onPostLogin(gameMode, newPlayer)
    -- HandleStartingNewPlayer also fires for the local player in single
    -- player, where none of this applies.
    if not (UE.IsHosting() or UE.IsClient()) then return end
    -- Giving a pawnless guest a body calls HandleStartingNewPlayer, which
    -- lands straight back here. Nothing below is harmful twice, but it would
    -- announce a second arrival for a player who never left.
    if Spawn.reentrant then return end
    Log.guard("PostLogin", function()
        Replication.raisePlayerCap(Config.MaxPlayers)
        Replication.sweep()
        Players.refreshRoster()

        local n = Net.connectedPlayers()
        Log.info("a player joined (%d connected)", n)
        Overlay.push(("A player joined (%d in store)"):format(n))
    end)
end

--- Server-side: a guest disconnected.
local function onLogout()
    if not (UE.IsHosting() or UE.IsClient()) then return end
    Log.guard("Logout", function()
        Players.refreshRoster()
        Players.clearNametags()
        local n = Net.connectedPlayers()
        Log.info("a player left (%d connected)", n)
        Overlay.push(("A player left (%d in store)"):format(n))
    end)
end

--------------------------------------------------------------------------
-- Hooks
--------------------------------------------------------------------------

local function installHooks()
    local installed, failed = 0, 0

    local function hook(path, fn)
        local inner = fn
        fn = function(...)
            -- A hook can fire inside the tick or between ticks; whichever it
            -- was, that is what the record says again once it has returned.
            local was = currentPhase
            phase("hook " .. path)
            local results = table.pack(inner(...))
            phase(was or Safety.IDLE)
            return table.unpack(results, 1, results.n)
        end
        local ok, err = pcall(function() RegisterHook(path, fn) end)
        if ok then
            installed = installed + 1
        else
            failed = failed + 1
            Log.debug("hook failed for %s: %s", path, tostring(err))
        end
    end

    -- Player join/leave.
    --
    -- AGameModeBase::PostLogin and ::Logout are plain C++ virtuals with no
    -- UFUNCTION, so they carry no reflection data and cannot be hooked - that
    -- is what "2 unavailable" meant in the first run's log. The Blueprint-
    -- facing K2_ variants and HandleStartingNewPlayer *are* UFUNCTIONs.
    -- We register all of them and let whichever exist fire; join detection
    -- also has a polling fallback in tick(), so this is belt and braces.
    hook("/Script/Engine.GameModeBase:K2_PostLogin", function() onPostLogin() end)
    hook("/Script/Engine.GameModeBase:K2_OnLogout", function() onLogout() end)
    hook("/Script/Engine.GameModeBase:HandleStartingNewPlayer", function() onPostLogin() end)
    hook("/Script/Engine.GameMode:K2_PostLogin", function() onPostLogin() end)
    hook("/Script/Engine.GameMode:K2_OnLogout", function() onLogout() end)

    -- Fires locally once the world is up and the pawn is ours to drive.
    hook("/Script/Engine.PlayerController:ClientRestart", function()
        Log.guard("ClientRestart", function()
            Replication.sweep()
            Players.refreshRoster()
        end)
    end)

    Log.info("installed %d engine hook(s), %d unavailable", installed, failed)
end

--------------------------------------------------------------------------
-- Tick
--------------------------------------------------------------------------

local function tick()
    local now = os.clock()
    -- (UE.beginFrame: once a frame, in the loop's body.)

    -- Does nothing unless RewindTogether.devbridge exists (see devbridge.lua).
    DevBridge.tick(now)

    -- The launcher's requests and our heartbeat for it (launchfile.lua).
    phase("Launch.tick") Launch.tick(now, Config.Port)

    -- Resolve the net mode once, up front: several blocks below need it, and
    -- it is the cheapest possible read now that it comes from the cached net
    -- driver rather than a scan.
    local mode = UE.GetNetMode()
    local inSession = (mode == 2 or mode == 3)
    TS.inSession = inSession

    -- Keep trying to bind the Steam API until it comes up; Steam initialises
    -- after the game window, so this will not succeed on the first tick.
    --
    -- The Steam P2P half is OFF unless Config.UseSteamP2P == true. 1.5.7
    -- measured that it cannot send on this build (FSteamID has no reflected
    -- fields), and leaving it bound meant every guest was shown a large
    -- "money, day and chat will not sync" error that has been false since
    -- 1.6.0 moved all of that onto the game's own connection (rpcchan.lua).
    local wantP2P = Config.UseSteamP2P == true
    if ((wantP2P and not P2P.isReady()) or not SteamJoin.isReady())
       and (now - lastDiscovery) > DISCOVERY_RETRY then
        lastDiscovery = now
        if wantP2P and P2P.discover() then
            Net.getLocalSteamId()
        end
        SteamJoin.discover()
    end

    -- Poll for a Steam join request. Steam only puts "+connect" on the process
    -- command line when it launches the game for a join; when the client is
    -- already running it updates GetLaunchCommandLine instead. Reading once at
    -- startup therefore misses every invite accepted by a running client,
    -- which is what left the guest sitting at the main menu.
    if Config.AutoJoinFromSteam and SteamJoin.isReady() and not inSession
       and (now - lastConnectPoll) > CONNECT_POLL then
        lastConnectPoll = now
        phase("SteamJoin.checkLaunchCommandLine") SteamJoin.checkLaunchCommandLine()
    end

    -- A Steam Join Game for a launcher-hosted session: hand it to the launcher.
    if Config.AutoJoinFromSteam and not inSession then
        local viaLauncher = SteamJoin.takePendingLauncherJoin()
        if viaLauncher then Launch.askLauncherToJoin(viaLauncher) end
    end

    -- Act on a join request once the game has settled.
    if Config.AutoJoinFromSteam and not inSession
       and SteamJoin.hasPendingConnect()
       and (now - bootTime) > Config.AutoJoinDelay then
        local target = SteamJoin.takePendingConnect()
        Log.info("auto-joining %s (Steam invite)", tostring(target))
        Net.join(target)
    end

    -- Optional: walk straight into a friend's store with no keypress at all.
    if Config.AutoJoinFriend and not autoJoinDone and not inSession
       and SteamJoin.isReady()
       and (now - bootTime) > Config.AutoJoinDelay then
        autoJoinDone = true
        local friend = SteamJoin.soleHostingFriend()
        if friend then
            Log.info("auto-joining %s (they are hosting)", friend.name)
            Net.join(friend.steamId)
        end
    end

    -- The moment there is a real player in a real level, ask the build what it
    -- actually supports and write it to the log. Runs once, needs no console,
    -- no keypress and no second player - so a wrong assumption is caught on
    -- one machine instead of costing a round trip through the other person.
    if not selfTestDone and not inSession
       and UE.valid(UE.GetPlayerController()) and UE.valid(UE.GetPawn())
       and Net.inRealLevel() then
        selfTestDone = true
        Log.guard("selfTest", Net.selfTest)
    end

    -- Load a save, land in your friend's store.
    --
    -- This is the guest's real entry point, and it exists because the obvious
    -- one does not work: joining is implemented as travel, travel needs a
    -- PlayerController, and there is no PlayerController until a level has
    -- loaded. So a keypress at the main menu could never do anything. Waiting
    -- until the player is genuinely standing in their own store means the
    -- precondition is satisfied by construction.
    --
    -- No save data is read or written to achieve this - see Config.JoinOnLoad.
    if Config.JoinOnLoad and not inSession and not joinOnLoadDone
       and not hostedThisRun and not Net.state.listenPending
       and type(Config.JoinTarget) == "string" and Config.JoinTarget ~= "" then
        local ready = UE.valid(UE.GetPlayerController())
                      and UE.valid(UE.GetPawn())
                      and Net.inRealLevel()
        if ready then
            if not joinOnLoadReady then
                joinOnLoadReady = now
                Log.info("save loaded - joining %s in %.0fs (Config.JoinOnLoad)",
                         Config.JoinTarget, Config.JoinOnLoadDelay)
            elseif (now - joinOnLoadReady) > Config.JoinOnLoadDelay then
                joinOnLoadDone = true
                Log.info("joining %s", Config.JoinTarget)
                Net.join(Config.JoinTarget)
            end
        else
            joinOnLoadReady = nil
            -- Say why we are not joining yet. Without this, an auto-join that
            -- never becomes ready is indistinguishable from the mod not being
            -- installed - which is exactly how a broken readiness check went
            -- unnoticed while the guest sat in their store doing nothing.
            if (now - lastJoinOnLoadNag) > 15.0 then
                lastJoinOnLoadNag = now
                local pc   = UE.valid(UE.GetPlayerController())
                local pawn = UE.GetPawn()
                Log.warn("JoinOnLoad is waiting: controller=%s pawn=%s level=%s",
                         pc and "yes" or "NO",
                         UE.valid(pawn) and UE.ClassNameOf(pawn) or "NO",
                         Net.inRealLevel() and "yes" or "NO")
                Log.warn("  (target %s - press F5 to join now)", tostring(Config.JoinTarget))
            end
        end
    end

    phase("MainMenu.tick") MainMenu.tick(now)
    -- "Back to the store" in the pause menu, in or out of a session, and a
    -- guest's pause menu at all (pausemenu.lua).
    phase("PauseMenu.tick") PauseMenu.tick(now)

    -- Detect entering/leaving a session.
    if mode ~= lastNetMode then
        lastNetMode = mode
        Replication.setActive(inSession)
        if inSession then
            phase("onEnteredSession") onEnteredSession()
        else
            if Net.state.joined then
                Log.warn("the connection to the host ended - you are back in single player")
            end
            Net.state.joined = false
            -- Back to single player: drop everything we created.
            Players.clearNametags()
            Overlay.clear()
            Net.state.peers = {}
            lastPlayerCount = 0
            Sync.reset()
            Hud.reset()
            World.reset()
            SkinSync.reset()
            NpcSync.reset()
            Replication.resetGuest()
            GuestInput.reset()
            DayEnd.reset()
            TalkSync.reset()
            PauseMenu.reset()
            Thrown.reset()
            Computer.reset()
            Mirror.reset()
            Conc.reset()
            UIM.reset()
            StaffBook.reset()
            Calendar.reset()
            Repairs.reset()
            require("tapeart").reset()
            Bodies.reset()
            Character.reset()
            CarrySync.reset()
            TillMoney.reset()
            require("propsmooth").reset()
            require("reconcile").reset()
            require("hostguard").reset()
            require("remotefx").reset()
            require("tutorials").reset()
            require("questmarks").reset()
            require("boxicons").reset()
            require("doors").reset()
            require("storeedits").reset()
            require("achievements").reset()
            require("savecarry").reset()
            require("sharelog").reset()
        end
    end

    -- A host attempt that never produced a net driver is a silent failure
    -- otherwise; say so instead of leaving the player wondering.
    if Net.state.listenRequestedAt and not inSession
       and (now - Net.state.listenRequestedAt) > LISTEN_GRACE then
        Net.state.listenRequestedAt = nil
        phase("Net.checkListenFailed") Net.checkListenFailed()
    end

    -- Same for joining. A travel route that dispatches but does nothing used
    -- to be indistinguishable from success.
    if Net.state.joinRequestedAt and not inSession
       and (now - Net.state.joinRequestedAt) > JOIN_GRACE then
        Net.state.joinRequestedAt = nil
        phase("Net.checkJoinFailed") Net.checkJoinFailed()
    end

end

--[[
    THE TICK IN SLICES (sched.lua). MEASURED: everything below ran in one
    frame every 100 ms, ~6 ms of Lua and spikes to 27 ms on the host - the
    host's mouse jitter. Now each is a phase of its own: every frame the ones
    that are due run, in this order, until the frame's budget (Config.
    TickBudgetMs, 1 ms by default) is spent, and the next frame carries on.
    Same order, same rates, spread over the frames between.
]]
local function buildPhases()
    local S = require("sched").new({
        budget = (tonumber(Config.TickBudgetMs) or 1.0) / 1000.0,
        clock = os.clock,
        onPhase = phase,
        -- Config.TickSlices = false: the whole tick at once, ten times a
        -- second, as before 1.9.7.
        whole = (Config.TickSlices == false) and TICK_MS / 1000.0 or nil,
    })
    TS.sched = S
    require("sched").main = S       -- rt.prof and the smoke test drive the real table
    -- In a session NOW: the tick phase notes it, and the net mode is read
    -- again (cheap: the cached net driver) so nothing runs for up to a period
    -- after a session ended - the old tick's early return.
    local function sess()
        if not TS.inSession then return false end
        local m = UE.GetNetMode()
        return m == 2 or m == 3
    end
    local function host() return sess() and UE.IsServer() end
    -- The long jobs budget.lua slices (1.9.7, fix/1.9.7-ghosts) also get what
    -- a frame leaves (sched.lua FILL PHASES) - only with budget.lua there:
    -- without it, each of these does its whole pass at every call.
    local slicing = pcall(require, "budget")
    -- Each fill phase with what says it has a job open: idle, it is not run.
    local function busy(mod, fn)
        return function()
            local ok, m = pcall(require, mod)
            return ok and type(m) == "table" and type(m[fn]) == "function" and m[fn]() == true
        end
    end
    local FILL = { ["World.tickHost"] = busy("worldsync", "busy"), ["SkinSync.tickHost"] = busy("skinsync", "busy"),
                   ["Thrown.tick"] = busy("thrown", "busy"), ["Replication.sweep"] = busy("replication", "busy"),
                   ["Reconcile.tickGuest"] = busy("reconcile", "busy"), ["Chan.pump"] = busy("rpcchan", "hasWork") }
    local function add(name, every, fn, when) S:add(name, every, fn, when, slicing and FILL[name] or nil) end
    -- A phase of a module another 1.9.7 branch brings (tapeart, reconcile,
    -- questmarks, doors, ...): in its place in the order already, a no-op
    -- until that module - and that function - is there. Looked for once.
    local found = {}
    local function opt(mod, fnName)
        return function(now)
            local m = found[mod]
            if m == nil then
                local ok, got = pcall(require, mod)
                m = (ok and type(got) == "table") and got or false
                found[mod] = m
            end
            if m and type(m[fnName]) == "function" then m[fnName](now) end
        end
    end
    local T = TICK_MS / 1000.0

    add("tick (menus, joining, session)", T, tick)

    -- The receive side of the engine-connection channel, and delivering what
    -- the RPC hooks queued - before every phase that reads what it delivers.
    add("Chan.pump", T, function(now)
        phase("Chan.installReceiver") Chan.installReceiver()
        phase("Chan.pump") Chan.pump()
        if UE.IsServer() then phase("Chan.installUpstreamReceiver") Chan.installUpstreamReceiver() end
        if Config.UseSteamP2P == true then
            P2P.poll()
            Net.helloTick(now)
        end
        phase("Replication.drainPending") Replication.drainPending()
        if UE.IsClient() then
            phase("Replication.patchGuestMovement") Replication.patchGuestMovement()
        end
    end, sess)
    -- A connected player with no pawn sees nothing but black.
    add("Spawn.tick", T, function(now)
        phase("Spawn.tickHost") Spawn.tickHost(now)
        phase("Spawn.tickClient") Spawn.tickClient(now)
    end, sess)
    -- Purely local: the borrowed bodies, flashlights and rain, store edits,
    -- the looks (bodies.lua, remotefx.lua, storeedits.lua, character.lua).
    add("Bodies.tick", T, function(now) Bodies.tick(now) end, sess)
    add("RemoteFx.tick", T, function(now) require("remotefx").tick(now) end, sess)
    add("StoreEdits.tick", T, function(now) require("storeedits").tick(now) end, sess)
    add("Character.tick", T, function(now) Character.tick(now) end, sess)
    -- Guest side (each returns at once on the host).
    add("LocalGM.tick", T, function(now) LocalGM.tick(now) end, sess)
    add("World.guestTick", T, function(now) World.guestTick(now, Config) end, sess)
    add("SkinSync.tickGuest", T, function(now) SkinSync.tickGuest(now) end, sess)
    add("NpcSync.tickGuest", T, function(now) NpcSync.tickGuest(now) end, sess)
    add("GuestInput.tickGuest", T, function() GuestInput.tickGuest() end, sess)
    add("Computer.tickGuest", T, function(now) Computer.tickGuest(now) end, sess)
    add("UIM.tickGuest", T, function(now) UIM.tickGuest(now) end, sess)
    add("StaffBook.tickGuest", T, function(now) StaffBook.tickGuest(now) end, sess)
    add("Calendar.tickGuest", T, function(now) Calendar.tickGuest(now) end, sess)
    add("Repairs.tickGuest", T, function(now) Repairs.tickGuest(now) end, sess)
    add("TapeArt.tickGuest", T, opt("tapeart", "tickGuest"), sess)
    add("TalkSync.tickGuest", T, function() TalkSync.tickGuest() end, sess)
    add("Hud.tick", T, function(now) Hud.tick(now) end, sess)
    add("CarrySync.tickGuest", T, function(now) CarrySync.tickGuest(now) end, sess)
    add("TillMoney.tickGuest", T, function(now) TillMoney.tickGuest(now) end, sess)
    add("PropSmooth.tickGuest", T, function(now) require("propsmooth").tickGuest(now) end, sess)
    add("Reconcile.tickGuest", T, opt("reconcile", "tickGuest"), sess)
    add("HostGuard.tickGuest", T, function(now) require("hostguard").tickGuest(now) end, sess)
    add("Tutorials.tickGuest", T, function(now) require("tutorials").tickGuest(now) end, sess)
    add("QuestMarks.tickGuest", T, opt("questmarks", "tickGuest"), sess)
    add("BoxIcons.tickGuest", T, opt("boxicons", "tickGuest"), sess)
    add("DayEnd.tickGuest", T, opt("dayend", "tickGuest"), sess)
    add("Events.tick", T, opt("events", "tick"), sess)
    add("ShareLog.tick", T, function(now) require("sharelog").tick(now) end, sess)
    -- Host side.
    add("World.tickHost", T, function(now) World.tickHost(now) end, host)
    add("SkinSync.tickHost", T, function(now) SkinSync.tickHost(now) end, host)
    add("NpcSync.tickHost", T, function(now) NpcSync.tickHost(now) end, host)
    add("Thrown.tick", T, function(now) Thrown.tick(now) end, host)
    add("GuestInput.tickHost", T, function() GuestInput.tickHost() end, host)
    add("Replication.restoreTrust", T, function() Replication.restoreTrust() end, host)
    add("DayEnd.tickHost", T, function(now) DayEnd.tickHost(now) end, host)
    add("TalkSync.tickHost", T, function(now) TalkSync.tickHost(now) end, host)
    add("Sync.tickHost", T, function(now) Sync.tickHost(now) end, host)
    add("Mirror.tickHost", T, function(now) Mirror.tickHost(now) end, host)
    add("Conc.tickHost", T, function(now) Conc.tickHost(now) end, host)
    add("UIM.tickHost", T, function(now) UIM.tickHost(now) end, host)
    add("StaffBook.tickHost", T, function(now) StaffBook.tickHost(now) end, host)
    add("Calendar.tickHost", T, function(now) Calendar.tickHost(now) end, host)
    add("Repairs.tickHost", T, function(now) Repairs.tickHost(now) end, host)
    add("HostGuard.tickHost", T, function(now) require("hostguard").tickHost(now) end, host)
    add("Tutorials.tickHost", T, function(now) require("tutorials").tickHost(now) end, host)
    add("QuestMarks.tickHost", T, opt("questmarks", "tickHost"), host)
    add("BoxIcons.tickHost", T, opt("boxicons", "tickHost"), host)
    add("Doors.tickHost", T, opt("doors", "tickHost"), host)
    add("Achievements.tick", T, function(now) require("achievements").tick(now) end, host)
    add("SaveCarry.tick", T, function(now) require("savecarry").tick(now) end, host)
    -- Slower ones, at their own rates.
    add("Replication.sweep", SWEEP_INTERVAL, function() Replication.sweep() end, sess)
    add("Replication.tickHost", T, opt("replication", "tickHost"), sess)
    add("Players.refreshRoster", ROSTER_INTERVAL, function()
        Players.refreshRoster()

        -- Poll-based join/leave. The engine's PostLogin/Logout are plain C++
        -- virtuals with no reflection data, so they cannot be hooked; counting
        -- controllers is dull but always works.
        local n = Net.connectedPlayers()
        if n ~= lastPlayerCount then
            if lastPlayerCount > 0 and n > lastPlayerCount then
                Log.info("a player joined (%d connected)", n)
                Overlay.push(("A player joined (%d in store)"):format(n))
                phase("Replication.sweepAll") Replication.sweepAll()
            elseif lastPlayerCount > 0 and n < lastPlayerCount then
                -- This is the ONLY place a departure gets reported. The
                -- engine's Logout is a plain C++ virtual with no reflection
                -- data, and its K2_ variant does not fire on this build, so
                -- with SafeMode on a player leaving would otherwise leave no
                -- record anywhere.
                Log.info("a player left (%d connected)", n)
                Overlay.push(("A player left (%d in store)"):format(n))
                Players.clearNametags()
            end
            lastPlayerCount = n
        end
    end, sess)
    add("Players.updateNametags", NAMETAG_INTERVAL, function() Players.updateNametags() end, sess)
    add("Overlay.tick", T, function() Overlay.tick() end, sess)
    return S
end

--------------------------------------------------------------------------
-- Boot
--------------------------------------------------------------------------

local function start()
    if started then return end
    started = true

    Log.info("Rewind Together %s loading...", Net.VERSION)

    -- Did the last run die inside something we are about to do again? This has
    -- to happen before any of it runs, and it is the difference between a
    -- player hitting the same crash forever and the game simply coming up with
    -- one cosmetic feature switched off.
    Safety.init()

    -- Before anything indexes an engine object: UE4SS's member-name cache may
    -- still hold pointers into the strings of a Lua state a hot reload closed,
    -- and the next name it learns would make it read them (native.lua).
    Native.repairNameCache()

    -- With RewindNative up, ask the engine's crash reports whether the last
    -- run really crashed before anything is switched off for it: a closed
    -- window leaves the same record behind as a crash (safety.lua).
    Safety.setPid(Native.pid())
    Safety.settle(Native.crashesSince, Native.pidAlive)
    Safety.report()
    Safety.reportConfig()

    -- The DLL's own clock for the profiler (prof.lua), and its per-frame
    -- callback: registered HERE, as the script loads and beside the mod's own
    -- timers below - never later from a tick (native.lua, Native.frameStart).
    if Native.clockUs() then Prof.useClock(Native.clockUs) end
    --
    -- OFF unless config.lua says `Config.NativeFrame = true` (checked with
    -- == true, like the animation search in bodies.lua: a missing value must
    -- not switch it on). It hands UE4SS a callback to run on every engine
    -- tick, across the DLL boundary, and so far all it runs is a dev probe -
    -- nothing a player gets anything from - and its registration has not been
    -- recorded as run in the game (2 Dec 2026). A crash there would be every
    -- player's, at every launch. Turn it on for the in-game check, and for
    -- good only with the work it is for (a prop gliding between the host's
    -- updates) and a run that shows it safe.
    if Config.NativeFrame == true then Native.frameStart() end

    if Config.SafeMode then
        Log.warn("SafeMode is on: nametags and the in-game overlay are disabled.")
    end

    -- A guest's own game gets the store's floor map. Unreal builds navigation
    -- only on the server unless NavigationSystemV1.bAllowClientSideNavigation
    -- is set, so on a guest every K2_ProjectPointToNavigation failed and the
    -- game's own exits from a machine (MachineActor @4286, the till @7197)
    -- glided the guest towards (0, 0, 100), the world origin, before the mod
    -- pulled them back to the exit's raw point - 87 cm in the air for the
    -- counter's popcorn and slushie machines (REPORTED 16 Nov 2026). With it
    -- set before the store loads (here, at the main menu), the guest's game
    -- builds its own (the store's RecastNavMesh is runtime-generated) and the
    -- exits land where the host's do. MEASURED: a guest leaving the popcorn
    -- machine stood at (1791, -1426, 92), the host's exit, nothing to correct.
    -- Absent means on (Config.GuestNavigation = false turns it off).
    if Config.GuestNavigation ~= false then
        local nav = nil
        pcall(function() nav = StaticFindObject("/Script/NavigationSystem.Default__NavigationSystemV1") end)
        if UE.valid(nav) and UE.TryGet(nav, "bAllowClientSideNavigation") ~= true
           and UE.TrySet(nav, "bAllowClientSideNavigation", true) then
            Log.info("navigation: a guest's game builds the store's floor map too (machine exits land where the host's do)")
        end
    end
    Overlay.setEnabled(Config.ShowOverlay and not Config.SafeMode)

    Net.init(Config)
    SteamJoin.init(Config)
    Replication.init(Config)
    Replication.initHints()
    Players.init(Config)
    Spawn.init(Config)
    Bodies.init(Config)
    Character.init()
    LocalGM.init(Config)
    Sync.init(Config)
    Hud.init(Config)
    CarrySync.init(Config)
    TillMoney.init(Config)
    require("propsmooth").init(Config)
    require("hostguard").init()
    require("tutorials").init(Config)
    require("questmarks").init()
    require("boxicons")
    require("doors").init()
    require("storeedits").init()
    require("achievements").init()
    require("sharelog").init(Config)
    World.init()
    SkinSync.init(Config)
    NpcSync.init(Config)
    GuestInput.init(Config)
    DayEnd.init()
    TalkSync.init(Config)
    Chat.init()
    MainMenu.init(Config)
    PauseMenu.init(Config)
    Thrown.init(Config)
    Computer.init(Config)
    Mirror.init()
    Conc.init()
    UIM.init()
    StaffBook.init()
    Calendar.init()
    Repairs.init()
    Commands.init(Config)
    require("input").start()
    DevBridge.init(Commands)

    Replication.installSpawnHooks()
    installHooks()

    Log.info("Rewind Together ready. Press %s to host, or type rt.help in this console.",
             tostring(Config.Keys.HostGame))

    -- Engine work must happen on the game thread.
    --
    -- LoopAsync runs its callback on UE4SS's own async thread, so even the
    -- tiny "queue this for the game thread" closure below executes Lua there,
    -- ten times a second, while the game thread may be running this mod's
    -- Lua at the same moment. A Lua state is not thread-safe. 1.7.0's first
    -- two-instance runs crashed the host three times inside Lua's garbage
    -- collector on a garbage pointer - a corrupted heap, not a bad call - and
    -- that is what a race between two threads in one Lua state looks like.
    --
    -- So: when this UE4SS has the delayed-action system's game-thread loop,
    -- use it, and no Lua of ours ever runs off the game thread.
    local S = buildPhases()
    local function body()
        UE.beginFrame()
        Log.guard("tick", function() S:frame(os.clock()) end)
        -- Whatever the tick found is only good for this frame (ue.lua).
        UE.endFrame()
        phase(Safety.IDLE)
    end
    if type(LoopInGameThreadWithDelay) == "function"
       and pcall(LoopInGameThreadWithDelay, S.whole and TICK_MS or FRAME_MS, function() body() return false end) then
        if S.whole then
            Log.info("tick loop: on the game thread (LoopInGameThreadWithDelay), whole, 10 Hz (Config.TickSlices = false)")
        else
            Log.info("tick loop: on the game thread (LoopInGameThreadWithDelay), every frame in slices of %.1f ms",
                     S.budget * 1000.0)
        end
        -- The network between ticks: a guest's press reaches the host's
        -- replay, and the host's answer the guest's screen, within ~33 ms
        -- instead of waiting up to a tick on each side (three ticks per scan
        -- at the till: ~300 ms on top of the internet). Only when something is
        -- queued, or the till's burst is on; the same game thread, between
        -- frames, as the tick.
        local function fast()
            if not (Chan.hasWork() or GuestInput.tillBurst() or TillMoney.waiting() or CarrySync.busy()
                    or Mirror.busy() or require("machines").dragging()) then return end
            UE.beginFrame()
            local mode = UE.GetNetMode()
            if mode == 2 or mode == 3 then
                phase("Chan.pump (fast)") Chan.pump()
                if UE.IsServer() then phase("GuestInput.fastHost") GuestInput.fastHost(os.clock()) end
                -- The host's copy of a bill this guest has just slid onto the
                -- counter: hidden as it appears (tillmoney.lua).
                if TillMoney.waiting() then phase("TillMoney (fast)") TillMoney.tickGuest(os.clock()) end
                -- A throw of this guest's own that was really an offer to a
                -- customer: back in the hand before it has gone far (carrysync.lua).
                if CarrySync.busy() then phase("CarrySync (fast)") CarrySync.fast(os.clock()) end
                -- A drag at a machine (the return desk's rewinder door, a cup):
                -- the guest's hand to the host and the parts it moves back to
                -- the guests on every pass, not ten and five times a second.
                if require("machines").dragging() then
                    phase("Machines (fast)") require("machines").fastGuest(os.clock())
                end
                if Mirror.busy() then phase("Mirror (fast)") Mirror.fast(os.clock()) end
            end
            UE.endFrame()
            phase(Safety.IDLE)
        end
        pcall(LoopInGameThreadWithDelay, FAST_MS, function() Log.guard("fast net", fast) return false end)
    else
        -- Ten times a second only here: each pass runs everything.
        S.whole = TICK_MS / 1000.0
        LoopAsync(TICK_MS, function()
            ExecuteInGameThread(body)
            return false   -- keep looping
        end)
        Log.info("tick loop: LoopAsync + ExecuteInGameThread (older UE4SS)")
    end
end

-- Every engine accessor in this mod re-resolves and is guarded, so it is safe
-- to start immediately: the first few ticks simply find nothing and retry
-- while the engine finishes booting.
start()
