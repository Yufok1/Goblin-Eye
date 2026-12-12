-- Goblin Eye Theme Studio: theme model and renderer.
-- The published theme comes from Goblin Eye (Published.lua). The player's own
-- edits from the in-game editor live in GoblinEyeThemesDB and sit on top of it
-- until the publisher folds them into a revision (theme.adopted marks which).
local addonName, ns = ...
local schema = ns.schema
local unpack = unpack or table.unpack

local theme = type(GoblinEyePublishedTheme) == "table" and GoblinEyePublishedTheme or {}
ns.theme = theme
for _, key in ipairs({ "styles", "locks", "dials", "positions", "past", "assets" }) do
    if type(theme[key]) ~= "table" then theme[key] = {} end
end
theme.revision = tonumber(theme.revision) or 0
theme.label = type(theme.label) == "string" and theme.label or "Original UI"
theme.adopted = tonumber(theme.adopted) or 0

local db
local skins, failures, dirty = {}, {}, {}
local fonts = { serif = STANDARD_TEXT_FONT, sans = UNIT_NAME_FONT, display = DAMAGE_TEXT_FONT }
-- Child frames that carry a window's native backdrop, edges and title plate.
-- They sit above the window's own textures, so they would cover the theme.
local nativeParts = { "Bg", "Background", "Border", "NineSlice", "Header", "TopTileStreaks" }

-- Values ---------------------------------------------------------------------

local function copy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = copy(v) end
    return out
end
local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) == "number" then return math.abs(a - b) < 1e-6 end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function each(scope, fn)
    if scope == "all" then for _, s in ipairs(schema.scopes) do fn(s) end else fn(scope) end
end
ns.Copy = copy

function ns.Asset(id)
    return theme.assets[id] or schema.assets[id]
end
function ns.Assets()
    local ids, seen = {}, {}
    for _, source in ipairs({ schema.assets, theme.assets }) do
        for id in pairs(source) do
            if not seen[id] then seen[id] = true; ids[#ids + 1] = id end
        end
    end
    table.sort(ids)
    return ids
end

-- The published style of a window: defaults, then the current revision.
function ns.Published(scope)
    local out = copy(schema.defaults)
    local style = theme.styles[scope]
    if type(style) == "table" then
        for k, v in pairs(style) do if schema.spec[k] then out[k] = copy(v) end end
    end
    return out
end
-- What the window shows: the published style with the player's edits on top.
function ns.Style(scope)
    local out = ns.Published(scope)
    local edits = db and db.tweaks[scope]
    if edits then
        for k, e in pairs(edits) do if schema.spec[k] then out[k] = copy(e.value) end end
    end
    return out
end
local function publishedLock(scope, field)
    for _, f in ipairs(type(theme.locks[scope]) == "table" and theme.locks[scope] or {}) do
        if f == field then return true end
    end
    return false
end
function ns.Locked(scope, field)
    local e = db and db.locks[scope] and db.locks[scope][field]
    if e then return e.value == true end
    return publishedLock(scope, field)
end
function ns.Tweaked(scope, field)
    return db and db.tweaks[scope] and db.tweaks[scope][field] ~= nil or false
end
function ns.Pending()
    local n = 0
    if not db then return 0 end
    for _, group in ipairs({ db.tweaks, db.locks }) do
        for _, entries in pairs(group) do for _ in pairs(entries) do n = n + 1 end end
    end
    for _ in pairs(db.turns) do n = n + 1 end
    return n
end
function ns.DialPosition(dial)
    local e = db and db.turns[dial]
    if e then return e.value end
    return tonumber(theme.positions[dial])
end

-- Saved edits ----------------------------------------------------------------

-- Drop edits the publisher has already folded into a revision.
local function prune(group)
    for key, entries in pairs(group) do
        if type(entries) ~= "table" then
            group[key] = nil
        else
            for field, e in pairs(entries) do
                if type(e) ~= "table" or type(e.seq) ~= "number" or e.seq <= theme.adopted then entries[field] = nil end
            end
            if not next(entries) then group[key] = nil end
        end
    end
end
function ns.LoadDB()
    if type(GoblinEyeThemesDB) ~= "table" then GoblinEyeThemesDB = {} end
    db = GoblinEyeThemesDB
    for _, key in ipairs({ "tweaks", "locks", "turns" }) do
        if type(db[key]) ~= "table" then db[key] = {} end
    end
    prune(db.tweaks)
    prune(db.locks)
    for dial, e in pairs(db.turns) do
        if type(e) ~= "table" or type(e.seq) ~= "number" or e.seq <= theme.adopted then db.turns[dial] = nil end
    end
    db.seq = math.max(tonumber(db.seq) or 0, theme.adopted)
end
-- Each edit gets the next number, so the publisher can tell which it has seen.
local function record(group, scope, key, value, published)
    group[scope] = group[scope] or {}
    if same(value, published) then
        group[scope][key] = nil
    else
        db.seq = db.seq + 1
        group[scope][key] = { value = copy(value), seq = db.seq }
    end
    if not next(group[scope]) then group[scope] = nil end
end
local function tidy(value)
    if type(value) == "number" then return math.floor(value * 1000 + 0.5) / 1000 end
    return value
end

function ns.Set(scope, field, value)
    if not db or not schema.spec[field] then return end
    value = tidy(value)
    each(scope, function(s) record(db.tweaks, s, field, value, ns.Published(s)[field]) end)
    ns.Refresh(scope)
end
function ns.SetLock(scope, field, locked)
    if not db or not schema.spec[field] then return end
    each(scope, function(s) record(db.locks, s, field, locked == true, publishedLock(s, field)) end)
end
-- Turn a dial the AI defined: every field it drives moves together.
function ns.Turn(dial, value)
    local bindings = db and theme.dials[dial]
    if type(bindings) ~= "table" then return end
    value = tidy(math.max(0, math.min(1, value)))
    for _, b in ipairs(bindings) do
        local v = tidy(b.low + (b.high - b.low) * value)
        each(b.scope, function(s) record(db.tweaks, s, b.field, v, ns.Published(s)[b.field]) end)
    end
    if same(value, tonumber(theme.positions[dial])) then
        db.turns[dial] = nil
    else
        db.seq = db.seq + 1
        db.turns[dial] = { value = value, seq = db.seq }
    end
    ns.Refresh("all")
end
function ns.Reset(scope)
    if not db then return end
    if scope == "all" then
        db.tweaks, db.locks, db.turns = {}, {}, {}
    else
        db.tweaks[scope], db.locks[scope] = nil, nil
    end
    ns.Refresh(scope)
end
-- Copy a window's look from a recent revision.
function ns.Restore(revision, scope)
    local from
    for _, past in ipairs(theme.past) do if past.revision == revision then from = past end end
    if not db or not from then return end
    each(scope, function(s)
        local style = copy(schema.defaults)
        for k, v in pairs(type(from.styles) == "table" and from.styles[s] or {}) do style[k] = v end
        for _, field in ipairs(schema.fields) do
            record(db.tweaks, s, field, style[field], ns.Published(s)[field])
        end
    end)
    ns.Refresh(scope)
end

-- Rendering ------------------------------------------------------------------

local function child(object, key)
    local value = type(object) == "table" and object[key] or nil
    return type(value) == "table" and value or nil
end
local function rgb(hex)
    if type(hex) ~= "string" or not hex:match("^#%x%x%x%x%x%x$") then return 1, 1, 1 end
    return tonumber(hex:sub(2, 3), 16) / 255, tonumber(hex:sub(4, 5), 16) / 255, tonumber(hex:sub(6, 7), 16) / 255
end
ns.RGB = rgb
local function color(region, hex, alpha, flat)
    local r, g, b = rgb(hex)
    if flat then region:SetColorTexture(r, g, b, alpha) else region:SetVertexColor(r, g, b, alpha) end
end
local function isTexture(region)
    return type(region) == "table" and region.GetObjectType and region:GetObjectType() == "Texture"
end

-- The window's background and border textures, and everything drawn by its
-- backdrop child frames, with how they looked before the theme touched them.
local function nativeArt(frame)
    local found, seen = {}, {}
    local function add(region)
        if not isTexture(region) or seen[region] then return end
        seen[region] = true
        local r, g, b, a = region:GetVertexColor()
        found[#found + 1] = { region = region, alpha = region:GetAlpha() or 1,
            desaturated = region.IsDesaturated and region:IsDesaturated() or false, color = { r or 1, g or 1, b or 1, a or 1 } }
    end
    for _, region in ipairs({ frame:GetRegions() }) do
        local level = isTexture(region) and region:GetDrawLayer()
        if level == "BACKGROUND" or level == "BORDER" then add(region) end
    end
    for _, key in ipairs(nativeParts) do
        local part = child(frame, key)
        if isTexture(part) then
            add(part)
        elseif part and part.GetRegions then
            for _, region in ipairs({ part:GetRegions() }) do add(region) end
        end
    end
    return found
end
-- replace hides Blizzard's art so the theme surface shows; tint keeps its
-- shapes, recolored (backgrounds take the surface, edges the trim); keep, or a
-- window that is not styled, gets the original art back.
local function applyNative(skin, style)
    for _, n in ipairs(skin.natives) do
        local region = n.region
        region:SetAlpha(style.enabled and style.native == "replace" and 0 or n.alpha)
        if style.enabled and style.native == "tint" then
            local backdrop = region:GetDrawLayer() == "BACKGROUND"
            region:SetDesaturated(true)
            color(region, backdrop and style.surface or style.trim, backdrop and style.opacity or 1, false)
        else
            region:SetDesaturated(n.desaturated)
            region:SetVertexColor(unpack(n.color))
        end
    end
end

local function makeOutline(frame, outset)
    local set = {}
    for _, edge in ipairs({ "TOP", "BOTTOM", "LEFT", "RIGHT" }) do
        local t = frame:CreateTexture(nil, "OVERLAY", nil, 1)
        if edge == "TOP" or edge == "BOTTOM" then
            local y = edge == "TOP" and outset or -outset
            t:SetPoint(edge .. "LEFT", frame, edge .. "LEFT", -outset, y)
            t:SetPoint(edge .. "RIGHT", frame, edge .. "RIGHT", outset, y)
            t.across = true
        else
            local x = edge == "LEFT" and -outset or outset
            t:SetPoint("TOP" .. edge, frame, "TOP" .. edge, x, outset)
            t:SetPoint("BOTTOM" .. edge, frame, "BOTTOM" .. edge, x, -outset)
        end
        set[#set + 1] = t
    end
    return set
end
local function setOutline(set, hex, width, alpha)
    local shown = width > 0 and alpha > 0
    for _, t in ipairs(set) do
        if shown then
            color(t, hex, alpha, true)
            if t.across then t:SetHeight(width) else t:SetWidth(width) end
        end
        t:SetShown(shown)
    end
end

local function applyTitle(skin, style)
    local title = skin.title
    if not title then return end
    if style.enabled then
        local face = fonts[style.titleFont] or skin.titleFont[1]
        if face then title:SetFont(face, style.titleSize, skin.titleFont[3] or "") end
        title:SetTextColor(rgb(style.ink))
    else
        local face, size, flags = unpack(skin.titleFont)
        if face then title:SetFont(face, size, flags or "") end
        title:SetTextColor(unpack(skin.titleColor))
    end
end

-- Ornament layers reuse their textures and lines, so live edits in the
-- editor never pile up hidden regions.
local function releaseLayers(skin)
    for i = #skin.layerRegions, 1, -1 do
        local region = skin.layerRegions[i]
        region:Hide()
        if region.pulse then region.pulse:Stop() end
        local pool = region.isLine and skin.lines or skin.textures
        pool[#pool + 1] = region
        skin.layerRegions[i] = nil
    end
end
local function takeTexture(skin)
    local t = table.remove(skin.textures) or skin.frame:CreateTexture(nil, "ARTWORK", nil, 1)
    t:ClearAllPoints()
    t:SetVertexColor(1, 1, 1, 1)
    t:SetAlpha(1)
    t:Show()
    skin.layerRegions[#skin.layerRegions + 1] = t
    return t
end
local function takeLine(skin)
    local line = table.remove(skin.lines) or skin.frame:CreateLine(nil, "ARTWORK", nil, 1)
    line.isLine = true
    line:Show()
    skin.layerRegions[#skin.layerRegions + 1] = line
    return line
end
local function pulse(t, seconds)
    if not seconds or seconds <= 0 then return end
    if not t.pulse then
        t.pulse = t:CreateAnimationGroup()
        t.fade = t.pulse:CreateAnimation("Alpha")
        t.fade:SetFromAlpha(1)
        t.fade:SetToAlpha(0.45)
        t.pulse:SetLooping("BOUNCE")
    end
    t.fade:SetDuration(math.max(0.25, seconds / 2))
    t.pulse:Play()
end
local function drawLayer(skin, l)
    local frame, d = skin.frame, schema.layerDefaults
    local w, h = l.width or d.width, l.height or d.height
    local x0, y0, opacity = l.x or 0, l.y or 0, l.opacity or 1
    local angle = math.rad(l.angle or 0)
    local ca, sa = math.cos(angle), math.sin(angle)
    local function xy(x, y) return x0 + x * ca - y * sa, y0 + x * sa + y * ca end
    if l.shape == "line" or l.shape == "ring" or l.shape == "diamond" then
        local segments = l.shape == "ring" and 32 or l.shape == "diamond" and 4 or 1
        for i = 1, segments do
            local a, b = 2 * math.pi * (i - 1) / segments, 2 * math.pi * i / segments
            local x1, y1 = xy(w * math.cos(a) / 2, h * math.sin(a) / 2)
            local x2, y2 = xy(w * math.cos(b) / 2, h * math.sin(b) / 2)
            if l.shape == "line" then x1, y1 = xy(-w / 2, 0); x2, y2 = xy(w / 2, 0) end
            local line = takeLine(skin)
            line:SetThickness(l.thickness or d.thickness)
            color(line, l.color, opacity, true)
            line:SetStartPoint(l.anchor, frame, x1, y1)
            line:SetEndPoint(l.anchor, frame, x2, y2)
        end
    else
        local t = takeTexture(skin)
        t:SetPoint("CENTER", frame, l.anchor, x0, y0)
        t:SetSize(w, h)
        if l.shape == "art" then
            t:SetTexture(ns.Asset(l.asset))
            color(t, l.color, opacity, false)
        else
            color(t, l.color, opacity, true)
        end
        t:SetRotation(angle)
        pulse(t, l.pulseSeconds)
    end
end

-- A window gets the surface, edges, glow and title. A pane (a panel inside a
-- window) gets a surface only. Ornaments go on the pane when there is one,
-- since the pane covers the middle of its window.
local function newSkin(frame, pane, ornaments)
    local skin = { frame = frame, pane = pane, ornaments = ornaments,
        natives = nativeArt(frame), layerRegions = {}, textures = {}, lines = {} }
    skin.surface = frame:CreateTexture(nil, "ARTWORK", nil, -8)
    skin.surface:SetAllPoints(frame)
    if not pane then
        skin.trim, skin.glowNear, skin.glowFar = makeOutline(frame, 0), makeOutline(frame, 2), makeOutline(frame, 5)
        local container, header = child(frame, "TitleContainer"), child(frame, "Header")
        local title = child(frame, "TitleText") or child(container, "TitleText") or child(header, "Text")
        if title and title.GetFont and title.SetFont then
            skin.title = title
            skin.titleFont = { title:GetFont() }
            skin.titleColor = { title:GetTextColor() }
        end
    end
    return skin
end
local function applySkin(skin, style)
    local on = style.enabled
    applyNative(skin, style)
    skin.surface:SetShown(on)
    if on then
        skin.surface:SetTexture(ns.Asset(style.material) or ns.Asset("solid"))
        color(skin.surface, style.surface, style.opacity, false)
    end
    if not skin.pane then
        setOutline(skin.trim, style.trim, on and style.border or 0, 1)
        setOutline(skin.glowNear, style.accent, on and 2 or 0, style.glow * 0.6)
        setOutline(skin.glowFar, style.accent, on and 3 or 0, style.glow * 0.2)
        applyTitle(skin, style)
    end
    releaseLayers(skin)
    if on and skin.ornaments then
        for _, l in ipairs(style.layers) do drawLayer(skin, l) end
    end
end

-- "PlayerSpellsFrame.SpellBookFrame" is a global window and a child key.
local function resolve(name)
    local object
    for part in name:gmatch("[^%.]+") do
        if object == nil then object = _G[part] else object = child(object, part) end
        if object == nil then return nil end
    end
    return object
end
local function usable(frame)
    return type(frame) == "table" and frame.CreateTexture and frame.GetRegions and not frame:IsForbidden()
end
-- Style (or restyle) a window's frames. New frames are only styled when the
-- window is on; frames styled before are updated either way, so turning a
-- window off restores Blizzard's art.
local function refresh(scope, onlyNew)
    if InCombatLockdown() then dirty[scope] = true; return end
    dirty[scope] = nil
    local style, names, hasPane = ns.Style(scope), schema.windows[scope] or {}, false
    for _, name in ipairs(names) do
        if name:find(".", 1, true) and usable(resolve(name)) then hasPane = true end
    end
    for _, name in ipairs(names) do
        local frame, pane = resolve(name), name:find(".", 1, true) ~= nil
        local skin = usable(frame) and skins[frame]
        if usable(frame) and not failures[name] and not (skin and (onlyNew or skin.scope ~= scope)) and (skin or style.enabled) then
            local ok, reason = pcall(function()
                if not skin then
                    skin = newSkin(frame, pane, pane or not hasPane)
                    skin.scope = scope
                    skins[frame] = skin
                end
                applySkin(skin, style)
            end)
            if not ok then failures[name] = tostring(reason) end
        end
    end
end
function ns.Refresh(scope)
    each(scope, function(s) refresh(s) end)
    if ns.OnChange then ns.OnChange() end
end
local function discover()
    for _, scope in ipairs(schema.scopes) do refresh(scope, true) end
end
function ns.StyledCount()
    local n = 0
    for _, skin in pairs(skins) do if skin.surface:IsShown() then n = n + 1 end end
    return n
end
ns.failures = failures

local scheduled = false
local function schedule()
    if scheduled then return end
    scheduled = true
    C_Timer.After(0, function() scheduled = false; discover() end)
end
local events = CreateFrame("Frame")
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_LOGIN", "PLAYER_REGEN_ENABLED", "BAG_OPEN", "AUCTION_HOUSE_SHOW", "MERCHANT_SHOW" }) do
    pcall(events.RegisterEvent, events, e)
end
events:SetScript("OnEvent", function(_, event, name)
    if event == "ADDON_LOADED" and name == addonName then ns.LoadDB() end
    if event == "PLAYER_REGEN_ENABLED" then
        for scope in pairs(dirty) do refresh(scope) end
    end
    if db then schedule() end
end)

-- Use Blizzard's own naming dialog and a deep copy. The player commits the
-- copy through Edit Mode; merely reloading a theme never replaces a HUD layout.
local function layoutCopy()
    local edit = theme.layout
    if type(edit) ~= "table" then return "No native layout change is staged." end
    if InCombatLockdown() then return "Open Edit Mode after combat." end
    local manager = EditModeManagerFrame
    if not manager or not manager:IsShown() then return "Open Blizzard Edit Mode first, then use /getheme layout." end
    if manager:HasActiveChanges() then return "Save or revert your existing Edit Mode edits first." end
    local source = manager:GetActiveLayoutInfo()
    if not source then return "The client has no active layout to copy." end
    local draft = CopyTable(source)
    local indices = Enum.EditModeUnitFrameSystemIndices
    local index = indices[({ target = "Target", player = "Player", focus = "Focus" })[edit.unit]]
    for _, s in ipairs(draft.systems or {}) do
        if s.system == Enum.EditModeSystem.UnitFrame and s.systemIndex == index then
            s.isInDefaultPosition = false
            s.anchorInfo = { point = "CENTER", relativeTo = "UIParent", relativePoint = "CENTER", offsetX = edit.x, offsetY = edit.y }
            s.anchorInfo2 = nil
            manager:ShowNewLayoutDialog(draft)
            return "Name and save the new layout in Blizzard's dialog. Select your previous layout to switch back."
        end
    end
    return "This layout does not expose the requested unit frame."
end

SLASH_GOBLINEYETHEMES1 = "/getheme"
SlashCmdList.GOBLINEYETHEMES = function(msg)
    msg = (msg or ""):lower():match("^%s*(.-)%s*$")
    if msg == "layout" then
        local ok, result = pcall(layoutCopy)
        print("Goblin Eye: " .. (ok and result or "Edit Mode could not prepare a layout: " .. tostring(result)))
    elseif msg == "status" then
        print(("Goblin Eye: %s (revision %d), %d frames styled, %d of your edits not yet in a revision."):format(
            theme.label, theme.revision, ns.StyledCount(), ns.Pending()))
        for name, err in pairs(failures) do print(name .. ": " .. err) end
    elseif msg == "reset" then
        ns.Reset("all")
        print("Goblin Eye: your in-game theme edits are cleared. The published theme shows.")
    elseif ns.ToggleStudio then
        ns.ToggleStudio()
    end
end
