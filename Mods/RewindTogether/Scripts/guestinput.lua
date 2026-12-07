--[[
    Rewind Together - a guest's hands

    THE PROBLEM

    Only the host has authority, and this game's Blueprints have no server
    RPCs: a guest pressing a button runs the Blueprint on their own machine
    and the host never hears of it. Picking up a tape, stocking a shelf,
    ringing up a customer - none of it reaches the store everyone shares.

    WHAT THE GAME ACTUALLY DOES ON A PRESS (read off its Blueprints in 1.7.0,
    RetroRewind-decomp\bp\Player_Character.txt):

      RMB  (Secondary-Trigger, Started, event _23) -> Trace from Camera for
           Interaction: a box trace from the pawn's own Camera component, then
           the Interaction interface on whatever it hits. This is "use / pick up".
      LMB  (Main-Trigger, Started, _20) -> per tool in hand: the hand tool
           traces for physics (or, holding something, for interaction - place
           it); the move / skin / mesh tools run their own traces.
      E    (Use, _1) -> back to the hand tool.   V / B -> move / skin tool.
      K    (Sell, _0) -> sell what is in hand.

    WHAT THIS DOES

    The guest's client sends WHICH action and EXACTLY where its camera was
    (six numbers, over the engine RPC rpcchan.lua already borrows). The host
    puts the guest's server-side camera at that view and fires the same input
    event on the guest's own pawn - so `self` in all that Blueprint is the
    guest, items land in the GUEST's hands, and every result replicates to
    everyone the normal way.

    That leaves "the player" as the game finds it - GetPlayerController(0)
    and friends, which on a listen server always answer "the host". The
    native helper (native.lua) makes them answer "this guest" for exactly the
    duration of the call.

    The guest's own client still runs the press locally as well. That cannot
    be suppressed from here, and mostly it agrees with what the host then
    replicates. Where it does not, the host wins.
]]

local Log    = require("log")
local UE     = require("ue")
local Chan   = require("rpcchan")
local Native = require("native")
local Input  = require("input")
local SkinSync = require("skinsync")
local Hud    = require("hud")
local Replication = require("replication")
local TalkSync = require("talksync")

local GuestInput = {}

-- Code -> what the guest pressed and the event that handles it on the pawn.
local ACTIONS = {
    [1] = { key = "LeftMouseButton",  label = "primary (LMB)",
            event = "InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_20",
            endEvent = "InpActEvt_Input_Main-Trigger_K2Node_EnhancedInputActionEvent_21" },
    [2] = { key = "RightMouseButton", label = "use / pick up (RMB)",
            event = "InpActEvt_Input_Secondary-Trigger_K2Node_EnhancedInputActionEvent_23",
            endEvent = "InpActEvt_Input_Secondary-Trigger_K2Node_EnhancedInputActionEvent_24" },
    [3] = { key = "E", label = "hand tool (E)",
            event = "InpActEvt_Input_Use_K2Node_EnhancedInputActionEvent_1" },
    [4] = { key = "V", label = "move tool (V)",
            event = "InpActEvt_Input_Tool-Move_K2Node_EnhancedInputActionEvent_2" },
    [5] = { key = "B", label = "skin tool (B)",
            event = "InpActEvt_Input_Tool-Skin_K2Node_EnhancedInputActionEvent_3" },
    [6] = { key = "K", label = "sell (K)",
            event = "InpActEvt_Input_Sell_K2Node_EnhancedInputActionEvent_0" },
    -- Not a key of ours: the guest's own game left the till (its W is the
    -- machine's input binding, not the pawn's). Sent from tickGuest.
    [7] = { label = "leave the till", special = "leaveTill" },
    -- Not a key either: what the guest picked in the skin picker. The six
    -- floats carry the object's place, the tool and the choice.
    [8] = { label = "choose a skin", special = "skinChoice" },
    -- Space closes the cash drawer - the CheckOut's own input binding, like
    -- the till's W. Space is also jump, so it is only sent from the till.
    [9] = { key = "SpaceBar", label = "close the drawer (Space)", special = "closeDrawer",
            onlyAtTill = true },
    -- Not a key: the guest turned the furniture it carries (the mouse wheel
    -- turns the guest's own placement preview, build mode below). The six
    -- floats carry the new rotation.
    [10] = { label = "turn the furniture", special = "rotateGhost" },
    -- Not a key: the answer the guest clicked in a conversation (talksync.lua).
    -- Pitch carries the answer type.
    [11] = { label = "answer a conversation", special = "talkAnswer" },
    -- Not a key: "Back to the store" in the pause menu (pausemenu.lua). The
    -- host puts the guest beside the host, as rt.bring does.
    [12] = { label = "back to the store", special = "backToStore" },
    -- Not a key: the office computer (computer.lua) - "send me its pages", or
    -- an order. The three location floats carry what and which.
    [13] = { label = "the office computer", special = "computer" },
    -- Not keys: a guest at one of the store's machines (machines.lua) - sat
    -- down or got up (the machine's place; Pitch 1 / 0), the left button let
    -- go, and the camera while it is held (a drag).
    [14] = { label = "sit at a machine", special = "machine" },
    [15] = { label = "let go of the left button", special = "release" },
    [16] = { label = "drag", special = "drag" },
    -- Not keys: the concession machines, worked on the guest's own screen
    -- (concessions.lua) - the popcorn level as the guest's game has it (Yaw =
    -- level x 100), and "my game gave me a product" (Yaw = which and how
    -- full, Pitch = its flavour).
    [17] = { label = "the popcorn level", special = "concFill" },
    [18] = { label = "a product made", special = "concGive" },
    -- Not keys: the store's screen machines (uimachines.lua) - the ad the
    -- guest put on the sidewalk sign (X), a room bought on the expansion map
    -- (X = its ID) and a catalogue order (X = product or station, Y = which,
    -- Z = the price in pennies); the last two numbered in Pitch.
    [19] = { label = "the sidewalk sign's ad", special = "sidewalkAd" },
    [20] = { label = "a room on the expansion map", special = "expansionRoom" },
    [21] = { label = "a catalogue order", special = "catalogueOrder" },
    -- Not keys either: a click in the staff book (staffbook.lua: X hire, fire
    -- or a job, Y the card's place in its list, Z its pay) and a calendar
    -- reward claimed (calendar.lua: X the achievement); numbered in Pitch.
    [22] = { label = "the staff book", special = "staffBook" },
    [23] = { label = "a calendar reward", special = "calendarClaim" },
    -- And the guest's own repair desk has mended the tape in its hand
    -- (repairs.lua); numbered in Pitch.
    [24] = { label = "a repair finished", special = "repairDone" },
    -- Not a key: the mouse wheel through the stack of tapes in hand
    -- (carrysync.lua). Yaw carries how many turns so far.
    [25] = { label = "scroll the stack (mouse wheel)", special = "scrollStack" },
    -- Not a key: the popcorn level CHANGED on the guest's screen (concessions.lua,
    -- since 1.9.6: Yaw = 100 + change x 100). The host adds it to its own
    -- level, so two players' scoops add up (F19). 17 stays for an older guest.
    [26] = { label = "the popcorn level changed", special = "concDelta" },
    -- Not a key: a button of the end-of-day summary clicked on the guest's
    -- screen (dayend.lua: X which, Y the page it was on).
    [27] = { label = "a button of the end-of-day summary", special = "dayButton" },
    -- Not a key: the guest's own game went into checkout mode at the
    -- register (since 1.9.9; sent from tickGuest, as 7 is when it leaves).
    [28] = { label = "at the till", special = "atTill" },
}

-- Machines whose clicks stay on the guest's screen although they are worked
-- by looking around them: the guest's own game runs them, the host makes the
-- results real (concessions.lua says why).
local LOCAL_PLAY = { PopcornMachine_C = true, SlushMachine_C = true, CottonCandyMachine_C = true }

local cfg = nil
local stats = { sent = 0, replayed = 0, failed = 0, redirected = 0, toolFixes = 0 }
-- A skin chosen and the turn of a carried piece of furniture are the newest
-- value of something: an older one heard late is dropped (rpcchan.lua).
Chan.newestOnly(8, 10)
local announced = false
local warnedNoNative = false
local lastLocalPress = -1e9   -- guest: when this player last pressed one of ours
local tillUser = nil          -- host: the guest controller at the till (the till, below)
local freeTill                -- host: let go of it (defined with the till)
local sendDrawer              -- host: the cash drawer, to the guests (defined with the till)
local sendBill                -- host: the register's screen, to the guests (defined with the till)
local sendGhost               -- host: a guest's placement preview, to that guest (build mode, below)
local rotateGhost             -- host: a guest turned the furniture it carries (build mode, below)
local hintsClearAt = nil      -- host: when to wipe the till's hints off the host's HUD
-- REPORTED (live test, 16 Oct 2026, the guest's recording): ringing customers
-- up felt "super laggy" - a tape scanned, and the register's screen on the
-- guest still showed the desktop, then went dark, and the bill came about two
-- seconds later. The host looked at its screen every 0.5 s and its drawer every
-- 0.2 s, on top of a tick each way and the internet. For a while after each
-- press at the till, both are looked at every tick (and sent when changed).
local TILL_BURST = 2.0        -- s after a press at the till
local tillBurstUntil = 0      -- host

--- The till's hints ("W leave the register", the drawer's) are drawn on the
--- GameMode's one HUD - the host's - by steps that run after a guest's action
--- has returned: the drawer's open and close animations finish a moment
--- later on the host (CheckOut "Timeline Checkout Money Animation"). MEASURED:
--- the host's HUD kept "LEAVE THE REGISTER" after a guest's till session.
--- The setter itself cannot be called from Lua here (an array out-parameter
--- before another parameter); the host pawn's own Init Cursor and Interface
--- clears the box the game's way (protected hints included, @14452), and the
--- host's own look-at puts back whatever the host really looks at.
---
--- Only with the hand tool in the host's hand: Init Cursor and Interface ends
--- in Change Tool(0) (Player_Character @14500), which would take the host's
--- move or design tool away - and its edit-mode effect - because a guest sat
--- down somewhere.
local function clearHostHints()
    local pawn = UE.GetPawn()
    if not UE.alive(pawn) then return end
    local tool = UE.TryGet(pawn, "Current Tool in hand")
    if tool ~= nil and tool ~= 0 then return end
    UE.TryCall(pawn, "Init Cursor and Interface")
end

--------------------------------------------------------------------------
-- Guest: notice a press, send it with the camera
--------------------------------------------------------------------------

--[[
    THE SKIN AND MESH TOOLS on a guest (B, then a click on a wall or a
    shelf). The click runs the pawn's own trace, which calls the object's
    Init Mesh Flow / Init Skin Flow, which asks GetGameMode for the HUD to
    open the picker on (bp/Wall.txt @1303, @2140). A guest has no GameMode:
    the picker never opened, on either screen (the host's replay hides the
    host's HUD from the game on purpose). The HUD stand-in (hud.lua) answers
    exactly that question, but only for the HUD library's own frames - so
    for the length of one call it answers the object's class instead, and the
    pawn's trace is run again under it. The picker opens on the guest's
    screen; what the guest picks goes to the host (tickGuest, action 8).
]]
local flowClassFor = {}   -- object class path -> path of the class whose graph has its skin flows

local function classPath(cls)
    local full = nil
    pcall(function() full = cls:GetFullName() end)
    return type(full) == "string" and full:match("^%S+%s+(.+)$") or nil
end

local function flowClass(actor)
    local cls = nil
    pcall(function() cls = actor:GetClass() end)
    local start = classPath(cls)
    if start and flowClassFor[start] then return UE.findObject(flowClassFor[start]) end
    for _ = 1, 16 do
        local path = classPath(cls)
        if not path then return nil end
        if UE.valid(StaticFindObject(path .. ":Init Skin Flow")) then
            if start then flowClassFor[start] = path end
            return cls
        end
        local up = nil
        pcall(function() up = cls:GetSuperStruct() end)
        cls = up
    end
    return nil
end

--[[
    A SHELF'S MODEL LIST ON A GUEST. REPORTED (Nexus, 4 Dec 2026): "In the
    design tool, the color and signage of a shelf can be adjusted, but the
    design itself cannot be changed." Shelve_C "Init Mesh Flow" (bp
    full-20261203 @6114) starts with Cast<Core_Gamemode_C>(GetGameMode) - null
    on a guest, so it stops there and its model list (Generate Skin UI(...,
    2), @6364) never opens; the colour list does (Init Skin Flow has no such
    cast, and the stand-in answers its UI_Interface_C). So the flow is entered
    past that cast, at @6268 - a jump target of its own (L6268: GetGameMode ->
    UI_Interface_C -> Generate Skin UI(true, List of Mesh Thumbnail, ..., self,
    2)) - inside the stand-in, BEFORE the pawn's trace: the HUD's Show Skin UI
    makes the model list only while no colour list is up. A pick goes to the
    host as before (action 8, skinsync.lua: Set new Mesh for tool 2).
    The offset is this game build's (26584658); Config.GuestModelList = false
    turns it off.
]]
local SHELVE_C        = "/Game/VideoStore/asset/prop/shelve/Shelve.Shelve_C"
local SHELVE_MODELS   = 6268
GuestInput._modelLists = 0

function GuestInput._openModelList(target, library)
    if cfg and cfg.GuestModelList == false then return false end
    if classPath(library) ~= SHELVE_C then return false end
    local out = {}
    pcall(function() target["Can I change Mesh?"](target, out) end)
    local can = out["Enter Mesh Change Mode"]
    UE.releaseOut(out)
    if can == false then return false end
    local ok = pcall(function() target["ExecuteUbergraph_Shelve"](target, SHELVE_MODELS) end)
    if ok then GuestInput._modelLists = GuestInput._modelLists + 1 end
    return ok
end

local function openSkinPicker()
    local pawn = UE.GetPawn()
    if not UE.alive(pawn) then return end
    local tool = UE.TryGet(pawn, "Current Tool in hand")
    if tool ~= 2 and tool ~= 3 then return end
    local target = UE.TryGet(pawn, "ref Object Look At")
    if not (UE.alive(target) and UE.valid(UE.TryGet(target, "AC_MeshSkin"))) then return end
    local library = flowClass(target)
    if not library then return end
    local trace = tool == 2 and "Trace from Camera for Mesh Tool" or "Trace from Camera for Skin Tool"
    local reach = (tonumber(UE.TryGet(pawn, "Skin Tool Trace - Distance")) or 400) + 50
    -- A sign's, poster's or shelf title's editor: its Init Mesh Flow cannot
    -- open it on a guest (storeedits.lua), so it is opened after the trace.
    local StoreEdits = require("storeedits")
    local before = StoreEdits.beforeTrace()
    -- The model list opens while no list is up: a fresh picker, or the one
    -- emptied by a model pick (_pickerWatch, below).
    local w = Hud.find()
    local listUp = w ~= nil and (UE.valid(UE.TryGet(w, "Mesh UI")) or UE.valid(UE.TryGet(w, "Material UI")))
    if Hud.withStandInFor(library, function()
        if tool == 2 and not listUp then GuestInput._openModelList(target, library) end
        local accepted = {}
        pawn[trace](pawn, { X = 1.0, Y = 2.0, Z = 2.0 }, reach, 0, accepted)
        UE.releaseOut(accepted)
    end) then
        Log.debug("skin picker opened for %s", UE.ClassNameOf(target))
        StoreEdits.afterTrace(before)
    end
end

-- A press the game's own input event has sent already (onOwnEvent, below):
-- the key poll finds the same press a frame or two later.
local hookSent = {}          -- action code -> os.clock() it was sent at
local HOOK_COVERS = 0.25     -- s

local function onPress(code, fromEvent)
    if not UE.IsClient() then return end
    if cfg and cfg.ForwardGuestInteractions == false then return end
    -- Typing in a sign's or poster's editor (storeedits.lua): the letters
    -- are text, not E, V or B for the host to replay.
    if require("storeedits").editing() then return end
    if not fromEvent and hookSent[code] and (os.clock() - hookSent[code]) < HOOK_COVERS then
        hookSent[code] = nil                              -- one polled edge per press
        if code == 1 then openSkinPicker() end
        return
    end
    -- A conversation is up (talksync.lua): the mouse is answering it.
    if TalkSync.guestTalking() then return end
    -- Sitting at a machine (the computer, the catalogue...): the mouse is
    -- working its screen, here. MEASURED: each click on the office computer's
    -- tabs also went to the host as "primary", where the guest's character is
    -- not at the machine and would have used whatever the camera faced.
    -- (The accessor: machineIn is declared further down this file.) Only a
    -- machine worked with the mouse pointer, though: at the return desk, the
    -- popcorn machine and the rest every click is the pawn's own trace, and
    -- those machines' contents are on the host (machines.lua).
    if GuestInput.atScreenMachine() then return end
    -- The till's own customer profile screen (game build 26584658): the
    -- mouse is on this game's copy of it, like a screen machine's. Clicks
    -- only: leaving the till (7, sent from tickGuest) must still reach the host.
    if (code == 1 or code == 2) and GuestInput.tillScreenOpen() then return end
    local pc = UE.GetPlayerController()
    if not UE.alive(pc) or not UE.valid(UE.GetPawn()) then return end
    -- A click on a screen machine opens this game's own copy (see
    -- CLICK_THROUGH below), so it is not the host's either. The host's own
    -- check can miss it: with something in hand its look-at is where that
    -- would be put down, not the machine. MEASURED (16 Oct 2026): a guest
    -- carrying a broken tape clicked the repair desk; its own desk took the
    -- tape, and on the host the replayed click put it down on the floor.
    if (code == 1 or code == 2) and GuestInput._screenMachine(UE.TryGet(UE.GetPawn(), "ref Object Look At")) then
        return
    end
    -- Where it was aimed from. With the game's own event: the pawn's Camera
    -- component, which is what its trace starts at (Trace from Camera for
    -- Interaction). From the key poll, a frame or two later: the view by now.
    local loc, rot = nil, nil
    if fromEvent then
        local cam = UE.TryGet(UE.GetPawn(), "Camera")
        if UE.valid(cam) then
            pcall(function()
                loc = UE.vec(cam:K2_GetComponentLocation())
                rot = UE.rot(cam:K2_GetComponentRotation())
            end)
        end
    end
    if not (loc and rot) then
        local cm = UE.TryGet(pc, "PlayerCameraManager")
        if not UE.valid(cm) then return end
        pcall(function()
            loc = UE.vec(cm:GetCameraLocation())
            rot = UE.rot(cm:GetCameraRotation())
        end)
    end
    if not (loc and rot) then return end
    lastLocalPress = os.clock()
    -- carrysync.lua waits for the host's answer to this before correcting hands.
    require("carrysync").pressed()
    if Chan.sendAction(code, loc, rot) > 0 then
        stats.sent = stats.sent + 1
        if code == 1 or code == 2 then require("carrysync").sent(Chan.lastActionSeq()) end
        Log.debug("sent %s to the host", ACTIONS[code].label)
    end
    if fromEvent then
        -- The skin picker opens from the poll's turn (it calls back into the
        -- pawn's Blueprint, which is still inside this very event).
        hookSent[code] = os.clock()
        stats.fromEvent = (stats.fromEvent or 0) + 1
        return
    end
    stats.fromPoll = (stats.fromPoll or 0) + 1
    if code == 1 then openSkinPicker() end
end

--[[
    THE CLICK ITSELF. Keys are polled (input.lua), 30 times a second at best,
    and the poll finds a press a frame or two after the game has acted on it.
    So the view sent to the host was the view by then - a guest who clicks
    while still turning was replayed a little further round, and shelf slots
    are 18 cm apart - and a click shorter than the gap between two polls (a
    gap as long as the longest frame in it) was never sent at all: the guest's
    own game took the tape, the host never heard of it, and a second later the
    tape was put back (carrysync.lua).

    The game's own input events are Blueprint functions, and a hook on one
    runs on the game thread, with the press. Each press is sent from there,
    aimed from the pawn's Camera as it stood for the game's own trace. The
    key poll stays for what has no event of the pawn's (Space at the till) and
    for wherever these hooks cannot be made, and skips a press already sent.
]]
local EVENT_CLASS = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:"
local EVENT_OP    = "taking a guest's presses from the game's own input events (guest)"
local eventHooked, nextEventHook = {}, 0

--[[
    ONE PRESS, ONE SEND. MEASURED (17 Nov 2026, the first real mouse on this
    hook): the game fires these "Started" events on every frame the button is
    down - 10 to 16 times for one click of about 100 ms - and its own handlers
    cope with that. Sent each time, one click reached the host as two to four
    presses 40 ms apart (rpcchan merges closer ones): the first put a tape on
    the counter, the next ones went on to whatever was under the aim by then
    - they shut a paying customer's cash drawer before any change was counted.

    So a firing is a press only when the frame before it had none: frames are
    counted by the engine (GetFrameCount), and a button let go and pressed
    again misses at least one. Without the counter, by time.
]]
local fired = {}             -- action code -> { frame, at } of its event's last firing

local SAME_FRAME_S = 0.002  -- s: firings this close are the same frame's (its three sibling events)

--[[
    ONE CLICK WAS SIX PRESSES (MEASURED LIVE, 1.9.7 integration, 4 Dec 2026):
    one real click from the guest window - down, 90 ms, up - on the open
    front door at closing time was replayed on the host six times: closed,
    reopened, ... and the day did not end. Six frames of a 90 ms click.
    (Not 1.9.6's: its frame rule below made that click one press; its "can't
    close the door" report was the guest's door never bound - doors.lua.)

    The cause: 1.9.7 counted a firing as a new press whenever the button's
    Completed event (_21, "let go") had fired since the last press. The dump
    names _20 Started and _21 Completed, but these hooks do not keep the
    action's events apart - MEASURED in November, the "Started" hook fires on
    EVERY frame the button is down - and the let-go hook fired with them: a
    "let go" every frame, so every frame was a new press, each with its own
    number, and the host rightly acted on each.

    So the let-go event decides nothing any more (it is counted, for rt.diag:
    `letGo`, so a live run shows how often it really fires). A firing is a
    new press only when the button was seen up in between, by the engine's
    own frame count: a frame with no firing at all (a held button fires every
    frame). Without a frame counter, RELEASE_GAP with no firing. The quickest
    clicks the frame count can tell apart are down, up, down in three frames
    - and the cost of the rule's one blind spot (a click the very frame after
    a let-go, at a low frame rate, merged with the one before) is a lost
    click, never a doubled one. 1.9.6 used the same frame rule.
]]
local endHooked = {}         -- action code -> true once its Completed is hooked (diagnostics only)
local RELEASE_GAP = 0.25     -- s without a firing: the button was let go (no frame counter only)

local function onRelease(code, ctx)
    -- Diagnostics only (see ONE CLICK WAS SIX PRESSES): never a press, never
    -- sent, never replayed - a let-go must not reach the host's Interaction.
    stats.letGo = (stats.letGo or 0) + 1
end

local function newPress(code)
    local now = os.clock()
    local last = fired[code]
    -- A button's events fire one after another in the same frame: the
    -- second and third cost a clock read and nothing of the engine's. (Not a
    -- longer wait than that: a press is told from a held button by FRAMES, and
    -- a frame that takes long while a button is down must stay the same press.)
    if last and now - last.at <= SAME_FRAME_S then return false end
    local frame = nil
    local ksl = UE.GetKismetSystemLibrary()
    if UE.valid(ksl) then pcall(function() frame = tonumber(ksl:GetFrameCount()) end) end
    fired[code] = { frame = frame, at = now }
    if not last then return true end
    -- Same frame (a sibling event after a long first one): the same press.
    if frame and last.frame then return frame - last.frame > 1 end
    return now - last.at > RELEASE_GAP
end

local function onOwnEvent(code, ctx)
    if not newPress(code) then return end
    if not UE.IsClient() then return end
    local pawn = nil
    pcall(function() pawn = ctx:get() end)
    if not (UE.valid(pawn) and UE.sameObject(pawn, UE.GetPawn())) then return end
    onPress(code, true)
end

local function hookEvents()
    for code, a in pairs(ACTIONS) do
        if a.event then
            local path = EVENT_CLASS .. a.event
            local f = StaticFindObject(path)
            local addr = nil
            if UE.valid(f) then pcall(function() addr = f:GetAddress() end) end
            if addr and eventHooked[path] ~= addr then
                local ok = pcall(function()
                    RegisterHook(path, function(ctx)
                        Log.guard("a guest's press (the game's own event)", onOwnEvent, code, ctx)
                    end)
                end)
                if ok then
                    eventHooked[path] = addr
                    Log.debug("guest actions: %s taken from the game's own input event", a.label)
                end
            end
            -- Its let-go (see "LET GO IN BETWEEN").
            if a.endEvent then
                local endPath = EVENT_CLASS .. a.endEvent
                local ef = StaticFindObject(endPath)
                local eaddr = nil
                if UE.valid(ef) then pcall(function() eaddr = ef:GetAddress() end) end
                if eaddr and eventHooked[endPath] ~= eaddr then
                    local ok = pcall(function()
                        RegisterHook(endPath, function(ctx)
                            Log.guard("a guest's let-go (the game's own event)", onRelease, code, ctx)
                        end)
                    end)
                    if ok then
                        eventHooked[endPath] = eaddr
                        endHooked[code] = true
                    end
                end
            end
        end
    end
end

--- Bind the game's own keys. Polled on the game thread (input.lua); the
--- game reads the same keys itself, which is the point - one press, both.
function GuestInput.bindKeys()
    for code, a in pairs(ACTIONS) do
        if a.key then
            -- Letting go of the left button ends a drag at a machine.
            local onUp = nil
            if code == 1 then onUp = function() require("machines").released() end end
            Input.bind(a.key, "guest " .. a.label, function()
                if a.onlyAtTill and not GuestInput.atTill() then return end
                onPress(code)
            end, onUp)
        end
    end
end

--------------------------------------------------------------------------
-- Host: replay it on the guest's pawn
--------------------------------------------------------------------------

local tickStopped = {}
local toolSent = {}        -- guest controller name -> { tool, at }
local TOOL_RESEND = 2.0

--- A guest's placement preview is the GhostMesh actor of the guest's pawn ON
--- THE HOST - the one MovingBox Pickup sets up and Throw reads the placement
--- from. Left alone it drew a red standee and an arrow on the HOST's screen
--- wherever the guest was aiming (measured). Hidden as an actor: the
--- placement test reads the GhostMesh component's own bHiddenInGame
--- (bp/GhostMesh.txt @0), which this leaves alone. The NavCollisionZone child
--- actor is the hazard-stripe blocker that comes with it.
local function hideGhost(pawn)
    local ghost = UE.TryGet(pawn, "Ghost")
    if not UE.alive(ghost) then return end
    if UE.TryGet(ghost, "bHidden") ~= true then
        pcall(function() ghost:SetActorHiddenInGame(true) end)
    end
    -- A property: UChildActorComponent has no reflected GetChildActor (header dump).
    local child = UE.TryGet(UE.TryGet(ghost, "NavCollisionZone"), "ChildActor")
    if UE.alive(child) and UE.TryGet(child, "bHidden") ~= true then
        pcall(function() child:SetActorHiddenInGame(true) end)
    end
end

--- Which tool a guest holds is decided on the host: placing or selling a box
--- puts the guest's pawn back on the hand tool there (MovingBox Throw @3325,
--- @3932). The guest's own copy never hears of it - "Current Tool in hand"
--- is not replicated - and kept showing the move tool (measured). Each
--- guest is told its own tool; the guest adopts it (onMe below).
---
--- The same message says whether the host holds the till for this guest.
--- MEASURED: the host put a guest at the register while the guest's own
--- game did not follow - a customer queuing between the guest and the
--- register took the guest's own click, while the host's entry (below, the
--- till) went by where the guest stood and looked. The guest's game follows
--- the host's word either way (onMe).
local function sendTool(pc, pawn, now)
    local tool = UE.TryGet(pawn, "Current Tool in hand")
    if type(tool) ~= "number" then return end
    local key = pc:GetFullName()
    local till = (tillUser == key) and 1 or 0
    local last = toolSent[key]
    if last and last.tool == tool and last.till == till and (now - last.at) < TOOL_RESEND then return end
    if Chan.sendTo(pc, "me", { tool = tostring(tool), till = tostring(till) }) then
        toolSent[key] = { tool = tool, till = till, at = now }
    end
end

--[[
    WHAT A GUEST WAS CARRYING WHEN IT LEFT

    MEASURED (lag test, 15 Oct 2026): a guest left holding a tape, and the tape
    stayed where the guest's hand had been - in mid-air at chest height in the
    street. The pawn is destroyed with the tape still attached to it, and
    destroying a parent only detaches its children. The stack works the same
    way: "Objects Inventory" items hang on the pawn's inventory socket
    (Player_Character.txt @18168).

    So the host notes, about once a second, what each guest pawn carries; when
    a pawn it noted is gone, whatever it carried that is still about and still
    attached to nothing gets what the game's Throw does without a player
    (PickupActor.txt EVENT Throw @1363): out of the hand, physics on. It falls
    to the floor where the guest stood. Boxes have the same Toggle Simulate
    Physic (MovingBox.txt).
]]
local HELD_EVERY = 1.0
local heldNext = 0
local held = {}              -- guest pawn full name -> { item path, ... }

local function carriedBy(pawn)
    local out = {}
    local function add(a)
        if UE.alive(a) and UE.sameObject(a:GetAttachParentActor(), pawn) then
            out[#out + 1] = UE.pathOf(a)
        end
    end
    pcall(add, UE.TryGet(pawn, "Object Hold"))
    local stack = UE.TryGet(pawn, "Objects Inventory")
    if stack then
        pcall(function() stack:ForEach(function(_, e) pcall(add, e:get()) end) end)
    end
    return out
end

local function dropCarried(items)
    local n = 0
    for _, path in ipairs(items) do
        local item = UE.findObject(path)
        -- Attached to something again (a shelf, someone's hand): not ours to drop.
        if UE.alive(item) and not UE.valid(item:GetAttachParentActor()) then
            pcall(function() item["Toggle Currently in Hand"](item, false) end)
            if pcall(function() item["Toggle Simulate Physic"](item, true) end) then n = n + 1 end
        end
    end
    return n
end

--- The host runs every guest pawn's Blueprint tick too, and that tick is a
--- look-at trace that calls PlayerIsLookingAt on whatever the GUEST's camera
--- points at - highlighting it, on the host's screen, and fighting the
--- host's own look-at. The game never checks IsLocallyControlled anywhere
--- (Player_Character.txt has no such call). A replay runs Look At Test
--- itself when it needs it.
function GuestInput.tickHost()
    if not UE.IsServer() then return end
    local now = os.clock()
    local tillUserHere = false
    local noteHeld = now >= heldNext
    local pawnsHere = {}
    if noteHeld then heldNext = now + HELD_EVERY end
    for _, pc in ipairs(UE.GetAllPlayerControllers()) do
        if UE.alive(pc) and not UE.IsLocalController(pc) then
            if tillUser and pc:GetFullName() == tillUser then tillUserHere = true end
            local pawn = UE.TryGet(pc, "Pawn")
            if UE.alive(pawn) and UE.ClassNameOf(pawn) == "Player_Character_C" then
                local key = pawn:GetFullName()
                pawnsHere[key] = true
                if noteHeld then held[key] = carriedBy(pawn) end
                if not tickStopped[key] then
                    tickStopped[key] = true
                    pcall(function() pawn:SetActorTickEnabled(false) end)
                end
                hideGhost(pawn)
                sendTool(pc, pawn, now)
                sendGhost(pc, pawn, now)
            end
        end
    end
    -- A guest who left the game while ringing up customers.
    if tillUser and not tillUserHere then freeTill() end
    -- A guest who left the game carrying things.
    for key, items in pairs(held) do
        if not pawnsHere[key] then
            held[key] = nil
            if #items > 0 then
                Log.info("a guest left carrying %d thing(s) - %d put down where they stood",
                         #items, dropCarried(items))
            end
        end
    end
    sendDrawer(now)
    sendBill(now)
    Log.guard("machines (host)", require("machines").tickHost, now)
    require("guesterrors").tick()       -- a refusal by the host's game reaches its guest
end

--- Host, from main.lua's fast loop: in the seconds after a guest's press at
--- the till, the drawer and the register's screen go out as soon as they
--- change, not on the next 10 Hz tick. REPORTED (16 Nov 2026, a friend over
--- the Steam relay): scanning at the till "super slow and choppy" - each scan
--- waited for a tick here, then for one on the guest, on top of the internet.
function GuestInput.fastHost(now)
    if not UE.IsServer() or now >= tillBurstUntil then return end
    sendDrawer(now)
    sendBill(now)
end

--- Is the till's burst on (main.lua: worth a fast pass even with nothing queued)?
function GuestInput.tillBurst() return os.clock() < tillBurstUntil end

local TILL_NEAR = 500.0     -- cm (XY) from the register a player at it can be

--- XY distance from a pawn to the register, or nil.
local function tillDistance(machine, pawn)
    local a, p = nil, nil
    pcall(function() a = UE.vec(machine:K2_GetActorLocation()) end)
    pcall(function() p = UE.vec(pawn:K2_GetActorLocation()) end)
    if not (a and p) then return nil end
    local dx, dy = a.X - p.X, a.Y - p.Y
    return math.sqrt(dx * dx + dy * dy)
end
GuestInput._tillDistance = tillDistance

--- Guest: tell the host this game went on (28) or off (7) the register.
--- Not through onPress: its filters are for clicks. READ OFF THE CODE (6 Dec
--- 2026, looking into the register report at guestAtTill), not seen: a 7
--- sent while a customer's conversation was up (TalkSync) was dropped, the
--- host kept the guest on its register, and its next till=1 would pull the
--- guest's camera back in.
local function sendTill(code)
    if cfg and cfg.ForwardGuestInteractions == false then return false end
    local pc = UE.GetPlayerController()
    if not UE.alive(pc) then return false end
    local loc, rot = nil, nil
    local cm = UE.TryGet(pc, "PlayerCameraManager")
    if UE.valid(cm) then
        pcall(function()
            loc = UE.vec(cm:GetCameraLocation())
            rot = UE.rot(cm:GetCameraRotation())
        end)
    end
    lastLocalPress = os.clock()
    return Chan.sendAction(code, loc or { X = 0, Y = 0, Z = 0 },
                           rot or { Pitch = 0, Yaw = 0, Roll = 0 }) > 0
end
GuestInput._sendTill = sendTill

local tillRefusedAt = -1e9

--- Guest: the host says which tool this player's pawn holds there. Not in
--- the second after a press of our own: that answer may predate it.
local function onMe(fields)
    if not UE.IsClient() then return end
    local tool = tonumber(fields.tool)
    if not tool or (os.clock() - lastLocalPress) < 1.0 then return end
    local pawn = UE.GetPawn()
    if not UE.alive(pawn) then return end
    local mine = UE.TryGet(pawn, "Current Tool in hand")
    if type(mine) == "number" and mine ~= tool then
        -- The pawn's own event: the tool, the toolbar (where a HUD can be
        -- reached) and the design-mode material parameter, as on a key press.
        if UE.TryCall(pawn, "Change Tool", tool) then stats.toolFixes = stats.toolFixes + 1 end
    end
    -- The till: this game's own register follows the host's (sendTool). The
    -- register's own event, so the camera glides and W / Space are bound
    -- here exactly as when this player clicks it.
    local till = fields.till
    local m = UE.findFirst("MembershipMachine_C")
    if (till == "1" or till == "0") and UE.alive(m)
       and UE.TryGet(m, "Player is currently moving") ~= true then
        local on = UE.TryGet(m, "Player In Checkout Mode") == true
        local d = (till == "1" and not on) and tillDistance(m, pawn) or nil
        if till == "1" and not on and (GuestInput.inMachine() or not d or d > TILL_NEAR) then
            -- Never pulled to the register from somewhere else (REPORTED 6
            -- Dec 2026, see guestAtTill): the host is told this player is
            -- not at it, and lets it go.
            if os.clock() - tillRefusedAt >= 2.0 then
                tillRefusedAt = os.clock()
                Log.info("till: the host had this player at the register, %s away - told it no",
                         d and ("%.0f cm"):format(d) or (GuestInput.inMachine() and "at a machine" or "?"))
                sendTill(7)
            end
        elseif till == "1" and not on then
            UE.TryCall(m, "Toggle Checkout Mode", true)
        elseif till == "0" and on then
            UE.TryCall(m, "Toggle Checkout Mode", false)
        end
    end
end

local function copyVec(v) v = UE.vec(v) return v and { X = v.X, Y = v.Y, Z = v.Z } end
-- UE.rotArg, not { Pitch = .. }: the engine reads that as pitch 0 (ue.lua).
local function copyRot(r) return UE.rotArg(r) end

--- Run fn AS this guest: GetPlayerController(0) and friends answer with the
--- guest (native.lua), and the host's HUD is out of the game's reach.
---
--- Every HUD call the game makes goes to the GameMode's ONE widget, made
--- with no owning player (FINDINGS 3f) - the host's. Replaying a guest's
--- pick-up without this drew "RAIN WOMAN - Movie Drama" in the host's
--- product-in-hand panel (measured). For the length of the call the GameMode
--- has no widget, so those calls find nothing and do nothing.
---
--- The store's money and XP are the host's too, and with the widget hidden,
--- Change Money / Change XP write the number and skip the HUD
--- (bp/Core_Gamemode.txt Change Money @403, @430). MEASURED: a guest sold a
--- standee, the money went up $10.00, and the host's HUD kept the old total
--- while the guest's showed the new one. So afterwards the host's widget is
--- given what changed, through the same two setters the GameMode calls.
---
--- Hidden, not gone. Change Money with no widget writes the new total and
--- then returns WITHOUT "Have enough money" (@430 -> @810 prints "UI Game
--- interface is nota valid" and leaves it false), so a caller that checks it
--- charges and then gives up. MEASURED (16 Oct 2026): a guest stocking the
--- snack shelf paid $0.50 a snack and most never went on the shelf - each
--- was left at the world origin. So for the length of the call the GameMode
--- has a widget of its own: a second copy of the HUD that is never on
--- screen (made once, never constructed), which takes the calls and shows
--- nothing.
local standInPath = nil
local function standInHud(hostHud)
    local w = standInPath and UE.findObject(standInPath) or nil
    if UE.valid(w) then return w end
    local lib, cls = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"), nil
    pcall(function() cls = hostHud:GetClass() end)
    if not (UE.valid(lib) and UE.valid(cls)) then return nil end
    pcall(function() w = lib:Create(UE.GetWorld(), cls, nil) end)
    if not UE.valid(w) then return nil end
    standInPath = UE.pathOf(w)
    return w
end

--[[
    WHAT THE STAND-IN WAS GIVEN THAT IS NOT A NUMBER (3 Dec 2026, a new
    store, the tutorial on):
      * The design tool's picker. A guest's click with the skin or mesh tool
        runs the object's Init Skin Flow here, and the HUD's Show Skin UI
        makes the picker (UI_Player_Interface @906-@1356): SpawnObject, then
        AddToViewport - with no owning player, so on the HOST's screen
        ("Materials List" there from host 1:47 to the end). Its "In Skin UI"
        and the picker it keeps stay set. The guest's own picker is the
        guest's (openSkinPicker), and what it picks reaches the host as
        action 8 - nothing here needs this one.
      * A quest's line in the tracker. A quest started inside the replay (a
        guest's order or shelf that finished the step before) adds its line
        to the GameMode's HUD (Quest_Base Create UI @295) - the stand-in - so
        it never showed on the host's. Moved to the host's: Add Quest to UI
        adds a child to the box, and a child is taken from its old box first.
        ONLY the lines the window added: the stand-in's box starts with the
        designer's six sample lines ("The Quest's Name", "small", 999/999 -
        SEEN in the game, 3 Dec 05:40: a guest's E at the catalogue put all
        six on the host's tracker, and the host sent them to the guests).
]]
--- The stand-in's quest lines before a window (same call - nothing kept).
function GuestInput._questLines(standIn)
    local from = UE.valid(standIn) and UE.TryGet(standIn, "Quest_Global-Interface_UI") or nil
    local box = UE.valid(from) and UE.TryGet(from, "VBOX_Quest") or nil
    local out = {}
    if not UE.valid(box) then return out end
    local n = 0
    pcall(function() n = box:GetChildrenCount() end)
    for i = 0, (tonumber(n) or 0) - 1 do
        local line = nil
        pcall(function() line = box:GetChildAt(i) end)
        if UE.valid(line) then out[#out + 1] = line end
    end
    return out
end

function GuestInput._tidyStandIn(standIn, hostHud, before)
    for _, prop in ipairs({ "Material UI", "Mesh UI" }) do
        local w = UE.TryGet(standIn, prop)
        if UE.valid(w) then
            local shown = false
            pcall(function() shown = w:IsInViewport() end)
            if shown then
                pcall(function() w:RemoveFromParent() end)
                stats.pickersHidden = (stats.pickersHidden or 0) + 1
                if stats.pickersHidden == 1 then
                    Log.info("guest actions: a guest's design-tool picker kept off the host's screen")
                end
            end
        end
    end
    UE.TrySet(standIn, "In Skin UI", false)
    local from = UE.TryGet(standIn, "Quest_Global-Interface_UI")
    local to = UE.valid(hostHud) and UE.TryGet(hostHud, "Quest_Global-Interface_UI") or nil
    local box = UE.valid(from) and UE.TryGet(from, "VBOX_Quest") or nil
    if not (UE.valid(to) and UE.valid(box)) then return end
    local n, lines = 0, {}
    pcall(function() n = box:GetChildrenCount() end)
    for i = 0, (tonumber(n) or 0) - 1 do
        local line = nil
        pcall(function() line = box:GetChildAt(i) end)
        if UE.valid(line) then lines[#lines + 1] = line end
    end
    for _, line in ipairs(lines) do
        local old = false
        for _, b in ipairs(before or {}) do
            if UE.sameObject(b, line) then old = true break end
        end
        if not old and UE.TryCall(to, "Add Quest to UI", line) then
            stats.questLines = (stats.questLines or 0) + 1
            Log.info("guest actions: a quest started by a guest's action is on the host's tracker")
        end
    end
end

local function windowAsGuest(pc, fn)
    local gm = UE.GetGameMode()
    local hostHud, standIn, money0, xp0 = nil, nil, nil, nil
    if UE.valid(gm) then
        hostHud = UE.TryGet(gm, "UI Game Interface")
        standIn = UE.valid(hostHud) and standInHud(hostHud) or nil
        -- No stand-in (it could not be made): the host's own widget stays,
        -- so the game's money checks hold - a guest's notice may show here.
        if UE.valid(standIn) then UE.TrySet(gm, "UI Game Interface", standIn) end
        money0, xp0 = UE.TryGet(gm, "Money"), UE.TryGet(gm, "Experience")
    end

    local before = UE.valid(standIn) and GuestInput._questLines(standIn) or {}
    local ok, swaps, err = Native.asPlayer(pc, fn)

    if UE.valid(standIn) then
        -- Its "+$2.00" and "+10 XP" pop-ups go away by their own animation,
        -- which a widget never on screen never plays.
        pcall(function() standIn.Overlay_Money:ClearChildren() end)
        pcall(function() standIn.Overlay_XP:ClearChildren() end)
        GuestInput._tidyStandIn(standIn, hostHud, before)
    end
    if UE.valid(gm) and UE.valid(hostHud) and UE.valid(standIn) then
        UE.TrySet(gm, "UI Game Interface", hostHud)
        local money1, xp1 = UE.TryGet(gm, "Money"), UE.TryGet(gm, "Experience")
        if type(money1) == "number" and type(money0) == "number" and money1 ~= money0 then
            UE.TryCall(hostHud, "Change Money Value", money1 - money0, money1)
        end
        if type(xp1) == "number" and type(xp0) == "number" and xp1 ~= xp0 then
            UE.TryCall(hostHud, "Change XP Value", xp1 - xp0, xp1)
        end
    end
    return ok, swaps, err
end

--- hostguard.lua puts back what the window did to the host's screen that is
--- not the HUD: a widget it put on the viewport, a tutorial popup, the
--- store's edit-mode effect, the cursor, the camera, the pause. Around the
--- WHOLE window, stand-in swap included, so what it does afterwards (a
--- popup's OK starts the next quest, whose tracker line goes to "UI Game
--- Interface") meets the host's own HUD again, not the stand-in.
local function asGuest(pc, fn)
    return require("hostguard").wrap(pc, function() return windowAsGuest(pc, fn) end)
end

--- The end-of-day summary is up on the host: Core_Gamemode "End of the day"
--- makes it and keeps it in "End of Day Interface" (bp/Core_Gamemode.txt
--- @8475) until the next day closes it. The store is shut by then, and about
--- four seconds in the game makes the front door usable again (OpenSign's
--- delayed "Store Open Status change"), so a guest shutting it would start a
--- SECOND end of the day on the host: another +100 XP and a second summary
--- over the first. A guest's presses wait for the next day - which a guest
--- can start itself, from its copy of the summary (dayend.lua, action 27).
local function dayIsOver()
    local gm = UE.GetGameMode()
    local w = UE.valid(gm) and UE.TryGet(gm, "End of Day Interface") or nil
    if not UE.valid(w) then return false end
    local ok, on = pcall(function() return w:IsInViewport() end)
    return ok and on == true
end
GuestInput.dayIsOver = dayIsOver
local DAY_OVER = "The day is over - wait for the host's new day."
GuestInput.DAY_OVER = DAY_OVER

--------------------------------------------------------------------------
-- The till (MembershipMachine_C)
--------------------------------------------------------------------------
--[[
    A player rings a customer up at the register (bp/MembershipMachine.txt):
    a click on it runs its Interaction, which asks "Can Player use the
    machine?" and then Toggle Checkout Mode(true) - player 0 goes into
    checkout mode, its camera glides to the register's PlayerView on a
    timeline, and from then on every click is the pawn's own trace from that
    view: scan each product, take change from the drawer, close it. W leaves.

    For a guest, replaying the click was not enough, for three reasons read
    off the Blueprint:
      1. "Can Player use the machine?" reads player 0's "Walking Mapping
         Context is Enable", which only a LOCAL controller ever sets (it needs
         a local player subsystem). Inside a guest's replay, player 0 is the
         guest's remote controller: false, so the click did nothing.
      2. The glide is a timeline whose update moves GetPlayerPawn(0) every
         frame - after the replay has returned and player 0 is the host
         again. It would drag the HOST into the register.
      3. W is the machine's own input binding (EnableInput), not the pawn's,
         so the host never heard a guest leave: the guest's pawn would stay in
         MOVE_None with collision off there, and the till taken.

    So the host enters checkout mode for a guest who clicks the register from
    up close (a click on a product on the counter does the same in the
    game), inside a guest window like any replay; stops the glide before it
    runs a frame - the guest's own game glides the guest's own camera - and
    runs the glide's finishing step as the guest. When the guest's own game
    leaves checkout mode, the guest sends action 7 and the host leaves it the
    same way.
]]
local TILL       = "MembershipMachine_C"
local TILL_REACH = 300.0     -- cm from the guest's camera to the register
local TILL_AIM   = 0.85      -- cos of the widest angle that still counts as "at it"

local function tillMachine()
    local m = UE.findFirst(TILL)
    if UE.alive(m) then return m end
    return nil
end

--- Is this camera close to the register and looking at it?
local function aimsAtTill(machine, loc, rot)
    local at = nil
    pcall(function() at = UE.vec(machine:K2_GetActorLocation()) end)
    if not at then return false end
    local dx, dy, dz = at.X - loc.X, at.Y - loc.Y, at.Z - loc.Z
    local d = math.sqrt(dx * dx + dy * dy + dz * dz)
    if d > TILL_REACH or d < 1 then return false end
    local p, y = math.rad(rot.Pitch), math.rad(rot.Yaw)
    local fx, fy, fz = math.cos(p) * math.cos(y), math.cos(p) * math.sin(y), math.sin(p)
    return (fx * dx + fy * dy + fz * dz) / d >= TILL_AIM
end

local function gliding(machine, timeline)
    local tl = UE.TryGet(machine, timeline)
    local on = false
    if UE.valid(tl) then pcall(function() on = tl:IsPlaying() end) end
    return on == true
end

--- Stop one of the register's glides before it moves anybody, and run its
--- finishing step as the guest (it clears "Player is currently moving",
--- without which the till never lets anyone leave - @10123).
local function settleGlide(pc, machine, timeline, finished)
    local tl = UE.TryGet(machine, timeline)
    if not UE.valid(tl) then return end
    pcall(function() tl:Stop() end)
    asGuest(pc, function() machine[finished](machine) end)
end

local function enterTill(pc, machine, why)
    asGuest(pc, function() machine["Toggle Checkout Mode"](machine, true) end)
    if UE.TryGet(machine, "Player In Checkout Mode") ~= true then return end
    tillUser = pc:GetFullName()
    settleGlide(pc, machine, "Timeline Move User to Membership",
                "Timeline Move User to Membership__FinishedFunc")
    Log.info("till: %s is ringing up customers (%s)", UE.PlayerNameOf(pc) or "a guest", why or "?")
end

--- Who holds the till, when this Lua state never saw them take it (a hot
--- reload, a rejoin): if it is in checkout mode and the host is not - the
--- host's own controller still walks - it is the guest asking.
local function adoptTill(pc, machine)
    if tillUser ~= nil or not machine then return end
    if UE.TryGet(machine, "Player In Checkout Mode") ~= true then return end
    local hostPc = UE.GetPlayerController()
    if UE.TryGet(hostPc, "Walking Mapping Context is Enable") == true then
        tillUser = pc:GetFullName()
    end
end

local function leaveTill(pc)
    local machine = tillMachine()
    adoptTill(pc, machine)
    if not machine or tillUser ~= pc:GetFullName() then return end
    asGuest(pc, function() machine["Toggle Checkout Mode"](machine, false) end)
    settleGlide(pc, machine, "Timeline Move User out Membership",
                "Timeline Move User out Membership__FinishedFunc")
    tillUser = nil
    clearHostHints()
    hintsClearAt = os.clock() + 1.0
    Log.info("till: %s left the register", UE.PlayerNameOf(pc) or "a guest")
end

--[[
    REPORTED (6 Dec 2026, a host and a friend over the internet): "the guest
    keeps getting teleported to the register". The host's log: the guest sat
    down at the return desk and, two seconds later, "is ringing up
    customers", over and over. The host used to put a guest on the register
    for ANY click from within TILL_REACH that faced it - the return desk
    beside it, a tape on the counter - and then told the guest's own game to
    follow (sendTool, onMe): its camera glided into the register. Now the
    host goes by what the guest's own game did (action 28, below), and a
    replayed click counts only when it lands on the register itself.
]]
local TILL_CLICKED = { [TILL] = true }

--- Host: the guest's own game went into checkout mode (action 28). Taken
--- when the register is free on the host and the guest is at it; when the
--- host is on it, sendTool goes on saying till=0 and the guest's own game
--- gets off again (onMe).
local function guestAtTill(pc, pawn)
    local machine = tillMachine()
    if not machine or tillUser ~= nil then return end
    if UE.TryGet(machine, "Player In Checkout Mode") == true then return end
    local d = tillDistance(machine, pawn)
    if not d or d > TILL_NEAR then
        Log.info("till: %s's game went to the register from %s cm away - not taken",
                 UE.PlayerNameOf(pc) or "a guest", d and ("%.0f"):format(d) or "?")
        return
    end
    enterTill(pc, machine, "their game went to it")
end

--- A guest who left the game while at the till: free it without anybody's
--- camera gliding anywhere (Toggle Checkout Mode would move the host).
function freeTill()
    local machine = tillMachine()
    if machine then
        UE.TrySet(machine, "Player In Checkout Mode", false)
        UE.TrySet(machine, "Player is currently moving", false)
        UE.TryCall(machine, "Toggle Checkout Mode Triggers", true)
        UE.TryCall(machine, "Set Rest Screen", true)
    end
    tillUser = nil
    clearHostHints()
end

--- A character a machine left with its collision or its walking switched off
--- (MachineActor_C turns both off for its glides and back on at the end):
--- both on again, so it can be moved without falling through the floor.
local function walkAgain(pawn)
    if not UE.valid(pawn) then return end
    pcall(function() pawn:SetActorEnableCollision(true) end)
    local move = UE.TryGet(pawn, "CharacterMovement")
    if UE.valid(move) and UE.TryGet(move, "MovementMode") == 0 then
        pcall(function() move:SetMovementMode(1, 0) end)    -- MOVE_Walking
    end
end

--- Host: a guest pressed "Back to the store". Their character goes beside the
--- host, the same move rt.bring makes (spawn.lua), which refuses a character
--- with collision or walking off - so those come back on first. Answered even
--- without the native helper and during the end of the day: getting somebody
--- out of the void needs neither.
local function backToStore(pc, pawn)
    if tillUser == pc:GetFullName() then freeTill() end
    walkAgain(pawn)
    local placed = require("spawn").placeGuest(pc, pawn, 0, "back to the store (asked from the pause menu)")
    if placed then stats.replayed = stats.replayed + 1 end
end

--- Host: every guest beside the host, the same way, facing where the host
--- faces - each morning (dayend.lua). Returns how many were moved.
function GuestInput.everyoneToHost(why)
    if not UE.IsServer() then return 0 end
    local host = UE.GetPawn()
    local face = nil
    pcall(function() face = UE.rot(host:K2_GetActorRotation()) end)
    local n = 0
    for _, pc in ipairs(UE.GetAllPlayerControllers()) do
        if UE.alive(pc) and not UE.IsLocalController(pc) then
            local pawn = UE.TryGet(pc, "Pawn")
            if UE.alive(pawn) and UE.ClassNameOf(pawn) == "Player_Character_C" then
                if tillUser == pc:GetFullName() then freeTill() end
                walkAgain(pawn)
                if require("spawn").placeGuest(pc, pawn, n, why) then
                    n = n + 1
                    -- The guest's own view: its controller's rotation is the
                    -- guest's, so it is told (a client call).
                    if face then
                        pcall(function()
                            pc:ClientSetRotation(UE.rotArg({ Pitch = 0.0, Yaw = face.Yaw, Roll = 0.0 }), true)
                        end)
                    end
                end
            end
        end
    end
    return n
end

--[[
    A SCREEN MACHINE IS THE GUEST'S OWN GAME'S TO OPEN. The catalogue, the
    sidewalk sign, the store's name, the repair desk, the staff book... are
    worked with the mouse on the player's own screen (machines.lua): a
    guest's game sits down at its own copy and draws it there
    (uimachines.lua, computer.lua). The click that sat it down also comes
    here, and most of them refuse a remote player ("Can Player use the
    machine?" reads player 0's walking mapping, which only a local controller
    sets) - but not all: the repair desk's own Interaction never asks
    (RepairStation @0-@1600), nor do the sidewalk sign's and the store name's.
    Replayed, they would sit the guest down at the HOST's copy, and the glide
    that follows ticks outside the guest window - on GetPlayerPawn(0), the
    host, who is carried across the store into a screen that is not theirs.
    So a click on one is not replayed. The console rental mat is worked by
    clicks in the world, not on a screen (it never sits anyone down), and the
    till is the till's.
]]
local CLICK_THROUGH = { ConsoleRental_Mat_C = true, MembershipMachine_C = true, CheckOut_C = true }
local screenSkipped = 0

--[[
    THE TILL'S CUSTOMER BUTTON (game build 26584658, the Video Game Rental
    update). Membership_Button-Trigger_C, a child actor on the register, is
    clicked like a pickup; its Pickup broadcasts to MembershipMachine
    "Membership Button - Click Event" (bp nov11 MembershipMachine @0-@86): out
    of checkout mode it is the register's own Interaction (harmless in a
    replay - see the till, above), but IN checkout mode it sets "Player is in
    UI mode" and runs "Animation of Moving player to the Membership UI
    Screen" (@10989), whose timeline moves GetPlayerPawn(0) with collision
    and walking off - on the host, the HOST, as the old glide would have. So
    from checkout mode a click on it is the guest's own game's: its own till
    copy opens the profile screen on the guest's screen.
]]
local TILL_BUTTON = "Membership_Button-Trigger_C"

--[[
    THINGS THAT ONLY OPEN A SCREEN TO READ. The note on the counter
    (Letter-Paper_C, placed in the level, so each game has its own): any
    click on it is its Pickup -> Interaction -> "Spawn the UI Letter" (bp
    full-20261203 Letter-Paper @499, @1406), a widget made with no owner and
    added to the viewport - on the host, the HOST's screen - while "Toggle
    Mapping" (@580-@898) gives the mouse and the input mode to player 0, the
    guest's controller there. The host was left with a letter it could not
    close, the guest with nothing. It changes nothing in the store, so like a
    screen machine the guest's own game opens it, on the guest's screen.
]]
local READ_ONLY = { ["Letter-Paper_C"] = true }

local function screenMachine(o)
    if not UE.alive(o) then return false end
    local cls = UE.ClassNameOf(o) or ""
    if READ_ONLY[cls] then return true end
    if cls == TILL_BUTTON then
        local m = tillMachine()
        return m ~= nil and UE.TryGet(m, "Player In Checkout Mode") == true
    end
    return UE.TryGet(o, "Hide Cursor Interface while Using") == true and not CLICK_THROUGH[cls]
end

--- Guest: its own register is showing the customer profile screen (the
--- mouse works that screen, here - nothing of it is the host's to replay).
--- Only the end of the screen's own exit glide clears that flag (bp nov11
--- MembershipMachine @15217): a guest taken off the till another way (the
--- end of the day, "Back to the store") would keep it, so checkout mode is
--- required too, and tickGuest clears it when the guest leaves the till.
function GuestInput.tillScreenOpen()
    local m = tillMachine()
    return m ~= nil and UE.TryGet(m, "Player is in UI mode") == true
       and UE.TryGet(m, "Player In Checkout Mode") == true
end
GuestInput._screenMachine = screenMachine      -- onPress, above

--[[
    WHAT A CUSTOMER ASKED FOR IS HANDED OVER IN A ZONE THAT KNOWS ONE PLAYER.
    A customer's request - a console to rent, a movie, popcorn, a slushie,
    cotton candy - puts a Request-QuestZone_C by the counter, and the zone
    notes player 0 when it appears (ReceiveBeginPlay @1974-@2075): on the
    host, the host. Everything it does goes through that pawn: it shows its
    collision only while THAT pawn holds something (PlayerIsLookingAt
    @1036-@1425), accepts only what THAT pawn holds (Do I accept the player
    object?) and takes it from THAT pawn's hand (Get the Object from Player
    @1697-@1878). So a guest's replayed click found the zone hidden, or was
    checked against the host's hands. For the length of a guest's press the
    zones near it note that guest, as they would have noted a player who was
    player 0; then they get the host back.

    THE HOST back, whoever had it before. MEASURED (17 Nov 2026): a request a
    GUEST said yes to is made inside that guest's replayed answer, so the
    zone noted the guest for good - the host's own click with the right tape
    was then checked against the guest's hands. After every replayed press
    and every replayed answer, each zone notes the host's own pawn again.
]]
local ZONE_CLASS = "Request-QuestZone_C"
local ZONE_PATH  = "/Game/VideoStore/asset/character/questgiver/Request-QuestZone.Request-QuestZone_C"
local ZONE_NEAR  = 800.0       -- cm (XY): a zone the guest could be reaching for
GuestInput._lendZonesOn = true -- tests and the dev bridge can turn it off

function GuestInput._lendZones(pawn)
    if not GuestInput._lendZonesOn then return nil end
    local at = nil
    pcall(function() at = UE.vec(pawn:K2_GetActorLocation()) end)
    if not at then return nil end
    UE.knowClass(ZONE_CLASS, ZONE_PATH)
    local lent = nil
    for _, z in ipairs(UE.findAll(ZONE_CLASS) or {}) do
        local v = nil
        if UE.alive(z) then pcall(function() v = UE.vec(z:K2_GetActorLocation()) end) end
        if v and (v.X - at.X) ^ 2 + (v.Y - at.Y) ^ 2 <= ZONE_NEAR * ZONE_NEAR then
            local was = UE.TryGet(z, "ref Player Character")
            if UE.sameObject(was, pawn) or UE.TrySet(z, "ref Player Character", pawn) then
                lent = lent or {}
                lent[#lent + 1] = { zone = z, was = UE.valid(was) and was or nil, pawn = pawn }
            end
        end
    end
    if lent then stats.zonesLent = (stats.zonesLent or 0) + #lent end
    return lent
end

function GuestInput._returnZones(lent)
    -- Outside the replay: player 0 is the host again.
    local host = UE.GetPawn()
    for _, l in ipairs(lent or {}) do
        if UE.alive(l.zone) and UE.sameObject(UE.TryGet(l.zone, "ref Player Character"), l.pawn) then
            UE.TrySet(l.zone, "ref Player Character", UE.valid(host) and host or l.was)
        end
    end
end

--- Every request zone notes the host's own pawn (after a guest's replayed
--- answer, which is where a request that guest said yes to is made).
function GuestInput._zonesToHost()
    local host = UE.GetPawn()
    if not UE.valid(host) then return 0 end
    UE.knowClass(ZONE_CLASS, ZONE_PATH)
    local n = 0
    for _, z in ipairs(UE.findAll(ZONE_CLASS) or {}) do
        if UE.alive(z) and not UE.sameObject(UE.TryGet(z, "ref Player Character"), host)
           and UE.TrySet(z, "ref Player Character", host) then
            n = n + 1
        end
    end
    if n > 0 then stats.zonesToHost = (stats.zonesToHost or 0) + n end
    return n
end

--[[
    WHAT A CLICK WITH SOMETHING IN HAND CAME TO, ON THE HOST. A guest cannot
    see a request's zone (it is the host's alone), so "I clicked the customer
    and nothing happened" has to be read off the host: what the replayed click
    looked at, and what each request near it made of it - its count of wrong
    tries before and after, and whether it took the thing. The last few are
    kept (F6 on the host shows the newest), as text and numbers only.
]]
local handClicks = {}
local HAND_CLICKS_KEPT = 16

local function shortName(o)
    local n = nil
    if UE.valid(o) then pcall(function() n = o:GetFName():ToString() end) end
    return n
end

local function zoneStates(lent)
    local out = {}
    for i, l in ipairs(lent or {}) do
        local z = l.zone
        if UE.alive(z) then
            local col = nil
            local cz = UE.TryGet(z, "Collision Zone")
            if UE.valid(cz) then pcall(function() col = tonumber(cz:GetCollisionEnabled()) end) end
            out[i] = { name = shortName(z), tries = tonumber(UE.TryGet(z, "Number of tries")),
                       took = shortName(UE.TryGet(z, "ref Object Hold")),
                       giver = shortName(UE.TryGet(z, "ref AI quest giver")), col = col }
        else
            out[i] = { gone = true }
        end
    end
    return out
end

local function noteHandClick(rec)
    handClicks[#handClicks + 1] = rec
    if #handClicks > HAND_CLICKS_KEPT then table.remove(handClicks, 1) end
    local parts = {}
    for i, b in ipairs(rec.before or {}) do
        local a = rec.after and rec.after[i] or {}
        parts[#parts + 1] = ("%s of %s: tries %s>%s, took %s"):format(tostring(b.name), tostring(b.giver),
            tostring(b.tries), a.gone and "gone" or tostring(a.tries), a.gone and "?" or tostring(a.took))
    end
    rec.line = ("%s with %s in hand looked at %s (%s); after: %s in hand; request(s): %s"):format(
        rec.label, tostring(rec.held), tostring(rec.look), tostring(rec.comp), tostring(rec.heldAfter),
        #parts > 0 and table.concat(parts, "; ") or "none near")
    Log.debug("replayed %s", rec.line)
end

function GuestInput._handClicks() return handClicks end
--- Every replayed click (with or without something in hand): when, which
--- button, what the host's replay looked at - numbers and names only. Kept
--- for the dev bridge, to put a guest's click beside what the host made of
--- it (a click at the till on a customer's cash, 3 Dec 2026).
local CLICKS_KEPT = 40
local allClicks = {}
local function noteClick(code, look)
    allClicks[#allClicks + 1] = { at = os.clock(), code = code, look = look or "-" }
    if #allClicks > CLICKS_KEPT then table.remove(allClicks, 1) end
end
function GuestInput._clicks() return allClicks end

local function replay(pc, code, loc, rot)
    local action = ACTIONS[code]
    if not action then return end
    local pawn = UE.TryGet(pc, "Pawn")
    if not (UE.alive(pawn) and UE.ClassNameOf(pawn) == "Player_Character_C") then return end
    if action.special == "backToStore" then return backToStore(pc, pawn) end
    if action.special == "computer" then return require("computer").onGuest(pc, loc, rot) end
    if cfg and cfg.ForwardGuestInteractions == false then return end

    if not Native.installRedirect() then
        if not warnedNoNative then
            warnedNoNative = true
            Log.warn("a guest pressed %s, but without RewindNative.dll the game would " ..
                     "hand the result to the host - ignored (rt.native)", action.label)
        end
        return
    end

    -- A conversation is answered even while the host's end-of-day summary is
    -- up: it was started before, and nothing else can close it.
    if action.special == "talkAnswer" then
        local r = UE.rot(rot)
        if r and TalkSync.answer(pc, math.floor(r.Pitch + 0.5), asGuest) then
            stats.replayed = stats.replayed + 1
            -- "Sure!" makes the request, with this guest noted as its player.
            GuestInput._zonesToHost()
        end
        return
    end
    -- At a machine (machines.lua): sitting down, getting up, a drag. Getting
    -- up is answered whatever the time of day.
    if action.special == "machine" or action.special == "release" or action.special == "drag" then
        return require("machines").onGuest(pc, pawn, action.special, loc, rot)
    end
    if action.special == "concFill" or action.special == "concGive" or action.special == "concDelta" then
        return require("concessions").onGuest(pc, pawn, action.special, loc, rot)
    end
    -- The store's purchases and staff while the host's end-of-day summary
    -- is up: the host, in the void between days, cannot order, hire or claim
    -- then, so a guest cannot either (3 Dec 2026 audit, F22). Answered on the
    -- module's own result channel, so the guest's waiting state clears and it
    -- hears it once. A repair the guest's desk already finished, the stack's
    -- wheel and getting up stay answered at any time.
    local AFTER_HOURS = { sidewalkAd = "uimres", expansionRoom = "uimres", catalogueOrder = "uimres",
                          staffBook = "stfres", calendarClaim = "calres" }
    if AFTER_HOURS[action.special] and dayIsOver() then
        Chan.sendTo(pc, AFTER_HOURS[action.special], { ok = "0", t = DAY_OVER })
        stats.afterHours = (stats.afterHours or 0) + 1
        return
    end
    if action.special == "sidewalkAd" or action.special == "expansionRoom" or action.special == "catalogueOrder" then
        return require("uimachines").onGuest(pc, pawn, action.special, loc, rot)
    end
    if action.special == "staffBook" then return require("staffbook").onGuest(pc, pawn, loc, rot) end
    if action.special == "calendarClaim" then return require("calendar").onGuest(pc, pawn, loc, rot) end
    if action.special == "repairDone" then return require("repairs").onGuest(pc, pawn, loc, rot) end
    if action.special == "scrollStack" then return require("carrysync").onGuestScroll(pc, pawn, rot, asGuest) end
    -- The summary's Continue and New Day: a guest may move the day on too
    -- (1.9.6 report). Only while the summary is up; dayend.lua applies the
    -- game's own rule (the host's page, the button enabled there).
    if action.special == "dayButton" then return require("dayend").onGuest(pc, loc, asGuest) end
    if dayIsOver() then
        Log.debug("ignored a guest's %s: the day is over on the host", action.label)
        return
    end

    if action.special == "leaveTill" then return leaveTill(pc) end
    if action.special == "atTill" then return guestAtTill(pc, pawn) end
    if action.special == "closeDrawer" then
        local co = UE.findFirst("CheckOut_C")
        adoptTill(pc, tillMachine())
        if UE.alive(co) and tillUser == pc:GetFullName() then
            asGuest(pc, function() co["Close Cash Drawer"](co) end)
        end
        return
    end
    if action.special == "skinChoice" then
        local at, r = UE.vec(loc), UE.rot(rot)
        if at and r then
            local tool, id = math.floor(r.Pitch + 0.5), math.floor(r.Yaw + 0.5)
            if not SkinSync.choose(at, tool, id) then
                Log.debug("a guest's skin choice found nothing at %.0f,%.0f,%.0f", at.X, at.Y, at.Z)
            end
        end
        return
    end
    if action.special == "rotateGhost" then return rotateGhost(pawn, UE.rot(rot)) end

    -- A click with the mesh or skin tool only opens a picker (the pawn's
    -- trace -> the object's Init Mesh/Skin Flow -> Show Skin UI): the guest's
    -- own game opens it on the guest's screen (openSkinPicker), and what the
    -- guest picks comes as action 8. Replayed, the host's game made one too,
    -- on the host's screen (3 Dec 2026: the "Materials List" from host 1:47
    -- to the end). hostguard.lua would take it off again; not making it is
    -- better.
    local inHand = UE.TryGet(pawn, "Current Tool in hand")
    if code == 1 and (inHand == 2 or inHand == 3) then
        stats.designClicks = (stats.designClicks or 0) + 1
        if stats.designClicks == 1 then
            Log.info("guest actions: a click with the design tool opens the picker on the guest's screen only")
        end
        return
    end

    loc, rot = UE.vec(loc), UE.rot(rot)
    if not (loc and rot) then return end
    rot.Roll = 0.0
    local aim = rot
    -- Both casings of the field names. MEASURED: built as { Pitch = .. } the
    -- engine took pitch 0, and every replay looked dead level - a guest could
    -- take a tape at eye height and could not reach anything on the floor.
    rot = UE.rotArg(rot)

    -- Aim: the trace starts from the pawn's Camera component, so put that
    -- exactly where the guest's camera was, and put it back afterwards (its
    -- relative transform is the spring arm's to own).
    local cam = UE.TryGet(pawn, "Camera")
    local savedLoc, savedRot = nil, nil
    if UE.valid(cam) then
        savedLoc = copyVec(UE.TryGet(cam, "RelativeLocation"))
        savedRot = copyRot(UE.TryGet(cam, "RelativeRotation"))
        pcall(UE.withHit, function(hit) cam:K2_SetWorldLocation(loc, false, hit, false) end)
        pcall(UE.withHit, function(hit) cam:K2_SetWorldRotation(rot, false, hit, false) end)
    end
    pcall(function() pc:SetControlRotation(rot) end)

    local skipped, lookedAt, lookedComp = nil, nil, nil
    local lent = GuestInput._lendZones(pawn)
    -- A click with something in hand: noted, with the requests near it.
    local held = (code == 1 or code == 2) and shortName(UE.TryGet(pawn, "Object Hold")) or nil
    local zonesBefore = held and zoneStates(lent) or nil
    -- A door clicked: its state before and after, for the log (doors.lua).
    local door = {}
    local ok, swaps, err = asGuest(pc, function()
        pawn["Look At Test"](pawn)
        local at = UE.TryGet(pawn, "ref Object Look At")
        lookedAt = UE.alive(at) and UE.ClassNameOf(at) or nil
        if lookedAt and lookedAt:find("^Door") then door.obj, door.before = at, UE.TryGet(at, "Open") end
        if held then
            local comp = UE.TryGet(pawn, "ref Componant Look At")
            lookedComp = UE.valid(comp) and UE.ClassNameOf(comp) or nil
        end
        if (code == 1 or code == 2) and screenMachine(at) then
            skipped = UE.ClassNameOf(at)
            pcall(function() pawn["Trace from Camera Stop looking At"](pawn, true, true) end)
            return
        end
        -- A drag starting at a machine: its cursor heard the button too
        -- (machines.lua). Before the pawn, as the input stack orders them.
        if code == 1 then require("machines").pressed(pc, pawn) end
        pawn[action.event](pawn, {}, 0.0, 0.0, nil)
        if door.obj then door.after, door.obj = UE.TryGet(door.obj, "Open"), nil end
        -- Do not leave an outline on the host's screen for what the guest
        -- was looking at.
        pcall(function() pawn["Trace from Camera Stop looking At"](pawn, true, true) end)
    end)
    -- What the click put in the guest's hands, sent now. The move tool packs
    -- furniture into a MovingBox_C the game spawns without replication; left
    -- to the sweep's round it reached the guest 17-28 s later (MEASURED
    -- 6 Dec 2026, two copies): until then the guest had only the edit-mode
    -- grain, empty hands and no placement preview (REPORTED: "the move mode
    -- for guest doesnt work just makes his screen blurry").
    if ok and (code == 1 or code == 2) then
        local nowHeld = UE.TryGet(pawn, "Object Hold")
        if UE.alive(nowHeld) and Replication.patchActor(nowHeld) then
            stats.heldShared = (stats.heldShared or 0) + 1
            Log.debug("guest actions: %s in %s's hands sent to the guests now",
                      UE.ClassNameOf(nowHeld) or "thing", UE.PlayerNameOf(pc) or "a guest")
        end
    end
    if code == 1 or code == 2 then noteClick(code, skipped and ("screen " .. skipped) or lookedAt) end
    -- The flyers' tutorial popup comes after its Delays (Quest_AccessFlyers
    -- @1126), outside this window: tutorials.lua sends it to this guest.
    if lookedAt == "Flyers-Stack_C" then require("tutorials").noteCause(pc, "flyers") end
    if door.before ~= nil then
        Log.info("guest actions: %s's click on the %s (open: %s -> %s)", UE.PlayerNameOf(pc) or "a guest",
                 lookedAt, tostring(door.before), tostring(door.after))
    end
    if held then
        noteHandClick({ at = os.clock(), label = action.label, held = held, look = lookedAt, comp = lookedComp,
                        heldAfter = shortName(UE.TryGet(pawn, "Object Hold")),
                        before = zonesBefore, after = zoneStates(lent), ok = ok })
    end
    GuestInput._returnZones(lent)

    if skipped then
        screenSkipped = screenSkipped + 1
        if screenSkipped == 1 then
            Log.info("guest actions: a click on the %s stays on the guest's own screen", skipped)
        end
    end
    -- The register, while nobody is at it (see the till, above).
    if ok and not skipped and (code == 1 or code == 2) and tillUser == nil then
        local machine = tillMachine()
        if machine and UE.TryGet(machine, "Player In Checkout Mode") == true then
            -- The click entered checkout mode itself: a product on the
            -- counter does (Move player is in Checkout Mode if he is not,
            -- @8876), and the glide that would drag the host has started.
            if gliding(machine, "Timeline Move User to Membership") then
                tillUser = pc:GetFullName()
                settleGlide(pc, machine, "Timeline Move User to Membership",
                            "Timeline Move User to Membership__FinishedFunc")
                Log.info("till: %s is ringing up customers (a click on the counter)", UE.PlayerNameOf(pc) or "a guest")
            end
        elseif machine and UE.TryGet(pawn, "Current Tool in hand") == 0
               and aimsAtTill(machine, loc, aim)
               -- On the register itself. Not a customer standing there or
               -- what they asked for (MEASURED 17 Nov 2026: the talk began
               -- AND the guest was put on the register), not the return desk
               -- beside it or a tape on the counter (REPORTED 6 Dec 2026, see
               -- guestAtTill). A guest whose own game took the register says
               -- so anyway (action 28).
               and TILL_CLICKED[lookedAt or ""] then
            enterTill(pc, machine, "a click on the register")
        end
    end

    if UE.valid(cam) then
        if savedLoc then pcall(UE.withHit, function(hit) cam:K2_SetRelativeLocation(savedLoc, false, hit, false) end) end
        if savedRot then pcall(UE.withHit, function(hit) cam:K2_SetRelativeRotation(savedRot, false, hit, false) end) end
    end

    if ok then
        stats.replayed = stats.replayed + 1
        stats.redirected = stats.redirected + (swaps or 0)
    else
        stats.failed = stats.failed + 1
        Log.warn("a guest's %s failed on the host: %s", action.label, tostring(err))
    end
    if not announced and ok then
        announced = true
        Log.info("guest actions: %s from %s replayed on the host (%d player-0 answer(s) redirected)",
                 action.label, UE.PlayerNameOf(pc) or "a guest", swaps or 0)
    end
    Log.debug("replayed %s for %s: redirected %d", action.label, UE.PlayerNameOf(pc) or "?", swaps or 0)
end

--------------------------------------------------------------------------
-- Guest: what the guest's own game does that the host must hear about
--------------------------------------------------------------------------

--[[
    THE CHANGE COUNTED ONTO THE COUNTER (CheckOut_C "Array of Spawned Money on
    table ref"). Every bill or coin taken from the drawer is a new actor the
    CheckOut spawns on the host and slides onto the counter (Event - Player
    click on money with Left Click, @3313); a right click slides it back and
    destroys it, the end of the sale clears them all. Money_Base_C does not
    replicate, so a guest counting change saw nothing land on the counter.
    Those actors - only those: the drawer's own stacks are the same classes and
    exist on every machine already - are made to replicate the way the sweep
    does it (Replication.patchActor), so the engine sends each one, its slide
    and its removal.
]]
local function replicateTableMoney(co)
    local arr = UE.TryGet(co, "Array of Spawned Money on table ref")
    if arr == nil then return end
    local list = {}
    pcall(function()
        for i = 1, #arr do
            local m = UE.unwrap(arr[i])          -- not m:get(): ~1 ms on an object (ue.lua)
            if UE.alive(m) then list[#list + 1] = m end
        end
    end)
    for _, m in ipairs(list) do Replication.patchActor(m) end
end

--[[
    THE CASH DRAWER (CheckOut_C, bp/CheckOut.txt). When the customer pays,
    the host's drawer slides open (its "cash drawer" component, Y 0 -> 35,
    with the bills and coins riding on it) and its little screen shows the
    bill, what was received and the change due. None of that replicates.
    MEASURED: a guest took a customer's $20 for an $11 bill; on the host the
    drawer opened with $9.00 due, on the guest it stayed shut - every bill the
    guest could aim at sat 35 cm from where the host's trace looked for it.
    The host sends the drawer and the five numbers; the guest puts its own
    drawer where the host's is (no animation: the game's own would also hand
    the guest's controller the drawer's input) and redraws the screen with
    the drawer's own Refresh Display.
]]
local DRAWER_FIELDS = { a = "Actual Payback", r = "Money receive", p = "Money to Payback",
                        t = "Total of bill" }
local drawerSent, drawerSentAt = nil, 0
-- MEASURED (15 Oct 2026): run every tick, this was the host's most frequent
-- class lookup - 9 a second - and each one costs a little memory in UE4SS
-- (ue.lua, soft references). The drawer's state needs nothing like that rate.
local DRAWER_EVERY, drawerNext = 0.2, 0

function sendDrawer(now)
    if now < drawerNext and now >= tillBurstUntil then return end
    drawerNext = now + DRAWER_EVERY
    local co = UE.findFirst("CheckOut_C")
    if not UE.alive(co) then return end
    replicateTableMoney(co)
    local fields = { o = UE.TryGet(co, "Checkout Draw is open") == true and "1" or "0",
                     c = UE.TryGet(co, "User can close the Cash Drawer") == true and "1" or "0" }
    for k, prop in pairs(DRAWER_FIELDS) do fields[k] = tostring(UE.TryGet(co, prop) or 0) end
    local sig = table.concat({ fields.o, fields.c, fields.a, fields.r, fields.p, fields.t }, ";")
    if tillUser and drawerSent and fields.o ~= drawerSent:sub(1, 1) then
        hintsClearAt = now + 1.0       -- after the drawer's animation has finished
    end
    if hintsClearAt and now >= hintsClearAt then
        hintsClearAt = nil
        clearHostHints()
    end
    if sig == drawerSent and (now - drawerSentAt) < 5.0 then return end
    if Chan.broadcast("till", fields) > 0 then drawerSent, drawerSentAt = sig, now end
end

local heldDrawer = nil       -- the host's last word, waiting out a click of this guest's own

--[[
    WHAT THE HOST'S DRAWER DOES BESIDES MOVING. REPORTED (live, 3 Dec 2026):
    "no audio there" at the till. MEASURED (both games recorded): a guest's
    click on a $5 in the open drawer ran on the host and never in the guest's
    own game - tillmoney's own slide never ran (0 slides). The host's drawer
    opens with CheckOut "Toggle CheckOut Money" (bp @8252), whose timeline
    end makes every bill and coin clickable ("Toggle CheckOut machine to be
    interactable", @15/@383: "can be Interact with" on each of "Array Money
    Base ref") and shows their value labels; and which plays the drawer's own
    Audio_Drawer-Open / Audio_Drawer-Close (@8519). The guest moved its drawer
    only. Now, when the host's drawer opens or shuts, the guest's bills and
    coins are made clickable (or not) and their labels shown, and the
    drawer's own sound plays - once, from the guest's own drawer. Not the
    whole function: its timeline would hand this game's controller the
    drawer's input (Toggle Control Input for Checkout), and Space is the
    host's to hear (closeDrawer).
]]
local drawerStats = { opened = 0, shut = 0, sounds = 0 }
local function drawerOpened(co, open)
    local arr = UE.TryGet(co, "Array Money Base ref")
    if arr ~= nil then
        pcall(function()
            arr:ForEach(function(_, e)
                local m = nil
                pcall(function() m = e:get() end)
                if UE.valid(m) then UE.TrySet(m, "can be Interact with", open) end
            end)
        end)
    end
    UE.TryCall(co, "Toggle Widge 3D Text Visiblity", open)
    local audio = UE.TryGet(co, open and "Audio_Drawer-Open" or "Audio_Drawer-Close")
    if UE.valid(audio) and pcall(function() audio:Play(0.0) end) then drawerStats.sounds = drawerStats.sounds + 1 end
    if open then drawerStats.opened = drawerStats.opened + 1 else drawerStats.shut = drawerStats.shut + 1 end
end
function GuestInput._drawerStats() return drawerStats end

local function onDrawer(fields)
    if not UE.IsClient() then return end
    -- Right after this guest's own click on a bill (tillmoney.lua has already
    -- counted it here): an answer the host sent before that click got there
    -- would flick the display back. It waits a moment; tickGuest applies the
    -- latest one then.
    if require("tillmoney").holding() then heldDrawer = fields return end
    heldDrawer = nil
    local co = UE.findFirst("CheckOut_C")
    if not UE.alive(co) then return end
    local open = fields.o == "1"
    if (UE.TryGet(co, "Checkout Draw is open") == true) ~= open then
        local drawer = UE.TryGet(co, "cash drawer")
        if UE.valid(drawer) then
            pcall(UE.withHit, function(hit)
                drawer:K2_SetRelativeLocation({ X = 0.0, Y = open and 35.0 or 0.0, Z = 0.0 }, false, hit, false)
            end)
        end
        UE.TrySet(co, "Checkout Draw is open", open)
        drawerOpened(co, open)
    end
    for k, prop in pairs(DRAWER_FIELDS) do
        local v = tonumber(fields[k])
        if v then UE.TrySet(co, prop, math.floor(v)) end
    end
    UE.TrySet(co, "User can close the Cash Drawer", fields.c == "1")
    UE.TryCall(co, "Refresh Display")
end

--[[
    THE REGISTER'S SCREEN (MembershipMachine_C, bp/MembershipMachine.txt and
    UI_Screen_Membership_Widget.txt). The monitor shows a render target: the
    machine's "Widget" component holds a UI_Screen_Membership_Widget_C that is
    never drawn on screen, and a SceneCaptureComponent2D copies it into the
    texture the screen's material shows - after each change (Refresh Monitor)
    and 30 times a second while somebody is at the till. While nobody is, the
    screen wears the screensaver material instead (Set Rest Screen).

    The bill is put into that widget by the scanner and the customer's
    checkout, which run on the host: "UI - Start A New Bill And Membership"
    (the member's name and number), "Add Product Scanned to the list" per
    product, "Add Fees to the list", "Switch Widget Page". A guest's widget
    heard none of it, so a guest at the till looked at the desktop page while
    ringing customers up. Its desktop page was blank as well: Construct Desktop
    fills in the date and the store's name from the GameMode (@30), and waits
    for one forever on a guest.

    The host sends what its widget shows - the page, the member, every line,
    the desktop's two texts, whether the screen is on - and the guest's widget
    is given the same lines through the same functions, then captured again.
]]
local BILL_EVERY  = 0.5     -- host: look at the screen
local BILL_RESEND = 5.0     -- host: say it again even when nothing changed
local billNext, billQuick, billSent, billSentAt = 0, nil, nil, 0

local function screenWidget(machine)
    local comp = UE.TryGet(machine, "Widget")
    if not UE.valid(comp) then return nil end
    local w = nil
    pcall(function() w = comp:GetWidget() end)
    return UE.valid(w) and w or nil
end

--- What a text widget shows. Read off its "Text" property: a UFunction
--- returning an FText would leak one each call (ue.lua, UE.findObject).
local function textOf(widget)
    if not UE.valid(widget) then return "" end
    local v = UE.TryGet(widget, "Text")
    if v == nil then return "" end
    local ok, s = pcall(function() return v:ToString() end)
    return ok and type(s) == "string" and s or ""
end

--- Is the screen showing the bill (true) or the screensaver (false)? Set Rest
--- Screen swaps material slot 1 of the register's mesh between the two.
local function screenOn(machine)
    local mesh = UE.TryGet(machine, "LA_CashRegister_A_03")
    local mat, name = nil, nil
    pcall(function() mat = mesh:GetMaterial(1) end)
    if UE.valid(mat) then pcall(function() name = mat:GetFName():ToString() end) end
    if type(name) ~= "string" then return nil end
    return name:find("SaveScreen", 1, true) == nil
end

local function children(panel)
    local out = {}
    if not UE.valid(panel) then return out end
    local kids = nil
    pcall(function() kids = panel:GetAllChildren() end)
    if kids == nil then return out end
    pcall(function()
        for i = 1, #kids do
            local c = UE.unwrap(kids[i])         -- not c:get(): ~1 ms on an object (ue.lua)
            if c then out[#out + 1] = c end
        end
    end)
    return out
end

--- One line of the bill: "p" product or "f" fee, then name, price, product
--- type or fee kind, and the tag line (OLD / NEW / ...) as drawn.
local function billLine(c)
    local cls = UE.ClassNameOf(c)
    local kind = cls == "UI_Screen_ProductScan_C" and "p" or cls == "UI_Screen_Checkout_Fees_C" and "f" or nil
    if not kind then return nil end
    local name = UE.TryGet(c, "Name")
    local ok, s = pcall(function() return name:ToString() end)
    name = ok and type(s) == "string" and s or (type(name) == "string" and name or "")
    local price = tonumber(UE.TryGet(c, "Price")) or 0
    local sort = tonumber(UE.TryGet(c, kind == "p" and "ProductType" or "Fees Error Type")) or 0
    local tag = ""
    if kind == "p" then
        local t = UE.TryGet(c, "txt_Tag")
        if UE.valid(t) and UE.TryGet(t, "Visibility") ~= 1 then tag = textOf(t) end    -- 1: Collapsed
    end
    return table.concat({ kind, name, ("%.2f"):format(price), tostring(math.floor(sort)), tag }, "\t")
end

--- Host: the register's screen, every half second, to every guest when it
--- changed (and every few seconds regardless, for a guest who just came).
function sendBill(now)
    if now < billNext and now >= tillBurstUntil then return end
    billNext = now + BILL_EVERY
    local m = tillMachine()
    if not m then return end
    local w = screenWidget(m)
    if not w then return end
    local box = UE.TryGet(w, "ScrollBox_ScanProduct")
    local count = 0
    pcall(function() count = box:GetChildrenCount() end)
    local switcher = UE.TryGet(w, "WidgetSwitcher")
    local page = tonumber(UE.TryGet(switcher, "ActiveWidgetIndex")) or 0
    local on = screenOn(m)
    -- Lines are only ever added or cleared, so these few numbers say whether
    -- anything changed; the lines themselves are read when they do.
    local quick = table.concat({ tostring(on), page, count, tostring(UE.TryGet(w, "Price Total")),
                                 textOf(UE.TryGet(w, "txt_Member-name_checkoutpage")) }, ";")
    if quick == billQuick and (now - billSentAt) < BILL_RESEND then return end
    billQuick = quick

    local fields = { s = on == nil and "" or (on and "1" or "0"), g = tostring(page),
        n = textOf(UE.TryGet(w, "txt_Member-name_checkoutpage")),
        m = textOf(UE.TryGet(w, "txt_Member-Membership_checkoutpage")),
        d = textOf(UE.TryGet(w, "txt_desktop_date")),
        k = textOf(UE.TryGet(w, "TextBlock_StoreName")) }
    local n = 0
    for _, c in ipairs(children(box)) do
        local line = billLine(c)
        if line then
            n = n + 1
            fields["l" .. n] = line
        end
    end
    fields.c = tostring(n)
    local parts = {}
    for _, k in ipairs({ "s", "g", "n", "m", "d", "k", "c" }) do parts[#parts + 1] = fields[k] end
    for i = 1, n do parts[#parts + 1] = fields["l" .. i] end
    local sig = table.concat(parts, "\n")
    if sig == billSent and (now - billSentAt) < BILL_RESEND then return end
    if Chan.broadcast("bill", fields) > 0 then billSent, billSentAt = sig, now end
end

local billShown = { lines = nil }

local function setText(widget, s)
    if type(s) ~= "string" or not UE.valid(widget) or textOf(widget) == s then return false end
    return (pcall(function() widget:SetText(FText(s)) end))
end

local PRODUCT_LINE = "/Game/VideoStore/asset/prop/CheckOut/UI_Screen_ProductScan.UI_Screen_ProductScan_C"

--[[
    A product's line is built here, the way "Add Product Scanned to the list"
    builds it (UI_Screen_Membership_Widget @16-@255): create the line widget,
    give it its name, price and type, add it to the scroll box - and its own
    Construct draws them. Not by calling that function: its tags are a TSet
    parameter, and MEASURED, handed nil for it (UE4SS documents an empty set),
    the line came out with the price $0.00 and the wrong product type, and the
    guest's game hung on the game thread half a minute later. A TSet never
    crosses from Lua now. The line keeps its own empty tag set; the tag text
    the host's line drew (OLD / NEW RELEASE / ...) is put on it afterwards.
    Fees have no set ("Add Fees to the list" takes a name, a price and a
    kind) and still go through the widget's own function.
]]
local function addProductLine(w, name, price, sort, tag)
    local cls = UE.load(PRODUCT_LINE)
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local ksl = UE.GetKismetSystemLibrary()
    local pc = UE.GetPlayerController()
    local box = UE.TryGet(w, "ScrollBox_ScanProduct")
    if not (UE.valid(cls) and UE.valid(wbl) and UE.valid(ksl) and UE.valid(box)) then return false end
    local line = nil
    pcall(function() line = wbl:Create(w, cls, pc) end)
    if not UE.valid(line) then return false end
    -- The setters the game's own function uses (KismetSystemLibrary *ByName).
    pcall(function() ksl:SetStringPropertyByName(line, FName("Name"), name) end)
    pcall(function() ksl:SetDoublePropertyByName(line, FName("Price"), price) end)
    pcall(function() ksl:SetBytePropertyByName(line, FName("ProductType"), sort) end)
    if not pcall(function() box:AddChild(line) end) then return false end
    if tag ~= "" then
        local t = UE.TryGet(line, "txt_Tag")
        pcall(function() ksl:SetStringPropertyByName(line, FName("Tag text"), tag) end)
        if UE.valid(t) then
            pcall(function() t:SetText(FText(tag)) end)
            pcall(function() t:SetVisibility(0) end)   -- Visible: Construct collapsed it, finding no tags
        end
    end
    return true
end

--- Guest: one line of the host's bill. Returns its price, or nil.
local function addBillLine(w, line)
    local kind, name, price, sort, tag = line:match("^([pf])\t(.-)\t([%d%.%-]+)\t(%d+)\t(.*)$")
    if not kind then return nil end
    price, sort = tonumber(price), tonumber(sort)
    if kind == "f" then
        return UE.TryCall(w, "Add Fees to the list", name, price, sort) and price or nil
    end
    return addProductLine(w, name, price, sort, tag) and price or nil
end

local function onBill(fields)
    if not UE.IsClient() then return end
    local m = tillMachine()
    if not m then return end
    local w = screenWidget(m)
    if not w then return end
    local changed = false

    local list = {}
    for i = 1, tonumber(fields.c) or 0 do list[i] = fields["l" .. i] or "" end
    local sig = table.concat(list, "\n")
    if sig ~= billShown.lines then
        UE.TryCall(w, "Clear Scan Product list")
        local total, any = 0, false
        for _, line in ipairs(list) do
            local price = addBillLine(w, line)
            if price then total, any = total + price, true end
        end
        -- What the game's function does after each line: the total, at the
        -- bottom, and the bill's page.
        UE.TrySet(w, "Price Total", total)
        UE.TryCall(w, "Set Price Total to interface", total)
        if any then UE.TryCall(w, "Switch Widget Page", 1) end
        billShown.lines = sig
        changed = true
    end
    -- After the lines: adding one switches to the bill's page itself.
    -- "g" is the host's switcher INDEX; "Switch Widget Page" takes a page
    -- (Membership_Machine_Widget). Index and page are the same only for the
    -- desktop, the bill and the screensaver (0-2). Game build 26584658 added
    -- pages whose index differs (page 6, the customer -> index 3; page 5, the
    -- ban list) and are drawn from the host's records: replaying index 3 as
    -- page 3 selected nothing, never matched, and was switched again on every
    -- update (each switch also re-arms the screen's capture refresh).
    local page = tonumber(fields.g)
    if page and (page < 0 or page > 2) then page = nil end
    local switcher = UE.TryGet(w, "WidgetSwitcher")
    if page and tonumber(UE.TryGet(switcher, "ActiveWidgetIndex")) ~= page then
        UE.TryCall(w, "Switch Widget Page", page)
        changed = true
    end
    for name, key in pairs({ ["txt_Member-name_checkoutpage"] = "n", ["txt_Member-Membership_checkoutpage"] = "m",
                             txt_desktop_date = "d", TextBlock_StoreName = "k" }) do
        if setText(UE.TryGet(w, name), fields[key]) then changed = true end
    end

    -- The screen itself. A guest at the till has it on already (its own
    -- Toggle Checkout Mode); it only follows the host's while it is not.
    local on, mine = fields.s == "1", screenOn(m)
    if (fields.s == "1" or fields.s == "0") and mine ~= nil and mine ~= on
       and (on or not GuestInput.atTill()) then
        UE.TryCall(m, "Set Rest Screen", not on)
        changed = true
    end
    if changed then UE.TryCall(m, "Refresh Monitor") end
end

local tillWasOn = false
local exitFix = nil   -- where this guest should be once the register lets go of them

--- Is this guest's own game in checkout mode at the register?
function GuestInput.atTill() return tillWasOn end

--- Leaving the register glides the player to its "PlayerLocation" projected
--- onto the navigation mesh (K2_ProjectPointToNavigation @7197), and when the
--- projection fails the Blueprint takes the zero vector instead. A guest has
--- no navigation mesh - it is built on the host - so MEASURED: every guest
--- leaving the register landed at the world origin, (0, 0, 92), outside the
--- store. Once the glide is over, a guest who is not near the register's exit
--- spot is put on it. (The guest's own movement is what the host follows.)
local function fixTillExit(m)
    if not exitFix then return end
    if os.clock() > exitFix.untilT then exitFix = nil return end
    if gliding(m, "Timeline Move User out Membership") then return end
    local pawn = UE.GetPawn()
    local at = nil
    pcall(function() at = UE.vec(pawn:K2_GetActorLocation()) end)
    if at then
        local dx, dy = at.X - exitFix.X, at.Y - exitFix.Y
        if math.sqrt(dx * dx + dy * dy) > 300 then
            pcall(UE.withHit, function(hit)
                pawn:K2_SetActorLocation({ X = exitFix.X, Y = exitFix.Y, Z = exitFix.Z + 92.0 }, false, hit, true)
            end)
            Log.info("till: left the register at the world origin (no navigation mesh on a guest) - " ..
                     "put back at the register's exit")
        end
    end
    exitFix = nil
end

--[[
    LEAVING ANY OTHER MACHINE. The office computer, the catalogue, the return
    desk, the staff book, the calendar, the popcorn, slush and cotton candy
    machines, the repair station, the store's name and level boards...
    eighteen classes, all MachineActor_C (bpdump grep "class \S+ :
    MachineActor_C"), share the till's glide from their base class
    (bp/MachineActor.txt): "Animation of Moving player out of Machine" eases
    the pawn to "Prefered Location where player get out of Machine" projected
    onto the navigation mesh (@4286), and to (0, 0, 100) when the projection
    fails - which on a guest it always does.

    REPORTED (live test, 15 Oct 2026, the guest's own recording): the guest
    got off the office computer and in the same second stood outside the map
    behind the store, on black nothing, with no way back in.

    "In Machine Mode" (not replicated: the guest's own copy) turns false only
    when that glide is over (@7812, its FinishedFunc), so a guest who is then
    far from the machine's exit spot is put on it, as at the till.
]]
local MACHINE       = "MachineActor_C"
local MACHINE_EVERY = 0.25     -- s between looks at the machines (a guest's own game only)
local MACHINE_NEAR  = 300.0    -- cm (XY) from the exit spot that counts as getting out fine
local machineNext   = 0
local machineIn     = nil      -- { obj, spot, name }: the machine this guest's game is using

local function exitSpotOf(machine)
    local spot = nil
    pcall(function()
        spot = UE.vec(UE.TryGet(machine, "Prefered Location where player get out of Machine"):K2_GetComponentLocation())
    end)
    return spot
end

local function tickMachines()
    local now = os.clock()
    if now < machineNext then return end
    machineNext = now + MACHINE_EVERY
    if machineIn then
        if UE.alive(machineIn.obj) and UE.TryGet(machineIn.obj, "In Machine Mode") == true then return end
        local was = machineIn
        machineIn = nil
        local pawn = UE.GetPawn()
        local at = nil
        pcall(function() at = UE.vec(pawn:K2_GetActorLocation()) end)
        if not (at and was.spot) then return end
        local dx, dy = at.X - was.spot.X, at.Y - was.spot.Y
        if math.sqrt(dx * dx + dy * dy) <= MACHINE_NEAR then return end
        pcall(UE.withHit, function(hit)
            pawn:K2_SetActorLocation({ X = was.spot.X, Y = was.spot.Y, Z = was.spot.Z + 92.0 }, false, hit, true)
        end)
        Log.info("%s: left it at (%.0f, %.0f, %.0f) - no navigation mesh on a guest - put back at its exit",
                 was.name, at.X, at.Y, at.Z)
        return
    end
    for _, m in ipairs(UE.findAll(MACHINE) or {}) do
        if UE.TryGet(m, "In Machine Mode") == true then
            local place = nil
            pcall(function() place = UE.vec(m:K2_GetActorLocation()) end)
            machineIn = { obj = m, spot = exitSpotOf(m), name = UE.ClassNameOf(m) or MACHINE, at = place,
                          -- Worked with the mouse pointer (its UI is on this screen),
                          -- or by looking around it (machines.lua)?
                          pointer = UE.TryGet(m, "Hide Cursor Interface while Using") == true,
                          -- ...or worked on this screen, its results sent (concessions.lua)?
                          localPlay = LOCAL_PLAY[UE.ClassNameOf(m) or ""] == true }
            Log.debug("using %s", machineIn.name)
            return
        end
    end
end

--- Is this guest's own game using a machine (the computer, the catalogue...)?
function GuestInput.inMachine() return machineIn ~= nil end
--- ...one whose clicks are on this screen's UI (the computer, the catalogue)?
function GuestInput.atScreenMachine()
    return machineIn ~= nil and (machineIn.pointer == true or machineIn.localPlay == true)
end
--- The machine this guest's game sits at: { name, at = its place, pointer }, or nil.
function GuestInput.machine() return machineIn end
--- The class of the machine this guest sits at ("ComputerScreen_C"), or nil.
function GuestInput.machineClass() return machineIn and machineIn.name or nil end

--- Guest: "Back to the store" (pausemenu.lua, rt.unstuck). The guest's own
--- character gets its collision and walking back - a machine can leave them
--- off - and the host, who has the tested move, is asked to put it beside the
--- host (action 12, backToStore above). Returns true when the host was asked.
function GuestInput.backToStore()
    if not UE.IsClient() then return false end
    local pawn = UE.GetPawn()
    if not UE.valid(pawn) then return false end
    walkAgain(pawn)
    machineIn, exitFix = nil, nil
    local at = nil
    pcall(function() at = UE.vec(pawn:K2_GetActorLocation()) end)
    local sent = Chan.sendAction(12, at or { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = 0, Roll = 0 }) > 0
    Log.info("back to the store: %s", sent and "asked the host to put me beside them" or "could not reach the host")
    return sent
end

--[[
    THE SKIN PICKER. When it opens on a guest's screen, what the guest picks
    is applied by the picker itself, UI_SkinMode "Material Selected_Event"
    (@4798) calling Set new Skin / Set new Mesh on the object - on the
    guest's own copy, which nobody else sees and the host's next skin list
    would undo. So the choice also goes to the host as action 8 (the object's
    place, the tool, the choice), where the same two setters run on the
    host's copy and skinsync.lua sends the result to everyone.
]]
local SKIN_PICKED = "/Game/VideoStore/core/widget/skin/UI_SkinMode.UI_SkinMode_C:Material Selected_Event"
local pickHooked, nextPickHook = false, 0
local picked = {}

local function hookSkinPicker(now)
    if pickHooked or now < nextPickHook then return end
    nextPickHook = now + 5
    -- RegisterHook needs the function to exist: the widget's class loads
    -- with the HUD that references it.
    if not UE.valid(StaticFindObject(SKIN_PICKED)) then return end
    pickHooked = pcall(function()
        RegisterHook(SKIN_PICKED, function(ctx, idParam)
            Log.guard("skin picker hook", function()
                local w = ctx
                pcall(function() w = ctx:get() end)
                local id = idParam
                pcall(function() id = idParam:get() end)
                local target = UE.TryGet(w, "To Which Actor the Skin UI is Apply")
                local tool = UE.TryGet(w, "Tool in use")
                local at = nil
                pcall(function() at = UE.vec(target:K2_GetActorLocation()) end)
                -- Only queued here: sent from the tick, like every hook's work.
                if at and type(id) == "number" and type(tool) == "number" and #picked < 16 then
                    picked[#picked + 1] = { loc = at, tool = tool, id = id }
                end
            end)
        end)
    end)
    if pickHooked then Log.info("skin picker: what a guest picks goes to the host") end
end

--------------------------------------------------------------------------
-- Build mode: a guest's placement preview
--------------------------------------------------------------------------
--[[
    THE PLACEMENT PREVIEW (bp/Player_Character.txt "Ghost Tick" @22384,
    bp/GhostMesh.txt, bp/MovingBox.txt Pickup @17551). Carrying packed
    furniture, a player sees a see-through copy of it where it would land,
    green or red. That is the pawn's own GhostMesh actor ("Ghost", spawned by
    every machine for itself at BeginPlay): MovingBox Pickup gives it the
    furniture's mesh, where it may stand (floor / wall / ceiling), its
    footprint and a starting rotation, and every frame the pawn's Look At
    Test asks the box "Does Show Ghost?" and runs Ghost Tick - a trace from
    the camera, Set Visibility of Ghost, and the placement test that turns it
    red or green and puts the "place" hint on the HUD.

    A guest saw none of it. The pick-up runs on the host (the replays above),
    so it was the HOST's copy of the guest's ghost that got the mesh, hidden
    there (hideGhost). And the guest's own pawn cannot drive its own ghost:
    the box answers every Ghost_C question from what it holds ("Objects in
    Inventory", a Blueprint variable that never replicates - empty on a
    guest), so Does Show Ghost? is false and Look At Test never reaches Ghost
    Tick. Filling the guest's box is no way out: its own Throw (a guest's
    click also runs locally) would then move the guest's copy of the
    furniture, and packed pieces all wait at one spot (0, 0, -5000, MovingBox
    "Store the Object"), so the right copy cannot be told from the others.

    So the host tells this guest what its pick-up gave the host's copy of the
    ghost - the mesh, the floor / wall / ceiling flags, the footprint, the
    rotation - and the furniture's class. The guest gives its own ghost the
    same, and while it carries the box runs the pawn's own Ghost Tick every
    frame, right after the pawn's tick (a hook on its ReceiveTick: a
    Blueprint function's hook runs after the function). Ghost Tick asks the
    object it is handed whether to snap to the grid and how to tilt the trace
    (a shelf aims 5 degrees lower); handed the furniture class's default
    object, the preview lands where the host will put the piece. The mouse
    wheel turns the guest's preview (the box's Rotate runs locally); that
    rotation goes to the host (action 10), which is where it is placed.
]]
local ghostSent = {}        -- host: guest controller name -> { sig, at }
local GHOST_RESEND = 2.0
-- Look At Test's reach for each tool (Player_Character @23988).
local TRACE_REACH = { [0] = "Hand Tool Trace - Distance", [1] = "Move Tool Trace - Distance" }
local GHOST_FN = "/Game/VideoStore/core/pawn/Player_Character.Player_Character_C:ReceiveTick"

--- Host: the furniture packed in the box a guest's pawn holds.
local function carriedFurniture(pawn)
    local hold = UE.TryGet(pawn, "Object Hold")
    if not UE.alive(hold) then return nil end
    local inv = UE.TryGet(hold, "Objects in Inventory")
    if inv == nil then return nil end
    local item = nil
    pcall(function()
        if #inv > 0 then
            item = UE.unwrap(inv[1])             -- not item:get(): ~1 ms on an object (ue.lua)
        end
    end)
    return UE.alive(item) and item or nil
end

--- Host: what this guest's preview should be, to that guest when it changes.
function sendGhost(pc, pawn, now)
    local key = pc:GetFullName()
    local fields = { h = "0" }
    local item = carriedFurniture(pawn)
    local g = UE.TryGet(pawn, "Ghost")
    if item and UE.alive(g) then
        local mesh = UE.pathOf(UE.TryGet(g, "Mesh"))
        local cls = nil
        pcall(function() cls = item:GetClass() end)
        local clsPath = classPath(cls)
        if mesh and clsPath then
            local r = UE.rot(UE.TryGet(g, "Ghost Rotation")) or { Pitch = 0, Yaw = 0, Roll = 0 }
            local function flag(prop) return UE.TryGet(g, prop) == true and "1" or "0" end
            fields = { h = "1", m = mesh, c = clsPath,
                       p = flag("Can be place on Floor") .. flag("Can be place on Wall") .. flag("Can be place on Ceilling"),
                       r = ("%.2f,%.2f,%.2f"):format(r.Pitch, r.Yaw, r.Roll) }
            -- The footprint: the furniture's own navigation blocker, copied
            -- onto the ghost by the pick-up (Set NavCollision Zone).
            local zone = UE.TryGet(g, "NavCollisionZone")
            local l = UE.vec(UE.TryGet(zone, "RelativeLocation"))
            local zr = UE.rot(UE.TryGet(zone, "RelativeRotation"))
            local s = UE.vec(UE.TryGet(zone, "RelativeScale3D"))
            if l and zr and s then
                fields.z = ("%d;%.2f,%.2f,%.2f;%.2f,%.2f,%.2f;%.3f,%.3f,%.3f"):format(
                    UE.TryGet(zone, "bVisible") == true and 1 or 0,
                    l.X, l.Y, l.Z, zr.Pitch, zr.Yaw, zr.Roll, s.X, s.Y, s.Z)
            end
        end
    end
    local sig = table.concat({ fields.h, fields.m or "", fields.c or "", fields.p or "",
                               fields.r or "", fields.z or "" }, "|")
    local last = ghostSent[key]
    local every = fields.h == "1" and GHOST_RESEND or 10.0
    if last and last.sig == sig and (now - last.at) < every then return end
    if Chan.sendTo(pc, "ghost", fields) then ghostSent[key] = { sig = sig, at = now } end
end

--- Host: the guest turned the furniture (action 10). Its Throw reads the
--- ghost's rotation, so that is what is set; sendGhost tells the guest back.
function rotateGhost(pawn, r)
    local g = UE.TryGet(pawn, "Ghost")
    if not (r and UE.alive(g)) then return end
    pcall(function()
        g["Set Rotation of Ghost"](g, UE.rotArg({ Pitch = r.Pitch, Yaw = r.Yaw, Roll = 0 }))
    end)
end

-- Guest ---------------------------------------------------------------------

local ghost = {
    want = nil,          -- the host's last word on this player's preview
    applied = nil,       -- what this player's ghost was given (mesh, flags, footprint)
    drive = false,       -- the frame hook runs Ghost Tick
    pawnAddr = nil,      -- this player's pawn, by address (never held across frames)
    cdo = nil, cdoUntil = 0,   -- the furniture's class default and how long it may be used
    agreedYaw = nil, turnedAt = -1e9,
    hooked = false, hookTried = -1e9, firedAt = -1e9, driveSince = 0,
    errors = 0, off = false, loadFailed = {},
}

local function yawDiff(a, b)
    local d = (a - b) % 360
    return d > 180 and 360 - d or d
end

local function parseRot(s)
    local p, y, r = (s or ""):match("^([%d%.%-]+),([%d%.%-]+),([%d%.%-]+)$")
    if not p then return nil end
    return { Pitch = tonumber(p), Yaw = tonumber(y), Roll = tonumber(r) }
end

--- The frame hook: right after this player's pawn ticked (its own Look At
--- Test included), the pawn's own Ghost Tick. Everything in pcall - a hook
--- callback that throws is dropped by UE4SS for good.
local function onPawnTick(ctx)
    ghost.firedAt = os.clock()
    if not ghost.drive then return end
    pcall(function()
        local pawn = ctx
        pcall(function() pawn = ctx:get() end)
        if pawn:GetAddress() ~= ghost.pawnAddr then return end
        local hold = pawn["Object Hold"]
        if not (hold and hold:IsValid()) then return end
        -- First what Look At Test asks before it draws a preview (@24110):
        -- looking at something one could use instead (a shelf's slot, the
        -- counter) there is none - and the host, asking the same, would throw
        -- the box rather than place it there. MEASURED: without this the
        -- guest saw green on the counter where the host refused.
        local show = {}
        local tool = pawn["Current Tool in hand"]
        local reach = pawn[TRACE_REACH[tool] or "Skin Tool Trace - Distance"] or 200
        local looked = pawn["ref Object Look At"]
        if looked and looked:IsValid() then reach = reach + 50 end
        pawn["Trace from Camera for LookAt Ghost"](pawn, { X = 1.0, Y = 2.0, Z = 2.0 }, reach, 0, show)
        UE.releaseOut(show)
        if UE.field(show, "Show Ghost") ~= true then
            pawn.Ghost["Set Visibility of Ghost"](pawn.Ghost, false)
            return
        end
        local arg = hold
        if ghost.cdo and os.clock() < ghost.cdoUntil then arg = ghost.cdo end
        if pcall(function() pawn["Ghost Tick"](pawn, arg) end) then
            ghost.errors = 0
        else
            ghost.errors = ghost.errors + 1
            if ghost.errors > 30 then
                ghost.drive, ghost.off = false, true
            end
        end
    end)
end

--- Hook the pawn's ReceiveTick once, and again if the class was reloaded
--- (a new world): a hook that stopped firing belongs to a function that
--- is gone.
local function hookPawnTick(now)
    if ghost.hooked and (now - ghost.firedAt) < 3 then return true end
    if ghost.hooked and (now - ghost.driveSince) < 3 then return true end   -- give it a moment
    if now - ghost.hookTried < 5 then return ghost.hooked end
    ghost.hookTried = now
    if not UE.valid(StaticFindObject(GHOST_FN)) then return false end
    ghost.hooked = pcall(RegisterHook, GHOST_FN, onPawnTick)
    ghost.firedAt = now
    if ghost.hooked then Log.debug("build mode: placement preview hooked to the pawn's tick") end
    return ghost.hooked
end

--- The footprint the host's ghost wears (Set NavCollision Zone takes an
--- FTransform; this sets the same parts one by one). The placement test
--- reads it, so red and green come out as on the host.
local function setFootprint(g, z)
    local zone = UE.TryGet(g, "NavCollisionZone")
    if not UE.valid(zone) then return end
    local vis, lx, ly, lz, rp, ry, rr, sx, sy, sz = (z or ""):match(
        "^([01]);([%d%.%-]+),([%d%.%-]+),([%d%.%-]+);([%d%.%-]+),([%d%.%-]+),([%d%.%-]+);([%d%.%-]+),([%d%.%-]+),([%d%.%-]+)$")
    local on = vis == "1"
    if on then
        pcall(UE.withHit, function(hit)
            zone:K2_SetRelativeLocationAndRotation({ X = tonumber(lx), Y = tonumber(ly), Z = tonumber(lz) },
                UE.rotArg({ Pitch = tonumber(rp), Yaw = tonumber(ry), Roll = tonumber(rr) }), false, hit, true)
        end)
        pcall(function() zone:SetRelativeScale3D({ X = tonumber(sx), Y = tonumber(sy), Z = tonumber(sz) }) end)
    end
    pcall(function() zone:SetVisibility(on, false) end)
    local child = UE.TryGet(zone, "ChildActor")
    if UE.alive(child) then pcall(function() child:SetActorEnableCollision(on) end) end
end

local function stopGhost(pawn)
    if ghost.drive or ghost.applied then
        local g = UE.alive(pawn) and UE.TryGet(pawn, "Ghost") or nil
        if UE.alive(g) then UE.TryCall(g, "Set Visibility of Ghost", false) end
    end
    ghost.drive, ghost.applied, ghost.cdo, ghost.agreedYaw = false, nil, nil, nil
end

--- Guest, every tick: set this player's ghost up as the host's is, keep the
--- frame hook fed, and send a turn of the furniture to the host.
local function tickGhost(now)
    local pawn = UE.GetPawn()
    local want = ghost.want
    local hold = UE.alive(pawn) and UE.TryGet(pawn, "Object Hold") or nil
    local g = UE.alive(pawn) and UE.TryGet(pawn, "Ghost") or nil
    if ghost.off or (cfg and cfg.GuestBuildPreview == false)
       or not (want and want.h == "1" and UE.alive(hold) and UE.alive(g)) then
        stopGhost(pawn)
        return
    end
    pcall(function() ghost.pawnAddr = pawn:GetAddress() end)
    if not ghost.drive then ghost.driveSince = now end
    if not hookPawnTick(now) then return end

    -- Set up as MovingBox Pickup does it on the host.
    local sig = table.concat({ want.m or "", want.p or "", want.z or "" }, "|")
    if ghost.applied ~= sig then
        local mesh = nil
        if (now - (ghost.loadFailed[want.m] or -1e9)) > 10 then
            mesh = UE.load(want.m)
            if not mesh then ghost.loadFailed[want.m] = now end
        end
        if not mesh then return end
        pcall(function() g["Set Ghost Mesh"](g, mesh) end)
        local p = want.p or "000"
        UE.TryCall(g, "Set placement", p:sub(1, 1) == "1", p:sub(2, 2) == "1", p:sub(3, 3) == "1")
        setFootprint(g, want.z)
        ghost.applied = sig
        if not ghost.announced then
            ghost.announced = true
            Log.info("build mode: your placement preview is drawn here (%s)", tostring(want.m):match("([^%./]+)$"))
        end
    end

    -- The furniture's class default, for the frames until the next tick. Used
    -- only while a live piece of that class is in the world: that pins the
    -- class, and so its default, until it is looked for again.
    ghost.cdo = nil
    local short = (want.c or ""):match("%.([^%.]+)$")
    if short then
        UE.knowClass(short, want.c)
        local inst = UE.findFirst(short)
        local cdo = nil
        if inst then
            pcall(function() cdo = inst:GetClass():GetCDO() end)
            -- By path where UE4SS has no GetCDO (once a tick, memoized).
            if not UE.valid(cdo) then cdo = UE.findObject((want.c:gsub("%.([^%.]+)$", ".Default__%1"))) end
        end
        if UE.valid(cdo) then ghost.cdo, ghost.cdoUntil = cdo, os.clock() + 0.35 end
    end

    -- The rotation: the host's, unless this player has just turned it here.
    local hostR = parseRot(want.r)
    local mine = UE.rot(UE.TryGet(g, "Ghost Rotation"))
    if hostR and mine then
        local function setRot(r)
            pcall(function() g["Set Rotation of Ghost"](g, UE.rotArg(r)) end)
            ghost.agreedYaw = r.Yaw
        end
        if ghost.agreedYaw == nil then
            setRot(hostR)
        elseif yawDiff(mine.Yaw, ghost.agreedYaw) > 0.5 then
            if now - ghost.turnedAt > 0.2 then
                Chan.sendAction(10, { X = 0, Y = 0, Z = 0 }, { Pitch = mine.Pitch, Yaw = mine.Yaw, Roll = 0 })
                ghost.agreedYaw, ghost.turnedAt = mine.Yaw, now
            end
        elseif yawDiff(hostR.Yaw, ghost.agreedYaw) > 0.5 and now - ghost.turnedAt > 1.0 then
            setRot(hostR)
        end
    end
    ghost.drive = true
end

local function onGhost(fields)
    if not UE.IsClient() then return end
    ghost.want = fields
end

--- What the guest's own game did that the host must hear about: it left the
--- till (W is the machine's binding, not the pawn's), or the player picked a
--- skin.
--[[
    THE OTHER PLAYERS' LOOK-AT, ON A GUEST. The reverse of tickHost's stop:
    on a guest the HOST's pawn (and any other guest's) runs its Blueprint
    tick too - ReceiveTick is Look At Test (Player_Character @23711), with no
    IsLocallyControlled anywhere. What that pawn looks at gets
    PlayerIsLookingAt / PlayerIsNOTLookingAt, which call the HUD library's
    Change the Cursor of Style / Toggle Cursor Visiblity (Calendar_Machine,
    MachineActor @3300, @9632...). On a guest the HUD stand-in answers those
    for THIS player's HUD, so the guest's crosshair changed and hid with
    whatever the host looked at - most of all at the calendar, where the
    host's camera is up against the screen (user report, 1.9.6). The tick
    is stopped here as on the host; the body's turning (bodies.lua) is driven
    from this player's own tick instead.
]]
local REMOTE_EVERY = 1.0
local remoteNext = 0
local remoteStopped = {}     -- full name -> true

function GuestInput.remoteTicksStopped() return UE.IsClient() end

local function stopRemoteTicks()
    local now = os.clock()
    if now < remoteNext then return end
    remoteNext = now + REMOTE_EVERY
    local mine = UE.GetPawn()
    if not UE.alive(mine) then return end
    for _, p in ipairs(UE.findAll("Player_Character_C") or {}) do
        if UE.alive(p) and not UE.sameObject(p, mine) then
            local key = nil
            pcall(function() key = p:GetFullName() end)
            if key and not remoteStopped[key] then
                if pcall(function() p:SetActorTickEnabled(false) end) then
                    remoteStopped[key] = true
                    stats.remoteStopped = (stats.remoteStopped or 0) + 1
                end
            end
        end
    end
end
GuestInput._stopRemoteTicks = function() remoteNext = 0 stopRemoteTicks() end   -- tests

--[[
    THE PICKER AFTER A MODEL PICK. FOUND in the game (4 Dec 2026, 1.9.8 rig):
    a model picked in a guest's list (UI_SkinMode "Material Selected_Event"
    @5103, tool 2) broadcasts "Init Set New Mesh"; the HUD's "Init Mesh UI
    Event" (@0-@241) removes both lists and runs "Refresh Material UI" - the
    pawn's mesh-tool trace again, which reopens the lists for the new model.
    On a guest that trace runs outside the stand-in, so nothing opens, and
    the HUD is left "In Skin UI" with the design-mode keys on: no picker, no
    Quit button, and no walking (the walk mapping is off in design mode).
    So when the guest's HUD is in its skin UI with no list up, the picker is
    opened again the guest's way (openSkinPicker, in the stand-in); if that
    cannot (looking at nothing now), the HUD's own Quit Skin UI ends design
    mode, as the X would.
]]
local watch = { since = nil, tries = 0 }
function GuestInput._pickerWatch(now, hud)
    if now < (watch.nextLook or 0) then return end
    watch.nextLook = now + 0.1
    local w = hud or Hud.find()
    if not w or UE.TryGet(w, "In Skin UI") ~= true
            or UE.valid(UE.TryGet(w, "Mesh UI")) or UE.valid(UE.TryGet(w, "Material UI")) then
        watch.since, watch.tries = nil, 0
        return
    end
    -- A shelf title's editor stays up through a model pick (storeedits.lua
    -- opens it once per picker); it is no list, and quitting closes it too.
    -- SEEN: with this check here the guest stayed stuck behind that editor.
    watch.since = watch.since or now
    if now - watch.since < 0.2 then return end      -- the game's own next tick first
    if watch.tries < 2 then
        watch.tries, watch.since = watch.tries + 1, now
        openSkinPicker()
        return
    end
    UE.TryCall(w, "Quit Skin UI")
    stats.pickerQuit = (stats.pickerQuit or 0) + 1
    watch.since, watch.tries = nil, 0
end

function GuestInput.tickGuest()
    if not UE.IsClient() then
        tillWasOn = false
        return
    end
    Log.guard("other players' look-at (guest)", stopRemoteTicks)
    require("guesterrors").tick()       -- this game's own refusals, not shown twice
    local m = tillMachine()
    local on = m ~= nil and UE.TryGet(m, "Player In Checkout Mode") == true
    if tillWasOn and not on then
        -- Off the till however it happened: its profile screen is shut too.
        if m and UE.TryGet(m, "Player is in UI mode") == true then UE.TrySet(m, "Player is in UI mode", false) end
        sendTill(7)
        local spot = nil
        pcall(function() spot = UE.vec(UE.TryGet(m, "PlayerLocation"):K2_GetComponentLocation()) end)
        if spot then exitFix = { X = spot.X, Y = spot.Y, Z = spot.Z, untilT = os.clock() + 5 } end
    elseif on and not tillWasOn then
        -- On the register by this game's own doing (or the host's word):
        -- the host takes it from this, not from guessing at clicks.
        sendTill(28)
    end
    tillWasOn = on
    if m then fixTillExit(m) end
    -- Every other machine, the same way (above).
    tickMachines()
    -- ...and the host told about it, when its contents are there (machines.lua).
    Log.guard("machines (guest)", require("machines").tickGuest, os.clock())
    Log.guard("concessions (guest)", require("concessions").tickGuest, os.clock())

    if heldDrawer and not require("tillmoney").holding() then
        local fields = heldDrawer
        heldDrawer = nil
        Log.guard("cash drawer (held)", onDrawer, fields)
    end
    hookSkinPicker(os.clock())
    Log.guard("design tool picker (guest)", GuestInput._pickerWatch, os.clock())
    -- Presses, from the game's own input events (above); again after a map
    -- load, when the class - and its functions - are new objects.
    if os.clock() >= nextEventHook then
        nextEventHook = os.clock() + 5
        require("safety").guard(EVENT_OP, hookEvents)
    end
    if #picked > 0 then
        local batch = picked
        picked = {}
        for _, p in ipairs(batch) do
            Chan.sendAction(8, p.loc, { Pitch = p.tool, Yaw = p.id, Roll = 0 })
        end
    end

    -- Carrying furniture: the placement preview (build mode, above).
    Log.guard("placement preview", tickGhost, os.clock())
end

function GuestInput.stats() return stats end

-- For machines.lua: the till's ways of running something as a guest.
GuestInput.asGuest, GuestInput.settleGlide, GuestInput.clearHostHints = asGuest, settleGlide, clearHostHints
GuestInput._replay = replay          -- tests

-- For the dev bridge only: a press exactly as the key poll makes it.
GuestInput._onPress = onPress
GuestInput._openSkinPicker, GuestInput._hud = openSkinPicker, Hud   -- tests
GuestInput._hookEvents = hookEvents
GuestInput._forgetPresses = function() fired, hookSent = {}, {} end
GuestInput._newPress = function(code) return newPress(code) end          -- tests
GuestInput._release = function(code) onRelease(code) end     -- tests: the Completed hook firing
GuestInput._endHooked = function(code, on) endHooked[code] = on end      -- tests
GuestInput._tillBurst = function() tillBurstUntil = os.clock() + TILL_BURST end

function GuestInput.reset()
    require("machines").reset()
    tickStopped = {}
    remoteStopped, remoteNext = {}, 0
    toolSent = {}
    announced = false
    lastLocalPress = -1e9
    tillUser, tillWasOn, exitFix = nil, false, nil
    machineIn, machineNext = nil, 0
    held, heldNext = {}, 0
    drawerSent, drawerSentAt, drawerNext = nil, 0, 0
    billNext, billQuick, billSent, billSentAt = 0, nil, nil, 0
    billShown = { lines = nil }
    picked = {}
    ghostSent = {}
    -- The ReceiveTick hook stays registered (UE4SS keeps it); the rest starts over.
    ghost.want, ghost.applied, ghost.drive, ghost.cdo, ghost.agreedYaw = nil, nil, false, nil, nil
    ghost.errors, ghost.off, ghost.loadFailed = 0, false, {}
end

function GuestInput.init(config)
    cfg = config
    require("guesterrors").init()
    Chan.onAction(function(pc, code, loc, rot, seq)
        -- Every guest action inside the host guard as a whole: the paths
        -- that run the host's handlers with no window of their own (the
        -- office computer, the calendar, a skin choice) are looked at too,
        -- and the windows inside it are covered once, by this one.
        Log.guard("guest action", function()
            return require("hostguard").wrap(pc, function() return replay(pc, code, loc, rot) end)
        end)
        -- What the guest now has in hand and stacked, as the answer to that
        -- press (carrysync.lua: the guest's game is put right at once).
        if seq and (code == 1 or code == 2 or code == 25) then
            Log.guard("carrying: the answer to a guest's press", require("carrysync").answer, pc, seq)
        end
        -- The same tick's sendDrawer / sendBill (tickHost runs after the pump)
        -- already see what the press did.
        if tillUser then tillBurstUntil = os.clock() + TILL_BURST end
    end)
    Chan.on("me", function(fields) Log.guard("guest tool", onMe, fields) end)
    Chan.on("till", function(fields) Log.guard("cash drawer", onDrawer, fields) end)
    Chan.on("bill", function(fields) Log.guard("register screen", onBill, fields) end)
    Chan.on("ghost", function(fields) Log.guard("placement preview", onGhost, fields) end)
    GuestInput.bindKeys()
end

return GuestInput
