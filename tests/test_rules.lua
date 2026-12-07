-- Decision rules: geometry, weather model, danger and every closure reason.
local Rules = require('patrol_rules')

local warnings = {}
local cfg = Rules.config({thin_close_cm = 20, bogus = 1, storm_pitch_deg = 'steep'}, function(m) warnings[#warnings + 1] = m end)
assert(cfg.thin_close_cm == 20 and cfg.thin_open_cm == 35, 'override merged')
assert(cfg.storm_pitch_deg == 22 and #warnings == 2, 'bad settings ignored with warnings')
cfg = Rules.config({})

-- Geometry: a straight 100 m run with a 20 m steep section (45°) in the middle.
local function p(x, z) return {x = x * 100, y = 0, z = z * 100} end
local curves = {
    {p(0, 100), p(20, 95), p(40, 90)},        -- 14°
    {p(40, 90), p(50, 80), p(60, 70)},        -- 45°
    {p(60, 70), p(80, 65), p(100, 60)},       -- 14°
}
local line = Rules.polyline(curves, 500)
local profile = Rules.profile(line, 20)
assert(math.abs(profile.length_m - 100) < 0.5, 'length ' .. profile.length_m)
assert(math.abs(profile.drop_m - 40) < 0.01, 'drop')
assert(math.abs(profile.pitch_deg - 45) < 1, 'steepest pitch ' .. profile.pitch_deg)
local gentle = Rules.profile(Rules.polyline({{p(0, 10), p(50, 5), p(100, 0)}}), 20)
assert(math.abs(gentle.pitch_deg - math.deg(math.atan(0.1))) < 0.2, 'gentle pitch')
local samples = Rules.sample_points(line, 25, 64)
assert(#samples == 5 and samples[2].x == 2500 and samples[5].x == 10000, 'samples every 25 m')
assert(#Rules.sample_points(Rules.polyline({{p(0, 0), p(2000, 0), p(4000, 0)}}), 25, 64) == 64, 'sample cap')

-- Cover uses a low percentile and needs most samples ready.
assert(Rules.cover({{total = 50}, {total = 10}, {total = 60}, {total = 70}, {total = 80}}, 10) == 10)
assert(Rules.cover({false, false, {total = 50}}, 10) == nil, 'too few readings')

-- Weather model: 10 hours of blizzard at -8 °C builds 40 cm of new snow.
local w = Rules.new_weather()
Rules.update_weather(w, cfg, 0, 3, -8)
for h = 1, 10 do Rules.update_weather(w, cfg, h, 3, -8) end
assert(w.new_snow_cm > 35 and w.new_snow_cm < 40.1, 'blizzard snowfall ' .. w.new_snow_cm)
assert(Rules.danger(w, cfg) == 4, 'considerable plus wind loading = 4, got ' .. Rules.danger(w, cfg))
Rules.update_weather(w, cfg, 11, 0, -8)
assert(Rules.danger(w, cfg) == 3, 'wind gone, still considerable')
-- Rain does not add snow; warming makes the snow wet.
local before = w.new_snow_cm
Rules.update_weather(w, cfg, 12, 2, 4)
assert(w.new_snow_cm < before and w.warm, 'rain on snow')
assert(Rules.danger(w, cfg) == 4, 'wet snow raises danger')
-- Settling: two days of sun bring danger down.
for h = 13, 72 do Rules.update_weather(w, cfg, h, 0, -5) end
assert(not w.warm and Rules.danger(w, cfg) <= 2, 'settled ' .. w.new_snow_cm)
-- A long gap (loading a save) is capped.
Rules.update_weather(w, cfg, 1000, 3, -5)
assert(w.new_snow_cm < 40, 'gap capped')

-- Closure decisions.
local function ctx(t)
    t.cfg = t.cfg or cfg
    t.weather = t.weather or {weather = 0, new_snow_cm = 0}
    t.danger = t.danger or 1
    if t.enabled == nil then t.enabled = true end
    return t
end
local steep = {disabled = false, pitch_deg = 32}
local easy = {disabled = false, pitch_deg = 12, difficulty = 0}

-- Avalanche: danger 3 closes 30°+ only.
local mem = Rules.new_memory()
local action, message = Rules.decide(steep, ctx({now = 0, danger = 3}), mem)
assert(action == 'close' and message:find('avalanche danger 3'), tostring(message))
steep.disabled = true
assert(Rules.decide(easy, ctx({now = 0, danger = 3}), Rules.new_memory()) == nil, 'easy run stays open')
-- Danger drops: needs 2 h of control work before reopening.
assert(Rules.decide(steep, ctx({now = 1, danger = 2}), mem) == nil)
assert(Rules.decide(steep, ctx({now = 2.5, danger = 2}), mem) == nil, 'control work')
action = Rules.decide(steep, ctx({now = 3.1, danger = 2}), mem)
assert(action == 'open' and not mem.owned, 'reopened after control')
steep.disabled = false
-- Danger rising again during control restarts the wait.
mem = Rules.new_memory()
Rules.decide(steep, ctx({now = 0, danger = 4}), mem); steep.disabled = true
Rules.decide(steep, ctx({now = 1, danger = 2}), mem)
Rules.decide(steep, ctx({now = 2, danger = 3}), mem)
assert(Rules.decide(steep, ctx({now = 3.5, danger = 2}), mem) == nil, 'wait restarted')
assert(Rules.reopen_eta(steep, ctx({now = 3.5, danger = 2}), mem) > 1.9)
assert(Rules.decide(steep, ctx({now = 5.6, danger = 2}), mem) == 'open')
steep.disabled = false

-- Storm closes steep or expert runs, reopens an hour after the blizzard.
local expert = {disabled = false, pitch_deg = 15, difficulty = 2}
mem = Rules.new_memory()
local blizzard = {weather = 3, new_snow_cm = 0}
assert(Rules.decide(expert, ctx({now = 0, weather = blizzard}), mem) == 'close'); expert.disabled = true
assert(Rules.decide(easy, ctx({now = 0, weather = blizzard}), Rules.new_memory()) == nil, 'easy run open in storm')
assert(Rules.decide(expert, ctx({now = 0.8, weather = {weather = 1, new_snow_cm = 0}}), mem) == nil)
assert(Rules.decide(expert, ctx({now = 1.5, weather = {weather = 1, new_snow_cm = 0}}), mem) == nil)
assert(Rules.decide(expert, ctx({now = 1.9, weather = {weather = 1, new_snow_cm = 0}}), mem) == 'open')
expert.disabled = false

-- Thin cover: a stretch of at least thin_stretch_m (20 m) without a skiable lane, with hysteresis.
local run = {disabled = false, pitch_deg = 10}
mem = Rules.new_memory()
local function snow(thin_m, open_m) return {cover = 18, thin_m = thin_m, thin_from = 100, thin_to = 100 + thin_m, open_m = open_m} end
assert(Rules.decide(run, ctx({now = 0, snow = snow(0, 30)}), mem) == nil, 'nothing below the close depth')
assert(Rules.decide(run, ctx({now = 0, snow = snow(10, 30)}), mem) == nil, 'a 10 m thin spot does not close')
local action, message = Rules.decide(run, ctx({now = 0, snow = snow(20, 30)}), mem)
assert(action == 'close' and message:find('from 100 m to 120 m', 1, true), 'a 20 m thin stretch closes: ' .. tostring(message)); run.disabled = true
assert(Rules.decide(run, ctx({now = 1, snow = snow(0, 25)}), mem) == nil, 'still 25 m below the reopen depth: stays closed')
assert(Rules.decide(run, ctx({now = 1.5, snow = nil}), mem) == nil, 'no reading: held')
assert(Rules.decide(run, ctx({now = 3, snow = nil}), mem) == nil, 'no reading for 1.5 h: still held')
assert(Rules.decide(run, ctx({now = 3.6, snow = nil}), mem) == 'open', 'no reading for 2 h: let go'); run.disabled = false
mem = Rules.new_memory()
assert(Rules.decide(run, ctx({now = 0, snow = snow(40, 40)}), mem) == 'close'); run.disabled = true
assert(Rules.decide(run, ctx({now = 0.5, snow = nil}), mem) == nil, 'reading drops out')
assert(Rules.decide(run, ctx({now = 1, snow = snow(0, 10)}), mem) == 'open', 'deep again: reopens at once'); run.disabled = false

-- Cross-sections across the run's own width.
do
    local function wp(x, w) return {x = x * 100, y = 0, z = 0, w = w and w * 100} end
    -- A 100 m run, 20 m wide at the top and 10 m at the bottom (polyline carries the width).
    local wline = Rules.polyline({{{x = 0, y = 0, z = 0}, {x = 5000, y = 0, z = 0}, {x = 10000, y = 0, z = 0}, w0 = 2000, w1 = 1000}}, 500)
    assert(wline[1].w == 2000 and wline[#wline].w == 1000, 'polyline carries the corridor width')
    local pts = Rules.sample_points(wline, 10, 128, {lanes = 5, edge_cm = 300})
    assert(#pts == 11 * 5, 'a cross-section every 10 m, 5 points across: ' .. #pts)
    assert(pts[1].lane == 1 and pts[1].offset == -900 and pts[5].offset == 900, 'spread over 90 % of 20 m')
    assert(pts[1].y == 900 and pts[5].y == -900, 'left is to the left of the way down (+y here)')
    assert(math.abs(pts[#pts].offset - 450) < 1e-6 and pts[#pts].along == 10000, 'narrower at the bottom')
    local fallback = Rules.sample_points(Rules.polyline({{p(0, 0), p(50, 0), p(100, 0)}}, 500), 10, 128, {lanes = 5, edge_cm = 300})
    assert(#fallback == 11 * 3 and fallback[1].offset == -300, 'no width: the line and 3 m either side')

    -- Best lane: neighbouring points at least 5 m apart; a gap in the readings splits the cross-section.
    local function cells(list, spacing)
        local out = {}
        for i, d in ipairs(list) do out[i] = {offset = (i - 1) * spacing, depth = d} end
        return out
    end
    assert(Rules.best_lane(cells({10, 60, 60, 60, 10}, 450), 500) == 60, 'thin edges do not count')
    assert(Rules.best_lane(cells({60, 10, 60, 10, 60}, 450), 500) == 10, 'no 5 m lane without a thin point')
    assert(Rules.best_lane(cells({24, 51, 51}, 300), 500) == 51, 'Cloud Walk: the dug-out spot beside the line')
    assert(Rules.best_lane(cells({60, nil, 60, 70, nil}, 450), 500) == 60, 'unread points split the lanes')
    assert(Rules.best_lane(cells({40, 50}, 100), 500) == 40, 'narrower than a lane: the whole width counts')
    assert(Rules.best_lane(cells({nil, nil}, 100), 500) == nil, 'nothing read')

    -- Stations and stretches: 11 cross-sections 10 m apart, thin at 40-50 m.
    local rows = {}
    for i, pt in ipairs(pts) do
        local thin = pt.along >= 4000 and pt.along <= 5000
        rows[i] = {total = thin and 15 or 60}
    end
    rows[1] = {total = 5}                       -- a dug-out spot at the top left: not a closure
    local stations = Rules.stations(pts, rows, 500)
    assert(#stations == 11 and stations[1].total == 60 and stations[1].thinnest == 5, 'best lane per cross-section')
    assert(stations[5].total == 15 and stations[6].total == 15, 'thin cross-sections')
    local length, from, to = Rules.thin_stretch(stations, 25)
    assert(math.abs(length - 20) < 1e-6 and math.abs(from - 35) < 1e-6 and math.abs(to - 55) < 1e-6, 'two thin cross-sections = 20 m: ' .. length)
    local s = Rules.snow(stations, cfg)
    assert(s and s.cover == 15 and math.abs(s.thin_m - 20) < 1e-6 and math.abs(s.open_m - 20) < 1e-6, 'snow summary')
    rows[(6 - 1) * 5 + 3] = false               -- one point of a thin cross-section not read: still thin
    assert(math.abs(Rules.thin_stretch(Rules.stations(pts, rows, 500), 25) - 20) < 1e-6, 'one unread point')
    for i = 1, 40 do rows[i] = false end        -- 8 of 11 cross-sections unread
    assert(Rules.snow(Rules.stations(pts, rows, 500), cfg) == nil, 'too few readings: unknown')
    -- One thin cross-section at the very top: 5 m.
    local top = {{along = 0, total = 10}, {along = 1000, total = 60}, {along = 2000, total = 60}}
    assert(math.abs(Rules.thin_stretch(top, 25) - 5) < 1e-6, 'thin at the top only')
end

-- Grooming closes while the snowcat works, but not forever.
mem = Rules.new_memory()
assert(Rules.decide(run, ctx({now = 0, grooming_flag = true}), mem) == 'close'); run.disabled = true
assert(Rules.decide(run, ctx({now = 0.6, grooming_flag = false}), mem) == 'open'); run.disabled = false
mem = Rules.new_memory()
assert(Rules.decide(run, ctx({now = 10, grooming_flag = true}), mem) == 'close'); run.disabled = true
assert(Rules.decide(run, ctx({now = 14.5, grooming_flag = true}), mem) == 'open', 'endless grooming ignored'); run.disabled = false
assert(Rules.decide(run, ctx({now = 15, grooming_flag = true}), mem) == nil, 'and not closed again')

-- Extreme cold.
mem = Rules.new_memory()
assert(Rules.decide(run, ctx({now = 0, temperature = -31}), mem) == 'close'); run.disabled = true
assert(Rules.decide(run, ctx({now = 1, temperature = -28}), mem) == nil)
assert(Rules.decide(run, ctx({now = 1, temperature = -25}), mem) == 'open'); run.disabled = false

-- Minimum closed time.
mem = Rules.new_memory()
Rules.decide(run, ctx({now = 0, temperature = -31}), mem); run.disabled = true
assert(Rules.decide(run, ctx({now = 0.1, temperature = -20}), mem) == nil, 'min closed time')
assert(Rules.decide(run, ctx({now = 0.6, temperature = -20}), mem) == 'open'); run.disabled = false

-- The player's own closures are never touched.
local mine = {disabled = true, pitch_deg = 40}
mem = Rules.new_memory()
assert(Rules.decide(mine, ctx({now = 0, danger = 5}), mem) == nil and not mem.owned)
assert(Rules.decide(mine, ctx({now = 1, danger = 1}), mem) == nil)

-- The player reopening a patrol closure overrides the patrol for a day.
mem = Rules.new_memory()
assert(Rules.decide(steep, ctx({now = 0, danger = 4}), mem) == 'close')
steep.disabled = false   -- player reopened it
action, message = Rules.decide(steep, ctx({now = 1, danger = 4}), mem)
assert(action == nil and message:find('leave it alone'), 'override noticed')
assert(Rules.decide(steep, ctx({now = 10, danger = 4}), mem) == nil, 'override holds')
assert(Rules.decide(steep, ctx({now = 25.5, danger = 4}), mem) == 'close', 'override expires')

-- Turning the patrol off reopens only its own closures.
local c_off = ctx({now = 30, danger = 4, enabled = false})
steep.disabled = true
assert(Rules.decide(steep, c_off, mem) == 'open' and not mem.owned)
assert(Rules.decide(mine, c_off, Rules.new_memory()) == nil)

-- A closure restored from an earlier session but open in this save is dropped quietly.
mem = {owned = true, restored = true, reasons = {storm = {since = 0}}, closed_at = 0}
action, message = Rules.decide({disabled = false, pitch_deg = 5}, ctx({now = 3}), mem)
assert(action == nil and message == nil and not mem.owned and not mem.override_until)

-- Disabled rules don't close, and drop held reasons.
local no_cold = Rules.config({cold = false})
mem = Rules.new_memory()
assert(Rules.decide(run, ctx({cfg = no_cold, now = 0, temperature = -40}), mem) == nil)

-- Units for messages
assert(Rules.IMPERIAL.temperature(-30) == '-22 °F' and Rules.IMPERIAL.depth(25.4) == '10 in' and Rules.IMPERIAL.length(100) == '328 ft')
assert(Rules.METRIC.temperature(-30) == '-30 °C' and Rules.METRIC.depth(25) == '25 cm' and Rules.METRIC.length(300) == '300 m')
assert(Rules.units('imperial').imperial and not Rules.units('metric').imperial and not Rules.units(nil).imperial)
local warned = {}
assert(Rules.config({units = 'furlongs'}, function(m) warned[#warned + 1] = m end).units == 'auto' and #warned == 1, 'bad units setting')

-- Per-run switches: a condition only counts when the run's `allowed` set includes it.
do
    local m = Rules.new_memory()
    assert(Rules.decide(run, ctx({now = 0, temperature = -40, allowed = {}}), m) == nil, 'nothing switched on: nothing closes')
    assert(Rules.decide(run, ctx({now = 0, temperature = -40, allowed = {grooming = true}}), m) == nil, 'only other conditions on')
    local a = Rules.decide(run, ctx({now = 0, temperature = -40, allowed = {cold = true}}), m)
    assert(a == 'close', 'cold switched on closes')
end

-- Bowls: an area surveyed with the game's inside/outside answers instead of one point on the curve.
do
-- A round bowl 120 m across centred at (1000 m, 0), ground falling toward +y at 30 degrees; the bowl's curve is a
-- stub in the middle with a 40 m width.
local cx, cy, R = 100000, 0, 6000
local function inside(x, y) return (x - cx) ^ 2 + (y - cy) ^ 2 <= R * R end
local function height(x, y) return 50000 - y * math.tan(math.rad(30)) end
local curves = {{{x = cx, y = cy - 100, z = 50000}, {x = cx, y = cy, z = 50000}, {x = cx, y = cy + 100, z = 49900}, w0 = 4000, w1 = 4000}}
local job = Rules.bowl_survey(curves, {spacing_m = 10, lane_m = 5})
local n = 0
while not Rules.bowl_step(job, {inside = inside, height = height}) do n = n + 1 end
assert(#job.rows == 13 and #job.samples > 150 and job.questions < 1500, 'bowl grid')
assert(math.abs(job.uy - 1) < 0.01, 'fall line along +y')
local profile = Rules.profile(job.line, 20)
assert(math.abs(profile.length_m - 120) < 1 and math.abs(profile.pitch_deg - 30) < 0.5, 'bowl profile')
-- Snow: deep everywhere except a thin band 30 m deep across the middle
local rows = {}
for i, p in ipairs(job.samples) do rows[i] = p.inside == false and false or {total = (math.abs(p.y - cy) < 1500) and 10 or 80} end
local st = Rules.stations(job.samples, rows, 500)
local snow = Rules.snow(st, Rules.config({}))
assert(snow.cover == 10 and math.abs(snow.thin_m - 30) < 0.5, 'thin band across the bowl')
-- Thin band but with a 5 m gully of good snow at x = cx: stays open
for i, p in ipairs(job.samples) do rows[i] = {total = (math.abs(p.y - cy) < 1500 and math.abs(p.x - cx) > 100) and 10 or 80} end
snow = Rules.snow(Rules.stations(job.samples, rows, 500), Rules.config({}))
assert(snow.thin_m == 0, 'as a run: a 5 m lane of good snow through the band')
snow = Rules.snow(Rules.stations(job.samples, rows, 500, 0.5), Rules.config({}))
assert(math.abs(snow.thin_m - 30) < 0.5, 'as a bowl (half the width): the lane is not enough')
for i, p in ipairs(job.samples) do rows[i] = {total = (math.abs(p.y - cy) < 1500 and p.x < cx - 2000) and 10 or 80} end
snow = Rules.snow(Rules.stations(job.samples, rows, 500, 0.5), Rules.config({}))
assert(snow.thin_m == 0, 'as a bowl: a third of the width thin is fine')
-- No answers at all: fallback disc of the width
local job2 = Rules.bowl_survey(curves, {})
while not Rules.bowl_step(job2, {}) do end
assert(#job2.rows == 5 and not job2.definite, 'no answers: the width around the middle')
-- Big bowl beyond first area (grows)
R = 25000
local job3 = Rules.bowl_survey(curves, {})
while not Rules.bowl_step(job3, {inside = inside, height = height}) do end
assert(#job3.rows == 51 and job3.imax - job3.imin >= 50, 'the area grows to a big bowl')
end

-- Bowls as the game keeps them (CL8239): the curve is all zeros, the area is BowlOutline / BowlCenter + BowlRadius,
-- and the game's corridor check says no everywhere. No question about the area goes to the game.
do
    local zero = {{{x = 0, y = 0, z = 0}, {x = 0, y = 0, z = 0}, {x = 0, y = 0, z = 0}, w0 = 2000, w1 = 0}}
    -- An L-shaped outline: 200 m down, 40 m wide, with a 100 m arm at the bottom.
    local function m(x, y) return {x = x * 100 + 500000, y = y * 100 + 200000, z = 40000} end
    local outline = {m(0, 0), m(40, 0), m(40, 160), m(140, 160), m(140, 200), m(0, 200)}
    local asked = 0
    local ask = {inside = function() asked = asked + 1; return false end,
        height = function(x, y) return 40000 - (y - 200000) * 0.5 end}
    local job = Rules.bowl_survey(zero, {outline = outline, center = m(50, 100), radius = 9000})
    while not Rules.bowl_step(job, ask) do end
    assert(asked == 0 and job.source:find('outline') and not job.fallback, 'outline used, game not asked')
    assert(math.abs(job.uy - 1) < 0.01, 'fall line down the slope')
    assert(#job.rows >= 19 and #job.rows <= 21, 'cross-sections down 200 m: ' .. #job.rows)
    local widest, narrowest = 0, math.huge
    for _, r in ipairs(job.rows) do
        local w = (r.last - r.first + 1) * job.lane
        widest, narrowest = math.max(widest, w), math.min(narrowest, w)
    end
    assert(widest >= 13000 and narrowest <= 4500, 'the arm makes the bottom rows wide: ' .. widest .. ' / ' .. narrowest)
    for _, p in ipairs(job.samples) do
        if p.inside == true then
            local x, y = (p.x - 500000) / 100, (p.y - 200000) / 100
            assert(x >= -0.1 and x <= 140.1 and y >= -0.1 and y <= 200.1 and not (x > 40.1 and y < 159.9), 'point outside the L')
        end
    end
    -- Centre and radius only.
    local round = Rules.bowl_survey(zero, {center = m(0, 0), radius = 3000})
    while not Rules.bowl_step(round, ask) do end
    assert(asked == 0 and round.source == 'centre and radius' and #round.rows >= 5 and #round.rows <= 7, 'circle')
end
