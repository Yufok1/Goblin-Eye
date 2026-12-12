-- A small stand-in for the WoW widget API: enough to run Theme Studio's
-- renderer and editor in tests, and to click, drag and type into the editor.
local unpack = unpack or table.unpack
local function nop() end
local Widget = {}
Widget.__index = function(_, key)
    if Widget[key] then return Widget[key] end
    -- Unknown methods do nothing; unknown data fields stay nil.
    if type(key) == "string" and key:match("^%u") then return nop end
end
local eventFrames = {}
local function new(kind, parent, layer)
    return setmetatable({ kind = kind, parent = parent, layer = layer, alpha = 1, shown = true, scripts = {},
        regions = {}, events = {}, made = 0, lines = 0, value = 0 }, Widget)
end
function Widget:GetObjectType() return self.kind end
function Widget:GetDrawLayer() return self.layer end
function Widget:SetAlpha(a) self.alpha = a end
function Widget:GetAlpha() return self.alpha end
function Widget:SetDesaturated(v) self.desat = v and true or false end
function Widget:IsDesaturated() return self.desat or false end
function Widget:SetVertexColor(r, g, b, a) self.vc = { r, g, b, a or 1 } end
function Widget:GetVertexColor() if self.vc then return unpack(self.vc) end return 1, 1, 1, 1 end
function Widget:SetColorTexture(r, g, b, a) self.ct = { r, g, b, a or 1 }; self.texture = nil end
function Widget:SetTexture(file) self.texture = file end
function Widget:Show() self.shown = true; if self.scripts.OnShow then self.scripts.OnShow(self) end end
function Widget:Hide() self.shown = false end
function Widget:SetShown(v) if v then self:Show() else self:Hide() end end
function Widget:IsShown() return self.shown end
function Widget:SetHeight(h) self.height = h end
function Widget:SetWidth(w) self.width = w end
function Widget:SetSize(w, h) self.width, self.height = w, h end
function Widget:GetHeight() return self.height or 0 end
function Widget:SetText(t) self.text = t end
function Widget:GetText() return self.text or "" end
function Widget:SetFont(face, size, flags) self.font = { face, size, flags } end
function Widget:GetFont() if self.font then return self.font[1], self.font[2], self.font[3] end return "Fonts\\OLD.TTF", 12 end
function Widget:SetTextColor(r, g, b) self.ink = { r, g, b } end
function Widget:GetTextColor() if self.ink then return unpack(self.ink) end return 1, 0.82, 0 end
function Widget:SetChecked(v) self.checked = v and true or false end
function Widget:GetChecked() return self.checked end
function Widget:SetMinMaxValues(low, high) self.min, self.max = low, high end
-- Like WoW, setting a slider's value fires OnValueChanged (not as user input).
function Widget:SetValue(v)
    v = math.max(self.min or v, math.min(self.max or v, v))
    local changed = v ~= self.value
    self.value = v
    if changed and self.scripts.OnValueChanged then self.scripts.OnValueChanged(self, v, false) end
end
function Widget:GetValue() return self.value end
function Widget:SetScript(event, fn) self.scripts[event] = fn end
function Widget:GetScript(event) return self.scripts[event] end
function Widget:RegisterEvent(event) self.events[event] = true; eventFrames[#eventFrames + 1] = self end
function Widget:IsForbidden() return false end
function Widget:GetRegions() return unpack(self.regions) end
function Widget:SetEnabled(v) self.enabled = v end
function Widget:GetVerticalScroll() return 0 end
function Widget:CreateTexture(_, layer)
    local t = new("Texture", self, layer)
    self.made = self.made + 1
    self.regions[#self.regions + 1] = t
    return t
end
function Widget:CreateFontString(_, layer)
    local t = new("FontString", self, layer)
    self.regions[#self.regions + 1] = t
    return t
end
function Widget:CreateLine(_, layer)
    self.lines = self.lines + 1
    return new("Line", self, layer)
end
function Widget:CreateAnimationGroup() return new("AnimationGroup", self) end
function Widget:CreateAnimation() return new("Animation", self) end

function CreateFrame(kind, name, parent, template)
    local w = new(kind, parent)
    w.template = template
    if kind == "CheckButton" then w.checked = false end
    if name then _G[name] = w end
    return w
end
function NewFrame(parts)
    local f = CreateFrame("Frame")
    for k, v in pairs(parts or {}) do f[k] = v end
    return f
end
function Region(frame, kind, layer)
    local r = new(kind, frame, layer)
    frame.regions[#frame.regions + 1] = r
    return r
end
function Fire(event, ...)
    for _, f in ipairs(eventFrames) do
        if f.events[event] and f.scripts.OnEvent then f.scripts.OnEvent(f, event, ...) end
    end
end
-- Input: a click toggles a check button first, as WoW does.
function Click(w, mouse)
    if w.kind == "CheckButton" then w.checked = not w.checked end
    w.scripts.OnClick(w, mouse or "LeftButton")
end
function Drag(slider, v) slider.value = v; slider.scripts.OnValueChanged(slider, v, true) end
function Type(box, text) box.text = text; box.scripts.OnEnterPressed(box) end

-- WoW writes SavedVariables in this shape on /reload and logout.
function Serialize(name, value)
    local out = { name, " = " }
    local function emit(v)
        if type(v) == "table" then
            out[#out + 1] = "{\n"
            local n = #v
            for i = 1, n do emit(v[i]); out[#out + 1] = ", -- [" .. i .. "]\n" end
            local keys = {}
            for k in pairs(v) do
                if not (type(k) == "number" and k >= 1 and k <= n and k % 1 == 0) then keys[#keys + 1] = k end
            end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            for _, k in ipairs(keys) do
                out[#out + 1] = type(k) == "string" and ("[%q] = "):format(k) or ("[" .. tostring(k) .. "] = ")
                emit(v[k])
                out[#out + 1] = ",\n"
            end
            out[#out + 1] = "}"
        elseif type(v) == "string" then
            out[#out + 1] = ("%q"):format(v)
        else
            out[#out + 1] = tostring(v)
        end
    end
    emit(value)
    out[#out + 1] = "\n"
    return table.concat(out)
end

UIParent = CreateFrame("Frame")
GameTooltip = CreateFrame("GameTooltip")
C_Timer = { After = function(_, fn) fn() end }
SlashCmdList, UISpecialFrames, PRINTED = {}, {}, {}
COMBAT = false
function InCombatLockdown() return COMBAT end
function print(...) PRINTED[#PRINTED + 1] = table.concat({ ... }, " ") end
STANDARD_TEXT_FONT = "Fonts\\SERIF.TTF"
function CopyTable(t)
    local o = {}
    for k, v in pairs(t) do o[k] = type(v) == "table" and CopyTable(v) or v end
    return o
end
function Near(a, b) return math.abs(a - b) < 0.001 end
