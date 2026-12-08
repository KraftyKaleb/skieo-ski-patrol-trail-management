-- Loads Scripts/main.lua the way UE4SS does, against a fake Ski-E-O! world,
-- and plays through a storm, a restart, player overrides and grooming.
-- Self-contained: no game or loader code runs here.
local SCRIPTS = MODS_DIR .. 'ski-patrol-trail-management/Scripts/'
local NATIVE_STATE = MODS_DIR .. 'Ski-E-O-Mod-ski-patrol-trail-management-snow'   -- job, answer and status files (in LOCALAPPDATA)

------------------------------------------------------------------------
-- Fake game
------------------------------------------------------------------------
local logs = {}
print = function(s) logs[#logs + 1] = tostring(s):gsub('\n$', '') end
local function logged(pattern, from)
    for i = (from or 0) + 1, #logs do if logs[i]:find(pattern) then return logs[i] end end
end

local world = {IsValid = function() return true end, GetAddress = function() return 0x1000 end}
local function object(name, t)
    t.IsValid = function() return true end
    t.GetFullName = function() return 'SkiResortSimulator.' .. name .. ' /Game/Maps/Resort.' .. name .. '_0' end
    t.GetWorld = function() return world end
    t.GetAddress = function() return 0x2000 + #name end
    return t
end
package.preload.UEHelpers = function() return {GetWorld = function() return world end} end

local game = {hours = 8, rate = 1, paused = false, weather = 0, temperature = -5, grooming = {}}
local time = object('TimeSubsystem', {
    GetTotalGameHoursElapsed = function() return game.hours end,
    GetTimeOfDayHours = function() return game.hours % 24 end,
    GetTimeRate = function() return game.rate end,
    IsTimePaused = function() return game.paused end,
})
local weather = object('WeatherSubsystem', {
    GetWeatherType = function() return game.weather end,
    -- Colder with altitude (Z is cm).
    GetTemperatureAtLocation = function(_, p) return game.temperature - p.Z / 100 * 0.0065 end,
})
local grooming = object('GroomingSubsystem', {
    HasActiveGroomingEvent = function(_, id) return game.grooming[id] == true end,
})
local snow_cache = object('SnowStateCache', {})
local snow_class = {IsValid = function() return true end, GetAddress = function() return 0x9000 end}
-- Ground falling 30° toward +y (for the bowl).
local terrain = {IsValid = function() return true end,
    GetHeightAtLocation = function(_, w, p) return 300000 - p.Y * math.tan(math.rad(30)) end}
StaticFindObject = function(path)
    if path:find('^/Script/UMG%.') then return {IsValid = function() return true end, umg = path:match('[^.]+$')} end
    if path == '/Script/SkiResortSimulator.Default__TerrainUtils' then return terrain end
    assert(path == '/Script/SkiResortSimulator.SnowStateCache')
    return snow_class
end

-- Fake UMG, enough for the trail panel section.
FText = function(s) return {ToString = function() return s end, text = s} end
FName = function(s) return s end
local function widget(kind, t)
    t = t or {}
    t.kind, t.children, t.visibility = kind, t.children or {}, 0
    t.IsValid = function() return true end
    t.GetClass = function() return {GetFName = function() return {ToString = function() return kind end} end} end
    t.GetParent = function(self) return self.parent end
    t.Font = {Size = 10}
    local function add(self, child, at)
        child.parent = self
        table.insert(self.children, at or #self.children + 1, child)
        return {SetPadding = function() end, SetSize = function() end, SetVerticalAlignment = function() end}
    end
    t.AddChild, t.AddChildToVerticalBox, t.AddChildToHorizontalBox = add, add, add
    t.InsertChildAt = function(self, at, child) return add(self, child, at + 1) end
    t.GetChildIndex = function(self, child)
        for i, c in ipairs(self.children) do if c == child then return i - 1 end end
        return -1
    end
    t.SetText = function(self, text) self.text = text.text end
    t.GetText = function(self) return FText(self.text or '') end
    t.SetFont = function(self, f) self.Font = f end
    t.SetColorAndOpacity = function(self, c) self.color = c.SpecifiedColor end
    t.SetAutoWrapText = function() end
    t.SetJustification = function() end
    t.SetBackgroundColor = function(self, c) self.background = c end
    t.SetContent = function(self, child) self.content = child; child.parent = self end
    t.SetVisibility = function(self, v) self.visibility = v end
    t.IsVisible = function(self) return self.visibility ~= 1 and self.visibility ~= 2 end
    t.IsPressed = function(self) return self.pressed == true end
    t.IsHovered = function(self) return self.hovered == true end
    t.GetFullName = function() return kind .. ' /Game/UI/WBP_TrailEdit.' .. kind .. '_0' end
    return t
end
StaticConstructObject = function(class, outer)
    assert(outer and outer.kind == 'WidgetTree', 'widgets are made in the panel\'s WidgetTree')
    return widget(class.umg)
end
local frame_loops, new_object = {}, {}
LoopInGameThreadAfterFrames = function(n, fn) frame_loops[#frame_loops + 1] = fn end
NotifyOnNewObject = function(class, fn) new_object[class] = fn end
local function frames(n) for _ = 1, n or 1 do for _, fn in ipairs(frame_loops) do fn() end end end

-- Native trails: id -> info. Curves are quadratic Béziers in cm.
-- A struct in UE4SS has no :get(); asking for it raises an error inside UE4SS (the patrol must never do it).
local struct_get = 0
local struct_mt = {__index = function(_, k) if k == 'get' then struct_get = struct_get + 1 end end}
local function v(x, y, z) return setmetatable({X = x * 100, Y = y * 100, Z = z * 100}, struct_mt) end
local function straight(x0, z0, length, drop, y)
    local curves = {}
    local segments = 4
    for i = 1, segments do
        local a = (i - 1) / segments
        local b = i / segments
        local m = (a + b) / 2
        curves[i] = {
            StartPoint = v(x0 + length * a, y, z0 - drop * a),
            ControlPoint = v(x0 + length * m, y, z0 - drop * m),
            Endpoint = v(x0 + length * b, y, z0 - drop * b),
            CorridorWidth = 2000,
        }
    end
    return curves
end
local function wrap(value) return {get = function() return value end} end
-- AdditionalCurves crashed UE4SS 4.0 on CL8198 when iterated with ForEach, so the patrol only reads it by
-- length and index; ForEach (or get) fails the test.
local touched_additional = false
local function array(items)
    local function touch() touched_additional = true; error('AdditionalCurves must not be iterated') end
    return setmetatable({ForEach = touch, get = touch}, {__len = function() return #items end,
        __index = function(_, i) return items[i] end})
end
local trails = {}
local function add_trail(id, name, curves, extra)
    for _, c in ipairs(curves) do setmetatable(c, struct_mt) end
    local info = {TrailId = id, DisplayName = {ToString = function() return name end},
        bManuallyDisabled = false, Curve = curves[1], AdditionalCurves = array({table.unpack(curves, 2)})}
    for k, x in pairs(extra or {}) do info[k] = x end
    setmetatable(info, struct_mt)
    trails[id] = info
    return info
end
-- 300 m long runs with different drops (pitch = atan(drop/300)).
add_trail(1, 'Bunny Hill', straight(0, 2000, 300, 30, 0))                         -- ~6°
add_trail(2, 'Summit Couloir', straight(0, 2400, 300, 200, 100))                  -- ~34°
add_trail(3, 'Ridge', straight(0, 2300, 300, 130, 200), {Difficulty = 2})         -- ~23.4°, expert
add_trail(4, 'Closed By Me', straight(0, 2300, 300, 250, 300)).bManuallyDisabled = true
add_trail(5, 'Low Traverse', straight(0, 1600, 300, 40, 400))                     -- thin snow
-- Never configured: the patrol must leave it alone (every condition is off by default).
add_trail(6, 'Fresh Run', straight(0, 1600, 300, 40, 500))
-- A bowl: a round open area 120 m across around (1000 m, -1000 m); its curve is a 20 m stub in the middle.
-- As the game keeps it: the curve is all zeros, the area is BowlOutline (48 points around the edge).
local bowl_outline = {}
for i = 1, 48 do
    local a = (i - 1) / 48 * 2 * math.pi
    bowl_outline[i] = v(1000 + 60 * math.cos(a), -1000 + 60 * math.sin(a), 2500)
end
add_trail(7, 'Big Bowl', {{StartPoint = v(0, 0, 0), ControlPoint = v(0, 0, 0), Endpoint = v(0, 0, 0), CorridorWidth = 2000}},
    {Shape = 1, BowlOutline = array(bowl_outline), BowlCenter = v(1000, -1000, 2500), BowlRadius = 6000, MaxSlopeAngle = 31})
-- The game's corridor check says no to every point of a bowl.
local function in_bowl(p) return false end
local calls = {}
local trail_map = object('TrailMapSubsystem', {
    -- Only the bowl answers (the runs leave every point to the snow reader, as before).
    IsPositionInCorridor = function(_, p, id) if id == 7 then return in_bowl(p) end return nil end,
    RegisteredTrails = {ForEach = function(_, fn)
        local ids = {}
        for id in pairs(trails) do ids[#ids + 1] = id end
        table.sort(ids)
        for _, id in ipairs(ids) do fn(wrap(id), wrap(trails[id])) end
    end},
    SetTrailDisabled = function(_, id, disabled)
        calls[#calls + 1] = {id = id, disabled = disabled}
        trails[id].bManuallyDisabled = disabled
    end,
})
-- The game's alert popup (bell, top right): the patrol's closures go through its guest-alert function.
local alerts = {}
local toast = {IsValid = function() return true end,
    OnGuestNeedSpike = function(_, experience, count, where, want, location, trail)
        alerts[#alerts + 1] = {experience = experience, count = count, want = want.text, location = location.text, trail = trail}
    end}
local ui_manager = object('UIManagerComponent', {GuestAlertToastWidget = toast})
local subsystems = {TimeSubsystem = time, WeatherSubsystem = weather, GroomingSubsystem = grooming,
    SnowStateCache = snow_cache, TrailMapSubsystem = trail_map, UIManagerComponent = ui_manager}
FindAllOf = function(name) return subsystems[name] and {subsystems[name]} or nil end

-- The mod's own snow reader (Native/PatrolSnow.dll): reads the SKSN v2 job, writes results and a status line.
local function snow_depth(x, y) return y >= 39000 and 15 or 120 end   -- Low Traverse (y = 400 m, 20 m wide) is thin
local jobs = 0
package.loadlib = function(path, symbol)
    assert(path == MODS_DIR .. 'ski-patrol-trail-management/Native/PatrolSnow.dll', 'snow DLL path: ' .. path)
    assert(symbol == 'patrol_snow')
    return function()
        jobs = jobs + 1
        local f = assert(io.open(NATIVE_STATE .. '.job', 'rb'))
        local bytes = f:read('a'); f:close()
        local magic, version, owner, cls, count, reserved, offset = string.unpack('<c4I4I8I8I4I4', bytes)
        assert(magic == 'SKSN' and version == 3 and owner == snow_cache:GetAddress() and cls == 0x9000)
        assert(count >= 1 and count <= 1024 and reserved == 0 and #bytes == 32 + count * 16, 'job size')
        local out = {}
        for _ = 1, count do
            local x, y
            x, y, offset = string.unpack('<dd', bytes, offset)
            out[#out + 1] = string.pack('<ffff', 1, snow_depth(x, y) - 10, 10, 260)
        end
        f = assert(io.open(NATIVE_STATE .. '.bin', 'wb'))
        f:write(table.concat(out)); f:close()
        f = assert(io.open(NATIVE_STATE .. '.status', 'wb')); f:write('ok'); f:close()
    end
end

-- UE4SS scheduling and input.
local queue = {}
ExecuteWithDelay = function(ms, fn) queue[#queue + 1] = {ms = ms, fn = fn} end
ExecuteInGameThread = function(fn) fn() end
Key = {F9 = 'F9'}
ModifierKey = {CONTROL = 'CONTROL'}
local keys = {}
RegisterKeyBind = function(key, a, b)
    if b then keys[key .. '+' .. a[1]] = b else keys[key] = a end
end
-- Z's Mod Loader: shared variables, and state kept outside the mod folder.
local shared = {}
ModRef = {GetSharedVariable = function(_, k) return shared[k] end, SetSharedVariable = function(_, k, v) shared[k] = v end}
local real_getenv = os.getenv
os.getenv = function(name) if name == 'LOCALAPPDATA' then return MODS_DIR:gsub('/$', '') end return real_getenv(name) end
local commands = {}
RegisterConsoleCommandHandler = function(name, fn) commands[name] = fn end

local function pump(n, hours)
    for _ = 1, n or 1 do
        local item = table.remove(queue, 1)
        assert(item and item.ms == 1000, 'patrol loop scheduled every second')
        game.hours = game.hours + (hours or 0)
        item.fn()
        assert(#queue == 1, 'exactly one pending tick')
    end
end
local function closed(id) return trails[id].bManuallyDisabled end
-- Since 0.3 the patrol spreads its work over several checks and reads only a few runs and snow points per
-- check, so a big resort never stutters. This scenario is about decisions, so it does everything every check.
do
    local f = assert(io.open(SCRIPTS .. 'config.lua', 'w'))
    f:write('return {spread = 1, runs_per_tick = 100, snow_points_per_tick = 10000, snow_ms_per_tick = 12, cover_refresh_seconds = 15, settle_seconds = 0}\n')
    f:close()
end
local function start()
    queue, frame_loops = {}, {}
    for _, name in ipairs({'patrol_rules', 'patrol_native', 'patrol_store', 'patrol_panel'}) do package.loaded[name] = nil end
    local chunk = assert(loadfile(SCRIPTS .. 'main.lua'))
    return chunk()
end

------------------------------------------------------------------------
-- Scenario
------------------------------------------------------------------------
-- Per-run switches: runs 1-5 have every condition switched on, run 6 has none.
local SETTINGS_PATH = MODS_DIR .. 'Ski-E-O-Mod-ski-patrol-trail-management-run-settings.txt'
do
    local f = assert(io.open(SETTINGS_PATH, 'w'))
    for _, key in ipairs({'1@0,0', '2@0,100', '3@0,200', '4@0,300', '5@0,400'}) do
        f:write(key, '\t\tavalanche,cold,grooming,storm,thin_cover\n')
    end
    f:close()
end
-- Carried over from the old `ski-patrol` Id: settings written under that name are read on the first start.
do
    local f = assert(io.open(MODS_DIR .. 'Ski-E-O-Mod-ski-patrol-run-settings.txt', 'w'))
    f:write('1@0,0\t\tcold\n'); f:close()
    os.remove(SETTINGS_PATH)
    local Early = start()
    pump(1)
    assert(Early.settings['1@0,0'] and Early.settings['1@0,0'].cold and not Early.settings['2@0,100'], 'old settings migrated')
    f = assert(io.open(SETTINGS_PATH, 'w'))
    for _, key in ipairs({'1@0,0', '2@0,100', '3@0,200', '4@0,300', '5@0,400'}) do
        f:write(key, '\t\tavalanche,cold,grooming,storm,thin_cover\n')
    end
    f:write('7@0,0\t\tthin_cover\n')
    f:close()
end
local Patrol = start()
assert(logged('%[Ski Patrol%] [%d.]+ loaded'), 'startup message')
assert(keys.F9 and keys['F9+CONTROL'] and commands.skipatrol, 'hotkeys and console command')
assert(shared['SkiEOMods.enabled.ski-patrol-trail-management'] == true, 'live flag published under the folder name')

-- Calm morning: only the thin run closes.
pump(1)
assert(closed(5) and not closed(1) and not closed(2) and not closed(3), 'thin cover closes Low Traverse')
assert(not closed(6) and Patrol.runs['6@0,500'] and not Patrol.runs['6@0,500'].mem.owned, 'a run with no switches on is never closed')
assert(logged('"Low Traverse" closed: thin snow from 0 m to [%d]+ m down the run %(15 cm at the thinnest%)'), 'closure logged')
local alerted = false
for _, a in ipairs(alerts) do
    if a.location == 'Low Traverse' and a.want:find('^Closed by ski patrol: thin snow') and a.count == 0 and a.experience == 3 then alerted = true end
end
assert(alerted, 'thin-snow closure alerted in the game')
assert(jobs >= 5, 'snow sampled through the loader DLL')
assert(#Patrol.runs['1@0,0'].trail.curves == 4, 'every segment read')
assert(struct_get == 0, ':get() asked of a struct ' .. struct_get .. ' times')
local profile = Patrol.runs['2@0,100'].profile
assert(math.abs(profile.pitch_deg - math.deg(math.atan(200 / 300))) < 0.5, 'couloir pitch')

-- The bowl is surveyed over its whole area, not read at one point on its curve.
local bowl = Patrol.runs['7@0,0']
assert(bowl and bowl.bowl and not bowl.survey, 'bowl surveyed')
assert(#bowl.samples > 150, 'a grid of snow points over the bowl, got ' .. #bowl.samples)
assert(logged('"Big Bowl" is a bowl: 1[0-3] cross%-sections down 1[0-2][0-9] m.*area from its outline %(48 points%)'), 'survey logged')
assert(bowl.profile.pitch_deg == 31, 'bowl pitch is the game\'s MaxSlopeAngle: ' .. bowl.profile.pitch_deg)
assert(bowl.cover == 120 and not closed(7), 'deep bowl stays open')
-- A bowl is judged by width, not by one lane: a thin band 30 m deep over a third of its width leaves it open;
-- over all of it but a 5 m gully, it closes.
local deep = snow_depth
snow_depth = function(x, y) if math.abs(y + 100000) < 1500 and x < 100000 - 2000 then return 15 end return deep(x, y) end
for _ = 1, 50 do pump(1, 0.01) end     -- (deep cover is read again after three refreshes)
assert(not closed(7), 'thin over a third of the width: the bowl stays open')
snow_depth = function(x, y) if math.abs(y + 100000) < 1500 and math.abs(x - 100000) > 200 then return 15 end return deep(x, y) end
for _ = 1, 50 do pump(1, 0.01) end
assert(closed(7) and logged('"Big Bowl" closed: thin snow'), 'a 5 m gully does not keep a bowl open')
snow_depth = deep
for _ = 1, 50 do pump(1, 0.01) end
assert(not closed(7), 'reopens')
snow_depth = function(x, y) if math.abs(y + 100000) < 1500 then return 15 end return deep(x, y) end
for _ = 1, 50 do pump(1, 0.01) end
assert(closed(7) and logged('"Big Bowl" closed: thin snow'), 'thin band right across closes the bowl')
snow_depth = deep
for _ = 1, 16 do pump(1, 0.1) end
assert(not closed(7), 'bowl reopens once covered')
-- `skipatrol bowls` logs how the game describes trails (type information only) and where each bowl's curve is.
commands.skipatrol('skipatrol', {'bowls'})
pump(1, 0.01)
assert(logged('How the game describes a trail') and logged('bowl "Big Bowl": id 7, 1 curve'), 'bowl diagnostic')

-- Blizzard rolls in: exposed runs close, the easy run and the player's closure don't change.
game.weather, game.temperature = 3, -6
pump(1, 0.5)
assert(closed(3) and logged('"Ridge" closed: blizzard'), 'storm closes the expert ridge')
assert(closed(2) and logged('"Summit Couloir" closed: blizzard'), 'storm closes the steep couloir')
assert(Patrol.runs['2@0,100'].mem.reasons.avalanche == nil, 'no avalanche danger yet')
for _ = 1, 12 do pump(1, 0.5) end   -- 6 h of blizzard, about 24 cm
assert(Patrol.danger >= 3 and Patrol.runs['2@0,100'].mem.reasons.avalanche, 'avalanche danger added')
assert(not closed(1), 'bunny hill stays open')
for _, call in ipairs(calls) do assert(call.id ~= 4, 'player closure never touched') end
assert(closed(4))

-- The closures survive a restart of the game.
local state_file = MODS_DIR .. 'Ski-E-O-Mod-ski-patrol-trail-management-patrol-closures.txt'
local f = assert(io.open(state_file)); local saved = f:read('a'); f:close()
assert(saved:find('^2@0,100\t') or saved:find('\n2@0,100\t'), 'couloir recorded')
assert(not saved:find('4@'), 'player closure not recorded')
logs = {}
Patrol = start()
pump(1, 0.5)
assert(Patrol.runs['2@0,100'].mem.owned and Patrol.runs['3@0,200'].mem.owned, 'ownership restored')

-- The storm clears and the snow settles: everything the patrol closed reopens.
game.weather, game.temperature = 0, -8
for _ = 1, 4 do pump(1, 0.5) end
assert(not closed(3) and logged('"Ridge" reopened'), 'ridge reopens after the storm')
assert(closed(2), 'couloir waits for the snow to settle')
for _ = 1, 60 do pump(1, 1) end
assert(not closed(2) and logged('"Summit Couloir" reopened'), 'couloir reopens')
assert(closed(5), 'thin run still closed')
assert(closed(4), 'player closure still closed')

-- More snow arrives on the thin run.
snow_depth = function() return 120 end
for _ = 1, 16 do pump(1, 0.1) end
assert(not closed(5), 'thin run reopens once covered')
assert(alerts[#alerts].location == 'Low Traverse' and alerts[#alerts].want:find('^Reopened by ski patrol'), 'reopening alerted')

-- Grooming closes a run while the snowcat works.
game.grooming[1] = true
pump(1, 0.1)
assert(closed(1) and logged('"Bunny Hill" closed: snowcat grooming'), 'grooming closure')
game.grooming[1] = nil
for _ = 1, 6 do pump(1, 0.1) end
assert(not closed(1), 'reopens after grooming')

-- The player reopens a patrol closure: the patrol leaves it alone.
game.weather = 3
for _ = 1, 2 do pump(1, 0.5) end
assert(closed(3))
trails[3].bManuallyDisabled = false
pump(1, 0.5)
assert(logged('"Ridge": you reopened it'), 'override noticed')
for _ = 1, 4 do pump(1, 0.5) end
assert(not closed(3), 'override respected')

-- The trail panel: a "Ski patrol" section right under the Open/Closed switch.
local edit_tab = widget('VerticalBox')
local switch_row = widget('HorizontalBox')
local switch_button = widget('CheckBox')
local switch_label = widget('TextBlock', {text = 'Open'})
edit_tab:AddChildToVerticalBox(switch_row)
switch_row:AddChildToHorizontalBox(switch_button)
switch_button:SetContent(switch_label)
edit_tab:AddChildToVerticalBox(widget('HorizontalBox'))
local name_label = widget('TextBlock', {text = 'Summit Couloir'})
local panel = widget('TrailEditWidget', {WidgetTree = widget('WidgetTree'), EditTabContent = edit_tab,
    OpenClosedToggleLabel = switch_label, TrailNameLabel = name_label})
-- The patrol looks for the open panel itself (FindAllOf, on the game thread).
panel.GetAddress = function() return 0x7000 end
panel.GetWorld = function() return world end
subsystems.TrailEditWidget = panel
frames(30)
local section = edit_tab.children[2]
assert(section and section.kind == 'VerticalBox' and section.children[1].text == 'Ski patrol', 'section under the switch')
local note, box = section.children[2], section.children[3]
local function toggle(i) local row = box.children[1 + math.ceil(i / 2)]; return row.children[(i - 1) % 2 + 1] end
local function click_toggle(i) local b = toggle(i); b.pressed, b.hovered = true, true; frames(1); b.pressed = false; frames(1) end
assert(closed(2), 'couloir closed by the blizzard')
assert(note.text:find('^Closed by ski patrol: .*blizzard'), 'reason shown: ' .. tostring(note.text))
assert(#box.children == 4 and box.children[1].text:find('automatically'), 'heading and three rows of switches')
assert(box.visibility == 0, 'switches shown for a single known run')
local labels = {'Avalanche danger', 'Blizzard', 'Thin snow', 'Grooming', 'Extreme cold'}
for i, label in ipairs(labels) do assert(toggle(i).content.text == label .. ': on', 'switch ' .. i .. ': ' .. tostring(toggle(i).content.text)) end
-- No extra open/closed button: the section holds only the title, the note and the switches.
assert(#section.children == 3, 'no second open/closed button')

-- Reopen with the game's own switch: the patrol leaves the run alone.
trails[2].bManuallyDisabled = false
pump(1, 0.5)
assert(logged('"Summit Couloir": you reopened it'), 'override noticed')
pump(1, 0.5)
assert(not closed(2), 'blizzard still on, but the override holds')
frames(15)
assert(note.text:find('^Open%. You reopened it'), 'override shown: ' .. tostring(note.text))

-- Changing a switch ends the override: with blizzard and avalanche off nothing closes it.
click_toggle(2)
assert(toggle(2).content.text == 'Blizzard: off' and toggle(2).background ~= toggle(1).background, 'switch turned off')
click_toggle(1)
assert(Patrol.settings['2@0,100'].avalanche == nil and Patrol.settings['2@0,100'].storm == nil)
pump(2, 0.5)
assert(not closed(2), 'both conditions off: not closed')
frames(15)
assert(note.text:find('^Open'), 'open: ' .. note.text)
local f = assert(io.open(SETTINGS_PATH)); local text = f:read('a'); f:close()
assert(text:find('2@0,100\t\tcold,grooming,thin_cover', 1, true), 'saved: ' .. text)
-- Switch blizzard back on: the patrol closes it again.
click_toggle(2)
pump(1, 0.5)
assert(closed(2) and toggle(2).content.text == 'Blizzard: on', 'patrol closes it again once the condition is on')
assert(logged('"Summit Couloir" closed: blizzard'))
frames(15)
assert(note.text:find('^Closed by ski patrol'), 'closed again')
-- Switch it off while the patrol holds the run closed: it reopens.
click_toggle(2)
pump(2, 0.5)
assert(toggle(2).content.text == 'Blizzard: off')

-- A run you closed: switches are still available for it, the note says it's yours.
name_label.text = 'Closed By Me'
frames(1)
assert(note.text:find('^Closed by you'), 'player closure')
-- The game's own closures: shown, the patrol can't open them.
local status_label = widget('TextBlock', {text = 'Closed: not enough snow'})
panel.TrailStatusLabel = status_label
name_label.text = 'Bunny Hill'
frames(1)
assert(not closed(1), 'not a manual closure')
assert(note.text:find('^Closed by the game: not enough snow'), 'no-snow closure: ' .. note.text)
status_label.text = 'Closed: avalanche danger'
frames(15)
assert(note.text:find('^Closed by the game: avalanche danger'), 'avalanche closure shown')
status_label.text = 'Closed by rope'
frames(15)
assert(note.text:find('^Closed by a rope'), 'rope closure shown')
status_label.text = 'Open'
frames(15)
assert(note.text:find('^Open%.'), 'open again: ' .. note.text)
assert(Patrol.game_closure('Closed by you') == nil and Patrol.game_closure('Open') == nil)
assert(Patrol.game_closure('[Closed: No Snow] ') and Patrol.game_closure('Closed: something new'):find('something new'))
-- A run never configured shows every switch off; clicking turns one on.
name_label.text = 'Fresh Run'
frames(5)        -- the switches wait a few frames after the panel changes run
assert(toggle(3).content.text == 'Thin snow: off' and note.text:find('not set to close'), 'default off: ' .. note.text)
click_toggle(3)
assert(toggle(3).content.text == 'Thin snow: on')
snow_depth = function() return 15 end
for _ = 1, 20 do pump(1, 0.1) end
assert(closed(6) and logged('"Fresh Run" closed: thin snow'), 'closes once switched on')
click_toggle(3)
pump(2, 1)
assert(not closed(6), 'switched off again: the patrol hands it back')
snow_depth = function() return 120 end
-- A run with several matches or none has no switches.
name_label.text = 'Nowhere'
frames(1)
assert(box.visibility == 1, 'switches hidden for an unknown run')
name_label.text = 'Summit Couloir'
frames(1)
-- A hidden panel takes no clicks.
panel.visibility = 1
local b = toggle(5); b.pressed, b.hovered = true, true; frames(1); b.pressed = false; frames(1)
panel.visibility = 0
b.hovered = false
assert(Patrol.settings['2@0,100'].cold == true, 'hidden panel: no change')

-- Pausing time stops the patrol.
game.paused = true
local before = #calls
game.temperature = -40
for _ = 1, 3 do pump(1, 0) end
assert(#calls == before, 'no changes while time is paused')
game.paused, game.temperature, game.weather = false, -8, 0

-- Ctrl+F9 pauses the patrol and hands back its runs; F9 writes a report.
game.grooming[1] = true
pump(1, 0.1)
assert(closed(1))
keys['F9+CONTROL']()
pump(1, 0.1)
assert(not closed(1) and logged('patrol paused'), 'paused patrol reopens its runs')
assert(closed(4), 'but not yours')
logs = {}
keys.F9()
pump(1, 0.1)
assert(logged('Report %(version [%d.]+%) %(patrol paused%)'), 'report header')
assert(logged('"Closed By Me": .* closed by you'), 'report lists player closure')
assert(logged('Snow cover readings: available'), 'report shows sampler')
local out = {}
commands.skipatrol('skipatrol on', {'on'}, {Log = function(_, s) out[#out + 1] = s end})
pump(1, 0.1)
assert(out[1]:find('report follows') and logged('patrol resumed'))
assert(closed(1) and logged('"Bunny Hill" closed: snowcat grooming'), 'resumed patrol acts again')
assert(commands.skipatrol('skipatrol x', {'x'}, nil) == true)

-- The Mods menu: a managed key press and the live switch.
shared['SkiEOMods.keybind.managed.ski-patrol-trail-management.Pause or resume patrol'] = true
local before = #logs
keys['F9+CONTROL']()
pump(1, 0.1)
assert(not logged('patrol paused: reopening', before), 'own key steps aside while the loader manages it')
shared['SkiEOMods.keybind.request.ski-patrol-trail-management.Pause or resume patrol'] = true
pump(1, 0.1)
assert(Patrol.enabled == false and shared['SkiEOMods.keybind.request.ski-patrol-trail-management.Pause or resume patrol'] == nil, 'managed pause request')
shared['SkiEOMods.keybind.request.ski-patrol-trail-management.Pause or resume patrol'] = true
pump(1, 0.1)
assert(Patrol.enabled == true, 'managed resume request')
shared['SkiEOMods.enabled.ski-patrol-trail-management'] = false
pump(1, 0.1)
assert(Patrol.enabled == false, 'switched off in the Mods menu')
shared['SkiEOMods.enabled.ski-patrol-trail-management'] = true
pump(1, 0.1)
assert(Patrol.enabled == true, 'switched back on')

-- A removed run is forgotten.
trails[1] = nil
pump(1, 0.1)
assert(Patrol.runs['1@0,0'] == nil and logged('"Bunny Hill" was removed while closed'))

-- Units follow the game's Measurement System setting (2 metric, 1 imperial, 0 automatic).
local settings = object('SkiResortGameUserSettings', {MeasurementSystem = 1})
subsystems.SkiResortGameUserSettings = settings
logs = {}
Patrol = start()
pump(1, 0.1)
keys.F9(); pump(1, 0.1)
assert(logged('showing imperial units %(the game\'s Measurement System setting%)'), 'imperial detected')
assert(logged('°F at the top') and logged('New snow %(model%): [%d%.]+ in%.'), 'report in °F and inches')
assert(logged('"Low Traverse": .* %d+ ft, cover [%d]+ in'), 'run length in ft, cover in inches')
settings.MeasurementSystem = 2
pump(1, 0.1); logs = {}
keys.F9(); pump(1, 0.1)
assert(logged('°C at the top') and logged('"Low Traverse": .* %d+ m, cover [%d]+ cm'), 'switches to metric live')
settings.MeasurementSystem = 0
pump(1, 0.1)
assert(Patrol.fmt.imperial == false, 'automatic without en-US culture is metric')
subsystems.SkiResortGameUserSettings = nil
assert(Patrol.cfg.units == 'auto')

-- The C++ mod (PatrolCore, dlls/main.dll) adds PatrolCoreSnow before main.lua runs: then no files are used and a
-- whole run goes in one call.
do
    local calls, biggest = 0, 0
    PatrolCoreInfo = function() return 'PatrolCore 0.1.2', 'ok' end
    PatrolCoreSnow = function(owner, cls, count, points)
        assert(owner == snow_cache:GetAddress() and cls == 0x9000, 'cache and class addresses')
        assert(type(points) == 'string' and #points == count * 16 and count > 0, 'packed points and their count')
        calls, biggest = calls + 1, math.max(biggest, #points // 16)
        local out = {}
        for i = 1, #points // 16 do
            local x, y = string.unpack('<dd', points, 1 + (i - 1) * 16)
            out[i] = string.pack('<ffff', 1, snow_depth(x, y) - 10, 10, 260)
        end
        return table.concat(out), 'ok'
    end
    local jobs_before = jobs
    logs = {}
    Patrol = start()
    pump(3, 0.1)
    keys.F9(); pump(1, 0.1)
    assert(jobs == jobs_before, 'no file jobs with the C++ reader')
    assert(calls > 0 and biggest > 0, 'the C++ reader was used')
    assert(logged('Snow reader: PatrolCore') and logged('available %(PatrolCore 0.1.2: ok%)'), 'report names the C++ reader')
    assert(logged('"Low Traverse": .* cover 120 cm'), 'cover read through the C++ reader')
    -- Between checks the C++ reader also reads every other frame.
    for _, run in pairs(Patrol.runs) do run.next_cover = 0 end
    Patrol.sampling = nil
    local before = calls
    frames(10)
    assert(calls > before, 'snow is read between checks with the C++ reader')
    assert(not logged('error %(snow between checks%)'), 'no errors between checks')
    -- Right after a resort loads the game may not have the snow tiles yet: an empty reading is retried within
    -- seconds, not after the full refresh.
    local ready = true
    local real = PatrolCoreSnow
    PatrolCoreSnow = function(owner, cls, count, points)
        if ready then return real(owner, cls, count, points) end
        return string.rep(string.pack('<ffff', 0, 0, 0, 0), count), 'ok'
    end
    Patrol.cfg.cover_refresh_seconds = 600
    ready = false
    for _, run in pairs(Patrol.runs) do run.next_cover = 0 end
    Patrol.sampling = nil
    frames(20)
    assert(Patrol.runs['5@0,400'].cover == nil, 'nothing known while the tiles are missing')
    ready = true
    pump(6, 0.01); frames(20)
    assert(Patrol.runs['5@0,400'].cover, 'read again within seconds once the tiles are there')
    PatrolCoreSnow = real
    Patrol.cfg.cover_refresh_seconds = 15
    -- A big resort reads a few runs per check in turns; a run whose snow was just read is decided at once anyway.
    Patrol.cfg.runs_per_tick = 1
    pump(2, 0.01)
    assert(not closed(5), 'Low Traverse open before the snow thins')
    local deep = snow_depth
    snow_depth = function(x, y) return y >= 39000 and 5 or 120 end
    for _, run in pairs(Patrol.runs) do run.next_cover = 0 end
    Patrol.sampling = nil
    frames(10)
    pump(1, 0.01)
    assert(closed(5), 'closed at the first check after its snow was read, not when its turn came')
    snow_depth = deep
    trails[5].bManuallyDisabled = false
    -- An unsupported build, as the C++ reader sees it.
    PatrolCoreInfo = function() return 'PatrolCore 0.1.2', 'unsupported: this game build\'s snow cache layout is not recognised' end
    logs = {}
    Patrol = start()
    pump(2, 0.1)
    keys.F9(); pump(1, 0.1)
    assert(logged('thin%-cover rule is off: the snow reader doesn\'t recognise this game build'), 'core unsupported explained')
    assert(jobs == jobs_before, 'an unsupported C++ reader does not fall back to files')
    PatrolCoreInfo, PatrolCoreSnow = nil, nil
end

-- A game build the reader doesn't recognise: it says so, and the patrol stops asking.
local asked = 0
package.loadlib = function()
    return function()
        asked = asked + 1
        local f = assert(io.open(NATIVE_STATE .. '.status', 'wb')); f:write('unsupported: layout\n'); f:close()
    end
end
logs = {}
Patrol = start()
pump(2, 0.1)
assert(asked == 1, 'the patrol asks an unsupported reader only once: ' .. asked)
keys.F9(); pump(1, 0.1)
assert(logged('thin%-cover rule is off: the snow reader doesn\'t recognise this game build'), 'report explains')
assert(not Patrol.runs['5@0,400'].cover, 'no cover reading without a supported reader')

-- Without the DLL the thin-cover rule just has no readings.
package.loadlib = function() return nil end
logs = {}
Patrol = start()
pump(1, 0.1)
keys.F9(); pump(1, 0.1)
assert(logged('Snow cover readings: unavailable'), 'graceful without sampler')

-- A resort that has just loaded is left alone for settle_seconds: no clock, so the panel, dots and snow reader stay
-- idle too. The world comes from GEngine.GameViewport.World when the engine is there; UEHelpers is not asked.
do
    local engine = {IsValid = function() return true end,
        GameViewport = {IsValid = function() return true end, World = world}}
    local found = 0
    FindFirstOf = function(name) assert(name == 'Engine'); found = found + 1; return engine end
    package.preload.UEHelpers = function() error('UEHelpers asked although the engine is there') end
    package.loaded.UEHelpers = nil
    world.GetAddress = function() return 0x1001 end      -- the "new" resort
    Patrol.cfg.settle_seconds = 5
    pump(1, 0.1)
    assert(Patrol.world == 0x1001 and Patrol.clock == nil, 'settling after a new resort')
    pump(3, 0.1)
    assert(Patrol.clock == nil, 'still settling')
    pump(2, 0.1)
    assert(Patrol.clock ~= nil, 'running again after settle_seconds')
    assert(found == 1, 'GEngine is looked up once: ' .. found)
    engine.GameViewport.World = nil                     -- loading: the viewport has no world
    pump(1, 0.1)
    assert(Patrol.clock == nil, 'no world while loading')
    engine.GameViewport.World = world
    FindFirstOf = nil
    package.preload.UEHelpers = function() return {GetWorld = function() return world end} end
    package.loaded.UEHelpers = nil
end

-- Main menu: no world, nothing happens and nothing fails.
world.GetAddress = function() return nil end
UEHELPERS_NONE = true
package.loaded.UEHelpers = nil
pump(1, 0.1)
assert(not logged('error:'), 'no errors logged')
assert(not touched_additional, 'AdditionalCurves was iterated (crashed the game on CL8198)')
