--[[
Build database tables when something asks for them, not at login.

The database ships as blobs (tools/pack_db.lua). A blob is a string constant, so
the client lexes it instead of compiling tens of thousands of lines, and nothing is
built until it is read.

Granularity is the subtable, not the row. Lua 5.1 has no __pairs, so a per-row
proxy would make pairs() iterate only what happened to be loaded, and the browser
would quietly show a partial list. A subtable builds whole, then it is an ordinary
table for everybody.

    pfDB["items"]["enUS"][123]      builds items.enUS
    pfDB.Load("quests")             builds every subtable of quests
    pfDB.Status()                   what is still a blob

A warm-up builds the likely-needed tables during idle time after login so the first
item tooltip does not pay for it in front of the player.
]]

pfDB_PACKED = pfDB_PACKED or {}
pfDB = pfDB or {}

local WARMUP_DELAY = 10
local WARMUP_STEP = 2

-- Session order, not data size. A tooltip is the first thing that touches the
-- database, then a browser open, and both hit a name table before a row table:
-- measured first reads are items.enUS 20 ms, items.data 35, quests.enUS 29,
-- quests.data 27, units.enUS 16, units.data 33, objects.enUS 9, objects.data 21.
-- Warming by subtable keeps every idle step near 30 ms. The old order warmed a
-- whole kind at a time and started with refloot (1.6 ms) and professions (0.3 ms)
-- while a first quest tooltip still paid 27 to 56 ms in front of the player.
local WARMUP_ORDER = {
	{ "items", "enUS" }, { "items", "data" },
	{ "quests", "enUS" }, { "quests", "data" },
	{ "units", "enUS" }, { "units", "data" },
	{ "objects", "enUS" }, { "objects", "data" },
	{ "zones", "enUS" }, { "zones", "data" },
	{ "refloot", "data" }, { "professions", "enUS" },
	{ "areatrigger", "data" }, { "quests-itemreq", "data" },
}

local function decodeInstall(rows)
	if pfDB_DECODE and pfDB_DECODE.install then
		pfDB_DECODE.install(rows)
	end
end

local function loadBlob(blob, kind, sub, packed, label)
	local chunk = loadstring(blob, "pfDB:" .. kind .. "." .. tostring(sub) .. (label or ""))
	if not chunk then
		if DEFAULT_CHAT_FRAME then
			DEFAULT_CHAT_FRAME:AddMessage(string.format(
				"|cff33ffccpfQuest|r: database %s.%s failed to load.", kind, tostring(sub)))
		end
		return nil
	end

	local value = chunk()
	if packed then
		decodeInstall(value)
	end
	return value
end

-- A sharded subtable (units.data, quests.data, ...) builds one slice per lookup.
-- Nobody iterates these whole: the only pairs() over row data in the addon is on
-- a single row. Anything that does want them whole calls pfDB.Load(kind), which
-- builds every shard.
local function shardProxy(kind, sub, subEntry)
	local proxy = {}

	setmetatable(proxy, {
		__index = function(self, key)
			if type(key) ~= "number" then return nil end

			local index = (math.floor(key) % subEntry.shards) + 1
			local blob = subEntry.blobs[index]
			if type(blob) ~= "string" then
				return rawget(self, key)
			end

			local rows = loadBlob(blob, kind, sub, subEntry.packed, "#" .. index)
			subEntry.blobs[index] = nil -- the rows are here now
			if rows then
				for k, v in next, rows do rawset(self, k, v) end
			end

			return rawget(self, key)
		end,
	})

	return proxy
end

local function materialiseSub(kind, sub)
	-- "loc" is database.lua's alias for the Locale subtable, which ships as enUS
	if sub == "loc" then sub = "enUS" end

	local entry = pfDB_PACKED[kind]
	local subEntry = entry and entry.subs and entry.subs[sub]
	if type(subEntry) ~= "table" then
		return nil
	end

	if subEntry.shards then
		local value = shardProxy(kind, sub, subEntry)
		return value
	end

	if type(subEntry.blob) ~= "string" then
		return nil
	end

	local value = loadBlob(subEntry.blob, kind, sub, subEntry.packed)
	if value == nil then
		pfDB_PACKED[kind].subs[sub] = nil
		return nil
	end

	subEntry.blob = nil -- the table is the data now; release the string
	return value
end

local function materialiseKind(kind)
	local existing = rawget(pfDB, kind)
	if existing ~= nil then return existing end

	local entry = pfDB_PACKED[kind]
	if type(entry) ~= "table" then return nil end

	-- a table whose subtables build on first read
	local proxy = setmetatable({}, {
		__index = function(self, sub)
			local value = materialiseSub(kind, sub)
			if value ~= nil then
				rawset(self, sub, value)

				-- "loc" and "enUS" are the same table. Whichever one is asked for
				-- first, both keys get set, so database.lua's alias can never be
				-- nil just because something read the other name first.
				if sub == "enUS" then
					rawset(self, "loc", value)
				elseif sub == "loc" then
					rawset(self, "enUS", value)
				end
			end
			return value
		end,
	})

	rawset(pfDB, kind, proxy)
	return proxy
end

setmetatable(pfDB, {
	__index = function(_, kind)
		if type(kind) == "string" then
			return materialiseKind(kind)
		end
		return nil
	end,
})

function pfDB.Load(kind)
	if kind then
		local proxy = materialiseKind(kind)
		local entry = pfDB_PACKED[kind]
		if proxy and entry and entry.subs then
			for sub, subEntry in next, entry.subs do
				local value = rawget(proxy, sub) or materialiseSub(kind, sub)
				rawset(proxy, sub, value)

				-- sharded subtables: build whatever slices are still packed
				if subEntry.shards and subEntry.blobs then
					for index = 1, subEntry.shards do
						local blob = subEntry.blobs[index]
						if type(blob) == "string" then
							local rows = loadBlob(blob, kind, sub, subEntry.packed, "#" .. index)
							subEntry.blobs[index] = nil
							if rows then
								for k, v in next, rows do rawset(value, k, v) end
							end
						end
					end
				end
			end
		end
		return proxy
	end

	local names = {}
	for name in next, pfDB_PACKED do
		names[#names + 1] = name
	end
	table.sort(names)
	for _, name in ipairs(names) do
		pfDB.Load(name)
	end
	return names
end

-- "quests 2/3 subtables" style reporting for /pfq debug
function pfDB.Status()
	local parts = {}
	for kind, entry in next, pfDB_PACKED do
		if type(entry) == "table" and entry.subs then
			local pending, total = 0, 0
			for _, subEntry in next, entry.subs do
				total = total + 1
				local stillPacked = type(subEntry.blob) == "string"
				if not stillPacked and subEntry.blobs then
					for _, blob in next, subEntry.blobs do
						if type(blob) == "string" then stillPacked = true break end
					end
				end
				if stillPacked then pending = pending + 1 end
			end
			if pending > 0 then
				parts[#parts + 1] = string.format("%s %d/%d", kind, total - pending, total)
			end
		end
	end
	table.sort(parts)
	return #parts > 0 and table.concat(parts, ", ") or "everything built"
end

-- build every shard of one subtable, for the paths that iterate it (search, the
-- browser list). Cheaper than pfDB.Load(kind), which also builds the row tables.
function pfDB.LoadSub(kind, sub)
	-- "loc" is database.lua's alias for the locale subtable, which ships as enUS
	if sub == "loc" then sub = "enUS" end

	local entry = pfDB_PACKED[kind]
	local subEntry = entry and entry.subs and entry.subs[sub]

	local kindTable = rawget(pfDB, kind) or materialiseKind(kind)
	local value = kindTable and (rawget(kindTable, sub) or materialiseSub(kind, sub))
	if value and kindTable then rawset(kindTable, sub, value) end

	if value and subEntry and subEntry.shards and subEntry.blobs then
		for index = 1, subEntry.shards do
			local blob = subEntry.blobs[index]
			if type(blob) == "string" then
				local rows = loadBlob(blob, kind, sub, subEntry.packed, "#" .. index)
				subEntry.blobs[index] = nil
				if rows then
					for k, v in next, rows do rawset(value, k, v) end
				end
			end
		end
	end

	return value
end

function pfDB.IsLoaded(kind, sub)
	local entry = rawget(pfDB, kind)
	if entry == nil then return false end
	if not sub then return true end
	return rawget(entry, sub) ~= nil
end

-- warm-up, one subtable per step so a frame never stalls
local warmup = CreateFrame("Frame")
local elapsed, index = 0, 0

warmup:SetScript("OnUpdate", function(self, delta)
	elapsed = elapsed + (delta or 0)
	if elapsed < WARMUP_DELAY then return end

	-- never build a table mid-fight: a 30 ms step is a hitch in the rotation.
	-- Park the clock at the threshold instead of letting it pile up, or the first
	-- frame out of combat would drain the whole list one step per frame.
	if InCombatLockdown and InCombatLockdown() then
		elapsed = WARMUP_DELAY
		return
	end

	elapsed = elapsed - WARMUP_STEP

	-- walk until something actually needs building. A step already built by use
	-- must not cost its own interval, or a busy session stalls the warm-up behind
	-- tables it already has.
	index = index + 1
	local step = WARMUP_ORDER[index]
	while step do
		local kind, sub = step[1], step[2]
		if not pfDB_PACKED[kind] or pfDB.IsLoaded(kind, sub) then
			index = index + 1
			step = WARMUP_ORDER[index]
		else
			pfDB.LoadSub(kind, sub)
			return
		end
	end

	self:SetScript("OnUpdate", nil)
end)
