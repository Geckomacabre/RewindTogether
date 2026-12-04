--[[
    Rewind Together - the tick, in small slices a frame

    MEASURED (host, 1.9.6, one guest, rt.prof over 78 s): "772 passes, 45.4 ms
    of the mod per second; passes of 8 ms or more: 78, of 16 ms or more: 8,
    the longest 27.0 ms". The whole tick ran in ONE frame every 100 ms: about
    6 ms of Lua on the game thread ten times a second, a frame-time sawtooth
    the host felt as mouse jitter ("some mouse jitter on my end").

    So the tick's phases are spread over the frames between. Each phase keeps
    its own cadence (most 0.1 s, as before) and starts at its own offset in
    the period, so they do not all fall due in the same frame. Every frame the
    scheduler walks the phases in their order from where it stopped, runs the
    ones that are due, and stops once the frame's budget is spent: the next
    frame carries on from there. Order holds within a cycle (the RPC pump
    still comes before the phases that read what it delivered), and a phase
    that costs more than the budget runs on its own in its frame, never with
    others piled on. When the phases fall behind (a slow frame rate, a long
    phase), the budget grows - up to BUDGET_MAX_X times - until they catch up,
    so nothing runs at less than its rate for long.

    Nothing engine is touched here: phases are plain functions (main.lua).
]]

local Sched = {}
Sched.__index = Sched

local BUDGET_MAX_X = 4        -- the budget grows to at most this many times itself when behind
local FILL_MIN     = 0.00025  -- s: less than this left of a frame, no fill run starts

-- The frame being run now: when its budget runs out (the scheduler's clock),
-- for Sched.frameLeftUs. nil between frames.
local current = nil

--[[
    FILL PHASES. A phase that does a long job a share at a time and goes on
    where it stopped (budget.lua, 1.9.7: World.tickHost, SkinSync.tickHost,
    Replication.sweep, ...) keeps its own rate like any other, and on top of
    that gets the rest of a frame the others left - so a long job finishes in
    the frames between, not a share per 100 ms. One budget for both: inside a
    phase, Sched.frameLeftUs() says how much of this frame is left, and a
    sliceable job takes at most that.
]]

--- Microseconds left of the frame's budget, or nil outside a frame.
function Sched.frameLeftUs()
    if not current then return nil end
    return math.max(0, (current.deadline - current.clock()) * 1e6)
end

--- A scheduler. opts.budget: seconds of phases a frame (default 0.001);
--- opts.clock: the clock it measures with (default os.clock); opts.onPhase:
--- called with a phase's name before it runs (main.lua: the crash
--- breadcrumb and the profiler); opts.whole: a period (s) - every phase of
--- that period or shorter runs at EVERY call, all in one, no budget (the old
--- whole tick: Config.TickSlices = false, and the smoke tests).
function Sched.new(opts)
    opts = opts or {}
    return setmetatable({
        budget = opts.budget or 0.001,
        clock = opts.clock or os.clock,
        onPhase = opts.onPhase,
        whole = opts.whole,
        list = {},
        cursor = 1,
        started = nil,
        stats = { frames = 0, ran = 0, maxFrame = 0, behind = 0 },
    }, Sched)
end

--- A phase: `fn(now)` every `every` seconds while `when()` (if given) says so.
--- Phases run in the order they were added.
function Sched:add(name, every, fn, when, fill)
    self.list[#self.list + 1] = { name = name, every = every, fn = fn, when = when, nextAt = nil, fill = fill }
end

--- Each phase's first time: its own place in the period, by its position, so
--- a period's phases are spread over it rather than all due at once.
function Sched:_start(now)
    self.started = now
    local n = #self.list
    for i, p in ipairs(self.list) do
        p.nextAt = now + p.every * ((i - 1) / math.max(1, n))
    end
end

--- One frame. Returns how many phases ran.
function Sched:frame(now)
    if not self.started then self:_start(now) end
    local list, n = self.list, #self.list
    if n == 0 then return 0 end
    if self.whole then return self:_whole(now) end
    self.stats.frames = self.stats.frames + 1
    -- Behind: the most overdue phase, in periods.
    local late = 0
    for _, p in ipairs(list) do
        local over = (now - p.nextAt) / p.every
        if over > late then late = over end
    end
    -- On time a phase is at most a frame late; past a quarter period the
    -- frames are too few for the budget (a low frame rate): it grows.
    local budget = self.budget * math.min(BUDGET_MAX_X, 1 + math.max(0, late - 0.25) * 4)
    if late > 0.25 then self.stats.behind = self.stats.behind + 1 end
    local clock = self.clock
    local t0 = clock()
    current = { deadline = t0 + budget, clock = clock }
    local ran, i = 0, self.cursor
    local stopped = false
    for _ = 1, n do
        local p = list[i]
        if now >= p.nextAt then
            local on = not p.when or p.when()
            -- One that would not fit in what is left of the budget (by what
            -- it took lately) waits for the next frame - first in line there.
            -- Alone in a frame, anything runs: a phase is never starved.
            if on and ran > 0 and (clock() - t0) + (p.cost or 0) > budget then stopped = true break end
            p.nextAt = p.nextAt + p.every
            -- Fell more than a period behind: start its next period from now
            -- rather than running it again and again to catch up.
            if p.nextAt <= now then p.nextAt = now + p.every * 0.5 end
            if on then
                if self.onPhase then self.onPhase(p.name) end
                local s0 = clock()
                p.fn(now)
                local d = clock() - s0
                p.cost = p.cost and (p.cost * 0.7 + d * 0.3) or d
                ran = ran + 1
            end
        end
        i = i % n + 1
        self.cursor = i
        if ran > 0 and clock() - t0 >= budget then stopped = true break end
    end
    -- What is left: the fill phases, in turn (see FILL PHASES).
    if not stopped then ran = ran + self:_fill(now, t0, budget) end
    current = nil
    local spent = clock() - t0
    if spent > self.stats.maxFrame then self.stats.maxFrame = spent end
    self.stats.ran = self.stats.ran + ran
    return ran
end

function Sched:_fill(now, t0, budget)
    local list, n, ran, clock = self.list, #self.list, 0, self.clock
    self.fillCursor = self.fillCursor or 1
    for _ = 1, n do
        if budget - (clock() - t0) < FILL_MIN then break end
        local p = list[self.fillCursor]
        self.fillCursor = self.fillCursor % n + 1
        -- A fill phase runs here only while it has a job open (its fill
        -- predicate): one with nothing to do costs nothing. MEASURED (live,
        -- 4 Dec 2026, 1.9.7 first cut): every fill phase ran every frame,
        -- busy or not - Replication.sweep did a sweep at 118 Hz.
        if p.fill and (p.fill == true or p.fill()) and (not p.when or p.when()) then
            if self.onPhase then self.onPhase(p.name) end
            p.fn(now)
            ran = ran + 1
            self.stats.fills = (self.stats.fills or 0) + 1
        end
    end
    return ran
end

--- The old way: everything of the base period, in order, every call; the
--- slower ones when their time has come.
function Sched:_whole(now)
    local ran = 0
    for _, p in ipairs(self.list) do
        local due = p.every <= self.whole or now >= p.nextAt
        if due and p.every > self.whole then p.nextAt = now + p.every end
        if due and (not p.when or p.when()) then
            if self.onPhase then self.onPhase(p.name) end
            p.fn(now)
            ran = ran + 1
        end
    end
    self.stats.ran = self.stats.ran + ran
    return ran
end

--- Make every phase due at once (a session starting: no waiting a period).
function Sched:hurry(now)
    for _, p in ipairs(self.list) do if p.nextAt and p.nextAt > now then p.nextAt = now end end
end

return Sched
