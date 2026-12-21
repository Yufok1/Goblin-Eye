-- WoWAI map: layers the agent draws (routes, quest stops, marks), synced from the
-- bridge, plus herb and ore locations from the optional WoWAI_Nodes addon.
--
-- Layers arrive in slot files as { epoch, version, layers = { { name, title,
-- ordered, loop, points = { { uiMapID, x, y, label, kind }, ... } } } }; x/y are
-- map percent. The bridge owns them; a newer version (or another epoch) replaces
-- our copy wholesale. Everything here reads positions and draws; nothing moves,
-- targets or acts for the player.

local ADDON_NAME = ...
local M = {}
WoWAIMap = M

local ARRIVE_YARDS = 12
local NODE_SIZE, PIN_SIZE = 9, 16
local CIRCLE = "Interface\\CHARACTERFRAME\\TempPortraitAlphaMask"
local ARROW = "Interface\\Minimap\\MinimapArrow"
local CONTINENT = (Enum and Enum.UIMapType and Enum.UIMapType.Continent) or 2
local atan2 = math.atan2 or math.atan -- Lua 5.1 in game; 5.3 in the test VM

local KIND_COLOR = {
	ore = { 0.95, 0.6, 0.25 }, herb = { 0.35, 0.95, 0.35 }, quest = { 1, 0.85, 0 }, turnin = { 0.35, 0.8, 1 },
	kill = { 1, 0.3, 0.3 }, loot = { 1, 0.5, 0.85 }, object = { 0.8, 0.6, 1 }, explore = { 0.5, 1, 1 },
	npc = { 1, 1, 1 }, trainer = { 0.95, 0.95, 0.4 }, vendor = { 0.6, 0.95, 0.6 }, dungeon = { 1, 0.45, 0.1 },
	flight = { 0.55, 0.75, 1 }, poi = { 1, 1, 1 },
}

local mdb -- WoWAIMapDB: { map, hidden = { [layer] = true }, nodes = { ore, herb, filter }, nav = { layer, index }, navPos }

local function Try(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, a, b, c, d = pcall(fn, ...)
	if ok then return a, b, c, d end
end

local function Print(msg)
	print("|cff66ccff[WoW AI map]|r " .. msg)
end

local function DB()
	if not mdb then
		WoWAIMapDB = WoWAIMapDB or {}
		mdb = WoWAIMapDB
		mdb.hidden = mdb.hidden or {}
		mdb.nodes = mdb.nodes or { ore = false, herb = false, filter = "skill" }
	end
	return mdb
end

local function Layers()
	local m = DB().map
	return m and m.layers or {}
end

local function FindLayer(name)
	for i, l in ipairs(Layers()) do
		if l.name == name then return l, i end
	end
end

---------------------------------------------------------------------------
-- Map geometry (C_Map only; results cached)
---------------------------------------------------------------------------

local continentOf = {}
local function ContinentOf(mapID)
	if continentOf[mapID] ~= nil then return continentOf[mapID] or nil end
	local id, guard = mapID, 0
	while id and id > 0 and guard < 10 do
		local info = Try(C_Map.GetMapInfo, id)
		if type(info) ~= "table" then break end
		if info.mapType == CONTINENT then continentOf[mapID] = id; return id end
		id, guard = info.parentMapID, guard + 1
	end
	continentOf[mapID] = false
end

-- Where mapID's (x, y) (0-1) falls on `target` (0-1), or nil if it doesn't.
local function Project(mapID, x, y, target)
	if mapID == target then return x, y end
	local minX, maxX, minY, maxY = Try(C_Map.GetMapRectOnMap, mapID, target)
	if type(minX) == "number" and maxX ~= minX and maxY ~= minY then
		return minX + (maxX - minX) * x, minY + (maxY - minY) * y
	end
	-- `target` sits inside mapID (a city map shown while the point is on its zone).
	minX, maxX, minY, maxY = Try(C_Map.GetMapRectOnMap, target, mapID)
	if type(minX) == "number" and maxX ~= minX and maxY ~= minY then
		return (x - minX) / (maxX - minX), (y - minY) / (maxY - minY)
	end
end

-- Continent-space size in yards, measured from the engine's own map->world transform.
local continentSize = {}
local function ContinentYards(cont)
	if continentSize[cont] then return continentSize[cont][1], continentSize[cont][2] end
	local w, h
	if C_Map.GetWorldPosFromMapPos and CreateVector2D then
		local _, a = Try(C_Map.GetWorldPosFromMapPos, cont, CreateVector2D(0, 0))
		local _, b = Try(C_Map.GetWorldPosFromMapPos, cont, CreateVector2D(1, 0))
		local _, c = Try(C_Map.GetWorldPosFromMapPos, cont, CreateVector2D(0, 1))
		if a and b and c then
			w = math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
			h = math.sqrt((c.x - a.x) ^ 2 + (c.y - a.y) ^ 2)
		end
	end
	if not (w and h and w > 0 and h > 0) then
		local ww, hh = Try(C_Map.GetMapWorldSize, cont)
		w, h = ww, hh
	end
	if w and h and w > 0 and h > 0 then continentSize[cont] = { w, h } end
	return w, h
end

-- The player's position as (continent, cx, cy) in continent map space.
local function PlayerOnContinent()
	local mapID = Try(C_Map.GetBestMapForUnit, "player")
	if not mapID then return end
	local pos = Try(C_Map.GetPlayerMapPosition, mapID, "player")
	if not pos then return end
	local px, py = pos.x, pos.y
	if not px or (px == 0 and py == 0) then return end
	local cont = ContinentOf(mapID)
	if not cont then return end
	local cx, cy = Project(mapID, px, py, cont)
	if cx then return cont, cx, cy end
end

-- Yards and bearing (radians, counter-clockwise from north) from the player to a point.
local function Heading(p)
	local cont, px, py = PlayerOnContinent()
	if not cont then return nil, "no position here" end
	local tcont = ContinentOf(p[1])
	if tcont ~= cont then return nil, "on another continent" end
	local tx, ty = Project(p[1], p[2] / 100, p[3] / 100, cont)
	if not tx then return nil, "cannot place this point" end
	local w, h = ContinentYards(cont)
	local east, south = (tx - px) * (w or 1), (ty - py) * (h or 1)
	local dist = w and math.sqrt(east * east + south * south) or nil
	return dist, atan2(-east, -south)
end

---------------------------------------------------------------------------
-- World map drawing
---------------------------------------------------------------------------

local overlay
local pins, pinCount = {}, 0
local lines, lineCount = {}, 0
local nodePins, nodeCount = {}, 0

local function ShowTip(self)
	if not self.info then return end
	GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
	GameTooltip:AddLine(self.info.title or "Map", 0.4, 0.8, 1)
	GameTooltip:AddLine(self.info.label or "", 1, 1, 1, true)
	if self.info.hint then GameTooltip:AddLine(self.info.hint, 0.6, 0.6, 0.6) end
	GameTooltip:Show()
end

local function NewPin(size)
	local b = CreateFrame("Button", nil, overlay)
	b:SetSize(size, size)
	b.dot = b:CreateTexture(nil, "OVERLAY")
	b.dot:SetAllPoints()
	b.dot:SetTexture(CIRCLE)
	b.ring = b:CreateTexture(nil, "ARTWORK")
	b.ring:SetPoint("CENTER")
	b.ring:SetSize(size + 4, size + 4)
	b.ring:SetTexture(CIRCLE)
	b.ring:SetVertexColor(0, 0, 0, 0.85)
	b.num = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	b.num:SetPoint("CENTER", 0, 0)
	b.num:SetTextColor(0, 0, 0)
	b:SetScript("OnEnter", ShowTip)
	b:SetScript("OnLeave", function() GameTooltip:Hide() end)
	b:RegisterForClicks("LeftButtonUp")
	b:SetScript("OnClick", function(self)
		if self.info and self.info.layer then M.Navigate(self.info.layer, self.info.index) end
	end)
	return b
end

local function Place(frame, x, y, scale)
	local w, h = overlay:GetWidth(), overlay:GetHeight()
	frame:SetScale(scale)
	frame:ClearAllPoints()
	frame:SetPoint("CENTER", overlay, "TOPLEFT", x * w / scale, -y * h / scale)
	frame:Show()
end

local function CanvasScale()
	local s = WorldMapFrame and WorldMapFrame.GetCanvasScale and Try(WorldMapFrame.GetCanvasScale, WorldMapFrame)
	return (type(s) == "number" and s > 0) and s or 1
end

local function AddLine(x1, y1, x2, y2, color, thickness)
	lineCount = lineCount + 1
	local l = lines[lineCount]
	if not l then
		l = overlay:CreateLine(nil, "ARTWORK")
		lines[lineCount] = l
	end
	local w, h = overlay:GetWidth(), overlay:GetHeight()
	l:SetThickness(thickness)
	l:SetColorTexture(color[1], color[2], color[3], 0.75)
	l:SetStartPoint("TOPLEFT", overlay, x1 * w, -y1 * h)
	l:SetEndPoint("TOPLEFT", overlay, x2 * w, -y2 * h)
	l:Show()
end

-- Skill of a profession (Mining 186, Herbalism 182), or nil if not learned.
local SKILL_IDS = { mining = 186, herbalism = 182 }
local SKILL_NAMES = { mining = MINING or "Mining", herbalism = HERBALISM or "Herbalism" }
local function SkillRank(prof)
	local lines = WoWAI and WoWAI.SkillLines and WoWAI.SkillLines() or {}
	for _, sk in ipairs(lines) do
		if not sk.isHeader and (sk.skillID == SKILL_IDS[prof] or sk.name == SKILL_NAMES[prof]) then return sk.rank end
	end
end

local function NodeFilter()
	local f = DB().nodes
	local want = {}
	if f.ore then want.mining = SkillRank("mining") or false end
	if f.herb then want.herbalism = SkillRank("herbalism") or false end
	return want, f.filter
end

local function DrawNodes(mapID, scale)
	local data = WoWAINodes
	local want, filter = NodeFilter()
	if not data or not next(want) then return end
	local perMap = data.maps and data.maps[mapID]
	if not perMap then return end
	for i, packed in pairs(perMap) do
		local kind = data.kinds[i]
		local prof = kind and kind[2]
		local rank = prof and want[prof]
		local show = rank ~= nil and (filter == "all" or rank == false or kind[3] <= rank)
		if show then
			local color = prof == "mining" and KIND_COLOR.ore or KIND_COLOR.herb
			for j = 1, #packed - 5, 6 do
				local x = tonumber(packed:sub(j, j + 2)) / 1000
				local y = tonumber(packed:sub(j + 3, j + 5)) / 1000
				nodeCount = nodeCount + 1
				local b = nodePins[nodeCount]
				if not b then
					b = NewPin(NODE_SIZE)
					b.ring:SetSize(NODE_SIZE + 2, NODE_SIZE + 2)
					-- Hover shows the tooltip; clicks and drags go through to the map (pan, zoom).
					if b.SetMouseClickEnabled then b:SetMouseClickEnabled(false) end
					b.info = {}
					nodePins[nodeCount] = b
				end
				b.dot:SetVertexColor(color[1], color[2], color[3], 0.9)
				b.num:SetText("")
				local info = b.info
				info.title = kind[1]
				info.label = (prof == "mining" and "Mining " or "Herbalism ") .. kind[3]
				info.hint = rank == false and "You don't have this profession" or nil
				info.layer = nil
				Place(b, x, y, scale)
			end
		end
	end
end

function M.Refresh()
	if not overlay or not WorldMapFrame:IsShown() then return end
	for i = 1, pinCount do pins[i]:Hide() end
	for i = 1, lineCount do lines[i]:Hide() end
	for i = 1, nodeCount do nodePins[i]:Hide() end
	pinCount, lineCount, nodeCount = 0, 0, 0
	local mapID = WorldMapFrame:GetMapID()
	if not mapID then return end
	local scale = 1 / CanvasScale()
	overlay.drawnScale = CanvasScale()
	DrawNodes(mapID, scale)
	local nav = DB().nav
	for _, l in ipairs(Layers()) do
		if not mdb.hidden[l.name] then
			local prev, first
			for i, p in ipairs(l.points) do
				local x, y = Project(p[1], p[2] / 100, p[3] / 100, mapID)
				local inside = x and x >= 0 and x <= 1 and y >= 0 and y <= 1
				if inside then
					local color = KIND_COLOR[p[5]] or KIND_COLOR.poi
					if l.ordered and prev then AddLine(prev[1], prev[2], x, y, color, 2.5 * scale) end
					pinCount = pinCount + 1
					local b = pins[pinCount]
					if not b then b = NewPin(PIN_SIZE); pins[pinCount] = b end
					local current = nav and nav.layer == l.name and nav.index == i
					b.dot:SetVertexColor(color[1], color[2], color[3], 1)
					b.ring:SetVertexColor(current and 1 or 0, current and 1 or 0, current and 1 or 0, 0.9)
					b.num:SetText(l.ordered and tostring(i) or "")
					b:SetFrameLevel(overlay:GetFrameLevel() + (current and 20 or 10))
					b.info = { title = l.title, label = p[4] ~= "" and p[4] or l.name, layer = l.name, index = i, hint = "Click: navigate here" }
					Place(b, x, y, scale)
					prev = { x, y }
					first = first or { x, y, color }
				else
					prev = nil
				end
			end
			-- A loop closes back to its first stop.
			if l.loop and l.ordered and prev and first and #l.points > 2 then
				AddLine(prev[1], prev[2], first[1], first[2], first[3], 2.5 * scale)
			end
		end
	end
end

local function SetupWorldMap()
	if overlay or not WorldMapFrame or not WorldMapFrame.GetCanvas then return end
	local canvas = WorldMapFrame:GetCanvas()
	overlay = CreateFrame("Frame", nil, canvas)
	overlay:SetAllPoints(canvas)
	overlay:SetFrameLevel(canvas:GetFrameLevel() + 2000)
	hooksecurefunc(WorldMapFrame, "OnMapChanged", M.Refresh)
	WorldMapFrame:HookScript("OnShow", M.Refresh)
	-- Keep pins the same size on screen while zooming.
	overlay:SetScript("OnUpdate", function(self, elapsed)
		self.t = (self.t or 0) + elapsed
		if self.t < 0.1 then return end
		self.t = 0
		if math.abs(CanvasScale() - (self.drawnScale or 0)) > 0.01 then M.Refresh() end
	end)
end

---------------------------------------------------------------------------
-- Navigator: arrow, distance, and auto-advance along an ordered layer
---------------------------------------------------------------------------

local nav

local function NavPoint()
	local n = DB().nav
	if not n then return end
	local l = FindLayer(n.layer)
	if not l or not l.points[n.index] then return end
	return l, l.points[n.index], n.index
end

-- Quest state stays inside the navigator. Refresh it on log changes or a new stop.
local checkedPoint, questDone, questProgress
local loopCompletions = setmetatable({}, { __mode = "k" })
local function QuestStatus(p)
	local q = C_QuestLog
	if not q or not p.questID then return end
	if p.advance == "pickup" then
		if q.IsOnQuest then return q.IsOnQuest(p.questID) == true end
		for i = 1, q.GetNumQuestLogEntries() do
			local entry = q.GetInfo(i)
			if entry and not entry.isHeader and entry.questID == p.questID then return true end
		end
	elseif p.advance == "objective" then
		if q.IsOnQuest and not q.IsOnQuest(p.questID) then return end
		local objectives = q.GetQuestObjectives(p.questID)
		local obj = objectives and objectives[p.objectiveIndex]
		if not obj then return end
		local have, need = obj.numFulfilled, obj.numRequired
		if type(have) == "number" and type(need) == "number" and need > 0 then
			return obj.finished == true or (obj.finished == nil and have >= need), string.format("%d/%d", have, need)
		end
		return obj.finished == true
	end
end

local function ShowStopTooltip()
	local layer, point, index = NavPoint()
	if not layer then return end
	GameTooltip:SetOwner(nav, "ANCHOR_BOTTOM")
	GameTooltip:ClearLines()
	GameTooltip:AddLine(string.format("%d/%d  %s", index, #layer.points, point[4] ~= "" and point[4] or layer.title))
	if point.instructions and point.instructions ~= "" then
		GameTooltip:AddLine(point.instructions, 1, 1, 1, true)
	end
	if point == checkedPoint and questProgress then GameTooltip:AddLine(questProgress, 1, 1, 1) end
	local action = point.advance == "manual" and "Right-click when done." or "Right-click to skip."
	GameTooltip:AddLine(action .. " Drag to move. /wow-ai map for options.", 0.7, 0.7, 0.7, true)
	GameTooltip:Show()
end

local function HideStopTooltip(self)
	if self.hovered then GameTooltip:Hide() end
	self.hovered = nil
end

local function BuildNavigator()
	nav = CreateFrame("Frame", "WoWAINavigator", UIParent, "BackdropTemplate")
	local width = math.min(420, UIParent:GetWidth() - 16)
	nav:SetSize(width, 54)
	nav:SetClampedToScreen(true)
	nav:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", tile = true, tileSize = 16, edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
	nav:SetBackdropColor(0, 0, 0, 0.7)
	local p = DB().navPos
	if p then nav:SetPoint(p[1], UIParent, p[1], p[2], p[3]) else nav:SetPoint("TOP", UIParent, "TOP", 0, -120) end
	nav:SetMovable(true)
	nav:EnableMouse(true)
	nav:RegisterForDrag("LeftButton")
	nav:SetScript("OnDragStart", nav.StartMoving)
	nav:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, _, x, y = self:GetPoint()
		DB().navPos = { point, x, y }
	end)
	nav:SetScript("OnMouseUp", function(_, button)
		if button == "RightButton" then M.Step(1) end
	end)
	nav.arrow = nav:CreateTexture(nil, "ARTWORK")
	nav.arrow:SetSize(34, 34)
	nav.arrow:SetPoint("LEFT", 6, 0)
	nav.arrow:SetTexture(ARROW)
	nav.title = nav:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	nav.title:SetPoint("TOPLEFT", 48, -9)
	nav.title:SetWidth(width - 60)
	nav.title:SetJustifyH("LEFT")
	nav.title:SetWordWrap(true)
	nav.title:SetNonSpaceWrap(true)
	nav.text = nav:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	nav.text:SetPoint("TOPLEFT", nav.title, "BOTTOMLEFT", 0, -4)
	nav.text:SetWidth(width - 60)
	nav.text:SetJustifyH("LEFT")
	nav.text:SetWordWrap(true)
	nav.text:SetNonSpaceWrap(true)
	nav:SetScript("OnEnter", function(self)
		self.hovered = true
		ShowStopTooltip()
	end)
	nav:SetScript("OnLeave", HideStopTooltip)
	nav:SetScript("OnHide", HideStopTooltip)
	nav:SetScript("OnUpdate", function(self, elapsed)
		self.t = (self.t or 0) + elapsed
		if self.t < 0.1 then return end
		self.t = 0
		M.UpdateNavigator()
	end)
	nav:Hide()
end

function M.UpdateNavigator()
	local l, p, i = NavPoint()
	if not l then if nav then nav:Hide() end return end
	if not nav then BuildNavigator() end
	nav:Show()
	local title = string.format("%d/%d  %s", i, #l.points, p[4] ~= "" and p[4] or l.title)
	if checkedPoint ~= p then
		checkedPoint = p
		questDone, questProgress = Try(QuestStatus, p)
		if l.loop then
			-- A persistent quest flag can advance this stop only once until it clears.
			local previouslyDone = loopCompletions[p]
			loopCompletions[p] = questDone or nil
			questDone = questDone and not previouslyDone
		end
		if nav.hovered then ShowStopTooltip() end
	end
	local dist, bearing = Heading(p)
	local detail = l.title
	if not dist and type(bearing) == "string" then
		nav.arrow:Hide()
		detail = bearing
	else
		nav.arrow:Show()
		local facing = Try(GetPlayerFacing)
		if facing and bearing then nav.arrow:SetRotation(bearing - facing) else nav.arrow:SetRotation(0) end
		if dist then detail = string.format("%d yd  |cffaaaaaa%s|r", math.floor(dist + 0.5), l.title) end
	end
	if questProgress then detail = questProgress .. "  " .. detail end
	if nav.title:GetText() ~= title or nav.text:GetText() ~= detail then
		nav.title:SetText(title)
		nav.text:SetText(detail)
		nav:SetHeight(math.max(54, math.ceil(nav.title:GetStringHeight() + nav.text:GetStringHeight()) + 22))
	end
	if questDone or (not p.advance and dist and dist <= ARRIVE_YARDS) then
		questDone = false
		Try(PlaySound, SOUNDKIT and SOUNDKIT.MAP_PING or 3175)
		M.Step(1, true)
	end
end

function M.Navigate(layer, index)
	local l = FindLayer(layer)
	if not l then Print("no layer " .. tostring(layer)); return end
	DB().nav = { layer = layer, index = math.max(1, math.min(index or 1, #l.points)) }
	mdb.hidden[layer] = nil
	M.UpdateNavigator()
	M.Refresh()
end

function M.Step(delta, arrived)
	local l, _, i = NavPoint()
	if not l then return end
	local nexti = i + delta
	if nexti > #l.points then
		if l.loop then nexti = 1 else
			Print("route finished: " .. l.title)
			mdb.nav = nil
			M.UpdateNavigator()
			M.Refresh()
			return
		end
	elseif nexti < 1 then
		nexti = l.loop and #l.points or 1
	end
	mdb.nav.index = nexti
	M.Refresh()
	if not arrived then M.UpdateNavigator() end
end

function M.Stop()
	DB().nav = nil
	M.UpdateNavigator()
	M.Refresh()
end

---------------------------------------------------------------------------
-- Sync from the bridge
---------------------------------------------------------------------------

local function LayerKey(l)
	-- Instructions and completion rules can be revised without restarting the route.
	local parts = { l.title or "", tostring(l.ordered), tostring(l.loop), #(l.points or {}) }
	for _, p in ipairs(l.points or {}) do parts[#parts + 1] = table.concat({ p[1], p[2], p[3], p[4] }, ",") end
	return table.concat(parts, ";")
end

function M.Sync(m)
	if type(m) ~= "table" or type(m.layers) ~= "table" then return end
	local cur = DB().map
	if cur and cur.epoch == m.epoch and (tonumber(m.version) or 0) <= (tonumber(cur.version) or 0) then return end
	local old = {}
	for _, l in ipairs(cur and cur.layers or {}) do old[l.name] = LayerKey(l) end
	local layers, changed = {}, {}
	for _, l in ipairs(m.layers) do
		if type(l) == "table" and type(l.name) == "string" and type(l.points) == "table" then
			layers[#layers + 1] = l
			if old[l.name] ~= LayerKey(l) then changed[#changed + 1] = l end
		end
	end
	mdb.map = { epoch = m.epoch, version = tonumber(m.version) or 0, layers = layers }
	-- Drop navigation that points at a layer that is gone.
	local lost = mdb.nav and not FindLayer(mdb.nav.layer)
	if lost then mdb.nav = nil end
	local here = PlayerOnContinent()
	local function Startable(l)
		return l.ordered and #l.points > 0 and (not here or ContinentOf(l.points[1][1]) == here)
	end
	-- The route the agent just drew is the one the player asked for: the arrow moves to
	-- the first new or changed route on the player's continent, at its first stop, even
	-- when the player is partway through another route.
	local started
	for _, l in ipairs(changed) do
		mdb.hidden[l.name] = nil
		Print(string.format("%s: %d point(s)%s. Open the map (M) to see it.", l.title or l.name, #l.points, l.ordered and ", route" or ""))
		if not started and Startable(l) then
			mdb.nav = { layer = l.name, index = 1 }
			started = true
		end
	end
	-- A reset that removed the route being followed hands the arrow to a route that is left.
	if lost and not mdb.nav then
		for _, l in ipairs(layers) do
			if Startable(l) then mdb.nav = { layer = l.name, index = 1 }; break end
		end
	end
	M.UpdateNavigator()
	M.Refresh()
end

---------------------------------------------------------------------------
-- /wow-ai map (and /aimap)
---------------------------------------------------------------------------

local function Status()
	local layers = Layers()
	if #layers == 0 then Print("no layers yet. Ask the agent for a route, e.g. /ai route me through copper veins in Loch Modan") end
	for _, l in ipairs(layers) do
		Print(string.format("%s%s|r  %s (%d point(s))%s", mdb.hidden[l.name] and "|cff888888" or "|cffffffff", l.name, l.title or "", #l.points, (mdb.nav and mdb.nav.layer == l.name) and string.format("  navigating %d/%d", mdb.nav.index, #l.points) or ""))
	end
	local n = mdb.nodes
	Print(string.format("nodes: ore %s, herb %s, filter %s%s", n.ore and "on" or "off", n.herb and "on" or "off", n.filter, WoWAINodes and "" or "  (WoWAI_Nodes data addon not installed)"))
	Print("commands: /wow-ai map ore|herb [on|off], filter all|skill, show|hide <layer>, nav <layer> [n], next, prev, stop  (/aimap is the same)")
end

function M.Command(msg)
	DB()
	local cmd, rest = (msg or ""):match("^%s*(%S*)%s*(.-)%s*$")
	cmd = (cmd or ""):lower()
	if cmd == "" then Status()
	elseif cmd == "ore" or cmd == "herb" then
		local v = rest:lower()
		mdb.nodes[cmd] = (v == "on") or (v ~= "off" and not mdb.nodes[cmd])
		Print(cmd .. " nodes " .. (mdb.nodes[cmd] and "shown" or "hidden") .. " on the world map")
		M.Refresh()
	elseif cmd == "filter" and (rest == "all" or rest == "skill") then
		mdb.nodes.filter = rest
		Print(rest == "all" and "showing every node" or "showing nodes your skill can gather")
		M.Refresh()
	elseif (cmd == "show" or cmd == "hide") and rest ~= "" then
		if not FindLayer(rest) then Print("no layer " .. rest); return end
		mdb.hidden[rest] = (cmd == "hide") or nil
		M.Refresh()
	elseif cmd == "nav" then
		local name, idx = rest:match("^(%S+)%s*(%d*)$")
		M.Navigate(name, tonumber(idx))
	elseif cmd == "next" then M.Step(1)
	elseif cmd == "prev" then M.Step(-1)
	elseif cmd == "stop" then M.Stop()
	else Status() end
end

SLASH_WOWAIMAP1 = "/aimap"
SlashCmdList["WOWAIMAP"] = M.Command

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("SKILL_LINES_CHANGED")
ev:RegisterEvent("QUEST_LOG_UPDATE")
ev:RegisterEvent("QUEST_ACCEPTED")
ev:RegisterEvent("QUEST_TURNED_IN")
ev:SetScript("OnEvent", function(_, event, arg1)
	if event == "ADDON_LOADED" and (arg1 == ADDON_NAME or arg1 == "Blizzard_WorldMap") then
		DB()
		SetupWorldMap()
	elseif event == "PLAYER_LOGIN" then
		DB()
		SetupWorldMap()
		M.UpdateNavigator()
	elseif event == "SKILL_LINES_CHANGED" then
		M.Refresh()
	elseif event == "QUEST_LOG_UPDATE" or event == "QUEST_ACCEPTED" or event == "QUEST_TURNED_IN" then
		local _, point = NavPoint()
		if point and point.questID then
			checkedPoint = nil
			if event == "QUEST_TURNED_IN" and point.advance == "turnin" and point.questID == arg1 then
				M.Step(1)
			else
				M.UpdateNavigator()
			end
		end
	end
end)
