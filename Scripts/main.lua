-- Ski patrol for Ski-E-O! (UE4SS mod, loaded at game startup).
-- Every couple of seconds the patrol checks each run against the weather,
-- avalanche danger, snow cover, grooming and cold, closes runs that are unsafe
-- and reopens them when conditions recover. Runs you close yourself are never
-- touched, and a run you reopen is left alone for a while.
--
-- F9 or `skipatrol` in the UE4SS console: write a patrol report to the log.
-- F10: write the snow map (where snow is read, what it found) and try to draw the points in the world.
-- Ctrl+F9 or `skipatrol off` / `skipatrol on`: pause or resume the patrol.
local Rules = require('patrol_rules')
local Native = require('patrol_native')
local Store = require('patrol_store')
local Support = require('modsupport')

local VERSION = '0.3.8'
local source = debug.getinfo(1, 'S').source:match('^@(.*)$') or ''
local SCRIPTS = source:match('^(.*[/\\])[^/\\]+$') or './'
local ROOT = SCRIPTS:match('^(.*[/\\])Scripts[/\\]$') or SCRIPTS
local Mod = Support.new(SCRIPTS)
-- Saved outside the mod folder (see modsupport.lua); 0.2.2 and older kept it in the mod folder.
local STATE_FILE = Mod.state_file('patrol-closures.txt')
local LEGACY_STATE_FILE = Mod.legacy_file('patrol-closures.txt')
-- The mod used to be called `ski-patrol`: its saved closures and run settings carry over once.
local OLD_ID = 'ski-patrol'
local OLD_STATE_FILE = Mod.state_file_of(OLD_ID, 'patrol-closures.txt')
local OLD_SETTINGS_FILE = Mod.state_file_of(OLD_ID, 'run-settings.txt')
-- Which conditions may close each run (chosen in the trail panel; all off until you switch them on).
local SETTINGS_FILE = Mod.state_file('run-settings.txt')

local Patrol = {
    runs = {},          -- per store key: {trail, mem, profile, samples, cover, next_cover}
    events = {},        -- recent log lines for the report
    flags = {},
    tick = 0,
    settings = {},      -- per store key: {reason id = true}, the conditions that may close that run
}

local function log(message)
    local line = string.format('%s %s', Patrol.cfg and Patrol.cfg.log_prefix or '[Ski Patrol]', message)
    print(line .. '\n')
    return line
end
Patrol.log = log

local function remember(message)
    local stamp = Patrol.clock and string.format('day %d %02d:%02d', math.floor(Patrol.clock.hours / 24) + 1,
        math.floor((Patrol.clock.hour or 0)), math.floor(((Patrol.clock.hour or 0) % 1) * 60)) or ''
    table.insert(Patrol.events, 1, stamp .. '  ' .. message)
    while #Patrol.events > 12 do table.remove(Patrol.events) end
    log(message)
end

function Patrol.load_config()
    local user = {}
    local chunk, failure = loadfile(SCRIPTS .. 'config.lua', 't', {})
    if chunk then
        local ok, result = pcall(chunk)
        if ok and type(result) == 'table' then user = result
        else log('config.lua ignored: ' .. tostring(ok and 'it must return a table' or result)) end
    elseif failure and not tostring(failure):find('No such file', 1, true) and not tostring(failure):find('cannot open', 1, true) then
        log('config.lua ignored: ' .. tostring(failure))
    end
    Patrol.cfg = Rules.config(user, function(message) log('config.lua: ' .. message) end)
    if Patrol.enabled == nil then Patrol.enabled = Patrol.cfg.enabled end
    return Patrol.cfg
end

local function name_of(run)
    local name = run.trail.name
    if not name or name == '' then name = 'Run ' .. run.trail.id end
    return '"' .. name .. '"'
end

local function signature(trail)
    local parts = {}
    for _, c in ipairs(trail.curves) do
        for _, p in ipairs(c) do parts[#parts + 1] = string.format('%d,%d,%d', p.x // 50, p.y // 50, p.z // 50) end
    end
    local bowl = trail.shape == 1 and trail.bowl
    if bowl then
        -- A bowl's curve is all zeros: its shape is its outline.
        parts[#parts + 1] = 'bowl'
        if bowl.center then parts[#parts + 1] = string.format('%d,%d', bowl.center.x // 50, bowl.center.y // 50) end
        parts[#parts + 1] = tostring(bowl.radius and math.floor(bowl.radius / 50))
        for _, p in ipairs(bowl.outline or {}) do parts[#parts + 1] = string.format('%d,%d', p.x // 50, p.y // 50) end
    end
    return (trail.shape == 1 and 'bowl:' or '') .. table.concat(parts, ';')
end

local function prepare(run, trail)
    local sig = signature(trail)
    if run.signature ~= sig or not (run.profile and run.samples and run.top) then
        -- Everything is worked out first and stored at the end, so a failure part way (an error inside a check)
        -- leaves the run to be prepared again next time instead of half prepared for good.
        local line = Rules.polyline(trail.curves, 500)
        local profile = Rules.profile(line, Patrol.cfg.pitch_window_m)
        local samples, survey
        if trail.shape == 1 then
            -- A bowl: its curve isn't where people ski. Its area is surveyed first, a little each check
            -- (advance_surveys); until then it has no snow points, and its pitch is the curve's.
            samples = {}
            local bowl = trail.bowl or {}
            survey = Rules.bowl_survey(trail.curves, {spacing_m = Patrol.cfg.snow_sample_spacing_m,
                lane_m = math.max(2.5, Patrol.cfg.snow_lane_m), outline = bowl.outline, center = bowl.center,
                radius = bowl.radius})
        else
            samples = Rules.sample_points(line, Patrol.cfg.snow_sample_spacing_m, Patrol.cfg.snow_stations,
                {lanes = Patrol.cfg.snow_lane_points, edge_cm = Patrol.cfg.snow_edge_offset_m * 100})
        end
        local top = line[1]
        for _, p in ipairs(line) do if p.z > top.z then top = p end end
        run.profile, run.samples, run.top = profile, samples, top
        run.bowl, run.survey = trail.shape == 1 or nil, survey
        run.order = nil
        run.snow_map = nil
        run.cover, run.snow, run.next_cover = nil, nil, Patrol.tick
        run.signature = sig
    end
    run.trail = trail
    trail.pitch_deg = run.profile.pitch_deg
end

local function world_changed()
    Native.forget_trails()
    Patrol.order = nil
    Patrol.sampling, Patrol.sample_after = nil, nil
    Patrol.snow_all_until = nil
    do
        local ov_ok, ov = pcall(require, 'patrol_overlay')
        if ov_ok then ov.forget() end
    end
    Patrol.timing = {count = 0, total = 0, max = 0, slow_logged = 0}
    Native.snow_timing = {count = 0, total = 0, max = 0, dll_total = 0, dll_max = 0}
    Patrol.runs = {}
    Patrol.weather = Rules.new_weather()
    Patrol.events = {}
    Patrol.last_danger = nil
    Patrol.records = Store.load(STATE_FILE)
    Patrol.settings = Patrol.load_settings()
    local current = io.open(STATE_FILE, 'r')
    if current then current:close()
    elseif OLD_STATE_FILE and io.open(OLD_STATE_FILE, 'r') then Patrol.records = Store.load(OLD_STATE_FILE)   -- first start after the rename
    else Patrol.records = Store.load(LEGACY_STATE_FILE) end
end

local function save_records()
    if Patrol.dirty then
        Patrol.dirty = false
        if not Store.save(STATE_FILE, Patrol.records) then log('could not write ' .. STATE_FILE) end
    end
end

local function record(key, mem)
    local before = Patrol.records[key]
    if mem.owned then
        local ids = {}
        for id in pairs(mem.reasons) do ids[#ids + 1] = id end
        table.sort(ids)
        local closed = mem.closed_at
        if not before or before.closed_at ~= closed or table.concat(before.reasons, ',') ~= table.concat(ids, ',') then
            Patrol.records[key] = {closed_at = closed, reasons = ids}
            Patrol.dirty = true
        end
    elseif before then
        Patrol.records[key] = nil
        Patrol.dirty = true
    end
end

-- Per-run conditions. Stored like the closure records: key, nothing, comma-separated reason ids.
function Patrol.load_settings()
    local settings = {}
    local path = SETTINGS_FILE
    local own = io.open(SETTINGS_FILE, 'r')
    if own then own:close() elseif OLD_SETTINGS_FILE then path = OLD_SETTINGS_FILE end   -- first start after the rename
    for key, record in pairs(Store.load(path)) do
        local set, any = {}, false
        for _, id in ipairs(record.reasons) do
            if Rules.REASON_BY_ID[id] then set[id], any = true, true end
        end
        if any then settings[key] = set end
    end
    return settings
end

local function save_settings()
    local records = {}
    for key, set in pairs(Patrol.settings) do
        local ids = {}
        for id in pairs(set) do ids[#ids + 1] = id end
        table.sort(ids)
        if #ids > 0 then records[key] = {reasons = ids} end
    end
    if not Store.save(SETTINGS_FILE, records) then log('could not write ' .. tostring(SETTINGS_FILE)) end
end

-- Switch one condition on or off for one run. Changing a run's settings also ends the
-- 24-hour break after you reopened it: the new settings are your latest word on it.
function Patrol.set_allowed(key, id, on)
    local run = Patrol.runs[key]
    if not Rules.REASON_BY_ID[id] or not run then return false end
    local set = Patrol.settings[key] or {}
    set[id] = on and true or nil
    Patrol.settings[key] = next(set) and set or nil
    run.mem.override_until = nil
    save_settings()
    remember(string.format('%s: %s %s', name_of(run), Rules.REASON_BY_ID[id].label, on and 'may now close this run' or 'no longer closes this run'))
    return true
end

local function allowed_text(key)
    local set, names = Patrol.settings[key] or {}, {}
    for _, reason in ipairs(Rules.REASONS) do if set[reason.id] then names[#names + 1] = reason.label:lower() end end
    return #names > 0 and table.concat(names, ', ') or 'nothing'
end

local function context(run, now, temperature, grooming)
    return {
        allowed = Patrol.settings[run.key] or {},
        cfg = Patrol.cfg, now = now, weather = Patrol.weather, danger = Patrol.danger,
        cover = run.cover, snow = run.snow, temperature = temperature, enabled = Patrol.enabled,
        grooming_flag = grooming, units = Patrol.fmt,
    }
end

function Patrol.report()
    local lines = {}
    local function add(s) lines[#lines + 1] = s end
    local w = Patrol.weather or Rules.new_weather()
    add(string.format('Report (version %s)%s', VERSION, Patrol.enabled and '' or ' (patrol paused)'))
    if not Patrol.clock then
        add('  No resort is loaded.')
    else
        local t = Patrol.timing
        if t and t.count > 0 then
            add(string.format('  Checks: %d, average %.2f ms, slowest %.2f ms, last %.2f ms of which reading runs %.2f ms (a frame at 60 fps is 16.7 ms)', t.count, t.total / t.count, t.max, t.last or 0, t.read or 0))
        end
        local snow = Native.snow_timing
        if snow and snow.count > 0 then
            add(string.format('  Snow readings: %d, average %.2f ms, slowest %.2f ms (the reader itself: average %.2f ms, slowest %.2f ms)',
                snow.count, snow.total / snow.count, snow.max, snow.dll_total / snow.count, snow.dll_max))
        end
        if snow and (snow.corridor or 0) > 0 then
            add(string.format('  Corridor checks: %d, average %.3f ms', snow.corridor, snow.corridor_ms / snow.corridor))
        end
        if Native.snow_reader() then add('  Snow reader: ' .. (Native.snow_reader() == 'core' and 'PatrolCore (C++ mod, in the game)' or 'PatrolSnow.dll (through files)')) end
        local names = {[0] = 'sun', 'clouds', 'precipitation', 'blizzard'}
        local fmt = Patrol.fmt or Rules.METRIC
        add(string.format('  Weather: %s, %s at the top. New snow (model): %s. Avalanche danger: %d (%s).',
            names[w.weather or -1] or 'unknown', w.temperature_c and fmt.temperature(w.temperature_c) or 'temperature unknown',
            fmt.depth(w.new_snow_cm), Patrol.danger or 1, Rules.DANGER_NAMES[Patrol.danger or 1]))
        add('  Snow cover readings: ' .. (Native.snow_available() and ('available (' .. tostring(Native.snow_detail()) .. ')')
            or ('unavailable, thin-cover rule is off: ' .. tostring(Native.snow_problem()))))
        local keys = {}
        for key in pairs(Patrol.runs) do keys[#keys + 1] = key end
        table.sort(keys, function(a, b) return Patrol.runs[a].trail.id < Patrol.runs[b].trail.id end)
        for _, key in ipairs(keys) do
            local run = Patrol.runs[key]
            local mem = run.mem
            local status
            if run.trail.disabled and mem.owned then
                local c = context(run, Patrol.clock.hours, run.temperature, mem.groom_since ~= nil)
                c.grooming, c.grooming_hours = mem.groom_since ~= nil, mem.groom_since and Patrol.clock.hours - mem.groom_since or 0
                local eta = Rules.reopen_eta(run.trail, c, mem)
                status = 'CLOSED by patrol: ' .. Rules.describe(run.trail, c, mem)
                    .. (eta and string.format(' (reopens in about %.1f h)', eta) or '')
            elseif run.trail.disabled then
                status = 'closed by you'
            elseif mem.override_until and mem.override_until > Patrol.clock.hours then
                status = string.format('open, patrol overridden for %.1f h', mem.override_until - Patrol.clock.hours)
            else
                status = 'open'
            end
            add(string.format('  %s: %.0f° steepest, %s, cover %s. Auto-closes for: %s. %s', name_of(run), run.profile.pitch_deg,
                fmt.length(run.profile.length_m), run.cover and fmt.depth(run.cover) or '?', allowed_text(key), status))
        end
        if #keys == 0 then add('  No runs yet.') end
        if #Patrol.events > 0 then
            add('  Recent patrol actions:')
            for _, e in ipairs(Patrol.events) do add('    ' .. e) end
        end
    end
    for _, s in ipairs(lines) do log(s) end
    return lines
end

-- Snow depth along the runs is read a few points per check, one run after another: reading the snow costs
-- about 0.15 ms a point (and a lot more the very first time), so a whole run at once is a visible hitch.
-- Snow is only read for runs where it matters: the ones whose "Thin snow" switch is on, and every run for two
-- minutes after F10 (the snow map and the dots).
local function wanted(key)
    if Patrol.snow_all_until and Patrol.tick < Patrol.snow_all_until then return true end
    local set = Patrol.settings and Patrol.settings[key]
    if set and set.thin_cover then return true end
    return false
end

-- The order a run's points are read in: a quick look at the whole run first, the rest after. A run whose quick
-- look is deep enough is finished there. The quick look takes cross-sections close enough together that any thin
-- stretch long enough to close the run has one of them in it (every second one with the defaults: before
-- 0.3.0 it was every fourth, 40 m apart, and a thin stretch of 20 to 30 m could fall between them).
local function plan_reading(run)
    local last = 0
    for _, p in ipairs(run.samples) do last = math.max(last, p.station) end
    local every = math.max(1, math.min(4, math.floor(Patrol.cfg.thin_stretch_m / Patrol.cfg.snow_sample_spacing_m)))
    local order, rest = {}, {}
    for i, p in ipairs(run.samples) do
        if (p.station - 1) % every == 0 or p.station == last then order[#order + 1] = i else rest[#rest + 1] = i end
    end
    run.coarse_n = #order
    for _, i in ipairs(rest) do order[#order + 1] = i end
    run.order = order
end

-- The stations known from the first `upto` points read of the run in `s`.
local function stations_so_far(s, upto)
    local run = s.run
    local got = {}
    for pos = 1, upto do got[run.order[pos]] = s.rows[pos] end
    local points, rows = {}, {}
    for i, p in ipairs(run.samples) do
        if got[i] ~= nil then points[#points + 1] = p; rows[#rows + 1] = got[i] end
    end
    return Rules.stations(points, rows, Patrol.cfg.snow_lane_m * 100, run.bowl and Patrol.cfg.bowl_width_share or nil)
end

-- Bowls are surveyed before their snow can be read: the game is asked which points of a grid are inside the
-- bowl (about 0.1 ms a question, a few hundred to a few thousand questions a bowl), until `budget_ms` is used.
-- Done once per bowl shape. Returns the time used (ms).
local function advance_surveys(budget_ms)
    local started = os.clock()
    local function used_ms() return (os.clock() - started) * 1000 end
    local keys = {}
    for k, run in pairs(Patrol.runs) do if run.survey then keys[#keys + 1] = k end end
    if #keys == 0 then return 0 end
    table.sort(keys)
    local ask = {height = function(x, y) return Native.height(x, y) end}
    for _, k in ipairs(keys) do
        local run = Patrol.runs[k]
        local job = run.survey
        local id = run.trail.id
        ask.inside = function(x, y) return Native.in_corridor(id, x, y, 0) end
        local done = false
        repeat
            for _ = 1, 4 do
                done = Rules.bowl_step(job, ask)
                if done then break end
            end
        until done or used_ms() >= budget_ms
        if not done then return used_ms() end
        run.survey = nil
        run.samples = job.samples
        run.order = nil
        run.snow_map, run.cover, run.snow, run.next_cover = nil, nil, nil, Patrol.tick
        local heights = 0
        for _, r in ipairs(job.rows) do if r.z then heights = heights + 1 end end
        if #job.line >= 2 and heights == #job.line then
            run.profile = Rules.profile(job.line, Patrol.cfg.pitch_window_m)
            local top = job.line[1]
            for _, p in ipairs(job.line) do if p.z > top.z then top = p end end
            run.top = top
            run.trail.pitch_deg = run.profile.pitch_deg
        end
        -- The game's own steepest slope of the bowl, where it has one, is the bowl's pitch.
        local slope = run.trail.bowl and run.trail.bowl.slope
        if slope and slope > 0 and slope < 90 then
            run.profile.pitch_deg = slope
            run.trail.pitch_deg = slope
        end
        local widest = 0
        for _, r in ipairs(job.rows) do widest = math.max(widest, (r.last - r.first + 1) * job.lane) end
        log(string.format('%s is a bowl: %d cross-sections down %.0f m, up to %.0f m across, %d snow points (%d questions to the game%s)',
            name_of(run), #job.rows, run.profile.length_m, widest / 100, #job.samples, job.questions,
            job.fallback and "; the game didn't say where the bowl is, so its width around its middle is used"
                or (job.source and ('; area from its ' .. job.source) or '')))
        -- Diagnostic (0.3.x): once a session, log what the bowl's curves are (as `skipatrol bowls` does).
        if job.fallback and not Patrol.described_bowls then Patrol.described_bowls = true; Patrol.flags.describe = true end
    end
    return used_ms()
end
Patrol.advance_surveys = advance_surveys

local function advance_sampling(refresh, frame_ms)
    local survey_ms = advance_surveys((frame_ms or Patrol.cfg.snow_ms_per_tick) / 2)
    if not Patrol.cfg.thin_cover then Patrol.sampling = nil; return end
    -- Snow is read until snow_ms_per_tick of this check is used (twice that for two minutes after F10), so a fast
    -- PC reads more each check and a slow one less, and a check never takes long enough to be felt.
    -- snow_points_per_tick is only an upper limit. os.clock is wall time on Windows.
    local budget = Patrol.cfg.snow_points_per_tick
    local budget_ms = frame_ms or Patrol.cfg.snow_ms_per_tick
    if Patrol.snow_all_until and Patrol.tick < Patrol.snow_all_until then budget_ms = budget_ms * 2 end
    budget_ms = budget_ms - survey_ms
    local started = os.clock()
    local function used_ms() return (os.clock() - started) * 1000 end
    while budget > 0 and used_ms() < budget_ms do
        local s = Patrol.sampling
        if s and (Patrol.runs[s.key] ~= s.run or s.run.signature ~= s.signature) then s = nil; Patrol.sampling = nil end
        if not s then
            -- Next run that is due, after the last one read (in key order).
            local keys = {}
            for k, run in pairs(Patrol.runs) do
                if run.samples and #run.samples > 0 and Patrol.tick >= (run.next_cover or 0) and wanted(k) then keys[#keys + 1] = k end
            end
            if #keys == 0 then return end
            table.sort(keys)
            local pick = keys[1]
            for _, k in ipairs(keys) do if k > (Patrol.sample_after or '') then pick = k break end end
            Patrol.sample_after = pick
            local run = Patrol.runs[pick]
            if not run.order then plan_reading(run) end
            s = {key = pick, run = run, signature = run.signature, pos = 1, rows = {},
                full = false}
            Patrol.sampling = s
        end
        local run = s.run
        if not run.order then plan_reading(run) end
        local total = #run.order
        local limit = (s.full or s.pos > run.coarse_n) and total or run.coarse_n
        -- Through files (PatrolSnow.dll) batches are up to 512 points: a call costs about the same whatever its size,
        -- so batches are never made smaller to fit the time left (that only adds calls); the loop stops once the
        -- time is used. The C++ reader (PatrolCore) has no per-call cost to speak of and takes the whole run at once.
        local most = Native.snow_reader() == 'core' and Native.snow_batch() or math.min(Native.snow_batch(), 512)
        if frame_ms then most = math.min(most, 256) end      -- between checks: small pieces, so no frame is felt
        local n = math.min(budget, limit - s.pos + 1, most)
        local slice = {}
        for i = 1, n do slice[i] = run.samples[run.order[s.pos + i - 1]] end
        -- Points the game says are outside the run are never read (asked once per point, the geometry is kept).
        -- Only the two outer points of a cross-section are asked: the inner ones lie well inside the corridor
        -- width, and each question is a call into the game (about 0.1 ms), which made the first reading slow.
        -- Asking the game is a function call per point, so the first reading of a big batch stops asking when the
        -- check's time is used and leaves the rest of the batch for the next check.
        local inside = {}
        for i, p in ipairs(slice) do
            if p.inside == nil and not p.outer then p.inside = 'assumed' end
            if p.inside == nil then
                if i > 1 and used_ms() >= budget_ms then
                    for j = #slice, i, -1 do slice[j] = nil end
                    n = i - 1
                    break
                end
                local answer = Native.in_corridor(run.trail.id, p.x, p.y, p.z)
                p.inside = answer == nil and 'unknown' or answer
            end
            if p.inside ~= false then inside[#inside + 1] = p end
        end
        local rows = #inside > 0 and Native.sample_snow(inside) or {}
        if rows and #inside > 0 then
            local all, k = {}, 0
            for i, p in ipairs(slice) do
                if p.inside ~= false then k = k + 1; all[i] = rows[k] else all[i] = false end
            end
            rows = all
        elseif rows then
            for i = 1, n do rows[i] = false end
        end
        budget = budget - n
        if not rows then
            run.cover, run.snow, run.next_cover = nil, nil, Patrol.tick + refresh
            Patrol.sampling = nil
            return
        end
        for _, row in ipairs(rows) do s.rows[#s.rows + 1] = row end
        s.pos = s.pos + n
        if s.pos > total or (s.pos > run.coarse_n and not s.full and not s.refining) then
            local stations = stations_so_far(s, s.pos - 1)
            local snow = Rules.snow(stations, Patrol.cfg)
            local cover = snow and snow.cover
            local deep = cover ~= nil and cover >= Patrol.cfg.thin_open_cm + 30
            if s.pos > total or deep or s.refining == false then
                run.snow_map = {stations = stations, tick = Patrol.tick}
                if Patrol.snow_all_until and Patrol.tick < Patrol.snow_all_until then
                    log(string.format('Snow read: %s done after %d of %d points, cover %s (tick %d)', name_of(run), s.pos - 1, total, tostring(cover), Patrol.tick))
                end
                run.cover, run.snow = cover, snow
                run.decide_now = true        -- decided at the next check, not when the run's turn to be read comes
                run.next_cover = Patrol.tick + refresh * ((deep and s.pos <= total) and 3 or 1)
                -- Too little of the run could be read: the game streams snow tiles in after a resort loads, so the
                -- first reading can come back empty. Try again in a few seconds instead of a full refresh later.
                if not snow then run.next_cover = Patrol.tick + math.min(refresh, math.max(1, math.ceil(5000 / Patrol.cfg.tick_ms))) end
                Patrol.sampling = nil
            else
                s.refining = true            -- thin or unclear: read the rest of the run
            end
        end
    end
end

-- Where the snow is read and what it found, run by run (F10). Each station shows its thinnest point; the line
-- and its two sides are listed for the thinnest stations. Also tries to draw the points in the world for a
-- few seconds (the game build may not draw debug shapes; F10 also shows them as dots on the screen).
function Patrol.snow_map()
    local only = nil
    if not only and (not Patrol.snow_all_until or Patrol.tick >= Patrol.snow_all_until) then
        -- First press: read every run for two minutes; press again afterwards for the map.
        Patrol.snow_all_until = Patrol.tick + math.ceil(120000 / Patrol.cfg.tick_ms)
        for _, run in pairs(Patrol.runs) do run.next_cover = 0 end
        log('Snow map: reading the snow under every run for two minutes; press F10 again afterwards.')
    end
    local function depth(cm) return cm and string.format('%.0f', cm) or '?' end
    local names = {}
    for k in pairs(Patrol.runs) do names[#names + 1] = k end
    table.sort(names)
    log(string.format('Snow map: %d runs; a cross-section every %.0f m (%d at most), %d points across the run; a cross-section counts as its best %.0f m lane; closes for %.0f m below %.0f cm, reopens with no %.0f m below %.0f cm (cm)',
        #names, Patrol.cfg.snow_sample_spacing_m, Patrol.cfg.snow_stations, Patrol.cfg.snow_lane_points, Patrol.cfg.snow_lane_m,
        Patrol.cfg.thin_stretch_m, Patrol.cfg.thin_close_cm, Patrol.cfg.thin_stretch_m, Patrol.cfg.thin_open_cm))
    local all_stations = {}
    for _, k in ipairs(names) do
        local run = Patrol.runs[k]
        local map = run.snow_map
        if not map then
            log(string.format('  %s: not read yet', name_of(run)))
        else
            local parts, worst, worst_at = {}, math.huge, nil
            for i, st in ipairs(map.stations) do
                parts[#parts + 1] = depth(st.total or nil)
                if st.total and st.total < worst then worst, worst_at = st.total, i end
            end
            local snow = run.snow
            local segments = #(run.trail.curves or {})
            local what = run.bowl and string.format('bowl (a cross-section counts as the depth %.0f %% of its width has)', Patrol.cfg.bowl_width_share * 100) or string.format('%d segment%s read', segments, segments == 1 and '' or 's')
            log(string.format('  %s: %s, %s %s cm; cross-sections top to bottom: %s', name_of(run), what, run.bowl and 'thinnest' or 'best lane',
                depth(run.cover), table.concat(parts, ' ')))
            if snow and snow.thin_m > 0 then
                log(string.format('    thin (below %.0f cm): %.0f m, from %.0f m to %.0f m down the run', Patrol.cfg.thin_close_cm,
                    snow.thin_m, snow.thin_from or 0, snow.thin_to or 0))
            end
            if worst_at then
                local st = map.stations[worst_at]
                local across = {}
                for i, d in ipairs(st.depths or {}) do across[i] = depth(d) end
                log(string.format('    shallowest: cross-section %d at %.0f, %.0f, %.0f m down, %s wide; left to right: %s', worst_at, st.x, st.y,
                    (st.along or 0) / 100, st.width and string.format('%.0f m', st.width / 100) or 'width unknown', table.concat(across, ' ')))
            end
            if not only or only == k then
                for _, st in ipairs(map.stations) do
                    if st.z then all_stations[#all_stations + 1] = st end
                end
            end
        end
    end
    -- The same stations as coloured dots on the run itself (the run open in the panel, else every run read).
    -- F10 again hides them.
    if Patrol.cfg.snow_overlay then
        local ok, Overlay = pcall(require, 'patrol_overlay')
        if ok then
            if Overlay.active() then
                Overlay.hide()
                log('Snow map: dots hidden')
            else
                local placed, note = Overlay.show(Native.world_object(), Patrol.world, Patrol.overlay_stations(), Patrol.cfg, Patrol.overlay_stations)
                log(string.format('Snow map: %d dots shown on the run%s (F10 hides them; they go away after two minutes)', placed, note and (' - ' .. note) or ''))
            end
        else
            log('Snow map: dots unavailable: ' .. tostring(Overlay))
        end
    end
end

-- What the dots show right now: the stations of the run open in the panel, else of every run read so far
-- (every second station, to keep the number of dots down).
function Patrol.overlay_stations()
    local only = nil
    local list = {}
    for k, run in pairs(Patrol.runs or {}) do
        local map = run.snow_map
        if map and (not only or only == k) then
            -- A quick look reads only some stations; the others keep what was read last, so the dots on a run
            -- don't come and go with the kind of reading.
            local cache = run.dot_cache
            if not cache or cache.signature ~= run.signature then cache = {signature = run.signature}; run.dot_cache = cache end
            for i, st in ipairs(map.stations) do
                local n = st.station or i
                if st.z then cache[n] = {x = st.x, y = st.y, z = st.z, total = st.total} end
            end
            for n, st in pairs(cache) do
                if n ~= 'signature' and (only or n % 2 == 1) then
                    list[#list + 1] = {id = k .. '#' .. n, x = st.x, y = st.y, z = st.z, total = st.total}
                end
            end
        end
    end
    return list
end

function Patrol.step()
    Patrol.tick = Patrol.tick + 1
    local flags = Patrol.flags
    Patrol.flags = {}
    if flags.snow_map and Patrol.clock and Patrol.runs then Patrol.snow_map() end
    if flags.describe then
        -- Diagnostic (`skipatrol bowls`): how the game describes trails, type information only.
        log('How the game describes a trail (skipatrol bowls; names and kinds only, no values read):')
        for _, line in ipairs(Native.describe_trail_type()) do log(line) end
        for _, run in pairs(Patrol.runs or {}) do
            if run.bowl then
                local cs = run.trail.curves
                log(string.format('  bowl %s: id %s, %d curve%s (the patrol\'s own copy)', name_of(run), tostring(run.trail.id),
                    #cs, #cs == 1 and '' or 's'))
                for i, c in ipairs(cs) do
                    if i > 40 then log('    ...'); break end
                    log(string.format('    curve %d: %.0f,%.0f,%.0f -> %.0f,%.0f,%.0f -> %.0f,%.0f,%.0f, width %s to %s', i,
                        c[1].x, c[1].y, c[1].z, c[2].x, c[2].y, c[2].z, c[3].x, c[3].y, c[3].z, tostring(c.w0), tostring(c.w1)))
                end
            end
        end
    end
    if flags.reload then Patrol.load_config(); log('settings reloaded') end
    if flags.enable ~= nil and flags.enable ~= Patrol.enabled then
        Patrol.enabled = flags.enable
        remember(Patrol.enabled and 'patrol resumed' or 'patrol paused: reopening the runs it closed')
    end

    local key = Native.world_key()
    if not key then Patrol.clock = nil; if flags.report then Patrol.report() end; return end
    if key ~= Patrol.world then
        Patrol.world = key
        world_changed()
        -- A resort that has just loaded is still being set up, and the engine collects the old world's garbage
        -- right after: touch nothing of it (and keep the panel, dots and snow reader idle) for a few seconds.
        Patrol.settle_until = Patrol.tick + math.max(0, math.ceil((Patrol.cfg.settle_seconds or 5) * 1000 / Patrol.cfg.tick_ms))
    end
    if Patrol.settle_until and Patrol.tick < Patrol.settle_until then
        Patrol.clock = nil
        if flags.report then Patrol.report() end
        return
    end

    local clock = Native.clock()
    -- The heavy work is spread over `spread` checks: runs are read in the first, snow in the second.
    local refresh = math.max(1, math.floor(Patrol.cfg.cover_refresh_seconds * 1000 / Patrol.cfg.tick_ms + 0.5))
    local spread = Patrol.cfg.spread
    local phase = (Patrol.tick - 1) % spread
    if phase ~= 0 then
        Patrol.clock = clock
        if Patrol.runs and next(Patrol.runs) then advance_sampling(refresh) end
        if flags.report then Patrol.report() end
        return
    end
    -- Big resorts are examined in turns: only a few runs are read in full per check.
    local trails, partial
    local read_started = os.clock()
    if clock then trails, partial = Native.trails(Patrol.cfg.runs_per_tick, Patrol.cfg.read_all_segments) end
    Patrol.timing.read = (os.clock() - read_started) * 1000
    local batch = partial or nil
    if not clock or not trails then Patrol.clock = nil; if flags.report then Patrol.report() end; return end
    Patrol.clock = clock
    local system = Patrol.cfg.units ~= 'auto' and Patrol.cfg.units or Native.measurement_system()
    if system ~= Patrol.system then
        Patrol.system = system
        Patrol.fmt = Rules.units(system)
        log('showing ' .. (Patrol.fmt.imperial and 'imperial' or 'metric') .. ' units'
            .. (Patrol.cfg.units ~= 'auto' and ' (config.lua)' or system and ' (the game\'s Measurement System setting)' or ' (setting unreadable)'))
    end
    -- While time is stopped nothing changes on the mountain, except that a
    -- paused patrol still hands back its runs.
    if clock.paused and flags.enable == nil then
        if flags.report then Patrol.report() end
        return
    end
    local now = clock.hours

    -- Weather at the highest point of the resort, where snow falls first.
    local summit
    local seen = {}
    for _, trail in ipairs(trails) do
        local k = Store.key(trail)
        seen[k] = true
        local run = Patrol.runs[k]
        if not run then
            run = {mem = Rules.new_memory(), key = k}
            Patrol.runs[k] = run
            local saved = Patrol.records[k]
            if saved and trail.disabled then
                run.mem.owned, run.mem.restored, run.mem.closed_at = true, true, saved.closed_at or now
                for _, id in ipairs(saved.reasons) do
                    if Rules.REASON_BY_ID[id] then run.mem.reasons[id] = {since = run.mem.closed_at} end
                end
            end
        end
        if trail.fresh or not run.profile then prepare(run, trail) else run.trail = trail; trail.pitch_deg = run.profile.pitch_deg end
        if run.top and (not summit or run.top.z > summit.z) then summit = run.top end
    end
    for k, run in pairs(Patrol.runs) do
        if not seen[k] then
            Patrol.runs[k] = nil
            if Patrol.settings[k] then Patrol.settings[k] = nil; save_settings() end
            if Patrol.records[k] then Patrol.records[k] = nil; Patrol.dirty = true end
            if run.mem.owned then remember(name_of(run) .. ' was removed while closed') end
        end
    end
    if not summit then save_records(); if flags.report then Patrol.report() end; return end

    local weather_type, summit_temperature = Native.weather(summit.x, summit.y, summit.z)
    if not Patrol.weather.hours then Store.restore_weather(Patrol.records['~weather'], Patrol.weather, now) end
    Rules.update_weather(Patrol.weather, Patrol.cfg, now, weather_type, summit_temperature)
    -- Save the snow model about once per game hour.
    local saved = Patrol.records['~weather']
    if not saved or not saved.closed_at or math.abs(now - saved.closed_at) >= 1 then
        Patrol.records['~weather'] = Store.weather_record(Patrol.weather)
        Patrol.dirty = true
    end
    Patrol.danger = Rules.danger(Patrol.weather, Patrol.cfg)
    if Patrol.last_danger and Patrol.danger ~= Patrol.last_danger then
        remember(string.format('avalanche danger is now %d (%s)', Patrol.danger, Rules.DANGER_NAMES[Patrol.danger]))
    end
    Patrol.last_danger = Patrol.danger

    if spread == 1 then advance_sampling(refresh) end
    local index = 0
    local switches              -- the switches of runs decided out of turn, read in one pass when first needed
    for _, trail in ipairs(trails) do
        index = index + 1
        local k = Store.key(trail)
        local run = Patrol.runs[k]
        if batch and not trail.fresh then
            -- Big resorts read a few runs per check in turns, which took over a minute to come round on a 53-run
            -- resort. A run whose snow was just read is decided now, with its switch read right now.
            if not run.decide_now then goto next_run end
            if not switches then
                local ids = {}
                for _, t in ipairs(trails) do
                    local r = Patrol.runs[Store.key(t)]
                    if r and r.decide_now and not t.fresh then ids[#ids + 1] = t.id end
                end
                switches = Native.disabled_many(ids)
            end
            if switches[trail.id] == nil then goto next_run end
            trail.disabled = switches[trail.id]
        end
        run.decide_now = nil
        if not Patrol.cfg.thin_cover then run.cover, run.snow = nil, nil end
        local _, temperature = Native.weather(run.top.x, run.top.y, run.top.z)
        run.temperature = temperature or summit_temperature
        local grooming = Patrol.cfg.grooming and Native.grooming(trail.id) or false
        local c = context(run, now, run.temperature, grooming)
        local action, message = Rules.decide(trail, c, run.mem)
        if action then
            local ok, failure = Native.set_disabled(trail.id, action == 'close')
            if ok then
                trail.disabled = action == 'close'
                remember(name_of(run) .. ' ' .. message)
                if Patrol.cfg.alerts then
                    local what = message:gsub('^closed: ', 'Closed by ski patrol: '):gsub('^reopened: ', 'Reopened by ski patrol: ')
                    local name = trail.name and trail.name ~= '' and trail.name or ('Run ' .. trail.id)
                    local top = run.top or {}
                    local shown, why = Native.alert(what, name, top.x, top.y, top.z)
                    if not shown and not Patrol.alert_failed then
                        Patrol.alert_failed = true
                        log('in-game alerts unavailable: ' .. tostring(why))
                    end
                end
            else
                log(string.format('could not %s %s: %s', action, name_of(run), tostring(failure)))
                if action == 'close' then run.mem.owned, run.mem.reasons = false, {} else run.mem.owned = true end
            end
        elseif message then
            remember(name_of(run) .. ': ' .. message)
        end
        record(k, run.mem)
        ::next_run::
    end
    save_records()
    if flags.report then Patrol.report() end
end

------------------------------------------------------------------------
-- Trail panel support: status of one run and the player's buttons
------------------------------------------------------------------------
-- The game's trail panel shows the run's name, so runs are found by name.
local function runs_named(name)
    local found = {}
    for key, run in pairs(Patrol.runs) do
        if run.trail.name == name then found[#found + 1] = {key = key, run = run} end
    end
    return found
end

local function hours_text(h)
    if h < 1 then return string.format('%d min', math.max(1, math.floor(h * 60 + 0.5))) end
    return string.format('%.1f h', h)
end

-- The game itself closes runs too (since CL8198): "Closed: not enough snow",
-- "Closed: avalanche danger", "Closed by rope". Those aren't the native
-- manual switch the patrol uses, so the patrol can't open them; the panel
-- just explains them. `game_status` is the panel's own status line.
local GAME_CLOSURES = {
    {pattern = 'snow', text = 'Closed by the game: not enough snow on the run. It reopens by itself once there is '
        .. 'enough snow (snowfall or snowmaking). The ski patrol can\'t reopen it.'},
    {pattern = 'avalanche', text = 'Closed by the game: avalanche danger. It reopens by itself when the danger '
        .. 'passes. The ski patrol can\'t reopen it.'},
    {pattern = 'rope', text = 'Closed by a rope. Remove the rope to reopen the run.'},
}
local function game_closure(game_status)
    if type(game_status) ~= 'string' then return nil end
    local s = game_status:lower()
    if not s:find('^%s*%[?closed') or s:find('by you', 1, true) then return nil end
    for _, closure in ipairs(GAME_CLOSURES) do
        if s:find(closure.pattern, 1, true) then return closure.text end
    end
    return 'Closed by the game (' .. game_status:gsub('^%s+', ''):gsub('%s+$', '') .. '). The ski patrol can\'t reopen it.'
end
Patrol.game_closure = game_closure

-- What the panel shows for the run called `name`:
-- {text, tone ('closed'|'open'|'you'|'info'), key (the run's store key, nil when there is no single run),
--  allowed (set of reason ids that may close it)}
-- The game's own Open/Closed switch is the only open/close button: the patrol notices when you
-- reopen one of its runs and leaves it alone.
function Patrol.panel_status(name, game_status)
    local found = runs_named(name or '')
    local key = #found == 1 and found[1].key or nil
    local function result(text, tone)
        return {text = text, tone = tone, key = key, allowed = key and Patrol.settings[key] or {}}
    end
    -- The patrol reads each run's open/closed switch only now and then; the run in the panel is asked right now.
    if #found == 1 then
        local live = Native.disabled_now(found[1].run.trail.id)
        if live ~= nil then found[1].run.trail.disabled = live end
    end
    local game = game_closure(game_status)
    if game and not (#found == 1 and found[1].run.trail.disabled) then return result(game, 'closed') end
    if not Patrol.clock then return result('The ski patrol starts once the resort is running.', 'info') end
    if #found == 0 then return result('The ski patrol hasn\'t looked at this run yet.', 'info') end
    if #found > 1 then
        return result('Two runs are called ' .. name .. '. Rename one to set up the patrol for it.', 'info')
    end
    local run = found[1].run
    local mem, now = run.mem, Patrol.clock.hours
    if run.trail.disabled and mem.owned then
        local c = context(run, now, run.temperature, mem.groom_since ~= nil)
        c.grooming, c.grooming_hours = mem.groom_since ~= nil, mem.groom_since and now - mem.groom_since or 0
        local why = Rules.describe(run.trail, c, mem)
        if why == '' then why = 'conditions are being checked' end
        local eta = Rules.reopen_eta(run.trail, c, mem)
        local when = eta and ('It reopens by itself in about ' .. hours_text(eta) .. ' of game time.')
            or 'It stays closed while this lasts.'
        return result(string.format('Closed by ski patrol: %s. %s Use the Open/Closed switch above to reopen it now; the patrol then leaves it alone for %g game hours.',
            why, when, Patrol.cfg.override_hours), 'closed')
    elseif run.trail.disabled then
        return result('Closed by you. The ski patrol never reopens runs you close.', 'you')
    elseif not Patrol.enabled then
        return result('Open. The ski patrol is paused (Ctrl+F9 resumes it).', 'info')
    elseif mem.override_until and mem.override_until > now then
        return result(string.format('Open. You reopened it, so the ski patrol leaves it alone for another %s. Changing a condition below hands it back now.',
            hours_text(mem.override_until - now)), 'you')
    end
    local set = Patrol.settings[key] or {}
    if next(set) == nil then
        return result('Open. The ski patrol is not set to close this run. Switch on the conditions below that should close it.', 'info')
    end
    local note = ''
    if set.thin_cover and Patrol.cfg.thin_cover and not Native.snow_available() then
        note = ' Thin snow can\'t be checked: ' .. tostring(Native.snow_problem()) .. '.'
    end
    return result(string.format('Open. The ski patrol is watching it (%.0f° at its steepest).',
        run.profile and run.profile.pitch_deg or 0) .. note, 'open')
end

-- How long each check takes (CPU milliseconds on the game thread), for the report and for the log when one is slow.
Patrol.timing = {count = 0, total = 0, max = 0, slow_logged = 0}
local function guarded_step()
    local started = os.clock()
    local ok, failure = pcall(Patrol.step)
    local ms = (os.clock() - started) * 1000
    local t = Patrol.timing
    if Patrol.clock then
        t.count, t.total, t.max, t.last = t.count + 1, t.total + ms, math.max(t.max, ms), ms
        if ms > 10 and t.slow_logged < 10 then
            t.slow_logged = t.slow_logged + 1
            local n = 0
            for _ in pairs(Patrol.runs) do n = n + 1 end
            log(string.format('slow check: %.1f ms for %d runs (reading the runs %.1f ms)', ms, n, t.read or 0))
        end
    end
    if not ok then
        Patrol.failures = (Patrol.failures or 0) + 1
        if Patrol.failures <= 5 then log('error: ' .. tostring(failure)) end
    end
end
Patrol.guarded_step = guarded_step

-- Between checks: with the C++ reader a run costs about a millisecond to read, so the once-a-second check was
-- what made a full pass over a big resort take minutes. Snow is also read every other frame, for
-- snow_ms_per_frame, which is too little to be felt. The PatrolSnow.dll fallback goes through files, so it stays
-- with the checks.
local frame_errors = 0
local function sample_between_checks()
    local ms = Patrol.cfg and Patrol.cfg.snow_ms_per_frame or 0
    if ms <= 0 or not (Patrol.enabled and Patrol.clock and Patrol.runs and next(Patrol.runs)) then return end
    if Native.snow_reader() ~= 'core' then return end
    if Native.world_key() ~= Patrol.world then return end           -- the resort changed: wait for the next check
    if Patrol.snow_all_until and Patrol.tick < Patrol.snow_all_until then ms = ms * 2 end
    local refresh = math.max(1, math.floor(Patrol.cfg.cover_refresh_seconds * 1000 / Patrol.cfg.tick_ms + 0.5))
    local ok, failure = pcall(advance_sampling, refresh, ms)
    if not ok and frame_errors < 5 then
        frame_errors = frame_errors + 1
        log('error (snow between checks): ' .. tostring(failure))
    end
end
Patrol.sample_between_checks = sample_between_checks
if type(LoopInGameThreadAfterFrames) == 'function' then
    pcall(LoopInGameThreadAfterFrames, 2, sample_between_checks)
end

-- The Mods menu can switch the mod off and on without a restart, and the loader
-- reports managed key presses as requests; both only set flags for the next step.
local function poll_loader()
    Mod.poll(function(live)
        Patrol.flags.enable = live and Patrol.cfg.enabled or false
        Patrol.flags.report = true
    end, {
        ['Write patrol report'] = function() Patrol.flags.report = true end,
        ['Write snow map'] = function() Patrol.flags.snow_map = true end,
        ['Pause or resume patrol'] = function()
            Patrol.flags.enable = not Patrol.enabled
            Patrol.flags.report = true
        end,
    })
end

local function schedule()
    ExecuteWithDelay(Patrol.cfg.tick_ms, function()
        ExecuteInGameThread(function() poll_loader(); guarded_step() end)
        schedule()
    end)
end

-- Key and console callbacks only set flags; the game-thread tick acts on them.
local function command(parameters)
    local word = parameters and parameters[1] and tostring(parameters[1]):lower() or 'report'
    if word == 'on' then Patrol.flags.enable = true
    elseif word == 'off' then Patrol.flags.enable = false
    elseif word == 'reload' then Patrol.flags.reload = true
    elseif word == 'report' then Patrol.flags.report = true
    elseif word == 'bowls' then Patrol.flags.describe = true; return true
    else return false end
    Patrol.flags.report = true
    return true
end
Patrol.command = command

function Patrol.install()
    Patrol.load_config()
    if type(RegisterConsoleCommandHandler) == 'function' then
        RegisterConsoleCommandHandler('skipatrol', function(_, parameters, output)
            local ok = command(parameters)
            local reply = ok and 'Ski patrol: report follows in the UE4SS log' or 'Usage: skipatrol [report|on|off|reload]'
            if output then pcall(function() output:Log(reply) end) end
            return true
        end)
    end
    Mod.start()
    Mod.bind('F9', nil, 'Write patrol report', function() Patrol.flags.report = true end)
    Mod.bind('F10', nil, 'Write snow map', function() Patrol.flags.snow_map = true end)
    Mod.bind('F9', 'CONTROL', 'Pause or resume patrol', function()
        Patrol.flags.enable = not Patrol.enabled
        Patrol.flags.report = true
    end)
    schedule()
    log(string.format('%s loaded%s. F9 for a report, Ctrl+F9 to pause or resume.', VERSION,
        Patrol.enabled and '' or ' (paused by config.lua)'))
end

Patrol.reasons = Rules.REASONS
Patrol.install()

-- The "Ski patrol" section in the game's trail panel. Optional: if anything
-- about the panel is different in this game build, the patrol still runs.
if Patrol.cfg.trail_panel then
    local ok, Panel = pcall(require, 'patrol_panel')
    if ok then
        local started, failure = pcall(Panel.install, Patrol)
        if not started then log('trail panel unavailable: ' .. tostring(failure)) end
        Patrol.panel = Panel
    else
        log('trail panel unavailable: ' .. tostring(Panel))
    end
end
-- The game's own Open/Closed switch (found by the probe: it calls OnOpenClosedToggleClicked on the panel and
-- never SetTrailDisabled from script). After each click the run's switch is read at once, so the patrol and
-- the panel know about it without waiting for their slow rotation.
function Patrol.switch_clicked(widget)
    if not widget or not Patrol.clock then return end
    local name
    pcall(function() name = widget.TrailNameLabel:GetText():ToString() end)
    local found = runs_named(name or '')
    if #found ~= 1 then return end
    local live = Native.disabled_now(found[1].run.trail.id)
    if live ~= nil then found[1].run.trail.disabled = live end
    if Patrol.panel and Patrol.panel.refresh then pcall(Patrol.panel.refresh) end
end

local function hook_switch(tries)
    if type(RegisterHook) ~= 'function' then return end
    local ok = pcall(RegisterHook, '/Script/SkiResortSimulator.TrailEditWidget:OnOpenClosedToggleClicked',
        function() end,
        function(self)
            pcall(function() Patrol.switch_clicked(self:get()) end)
        end)
    if not ok and tries > 0 and type(ExecuteWithDelay) == 'function' then
        ExecuteWithDelay(20000, function() hook_switch(tries - 1) end)
    elseif not ok then
        log('Open/Closed switch hook unavailable; the panel reads the switch live instead')
    end
end
hook_switch(3)

-- The snow dots (F10). Optional too.
if Patrol.cfg.snow_overlay then
    local ok, Overlay = pcall(require, 'patrol_overlay')
    if ok then
        local started, failure = pcall(Overlay.install, Patrol)
        if not started then log('snow dots unavailable: ' .. tostring(failure)) end
    end
end

return Patrol
