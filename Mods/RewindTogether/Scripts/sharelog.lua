--[[
    Rewind Together - a guest's log, live, on the host's machine (opt-in)

    WHY. A guest's problems are written to the guest's own RewindTogether.log,
    on a PC the host never sees. The host reports the bugs, so the friend's
    errors reach whoever fixes them only if the friend digs the file out
    afterwards. With this switched on, the guest's own log lines go to the host
    while they play, and the host's game writes them next to its own log:
    Binaries\Win64\RewindTogether.guest-<name>.log.

    CONSENT. Off unless the GUEST turns it on: Config.ShareLogWithHost = true
    (the launcher's DIAGNOSTICS switch writes that), or `rt.sharelog on` in
    the guest's console. The host can ask (`rt.sharelog ask`). The guest then
    sees one line and shares only if they press the key it names. Nothing is
    sent before that.

    WHAT GOES. WARN and ERROR lines always; INFO and DEBUG too while
    Config.ShareLogVerbose (or `rt.sharelog verbose`) is on. On the host's
    request (`rt.sharelog history`) also the last HISTORY lines from before the
    stream started. Lines are scrubbed first: Windows paths become <path>, a
    user folder's name goes, and SteamIDs become <steamid>. No save data:
    only log lines are ever read here.

    HOW. Over the guest's existing route to the host (character.lua sendName,
    a reliable ServerNotifyLoadedWorld(FName) the host never acts on). Every
    FName is kept for the life of the host's process, so the budget is
    deliberately small: one name every BATCH_EVERY at most, hex-encoded, at
    most PIECE characters, inside a byte bucket (RATE per second, BURST at
    most) and LINES_PER_S lines a second. What does not fit is dropped and
    counted, and the count goes in the next batch. An hour at the cap is about
    3.6 MB of names on the host, and a quiet session's WARN/ERROR lines are a
    few kilobytes.

    COST. Capturing a line is a table insert inside the mod's own logger.
    Scrubbing, packing and the one send happen once per BATCH_EVERY on the
    mod's tick (measured by smoke: well under a millisecond for a full batch).
]]

local Log = require("log")
local UE  = require("ue")

local ShareLog = {}
ShareLog._dir = ""            -- beside the game's own log (CWD); the tests point it elsewhere

local PREFIX      = "RTLG:"
local BATCH_EVERY = 1.0       -- s between sends
local PIECE       = 900       -- hex characters in one name (a name holds 1023)
local RATE        = 1000      -- bytes of log text a second, on average
local BURST       = 8000      -- bytes the bucket holds
local LINES_PER_S = 20
local LINE_MAX    = 300       -- characters of one line
local HISTORY     = 500       -- lines kept from before the stream
local QUEUE_MAX   = 400       -- lines waiting to go; past this they are dropped and counted
local ASK_FOR     = 30.0      -- s the host's question stays answerable
local APP_ID      = "3552140"

local cfg = nil
local enabled, verbose = false, false
local ring, ringHead = {}, 0  -- the last HISTORY lines, captured before scrubbing
local queue = {}              -- { t = "HH:MM:SS", l = line }
local dropped = 0
local bucket, linesLeft, lastRefill = BURST, LINES_PER_S, nil
local nextBatch, seq = 0, 0
local headerSent = false
local askedUntil = nil
local hostFiles = {}          -- host: guest pc full name -> { path, name }
local stats = { captured = 0, sent = 0, bytes = 0, dropped = 0, batches = 0, received = 0 }

--------------------------------------------------------------------------
-- Scrubbing (guest, before anything leaves)
--------------------------------------------------------------------------

--- A log line without Windows paths, user-folder names or SteamIDs.
function ShareLog.scrub(s)
    s = tostring(s or "")
    -- SteamID64s: 17 digits starting 7656119.
    s = s:gsub("7656119%d%d%d%d%d%d%d%d%d%d", "<steamid>")
    -- A user's folder anywhere, either slash, any drive (before the path rule
    -- so the name goes even when the rest of the path is not recognised).
    s = s:gsub("([Uu][Ss][Ee][Rr][Ss][\\/])[^\\/%s\"']+", "%1<user>")
    -- A Windows path: drive letter, colon, slash, then anything up to a
    -- space or quote.
    s = s:gsub("%a:[\\/][^%s\"']*", "<path>")
    -- A UNC path.
    s = s:gsub("\\\\[^%s\"']+", "<path>")
    if #s > LINE_MAX then s = s:sub(1, LINE_MAX - 3) .. "..." end
    return s
end

local function hex(s) return (s:gsub(".", function(c) return ("%02x"):format(c:byte()) end)) end
local function unhex(h) return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)) end

--------------------------------------------------------------------------
-- Guest
--------------------------------------------------------------------------

local function wanted(level)
    if level == "error" or level == "warn" then return true end
    return verbose
end

--- log.lua's sink: every line this mod logs, as it is logged. Never logs
--- itself (that would come straight back here).
local function onLine(level, line, t)
    stats.captured = stats.captured + 1
    ringHead = ringHead % HISTORY + 1
    ring[ringHead] = { t = t, l = line }
    if not (enabled and UE.IsClient()) then return end
    if not wanted(level) then return end
    if #queue >= QUEUE_MAX then
        dropped = dropped + 1
        return
    end
    queue[#queue + 1] = { t = t, l = line }
end

local function gameBuild()
    -- CWD is Binaries\Win64; the manifest is in steamapps, five folders up.
    local ok, fh = pcall(io.open, "../../../../../appmanifest_" .. APP_ID .. ".acf", "r")
    if not (ok and fh) then return "unknown" end
    local text = fh:read("*a") or ""
    fh:close()
    return text:match('"buildid"%s+"(%d+)"') or "unknown"
end

local function send(kind, body)
    local payload = kind .. tostring(seq % 1000) .. ":" .. hex(body)
    seq = seq + 1
    local ok = false
    pcall(function() ok = require("character").sendName(PREFIX, payload) end)
    return ok
end

local function refill(now)
    if lastRefill == nil then lastRefill = now end
    local dt = math.max(0, now - lastRefill)
    lastRefill = now
    bucket = math.min(BURST, bucket + dt * RATE)
    linesLeft = math.min(LINES_PER_S, linesLeft + dt * LINES_PER_S)
end

--- One batch: as many queued lines as fit in a name, the bucket and the line
--- rate. Whatever is left waits for the next batch (or is dropped once the
--- queue is full).
local function batch(now)
    refill(now)
    if not headerSent then
        local Net = require("net")
        if send("H", ("mod %s, game build %s"):format(tostring(Net.VERSION), gameBuild())) then
            headerSent = true
        end
        return
    end
    if #queue == 0 and dropped == 0 then return end
    local parts, size, used = {}, 0, 0
    if dropped > 0 then
        local note = ("--:--:-- [RewindTogether] [WARN] (%d line(s) not sent: over the share limit)"):format(dropped)
        parts[1], size = note, #note
    end
    for _, e in ipairs(queue) do
        local line = e.t .. " " .. ShareLog.scrub(e.l)
        local add = #line + (size > 0 and 1 or 0)
        if (size + add) * 2 > PIECE or size + add > bucket or used + 1 > linesLeft then break end
        parts[#parts + 1] = line
        size, used = size + add, used + 1
    end
    if #parts == 0 then return end
    if send("L", table.concat(parts, "\n")) then
        for _ = 1, used do table.remove(queue, 1) end
        stats.dropped = stats.dropped + dropped
        dropped = 0
        bucket, linesLeft = bucket - size, linesLeft - used
        stats.sent, stats.bytes, stats.batches = stats.sent + used, stats.bytes + size, stats.batches + 1
    end
end

--- Turn sharing on or off on this machine (guest).
function ShareLog.set(on, why)
    on = on == true
    if on == enabled then return end
    enabled = on
    headerSent = false
    if on then
        Log.info("share log: your Rewind Together log goes to the host while you are in their store (%s)", why or "switched on")
    else
        queue, dropped = {}, 0
        Log.info("share log: off (%s)", why or "switched off")
    end
end

function ShareLog.setVerbose(on) verbose = on == true end
function ShareLog.isOn() return enabled end

--- The last HISTORY lines from before now, queued to go (only when sharing).
function ShareLog.sendHistory()
    if not enabled then return 0 end
    local lines = {}
    for i = 1, HISTORY do
        local e = ring[(ringHead + i - 1) % HISTORY + 1]
        if e then lines[#lines + 1] = e end
    end
    local n = 0
    for _, e in ipairs(lines) do
        if #queue >= QUEUE_MAX then dropped = dropped + 1 else
            queue[#queue + 1] = e
            n = n + 1
        end
    end
    return n
end

--- The host asked. One line on the guest's screen; the key accepts.
local function onAsk(f)
    if not UE.IsClient() then return end
    if type(f) == "table" and f.h == "1" then
        if enabled then ShareLog.sendHistory() end
        return
    end
    if enabled then return end
    askedUntil = os.clock() + ASK_FOR
    local key = cfg and cfg.Keys and cfg.Keys.ShareLog or "F3"
    pcall(function()
        require("hud").notice(("The host asks for your Rewind Together log to help fix bugs. Press %s to share it."):format(key),
                              false, 10)
    end)
    Log.info("share log: the host asked for your log - press %s within %d s to share it", key, ASK_FOR)
end

--- The key: only while the host's question is open.
function ShareLog.accept()
    if not (askedUntil and os.clock() < askedUntil) then return false end
    askedUntil = nil
    ShareLog.set(true, "you accepted the host's request")
    return true
end

--------------------------------------------------------------------------
-- Host
--------------------------------------------------------------------------

local function safeName(s)
    s = tostring(s or "guest"):gsub("[^%w%-_]", "_")
    if s == "" then s = "guest" end
    return s:sub(1, 40)
end

local function fileFor(pcName)
    local f = hostFiles[pcName]
    if f then return f end
    local name = nil
    for _, pc in ipairs(UE.GetAllPlayerControllers() or {}) do
        local full = nil
        pcall(function() full = pc:GetFullName() end)
        if full == pcName then name = UE.PlayerNameOf(pc) end
    end
    f = { path = ShareLog._dir .. ("RewindTogether.guest-%s.log"):format(safeName(name)), name = name or "guest" }
    hostFiles[pcName] = f
    return f
end

local function append(path, text)
    local ok, fh = pcall(io.open, path, "a")
    if not (ok and fh) then return false end
    fh:write(text)
    fh:close()
    return true
end

--- character.lua's route: one name from a guest.
local function onName(pcName, s)
    if not UE.IsServer() then return end
    local kind, h = tostring(s):match("^([HL])%d+:(%x*)$")
    if not kind then return end
    local body = unhex(h)
    local f = fileFor(pcName)
    stats.received = stats.received + 1
    if kind == "H" then
        append(f.path, ("\n===== %s's log, from %s (host time) - %s =====\n")
            :format(f.name, os.date("%Y-%m-%d %H:%M:%S"), body))
        Log.info("share log: %s is sending their log - %s", f.name, f.path)
    else
        append(f.path, body .. "\n")
    end
end

--- Host: ask every guest for their log (and, with history, the lines before).
function ShareLog.ask(history)
    if not UE.IsServer() then return false end
    local Chan = require("rpcchan")
    if not Chan.isReady() then return false end
    Chan.broadcast("slask", { h = history and "1" or "0" })
    return true
end

--------------------------------------------------------------------------

function ShareLog.tick(now)
    if not (enabled and UE.IsClient()) then return end
    if now < nextBatch then return end
    nextBatch = now + BATCH_EVERY
    local Chan = require("rpcchan")
    if not Chan.isReady() then return end
    batch(now)
end

function ShareLog.report()
    return ("share log: %s%s; %d line(s) captured, %d sent (%d bytes, %d batch(es)), %d dropped, %d waiting; host: %d name(s) received")
        :format(enabled and "ON" or "off", verbose and " (verbose)" or "", stats.captured, stats.sent, stats.bytes,
                stats.batches, stats.dropped + dropped, #queue, stats.received)
end

function ShareLog.reset()
    queue, dropped, headerSent, askedUntil = {}, 0, false, nil
    bucket, linesLeft, lastRefill, nextBatch = BURST, LINES_PER_S, nil, 0
    hostFiles = {}
end

function ShareLog.init(config)
    cfg = config
    verbose = cfg and cfg.ShareLogVerbose == true
    enabled = cfg and cfg.ShareLogWithHost == true
    Log.sink(onLine)
    pcall(function() require("character").onName(PREFIX, onName) end)
    pcall(function() require("rpcchan").on("slask", function(f) Log.guard("the host's log request", onAsk, f) end) end)
end

-- For the tests.
ShareLog._batch, ShareLog._queue, ShareLog._onName = batch, function() return queue end, onName
ShareLog._stats = function() return stats end
ShareLog._onAsk = onAsk
ShareLog._hex, ShareLog._unhex = hex, unhex

return ShareLog
