--[[
Pins the nameplate pass rate: alpha every frame, everything else on a timer.

Run:  lua5.1 tests/nameplate_throttle_spec.lua

This is the fork's biggest behavioural change. Stock polled mouseover and target
state, unit info, threat and glow once per rendered frame; here it happens on a
0.05 s timer while alpha stays per frame, because ElvUI's fade manager animates
the plate parent independently and a throttled pin let the fade win for a frame,
which flickered.

Three regressions matter, and all three are silent in game:

  - discovery folded into the timer: plates appear up to 50 ms late
  - the accumulator never reset: the pass runs every frame (no saving) or never
    (target highlights stop following the target)
  - elapsed arriving nil, which errors on `nil + number` if the `or 0` is lost

The element file caches its WoW API upvalues at load, so the mocks go in first.
]]

local root = (arg and arg[0] or ""):match("^(.*)/tests/[^/]+$") or "."

local checks, failures = 0, 0
local function check(label, cond, detail)
	checks = checks + 1
	if cond then
		print("  ok   " .. label)
	else
		failures = failures + 1
		print(string.format("  FAIL %s%s", label, detail and ("  [" .. tostring(detail) .. "]") or ""))
	end
end

---------------------------------------------------------------------------
-- mocks, installed before the module file loads
---------------------------------------------------------------------------

local targetExists = false
local childrenPerFrame = 0
local childrenCalls = 0

local function frameStub()
	local f = {}
	function f:SetScript() end
	function f:GetName() return "stub" end
	return f
end

local NP
local E = {
	Libs = {
		LSM = { HashTable = {} },
		LAI = { UnregisterAllCallbacks = function() end, RegisterCallback = function() end },
	},
	db = { units = {}, fadeIn = true },
	private = {},
	RegisterModule = function() end,
}
function E:GetModule() return NP end

NP = {
	db = { units = {}, fadeIn = true, nonTargetTransparency = 0.5 },
	GetName = function() return "NamePlates" end,
}

local env = {
	print = print, type = type, pairs = pairs, next = next, select = select,
	tostring = tostring, tonumber = tonumber, ipairs = ipairs, unpack = unpack,
	pcall = pcall, error = error, setmetatable = setmetatable,
	math = math, table = table, string = string,
	CreateFrame = function() return frameStub() end,
	WorldFrame = {
		GetChildren = function() return end,
		GetNumChildren = function() childrenCalls = childrenCalls + 1; return childrenPerFrame end,
	},
	RAID_CLASS_COLORS = {},
	FOREIGN_SERVER_LABEL = "(Foreign)",
	UnitExists = function() return targetExists and 1 or nil end,
	UnitGUID = function() return nil end,
	UnitName = function() return nil end,
	UnitClass = function() return nil end,
	UnitIsPlayer = function() return nil end,
	UnitIsFriend = function() return nil end,
	UnitIsUnit = function() return nil end,
	UnitReaction = function() return 1 end,
	UnitHealthMax = function() return 1 end,
	UnitFactionGroup = function() return nil end,
	GetPlayerInfoByGUID = function() return nil end,
	GetNumPartyMembers = function() return 0 end,
	GetNumRaidMembers = function() return 0 end,
	GetBattlefieldScore = function() return nil end,
	GetNumBattlefieldScores = function() return 0 end,
	InCombatLockdown = function() return false end,
	IsInInstance = function() return nil, nil end,
	SetCVar = function() end,
}

-- the file caches `local _G = _G` and reads _G.FOREIGN_SERVER_LABEL at load, so
-- the mock global table has to be the sandbox itself, not the real _G
env._G = env

-- ElvUI's Core adds these two; the file uses them inside functions
env.string.split = function(str, delim)
	local out = {}
	for piece in (tostring(str) .. delim):gmatch("([^" .. delim .. "]*)" .. delim) do
		out[#out + 1] = piece
	end
	return unpack(out)
end
env.table.wipe = function(t)
	for k in next, t do t[k] = nil end
	return t
end

local chunk = assert(loadfile(root .. "/Modules/Nameplates/Nameplates.lua"))
setfenv(chunk, env)
-- the file is an addon chunk: (addonName, ElvUI) and it unpacks its own vararg
chunk("ElvUI", { E, {}, {}, {}, {} })

check("the module defines OnUpdate", type(NP.OnUpdate) == "function")
check("it defines the target event that sets the hasTarget upvalue",
	type(NP.PLAYER_TARGET_CHANGED) == "function")

---------------------------------------------------------------------------
-- harness
---------------------------------------------------------------------------

local calls

-- keepFaded models ElvUI's fade manager, which re-applies its alpha every frame:
-- the parent keeps reporting the faded value no matter what the pin writes.
local function plate(alpha, keepFaded)
	local parent = { alpha = alpha or 1 }
	function parent:GetAlpha()
		if keepFaded then return alpha end
		return self.alpha
	end
	function parent:SetAlpha(v) self.alpha = v; calls.setAlpha = calls.setAlpha + 1 end

	local p = { UnitReaction = "ENEMY_NPC", ThreatStatus = 0 }
	function p:GetParent() return parent end
	function p:GetAlpha() return parent.alpha end
	return p
end

local function reset(plates)
	-- plateUpdateElapsed is a file-local that survives between cases. One frame
	-- long enough to cross the interval drains it, and a pass zeroes it, so every
	-- case starts from a fresh tick instead of inheriting the last one.
	NP.VisiblePlates = {}
	NP:OnUpdate(0.05)

	calls = { mouseover = 0, target = 0, unitInfo = 0, threat = 0, updateAll = 0, healthColor = 0, setAlpha = 0 }
	for _, p in ipairs(plates or {}) do NP.VisiblePlates[p] = true end

	NP.SetMouseoverFrame = function() calls.mouseover = calls.mouseover + 1 end
	NP.SetTargetFrame = function() calls.target = calls.target + 1 end
	NP.UnitDetailedThreatSituation = function() calls.threat = calls.threat + 1; return 0 end
	NP.UpdateAllFrame = function() calls.updateAll = calls.updateAll + 1 end
	NP.Update_HealthColor = function() calls.healthColor = calls.healthColor + 1 end
	-- unit info stays stable unless a test changes it
	NP.GetUnitInfo = function(_, f) return f.UnitReaction end
end

local function tick(elapsed)
	NP:OnUpdate(elapsed)
end

---------------------------------------------------------------------------
-- discovery is not throttled
---------------------------------------------------------------------------

reset({ plate() })
tick(0.01); tick(0.01); tick(0.01)
check("the child count is read every frame, not on the timer", childrenCalls >= 3, childrenCalls)

---------------------------------------------------------------------------
-- the polled pass runs on its interval
---------------------------------------------------------------------------

reset({ plate() })
for _ = 1, 4 do tick(0.01) end
check("4 frames totalling 0.04 run no pass", calls.mouseover == 0, calls.mouseover)
tick(0.01)
check("the frame that crosses 0.05 runs one", calls.mouseover == 1, calls.mouseover)

reset({ plate() })
for _ = 1, 20 do tick(0.01) end
check("20 frames of 0.01 run 4 passes, not 20 and not 1", calls.mouseover == 4, calls.mouseover)

reset({ plate() })
tick(0.2)
check("a single long frame runs a pass immediately", calls.mouseover == 1, calls.mouseover)

---------------------------------------------------------------------------
-- a nil delta must not crash and must not count
---------------------------------------------------------------------------

reset({ plate() })
local ok, problem = pcall(function()
	for _ = 1, 50 do tick(nil) end
end)
check("50 frames with a nil delta do not throw", ok, problem)
check("and they run no pass", calls.mouseover == 0, calls.mouseover)
tick(0.05)
check("the accumulator still works afterwards", calls.mouseover == 1, calls.mouseover)

---------------------------------------------------------------------------
-- alpha is per frame, the rest is not
---------------------------------------------------------------------------

targetExists = true
NP:PLAYER_TARGET_CHANGED()

local faded = plate(0.4, true)
reset({ faded })
for _ = 1, 4 do tick(0.01) end
check("the fade is pinned on every frame, inside the timer or not", calls.setAlpha == 4, calls.setAlpha)
check("and no pass ran during those frames", calls.mouseover == 0, calls.mouseover)

local solid = plate(1, true)
reset({ solid })
for _ = 1, 4 do tick(0.01) end
check("a plate already at full alpha is not re-set (the redundant write is skipped)",
	calls.setAlpha == 0, calls.setAlpha)

targetExists = false
NP:PLAYER_TARGET_CHANGED()
local untargeted = plate(0.4, true)
reset({ untargeted })
for _ = 1, 4 do tick(0.01) end
check("with no target nothing is pinned", calls.setAlpha == 0, calls.setAlpha)

---------------------------------------------------------------------------
-- state changes ride the pass
---------------------------------------------------------------------------

local p1, p2 = plate(1), plate(1)
reset({ p1, p2 })
NP.GetUnitInfo = function() return "FRIENDLY_NPC" end
for _ = 1, 4 do tick(0.01) end
check("a unit-type change waits for the pass", calls.updateAll == 0, calls.updateAll)
tick(0.01)
check("then it updates every visible plate once", calls.updateAll == 2, calls.updateAll)

reset({ p1, p2 })
NP.UnitDetailedThreatSituation = function() calls.threat = calls.threat + 1; return 2 end
for _ = 1, 4 do tick(0.01) end
check("a threat change waits for the pass", calls.healthColor == 0, calls.healthColor)
tick(0.01)
check("then it recolours every visible plate once", calls.healthColor == 2, calls.healthColor)

print(string.format("\n%d checks, %d failures", checks, failures))
os.exit(failures == 0 and 0 or 1)
