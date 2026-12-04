--[[
    Rewind Together - a share of one frame, and work spread over frames

    MEASURED (live, 4 Dec 2026, rt.prof on the host, 78 s of play): the mod
    took 45 ms a second of the host's game thread, with 78 passes of 8 ms or
    more and the longest 27 ms - felt as mouse jitter. Most of it came in
    single frames: a module doing its whole list (every wall's skin, every
    machine and light, a class of 490 tapes) in one call every few seconds.

    So those calls stop when their share is used and go on from where they
    stopped next time. Budget.over(us) gives a check that says when `us`
    microseconds have gone since it was made (the performance counter,
    prof.lua). Budget.steps runs a list of steps - each a function that may
    add more, or ask to run again - until the share is used, and picks up
    there on the next call. A step keeps only numbers and strings between
    calls (PROJECT.md 5): each step finds its actors again.
]]

local Budget = {}

Budget.US = 1000          -- a call's share of a frame, in microseconds

local clockFn = nil
--- Microseconds (tests set their own clock).
function Budget.now()
    if clockFn then return clockFn() end
    return require("prof").clock()
end
function Budget.setClock(fn) clockFn = fn end

--- A check that turns true once `us` microseconds have gone.
function Budget.over(us)
    local t0, limit = Budget.now(), us or Budget.US
    -- One budget with the per-frame scheduler (sched.lua): never more than
    -- what is left of this frame, with a small floor so a job always moves.
    -- (Every caller's own share is capped too: a fill phase's job given 1 ms
    -- with 0.3 ms of the frame left takes 0.3.)
    if not clockFn then
        local okS, Sched = pcall(require, "sched")
        local left = okS and Sched.frameLeftUs and Sched.frameLeftUs() or nil
        if left then limit = math.max(200, math.min(limit, left)) end
    end
    return function() --- Budget.each over a class's actors by PATH: the class is listed once (its
--- paths kept: strings, safe across frames), and each later call finds its
--- actors by path (StaticFindObject, ~26 us) instead of listing the class
--- again. MEASURED (live, 4 Dec 2026, 1.9.7): listing costs 0.1 ms + 3.5 us an
--- actor; a job that listed at every call spent its share on that and moved
--- one actor a frame, busy every frame. pathOf is ~4 us an actor.
function Budget.eachPath(job, key, cls, fn, over)
    local UE = require("ue")
    local pk = "P:" .. key
    local paths = job[pk]
    if not paths then
        paths = {}
        for _, a in ipairs(UE.findAll(cls) or {}) do
            local p = UE.pathOf(a)
            if p then paths[#paths + 1] = p end
        end
        if #paths == 0 then return nil end
        job[pk] = paths
        return "again"          -- the listing's call; the actors from the next
    end
    local r = Budget.each(job, key, paths, function(path)
        local a = StaticFindObject(path)
        if UE.valid(a) then fn(a) end
    end, over)
    if r == nil then job[pk] = nil end
    return r
end

return Budget.now() - t0 >= limit end
end

--- A job of steps. Each step is called as step(job); it returns "again" to
--- be called again next time (a list it has not finished), anything else
--- when it is done. job.acc is the job's own table for what it gathers.
function Budget.job(steps)
    return { steps = steps or {}, i = 1, acc = {} }
end

--- Add a step after the ones already queued.
function Budget.add(job, step) job.steps[#job.steps + 1] = step end

--- Run the job's steps until `over()` (at least one runs). True when the
--- last step has finished.
--- A step that fails ends the job: true, and the error as a second value
--- (the caller drops what it gathered rather than retry that step forever).
function Budget.steps(job, over)
    job.over = over
    while job.i <= #job.steps do
        local step = job.steps[job.i]
        local ok, r = pcall(step, job)
        if not ok then return true, tostring(r) end
        if r ~= "again" then job.i = job.i + 1 end
        if over() then break end
    end
    return job.i > #job.steps
end

--- Go through `list` from job-held offset `key`, calling fn(item) on each,
--- until the job's check (or `over`) says stop - at least `min` items.
--- Returns "again" if items are left.
function Budget.each(job, key, list, fn, over, min)
    over = over or job.over or function() return false end
    local i = (job[key] or 0) + 1
    local first = i
    while i <= #list do
        fn(list[i])
        if i - first + 1 >= (min or 1) and over() then break end
        i = i + 1
    end
    if i >= #list then job[key] = nil return nil end
    job[key] = i
    return "again"
end

return Budget
