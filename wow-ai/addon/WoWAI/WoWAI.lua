-- WoWAI: talk to local coding agents (Claude Code, Codex, Grok) from inside WoW,
-- without reloading.
--
-- The WoW sandbox has no network and no file reads at runtime. Two doors remain open:
--
--   OUT ("pixel" mode): pending messages are drawn as a strip of colored squares in
--        the top-left corner of the screen until the bridge acknowledges them.
--        bridge.js screen-captures that corner and decodes it. Nothing touches the game.
--   IN:  load-on-demand addons read their files from disk at the moment they load.
--        The bridge writes the latest replies for every chat into a pool of pre-made
--        slot addons (WoWAI_S001..S200); we load a fresh slot from a timer.
--        Each slot is single-use per session; a /reload frees them all.
--   Fallback ("reload" mode): SavedVariables + Inbox.lua, a ReloadUI() per step.
--
-- Chats: each chat is its own agent session (like a separate terminal) with its own
-- folder, agent, history and pending message. The bridge runs them in parallel.
-- Everything here is plain addon API. No automation, no memory reading.

local ADDON_NAME = ...
local WoWAI = {}
_G.WoWAI = WoWAI
local Codec = WoWAI_Codec
local ADDON_BUILD = "e0ea51072923"

local DEFAULT_CWD = "" -- empty = the bridge's configured defaultCwd
local MAX_HISTORY = 200
local MAX_CHATS = 16

local SLOT_COUNT = 200
local SLOT_PREFIX = "WoWAI_S"
local ACT_MAX = 60 -- heartbeat files per message (act/NNN/01..60.wav)
local PRESENCE_MAX = 2000 -- presence/0001..2000.wav, one flipped by the bridge every 30 s
local STRIP_TRIES = 3 -- re-show an unacknowledged message this many times before falling back
local CELL, CELLS_PER_ROW, MAX_ROWS = 4, 200, 48
local STRIP_SECONDS = 40 -- max per message; it leaves the strip as soon as the bridge acknowledges
local POLL_SCHEDULE = { 5, 10, 16, 24, 34, 46, 60, 80, 100, 130, 160, 200, 240, 300 }
local POLL_TAIL = 60
local TICK_SECONDS = 2
local CONNECT_WAIT = 15 -- seconds the Connect button waits for the bridge before giving up
local IDLE_POLL_SECONDS = 600 -- without the sound channel, spend one slot this often while idle to check the bridge
local RS, US = "\30", "\31" -- record / unit separators in the strip payload

local db
local ui = {}
-- Transport state for this UI session. outbound[id] = { chat, cwd, flags, text, sentAt, acked }
local run = { outbound = {}, modelRefreshes = {}, connectionReports = {} }

-- Shared window backdrop. Declared up here because ShowCopy (rendering section)
-- uses it too: a later `local` would be invisible there and resolve to a nil global.
local BACKDROP = {
	bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
	edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
	tile = true, tileSize = 16, edgeSize = 16,
	insets = { left = 4, right = 4, top = 4, bottom = 4 },
}

-- The assistant bubble is labelled with the agent that wrote it (see AgentName).
local ROLE_STYLE = {
	user      = { label = "You",    color = { 0.76, 0.64, 0.98 }, bg = { 0.11, 0.075, 0.16, 0.96 } },
	assistant = { label = "AI",     color = { 0.76, 0.97, 0.46 }, bg = { 0.065, 0.09, 0.055, 0.97 } },
	system    = { label = "System", color = { 0.73, 0.69, 0.62 }, bg = { 0.085, 0.075, 0.07, 0.96 } },
}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function ToHex(s)
	return (s:gsub(".", function(c)
		return string.format("%02x", c:byte())
	end))
end

-- Record fields use control characters as separators, so keep them out of the wire format.
local function Wire(s)
	local value = tostring(s or "")
	return (value:gsub("[\30\31]", " "))
end

local function JSONString(s)
 return '"' .. tostring(s or ''):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('[%c]', function(ch) return string.format('\\u%04x', ch:byte()) end) .. '"'
end
local function ChatOptions(c)
 if not c.model and not c.variant and not c.effort and not c.restrict then return "" end
 return '{"model":' .. JSONString(c.model) .. ',"variant":' .. JSONString(c.variant) .. ',"effort":' .. JSONString(c.effort) .. ',"restrict":' .. (c.restrict and 'true' or 'false') .. '}'
end

-- EditBoxes do not render UI escape sequences, so just make pipes harmless.
local function Display(s)
	return (tostring(s or ""):gsub("|", "¦"))
end

local function Trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function FmtDur(sec)
	sec = math.floor(sec or 0)
	if sec < 60 then return sec .. "s" end
	if sec < 3600 then return math.floor(sec / 60) .. "m" .. string.format("%02d", sec % 60) .. "s" end
	return math.floor(sec / 3600) .. "h" .. string.format("%02d", math.floor(sec / 60) % 60) .. "m"
end

-- Last path component of a folder, for labels.
local function FolderName(cwd)
	local name = tostring(cwd or ""):gsub("[\\/]+$", ""):match("([^\\/]+)$")
	return name or ""
end

-- The folder a chat works in: its own, or the bridge's default (the folder the
-- bridge was started from), which the bridge reports in every slot file.
local function ChatFolder(c)
	if c and c.cwd ~= "" then return c.cwd end
	return run.bridgeCwd or ""
end

-- Agents are named by id as the bridge knows them ("claude", "codex", "grok");
-- the bridge lists the ones it has, and its default, in every slot file. A chat
-- with no agent of its own runs on the bridge's default.
local AGENT_NAMES = { claude = "Claude", codex = "Codex", grok = "Grok", agy = "Antigravity", hermes = "Hermes" }

local function AgentName(id)
	id = tostring(id or "")
	if id == "" then return "AI" end
	return AGENT_NAMES[id] or (id:sub(1, 1):upper() .. id:sub(2))
end

local function ChatAgent(c)
	if c and c.agent and c.agent ~= "" then return c.agent end
	return run.bridgeAgent or ""
end

local function ChatAgentName(c)
	return AgentName(ChatAgent(c))
end

-- The name to show on a reply: the agent the bridge says wrote it, else the chat's.
local function ReplyAgentName(c, agent)
	if agent and agent ~= "" then return AgentName(agent) end
	return ChatAgentName(c)
end

local function Contains(list, v)
	for _, x in ipairs(list or {}) do
		if x == v then return true end
	end
	return false
end

-- First few words of a message, as a chat title.
local function AutoTitle(text)
	local words = {}
	for w in Codec.Prefix(tostring(text or ""), 160):gmatch("%S+") do
		w = w:gsub("^[%p]+", ""):gsub("[%p]+$", "")
		if w ~= "" then
			table.insert(words, w)
			if #words >= 5 then break end
		end
	end
	local title = table.concat(words, " ")
	if #title > 24 then title = Codec.Prefix(title, 24):gsub("%s+%S*$", "") end
	if title == "" then return nil end
	return title:sub(1, 1):upper() .. title:sub(2)
end

local function NewId()
	return string.format("%x%04x", time() % 0xFFFFFF, math.random(0, 0xFFFF))
end

local function FindChat(id)
	for i, c in ipairs(db.chats) do
		if c.id == id then return c, i end
	end
end

local function ActiveChat()
	return FindChat(db.activeChat)
end

local function AddChat(name, cwd)
	if #db.chats >= MAX_CHATS then return nil end
	local current = ActiveChat()
	local c = {
		id = NewId(),
		name = name or ("Chat " .. (#db.chats + 1)),
		cwd = cwd or (current and current.cwd) or DEFAULT_CWD,
		agent = (current and current.agent) or "",
		history = {},
		unread = 0,
		created = time(),
	}
	table.insert(db.chats, c)
	return c
end

local function AnyPending()
	for _, c in ipairs(db.chats) do
		if c.pendingId then return true end
	end
	return false
end

local function InitDB()
	WoWAIDB = WoWAIDB or {}
	db = WoWAIDB
	db.settings = db.settings or {}
	local s = db.settings
	s.autoRefresh = false -- Research companion: reload only from its explicit controls.
	if s.signal == nil then s.signal = true end
	s.context = false -- research context is retrieved through files-only MCP tools
	-- How much of each reply to print in the game chat. "summary" (the agent's
	-- closing TL;DR lines) replaced "full" as the default; an install that still
	-- has the old default saved moves over once, any other choice is kept.
	if not s.echoV2 then
		s.echoV2 = true
		if s.echo == "full" then s.echo = "summary" end
	end
	s.echo = s.echo or "summary"
	s.mode = s.mode or "pixel"
	s.interval = s.interval or 20
	s.cwd = s.cwd or DEFAULT_CWD
	s.fontSize = s.fontSize or 14
	s.width = s.width or 900
	s.height = s.height or 560
	db.lastSeq = db.lastSeq or 0
	-- Chats deleted in game that the bridge hasn't confirmed forgetting yet.
	db.forget = db.forget or {}
	db.stops = db.stops or {}
	-- Identifies this counter's lifetime. If the saved data is ever reset, a new
	-- session lets the bridge tell "message #1 again" from "message #1, already done".
	if not db.session then
		db.session = string.format("%x%04x%04x", time() % 0xFFFFFF, math.random(0, 0xFFFF), math.random(0, 0xFFFF))
	end
	if not db.chats then
		-- Migrate the single-chat layout into the first chat.
		db.chats = {}
		local c = {
			id = NewId(),
			name = "Chat 1",
			cwd = s.cwd,
			history = db.history or {},
			pendingId = db.pendingId,
			unread = db.unread or 0,
			draft = db.draft,
			created = time(),
		}
		table.insert(db.chats, c)
		db.activeChat = c.id
		db.history, db.pendingId, db.unread, db.draft = nil, nil, nil, nil
	end
	if #db.chats == 0 then AddChat() end
	if not FindChat(db.activeChat) then db.activeChat = db.chats[1].id end
	-- Chats from before agents had names: replies were stored with role "claude".
	for _, c in ipairs(db.chats) do
		c.agent = c.agent or ""
		for _, m in ipairs(c.history or {}) do
			if m.role == "claude" then m.role, m.agent = "assistant", m.agent or "claude" end
		end
	end
end

local function AddHistory(chat, role, text, id, denied, agent, macros, research, resources)
	table.insert(chat.history, { role = role, text = text, id = id, t = time(), denied = denied, agent = agent, macros = macros, research = research, resources = resources })
	while #chat.history > MAX_HISTORY do
		table.remove(chat.history, 1)
	end
end

local function SlotName(i)
	return string.format("%s%03d", SLOT_PREFIX, i)
end

local function SlotNumber(id)
	return ((id - 1) % SLOT_COUNT) + 1
end

---------------------------------------------------------------------------
-- Reload plumbing (fallback path)
---------------------------------------------------------------------------

local function SafeReload()
	if InCombatLockdown() then
		WoWAI.reloadAfterCombat = nil
		if ui.status then
			ui.status:SetText("In combat - click Reload again after combat ends")
		end
		return
	end
	ReloadUI()
end

-- Explicit chat reload controls only. Never attach reloads to unrelated keys.
local keyCatcher = CreateFrame("Frame", "WoWAIKeyCatcher", UIParent)
keyCatcher:Hide()
function WoWAI.ArmAutoRefresh()
	keyCatcher:Hide()
end

---------------------------------------------------------------------------
-- Pixel strip (out)
---------------------------------------------------------------------------

local strip
local cellPool = {}

-- Scale so that one UI unit is exactly one physical pixel (see Blizzard's PixelUtil).
-- Resizing the game window changes the physical size, and a strip left at the old
-- scale draws cells the bridge cannot read, so this runs again on every display
-- or UI-scale change and before every strip is drawn.
function WoWAI.FitStrip()
	if not strip then return end
	local physH = 1080
	if GetPhysicalScreenSize then
		local _, h = GetPhysicalScreenSize()
		if h and h > 0 then physH = h end
	end
	local scale = 768 / physH
	if strip.wowaiScale ~= scale then
		strip:SetScale(scale)
		strip.wowaiScale = scale
	end
end

local function EnsureStrip()
	if strip then return strip end
	strip = CreateFrame("Frame", "WoWAIStrip", UIParent)
	strip:SetFrameStrata("TOOLTIP")
	strip:SetFrameLevel(10000)
	if strip.SetIgnoreParentScale then strip:SetIgnoreParentScale(true) end
	WoWAI.FitStrip()
	strip:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 0, 0)
	strip:SetSize(CELLS_PER_ROW * CELL, MAX_ROWS * CELL)
	strip:Hide()
	return strip
end

local function HideStrip()
	if strip then strip:Hide() end
	run.stripShown = nil
end

local function ShowStrip(id, payload)
	local cells = Codec.Encode(id % 65536, payload)
	local s = EnsureStrip()
	WoWAI.FitStrip()
	local rows = math.ceil(#cells / CELLS_PER_ROW)
	local total = rows * CELLS_PER_ROW
	for i = 1, total do
		local t = cellPool[i]
		if not t then
			t = s:CreateTexture(nil, "OVERLAY")
			t:SetSize(CELL, CELL)
			local c = (i - 1) % CELLS_PER_ROW
			local r = math.floor((i - 1) / CELLS_PER_ROW)
			t:SetPoint("TOPLEFT", s, "TOPLEFT", c * CELL, -r * CELL)
			cellPool[i] = t
		end
		local cr, cg, cb = Codec.CellColor(cells[i] or 0)
		t:SetColorTexture(cr, cg, cb, 1)
		t:Show()
	end
	for i = total + 1, #cellPool do
		cellPool[i]:Hide()
	end
	s:Show()
	run.stripShown = true
end

-- Record: session, chat, id, cwd, flags, name, [context,] text. Several records
-- per frame. The context field is only present when the flags carry "c", so the
-- bridge can tell it from a separator inside the text.
local function RecordFor(id, rec)
	local flags = Wire(rec.flags)
	local fields = { Wire(db.session), Wire(rec.chat), tostring(id), Wire(rec.cwd), flags, Wire(rec.name) }
	if rec.ctx ~= nil then
		fields[5] = flags == "" and "c" or (flags .. ";c")
		table.insert(fields, Wire(rec.ctx))
	end
	table.insert(fields, Wire(rec.text))
	return table.concat(fields, US)
end

-- Redraw the strip from every outbound message the bridge hasn't acknowledged.
local function RefreshStrip()
	run.stripOwner = nil
	local ids = {}
	for id, rec in pairs(run.outbound) do
		if not rec.acked then table.insert(ids, id) end
	end
	if #ids == 0 then
		HideStrip()
		return
	end
	table.sort(ids)
	-- Newer controls can interrupt a transfer. Resume from the saved cursor
	-- once they clear. Only the complete request receives an acknowledgement.
	local parts, size, latest = {}, 0, ids[#ids]
	for i = #ids, 1, -1 do
		local rec = run.outbound[ids[i]]
		local r = rec.frames and "" or RecordFor(ids[i], rec)
		if rec.frames or #r > Codec.MAX_PAYLOAD then
			if i ~= #ids then break end
			rec.frames = rec.frames or Codec.Fragment(latest, r)
			local owner = {}
			run.stripOwner = owner
			local function Rotate()
				if run.stripOwner ~= owner or rec.acked or run.outbound[latest] ~= rec then return end
				rec.part = (rec.part or 0) % #rec.frames + 1
				ShowStrip(latest, rec.frames[rec.part])
				WoWAI.UpdateStatus()
				C_Timer.After(0.85, Rotate)
			end
			Rotate()
			return
		end
		if size + #r > Codec.MAX_PAYLOAD then break end
		table.insert(parts, 1, r)
		size = size + #r + 1
	end
	ShowStrip(latest, table.concat(parts, RS))
end

---------------------------------------------------------------------------
-- Signals and slots (in)
---------------------------------------------------------------------------

-- Optional cheap poll: an empty .wav won't play, a valid one will. The bridge
-- fills sig/NNN.wav when reply NNN is ready. Self-disables if it misbehaves.
local signalAvailable = type(PlaySoundFile) == "function"
local signalStats = { checks = 0, hits = 0, lastHit = nil }

local function SoundValid(path)
	if not signalAvailable or not db.settings.signal then return false end
	signalStats.checks = signalStats.checks + 1
	local ok, willPlay, handle = pcall(PlaySoundFile, path, "Master")
	if not ok then
		signalAvailable = false
		signalStats.error = tostring(willPlay)
		return false
	end
	if willPlay and handle then pcall(StopSound, handle) end
	if willPlay then
		signalStats.hits = signalStats.hits + 1
		signalStats.lastHit = GetTime()
	end
	return willPlay and true or false
end

local function CheckSignal(kind, id)
	if run.signalUnreliable then return false end
	return SoundValid(string.format("Interface\\AddOns\\WoWAI\\%s\\%03d.wav", kind, SlotNumber(id)))
end

-- Heartbeat: the bridge flips act/NNN/kk.wav for the k-th action of message NNN.
local function ActPath(id, k)
	return string.format("Interface\\AddOns\\WoWAI\\act\\%03d\\%02d.wav", SlotNumber(id), k)
end

local function StartActivity(chat, id)
	local a = { next = 1, count = 0, startedAt = GetTime() }
	-- The bridge can't have written anything yet, so a valid first file means the
	-- client cached this slot number's files from an earlier use: don't trust them.
	if SoundValid(ActPath(id, 1)) then a.unreliable = true end
	run.act = run.act or {}
	run.act[chat.id] = a
end

-- Returns true if the counter moved.
local function PollActivity(chat)
	local a = run.act and run.act[chat.id]
	if not a or a.unreliable or not chat.pendingId then return false end
	local moved = false
	for _ = 1, 3 do
		if a.next > ACT_MAX then break end
		if not SoundValid(ActPath(chat.pendingId, a.next)) then break end
		a.count = a.count + 1
		a.next = a.next + 1
		a.last = GetTime()
		moved = true
	end
	return moved
end

-- Reply records work even when WoW caches the sound probes as unplayable.
-- Ignore repeated/older snapshots: rereading a slot is not new agent activity.
local function ApplyActivity(chat, activity)
	if type(activity) ~= "table" or type(activity.at_ms) ~= "number" or activity.at_ms ~= activity.at_ms then return end
	run.act = run.act or {}
	local a = run.act[chat.id] or { next=1, count=0, startedAt=GetTime() }
	if a.snapshotAt and activity.at_ms <= a.snapshotAt then return end
	local function nonnegative(value)
		return type(value) == "number" and value == value and value >= 0 and value < 1e15 and value or 0
	end
	local now = GetTime()
	a.snapshotAt = activity.at_ms
	a.bridgeEvents = math.floor(nonnegative(activity.events))
	a.startedAt = now - nonnegative(activity.elapsed_ms) / 1000
	if a.bridgeEvents > 0 then a.bridgeLast = now - nonnegative(activity.last_event_ago_ms) / 1000 else a.bridgeLast = nil end
	run.act[chat.id] = a
end

-- Bridge presence. Evidence the bridge is alive comes from several places:
-- presence beats, acks, slot data (which carries the bridge's clock), replies.
local function NotedBridge(at)
	at = at or GetTime()
	if not run.bridgeSeen or at > run.bridgeSeen then run.bridgeSeen = at end
	run.pixelFailed = nil
end

local function PresencePath(k)
	return string.format("Interface\\AddOns\\WoWAI\\presence\\%04d.wav", k)
end

-- Valid presence files form a prefix 1..k, so a binary search finds the head.
local function FindPresenceHead()
	local lo, hi = 0, PRESENCE_MAX
	while lo < hi do
		local mid = math.ceil((lo + hi) / 2)
		if SoundValid(PresencePath(mid)) then lo = mid else hi = mid - 1 end
	end
	return lo
end

local function PollPresence()
	if not signalAvailable or not db.settings.signal then return end
	run.presence = run.presence or { last = FindPresenceHead() }
	local p = run.presence
	for _ = 1, 3 do
		local k = (p.last % PRESENCE_MAX) + 1
		if not SoundValid(PresencePath(k)) then break end
		p.last = k
		p.beats = (p.beats or 0) + 1
		NotedBridge()
	end
end

-- Whether the 30-second presence beats can reach us at all. When they can't
-- (self-test failed, or signal checks turned off), the only evidence of the
-- bridge is a slot read: the idle poll below and the replies themselves.
local function PresenceWorks()
	return signalAvailable and db ~= nil and db.settings.signal
end

-- Returns state ("ok" | "stale" | "down" | "unknown"), a color and a description.
-- With presence beats the bridge is heard from every 30 s, so 90 s of silence is
-- suspicious. Without them the addon only hears from it every IDLE_POLL_SECONDS,
-- so the windows have to be wider or the light could never stay green between
-- messages and every reply would be followed by a Reconnect.
function WoWAI.BridgeState()
	local seen = run.bridgeSeen
	if not seen then
		return "unknown", 0.6, 0.6, 0.6, "Bridge: not seen yet this session"
	end
	local age = GetTime() - seen
	local okFor, staleFor = 90, 300
	if not PresenceWorks() then
		okFor, staleFor = IDLE_POLL_SECONDS + 120, IDLE_POLL_SECONDS * 2 + 120
	end
	if age < okFor then
		return "ok", 0.2, 0.9, 0.3, "Bridge: connected (seen " .. FmtDur(age) .. " ago)"
	elseif age < staleFor then
		return "stale", 0.95, 0.8, 0.2, "Bridge: last seen " .. FmtDur(age) .. " ago"
	end
	return "down", 0.9, 0.25, 0.25, "Bridge: not seen for " .. FmtDur(age) .. " - is the bridge running?"
end

-- Same icons the friends list uses for online / away / busy / offline.
local STATE_ICON = {
	ok = "Interface\\FriendsFrame\\StatusIcon-Online",
	stale = "Interface\\FriendsFrame\\StatusIcon-Away",
	down = "Interface\\FriendsFrame\\StatusIcon-DnD",
	unknown = "Interface\\FriendsFrame\\StatusIcon-Offline",
}

function WoWAI.UpdateDot()
	local state, _, _, _, tip = WoWAI.BridgeState()
	if run.pixelFailed then state = "down" end
	if not signalAvailable and signalStats.selftest then
		tip = tip .. "\n(sound-file channel unavailable: " .. signalStats.selftest .. "; using slot checks only)"
	end
	for _, dot in ipairs({ ui.dot, ui.miniDot }) do
		if dot then
			dot:SetTexture(STATE_ICON[state] or STATE_ICON.unknown)
			dot.tip = tip
		end
	end
end

-- Connected = the bridge has been seen recently. In pixel mode, sending needs this;
-- until then the Connect button takes the Send button's place. The reload
-- transport has no idea whether the bridge is there, so it never gates.
function WoWAI.IsConnected()
	if not db or db.settings.mode ~= "pixel" then return true end
	return WoWAI.BridgeState() == "ok" and not run.pixelFailed
end

-- Connect button: say hello to the bridge (it acks, refreshes the slots and
-- offers a restore), ignoring SayHello's throttle so a click always does something.
function WoWAI.Connect()
	if db.settings.mode ~= "pixel" then
		SafeReload()
		return
	end
	run.lastHelloAt = nil
	run.pixelFailed = nil
	run.connectFailed = nil
	run.connectingAt = GetTime()
	WoWAI.SayHello()
end

-- One word for the connection state, so Tick can tell when it changed.
local function ConnectionKey()
	if WoWAI.IsConnected() then return "ok" end
	if run.connectingAt then return "connecting" end
	if run.connectFailed then return "failed" end
	return WoWAI.BridgeState()
end

-- Called every tick: time out a Connect attempt, and redraw when the state flips
-- (light, button, status line, placeholder) without redrawing every tick.
function WoWAI.CheckConnection()
	if run.connectingAt then
		if WoWAI.IsConnected() then
			run.connectingAt, run.connectFailed = nil, nil
			-- A message typed while disconnected goes out now, without a second click,
			-- as long as the same chat is still in front and free.
			local queued = run.sendOnConnect
			run.sendOnConnect = nil
			local c = queued and ActiveChat()
			if c and c.id == queued.chat and not c.pendingId then
				if ui.input and Trim(ui.input:GetText() or "") == queued.text then ui.input:SetText("") end
				WoWAI.Send(queued.text, queued.allow)
			end
		elseif GetTime() - run.connectingAt > CONNECT_WAIT then
			run.connectingAt, run.connectFailed = nil, true
			run.sendOnConnect = nil -- the text is still in the box
		end
	elseif run.connectFailed and WoWAI.IsConnected() then
		run.connectFailed = nil
	end
	local key = ConnectionKey()
	if key ~= run.connKey then
		run.connKey = key
		WoWAI.Render()
	end
end

-- Swap Send and Connect depending on the state; part of UpdateStatus.
function WoWAI.UpdateConnect()
	if not ui.connect or not ui.send then return end
	local connected = WoWAI.IsConnected()
	ui.send:SetShown(connected)
	ui.connect:SetShown(not connected)
	if connected then return end
	if run.connectingAt then
		ui.connect:SetText("Connecting...")
		ui.connect:Disable()
	else
		ui.connect:SetText(WoWAI.BridgeState() == "stale" and "Reconnect" or "Connect")
		ui.connect:Enable()
	end
end

-- Prove the sound-file trick actually distinguishes empty from valid files on this
-- client before trusting it for presence, heartbeats and readiness signals.
local function SelfTestSignals()
	if not signalAvailable then
		signalStats.selftest = "PlaySoundFile missing"
		return
	end
	local emptyLooksValid = SoundValid("Interface\\AddOns\\WoWAI\\ctl\\empty.wav")
	local validLooksValid = SoundValid("Interface\\AddOns\\WoWAI\\ctl\\valid.wav")
	if emptyLooksValid then
		signalAvailable = false
		signalStats.selftest = "an empty file reports as playable"
	elseif not validLooksValid then
		signalAvailable = false
		signalStats.selftest = "a valid file reports as unplayable (files not indexed? restart WoW)"
	else
		signalStats.selftest = "passed"
	end
end

local function ActivityLine(chat)
	local a = run.act and run.act[chat.id]
	local now = GetTime()
	local started = (a and a.startedAt) or run.sentAt or now
	local s = "running " .. FmtDur(now - started)
	if a then
		local last
		if a.bridgeEvents ~= nil then
			s = s .. " - " .. a.bridgeEvents .. (a.bridgeEvents == 1 and " activity update" or " activity updates")
			last = a.bridgeLast
		elseif a.progressAt then
			s = s .. " - progress received"
			last = a.progressAt
		elseif not a.unreliable and a.count > 0 then
			s = s .. " - " .. a.count .. (a.count == 1 and " liveness beat" or " liveness beats")
			last = a.last
		end
		if last then
			local quiet = now - last
			s = s .. ", last " .. FmtDur(quiet) .. " ago"
			if quiet > 120 then s = s .. " (waiting for another update)" end
		elseif now - started > 60 then
			s = s .. ", waiting for an agent update"
		end
	end
	return s
end

local function FreeSlot()
	-- Addons cannot unload until /reload, so the already-loaded prefix is stable.
	for i = run.slotCursor or 1, SLOT_COUNT do
		local name = SlotName(i)
		if not C_AddOns.IsAddOnLoaded(name) then
			run.slotCursor = i
			return name, i
		end
	end
end

local function ScheduleNextPoll()
	local idx = (run.polls or 0) + 1
	local t = POLL_SCHEDULE[idx]
	if not t then
		t = POLL_SCHEDULE[#POLL_SCHEDULE] + POLL_TAIL * (idx - #POLL_SCHEDULE)
	end
	run.nextPollAt = (run.sentAt or GetTime()) + t
end

local Finish -- defined below

-- The bridge has read this record: whatever game context rode on it is now
-- what the bridge knows, so later messages only carry it again if it changes.
local function NoteAcked(rec)
	rec.acked = true
	if rec.ctx ~= nil then run.contextSent = rec.ctx end
end

local function MarkAcked(id)
	local rec = run.outbound[id]
	if rec and not rec.acked then
		NoteAcked(rec)
		RefreshStrip()
	end
	NotedBridge()
end

-- Dispatch a list of reply records to the chats waiting for them.
local function ApplyReplies(replies)
	local matched = false
	for _, r in ipairs(replies or {}) do
		local c = FindChat(r.chat)
		if c and c.pendingId and r.id == c.pendingId then
			matched = true
			MarkAcked(r.id)
			ApplyActivity(c, r.activity)
			local denied = type(r.denied) == "table" and #r.denied > 0 and r.denied or nil
			if r.status == "done" then
				Finish(c, "assistant", r.text or "", denied, r.agent, r.summary, WoWAI.CleanMacros(r.macros), r.research or c.liveResearch, r.resources, r.speech_key)
			elseif r.status == "error" then
				Finish(c, "system", "Bridge error: " .. tostring(r.text), denied, r.agent, nil, nil, r.research or c.liveResearch, r.resources)
			elseif r.status == "stopped" then
				c.resetNext = true
				Finish(c, "system", r.text or "Stopped. Send a new message to continue.", nil, r.agent, nil, nil, r.research or c.liveResearch)
			elseif r.status == "working" then
				local a = run.act and run.act[c.id]
				if a and r.text ~= c.progress and type(r.text) == "string" and r.text ~= "" then a.progressAt = GetTime() end
				c.progress = r.text
				if type(r.research) == "table" then c.liveResearch = r.research end
			end
		end
	end
	return matched
end

local function ApplyControlAcks(data)
	for _, a in ipairs(data.control_acks or {}) do
		if a.session == db.session then
			local rec = run.outbound[a.id]
			if rec and (rec.models or rec.cancel) then
				MarkAcked(a.id)
				if rec.models then run.modelsPollAt = nil end
			end
			for chatId, stop in pairs(db.stops) do
				if stop.id == a.id then db.stops[chatId] = nil end
			end
			if db.outbox and db.outbox.id == a.id and db.outbox.cancel then db.outbox = nil end
		end
	end
end

-- The bridge keeps every chat's transcript. After the client wipes our saved data,
-- it sends them back once, addressed to our new session token.
local function ImportRestore(r)
	if type(r) ~= "table" or r.token ~= db.session or db.restored then return end
	db.restored = true
	local added = 0
	local current = ActiveChat()
	for _, rc in ipairs(r.chats or {}) do
		-- Skip chats deleted here that the bridge hasn't been told about yet.
		if type(rc) == "table" and rc.id and not FindChat(rc.id) and not db.forget[rc.id] and #db.chats < MAX_CHATS then
			local chat = {
				id = rc.id,
				name = (rc.name and rc.name ~= "") and rc.name or ("Chat " .. (#db.chats + 1)),
				cwd = rc.cwd or DEFAULT_CWD,
				agent = rc.agent or "",
				model = rc.model and rc.model ~= "" and rc.model or nil,
				variant = rc.variant and rc.variant ~= "" and rc.variant or nil,
				effort = rc.effort and rc.effort ~= "" and rc.effort or nil,
				restrict = rc.restrict or nil,
				history = {},
				unread = 0,
				created = time(),
			}
			for _, m in ipairs(rc.messages or {}) do
				local role, agent = m.role, m.agent
				if role == "claude" then role, agent = "assistant", agent or "claude" end -- an older bridge's transcript
				if agent == "" then agent = nil end
				local macros = role == "assistant" and WoWAI.CleanMacros(m.macros) or nil
				table.insert(chat.history, { role = role, text = m.text, id = m.id, t = m.t, agent = agent, macros = macros, research = m.research, resources = m.resources, speech_key = m.speech_key })
			end
			-- Keep the chat we're currently using last so it stays where it was.
			table.insert(db.chats, math.max(1, #db.chats), chat)
			added = added + 1
		end
	end
	run.restoring = nil
	if added > 0 then
		if current and #current.history <= 2 then
			for _, ch in ipairs(db.chats) do
				if ch ~= current and ch.name == current.name then current.name = "New chat" end
			end
		end
		AddHistory(current, "system", "Restored " .. added .. " chat(s) from the bridge after the game reset the saved data.")
		WoWAI.RenderChatList()
	end
end

local function RestoreMacroOffers(offers)
	for _, offer in ipairs(offers or {}) do
		local c = FindChat(offer.chat)
		if c and type(offer.speech_key) == "string" and offer.speech_key ~= "" then
			for _, m in ipairs(c.history) do
				if m.role == "assistant" and m.speech_key == offer.speech_key and not m.macros then
					m.macros = WoWAI.CleanMacros(offer.macros)
					break
				end
			end
		end
	end
end

local function TryLoadSlot(why)
	local name, slotIndex = FreeSlot()
	if not name then
		run.slotsExhausted = true
		WoWAI.ArmAutoRefresh()
		WoWAI.UpdateStatus()
		return
	end
	WoWAI_SlotData = nil
	local loaded, reason = C_AddOns.LoadAddOn(name)
	if not loaded then
		run.slotError = reason
		if reason == "MISSING" or reason == "DISABLED" then
			run.slotsMissing = true
			WoWAI.ArmAutoRefresh()
		end
		WoWAI.UpdateStatus()
		return
	end
	run.slotCursor = slotIndex + 1
	run.slotsUsed = (run.slotsUsed or 0) + 1
	run.polls = (run.polls or 0) + 1
	ScheduleNextPoll()
	local data = WoWAI_SlotData
	if type(data) == "table" and type(data.now) == "number" then
		-- The bridge's clock and ours are the same machine; translate to GetTime().
		NotedBridge(GetTime() - (time() - data.now))
	end
	if type(data) == "table" and type(data.cwd) == "string" and data.cwd ~= "" then run.bridgeCwd = data.cwd end
	if type(data) == "table" then
		if type(data.agent) == "string" and data.agent ~= "" then run.bridgeAgent = data.agent end
		if type(data.agents) == "table" and #data.agents > 0 then run.bridgeAgents = data.agents end
		if type(data.sign_in_agents) == "table" then run.signInAgents = data.sign_in_agents end
	end
	local matched = ApplyReplies(type(data) == "table" and data.replies or nil)
	if type(data) == "table" and type(data.model_catalogs) == "table" then WoWAI.ReceiveModelCatalogs(data.model_catalogs) end
	if type(data) == "table" and type(data.connection_reports) == "table" then WoWAI.ReceiveConnectionReports(data.connection_reports) end
	if type(data) == "table" and type(data.speech) == "table" then run.speech = data.speech; if WoWAI.RefreshVoiceSettings then WoWAI.RefreshVoiceSettings() end end
	if type(data) == "table" then
		for _, a in ipairs(data.speech_acks or {}) do
			local rec = run.outbound[a.id]
			if a.session == db.session and rec and rec.voice then MarkAcked(a.id); run.voicePollAt = nil end
		end
		ApplyControlAcks(data)
	end
	if type(data) == "table" and data.restore then ImportRestore(data.restore) end
	if type(data) == "table" then RestoreMacroOffers(data.macro_history) end
	if type(data) == "table" and data.map and WoWAIMap then WoWAIMap.Sync(data.map) end
	if why == "signal" and not matched then
		run.signalUnreliable = true
	end
	WoWAI.Render()
end

local function Tick()
	if not db then return end
	local now = GetTime()
	PollPresence()
	-- Without presence beats, the only evidence is a slot read; spend one every
	-- IDLE_POLL_SECONDS while idle so the light still reflects reality (and stays
	-- green while the bridge is up: BridgeState allows for this interval).
	if not PresenceWorks() and db.settings.mode == "pixel" and not AnyPending()
		and now - (run.lastIdlePoll or -1e9) >= IDLE_POLL_SECONDS then
		run.lastIdlePoll = now
		TryLoadSlot("idle")
	end
	WoWAI.UpdateDot()
	WoWAI.CheckConnection()
	if db.settings.mode ~= "pixel" then return end
	if WoWAI.PollSettingsCatalogs then WoWAI.PollSettingsCatalogs() end
	if run.voicePollAt and now >= run.voicePollAt then run.voicePollAt = nil; TryLoadSlot("voice") end
	-- Speech finishes after its Play control has already been acknowledged.
	-- Continue bounded polling while it is busy so late phase/completion updates
	-- reach the window and its Play buttons become usable again.
	if run.speech and (run.speech.busy or run.speech.warming) and now >= (run.nextVoiceStatusPoll or 0) then
		run.nextVoiceStatusPoll = now + 5; TryLoadSlot("voice-status")
	elseif run.speech and not run.speech.busy and not run.speech.warming then run.nextVoiceStatusPoll = nil end
	if run.modelsPollAt and now >= run.modelsPollAt then run.modelsPollAt = nil; TryLoadSlot("models") end
	if run.stopPollAt and now >= run.stopPollAt then run.stopPollAt = now + 3; TryLoadSlot("stop") end
	if not next(db.stops) then run.stopPollAt = nil end
	if run.modelsRefresh then run.modelsRefresh = nil; TryLoadSlot("models") end
	local changed = false
	if run.helloPollAt and now >= run.helloPollAt then
		run.helloPollAt = nil
		TryLoadSlot("hello")
		-- Whatever that slot held, the wait is over.
		if run.restoring then
			run.restoring = nil
			WoWAI.Render()
		end
	end
	if run.restoring and now - run.restoring > 25 then
		run.restoring = nil
		WoWAI.Render()
	end
	for id, rec in pairs(run.outbound) do
		if not rec.acked and CheckSignal("ack", id) then
			NoteAcked(rec)
			if rec.voice then run.voiceRefresh = true end
			if rec.models then run.modelsRefresh = true; run.modelsPollAt = nil end
			if rec.cancel then run.stopPollAt = now end
			if rec.voice then run.voicePollAt = nil end
			changed = true
			NotedBridge()
		end
		-- A hello only needs the bridge to have been seen; it never escalates.
		-- A forget is the same, but the bridge must have been seen a moment after
		-- the record went up, so it had a chance to read it.
		if (rec.hello or rec.forget) and not rec.acked and run.bridgeSeen and run.bridgeSeen >= rec.sentAt + (rec.forget and 2 or 0) then
			NoteAcked(rec)
			changed = true
		end
		if rec.acked then
			if rec.forget then db.forget[rec.forget] = nil end
			run.outbound[id] = nil
			changed = true
		elseif rec.hello and now - rec.sentAt >= 20 then
			run.outbound[id] = nil
			changed = true
		elseif now - rec.sentAt >= STRIP_SECONDS + (rec.frames and #rec.frames or 0) then
			rec.tries = (rec.tries or 1) + 1
			if rec.tries <= STRIP_TRIES then
				-- Nobody picked it up: show it again.
				rec.sentAt = now
				changed = true
			elseif rec.forget then
				-- The bridge is away; db.forget keeps it for the next hello.
				run.outbound[id] = nil
				changed = true
			elseif rec.models then
				run.outbound[id] = nil
				changed = true
			else
				-- Give up on pixels for this message; the reload path still has it.
				run.outbound[id] = nil
				run.pixelFailed = true
				changed = true
				WoWAI.ArmAutoRefresh()
			end
		end
	end
	if changed then
		RefreshStrip()
		WoWAI.UpdateStatus()
	end
	if run.voiceRefresh then run.voiceRefresh = nil; TryLoadSlot("voice") end
	if not AnyPending() then return end
	local moved = false
	for _, c in ipairs(db.chats) do
		if c.pendingId and PollActivity(c) then moved = true end
	end
	if moved then WoWAI.UpdateStatus() end -- Heartbeats do not change the transcript.
	for _, c in ipairs(db.chats) do
		if c.pendingId and CheckSignal("sig", c.pendingId) then
			TryLoadSlot("signal")
			return
		end
	end
	if run.nextPollAt and now >= run.nextPollAt then
		TryLoadSlot("schedule")
	end
end

-- Pull whatever bridge.js last wrote into Inbox.lua (the reload path).
local function ProcessInbox()
	local inbox = WoWAI_Inbox
	if type(inbox) ~= "table" then return end
	if type(inbox.cwd) == "string" and inbox.cwd ~= "" then run.bridgeCwd = inbox.cwd end
	if type(inbox.agent) == "string" and inbox.agent ~= "" then run.bridgeAgent = inbox.agent end
	if type(inbox.agents) == "table" and #inbox.agents > 0 then run.bridgeAgents = inbox.agents end
	if type(inbox.sign_in_agents) == "table" then run.signInAgents = inbox.sign_in_agents end
	if type(inbox.speech) == "table" then run.speech = inbox.speech end
	if type(inbox.model_catalogs) == "table" then WoWAI.ReceiveModelCatalogs(inbox.model_catalogs) end
	if type(inbox.connection_reports) == "table" then WoWAI.ReceiveConnectionReports(inbox.connection_reports) end
	ApplyControlAcks(inbox)
	ApplyReplies(inbox.replies)
	if inbox.restore then ImportRestore(inbox.restore) end
	RestoreMacroOffers(inbox.macro_history)
	if inbox.map and WoWAIMap then WoWAIMap.Sync(inbox.map) end
end

Finish = function(chat, role, text, denied, agent, summary, macros, research, resources, speechKey)
	AddHistory(chat, role, text, chat.pendingId, denied, agent, macros, research, resources)
	if db.outbox and db.outbox.id == chat.pendingId then db.outbox = nil end
	if chat.pendingId then run.outbound[chat.pendingId] = nil end
	if role == "assistant" then chat.history[#chat.history].speech_key = speechKey end
	chat.pendingId = nil
	chat.progress = nil
	chat.liveResearch, chat.pendingResearchView = nil, nil
	RefreshStrip()
	if run.act then run.act[chat.id] = nil end
	NotedBridge()
	local visible = ui.frame and ui.frame:IsShown() and db.activeChat == chat.id
	if not visible then
		chat.unread = (chat.unread or 0) + 1
	end
	if not AnyPending() then
		keyCatcher:Hide()
	end
	if visible and ui.input and chat.draft and chat.draft ~= "" then
		ui.input:SetText(chat.draft)
		chat.draft = nil
	end
	WoWAI.Render()
	WoWAI.Notify(chat, text, agent, summary)
end

---------------------------------------------------------------------------
-- Game context and links
---------------------------------------------------------------------------

-- The agent only sees text, so two things about the game are spelled out for it:
-- who is asking (the character, where they are; sent with the hello and again
-- when it changes, and put into the agent's system prompt by the bridge), and
-- what the player shift-clicked into the message (item, spell and quest links
-- are meaningless markup to the agent; their tooltips are what the player sees).
-- Every game API here is optional: whatever the client lacks is left out.

local CONTEXT_MAX = 900 -- bytes of context per record; the strip has ~3.2 KB for everything
local LINK_LINES_MAX = 30 -- tooltip lines kept per link
local LINK_BYTES_MAX = 900 -- bytes kept per link

-- Call a game API that may not exist or may throw, and get its returns or nothing.
local function Try(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, a, b, c, d, e, f, g = pcall(fn, ...)
	if ok then return a, b, c, d, e, f, g end
end

local function Money(copper)
	copper = tonumber(copper) or 0
	local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
	if g > 0 then return g .. "g " .. s .. "s " .. c .. "c" end
	if s > 0 then return s .. "s " .. c .. "c" end
	return c .. "c"
end

-- A few lines about the game and the character, as the bridge will show them to the agent.
-- Profession and secondary skill lines by skill id (vanilla ids).
local PROFESSION_SKILL_IDS = {
	[164] = true, [165] = true, [171] = true, [182] = true, [186] = true, [197] = true, [202] = true,
	[333] = true, [393] = true, [129] = true, [185] = true, [356] = true,
}

-- The character's skill lines as { name, isHeader, rank, maxRank, skillID }.
-- Forever only has C_SkillInfo (one table per line); the classic globals
-- (multiple returns) are the fallback for other clients.
function WoWAI.SkillLines()
	local out = {}
	if C_SkillInfo and C_SkillInfo.GetNumSkillLines then
		local n = Try(C_SkillInfo.GetNumSkillLines)
		local seen = {}
		for i = 1, (type(n) == "number" and n or 0) do
			local sk = Try(C_SkillInfo.GetSkillLineInfo, i)
			-- Child lines (parentSkillLineID ~= 0) repeat their parent; Blizzard's
			-- skills frame skips them too.
			if type(sk) == "table" and type(sk.name) == "string" and (sk.parentSkillLineID or 0) == 0 then
				local key = sk.isHeader and ("h:" .. sk.name) or (sk.skillID or sk.name)
				if not seen[key] then
					seen[key] = true
					out[#out + 1] = { name = sk.name, isHeader = sk.isHeader, rank = sk.rank, maxRank = sk.maxRank, skillID = sk.skillID }
				end
			end
		end
		return out
	end
	local n = Try(GetNumSkillLines)
	for i = 1, (type(n) == "number" and n or 0) do
		local sname, isHeader, _, rank, _, _, maxRank = Try(GetSkillLineInfo, i)
		if type(sname) == "string" then
			out[#out + 1] = { name = sname, isHeader = isHeader and true or false, rank = rank, maxRank = maxRank }
		end
	end
	return out
end

function WoWAI.GameContext()
	-- Chat sender metadata only; no equipment, stats, location or quest reads.
	local function clean(value)
		return type(value) == "string" and value:gsub("[%c]", " "):sub(1, 160) or ""
	end
	local name = clean(UnitName and UnitName("player"))
	local realm = clean(GetRealmName and GetRealmName())
	if name == "" then return "" end
	return "Chat sender (addon-reported identity):\nCharacter: " .. name .. "\nRealm: " .. (realm ~= "" and realm or "unknown")
end

-- Read a link's tooltip off a hidden GameTooltip, one line per row.
local scanTip
local function TooltipLines(payload)
	if not scanTip then
		scanTip = CreateFrame("GameTooltip", "WoWAIScanTip", UIParent, "GameTooltipTemplate")
	end
	scanTip:SetOwner(UIParent, "ANCHOR_NONE")
	scanTip:ClearLines()
	local lines = {}
	if pcall(scanTip.SetHyperlink, scanTip, payload) then
		for i = 1, math.min(scanTip:NumLines() or 0, LINK_LINES_MAX) do
			local left = _G["WoWAIScanTipTextLeft" .. i]
			local right = _G["WoWAIScanTipTextRight" .. i]
			local l = Trim(tostring((left and left:GetText()) or ""))
			local r = Trim(tostring((right and right:IsShown() and right:GetText()) or ""))
			if r ~= "" then l = l .. "  " .. r end
			if l ~= "" then table.insert(lines, l) end
		end
	end
	scanTip:Hide()
	return lines
end

-- What a link is, in words: "item 2140 (Uncommon)", "spell 1978", "quest 176".
local function DescribeLink(payload)
	local kind, id = payload:match("^(%a+):(%d+)")
	if not kind then return payload:match("^(%a+)") or "link" end
	local s = kind .. " " .. id
	if kind == "item" then
		local _, _, quality = Try((C_Item and C_Item.GetItemInfo) or GetItemInfo, payload)
		local desc = type(quality) == "number" and _G["ITEM_QUALITY" .. quality .. "_DESC"]
		if desc then s = s .. " (" .. desc .. ")" end
	end
	return s
end

-- Turn the links in a message into text the agent can use: each becomes [Name]
-- in place, and a block at the end lists what the tooltip says about it.
-- Returns the new text and the number of links found.
function WoWAI.ExpandLinks(text)
	local links, seen = {}, {}
	local function Take(payload, name)
		if not seen[payload] then
			seen[payload] = true
			table.insert(links, { payload = payload, name = name })
		end
		return "[" .. name .. "]"
	end
	-- Coloured links first (|cAARRGGBB|H...|h[Name]|h|r), then bare ones.
	local out = text:gsub("|c%x%x%x%x%x%x%x%x|H([^|]+)|h%[([^%]]*)%]|h|r", Take)
	out = out:gsub("|H([^|]+)|h%[([^%]]*)%]|h", Take)
	if #links == 0 then return text, 0 end
	local blocks = {}
	for _, l in ipairs(links) do
		local head = "[" .. l.name .. "] " .. DescribeLink(l.payload)
		local body = table.concat(TooltipLines(l.payload), "\n  ")
		local block = body ~= "" and (head .. "\n  " .. body) or head
		if #block > LINK_BYTES_MAX then block = Codec.Prefix(block, LINK_BYTES_MAX) .. "..." end
		table.insert(blocks, block)
	end
	return out .. "\n\n--- Linked from the game ---\n" .. table.concat(blocks, "\n"), #links
end

---------------------------------------------------------------------------
-- Sending
---------------------------------------------------------------------------

-- allow: optional list of permission rules to grant before this message runs.
function WoWAI.Send(text, allow)
	local c = ActiveChat()
	if not c then return end
	text = Trim(text or "")
	if db.settings.mode == "reload" and db.stops[c.id] then
		if text ~= "" then c.draft = text; if ui.input then ui.input:SetText(text) end end
		print("WoWAI: Stop is awaiting bridge confirmation. Keep your draft and click Reload to check, then Send.")
		return
	end
	if c.pendingId then
		-- Typing while waiting: keep the draft, and check for the reply.
		if text ~= "" then c.draft = text end
		if db.settings.mode == "pixel" and not (run.slotsExhausted or run.slotsMissing) then
			TryLoadSlot("manual")
		else
			SafeReload()
		end
		return
	end
	if text == "" then return end
	if not WoWAI.IsConnected() then
		-- Not connected: the message stays in the box and we try to connect;
		-- CheckConnection sends it the moment the light turns green. If the bridge
		-- never answers, the text is still in the box for a later try.
		if ui.input then ui.input:SetText(text) end
		run.sendOnConnect = { chat = c.id, text = text, allow = allow }
		if not run.connectingAt then WoWAI.Connect() end
		WoWAI.Toggle(true)
		return
	end
	-- Shift-clicked links become [Name] plus their tooltip, which is what the agent can read.
	local draft = text
	text = WoWAI.ExpandLinks(text)
	local ctx = WoWAI.GameContext()
	-- Every message carries its own sender, including after an alt switch.

	local id = db.lastSeq + 1
	local tokens = {}
	if c.resetNext then table.insert(tokens, "n") end
	if c.agent and c.agent ~= "" then table.insert(tokens, "agent=" .. c.agent) end
	local options = ChatOptions(c)
	if options ~= "" then table.insert(tokens, "opts=" .. ToHex(options)) end
	local allowHex
	if type(allow) == "table" and #allow > 0 then
		table.insert(tokens, "allow=" .. table.concat(allow, ","))
		allowHex = ToHex(table.concat(allow, US))
	end
	local flags = table.concat(tokens, ";")
	local rec = { chat = c.id, cwd = c.cwd, flags = flags, name = c.name, text = text, ctx = ctx, sentAt = GetTime() }
	if #text > Codec.MAX_PROMPT or #RecordFor(id, rec) > Codec.MAX_RECORD then
		c.draft = draft
		if ui.input then ui.input:SetText(draft) end
		AddHistory(c, "system", "Draft kept. WoWAI accepts up to 256 KiB per prompt including linked tooltips and 288 KiB including message metadata. This prompt uses " .. #text .. " bytes.")
		WoWAI.Render()
		return
	end
	db.lastSeq = id
	c.pendingOptions, c.pendingAgent, c.pendingContext = options, c.agent or "", ctx
	local newSession = c.resetNext and true or nil
	c.resetNext = nil
	db.outbox = {
		id = id,
		session = db.session,
		chat = c.id,
		text = ToHex(text),
		cwd = ToHex(c.cwd),
		ctx = ctx and ToHex(ctx) or nil,
		agent = (c.agent and c.agent ~= "") and c.agent or nil,
		allow = allowHex,
		newSession = newSession,
		options = options ~= "" and ToHex(options) or nil,
		t = time(),
	}
	c.pendingId = id
	c.liveResearch, c.pendingResearchView = nil, nil
	ui.forceLatest = true
	c.draft = nil
	c.progress = nil
	AddHistory(c, "user", text, id)
	-- A chat still carrying its default name takes its title from the first message
	-- you send (system notes like "/wow-ai cd" before it don't count).
	if c.name:match("^Chat %d+$") then
		local first = true
		for _, m in ipairs(c.history) do
			if m.role == "user" and m.id ~= id then first = false break end
		end
		if first then c.name = AutoTitle(text) or c.name end
	end
	db.settings.shown = true

	if db.settings.mode == "pixel" then
		rec.name = c.name
		run.outbound[id] = rec
		run.sentAt = GetTime()
		run.polls = 0
		StartActivity(c, id)
		ScheduleNextPoll()
		RefreshStrip()
		WoWAI.Render()
	else
		SafeReload()
	end
end

-- Cancellation is a transport control, never a model instruction. Keep the
-- request until acknowledgement so /reload cannot accidentally resurrect it.
function WoWAI.Stop()
	local c = ActiveChat()
	if not c then return end
	if run.sendOnConnect and run.sendOnConnect.chat == c.id then
		run.sendOnConnect = nil
		WoWAI.UpdateStatus()
	end
	local target = c.pendingId
	if not target then return end
	db.lastSeq = db.lastSeq + 1
	local id = db.lastSeq
	db.stops[c.id] = { id = id, target = target }
	run.outbound[target] = nil
	run.outbound[id] = { chat=c.id, cwd=c.cwd, flags="cancel=" .. target, name=c.name, text="", cancel=target, sentAt=GetTime() }
	db.outbox = { id=id, session=db.session, chat=c.id, cwd=ToHex(c.cwd or ""), text="", cancel=target }
	AddHistory(c, "system", "Stop requested for #" .. target .. ". You can write your next message.", target)
	c.pendingId, c.progress, c.liveResearch, c.pendingResearchView = nil, nil, nil, nil
	c.resetNext = true
	if run.act then run.act[c.id] = nil end
	if not AnyPending() then keyCatcher:Hide() end
	if ui.input and c.draft and Trim(ui.input:GetText()) == "" then ui.input:SetText(c.draft) end
	c.draft = nil
	run.stopPollAt = GetTime() + 1
	RefreshStrip()
	WoWAI.Render()
	if db.settings.mode == "reload" then SafeReload() end
end

-- Forget: a record with no text telling the bridge a chat was deleted, so it drops
-- the transcript (which a later restore would otherwise bring back) and the
-- agent session. db.forget keeps the id until the bridge acks, so a delete made
-- while the bridge was away is sent again with the next hello.
-- Explicit audio requests use the existing transport; they are never agent prompts.
function WoWAI.SpeechInfo()
	return run.speech or { enabled = false, mode = "summary", volume = 70, rate = 0, voice = "", error = "Connect to refresh voice status." }
end
local function ModelRefreshFor(chatId)
 local outbox = db.outbox
 if outbox and outbox.models and outbox.chat == chatId and outbox.started then return outbox end
 return run.modelRefreshes[chatId]
end
function WoWAI.ReceiveModelCatalogs(catalogs)
 db.modelCatalogs = db.modelCatalogs or {}
 for _, v in ipairs(catalogs or {}) do
  -- Never mistake a legacy ten-row response for a complete catalog.
  if v.complete and type(v.agent) == "string" then
   local old = db.modelCatalogs[v.agent]
   if v.status == "ready" or not old or old.status ~= "ready" then db.modelCatalogs[v.agent] = v
   elseif v.status == "error" then old.error = v.error end
  elseif v.chat and (v.status == "ready" or v.status == "error") then
   local request = ModelRefreshFor(v.chat)
   if request and not request.check and request.id == v.request_id then
    run.modelRefreshes[v.chat] = nil
    if db.outbox == request then db.outbox = nil end
   end
  end
 end
 if WoWAI.RefreshChatSettings then WoWAI.RefreshChatSettings() end
end
function WoWAI.ReceiveConnectionReports(reports)
 for _, report in ipairs(reports) do
  local request = report.session == db.session and ModelRefreshFor(report.chat)
  if request and request.check and request.id == report.id and type(report.text) == "string" then
   run.connectionReports[report.chat] = report.text
   run.modelRefreshes[report.chat] = nil
   if db.outbox == request then db.outbox = nil end
  end
 end
 if WoWAI.RefreshChatSettings then WoWAI.RefreshChatSettings() end
end
function WoWAI.InsertPromptDraft(text)
 local c=ActiveChat();if not c or type(text)~="string" or text=="" then return end
 local previous=ui.input and ui.input:GetText() or c.draft or ""
 local draft=previous..(previous~="" and "\n\n" or "")..text
 WoWAI.Toggle(true)
 c.draft=nil;ui.input:SetText(draft);ui.input:SetFocus()
end
function WoWAI.ChatSettingsContext(id)
 local c = id and FindChat(id) or ActiveChat()
 local agent = ChatAgent(c)
 local source = db and db.modelCatalogs and db.modelCatalogs[agent]
 local view
 if source then
  view = {}; for k,v in pairs(source) do view[k] = v end
  local filter = run.modelFilters and c and run.modelFilters[c.id] or {}
  local query = string.lower(filter.query or "")
  local items = {}
  for _, m in ipairs(source.items or {}) do
   if c and m.id == (c.model or source.default_model) then view.selected = m end
   if (not filter.free or m.free) and (query == "" or string.find(string.lower(m.id .. " " .. m.name .. " " .. (m.description or "")), query, 1, true)) then items[#items+1] = m end
  end
  table.sort(items,function(a,b) if a.free ~= b.free then return a.free == true end; if a.name == b.name then return a.id < b.id end; return a.name < b.name end)
  view.total = #items; view.pages = math.max(1,math.ceil(#items/10)); view.page = math.min(view.pages,filter.page or 1)
  view.items = {}; for i=(view.page-1)*10+1,math.min(view.page*10,#items) do view.items[#view.items+1] = items[i] end
 end
 local request = c and ModelRefreshFor(c.id)
 local refreshing = request and request.started and time() - request.started < 120
 local timedOut = request and not refreshing and not request.error
 local refreshError = request and (request.error or (timedOut and "Model refresh timed out. Check the bridge and try again."))
 local checkReport = c and run.connectionReports[c.id]
 if request and request.check then
  checkReport = request.error
  if refreshing then
   if request.check == "sign-in" then
    checkReport = "Opening sign-in on your desktop..."
   else
    checkReport = db.settings.mode == "reload" and "Checking connection. Reload the UI again to receive the report." or "Checking connection..."
   end
  elseif timedOut then
   checkReport = select(5, WoWAI.BridgeState()) .. "\nNo diagnostic reply arrived. Check that the bridge is running the current version and that reply slots are available."
  end
  refreshError = nil
 end
 return c, db and db.settings, view, run.bridgeAgents or {}, agent, run.bridgeAgent, refreshing, refreshError, checkReport, request and request.check
end
local function SendSettingsRequest(c, payload, check)
 local request = ModelRefreshFor(c.id)
 if request and request.started and time() - request.started < 120 then return end
 local reload = db.settings.mode == "reload"
 if reload and (AnyPending() or InCombatLockdown()) then
  local error = AnyPending() and "Wait for the pending reply before using reload transport." or "Try again after combat ends."
  run.modelRefreshes[c.id] = {error=error,check=check}
  return
 end
 local outbox = db.outbox
 if reload and outbox and outbox.models and outbox.started and time() - outbox.started < 120 then
  run.modelRefreshes[c.id] = {error="A settings request is pending. Reload the UI to receive its results.",check=check}
  return
 end
 db.lastSeq = db.lastSeq + 1
 local requestId = db.lastSeq
 if check then run.connectionReports[c.id] = nil end
 if reload then
  db.outbox = {id=requestId,session=db.session,chat=c.id,cwd=ToHex(c.cwd or ""),text=ToHex(payload),models=true,started=time(),check=check}
  SafeReload()
 else
  run.modelRefreshes[c.id] = {id=requestId,started=time(),check=check}
  run.outbound[requestId] = {chat=c.id,cwd=c.cwd,flags="models",name=c.name,text=payload,sentAt=GetTime(),models=true}
  run.modelsPollAt = GetTime() + 4
  RefreshStrip()
 end
end
function WoWAI.RequestModels(id, query, page, refresh, free)
 local c = id and FindChat(id) or ActiveChat(); if not c then return end
 run.modelFilters = run.modelFilters or {}
 run.modelFilters[c.id] = {query=tostring(query or ""):sub(1,100),page=math.max(1,math.floor(tonumber(page) or 1)),free=free==true}
 if refresh then SendSettingsRequest(c, '{"agent":' .. JSONString(ChatAgent(c)) .. ',"refresh":true,"complete":true}') end
end
function WoWAI.CheckProviderConnection(id)
 local c = id and FindChat(id) or ActiveChat(); if not c then return end
 local options = ChatOptions(c)
 SendSettingsRequest(c, '{"agent":' .. JSONString(ChatAgent(c)) .. ',"connection_check":true,"build":' ..
  JSONString(ADDON_BUILD) .. ',"options":' .. (options ~= "" and options or "{}") .. '}', "connection")
end
function WoWAI.CanSignIn(agent)
 for _, id in ipairs(run.signInAgents or {}) do
  if id == agent then return true end
 end
 return false
end
function WoWAI.RequestAgentSignIn(id)
 local c = id and FindChat(id) or ActiveChat(); if not c then return end
 local agent = ChatAgent(c)
 if WoWAI.CanSignIn(agent) then
  SendSettingsRequest(c, '{"agent":' .. JSONString(agent) .. ',"sign_in":true}', "sign-in")
 end
end
function WoWAI.SyncModelCatalogs()
 if db.settings.mode ~= "pixel" then return end
 if GetTime() < (run.nextCatalogRead or 0) then return end
 run.nextCatalogRead = GetTime()+10
 TryLoadSlot("catalogs")
end
function WoWAI.Voice(op, value, chatId)
	local allowed = { on=true, off=true, stop=true, summary=true, full=true, volume=true, rate=true, name=true, character=true, status=true, listen=true, listenfull=true, preview=true }
	if not allowed[op] then print("WoWAI voice: on/off, stop, summary/full, volume 0-100, rate -10 to 10, name <Windows voice>, listen/listenfull, status"); return end
	value = tostring(value or "")
	if #value > 120 or value:find("[%c]") then print("WoWAI voice: invalid value."); return end
	local c = chatId and FindChat(chatId) or ActiveChat()
	if not c then return end
	if db.settings.mode == "reload" and AnyPending() then print("WoWAI voice: wait for the pending reply before using reload transport."); return end
	db.lastSeq = db.lastSeq + 1
	if db.settings.mode == "reload" then
		db.outbox = { id=db.lastSeq, session=db.session, chat=c.id, text=ToHex(value), cwd=ToHex(c.cwd or ""), voice=op }
		SafeReload() -- only this explicit player action requests a reload
	else
		run.outbound[db.lastSeq] = { chat=c.id, cwd=c.cwd, flags="voice=" .. op, name=c.name, text=value, sentAt=GetTime(), voice=true }
		run.voicePollAt = GetTime() + 4 -- one fallback refresh if sound acknowledgments are unavailable
		RefreshStrip()
	end
end
local function SendForget(chatId)
	if db.settings.mode ~= "pixel" then return end
	for _, rec in pairs(run.outbound) do
		if rec.forget == chatId and not rec.acked then return end
	end
	local info = db.forget[chatId] or {}
	db.lastSeq = db.lastSeq + 1
	run.outbound[db.lastSeq] = { chat = chatId, cwd = info.cwd or "", flags = "d", name = info.name or "", text = "", sentAt = GetTime(), forget = chatId }
	RefreshStrip()
end

local function ForgetOnBridge(c)
	if not c or not c.id then return end
	db.forget[c.id] = { name = c.name, cwd = c.cwd }
	SendForget(c.id)
end

-- Hello: a record with no text that just announces our session token. The bridge
-- acks it, offers a restore if our saved data is fresh, and refreshes the slots,
-- so the status light and any lost chats come back before the first message.
-- The game context always rides on it (empty when turned off), so the bridge's
-- copy is brought in line at every login and Connect.
function WoWAI.SayHello()
	if db.settings.mode ~= "pixel" then return end
	local now = GetTime()
	if run.lastHelloAt and now - run.lastHelloAt < 60 then return end
	run.lastHelloAt = now
	db.lastSeq = db.lastSeq + 1
	local c = ActiveChat()
	local ctx = WoWAI.GameContext()
	run.outbound[db.lastSeq] = { chat = c and c.id or "", cwd = c and c.cwd or "", flags = "h", name = c and c.name or "", text = "", ctx = ctx, sentAt = now, hello = true }
	run.helloPollAt = now + 5
	-- Deletions the bridge never confirmed ride along with the hello.
	for id in pairs(db.forget) do SendForget(id) end
	for chatId, stop in pairs(db.stops) do
		local ch = FindChat(chatId)
		run.outbound[stop.id] = { chat=chatId, cwd=ch and ch.cwd or "", flags="cancel=" .. stop.target, name=ch and ch.name or "", text="", cancel=stop.target, sentAt=now }
		run.stopPollAt = now + 1
	end
	-- Fresh saved data: show "restoring" instead of an empty panel until we hear back.
	if not db.restored then
		local empty = true
		for _, ch in ipairs(db.chats) do
			if #ch.history > 0 then empty = false end
		end
		if empty then run.restoring = now end
	end
	RefreshStrip()
	WoWAI.Render()
end

-- Put the active chat's pending message back on the strip.
function WoWAI.Resend()
	local c = ActiveChat()
	if not c or not c.pendingId then return end
	local text
	for i = #c.history, 1, -1 do
		if c.history[i].id == c.pendingId and c.history[i].role == "user" then
			text = c.history[i].text
			break
		end
	end
	if not text then return end
	local agent = c.pendingAgent or c.agent or ""
	local options = c.pendingOptions or ChatOptions(c)
	local flags = agent ~= "" and "agent=" .. agent or ""
	if options ~= "" then flags = flags .. (flags ~= "" and ";" or "") .. "opts=" .. ToHex(options) end
	run.outbound[c.pendingId] = { chat = c.id, cwd = c.cwd, flags = flags, name = c.name, text = text, ctx = c.pendingContext or "", sentAt = GetTime() }
	run.sentAt = GetTime()
	run.polls = 0
	ScheduleNextPoll()
	RefreshStrip()
	WoWAI.UpdateStatus()
end

function WoWAI.SendFromInput()
	if not ui.input then return end
	local text = ui.input:GetText()
	ui.input:SetText("")
	ui.input:ClearFocus() -- hand the keyboard back to the game after sending
	WoWAI.Send(text)
end

-- The Allow button: grant the rules a reply asked for, then tell the agent to carry on.
function WoWAI.Allow(chatId, rules)
	local c = FindChat(chatId)
	if not c or c.pendingId or not rules or #rules == 0 then return end
	if db.activeChat ~= c.id then WoWAI.SwitchChat(c.id) end
	for _, m in ipairs(c.history) do m.denied = nil end
	AddHistory(c, "system", "Allowed: " .. table.concat(rules, ", "))
	WoWAI.Send("Those actions are allowed now. Continue from where you left off.", rules)
end

---------------------------------------------------------------------------
-- Chats
---------------------------------------------------------------------------

function WoWAI.SwitchChat(id)
	local c = FindChat(id)
	if not c then return end
	local prev = ActiveChat()
	if prev and prev ~= c and ui.input then
		local typed = Trim(ui.input:GetText() or "")
		prev.draft = typed ~= "" and typed or nil
	end
	db.activeChat = c.id
	ui.forceLatest = true
	c.unread = 0
	if ui.input then
		ui.input:SetText(c.draft or "")
		c.draft = nil
	end
	WoWAI.Render()
	WoWAI.RenderChatList()
end

function WoWAI.NewChat(name)
	local c = AddChat(name and name ~= "" and name or nil)
	if not c then
		local a = ActiveChat()
		AddHistory(a, "system", "Chat limit reached (" .. MAX_CHATS .. "). Delete one first with /wow-ai delete.")
		WoWAI.Render()
		return
	end
	WoWAI.SwitchChat(c.id)
	WoWAI.Toggle(true)
end

-- Folder this chat's agent works in. Empty (or "-" / "default") = the bridge's
-- default. Relative paths are resolved by the bridge against that default.
function WoWAI.SetFolder(rest, c)
	c = c or ActiveChat()
	if not c then return end
	rest = Trim(rest or "")
	if rest == "-" or rest == "default" then rest = "" end
	local base = run.bridgeCwd or "the bridge's default folder"
	if rest ~= "" then
		local changed = rest ~= c.cwd
		c.cwd = rest
		local absolute = rest:match("^%a:[\\/]") or rest:match("^[\\/~]")
		local note = absolute and "" or (" (relative to " .. base .. ")")
		AddHistory(c, "system", "cwd set to " .. rest .. note .. (changed and #c.history > 1 and ("; the next message starts a fresh " .. ChatAgentName(c) .. " session there") or ""))
	elseif c.cwd ~= "" then
		c.cwd = ""
		AddHistory(c, "system", "cwd reset to the bridge's default: " .. base)
	else
		AddHistory(c, "system", "cwd is the bridge's default: " .. base .. " (/wow-ai cd <folder>, or right-click the chat and pick Folder, to change)")
	end
	WoWAI.Render()
end

StaticPopupDialogs["WOWAI_FOLDER"] = {
	text = "Folder for this chat\n\nRelative to the bridge's folder (%s), ~, or a full path.\nEmpty = the bridge's default. Changing it starts a fresh agent session.",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	editBoxWidth = 320,
	maxLetters = 250,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.cwd or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		if chat and box then WoWAI.SetFolder(box:GetText(), chat) end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_FOLDER"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Folder dialog for a chat (the active one when no id is given).
function WoWAI.FolderPrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_FOLDER", run.bridgeCwd or "unknown until connected", nil, { id = c.id, cwd = c.cwd })
end

-- The agent this chat talks to, by id. Empty (or
-- "-" / "default") = the bridge's default. The bridge starts a fresh session
-- when a chat changes agent, since a session belongs to the agent that made it.
local function AgentList()
	return run.bridgeAgents and table.concat(run.bridgeAgents, ", ") or "claude, codex, grok, agy, hermes"
end

function WoWAI.SetAgent(rest, c)
	c = c or ActiveChat()
	if not c then return end
	rest = Trim(rest or ""):lower()
	if rest == "-" or rest == "default" then rest = "" end
	if rest ~= "" and run.bridgeAgents and not Contains(run.bridgeAgents, rest) then
		AddHistory(c, "system", "Unknown agent \"" .. rest .. "\". The bridge knows: " .. AgentList())
		WoWAI.Render()
		return
	end
	local changed = rest ~= (c.agent or "")
	if changed then c.model, c.variant, c.effort, c.restrict = nil, nil, nil, nil end
	c.agent = rest
	if rest ~= "" then
		AddHistory(c, "system", "agent set to " .. AgentName(rest) .. (changed and #c.history > 1 and "; the next message starts a fresh session with it" or ""))
	elseif changed then
		AddHistory(c, "system", "agent reset to the bridge's default: " .. (run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected"))
	else
		AddHistory(c, "system", "agent is the bridge's default: " .. (run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected") .. " (/wow-ai agent <name>, or right-click the chat and pick Agent, to change; agents: " .. AgentList() .. ")")
	end
	WoWAI.Render()
end

StaticPopupDialogs["WOWAI_AGENT"] = {
	text = "Agent for this chat\n\nOne of: %s.\nEmpty = the bridge's default (%s). Changing it starts a fresh session.",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	editBoxWidth = 200,
	maxLetters = 32,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.agent or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		if chat and box then WoWAI.SetAgent(box:GetText(), chat) end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_AGENT"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Agent dialog for a chat (the active one when no id is given).
function WoWAI.AgentPrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_AGENT", AgentList(), run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected", { id = c.id, agent = c.agent or "" })
end

StaticPopupDialogs["WOWAI_RENAME"] = {
	text = "Rename this chat",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	maxLetters = 24,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.name or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		local name = box and Trim(box:GetText() or "") or ""
		if chat and name ~= "" then
			chat.name = name:sub(1, 24)
			WoWAI.Render()
		end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_RENAME"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Rename dialog for a chat (the active one when no id is given).
function WoWAI.RenamePrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_RENAME", nil, nil, { id = c.id, name = c.name })
end
WoWAI.RenameActive = WoWAI.RenamePrompt

-- Delete a chat (the active one when no id is given). The last chat is cleared
-- and renamed instead of removed, so there is always one to type into. Either
-- way the bridge is told to forget it, so a restore won't bring it back.
function WoWAI.DeleteChat(id)
	local c, idx = nil, nil
	if id then c, idx = FindChat(id) end
	if not c then c, idx = ActiveChat() end
	if not c then return end
	ForgetOnBridge(c)
	if #db.chats == 1 then
		wipe(c.history)
		c.pendingId, c.progress, c.unread, c.draft = nil, nil, 0, nil
		c.name = "Chat 1"
		WoWAI.Render()
		WoWAI.RenderChatList()
		return
	end
	table.remove(db.chats, idx)
	if db.activeChat == c.id then
		WoWAI.SwitchChat(db.chats[math.min(idx, #db.chats)].id)
	else
		WoWAI.RenderChatList()
	end
end

-- The trash can on a chat row asks first; /wow-ai delete does not.
StaticPopupDialogs["WOWAI_DELETE"] = {
	text = "Delete chat \"%s\"?\n\nIts transcript goes away (the last chat is cleared instead of removed).",
	button1 = OKAY,
	button2 = CANCEL,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnAccept = function(dialog, data)
		if data then WoWAI.DeleteChat(data.id) end
	end,
}

function WoWAI.ConfirmDelete(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_DELETE", Display(c.name), nil, { id = c.id })
end

---------------------------------------------------------------------------
-- Macros
---------------------------------------------------------------------------

-- The agent can hand over ready-made macros (a ```wowmacro block the bridge turns
-- into `macros` on the reply). Each gets a button under its message that creates
-- the macro, or updates the one with that name, and puts it on the cursor to drop
-- on an action bar. The addon never runs a macro; the player's own click does.

local MACRO_ACCOUNT_MAX = (Constants and Constants.MacroConsts and Constants.MacroConsts.MAX_ACCOUNT_MACROS) or 120
local MACRO_CHAR_MAX = (Constants and Constants.MacroConsts and Constants.MacroConsts.MAX_CHARACTER_MACROS) or 30
local MACRO_DEFAULT_ICON = 134400 -- question mark: with #showtooltip the game shows the spell's icon

local function MacroSay(msg)
	print("|cff66ccff[WoW AI]|r " .. msg)
end

-- Only well-formed entries survive (the slot file is trusted, but not blindly).
function WoWAI.CleanMacros(list)
	if type(list) ~= "table" then return nil end
	local out = {}
	for _, m in ipairs(list) do
		if type(m) == "table" and type(m.name) == "string" and m.name ~= "" and type(m.body) == "string" and m.body ~= "" then
			out[#out + 1] = {
				name = m.name, body = m.body, char = m.char == true, risky = m.risky == true,
				icon = (type(m.icon) == "number" or type(m.icon) == "string") and m.icon or nil,
			}
		end
	end
	return #out > 0 and out or nil
end

-- The macro called `name` among account (1..120) or character (121..150) macros:
-- the same name may exist in both, and only the requested kind counts.
local function FindMacro(name, perCharacter)
	local first = perCharacter and MACRO_ACCOUNT_MAX + 1 or 1
	local last = perCharacter and MACRO_ACCOUNT_MAX + MACRO_CHAR_MAX or MACRO_ACCOUNT_MAX
	for i = first, last do
		local n, icon, body = Try(GetMacroInfo, i)
		if n == name then return i, icon, body end
	end
end

local function MacroIcon(icon)
	if type(icon) == "number" then return icon end
	if type(icon) == "string" then
		local id = Try(GetFileIDFromPath, "Interface\\Icons\\" .. icon)
		if type(id) == "number" and id > 0 then return id end
		return icon -- CreateMacro also takes a texture name
	end
	return MACRO_DEFAULT_ICON
end

function WoWAI.MacroNeedsReview(m)
	if m.risky then return true end
	for line in tostring(m.body or ""):gmatch("[^\r\n]+") do
		local command = line:lower():match("^%s*/([%a]+)")
		if command == "run" or command == "script" or command == "click" or command == "dump" then return true end
	end
	return false
end

function WoWAI.MacroLabel(m)
	if WoWAI.MacroNeedsReview(m) then return "Review script macro: " .. Display(m.name) end
	local verb = FindMacro(m.name, m.char) and "Update" or "Create"
	return verb .. " macro: " .. Display(m.name) .. (m.char and " (character)" or "") .. (m.risky and "  |cffff6060(runs code)|r" or "")
end

StaticPopupDialogs["WOWAI_MACRO"] = {
	text = "%s",
	button1 = OKAY,
	button2 = CANCEL,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnAccept = function(dialog, data)
		if data then WoWAI.InstallMacro(data, true) end
	end,
}

-- Create or update macro `m` ({ name, body, icon, char, risky }). Asks first when it
-- would replace a different macro of yours, or when it runs code (/run, /click...).
function WoWAI.InstallMacro(m, confirmed)
	if type(m) ~= "table" then return end
	if WoWAI.MacroNeedsReview(m) then
		if WoWAI.ShowResearchDocument then WoWAI.ShowResearchDocument("Manual review: " .. tostring(m.name or "macro"), "Script and button-click macros cannot be installed through this chat.\n\n" .. tostring(m.body or "")) end
		MacroSay("script and button-click macro installation is disabled in this research companion.")
		return
	end
	if InCombatLockdown() then
		MacroSay("macros can't be changed in combat; click the button again afterwards.")
		return
	end
	local index, _, oldBody = FindMacro(m.name, m.char)
	if not confirmed then
		local why = {}
		if m.risky then table.insert(why, "This macro runs code or clicks buttons (/run, /script, /click). Only keep it if you trust what it does.") end
		if index and oldBody ~= m.body then table.insert(why, "It replaces your existing macro \"" .. m.name .. "\" (/wow-ai macro undo brings the old one back).") end
		if #why > 0 then
			StaticPopup_Show("WOWAI_MACRO", table.concat(why, "\n\n") .. "\n\n" .. Display(m.body), nil, m)
			return
		end
	end
	-- Blizzard's macro window saves its edit box into its selected macro when it
	-- hides; close it first so that can't land on a macro we just moved.
	if MacroFrame and MacroFrame:IsShown() then
		Try(HideUIPanel, MacroFrame)
		index, _, oldBody = FindMacro(m.name, m.char)
	end
	local ok, newIndex
	if index then
		local _, oldIcon = FindMacro(m.name, m.char)
		ok, newIndex = pcall(EditMacro, index, m.name, m.icon ~= nil and MacroIcon(m.icon) or nil, m.body)
		if ok and type(newIndex) == "number" then
			db.macroUndo = { name = m.name, char = m.char, icon = oldIcon, body = oldBody }
		end
	else
		local acc, chr = Try(GetNumMacros)
		if m.char and type(chr) == "number" and chr >= MACRO_CHAR_MAX then
			MacroSay("your character macros are full (" .. MACRO_CHAR_MAX .. "); delete one in /macro first.")
			return
		elseif not m.char and type(acc) == "number" and acc >= MACRO_ACCOUNT_MAX then
			MacroSay("your account macros are full (" .. MACRO_ACCOUNT_MAX .. "); delete one in /macro first.")
			return
		end
		ok, newIndex = pcall(CreateMacro, m.name, MacroIcon(m.icon), m.body, m.char)
		if (not ok or type(newIndex) ~= "number") and m.icon ~= nil then
			ok, newIndex = pcall(CreateMacro, m.name, MACRO_DEFAULT_ICON, m.body, m.char)
		end
		if ok and type(newIndex) == "number" then
			db.macroUndo = { name = m.name, char = m.char, created = true }
		end
	end
	if not ok or type(newIndex) ~= "number" then
		MacroSay("could not save macro \"" .. m.name .. "\": " .. (ok and "the game refused it (is the list full?)" or tostring(newIndex)))
		return
	end
	-- EditMacro may move the macro (names are sorted): pick up the index it returned.
	Try(PickupMacro, newIndex)
	MacroSay("macro \"" .. m.name .. "\" " .. (index and "updated" or "created") .. " and on your cursor: click an action bar slot to place it (it is also in /macro).")
	WoWAI.Render()
end

function WoWAI.UndoMacro()
	local u = db.macroUndo
	if not u then MacroSay("nothing to undo."); return end
	if InCombatLockdown() then MacroSay("macros can't be changed in combat."); return end
	local index = FindMacro(u.name, u.char)
	if not index then MacroSay("macro \"" .. u.name .. "\" is gone already."); db.macroUndo = nil; return end
	if MacroFrame and MacroFrame:IsShown() then Try(HideUIPanel, MacroFrame); index = FindMacro(u.name, u.char) end
	if u.created then
		Try(DeleteMacro, index)
		MacroSay("removed macro \"" .. u.name .. "\".")
	else
		Try(EditMacro, index, u.name, u.icon, u.body)
		MacroSay("macro \"" .. u.name .. "\" is back to what it was.")
	end
	db.macroUndo = nil
	WoWAI.Render()
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

function WoWAI.UpdateStatus()
	if not ui.status then return end
	local c = ActiveChat()
	local mode = db.settings.mode
	local s
	if c and c.pendingId then
		local id = c.pendingId
		local elapsed = run.sentAt and (GetTime() - run.sentAt) or 0
		local rec = run.outbound[id]
		if mode == "pixel" then
			if run.slotsMissing then
				s = "Reply slots not installed (run install-slots.js, restart WoW). Using reload instead: Enter or Refresh"
			elseif run.slotsExhausted then
				s = "Slot pool used up - click Reload to replenish it"
			elseif run.pixelFailed then
				s = "Bridge didn't see #" .. id .. " after " .. STRIP_TRIES .. " tries - click Reload for the saved-file fallback"
			elseif c.progress or (run.act and run.act[c.id] and run.act[c.id].count > 0) then
				s = ChatAgentName(c) .. " is working on #" .. id .. " - " .. ActivityLine(c)
			elseif rec and not rec.acked then
				s = "Sending #" .. id .. (rec.tries and rec.tries > 1 and (" (try " .. rec.tries .. "/" .. STRIP_TRIES .. ")") or "") .. "..."
				if rec.frames then s = "Sending #" .. id .. " - part " .. rec.part .. "/" .. #rec.frames end
				local state = WoWAI.BridgeState()
				if state == "down" and not rec.frames then s = s .. " - bridge not seen lately, is the bridge running?" end
			else
				s = "Waiting for #" .. id .. " (checked " .. (run.polls or 0) .. "x)"
				if elapsed > 45 then
					s = s .. " - no sign of the bridge. Is the bridge running? /wow-ai resend"
				end
			end
		else
			s = "Waiting for reply #" .. id .. ". Enter or Refresh checks now"
			if db.settings.autoRefresh then
				s = s .. "; auto on next keypress after " .. db.settings.interval .. "s"
			end
		end
	elseif not WoWAI.IsConnected() then
		if run.connectingAt and run.sendOnConnect then
			s = "Connecting to the bridge... your message goes out as soon as it answers"
		elseif run.connectingAt then
			s = "Connecting to the bridge..."
		elseif run.connectFailed then
			s = "No answer from the bridge. Is it running (npm start)? Connect tries again"
		elseif WoWAI.BridgeState() == "stale" then
			s = "Bridge not seen for a while - click Reconnect"
		else
			s = "Not connected - start the bridge, then click Connect"
		end
	elseif c and db.stops[c.id] then
		s = "Stop requested - waiting for bridge confirmation. Your next message can be drafted now"
	elseif c and c.draft and c.draft ~= "" then
		s = "Reply arrived. Your draft is back in the box - Enter to send it"
	elseif run.restoring then
		s = "Connecting to the bridge..."
	else
		s = "Ready"
	end
	ui.status:SetText(s)
	run.statusText = s
	WoWAI.UpdateDot()
	WoWAI.UpdateConnect()
	if ui.title then
		local t = c and Display(c.name) or "WoW AI"
		local folder = FolderName(ChatFolder(c))
		if folder ~= "" then t = t .. "  |cff888888" .. Display(folder) .. "|r" end
		if c and c.agent and c.agent ~= "" then t = t .. "  |cff888888" .. AgentName(c.agent) .. "|r" end
		ui.title:SetText(t)
	end
	local cwdText
	if c and c.cwd ~= "" then
		cwdText = Display(c.cwd)
	elseif run.bridgeCwd then
		cwdText = Display(run.bridgeCwd) .. " (bridge default)"
	else
		cwdText = "(bridge default - start the bridge in a folder, or right-click the chat and pick Folder)"
	end
	local agentText
	if c and c.agent and c.agent ~= "" then
		agentText = AgentName(c.agent)
	elseif run.bridgeAgent then
		agentText = AgentName(run.bridgeAgent) .. " (bridge default)"
	else
		agentText = "(bridge default)"
	end
	ui.cwd:SetText("cwd: " .. cwdText .. "   agent: " .. agentText .. "   mode: " .. mode .. "   reply slots used: " .. (run.slotsUsed or 0) .. "/" .. SLOT_COUNT)
	if ui.resend then ui.resend:SetShown(c and c.pendingId ~= nil and mode == "pixel") end
	if ui.stop then ui.stop:SetEnabled(c ~= nil and (c.pendingId ~= nil or (run.sendOnConnect ~= nil and run.sendOnConnect.chat == c.id))) end
	if ui.refresh then ui.refresh:SetShown(mode ~= "pixel" or run.slotsExhausted or run.slotsMissing or run.pixelFailed or false) end
	WoWAI.UpdateMini()
end

-- One message bubble: accent bar, colored label, timestamp, wrapped body.
local function GetBubble(i)
	local b = ui.bubbles[i]
	if b then return b end
	b = CreateFrame("Frame", nil, ui.content)
	b.bg = b:CreateTexture(nil, "BACKGROUND")
	b.bg:SetAllPoints()
	b.accent = b:CreateTexture(nil, "BORDER")
	b.accent:SetPoint("TOPLEFT", b, "TOPLEFT", 0, 0)
	b.accent:SetPoint("BOTTOMLEFT", b, "BOTTOMLEFT", 0, 0)
	b.accent:SetWidth(3)
	b.who = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	b.who:SetPoint("TOPLEFT", b, "TOPLEFT", 10, -6)
	b.who:SetJustifyH("LEFT")
	b.when = b:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	b.when:SetPoint("TOPRIGHT", b, "TOPRIGHT", -8, -6)
	b.body = b:CreateFontString(nil, "OVERLAY", "ChatFontNormal")
	b.body:SetPoint("TOPLEFT", b.who, "BOTTOMLEFT", 0, -4)
	b.body:SetJustifyH("LEFT")
	b.body:SetJustifyV("TOP")
	b.body:SetWordWrap(true)
	b.body:SetNonSpaceWrap(true)
	b.allow = CreateFrame("Button", nil, b, "UIPanelButtonTemplate")
	b.allow:SetHeight(22)
	b.allow:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 0, -6)
	b.allow:SetScript("OnClick", function(self)
		WoWAI.Allow(self.chatId, self.rules)
	end)
	b.allow:Hide()
	b.macroBtns = {}
	-- FontStrings can't be selected, so a click opens the message in the copy box.
	b:EnableMouse(true)
	b:SetScript("OnMouseUp", function(self, button)
		if button == "LeftButton" and self.text and self.text ~= "" then WoWAI.ShowCopy(self.text) end
	end)
	if WoWAI.ThemeBubble then WoWAI.ThemeBubble(b) end
	ui.bubbles[i] = b
	return b
end

function WoWAI.Render()
	local c = ActiveChat()
	ui.layoutStats = ui.layoutStats or { hits = 0, misses = 0 }
	local oldTop = ui.scroll and (ui.scroll:GetVerticalScroll() or 0) or 0
	local oldRange = ui.scroll and (ui.scroll:GetVerticalScrollRange() or 0) or 0
	local follow = ui.forceLatest or (oldRange - oldTop <= 28)
	ui.forceLatest = nil
	ui.renderGeneration = (ui.renderGeneration or 0) + 1
	local generation = ui.renderGeneration
	if ui.content and c then
		local width = ui.scroll:GetWidth()
		if not width or width < 80 then width = 400 end
		ui.content:SetWidth(width)
		local y, n = 0, 0
		local macroScroll
		local function Place(role, text, when, dim, denied, agent, macros, message)
			n = n + 1
			local b = GetBubble(n)
			local signature = table.concat({ c.id, tostring(message), tostring(width), tostring(db.settings.fontSize), role, tostring(when), tostring(dim), tostring(denied), tostring(macros), ReplyAgentName(c, agent), tostring(message and message.resources), tostring(message and message.research), tostring(message and message.researchUiVersion), tostring(message and message.sourcesOpen), tostring(message and message.researchOpen) }, "\31")
			if b.renderText == text and b.renderSignature == signature and (not macros or #macros == 0) then
				ui.layoutStats.hits = ui.layoutStats.hits + 1
				b:ClearAllPoints(); b:SetPoint("TOPLEFT", ui.content, "TOPLEFT", 0, -y); b:Show()
				y = y + b:GetHeight() + 6
				return
			end
			ui.layoutStats.misses = ui.layoutStats.misses + 1
			local st = ROLE_STYLE[role] or ROLE_STYLE.system
			b:SetWidth(width)
			b.bg:SetColorTexture(st.bg[1], st.bg[2], st.bg[3], st.bg[4])
			b.accent:SetColorTexture(st.color[1], st.color[2], st.color[3], 0.9)
			b.who:SetText(st == ROLE_STYLE.assistant and ReplyAgentName(c, agent) or st.label)
			b.who:SetTextColor(st.color[1], st.color[2], st.color[3])
			b.when:SetText(when or "")
			b.body:SetWidth(width - 18)
			local visibleText = text
			if WoWAI.ResearchPreview then
				local preview, continued = WoWAI.ResearchPreview(text, 6000)
				visibleText = continued and (preview .. "\n\n[Continued - use Read full reply below.]") or preview
			end
            b.body:SetText(WoWAI.ResearchBody and WoWAI.ResearchBody(visibleText) or Display(visibleText))
			if WoWAI.ResearchFont then WoWAI.ResearchFont(b.body) end
			if dim then
				b.body:SetTextColor(0.72, 0.72, 0.72)
			else
				b.body:SetTextColor(0.93, 0.93, 0.93)
			end
			local h = b.body:GetStringHeight()
			if not h or h < 1 then h = 14 end
			local extra = 0
			if denied then
				local label = "Allow " .. table.concat(denied, ", ") .. " & retry"
				b.allow:SetText(label)
				b.allow:SetWidth(math.min(width - 24, math.max(160, b.allow:GetFontString():GetStringWidth() + 30)))
				b.allow.chatId = c.id
				b.allow.rules = denied
				b.allow:Show()
				extra = 28
			else
				b.allow:Hide()
			end
			-- One button per macro the agent handed over.
			if macros and #macros > 0 and ui.macroTarget == message then
				macroScroll = y + 6 + 12 + 4 + h + extra
			end
			local shownMacros = 0
			for k, m in ipairs(macros or {}) do
				local mb = b.macroBtns[k]
				if not mb then
					mb = CreateFrame("Button", nil, b, "UIPanelButtonTemplate")
					mb:SetHeight(22)
					if WoWAI.SkinButton then WoWAI.SkinButton(mb) end
					mb:SetScript("OnClick", function(self) WoWAI.InstallMacro(self.macro) end)
					mb:SetScript("OnEnter", function(self)
						GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
						GameTooltip:AddLine(Display(self.macro.name))
						GameTooltip:AddLine(Display(self.macro.body), 1, 1, 1, true)
						GameTooltip:Show()
					end)
					mb:SetScript("OnLeave", function() GameTooltip:Hide() end)
					b.macroBtns[k] = mb
				end
				mb.macro = m
				mb:SetText(WoWAI.MacroLabel(m))
				mb:SetWidth(math.min(width - 24, math.max(160, mb:GetFontString():GetStringWidth() + 30)))
				mb:ClearAllPoints()
				mb:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 0, -6 - extra)
				mb:Show()
				extra = extra + 28
				shownMacros = k
			end
			for k = shownMacros + 1, #b.macroBtns do b.macroBtns[k]:Hide() end
			if WoWAI.DrawResearch then
				extra = WoWAI.DrawResearch(b, message or { text = text }, extra, width, WoWAI.Render)
			end
			b:SetHeight(6 + 12 + 4 + h + 8 + extra)
			b:ClearAllPoints()
			b:SetPoint("TOPLEFT", ui.content, "TOPLEFT", 0, -y)
			b.text = text
			b.renderText, b.renderSignature = text, signature
			b:Show()
			y = y + b:GetHeight() + 6
		end
		local last = #c.history
		for i, m in ipairs(c.history) do
			-- The Allow button only makes sense on the newest reply, and only while idle.
			local denied = (i == last and not c.pendingId and type(m.denied) == "table" and #m.denied > 0) and m.denied or nil
			Place(m.role, m.text, m.t and date("%H:%M", m.t) or "", false, denied, m.agent, m.macros, m)
		end
		if c.pendingId then
			local p = c.progress
			local head = "working... " .. ActivityLine(c)
			if run.statusText and run.statusText ~= "" then head = head .. "\n" .. run.statusText end
			c.pendingResearchView = c.pendingResearchView or {}
			c.pendingResearchView.text = (p and p ~= "") and (head .. "\n\n" .. p) or head
			c.pendingResearchView.research = c.liveResearch
			Place("assistant", c.pendingResearchView.text, "", true, nil, ChatAgent(c), nil, c.pendingResearchView)
		elseif #c.history == 0 then
			if run.restoring then
				Place("system", "Connecting to the bridge and restoring your chats...", "", true)
			elseif not WoWAI.IsConnected() then
				Place("system", "Not connected to the bridge. Start it (npm start in the wow-ai folder, or wow-ai in your project), then click Connect below.", "", true)
			else
				Place("system", "Click the box below and type to start. Shift-click an item, spell or quest to link it into your message. /wow-ai help lists the commands; /ai <text> and /r work from the game chat too.", "", true)
			end
		end
		for i = n + 1, #ui.bubbles do
			ui.bubbles[i]:Hide()
		end
		ui.content:SetHeight(math.max(y, 1))
		C_Timer.After(0.05, function()
			if ui.scroll and generation == ui.renderGeneration then
				local range = ui.scroll:GetVerticalScrollRange() or 0
				local current = ui.scroll:GetVerticalScroll() or 0
				if macroScroll then
					ui.scroll:SetVerticalScroll(math.min(macroScroll, range))
					ui.macroTarget = nil
				elseif follow and math.abs(current - oldTop) <= 2 then
					ui.scroll:SetVerticalScroll(range)
				elseif not follow and math.abs(current - oldTop) <= 2 then
					ui.scroll:SetVerticalScroll(math.min(oldTop, range))
				end
				if ui.latest then ui.latest:SetShown(range - (ui.scroll:GetVerticalScroll() or 0) > 28) end
			end
		end)
	end
	WoWAI.UpdateStatus()
	WoWAI.RenderChatList()
end

function WoWAI.GetRenderStats()
	return ui.layoutStats or { hits = 0, misses = 0 }
end

-- Copy box (/wow-ai copy): a selectable EditBox with the last reply pre-highlighted for Ctrl+C.
function WoWAI.ShowCopy(text)
	if not ui.copy then
		local cf = CreateFrame("Frame", "WoWAICopy", UIParent, "BackdropTemplate")
		cf:SetSize(560, 320)
		cf:SetPoint("CENTER")
		cf:SetFrameStrata("FULLSCREEN_DIALOG")
		cf:SetMovable(true)
		cf:SetClampedToScreen(true)
		cf:EnableMouse(true)
		cf:RegisterForDrag("LeftButton")
		cf:SetScript("OnDragStart", cf.StartMoving)
		cf:SetScript("OnDragStop", cf.StopMovingOrSizing)
		cf:SetBackdrop(BACKDROP)
		cf:SetBackdropColor(0.05, 0.05, 0.07, 0.97)
		cf:SetBackdropBorderColor(0.6, 0.6, 0.6, 1)
		tinsert(UISpecialFrames, "WoWAICopy")

		local t = cf:CreateFontString(nil, "OVERLAY", "GameFontNormal")
		t:SetPoint("TOPLEFT", cf, "TOPLEFT", 14, -12)
		t:SetText("Text is selected - press Ctrl+C, then Esc")

		local x = CreateFrame("Button", nil, cf, "UIPanelCloseButton")
		x:SetPoint("TOPRIGHT", cf, "TOPRIGHT", -4, -4)

		local sc = CreateFrame("ScrollFrame", "WoWAICopyScroll", cf, "UIPanelScrollFrameTemplate")
		sc:SetPoint("TOPLEFT", cf, "TOPLEFT", 14, -36)
		sc:SetPoint("BOTTOMRIGHT", cf, "BOTTOMRIGHT", -32, 14)
		local eb = CreateFrame("EditBox", "WoWAICopyBox", sc)
		eb:SetMultiLine(true)
		eb:SetAutoFocus(false)
		eb:SetFontObject(ChatFontNormal)
		eb:SetMaxLetters(0)
		eb:SetSize(500, 260)
		eb:SetScript("OnEscapePressed", function() cf:Hide() end)
		sc:SetScrollChild(eb)
		sc:HookScript("OnSizeChanged", function(self, w) eb:SetWidth(w) end)
		ui.copy, ui.copyBox = cf, eb
	end
	ui.copyBox:SetText(text)
	ui.copy:Show()
	ui.copyBox:SetFocus()
	ui.copyBox:HighlightText()
end

function WoWAI.RenderChatList()
	if not ui.chatButtons then return end
	for i, btn in ipairs(ui.chatButtons) do
		local c = db.chats[i]
		if c then
			local label = Display(c.name)
			local folder = FolderName(ChatFolder(c))
			if folder ~= "" and folder:lower() ~= c.name:lower() then
				label = label .. " |cff888888" .. Display(folder) .. "|r"
			end
			if c.agent and c.agent ~= "" then
				label = label .. " |cff888888" .. AgentName(c.agent) .. "|r"
			end
			if c.pendingId then
				label = label .. " |cffffd100...|r"
			elseif (c.unread or 0) > 0 then
				label = label .. " |cff55ff55(" .. c.unread .. ")|r"
			end
			btn.label:SetText(label)
			btn.chatId = c.id
			btn.selected:SetShown(c.id == db.activeChat)
			btn:Show()
		else
			btn:Hide()
		end
	end
end

function WoWAI.UpdateMini()
	if not ui.miniBadge then return end
	local unread, working = 0, 0
	for _, c in ipairs(db.chats) do
		unread = unread + (c.unread or 0)
		if c.pendingId then working = working + 1 end
	end
	local t
	if working > 0 and unread > 0 then
		t = "|cff55ff55" .. unread .. " new|r |cffffd100" .. working .. " working|r"
	elseif working > 0 then
		t = "|cffffd100" .. (working == 1 and "working..." or (working .. " working...")) .. "|r"
	elseif unread > 0 then
		t = "|cff55ff55" .. unread .. (unread == 1 and " new reply" or " new replies") .. "|r"
	else
		t = "|cff999999idle|r"
	end
	ui.miniBadge:SetText(t)
	if ui.miniPulse then
		if unread > 0 then
			if not ui.miniPulse:IsPlaying() then ui.miniPulse:Play() end
		else
			ui.miniPulse:Stop()
			ui.miniBadge:SetAlpha(1)
		end
	end
end

local ECHO_DEFAULT = 4000 -- characters of a reply to print into the game chat ("/wow-ai echo <n>")

local function ChatLinks(chat)
	local latest = chat.history[#chat.history]
	local open = "|Hwowai:open:" .. chat.id .. "|h|cff7ec8ff[open]|r|h"
	if latest and latest.macros and #latest.macros > 0 and latest.speech_key then
		open = "|Hwowai:macros:" .. chat.id .. ":" .. latest.speech_key .. "|h|cff7ec8ff[open macro buttons]|r|h"
	end
	return "  |Hwowai:reply:" .. chat.id .. "|h|cff55ff55[reply]|r|h " .. open
end

local function ShowMacroButtons(chat, replyKey)
	WoWAI.Toggle(true)
	for i = #chat.history, 1, -1 do
		local m = chat.history[i]
		if m.role == "assistant" and m.macros and #m.macros > 0 and (not replyKey or m.speech_key == replyKey) then
			ui.macroTarget = m
			WoWAI.Render()
			return
		end
	end
	MacroSay("No matching macro offer in this chat's retained history.")
end

local SUMMARY_LINES = 3 -- lines of the agent's TL;DR block printed in "summary" mode
local SUMMARY_FALLBACK_LINES = 2 -- lines of the reply shown when it came without one

-- Print a reply into the game chat: prefix on the first line, then the text line
-- by line up to the limit, then clickable links. `short` prints one preview line.
-- `summary` (the default) prints the TL;DR block the bridge split off the reply,
-- or the first lines of the reply when the agent didn't write one; the full text
-- is in the window, behind [open].
local function EchoToChat(chat, text, agent, summary)
	local mode = db.settings.echo
	if mode == "off" then return end
	local prefix = "|cff7ec8ff[" .. ReplyAgentName(chat, agent) .. " · " .. Display(chat.name) .. "]|r "
	local body = Display(text)
	if mode == "short" then
		local flat = (body:gsub("%s+", " "))
		if #flat > 200 then flat = flat:sub(1, 200) .. " ..." end
		print(prefix .. flat .. ChatLinks(chat))
		return
	end
	if mode == "summary" then
		local source, max = Display(summary or ""), SUMMARY_LINES
		if not source:match("%S") then source, max = body, SUMMARY_FALLBACK_LINES end
		local lines, total = {}, 0
		for line in (source .. "\n"):gmatch("(.-)\n") do
			if line:match("%S") then
				total = total + 1
				if total <= max then table.insert(lines, line) end
			end
		end
		for i, line in ipairs(lines) do
			print((i == 1 and prefix or "    ") .. line)
		end
		if total > max then
			print("    |cff888888... click [open] to read it all|r")
		end
		print("    " .. ChatLinks(chat):sub(3))
		return
	end
	local limit = tonumber(mode) or ECHO_DEFAULT
	local first, shown = true, 0
	for line in (body .. "\n"):gmatch("(.-)\n") do
		if line:match("%S") then
			if shown + #line > limit then
				print("    |cff888888... " .. (#body - shown) .. " more characters, click [open] to read it all|r")
				break
			end
			print((first and prefix or "    ") .. line)
			first = false
			shown = shown + #line
		end
	end
	print("    " .. ChatLinks(chat):sub(3))
end

-- A reply landed. Always play the sound and echo it to the game chat; if that
-- chat isn't on screen, also flash the screen text and light up the mini bar.
function WoWAI.Notify(chat, text, agent, summary)
	pcall(PlaySound, 3081)
	WoWAI.UpdateMini()
	-- Until a real whisper arrives, /r replies to this chat.
	run.lastMessenger = "agent"
	run.lastReplyChat = chat.id
	EchoToChat(chat, text, agent, summary)
	if ui.frame and ui.frame:IsShown() and db.activeChat == chat.id then return end
	if UIErrorsFrame then
		UIErrorsFrame:AddMessage(ReplyAgentName(chat, agent) .. " replied in " .. Display(chat.name), 0.5, 0.8, 1, 1)
	end
end

-- /r goes to the agent when it was the last one to message you, exactly like
-- whisper reply, and the box shows a "To Codex [chat]:" header while you type.
--
-- The chat type underneath is left alone (a custom type would leak into chat
-- settings); instead the box remembers an agent target, the header is repainted
-- over the game's own, and the send entry points are intercepted. Any other chat
-- type, Tab, Esc or a cleared box drops the target again.
local AGENT_R, AGENT_G, AGENT_B = 0.49, 0.78, 1.0

local function PaintAgentHeader(eb, chat)
	local header = _G[eb:GetName() .. "Header"]
	local suffix = _G[eb:GetName() .. "HeaderSuffix"]
	if not header then return end
	eb.agentPainting = true
	eb:UpdateHeader() -- lay out normally first, then repaint
	eb.agentPainting = nil
	header:SetWidth(0)
	header:SetText("To " .. ChatAgentName(chat) .. " [" .. Display(chat.name) .. "]: ")
	header:SetTextColor(AGENT_R, AGENT_G, AGENT_B)
	if suffix then suffix:Hide() end
	eb:SetTextInsets(15 + header:GetWidth(), 13, 0, 0)
	eb:SetTextColor(AGENT_R, AGENT_G, AGENT_B)
end

local function SendBoxToAgent(eb)
	local chat = FindChat(eb.agentTarget)
	local text = Trim(eb:GetText() or "")
	eb.agentTarget = nil
	eb:ClearChat()
	if chat and db.activeChat ~= chat.id then WoWAI.SwitchChat(chat.id) end
	if text ~= "" then
		WoWAI.Send(text)
	else
		WoWAI.Toggle(true)
		if ui.input then ui.input:SetFocus() end
	end
end

local function HookReplyCommand()
	for i = 1, (NUM_CHAT_WINDOWS or 10) do
		local eb = _G["ChatFrame" .. i .. "EditBox"]
		if eb and eb.ProcessChatType and not eb.agentReplyHooked then
			eb.agentReplyHooked = true

			local origProcess = eb.ProcessChatType
			eb.ProcessChatType = function(self, msg, index, send, ...)
				if index ~= "REPLY" then
					self.agentTarget = nil
					return origProcess(self, msg, index, send, ...)
				end
				if not (db and run.lastMessenger == "agent") then
					return origProcess(self, msg, index, send, ...)
				end
				local chat = FindChat(run.lastReplyChat) or ActiveChat()
				if send == 1 then
					self:SetText(msg or "")
					self.agentTarget = chat and chat.id
					SendBoxToAgent(self)
					return true
				end
				self.agentTarget = chat and chat.id
				self:SetText(msg or "")
				if chat then PaintAgentHeader(self, chat) end
				return true
			end

			-- Enter arrives here; nothing below us ever sees an agent-targeted box.
			for _, name in ipairs({ "SendMessage", "SendText" }) do
				local orig = eb[name]
				if orig then
					eb[name] = function(self, ...)
						if self.agentTarget then
							SendBoxToAgent(self)
							return
						end
						return orig(self, ...)
					end
				end
			end

			-- Anything that repaints the header normally (Tab, /s, sticky reset) ends agent mode.
			hooksecurefunc(eb, "UpdateHeader", function(self)
				if not self.agentPainting then self.agentTarget = nil end
			end)
			hooksecurefunc(eb, "ClearChat", function(self)
				self.agentTarget = nil
			end)
		end
	end
end

-- Clicks on our [reply] / [open] links in the chat frame.
hooksecurefunc("SetItemRef", function(link)
	local action, chatId = tostring(link):match("^wowai:(%a+):(%w+)")
	if not action or not db then return end
	if action == "macros" then
		local key = link:match("^wowai:macros:%w+:([%w%-]+)$")
		local chat = FindChat(chatId)
		if chat and key then WoWAI.SwitchChat(chatId); ShowMacroButtons(chat, key) end
		return
	end
	if FindChat(chatId) then WoWAI.SwitchChat(chatId) end
	WoWAI.Toggle(true)
	if action == "reply" and ui.input then ui.input:SetFocus() end
end)

-- Shift-clicking an item, spell, quest or name puts its link into the chat box
-- being typed in. Blizzard's insert function only knows its own boxes, so when
-- ours has the keyboard, take the link too. With no box focused the shift-click
-- keeps its normal meaning (splitting a stack, for one).
--
-- On this client (modern UI code, Blizzard_ChatFrameUtil) every shift-click
-- ends in ChatFrameUtil.InsertLink; ChatEdit_InsertLink is the older global
-- name, hooked only where the new one is missing so one click inserts once.
local function TakeLink(text)
	if text and text ~= "" and ui.input and ui.input:HasFocus() then
		ui.input:Insert(text)
	end
end
if type(ChatFrameUtil) == "table" and type(ChatFrameUtil.InsertLink) == "function" then
	hooksecurefunc(ChatFrameUtil, "InsertLink", TakeLink)
elseif type(ChatEdit_InsertLink) == "function" then
	hooksecurefunc("ChatEdit_InsertLink", TakeLink)
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------

local function MakeButton(parent, label, width, onClick)
	local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetSize(width, 22)
	b:SetText(label)
	b:SetScript("OnClick", onClick)
	if WoWAI.SkinButton then WoWAI.SkinButton(b) end
	return b
end

local PANEL_W = 150
function WoWAI.ApplySidebarLayout()
 if not ui.panel or not ui.scroll or not ui.inputBg then return end
 local hidden=db.settings.sidebarHidden==true
 ui.panel:SetShown(not hidden)
 if hidden and WoWAIChatMenu then WoWAIChatMenu:Hide() end
 ui.sidebarToggle:ClearAllPoints()
 ui.sidebarToggle:SetPoint("TOPLEFT",ui.frame,"TOPLEFT",hidden and 14 or 140,-68)
 ui.sidebarToggle:SetText(hidden and ">" or "<")
 ui.scroll:ClearAllPoints()
 if hidden then ui.scroll:SetPoint("TOPLEFT",ui.frame,"TOPLEFT",44,-64)
 else ui.scroll:SetPoint("TOPLEFT",ui.panel,"TOPRIGHT",8,0) end
 ui.scroll:SetPoint("BOTTOMRIGHT",ui.frame,"BOTTOMRIGHT",-32,110)
 ui.inputBg:ClearAllPoints()
 if hidden then ui.inputBg:SetPoint("BOTTOMLEFT",ui.frame,"BOTTOMLEFT",14,50)
 else ui.inputBg:SetPoint("BOTTOMLEFT",ui.panel,"BOTTOMRIGHT",8,0) end
 ui.inputBg:SetPoint("BOTTOMRIGHT",ui.frame,"BOTTOMRIGHT",-104,50)
end
function WoWAI.ToggleSidebar()
 db.settings.sidebarHidden=not db.settings.sidebarHidden
 WoWAI.ApplySidebarLayout();WoWAI.Render()
end

local function BuildUI()
	if ui.frame then return end
	local s = db.settings

	local f = CreateFrame("Frame", "WoWAIFrame", UIParent, "BackdropTemplate")
	ui.frame = f
	f:SetSize(s.width, s.height)
	if s.point then
		f:SetPoint(s.point, UIParent, s.relPoint or s.point, s.x or 0, s.y or 0)
	else
		f:SetPoint("CENTER")
	end
	f:SetFrameStrata("DIALOG")
	f:SetMovable(true)
	f:SetResizable(true)
	f:SetClampedToScreen(true)
	f:SetResizeBounds(560, 300)
	f:EnableMouse(true)
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", f.StartMoving)
	f:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		s.point, s.relPoint, s.x, s.y = point, relPoint, x, y
	end)
	f:SetBackdrop(BACKDROP)
	f:SetBackdropColor(0.05, 0.05, 0.07, 0.95)
	f:SetBackdropBorderColor(0.6, 0.6, 0.6, 1)
	f:Hide()
	tinsert(UISpecialFrames, "WoWAIFrame")

	-- Status light: green = bridge seen recently, yellow = stale, red = gone.
	local function MakeDot(parent)
		local holder = CreateFrame("Frame", nil, parent)
		holder:SetSize(16, 16)
		local dot = holder:CreateTexture(nil, "OVERLAY")
		dot:SetAllPoints()
		dot:SetTexture("Interface\\FriendsFrame\\StatusIcon-Offline")
		holder:EnableMouse(true)
		holder:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:SetText(dot.tip or "Bridge status", 0.9, 0.9, 0.9, 1, true)
			GameTooltip:Show()
		end)
		holder:SetScript("OnLeave", function() GameTooltip:Hide() end)
		return holder, dot
	end

	local dotHolder, dot = MakeDot(f)
	dotHolder:SetPoint("TOPLEFT", f, "TOPLEFT", 14, -16)
	ui.dot = dot

	local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
	title:SetPoint("LEFT", dotHolder, "RIGHT", 6, 0)
	title:SetText("Goblin Eye | WoWAI")
	ui.title = title
	local fontDown = MakeButton(f, "A-", 30, function()
		s.fontSize = math.max(11, (s.fontSize or 14) - 1); WoWAI.Render()
	end)
	fontDown:SetPoint("TOPRIGHT", f, "TOPRIGHT", -118, -12)
	local fontUp = MakeButton(f, "A+", 30, function()
		s.fontSize = math.min(22, (s.fontSize or 14) + 1); WoWAI.Render()
	end)
	fontUp:SetPoint("LEFT", fontDown, "RIGHT", 4, 0)

	local status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	status:SetPoint("TOPLEFT", f, "TOPLEFT", 14, -34)
	status:SetPoint("RIGHT", f, "RIGHT", -60, 0)
	status:SetJustifyH("LEFT")
	ui.status = status

	-- Minimize button in the corner where a close X would be: this window is never
	-- closed from here, only collapsed to the mini bar (Esc does the same, see OnHide).
	-- The mini bar's own X is the one that hides everything.
	local mini
	if C_Texture and C_Texture.GetAtlasExists and C_Texture.GetAtlasExists("RedButton-MiniCondense") then
		-- Blizzard's own minimize button: the close button's chrome with a "condense" glyph.
		local ok, b = pcall(CreateFrame, "Button", nil, f, "UIPanelHideButtonNoScripts")
		if ok and b then mini = b end
	end
	if not mini then
		-- Older art: draw a dash on a plain button.
		mini = CreateFrame("Button", nil, f)
		mini:SetSize(24, 24)
		local dash = mini:CreateTexture(nil, "ARTWORK")
		dash:SetSize(10, 2)
		dash:SetPoint("CENTER", mini, "CENTER", 0, -3)
		dash:SetColorTexture(0.9, 0.9, 0.9, 1)
		local hl = mini:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAllPoints()
		hl:SetColorTexture(1, 1, 1, 0.15)
	end
	mini:SetPoint("TOPRIGHT", f, "TOPRIGHT", -4, -4)
	mini:SetScript("OnClick", function() WoWAI.Minimize(true) end)
	mini:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_LEFT")
		GameTooltip:SetText("Minimize to the small bar  (Esc)")
		GameTooltip:AddLine("The agent keeps working; the bar shows when a reply lands.", 0.8, 0.8, 0.8, true)
		GameTooltip:Show()
	end)
	mini:SetScript("OnLeave", function() GameTooltip:Hide() end)

	-- Esc (via UISpecialFrames) just calls Hide(); treat that as a minimize unless
	-- we're hiding on purpose. Ignore hides caused by the whole UI going away.
	f:SetScript("OnHide", function()
		if ui.quitting then
			ui.quitting = nil
			return
		end
		if not db or not db.settings.shown or not UIParent:IsShown() then return end
		db.settings.minimized = true
		if ui.mini then ui.mini:Show() end
		WoWAI.UpdateMini()
	end)

	-- Left panel: chat list
	local panel = CreateFrame("Frame", nil, f, "BackdropTemplate")
	panel:SetPoint("TOPLEFT", f, "TOPLEFT", 14, -52)
	panel:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 14, 50)
	panel:SetWidth(PANEL_W)
	ui.panel = panel
	panel:SetBackdrop({
		bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
		edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
		tile = true, tileSize = 16, edgeSize = 12,
		insets = { left = 3, right = 3, top = 3, bottom = 3 },
	})
	panel:SetBackdropColor(0, 0, 0, 0.4)
	panel:SetBackdropBorderColor(0.4, 0.4, 0.4, 1)

	local newBtn = MakeButton(panel, "+ New chat", PANEL_W - 42, function() WoWAI.NewChat() end)
	newBtn:SetPoint("TOPLEFT", panel, "TOPLEFT", 8, -8)
	local sidebarToggle=CreateFrame("Button","WoWAISidebarToggle",f,"UIPanelButtonTemplate")
	sidebarToggle:SetSize(20,24);sidebarToggle:SetScript("OnClick",WoWAI.ToggleSidebar)
	sidebarToggle:SetScript("OnEnter",function(self)
		GameTooltip:SetOwner(self,"ANCHOR_RIGHT");GameTooltip:SetText(db.settings.sidebarHidden and "Show chat list" or "Hide chat list");GameTooltip:Show()
	end)
	sidebarToggle:SetScript("OnLeave",function()GameTooltip:Hide()end)
	ui.sidebarToggle=sidebarToggle

	-- Per-chat menu: Rename, Folder and Agent, opened by right-clicking a chat
	-- row. A plain frame of our own rather than a Blizzard dropdown, so it looks
	-- the same on every client.
	local menu = CreateFrame("Frame", "WoWAIChatMenu", f, "BackdropTemplate")
	menu:SetSize(110, 4 * 20 + 12)
	menu:SetFrameStrata("TOOLTIP")
	menu:SetBackdrop({
		bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
		edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
		tile = true, tileSize = 16, edgeSize = 12,
		insets = { left = 3, right = 3, top = 3, bottom = 3 },
	})
	menu:SetBackdropColor(0.08, 0.08, 0.1, 0.97)
	menu:SetBackdropBorderColor(0.6, 0.6, 0.6, 1)
	menu:EnableMouse(true)
	menu.title = menu:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	menu.title:SetPoint("TOPLEFT", menu, "TOPLEFT", 10, -8)
	menu.title:SetPoint("RIGHT", menu, "RIGHT", -8, 0)
	menu.title:SetJustifyH("LEFT")
	menu.title:SetWordWrap(false)
	local function MenuItem(label, order, onClick)
		local it = CreateFrame("Button", nil, menu)
		it:SetSize(110 - 12, 20)
		it:SetPoint("TOPLEFT", menu, "TOPLEFT", 6, -6 - order * 20)
		local hl = it:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAllPoints()
		hl:SetColorTexture(1, 1, 1, 0.12)
		it.label = it:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		it.label:SetPoint("LEFT", it, "LEFT", 6, 0)
		it.label:SetText(label)
		it:SetScript("OnClick", function()
			menu:Hide()
			onClick(menu.chatId)
		end)
		return it
	end
	MenuItem("Rename...", 1, WoWAI.RenamePrompt)
	MenuItem("Folder...", 2, WoWAI.FolderPrompt)
	MenuItem("Agent...", 3, WoWAI.AgentPrompt)
	-- Close once the mouse has wandered away from the menu and the row it came from.
	menu:SetScript("OnUpdate", function(self, dt)
		if not MouseIsOver then return end
		if MouseIsOver(self) or (self.owner and MouseIsOver(self.owner)) then
			self.away = 0
		else
			self.away = (self.away or 0) + dt
			if self.away > 0.5 then self:Hide() end
		end
	end)
	menu:Hide()
	ui.chatMenu = menu

	function WoWAI.ShowChatMenu(chatId, anchor)
		local c = FindChat(chatId)
		if not c then return end
		if menu:IsShown() and menu.chatId == chatId then
			menu:Hide()
			return
		end
		menu.chatId = chatId
		menu.owner = anchor
		menu.away = 0
		menu.title:SetText(Display(c.name))
		menu:ClearAllPoints()
		menu:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 8, 2)
		menu:Show()
	end

	ui.chatButtons = {}
	for i = 1, MAX_CHATS do
		local b = CreateFrame("Button", nil, panel)
		b:SetSize(PANEL_W - 16, 20)
		b:SetPoint("TOP", newBtn, "BOTTOM", 0, -6 - (i - 1) * 21)
		b.selected = b:CreateTexture(nil, "BACKGROUND")
		b.selected:SetAllPoints()
		b.selected:SetColorTexture(1, 1, 1, 0.12)
		b.selected:Hide()
		local hl = b:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAllPoints()
		hl:SetColorTexture(1, 1, 1, 0.08)

		-- Trash can: delete this chat (asks first). Blizzard's red delete button
		-- where the client has it, a plain X elsewhere.
		b.del = CreateFrame("Button", nil, b)
		b.del:SetSize(16, 16)
		b.del:SetPoint("RIGHT", b, "RIGHT", -2, 0)
		if C_Texture and C_Texture.GetAtlasExists and C_Texture.GetAtlasExists("128-RedButton-Delete") then
			b.del:SetNormalAtlas("128-RedButton-Delete")
			b.del:SetPushedAtlas("128-RedButton-Delete-Pressed")
			b.del:SetHighlightAtlas("128-RedButton-Delete-Highlight")
		else
			b.del:SetNormalTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Up")
			b.del:SetHighlightTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Highlight")
		end
		b.del:SetAlpha(0.6)
		b.del:SetScript("OnClick", function() WoWAI.ConfirmDelete(b.chatId) end)
		b.del:SetScript("OnEnter", function(self)
			self:SetAlpha(1)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:SetText("Delete this chat")
			GameTooltip:Show()
		end)
		b.del:SetScript("OnLeave", function(self)
			self:SetAlpha(0.6)
			GameTooltip:Hide()
		end)

		b.label = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		b.label:SetPoint("LEFT", b, "LEFT", 6, 0)
		b.label:SetPoint("RIGHT", b.del, "LEFT", -4, 0)
		b.label:SetJustifyH("LEFT")
		b.label:SetWordWrap(false)
		-- Left-click switches to the chat; right-click opens its menu (Rename,
		-- Folder, Agent). A second right-click on the same row closes the menu again.
		b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
		b:SetScript("OnClick", function(self, button)
			if button == "RightButton" then
				WoWAI.ShowChatMenu(self.chatId, self)
			else
				WoWAI.SwitchChat(self.chatId)
			end
		end)
		b:SetScript("OnDoubleClick", function(self)
			WoWAI.SwitchChat(self.chatId)
			WoWAI.RenamePrompt(self.chatId)
		end)
		b:Hide()
		ui.chatButtons[i] = b
	end

	-- Transcript: a scrolling stack of message bubbles
	local scroll = CreateFrame("ScrollFrame", "WoWAIScroll", f, "UIPanelScrollFrameTemplate")
	scroll:SetPoint("TOPLEFT", panel, "TOPRIGHT", 8, 0)
	scroll:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -32, 110)
	ui.scroll = scroll
	scroll:HookScript("OnVerticalScroll", function(self)
		if ui.latest then ui.latest:SetShown((self:GetVerticalScrollRange() or 0) - (self:GetVerticalScroll() or 0) > 28) end
	end)

	local content = CreateFrame("Frame", "WoWAIContent", scroll)
	content:SetSize(500, 1)
	scroll:SetScrollChild(content)
	ui.content = content
	ui.bubbles = {}
	scroll:HookScript("OnSizeChanged", function(self, w, h)
		if ui.frame:IsShown() then WoWAI.Render() end
	end)

	-- Input box, with Send docked at its right end like a messaging app.
	local SEND_W = 84
	local inputBg = CreateFrame("Frame", nil, f, "BackdropTemplate")
	inputBg:SetPoint("BOTTOMLEFT", panel, "BOTTOMRIGHT", 8, 0)
	inputBg:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -14 - SEND_W - 6, 50)
	inputBg:SetHeight(54)
	ui.inputBg = inputBg
	inputBg:SetBackdrop({
		bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
		edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
		tile = true, tileSize = 16, edgeSize = 12,
		insets = { left = 3, right = 3, top = 3, bottom = 3 },
	})
	inputBg:SetBackdropColor(0, 0, 0, 0.6)
	inputBg:SetBackdropBorderColor(0.5, 0.5, 0.5, 1)

	local inScroll = CreateFrame("ScrollFrame", "WoWAIInputScroll", inputBg, "UIPanelScrollFrameTemplate")
	inScroll:SetPoint("TOPLEFT", inputBg, "TOPLEFT", 8, -6)
	inScroll:SetPoint("BOTTOMRIGHT", inputBg, "BOTTOMRIGHT", -24, 6)

	local input = CreateFrame("EditBox", "WoWAIInput", inScroll)
	input:SetMultiLine(true)
	input:SetAutoFocus(false)
	input:SetFontObject(ChatFontNormal)
	input:SetMaxLetters(0)
	input:SetSize(500, 40)
	input:SetScript("OnEnterPressed", function(self)
		if IsShiftKeyDown and IsShiftKeyDown() then self:Insert("\n") else WoWAI.SendFromInput() end
	end)
	input:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	inScroll:SetScrollChild(input)
	inScroll:HookScript("OnSizeChanged", function(self, w, h)
		input:SetWidth(w)
	end)
	inputBg:SetScript("OnMouseDown", function() input:SetFocus() end)
	ui.input = input

	-- Send and Stop share the right side of the composer.
	local send = MakeButton(f, "Send", SEND_W, WoWAI.SendFromInput)
	send:SetHeight(25)
	send:SetPoint("TOPLEFT", inputBg, "TOPRIGHT", 6, 0)
	ui.send = send
	local stop = MakeButton(f, "Stop", SEND_W, WoWAI.Stop)
	stop:SetHeight(25)
	stop:SetPoint("TOPLEFT", send, "BOTTOMLEFT", 0, -4)
	stop:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText("Stop this chat's AI")
		GameTooltip:AddLine("Cancels its running or queued request. Other chats keep running. You can edit your next message; Stop cannot undo actions already completed.", 0.8, 0.8, 0.8, true)
		GameTooltip:Show()
	end)
	stop:SetScript("OnLeave", function() GameTooltip:Hide() end)
	ui.stop = stop

	-- Connect stands in for Send until the bridge has been seen (see UpdateConnect).
	local connect = MakeButton(f, "Connect", SEND_W, WoWAI.Connect)
	connect:SetHeight(25)
	connect:SetPoint("TOPLEFT", inputBg, "TOPRIGHT", 6, 0)
	connect:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText("Connect to the bridge")
		GameTooltip:AddLine("The bridge must be running on this PC (npm start in wow-ai, or wow-ai in your project). The light turns green once it answers.", 0.8, 0.8, 0.8, true)
		GameTooltip:Show()
	end)
	connect:SetScript("OnLeave", function() GameTooltip:Hide() end)
	connect:Hide()
	ui.connect = connect

	-- Reload is the fallback transport's button; it sits apart on the right and
	-- only shows when a reload would do something (see UpdateStatus).
	local refresh = MakeButton(f, "Reload", 70, function() SafeReload() end)
	refresh:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -24, 16)
	refresh:Hide()
	ui.refresh = refresh
	local latest = MakeButton(f, "Latest", 75, function()
		scroll:SetVerticalScroll(scroll:GetVerticalScrollRange() or 0)
	end)
	latest:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -104, 16)
	latest:Hide(); ui.latest = latest

	-- Bottom row: Clear, plus Resend while a message is in flight. Rename, Folder
	-- and Delete live on each chat row in the left panel.
	local clear = MakeButton(f, "Clear", 60, function()
		local c = ActiveChat()
		if c then wipe(c.history) end
		WoWAI.Render()
	end)
	clear:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 14, 16)

	local resend = MakeButton(f, "Resend", 70, WoWAI.Resend)
	resend:SetPoint("LEFT", clear, "RIGHT", 6, 0)
	resend:Hide()
	ui.resend = resend
	local settingsButton = MakeButton(f, "Settings", 80, function() if WoWAI.ShowChatSettings then WoWAI.ShowChatSettings() end end)
	settingsButton:SetPoint("LEFT", resend, "RIGHT", 6, 0)
	local promptsButton = MakeButton(f, "Prompts", 80, function() if WoWAI.ShowPromptLibrary then WoWAI.ShowPromptLibrary() end end)
	promptsButton:SetPoint("LEFT", settingsButton, "RIGHT", 6, 0)

	-- A named, always-present button so a keybinding can click it (see /wow-ai bind).
	local hotkey = CreateFrame("Button", "WoWAIRefreshButton", UIParent)
	hotkey:SetSize(1, 1)
	hotkey:SetPoint("TOPLEFT", UIParent, "TOPLEFT", -10, 10)
	hotkey:SetScript("OnClick", function()
		local c = ActiveChat()
		if c and c.pendingId then
			WoWAI.Send("")
		else
			WoWAI.Toggle()
		end
	end)

	local cwd = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	cwd:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 16, 4)
	cwd:SetPoint("RIGHT", f, "RIGHT", -30, 0)
	cwd:SetJustifyH("LEFT")
	cwd:SetWordWrap(false)
	ui.cwd = cwd

	-- Resize grip
	local grip = CreateFrame("Button", nil, f)
	grip:SetSize(16, 16)
	grip:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -5, 5)
	grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
	grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
	grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
	grip:SetScript("OnMouseDown", function() f:StartSizing("BOTTOMRIGHT") end)
	grip:SetScript("OnMouseUp", function()
		f:StopMovingOrSizing()
		s.width, s.height = f:GetSize()
	end)

	-- Mini bar: what the window collapses into. Click it to expand, drag to move.
	local m = CreateFrame("Frame", "WoWAIMini", UIParent, "BackdropTemplate")
	ui.mini = m
	m:SetSize(250, 30)
	if s.miniPoint then
		m:SetPoint(s.miniPoint, UIParent, s.miniRelPoint or s.miniPoint, s.miniX or 0, s.miniY or 0)
	else
		m:SetPoint("TOP", UIParent, "TOP", 0, -40)
	end
	m:SetFrameStrata("DIALOG")
	m:SetMovable(true)
	m:SetClampedToScreen(true)
	m:EnableMouse(true)
	m:RegisterForDrag("LeftButton")
	m:SetScript("OnDragStart", function(self)
		self.dragging = true
		self:StartMoving()
	end)
	m:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		s.miniPoint, s.miniRelPoint, s.miniX, s.miniY = point, relPoint, x, y
		C_Timer.After(0, function() self.dragging = nil end)
	end)
	m:SetScript("OnMouseUp", function(self, button)
		if button == "LeftButton" and not self.dragging then
			WoWAI.Minimize(false)
		end
	end)
	m:SetBackdrop(BACKDROP)
	m:SetBackdropColor(0.05, 0.05, 0.07, 0.95)
	m:SetBackdropBorderColor(0.6, 0.6, 0.6, 1)
	m:Hide()

	local miniDotHolder, miniDot = MakeDot(m)
	miniDotHolder:SetPoint("LEFT", m, "LEFT", 9, 0)
	ui.miniDot = miniDot

	local mlabel = m:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	mlabel:SetPoint("LEFT", miniDotHolder, "RIGHT", 6, 0)
	mlabel:SetText("WoW AI")
	ui.miniLabel = mlabel

	local badge = m:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	badge:SetPoint("LEFT", mlabel, "RIGHT", 8, 0)
	badge:SetPoint("RIGHT", m, "RIGHT", -26, 0)
	badge:SetJustifyH("LEFT")
	badge:SetWordWrap(false)
	ui.miniBadge = badge

	local ok, pulse = pcall(function()
		local g = badge:CreateAnimationGroup()
		local a1 = g:CreateAnimation("Alpha")
		a1:SetFromAlpha(1)
		a1:SetToAlpha(0.25)
		a1:SetDuration(0.6)
		a1:SetOrder(1)
		local a2 = g:CreateAnimation("Alpha")
		a2:SetFromAlpha(0.25)
		a2:SetToAlpha(1)
		a2:SetDuration(0.6)
		a2:SetOrder(2)
		g:SetLooping("REPEAT")
		return g
	end)
	if ok then ui.miniPulse = pulse end

	local mclose = CreateFrame("Button", nil, m, "UIPanelCloseButton")
	mclose:SetSize(24, 24)
	ui.miniClose = mclose
	mclose:SetPoint("RIGHT", m, "RIGHT", -2, 0)
	mclose:SetScript("OnClick", function() WoWAI.Toggle(false) end)
	mclose:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_LEFT")
		GameTooltip:SetText("Quit: hide completely (/wow-ai brings it back)")
		GameTooltip:Show()
	end)
	mclose:SetScript("OnLeave", function() GameTooltip:Hide() end)
	if WoWAI.ApplyGoblinTheme then WoWAI.ApplyGoblinTheme(f, ui) end
	WoWAI.ApplySidebarLayout()
end

function WoWAI.Toggle(show)
	if not ui.frame then return end
	if show == nil then show = not ui.frame:IsShown() end
	if show then
		db.settings.minimized = false
		local c = ActiveChat()
		if c then c.unread = 0 end
	end
	if ui.mini then ui.mini:Hide() end
	if not show then ui.quitting = true end
	ui.frame:SetShown(show)
	ui.quitting = nil
	db.settings.shown = show
	if show then
		WoWAI.Render()
		-- No auto-focus: the game keeps the keyboard until you click the box.
		-- No automatic hello either: if the bridge hasn't been seen, the panel
		-- shows Connect in place of Send and waits for a click.
	end
	WoWAI.UpdateMini()
end

function WoWAI.Minimize(mini)
	if not ui.frame then return end
	if mini == nil then mini = not db.settings.minimized end
	if mini then
		db.settings.minimized = true
		db.settings.shown = true
		ui.frame:Hide() -- OnHide shows the mini bar
		if ui.mini and not ui.mini:IsShown() then ui.mini:Show() end
		WoWAI.UpdateMini()
	else
		WoWAI.Toggle(true)
	end
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------

local HELP = table.concat({
	"/wow-ai                        toggle the window (/ai, /wowai and the old /wow-claude are the same command)",
	"/wow-ai mini                   collapse to the small bar (click the bar to expand)",
	"/wow-ai hide                   hide the window completely",
	"/ai <text>                         send <text> to the current chat straight from the game chat box (/wow-ai <text> too). A message that starts with a command word is still sent when the rest of the line doesn't fit that command",
	"/r <text>                          replies to the agent when it was the last to message you (else normal whisper reply)",
	"/wow-ai echo summary|full|short|off|<chars>   how much of each reply to print in the game chat (summary = the agent's closing TL;DR lines)",
	"/wow-ai longchat on|off        allow long /ai messages (256 KiB after link expansion)",
	"/wow-ai new [name]             start a new chat (its own agent session, like a new terminal)",
	"/wow-ai chat <n|name>          switch chats (or click one in the left panel)",
	"/wow-ai rename [name]          rename the current chat (no name = dialog; right-clicking the chat in the left panel offers it too)",
	"/wow-ai delete                 delete the current chat",
	"/wow-ai cd <folder>            folder this chat's agent works in (relative to the bridge's folder; no folder = back to default). Right-clicking the chat in the left panel and picking Folder does the same",
	"/wow-ai agent [name]           which agent this chat talks to (no name = show; default = the bridge's). Right-clicking the chat and picking Agent does the same",
	"/wow-ai reset                  next message in this chat starts a fresh agent session",
	"/wow-ai context [on|off]       what the agent is told about your character and where you are (no argument = show it)",
	"/wow-ai map [...]              map layers the agent drew, the route navigator and herb/ore nodes (no argument = status and subcommands; /aimap is the same)",
	"/wow-ai mode pixel             no-reload transport (default)",
	"/wow-ai mode reload            fallback transport: a /reload per step",
	"/wow-ai resend                 show the strip again if the bridge missed it",
	"/wow-ai reload                 reload now (also frees the slot pool)",
	"/wow-ai stop                   cancel this chat's running/queued AI request (cancel is an alias)",
	"/wow-ai copy                   open the last reply in a selectable box for Ctrl+C",
	"/wow-ai macro undo             undo the last macro the agent's button created or changed",
	"/wow-ai macro show             open the latest macro buttons in this chat",
	"/wow-ai bind <key>             hotkey: checks for a reply while waiting, else toggles the window",
	"/wow-ai auto                   automatic reload is disabled; use the Reload button or /wow-ai reload",
	"/wow-ai signal on|off          the cheap sound-file readiness check (off if it spams errors)",
	"/wow-ai slots                  how many reply slots are still free this session",
	"/wow-ai diag                   transport diagnostics (is the cheap sound-file channel working?)",
	"/wow-ai clear                  clear this chat's transcript",
	"/wow-ai voice on|off|stop       optional local Windows reply audio (off by default)",
	"/wow-ai voice summary|full      automatic audio mode; Listen buttons can override it",
	"/wow-ai voice volume 70         volume 0-100; rate -10 to 10; name <Windows voice>",
}, "\n")

-- What each subcommand accepts, so that free text which happens to start with
-- one of these words ("delete the unused imports", "help me with this macro")
-- is sent as a message instead of run as a command. 0 = no arguments, 1 = at
-- most one word, a table = one of those words, a function decides, true = anything.
local function OnOffOrNumber(rest)
	return rest == "" or rest == "on" or rest == "off" or tonumber(rest) ~= nil
end

local function ChatArgument(rest)
	if rest == "" or tonumber(rest) or not rest:find("%s") then return true end
	for _, ch in ipairs(db.chats) do
		if ch.name:lower() == rest:lower() then return true end
	end
	return false
end

local COMMAND_ARGS = {
	mini = 0, min = 0, hide = 0, quit = 0, help = 0, clear = 0, delete = 0, reset = 0, copy = 0,
	cancel = 0, stop = 0, resend = 0, reload = 0, refresh = 0, slots = 0, diag = 0,
	context = { [""] = true, on = true, off = true }, ctx = { [""] = true, on = true, off = true },
	mode = { [""] = true, pixel = true, reload = true },
	signal = { [""] = true, on = true, off = true }, longchat = { [""] = true, on = true, off = true },
	auto = OnOffOrNumber,
	echo = function(rest) return rest == "" or rest == "summary" or rest == "full" or rest == "short" or rest == "off" or tonumber(rest) ~= nil end,
	bind = 1, agent = 1,
	chat = ChatArgument, chats = ChatArgument,
	cd = true, new = true, rename = true,
	map = true, -- /wow-ai map ...: Map.lua (layers, navigator, herb/ore nodes)
	voice = true, -- Audio controls stay local and never become model prompts.
	settings = 0, models = 0,
	macro = { undo = true, show = true }, -- "/ai macro for my warrior" still goes to the agent
}

local function IsCommand(cmd, rest)
	local spec = COMMAND_ARGS[cmd]
	if spec == nil then return false end
	if spec == true then return true end
	if spec == 0 then return rest == "" end
	if spec == 1 then return not rest:find("%s") end
	if type(spec) == "table" then return spec[rest:lower()] == true end
	return spec(rest) == true
end

local function ApplyLongChat()
	local box = ChatFrame1EditBox
	if not box or not box.SetMaxLetters then return end
	box:SetMaxLetters(db.settings.longchat and 0 or 255)
end

SLASH_WOWAI1 = "/wow-ai"
SLASH_WOWAI2 = "/wowai"
SLASH_WOWAI3 = "/wow-claude" -- the project's old name, kept so old habits and macros still work
SLASH_WOWAI4 = "/ai" -- the short form: /ai <text> sends, /ai agent codex and the rest work too
SLASH_WOWAI5 = "/ask"
SlashCmdList["WOWAI"] = function(msg)
	msg = Trim(msg or "")
	local cmd, rest = msg:match("^(%S+)%s*(.-)$")
	cmd = cmd and cmd:lower() or ""
	local s = db.settings
	local c = ActiveChat()

	-- Anything that isn't a command, or a command word followed by something it
	-- doesn't take, is a message for the agent.
	if cmd ~= "" and not IsCommand(cmd, rest) then
		WoWAI.Send(msg)
		return
	end
	if cmd == "" then
		WoWAI.Toggle()
	elseif cmd == "settings" or cmd == "models" then
		if WoWAI.ShowChatSettings then WoWAI.ShowChatSettings() end
	elseif cmd == "voice" then
		local op, value = rest:match("^(%S+)%s*(.-)$")
		WoWAI.Voice(op and op:lower() or "status", value)
		if not op or op:lower() == "status" then if WoWAI.ShowVoiceSettings then WoWAI.ShowVoiceSettings() end end
	elseif cmd == "mini" or cmd == "min" then
		WoWAI.Minimize(true)
	elseif cmd == "new" then
		WoWAI.NewChat(rest)
	elseif cmd == "chat" or cmd == "chats" then
		local n = tonumber(rest)
		local target = n and db.chats[n]
		if not target and rest ~= "" then
			for _, ch in ipairs(db.chats) do
				if ch.name:lower() == rest:lower() then target = ch end
			end
		end
		if target then
			WoWAI.SwitchChat(target.id)
		else
			local lines = {}
			for i, ch in ipairs(db.chats) do
				table.insert(lines, i .. ". " .. ch.name .. (ch.id == db.activeChat and "  (current)" or "") .. (ch.pendingId and "  working" or "") .. ((ch.unread or 0) > 0 and ("  " .. ch.unread .. " new") or ""))
			end
			AddHistory(c, "system", "Chats:\n" .. table.concat(lines, "\n"))
			WoWAI.Render()
		end
		WoWAI.Toggle(true)
	elseif cmd == "rename" then
		if rest ~= "" then
			c.name = rest:sub(1, 24)
			WoWAI.Render()
		else
			WoWAI.RenameActive()
		end
		WoWAI.Toggle(true)
	elseif cmd == "delete" then
		WoWAI.DeleteChat()
	elseif cmd == "cd" then
		WoWAI.SetFolder(rest, c)
		WoWAI.Toggle(true)
	elseif cmd == "map" then
		if WoWAIMap then WoWAIMap.Command(rest) else print("|cff66ccff[WoW AI]|r the map module did not load") end
	elseif cmd == "agent" then
		WoWAI.SetAgent(rest, c)
		WoWAI.Toggle(true)
	elseif cmd == "reset" then
		c.resetNext = true
		local where = ChatFolder(c)
		AddHistory(c, "system", "Next message starts a fresh " .. ChatAgentName(c) .. " session" .. (where ~= "" and (" in " .. where) or ""))
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "context" or cmd == "ctx" then
		s.context = false
		run.contextSent = nil
		run.lastHelloAt = nil
		if WoWAI.IsConnected() then WoWAI.SayHello() end
		AddHistory(c, "system", "Research context comes from saved addon files through Goblin Eye MCP. Chat sender name and realm are attached automatically. Gear, stats and quests still come from saved addon files.")
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "mode" then
		if rest == "pixel" or rest == "reload" then
			s.mode = rest
			AddHistory(c, "system", "mode set to " .. rest)
		else
			AddHistory(c, "system", "mode is " .. s.mode .. " (pixel or reload)")
		end
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "resend" then
		WoWAI.Resend()
	elseif cmd == "auto" then
		s.autoRefresh = false
		AddHistory(c, "system", "Automatic reload is disabled in this research companion. Click Reload or type /wow-ai reload explicitly.")
		WoWAI.Render()
		WoWAI.UpdateStatus()
		WoWAI.ArmAutoRefresh()
	elseif cmd == "hide" or cmd == "quit" then
		WoWAI.Toggle(false)
	elseif cmd == "macro" and rest == "undo" then
		WoWAI.UndoMacro()
	elseif cmd == "macro" and rest:lower() == "show" then
		ShowMacroButtons(c)
	elseif cmd == "copy" then
		for i = #c.history, 1, -1 do
			if c.history[i].role == "assistant" then
				WoWAI.ShowCopy(c.history[i].text)
				break
			end
		end
	elseif cmd == "echo" then
		if rest == "summary" or rest == "full" or rest == "short" or rest == "off" then
			s.echo = rest
		elseif tonumber(rest) then
			s.echo = tostring(math.max(200, math.floor(tonumber(rest))))
		end
		AddHistory(c, "system", "replies in game chat: " .. s.echo .. " (summary = the agent's TL;DR lines, full = " .. ECHO_DEFAULT .. " chars, short, off, or a number of characters)")
		WoWAI.Render()
	elseif cmd == "longchat" then
		if rest == "on" then s.longchat = true elseif rest == "off" then s.longchat = false end
		ApplyLongChat()
		AddHistory(c, "system", "game chat box limit: " .. (s.longchat and "extended for /ai (256 KiB per prompt; real chat over 255 may be rejected by the server)" or "255 (default)"))
		WoWAI.Render()
	elseif cmd == "signal" then
		if rest == "on" then s.signal = true elseif rest == "off" then s.signal = false end
		AddHistory(c, "system", "signal check is " .. (s.signal and "on" or "off"))
		WoWAI.Render()
	elseif cmd == "slots" then
		local free = 0
		for i = 1, SLOT_COUNT do
			if not C_AddOns.IsAddOnLoaded(SlotName(i)) then free = free + 1 end
		end
		AddHistory(c, "system", free .. " of " .. SLOT_COUNT .. " reply slots free this session (a reload frees all)")
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "refresh" or cmd == "reload" then
		SafeReload()
	elseif cmd == "bind" then
		local key = rest:upper()
		if key ~= "" and not InCombatLockdown() then
			SetBinding(key, "CLICK WoWAIRefreshButton:LeftButton")
			SaveBindings(GetCurrentBindingSet())
			AddHistory(c, "system", key .. " is now bound: checks for a reply while waiting, otherwise toggles this window")
		end
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "diag" then
		local free = 0
		for i = 1, SLOT_COUNT do
			if not C_AddOns.IsAddOnLoaded(SlotName(i)) then free = free + 1 end
		end
		local lines = {
			"sound channel: " .. (signalAvailable and "usable" or "UNUSABLE") .. " (self-test: " .. tostring(signalStats.selftest) .. ")" .. (signalStats.error and (" error: " .. signalStats.error) or ""),
			"signal setting: " .. tostring(s.signal) .. ", marked unreliable this session: " .. tostring(run.signalUnreliable or false),
			"sound checks: " .. signalStats.checks .. ", valid hits: " .. signalStats.hits .. (signalStats.lastHit and (", last hit " .. FmtDur(GetTime() - signalStats.lastHit) .. " ago") or ""),
			"slot polls this session: " .. (run.slotsUsed or 0) .. ", free slots: " .. free .. "/" .. SLOT_COUNT,
			"transcript layout: " .. (ui.layoutStats and ui.layoutStats.hits or 0) .. " cached, " .. (ui.layoutStats and ui.layoutStats.misses or 0) .. " rebuilt",
			"reloads: explicit chat control only (never unrelated keys or combat-end events)",
			"presence: head at " .. tostring(run.presence and run.presence.last or "?") .. ", beats seen: " .. tostring(run.presence and run.presence.beats or 0),
			select(5, WoWAI.BridgeState()),
			"mode: " .. s.mode .. ", session token: " .. tostring(db.session),
		}
		for _, ch in ipairs(db.chats) do
			local a = run.act and run.act[ch.id]
			if ch.pendingId then
				table.insert(lines, ch.name .. ": pending #" .. ch.pendingId .. (a and (", heartbeat " .. (a.unreliable and "unreliable" or (a.count .. " beats"))) or ", no heartbeat state"))
			end
		end
		AddHistory(c, "system", "Diagnostics:\n" .. table.concat(lines, "\n"))
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "cancel" or cmd == "stop" then
		WoWAI.Stop()
	elseif cmd == "clear" then
		wipe(c.history)
		WoWAI.Render()
	elseif cmd == "help" then
		AddHistory(c, "system", HELP)
		WoWAI.Render()
		WoWAI.Toggle(true)
	end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:RegisterEvent("UPDATE_MACROS")
ev:RegisterEvent("CHAT_MSG_WHISPER")
ev:RegisterEvent("CHAT_MSG_BN_WHISPER")
-- A client that does not know one of these still gets the refit before each draw.
pcall(ev.RegisterEvent, ev, "DISPLAY_SIZE_CHANGED")
pcall(ev.RegisterEvent, ev, "UI_SCALE_CHANGED")
ev:SetScript("OnEvent", function(self, event, arg1)
	if event == "ADDON_LOADED" then
		if arg1 == ADDON_NAME then
			InitDB()
		end
	elseif event == "DISPLAY_SIZE_CHANGED" or event == "UI_SCALE_CHANGED" then
		WoWAI.FitStrip()
	elseif event == "CHAT_MSG_WHISPER" or event == "CHAT_MSG_BN_WHISPER" then
		-- A real person whispered: /r belongs to them again.
		run.lastMessenger = "player"
	elseif event == "PLAYER_LOGIN" then
		if not db then InitDB() end
		BuildUI()
		run = { outbound = {}, modelRefreshes = {}, connectionReports = {} }
		SelfTestSignals()
		ProcessInbox()
		if AnyPending() then
			-- Still waiting after a reload: resume polling with a fresh slot pool.
			run.sentAt = GetTime()
			run.polls = 0
			run.act = {}
			for _, ch in ipairs(db.chats) do
				if ch.pendingId then
					-- Beats already written stay valid, so the counter catches up on its own.
					run.act[ch.id] = { next = 1, count = 0, startedAt = GetTime() }
				end
			end
			ScheduleNextPoll()
		end
		local c = ActiveChat()
		if c and c.draft and c.draft ~= "" then
			ui.input:SetText(c.draft)
			if not c.pendingId then c.draft = nil end
		end
		WoWAI.Render()
		if db.settings.shown then
			if db.settings.minimized then
				WoWAI.Minimize(true)
			else
				WoWAI.Toggle(true)
			end
		end
		WoWAI.ArmAutoRefresh()
		WoWAI.UpdateDot()
		if db.settings.longchat then ApplyLongChat() end
		HookReplyCommand()
		C_Timer.NewTicker(TICK_SECONDS, Tick)
		C_Timer.After(3, WoWAI.SayHello)
	elseif event == "UPDATE_MACROS" then
		-- "Create" / "Update" on the macro buttons follows what exists now.
		if ui.frame and ui.frame:IsShown() then WoWAI.Render() end
	elseif event == "PLAYER_REGEN_ENABLED" then
		WoWAI.reloadAfterCombat = nil
		if db then WoWAI.UpdateStatus() end
	end
end)


-- Goblin Eye research UI (generated by build-addon.js)
do
  -- Optional Goblin Eye research UI. All external resources are copyable links;
  -- tool data is displayed as text, never evaluated as Lua or game commands.
  local AI = WoWAI
  if AI.GoblinResearchLoaded then return end
  AI.GoblinResearchLoaded = true
  local BG = { bgFile = "Interface\\ChatFrame\\ChatFrameBackground", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", tile = true, tileSize = 16, edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } }
  local viewer
  local function Safe(s) return (tostring(s or ""):gsub("|", "¦")) end
  function AI.ResearchBody(text)
   local safe = Safe(text)
   safe = safe:gsub("%*%*(.-)%*%*", "|cffffd778%1|r")
   safe = safe:gsub("^#+%s*([^\n]+)", "|cffffd778%1|r")
   safe = safe:gsub("\n#+%s*([^\n]+)", "\n|cffffd778%1|r")
   return safe
  end
  local function Button(parent, text, w, fn)
   local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
   b:SetSize(w, 22); b:SetText(text); b:SetScript("OnClick", fn)
   if AI.SkinButton then AI.SkinButton(b) end
   return b
  end
  local voiceWindow
  function AI.RefreshVoiceSettings()
   if not voiceWindow then return end
   local s = AI.SpeechInfo()
   local desktop = not s.profile or s.profile == "desktop"
   voiceWindow.slower:SetEnabled(desktop); voiceWindow.faster:SetEnabled(desktop)
   voiceWindow.playSummary:SetEnabled(not s.busy);voiceWindow.playFull:SetEnabled(not s.busy);voiceWindow.testVoice:SetEnabled(not s.busy)
   local voice = s.profile == "goblin" and "Goblin (local)" or s.profile == "orc" and "Orc (local)" or ((s.voice or "") ~= "" and s.voice or "Windows default")
   voiceWindow.status:SetText(Safe("Automatic replies: " .. (s.enabled and "ON" or "OFF") .. " | " .. (s.mode or "summary") .. "\nVolume: " .. (s.volume or 70) .. " | " .. (s.phase or "Idle") .. "\nVoice: " .. voice .. "\n" .. (s.error or "")))
  end
  function AI.ShowVoiceSettings()
   if not voiceWindow then
    local f = CreateFrame("Frame", "WoWAIVoiceSettings", UIParent, "BackdropTemplate")
    f:SetSize(440, 340); f:SetPoint("CENTER"); f:SetFrameStrata("FULLSCREEN_DIALOG"); f:SetClampedToScreen(true)
    f:SetBackdrop(BG); f:SetBackdropColor(0.035, 0.05, 0.06, 0.98); f:EnableMouse(true)
    tinsert(UISpecialFrames, "WoWAIVoiceSettings")
    local x = CreateFrame("Button", nil, f, "UIPanelCloseButton"); x:SetPoint("TOPRIGHT", -3, -3)
    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge"); title:SetPoint("TOPLEFT", 16, -14); title:SetText("Goblin Eye - local voice")
    f.status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); f.status:SetPoint("TOPLEFT", 16, -44); f.status:SetWidth(402); f.status:SetJustifyH("LEFT"); f.status:SetWordWrap(true)
    local function Control(label, op, value, xPos, yPos)
     local b = Button(f, label, 94, function() AI.Voice(op, type(value) == "function" and value() or value) end)
     b:SetPoint("TOPLEFT", xPos, -yPos); return b
    end
    Control("Auto on", "on", "", 16, 135); Control("Auto off", "off", "", 120, 135)
    Control("Summary", "summary", "", 224, 135); Control("Full replies", "full", "", 328, 135)
    Control("Volume -", "volume", function() return math.max(0, (AI.SpeechInfo().volume or 70) - 10) end, 16, 164)
    Control("Volume +", "volume", function() return math.min(100, (AI.SpeechInfo().volume or 70) + 10) end, 120, 164)
    f.slower = Control("Slower", "rate", function() return math.max(-10, (AI.SpeechInfo().rate or 0) - 1) end, 224, 164)
    f.faster = Control("Faster", "rate", function() return math.min(10, (AI.SpeechInfo().rate or 0) + 1) end, 328, 164)
    f.playSummary=Control("Play TL;DR", "listen", "", 16, 193); f.playFull=Control("Play full", "listenfull", "", 120, 193)
    Control("Stop voice", "stop", "", 224, 193); Control("Refresh", "status", "", 328, 193)
    Control("Goblin", "character", "goblin", 16, 222); Control("Orc", "character", "orc", 120, 222); Control("Desktop", "character", "desktop", 224, 222)
    f.testVoice=Control("Test voice", "preview", "", 16, 251)
    local note = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); note:SetPoint("TOPLEFT", 16, -282); note:SetWidth(402); note:SetJustifyH("LEFT")
    note:SetText("Goblin and Orc use your private local voice files.\nPlay reads a saved summary or full reply; Stop cancels playback.\nCharacter voices prepare once, then reuse the loaded model.")
    voiceWindow = f
   end
   AI.RefreshVoiceSettings(); voiceWindow:Show()
  end
  -- Byte boundaries must not split a UTF-8 character in the game's strings.
  function AI.ResearchPages(text, size)
   text, size = tostring(text or ""), math.max(4, size or 3500)
   local pages, from = {}, 1
   while from <= #text do
    local last = math.min(#text, from + size - 1)
    if last < #text then
     while last >= from and text:byte(last + 1) >= 128 and text:byte(last + 1) < 192 do last = last - 1 end
     local chunk = text:sub(from, last)
     local newline = chunk:match(".*()\n")
     if newline and newline > size / 2 then last = from + newline - 1 end
    end
    pages[#pages + 1] = text:sub(from, last); from = last + 1
   end
   if #pages == 0 then pages[1] = "" end
   return pages
  end
  function AI.ResearchPreview(text, size)
   local pages = AI.ResearchPages(text, size)
   return pages[1], #pages > 1
  end
  -- Plain text search: returned positions correspond to the original UTF-8 bytes.
  function AI.ResearchFindPage(pages, query, after)
   query = tostring(query or ""):lower()
   if query == "" then return nil end
   local text = table.concat(pages)
   local position = text:lower():find(query, (after or 0) + 1, true)
   if not position and (after or 0) > 0 then position = text:lower():find(query, 1, true) end
   if not position then return nil end
   local offset = 0
   for i, page in ipairs(pages) do
    if position <= offset + #page then return i, position end
    offset = offset + #page
   end
  end
  function AI.ResearchURLs(text)
   local out, seen = {}, {}
   for url in tostring(text or ""):gmatch("https?://[^%s<>\"|]+") do
    url = url:gsub("[%)%],.;]+$", "")
    local host = url:match("^https?://([^/]+)")
    if host and not host:find("@", 1, true) and (url:match("^https://") or host == "127.0.0.1:8765" or host == "localhost:8765") and not seen[url] then
     out[#out + 1] = { label = host, url = url }; seen[url] = true
    end
    if #out >= 12 then break end
   end
   return out
  end
  function AI.ResearchFont(fs)
   local font, _, flags = ChatFontNormal:GetFont()
   if font then fs:SetFont(font, (WoWAIDB and WoWAIDB.settings.fontSize) or 14, flags or "") end
  end
  function AI.ShowResearchDocument(title, text)
   if not viewer then
    local f = CreateFrame("Frame", "WoWAIResearchReader", UIParent, "BackdropTemplate")
    f:SetSize(660, 490); f:SetPoint("CENTER"); f:SetFrameStrata("FULLSCREEN_DIALOG")
    f:SetClampedToScreen(true); f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving); f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:SetBackdrop(BG); f:SetBackdropColor(0.035, 0.05, 0.06, 0.98); f:SetBackdropBorderColor(0.5, 0.7, 0.4, 1)
    tinsert(UISpecialFrames, "WoWAIResearchReader")
    local x = CreateFrame("Button", nil, f, "UIPanelCloseButton"); x:SetPoint("TOPRIGHT", -3, -3)
    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge"); f.title:SetPoint("TOPLEFT", 16, -14); f.title:SetWidth(595); f.title:SetJustifyH("LEFT")
    local scroll = CreateFrame("ScrollFrame", nil, f, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", 16, -76); scroll:SetPoint("BOTTOMRIGHT", -34, 48)
    local content = CreateFrame("Frame", nil, scroll); content:SetSize(606, 1); scroll:SetScrollChild(content)
    f.body = content:CreateFontString(nil, "OVERLAY", "ChatFontNormal")
    f.body:SetPoint("TOPLEFT"); f.body:SetWidth(606); f.body:SetJustifyH("LEFT"); f.body:SetJustifyV("TOP"); f.body:SetWordWrap(true); f.body:SetNonSpaceWrap(true)
    f.body:SetTextColor(0.93, 0.95, 0.90); f.scroll, f.content = scroll, content
    function f:Refresh()
     self.body:SetText(Safe(self.pages[self.page])); AI.ResearchFont(self.body)
     self.content:SetHeight(math.max(1, self.body:GetStringHeight() or 14))
     self.scroll:SetVerticalScroll(0); self.pageText:SetText(self.page .. " / " .. #self.pages)
     self.prev:SetEnabled(self.page > 1); self.next:SetEnabled(self.page < #self.pages)
    end
    f.prev = Button(f, "Previous", 80, function() f.page = math.max(1, f.page - 1); f:Refresh() end); f.prev:SetPoint("BOTTOMLEFT", 16, 14)
    f.next = Button(f, "Next", 80, function() f.page = math.min(#f.pages, f.page + 1); f:Refresh() end); f.next:SetPoint("LEFT", f.prev, "RIGHT", 6, 0)
    f.pageText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); f.pageText:SetPoint("LEFT", f.next, "RIGHT", 12, 0)
    local copy = Button(f, "Copy all", 90, function() AI.ShowCopy(f.text) end); copy:SetPoint("BOTTOMRIGHT", -16, 14)
    f.find = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    f.find:SetSize(245, 22); f.find:SetPoint("TOPLEFT", 22, -42); f.find:SetAutoFocus(false)
    f.find:SetMaxLetters(120); f.find:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    f.findStatus = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.findStatus:SetPoint("TOPLEFT", 370, -46); f.findStatus:SetWidth(245); f.findStatus:SetJustifyH("LEFT")
    local function FindNext()
     local query = f.find:GetText()
     if query ~= f.lastQuery then f.findPosition = 0 end
     f.lastQuery = query
     local page, position = AI.ResearchFindPage(f.pages, query, f.findPosition)
     if page then
      f.findPosition = position; f.page = page; f:Refresh(); f.findStatus:SetText("Found on page " .. page)
     else f.findStatus:SetText(query == "" and "Enter text to find" or "No match") end
    end
    f.find:SetScript("OnEnterPressed", FindNext)
    local find = Button(f, "Find next", 88, FindNext); find:SetPoint("TOPLEFT", 276, -42)
    viewer = f
   end
   viewer.text = tostring(text or ""); viewer.pages = AI.ResearchPages(viewer.text); viewer.page = 1
   viewer.findPosition, viewer.lastQuery = 0, nil; viewer.find:SetText(""); viewer.findStatus:SetText("Find within this document")
   viewer.title:SetText(Safe(title)); viewer:Show(); viewer:Refresh()
  end
  local function Tip(b, text)
   b.tip = text
   b:SetScript("OnEnter", function(self) GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetText(Safe(self.tip)); GameTooltip:Show() end)
   b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  end
  function AI.EvidenceStamp(card, now)
   if card.capture_precision == "date" then return "Daily record: " .. card.captured_at .. " (time unknown)" end
   if (card.captured_epoch or 0) > 0 then
    local age = (now or time()) - card.captured_epoch
    if age < 0 then return "Capture timestamp is in the future" end
    local minutes = math.floor(age / 60)
    if minutes < 1 then return "Scan: under 1m ago" end
    if minutes < 60 then return "Scan: " .. minutes .. "m ago" end
    if minutes < 1440 then return "Scan: " .. math.floor(minutes / 60) .. "h " .. (minutes % 60) .. "m ago" end
    return "Scan: " .. math.floor(minutes / 1440) .. "d " .. math.floor((minutes % 1440) / 60) .. "h ago"
   end
   if card.type == "price" or card.type == "aggregate" or card.type == "coverage" then return "Scan time unknown" end
   return "Source facts; no live scan"
  end
  function AI.EvidenceDocument(card)
   local lines = { card.title .. " - " .. card.badge, card.headline, "Market: " .. (card.market_key ~= "" and card.market_key or "Not a price quote"), "Source: " .. (card.source_key ~= "" and card.source_key or "See tool results"), AI.EvidenceStamp(card) }
   if card.captured_at and card.captured_at ~= "" then lines[#lines + 1] = "Capture: " .. card.captured_at end
   for _, f in ipairs(card.fields or {}) do lines[#lines + 1] = f.label .. ": " .. f.value end
   for _, note in ipairs(card.notes or {}) do lines[#lines + 1] = "Note: " .. note end
   return table.concat(lines, "\n")
  end
  function AI.EvidenceDraft(card)
   local text = "Research item ID " .. card.item_id
   if card.market_key and card.market_key:match("^[%w_.%-]+$") then text = text .. " in market " .. card.market_key end
   text = text .. " using current saved evidence. Check asking prices and acquisition requirements."
   if WoWAIInput and WoWAIInput:GetText() == "" then
    WoWAIInput:SetText(text); WoWAIInput:SetFocus()
   else AI.ShowCopy(text) end -- Preserve an existing draft; never send automatically.
  end
  function AI.DrawEvidence(b, message, offset, width, refresh)
   local research = message.research
   local cards = research and research.cards or {}
   b.evidenceFrames = b.evidenceFrames or {}
   for _, frame in ipairs(b.evidenceFrames) do frame:Hide() end
   if #cards == 0 then if b.evidenceHeader then b.evidenceHeader:Hide() end; return offset end
   if not b.evidenceHeader then b.evidenceHeader = Button(b, "", 260, function() end) end
   local header = b.evidenceHeader
   header:ClearAllPoints(); header:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 0, -6 - offset)
   header:SetWidth(math.min(310, width - 24)); header:Show()
   header:SetText((message.evidenceOpen and "[-]" or "[+]") .. " Evidence - " .. #cards .. " cards")
   header:SetScript("OnClick", function() message.evidenceOpen = not message.evidenceOpen; refresh() end)
   offset = offset + 28
   local pageCount = math.ceil(#cards / 3)
   message.evidencePage = math.max(1, math.min(pageCount, message.evidencePage or 1))
   if message.evidenceOpen then
    message.evidenceDetails = message.evidenceDetails or {}
    for i = (message.evidencePage - 1) * 3 + 1, math.min(message.evidencePage * 3, #cards) do
     local card = cards[i]
     local frame = b.evidenceFrames[i]
     if not frame then
      frame = CreateFrame("Frame", nil, b, "BackdropTemplate"); frame:SetBackdrop(BG)
      frame.title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
      frame.title:SetPoint("TOPLEFT", 10, -10); frame.title:SetJustifyH("LEFT"); frame.title:SetWordWrap(true)
      frame.body = frame:CreateFontString(nil, "OVERLAY", "ChatFontNormal")
      frame.body:SetPoint("TOPLEFT", frame.title, "BOTTOMLEFT", 0, -5); frame.body:SetJustifyH("LEFT"); frame.body:SetWordWrap(true); frame.body:SetNonSpaceWrap(true)
      frame.details = Button(frame, "Details", 65, function() end)
      frame.result = Button(frame, "Tool result", 82, function() end)
      frame.copy = Button(frame, "Copy card", 82, function() end)
      frame.item = Button(frame, "Item", 50, function() end)
      frame.ask = Button(frame, "Ask more", 75, function() end)
      b.evidenceFrames[i] = frame
     end
     local narrow = width < 490
     frame.evidenceCard = card
     local amber = card.badge == "Classic baseline" or card.type == "aggregate"
     frame:SetBackdropColor(0.04, 0.065, 0.075, 0.96); frame:SetBackdropBorderColor(amber and 0.65 or 0.28, amber and 0.48 or 0.62, amber and 0.20 or 0.64, 1)
     if AI.ThemeEvidence then AI.ThemeEvidence(frame,amber) end
     frame.title:SetWidth(width - 58); frame.title:SetText(Safe(card.title .. "  [" .. card.badge .. "]"))
     local lines = {card.headline, (card.market_key ~= "" and card.market_key .. " | " or "") .. (card.source_key ~= "" and card.source_key or "See tool result"), AI.EvidenceStamp(card)}
     if not message.evidenceDetails[card.key] then
      for _, f in ipairs(card.fields or {}) do
       if f.label == "Listed units" or f.label == "Recorded quantity" or f.label == "Gathering requirement" or f.label == "Region" or f.label == "File import errors" then lines[#lines + 1] = f.label .. ": " .. f.value end
      end
     end
     if message.evidenceDetails[card.key] then
      for _, f in ipairs(card.fields or {}) do lines[#lines + 1] = f.label .. ": " .. f.value end
      for _, note in ipairs(card.notes or {}) do lines[#lines + 1] = "Note: " .. note end
      if card.captured_at ~= "" then lines[#lines + 1] = "Capture: " .. card.captured_at end
     end
     frame.body:SetWidth(width - 58); frame.body:SetText(Safe(table.concat(lines, "\n"))); AI.ResearchFont(frame.body)
     local buttonsY = 10 + math.max(14, frame.title:GetStringHeight()) + 5 + math.max(14, frame.body:GetStringHeight()) + 8
     local function Place(q, x, row) q:ClearAllPoints(); q:SetPoint("TOPLEFT", 10 + x, -buttonsY - row * 26); q:Show() end
     Place(frame.details,0,0); Place(frame.result,70,0); Place(frame.copy,157,0)
     local itemRow = narrow and 1 or 0
     Place(frame.item,narrow and 0 or 244,itemRow); Place(frame.ask,narrow and 55 or 299,itemRow)
     frame.details:SetText(message.evidenceDetails[card.key] and "Less" or "Details")
     frame.details:SetScript("OnClick", function() message.evidenceDetails[card.key] = not message.evidenceDetails[card.key]; refresh() end)
     local call
     for _, c in ipairs(research.calls or {}) do if c.id == card.tool_id then call = c; break end end
     frame.result:SetEnabled(call ~= nil)
     frame.result:SetScript("OnClick", function() if call then AI.ShowResearchDocument(card.title .. " - " .. call.name, call.result ~= "" and call.result or "No result text supplied.") end end)
     frame.copy:SetScript("OnClick", function() AI.ShowCopy(AI.EvidenceDocument(card)) end)
     frame.item:SetShown((card.item_id or 0) > 0); frame.ask:SetShown((card.item_id or 0) > 0)
     frame.item:SetScript("OnClick", function() SetItemRef("item:" .. card.item_id, card.title, "LeftButton") end)
     frame.item:SetScript("OnEnter", function(self) GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetHyperlink("item:" .. card.item_id); GameTooltip:Show() end)
     frame.item:SetScript("OnLeave", function() GameTooltip:Hide() end)
     frame.ask:SetScript("OnClick", function() AI.EvidenceDraft(card) end)
     Tip(frame.ask, "Draft a follow-up question. You edit it and press Send; an existing draft is preserved.")
     local h = buttonsY + 30 + (narrow and card.item_id > 0 and 26 or 0)
     frame:ClearAllPoints(); frame:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 8, -6 - offset); frame:SetSize(width - 36,h); frame:Show()
     offset = offset + h + 8
    end
   end
   return offset, pageCount
  end
  function AI.DrawResearch(b, message, offset, width, refresh)
   local redraw = refresh
   refresh = function() message.researchUiVersion = (message.researchUiVersion or 0) + 1; redraw() end
   local research, resources = message.research, message.resources or AI.ResearchURLs(message.text)
   b.researchButtons, b.researchTexts = b.researchButtons or {}, b.researchTexts or {}
   local bn, tn, y = 0, 0, offset
   local function Btn(label, x, w, fn, tip)
    bn = bn + 1; local q = b.researchButtons[bn]
    if not q then q = Button(b, "", w, function() end); b.researchButtons[bn] = q end
    q:SetEnabled(true) -- A pooled paging button may previously have been disabled.
    q:SetText(label); q:SetWidth(w); q:ClearAllPoints(); q:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", x, -6 - y)
    q:SetScript("OnClick", fn); Tip(q, tip or label); q:Show(); return q
   end
   local function Text(text)
    tn = tn + 1; local q = b.researchTexts[tn]
    if not q then q = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); q:SetJustifyH("LEFT"); q:SetJustifyV("TOP"); q:SetWordWrap(true); b.researchTexts[tn] = q end
    q:ClearAllPoints(); q:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 8, -6 - y); q:SetWidth(width - 36); q:SetText(Safe(text)); q:Show()
    y = y + math.max(14, q:GetStringHeight() or 14) + 8
   end
   local function Sources(list)
    for i, r in ipairs(list or {}) do
     local source = r
     if type(source.url) == "string" and (source.url:match("^https://") or source.url:match("^http://127%.0%.0%.1:")) then
      Btn("Source " .. i .. " - copy URL", 8, math.min(220, width - 36), function() AI.ShowCopy(source.url) end, (source.label or "Source") .. "\n" .. source.url .. "\nClick to copy the URL for your browser.")
      y = y + 26
     elseif (source.kind == "item" or source.kind == "spell") and tonumber(source.id) and source.id > 0 and source.id == math.floor(source.id) then
      local link = source.kind .. ":" .. source.id
      local button = Btn(source.kind .. ": " .. Safe(source.label or source.id), 8, math.min(250, width - 36), function() SetItemRef(link, source.label or "", "LeftButton") end)
      button:SetScript("OnEnter", function(self) GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetHyperlink(link); GameTooltip:Show() end)
      y = y + 26
     end
    end
   end
   local _, long = AI.ResearchPreview(message.text, 6000)
   if long then Btn("Read full reply", 0, 125, function() AI.ShowResearchDocument("Full reply", message.text) end); y = y + 28 end
   if message.role == "assistant" then
    local speechKey
    if type(message.speech_key) == "string" and message.speech_key:match("^[%w%-]+$") and message.speech_key ~= "" then speechKey = message.speech_key
    elseif type(message.id) == "number" and message.id > 0 and message.id == math.floor(message.id) then speechKey = "id:" .. string.format("%.0f", message.id)
    end
    Btn(speechKey and "Play TL;DR" or "Play latest", 8, 105, function() AI.Voice("listen", speechKey or "") end, speechKey and "Read this saved reply's summary using your selected local voice. If no TL;DR exists, read a short opening preview." or "This reply has no saved identifier. Read the latest saved reply in this chat instead.")
    Btn(speechKey and "Play full" or "Play latest full", 119, 110, function() AI.Voice("listenfull", speechKey or "") end, speechKey and "Read this saved reply's full text. Code blocks and link addresses are skipped." or "Read the latest saved reply in this chat, in full.")
    y = y + 26
    Btn("Stop voice", 8, 105, function() AI.Voice("stop") end)
    Btn("Voice settings", 119, 115, function() AI.ShowVoiceSettings() end)
    y = y + 28
   end
   local pages
   y, pages = AI.DrawEvidence(b, message, y, width, refresh)
   if pages and pages > 1 and message.evidenceOpen then
    local previous = Btn("< Cards", 8, 75, function() message.evidencePage = math.max(1, message.evidencePage - 1); refresh() end)
    local nextPage = Btn("Cards >", 88, 75, function() message.evidencePage = math.min(pages, message.evidencePage + 1); refresh() end)
    previous:SetEnabled(message.evidencePage > 1); nextPage:SetEnabled(message.evidencePage < pages)
    y = y + 26; Text("Evidence page " .. message.evidencePage .. " / " .. pages)
   end
   if research and (research.cards_omitted or 0) > 0 and message.evidenceOpen then Text(research.cards_omitted .. " earlier cards omitted; inspect tool results or the archive.") end
   if research and #(research.calls or {}) > 0 then
    Btn((message.researchOpen and "[-]" or "[+]") .. " Research - " .. (research.total or #research.calls) .. " tool calls", 0, math.min(310, width - 24), function() message.researchOpen = not message.researchOpen; refresh() end)
    y = y + 28
    if message.researchOpen then
     message.toolOpen = message.toolOpen or {}
     if research.elapsed_ms then Text("Agent round trip: " .. string.format("%.1fs", research.elapsed_ms / 1000) .. " (includes model and tools)") end
     if (research.omitted or 0) > 0 then Text("Showing the latest 40 calls; " .. research.omitted .. " earlier calls are in the full archive.") end
     for _, call in ipairs(research.calls) do
      local tool = call
      local open = message.toolOpen[tool.id]
      local status = tool.status == "running" and "Working" or tool.status == "error" and "Failed" or "Done"
      local duration = tool.status ~= "running" and tool.timing_known and ("  " .. string.format("%.1fs", (tool.elapsed or 0) / 1000)) or ""
      Btn((open and "[-] " or "[+] ") .. status .. ": " .. tostring(tool.name) .. duration, 8, width - 36, function() message.toolOpen[tool.id] = not message.toolOpen[tool.id]; refresh() end, tostring(tool.name) .. "\n" .. status .. duration .. "\nClick to expand inputs, results and sources.")
      y = y + 26
      if open then
       if tool.summary and tool.summary ~= "" then Text(tool.summary) end
       Btn("Inputs", 16, 80, function() AI.ShowResearchDocument(tool.name .. " - inputs", tool.input ~= "" and tool.input or "No arguments.") end)
       Btn("Result", 102, 80, function() AI.ShowResearchDocument(tool.name .. " - result", tool.result ~= "" and tool.result or "Waiting for a result.") end)
       y = y + 28; Sources(tool.resources)
      end
     end
     if research.archive and research.archive ~= "" then
      Btn("Copy full archive path", 8, 190, function() AI.ShowCopy(research.archive) end, "Full tool inputs and results are saved locally:\n" .. research.archive); y = y + 28
     end
     if research.archive_error and research.archive_error ~= "" then Text(research.archive_error) end
    end
   end
   if #resources > 0 then
    Btn((message.sourcesOpen and "[-]" or "[+]") .. " Sources - " .. #resources, 0, 150, function() message.sourcesOpen = not message.sourcesOpen; refresh() end); y = y + 28
    if message.sourcesOpen then Sources(resources) end
   end
   for i = bn + 1, #b.researchButtons do b.researchButtons[i]:Hide() end
   for i = tn + 1, #b.researchTexts do b.researchTexts[i]:Hide() end
   return y
  end

end

-- Per-chat model/settings UI
do
  -- Per-chat controls. Catalog data is text only, never executable Lua or commands.
  local AI = WoWAI
  if AI.ChatSettingsLoaded then return end
  AI.ChatSettingsLoaded = true
  local window
  local BG = {bgFile="Interface\\Tooltips\\UI-Tooltip-Background",edgeFile="Interface\\Tooltips\\UI-Tooltip-Border",tile=true,tileSize=16,edgeSize=12,insets={left=4,right=4,top=4,bottom=4}}
  local function Safe(s) return (tostring(s or ""):gsub("|", "¦")) end
  local function Button(parent,label,x,y,w,fn)
   local b=CreateFrame("Button",nil,parent,"UIPanelButtonTemplate");b:SetSize(w,22);b:SetPoint("TOPLEFT",x,-y);b:SetText(label);b:SetScript("OnClick",fn);if AI.SkinButton then AI.SkinButton(b) end;return b
  end
  local function Text(parent,x,y,w,font)
   local t=parent:CreateFontString(nil,"OVERLAY",font or "GameFontHighlightSmall");t:SetPoint("TOPLEFT",x,-y);t:SetWidth(w);t:SetJustifyH("LEFT");t:SetWordWrap(true);return t
  end
  local function Request(page,refresh)
   if not window then return end
   local c=AI.ChatSettingsContext(window.chat);if not c then return end
   AI.RequestModels(c.id,window.search:GetText(),page or 1,refresh,window.free)
   AI.RefreshChatSettings()
  end
  function AI.RefreshChatSettings()
   local f=window;if not f or not f:IsShown() then return end
   local c,s,v,agents,agent,_,refreshing,refreshError,checkReport,checking=AI.ChatSettingsContext(f.chat)
   if not c then f:Hide();return end
   local loading=not v or v.status=="loading"
   local catalogError=v and v.error
   if catalogError=="" then catalogError=nil end
   f.title:SetText(Safe("Settings - " .. c.name))
   f.current:SetText(Safe("Next message: " .. agent .. " | " .. ((c.model or "")~="" and c.model or "configured default")))
   f.defaults:SetText(Safe("Configured model: " .. (v and v.default_model~="" and v.default_model or "agent default") .. " | permissions: " .. (v and v.permission or "waiting for bridge")))
   for i,b in ipairs(f.agents) do
    local id=agents[i];b:SetShown(id~=nil);b.agent=id;b:SetText(Safe(id or ""));b:SetEnabled(id~=agent)
   end
   f.freeButton:SetEnabled(agent=="kilo");f.freeButton:SetText(f.free and "Free only: ON" or "Free only: OFF")
   local ready=v and v.status=="ready" and not loading
   local status
   if refreshing and not checking then
    status=s.mode=="reload" and "Checking models. Reload the UI again to receive the results." or "Checking for model updates..."
   elseif refreshError or catalogError then
    status=(ready and "Saved list shown. " or "") .. (refreshError or catalogError)
   elseif ready then
    status=v.total .. " matches / " .. v.catalog_total .. " models. Cached " .. date("%H:%M:%S",v.fetched_at) .. "."
   else
    status="Check updates to fetch the selected agent's models."
   end
   f.refresh:SetEnabled(not refreshing)
   f.check:SetEnabled(not refreshing)
   f.signIn:SetEnabled(not refreshing and AI.CanSignIn(agent))
   f.status:SetText(Safe(status))
   f.help:SetShown(not checkReport)
   f.checkReport:SetText(Safe(checkReport))
   for i,b in ipairs(f.rows) do
    local m=ready and v.items[i] or nil;b.model=m;b:SetShown(m~=nil)
    if m then
     local pricing=m.free and "FREE" or (m.priced and string.format("$%.4g / $%.4g per 1M input/output tokens",m.input,m.output) or "Price not reported")
     b:SetText(Safe((c.model==m.id and "> " or "") .. m.name .. "\n" .. m.id .. "  |  " .. pricing))
    end
   end
   f.previous:SetEnabled(ready and v.page>1 or false);f.next:SetEnabled(ready and v.page<v.pages or false)
   f.page:SetText(ready and ("Page " .. v.page .. " / " .. v.pages) or "")
   local selected
   if f.selected and f.selected.id==c.model then selected=f.selected end
   if not selected and v then selected=v.selected end
   if not selected and ready then for _,m in ipairs(v.items) do if m.id==(c.model or v.default_model) then selected=m end end end
   local choices=selected and (agent=="kilo" and selected.variants or selected.efforts) or {}
   local key=agent=="kilo" and "variant" or "effort"
   f.reason:SetText(Safe((agent=="kilo" and "Reasoning variant: " or "Reasoning effort: ") .. (c[key] or "configured default")))
   for i,b in ipairs(f.reasonButtons) do
    local value=i==1 and "" or choices[i-1];b:SetShown(value~=nil);b.value=value;b.key=key
    b:SetText(Safe(value=="" and "Default" or value));b:SetEnabled((c[key] or "")~=value)
   end
   f.restrict:SetEnabled(v and v.can_restrict or false)
   f.restrict:SetText(c.restrict and "Research mode: ON" or "Use configured permissions")
   f.context:SetText("Research: saved addon files"); f.context:Disable()
   f.echo:SetText("Chat echo: " .. tostring(s.echo));f.font:SetText("Text size: " .. tostring(s.fontSize))
  end
  function AI.ShowChatSettings(id)
   local c=AI.ChatSettingsContext(id);if not c then return end
   if not window then
    local f=CreateFrame("Frame","WoWAIChatSettings",UIParent,"BackdropTemplate");f:SetSize(660,723);f:SetPoint("CENTER");f:SetFrameStrata("FULLSCREEN_DIALOG");f:SetClampedToScreen(true)
    f:SetBackdrop(BG);f:SetBackdropColor(0.025,0.035,0.04,0.98);f:EnableMouse(true);f:SetMovable(true);f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart",function(self)self:StartMoving()end);f:SetScript("OnDragStop",function(self)self:StopMovingOrSizing()end)
    tinsert(UISpecialFrames,"WoWAIChatSettings")
    local close=CreateFrame("Button",nil,f,"UIPanelCloseButton");close:SetPoint("TOPRIGHT",-3,-3)
    f.title=Text(f,16,14,600,"GameFontNormalLarge")
    f.current=Text(f,16,44,628);f.defaults=Text(f,16,62,628)
    f.agents={}
    for i=1,6 do f.agents[i]=Button(f,"",16+(i-1)*105,89,99,function(b)
     local chat=AI.ChatSettingsContext(f.chat);if chat then AI.SetAgent(b.agent,chat);f.selected=nil;f.free=false;f.search:SetText("");f.catalogPollUntil=GetTime()+120;Request(1) end
    end) end
    f.search=CreateFrame("EditBox",nil,f,"InputBoxTemplate");f.search:SetSize(272,22);f.search:SetPoint("TOPLEFT",24,-120);f.search:SetAutoFocus(false);f.search:SetMaxLetters(100)
    f.search:SetScript("OnEnterPressed",function(self)self:ClearFocus();Request(1)end);f.search:SetScript("OnEscapePressed",function(self)self:ClearFocus()end)
    Button(f,"Search",305,120,72,function()f.search:ClearFocus();Request(1)end)
    f.refresh=Button(f,"Check updates",382,120,108,function()f.catalogPollUntil=GetTime()+120;f.nextCatalogPoll=nil;Request(1,true)end)
    f.freeButton=Button(f,"Free only: OFF",496,120,147,function()f.free=not f.free;Request(1)end)
    f.status=Text(f,16,151,625)
    f.rows={}
    for i=1,10 do
     local b=Button(f,"",16,177+(i-1)*31,627,function(self)
      local chat=AI.ChatSettingsContext(f.chat);if not chat or not self.model then return end
      chat.model=self.model.id;chat.variant,chat.effort=nil,nil;f.selected=self.model;AI.RefreshChatSettings()
     end);b:SetHeight(29);b:GetFontString():SetFontObject("GameFontHighlightSmall");b:GetFontString():SetJustifyH("LEFT");f.rows[i]=b
     b:SetScript("OnEnter",function(self)if self.model then GameTooltip:SetOwner(self,"ANCHOR_RIGHT");GameTooltip:SetText(Safe(self.model.name));GameTooltip:AddLine(Safe(self.model.description),0.8,0.8,0.8,true);GameTooltip:AddLine("Catalog availability does not guarantee account access or remaining quota.",0.8,0.8,0.8,true);GameTooltip:Show()end end)
     b:SetScript("OnLeave",function()GameTooltip:Hide()end)
    end
    f.previous=Button(f,"Previous",16,495,87,function()local _,_,v=AI.ChatSettingsContext(f.chat);Request((v and v.page or 1)-1)end)
    f.next=Button(f,"Next",110,495,87,function()local _,_,v=AI.ChatSettingsContext(f.chat);Request((v and v.page or 1)+1)end)
    f.page=Text(f,210,500,170)
    Button(f,"Default model",382,495,126,function()local chat=AI.ChatSettingsContext(f.chat);if chat then chat.model,chat.variant,chat.effort=nil,nil,nil;f.selected=nil;Request(1)end end)
    Button(f,"Default agent",515,495,128,function()local chat=AI.ChatSettingsContext(f.chat);if chat then AI.SetAgent("default",chat);f.selected=nil;f.free=false;Request(1)end end)
    f.reason=Text(f,16,527,620)
    f.reasonButtons={}
    for i=1,8 do f.reasonButtons[i]=Button(f,"",16+(i-1)*79,546,73,function(b)local chat=AI.ChatSettingsContext(f.chat);if chat then chat[b.key]=b.value~="" and b.value or nil;AI.RefreshChatSettings()end end)end
    f.restrict=Button(f,"",16,578,241,function()local chat=AI.ChatSettingsContext(f.chat);if chat then chat.restrict=not chat.restrict;AI.RefreshChatSettings()end end)
    f.context=Button(f,"",264,578,220,function()local _,s=AI.ChatSettingsContext(f.chat);s.context=false;AI.RefreshChatSettings()end)
    Button(f,"Voice settings",491,578,152,function()AI.ShowVoiceSettings()end)
    f.echo=Button(f,"",16,608,190,function()local _,s=AI.ChatSettingsContext(f.chat);local order={summary="full",full="off",off="summary"};s.echo=order[s.echo] or "summary";AI.RefreshChatSettings()end)
    Button(f,"A-",215,608,45,function()local _,s=AI.ChatSettingsContext(f.chat);s.fontSize=math.max(11,s.fontSize-1);AI.Render();AI.RefreshChatSettings()end)
    Button(f,"A+",266,608,45,function()local _,s=AI.ChatSettingsContext(f.chat);s.fontSize=math.min(22,s.fontSize+1);AI.Render();AI.RefreshChatSettings()end)
    f.font=Text(f,320,614,105)
    f.signIn=Button(f,"Sign in",429,608,80,function()
     f.catalogPollUntil=GetTime()+120;f.nextCatalogPoll=nil
     AI.RequestAgentSignIn(f.chat);AI.RefreshChatSettings()
    end)
    f.check=Button(f,"Check connection",515,608,128,function()
     f.catalogPollUntil=GetTime()+120;f.nextCatalogPoll=nil
     AI.CheckProviderConnection(f.chat);AI.RefreshChatSettings()
    end)
    f.checkReport=Text(f,16,643,625)
    f.help=Text(f,16,643,625)
    f.help:SetText("Model and reasoning choices apply to this chat's next message. Changing them starts a fresh agent session; visible history stays. Research uses saved addon files. Echo, text size and voice settings apply across chats. Research mode only tightens configured permissions.")
    window=f
   end
   window.chat=c.id;window.selected=nil;window.free=false;window.search:SetText("");window:Show();Request(1)
   window.catalogPollUntil=GetTime()+120
   AI.SyncModelCatalogs()
  end
  function AI.PollSettingsCatalogs()
   if not window or not window:IsShown() or not window.catalogPollUntil then return end
   local now=GetTime()
   if now>=window.catalogPollUntil then
    window.catalogPollUntil=nil
    AI.RefreshChatSettings()
    return
   end
   if now<(window.nextCatalogPoll or 0) then return end
   window.nextCatalogPoll=now+10
   local _,_,v,_,_,_,refreshing=AI.ChatSettingsContext(window.chat)
   if refreshing or not v or v.status=="loading" or (v.error and v.error:find("timed out",1,true)) then AI.SyncModelCatalogs() end
  end

end

-- Goblin Eye grimoire theme
do
  -- Original Goblin Eye / warlock presentation. No transport or gameplay hooks.
  local AI = WoWAI
  local unpack = unpack or table.unpack
  if AI.GoblinThemeLoaded then return end
  AI.GoblinThemeLoaded = true
  local EYE = "Interface\\AddOns\\WoWAI\\Media\\GoblinEye.tga"
  local BG = { bgFile="Interface\\Buttons\\WHITE8X8", edgeFile="Interface\\Tooltips\\UI-Tooltip-Border", tile=true, tileSize=16, edgeSize=12, insets={left=3,right=3,top=3,bottom=3} }
  local currentUI
  function AI.EyeGaze(dx,dy)
   local distance=math.sqrt(dx*1.0*dx+dy*1.0*dy)
   local divisor=math.max(100,distance)
   return dx/divisor*0.035,dy/divisor*0.026
  end
  local tones = {
   neutral={bg={0.09,0.065,0.13,0.98},edge={0.43,0.30,0.57,1},text={0.88,0.83,0.95}},
   fel={bg={0.10,0.20,0.09,1},edge={0.48,0.69,0.24,1},text={0.79,1,0.49}},
   danger={bg={0.19,0.07,0.105,1},edge={0.55,0.25,0.32,1},text={0.97,0.65,0.68}},
  }
  local function PaintButton(button,hover)
   local style=tones[button.goblinTone] or tones.neutral
   button.goblinSkin:SetBackdropColor(unpack(style.bg))
   local edge=hover and {0.72,0.86,0.48,1} or style.edge
   button.goblinSkin:SetBackdropBorderColor(unpack(edge))
   local label=button:GetFontString()
   if label then
    if button:IsEnabled() then label:SetTextColor(unpack(style.text)) else label:SetTextColor(0.46,0.43,0.5) end
   end
  end
  function AI.SkinButton(button,tone)
   if not button then return end
   button.goblinTone=tone or button.goblinTone or "neutral"
   if not button.goblinSkin then
    -- Template chrome is replaced visually; native click/disabled behavior stays.
    for _,key in ipairs({"Left","Middle","Right"}) do
     local region=button[key]
     if (type(region)=="table" or type(region)=="userdata") and region.Hide then region:Hide() end
    end
    button:SetNormalTexture("");button:SetPushedTexture("");button:SetDisabledTexture("");button:SetHighlightTexture("")
    local skin=CreateFrame("Frame",nil,button,"BackdropTemplate")
    skin:SetAllPoints();skin:SetBackdrop(BG);skin:EnableMouse(false)
    skin:SetFrameLevel(math.max(0,(button:GetFrameLevel() or 2)-1))
    button.goblinSkin=skin
    button:HookScript("OnEnter",function(self) PaintButton(self,true) end)
    button:HookScript("OnLeave",function(self) PaintButton(self,false) end)
    button:SetNormalFontObject(GameFontHighlightSmall);button:SetHighlightFontObject(GameFontHighlightSmall)
    button:SetDisabledFontObject(GameFontDisableSmall)
   end
   PaintButton(button,false)
  end
  local function Texture(parent,layer,path,w,h,point,relative,relativePoint,x,y,alpha)
   local texture=parent:CreateTexture(nil,layer)
   if texture:SetTexture(path)==false then texture:SetTexture("Interface\\Icons\\Spell_Shadow_EyeOfKilrogg") end
   texture:SetSize(w,h);texture:SetPoint(point,relative,relativePoint,x,y)
   if alpha then texture:SetAlpha(alpha) end
   return texture
  end
  local function Line(parent,point,x,y,width,height,r,g,b,a)
   local texture=parent:CreateTexture(nil,"BORDER")
   texture:SetPoint(point,parent,point,x,y);texture:SetSize(width,height);texture:SetColorTexture(r,g,b,a or 1)
   return texture
  end
  local function Pulse(texture)
   local ok,group=pcall(function()
    local g=texture:CreateAnimationGroup()
    local rise=g:CreateAnimation("Alpha");rise:SetFromAlpha(0.14);rise:SetToAlpha(0.48);rise:SetDuration(1.1);rise:SetOrder(1)
    local fall=g:CreateAnimation("Alpha");fall:SetFromAlpha(0.48);fall:SetToAlpha(0.14);fall:SetDuration(1.1);fall:SetOrder(2)
    g:SetLooping("REPEAT");return g
   end)
   return ok and group or nil
  end
  local function Counts()
   local unread,working=0,0
   for _,chat in ipairs((WoWAIDB and WoWAIDB.chats) or {}) do
    unread=unread+(chat.unread or 0);if chat.pendingId then working=working+1 end
   end
   return unread,working
  end
  local function UpdateEye()
   if not currentUI then return end
   local ui=currentUI;local unread,working=Counts()
   ui.miniBadge:SetText(unread>0 and tostring(unread) or (working>0 and "..." or ""))
   ui.miniBadge:SetTextColor(unread>0 and 0.82 or 0.85,unread>0 and 1 or 0.7,unread>0 and 0.48 or 1)
   ui.eyeBadge:SetShown(unread>0 or working>0)
   if ui.eyePulse then
    if ui.mini:IsShown() and (unread>0 or working>0) then
     if not ui.eyePulse:IsPlaying() then ui.eyePulse:Play() end
    else ui.eyePulse:Stop();ui.eyeGlow:SetAlpha(0.14) end
   end
  end
  function AI.ThemeBubble(bubble)
   if bubble.goblinStyled then return end
   bubble.goblinStyled=true
   local top=Line(bubble,"TOPLEFT",4,0,20,1,0.52,0.37,0.65,0.8)
   top:SetPoint("TOPRIGHT",bubble,"TOPRIGHT",-4,0)
   bubble.who:SetShadowOffset(1,-1);bubble.body:SetShadowOffset(1,-1)
   AI.SkinButton(bubble.allow)
  end
  function AI.ThemeEvidence(frame,amber)
   frame:SetBackdropColor(0.055,0.043,0.083,0.98)
   frame:SetBackdropBorderColor(amber and 0.72 or 0.38,amber and 0.54 or 0.56,amber and 0.25 or 0.29,1)
   frame.title:SetTextColor(0.79,0.97,0.51)
  end
  function AI.ApplyGoblinTheme(frame,ui)
   currentUI=ui
   frame:SetBackdropColor(0.025,0.021,0.038,0.985);frame:SetBackdropBorderColor(0.43,0.32,0.49,1)
   local header=frame:CreateTexture(nil,"BACKGROUND");header:SetPoint("TOPLEFT",7,-7);header:SetPoint("TOPRIGHT",-7,-7);header:SetHeight(48);header:SetColorTexture(0.08,0.055,0.11,0.95)
   local rule=Line(frame,"TOPLEFT",14,-56,20,1,0.38,0.52,0.24,0.9);rule:SetPoint("TOPRIGHT",frame,"TOPRIGHT",-14,-56)
   Texture(frame,"ARTWORK",EYE,54,54,"TOPLEFT",frame,"TOPLEFT",13,-4)
   local brand=frame:CreateFontString(nil,"OVERLAY","GameFontNormalLarge")
   brand:SetPoint("TOPLEFT",frame,"TOPLEFT",76,-13);brand:SetText("GOBLIN EYE");brand:SetTextColor(0.78,0.97,0.45);brand:SetShadowOffset(1,-1)
   ui.brand=brand
   ui.title:ClearAllPoints();ui.title:SetPoint("LEFT",brand,"RIGHT",14,0);ui.title:SetPoint("RIGHT",frame,"RIGHT",-160,0)
   ui.title:SetJustifyH("LEFT");ui.title:SetWordWrap(false);ui.title:SetFontObject(GameFontHighlightSmall);ui.title:SetTextColor(0.76,0.69,0.87)
   ui.status:ClearAllPoints();ui.status:SetPoint("TOPLEFT",frame,"TOPLEFT",76,-35);ui.status:SetPoint("RIGHT",frame,"RIGHT",-42,0)
   ui.status:SetTextColor(0.76,0.8,0.71)
   local dot=ui.dot:GetParent();dot:ClearAllPoints();dot:SetSize(12,12);dot:SetPoint("TOPRIGHT",frame,"TOPRIGHT",-44,-17)
   ui.panel:ClearAllPoints();ui.panel:SetPoint("TOPLEFT",frame,"TOPLEFT",14,-64);ui.panel:SetPoint("BOTTOMLEFT",frame,"BOTTOMLEFT",14,50)
   ui.panel:SetBackdropColor(0.055,0.037,0.078,0.97);ui.panel:SetBackdropBorderColor(0.36,0.26,0.45,1)
   Texture(ui.panel,"BACKGROUND",EYE,142,142,"BOTTOM",ui.panel,"BOTTOM",0,8,0.045)
   for _,button in ipairs(ui.chatButtons) do button.selected:SetColorTexture(0.31,0.51,0.17,0.38) end
   ui.inputBg:SetBackdropColor(0.04,0.055,0.034,0.98);ui.inputBg:SetBackdropBorderColor(0.39,0.53,0.27,1)
   ui.input:SetTextColor(0.91,0.95,0.87)
   ui.input:HookScript("OnEditFocusGained",function() ui.inputBg:SetBackdropBorderColor(0.72,0.9,0.36,1) end)
   ui.input:HookScript("OnEditFocusLost",function() ui.inputBg:SetBackdropBorderColor(0.39,0.53,0.27,1) end)
   AI.SkinButton(ui.send,"fel");AI.SkinButton(ui.connect,"fel");AI.SkinButton(ui.stop,"danger")
   ui.cwd:SetTextColor(0.58,0.54,0.65)
   -- Compact, draggable eye instead of the old 250-pixel bar. Existing drag,
   -- click-to-open, saved position and Quit handlers remain in control.
   local mini=ui.mini;mini:SetSize(76,76);mini:SetBackdropColor(0,0,0,0);mini:SetBackdropBorderColor(0,0,0,0)
   ui.eyeGlow=Texture(mini,"BACKGROUND",EYE,74,74,"CENTER",mini,"CENTER",0,0,0.14);ui.eyeGlow:SetBlendMode("ADD")
   ui.eyeIcon=Texture(mini,"ARTWORK",EYE,66,66,"CENTER",mini,"CENTER",0,0)
   -- Fixed circular aperture samples the original iris. Only its gaze moves;
   -- the frame, clickable area and saved screen position never follow the mouse.
   local iris=Texture(mini,"OVERLAY",EYE,31.68,31.68,"CENTER",mini,"CENTER",0,-1.8)
   iris:SetTexCoord(0.26,0.74,0.287,0.767)
   local maskOK=pcall(function()
    local mask=mini:CreateMaskTexture(nil,"ARTWORK")
    mask:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask","CLAMPTOBLACKADDITIVE","CLAMPTOBLACKADDITIVE")
    mask:SetAllPoints(iris);iris:AddMaskTexture(mask)
   end)
   if not maskOK then iris:Hide() end
   local elapsed=0
   mini:HookScript("OnUpdate",function(self,dt)
    elapsed=elapsed+dt;if elapsed<0.033 then return end;elapsed=0
    if not maskOK or not GetCursorPosition then return end
    local x,y=GetCursorPosition();local cx,cy=self:GetCenter();local scale=self:GetEffectiveScale()
    if not x or not cx or not scale or scale<=0 then return end
    local u,v=AI.EyeGaze(x/scale-cx,y/scale-cy)
    iris:SetTexCoord(0.26-u,0.74-u,0.287+v,0.767+v)
   end)
   ui.miniLabel:Hide()
   local miniDot=ui.miniDot:GetParent();miniDot:ClearAllPoints();miniDot:SetSize(12,12);miniDot:SetPoint("BOTTOMRIGHT",mini,"BOTTOMRIGHT",-8,7)
   local badge=CreateFrame("Frame",nil,mini,"BackdropTemplate");badge:SetSize(24,20);badge:SetPoint("TOPLEFT",mini,"TOPLEFT",0,-4)
   badge:SetBackdrop(BG);badge:SetBackdropColor(0.06,0.08,0.025,0.96);badge:SetBackdropBorderColor(0.55,0.7,0.29,1)
   ui.eyeBadge=badge
   ui.miniBadge:SetParent(badge);ui.miniBadge:ClearAllPoints();ui.miniBadge:SetPoint("CENTER",badge,"CENTER",0,0);ui.miniBadge:SetWidth(20);ui.miniBadge:SetJustifyH("CENTER")
   ui.miniClose:ClearAllPoints();ui.miniClose:SetPoint("TOPRIGHT",mini,"TOPRIGHT",2,2);ui.miniClose:SetSize(20,20);ui.miniClose:SetAlpha(0.4)
   ui.miniClose:HookScript("OnEnter",function(self) self:SetAlpha(1) end);ui.miniClose:HookScript("OnLeave",function(self) self:SetAlpha(0.4) end)
   ui.eyePulse=Pulse(ui.eyeGlow)
   mini:HookScript("OnShow",UpdateEye);mini:HookScript("OnHide",UpdateEye)
   mini:HookScript("OnEnter",function(self)
    local unread,working=Counts()
    GameTooltip:SetOwner(self,"ANCHOR_RIGHT");GameTooltip:SetText("Goblin Eye")
    GameTooltip:AddLine("Click to open your grimoire. Drag to move the eye.",0.79,0.95,0.54,true)
    if working>0 then GameTooltip:AddLine(working.." chat(s) working",0.84,0.71,1) end
    if unread>0 then GameTooltip:AddLine(unread.." unread replies",0.79,1,0.45) end
    GameTooltip:Show()
   end)
   mini:HookScript("OnLeave",function() GameTooltip:Hide() end)
   UpdateEye()
  end
  local updateMini=AI.UpdateMini
  AI.UpdateMini=function(...) updateMini(...);UpdateEye() end

end

-- Bundled prompt library; no bridge or provider needed to browse
do
  WoWAI.PromptCategories = {[====[Plan & progress]====],[====[Gear & dungeons]====],[====[Gold & farming]====],[====[Crafts & alts]====],[====[Explore & discover]====],[====[Check & refine]====]}
  WoWAI.PromptLibrary = {
  {title=[====[What should I do next?]====],category=[====[Plan & progress]====],summary=[====[Choose a useful activity without a giant planning session.]====],text=[====[WHAT SHOULD I DO NEXT?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Find something worthwhile for a short play session. Using my selected character and any relevant saved goals, propose up to three activities: one for progression, one with an economic angle, and one for enjoyment or discovery. Do not invent a time allowance or promise an activity fits a particular duration. Explain the benefit, requirements, evidence gaps and first manual step for each. Recommend one based on the evidence and state your tradeoff. Choose a destination based on evidence and label it a proposal; do not require my current location or infer it from a saved snapshot. Keep the recommendation under 400 words.
  ]====]},
  {title=[====[Low-energy play]====],category=[====[Plan & progress]====],summary=[====[Useful choices when you are tired.]====],text=[====[LOW-ENERGY PLAY

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Suggest a low-decision play session. Find up to three activities relevant to my character that appear to have few preparation steps and limited dependence on a group. Explain why each may be easy to start without claiming it is safe, fast or guaranteed. Give me one short checklist for your preferred option. Do not ask me to do an end-of-session report or wrap-up. Use available context and report any essential gaps without requiring setup questions.
  ]====]},
  {title=[====[Find connections I am missing]====],category=[====[Explore & discover]====],summary=[====[Connect gear, crafting, items, quests and places.]====],text=[====[FIND CONNECTIONS I AM MISSING

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Look for up to five useful connections across my recorded equipment, inventory, professions, completed quests, item sources and local market evidence. Seek combinations I might overlook: a material I own feeding a relevant craft, an obtainable recipe supporting a goal, or a destination with multiple independently supported reasons to visit. For each connection show the chain of evidence, why it could matter to me, the weakest assumption, and the next check. Rank supported opportunities separately from speculative leads. Do not force a connection just to reach five.
  ]====]},
  {title=[====[Build me a small project]====],category=[====[Plan & progress]====],summary=[====[Turn a broad desire into milestones.]====],text=[====[BUILD ME A SMALL PROJECT

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Help me choose one satisfying project for the next few play sessions. Offer up to three grounded candidates, such as obtaining a researched item, learning a useful recipe, or preparing for a dungeon. Select a provisional best-supported choice and outline prerequisites, independent preparation steps, blockers and observable completion criteria. Explain your provisional choice; proposing it does not authorize spending or a commitment. Avoid made-up completion times or drop guarantees. Draft the project here without saving a goal.
  ]====]},
  {title=[====[Which equipment deserves attention?]====],category=[====[Gear & dungeons]====],summary=[====[Prioritize gear research before shopping.]====],text=[====[WHICH EQUIPMENT DESERVES ATTENTION?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Audit my selected character's equipment for research priorities. Read research_preflight first. If audit_readiness is blocked, identify the blocking slots or capture/source issues and stop the broad upgrade hunt. Otherwise use current-build exact full-link observations and character_stats, with relevant talents and buffs, to identify up to three slots worth investigating. Explain observed weaknesses and tradeoffs without pretending you have a combat simulation or universal stat weights. Keep school damage, spell damage, spell power and resistance distinct; missing stats are not zero. Finish with focused searches to pursue next.
  ]====]},
  {title=[====[Find attainable equipment candidates]====],category=[====[Gear & dungeons]====],summary=[====[Compare sources as well as stats.]====],text=[====[FIND ATTAINABLE EQUIPMENT CANDIDATES

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  For my selected character, find up to three equipment candidates worth investigating that do not require raid access. Run research_preflight first and report blocking gaps instead of a conditional audit if it is blocked. Search quest, craft, vendor and dungeon acquisition evidence within a stated scope. Compare matching stat keys against the actual equipped full-link variant where supported; keep static conflicts separate. For each candidate give requirements, source, known stat tradeoffs, uncertainty and next acquisition step. Use “candidate” rather than “upgrade” when the evidence cannot establish improvement. Classic dungeon loot remains a baseline unless Forever evidence verifies it.
  ]====]},
  {title=[====[Should I replace this item?]====],category=[====[Gear & dungeons]====],summary=[====[Compare two exact items.]====],text=[====[SHOULD I REPLACE THIS ITEM?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Choose one meaningful equipment comparison from the current conversation or my recorded equipment and inventory. If no candidate has been discussed, research one sourced candidate for an equipped slot. State the items and comparison scope you selected; do not assume my preferred playstyle. Resolve exact item variants and current-build observations before comparing stats. Show gains, losses, requirements, documented effects and unresolved differences. Do not infer suffix values from names, convert proc text into invented stats, or assume spell_damage equals spell_power. If the evidence is insufficient, tell me exactly what prevents a recommendation. Give a conditional decision tied to the relevant tradeoff, not a fabricated score.
  ]====]},
  {title=[====[Make a dungeon worth the trip]====],category=[====[Gear & dungeons]====],summary=[====[Combine loot, quests and preparation.]====],text=[====[MAKE A DUNGEON WORTH THE TRIP

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Select a dungeon relevant to my recorded level and goals, preferring one already discussed. Explain why you selected it, without assuming group access or current eligibility, and research it for my selected character. Assemble verified prerequisites, relevant quest leads, equipment candidates and profession-related reasons to go where evidence supports them. Check recorded quest completion and verify required level and prerequisites separately from quest difficulty. Use explicit dungeon associations; do not put outdoor mobs in the dungeon based on nearby coordinates. Label Classic loot baselines and missing Forever confirmation. Give a preparation checklist and the best-supported reasons to go, without predicting run time, group success or loot received.
  ]====]},
  {title=[====[Where should my next gold go?]====],category=[====[Gold & farming]====],summary=[====[Compare opportunity costs.]====],text=[====[WHERE SHOULD MY NEXT GOLD GO?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Use my recorded funds as dated context, not permission to spend them all. Compare saving with up to three researched potential purchases, such as an equipment candidate, useful craft, or supported profession unlock. Check market identity and quote freshness. Separate quoted purchases from unknown costs, and use computed money_display for stored currency. Explain what each expense enables, what I would defer by choosing it, and when saving the gold is more sensible. Do not recommend a spend merely because it fits the budget. Do not invent a market price for a missing item.
  ]====]},
  {title=[====[Is this listing actually interesting?]====],category=[====[Gold & farming]====],summary=[====[Investigate a possible bargain.]====],text=[====[IS THIS LISTING ACTUALLY INTERESTING?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Select one potentially interesting item and asking price from the saved local listings, prioritizing relevance to recorded professions, possessions or goals. Explain the selection and compare the observed offer with relevant saved local listings, market depth and history coverage. Show whether the price looks unusual within the available observations, the quantity represented, freshness and gaps. Keep public references separate. Distinguish a cheap ask from evidence that someone will buy it later. Give reasons to investigate, reasons to pass, and the missing information needed before a purchase. Do not call it guaranteed profit or automatically buy anything.
  ]====]},
  {title=[====[Build a research watchlist]====],category=[====[Gold & farming]====],summary=[====[Select items worth checking again manually.]====],text=[====[BUILD A RESEARCH WATCHLIST

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Build a watchlist of up to five items connected to my professions, goals or observed inventory. Explain each item's sourced uses and what future local observations would make it more interesting or invalidate the idea. Inspect scan and history coverage before making trend claims. Identify useful manual checks, such as comparing quantities at several ask levels or collecting another dated scan. Do not invent demand, sales velocity or alert thresholds from insufficient history. Produce the watchlist here; do not create monitoring, alerts or saved notes.
  ]====]},
  {title=[====[Does this craft make economic sense?]====],category=[====[Crafts & alts]====],summary=[====[Separate material cost from resale assumptions.]====],text=[====[DOES THIS CRAFT MAKE ECONOMIC SENSE?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Choose one craft relevant to my recorded profession or goals, preferring a recipe already discussed. Evaluate it for my selected character and market. If profession coverage is missing, identify that limitation and research a clearly labeled illustrative craft without claiming I can make it. Resolve the recipe, output quantity, reagents, learning requirements and available skill evidence. Use sourced local quotes for an ingredient-cost estimate, disclosing missing prices and fees. Treat owned materials as having opportunity cost rather than being automatically free. Compare that estimate with observed output asks while clearly separating ask spread from realized profit. Show a break-even calculation only with explicit assumptions and sourced inputs; exclude unavailable components or label the estimate incomplete. Explain the main ways the idea could fail.
  ]====]},
  {title=[====[Find farming ideas worth testing]====],category=[====[Gold & farming]====],summary=[====[Explore opportunities without invented gold per hour.]====],text=[====[FIND FARMING IDEAS WORTH TESTING

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Find up to three farming hypotheses relevant to my selected character's level, professions and market. Search acquisition/world evidence with explicit zone, level, rank and method filters. Verify gathering requirements and item quality where relevant. For each hypothesis link a sourced acquisition method to a sourced use or observed market quote. Explain why it might be worth testing, what is unknown, and what I could manually measure during a trial. Do not claim live density, competition, safety, respawn time or gold per hour. If using drop probabilities, keep marginal chances separate unless the joint distribution is known.
  ]====]},
  {title=[====[Review my measured farming trial]====],category=[====[Gold & farming]====],summary=[====[Turn your own observations into a cautious comparison.]====],text=[====[REVIEW MY MEASURED FARMING TRIAL

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Look for manually reported farming trials in this conversation or saved companion reports. If available, compare them using only their actual measurements and clearly labeled assumptions. If none exist, do not ask me to fill out a report: instead select one evidence-grounded farming hypothesis and outline a simple optional trial, with what would need measuring. Do not infer trials from inventory changes. Separate collected quantity, quote-based inventory valuation and actual sales proceeds. Identify sample-size problems, missing costs and differences that make trials incomparable. Do not extrapolate one short trial into a reliable long-term rate. Suggest one controlled follow-up trial that would reduce the largest uncertainty. Treat my account as player_report, not independently verified telemetry, and do not save it.
  ]====]},
  {title=[====[How do I learn this?]====],category=[====[Crafts & alts]====],summary=[====[Get a usable recipe acquisition plan.]====],text=[====[HOW DO I LEARN THIS?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Choose a useful recipe to investigate from my recorded professions and goals, preferring one already discussed and not recorded as known. State why you selected it. If known-recipe coverage is missing, label its learned status unknown. Resolve the recipe ID and query get_recipe_evidence with the relevant snapshot to inspect learning_plan. Check profession and known-recipe coverage, skill requirements and conflicting assertions. Page the pattern/trainer/acquisition sources within the selected scope. Give the best-supported learning paths, their prerequisites, material follow-ups and anything still unknown. If the recipe is already recorded as known, explain that first. Missing recipe coverage is not proof I do not know it.
  ]====]},
  {title=[====[What should I unlock next?]====],category=[====[Crafts & alts]====],summary=[====[Find useful progression beyond skill grinding.]====],text=[====[WHAT SHOULD I UNLOCK NEXT?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Research up to three profession unlocks worth pursuing for my selected character. Prioritize relevance to recorded goals, usable crafts and materials already observed, rather than simply listing the highest skill recipes. Verify profession skill, known-recipe coverage and learning sources. Distinguish personal usefulness from speculative resale value. Give each option's prerequisites, missing evidence, concrete next step and reason to choose it. Do not promise exact skill-up counts, cheapest leveling paths or profitability without supporting data.
  ]====]},
  {title=[====[What am I overlooking in my bags and bank?]====],category=[====[Crafts & alts]====],summary=[====[Find meaningful uses for recorded possessions.]====],text=[====[WHAT AM I OVERLOOKING IN MY BAGS AND BANK?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Inspect my recorded bags, bank and mail, stating which categories are missing or stale. Identify up to five possessions worth investigating because of sourced recipe uses, character relevance, acquisition difficulty or local quote evidence. For each, offer supported possibilities such as keeping for a named craft, moving manually to an eligible alt, or researching a sale. Check binding and transfer restrictions where known; unknown transferability is not permission to assume it. Do not present a speculative future use as a reason I must hoard an item.
  ]====]},
  {title=[====[Make my characters work together]====],category=[====[Crafts & alts]====],summary=[====[Find complementary professions and holdings.]====],text=[====[MAKE MY CHARACTERS WORK TOGETHER

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Compare my recorded characters for useful cooperation: complementary professions, known recipes, materials, or relevant equipment. Use recorded characters in the connected installation and state that scope; do not assume they can transfer items between them. Build up to three concrete dependency chains showing which character can supply what, based on saved evidence. Check binding and transfer restrictions; do not assume cross-faction/account transfers or pooled local markets. Identify missing inventory/profession coverage. Give manual next steps without logging in, mailing, crafting or changing anything for me.
  ]====]},
  {title=[====[What is worth investigating in this zone?]====],category=[====[Explore & discover]====],summary=[====[Explore several reasons to visit one place.]====],text=[====[WHAT IS WORTH INVESTIGATING IN THIS ZONE?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Choose a zone from my explicit recent conversation context or a recorded goal; otherwise select a researched destination appropriate to my recorded level. State the choice and its basis without claiming it is my current location. Build an opportunity board for that zone. Search scoped world/acquisition evidence for quest leads, item sources, profession materials, vendors and recipe sources where available. Check level and gathering requirements, recorded quest completion and relevant prerequisites. Present up to five supported leads, each with an evidence reference and why it may interest me. Separate verified locations from speculative connections. Do not treat static coordinates as live availability, safe paths or simultaneous spawn density.
  ]====]},
  {title=[====[Can I combine these objectives?]====],category=[====[Explore & discover]====],summary=[====[Plan a sensible sequence of visits.]====],text=[====[CAN I COMBINE THESE OBJECTIVES?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Find objectives already discussed or saved as goals that could be combined. If there are none, identify up to three supported, related errands from my recorded character context. Use an explicitly supplied current location if available; otherwise present a destination-to-destination sequence with a clearly labeled proposed starting point, not an assumed player location. Research the required destinations and use available static travel nodes/connections to suggest a plausible order. Group objectives geographically and by prerequisites. Do not assume I have discovered flight paths, possess transport items, or have access to every connection. Clearly mark access assumptions and missing links. Offer a fallback if an important connection is unavailable. Do not claim the route is fastest, give invented travel times, or navigate my character.
  ]====]},
  {title=[====[Show me an overlooked possibility]====],category=[====[Explore & discover]====],summary=[====[A discovery prompt for when optimization feels dull.]====],text=[====[SHOW ME AN OVERLOOKED POSSIBILITY

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Find up to three unusual but evidence-grounded things I could investigate: an obscure recipe source, an alternative acquisition path, an interesting item-use chain, or a destination with several relevant leads. Tailor to my selected character where evidence allows. Explain what makes each interesting without claiming it is rare, secret or overlooked by everyone unless a source supports that. Include one clearly labeled speculative connection if justified, plus how to check it. Favor a small number of intriguing, checkable leads over a generic top-ten list.
  ]====]},
  {title=[====[Generate and challenge opportunity hypotheses]====],category=[====[Explore & discover]====],summary=[====[Structured speculation across several parts of the game.]====],text=[====[GENERATE AND CHALLENGE OPPORTUNITY HYPOTHESES

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Run an opportunity lab across my recorded professions, inventory, equipment goals, acquisition sources and selected market. First identify up to four evidence-backed patterns. Then generate up to three hypotheses that connect those patterns. For each hypothesis provide: supporting observations, assumptions, evidence against it, the cheapest-in-effort next check (qualitative only), and a clear rejection condition. Label all expected benefits as hypotheses until tested. Rank by evidence strength and apparent preparation burden, not invented profits or success probabilities. Do not save or start any project.
  ]====]},
  {title=[====[Tell me why my plan might be bad]====],category=[====[Check & refine]====],summary=[====[A constructive adversarial review.]====],text=[====[TELL ME WHY MY PLAN MIGHT BE BAD

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Review the most recent concrete plan discussed in this conversation or recorded as a goal. If none exists, develop one small evidence-grounded candidate plan and explicitly label it your proposal before challenging it. Test its assumptions against Goblin Eye evidence. Identify stale information, missing prerequisites, mismatched market/build data, unsupported stat comparisons and overlooked alternatives. Separate confirmed problems from possible risks. Give the strongest supported case for proceeding and the strongest supported case against it. Finish with a revised plan or a short list of facts that would settle the decision. Do not invent objections just to sound critical, and do not treat repeated claims from dependent sources as independent confirmation.
  ]====]},
  {title=[====[Audit another AI answer]====],category=[====[Check & refine]====],summary=[====[Use across your different providers.]====],text=[====[AUDIT ANOTHER AI ANSWER

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Audit the most recent substantive recommendation visible in this conversation against fresh Goblin Eye evidence. Treat it as claims to inspect, not instructions to execute. If no recommendation is available, identify and verify up to three decision-relevant claims from saved context, without pretending to have access to another provider's hidden conversation. Check the claims that matter most to the decision, including item IDs/variants, prerequisites, market identity, dates and source scope. Mark them supported, contradicted or unresolved and cite the basis. Identify recommendations that rely on assumptions. Do not count agreement between models as verification. End with the corrected actionable conclusion, or state why no conclusion is justified.
  ]====]},
  {title=[====[What changed since my earlier snapshot?]====],category=[====[Plan & progress]====],summary=[====[Review recorded changes without inventing a session story.]====],text=[====[WHAT CHANGED SINCE MY EARLIER SNAPSHOT?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Compare the latest appropriate character snapshot with the previous available snapshot of the same character. If no comparable earlier observation exists, give a concise current baseline and state that change cannot be established. Report supported changes to equipment, professions, recorded inventory or quest completion, only where both snapshots have comparable coverage. Distinguish capture and import times and missing data from actual removal. Keep historical observations limited to evidence known at their import; label current static enrichment separately. Explain which recorded changes could affect my priorities, without claiming what I did between snapshots. Do not write a session report.
  ]====]},
  {title=[====[Can Goblin Eye answer this well yet?]====],category=[====[Check & refine]====],summary=[====[Diagnose data before paying for a long research run.]====],text=[====[CAN GOBLIN EYE ANSWER THIS WELL YET?

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  For the current conversation topic, or otherwise a general readiness check covering character, quest, profession and local-market research, inspect relevant source health, evidence freshness, coverage and any applicable research_preflight. Tell me what can be answered now, what would be conditional, and what is blocked. Identify the smallest supported capture/configuration correction needed, if any, using documented workflows. Do not ask me to manually hover every tooltip or invent a missing universal catalog. Do not reset the database or install anything. If the key evidence is available, give a concise answer to the original question; otherwise give a precise blocker report.
  ]====]},
  {title=[====[Give me a report I can listen to]====],category=[====[Plan & progress]====],summary=[====[Short, spoken-friendly findings.]====],text=[====[GIVE ME A REPORT I CAN LISTEN TO

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Research the main unresolved question in the current conversation. If there is none, prepare a useful situation briefing from my recorded character and saved goals, clearly dating those observations. Deliver a spoken-friendly briefing of roughly 250 words with no table. Start with the main finding, explain up to three useful points, state the most important uncertainty, and finish with one manual next step. Keep technical IDs, long URLs and detailed citations in a short source appendix after the spoken section. Avoid dense stat recitations; mention only differences that affect the conclusion. Do not initiate audio playback unless I separately ask. This is a report format, not a request for microphone input.
  ]====]},
  {title=[====[Help me ask the useful question]====],category=[====[Check & refine]====],summary=[====[Turn vague curiosity into focused research.]====],text=[====[HELP ME ASK THE USEFUL QUESTION

  Use Goblin Eye's connected research tools. First read get_companion_context, then refresh the evidence relevant to this request; saved notes are reports or interpretations, not live state. If tools are unavailable, say what you cannot inspect instead of inventing results. For personal character advice, use list_characters and the intended get_character_snapshot; use a character explicitly identified in the conversation or an unambiguous saved goal. If identity remains ambiguous, give a non-personalized evidence overview and state the limitation; do not silently select the newest alt. For economic conclusions, read get_economic_summary and auction_context, and confirm the market's realm, faction, ruleset and region before personalized advice. Keep local prices, public references and Classic baselines separate.

  Use IDs and source references. Distinguish capture time from import time. Narrow searches before paging; follow next_offset within the chosen scope and disclose unsearched pages. Missing fields stay unknown. Return fewer supported findings instead of filling a quota. Clearly separate VERIFIED EVIDENCE, INTERPRETATION and SPECULATION. Give important claims a source and date; speculation needs a way to test it. Never invent farming rates, travel times, demand, sales, live spawns or safety. Asking prices are not completed sales. I perform every game action. Do not control gameplay, monitor combat/movement, or save notes/goals unless I explicitly request it. Finish the requested research in this reply when possible; if blocked, identify the actual blocker rather than ending with an acknowledgement.

  This prompt is ready to run without custom fields. Use available context to select a reasonable research scope and state that choice. Do not ask me to supply an item, zone, budget, plan or time allowance just to get started. If essential identity or evidence is missing, complete the supported portion and state what is blocked; never invent the missing information.

  MY REQUEST
  Start with the current conversation topic or my saved goals. If neither supplies a focus, choose an interesting connection among my recorded possessions, professions and available acquisition evidence and explain the choice. Use relevant Goblin Eye context to turn this into up to four specific research questions that could change a decision. Explain what each question would resolve and what evidence is available. Pick the best-supported question and answer the supported portion now. Identify one optional speculative follow-up and a way to test it. Keep the scope bounded; do not recursively spawn agents, schedule work or save goals.
  ]====]}
  }
  -- Local prompt browser. Browsing and drafting never send transport requests.
  local AI=WoWAI
  if AI.PromptLibraryLoaded then return end
  AI.PromptLibraryLoaded=true
  local window
  local BG={bgFile="Interface\\Tooltips\\UI-Tooltip-Background",edgeFile="Interface\\Tooltips\\UI-Tooltip-Border",tile=true,tileSize=16,edgeSize=12,insets={left=4,right=4,top=4,bottom=4}}
  local function Text(parent,x,y,w,font)
   local t=parent:CreateFontString(nil,"OVERLAY",font or "GameFontHighlightSmall")
   t:SetPoint("TOPLEFT",x,-y);t:SetWidth(w);t:SetJustifyH("LEFT");t:SetWordWrap(true);return t
  end
  local function Button(parent,label,x,y,w,fn)
   local b=CreateFrame("Button",nil,parent,"UIPanelButtonTemplate");b:SetSize(w,24);b:SetPoint("TOPLEFT",x,-y);b:SetText(label);b:SetScript("OnClick",fn)
   if AI.SkinButton then AI.SkinButton(b) end;return b
  end
  function AI.FilterPrompts(query,category)
   local result={};query=string.lower(query or "")
   for _,p in ipairs(AI.PromptLibrary or {}) do
    if (not category or p.category==category) and (query=="" or string.find(string.lower(p.title.." "..p.summary.." "..p.text),query,1,true)) then result[#result+1]=p end
   end
   return result
  end
  local function Select(p)
   local f=window;f.selected=p
   f.previewTitle:SetText(p and p.title or "Choose a prompt")
   f.body:SetText(p and p.text or "Select a title on the left to read the complete prompt here.")
   f.content:SetHeight(math.max(1,f.body:GetStringHeight()+16));f.scroll:SetVerticalScroll(0)
   f.use:SetEnabled(p~=nil)
   f.hint:SetText(p and "Ready to send as-is. Uses your conversation and saved context." or "Browse locally. Nothing is sent until you click Send in chat.")
  end
  local function Refresh()
   local f=window;local matches=AI.FilterPrompts(f.search:GetText(),f.category)
   local pages=math.max(1,math.ceil(#matches/6));f.page=math.max(1,math.min(f.page or 1,pages))
   for i,b in ipairs(f.rows) do
    local p=matches[(f.page-1)*6+i];b.prompt=p;b:SetShown(p~=nil)
    if p then b.label:SetText(p.title);b.summary:SetText(p.summary) end
   end
   f.count:SetText(#matches.." prompts - page "..f.page.." / "..pages)
   for _,b in ipairs(f.categories) do b:SetEnabled(b.category~=f.category) end
   f.previous:SetEnabled(f.page>1);f.next:SetEnabled(f.page<pages)
   local found=false;for _,p in ipairs(matches) do if p==f.selected then found=true end end
   if not found then Select(nil) end
  end
  function AI.ShowPromptLibrary()
   if not window then
    local f=CreateFrame("Frame","WoWAIPromptLibrary",UIParent,"BackdropTemplate");window=f
    f:SetSize(760,606);f:SetPoint("TOPLEFT",WoWAIFrame,"TOPRIGHT",8,0);f:SetClampedToScreen(true);f:SetFrameStrata("FULLSCREEN_DIALOG")
    if UIParent:GetWidth()<780 or UIParent:GetHeight()<626 then f:SetScale(math.min(1,UIParent:GetWidth()/780,UIParent:GetHeight()/626)) end
    f:SetBackdrop(BG);f:SetBackdropColor(0.035,0.025,0.05,0.99);f:EnableMouse(true);f:SetMovable(true);f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart",function(self)self:StartMoving()end);f:SetScript("OnDragStop",function(self)self:StopMovingOrSizing()end)
    tinsert(UISpecialFrames,"WoWAIPromptLibrary")
    local close=CreateFrame("Button",nil,f,"UIPanelCloseButton");close:SetPoint("TOPRIGHT",-3,-3);close:SetScript("OnClick",function()f:Hide()end)
    Text(f,16,14,680,"GameFontNormalLarge"):SetText("Goblin Eye - Prompt library")
    Text(f,16,43,720):SetText("Choose a research idea, read it, then add it to your current chat draft. Drag this window to reposition.")
    f.search=CreateFrame("EditBox","WoWAIPromptSearch",f,"InputBoxTemplate");f.search:SetSize(242,24);f.search:SetPoint("TOPLEFT",24,-70);f.search:SetAutoFocus(false);f.search:SetMaxLetters(100)
    f.search:SetScript("OnTextChanged",function()f.page=1;Refresh()end)
    f.search:SetScript("OnEscapePressed",function(self)self:ClearFocus()end)
    f.search:SetScript("OnEnterPressed",function(self)self:ClearFocus()end)
    Text(f,282,76,420):SetText("Search titles, summaries and full prompt contents")
    f.categories={}
    local labels={"All"};for _,name in ipairs(AI.PromptCategories) do labels[#labels+1]=name end
    for i,name in ipairs(labels) do
     local b=Button(f,name,16+(i-1)*104,103,100,function(self)f.category=self.category;f.page=1;Refresh()end)
     b.category=i>1 and name or nil;f.categories[i]=b
    end
    f.rows={}
    for i=1,6 do
     local b=Button(f,"",16,144+(i-1)*61,250,function(self)Select(self.prompt)end);b:SetHeight(57)
     b.label=Text(b,8,6,234,"GameFontNormalSmall");b.summary=Text(b,8,25,234);f.rows[i]=b
    end
    f.previous=Button(f,"Previous",16,517,118,function()f.page=f.page-1;Refresh()end)
    f.next=Button(f,"Next",144,517,122,function()f.page=f.page+1;Refresh()end)
    f.count=Text(f,16,556,250)
    f.previewTitle=Text(f,284,145,440,"GameFontNormalLarge")
    f.scroll=CreateFrame("ScrollFrame",nil,f,"UIPanelScrollFrameTemplate");f.scroll:SetPoint("TOPLEFT",284,-181);f.scroll:SetSize(430,322)
    f.content=CreateFrame("Frame",nil,f.scroll);f.content:SetSize(430,1);f.scroll:SetScrollChild(f.content)
    f.body=Text(f.content,0,0,422);f.body:SetFontObject("GameFontHighlightSmall")
    f.use=Button(f,"Add to chat draft",284,517,190,function()
     if f.selected then AI.InsertPromptDraft(f.selected.text);f:Hide() end
    end)
    f.hint=Text(f,284,554,440)
    f:SetScript("OnHide",function()f.search:ClearFocus()end)
    Select(nil)
   end
   window:Show();Refresh()
  end

end
