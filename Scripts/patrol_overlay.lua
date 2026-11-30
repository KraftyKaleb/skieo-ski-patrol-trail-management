-- Snow sample dots on the run itself (F10): a small coloured square on the screen at the place of every station,
-- moved every few frames so it stays on its spot as the camera moves. Nothing is spawned in the world: it is
-- one UMG widget on the viewport, built from the same pieces as the trail panel section. Green: deep enough;
-- amber: between the close and reopen depths; red: thin; grey: not read yet. F10 again hides it; it also goes
-- away after two minutes, and whenever the resort changes (the widget is then simply forgotten, never touched).
local Overlay = {}

local S = {}                  -- widget, dots, world, until_clock
local Patrol

local function valid(o)
    if o == nil then return false end
    local ok, result = pcall(function() return o:IsValid() end)
    return ok and result == true
end

function Overlay.active() return S.widget ~= nil end

-- The widget is referenced only from Lua, which doesn't keep a UObject alive: the engine's garbage collector
-- (about once a minute) freed it under the dots and the game crashed. With the C++ mod (PatrolCore) the widget is
-- put in the root set while it is shown, so the collector leaves it and its dots alone.
local function keep(address, on)
    if address and type(PatrolCoreRoot) == 'function' then pcall(PatrolCoreRoot, address, on and 1 or 0) end
end

-- Drop everything without calling into the widget (the world it lived in may be gone). A rooted widget can't
-- have been freed, so it is only let go of.
function Overlay.forget()
    local rooted = S.rooted
    S = {}
    keep(rooted, false)
end

function Overlay.hide()
    local w, rooted = S.widget, S.rooted
    S = {}
    if valid(w) then pcall(function() w:RemoveFromParent() end) end
    keep(rooted, false)
end

local function color_of(st, cfg)
    if not st.total then return {R = 0.5, G = 0.5, B = 0.5, A = 1} end
    if st.total < cfg.thin_close_cm then return {R = 1, G = 0.1, B = 0.1, A = 1} end
    if st.total < cfg.thin_open_cm then return {R = 1, G = 0.75, B = 0.1, A = 1} end
    return {R = 0.1, G = 0.9, B = 0.2, A = 1}
end

-- A fixed pool of dots is built before the widget goes on the screen; afterwards dots are only moved, coloured,
-- shown and hidden, never added (adding children to a widget that is already on the screen crashed the game).
-- Every dot on the screen costs two calls into the game per step (where is it, move it), so the pool is kept small
-- and a step stops projecting once it has used STEP_MS; dots not reached keep their last place for a step.
local POOL = 80
local SCAN = 16
local STEP_MS = 1.5

-- stations: {id, x, y, z, total}; collect() gives the current list again (called every few seconds).
-- Returns the number of stations and a note.
function Overlay.show(world, world_address, stations, cfg, collect)
    Overlay.hide()
    if not valid(world) then return 0, 'no world' end
    local ok_h, helpers = pcall(require, 'UEHelpers')
    local pc = ok_h and helpers.GetPlayerController and helpers.GetPlayerController() or nil
    if not valid(pc) then return 0, 'no player controller' end
    local lib = StaticFindObject('/Script/UMG.Default__WidgetBlueprintLibrary')
    local layout = StaticFindObject('/Script/UMG.Default__WidgetLayoutLibrary')
    local user_class = StaticFindObject('/Script/UMG.UserWidget')
    if not (valid(lib) and valid(layout) and valid(user_class)) then return 0, 'UMG classes not found' end
    local widget = lib:Create(world, user_class, pc)
    if not valid(widget) then return 0, 'could not create a widget' end
    local rooted = type(PatrolCoreRoot) == 'function' and widget:GetAddress() or nil
    keep(rooted, true)
    local ok, failure = pcall(function()
        local tree = widget.WidgetTree
        if not valid(tree) then error('the widget has no widget tree') end
        local canvas = StaticConstructObject(StaticFindObject('/Script/UMG.CanvasPanel'), tree)
        tree.RootWidget = canvas
        local dots = {}
        for i = 1, POOL do
            local button = StaticConstructObject(StaticFindObject('/Script/UMG.Button'), tree)
            button:SetBackgroundColor({R = 0.5, G = 0.5, B = 0.5, A = 1})
            local slot = canvas:AddChildToCanvas(button)
            slot:SetSize({X = 14, Y = 14})
            slot:SetAutoSize(false)
            button:SetVisibility(1)
            dots[i] = {button = button, slot = slot, on = false}
        end
        S = {widget = widget, rooted = rooted, dots = dots, stations = stations, world = world_address, pc = pc, layout = layout,
             cfg = cfg, collect = collect, until_clock = os.clock() + 120, next_sync = os.clock() + 4}
        pcall(function() widget:SetVisibility(3) end)
        widget:AddToViewport(60)
    end)
    if not ok then
        pcall(function() widget:RemoveFromParent() end)
        keep(rooted, false)
        S = {}
        return 0, tostring(failure)
    end
    return #stations
end

local stage = ''
local function step()
    stage = 'start'
    if not S.widget then return end
    if not Patrol.clock or S.world ~= Patrol.world or os.clock() > S.until_clock then
        if S.world == Patrol.world and Patrol.clock then Overlay.hide() else Overlay.forget() end
        return
    end
    if not (valid(S.widget) and valid(S.pc)) then Overlay.forget(); return end
    if S.collect and os.clock() >= S.next_sync then
        stage = 'collect'
        S.next_sync = os.clock() + 4
        S.stations = S.collect()
        local byid = {}
        for _, st in ipairs(S.stations) do byid[st.id] = st end
        local kept = {}
        for _, st in ipairs(S.visible or {}) do if byid[st.id] then kept[#kept + 1] = byid[st.id] end end
        S.visible = kept
    end
    -- Which stations are on the screen? The dots of the pool go to those. Every step projects the ones already on
    -- the screen plus the next piece of the whole list, so the list is scanned round and round in about two seconds.
    local W, H = 1900, 1060
    pcall(function()
        local vs = S.layout:GetViewportSize(S.pc)
        local sc = S.layout:GetViewportScale(S.pc)
        sc = tonumber(sc) or 1
        if sc <= 0 then sc = 1 end
        if vs and vs.X and vs.X > 0 then W, H = vs.X / sc, vs.Y / sc end
    end)
    local function project(st)
        local ok, x, y = pcall(function()
            local out = {}
            local shown, r2 = S.layout:ProjectWorldLocationToWidgetPosition(S.pc, {X = st.x, Y = st.y, Z = (st.z or 0) + 80}, out, false)
            local pos = type(r2) == 'table' and r2 or out
            if shown == true and pos.X and pos.Y then return pos.X, pos.Y end
            return nil
        end)
        if ok and x and y and x >= 0 and y >= 0 and x <= W and y <= H then return x, y end
        return nil
    end
    local started = os.clock()
    local function over() return (os.clock() - started) * 1000 >= STEP_MS end
    local nowshown, seen = {}, {}
    local previous = S.visible or {}
    -- The dots projected first take turns, so a step that runs out of time still moves all of them over a few
    -- steps; the list keeps its order, so each station stays on the same dot.
    local first, keep = S.first or 1, {}
    for j = 1, #previous do
        local k = (first + j - 2) % #previous + 1
        local st = previous[k]
        if over() then keep[k] = true
        else
            local x, y = project(st)
            if x then st.sx, st.sy = x, y; keep[k] = true end
        end
    end
    for k, st in ipairs(previous) do
        if keep[k] then nowshown[#nowshown + 1] = st; seen[st.id] = true end
    end
    S.first = first + 7
    local list, cursor = S.stations, S.cursor or 1
    local n = #list
    local scan = over() and 0 or math.min(n, SCAN)
    local dbg = {proj = #nowshown + scan, shown = 0, listed = n}
    for _ = 1, scan do
        if cursor > n then cursor = 1 end
        local st = list[cursor]
        cursor = cursor + 1
        if st and not seen[st.id] and #nowshown < POOL and not over() then
            local x, y = project(st)
            if x then st.sx, st.sy = x, y; nowshown[#nowshown + 1] = st; seen[st.id] = true end
        end
    end
    S.cursor = cursor
    S.visible = nowshown
    dbg.shown = #nowshown
    for i, d in ipairs(S.dots) do
        local st = nowshown[i]
        if not st then
            if d.on then pcall(function() d.button:SetVisibility(1) end); d.on = false end
        else
            local ok = pcall(function()
                if d.total ~= st.total or d.id ~= st.id then
                    d.total, d.id = st.total, st.id
                    d.button:SetBackgroundColor(color_of(st, S.cfg))
                end
                if d.id ~= d.placed or math.abs((d.px or -99) - st.sx) >= 1 or math.abs((d.py or -99) - st.sy) >= 1 then
                    d.slot:SetPosition({X = st.sx - 7, Y = st.sy - 7})
                    d.px, d.py, d.placed = st.sx, st.sy, st.id
                end
                if not d.on then d.button:SetVisibility(3); d.on = true end
            end)
            if not ok then Overlay.hide(); return end
        end
    end
    if os.clock() >= (S.next_log or 0) then
        S.next_log = os.clock() + 10
        Patrol.log(string.format('snow dots: %d stations, %d on screen (%.0f x %.0f)', dbg.listed, dbg.shown, W, H))
    end
end

function Overlay.install(patrol)
    Patrol = patrol
    if type(LoopInGameThreadAfterFrames) ~= 'function' then return end
    LoopInGameThreadAfterFrames(3, function()
        local ok, failure = pcall(step)
        if not ok then Overlay.forget(); Patrol.log('snow dots: ' .. tostring(failure) .. ' (at ' .. stage .. ')') end
    end)
end

return Overlay
