--[[
    Rewind Together - the store's small editors: a guest edits on its own
    screen, the store changes for everyone

    WHAT WAS WRONG (bp full-20261203). Three things in the store are edited
    in an editor of their own, each opened by a click with the design tool
    (its Init Mesh / Init Skin Flow):
      * a text sign: TextSign "Create Text UI Interface" makes
        UI_Skinmode_Command_TEXT_UI with no owner, adds it to the viewport
        and sets UI-only input on player 0 (@0-@251); its Committed is
        "Commited Text UI(Text)": User Text = Text, Update Text (@0-@27);
      * a poster frame: PosterFrame "Create SKU Interface"
        (UI_Skinmode_Command_SKU_UI, same way, @0-@278); its Committed is
        "SKU Command Button Committed(SKU)": Specific SKU = SKU, Apply
        Material based on SKU (@43-@70), and Random sets 0 and lets Apply
        pick one (@43-@66, @3762);
      * a shelf's title: Shelve "Create Shelve Title Designer UI" makes
        UI_Designer_ShelveTitleID (@430-@740), whose visibility box calls
        Shelve "Event Shelf Title Visiblity(Visible)" (@864, @23).
    Replayed on the host, a guest's design-tool click opened these on the
    HOST's screen with the host's input taken (3 Dec 2026 audit, F8). Since
    1.9.6 that click is not replayed (guestinput.lua: the design tool's click
    only opens a picker), so the guest's own game opens the editor, on the
    guest's screen - and what the guest chose stayed on the guest's copy.

    WHAT THIS DOES
      * GUEST: Blueprint hooks on those three commits (never an engine
        function - PROJECT.md). Only while that editor is open on this screen
        (its widget is set on the actor: a commit the game runs on load is
        not an edit). The result goes to the host on the guest's name route
        (character.lua sendName) - the text, the poster's SKU as the game
        resolved it (a tick later, so a random pick is the real one), or the
        title's visibility - with the actor's place.
      * HOST: the same function on the host's actor at that place: the
        store changes there, and is saved there. Then every guest is told
        (sedit) and does the same on its copy. The host's own edits go to
        the guests the same way.
    OPENING THE EDITOR ON A GUEST (SEEN in the game, 3 Dec 2026, a guest's
    design-tool click on a text sign): the guest got the materials list and
    never the text box. Each of the three Init Mesh Flows starts with
    Cast<Core_Gamemode_C>(GetGameMode) (TextSign @2803-@2889, PosterFrame
    @6084-@6170, Shelve @6114-@6200), and a guest has no GameMode - the HUD
    stand-in (RewindNative.cpp) answers only a call followed by
    ToInterface<UI_Interface_C>, on purpose, so the flow ends there. So the
    guest does what the flow would have done next, on its own screen:
    when Init Mesh Flow ran for one of the three inside the guest's own
    picker trace (guestinput.lua openSkinPicker), the picker was not up
    before and is up now, the actor's own Create function opens the editor
    (the same call the flow makes: TextSign @3221, Shelve @6546 - the shelf
    only with its title shown, @6532). SEEN: the text box on the guest,
    typed, sent and applied on the host; a shelf title hidden on both.
    A POSTER never gets one (SEEN): its Init Skin Flow is empty (PosterFrame
    @7521), so no picker comes up on a guest, and an SKU editor with no
    picker would leave the guest no way out - none is opened. Its entry is
    kept for when a picker does come up. The flow's other half - closing it when the picker
    is quit - is a delegate bound on the GameMode (@3135-@3158), which a
    guest does not have: the editor is closed here when the guest's picker
    closes (the HUD's Quit Skin UI gives the game its input back,
    UI_Player_Interface @504; Remove only takes the editor off the screen).
    The guest's key presses are not forwarded while it is open: it is
    typing.

    Nothing engine is kept across ticks: actors by path, found again by place.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")
local Chan   = require("rpcchan")

local StoreEdits = {}

local PREFIX  = "RTSE:"
local OP_HOOK = "watching the store's small editors (text sign, poster, shelf title)"
local OP_DO   = "applying a store edit made on another screen"
local NEAR    = 60.0        -- cm: the same actor on both copies
local RETRY   = 5.0

local EDITS = {
    text = { fn = "/Game/VideoStore/asset/prop/decoration/TextSign/TextSign.TextSign_C:Commited Text UI",
             cls = "TextSign_C", ui = "UI Text Command" },
    sku = { fn = "/Game/VideoStore/asset/prop/PosterFrame/PosterFrame.PosterFrame_C:SKU Command Button Committed",
            cls = "PosterFrame_C", ui = "UI SKU Command" },
    random = { fn = "/Game/VideoStore/asset/prop/PosterFrame/PosterFrame.PosterFrame_C:Random SKU Command Button Committed",
               cls = "PosterFrame_C", ui = "UI SKU Command", as = "sku" },
    title = { fn = "/Game/VideoStore/asset/prop/shelve/Shelve.Shelve_C:Event Shelf Title Visiblity",
              cls = "Shelve_C", ui = "Shelve Title UI" },
}

-- The editors a guest's game cannot open itself (see above): the Init Mesh
-- Flow that would have, and the actor's own functions that open and close it.
local OPENERS = {
    text  = { flow = "/Game/VideoStore/asset/prop/decoration/TextSign/TextSign.TextSign_C:Init Mesh Flow",
              create = "Create Text UI Interface", remove = "Remove Text UI", ui = "UI Text Command" },
    -- Not reached today: a poster brings up no picker on a guest (above).
    sku   = { flow = "/Game/VideoStore/asset/prop/PosterFrame/PosterFrame.PosterFrame_C:Init Mesh Flow",
              create = "Create SKU Interface", remove = "Remove SKU Interface", ui = "UI SKU Command" },
    title = { flow = "/Game/VideoStore/asset/prop/shelve/Shelve.Shelve_C:Init Mesh Flow",
              create = "Create Shelve Title Designer UI", remove = "Remove Shelve Title Designer UI",
              ui = "Shelve Title UI", only = "Shelve Title exist and Visible" },
}

local hooked, nextTry = {}, 0
local pending = {}          -- { path, kind, v } to send on the next tick
local stats = { sent = 0, applied = 0, told = 0, missed = 0, opened = 0, closed = 0 }
local applying = false
local flowed = nil          -- guest: { path, kind } an Init Mesh Flow that ran inside the picker trace
local editor = nil          -- guest: { path, kind } the editor this module opened, while it is open

local function hex(s) return (s:gsub(".", function(c) return ("%02x"):format(c:byte()) end)) end
local function unhex(h) return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)) end

local function placeOf(a)
    local v = nil
    pcall(function() v = UE.vec(a:K2_GetActorLocation()) end)
    return v
end

local function textOf(t)
    local s = nil
    pcall(function() s = t:ToString() end)
    return type(s) == "string" and s or nil
end

local function valueOf(kind, actor, v)
    if kind == "sku" then return tostring(math.floor(tonumber(UE.TryGet(actor, "Specific SKU")) or 0)) end
    if kind == "text" then return hex((textOf(UE.TryGet(actor, "User Text")) or ""):sub(1, 200)) end
    if kind == "title" then return v and "1" or "0" end
end

local function encode(kind, at, value)
    return ("%s|%.0f|%.0f|%.0f|%s"):format(kind, at.X, at.Y, at.Z, value)
end

local function decode(s)
    local kind, x, y, z, value = (s or ""):match("^(%a+)|(%-?%d+)|(%-?%d+)|(%-?%d+)|(%x*)$")
    if not (kind and EDITS[kind] and not EDITS[kind].as) then return nil end
    if #value > 400 then return nil end
    return kind, { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }, value
end

--------------------------------------------------------------------------
-- Watching this screen's own editors
--------------------------------------------------------------------------

local function onCommit(kind, ctx, p1)
    if applying then return end                       -- our own apply, not an edit here
    local e = EDITS[kind]
    local actor = nil
    pcall(function() actor = ctx:get() end)
    if not UE.alive(actor) then return end
    -- The editor open on this screen: a commit from anywhere else (a load)
    -- is not this player's edit.
    if not UE.valid(UE.TryGet(actor, e.ui)) then return end
    local v = nil
    if kind == "title" then pcall(function() v = p1:get() end) end
    pending[#pending + 1] = { path = UE.pathOf(actor), kind = e.as or kind, v = v == true }
end

--- Guest: an Init Mesh Flow ran here - remembered for the picker trace
--- that made it (StoreEdits.afterTrace).
local function onFlow(kind, ctx)
    if not UE.IsClient() then return end
    local actor = nil
    pcall(function() actor = ctx:get() end)
    if UE.alive(actor) then flowed = { path = UE.pathOf(actor), kind = kind } end
end

local function hookAll()
    for kind, e in pairs(EDITS) do
        if not hooked[e.fn] and UE.valid(StaticFindObject(e.fn)) then
            local ok, err = pcall(RegisterHook, e.fn, function(ctx, p1)
                Log.guard("a store edit on this screen", onCommit, kind, ctx, p1)
            end)
            if ok then hooked[e.fn] = true
            else Log.warn("%s: could not hook %s (%s)", OP_HOOK, kind, tostring(err)) end
        end
    end
    for kind, o in pairs(OPENERS) do
        if not hooked[o.flow] and UE.valid(StaticFindObject(o.flow)) then
            local ok, err = pcall(RegisterHook, o.flow, function(ctx)
                Log.guard("a guest's design-tool click on a sign, poster or shelf", onFlow, kind, ctx)
            end)
            if ok then hooked[o.flow] = true
            else Log.warn("%s: could not hook %s's Init Mesh Flow (%s)", OP_HOOK, kind, tostring(err)) end
        end
    end
end

--------------------------------------------------------------------------
-- Guest: the editor its own game cannot open
--------------------------------------------------------------------------

--- The guest's design-tool picker is up (the HUD's "In Skin UI").
local function pickerUp()
    local w = require("hud").find()
    return w ~= nil and UE.TryGet(w, "In Skin UI") == true
end

--- Before guestinput runs the pawn's trace for the picker: what was up.
function StoreEdits.beforeTrace()
    flowed = nil
    return { picker = pickerUp() }
end

--- After it: the editor the game's Init Mesh Flow would have opened. Only
--- when the picker was not up before (the flow opens it only then, @2899)
--- and is up now - quitting the picker is what gives the guest its input
--- back, so an editor is never left with no way out.
function StoreEdits.afterTrace(before)
    local f = flowed
    flowed = nil
    if not (f and UE.IsClient() and before and not before.picker) or editor then return false end
    local o = OPENERS[f.kind]
    local actor = UE.findObject(f.path)
    if not (o and UE.alive(actor)) or UE.valid(UE.TryGet(actor, o.ui)) then return false end
    if o.only and UE.TryGet(actor, o.only) ~= true then return false end
    if not pickerUp() then return false end
    UE.TryCall(actor, o.create)
    if not UE.valid(UE.TryGet(actor, o.ui)) then return false end
    -- The way out. The editor takes the keyboard (UI-only input on its box),
    -- so the key that quits the picker never reaches the HUD (its Quit Skin
    -- UI runs from an input action, UI_Player_Interface @980-@1010); in the
    -- game the editor comes with the MESH picker, whose Quit button shows
    -- (UI_SkinMode @4650: Tool in use == 2). A guest gets the material picker
    -- (its Init Mesh Flow stopped at the cast), so its own Quit button is
    -- turned on. SEEN: the guest stuck in the text box until it was; with it,
    -- the click quit the picker, the editor closed, the guest walked on.
    local w = require("hud").find()
    local picker = w and (UE.TryGet(w, "Material UI") or UE.TryGet(w, "Mesh UI")) or nil
    if UE.valid(picker) then UE.TryCall(picker, "Toggle Quit button", true) end
    editor = { path = f.path, kind = f.kind }
    stats.opened = stats.opened + 1
    Log.debug("store edits: the %s editor opened on this screen", f.kind)
    return true
end

--- The editor this module opened is up (guestinput: keys are typing).
function StoreEdits.editing()
    return editor ~= nil
end

--- Closed with the picker, or gone with its actor.
local function closeEditor(force)
    if not editor then return end
    local o = OPENERS[editor.kind]
    local actor = UE.findObject(editor.path)
    if not (UE.alive(actor) and UE.valid(UE.TryGet(actor, o.ui))) then
        editor = nil                                   -- closed already (or the actor is gone)
        return
    end
    if force or not pickerUp() then
        UE.TryCall(actor, o.remove)
        editor = nil
        stats.closed = stats.closed + 1
    end
end

--------------------------------------------------------------------------
-- Applying one, on any copy
--------------------------------------------------------------------------

local function nearest(cls, at)
    local best, bestD = nil, NEAR * NEAR
    for _, a in ipairs(UE.findAll(cls) or {}) do
        local p = UE.alive(a) and placeOf(a) or nil
        if p then
            local dx, dy, dz = p.X - at.X, p.Y - at.Y, p.Z - at.Z
            local d = dx * dx + dy * dy + dz * dz
            if d <= bestD then best, bestD = a, d end
        end
    end
    return best
end

--- On a guest: what the edit left showing is what skinsync keeps there
--- (SkinSync.expect). A shelf's title is its card, the shelf's child actor.
local SKIN_CLASS = { text = "TextSign_C", sku = "PosterFrame_C", title = "ShelveTitle_C" }
local function keepShown(kind, actor)
    if not UE.IsClient() then return end
    if kind == "title" then
        local comp = UE.TryGet(actor, "ShelveTitle")
        actor = comp and UE.TryGet(comp, "ChildActor") or nil
    end
    if UE.alive(actor) then require("skinsync").expect(SKIN_CLASS[kind], actor) end
end

local function apply(kind, at, value)
    local actor = nearest(EDITS[kind].cls, at)
    if not actor then
        stats.missed = stats.missed + 1
        return false
    end
    applying = true
    local ok = pcall(function()
        if kind == "text" then
            actor["Commited Text UI"](actor, FText(unhex(value)))
        elseif kind == "sku" then
            UE.TrySet(actor, "Specific SKU", math.floor(tonumber(value) or 0))
            actor["Apply Material based on SKU"](actor, false)
        elseif kind == "title" then
            actor["Event Shelf Title Visiblity"](actor, value == "1")
        end
    end)
    applying = false
    if ok then
        stats.applied = stats.applied + 1
        pcall(keepShown, kind, actor)
    end
    return ok
end

local function tellGuests(kind, at, value)
    local f = { k = kind, x = ("%.0f"):format(at.X), y = ("%.0f"):format(at.Y), z = ("%.0f"):format(at.Z), v = value }
    for _, pc in ipairs(UE.GetAllPlayerControllers() or {}) do
        if UE.alive(pc) and not UE.IsLocalController(pc) then
            if Chan.sendTo(pc, "sedit", f) then stats.told = stats.told + 1 end
        end
    end
end

--- Host: a guest's edit (character.lua's name route).
local function onGuestEdit(pcName, payload)
    if not UE.IsServer() then return end
    local kind, at, value = decode(payload)
    if not kind then return end
    local ran, ok = Safety.guard(OP_DO, apply, kind, at, value)
    if ran and ok then
        Log.info("store edits: a guest's %s edit is in the store", kind)
        tellGuests(kind, at, value)
    end
end

--- Guest: an edit the host made, or another guest's.
local function onEdit(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    local kind, at, value = decode(("%s|%s|%s|%s|%s"):format(f.k or "", f.x or "", f.y or "", f.z or "", f.v or ""))
    if kind then Safety.guard(OP_DO, apply, kind, at, value) end
end

--- From main.lua's tick on every copy: hooks, and this screen's edits out.
function StoreEdits.tick(now)
    if UE.IsStandalone() then pending = {} return end
    if now >= nextTry then
        nextTry = now + RETRY
        Safety.guard(OP_HOOK, hookAll)
    end
    if editor then Safety.guard(OP_HOOK, closeEditor) end
    if #pending == 0 then return end
    local batch = pending
    pending = {}
    for _, p in ipairs(batch) do
        local actor = p.path and UE.findObject(p.path) or nil
        local at = UE.alive(actor) and placeOf(actor) or nil
        local value = at and valueOf(p.kind, actor, p.v) or nil
        if value then pcall(keepShown, p.kind, actor) end
        if value then
            if UE.IsServer() then
                tellGuests(p.kind, at, value)
            elseif require("character").sendName(PREFIX, encode(p.kind, at, value)) then
                stats.sent = stats.sent + 1
                Log.info("store edits: this %s edit went to the host", p.kind)
            end
        end
    end
end

function StoreEdits.report()
    local n = 0
    for _ in pairs(hooked) do n = n + 1 end
    return ("store edits: %d of 7 hooks on, %d sent to the host, %d applied here, %d told to guests, %d not found; "
            .. "guest opened %d editor(s), closed %d%s")
        :format(n, stats.sent, stats.applied, stats.told, stats.missed, stats.opened, stats.closed,
                editor and ", one open" or "")
end

function StoreEdits.reset()
    if editor then pcall(closeEditor, true) end
    pending, nextTry, flowed, editor = {}, 0, nil, nil
end

function StoreEdits.init()
    require("character").onName(PREFIX, function(pcName, rest)
        Log.guard("a guest's store edit", onGuestEdit, pcName, rest)
    end)
    Chan.on("sedit", function(f) Log.guard("a store edit from the host", onEdit, f) end)
end

StoreEdits._onCommit, StoreEdits._onGuestEdit, StoreEdits._onEdit = onCommit, onGuestEdit, onEdit   -- tests
StoreEdits._encode = encode
StoreEdits._onFlow, StoreEdits._openers = onFlow, OPENERS
return StoreEdits
