-- The "Ski patrol" section in the game's trail panel (TrailEditWidget): why
-- a run is closed and when the patrol expects to reopen it, plus one switch per
-- condition (avalanche, blizzard, thin snow, grooming, cold) that says whether the patrol may
-- close this run for it. All off until you switch them on. There is no extra open/close
-- button: the game's own Open/Closed switch is the one to use.
--
-- Built the way the Better Trails mod builds its section in the same panel,
-- which works on this game build: UMG widgets made with StaticConstructObject
-- in the panel's own WidgetTree, clicks read by polling the button every frame.
-- Every object is checked before use, because a method call on a dead object
-- crashes the game instead of raising a Lua error.
local Panel = {}

local C = {
    text = {R = 1, G = 1, B = 1, A = 1},
    dim = {R = 0.62, G = 0.68, B = 0.75, A = 1},
    closed = {R = 0.98, G = 0.55, B = 0.35, A = 1},
    open = {R = 0.45, G = 0.85, B = 0.50, A = 1},
    you = {R = 0.98, G = 0.80, B = 0.35, A = 1},
    button = {R = 0.16, G = 0.18, B = 0.22, A = 1},
    on = {R = 0.10, G = 0.32, B = 0.62, A = 1},
}
local TONE = {closed = C.closed, open = C.open, you = C.you, info = C.dim}
local SIZE = {title = 14, note = 11, button = 12}

local P = {}           -- panel state: owner, root, note, button, ...
Panel.P = P
local frame = 0

local function valid(o)
    if o == nil then return false end
    local ok, result = pcall(function() return o:IsValid() end)
    return ok and result == true
end

local function new_widget(tree, class_name)
    return StaticConstructObject(StaticFindObject('/Script/UMG.' .. class_name), tree)
end

local function new_text(tree, s, size, color, bold)
    local t = new_widget(tree, 'TextBlock')
    t:SetText(FText(s))
    local copied = valid(P.font_source) and pcall(function() t:SetFont(P.font_source.Font) end)
    local font = t.Font                  -- edit the font in place: a partial struct table crashes
    font.Size = size
    if not copied then font.TypefaceFontName = FName(bold and 'Bold' or 'Regular') end
    t:SetFont(font)
    t:SetColorAndOpacity({SpecifiedColor = color, ColorUseRule = 0})
    return t
end

local function class_name(o)
    local ok, name = pcall(function() return o:GetClass():GetFName():ToString() end)
    return ok and name or ''
end

-- Puts our section right under the game's Open/Closed switch: walk up from
-- its label to the first VerticalBox and insert after that row. Otherwise at
-- the end of the Edit tab.
local function place(w, root)
    local slot
    pcall(function()
        local child = w.OpenClosedToggleLabel
        for _ = 1, 6 do
            if not valid(child) then return end
            local parent = child:GetParent()
            if not valid(parent) then return end
            if class_name(parent) == 'VerticalBox' then
                local at = parent:GetChildIndex(child)
                if at >= 0 then slot = parent:InsertChildAt(at + 1, root) end
                return
            end
            child = parent
        end
    end)
    if not slot then
        local box = w.EditTabContent
        if valid(box) then slot = box:AddChild(root) end
    end
    if slot then pcall(function() slot:SetPadding({Left = 0, Top = 6, Right = 0, Bottom = 6}) end) end
    return slot ~= nil
end

local function inject(w)
    local tree = w.WidgetTree
    if not (valid(tree) and valid(w.EditTabContent)) then return false end
    P.font_source = nil
    for _, k in ipairs({'OpenClosedToggleLabel', 'GroomNowLabel', 'LengthLabel'}) do
        if not P.font_source then pcall(function() if valid(w[k]) then P.font_source = w[k] end end) end
    end
    local root = new_widget(tree, 'VerticalBox')
    local title = new_text(tree, 'Ski patrol', SIZE.title, C.text, true)
    root:AddChildToVerticalBox(title):SetPadding({Left = 2, Top = 0, Right = 2, Bottom = 2})
    local note = new_text(tree, '', SIZE.note, C.dim, false)
    note:SetAutoWrapText(true)
    root:AddChildToVerticalBox(note):SetPadding({Left = 2, Top = 0, Right = 2, Bottom = 3})

    -- One switch per condition, two to a row. Collapsed until the panel shows a single known run.
    local box = new_widget(tree, 'VerticalBox')
    root:AddChildToVerticalBox(box)
    local heading = new_text(tree, 'Close this run automatically for:', SIZE.note, C.dim, true)
    box:AddChildToVerticalBox(heading):SetPadding({Left = 2, Top = 2, Right = 2, Bottom = 2})
    P.toggles = {}
    local row
    for i, reason in ipairs(Panel.Patrol.reasons) do
        if i % 2 == 1 then
            row = new_widget(tree, 'HorizontalBox')
            box:AddChildToVerticalBox(row):SetPadding({Left = 0, Top = 0, Right = 0, Bottom = 3})
        end
        local button = new_widget(tree, 'Button')
        button:SetBackgroundColor(C.button)
        local label = new_text(tree, reason.label .. ': off', SIZE.button, C.text, true)
        label:SetJustification(1)
        button:SetContent(label)
        local slot = row:AddChildToHorizontalBox(button)
        slot:SetPadding({Left = 2, Top = 0, Right = 2, Bottom = 0})
        slot:SetSize({Value = 1, SizeRule = 1})
        P.toggles[#P.toggles + 1] = {id = reason.id, text = reason.label, button = button, label = label, was = false}
    end
    box:SetVisibility(1)

    if not place(w, root) then return false end
    P.owner, P.root, P.note, P.box = w, root, note, box
    P.owner_address = w:GetAddress()
    P.last_failure = nil
    P.name, P.status = nil, nil
    P.shown_text, P.shown_tone, P.shown_key, P.shown_states = nil, nil, nil, nil
    pcall(Panel.refresh)
    Panel.Patrol.log('added a "Ski patrol" section to the trail panel')
    return true
end

local function trail_name(w)
    local name
    pcall(function() name = w.TrailNameLabel:GetText():ToString() end)
    return name
end

-- Brings the text and the button up to date with the patrol.
function Panel.refresh()
    local w = P.owner
    if not valid(w) or not valid(P.note) then return end
    local name = trail_name(w)
    P.name = name
    -- When the panel moves to another run its switches wait a few frames before they are shown, so they never
    -- show the previous run's settings while the game is still changing the panel over.
    if name ~= P.last_name then P.last_name = name; P.settle = frame + 3 end
    -- The game's own status line ("Closed: not enough snow", ...).
    local game_status
    pcall(function() game_status = w.TrailStatusLabel:GetText():ToString() end)
    local status = Panel.Patrol.panel_status(name, game_status)
    P.status = status
    local text = status.text
    if text ~= P.shown_text or status.tone ~= P.shown_tone then
        P.shown_text, P.shown_tone = text, status.tone
        P.note:SetText(FText(text))
        P.note:SetColorAndOpacity({SpecifiedColor = TONE[status.tone] or C.dim, ColorUseRule = 0})
    end
    -- The switches: only for a single known run, and not while the panel is changing over.
    if frame < (P.settle or 0) then
        P.box:SetVisibility(1)
        P.shown_states = nil
        return
    end
    local states = {}
    for _, t in ipairs(P.toggles) do states[#states + 1] = (status.allowed and status.allowed[t.id]) and '1' or '0' end
    states = (status.key or '') .. ':' .. table.concat(states)
    if states ~= P.shown_states then
        P.shown_states = states
        P.box:SetVisibility(status.key and 0 or 1)       -- 0 Visible, 1 Collapsed
        for _, t in ipairs(P.toggles) do
            local on = status.allowed and status.allowed[t.id]
            t.label:SetText(FText(t.text .. (on and ': on' or ': off')))
            t.button:SetBackgroundColor(on and C.on or C.button)
        end
    end
end

local function shown(w)
    if not valid(w) then return false end
    local ok, visible = pcall(function() return w:IsVisible() end)
    return ok and visible == true
end

local function click(toggle)
    local status = P.status
    if not status or not status.key or frame < (P.settle or 0) then return end
    local now_on = status.allowed and status.allowed[toggle.id]
    if Panel.Patrol.set_allowed(status.key, toggle.id, not now_on) then Panel.refresh() end
end

-- The panel widgets of the current resort, found on the game thread (no new-object callback: those can
-- fire on a loading thread while Lua runs here). Panels of the same resort come first.
local function candidates()
    local list = {}
    local ok_find, found = pcall(FindAllOf, 'TrailEditWidget')
    if not ok_find then return list end
    local world = Panel.Patrol.world
    for _, o in ipairs(found or {}) do
        local ok, info = pcall(function()
            if not valid(o) or o:GetFullName():find('Default__', 1, true) then return nil end
            local same = false
            local w = o:GetWorld()
            if valid(w) and world then same = w:GetAddress() == world end
            local visible = false
            pcall(function() visible = o:IsVisible() == true end)
            return {object = o, address = o:GetAddress(), same = same, shown = visible}
        end)
        if ok and info then list[#list + 1] = info end
    end
    table.sort(list, function(a, b) return a.same and not b.same end)
    return list
end

-- Every frame: a click lasts one frame. Cheap while the panel is closed. Nothing here touches a game
-- object while there is no running resort (main menu, loading): a widget of the previous resort may be gone.
function Panel.poll()
    frame = frame + 1
    if not Panel.Patrol.clock then
        P.away = true
        return
    end
    if P.away then
        -- Back in a resort: the panel in use belonged to the old one and may be gone; don't touch it. A panel that
        -- is still alive and still holds our section is recognised again by its address (see `sections`).
        P.away = false
        P.owner, P.toggles, P.owner_address = nil, {}, nil
    end
    local w = P.owner
    if not P.sections then P.sections = {} end
    local active = valid(w) and shown(w)
    if active and frame % 20 == 0 and Panel.Patrol.world then
        -- A panel of the previous resort can stay alive and "visible" in memory after a reload. If the one
        -- in use does not belong to the running resort, let go of it so the search below finds the new one.
        local same = false
        pcall(function()
            local ww = w:GetWorld()
            same = valid(ww) and ww:GetAddress() == Panel.Patrol.world
        end)
        if not same then
            P.owner, active = nil, false
            for _, t in ipairs(P.toggles or {}) do t.was = false end
        end
    end
    if not active and P.owner ~= nil then
        -- The panel was just closed (or is being torn down by the game). Let go of it and leave every panel
        -- object alone for a couple of seconds: calling into a widget the game is destroying can crash.
        P.owner = nil
        P.quiet_until = frame + 10     -- the probe showed one panel widget, reused for every run: a short wait is enough
        for _, t in ipairs(P.toggles or {}) do t.was = false end
        w = nil
    end
    if not active then
        -- There is no panel in use. A panel of the previous resort can stay in memory for a while, so every
        -- little while look for the panel that is on screen now and use that one.
        if frame % 5 == 0 and frame >= (P.quiet_until or 0) then
            for _, c in ipairs(candidates()) do
                if c.shown then     -- only a panel that is open: a hidden one would be found and lost again and again
                    if c.address == P.owner_address and valid(P.root) then
                        w = c.object
                        P.owner = w
                        pcall(function() P.box:SetVisibility(1) end)     -- not the previous run's switches
                        P.shown_states, P.last_name = nil, nil
                    else
                        local saved = P.sections[c.address]
                        if saved and valid(saved.root) and valid(saved.note) and valid(saved.box) then
                            P.owner, P.root, P.note, P.box, P.toggles = c.object, saved.root, saved.note, saved.box, saved.toggles
                            P.owner_address, P.name, P.status = c.address, nil, nil
                            pcall(function() P.box:SetVisibility(1) end)     -- not the previous run's switches
                            P.shown_states, P.last_name = nil, nil
                            w = c.object
                        else
                            local ok, injected = pcall(inject, c.object)
                            if ok and injected then
                                P.sections[c.address] = {root = P.root, note = P.note, box = P.box, toggles = P.toggles}
                                w = c.object
                            else
                                local note = tostring(ok and 'the panel is not ready yet' or injected)
                                if note ~= P.last_failure then
                                    P.last_failure = note
                                    Panel.Patrol.log('trail panel: could not add the section (' .. note .. ')')
                                end
                            end
                        end
                    end
                    if valid(w) and shown(w) then break end
                end
            end
        end
        if not (valid(w) and shown(w)) then
            for _, t in ipairs(P.toggles) do t.was = false end
            P.name = nil
            return
        end
    end
    -- The panel shows another run, or the patrol may have changed something.
    if frame % 15 == 0 or frame == P.settle or trail_name(w) ~= P.name then
        local ok, failure = pcall(Panel.refresh)
        if not ok and frame % 600 == 0 then Panel.Patrol.log('trail panel: ' .. tostring(failure)) end
    end
    if not (P.status and P.status.key) then return end
    for _, t in ipairs(P.toggles) do
        if valid(t.button) then
            local pressed = t.button:IsPressed()
            if t.was and not pressed and t.button:IsHovered() then
                t.was = false
                local ok, failure = pcall(click, t)
                if not ok then Panel.Patrol.log('trail panel click: ' .. tostring(failure)) end
                return
            end
            t.was = pressed
        end
    end
end

function Panel.install(Patrol)
    Panel.Patrol = Patrol
    if type(LoopInGameThreadAfterFrames) ~= 'function' or type(StaticConstructObject) ~= 'function' or type(FindAllOf) ~= 'function' then
        error('this UE4SS has no LoopInGameThreadAfterFrames / StaticConstructObject')
    end
    LoopInGameThreadAfterFrames(1, function()
        local ok, failure = pcall(Panel.poll)
        if not ok and frame % 600 == 0 then Patrol.log('trail panel: ' .. tostring(failure)) end
    end)
end

return Panel
