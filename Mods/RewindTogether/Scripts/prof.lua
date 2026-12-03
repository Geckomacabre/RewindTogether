--[[
    Rewind Together - where the mod's time goes

    MEASURED (18 Nov 2026, store open, one guest, a profiler bolted on through
    the dev bridge): the mod took about 85 ms of every second on a guest and
    100 ms on the host, in passes ten times a second of which three in four on
    the host took 8 ms or more - a frame's worth, stolen at 10 Hz. Nothing in
    the mod could say so; this can.

        rt.prof start     begin (or begin again)
        rt.prof           what it has seen so far
        rt.prof stop

    Two grains. main.lua's phase() calls Prof.phase(name) on every phase of
    the tick while this is on: what passed between two phases is the first
    one's. Inside a phase, code that wants its own steps told apart takes a
    mark and laps it:

        local m = Prof.on and Prof.clock() or nil
        ...step...
        if m then m = Prof.lap("bodies: animation inputs", m) end

    Off (the default), a phase costs one test of a flag and a lap site one
    test of nil.

    The clock is RewindNative's performance counter in microseconds when the
    DLL is there (native.lua hands it over); os.clock() resolves a millisecond
    on Windows, which is the size of the things being looked for.
]]

local Prof = { on = false }

local clock = function() return os.clock() * 1e6 end
local data, order = {}, {}
local startedAt = 0
local last, lastAt = nil, nil
local passAcc, passes, passSum, passMax, over8, over16 = 0, 0, 0, 0, 0, 0

--- native.lua: a better clock (microseconds, an integer).
function Prof.useClock(fn)
    if type(fn) == "function" then clock = fn end
end

function Prof.clock() return clock() end

local function add(name, dt)
    local d = data[name]
    if not d then
        d = { sum = 0, max = 0, n = 0, o4 = 0, o8 = 0 }
        data[name] = d
        order[#order + 1] = name
    end
    d.sum, d.n = d.sum + dt, d.n + 1
    if dt > d.max then d.max = dt end
    if dt >= 4000 then d.o4 = d.o4 + 1 end
    if dt >= 8000 then d.o8 = d.o8 + 1 end
end

--- A step inside a phase: what passed since `since` is `name`'s. Returns now.
function Prof.lap(name, since)
    local now = clock()
    add(name, now - since)
    return now
end

-- Not the mod's own work: waiting for the next tick, a hook's phase name left
-- standing after the hook returned, a dev-bridge command.
local function idle(name)
    return name:find("^idle") or name:find("^hook ") or name:find("^dev bridge") or name:find("ClientMessage send")
end

--- main.lua, at every phase of the tick while this is on.
function Prof.phase(name)
    local now = clock()
    if last and lastAt then
        local dt = now - lastAt
        if idle(last) then
            if last:find("^idle") and passAcc > 0 then
                passes, passSum = passes + 1, passSum + passAcc
                if passAcc > passMax then passMax = passAcc end
                if passAcc >= 8000 then over8 = over8 + 1 end
                if passAcc >= 16000 then over16 = over16 + 1 end
                passAcc = 0
            end
        else
            add("phase " .. last, dt)
            passAcc = passAcc + dt
        end
    end
    last, lastAt = name, now
end

function Prof.start()
    data, order = {}, {}
    last, lastAt = nil, nil
    passAcc, passes, passSum, passMax, over8, over16 = 0, 0, 0, 0, 0, 0
    startedAt = clock()
    Prof.on = true
end

function Prof.stop() Prof.on = false end

--- Lines for the console: the totals, then the `top` biggest by time.
function Prof.report(top)
    local secs = (clock() - startedAt) / 1e6
    if startedAt == 0 or secs <= 0 then return { "Not started: rt.prof start" } end
    local rows = {}
    for _, name in ipairs(order) do
        local d = data[name]
        rows[#rows + 1] = { name = name, sum = d.sum, max = d.max, n = d.n, o4 = d.o4, o8 = d.o8 }
    end
    table.sort(rows, function(a, b) return a.sum > b.sum end)
    local out = { ("%.0f s%s: %d passes, %.1f ms of the mod per second; passes of 8 ms or more: %d, of 16 ms or more: %d, the longest %.1f ms")
        :format(secs, Prof.on and "" or " (stopped)", passes, passSum / 1000 / secs, over8, over16, passMax / 1000) }
    for i = 1, math.min(#rows, top or 20) do
        local r = rows[i]
        out[#out + 1] = ("%-40s %7.2f ms/s  avg %7.0f us  max %6.1f ms  >=4ms x%-3d >=8ms x%-3d (x%d)"):format(
            r.name:sub(1, 40), r.sum / 1000 / secs, r.sum / r.n, r.max / 1000, r.o4, r.o8, r.n)
    end
    return out
end

--- Tests: the raw numbers.
function Prof._data() return data end

return Prof
