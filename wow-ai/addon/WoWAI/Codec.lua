-- WoWAI pixel codec. Pure Lua, no WoW APIs, so it can be tested outside the game.
--
-- A message is a byte stream:
--   [0xC7 0x1A] [id hi, id lo] [len hi, len lo] [payload: len bytes] [fletcher s1, s2]
-- The checksum covers id..payload. The bytes are packed MSB-first into 3-bit cells;
-- each cell is drawn as one square whose R, G and B channels are each fully on or
-- off (bit 2 = R, bit 1 = G, bit 0 = B). Pure primaries survive any gamma/contrast
-- setting, unlike intermediate levels. bridge/capture.ps1 decodes it.

WoWAI_Codec = {}
local C = WoWAI_Codec

C.MAGIC1, C.MAGIC2 = 0xC7, 0x1A
C.BITS = 3
C.MAX_PAYLOAD = 3200
C.MAX_PROMPT = 256 * 1024 -- UTF-8 bytes after link expansion
C.MAX_RECORD = C.MAX_PROMPT + 32 * 1024

function C.Prefix(text, limit)
	while limit > 0 and limit < #text and text:byte(limit + 1) >= 128 and text:byte(limit + 1) < 192 do
		limit = limit - 1
	end
	return text:sub(1, limit)
end

-- Escape field separators so an older bridge cannot dispatch an individual
-- fragment as a request. Each frame is decoded as UTF-8 before reassembly.
function C.Fragment(id, record)
	local wire = record:gsub("~", "~~"):gsub("\31", "~f")
	local a, b = 1, 0
	for i = 1, #wire do
		a = (a + wire:byte(i)) % 65521
		b = (b + a) % 65521
	end
	local frames, first = {}, 1
	while first <= #wire do
		local last = math.min(#wire, first + C.MAX_PAYLOAD - 81)
		while last < #wire and wire:byte(last + 1) >= 128 and wire:byte(last + 1) < 192 do
			last = last - 1
		end
		if last < first then error("Invalid UTF-8 in WoWAI record") end
		frames[#frames + 1] = wire:sub(first, last)
		first = last + 1
	end
	local prefix = string.format("!WA1:%d:%d:%d:%d:%d:", id, #wire, a, b, #frames)
	for i, part in ipairs(frames) do frames[i] = prefix .. i .. ":" .. part end
	return frames
end

function C.Fletcher16(bytes, from, to)
	local s1, s2 = 0, 0
	for i = from, to do
		s1 = (s1 + bytes[i]) % 255
		s2 = (s2 + s1) % 255
	end
	return s1, s2
end

-- Returns an array of cell values (0..63) and the number of bytes encoded.
function C.Encode(id, payload)
	local len = #payload
	local bytes = {
		C.MAGIC1, C.MAGIC2,
		math.floor(id / 256) % 256, id % 256,
		math.floor(len / 256) % 256, len % 256,
	}
	for i = 1, len do
		bytes[#bytes + 1] = payload:byte(i)
	end
	local s1, s2 = C.Fletcher16(bytes, 3, 6 + len)
	bytes[#bytes + 1] = s1
	bytes[#bytes + 1] = s2

	local BITS = C.BITS
	local base = 2 ^ BITS
	local cells = {}
	local acc, nbits = 0, 0
	for i = 1, #bytes do
		acc = acc * 256 + bytes[i]
		nbits = nbits + 8
		while nbits >= BITS do
			local shift = nbits - BITS
			cells[#cells + 1] = math.floor(acc / 2 ^ shift) % base
			nbits = shift
			acc = acc % 2 ^ nbits
		end
	end
	if nbits > 0 then
		cells[#cells + 1] = (acc * 2 ^ (BITS - nbits)) % base
	end
	return cells, #bytes
end

-- Color for a cell value: each channel fully on or off.
function C.CellColor(v)
	local r = math.floor(v / 4) % 2
	local g = math.floor(v / 2) % 2
	local b = v % 2
	return r, g, b
end
