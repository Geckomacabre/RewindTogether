--[[
    THE HOST'S GAME SAYS NO: THE GUEST IT WAS FOR IS TOLD

    The game's own refusals ("You can't change tools while holding
    something", "Not enough money", "The delivery spot is blocked"...) all go
    through UI_Function "Show Error To Player" (bp full-20261203
    UI_Function @0-@446), which hands the line to GameMode."UI Game
    Interface".Show Error. While the host runs a guest's action (guestinput.lua
    asGuest -> Native.asPlayer) that is the never-shown stand-in HUD, so the
    guest whose action was refused was never told why - and nothing showed on
    the host either.

    So: a Blueprint hook on Show Error To Player (a Blueprint function, never
    an engine one - PROJECT.md: native hooks froze the game). On the host,
    while a window is open for a guest (Native.playingAs), the line is sent to
    that guest; the guest's HUD shows it as an error. Most refusals are also
    checked by the guest's own game too. Whether the guest's game could SHOW
    it depends on its GameMode stand-in (hud.lua) being armed, so the guest
    watches its own HUD's "Show Error" (UI_Player_Interface @342), not the
    library function: a line its HUD really showed is not shown again when
    the host's copy arrives.

    Nothing engine is kept across ticks: the hook reads its parameter, the
    guest is resolved per call.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")

local GuestErrors = {}

local FN      = "/Game/VideoStore/core/widget/function/UI_Function.UI_Function_C:Show Error To Player"
local OP      = "telling a guest why the host's game refused its action"
local HOOK_OP = "watching the game's refusals (UI_Function Show Error To Player)"
local HUD_FN  = "/Game/VideoStore/core/widget/game_ui/UI_Player_Interface.UI_Player_Interface_C:Show Error"
local MSG     = "hosterr"
local REPEAT  = 1.5        -- s: the same line to the same guest again - once is enough
local ECHO    = 3.0        -- s: the guest's own game said it already
local RETRY   = 10.0       -- s: the class is not loaded on the main menu

local hooked, nextTry, failures = {}, 0, 0   -- hooked[path]: a game may host, then join
local sent = {}            -- host: guest full name -> { text, at }
local spoke = {}           -- host: guest full name -> times the game refused that guest (F18)
local shownHere = {}       -- guest: text -> when its own game showed it
local stats = { sent = 0, shown = 0, echoes = 0 }

local function textOf(param)
    local t = nil
    pcall(function() t = param:get():ToString() end)
    if type(t) == "string" and t ~= "" then return t end
    return nil
end

local function forward(param)
    local pc = require("native").playingAs()
    if not pc then return end
    local text = textOf(param)
    if not text then return end
    local key, now = pc:GetFullName(), os.clock()
    local last = sent[key]
    if last and last.text == text and (now - last.at) < REPEAT then return end
    sent[key] = { text = text, at = now }
    if require("rpcchan").sendTo(pc, MSG, { t = text }) then
        stats.sent = stats.sent + 1
        -- Counted only when it went: a line REPEAT held back was not shown
        -- for this press, so the module's own reply is the one notice (F18).
        spoke[key] = (spoke[key] or 0) + 1
    end
end

local function hook()
    local client = UE.IsClient()
    local path = client and HUD_FN or FN
    if hooked[path] or os.clock() < nextTry then return end
    nextTry = os.clock() + RETRY
    if not UE.valid(StaticFindObject(path)) then return end
    local ok, err = pcall(RegisterHook, path, function(_, param)
        if client then
            local t = textOf(param)
            if t then shownHere[t] = os.clock() end
            return
        end
        Safety.guard(OP, forward, param)
    end)
    if ok then
        hooked[path] = true
        Log.info("guest errors: a refusal by the host's game now reaches the guest it was for")
    else
        failures = failures + 1
        Log.warn("%s: could not hook (%s) - a guest will not see why the host's game refused an action",
                 HOOK_OP, tostring(err))
    end
end

--- Guest: the host's game refused this player's action.
local function onHostError(fields)
    if not UE.IsClient() then return end
    local text = fields and fields.t
    if type(text) ~= "string" or text == "" then return end
    local at = shownHere[text]
    if at and (os.clock() - at) < ECHO then
        stats.echoes = stats.echoes + 1
        return
    end
    stats.shown = stats.shown + 1
    require("hud").notice(text, true, 3)
end

--- From GuestInput.tickHost / tickGuest: the hook, once the game has the class.
function GuestErrors.tick()
    Safety.guard(HOOK_OP, hook)
end

--- From GuestInput.init, on host and guest alike.
function GuestErrors.init()
    require("rpcchan").on(MSG, function(fields) Log.guard("an error from the host's game", onHostError, fields) end)
end

function GuestErrors.report()
    return ("guest errors: hook %s, %d sent to guests, %d shown here, %d already shown by this game")
        :format((hooked[FN] or hooked[HUD_FN]) and "on" or ("off, " .. failures .. " failure(s)"),
                stats.sent, stats.shown, stats.echoes)
end

--- Host: how many times the game has refused this guest so far. A module
--- reads it before its window and after: more means the game's own line
--- went to the guest, so the module's reply for that refusal goes quiet
--- (exactly one notice per refusal - 3 Dec 2026 audit, F18). A counter, not
--- a time window: a window could hide an unrelated reply.
function GuestErrors.spoken(pc)
    local key = nil
    pcall(function() key = pc:GetFullName() end)
    return key and spoke[key] or 0
end

GuestErrors._forward = forward
GuestErrors._onHostError = onHostError
GuestErrors._rearm = function() nextTry = 0 end
return GuestErrors
