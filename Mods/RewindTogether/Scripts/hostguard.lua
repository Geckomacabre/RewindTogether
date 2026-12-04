--[[
    Rewind Together - what a guest's action may not do to the host's screen

    REPORTED (3 Dec 2026, a new store - save 5, tutorials on - the host with a
    friend over the internet): "this got bugged on my screen when the friend
    opened it up on his screen", and "there is a screen effect that shows on
    my screen when the friend is in the computer, calendar, magazine or store
    editor".

    WHAT HAPPENED, read off both recordings, the host's log and the game's
    Blueprints (RetroRewind-decomp bp/):
      * The Materials List stayed on the host from host 1:47 to the end. The
        guest had the design tool (B) and clicked the floor; the host replays
        every guest click as player 0 (guestinput.lua). The pawn's trace runs
        the floor's Init Skin Flow, which asks the GameMode for the HUD
        (Wall @1303) - during a replay the never-shown stand-in copy - and
        its Show Skin UI makes the picker with SpawnObject and
        AddToViewport (UI_Player_Interface Show Skin UI @906, @1208). A
        widget with no owning player goes on the game's own viewport: the
        host's screen. The stand-in hides HUD calls, not new widgets.
      * The "Design Tool" tutorial at host 1:36. The guest put down the third
        shelf (guest 1:25-1:27). Quest_PlaceShelves is the HOST's quest (only
        the host has a GameMode); the shelf's Object Move reached it inside
        the replay, so "Check if all Shelves are place" made its popup there
        (@4113, Quest_Base Create a PopUp -> Popup_C). Popup's BeginPlay adds
        the widget to the viewport and its Set UI mode (@983-@1494) gives the
        cursor, the ESC mapping and the UI input mode to GetPlayerController
        (0) - the GUEST during a replay. So the host had a popup and no
        cursor for it (the host's recording alt-tabs at 1:41). Proof that it
        was built as the guest: it reads "Design Tool (None)" - the key is
        looked up in player 0's input subsystem (@2438-@2621), which a
        remote controller does not have - where the host's own Move Tool
        popup at 1:19 reads "(V)".
      * The store editor's screen effect. A guest's V or B is replayed as the
        pawn's own key event: Change Tool -> the GameMode's Change Tool UI
        -> UI - Change Tool UI, which toggles the store's ONE EditMode actor
        (Actor Gatherer.EditMode, @703-@1553), a PostProcess component every
        camera in the world sees, and Change Tool writes the material
        parameter collection Designable "In Design Tool" (Player_Character
        @11864/@11903, Show Skin UI @5), which is the world's too. Neither is
        the HUD, so the stand-in did not keep them off the host.
        HOW SURE: the mechanism is read off the decomp; in the recorded
        frames it is only a film grain, too faint to confirm by eye. The
        in-game check samples the EditMode actor and the parameter on the
        host while the guest uses its tools.
      * The catalogue on the host (0:46-0:53, 0:58-1:05) was the host's own:
        the host walks up and sits down both times (host 0:42-0:46,
        0:56-0:58), the guest's screen shows the host's arm at the same desk
        (guest 0:48), the host's own money and quest go 550 -> 475 -> 400 ->
        325 and 0/3 -> 3/3 one $75 shelf at a time, and the host's log has no
        "catalogue:" line - every guest order writes one (uimachines.lua).

    THE GUARD. Every piece of the game the host runs for a guest goes through
    one door, guestinput.lua's asGuest. Around it:
      * before: what the host's screen is - the widgets on its viewport, the
        tutorial popups that exist, the EditMode effect, the Designable
        parameter, the host controller's cursor, "In UI only", view target
        and the pause;
      * after: a widget the replay put on the viewport is taken off again,
        unless it is the store's own (the end of the day, saving, loading -
        STORE_WIDE); a tutorial popup the replay made is closed the way its OK
        button closes it, as the guest, so the quest chain goes on (the
        Design Tool popup's close makes the next quest, @7774 -> @4786), and
        the guest's own game shows the same popup (tutorials.lua); everything
        else is put back.
    And outside a replay (tickHost): the EditMode effect and the Designable
    parameter follow the HOST's own tool, whoever changed them - a guest's
    tool must never leave the host's store drawn in edit mode.

    The quests themselves are the store's, and the store is the host's: a
    shelf the guest buys or places counts, as a hired hand's work would. Only
    what the quest SHOWS is kept to the right screen.

    On a guest, the EditMode effect follows the guest's own tool (tickGuest):
    its game has no GameMode, so UI - Change Tool UI never reached its
    EditMode actor and the guest's store editor had no effect at all.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")

local HostGuard = {}

local MPC_PATH  = "/Game/VideoStore/core/shader/environment/MF/Designable.Designable"
local MPC_PARAM = "In Design Tool"
local KML_PATH  = "/Script/Engine.Default__KismetMaterialLibrary"
local WBL_PATH  = "/Script/UMG.Default__WidgetBlueprintLibrary"
local GS_PATH   = "/Script/Engine.Default__GameplayStatics"
local USERWIDGET_PATH = "/Script/UMG.UserWidget"

UE.knowClass("EditMode_C", "/Game/VideoStore/core/blueprint/EditMode/EditMode.EditMode_C")
UE.knowClass("Popup_C", "/Game/VideoStore/core/blueprint/popup/Popup.Popup_C")

-- The store's own screens, made by the GameMode or the end of the day
-- (bpdump callsites "WidgetBlueprintLibrary::Create" in Core_Gamemode,
-- UI_EndOfTheDay, UI_NewDay, Save): the host sees those whoever started them.
-- The conversation's are talksync.lua's to handle.
local STORE_WIDE = {
    ["Fade_Widget_C"] = true, ["UI_EndOfTheDay_C"] = true, ["UI_NewDay_C"] = true,
    ["UI_GenreUnlock_C"] = true, ["UI_VideoGame-GenreUnlock_C"] = true,
    ["UI_Statistic_Levelup_Unlock_C"] = true, ["UI_Statistic_MovieRent-Genre_C"] = true,
    ["UI_Loading_C"] = true, ["UI_Saving_C"] = true, ["UI_Player_Interface_C"] = true,
    ["UI_Talk_C"] = true, ["UI_Talk-Answer_C"] = true,
}

local OP_REMOVE = "taking a guest's widget off the host's screen"
local OP_POPUP  = "closing a tutorial popup a guest's action opened on the host"

local WATCH_EVERY = 0.25    -- s: the host's edit-mode effect against its tool

local depth = 0
local nextWatch, nextMirror = 0, 0
local stats = { windows = 0, widgets = 0, popups = 0, editMode = 0, design = 0,
                cursor = 0, uiOnly = 0, view = 0, pause = 0, watch = 0, mirror = 0,
                -- What the guard itself costs the host's frame, the guest's
                -- action not counted: the snapshot and the put-back (a widget
                -- list and a popup list each). REPORTED: host mouse jitter
                -- while a guest plays; a machine drag opens a window every
                -- 30 ms, so this is the number to read (rt.diag) first.
                costMs = 0.0, costMaxMs = 0.0 }
local toldClass = {}

--------------------------------------------------------------------------
-- Reading the host's screen
--------------------------------------------------------------------------

local function idOf(o)
    local id = nil
    pcall(function() id = o:GetAddress() end)
    if id == nil then id = UE.pathOf(o) end
    return id
end

-- An element of an out-array: UE4SS hands back references into the engine's
-- array (ue.lua, GetAllActorsOfClass), which need :get().
local function unwrap(o)
    local ok, t = pcall(function() return o:type() end)
    if ok and t == "RemoteUnrealParam" then
        local got = nil
        pcall(function() got = o:get() end)
        return got
    end
    return o
end

--- The widgets on the viewport now, by id, or nil if they cannot be listed.
--- WidgetBlueprintLibrary GetAllWidgetsOfClass(UserWidget, TopLevelOnly).
local function topWidgets()
    local lib, cls, world = UE.findObject(WBL_PATH), UE.findObject(USERWIDGET_PATH), UE.GetWorld()
    if not (lib and cls and world) then return nil end
    local out = {}
    local ok = pcall(function() lib:GetAllWidgetsOfClass(world, out, cls, true) end)
    UE.releaseOut(out)
    if not ok then return nil end
    local set = {}
    for i = 1, #out do
        local w = unwrap(out[i])
        if UE.valid(w) then
            local id = idOf(w)
            if id ~= nil then set[id] = w end
        end
    end
    return set
end

local function popups()
    local set = {}
    for _, p in ipairs(UE.findAllFresh("Popup_C") or {}) do
        if UE.alive(p) then
            local id = idOf(p)
            if id ~= nil then set[id] = p end
        end
    end
    return set
end

--- The store's EditMode actor and whether its effect is on (nil: unknown).
local function editMode()
    local em = UE.findFirst("EditMode_C")
    if not UE.alive(em) then return nil, nil end
    local pp = UE.TryGet(em, "PostProcess")
    if not UE.valid(pp) then return em, nil end
    local on = UE.TryGet(pp, "bEnabled")
    if type(on) ~= "boolean" then return em, nil end
    return em, on
end

local function setEditMode(em, on)
    if UE.TryCall(em, "Toggle EditMode", on) then return true end
    local pp = UE.TryGet(em, "PostProcess")
    return UE.valid(pp) and UE.TrySet(pp, "bEnabled", on) == true
end

local function designParam()
    local kml, mpc, world = UE.findObject(KML_PATH), UE.findObject(MPC_PATH), UE.GetWorld()
    if not (kml and mpc and world) then return nil end
    local v = nil
    pcall(function() v = kml:GetScalarParameterValue(world, mpc, FName(MPC_PARAM)) end)
    return tonumber(v)
end

local function setDesignParam(v)
    local kml, mpc, world = UE.findObject(KML_PATH), UE.findObject(MPC_PATH), UE.GetWorld()
    if not (kml and mpc and world) then return false end
    return (pcall(function() kml:SetScalarParameterValue(world, mpc, FName(MPC_PARAM), v) end))
end

local function paused()
    local gs, world = UE.findObject(GS_PATH), UE.GetWorld()
    if not (gs and world) then return nil end
    local p = nil
    pcall(function() p = gs:IsGamePaused(world) end)
    return p
end

local function viewTargetOf(pc)
    local vt = nil
    pcall(function() vt = pc:GetViewTarget() end)
    return UE.alive(vt) and vt or nil
end

local function snapshot()
    local s = { pc = UE.GetPlayerController() }
    if UE.alive(s.pc) then
        s.cursor = UE.TryGet(s.pc, "bShowMouseCursor")
        s.uiOnly = UE.TryGet(s.pc, "In UI only")
        local vt = viewTargetOf(s.pc)
        s.view = vt and idOf(vt) or nil
    end
    s.widgets = topWidgets()
    s.popups = popups()
    local _, on = editMode()
    s.editMode = on
    s.design = designParam()
    s.paused = paused()
    return s
end

--------------------------------------------------------------------------
-- Putting it back
--------------------------------------------------------------------------

local function told(what, cls)
    local key = what .. ":" .. tostring(cls)
    if toldClass[key] then return end
    toldClass[key] = true
    Log.info("host guard: a guest's action %s (%s) - kept off the host's screen", what, tostring(cls))
end

local function closePopups(pc, before)
    local closed = {}
    -- A popup's close can make the next quest, and the next quest a popup of
    -- its own: a few rounds, never a loop.
    for _ = 1, 3 do
        local now = popups()
        local any = false
        for id, p in pairs(now) do
            if not (before and before[id]) and not closed[id] then
                any = true
                closed[id] = true
                local w = UE.TryGet(p, "Popup Widget")
                -- The same popup on the guest's own screen (tutorials.lua).
                local Tut = require("tutorials")
                Tut.sendPopup(pc, p)
                Tut.handled(p)
                -- Its own OK, as the guest: Set UI mode went to the guest's
                -- controller, so the close puts that one back, and "Popup
                -- close" (the quest's next step) still fires. Not through
                -- the stand-in HUD: the next quest's tracker line belongs on
                -- the host's HUD.
                local ran = Safety.guard(OP_POPUP, function()
                    require("native").asPlayer(pc, function() p["Clicked OK_Event"](p) end)
                end)
                -- The widget at least, whatever the close did.
                if UE.valid(w) then pcall(function() w:RemoveFromParent() end) end
                if ran then
                    stats.popups = stats.popups + 1
                    told("opened a tutorial popup", UE.ClassNameOf(w) or "Popup_C")
                end
            end
        end
        if not any then break end
    end
    return closed
end

local function removeWidgets(before, popupWidgets)
    if not before then return end
    local now = topWidgets()
    if not now then return end
    for id, w in pairs(now) do
        if not before[id] and not popupWidgets[id] then
            local cls = UE.ClassNameOf(w) or "?"
            if not STORE_WIDE[cls] then
                local ran = Safety.guard(OP_REMOVE, function() w:RemoveFromParent() end)
                if ran then
                    stats.widgets = stats.widgets + 1
                    told("put a widget on the viewport", cls)
                end
            end
        end
    end
end

local function restore(s, pc)
    local popupWidgets = {}
    for id in pairs(closePopups(pc, s.popups)) do popupWidgets[id] = true end
    removeWidgets(s.widgets, popupWidgets)

    local em, on = editMode()
    if em and s.editMode ~= nil and on ~= nil and on ~= s.editMode then
        if setEditMode(em, s.editMode) then
            stats.editMode = stats.editMode + 1
            told("switched the store's edit-mode effect", s.editMode and "back on" or "off")
        end
    end
    local d = designParam()
    if s.design ~= nil and d ~= nil and d ~= s.design and setDesignParam(s.design) then
        stats.design = stats.design + 1
        told("changed the design-tool highlight", "Designable")
    end
    local host = s.pc
    if UE.alive(host) then
        if s.cursor ~= nil and UE.TryGet(host, "bShowMouseCursor") ~= s.cursor
           and UE.TrySet(host, "bShowMouseCursor", s.cursor) then
            stats.cursor = stats.cursor + 1
            told("changed the mouse cursor", "PlayerController")
        end
        if s.uiOnly ~= nil and UE.TryGet(host, "In UI only") ~= s.uiOnly
           and UE.TrySet(host, "In UI only", s.uiOnly) then
            stats.uiOnly = stats.uiOnly + 1
            told("changed the input mode", "In UI only")
        end
        local vt = viewTargetOf(host)
        if s.view ~= nil and vt and idOf(vt) ~= s.view then
            -- Back to the host's own pawn: the only view target the host's
            -- game sets outside a machine, and a machine of the host's
            -- would not have changed during a guest's replay.
            local pawn = UE.TryGet(host, "Pawn")
            if UE.alive(pawn) and idOf(pawn) == s.view then
                pcall(function() host:SetViewTargetWithBlend(pawn, 0.0, 0, 0.0, false) end)
                stats.view = stats.view + 1
                told("moved the host's camera", UE.ClassNameOf(vt))
            end
        end
    end
    local p = paused()
    if s.paused == false and p == true then
        local gs, world = UE.findObject(GS_PATH), UE.GetWorld()
        if gs and world and pcall(function() gs:SetGamePaused(world, false) end) then
            stats.pause = stats.pause + 1
            told("paused the game", "SetGamePaused")
        end
    end
end

--------------------------------------------------------------------------
-- The interface sounds a guest's action plays
--------------------------------------------------------------------------
--[[
    PlaySound2D has no listener and no place: on the host, a guest's action
    played its interface sound in the HOST's ears (3 Dec 2026 audit, F10;
    bp full-20261203): the tool switch's cues (UI_Player_Interface "UI -
    Change Tool UI" @1143 / @1488 - the stand-in HUD plays them too, a widget
    is world context enough), the store expansion's payment (StoreExpansion
    @303), the store level board's page (StoreLevel_Machine @293) and a box
    that will not go down (MovingBox Throw @4381). The guest's own game plays
    its own: its key press runs its own Change Tool, its catalogue its own
    payment (uimachines.lua).
    No engine hook (PROJECT.md). The sound asset's own volume instead: these
    few assets are set silent for the window and a little after it - a sound
    starts on the audio thread after the call returns and reads its asset's
    volume while it plays - then put back exactly. The host's own use of the
    same sound in that second is silent too; nothing else is touched. NOT
    MEASURED in the game yet: whether an asset's volume reaches a sound
    already started is the engine's, the game test listens for it.
    Not covered: a snack shelf's candy (SnackShelf @3483 plays the candy's
    own sound, a different asset for each).
]]
local MUTE = {
    "/Game/VideoStore/asset/sfx/interface/player/sfx_interface_player_editmode_Cue.sfx_interface_player_editmode_Cue",
    "/Game/VideoStore/asset/sfx/interface/player/sfx_interface_player_designmode__3__Cue.sfx_interface_player_designmode__3__Cue",
    "/Game/VideoStore/asset/sfx/machine/global/sfx_Pay_Cue.sfx_Pay_Cue",
    "/Game/VideoStore/asset/prop/letter-paper/sfx_letter-paper_manipulation_Cue.sfx_letter-paper_manipulation_Cue",
    "/Engine/EditorSounds/Notifications/CompileFailed.CompileFailed",
}
local MUTE_FOR = 1.2        -- s after the window: the longest of them is 1.18 s
local muted = {}            -- asset path -> { prop, volume } as it was
local unmuteAt = 0
local clock = os.clock      -- tests set their own

local function volumeProp(o)
    -- A SoundCue's is VolumeMultiplier, a SoundWave's Volume.
    for _, prop in ipairs({ "VolumeMultiplier", "Volume" }) do
        local v = UE.TryGet(o, prop)
        if type(v) == "number" then return prop, v end
    end
    return nil
end

local function muteSounds()
    for _, path in ipairs(MUTE) do
        if muted[path] == nil then
            local o = UE.findObject(path)          -- not loaded: not played either
            if o then
                local prop, v = volumeProp(o)
                if prop and UE.TrySet(o, prop, 0.0) then muted[path] = { prop = prop, v = v } end
            end
        end
    end
    unmuteAt = clock() + MUTE_FOR
end

local function unmuteSounds(now, force)
    if next(muted) == nil or (not force and now < unmuteAt) then return end
    for path, was in pairs(muted) do
        local o = UE.findObject(path)
        if o then UE.TrySet(o, was.prop, was.v) end
    end
    muted = {}
end

--------------------------------------------------------------------------
-- The door
--------------------------------------------------------------------------

--- Run fn (a guest window: guestinput.lua's asGuest) and put back whatever
--- it did to the host's screen. Returns what fn returns. Only the outermost
--- of nested windows looks: the inner ones' changes are the outer one's too.
function HostGuard.wrap(pc, fn)
    if depth > 0 or not UE.IsServer() then return fn() end
    depth = depth + 1
    local t0 = clock()
    local okS, s = pcall(snapshot)
    pcall(muteSounds)
    local t1 = clock()
    local r = table.pack(pcall(fn))
    depth = depth - 1
    stats.windows = stats.windows + 1
    local t2 = clock()
    if okS and s then
        local okR, err = pcall(restore, s, pc)
        if not okR then Log.debug("host guard: %s", tostring(err)) end
    end
    local ms = ((t1 - t0) + (clock() - t2)) * 1000.0
    stats.costMs = stats.costMs + ms
    if ms > stats.costMaxMs then stats.costMaxMs = ms end
    -- A tape the window put in a guest's hands while the host saves (F17).
    pcall(function() require("savecarry").afterWindow() end)
    if not r[1] then error(r[2], 0) end
    return table.unpack(r, 2, r.n)
end

--- Is a guest window open now (inside wrap)?
function HostGuard.inWindow() return depth > 0 end

--------------------------------------------------------------------------
-- The edit-mode effect follows the tool of the screen's own player
--------------------------------------------------------------------------

-- UI - Change Tool UI: the hand tool (0) switches the EditMode effect off,
-- the move, mesh and skin tools (1-3) on (@616-@1553); Change Tool writes
-- Designable 1 for 2 and 3, 0 for 0 and 1 (@11683-@11903). Only Quit Skin
-- UI writes 1 otherwise, and only from tools 2 and 3.
local function wantEditMode(tool) return tool ~= 0 end

local function follow(pawn, writeDesign)
    local tool = tonumber(UE.TryGet(pawn, "Current Tool in hand"))
    if tool == nil then return 0 end
    local fixed = 0
    local em, on = editMode()
    if em and on ~= nil and on ~= wantEditMode(tool) and setEditMode(em, wantEditMode(tool)) then
        fixed = fixed + 1
    end
    if writeDesign and (tool == 0 or tool == 1) then
        local d = designParam()
        if d ~= nil and d ~= 0 and setDesignParam(0.0) then fixed = fixed + 1 end
    end
    return fixed
end

--- Host: the store's edit-mode effect and design highlight follow the
--- host's own tool, whatever turned them (a guest's key, a replay, a path
--- that ran outside asGuest).
function HostGuard.tickHost(now)
    if depth > 0 then return end
    pcall(unmuteSounds, clock())
    if now < nextWatch then return end
    nextWatch = now + WATCH_EVERY
    local pawn = UE.GetPawn()
    if not UE.alive(pawn) then return end
    local fixed = follow(pawn, true)
    if fixed > 0 then
        stats.watch = stats.watch + fixed
        told("left the store's edit-mode effect on", "the host's tool")
    end
end

--- Guest: its own EditMode actor follows its own tool, as the host's does on
--- the host (its game has no GameMode to reach it through).
function HostGuard.tickGuest(now)
    if now < nextMirror or not UE.IsClient() then return end
    nextMirror = now + WATCH_EVERY
    local pawn = UE.GetPawn()
    if not UE.alive(pawn) then return end
    stats.mirror = stats.mirror + follow(pawn, false)
end

function HostGuard.report()
    return ("host guard: %d window(s); kept off the host: %d widget(s), %d popup(s), "
         .. "edit mode %d, highlight %d, cursor %d, input %d, camera %d, pause %d; "
         .. "followed the tool %d (host) / %d (guest); the guard's own cost %.3f ms a window "
         .. "on average, %.2f ms at most"):format(
        stats.windows, stats.widgets, stats.popups, stats.editMode, stats.design, stats.cursor,
        stats.uiOnly, stats.view, stats.pause, stats.watch, stats.mirror,
        stats.windows > 0 and stats.costMs / stats.windows or 0.0, stats.costMaxMs)
end

function HostGuard._stats() return stats end

function HostGuard.reset()
    pcall(unmuteSounds, 0, true)
    depth, nextWatch, nextMirror = 0, 0, 0
end

HostGuard._muted = function() return muted end      -- tests
HostGuard._setClock = function(fn) clock = fn or os.clock end

function HostGuard.init()
    -- The popup's words go to the guest as the popup itself (tutorials.lua).
end

return HostGuard
