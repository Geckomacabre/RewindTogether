--[[
    Rewind Together - another player's first-person effects stay on their screen

    REPORTED (3 Dec 2026): "there is a screen effect that shows on my screen
    when the friend is in the computer, calendar, magazine or store editor".

    WHY (bp full-20261203 Player_Character). Every Player_Character carries
    three components that only make sense for the person looking through it:
      * "Head Flashlight", a SpotLightComponent (cone 35/80, reach 350 cm,
        intensity 1, no shadows). The Blueprint never turns it off, so it is
        on for every pawn, wherever its camera looks.
      * vfx_Rain and vfx_Snow, NiagaraComponents (vfx_rain-Player,
        vfx_snow-Player) 20 m above the pawn. "Weather Update Event" (@27135)
        activates them on SELF, so on every pawn in the world, local or not,
        whenever the weather changes.
    A single-player game has one pawn, so this never showed. Here the other
    player's pawn is in the world too: its flashlight lights whatever the
    other player looks at, and its rain and snow fall around them. At a
    machine (the computer, the catalogue, the calendar) that player's camera
    is right up against the screen (MachineActor's glide puts it there), so
    the host saw a bright patch on the very thing it was looking at.
    NOT YET SEEN IN THE GAME: this is the cause the decomp and the mod's code
    leave (nothing else at those machines writes anything the host sees - no
    post-process, material parameter, view target or fade). The game test
    samples the host's screen state while the guest sits at each machine.

    WHAT THIS DOES, on every copy (host and guests alike): each pawn that is
    not this copy's own has its flashlight hidden and its rain and snow
    switched off, again every half second (the weather turns them back on).
    If a pawn becomes this copy's own (a guest's pawn replaced, a map load),
    its flashlight is shown again and the game's own Weather Update Event
    puts its rain and snow back exactly as the weather says.

    Nothing engine is kept across ticks: pawns are found each pass, and only
    their addresses (numbers) are remembered.
]]

local Log    = require("log")
local UE     = require("ue")
local Safety = require("safety")

local RemoteFx = {}

local OP     = "hiding another player's flashlight and rain from this screen"
local EVERY  = 0.5          -- s: the weather can turn the rain back on at any time
local PAWN   = "Player_Character_C"

local nextAt = 0
local hidden = {}           -- pawn address -> true: we hid its flashlight / rain
local stats = { hidden = 0, restored = 0 }
local toldOnce = false

local function addressOf(o)
    local a = nil
    pcall(function() a = o:GetAddress() end)
    return a
end

local function comp(pawn, name)
    local c = UE.TryGet(pawn, name)
    if UE.valid(c) then return c end
    return nil
end

local function isOn(c, fn)
    local v = nil
    pcall(function() v = c[fn](c) end)
    return v == true
end

--- Another player's pawn: its flashlight off, its rain and snow stopped.
--- Returns true when anything had to be changed.
local function quiet(pawn)
    local changed = false
    local light = comp(pawn, "Head Flashlight")
    if light and isOn(light, "IsVisible") then
        if pcall(function() light:SetVisibility(false, false) end) then changed = true end
    end
    for _, name in ipairs({ "vfx_Rain", "vfx_Snow" }) do
        local fx = comp(pawn, name)
        if fx and isOn(fx, "IsActive") then
            if pcall(function() fx:Deactivate() end) then changed = true end
        end
    end
    return changed
end

--- This copy's own pawn, which we quietened while it was someone else's.
local function wake(pawn)
    local light = comp(pawn, "Head Flashlight")
    if light then pcall(function() light:SetVisibility(true, false) end) end
    -- The game's own event decides rain or snow from the weather (@27135).
    UE.TryCall(pawn, "Weather Update Event")
end

local function pass()
    local mine = UE.GetPawn()
    -- No pawn of our own for the moment: nothing tells ours from theirs.
    if not UE.alive(mine) then return end
    local myAddr = addressOf(mine)
    if myAddr and hidden[myAddr] then
        hidden[myAddr] = nil
        wake(mine)
        stats.restored = stats.restored + 1
        Log.info("remote fx: this copy's own pawn was another player's - its flashlight and weather are back")
    end
    for _, p in ipairs(UE.findAll(PAWN) or {}) do
        if UE.alive(p) and not UE.sameObject(p, mine) then
            if quiet(p) then
                stats.hidden = stats.hidden + 1
                local a = addressOf(p)
                if a then hidden[a] = true end
                if not toldOnce then
                    toldOnce = true
                    Log.info("remote fx: another player's flashlight and rain kept off this screen")
                end
            end
        end
    end
end

--- From main.lua's tick, on every copy.
function RemoteFx.tick(now)
    if UE.IsStandalone() or now < nextAt then return end
    nextAt = now + EVERY
    Safety.guard(OP, pass)
end

function RemoteFx.report()
    return ("remote fx: %d time(s) another player's flashlight or rain was switched off here, %d restored")
        :format(stats.hidden, stats.restored)
end

function RemoteFx.reset()
    nextAt, hidden, toldOnce = 0, {}, false
end

RemoteFx._stats = function() return stats end
return RemoteFx
