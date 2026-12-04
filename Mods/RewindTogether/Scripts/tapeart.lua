--[[
    Rewind Together - holographic tapes and game cartridges look right on a guest

    REPORTED (1.9.6, host + one guest): "the holographic movie art is broken
    for the friend's game". The dump has no hologram decor class; the
    holographic art is the holographic print of a tape (Rarity of the print
    3), shown in the store's movie displays (Shelf_Movie-Display_*, which
    only hold the tape actors; its "Check for Holo in Containers" is the
    RR_Movie_DisplayHolos achievement).

    WHY A GUEST GOT IT WRONG (read off the dump, full-20261203)

      * A VHS tape picks its material ONCE, in its construction script:
        CreateDynamicMaterialInstance(M_VHS_Master-Holographic if Product
        Structure's rarity is 3, else M_VHS_Master) -> self.Material
        (bp/Cartridge_Base.txt UserConstructionScript @556-@751). Its BeginPlay
        (Init Graph -> Apply Material, @5403/@5432) then loads the film's
        pictures into that material and puts it on the mesh (@2888).
      * On the host the tape is spawned with its save (Cartridge Struct Save,
        ExposeOnSpawn), so rarity is known when the construction script runs.
        On a guest the tape is spawned by replication: the construction script
        runs on the class defaults - rarity 0 - and Product Structure (the one
        replicated Blueprint variable a tape has) arrives only afterwards,
        before BeginPlay. So Apply Material draws the right film, but on the
        plain master: every holographic tape a plain one, or a holo-only
        layout on the wrong shader.
      * A game cartridge is worse. Its construction script calls Create
        Materials (bp/videogame_cartridge.txt @556), which picks the cover's
        master by the game's Genre and the cartridge's plastic by
        ColorCartridgeHolo x Genre (@0-@3109). With the defaults that is
        genre 0 -> null -> BlackUnlitMaterial: a black cartridge and the wrong
        cover master on every guest.

    WHAT THIS DOES (guest only, no messages: the data is already there)

    Every tape on the guest is looked at, a few per tick. Where the parent of
    the material the game built differs from the one the tape's own
    (replicated) Product Structure asks for, a new dynamic material is made on
    that mesh slot from the right parent - with no name, never the game's
    fixed 'Cover' / 'Cartridge' names: re-creating an object under a name
    that exists destroys the live one in place, a measured guest crash
    (npcsync.lua dressSlot) - written to the tape's variable, and the tape's
    own Apply Material draws the film or game on it as BeginPlay did.
    A tape whose Product Structure has not arrived yet (SKU 0) is left for a
    later pass. A tape already right is only read, never touched.
]]

local Log = require("log")
local UE  = require("ue")

local TapeArt = {}

local TAPES = "Cartridge_Base_C"
local BASE  = "BaseStructure_2_FBB12C464AE570CAFD12ED8506160683"
local BOX   = "BoxData_25_B5A798DA4F509BDCCF4B189171C1DA10"
local GAME  = "GameData_34_BCBD34374FEBA7FBF4BCDAA8AD713241"
local SKU   = "SKU_26_C5F25F4E49D05A4DEC2DEEAE5AEE5876"
local RARITY = "Rarityoftheprint_21_2CE41A2E4CFBE62E26CA5AA1867213B8"
local GAME_GENRE = "Genre_39_8F38DC364314469FC08A2AB858AC3CF8"
local GAME_HOLO  = "ColorCartridgeHolo_46_BFAE8900401A1796312A22A78236D572"
local HOLO_PRINT = 3                               -- Return If It Is Holographic (@0)

local SHADER = "/Game/VideoStore/core/shader/"
local TEX    = "/Game/VideoStore/asset/textures/"
local function p(dir, name) return dir .. name .. "." .. name end
local VHS_PLAIN = p(SHADER .. "VHS/", "M_VHS_Master")
local VHS_HOLO  = p(SHADER .. "VHS/", "M_VHS_Master-Holographic")
local BLACK     = "/Engine/EngineDebugMaterials/BlackUnlitMaterial.BlackUnlitMaterial"

-- Create Materials, as a table (bp/videogame_cartridge.txt @0-@3109).
-- The cover's master by Genre (0 generic, 1 Tenko, 2 Saga; anything else none).
local COVER = { [0] = p(SHADER .. "VideoGame/", "M_VideoGame_Master"),
                [1] = p(SHADER .. "VideoGame/", "MI_VideoGame_Master_Tenko"),
                [2] = p(SHADER .. "VideoGame/", "MI_VideoGame_Master_Saga") }
-- The cartridge by ColorCartridgeHolo, then Genre (Tenko 1, Saga 2); genre 0,
-- palette 7 or anything unknown -> none -> BlackUnlitMaterial (@2999).
local function tenko(n) return p(TEX .. "T_Tenko_A_01/", "MI_Tenko_A_" .. n) end
local function saga(n)  return p(TEX .. "T_SAGA_A_01/", "MI_SAGA_" .. n) end
local CARTRIDGE = {
    [0] = { [1] = tenko("01"),     [2] = saga("A_01") },
    [1] = { [1] = tenko("01"),     [2] = saga("A_01") },
    [2] = { [1] = tenko("Red"),    [2] = saga("Red") },
    [3] = { [1] = tenko("Green"),  [2] = saga("Green") },
    [4] = { [1] = tenko("Yellow"), [2] = saga("Yellow") },
    [5] = { [1] = tenko("Gold"),   [2] = saga("Gold") },
    [6] = { [1] = tenko("Blue"),   [2] = saga("Blue") },
}

local SCAN_EVERY = 0.5      -- s between two chunks
local CHUNK      = 40       -- tapes per chunk: ~400 tapes in ~5 s
local MAX_TRIES  = 3        -- per tape: a rebuild that does not take is not retried forever

local cursor, nextScan = 1, 0
local tries = {}            -- tape path -> rebuilds attempted
local stats = { vhs = 0, games = 0, waiting = 0, failed = 0, checked = 0 }
local reported = 0

local function get(s, k)
    local v = nil
    if s ~= nil then pcall(function() v = s[k] end) end
    return v
end

local function num(v) v = tonumber(v) return v and math.floor(v + 0.5) or nil end

-- Only the shelf tapes. The inspect, repair-desk and main-menu copies
-- (videotape_FullDetail / _Repair-Detail / _MainMenu, videogame_FullDetail)
-- have their own Apply Material and are spawned on this machine with their
-- data: never touched.
local KINDS = { videotape_C = "vhs", Cartridge_Base_C = "vhs",
                videogame_cartridge_C = "game", videogame_cartridge_Saga_C = "game",
                videogame_cartridge_Tenko_C = "game" }

local function kindOf(a) return KINDS[UE.ClassNameOf(a)] end
local function isGame(a) return kindOf(a) == "game" end

--- The path of the parent of a material, "" for none.
local function parentPath(mat)
    if not UE.valid(mat) then return "" end
    local par = UE.TryGet(mat, "Parent")
    return UE.pathOf(par) or ""
end

local function parent(path)
    local o = UE.load(path)       -- in memory after the first time: a lookup
    return UE.valid(o) and o or nil
end

--- A new, unnamed dynamic material from `parentAt` on slot `slot` of the
--- tape's mesh (CreateDynamicMaterialInstance puts it on the slot too).
local function newMid(a, slot, parentAt)
    local par = parent(parentAt)
    local mesh = UE.TryGet(a, "Mesh")
    if not (par and UE.valid(mesh)) then return nil end
    local mid = nil
    pcall(function() mid = mesh:CreateDynamicMaterialInstance(slot, par, FName("None")) end)
    return UE.valid(mid) and mid or nil
end

--- What a tape should be drawn on, from its own Product Structure:
--- { prop = path, slot = n, ... } per material, or nil while it has none yet.
function TapeArt._wanted(a)
    local base = get(UE.TryGet(a, "Product Structure"), BASE)
    if isGame(a) then
        local g = get(base, GAME)
        if (num(get(g, SKU)) or 0) == 0 then return nil end
        local genre, holo = num(get(g, GAME_GENRE)) or 0, num(get(g, GAME_HOLO)) or 0
        local want = { { prop = "Material Cartridge", slot = 1,
                         path = (CARTRIDGE[holo] and CARTRIDGE[holo][genre]) or BLACK } }
        if COVER[genre] then want[2] = { prop = "Material Cover", slot = 2, path = COVER[genre] } end
        return want
    end
    if (num(get(get(base, BOX), SKU)) or 0) == 0 then return nil end
    local holo = num(get(base, RARITY)) == HOLO_PRINT
    return { { prop = "Material", slot = 0, path = holo and VHS_HOLO or VHS_PLAIN } }
end

--- Look at one tape; rebuild what is on the wrong parent. Returns
--- "ok", "wait", "fixed" or "failed".
function TapeArt._check(a)
    if not kindOf(a) then return "skip" end
    local want = TapeArt._wanted(a)
    if not want then return "wait" end
    local wrong = {}
    for _, w in ipairs(want) do
        if parentPath(UE.TryGet(a, w.prop)) ~= w.path then wrong[#wrong + 1] = w end
    end
    if #wrong == 0 then return "ok" end
    local key = UE.pathOf(a)
    if not key then return "failed" end
    tries[key] = (tries[key] or 0) + 1
    if tries[key] > MAX_TRIES then return "failed" end
    for _, w in ipairs(wrong) do
        local mid = newMid(a, w.slot, w.path)
        if not (mid and UE.TrySet(a, w.prop, mid)) then return "failed" end
    end
    if not UE.TryCall(a, "Apply Material") then return "failed" end
    return "fixed"
end

function TapeArt.tickGuest(now)
    if not UE.IsClient() then return end
    if now < nextScan then return end
    nextScan = now + SCAN_EVERY
    -- Fetched again every chunk (never an actor kept across ticks), read on
    -- from where the last chunk stopped.
    local list = UE.findAll(TAPES) or {}
    if cursor > #list then cursor = 1 end
    local last = math.min(#list, cursor + CHUNK - 1)
    for i = cursor, last do
        local a = list[i]
        if UE.alive(a) then
            local r = TapeArt._check(a)
            stats.checked = stats.checked + 1
            if r == "fixed" then
                if isGame(a) then stats.games = stats.games + 1 else stats.vhs = stats.vhs + 1 end
            elseif r == "wait" then stats.waiting = stats.waiting + 1
            elseif r == "failed" then stats.failed = stats.failed + 1 end
        end
    end
    cursor = last + 1
    if cursor > #list then
        local total = stats.vhs + stats.games
        if total ~= reported then
            reported = total
            Log.info("tape art: re-dressed %d tape(s) on the material their product asks for (%d VHS, %d games), %d failed",
                total, stats.vhs, stats.games, stats.failed)
        end
    end
end

function TapeArt.stats() return stats end

function TapeArt.reset()
    cursor, nextScan, tries, reported = 1, 0, {}, 0
    stats = { vhs = 0, games = 0, waiting = 0, failed = 0, checked = 0 }
end

return TapeArt
