--[[
    Rewind Together - the picture on a furniture box, on a guest's screen too

    REPORTED (Nexus, 4 Dec 2026): "A purchased shelf does not appear on its
    box for the joining player, though it can still be placed."

    HOW THE GAME DRAWS IT (bp full-20261203, MovingBox)

      * "Store the Object" (@14621) puts the item in the box's "Objects in
        Inventory" and calls "Init Material" (@13638): a dynamic material from
        M_MovingBox_Icone kept in "MovingBox Icone Material", the item's
        thumbnail from Gather Product Info loaded, and its load callback
        (@25188 -> @24961) sets the texture parameter 'Icone' and puts the
        material on "MovingBox Mesh" slot 1.
      * All of that runs on the host only: the inventory array is a
        Blueprint variable that does not replicate, and materials never do.
        So a guest's copy of the box shows a plain side.

    WHAT THIS DOES

      * HOST: about once a second (a share of a frame at a time,
        Budget.eachPath), every box whose icon material has a texture: its
        place and the texture's path. To the guests when that changes, and
        every few seconds anyway (a guest who just joined).
      * GUEST: the box of its own nearest each place (a box is spawned, so its
        name differs from the host's: matched by place, like thrown.lua), and
        the game's own steps on it: "Init Material" for the material (with an
        empty inventory it only makes it), the texture loaded by path, 'Icone'
        set, slot 1 given the material. Once per box and picture.

    Nothing engine is kept across ticks: boxes by path, pictures by path.
]]

local Log    = require("log")
local UE     = require("ue")
local Chan   = require("rpcchan")
local Budget = require("budget")
local Safety = require("safety")
local Config = require("config")

local BI = {}

local BOX_C     = "MovingBox_C"
local MID_PROP  = "MovingBox Icone Material"
local MESH_PROP = "MovingBox Mesh"
local PARAM     = "Icone"
local MSG       = "bxi"
local ROUND     = 1.0       -- s: the host starts a new look
local AGAIN     = 10.0      -- s: the host sends the list anyway
local PER_MSG   = 8
local MAX_BOXES = 96
local SAME      = 40.0      -- cm: a guest's box this near the host's place is that box
local US        = 400       -- a host tick's share of the frame
local OP_APPLY  = "putting the host's picture on a furniture box (boxicons.lua)"

local stats = { sent = 0, received = 0, applied = 0, failed = 0 }

-- host
local job, gathered, nextRound = nil, nil, 0
local lastSig, lastSent, seq = nil, -1e9, 0
-- guest
local parts = {}
local want = nil             -- { {x, y, z, tex}, ... }
local applied = {}           -- guest box path -> texture path put on it
local tries = {}             -- guest box path -> failed tries
local nextGuest = 0

local function fname(s)
    local ok, n = pcall(function() return FName(s) end)
    return ok and n or s
end

--- Host: the texture on a box's icon material, by path; nil if none.
local function iconOf(box)
    local mid = UE.TryGet(box, MID_PROP)
    if not UE.valid(mid) then return nil end
    local tex = nil
    pcall(function() tex = mid:K2_GetTextureParameterValue(fname(PARAM)) end)
    return UE.pathOf(tex)
end

local function hostRound(now)
    local lines = {}
    for _, l in ipairs(gathered or {}) do lines[#lines + 1] = l end
    table.sort(lines)
    local sig = table.concat(lines, "|")
    if sig == lastSig and now - lastSent < AGAIN then return end
    lastSig, lastSent = sig, now
    seq = seq % 1000 + 1
    local of = math.max(1, math.ceil(#lines / PER_MSG))
    for k = 1, of do
        local f = { s = tostring(seq), k = tostring(k), of = tostring(of) }
        local n = 0
        for i = (k - 1) * PER_MSG + 1, math.min(#lines, k * PER_MSG) do
            n = n + 1
            f["e" .. n] = lines[i]
        end
        f.n = tostring(n)
        Chan.broadcast(MSG, f)
    end
    stats.sent = stats.sent + 1
end

function BI.tickHost(now)
    if not UE.IsServer() or UE.IsStandalone() or Config.SyncBoxIcons == false then return end
    if not job then
        if now < nextRound then return end
        nextRound = now + ROUND
        job, gathered = {}, {}
    end
    local r = Budget.eachPath(job, "b", BOX_C, function(box)
        if #gathered >= MAX_BOXES or UE.TryGet(box, "bHidden") == true then return end
        local tex = iconOf(box)
        if not tex then return end
        local at = nil
        pcall(function() at = UE.vec(box:K2_GetActorLocation()) end)
        if at then gathered[#gathered + 1] = ("%.0f;%.0f;%.0f;%s"):format(at.X, at.Y, at.Z, tex) end
    end, Budget.over(US))
    if r == "again" then return end
    job = nil
    hostRound(now)
end

local function onIcons(f)
    if not UE.IsClient() or type(f) ~= "table" then return end
    local s, k, of = tonumber(f.s), tonumber(f.k), tonumber(f.of)
    if not (s and k and of and k >= 1 and k <= of and of <= 32) then return end
    if parts.seq ~= s then parts = { seq = s, got = 0, of = of } end
    if parts[k] then return end
    local list = {}
    for j = 1, math.min(tonumber(f.n) or 0, PER_MSG) do
        local x, y, z, tex = tostring(f["e" .. j] or ""):match("^(%-?%d+);(%-?%d+);(%-?%d+);(/.+)$")
        if x then list[#list + 1] = { x = tonumber(x), y = tonumber(y), z = tonumber(z), tex = tex } end
    end
    parts[k], parts.got = list, parts.got + 1
    if parts.got < parts.of then return end
    local all = {}
    for i = 1, parts.of do
        for _, w in ipairs(parts[i]) do all[#all + 1] = w end
    end
    parts = {}
    want, nextGuest = all, 0
    stats.received = stats.received + 1
end

local function loadTexture(path)
    local tex = UE.staticFind(path)
    if UE.valid(tex) then return tex end
    if type(LoadAsset) == "function" then pcall(function() tex = LoadAsset(path) end) end
    if UE.valid(tex) then return tex end
    return UE.load(path)
end

--- Guest: the host's picture on this box, the way the game puts it there.
function BI._apply(box, texPath)
    local tex = loadTexture(texPath)
    if not UE.valid(tex) then return false end
    local mid = UE.TryGet(box, MID_PROP)
    if not UE.valid(mid) then
        UE.TryCall(box, "Init Material")
        mid = UE.TryGet(box, MID_PROP)
    end
    local mesh = UE.TryGet(box, MESH_PROP)
    if not (UE.valid(mid) and UE.valid(mesh)) then return false end
    local ok = pcall(function() mid:SetTextureParameterValue(fname(PARAM), tex) end)
    ok = ok and pcall(function() mesh:SetMaterial(1, mid) end)
    return ok
end

function BI.tickGuest(now)
    if not UE.IsClient() or not want or #want == 0 or Config.SyncBoxIcons == false then return end
    if now < nextGuest then return end
    nextGuest = now + 1.0
    local seen = {}
    for _, box in ipairs(UE.findAll(BOX_C) or {}) do
        local path = UE.pathOf(box)
        if path then
            seen[path] = true
            local at = nil
            pcall(function() at = UE.vec(box:K2_GetActorLocation()) end)
            local best, bestD = nil, SAME * SAME
            if at then
                for _, w in ipairs(want) do
                    local dx, dy, dz = at.X - w.x, at.Y - w.y, at.Z - w.z
                    local d = dx * dx + dy * dy + dz * dz
                    if d <= bestD then best, bestD = w, d end
                end
            end
            if best and applied[path] ~= best.tex and (tries[path] or 0) < 5 then
                local ran, ok = Safety.guard(OP_APPLY, BI._apply, box, best.tex)
                if ran and ok then
                    applied[path], tries[path] = best.tex, nil
                    stats.applied = stats.applied + 1
                    Log.debug("box icons: %s shows %s", path, best.tex)
                else
                    tries[path] = (tries[path] or 0) + 1
                    stats.failed = stats.failed + 1
                end
            end
        end
    end
    for p in pairs(applied) do if not seen[p] then applied[p] = nil end end
    for p in pairs(tries) do if not seen[p] then tries[p] = nil end end
end

function BI.reset()
    job, gathered, nextRound = nil, nil, 0
    lastSig, lastSent = nil, -1e9
    parts, want, applied, tries, nextGuest = {}, nil, {}, {}, 0
end

BI._onIcons = onIcons
BI._stats = function() return stats end

Chan.on(MSG, function(f) Log.guard("box icons", onIcons, f) end)

return BI
