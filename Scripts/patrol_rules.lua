-- Ski patrol decisions. Pure Lua with no game access, so it can be tested
-- outside Ski-E-O!. Times are game hours (TimeSubsystem total hours elapsed),
-- distances are centimetres (Unreal units), temperatures are Celsius.
local Rules = {}

Rules.DEFAULTS = {
    enabled = true,
    -- How often the patrol looks at the mountain (real milliseconds).
    tick_ms = 1000,
    -- Snow depth along each run is resampled at most this often (real seconds).
    cover_refresh_seconds = 60,
    -- Runs examined per check. Resorts with more runs are looked at in turns, so a check never takes long
    -- enough to be felt as a stutter.
    runs_per_tick = 2,
    -- The heavy work is spread over this many checks: reading runs in one, snow in the next, then a rest.
    spread = 3,
    -- Snow is read until this many milliseconds of a check are used (8 for two minutes after F10). A frame at
    -- 60 fps is 16.7 ms. Points go to the reader in big batches, because each call costs a few file operations.
    snow_ms_per_tick = 4,
    -- With the C++ reader (PatrolCore) snow is also read between checks, every other frame, for this many
    -- milliseconds (twice that for two minutes after F10). 0 turns that off.
    snow_ms_per_frame = 1.5,
    settle_seconds = 5,
    -- At most this many snow points a check, however fast the PC is.
    snow_points_per_tick = 4096,
    -- A cross-section of the run is read every this many metres (more apart on long runs, see snow_stations).
    snow_sample_spacing_m = 10,
    -- Snow is read at up to this many cross-sections along a run.
    snow_stations = 128,
    -- Each cross-section has this many points spread across the run's own width (the game's corridor width).
    -- Points the game says are outside the run are left out. Without a width the points are the line and
    -- `snow_edge_offset_m` to either side.
    snow_lane_points = 5,
    -- A cross-section is skiable when some lane this wide across it has enough snow; its depth is that lane's.
    -- So a thin edge, a dug-out spot by a lift or a hut beside the run never closes the run by itself.
    snow_lane_m = 5,
    -- Bowls: a cross-section of a bowl is skiable when at least this share of its width has enough snow (one good
    -- 5 m lane is no use on a bowl hundreds of metres wide). The 20 m rule then applies as on a run.
    bowl_width_share = 0.5,
    -- Read every segment of a run (AdditionalCurves), by length and index. false: only the first segment, as
    -- before 0.4.1 (reading them with ForEach crashed the game on CL8198; this way passed on CL8239).
    read_all_segments = true,
    -- F10 shows a dot on the run at every station (a widget on the screen, nothing is spawned in the world).
    snow_overlay = true,
    snow_edge_offset_m = 3,
    -- Steepness is the steepest average pitch over any section this long.
    pitch_window_m = 20,

    -- Avalanche danger (European 1-5 scale), from a new-snow model.
    avalanche = true,
    new_snow_levels_cm = {10, 25, 40, 60},   -- 2, 3, 4, 5 at or above each
    blizzard_cm_per_hour = 4,
    snowfall_cm_per_hour = 2,
    snow_below_c = 1.5,                        -- precipitation is snow at or below this
    settle_half_life_hours = 36,               -- new snow stabilises over time
    warm_settle_half_life_hours = 12,          -- faster above 0 °C
    warming_c = 2,                             -- warm spell on new snow raises danger
    -- Close runs at least this steep (degrees) at each danger level.
    avalanche_pitch_deg = {[3] = 30, [4] = 25, [5] = 20},
    avalanche_control_hours = 2,               -- control work before reopening

    -- Blizzard: close exposed runs, reopen after the storm has passed.
    storm = true,
    storm_pitch_deg = 22,
    storm_difficulty = 2,                      -- native 0 beginner .. 3 extreme
    storm_clear_hours = 1,

    -- Thin snow cover (needs the Custom Map loader's snow sampler).
    thin_cover = true,
    thin_close_cm = 25,
    thin_open_cm = 35,
    thin_percentile = 10,                      -- (not used any more; kept so old config files still load)
    -- Close only when cross-sections without a skiable lane run on for this long; reopen when no stretch this
    -- long is below thin_open_cm.
    thin_stretch_m = 20,
    -- With no snow reading, a thin-snow closure is kept this long (game hours) before it is let go.
    snow_unknown_hold_hours = 2,

    -- Close a run while a snowcat is grooming it.
    grooming = true,
    grooming_max_hours = 4,                    -- ignore grooming jobs that never end

    -- Extreme cold.
    cold = true,
    cold_close_c = -30,
    cold_open_c = -26,

    -- Units shown in messages: 'auto' follows the game's Measurement System setting,
    -- or force 'metric' / 'imperial'.
    units = 'auto',

    -- General.
    min_closed_hours = 0.5,
    -- If you reopen a run the patrol closed, the patrol leaves it alone this long.
    override_hours = 24,
    -- Show the "Ski patrol" section (closure reason, reopen button) in the trail panel.
    trail_panel = true,
    -- Tell you in the game when the patrol closes or reopens a run: the alert under the bell (top right) and a
    -- row in its list. The game's list only takes guest alerts, so a row reads "0 guests: Closed by ski patrol:
    -- ... (Run name)".
    alerts = true,
    log_prefix = '[Ski Patrol]',
}

local function finite(n) return type(n) == 'number' and n == n and math.abs(n) < 1e12 end

local function copy(value)
    if type(value) ~= 'table' then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = copy(v) end
    return out
end
Rules.copy = copy

-- Merge user overrides into the defaults. Unknown keys and wrong types are
-- reported and ignored rather than stopping the mod.
function Rules.config(user, warn)
    local cfg = copy(Rules.DEFAULTS)
    warn = warn or function() end
    for key, value in pairs(user or {}) do
        local default = Rules.DEFAULTS[key]
        if default == nil then
            warn('unknown setting ' .. tostring(key))
        elseif type(default) ~= type(value) or (type(value) == 'number' and not finite(value)) then
            warn('setting ' .. tostring(key) .. ' should be a ' .. type(default))
        elseif type(value) == 'table' then
            local ok = true
            for k, v in pairs(value) do ok = ok and type(k) == 'number' and finite(v) end
            if ok then cfg[key] = copy(value) else warn('setting ' .. key .. ' should list numbers') end
        else
            cfg[key] = value
        end
    end
    cfg.tick_ms = math.max(250, math.min(60000, cfg.tick_ms))
    cfg.runs_per_tick = math.max(1, math.floor(cfg.runs_per_tick))
    cfg.snow_points_per_tick = math.max(1, math.floor(cfg.snow_points_per_tick))
    cfg.snow_ms_per_tick = math.max(0.5, math.min(12, cfg.snow_ms_per_tick))
    cfg.snow_ms_per_frame = math.max(0, math.min(6, tonumber(cfg.snow_ms_per_frame) or 0))
    cfg.settle_seconds = math.max(0, math.min(30, tonumber(cfg.settle_seconds) or 5))
    cfg.spread = math.max(1, math.floor(cfg.spread))
    cfg.snow_sample_spacing_m = math.max(5, cfg.snow_sample_spacing_m)
    cfg.snow_stations = math.max(4, math.min(256, math.floor(cfg.snow_stations)))
    cfg.snow_lane_points = math.max(1, math.min(9, math.floor(cfg.snow_lane_points)))
    cfg.snow_lane_m = math.max(0, cfg.snow_lane_m)
    cfg.bowl_width_share = math.max(0.05, math.min(1, cfg.bowl_width_share))
    cfg.thin_stretch_m = math.max(0, cfg.thin_stretch_m)
    cfg.snow_unknown_hold_hours = math.max(0, cfg.snow_unknown_hold_hours)
    cfg.snow_edge_offset_m = math.max(0, math.min(15, cfg.snow_edge_offset_m))
    cfg.pitch_window_m = math.max(5, cfg.pitch_window_m)
    if cfg.units ~= 'auto' and cfg.units ~= 'metric' and cfg.units ~= 'imperial' then
        warn("setting units should be 'auto', 'metric' or 'imperial'")
        cfg.units = 'auto'
    end
    if cfg.thin_open_cm < cfg.thin_close_cm then cfg.thin_open_cm = cfg.thin_close_cm end
    if cfg.cold_open_c < cfg.cold_close_c then cfg.cold_open_c = cfg.cold_close_c end
    return cfg
end

------------------------------------------------------------------------
-- Units for messages (the rules themselves always work in cm, m and °C)
------------------------------------------------------------------------
local function num(v, decimals) return string.format('%.' .. (decimals or 0) .. 'f', v) end
Rules.METRIC = {
    imperial = false,
    depth = function(cm) return num(cm) .. ' cm' end,
    temperature = function(c) return num(c) .. ' °C' end,
    length = function(m) return num(m) .. ' m' end,
}
Rules.IMPERIAL = {
    imperial = true,
    depth = function(cm) return num(cm / 2.54) .. ' in' end,
    temperature = function(c) return num(c * 9 / 5 + 32) .. ' °F' end,
    length = function(m) return num(m * 3.28084) .. ' ft' end,
}
-- system: 'imperial' or anything else (metric)
function Rules.units(system) return system == 'imperial' and Rules.IMPERIAL or Rules.METRIC end

------------------------------------------------------------------------
-- Run geometry
------------------------------------------------------------------------

-- Native trails are chains of quadratic Bézier curves {a, c, b} with
-- {x, y, z} points. Returns a polyline sampled about every `step` cm.
function Rules.polyline(curves, step)
    step = step or 500
    local points = {}
    for _, curve in ipairs(curves) do
        local a, c, b = curve[1], curve[2], curve[3]
        local w0 = finite(curve.w0) and curve.w0 > 0 and curve.w0 or nil
        local w1 = finite(curve.w1) and curve.w1 > 0 and curve.w1 or w0
        local chord = math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2 + (b.z - a.z) ^ 2)
        local n = math.max(1, math.min(200, math.ceil(chord / step)))
        for i = (#points == 0 and 0 or 1), n do
            local t = i / n
            local u = 1 - t
            points[#points + 1] = {
                x = u * u * a.x + 2 * u * t * c.x + t * t * b.x,
                y = u * u * a.y + 2 * u * t * c.y + t * t * b.y,
                z = u * u * a.z + 2 * u * t * c.z + t * t * b.z,
                w = w0 and (w0 + (w1 - w0) * t) or nil,
            }
        end
    end
    return points
end

-- Length, vertical drop and steepest pitch (degrees) of a polyline.
function Rules.profile(points, window_m)
    local window = (window_m or 20) * 100
    local along = {0}
    for i = 2, #points do
        local a, b = points[i - 1], points[i]
        along[i] = along[i - 1] + math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
    end
    local length = along[#along] or 0
    local pitch = 0
    local j = 1
    for i = 2, #points do
        -- Shortest section ending at i that spans the window (or the whole run).
        while j + 1 < i and along[i] - along[j + 1] >= window do j = j + 1 end
        local horizontal = along[i] - along[j]
        if horizontal >= math.min(window, length) and horizontal > 0 then
            local drop = math.abs(points[j].z - points[i].z)
            pitch = math.max(pitch, math.deg(math.atan(drop, horizontal)))
        end
    end
    local drop = #points > 1 and math.abs(points[1].z - points[#points].z) or 0
    return {length_m = length / 100, drop_m = drop / 100, pitch_deg = pitch}
end

-- Cross-sections ("stations") evenly spaced along the run, at most `limit` of them, for snow samples.
-- opts.lanes: points across the run where its width is known (`w` on the polyline points, the game's corridor
-- width in cm), spread over 90 % of it; opts.edge_cm: without a width, the line and this far to either side
-- (0 = the line only). The result is the flat list of points, each
-- {x, y, z, station, lane (1 = left .. n = right), offset (cm, left negative), side (-1, 0, 1), along (cm)}.
-- `opts` may also be a number (edge_cm), as before.
function Rules.sample_points(points, spacing_m, limit, opts)
    limit = limit or 64
    if type(opts) ~= 'table' then opts = {edge_cm = opts} end
    local spacing = spacing_m * 100
    local out, carried, along = {}, 0, 0
    if #points == 0 then return out end
    local function station(a, b, t, at_along)
        local dx, dy = b.x - a.x, b.y - a.y
        local d = math.sqrt(dx * dx + dy * dy)
        local at = {x = a.x + dx * t, y = a.y + dy * t, z = (a.z or 0) + ((b.z or 0) - (a.z or 0)) * t, along = at_along}
        if a.w and b.w then at.w = a.w + (b.w - a.w) * t else at.w = a.w or b.w end
        if d > 0 then at.nx, at.ny = -dy / d, dx / d else at.nx, at.ny = 0, 0 end
        return at
    end
    local first = points[2] or points[1]
    out[1] = station(points[1], first, 0, 0)
    for i = 2, #points do
        local a, b = points[i - 1], points[i]
        local d = math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
        local s = spacing - carried
        while s <= d do
            out[#out + 1] = station(a, b, s / d, along + s)
            s = s + spacing
        end
        carried = d - (s - spacing)
        along = along + d
    end
    local last, before = points[#points], points[#points - 1] or points[#points]
    if out[#out].x ~= last.x or out[#out].y ~= last.y then out[#out + 1] = station(before, last, 1, along) end
    if #out > limit then
        local thinned = {}
        for i = 1, limit do thinned[i] = out[1 + math.floor((i - 1) * (#out - 1) / (limit - 1) + 0.5)] end
        out = thinned
    end
    local flat = {}
    local lanes = math.max(1, math.floor(opts.lanes or 1))
    for i, at in ipairs(out) do
        local offsets = {0}
        if at.nx == 0 and at.ny == 0 then
            offsets = {0}
        elseif at.w and lanes > 1 then
            offsets = {}
            local half = at.w * 0.45
            for k = 1, lanes do offsets[k] = -half + 2 * half * (k - 1) / (lanes - 1) end
        elseif opts.edge_cm and opts.edge_cm > 0 then
            offsets = {-opts.edge_cm, 0, opts.edge_cm}
        end
        for k, off in ipairs(offsets) do
            -- The normal (nx, ny) points to the left of the direction of travel.
            flat[#flat + 1] = {x = at.x + at.nx * -off, y = at.y + at.ny * -off, z = at.z, station = i, lane = k,
                offset = off, side = off < 0 and -1 or (off > 0 and 1 or 0), along = at.along, width = at.w,
                outer = #offsets > 1 and (k == 1 or k == #offsets) or nil}
        end
    end
    return flat
end

-- The depth of the best lane across one cross-section. `cells` = {offset (cm), depth (cm) or nil} left to right;
-- a point without a reading splits the cross-section. Each point stands for a strip as wide as the gap between
-- points. A lane is the fewest neighbouring points whose strips are together at least `lane_cm` wide (all of
-- them when the run is narrower), and counts as its thinnest point; the best lane is the deepest of those.
-- nil when no point has a reading.
function Rules.best_lane(cells, lane_cm)
    local gap
    for i = 2, #cells do
        local d = cells[i].offset - cells[i - 1].offset
        if d > 0 and (gap == nil or d < gap) then gap = d end
    end
    gap = gap or lane_cm
    local best
    local group = {}
    local function consider(low) if best == nil or low > best then best = low end end
    local function finish()
        local n = #group
        if n == 0 then return end
        if group[n].offset - group[1].offset + gap < lane_cm then
            local low = math.huge
            for _, c in ipairs(group) do low = math.min(low, c.depth) end
            consider(low)
        else
            for i = 1, n do
                local low, j = math.huge, i
                while j <= n do
                    low = math.min(low, group[j].depth)
                    if group[j].offset - group[i].offset + gap >= lane_cm then break end
                    j = j + 1
                end
                if j > n then break end            -- no lane this wide starts here
                consider(low)
            end
        end
        group = {}
    end
    for _, c in ipairs(cells) do
        if c.depth ~= nil and finite(c.depth) then group[#group + 1] = c else finish() end
    end
    finish()
    return best
end

-- One reading per cross-section from the readings of its points (`rows`, same order as `points`; a row is
-- {total = cm} or false). `total` is the best lane's depth (with `share`, for a bowl: the depth that share of
-- the cross-section's width has at least) (false when nothing was read), `thinnest` the
-- thinnest point; line, left and right are the middle point and the two outer ones (for the snow map).
function Rules.stations(points, rows, lane_cm, share)
    lane_cm = lane_cm or 500
    local out, order = {}, {}
    for i, p in ipairs(points) do
        local st = out[p.station]
        if not st then
            st = {x = p.x, y = p.y, z = p.z, along = p.along, width = p.width, cells = {}}
            out[p.station] = st
            order[#order + 1] = p.station
        end
        local row = rows[i]
        local depth = row and finite(row.total) and row.total or nil
        st.cells[#st.cells + 1] = {offset = p.offset or (p.side or 0), depth = depth, side = p.side or 0}
        if p.side == 0 or p.offset == 0 then st.x, st.y = p.x, p.y end
    end
    local list = {}
    for _, k in ipairs(order) do
        local st = out[k]
        table.sort(st.cells, function(a, b) return a.offset < b.offset end)
        local thinnest, line = nil, nil
        local mid = st.cells[math.floor((#st.cells + 1) / 2)]
        for _, c in ipairs(st.cells) do
            if c.depth and (thinnest == nil or c.depth < thinnest) then thinnest = c.depth end
        end
        line = mid and mid.depth
        local lane
        if share then
            -- A bowl: the depth that `share` of the cross-section's width has at least (its points are evenly
            -- spaced, so each stands for the same width).
            local known = {}
            for _, c in ipairs(st.cells) do if c.depth then known[#known + 1] = c.depth end end
            table.sort(known, function(a, b) return a > b end)
            if #known > 0 then lane = known[math.max(1, math.min(#known, math.ceil(#known * share)))] end
        else
            lane = Rules.best_lane(st.cells, lane_cm)
        end
        local depths = {}
        for i, c in ipairs(st.cells) do depths[i] = c.depth end
        list[#list + 1] = {station = k, total = lane or false, thinnest = thinnest, line = line,
            left = st.cells[1] and st.cells[1].depth, right = st.cells[#st.cells] and st.cells[#st.cells].depth,
            depths = depths, x = st.x, y = st.y, z = st.z, along = st.along, width = st.width}
    end
    return list
end

-- The longest stretch of the run whose cross-sections are all below `below_cm` (a cross-section without a
-- reading ends a stretch). Each cross-section stands for the run halfway to its neighbours. Returns the length
-- in m and where it starts and ends (m from the top), or 0.
function Rules.thin_stretch(stations, below_cm)
    local best, best_from, best_to = 0, nil, nil
    local n = #stations
    local function edge(i, side)
        local st, other = stations[i], stations[i + side]
        if not (st.along and other and other.along) then return st.along or 0 end
        return (st.along + other.along) / 2
    end
    local i = 1
    while i <= n do
        local st = stations[i]
        if st.total and st.total < below_cm then
            local j = i
            while j + 1 <= n and stations[j + 1].total and stations[j + 1].total < below_cm do j = j + 1 end
            local from, to = edge(i, -1), edge(j, 1)
            if i == 1 then from = stations[1].along or 0 end
            if j == n then to = stations[n].along or to end
            local length = (to - from) / 100
            if j == i and length <= 0 then length = 0 end
            if length > best then best, best_from, best_to = length, from / 100, to / 100 end
            i = j + 1
        else
            i = i + 1
        end
    end
    return best, best_from, best_to
end

-- What the thin-snow rule needs to know about a run, from its cross-sections: nil when fewer than 60 % of
-- them could be read. cover = the shallowest best lane (for the report); thin_m / thin_from / thin_to = the
-- longest stretch below thin_close_cm; open_m = the longest stretch below thin_open_cm.
function Rules.snow(stations, cfg)
    local known, cover = 0, nil
    for _, st in ipairs(stations) do
        if st.total and finite(st.total) then
            known = known + 1
            if cover == nil or st.total < cover then cover = st.total end
        end
    end
    if #stations == 0 or known < math.max(1, math.ceil(#stations * 0.6)) then return nil end
    local thin_m, from, to = Rules.thin_stretch(stations, cfg.thin_close_cm)
    local open_m = Rules.thin_stretch(stations, cfg.thin_open_cm)
    return {cover = cover, thin_m = thin_m, thin_from = from, thin_to = to, open_m = open_m, known = known, count = #stations}
end

-- Snow cover of a run from samples ({total=cm} or false). Returns the given
-- percentile depth, or nil when too few samples are ready to judge.
function Rules.cover(samples, percentile)
    local depths = {}
    for _, s in ipairs(samples) do if s and s.total and finite(s.total) then depths[#depths + 1] = s.total end end
    if #samples == 0 or #depths < math.max(1, math.ceil(#samples * 0.6)) then return nil end
    table.sort(depths)
    local index = math.max(1, math.min(#depths, math.ceil(#depths * (percentile or 10) / 100)))
    return depths[index]
end

------------------------------------------------------------------------
-- Bowls (wide open areas instead of a line)
------------------------------------------------------------------------

-- A bowl's curve doesn't trace where people ski (on CL8239 it is all zeros), so its snow can't be read along it.
-- Instead a grid is laid over the bowl's area: the game's BowlOutline (or BowlCenter and BowlRadius) says which
-- points are inside, or failing those the game is asked (IsPositionInCorridor, which says no to every point of a
-- bowl on CL8239). The grid becomes cross-sections every
-- `spacing_m` down the fall line with a point every `lane_m` across, exactly like a run's. The same rules then
-- apply: a cross-section is skiable when some lane across it has enough snow, and the bowl closes only when
-- unskiable cross-sections run on for thin_stretch_m.
--
-- Rules.bowl_survey(curves, opts) starts a survey; Rules.bowl_step(job, ask) does one question to the game
-- (ask.inside(x, y) -> true / false / nil, ask.height(x, y) -> z or nil) and returns true once the survey is
-- done. Then job.samples are the snow points (as Rules.sample_points makes them, already marked inside or
-- outside) and job.line the bowl's fall line with heights (for its length, drop and pitch).
Rules.BOWL = {
    min_radius_m = 50,      -- the first area looked at reaches at least this far from the bowl's curve
    grow_m = 50,            -- an edge of the area that still has bowl on it moves out this far, and is asked again
    max_extent_m = 1500,    -- however far a bowl seems to go, it is never looked at past this, either way
    max_questions = 30000,  -- ...nor with more questions than this (about 3 s of game calls in all, spread out)
    max_stations = 160,
}

function Rules.bowl_survey(curves, opts)
    opts = opts or {}
    local B = Rules.BOWL
    local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
    local high, low, width = nil, nil, 0
    for _, c in ipairs(curves or {}) do
        for _, q in ipairs({c[1], c[2], c[3]}) do
            if q and finite(q.x) and finite(q.y) then
                minx, maxx, miny, maxy = math.min(minx, q.x), math.max(maxx, q.x), math.min(miny, q.y), math.max(maxy, q.y)
                if c[2] ~= q then           -- the control point is off the curve: not for the fall line
                    if not high or (q.z or 0) > (high.z or 0) then high = q end
                    if not low or (q.z or 0) < (low.z or 0) then low = q end
                end
            end
        end
        for _, w in ipairs({c.w0, c.w1}) do if finite(w) and w > width then width = w end end
    end
    -- The game's own outline of the bowl (points around its edge) and its centre and radius, where it has
    -- them: then whether a point is in the bowl is worked out here, without asking the game.
    local outline = {}
    for _, q in ipairs(opts.outline or {}) do
        if finite(q.x) and finite(q.y) and (q.x ~= 0 or q.y ~= 0) then outline[#outline + 1] = q end
    end
    if #outline < 3 then outline = nil end
    local center = opts.center
    if center and not (finite(center.x) and finite(center.y) and (center.x ~= 0 or center.y ~= 0)) then center = nil end
    local bowl_radius = finite(opts.radius) and opts.radius > 0 and opts.radius or nil
    local inside, source, cz
    if outline then
        local oxmin, oxmax, oymin, oymax = math.huge, -math.huge, math.huge, -math.huge
        for _, q in ipairs(outline) do
            oxmin, oxmax, oymin, oymax = math.min(oxmin, q.x), math.max(oxmax, q.x), math.min(oymin, q.y), math.max(oymax, q.y)
        end
        inside = function(x, y)
            if x < oxmin or x > oxmax or y < oymin or y > oymax then return false end
            local hit, j = false, #outline
            for i = 1, #outline do
                local a, b = outline[i], outline[j]
                if (a.y > y) ~= (b.y > y) and x < (b.x - a.x) * (y - a.y) / (b.y - a.y) + a.x then hit = not hit end
                j = i
            end
            return hit
        end
        center = center or {x = (oxmin + oxmax) / 2, y = (oymin + oymax) / 2, z = outline[1].z}
        local far = 0
        for _, q in ipairs(outline) do far = math.max(far, math.sqrt((q.x - center.x) ^ 2 + (q.y - center.y) ^ 2)) end
        bowl_radius = far
        source = 'outline (' .. #outline .. ' points)'
    elseif center and bowl_radius then
        local r2 = bowl_radius * bowl_radius
        inside = function(x, y) return (x - center.x) ^ 2 + (y - center.y) ^ 2 <= r2 end
        source = 'centre and radius'
    end
    if inside then
        cz = center.z
        minx, maxx, miny, maxy = center.x, center.x, center.y, center.y
    end
    if minx == math.huge then return nil end
    local cx, cy = (minx + maxx) / 2, (miny + maxy) / 2
    local half_diag = math.sqrt((maxx - minx) ^ 2 + (maxy - miny) ^ 2) / 2
    local radius = inside and bowl_radius + 500 or math.max(B.min_radius_m * 100, half_diag + width / 2)
    return {
        phase = 'fall', cx = cx, cy = cy, cz = cz or (high and high.z) or 0, radius = radius, width = width,
        high = high, low = low, spacing = (opts.spacing_m or 10) * 100, lane = math.max(100, (opts.lane_m or 5) * 100),
        fall = {}, questions = 0, known = {}, definite = false, inside = inside, source = source,
    }
end

local function bowl_at(job, i, j)
    local s, t = i * job.spacing, j * job.lane
    return job.cx + job.ux * s + job.vx * t, job.cy + job.uy * s + job.vy * t
end

local function bowl_cells(job)
    job.queue = {}
    for i = job.imin, job.imax do
        local row = job.known[i]
        if not row then row = {}; job.known[i] = row end
        for j = job.jmin, job.jmax do
            if row[j] == nil then job.queue[#job.queue + 1] = {i, j} end
        end
    end
    job.qpos = 1
end

local function bowl_frame(job)
    -- Downhill is where the ground falls fastest across the first area; without heights, from the curve's high
    -- end to its low end; failing both, along x.
    local f, r = job.fall, job.radius / 2
    local ux, uy
    if f[1] and f[2] and f[3] and f[4] then
        local gx, gy = (f[2] - f[1]) / (2 * r), (f[4] - f[3]) / (2 * r)
        local g = math.sqrt(gx * gx + gy * gy)
        if g > 0.01 then ux, uy = -gx / g, -gy / g end
    end
    if not ux and job.high and job.low then
        local dx, dy = job.low.x - job.high.x, job.low.y - job.high.y
        local d = math.sqrt(dx * dx + dy * dy)
        if d > 1000 then ux, uy = dx / d, dy / d end
    end
    if not ux then ux, uy = 1, 0 end
    -- v is to the right of the way down (as offsets on a run: negative = left).
    job.ux, job.uy, job.vx, job.vy = ux, uy, -uy, ux
    local ni, nj = math.ceil(job.radius / job.spacing), math.ceil(job.radius / job.lane)
    job.imin, job.imax, job.jmin, job.jmax = -ni, ni, -nj, nj
    job.phase = 'area'
    bowl_cells(job)
end

local function bowl_grow(job)
    -- An edge of the area with bowl on it moves out, unless the area is as big as it may get.
    local B = Rules.BOWL
    local max_i, max_j = math.floor(B.max_extent_m * 100 / job.spacing), math.floor(B.max_extent_m * 100 / job.lane)
    local gi, gj = math.ceil(B.grow_m * 100 / job.spacing), math.ceil(B.grow_m * 100 / job.lane)
    local grew = false
    local function edge(fixed_i, i_or_j)
        if fixed_i then
            local row = job.known[i_or_j] or {}
            for j = job.jmin, job.jmax do if row[j] == true then return true end end
        else
            for i = job.imin, job.imax do if (job.known[i] or {})[i_or_j] == true then return true end end
        end
        return false
    end
    if job.imax - job.imin < max_i then
        if edge(true, job.imin) then job.imin = job.imin - gi; grew = true end
        if edge(true, job.imax) then job.imax = job.imax + gi; grew = true end
    end
    if job.jmax - job.jmin < max_j then
        if edge(false, job.jmin) then job.jmin = job.jmin - gj; grew = true end
        if edge(false, job.jmax) then job.jmax = job.jmax + gj; grew = true end
    end
    return grew
end

local function bowl_rows(job)
    -- Rows with bowl on them, top to bottom, each from its first to its last point inside. A point the game
    -- couldn't place counts as inside, as on a run, as long as it placed others.
    local rows = {}
    for i = job.imin, job.imax do
        local row, first, last = job.known[i] or {}, nil, nil
        for j = job.jmin, job.jmax do
            local v = row[j]
            if v == true or (v == 'unknown' and job.definite) then
                first = first or j
                last = j
            end
        end
        if first then rows[#rows + 1] = {i = i, first = first, last = last} end
    end
    job.fallback = #rows == 0 or nil
    if #rows == 0 then
        -- The game never said a point is inside: the area the curve's width covers, around its middle.
        local r = job.width > 0 and job.width / 2 or 0
        local n = math.floor(r / job.lane)
        local ni = math.floor(r / job.spacing)
        for i = -ni, ni do
            local across = math.floor(math.sqrt(math.max(0, r * r - (i * job.spacing) ^ 2)) / job.lane)
            across = math.min(across, n)
            rows[#rows + 1] = {i = i, first = -across, last = across, assumed = true}
        end
    end
    if #rows > Rules.BOWL.max_stations then
        local kept = {}
        for k = 1, Rules.BOWL.max_stations do
            kept[k] = rows[1 + math.floor((k - 1) * (#rows - 1) / (Rules.BOWL.max_stations - 1) + 0.5)]
        end
        rows = kept
    end
    return rows
end

local function bowl_finish(job)
    local rows = job.rows
    local samples, line = {}, {}
    local top_i = rows[1] and rows[1].i or 0
    for k, r in ipairs(rows) do
        local mid = (r.first + r.last) / 2
        local mx, my = bowl_at(job, r.i, mid)
        local z = r.z or job.cz
        line[k] = {x = mx, y = my, z = z}
        local row = job.known[r.i] or {}
        local width = (r.last - r.first + 1) * job.lane
        for j = r.first, r.last do
            local x, y = bowl_at(job, r.i, j)
            local v = row[j]
            local inside = r.assumed and 'assumed' or (v == true and true or (v == false and false or 'unknown'))
            local off = j * job.lane
            samples[#samples + 1] = {x = x, y = y, z = z, station = k, lane = j - r.first + 1, offset = off,
                side = off < 0 and -1 or (off > 0 and 1 or 0), along = (r.i - top_i) * job.spacing, width = width,
                inside = inside}
        end
    end
    job.samples, job.line = samples, line
    job.phase = 'done'
end

function Rules.bowl_step(job, ask)
    if job.phase == 'done' then return true end
    local B = Rules.BOWL
    if job.phase == 'fall' then
        local r = job.radius / 2
        local spots = {{job.cx - r, job.cy}, {job.cx + r, job.cy}, {job.cx, job.cy - r}, {job.cx, job.cy + r}}
        local n = #job.fall + 1
        if n <= 4 then
            local z = ask.height and ask.height(spots[n][1], spots[n][2])
            job.fall[n] = finite(z) and z or false
            job.questions = job.questions + 1
            if n < 4 then return false end
        end
        bowl_frame(job)
        return false
    end
    if job.phase == 'area' then
        if job.questions >= B.max_questions then job.queue = {} end
        local cell = job.queue[job.qpos]
        if cell then
            job.qpos = job.qpos + 1
            local x, y = bowl_at(job, cell[1], cell[2])
            local answer
            if job.inside then answer = job.inside(x, y) else
                answer = ask.inside and ask.inside(x, y)
                job.questions = job.questions + 1
            end
            if answer == nil then answer = 'unknown' else answer = answer and true or false end
            if answer ~= 'unknown' then job.definite = true end
            job.known[cell[1]][cell[2]] = answer
            return false
        end
        if job.questions < B.max_questions and bowl_grow(job) then bowl_cells(job); return false end
        job.rows = bowl_rows(job)
        job.phase = 'heights'
        job.hpos = 1
        return false
    end
    if job.phase == 'heights' then
        -- The height of each cross-section's middle, for the bowl's pitch and the snow map's dots.
        local r = job.rows[job.hpos]
        if r and job.questions < B.max_questions + #job.rows then
            local x, y = bowl_at(job, r.i, (r.first + r.last) / 2)
            local z = ask.height and ask.height(x, y)
            job.questions = job.questions + 1
            if finite(z) then r.z = z end
            job.hpos = job.hpos + 1
            return false
        end
        bowl_finish(job)
        return true
    end
    return true
end

------------------------------------------------------------------------
-- Weather history and avalanche danger
------------------------------------------------------------------------

function Rules.new_weather()
    return {new_snow_cm = 0, warm = false}
end

-- weather_type: native 0 sun, 1 clouds, 2 precipitation, 3 blizzard.
function Rules.update_weather(w, cfg, now, weather_type, temperature_c)
    local dt = 0
    if w.hours then dt = math.max(0, math.min(6, now - w.hours)) end
    w.hours = now
    w.weather = weather_type
    w.temperature_c = temperature_c
    local precipitating = weather_type == 2 or weather_type == 3
    local snowing = precipitating and (temperature_c == nil or temperature_c <= cfg.snow_below_c)
    local warm = temperature_c ~= nil and temperature_c > 0
    local half = warm and cfg.warm_settle_half_life_hours or cfg.settle_half_life_hours
    w.new_snow_cm = w.new_snow_cm * 0.5 ^ (dt / half)
    if snowing then
        local rate = weather_type == 3 and cfg.blizzard_cm_per_hour or cfg.snowfall_cm_per_hour
        w.new_snow_cm = w.new_snow_cm + rate * dt
    end
    if w.new_snow_cm < 0.05 then w.new_snow_cm = 0 end
    if weather_type == 3 then w.last_blizzard = now end
    -- Warming or rain on recent snow makes it wet and unstable.
    if w.new_snow_cm >= 15 and ((temperature_c and temperature_c >= cfg.warming_c) or (precipitating and not snowing)) then
        w.warm = true
    elseif temperature_c and temperature_c <= 0 then
        w.warm = false
    end
    return w
end

local DANGER_NAMES = {'low', 'moderate', 'considerable', 'high', 'very high'}
Rules.DANGER_NAMES = DANGER_NAMES

function Rules.danger(w, cfg)
    local level = 1
    for i, threshold in ipairs(cfg.new_snow_levels_cm) do
        if w.new_snow_cm >= threshold then level = i + 1 end
    end
    if w.weather == 3 and w.new_snow_cm >= cfg.new_snow_levels_cm[1] then level = level + 1 end
    if w.warm and w.new_snow_cm >= 15 then level = level + 1 end
    return math.max(1, math.min(5, level))
end

------------------------------------------------------------------------
-- Closure reasons
------------------------------------------------------------------------
-- Each reason has:
--   active(run, c) -> true when the run must close now
--   clear(run, c)  -> true when the reason no longer applies (hysteresis)
--   hold(c)        -> hours the reason must stay clear before reopening
--   text(run, c)   -> shown in the log and the patrol report
-- `c` is the context: {cfg, now, weather (w), danger, grooming, cover, temperature}

local function avalanche_pitch(cfg, danger)
    local best
    for level, pitch in pairs(cfg.avalanche_pitch_deg) do
        if danger >= level and (not best or pitch < best) then best = pitch end
    end
    return best
end

Rules.REASONS = {
    {
        id = 'avalanche',
        label = 'Avalanche danger',
        enabled = function(cfg) return cfg.avalanche end,
        active = function(run, c)
            local limit = avalanche_pitch(c.cfg, c.danger)
            return limit ~= nil and (run.pitch_deg or 0) >= limit
        end,
        clear = function(run, c)
            local limit = avalanche_pitch(c.cfg, c.danger)
            return limit == nil or (run.pitch_deg or 0) < limit
        end,
        hold = function(c) return c.cfg.avalanche_control_hours end,
        text = function(run, c)
            return string.format('avalanche danger %d (%s) on a %.0f° pitch', c.danger, DANGER_NAMES[c.danger], run.pitch_deg or 0)
        end,
    },
    {
        id = 'storm',
        label = 'Blizzard',
        enabled = function(cfg) return cfg.storm end,
        active = function(run, c)
            if c.weather.weather ~= 3 then return false end
            return (run.pitch_deg or 0) >= c.cfg.storm_pitch_deg
                or (run.difficulty ~= nil and run.difficulty >= c.cfg.storm_difficulty)
        end,
        clear = function(run, c) return c.weather.weather ~= 3 end,
        hold = function(c) return c.cfg.storm_clear_hours end,
        text = function() return 'blizzard: high wind and poor visibility' end,
    },
    {
        id = 'thin_cover',
        label = 'Thin snow',
        enabled = function(cfg) return cfg.thin_cover end,
        -- Closes when the run has a stretch at least thin_stretch_m long with no skiable lane.
        active = function(run, c) return c.snow ~= nil and c.snow.thin_m > 0 and c.snow.thin_m >= c.cfg.thin_stretch_m end,
        clear = function(run, c) return c.snow == nil or c.snow.open_m == 0 or c.snow.open_m < c.cfg.thin_stretch_m end,
        -- Without a reading the patrol can't justify the closure for ever, but a reading that drops out for a
        -- moment must not reopen the run either: it is kept snow_unknown_hold_hours first.
        hold = function(c) return c.snow == nil and c.cfg.snow_unknown_hold_hours or 0 end,
        text = function(run, c)
            local fmt = c.units or Rules.METRIC
            local snow = c.snow
            if snow and snow.thin_m > 0 and snow.thin_from then
                return string.format('thin snow from %s to %s down the run (%s at the thinnest)',
                    fmt.length(snow.thin_from), fmt.length(snow.thin_to), fmt.depth(snow.cover))
            end
            return snow and ('thin snow cover (' .. fmt.depth(snow.cover) .. ')') or 'thin snow cover'
        end,
    },
    {
        id = 'grooming',
        label = 'Grooming',
        enabled = function(cfg) return cfg.grooming end,
        active = function(run, c)
            return c.grooming and c.grooming_hours < c.cfg.grooming_max_hours
        end,
        clear = function(run, c) return not c.grooming or c.grooming_hours >= c.cfg.grooming_max_hours end,
        hold = function() return 0 end,
        text = function() return 'snowcat grooming in progress' end,
    },
    {
        id = 'cold',
        label = 'Extreme cold',
        enabled = function(cfg) return cfg.cold end,
        active = function(run, c) return c.temperature ~= nil and c.temperature <= c.cfg.cold_close_c end,
        clear = function(run, c) return c.temperature == nil or c.temperature >= c.cfg.cold_open_c end,
        hold = function() return 0 end,
        text = function(run, c) return 'extreme cold (' .. (c.units or Rules.METRIC).temperature(c.temperature or 0) .. ')' end,
    },
}
local REASON_BY_ID = {}
for _, reason in ipairs(Rules.REASONS) do REASON_BY_ID[reason.id] = reason end
Rules.REASON_BY_ID = REASON_BY_ID

-- Persistent memory for one run (kept by the caller).
function Rules.new_memory() return {owned = false, reasons = {}} end

local function describe(run, c, mem)
    local parts = {}
    for _, reason in ipairs(Rules.REASONS) do
        if mem.reasons[reason.id] then parts[#parts + 1] = reason.text(run, c) end
    end
    return table.concat(parts, '; ')
end
Rules.describe = describe

-- Decide what to do with one run.
--   run: {disabled=bool (native closed flag), pitch_deg, difficulty?}
--   c:   context (see above), c.enabled false means the patrol is off
-- Returns action ('close', 'open' or nil) and a message for the log.
function Rules.decide(run, c, mem)
    local now = c.now
    -- Which conditions may close this run: c.allowed is a set of reason ids chosen per run
    -- (nil = all, for callers that don't have per-run settings).
    local function on_for(reason)
        return reason.enabled(c.cfg) and (c.allowed == nil or c.allowed[reason.id] == true)
    end
    -- Track how long a grooming job has been running on this run.
    if c.grooming_flag ~= nil then
        if c.grooming_flag then mem.groom_since = mem.groom_since or now else mem.groom_since = nil end
    end
    c.grooming = c.grooming_flag and true or false
    c.grooming_hours = mem.groom_since and (now - mem.groom_since) or 0

    if mem.restored and not run.disabled then
        -- Remembered from an earlier session, but this save has the run open.
        mem.owned, mem.restored, mem.reasons = false, nil, {}
    end
    mem.restored = nil

    if not c.enabled then
        if mem.owned and run.disabled then
            mem.owned, mem.reasons = false, {}
            return 'open', 'reopened: patrol automation is off'
        end
        mem.owned, mem.reasons = false, {}
        return nil
    end

    if run.disabled and not mem.owned then
        -- Closed by the player (or another mod): never touch it.
        mem.reasons = {}
        return nil
    end

    if mem.owned and not run.disabled then
        -- The player reopened a run the patrol had closed.
        mem.owned, mem.reasons = false, {}
        mem.override_until = now + c.cfg.override_hours
        return nil, string.format('you reopened it; the patrol will leave it alone for %g game hours', c.cfg.override_hours)
    end

    if not run.disabled then
        if mem.override_until and now < mem.override_until then return nil end
        mem.override_until = nil
        local reasons = {}
        local any = false
        for _, reason in ipairs(Rules.REASONS) do
            if on_for(reason) and reason.active(run, c) then
                reasons[reason.id] = {since = now}
                any = true
            end
        end
        if not any then return nil end
        mem.owned, mem.closed_at, mem.reasons = true, now, reasons
        return 'close', 'closed: ' .. describe(run, c, mem)
    end

    -- Closed by the patrol: keep the reasons current, reopen when all clear.
    for _, reason in ipairs(Rules.REASONS) do
        local held = mem.reasons[reason.id]
        local on = on_for(reason)
        if on and reason.active(run, c) then
            if held then held.clear_since = nil else mem.reasons[reason.id] = {since = now} end
        elseif held then
            if not on then
                mem.reasons[reason.id] = nil
            elseif reason.clear(run, c) then
                held.clear_since = held.clear_since or now
                if now - held.clear_since >= reason.hold(c) then mem.reasons[reason.id] = nil end
            else
                held.clear_since = nil
            end
        end
    end
    if next(mem.reasons) == nil and now - (mem.closed_at or now) >= c.cfg.min_closed_hours then
        mem.owned, mem.closed_at = false, nil
        return 'open', 'reopened: conditions are safe again'
    end
    return nil
end

-- Hours until a patrol-closed run could reopen, or nil when a reason is still active.
function Rules.reopen_eta(run, c, mem)
    local wait = math.max(0, (mem.closed_at or c.now) + c.cfg.min_closed_hours - c.now)
    for id, held in pairs(mem.reasons) do
        local reason = REASON_BY_ID[id]
        if not held.clear_since then return nil end
        wait = math.max(wait, held.clear_since + reason.hold(c) - c.now)
    end
    return wait
end

return Rules
