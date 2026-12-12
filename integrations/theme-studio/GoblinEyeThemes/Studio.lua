-- Goblin Eye Theme Studio editor: everything the AI can change, by hand.
-- Edits apply at once and are saved with the addon; the AI sees them after a
-- /reload and folds them into a revision on its next publish.
local addonName, ns = ...
local schema, theme = ns.schema, ns.theme

local scopeNames = { all = "All windows", menu = "Esc menu", spellbook = "Spellbook", bags = "Bags",
    character = "Character", talents = "Talents", quests = "Quest log", map = "Map", bank = "Bank",
    auction = "Auction house", vendor = "Vendor", mail = "Mail", trade = "Trade", professions = "Professions",
    settings = "Settings", friends = "Friends", guild = "Guild", loot = "Loot", trainer = "Trainer", chat = "WoW AI chat" }
local fieldNames = { enabled = "Styled", native = "Blizzard's art", material = "Material", surface = "Surface",
    opacity = "Surface opacity", trim = "Trim", border = "Trim width", accent = "Glow color", glow = "Glow",
    ink = "Title color", titleSize = "Title size", titleFont = "Title font",
    shape = "Shape", anchor = "Anchor", x = "Offset X", y = "Offset Y", width = "Width", height = "Height",
    thickness = "Line width", color = "Color", angle = "Angle", pulseSeconds = "Pulse (s)", asset = "Artwork" }
local choiceNames = {
    native = { replace = "Hide it", tint = "Recolor it", keep = "Keep it" },
    titleFont = { native = "Blizzard's", serif = "Serif", sans = "Sans", display = "Display" },
    shape = { rectangle = "Rectangle", line = "Line", ring = "Ring", diamond = "Diamond", art = "Artwork" },
}
-- Field order in the editor: the look first, then the title.
local lookFields = { "enabled", "native", "material", "surface", "opacity", "trim", "border", "accent", "glow",
    "ink", "titleSize", "titleFont" }
local steps = { opacity = 0.05, glow = 0.05, pulseSeconds = 0.25 }
-- Windows the editor can open for a live look; each is an ordinary UI toggle.
local openers = {
    menu = function() ShowUIPanel(GameMenuFrame) end,
    bags = function() ToggleAllBags() end,
    spellbook = function() PlayerSpellsUtil.ToggleSpellBookFrame() end,
    talents = function() PlayerSpellsUtil.ToggleClassTalentOrSpecFrame() end,
    character = function() ToggleCharacter("PaperDollFrame") end,
    map = function() ToggleWorldMap() end,
    friends = function() ToggleFriendsFrame() end,
}

local view = { scope = "menu", layer = 1, past = 1 }
local frame, content
local refreshers, refreshing = {}, false
ns.ui = { fields = {}, locks = {}, layer = {}, dials = {} }

local function shownScope() return view.scope == "all" and schema.scopes[1] or view.scope end
local function style() return ns.Style(shownScope()) end
local function refreshAll()
    if not frame or not frame:IsShown() then return end
    refreshing = true
    for _, fn in ipairs(refreshers) do fn() end
    refreshing = false
end
local function hex(r, g, b)
    local function byte(v) return math.floor(math.max(0, math.min(1, v)) * 255 + 0.5) end
    return ("#%02X%02X%02X"):format(byte(r), byte(g), byte(b))
end
local function tooltip(widget, title, body)
    widget:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(title)
        if body then GameTooltip:AddLine(body, 1, 1, 1, true) end
        GameTooltip:Show()
    end)
    widget:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

-- Layout ---------------------------------------------------------------------

local y = 0
local function row(height)
    local top = y
    y = y - (height or 26)
    return top
end
local function label(parent, template, text, ...)
    local fs = parent:CreateFontString(nil, "OVERLAY", template or "GameFontHighlightSmall")
    fs:SetPoint(...)
    fs:SetJustifyH("LEFT")
    fs:SetText(text or "")
    return fs
end
local function button(parent, text, width, x, top, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(width, 20)
    b:SetPoint("TOPLEFT", x, top - 3)
    b:SetText(text)
    b:SetScript("OnClick", onClick)
    return b
end
local function heading(text)
    local top = row(28)
    label(content, "GameFontNormal", text, "TOPLEFT", 12, top - 10)
end

-- Controls -------------------------------------------------------------------
-- Each builder takes the row top, a getter and a setter, and returns its own
-- refresh function plus the widgets it made.

local function checkControl(top, get, set)
    local box = CreateFrame("CheckButton", nil, content, "UICheckButtonTemplate")
    box:SetSize(22, 22)
    box:SetPoint("TOPLEFT", 126, top - 2)
    box:SetScript("OnClick", function(self) set(self:GetChecked() and true or false) end)
    return function() box:SetChecked(get() == true) end, { check = box }
end

local function choiceControl(top, get, set, values, names)
    local b = CreateFrame("Button", nil, content, "UIPanelButtonTemplate")
    b:SetSize(150, 20)
    b:SetPoint("TOPLEFT", 126, top - 3)
    b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    local function list() return type(values) == "function" and values() or values end
    local function step(by)
        local options, current = list(), get()
        local index = 1
        for i, v in ipairs(options) do if v == current then index = i end end
        local nextValue = options[(index - 1 + by) % #options + 1]
        if nextValue ~= nil then set(nextValue) end
    end
    b:SetScript("OnClick", function(self, mouse)
        if mouse == "RightButton" then step(-1); return end
        -- A menu of every value where the client has one; otherwise the next value.
        local menu = MenuUtil and MenuUtil.CreateContextMenu and pcall(MenuUtil.CreateContextMenu, self, function(_, root)
            for _, v in ipairs(list()) do
                root:CreateRadio(names and names[v] or tostring(v), function() return get() == v end, function() set(v) end)
            end
        end)
        if not menu then step(1) end
    end)
    tooltip(b, "Choose", "Click for the list. Right-click steps back.")
    return function()
        local v = get()
        b:SetText(names and names[v] or tostring(v))
    end, { choice = b }
end

local function numberControl(top, get, set, low, high, step)
    local slider = CreateFrame("Slider", nil, content)
    slider:SetOrientation("HORIZONTAL")
    slider:SetSize(140, 16)
    slider:SetPoint("TOPLEFT", 126, top - 5)
    slider:SetMinMaxValues(low, high)
    slider:SetValueStep(step)
    if slider.SetObeyStepOnDrag then slider:SetObeyStepOnDrag(true) end
    local track = slider:CreateTexture(nil, "BACKGROUND")
    track:SetColorTexture(1, 1, 1, 0.18)
    track:SetPoint("LEFT")
    track:SetPoint("RIGHT")
    track:SetHeight(4)
    slider:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")
    slider:EnableMouseWheel(true)
    slider:SetScript("OnMouseWheel", function(self, delta)
        set(math.max(low, math.min(high, (get() or low) + delta * step)))
    end)
    slider:SetScript("OnValueChanged", function(_, value)
        if refreshing then return end
        set(math.floor((value - low) / step + 0.5) * step + low)
    end)
    local box = CreateFrame("EditBox", nil, content, "InputBoxTemplate")
    box:SetSize(52, 20)
    box:SetPoint("TOPLEFT", 276, top - 3)
    box:SetAutoFocus(false)
    box:SetScript("OnEnterPressed", function(self)
        local n = tonumber(self:GetText())
        self:ClearFocus()
        if n then set(math.max(low, math.min(high, n))) else refreshAll() end
    end)
    box:SetScript("OnEscapePressed", function(self) self:ClearFocus(); refreshAll() end)
    return function()
        local v = get() or low
        slider:SetValue(v)
        box:SetText(("%g"):format(math.floor(v * 1000 + 0.5) / 1000))
    end, { slider = slider, edit = box }
end

local function colorControl(top, get, set)
    local swatch = CreateFrame("Button", nil, content)
    swatch:SetSize(20, 20)
    swatch:SetPoint("TOPLEFT", 128, top - 3)
    local edge = swatch:CreateTexture(nil, "BACKGROUND")
    edge:SetAllPoints()
    edge:SetColorTexture(0.8, 0.8, 0.8, 1)
    local fill = swatch:CreateTexture(nil, "ARTWORK")
    fill:SetPoint("TOPLEFT", 1, -1)
    fill:SetPoint("BOTTOMRIGHT", -1, 1)
    swatch:SetScript("OnClick", function()
        local before = get()
        local r, g, b = ns.RGB(before)
        if not (ColorPickerFrame and ColorPickerFrame.SetupColorPickerAndShow) then return end
        ColorPickerFrame:SetupColorPickerAndShow({ r = r, g = g, b = b, hasOpacity = false,
            swatchFunc = function() set(hex(ColorPickerFrame:GetColorRGB())) end,
            cancelFunc = function() set(before) end })
    end)
    tooltip(swatch, "Pick a color", "Or type a hex color such as #9867D2.")
    local box = CreateFrame("EditBox", nil, content, "InputBoxTemplate")
    box:SetSize(72, 20)
    box:SetPoint("TOPLEFT", 160, top - 3)
    box:SetAutoFocus(false)
    box:SetScript("OnEnterPressed", function(self)
        local text = self:GetText():upper():gsub("^%s+", ""):gsub("%s+$", "")
        if not text:find("^#") then text = "#" .. text end
        self:ClearFocus()
        if text:match("^#%x%x%x%x%x%x$") then set(text) else refreshAll() end
    end)
    box:SetScript("OnEscapePressed", function(self) self:ClearFocus(); refreshAll() end)
    return function()
        local v = get()
        fill:SetColorTexture(ns.RGB(v))
        box:SetText(v or "")
    end, { swatch = swatch, edit = box }
end

local function control(kind, top, get, set, spec, field)
    if kind == "boolean" then return checkControl(top, get, set) end
    if kind == "color" then return colorControl(top, get, set) end
    if kind == "number" then return numberControl(top, get, set, spec.min, spec.max, steps[field] or 1) end
    if kind == "asset" then return choiceControl(top, get, set, ns.Assets) end
    return choiceControl(top, get, set, spec.values, choiceNames[field])
end

-- A look field: its control, a gold dot when it carries your edit, and an AI lock.
local function fieldRow(field)
    local top = row()
    label(content, nil, fieldNames[field] or field, "TOPLEFT", 16, top - 7):SetWidth(108)
    local dot = label(content, "GameFontNormal", "•", "TOPLEFT", 6, top - 6)
    local get = function() return style()[field] end
    local set = function(v) ns.Set(view.scope, field, v); refreshAll() end
    local refreshControl, widgets = control(schema.spec[field].kind, top, get, set, schema.spec[field], field)
    local lock = CreateFrame("CheckButton", nil, content, "UICheckButtonTemplate")
    lock:SetSize(20, 20)
    lock:SetPoint("TOPLEFT", 336, top - 3)
    lock:SetScript("OnClick", function(self) ns.SetLock(view.scope, field, self:GetChecked() and true or false); refreshAll() end)
    tooltip(lock, "AI lock", "The AI won't change this. Your own edits still apply.")
    ns.ui.fields[field], ns.ui.locks[field] = widgets, lock
    refreshers[#refreshers + 1] = function()
        refreshControl()
        dot:SetShown(ns.Tweaked(shownScope(), field))
        lock:SetChecked(ns.Locked(shownScope(), field))
    end
end

-- Layers ---------------------------------------------------------------------

local function layers() return style().layers or {} end
-- New artwork layers start with the first texture shipped with the addon.
local function firstArt()
    for _, id in ipairs(ns.Assets()) do
        local file = ns.Asset(id)
        if type(file) == "string" and file:find("AddOns", 1, true) then return id end
    end
    return "solid"
end
local function editLayers(fn)
    local list = ns.Copy(layers())
    if fn(list) == false then return end
    view.layer = math.max(1, math.min(view.layer, #list))
    ns.Set(view.scope, "layers", list)
    refreshAll()
end
local function layerRow(field)
    local spec, d = schema.layerSpec[field], schema.layerDefaults
    local top = row()
    label(content, nil, fieldNames[field] or field, "TOPLEFT", 16, top - 7):SetWidth(108)
    local get = function()
        local l = layers()[view.layer]
        if not l then return d[field] end
        if l[field] == nil then return field == "asset" and firstArt() or d[field] end
        return l[field]
    end
    local set = function(v)
        editLayers(function(list)
            local l = list[view.layer]
            if not l then return false end
            l[field] = v
            if field == "shape" and v == "art" and not l.asset then l.asset = firstArt() end
        end)
    end
    local refreshControl, widgets = control(spec.kind, top, get, set, spec, field)
    ns.ui.layer[field] = widgets
    refreshers[#refreshers + 1] = refreshControl
end

-- The window -----------------------------------------------------------------

local function build()
    frame = CreateFrame("Frame", "GoblinEyeThemeStudio", UIParent)
    frame:SetSize(384, 620)
    frame:SetPoint("RIGHT", UIParent, "RIGHT", -40, 0)
    frame:SetFrameStrata("FULLSCREEN_DIALOG")
    frame:SetClampedToScreen(true)
    frame:EnableMouse(true)
    frame:SetMovable(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", function(self) self:StartMoving() end)
    frame:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
    local bg = frame:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.04, 0.07, 0.96)
    local line = frame:CreateTexture(nil, "BORDER")
    line:SetPoint("TOPLEFT", 0, -30)
    line:SetPoint("TOPRIGHT", 0, -30)
    line:SetHeight(1)
    line:SetColorTexture(0.69, 0.51, 0.86, 0.8)
    label(frame, "GameFontNormalLarge", "Goblin Eye Theme Studio", "TOPLEFT", 12, -8)
    local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", 2, 2)
    if UISpecialFrames then table.insert(UISpecialFrames, "GoblinEyeThemeStudio") end

    local scroll = CreateFrame("ScrollFrame", nil, frame)
    scroll:SetPoint("TOPLEFT", 0, -34)
    scroll:SetPoint("BOTTOMRIGHT", -6, 8)
    content = CreateFrame("Frame", nil, scroll)
    content:SetSize(370, 10)
    scroll:SetScrollChild(content)
    scroll:EnableMouseWheel(true)
    scroll:SetScript("OnMouseWheel", function(self, delta)
        local most = math.max(0, content:GetHeight() - self:GetHeight())
        self:SetVerticalScroll(math.max(0, math.min(most, self:GetVerticalScroll() - delta * 40)))
    end)

    -- Status and window choice.
    local top = row(34)
    local status = label(content, nil, "", "TOPLEFT", 12, top - 4)
    status:SetWidth(350)
    refreshers[#refreshers + 1] = function()
        local n = ns.Pending()
        status:SetText(("Revision %d · %s\n%s"):format(theme.revision, theme.label,
            n == 0 and "No edits of yours on top." or ("%d edit%s of yours on top. The AI folds them in after a /reload."):format(n, n == 1 and "" or "s")))
    end
    top = row()
    label(content, nil, "Window", "TOPLEFT", 16, top - 7)
    local scopes = { "all" }
    for _, s in ipairs(schema.scopes) do scopes[#scopes + 1] = s end
    local refreshScope, scopeWidgets = choiceControl(top, function() return view.scope end,
        function(v) view.scope = v; view.layer = 1; refreshAll() end, scopes, scopeNames)
    ns.ui.scope = scopeWidgets.choice
    refreshers[#refreshers + 1] = refreshScope
    local open = button(content, "Open", 52, 282, top, function()
        local opener = openers[shownScope()]
        if opener and not InCombatLockdown() and not pcall(opener) then print("Goblin Eye: that window can't be opened from here.") end
    end)
    tooltip(open, "Open this window", "Shows it so you can watch your edits land.")
    refreshers[#refreshers + 1] = function() open:SetShown(openers[shownScope()] ~= nil) end
    top = row()
    ns.ui.resetWindow = button(content, "Reset window", 110, 16, top, function() ns.Reset(view.scope); refreshAll() end)
    tooltip(ns.ui.resetWindow, "Reset window", "Drops your edits on this window. The published theme shows.")
    ns.ui.resetAll = button(content, "Reset all", 90, 132, top, function() ns.Reset("all"); refreshAll() end)
    tooltip(ns.ui.resetAll, "Reset all", "Drops every edit of yours, on every window.")
    local scopeNote = label(content, nil, "", "TOPLEFT", 232, top - 7)
    refreshers[#refreshers + 1] = function() scopeNote:SetText(view.scope == "all" and "Edits every window." or "") end

    heading("Look")
    for _, field in ipairs(lookFields) do fieldRow(field) end

    heading("Ornament layers")
    top = row()
    local layerText = label(content, nil, "", "TOPLEFT", 16, top - 7)
    ns.ui.prevLayer = button(content, "<", 24, 150, top, function() view.layer = math.max(1, view.layer - 1); refreshAll() end)
    ns.ui.nextLayer = button(content, ">", 24, 176, top, function() view.layer = math.min(#layers(), view.layer + 1); refreshAll() end)
    ns.ui.addLayer = button(content, "Add", 52, 206, top, function()
        editLayers(function(list)
            if #list >= schema.spec.layers.max then return false end
            local source = list[view.layer]
            list[#list + 1] = ns.Copy(source or { shape = schema.layerDefaults.shape, anchor = schema.layerDefaults.anchor,
                width = schema.layerDefaults.width, height = schema.layerDefaults.height, color = schema.layerDefaults.color })
            view.layer = #list
        end)
    end)
    tooltip(ns.ui.addLayer, "Add a layer", "Copies the layer you are on, or starts a new rectangle.")
    ns.ui.removeLayer = button(content, "Remove", 66, 260, top, function()
        editLayers(function(list)
            if not list[view.layer] then return false end
            table.remove(list, view.layer)
        end)
    end)
    refreshers[#refreshers + 1] = function()
        local n = #layers()
        view.layer = math.max(1, math.min(view.layer, n))
        layerText:SetText(n == 0 and "No layers yet" or ("Layer %d of %d"):format(view.layer, n))
    end
    for _, field in ipairs(schema.layerFields) do layerRow(field) end

    heading("Dials")
    local dials = {}
    for id in pairs(theme.dials) do dials[#dials + 1] = id end
    table.sort(dials)
    if #dials == 0 then
        top = row()
        label(content, nil, "No dials yet. Ask the AI for one, like \"a ritual dial\".", "TOPLEFT", 16, top - 7)
    end
    for _, id in ipairs(dials) do
        top = row()
        label(content, nil, id, "TOPLEFT", 16, top - 7):SetWidth(108)
        local refreshDial, widgets = numberControl(top, function() return ns.DialPosition(id) or 0 end,
            function(v) ns.Turn(id, v); refreshAll() end, 0, 1, 0.05)
        ns.ui.dials[id] = widgets
        refreshers[#refreshers + 1] = refreshDial
    end

    heading("History")
    top = row()
    local pastText = label(content, nil, "", "TOPLEFT", 16, top - 7)
    pastText:SetWidth(200)
    ns.ui.nextPast = button(content, "<", 24, 222, top, function() view.past = math.min(#theme.past, view.past + 1); refreshAll() end)
    ns.ui.prevPast = button(content, ">", 24, 248, top, function() view.past = math.max(1, view.past - 1); refreshAll() end)
    top = row()
    ns.ui.restore = button(content, "Restore this window", 150, 16, top, function()
        local past = theme.past[view.past]
        if past then ns.Restore(past.revision, view.scope); refreshAll() end
    end)
    tooltip(ns.ui.restore, "Restore", "Brings back this window's look from the revision shown above, as your edit.")
    refreshers[#refreshers + 1] = function()
        local past = theme.past[view.past]
        pastText:SetText(past and ("Revision %d · %s"):format(past.revision, tostring(past.label)) or "No earlier revisions yet")
        ns.ui.restore:SetEnabled(past ~= nil)
    end

    top = row(64)
    local note = label(content, nil, "Edits apply right away and are saved with the addon. After a /reload the AI can see them, and its next theme keeps them as their own revision, so either of you can undo the other. A gold dot marks your edits; a ticked box on the right locks that setting from the AI.",
        "TOPLEFT", 12, top - 6)
    note:SetWidth(350)
    content:SetHeight(-y + 10)
    frame:SetScript("OnShow", refreshAll)
end

function ns.ShowStudio()
    if not frame then build() end
    frame:Show()
    refreshAll()
end
function ns.ToggleStudio()
    if frame and frame:IsShown() then frame:Hide() else ns.ShowStudio() end
end
-- Keep the editor in step when something else changes the theme.
ns.OnChange = function() if not refreshing then refreshAll() end end

-- Options → AddOns entry, with a way into the editor.
local function registerOptions()
    if not (Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory) then return end
    local panel = CreateFrame("Frame")
    label(panel, "GameFontNormalLarge", "Goblin Eye Theme Studio", "TOPLEFT", 16, -16)
    local text = label(panel, nil, "Restyle WoW's windows by hand, or ask Goblin Eye's AI chat for a theme. Both work on the same theme: your edits sit on top until the AI folds them into a revision. Type /getheme to open the editor, /getheme status for what loaded, or /getheme reset to drop your edits.",
        "TOPLEFT", 16, -48)
    text:SetWidth(560)
    button(panel, "Open Theme Studio", 170, 16, -100, function()
        if SettingsPanel and SettingsPanel:IsShown() then HideUIPanel(SettingsPanel) end
        ns.ShowStudio()
    end)
    local category = Settings.RegisterCanvasLayoutCategory(panel, "Goblin Eye Theme Studio")
    Settings.RegisterAddOnCategory(category)
end
pcall(registerOptions)
