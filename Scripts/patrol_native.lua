-- Game access for the ski patrol: native trails, time, weather, grooming and
-- snow. Every call is guarded, because the game is in Early Access and its
-- classes can change. Runs only on the game thread.
local Native = {}

local function valid(o)
    if o == nil then return false end
    local ok, result = pcall(function() return o:IsValid() end)
    return ok and result
end
Native.valid = valid

-- The value inside a ForEach key or value (a UE4SS param wrapper): one :get(), nothing more. Never call :get()
-- on a struct (a trail info, a curve, a vector): UE4SS raises an error from inside its own lookup for that, and
-- doing it thousands of times while a resort loads goes with an intermittent crash in UE4SS.dll (+0xc81470, seen
-- from Nov 29 to Dec 7, always while the patrol was reading trails).
local function unwrap(value)
    if type(value) ~= 'userdata' and type(value) ~= 'table' then return value end
    local ok, inner = pcall(function() return value:get() end)
    if ok then return inner end
    return value
end

-- The running world, read from GEngine.GameViewport.World: two property reads on objects that live as long as
-- the game. UEHelpers.GetWorld (the fallback) runs FindAllOf('PlayerController') and calls functions on each
-- controller every second, which during a load can reach a controller of the world being torn down.
local engine
local function viewport_world()
    if type(FindFirstOf) ~= 'function' then return false end
    local ok, w = pcall(function()
        if not valid(engine) then engine = FindFirstOf('Engine') end
        if not valid(engine) then return false end
        local viewport = engine.GameViewport
        if not valid(viewport) then return false end
        local current = viewport.World
        if valid(current) then return current end
        return nil
    end)
    if not ok then return false end
    return w
end

local world_helper
local function world()
    local w = viewport_world()
    if w ~= false then return w end
    if world_helper == nil then
        local ok, helpers = pcall(require, 'UEHelpers')
        world_helper = ok and helpers or false
    end
    if world_helper then
        local ok, w = pcall(world_helper.GetWorld)
        if ok and valid(w) then return w end
    end
    return nil
end

function Native.world_object() return world() end

function Native.world_key()
    local w = world()
    if not w then return nil end
    local ok, address = pcall(function() return w:GetAddress() end)
    return ok and address or nil
end

-- The subsystem instance that belongs to the current world.
local cache = {}
local function subsystem(name)
    local key = Native.world_key()
    local cached = cache[name]
    if cached and cached.world == key and valid(cached.object) then return cached.object end
    cache[name] = nil
    if not key then return nil end
    for _, o in ipairs(FindAllOf(name) or {}) do
        if valid(o) then
            local ok, same = pcall(function()
                if o:GetFullName():find('Default__', 1, true) then return false end
                local w = o:GetWorld()
                return valid(w) and w:GetAddress() == key
            end)
            if ok and same then
                cache[name] = {world = key, object = o}
                return o
            end
        end
    end
    return nil
end
Native.subsystem = subsystem

-- Game clock: total game hours, hour of day, and whether time is stopped.
function Native.clock()
    local time = subsystem('TimeSubsystem')
    if not time then return nil end
    local ok, result = pcall(function()
        local hours = tonumber(time:GetTotalGameHoursElapsed())
        local rate = tonumber(time:GetTimeRate()) or 1
        local paused = time:IsTimePaused() or rate == 0
        return {hours = hours, hour = tonumber(time:GetTimeOfDayHours()), paused = paused}
    end)
    if ok and result and result.hours then return result end
    return nil
end

-- Native weather type (0 sun, 1 clouds, 2 precipitation, 3 blizzard) and the
-- temperature at a position.
function Native.weather(x, y, z)
    local weather = subsystem('WeatherSubsystem')
    if not weather then return nil end
    local ok, kind = pcall(function() return tonumber(weather:GetWeatherType()) end)
    if not ok then return nil end
    local temperature
    if x then
        local okt, t = pcall(function() return weather:GetTemperatureAtLocation({X = x, Y = y, Z = z or 0}) end)
        if okt then temperature = tonumber(t) end
    end
    return kind, temperature
end

local function point(v)
    return {x = tonumber(v.X) or 0, y = tonumber(v.Y) or 0, z = tonumber(v.Z) or 0}
end

local function curve(v)
    local c = {point(v.StartPoint), point(v.ControlPoint), point(v.Endpoint)}
    -- The corridor width at each end (cm), where the game has it.
    pcall(function() c.w0, c.w1 = tonumber(v.CorridorWidth), tonumber(v.EndCorridorWidth) end)
    return c
end

-- true/false: whether the game counts this position as part of the trail's corridor; nil if it can't say.
function Native.in_corridor(id, x, y, z)
    local map = subsystem('TrailMapSubsystem')
    if not map then return nil end
    local started = os.clock()
    local ok, inside = pcall(function() return map:IsPositionInCorridor({X = x, Y = y, Z = z or 0}, id) end)
    local timing = Native.snow_timing
    if timing then
        timing.corridor = (timing.corridor or 0) + 1
        timing.corridor_ms = (timing.corridor_ms or 0) + (os.clock() - started) * 1000
    end
    if not ok or inside == nil then return nil end
    return inside and true or false
end

-- Ground height (cm) at a position, from the game's TerrainUtils; nil if it can't say. Used for bowls.
local terrain
function Native.height(x, y)
    if not valid(terrain) then
        local ok, found = pcall(StaticFindObject, '/Script/SkiResortSimulator.Default__TerrainUtils')
        if not ok or not valid(found) then return nil end
        terrain = found
    end
    local w = world()
    if not w then return nil end
    local ok, z = pcall(function() return terrain:GetHeightAtLocation(w, {X = x, Y = y}) end)
    z = ok and tonumber(z) or nil
    if z and (z ~= z or math.abs(z) > 1e9) then z = nil end
    return z
end

-- The patrol's copy of each trail, kept between checks. Reading a trail out of the game is slow, so a check only
-- reads a slice of them in full (name, geometry, open/closed switch); the rest come from this copy until their turn.
local known = {}
local scans = 0
local last_total = 0      -- how many trails the last scan saw
function Native.forget_trails() known = {}; scans = 0; last_total = 0 end

-- Plain Lua copies of every registered trail, as the same tables every time (the patrol marks them).
-- `limit`: how many trails to read in full this check (nil: all). Returns the list, and `partial` = true when
-- some of them are older copies. Trails not read yet since the resort loaded are left out until their turn.
-- `fresh` marks the ones read in this check.
function Native.trails(limit, all_segments)
    local map = subsystem('TrailMapSubsystem')
    if not map then return nil end
    scans = scans + 1
    -- The first check after a resort loads reads every run once (about 1-4 ms for the whole list once the reader
    -- is warm), so the patrol knows all of them at once instead of two a second.
    if limit and next(known) == nil then limit = nil end
    local total = 0
    local function count() map.RegisteredTrails:ForEach(function() total = total + 1 end) end
    local slots = 1
    if limit then
        local expected = last_total
        if expected == 0 then pcall(count); expected = total; total = 0 end
        slots = math.max(1, math.ceil(expected / limit))
    end
    local present = {}
    local full_reads = 0
    local cap = limit and math.max(limit * 2, 6) or nil     -- never read a pile of trails in one check
    local ok, failure = pcall(function()
        map.RegisteredTrails:ForEach(function(key, value)
            total = total + 1
            local id = tonumber(unwrap(key))
            if not id then return end
            present[id] = true
            local trail = known[id]
            if trail then trail.fresh = false end
            if slots > 1 and (id + scans) % slots ~= 0 then return end
            if cap and full_reads >= cap then return end
            full_reads = full_reads + 1
            local info = unwrap(value)
            if not info then return end
            local copy = {id = id, curves = {}}
            pcall(function() copy.name = info.DisplayName:ToString() end)
            pcall(function() copy.disabled = info.bManuallyDisabled and true or false end)
            pcall(function() copy.curves[1] = curve(info.Curve) end)
            if all_segments and #copy.curves > 0 then
                -- Experimental (config read_all_segments): read the other segments the way SnowblowersPlus does,
                -- by length and index, never ForEach. See the warning below.
                pcall(function()
                    local extra = info.AdditionalCurves
                    local n = #extra
                    for i = 1, math.min(n, 64) do copy.curves[#copy.curves + 1] = curve(extra[i]) end
                end)
            end
            -- Unless read_all_segments is on, only the first curve is read. Never touch info.AdditionalCurves:
            -- on game build CL8198 with UE4SS 4.0, that array's element
            -- property comes back null when the trail info is read out of
            -- RegisteredTrails, and iterating it (or indexing it) makes
            -- UE4SS read through a null pointer. That is a hard crash that
            -- pcall can't catch, and it hits as soon as a save with a
            -- multi-segment run loads. Steepness is therefore measured on the
            -- first segment of each run.
            -- Optional: the native difficulty enum, if the struct exposes it.
            pcall(function() copy.difficulty = tonumber(info.Difficulty) end)
            -- The trail's shape: 0 a run along its curves, 1 a bowl (an open area; see Rules.bowl_survey).
            pcall(function() copy.shape = tonumber(info.Shape) end)
            if copy.shape == 1 then
                -- A bowl: its curve is all zeros; the game keeps the area as BowlOutline (points around its edge,
                -- read by length and index like AdditionalCurves), BowlCenter and BowlRadius, and its own
                -- MaxSlopeAngle (degrees).
                local bowl = {outline = {}}
                pcall(function() bowl.center = point(info.BowlCenter) end)
                pcall(function() bowl.radius = tonumber(info.BowlRadius) end)
                pcall(function() bowl.slope = tonumber(info.MaxSlopeAngle) end)
                if all_segments then pcall(function()      -- (an array, read like AdditionalCurves: same setting)
                    local outline = info.BowlOutline
                    local n = #outline
                    for i = 1, math.min(n, 1024) do bowl.outline[#bowl.outline + 1] = point(outline[i]) end
                end) end
                copy.bowl = bowl
            end
            if copy.disabled == nil or #copy.curves == 0 then return end
            if trail then
                -- A closure the patrol made itself since the last read stays until the game says otherwise.
                trail.name, trail.disabled, trail.curves, trail.difficulty, trail.shape, trail.bowl = copy.name, copy.disabled, copy.curves, copy.difficulty, copy.shape, copy.bowl
            else
                trail = copy
                known[id] = trail
            end
            trail.fresh = true
        end)
    end)
    if not ok then return nil, failure end
    last_total = total
    local list = {}
    for id, trail in pairs(known) do
        if present[id] then list[#list + 1] = trail else known[id] = nil end
    end
    table.sort(list, function(a, b) return a.id < b.id end)
    return list, slots > 1
end

-- Diagnostic (0.3.x): how the game describes a trail, as log lines, to find where a bowl's area is kept.
-- Only the type information is read (names and kinds of fields, names and parameters of functions), never a
-- field's value: 0.3.1 read the values of every field and crashed the game (UE4SS reads some kinds of field
-- through a null pointer, which pcall can't catch, as with AdditionalCurves on CL8198).
function Native.describe_trail_type()
    local lines = {}
    local function add(s) lines[#lines + 1] = s end
    local map = subsystem('TrailMapSubsystem')
    if not map then return {'no trail map'} end
    local function name_of(o)
        local ok, n = pcall(function() return o:GetFName():ToString() end)
        return ok and n or '?'
    end
    local function kind_of(prop)
        local ok, k = pcall(function() return prop:GetClass():GetFName():ToString() end)
        return ok and k or '?'
    end
    local function describe(prop)
        local kind = kind_of(prop)
        local extra = ''
        if kind == 'StructProperty' then
            local ok, n = pcall(function() return name_of(prop:GetStruct()) end)
            if ok then extra = ' ' .. n end
        elseif kind == 'ArrayProperty' then
            pcall(function()
                local inner = prop:GetInner()
                local ik = kind_of(inner)
                extra = ' of ' .. ik
                if ik == 'StructProperty' then extra = extra .. ' ' .. name_of(inner:GetStruct()) end
            end)
        elseif kind == 'EnumProperty' or kind == 'ByteProperty' then
            pcall(function() extra = ' ' .. name_of(prop:GetEnum()) end)
        end
        return name_of(prop) .. ' (' .. kind .. extra .. ')'
    end
    local function fields(struct, depth, prefix)
        local list = {}
        pcall(function()
            struct:ForEachProperty(function(prop)
                list[#list + 1] = describe(prop)
                if depth > 0 and kind_of(prop) == 'StructProperty' then
                    local ok, sub = pcall(function() return prop:GetStruct() end)
                    if ok and sub then
                        local inner = fields(sub, depth - 1)
                        if #inner > 0 then list[#list] = list[#list] .. ' {' .. table.concat(inner, ', ') .. '}' end
                    end
                end
            end)
        end)
        return list
    end
    -- The trail info struct, found from the map property's own type (no trail is read).
    local found = false
    pcall(function()
        map:GetClass():ForEachProperty(function(prop)
            if name_of(prop) == 'RegisteredTrails' then
                found = true
                add('  RegisteredTrails: ' .. describe(prop))
                local ok, value = pcall(function() return prop:GetValueProp() end)
                if ok and value then
                    add('  trail info: ' .. describe(value))
                    local okst, st = pcall(function() return value:GetStruct() end)
                    if okst and st then
                        for _, line in ipairs(fields(st, 1)) do add('    ' .. line) end
                    end
                else
                    add('  (the map\'s value type is not readable: ' .. tostring(value) .. ')')
                end
            end
        end)
    end)
    if not found then add('  RegisteredTrails not found on the trail map class') end
    -- The structs and enums trails are made of, found by name (type objects only, nothing of a trail is read).
    if type(StaticFindObject) == 'function' then
        for _, n in ipairs({'TrailInfo', 'TrailData', 'RegisteredTrail', 'RegisteredTrailInfo', 'TrailRecord',
                'TrailEntry', 'TrailRegistration', 'TrailDefinition', 'TrailNode', 'TrailCurve', 'TrailBowl', 'BowlInfo',
                'BowlData', 'TrailArea', 'TrailPolygon', 'TrailShapeData'}) do
            local ok, st = pcall(StaticFindObject, '/Script/SkiResortSimulator.' .. n)
            if ok and valid(st) then
                add('  struct ' .. n .. ': ' .. table.concat(fields(st, 1), ', '))
            end
        end
        for _, n in ipairs({'ETrailShape', 'ETrailType', 'ETrailKind'}) do
            local ok, en = pcall(StaticFindObject, '/Script/SkiResortSimulator.' .. n)
            if ok and valid(en) then
                local names = {}
                pcall(function() en:ForEachName(function(name, value) names[#names + 1] = name:ToString() .. '=' .. tostring(value) end) end)
                add('  enum ' .. n .. ': ' .. table.concat(names, ', '))
            end
        end
    end
    -- Every other field of the trail map and its functions, with their parameters.
    local others = {}
    pcall(function()
        map:GetClass():ForEachProperty(function(prop)
            if name_of(prop) ~= 'RegisteredTrails' then others[#others + 1] = describe(prop) end
        end)
    end)
    add('  trail map fields: ' .. (#others > 0 and table.concat(others, ', ') or '(none)'))
    pcall(function()
        map:GetClass():ForEachFunction(function(fn)
            local params = {}
            pcall(function() fn:ForEachProperty(function(p) params[#params + 1] = describe(p) end) end)
            add('  function ' .. name_of(fn) .. '(' .. table.concat(params, ', ') .. ')')
        end)
    end)
    return lines
end

-- An alert in the game's own UI: the popup under the bell (top right) and a row in the bell's notification list.
-- The list itself (NotificationLogSubsystem) has nothing Lua can call; the game's guest alerts are the reachable
-- way in. GuestAlertToastWidget:OnGuestNeedSpike writes "<N> guests: <want> (<where>)" to the list, with the
-- icon of `experience` (EGuestExperienceType; 3 = StuckInLiftLine, an hourglass, uses that wording; some others
-- use a fixed sentence instead). Checked on CL8239 on the Testbench resort. Returns true, or nil and why.
function Native.alert(want, where, x, y, z, experience)
    local ui = subsystem('UIManagerComponent')
    if not ui then return nil, 'no game UI' end
    local ok, failure = pcall(function()
        local toast = ui.GuestAlertToastWidget
        if not valid(toast) then error('no alert widget') end
        toast:OnGuestNeedSpike(experience or 3, 0, {X = x or 0, Y = y or 0, Z = z or 0}, FText(want), FText(where), -1)
    end)
    if not ok then return nil, tostring(failure) end
    return true
end

-- The game's open/closed switch of one trail, read right now (nil if it can't be read). Only that one field of
-- the trail is touched.
-- The same for several trails at once (one pass over the list): {[id] = true/false} for the ones it could read.
function Native.disabled_many(ids)
    local wanted, result = {}, {}
    for _, id in ipairs(ids) do wanted[id] = true end
    local map = next(wanted) and subsystem('TrailMapSubsystem')
    if not map then return result end
    pcall(function()
        map.RegisteredTrails:ForEach(function(key, value)
            local id = tonumber(unwrap(key))
            if id and wanted[id] then
                local info = unwrap(value)
                pcall(function() result[id] = info.bManuallyDisabled and true or false end)
            end
        end)
    end)
    return result
end

function Native.disabled_now(id)
    local map = subsystem('TrailMapSubsystem')
    if not map then return nil end
    local result
    pcall(function()
        map.RegisteredTrails:ForEach(function(key, value)
            if result == nil and tonumber(unwrap(key)) == id then
                local info = unwrap(value)
                pcall(function() result = info.bManuallyDisabled and true or false end)
            end
        end)
    end)
    return result
end

function Native.set_disabled(id, disabled)
    local map = subsystem('TrailMapSubsystem')
    if not map then return false, 'trail map unavailable' end
    local ok, failure = pcall(function() map:SetTrailDisabled(id, disabled) end)
    return ok, failure
end

-- True/false while a grooming job runs on the trail, nil if unknown.
function Native.grooming(id)
    local groom = subsystem('GroomingSubsystem')
    if not groom then return nil end
    local ok, active = pcall(function() return groom:HasActiveGroomingEvent(id) end)
    if ok then return active and true or false end
    return nil
end

------------------------------------------------------------------------
-- The player's units: Options > Measurement System (Automatic, Imperial, Metric)
------------------------------------------------------------------------
local settings_object
-- 'imperial' or 'metric', or nil when the setting can't be read. Automatic follows
-- the system language: en-US (and the other imperial regions) show imperial.
function Native.measurement_system()
    if not (settings_object and valid(settings_object)) then
        settings_object = nil
        for _, o in ipairs(FindAllOf('SkiResortGameUserSettings') or {}) do
            local ok, default = pcall(function() return o:GetFullName():find('Default__', 1, true) end)
            if valid(o) and ok and not default then settings_object = o break end
        end
    end
    if not settings_object then return nil end
    local ok, value = pcall(function() return tonumber(settings_object.MeasurementSystem) end)
    if not ok or value == nil then return nil end
    if value == 1 then return 'imperial' elseif value == 2 then return 'metric' end
    -- Automatic: ask the engine for the current culture.
    local okc, culture = pcall(function()
        local lib = StaticFindObject('/Script/Engine.Default__KismetInternationalizationLibrary')
        return lib:GetCurrentLocale():ToString()
    end)
    if okc and type(culture) == 'string' and (culture:find('^en[-_]US') or culture:find('^en[-_]LR')
        or culture:find('^my')) then return 'imperial' end
    return 'metric'
end

------------------------------------------------------------------------
-- Snow depth through this mod's own native reader (Native/PatrolSnow.dll)
------------------------------------------------------------------------
-- Lua can't read the game's snow, so Native/PatrolSnow.dll does: it reads the
-- game's CPU snow tiles (no GPU readback) and only after four exact code
-- fingerprints of this game build match, otherwise it answers "unsupported".
-- Job and answer travel through three small files in %LOCALAPPDATA% named
-- Ski-E-O-Mod-<mod folder>-snow.job / .bin / .status (see native/patrol_snow.c).
-- When the DLL, LOCALAPPDATA or a supported game build is missing, snow cover
-- is simply unknown and the thin-cover rule is skipped.
local sampler = {state = 'unknown'}   -- unknown | ready | missing | unsupported

local function locate()
    local source = debug.getinfo(1, 'S').source:match('^@(.*)$') or ''
    local scripts = source:match('^(.*[/\\])[^/\\]+$')
    local root = scripts and scripts:match('^(.*[/\\])Scripts[/\\]$')
    local id = root and root:match('([^/\\]+)[/\\]$')
    local base = os.getenv and os.getenv('LOCALAPPDATA')
    if not (root and id and base and base ~= '') then return nil end
    local prefix = base:gsub('[/\\]+$', '') .. '/Ski-E-O-Mod-' .. id .. '-snow'
    return {dll = root .. 'Native/PatrolSnow.dll', job = prefix .. '.job', out = prefix .. '.bin',
        status = prefix .. '.status'}
end
Native._locate = locate

-- The C++ mod (dlls/main.dll, Native/PatrolCore) adds PatrolCoreSnow before this script runs, when UE4SS loaded
-- it. It reads in the game's memory directly, so a call has no file work and can carry a whole run.
local core = {most = 16384}
local function core_ready()
    if core.state == nil then
        core.state = 'missing'
        if type(PatrolCoreSnow) == 'function' and type(PatrolCoreInfo) == 'function' then
            local ok, version, status = pcall(PatrolCoreInfo)
            if ok and type(status) == 'string' then
                core.version, core.status = version, status
                core.state = status:find('^unsupported') and 'unsupported' or 'ready'
            end
        end
    end
    return core.state == 'ready'
end
Native._core = core

local function load_sampler()
    if sampler.state ~= 'unknown' then return end
    if core_ready() then sampler.state, sampler.reason, sampler.reader = 'ready', nil, 'core'; return end
    if core.state == 'unsupported' then
        sampler.state, sampler.reason = 'unsupported', "the snow reader doesn't recognise this game build"
        sampler.detail = core.status
        return
    end
    sampler.state, sampler.reason = 'missing', 'the snow reader (Native/PatrolSnow.dll) could not be loaded'
    local where = locate()
    if not (where and type(package.loadlib) == 'function') then return end
    local ok, fn = pcall(package.loadlib, where.dll, 'patrol_snow')
    if ok and fn then
        sampler.fn, sampler.files, sampler.state, sampler.reason, sampler.reader = fn, where, 'ready', nil, 'dll'
    end
end

local function read_status()
    local f = sampler.files and io.open(sampler.files.status, 'r')
    if not f then return nil end
    local line = f:read('l')
    f:close()
    return line
end

-- true unless snow readings are known to be impossible
function Native.snow_available()
    load_sampler()
    return sampler.state == 'ready'
end

-- Why snow readings are not available (a short phrase), or nil.
function Native.snow_problem()
    load_sampler()
    if sampler.state == 'ready' then return nil end
    return sampler.reason
end

-- Samples up to Native.snow_batch() positions. Returns one entry per point:
-- {total, packed, fresh} in cm, or false where the cache has no data.
Native.snow_timing = {count = 0, total = 0, max = 0, dll_total = 0, dll_max = 0}
-- Points per call. Each call costs a few file operations however many points it carries, so the reader takes up
-- to 1024 at once (job version 3). A reader from before 0.4.1 only knows version 2 (64 points): when it turns a
-- job down, the patrol goes back to that.
local job = {version = 3, most = 1024}
function Native.snow_batch()
    load_sampler()
    return sampler.reader == 'core' and core.most or job.most
end

-- Which reader is used: 'core' (the C++ mod), 'dll' (Native/PatrolSnow.dll through files) or nil.
function Native.snow_reader()
    load_sampler()
    return sampler.state == 'ready' and sampler.reader or nil
end

local function core_rows(cache_object, cls, points)
    local parts = {}
    for i, p in ipairs(points) do parts[i] = string.pack('<dd', p.x, p.y) end
    local started = os.clock()
    local bytes, status = PatrolCoreSnow(cache_object:GetAddress(), cls:GetAddress(), #points, table.concat(parts))
    local ms = (os.clock() - started) * 1000
    local timing = Native.snow_timing
    timing.dll_total, timing.dll_max = timing.dll_total + ms, math.max(timing.dll_max, ms)
    sampler.detail = status
    if type(bytes) ~= 'string' or #bytes ~= #points * 16 then
        if type(status) == 'string' and status:find('^unsupported') then
            sampler.state, sampler.reason = 'unsupported', "the snow reader doesn't recognise this game build"
        end
        return nil
    end
    local result = {}
    for i = 1, #points do
        local ready, packed, fresh = string.unpack('<fff', bytes, 1 + (i - 1) * 16)
        result[i] = ready == 1 and {total = packed + fresh, packed = packed, fresh = fresh} or false
    end
    return result
end

function Native.sample_snow(points)
    if #points == 0 or not Native.snow_available() then return nil end
    local started = os.clock()
    local cache_object = subsystem('SnowStateCache')
    local cls = StaticFindObject('/Script/SkiResortSimulator.SnowStateCache')
    if not cache_object or not valid(cls) then return nil end
    local ok, rows = pcall(function()
        if sampler.reader == 'core' then
            local batch = {}
            for i = 1, math.min(core.most, #points) do batch[i] = points[i] end
            return core_rows(cache_object, cls, batch)
        end
        local batch = {}
        for i = 1, math.min(job.most, #points) do batch[i] = points[i] end
        local parts = {string.pack('<c4I4I8I8I4I4', 'SKSN', job.version, cache_object:GetAddress(), cls:GetAddress(), #batch, 0)}
        for _, p in ipairs(batch) do parts[#parts + 1] = string.pack('<dd', p.x, p.y) end
        local files = sampler.files
        local f = assert(io.open(files.job, 'wb'))
        f:write(table.concat(parts))
        f:close()
        local dll_started = os.clock()
        sampler.fn()              -- (the reader deletes the old answer itself)
        local dll_ms = (os.clock() - dll_started) * 1000
        local timing = Native.snow_timing
        timing.dll_total, timing.dll_max = timing.dll_total + dll_ms, math.max(timing.dll_max, dll_ms)
        -- The status line only matters the first time and when no answer comes back.
        local status = not sampler.checked and read_status() or nil
        sampler.checked = true
        if status and status:find('^unsupported') then
            sampler.state, sampler.reason = 'unsupported', "the snow reader doesn't recognise this game build"
            sampler.detail = status
            return nil
        end
        f = io.open(files.out, 'rb')
        if not f then
            status = read_status()
            if status == 'error: bad job file' and job.version == 3 then
                job.version, job.most = 2, 64              -- an older reader: smaller batches from now on
                return nil
            end
            if status and status:find('^unsupported') then
                sampler.state, sampler.reason = 'unsupported', "the snow reader doesn't recognise this game build"
                sampler.detail = status
            end
            return nil
        end
        local bytes = f:read('a')
        f:close()
        if #bytes ~= #batch * 16 then return nil end
        local result = {}
        for i = 1, #batch do
            local ready, packed, fresh = string.unpack('<fff', bytes, 1 + (i - 1) * 16)
            result[i] = ready == 1 and {total = packed + fresh, packed = packed, fresh = fresh} or false
        end
        return result
    end)
    local timing = Native.snow_timing
    local ms = (os.clock() - started) * 1000
    timing.count, timing.total, timing.max = timing.count + 1, timing.total + ms, math.max(timing.max, ms)
    if ok then return rows end
    return nil
end

-- The reader's own one-line status ("ok", "unsupported: ...", "error: ..."), for the report.
function Native.snow_detail()
    load_sampler()
    if sampler.reader == 'core' then return string.format('%s: %s', core.version or 'PatrolCore', sampler.detail or core.status or '?') end
    return sampler.detail or read_status() or (sampler.state == 'ready' and 'not used yet' or sampler.reason)
end

return Native
