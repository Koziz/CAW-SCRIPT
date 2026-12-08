--[[ Growblox AutoFarm v1.6.1
  - Full-World 100x60 Scanner & Dijkstra Reachability Map (peta blok, platform, & celah masuk)
  - Fix 2-Block Climb di lorong rendah (tidak kejedot langit-langit -> tidak salah skip terhalang)
  - Hard-Lock Anti-Harvest saat Block 200 (override cooldown PNB + stop punch langsung saat penuh)
  - Priority State Machine + Hysteresis + Same-Row Auto Collect
  v1.4.1: Anti-AFK (cegah kick idle 20 menit)
  v1.5.0: opsi "Tanam dulu sebelum Panen"; mode tunggu panen hemat CPU untuk pohon lama
  v1.6.0: Auto Buy WL + Auto Drop WL (Drop WL XY & Min Drop WL) + Tab Config (Auto Save & Auto Load)
  v1.6.1 FIX: jalan berhenti tepat di tengah sel (tidak lagi di antara 1/2 block / meleset),
              jangkauan break/place dicek dengan posisi nyata, ID World Lock salah deteksi (auto buy
              bisa beli terus), Auto Buy diverifikasi & ditahan kalau gagal, Drop WL XY vs Drop XY seed
              wajib berjauhan (WL & seed tidak tertukar)
]]
if getgenv and getgenv().AF_STOP then pcall(getgenv().AF_STOP) end

local RS = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")
local LP = Players.LocalPlayer
local Shared = RS:WaitForChild("Shared")
local TM = require(Shared.TileMath)
local TI = require(Shared.TileIndex)
local TC = require(RS:WaitForChild("TileConfig"))
local MP = require(Shared.MovePrediction)
local Ev = RS:WaitForChild("Events")
local PunchR, PlaceR = Ev:WaitForChild("PunchTile"), Ev:WaitForChild("PlaceTile")
local InvR = Ev:FindFirstChild("InventoryAction")
local StoreR = Ev:FindFirstChild("StoreAction")
local ItemCollectedR = Ev:FindFirstChild("ItemCollected")

local STACK = 200
local W = TC.World
local TS_X, TS_Y = TC.TILE_SIZE_X or 3, TC.TILE_SIZE_Y or 3
local PUNCH_CD, PLACE_CD = TC.PUNCH_COOLDOWN or 0.18, TC.PLACE_COOLDOWN or 0.15

local function cloneOffsets(src)
	local out = {}
	for _, v in ipairs(src) do
		out[#out + 1] = { v[1], v[2] }
	end
	return out
end

local function makeDefaultConfig()
	return {
		blockId = 2,
		seedId = nil,
		breakXY = nil,
		dropXY = nil,
		running = false,
		skipLock = false,
		breakWorld = true,
		pnbLimit = nil,
		pnbTrigger = 180,
		autoCollectPnb = true,
		autoCollectHarvest = true,
		pnbWhenFull = true,
		antiAfk = true,
		plantFirst = false,
		magnetRadius = 8,
		pnbOffsets = { { -1, 0 }, { 1, 0 } },
		delays = {
			punch = 0.2,
			place = 0.3,
			collectWait = 0.2,
			drop = 1.0,
			fetch = 1.5,
			buyWl = 2.0,
		},
		-- WL Settings
		autoBuyWl = false,
		wlMinGems = 2000,
		autoDropWl = false,
		wlMinDrop = 10,
		wlDropXY = nil,
		wlItemId = nil,
		-- Config Settings
		autoSave = true,
		autoLoad = true,
		configName = "default",
	}
end

local C = makeDefaultConfig()

local ctl = { active = false, dir = 0, held = false }
local hook = {}
local bad, badPile, layerCache = {}, {}, {}
local lastKey, selSeed, lastFetch = nil, nil, 0
local lastCollectedAt = 0
local collectConn
local gui, setStatus
local gridCal = nil
local pnbHome = nil
local pnbCooldownUntil = 0
local holdSeeds, dropCooldownUntil = false, 0
local wlDropCooldownUntil, nextBuyWlAt = 0, 0
local detectedWlId = nil
local wlScanFailUntil = 0
local lastPunchAt, lastPlaceAt = 0, 0
local uiConns = {}
local harvestRow, harvestDir = nil, nil
local edgeFail = {}

-- Cache hasil scan full world (100x60)
local worldNav = {
	dirty = true,
	scannedAt = 0,
	sx = nil,
	sy = nil,
	dist = {},
	prev = {},
	moveType = {},
	standCount = 0,
	reachCount = 0,
}

if ItemCollectedR and ItemCollectedR:IsA("RemoteEvent") then
	collectConn = ItemCollectedR.OnClientEvent:Connect(function()
		lastCollectedAt = os.clock()
	end)
end

local function say(s)
	print("[AF] " .. s)
	if setStatus then setStatus(s) end
end

local function invalidateNav()
	worldNav.dirty = true
end

-- ===== CONFIG SYSTEM (AUTO SAVE & AUTO LOAD) =====
local CONFIG_DIR = "GrowbloxAutoFarm"
local META_FILE = CONFIG_DIR .. "/_meta.json"

local function sanitizeProfileName(name)
	local clean = tostring(name or "default"):gsub("^%s*(.-)%s*$", "%1"):gsub("[^%w_%-]", "_")
	if clean == "" then clean = "default" end
	return clean
end

local function profilePath(name)
	return CONFIG_DIR .. "/" .. sanitizeProfileName(name) .. ".json"
end

local function hasFileApi()
	return type(writefile) == "function" and type(readfile) == "function" and type(isfile) == "function"
end

local function ensureConfigDir()
	if type(isfolder) == "function" and type(makefolder) == "function" then
		pcall(function()
			if not isfolder(CONFIG_DIR) then
				makefolder(CONFIG_DIR)
			end
		end)
	end
end

local function saveMeta()
	if not hasFileApi() then return end
	ensureConfigDir()
	pcall(function()
		local meta = {
			configName = sanitizeProfileName(C.configName),
			autoLoad = C.autoLoad ~= false,
		}
		writefile(META_FILE, HttpService:JSONEncode(meta))
	end)
end

local function serializeConfig()
	return {
		blockId = C.blockId,
		seedId = C.seedId,
		breakXY = C.breakXY and { C.breakXY[1], C.breakXY[2] } or nil,
		dropXY = C.dropXY and { C.dropXY[1], C.dropXY[2] } or nil,
		skipLock = C.skipLock,
		breakWorld = C.breakWorld,
		pnbLimit = C.pnbLimit,
		pnbTrigger = C.pnbTrigger,
		autoCollectPnb = C.autoCollectPnb,
		autoCollectHarvest = C.autoCollectHarvest,
		pnbWhenFull = C.pnbWhenFull,
		antiAfk = C.antiAfk,
		plantFirst = C.plantFirst,
		magnetRadius = C.magnetRadius,
		pnbOffsets = cloneOffsets(C.pnbOffsets or {}),
		delays = {
			punch = C.delays.punch,
			place = C.delays.place,
			collectWait = C.delays.collectWait,
			drop = C.delays.drop,
			fetch = C.delays.fetch,
			buyWl = C.delays.buyWl,
		},
		autoBuyWl = C.autoBuyWl,
		wlMinGems = C.wlMinGems,
		autoDropWl = C.autoDropWl,
		wlMinDrop = C.wlMinDrop,
		wlDropXY = C.wlDropXY and { C.wlDropXY[1], C.wlDropXY[2] } or nil,
		wlItemId = C.wlItemId,
		autoSave = C.autoSave,
		autoLoad = C.autoLoad,
		configName = sanitizeProfileName(C.configName),
	}
end

local function applyLoadedData(data)
	if type(data) ~= "table" then return end
	local def = makeDefaultConfig()

	C.blockId = tonumber(data.blockId) or def.blockId
	C.seedId = tonumber(data.seedId)
	C.pnbLimit = tonumber(data.pnbLimit)
	C.pnbTrigger = math.clamp(math.floor(tonumber(data.pnbTrigger) or def.pnbTrigger), 1, STACK)
	C.magnetRadius = math.max(1, tonumber(data.magnetRadius) or def.magnetRadius)

	if type(data.breakXY) == "table" and tonumber(data.breakXY[1]) and tonumber(data.breakXY[2]) then
		C.breakXY = { tonumber(data.breakXY[1]), tonumber(data.breakXY[2]) }
	else
		C.breakXY = nil
	end

	if type(data.dropXY) == "table" and tonumber(data.dropXY[1]) and tonumber(data.dropXY[2]) then
		C.dropXY = { tonumber(data.dropXY[1]), tonumber(data.dropXY[2]) }
	else
		C.dropXY = nil
	end

	if type(data.wlDropXY) == "table" and tonumber(data.wlDropXY[1]) and tonumber(data.wlDropXY[2]) then
		C.wlDropXY = { tonumber(data.wlDropXY[1]), tonumber(data.wlDropXY[2]) }
	else
		C.wlDropXY = nil
	end

	if type(data.pnbOffsets) == "table" then
		local offs = {}
		for _, v in ipairs(data.pnbOffsets) do
			if type(v) == "table" and tonumber(v[1]) and tonumber(v[2]) then
				offs[#offs + 1] = { tonumber(v[1]), tonumber(v[2]) }
			end
		end
		C.pnbOffsets = offs
	else
		C.pnbOffsets = cloneOffsets(def.pnbOffsets)
	end

	local function pickBool(k, fallback)
		if type(data[k]) == "boolean" then return data[k] end
		return fallback
	end

	C.skipLock = pickBool("skipLock", def.skipLock)
	C.breakWorld = pickBool("breakWorld", def.breakWorld)
	C.autoCollectPnb = pickBool("autoCollectPnb", def.autoCollectPnb)
	C.autoCollectHarvest = pickBool("autoCollectHarvest", def.autoCollectHarvest)
	C.pnbWhenFull = pickBool("pnbWhenFull", def.pnbWhenFull)
	C.antiAfk = pickBool("antiAfk", def.antiAfk)
	C.plantFirst = pickBool("plantFirst", def.plantFirst)
	C.autoBuyWl = pickBool("autoBuyWl", def.autoBuyWl)
	C.autoDropWl = pickBool("autoDropWl", def.autoDropWl)
	C.autoSave = pickBool("autoSave", def.autoSave)
	C.autoLoad = pickBool("autoLoad", def.autoLoad)

	C.wlMinGems = math.max(0, math.floor(tonumber(data.wlMinGems) or def.wlMinGems))
	C.wlMinDrop = math.clamp(math.floor(tonumber(data.wlMinDrop) or def.wlMinDrop), 1, STACK)
	C.wlItemId = tonumber(data.wlItemId)
	C.configName = sanitizeProfileName(data.configName or C.configName)

	local d = type(data.delays) == "table" and data.delays or {}
	C.delays.punch = math.max(0.05, tonumber(d.punch) or def.delays.punch)
	C.delays.place = math.max(0.05, tonumber(d.place) or def.delays.place)
	C.delays.collectWait = math.max(0.05, tonumber(d.collectWait) or def.delays.collectWait)
	C.delays.drop = math.max(0.1, tonumber(d.drop) or def.delays.drop)
	C.delays.fetch = math.max(0.1, tonumber(d.fetch) or def.delays.fetch)
	C.delays.buyWl = math.max(0.2, tonumber(d.buyWl) or def.delays.buyWl)
end

local function saveConfig(silent)
	if not hasFileApi() then
		if not silent then say("[CFG] executor tidak mendukung writefile") end
		return false
	end
	ensureConfigDir()
	C.configName = sanitizeProfileName(C.configName)
	local path = profilePath(C.configName)
	local ok, err = pcall(function()
		writefile(path, HttpService:JSONEncode(serializeConfig()))
	end)
	saveMeta()
	if ok then
		if not silent then
			say(("[CFG] tersimpan: %s"):format(C.configName))
		end
		return true
	else
		say("[CFG] gagal save: " .. tostring(err))
		return false
	end
end

local function triggerAutoSave()
	if C.autoSave then
		saveConfig(true)
	end
end

local function loadConfig(name, silent)
	if not hasFileApi() then
		if not silent then say("[CFG] executor tidak mendukung readfile") end
		return false
	end
	local target = sanitizeProfileName(name or C.configName)
	local path = profilePath(target)
	if not isfile(path) then
		if not silent then say(("[CFG] file '%s' belum ada"):format(target)) end
		return false
	end
	local ok, decoded = pcall(function()
		return HttpService:JSONDecode(readfile(path))
	end)
	if ok and type(decoded) == "table" then
		C.configName = target
		applyLoadedData(decoded)
		saveMeta()
		if not silent then
			say(("[CFG] dimuat: %s"):format(target))
		end
		return true
	else
		if not silent then say("[CFG] file rusak / gagal decode") end
		return false
	end
end

local loadedOnBoot = false
local function bootAutoLoad()
	if not hasFileApi() then return end
	local target = "default"
	local shouldLoad = true
	if isfile(META_FILE) then
		local ok, meta = pcall(function()
			return HttpService:JSONDecode(readfile(META_FILE))
		end)
		if ok and type(meta) == "table" then
			if type(meta.configName) == "string" and meta.configName ~= "" then
				target = sanitizeProfileName(meta.configName)
			end
			if type(meta.autoLoad) == "boolean" then
				shouldLoad = meta.autoLoad
			end
		end
	end
	C.configName = target
	C.autoLoad = shouldLoad
	if shouldLoad then
		loadedOnBoot = loadConfig(target, true)
	end
end

bootAutoLoad()

-- ===== HELPER DUNIA, GEMS, WL & MULTI-LAYER =====
local function count(id)
	if not id then return 0 end
	local v = LP:GetAttribute("Inventory_" .. tostring(id))
	return type(v) == "number" and v or 0
end
local function epoch()
	local ch = LP.Character
	return ch and ch:GetAttribute("WorldEpoch") or 1
end
local function fg(x, y) return TI.At("Foreground", x, y) end
local function bg(x, y) return TI.At("Background", x, y) end
local function tileAt(x, y, layer)
	return TI.At(layer or "Foreground", x, y)
end

local function getGems()
	for _, attr in ipairs({ "Gems", "gems", "Gem", "gem", "Currency", "Inventory_Gems", "Inventory_gems" }) do
		local v = LP:GetAttribute(attr)
		if type(v) == "number" then
			return v, true
		end
	end
	local ls = LP:FindFirstChild("leaderstats")
	if ls then
		for _, child in ipairs(ls:GetChildren()) do
			local n = child.Name:lower()
			if (n == "gems" or n == "gem" or n == "currency") and child:IsA("ValueBase") and type(child.Value) == "number" then
				return child.Value, true
			end
		end
	end
	return 0, false
end

local function getWlId()
	if C.wlItemId and C.wlItemId > 0 then
		return C.wlItemId
	end
	if detectedWlId then
		return detectedWlId
	end
	if os.clock() < wlScanFailUntil then return nil end
	for id = 1, 5000 do
		local it = TC.GetItem(id)
		if it then
			local nm = tostring(it.name or it.displayName or it.key or ""):lower()
			if nm == "world lock" or nm == "world_lock" then
				detectedWlId = id
				return id
			end
		end
	end
	-- World Lock bawaan TileConfig = 242. JANGAN menebak id lock lain: id salah membuat WL tak pernah terlihat bertambah
	local ok, isWl = pcall(TC.IsWorldLock, 242)
	if ok and isWl then
		detectedWlId = 242
		return 242
	end
	wlScanFailUntil = os.clock() + 30
	return nil
end

local function itemLayer(id)
	if layerCache[id] then return layerCache[id] end
	local it = TC.GetItem(id)
	if it then
		if it.layer == "Background" or it.layer == "Foreground" then
			layerCache[id] = it.layer
			return it.layer
		elseif it.layer == 2 then
			layerCache[id] = "Background"
			return "Background"
		elseif it.isBackground == true or it.background == true or it.bg == true or it.isBg == true then
			layerCache[id] = "Background"
			return "Background"
		end
		for _, field in ipairs({ it.tileType, it.itemType, it.category }) do
			if type(field) == "string" and (field:lower():find("back") or field:lower() == "bg") then
				layerCache[id] = "Background"
				return "Background"
			end
		end
	end
	local foundBg = false
	pcall(function()
		TI.ForEach(function(t)
			if t.id == id then foundBg = true end
		end, nil, "Background")
	end)
	if foundBg then
		layerCache[id] = "Background"
		return "Background"
	end
	return "Foreground"
end

local function isPlatformItem(it)
	if not it then return false end
	if it.platform == true or it.isPlatform == true or it.oneWay == true
		or it.semiSolid == true or it.topSolid == true then
		return true
	end
	local CT, AT = TC.CollisionType, TC.ActionType
	local ct = it.collisionType
	if CT and (ct == CT.PLATFORM or ct == CT.ONE_WAY_VERTICAL) then return true end
	if AT and it.actionType == AT.PLATFORM then return true end
	return false
end

local function isPlatformAt(x, y)
	local t = fg(x, y)
	if not t then return false end
	return isPlatformItem(TC.GetItem(t.id))
end

local function isWallAt(x, y)
	local t = fg(x, y)
	if not t then return false end
	local it = TC.GetItem(t.id)
	if not it then return false end
	if isPlatformItem(it) then return false end
	return it.solid == true
end

local function isFloorAt(x, y)
	local t = fg(x, y)
	if not t then return false end
	local it = TC.GetItem(t.id)
	if not it then return false end
	return it.solid == true or isPlatformItem(it)
end

local function standable(x, y)
	return TM.IsInsideWorld(x, y) and not isWallAt(x, y) and isFloorAt(x, y - 1)
end

local function getHRP()
	local ch = LP.Character
	return ch and ch:FindFirstChild("HumanoidRootPart")
end
local function getWorldPos()
	local cur = MP.Current
	if cur and cur.RenderPosition then
		local ok, p = pcall(cur.RenderPosition, cur)
		if not (ok and typeof(p) == "Vector3") then ok, p = pcall(cur.RenderPosition) end
		if ok and typeof(p) == "Vector3" then return p end
	end
	local r = getHRP()
	return r and r.Position or nil
end
local function me()
	local pos = getWorldPos()
	if not pos then return nil end
	return TM.WorldToGrid(pos)
end

-- Kalibrasi titik tengah exact setiap tile dari TileMath.WorldToGrid
local function calibrateGrid()
	if gridCal then return gridCal end
	local pos = getWorldPos()
	if not pos or not TM.WorldToGrid then return nil end
	local cx, cy = TM.WorldToGrid(pos)
	if not cx or not cy then return nil end
	local ts = math.max(TS_X, TS_Y)

	local function findEdge(axis, dir)
		local lo, hi = 0, ts * 2.5
		local function at(offset)
			local p = axis == "X"
				and Vector3.new(pos.X + offset * dir, pos.Y, pos.Z)
				or Vector3.new(pos.X, pos.Y + offset * dir, pos.Z)
			local gx, gy = TM.WorldToGrid(p)
			return axis == "X" and gx or gy
		end
		local base = (axis == "X") and cx or cy
		if at(hi) == base then return nil end
		for _ = 1, 14 do
			local mid = (lo + hi) * 0.5
			if at(mid) == base then
				lo = mid
			else
				hi = mid
			end
		end
		return (axis == "X" and pos.X or pos.Y) + ((lo + hi) * 0.5) * dir, at(hi) - base
	end

	local xNeg = findEdge("X", -1)
	local xPos, dPosX = findEdge("X", 1)
	local yNeg = findEdge("Y", -1)
	local yPos, dPosY = findEdge("Y", 1)
	if not (xNeg and xPos and yNeg and yPos) then return nil end

	local sizeX = math.abs(xPos - xNeg)
	local sizeY = math.abs(yPos - yNeg)
	if sizeX < 0.5 or sizeY < 0.5 then return nil end

	local centerX = (xNeg + xPos) * 0.5
	local centerY = (yNeg + yPos) * 0.5
	local signX = (dPosX and dPosX > 0) and 1 or -1
	local signY = (dPosY and dPosY > 0) and 1 or -1
	local stepX = sizeX * signX
	local stepY = sizeY * signY

	gridCal = {
		originX = centerX - cx * stepX,
		originY = centerY - cy * stepY,
		stepX = stepX,
		stepY = stepY,
		sizeX = sizeX,
		sizeY = sizeY,
	}
	return gridCal
end

local function gridToWorld(gx, gy)
	local curPos = getWorldPos()
	local z = curPos and curPos.Z or 0
	local cal = calibrateGrid()
	if cal then
		return Vector3.new(cal.originX + gx * cal.stepX, cal.originY + gy * cal.stepY, z)
	end
	if TM.GridToWorld then
		local ok, a, b = pcall(TM.GridToWorld, gx, gy)
		if ok then
			if typeof(a) == "Vector3" then return Vector3.new(a.X, a.Y, z) end
			if typeof(a) == "Vector2" then return Vector3.new(a.X, a.Y, z) end
			if type(a) == "number" and type(b) == "number" then return Vector3.new(a, b, z) end
		end
	end
	return Vector3.new(gx * TS_X, gy * TS_Y, z)
end

local function seedId()
	if C.seedId then return C.seedId end
	local it = TC.GetItem(C.blockId)
	return it and it.seedDropId or (C.blockId + 1)
end
local function remaining(t)
	local p, g = t:GetAttribute("PlantedAt"), t:GetAttribute("GrowTime")
	if type(p) ~= "number" or type(g) ~= "number" then return nil end
	return p + g - workspace:GetServerTimeNow()
end
local function isBad(x, y)
	local t = bad[x .. ":" .. y]
	return t and os.clock() - t < 12
end
local function markBad(x, y) bad[x .. ":" .. y] = os.clock() end
local function isBadPile(uid)
	local t = badPile[uid]
	return t and os.clock() - t < 20
end
local function markBadPile(uid) badPile[uid] = os.clock() end

-- ===== FULL-WORLD 100x60 SCANNER & REACHABILITY GRAPH =====
local function cellIndex(x, y)
	return (x - W.MinX) * W.Height + (y - W.MinY) + 1
end
local function indexToXY(idx)
	local zero = idx - 1
	local dx = math.floor(zero / W.Height)
	local dy = zero - dx * W.Height
	return W.MinX + dx, W.MinY + dy
end

local function scanWorld(sx, sy, force)
	if not sx or not sy then
		sx, sy = me()
	end
	if not sx or not sy then return worldNav end

	local startX, startY = sx, sy
	if not standable(startX, startY) then
		local fy = startY
		while fy > W.MinY and not isFloorAt(startX, fy - 1) and startY - fy < 20 do
			fy = fy - 1
		end
		if standable(startX, fy) then
			startY = fy
		end
	end

	local now = os.clock()
	if not force
		and not worldNav.dirty
		and worldNav.sx == startX
		and worldNav.sy == startY
		and (now - worldNav.scannedAt) < 3.0
	then
		return worldNav
	end

	local minX, minY = W.MinX, W.MinY
	local width, height = W.Width, W.Height
	local maxX, maxY = minX + width - 1, minY + height - 1
	local totalCells = width * height

	local grid = table.create(totalCells, 0)
	local stand = table.create(totalCells, false)
	local standCount = 0

	for x = minX, maxX do
		local base = (x - minX) * height - minY + 1
		for y = minY, maxY do
			local t = fg(x, y)
			if t then
				local it = TC.GetItem(t.id)
				if it then
					if isPlatformItem(it) then
						grid[base + y] = 2
					elseif it.solid == true then
						grid[base + y] = 1
					end
				end
			end
		end
	end

	for x = minX, maxX do
		local base = (x - minX) * height - minY + 1
		for y = minY + 1, maxY do
			local idx = base + y
			if grid[idx] ~= 1 and grid[idx - 1] ~= 0 then
				stand[idx] = true
				standCount = standCount + 1
			end
		end
	end

	local distArr = {}
	local prevArr = {}
	local heapIdx = {}
	local heapCost = {}
	local heapSize = 0

	local function push(idx, cost)
		heapSize = heapSize + 1
		local i = heapSize
		heapIdx[i] = idx
		heapCost[i] = cost
		while i > 1 do
			local p = math.floor(i * 0.5)
			if heapCost[p] <= cost then break end
			heapIdx[i], heapCost[i] = heapIdx[p], heapCost[p]
			heapIdx[p], heapCost[p] = idx, cost
			i = p
		end
	end

	local function pop()
		if heapSize == 0 then return nil, nil end
		local topIdx, topCost = heapIdx[1], heapCost[1]
		local lastIdx, lastCost = heapIdx[heapSize], heapCost[heapSize]
		heapSize = heapSize - 1
		if heapSize > 0 then
			local i = 1
			while true do
				local l = i * 2
				if l > heapSize then break end
				local r = l + 1
				local smallest = (r <= heapSize and heapCost[r] < heapCost[l]) and r or l
				if lastCost <= heapCost[smallest] then break end
				heapIdx[i], heapCost[i] = heapIdx[smallest], heapCost[smallest]
				i = smallest
			end
			heapIdx[i], heapCost[i] = lastIdx, lastCost
		end
		return topIdx, topCost
	end

	local function tryRelax(fromIdx, toX, toY, stepCost)
		if toX < minX or toX > maxX or toY < minY or toY > maxY then return end
		local toIdx = (toX - minX) * height + (toY - minY) + 1
		if not stand[toIdx] then return end
		local ef = edgeFail[fromIdx * 10000 + toIdx]
		if ef and ef.n >= 2 and os.clock() - ef.t < 90 then return end
		local nd = distArr[fromIdx] + stepCost
		if nd < (distArr[toIdx] or 1e9) then
			distArr[toIdx] = nd
			prevArr[toIdx] = fromIdx
			push(toIdx, nd)
		end
	end

	local startIdx = cellIndex(startX, startY)
	distArr[startIdx] = 0
	push(startIdx, 0)

	local reachCount = 0
	while heapSize > 0 do
		local curIdx, curCost = pop()
		if curCost <= (distArr[curIdx] or 1e9) then
			reachCount = reachCount + 1
			local cx, cy = indexToXY(curIdx)
			local cBase = (cx - minX) * height - minY + 1
			local top1 = (cy + 1 <= maxY) and grid[cBase + cy + 1] or 1
			local top2 = (cy + 2 <= maxY) and grid[cBase + cy + 2] or 1

			for _, dx in ipairs({ -1, 1 }) do
				local nx = cx + dx
				if nx >= minX and nx <= maxX then
					local nBase = (nx - minX) * height - minY + 1
					local nSame = grid[nBase + cy]

					if nSame ~= 1 then
						local ny = cy
						while ny > minY and grid[nBase + ny - 1] == 0 and (cy - ny) < 55 do
							ny = ny - 1
						end
						if ny >= minY and grid[nBase + ny - 1] ~= 0 and grid[nBase + ny] ~= 1 then
							tryRelax(curIdx, nx, ny, 1.0 + (cy - ny) * 0.45)
						end
					end

					if top1 ~= 1 and cy + 1 <= maxY then
						tryRelax(curIdx, nx, cy + 1, 2.2)
					end

					if top1 ~= 1 and top2 ~= 1 and cy + 2 <= maxY then
						tryRelax(curIdx, nx, cy + 2, 3.5)
					end

					local nx2 = cx + dx * 2
					if nx2 >= minX and nx2 <= maxX
						and nSame ~= 1
						and grid[nBase + cy - 1] == 0
						and top1 ~= 1
						and (cy + 1 <= maxY and grid[nBase + cy + 1] ~= 1)
					then
						local n2Base = (nx2 - minX) * height - minY + 1
						if cy + 1 <= maxY and grid[n2Base + cy + 1] ~= 1 then
							tryRelax(curIdx, nx2, cy + 1, 4.1)
						end
						tryRelax(curIdx, nx2, cy, 3.0)
						if grid[n2Base + cy] ~= 1 and cy - 1 >= minY then
							tryRelax(curIdx, nx2, cy - 1, 3.3)
						end
					end
				end
			end

			if grid[cBase + cy] == 2 and top1 ~= 1 and cy + 1 <= maxY then
				tryRelax(curIdx, cx, cy + 1, 1.9)
			end
			if top1 == 2 and cy + 2 <= maxY then
				tryRelax(curIdx, cx, cy + 2, 2.7)
			end
		end
	end

	worldNav.dirty = false
	worldNav.scannedAt = now
	worldNav.sx = startX
	worldNav.sy = startY
	worldNav.dist = distArr
	worldNav.prev = prevArr
	worldNav.standCount = standCount
	worldNav.reachCount = reachCount
	return worldNav
end

local function buildPathFromNav(nav, gx, gy)
	if not TM.IsInsideWorld(gx, gy) then return nil end
	local targetIdx = cellIndex(gx, gy)
	if not nav.dist[targetIdx] then return nil end
	local path = {}
	local cur = targetIdx
	local guard = 0
	while cur and guard < 2000 do
		guard = guard + 1
		local px, py = indexToXY(cur)
		table.insert(path, 1, { px, py })
		cur = nav.prev[cur]
	end
	return path
end

local function bestReachableStandFor(tx, ty, sameRowOnly, nav)
	nav = nav or scanWorld()
	local bestCost, bestX, bestY = 1e9, nil, nil
	if sameRowOnly then
		for _, dx in ipairs({ 0, -1, 1, -2, 2 }) do
			local cx, cy = tx + dx, ty
			if TM.IsInsideWorld(cx, cy) then
				local c = nav.dist[cellIndex(cx, cy)]
				if c then
					local score = c + math.abs(dx) * 0.15
					if score < bestCost then
						bestCost, bestX, bestY = score, cx, cy
					end
				end
			end
		end
	else
		for dx = -2, 2 do
			for dy = -2, 2 do
				local cx, cy = tx + dx, ty + dy
				if TM.IsInsideWorld(cx, cy) then
					local c = nav.dist[cellIndex(cx, cy)]
					if c then
						local score = c + math.abs(dy) * 0.8 + math.abs(dx) * 0.15
						if score < bestCost then
							bestCost, bestX, bestY = score, cx, cy
						end
					end
				end
			end
		end
	end
	return bestX, bestY, bestCost
end

-- Hindari menanam tepat di titik Drop XY, Drop WL XY, atau di grid Break XY
local function isReservedPlantTile(x, y)
	if C.dropXY and x == C.dropXY[1] and y == C.dropXY[2] then
		return true
	end
	if C.wlDropXY and x == C.wlDropXY[1] and y == C.wlDropXY[2] then
		return true
	end
	if C.breakXY then
		if x == C.breakXY[1] and y == C.breakXY[2] then return true end
		if itemLayer(C.blockId) == "Foreground" and C.pnbOffsets then
			for _, off in ipairs(C.pnbOffsets) do
				if x == C.breakXY[1] + off[1] and y == C.breakXY[2] + off[2] then
					return true
				end
			end
		end
	end
	return false
end

local function hasPlantableSpot()
	local nav = scanWorld()
	for x = W.MinX, W.MinX + W.Width - 1 do
		for y = W.MinY + 1, W.MinY + W.Height - 1 do
			if not fg(x, y) and isFloorAt(x, y - 1) and not isBad(x, y) and not isReservedPlantTile(x, y) then
				local sx = bestReachableStandFor(x, y, true, nav)
				if sx then return true end
			end
		end
	end
	return false
end

local function findBreakTargets(nav, mx, my)
	local list = {}
	for _, layerName in ipairs({ "Foreground", "Background" }) do
		TI.ForEach(function(t)
			if t.id == C.blockId and not isBad(t.x, t.y) then
				if not (layerName == "Foreground" and t.x == mx and t.y == my - 1) then
					local sx, _, cost = bestReachableStandFor(t.x, t.y, false, nav)
					if sx then
						list[#list + 1] = { x = t.x, y = t.y, layer = layerName, cost = cost }
					end
				end
			end
		end, nil, layerName)
	end
	return list
end

local function canStartPnb(ignoreCooldown)
	if not ignoreCooldown and os.clock() < pnbCooldownUntil then return false end
	if not C.pnbOffsets or #C.pnbOffsets == 0 then return false end
	local sid = seedId()
	if count(sid) >= STACK and not C.dropXY then return false end
	return true
end

local function needAutoPnb()
	if not C.pnbWhenFull then return false end
	local blocks = count(C.blockId)
	local trig = math.clamp(C.pnbTrigger or 180, 1, STACK)
	if blocks < trig then return false end
	return canStartPnb(blocks >= STACK)
end

-- ===== AKSI SERVER & AUTO-CONFIRM UI =====
local function punch(x, y, layer)
	layer = layer or "Foreground"
	local gap = os.clock() - lastPunchAt
	if gap < PUNCH_CD then task.wait(PUNCH_CD - gap + 0.01) end
	local key = layer .. ":" .. x .. ":" .. y
	PunchR:FireServer(x, y, layer, epoch(), true, key == lastKey, false, false)
	lastKey = key
	lastPunchAt = os.clock()
end
local function place(x, y, id, layer)
	local gap = os.clock() - lastPlaceAt
	if gap < PLACE_CD then task.wait(PLACE_CD - gap + 0.01) end
	PlaceR:FireServer(x, y, layer or "Foreground", id, epoch())
	lastPlaceAt = os.clock()
end

local function doJump()
	local cur = MP.Current
	if not cur or not cur.PressJump then return end
	local ok = pcall(cur.PressJump, cur)
	if not ok then pcall(cur.PressJump) end
end

local function triggerButton(btn)
	if not btn then return end
	if type(firesignal) == "function" then
		pcall(firesignal, btn.MouseButton1Click)
		pcall(firesignal, btn.Activated)
		pcall(firesignal, btn.MouseButton1Down)
		pcall(firesignal, btn.MouseButton1Up)
	end
	if type(getconnections) == "function" then
		for _, sigName in ipairs({ "MouseButton1Click", "Activated", "MouseButton1Down", "MouseButton1Up" }) do
			local ok, conns = pcall(getconnections, btn[sigName])
			if ok and type(conns) == "table" then
				for _, c in ipairs(conns) do
					if c.Fire then
						pcall(c.Fire, c)
					elseif c.Function then
						pcall(c.Function)
					end
				end
			end
		end
	end
	pcall(function()
		local vim = game:GetService("VirtualInputManager")
		if vim and btn.AbsoluteSize.X > 0 and btn.AbsoluteSize.Y > 0 then
			local cx = btn.AbsolutePosition.X + btn.AbsoluteSize.X * 0.5
			local cy = btn.AbsolutePosition.Y + btn.AbsoluteSize.Y * 0.5
			vim:SendMouseButtonEvent(cx, cy, 0, true, game, 1)
			task.wait(0.02)
			vim:SendMouseButtonEvent(cx, cy, 0, false, game, 1)
		end
	end)
end

local function isGuiVisible(obj)
	local cur = obj
	local foundScreen = false
	while cur do
		if cur:IsA("GuiObject") then
			if not cur.Visible then return false end
		elseif cur:IsA("ScreenGui") then
			if cur.Enabled == false then return false end
			foundScreen = true
			break
		end
		cur = cur.Parent
	end
	return foundScreen
end

local function getButtonTextLower(btn)
	if btn:IsA("TextButton") and btn.Text and btn.Text ~= "" then
		return btn.Text:lower():gsub("^%s*(.-)%s*$", "%1")
	end
	for _, desc in ipairs(btn:GetDescendants()) do
		if desc:IsA("TextLabel") and desc.Visible and desc.Text and desc.Text ~= "" then
			return desc.Text:lower():gsub("^%s*(.-)%s*$", "%1")
		end
	end
	return ""
end

local function autoConfirmDropUI(amt)
	local pg = LP:FindFirstChild("PlayerGui")
	if not pg then return false end

	local candidateBoxes = {}
	local candidateBtns = {}
	local genericBtns = {}

	for _, d in ipairs(pg:GetDescendants()) do
		if d:IsA("GuiObject") and isGuiVisible(d) then
			if gui and d:IsDescendantOf(gui) then
				continue
			end

			local nameLow = d.Name:lower()
			local pName = d.Parent and d.Parent.Name:lower() or ""
			local gpName = (d.Parent and d.Parent.Parent and d.Parent.Parent.Name:lower()) or ""
			local ggpName = (d.Parent and d.Parent.Parent and d.Parent.Parent.Parent and d.Parent.Parent.Parent.Name:lower()) or ""
			local inDropDialog = nameLow:find("drop") or pName:find("drop") or gpName:find("drop") or ggpName:find("drop")
				or pName:find("confirm") or gpName:find("confirm") or ggpName:find("confirm")
				or pName:find("modal") or gpName:find("modal") or pName:find("prompt") or gpName:find("prompt")
				or pName:find("amount") or gpName:find("amount")

			if d:IsA("TextBox") then
				if inDropDialog or nameLow:find("amount") or nameLow:find("count") or nameLow:find("qty") or tonumber(d.Text) ~= nil then
					candidateBoxes[#candidateBoxes + 1] = d
				end
			elseif d:IsA("TextButton") or d:IsA("ImageButton") then
				local txtLow = getButtonTextLower(d)
				local isCancel = txtLow:find("cancel") or txtLow:find("batal") or txtLow == "x" or txtLow == "no"
					or nameLow:find("cancel") or nameLow:find("close") or nameLow:find("back")
				if not isCancel then
					local generic = txtLow == "ok" or txtLow == "okay" or txtLow == "confirm" or txtLow == "yes" or txtLow == "accept" or txtLow == "ya"
						or nameLow == "ok" or nameLow == "confirm" or nameLow == "okbutton" or nameLow == "confirmbutton"
					local specific = (txtLow == "drop" and (inDropDialog or #candidateBoxes > 0))
						or (inDropDialog and (nameLow:find("ok") or nameLow:find("confirm") or nameLow:find("yes") or nameLow:find("accept") or nameLow:find("submit")))
					if specific then
						candidateBtns[#candidateBtns + 1] = d
					elseif generic then
						genericBtns[#genericBtns + 1] = d
					end
				end
			end
		end
	end

	if #candidateBoxes > 0 then
		for _, b in ipairs(genericBtns) do candidateBtns[#candidateBtns + 1] = b end
	end

	for _, box in ipairs(candidateBoxes) do
		pcall(function()
			box.Text = tostring(amt)
			if type(firesignal) == "function" then
				pcall(firesignal, box.FocusLost, true)
			end
		end)
	end

	if #candidateBtns > 0 then
		for _, btn in ipairs(candidateBtns) do
			triggerButton(btn)
		end
		return true
	end
	return false
end

-- ===== HOOK INPUT GERAK (WALK MODE) =====
local function installHook()
	local cur = MP.Current
	if not cur or not cur.Step or not (debug and debug.getupvalues and debug.setupvalue and debug.getinfo) then
		return false, "debug.* tidak tersedia / Current kosong"
	end
	local function scan(fn, depth, seen)
		seen[fn] = true
		local okU, ups = pcall(debug.getupvalues, fn)
		if not okU or type(ups) ~= "table" then return end
		for i, v in pairs(ups) do
			if type(v) == "function" and not seen[v] then
				local info = debug.getinfo(v)
				if info and info.what ~= "C" and not tostring(info.source or ""):find("MovePrediction") then
					local okC, d = pcall(v)
					if okC and (d == -1 or d == 0 or d == 1) then return fn, i, v end
				end
			end
		end
		if depth > 0 then
			for _, v in pairs(ups) do
				if type(v) == "function" and not seen[v] then
					local info = debug.getinfo(v)
					if info and info.what ~= "C" and tostring(info.source or ""):find("MovePrediction") then
						local a, b, c = scan(v, depth - 1, seen)
						if a then return a, b, c end
					end
				end
			end
		end
	end
	local owner, idx, fn = scan(cur.Step, 2, {})
	if not owner then return false, "callback input tidak ketemu" end
	hook.owner, hook.idx, hook.orig, hook.cur = owner, idx, fn, cur
	debug.setupvalue(owner, idx, function(...)
		if ctl.active then return ctl.dir, ctl.held, false end
		return fn(...)
	end)
	return true
end

local function recordEdgeFail(px, py, wx, wy)
	local k = cellIndex(px, py) * 10000 + cellIndex(wx, wy)
	local e = edgeFail[k]
	if not e or os.clock() - e.t > 90 then
		e = { n = 0, t = os.clock() }
		edgeFail[k] = e
	end
	e.n = e.n + 1
	e.t = os.clock()
	if e.n >= 2 then
		invalidateNav()
		say(("[PATH] langkah %d,%d -> %d,%d gagal %dx, cari rute lain"):format(px, py, wx, wy, e.n))
	end
end

local function isCenteredAt(tx, ty, frac)
	local cp = getWorldPos()
	if not cp then return true end
	local cal = calibrateGrid()
	local tsX = cal and cal.sizeX or TS_X
	return math.abs(gridToWorld(tx, ty).X - cp.X) <= tsX * (frac or 0.12)
end

-- Berhenti TEPAT di tengah sel tujuan. Dulu bot berhenti begitu masuk sel (toleransi 0.38 tile)
-- dan masih meluncur -> berhenti di antara 2 block sehingga break/place meleset.
local function settleAtCell(tx, ty)
	local _, cy0 = me()
	if cy0 ~= ty then return end
	local cal = calibrateGrid()
	local tsX = cal and cal.sizeX or TS_X
	local xSign = (cal and cal.stepX < 0) and -1 or 1
	local tX = gridToWorld(tx, ty).X
	local t0, prevX, flips, lastSgn = os.clock(), nil, 0, 0
	ctl.active = true
	while C.running and os.clock() - t0 < 1.4 do
		local cp = getWorldPos()
		if not cp then break end
		local dx = tX - cp.X
		local vx = prevX and (cp.X - prevX) or 0
		prevX = cp.X
		local tol = tsX * 0.1
		if math.abs(dx) <= tol and math.abs(vx) <= tsX * 0.03 then break end
		local sgn = (dx > 0) and 1 or -1
		if lastSgn ~= 0 and sgn ~= lastSgn then flips = flips + 1 end
		lastSgn = sgn
		if flips >= 3 and math.abs(dx) <= tsX * 0.22 then break end
		-- perkiraan sisa jarak setelah meluncur ~4 frame; kalau akan melewati target -> lepas input
		if math.abs(dx) <= tol or (dx - vx * 4) * dx <= 0 then
			ctl.dir = 0
		else
			ctl.dir = ((dx * xSign) > 0) and 1 or -1
		end
		ctl.held = false
		RunService.Heartbeat:Wait()
	end
	ctl.dir, ctl.held, ctl.active = 0, false, false
end

local function walkTo(tx, ty, prePath, loose)
	if hook.cur ~= MP.Current then
		local ok, why = installHook()
		if not ok then say("gerak: " .. tostring(why)) return false end
	end

	local sx, sy = me()
	if not sx then return false end
	if sx == tx and sy == ty then
		if not loose then settleAtCell(tx, ty) end
		return true
	end

	local path = prePath
	if not path then
		local nav = scanWorld(sx, sy)
		path = buildPathFromNav(nav, tx, ty)
		if not path then
			nav = scanWorld(sx, sy, true)
			path = buildPathFromNav(nav, tx, ty)
		end
	end
	if not path or #path < 2 then return false end

	local cal = calibrateGrid()
	local tsX = cal and cal.sizeX or TS_X
	local tsY = cal and cal.sizeY or TS_Y
	local xSign = (cal and cal.stepX < 0) and -1 or 1
	ctl.active = true
	local ok = true

	for i = 2, #path do
		local isLast = (i == #path)
		local nextIsClimb = (i < #path) and (path[i + 1][2] > path[i][2])
		local wx, wy = path[i][1], path[i][2]
		local px, py = path[i - 1][1], path[i - 1][2]
		local startPos = gridToWorld(px, py)
		local targetPos = gridToWorld(wx, wy)
		local stepDir = (wx > px) and 1 or ((wx < px) and -1 or 0)
		local needGapJump = math.abs(wx - px) > 1
		local needClimb = wy > py
		local climbTiles = wy - py
		local stepTimeout = needClimb and (3.6 + climbTiles * 0.25) or (2.4 + math.abs(wy - py) * 0.15)

		local t0, lastJ = os.clock(), 0
		local lastX, stuckT = nil, os.clock()
		local prevPos = getWorldPos()

		local climbStage = "ALIGN"
		local alignStartT = os.clock()
		local alignStableT = nil
		local jumpStartT = 0
		local maxJumpY = -1e9
		local baseGroundY = startPos.Y

		while C.running do
			local curPos = getWorldPos()
			local cx, cy = me()
			if not curPos or not cx then ok = false break end

			local dxW = targetPos.X - curPos.X
			local dyW = targetPos.Y - curPos.Y

			local tolX = nextIsClimb and (tsX * 0.14) or (isLast and (tsX * 0.38) or (tsX * 0.45))
			local tolY = isLast and (tsY * 0.44) or (tsY * 0.48)
			if cx == wx and cy == wy and math.abs(dxW) <= tolX and math.abs(dyW) <= tolY then
				break
			end

			if cy < math.min(py, wy) - 1 then
				ok = false
				break
			end

			local velY = prevPos and (curPos.Y - prevPos.Y) or 0
			local velX = prevPos and (curPos.X - prevPos.X) or 0
			local grounded = isFloorAt(cx, cy - 1)
				and (math.abs(curPos.Y - gridToWorld(cx, cy).Y) <= tsY * 0.48)
				and (math.abs(velY) < tsY * 0.09)
			local ceilingAbove = isWallAt(cx, cy + 1)
			local shouldJump = false
			local triggerJumpNow = false
			local moveDir = 0
			local deadzone = (cx == wx) and (tsX * 0.16) or (tsX * 0.08)

			if needGapJump then
				moveDir = (math.abs(dxW) > deadzone) and ((dxW * xSign) > 0 and 1 or -1) or 0
				local progressFromStart = (curPos.X - startPos.X) * stepDir * xSign
				local nearEdge = progressFromStart >= tsX * 0.12
				local stillOverGap = (targetPos.X - curPos.X) * stepDir * xSign > tsX * 0.35
				if not ceilingAbove and ((nearEdge and grounded) or (not grounded and stillOverGap and dyW > -tsY * 0.2)) then
					shouldJump = true
					if grounded then triggerJumpNow = true end
				end

			elseif needClimb then
				local reachY = targetPos.Y + tsY * 0.12
				local lowTunnelCeiling = (climbTiles >= 2) and isWallAt(px, py + 3)

				if climbStage == "ALIGN" then
					if grounded and cy == py then
						baseGroundY = curPos.Y
					end

					local errCenter = startPos.X - curPos.X
					local centered = math.abs(errCenter) <= tsX * 0.11
					local slowEnough = math.abs(velX) <= tsX * 0.07
					local alignTimedOut = (os.clock() - alignStartT > 0.7) and (math.abs(errCenter) <= tsX * 0.24)

					if not centered and not alignTimedOut then
						moveDir = ((errCenter * xSign) > 0) and 1 or -1
						alignStableT = nil
					else
						moveDir = 0
						if not alignStableT then alignStableT = os.clock() end
						if grounded and (slowEnough or (os.clock() - alignStableT > 0.05) or alignTimedOut) and not ceilingAbove then
							climbStage = "JUMP"
							jumpStartT = os.clock()
							maxJumpY = curPos.Y
							shouldJump = true
							triggerJumpNow = true
						end
					end

				elseif climbStage == "JUMP" then
					if curPos.Y > maxJumpY then maxJumpY = curPos.Y end
					local holdTime = os.clock() - jumpStartT
					local aboveLedge = (curPos.Y >= reachY) or (cy >= wy and curPos.Y >= targetPos.Y - tsY * 0.2)

					shouldJump = (not ceilingAbove) and (holdTime < 0.9) and not (lowTunnelCeiling and aboveLedge)

					local errCenter = startPos.X - curPos.X
					if math.abs(errCenter) > tsX * 0.11 then
						moveDir = ((errCenter * xSign) > 0) and 1 or -1
					else
						moveDir = 0
					end

					if aboveLedge then
						climbStage = "STEER"
						moveDir = (math.abs(dxW) > deadzone) and ((dxW * xSign) > 0 and 1 or -1) or 0
					elseif grounded and cy == py and holdTime > 0.28 then
						climbStage = "ALIGN"
						alignStartT = os.clock()
						alignStableT = nil
						shouldJump = false
					elseif grounded and cy == py and holdTime < 0.12 and (os.clock() - lastJ > 0.18) then
						triggerJumpNow = true
					end

				else -- STEER
					local holdTime = os.clock() - jumpStartT
					moveDir = (math.abs(dxW) > deadzone) and ((dxW * xSign) > 0 and 1 or -1) or 0
					shouldJump = (curPos.Y < reachY + tsY * 0.3) and (holdTime < 1.0) and (not lowTunnelCeiling) and (not ceilingAbove)

					if grounded and cy == py and holdTime > 0.32 then
						climbStage = "ALIGN"
						alignStartT = os.clock()
						alignStableT = nil
						shouldJump = false
					end
				end

			else
				moveDir = (math.abs(dxW) > deadzone) and ((dxW * xSign) > 0 and 1 or -1) or 0
				if lastX and math.abs(curPos.X - lastX) < 0.05 then
					if os.clock() - stuckT > 0.35 and grounded and not ceilingAbove then
						shouldJump = true
						triggerJumpNow = true
					end
				else
					lastX = curPos.X
					stuckT = os.clock()
				end
			end

			ctl.dir = moveDir
			ctl.held = shouldJump

			if triggerJumpNow and grounded and not ceilingAbove and (os.clock() - lastJ > 0.16) then
				doJump()
				lastJ = os.clock()
			end

			prevPos = curPos

			if os.clock() - t0 > stepTimeout then
				if cx == wx and cy == wy then
					break
				end
				ok = false
				break
			end
			RunService.Heartbeat:Wait()
		end

		if not ok or not C.running then
			if C.running then recordEdgeFail(px, py, wx, wy) end
			ok = false
			break
		end
	end

	if ok and C.running and not loose then settleAtCell(tx, ty) end
	ctl.dir, ctl.held, ctl.active = 0, false, false
	if not ok then invalidateNav() end
	return ok
end

-- ===== RANGE & APPROACH MENGGUNAKAN FULL-WORLD MAP =====
local function inRange(tx, ty, sameRowOnly)
	local mx, my = me()
	if not mx then return false end
	local dx, dy = math.abs(tx - mx), math.abs(ty - my)
	if sameRowOnly then
		if not (dx <= 2 and dy == 0) then return false end
	elseif not (dx <= 2 and dy <= 2) then
		return false
	end
	-- jarak nyata: berdiri di tepi sel membuat target 2 tile jadi ~2.4 tile (di luar jangkauan server)
	local cp = getWorldPos()
	if cp then
		local cal = calibrateGrid()
		local tsX = cal and cal.sizeX or TS_X
		if math.abs(gridToWorld(tx, ty).X - cp.X) / tsX > 2.15 then return false end
	end
	return true
end

local function approach(tx, ty, sameRowOnly, nav)
	if inRange(tx, ty, sameRowOnly) then return true end
	nav = nav or scanWorld()
	local sx, sy = bestReachableStandFor(tx, ty, sameRowOnly, nav)
	if not sx then
		nav = scanWorld(nil, nil, true)
		sx, sy = bestReachableStandFor(tx, ty, sameRowOnly, nav)
	end
	if not sx then return false end

	local path = buildPathFromNav(nav, sx, sy)
	if not path then return false end
	return walkTo(sx, sy, path) and inRange(tx, ty, sameRowOnly)
end

-- ===== CLEAN RADIUS SWEEP COLLECT =====
local function pileAlive(uid)
	local ok, piles = pcall(TI.Piles)
	if not ok or type(piles) ~= "table" then return false end
	local p = piles[uid]
	return type(p) == "table" and p.alive ~= false
end

local function nearbyPiles(filter, nav)
	local out = {}
	local ok, piles = pcall(TI.Piles)
	if not ok or type(piles) ~= "table" then return out end
	nav = nav or scanWorld()
	for uid, p in pairs(piles) do
		if type(p) == "table" and p.alive ~= false and not isBadPile(uid) and typeof(p.Position) == "Vector3" then
			local a = p.attributes
			local thrown = type(a) == "table" and a.ThrownBy ~= nil
			if not thrown then
				local gx, rawY = TM.WorldToGrid(p.Position)
				local gy, k = rawY, 0
				while not isFloorAt(gx, gy - 1) and k < 30 and gy > W.MinY do
					gy = gy - 1
					k = k + 1
				end
				local nearSeedDrop = C.dropXY and math.abs(gx - C.dropXY[1]) <= 1 and math.abs(gy - C.dropXY[2]) <= 1
				local nearWlDrop = C.wlDropXY and math.abs(gx - C.wlDropXY[1]) <= 1 and math.abs(gy - C.wlDropXY[2]) <= 1
				if not nearSeedDrop and not nearWlDrop and TM.IsInsideWorld(gx, gy) and nav.dist[cellIndex(gx, gy)] and filter(gx, gy, rawY) then
					out[#out + 1] = { uid, gx, gy, nav.dist[cellIndex(gx, gy)] }
				end
			end
		end
	end
	return out
end

local function sweepCollect(filter, stopOnTrigger)
	local mx, my = me()
	if not mx then return false end

	task.wait(math.min(C.delays.collectWait, 0.2))

	local moved = false
	local t0 = os.clock()
	while C.running and os.clock() - t0 < 4.0 do
		if stopOnTrigger and (needAutoPnb() or (C.pnbWhenFull and count(C.blockId) >= STACK)) then
			return moved
		end
		mx, my = me()
		if not mx then return moved end

		local nav = scanWorld(mx, my)
		local pts = nearbyPiles(filter, nav)
		if #pts == 0 then return moved end

		table.sort(pts, function(a, b)
			local sameYa = (a[3] == my) and 0 or 1
			local sameYb = (b[3] == my) and 0 or 1
			if sameYa ~= sameYb then return sameYa < sameYb end
			return a[4] < b[4]
		end)

		local e = pts[1]
		local beforeCollect = lastCollectedAt
		local reached = (e[2] == mx and e[3] == my) or walkTo(e[2], e[3], buildPathFromNav(nav, e[2], e[3]), true)
		if not reached then
			markBadPile(e[1])
		else
			moved = true
			local w0 = os.clock()
			while C.running and os.clock() - w0 < 0.16 do
				if lastCollectedAt ~= beforeCollect or not pileAlive(e[1]) then break end
				task.wait(0.04)
			end
			if pileAlive(e[1]) then
				markBadPile(e[1])
			end
		end
	end
	return moved
end

local function sweepCollectRadius(cx0, cy0, radX, stopOnTrigger, maxDy)
	radX = radX or C.magnetRadius or 8
	maxDy = maxDy or radX
	local mx, my = me()
	if not mx then return false end
	cx0, cy0 = cx0 or mx, cy0 or my
	return sweepCollect(function(gx, gy)
		return math.abs(gx - cx0) <= radX and math.abs(gy - cy0) <= maxDy
	end, stopOnTrigger)
end

local function collectAtTiles(tiles, stopOnTrigger)
	local cols = {}
	for _, t in ipairs(tiles) do
		local tx, ty = t[1], t[2]
		local fy = ty
		while fy > W.MinY and not isFloorAt(tx, fy - 1) and ty - fy < 30 do fy = fy - 1 end
		local c = cols[tx]
		if not c then
			cols[tx] = { lo = fy - 1, hi = ty + 1 }
		else
			c.lo = math.min(c.lo, fy - 1)
			c.hi = math.max(c.hi, ty + 1)
		end
	end
	return sweepCollect(function(gx, gy, rawY)
		local c = cols[gx]
		return c ~= nil and ((gy >= c.lo and gy <= c.hi) or (rawY >= c.lo and rawY <= c.hi))
	end, stopOnTrigger)
end

local function collectPnbGrid(hx, hy)
	local tiles = { { hx, hy } }
	for _, off in ipairs(C.pnbOffsets or {}) do
		tiles[#tiles + 1] = { hx + off[1], hy + off[2] }
	end
	return collectAtTiles(tiles, false)
end

local function finishPnbCollect()
	local h = C.breakXY or pnbHome
	if not h then
		local mx, my = me()
		if not mx then return end
		h = { mx, my }
	end
	say(C.autoCollectPnb and "[PNB] selesai -> cek sisa drop di grid" or "[PNB] selesai -> collect drop di grid PNB")
	collectPnbGrid(h[1], h[2])
end

local function fmtTime(sec)
	sec = math.max(0, math.floor(sec))
	if sec >= 3600 then return ("%dj %02dm"):format(sec // 3600, (sec % 3600) // 60) end
	if sec >= 60 then return ("%dm %02ds"):format(sec // 60, sec % 60) end
	return sec .. "s"
end

local function pickHarvest(ready, mx, my)
	local rows, rowY = {}, nil
	for _, e in ipairs(ready) do
		local y = e.tree.y
		rows[y] = rows[y] or {}
		table.insert(rows[y], e)
	end
	if rows[my] then
		rowY = my
	else
		local best = 1e9
		for y in pairs(rows) do
			local d = math.abs(y - my)
			if d < best or (d == best and rowY and y > rowY) then best, rowY = d, y end
		end
	end
	local list = rows[rowY]
	table.sort(list, function(a, b) return a.tree.x < b.tree.x end)
	local minX, maxX = list[1].tree.x, list[#list].tree.x
	if harvestRow ~= rowY or not harvestDir then
		harvestRow = rowY
		harvestDir = (math.abs(mx - minX) <= math.abs(mx - maxX)) and 1 or -1
	end
	local order = {}
	if harvestDir == 1 then
		for i = 1, #list do order[#order + 1] = list[i] end
	else
		for i = #list, 1, -1 do order[#order + 1] = list[i] end
	end
	local pick, idx
	for i, e in ipairs(order) do
		if (e.tree.x - mx) * harvestDir >= -1 then
			pick, idx = e, i
			break
		end
	end
	if not pick then
		harvestDir = -harvestDir
		local rev = {}
		for i = #order, 1, -1 do rev[#rev + 1] = order[i] end
		order = rev
		pick, idx = order[1], 1
	end
	return pick, order[idx + 1]
end

-- ===== AUTO BUY & AUTO DROP WORLD LOCK =====
local MIN_DROP_GAP = 6
local function dropSpotsTooClose()
	if not (C.dropXY and C.wlDropXY) then return false end
	return math.abs(C.dropXY[1] - C.wlDropXY[1]) + math.abs(C.dropXY[2] - C.wlDropXY[2]) < MIN_DROP_GAP
end
local function warnDropSpots()
	if dropSpotsTooClose() then
		say(("[WL] Drop WL XY terlalu dekat dengan Drop XY seed (min %d tile): WL & seed bisa tertukar, pindahkan salah satunya"):format(MIN_DROP_GAP))
	end
end

local wlBuyFailStreak, wlWarned = 0, {}
local function warnOnce(key, msg)
	if wlWarned[key] then return end
	wlWarned[key] = true
	say(msg)
end

local function buyOneWl(manual)
	StoreR = StoreR or Ev:FindFirstChild("StoreAction")
	if not StoreR then
		if manual then say("[WL] Remote StoreAction tidak ditemukan") end
		return false
	end
	local wlId = getWlId()
	if not manual and not wlId then
		warnOnce("noid", "[WL] ID World Lock belum terdeteksi -> Auto Buy ditahan. Isi 'WL Item ID' atau tekan 'Beli 1 WL Sekarang' sekali")
		return false
	end
	if wlId and count(wlId) >= STACK then
		if manual then say("[WL] WL di backpack sudah penuh 200") end
		return false
	end
	local gems, hasGems = getGems()
	local minG = math.max(0, tonumber(C.wlMinGems) or 2000)
	if not manual then
		if not hasGems then
			warnOnce("nogems", "[WL] Gems tidak terbaca -> Auto Buy ditahan agar gems tidak habis")
			return false
		end
		if minG > 0 and gems < minG then return false end
	end

	local before = wlId and count(wlId) or 0
	local beforeAttrs = {}
	if not wlId then
		for k, v in pairs(LP:GetAttributes()) do
			if type(v) == "number" and k:sub(1, 10) == "Inventory_" then
				beforeAttrs[k] = v
			end
		end
	end

	StoreR:FireServer("Buy", "world_lock", 1)
	nextBuyWlAt = os.clock() + math.max(0.2, C.delays.buyWl or 2.0)

	-- verifikasi: WL harus benar-benar bertambah; kalau 2x gagal, Auto Buy dimatikan
	task.spawn(function()
		task.wait(1.6)
		local id2 = wlId or detectedWlId
		if not id2 then
			for k, v in pairs(LP:GetAttributes()) do
				if type(v) == "number" and k:sub(1, 10) == "Inventory_" and v > (beforeAttrs[k] or 0) then
					local idNum = tonumber(k:sub(11))
					if idNum then
						detectedWlId = idNum
						say(("[WL] ID World Lock terdeteksi: %d"):format(idNum))
						break
					end
				end
			end
			return
		end
		if count(id2) > before then
			wlBuyFailStreak = 0
		else
			wlBuyFailStreak = wlBuyFailStreak + 1
			if not manual and wlBuyFailStreak >= 2 and C.autoBuyWl then
				C.autoBuyWl = false
				triggerAutoSave()
				say("[WL] 2x beli tapi WL tidak bertambah -> Auto Buy dimatikan (cek WL Item ID / gems cukup?)")
			end
		end
	end)

	say(("[WL] Auto Buy WL (WL: %d | Gems: %s)"):format(before, hasGems and tostring(gems) or "?"))
	return true
end

local function tryAutoBuyWl()
	if not C.autoBuyWl then return false end
	if os.clock() < nextBuyWlAt then return false end
	return buyOneWl(false)
end

local function dropWls()
	local wlId = getWlId()
	if not wlId then
		say("[WL] ID World Lock tidak terdeteksi (isi manual di tab WL)")
		task.wait(1)
		return false
	end
	if not C.wlDropXY then
		say("[WL] Set Drop WL XY dulu di tab WL")
		task.wait(1)
		return false
	end

	local minDrop = math.clamp(math.floor(tonumber(C.wlMinDrop) or 10), 1, STACK)
	if count(wlId) < minDrop then return false end
	if dropSpotsTooClose() then
		warnDropSpots()
		task.wait(1)
		return false
	end

	selSeed = nil
	say(("[WL] ke Drop WL XY %d,%d"):format(C.wlDropXY[1], C.wlDropXY[2]))
	if not walkTo(C.wlDropXY[1], C.wlDropXY[2]) then
		say("[WL] gagal jalan ke Drop WL XY")
		task.wait(1)
		return false
	end

	for attempt = 1, 3 do
		local amt = count(wlId)
		if not C.running or amt < minDrop then break end
		say(("[WL] Drop %d WL (ID %d)"):format(amt, wlId))
		if InvR then
			if not autoConfirmDropUI(amt) then
				if attempt == 1 then
					InvR:FireServer("Drop", wlId, amt)
				else
					InvR:FireServer("Drop", wlId)
				end
			end

			local t0 = os.clock()
			while C.running and count(wlId) >= minDrop and os.clock() - t0 < math.max(2.2, C.delays.drop + 1.2) do
				autoConfirmDropUI(amt)
				task.wait(0.15)
			end
		end
		if count(wlId) < minDrop then break end
		task.wait(0.3)
	end

	if count(wlId) >= minDrop then
		say("[WL] gagal drop WL, cek manual")
		task.wait(3)
		return false
	end

	local mx, my = me()
	if mx then
		for _, dx in ipairs({ -4, 4, -3, 3 }) do
			if standable(mx + dx, my) and walkTo(mx + dx, my, nil, true) then break end
		end
	end
	task.wait(C.delays.drop)
	return true
end

-- ===== FASE KERJA =====
local function doBreak()
	local mx, my = me()
	if not mx then return false end
	local nav = scanWorld(mx, my)
	local list = findBreakTargets(nav, mx, my)
	if #list == 0 then return false end

	table.sort(list, function(a, b) return a.cost < b.cost end)
	local tx, ty, layer = list[1].x, list[1].y, list[1].layer
	if not approach(tx, ty, false, nav) then
		markBad(tx, ty)
		return true
	end
	say(("[BREAK] %s %d,%d (sisa %d)"):format(layer == "Background" and "BG" or "FG", tx, ty, #list))
	local n = 0
	while C.running and n < 12 do
		if C.pnbWhenFull and count(C.blockId) >= STACK then break end
		local cur = tileAt(tx, ty, layer)
		if not cur or cur.id ~= C.blockId then break end
		punch(tx, ty, layer)
		n = n + 1
		task.wait(C.delays.punch)
	end
	invalidateNav()
	local after = tileAt(tx, ty, layer)
	if after and after.id == C.blockId then
		markBad(tx, ty)
		return true
	end
	if C.autoCollectPnb then
		collectAtTiles({ { tx, ty } }, true)
	end
	return true
end

local function hasFreePnbTileAt(px, py, layer)
	for _, off in ipairs(C.pnbOffsets) do
		local tx, ty = px + off[1], py + off[2]
		if TM.IsInsideWorld(tx, ty) then
			local overlapsPlayer = (layer == "Foreground" and tx == px and (ty == py or ty == py + 1))
			if not overlapsPlayer then
				local cur = tileAt(tx, ty, layer)
				if not cur or cur.id == C.blockId then
					return true
				end
			end
		end
	end
	return false
end

local function doPnbStep()
	if not C.pnbOffsets or #C.pnbOffsets == 0 then
		say("[PNB] pilih pos break di grid 7x7 dulu")
		return "FAILED"
	end

	local mx, my = me()
	if not mx then return "FAILED" end

	local layer = itemLayer(C.blockId)
	local nav = scanWorld(mx, my)

	local home = C.breakXY
	if not home then
		if not pnbHome then
			if hasFreePnbTileAt(mx, my, layer) then
				pnbHome = { mx, my }
			else
				for _, dx in ipairs({ -1, 1, -2, 2, -3, 3 }) do
					if standable(mx + dx, my) and nav.dist[cellIndex(mx + dx, my)] and hasFreePnbTileAt(mx + dx, my, layer) then
						pnbHome = { mx + dx, my }
						break
					end
				end
			end
			if not pnbHome then pnbHome = { mx, my } end
		end
		home = pnbHome
	else
		pnbHome = nil
	end

	if mx ~= home[1] or my ~= home[2] then
		if C.breakXY then say(("[PNB] ke Break XY %d,%d"):format(home[1], home[2])) end
		if not walkTo(home[1], home[2]) then
			mx, my = me()
			if not mx then return "FAILED" end
			if not C.breakXY then
				pnbHome = { mx, my }
			elseif math.abs(mx - home[1]) > 1 or math.abs(my - home[2]) > 1 then
				say("[PNB] gagal ke Break XY")
				return "FAILED"
			end
		else
			mx, my = me()
			if not mx then return "FAILED" end
		end
	end

	if mx == home[1] and my == home[2] and not isCenteredAt(mx, my) then
		settleAtCell(mx, my)
	end

	local hasExisting = false
	for _, off in ipairs(C.pnbOffsets) do
		local cur = tileAt(mx + off[1], my + off[2], layer)
		if cur and cur.id == C.blockId then
			hasExisting = true
			break
		end
	end
	if not hasExisting and count(C.blockId) <= 0 then
		return "DONE"
	end

	local targets = {}
	for _, off in ipairs(C.pnbOffsets) do
		if not C.running then break end
		local tx, ty = mx + off[1], my + off[2]
		if TM.IsInsideWorld(tx, ty) then
			if layer == "Foreground" and C.breakXY then
				local fgCur = fg(tx, ty)
				if fgCur and fgCur.id ~= C.blockId and not TC.IsWorldLock(fgCur.id) then
					local it = TC.GetItem(fgCur.id)
					if remaining(fgCur) ~= nil or fgCur.id == seedId() or (it and it.isSeed) then
						say(("[PNB] bersihkan pohon di grid %d,%d"):format(tx, ty))
						if not inRange(tx, ty, false) then approach(tx, ty, false) end
						local n = 0
						while C.running and n < 12 do
							local now = fg(tx, ty)
							if not now or now.id == C.blockId then break end
							punch(tx, ty, "Foreground")
							n = n + 1
							task.wait(C.delays.punch)
						end
						local cx, cy = me()
						if cx and (cx ~= mx or cy ~= my) then walkTo(mx, my) end
					end
				end
			end

			local cur = tileAt(tx, ty, layer)
			if cur and cur.id == C.blockId then
				targets[#targets + 1] = { tx, ty }
			elseif not cur and count(C.blockId) > 0 then
				local overlapsPlayer = (layer == "Foreground" and tx == mx and (ty == my or ty == my + 1))
				if not overlapsPlayer then
					if not inRange(tx, ty, false) then approach(tx, ty, false) end
					selSeed = nil
					place(tx, ty, C.blockId, layer)
					task.wait(C.delays.place)
					local t0 = os.clock()
					while C.running and not tileAt(tx, ty, layer) and os.clock() - t0 < 0.5 do
						task.wait(0.05)
					end
					local after = tileAt(tx, ty, layer)

					if not after and layer == "Foreground" and not bg(tx, ty) and count(C.blockId) > 0 then
						place(tx, ty, C.blockId, "Background")
						local t1 = os.clock()
						while C.running and not bg(tx, ty) and os.clock() - t1 < 0.5 do
							task.wait(0.05)
						end
						local bgAfter = bg(tx, ty)
						if bgAfter and bgAfter.id == C.blockId then
							layer = "Background"
							layerCache[C.blockId] = "Background"
							after = bgAfter
						end
					end

					if after and after.id == C.blockId then
						targets[#targets + 1] = { tx, ty }
					end
					local cx, cy = me()
					if cx and (cx ~= mx or cy ~= my) then walkTo(mx, my) end
				end
			end
		end
	end

	if #targets == 0 then
		say("[PNB] grid terhalang (set Break XY di tempat kosong)")
		return "FAILED"
	end

	for _, pos in ipairs(targets) do
		if not C.running then break end
		local tx, ty = pos[1], pos[2]
		if not inRange(tx, ty, false) then approach(tx, ty, false) end
		local n = 0
		while C.running and n < 12 do
			local cur = tileAt(tx, ty, layer)
			if not cur or cur.id ~= C.blockId then break end
			punch(tx, ty, layer)
			n = n + 1
			task.wait(C.delays.punch)
		end
	end

	invalidateNav()
	if C.autoCollectPnb then
		collectPnbGrid(mx, my)
	end
	say(("[PNB] %d tile | item %d | seed %d"):format(#targets, count(C.blockId), count(seedId())))
	return "WORKED"
end

local function doPlant(seed)
	if needAutoPnb() or (C.pnbWhenFull and count(C.blockId) >= STACK) then
		return "NEED_PNB"
	end
	if count(seed) <= 0 then return "NONE" end

	local mx, my = me()
	if not mx then return "NONE" end

	local nav = scanWorld(mx, my)
	local list = {}
	for x = W.MinX, W.MinX + W.Width - 1 do
		for y = W.MinY + 1, W.MinY + W.Height - 1 do
			if not fg(x, y) and isFloorAt(x, y - 1) and not isBad(x, y) and not isReservedPlantTile(x, y) then
				local sx, _, cost = bestReachableStandFor(x, y, true, nav)
				if sx then
					list[#list + 1] = { x, y, cost }
				end
			end
		end
	end
	if #list == 0 then return "NONE" end

	table.sort(list, function(a, b) return a[3] < b[3] end)
	local c = list[1]

	if not approach(c[1], c[2], true, nav) then
		markBad(c[1], c[2])
		return "WORKED"
	end

	if needAutoPnb() or (C.pnbWhenFull and count(C.blockId) >= STACK) then
		say(("[PLANT] block mencapai %d -> pindah PNB"):format(count(C.blockId)))
		return "NEED_PNB"
	end
	if count(seed) <= 0 then return "NONE" end
	if fg(c[1], c[2]) then return "WORKED" end

	say(("[PLANT] %d,%d (spot %d | seed %d)"):format(c[1], c[2], #list, count(seed)))
	if InvR and selSeed ~= seed then
		pcall(function() InvR:FireServer("SelectFarmSeed", seed) end)
		selSeed = seed
	end
	place(c[1], c[2], seed, "Foreground")
	task.wait(C.delays.place)
	if not fg(c[1], c[2]) then markBad(c[1], c[2]) end
	return "WORKED"
end

local function doHarvest(sid, allowWait)
	if needAutoPnb() or (C.pnbWhenFull and count(C.blockId) >= STACK) then
		return "NEED_PNB"
	end

	local mx, my = me()
	if not mx then return "NONE" end
	local nav = scanWorld(mx, my)

	local ready, unreachReady, totalGrow, minR = {}, 0, 0, 1e9
	TI.ForEach(function(t)
		if t.id == sid and not isBad(t.x, t.y) then
			local r = remaining(t)
			if r then
				totalGrow = totalGrow + 1
				if r <= -0.2 then
					local sx, _, cost = bestReachableStandFor(t.x, t.y, true, nav)
					if sx then
						ready[#ready + 1] = { tree = t, cost = cost }
					else
						unreachReady = unreachReady + 1
					end
				elseif r < minR then
					minR = r
				end
			end
		end
	end, nil, "Foreground")

	if totalGrow == 0 then return "NONE" end

	if #ready == 0 then
		if not allowWait then return "NONE" end
		if minR < 1e8 then
			local waitS = math.max(minR, 0)
			say(("[HARVEST] tunggu %s (%d belum siap%s)"):format(
				fmtTime(waitS),
				totalGrow - unreachReady,
				unreachReady > 0 and (", " .. unreachReady .. " tertutup") or ""
			))
			if waitS > 15 then
				task.wait(5)
			else
				task.wait(math.clamp(minR + 0.3, 0.2, 1))
			end
			return "WAIT"
		end
		return "NONE"
	end

	local pick, nextPick = pickHarvest(ready, mx, my)

	local targetTree = pick.tree
	local tx, ty = targetTree.x, targetTree.y

	if not approach(tx, ty, true, nav) then
		markBad(tx, ty)
		say(("[HARVEST] gagal langkah ke %d,%d, coba target lain"):format(tx, ty))
		return "WORKED"
	end

	if needAutoPnb() or (C.pnbWhenFull and count(C.blockId) >= STACK) then
		return "NEED_PNB"
	end

	say(("[HARVEST] %d,%d (ready %d | sisa %d)"):format(tx, ty, #ready, totalGrow - #ready))
	local n = 0
	while C.running and n < 10 do
		if C.pnbWhenFull and count(C.blockId) >= STACK then
			return "NEED_PNB"
		end
		local cur = fg(tx, ty)
		if not cur or remaining(cur) == nil then break end
		punch(tx, ty, "Foreground")
		n = n + 1
		task.wait(C.delays.punch)
	end

	local after = fg(tx, ty)
	if after and remaining(after) ~= nil then
		markBad(tx, ty)
		return "WORKED"
	end

	if needAutoPnb() or (C.pnbWhenFull and count(C.blockId) >= STACK) then
		return "NEED_PNB"
	end

	if C.autoCollectHarvest then
		local cx, cy = me()
		if cx then
			local nextEntry = nextPick
			local nextTree = nextEntry and nextEntry.tree
			local nextSameRowClose = nextTree
				and nextTree.y == ty
				and math.abs(nextTree.x - cx) <= math.max(3, C.magnetRadius)
			if not nextSameRowClose then
				sweepCollectRadius(cx, cy, C.magnetRadius, true, 0)
			end
		end
	end
	return "WORKED"
end

local function dropSeeds()
	local sid = seedId()
	selSeed = nil
	say(("[DROP] ke Drop XY %d,%d"):format(C.dropXY[1], C.dropXY[2]))
	if not walkTo(C.dropXY[1], C.dropXY[2]) then
		say("[DROP] gagal ke Drop XY")
		task.wait(1)
		return false
	end
	for attempt = 1, 3 do
		local amt = count(sid)
		if not C.running or amt < STACK then break end
		say(("[DROP] %d seed (%d)"):format(amt, sid))
		if InvR then
			if not autoConfirmDropUI(amt) then
				if attempt == 1 then
					InvR:FireServer("Drop", sid, amt)
				else
					InvR:FireServer("Drop", sid)
				end
			end

			local t0 = os.clock()
			while C.running and count(sid) >= STACK and os.clock() - t0 < math.max(2.2, C.delays.drop + 1.2) do
				autoConfirmDropUI(amt)
				task.wait(0.15)
			end
		end
		if count(sid) < STACK then break end
		task.wait(0.3)
	end
	if count(sid) >= STACK then
		say("[DROP] gagal, cek manual")
		task.wait(3)
		return false
	end
	local mx, my = me()
	if mx then
		for _, dx in ipairs({ -4, 4, -3, 3 }) do
			if standable(mx + dx, my) and walkTo(mx + dx, my, nil, true) then break end
		end
	end
	task.wait(C.delays.drop)
	return true
end

local function fetchSeeds()
	if not C.dropXY or os.clock() - lastFetch < 10 then return false end
	lastFetch = os.clock()
	holdSeeds = true
	say(("[FETCH] ambil seed di Drop XY %d,%d"):format(C.dropXY[1], C.dropXY[2]))
	walkTo(C.dropXY[1], C.dropXY[2])
	task.wait(C.delays.fetch)
	return true
end

local function hasAccess()
	local uid, okAcc, why = LP.UserId, true, "tidak ada world lock"
	TI.ForEach(function(t)
		if TC.IsWorldLock(t.id) then
			local o = t:GetAttribute("LockOwnerUserId") or t:GetAttribute("OwnerUserId")
			local list = tostring(t:GetAttribute("AccessUserIds") or "")
			if o == uid or t:GetAttribute("Access_" .. uid) == true or t:GetAttribute("LockPublic") == true
				or list:find("%f[%d]" .. uid .. "%f[%D]") then
				okAcc, why = true, "lock milikmu / kamu punya akses"
			else
				okAcc, why = false, "lock punya orang lain"
			end
		end
	end, nil, "Foreground")
	return okAcc, why
end

-- ===== UNIFIED PRIORITY STATE MACHINE =====
local function mainLoop()
	local inPnb, pnbCount, idle = false, 0, 0

	local function startPnb()
		inPnb, pnbHome, pnbCount = true, nil, 0
		selSeed = nil
	end
	local function endPnb(cooldown)
		inPnb, pnbHome, pnbCount = false, nil, 0
		if cooldown then pnbCooldownUntil = os.clock() + cooldown end
	end

	local function step()
		-- 0. Auto Buy WL (non-blocking)
		tryAutoBuyWl()

		local sid = seedId()
		local seeds, blocks = count(sid), count(C.blockId)
		local trig = math.clamp(C.pnbTrigger or 180, 1, STACK)
		if seeds < STACK then holdSeeds = false end

		-- 0.5. Auto Drop WL ketika mencapai Min Drop WL
		if C.autoDropWl and C.wlDropXY and os.clock() >= wlDropCooldownUntil then
			local wlId = getWlId()
			local minDrop = math.clamp(math.floor(tonumber(C.wlMinDrop) or 10), 1, STACK)
			if wlId and count(wlId) >= minDrop then
				if not dropWls() then
					wlDropCooldownUntil = os.clock() + 6
				end
				return true
			end
		end

		-- 1. Drop seed penuh
		if seeds >= STACK and C.dropXY and not holdSeeds and os.clock() >= dropCooldownUntil then
			if not dropSeeds() then dropCooldownUntil = os.clock() + 6 end
			return true
		end

		-- 2. Sesi PNB yang sedang berjalan
		if inPnb then
			if seeds >= STACK and not C.dropXY then
				say("[PNB] seed penuh 200 & Drop XY belum diset")
				endPnb(10)
				return true
			end
			local res = doPnbStep()
			if res == "WORKED" then
				pnbCount = pnbCount + 1
				if C.pnbLimit and pnbCount >= C.pnbLimit and count(C.blockId) < STACK then
					say(("[PNB] batas %d tercapai -> lanjut tanam/panen"):format(C.pnbLimit))
					finishPnbCollect()
					endPnb(12)
				end
				return true
			elseif res == "DONE" then
				say("[PNB] item backpack habis -> lanjut sesi berikutnya")
				finishPnbCollect()
				endPnb()
				return true
			end
			endPnb(8)
			task.wait(0.4)
			return false
		end

		-- 3. Auto PNB saat block mencapai trigger / penuh
		if needAutoPnb() then
			say(("[PNB] block %d/%d -> mulai sesi PNB"):format(blocks, STACK))
			startPnb()
			return true
		end

		-- 4. HARD STOP: block 200 tapi PNB belum bisa jalan
		if C.pnbWhenFull and blocks >= STACK then
			if not C.pnbOffsets or #C.pnbOffsets == 0 then
				say("[FULL] Block 200 penuh! Atur Pos PNB (grid 7x7) dulu")
			elseif seeds >= STACK and not C.dropXY then
				say("[FULL] Block & seed 200 penuh! Set Drop XY dulu")
			else
				say("[FULL] Block 200 penuh, PNB belum bisa jalan")
			end
			task.wait(1.0)
			return true
		end

		-- 5. Break item di world
		if C.breakWorld and blocks < trig and doBreak() then return true end

		-- 6/7. Panen pohon READY dan tanam seed
		local function tryHarvest()
			local hRes = doHarvest(sid, false)
			if hRes == "NEED_PNB" then startPnb() return true end
			return hRes == "WORKED"
		end
		local function tryPlant()
			if seeds > 0 and hasPlantableSpot() then
				local pRes = doPlant(sid)
				if pRes == "NEED_PNB" then startPnb() return true end
				return pRes == "WORKED"
			end
			return false
		end
		if C.plantFirst then
			if tryPlant() or tryHarvest() then return true end
		else
			if tryHarvest() or tryPlant() then return true end
		end

		-- 8. Ambil seed dari Drop XY kalau seed habis & masih ada spot kosong
		if seeds == 0 and hasPlantableSpot() and fetchSeeds() then return true end

		-- 9. Habiskan sisa block jadi seed lewat PNB
		if blocks > 0 and canStartPnb(false) then
			say(("[PNB] habiskan sisa %d block jadi seed"):format(blocks))
			startPnb()
			return true
		end

		-- 10. Sapu drop tersisa
		if C.autoCollectHarvest then
			local sx, sy = me()
			if sx and sweepCollectRadius(sx, sy, C.magnetRadius, true, 2) then return true end
		end

		-- 11. Tunggu pohon yang belum matang
		local wRes = doHarvest(sid, true)
		return wRes == "WAIT" or wRes == "WORKED"
	end

	while C.running do
		if step() then
			idle = 0
		else
			idle = idle + 1
			if idle >= 3 then
				say("[IDLE] tidak ada kerjaan, menunggu...")
				task.wait(1.5)
				idle = 0
			end
		end
		task.wait()
	end
end

-- ===== ANTI AFK =====
local antiAfkConn
local afkGen = 0
local function pokeAfk()
	pcall(function()
		local VU = game:GetService("VirtualUser")
		VU:CaptureController()
		VU:ClickButton2(Vector2.new(0, 0))
	end)
end
local function setAntiAfk(on)
	afkGen = afkGen + 1
	local gen = afkGen
	if antiAfkConn then
		pcall(function() antiAfkConn:Disconnect() end)
		antiAfkConn = nil
	end
	if not on then return end
	antiAfkConn = LP.Idled:Connect(pokeAfk)
	task.spawn(function()
		while afkGen == gen do
			task.wait(540)
			if afkGen ~= gen then break end
			pokeAfk()
		end
	end)
end

-- ===== UI SIDEBAR TAB + MODAL PNB 7x7 =====
local function buildUI()
	local okP, parent = pcall(function() return gethui and gethui() or game:GetService("CoreGui") end)
	if not okP or not parent then parent = LP:WaitForChild("PlayerGui") end
	gui = Instance.new("ScreenGui")
	gui.Name = "AF_UI"
	gui.ResetOnSpawn = false
	gui.Parent = parent

	local f = Instance.new("Frame", gui)
	f.Size, f.Position = UDim2.fromOffset(370, 305), UDim2.fromOffset(20, 60)
	f.BackgroundColor3, f.BorderSizePixel = Color3.fromRGB(22, 24, 30), 0
	Instance.new("UICorner", f).CornerRadius = UDim.new(0, 8)

	local header = Instance.new("Frame", f)
	header.Size = UDim2.new(1, 0, 0, 32)
	header.BackgroundColor3, header.BorderSizePixel = Color3.fromRGB(30, 33, 42), 0
	Instance.new("UICorner", header).CornerRadius = UDim.new(0, 8)

	local title = Instance.new("TextLabel", header)
	title.Size, title.Position = UDim2.new(1, -20, 1, 0), UDim2.fromOffset(10, 0)
	title.BackgroundTransparency = 1
	title.Text = "AutoFarm v1.6.1  |  World Map 100x60"
	title.TextColor3, title.Font, title.TextSize = Color3.fromRGB(235, 238, 245), Enum.Font.GothamBold, 13
	title.TextXAlignment = Enum.TextXAlignment.Left

	local drag, ds, sp
	header.InputBegan:Connect(function(i)
		if i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseButton1 then
			drag, ds, sp = true, i.Position, f.Position
			i.Changed:Connect(function() if i.UserInputState == Enum.UserInputState.End then drag = false end end)
		end
	end)
	uiConns[#uiConns + 1] = UIS.InputChanged:Connect(function(i)
		if drag and (i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseMovement) then
			local d = i.Position - ds
			f.Position = UDim2.new(sp.X.Scale, sp.X.Offset + d.X, sp.Y.Scale, sp.Y.Offset + d.Y)
		end
	end)

	local sidebar = Instance.new("Frame", f)
	sidebar.Position, sidebar.Size = UDim2.fromOffset(8, 40), UDim2.new(0, 88, 1, -48)
	sidebar.BackgroundColor3, sidebar.BorderSizePixel = Color3.fromRGB(28, 31, 39), 0
	Instance.new("UICorner", sidebar).CornerRadius = UDim.new(0, 6)

	local content = Instance.new("Frame", f)
	content.Position, content.Size = UDim2.fromOffset(104, 40), UDim2.new(1, -112, 1, -82)
	content.BackgroundTransparency = 1

	local st = Instance.new("TextLabel", f)
	st.Position, st.Size = UDim2.new(0, 104, 1, -36), UDim2.new(1, -112, 0, 28)
	st.BackgroundColor3, st.BorderSizePixel = Color3.fromRGB(30, 33, 42), 0
	st.TextColor3, st.Font, st.TextSize = Color3.fromRGB(185, 205, 225), Enum.Font.Gotham, 11
	st.Text, st.TextWrapped = loadedOnBoot and ("Config '" .. C.configName .. "' dimuat") or "Status: siap", true
	Instance.new("UICorner", st).CornerRadius = UDim.new(0, 6)
	setStatus = function(s) st.Text = s end

	local pages, tabBtns = {}, {}
	local function mkPage(name)
		local p = Instance.new("ScrollingFrame", content)
		p.Size, p.CanvasSize = UDim2.fromScale(1, 1), UDim2.fromScale(0, 0)
		p.AutomaticCanvasSize = Enum.AutomaticSize.Y
		p.ScrollBarThickness = 3
		p.BackgroundTransparency, p.BorderSizePixel = 1, 0
		p.Visible = false
		local layout = Instance.new("UIListLayout", p)
		layout.Padding = UDim.new(0, 6)
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		pages[name] = p
		return p
	end

	local function selectTab(name)
		for k, p in pairs(pages) do p.Visible = (k == name) end
		for k, b in pairs(tabBtns) do
			b.BackgroundColor3 = (k == name) and Color3.fromRGB(58, 105, 190) or Color3.fromRGB(38, 42, 52)
		end
	end

	local function mkTabBtn(name, y)
		local b = Instance.new("TextButton", sidebar)
		b.Position, b.Size = UDim2.fromOffset(6, y), UDim2.new(1, -12, 0, 26)
		b.BackgroundColor3, b.BorderSizePixel = Color3.fromRGB(38, 42, 52), 0
		b.TextColor3, b.Font, b.TextSize, b.Text = Color3.fromRGB(235, 235, 240), Enum.Font.GothamMedium, 12, name
		Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
		b.MouseButton1Click:Connect(function() selectTab(name) end)
		tabBtns[name] = b
		return b
	end

	local function mkInput(parentPage, labelText, defaultVal, placeholder, order)
		local row = Instance.new("Frame", parentPage)
		if order then row.LayoutOrder = order end
		row.Size = UDim2.new(1, -4, 0, 28)
		row.BackgroundColor3, row.BorderSizePixel = Color3.fromRGB(32, 35, 44), 0
		Instance.new("UICorner", row).CornerRadius = UDim.new(0, 6)

		local lbl = Instance.new("TextLabel", row)
		lbl.Size, lbl.Position = UDim2.new(0.56, -6, 1, 0), UDim2.fromOffset(8, 0)
		lbl.BackgroundTransparency, lbl.Text = 1, labelText
		lbl.TextColor3, lbl.Font, lbl.TextSize = Color3.fromRGB(205, 210, 220), Enum.Font.Gotham, 11
		lbl.TextXAlignment = Enum.TextXAlignment.Left

		local box = Instance.new("TextBox", row)
		box.Size, box.Position = UDim2.new(0.44, -6, 0, 20), UDim2.new(0.56, 2, 0, 4)
		box.BackgroundColor3, box.BorderSizePixel = Color3.fromRGB(45, 49, 60), 0
		box.TextColor3, box.Font, box.TextSize = Color3.fromRGB(240, 240, 245), Enum.Font.Gotham, 11
		box.Text, box.PlaceholderText = defaultVal, placeholder or ""
		Instance.new("UICorner", box).CornerRadius = UDim.new(0, 4)
		return box
	end

	local toggleRefreshers = {}
	local function mkToggle(parentPage, text, getState, onToggle, order)
		local b = Instance.new("TextButton", parentPage)
		if order then b.LayoutOrder = order end
		b.Size = UDim2.new(1, -4, 0, 28)
		b.BorderSizePixel = 0
		b.TextColor3, b.Font, b.TextSize = Color3.fromRGB(240, 240, 245), Enum.Font.GothamMedium, 11
		Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
		local function refresh()
			local stVal = getState()
			b.Text = text .. ": " .. (stVal and "ON" or "OFF")
			b.BackgroundColor3 = stVal and Color3.fromRGB(46, 125, 85) or Color3.fromRGB(130, 52, 52)
		end
		refresh()
		b.MouseButton1Click:Connect(function()
			local nextVal = not getState()
			onToggle(nextVal)
			refresh()
			triggerAutoSave()
		end)
		toggleRefreshers[#toggleRefreshers + 1] = refresh
		return b, refresh
	end

	local function mkPosRow(parentPage, order, getXY, setXY, labelDefault, labelFmt)
		local wrap = Instance.new("Frame", parentPage)
		wrap.LayoutOrder = order
		wrap.Size = UDim2.new(1, -4, 0, 28)
		wrap.BackgroundTransparency = 1

		local mainBtn = Instance.new("TextButton", wrap)
		mainBtn.Size = UDim2.new(1, -30, 1, 0)
		mainBtn.BackgroundColor3, mainBtn.BorderSizePixel = Color3.fromRGB(48, 54, 68), 0
		mainBtn.TextColor3, mainBtn.Font, mainBtn.TextSize = Color3.fromRGB(235, 235, 240), Enum.Font.GothamMedium, 11
		Instance.new("UICorner", mainBtn).CornerRadius = UDim.new(0, 6)

		local clrBtn = Instance.new("TextButton", wrap)
		clrBtn.Size, clrBtn.Position = UDim2.fromOffset(26, 28), UDim2.new(1, -26, 0, 0)
		clrBtn.BackgroundColor3, clrBtn.BorderSizePixel = Color3.fromRGB(115, 48, 48), 0
		clrBtn.Text, clrBtn.TextColor3, clrBtn.Font, clrBtn.TextSize = "X", Color3.fromRGB(245, 245, 245), Enum.Font.GothamBold, 11
		Instance.new("UICorner", clrBtn).CornerRadius = UDim.new(0, 6)

		local function refreshPos()
			local xy = getXY()
			if xy then
				mainBtn.Text = (labelFmt):format(xy[1], xy[2])
			else
				mainBtn.Text = labelDefault
			end
		end
		refreshPos()

		mainBtn.MouseButton1Click:Connect(function()
			local x, y = me()
			if x then
				setXY({ x, y })
				refreshPos()
				triggerAutoSave()
				say((labelFmt):format(x, y))
			else
				say("posisi tidak terbaca")
			end
		end)

		clrBtn.MouseButton1Click:Connect(function()
			setXY(nil)
			refreshPos()
			triggerAutoSave()
			say("koordinat di-reset")
		end)

		return mainBtn, refreshPos
	end

	local pFarm = mkPage("Farm")
	local pOpsi = mkPage("Opsi")
	local pDelay = mkPage("Delay")
	local pWl = mkPage("WL")
	local pConfig = mkPage("Config")

	mkTabBtn("Farm", 8)
	mkTabBtn("Opsi", 40)
	mkTabBtn("Delay", 72)
	mkTabBtn("WL", 104)
	mkTabBtn("Config", 136)

	-- ===== MODAL UI GRID 7x7 UNTUK PNB =====
	local pnbSelected = {}
	local function rebuildPnbSelectedFromConfig()
		pnbSelected = {}
		for _, off in ipairs(C.pnbOffsets or {}) do
			pnbSelected[off[1] .. ":" .. off[2]] = true
		end
	end
	rebuildPnbSelectedFromConfig()

	local bPnbGrid = Instance.new("TextButton", pFarm)
	local cellBtns = {}

	local function syncPnbOffsets(skipSave)
		local list = {}
		for key, active in pairs(pnbSelected) do
			if active then
				local dxStr, dyStr = key:match("^([^:]+):([^:]+)$")
				local dx, dy = tonumber(dxStr), tonumber(dyStr)
				if dx and dy and not (dx == 0 and dy == 0) then
					list[#list + 1] = { dx, dy }
				end
			end
		end
		table.sort(list, function(a, b)
			local da = math.abs(a[1]) + math.abs(a[2])
			local db = math.abs(b[1]) + math.abs(b[2])
			if da ~= db then return da < db end
			if a[2] ~= b[2] then return a[2] > b[2] end
			return a[1] < b[1]
		end)
		C.pnbOffsets = list
		bPnbGrid.Text = ("Atur Pos PNB (7x7): %d tile"):format(#list)
		for key, btn in pairs(cellBtns) do
			btn.BackgroundColor3 = pnbSelected[key] and Color3.fromRGB(46, 145, 90) or Color3.fromRGB(38, 42, 52)
		end
		if not skipSave then
			triggerAutoSave()
		end
	end

	local modalOverlay = Instance.new("TextButton", gui)
	modalOverlay.Name = "PNB_ModalOverlay"
	modalOverlay.Size = UDim2.fromScale(1, 1)
	modalOverlay.BackgroundColor3 = Color3.new(0, 0, 0)
	modalOverlay.BackgroundTransparency = 0.45
	modalOverlay.BorderSizePixel = 0
	modalOverlay.Text = ""
	modalOverlay.AutoButtonColor = false
	modalOverlay.Visible = false
	modalOverlay.ZIndex = 50

	local modalCard = Instance.new("Frame", modalOverlay)
	modalCard.Size = UDim2.fromOffset(270, 316)
	modalCard.AnchorPoint = Vector2.new(0.5, 0.5)
	modalCard.Position = UDim2.fromScale(0.5, 0.5)
	modalCard.BackgroundColor3 = Color3.fromRGB(24, 27, 34)
	modalCard.BorderSizePixel = 0
	modalCard.ZIndex = 51
	Instance.new("UICorner", modalCard).CornerRadius = UDim.new(0, 10)

	local mStroke = Instance.new("UIStroke", modalCard)
	mStroke.Color = Color3.fromRGB(58, 105, 190)
	mStroke.Thickness = 1.5

	local mHeader = Instance.new("Frame", modalCard)
	mHeader.Size = UDim2.new(1, 0, 0, 30)
	mHeader.BackgroundColor3 = Color3.fromRGB(32, 36, 46)
	mHeader.BorderSizePixel = 0
	mHeader.ZIndex = 52
	Instance.new("UICorner", mHeader).CornerRadius = UDim.new(0, 10)

	local mTitle = Instance.new("TextLabel", mHeader)
	mTitle.Size, mTitle.Position = UDim2.new(1, -38, 1, 0), UDim2.fromOffset(10, 0)
	mTitle.BackgroundTransparency = 1
	mTitle.Text = "PNB Break Pos Grid (7x7)"
	mTitle.TextColor3, mTitle.Font, mTitle.TextSize = Color3.fromRGB(235, 240, 248), Enum.Font.GothamBold, 12
	mTitle.TextXAlignment = Enum.TextXAlignment.Left
	mTitle.ZIndex = 53

	local mClose = Instance.new("TextButton", mHeader)
	mClose.Size, mClose.Position = UDim2.fromOffset(24, 22), UDim2.new(1, -28, 0, 4)
	mClose.BackgroundColor3, mClose.BorderSizePixel = Color3.fromRGB(165, 55, 55), 0
	mClose.Text, mClose.TextColor3, mClose.Font, mClose.TextSize = "X", Color3.new(1, 1, 1), Enum.Font.GothamBold, 11
	mClose.ZIndex = 53
	Instance.new("UICorner", mClose).CornerRadius = UDim.new(0, 5)
	mClose.MouseButton1Click:Connect(function() modalOverlay.Visible = false end)

	local cellSize, gap = 31, 3
	local gridStartX = math.floor((270 - (7 * cellSize + 6 * gap)) / 2)
	local gridStartY = 36

	local function fmtOff(n)
		if n > 0 then return "+" .. tostring(n) end
		return tostring(n)
	end

	for row = 0, 6 do
		local dy = 3 - row
		for col = 0, 6 do
			local dx = col - 3
			local cell = Instance.new("TextButton", modalCard)
			cell.Size = UDim2.fromOffset(cellSize, cellSize)
			cell.Position = UDim2.fromOffset(gridStartX + col * (cellSize + gap), gridStartY + row * (cellSize + gap))
			cell.BorderSizePixel = 0
			cell.ZIndex = 52
			Instance.new("UICorner", cell).CornerRadius = UDim.new(0, 5)

			if dx == 0 and dy == 0 then
				cell.BackgroundColor3 = Color3.fromRGB(58, 105, 190)
				cell.Text = "YOU"
				cell.TextColor3 = Color3.fromRGB(255, 255, 255)
				cell.Font = Enum.Font.GothamBold
				cell.TextSize = 10
				cell.AutoButtonColor = false
			else
				local key = dx .. ":" .. dy
				cell.Text = fmtOff(dx) .. "," .. fmtOff(dy)
				cell.TextColor3 = Color3.fromRGB(225, 230, 240)
				cell.Font = Enum.Font.GothamMedium
				cell.TextSize = 8
				cellBtns[key] = cell
				cell.MouseButton1Click:Connect(function()
					pnbSelected[key] = not pnbSelected[key]
					syncPnbOffsets(false)
				end)
			end
		end
	end

	local btnY = gridStartY + 7 * cellSize + 6 * gap + 8
	local bResetGrid = Instance.new("TextButton", modalCard)
	bResetGrid.Size, bResetGrid.Position = UDim2.fromOffset(74, 28), UDim2.fromOffset(gridStartX, btnY)
	bResetGrid.BackgroundColor3, bResetGrid.BorderSizePixel = Color3.fromRGB(48, 54, 68), 0
	bResetGrid.Text, bResetGrid.TextColor3, bResetGrid.Font, bResetGrid.TextSize = "Reset", Color3.fromRGB(235, 235, 240), Enum.Font.GothamMedium, 11
	bResetGrid.ZIndex = 52
	Instance.new("UICorner", bResetGrid).CornerRadius = UDim.new(0, 6)
	bResetGrid.MouseButton1Click:Connect(function()
		pnbSelected = { ["-1:0"] = true, ["1:0"] = true }
		syncPnbOffsets(false)
	end)

	local bClearGrid = Instance.new("TextButton", modalCard)
	bClearGrid.Size, bClearGrid.Position = UDim2.fromOffset(74, 28), UDim2.fromOffset(gridStartX + 80, btnY)
	bClearGrid.BackgroundColor3, bClearGrid.BorderSizePixel = Color3.fromRGB(130, 52, 52), 0
	bClearGrid.Text, bClearGrid.TextColor3, bClearGrid.Font, bClearGrid.TextSize = "Clear", Color3.fromRGB(240, 240, 245), Enum.Font.GothamMedium, 11
	bClearGrid.ZIndex = 52
	Instance.new("UICorner", bClearGrid).CornerRadius = UDim.new(0, 6)
	bClearGrid.MouseButton1Click:Connect(function()
		pnbSelected = {}
		syncPnbOffsets(false)
	end)

	local bDoneGrid = Instance.new("TextButton", modalCard)
	bDoneGrid.Size, bDoneGrid.Position = UDim2.fromOffset(75, 28), UDim2.fromOffset(gridStartX + 160, btnY)
	bDoneGrid.BackgroundColor3, bDoneGrid.BorderSizePixel = Color3.fromRGB(46, 130, 85), 0
	bDoneGrid.Text, bDoneGrid.TextColor3, bDoneGrid.Font, bDoneGrid.TextSize = "Selesai", Color3.fromRGB(255, 255, 255), Enum.Font.GothamBold, 11
	bDoneGrid.ZIndex = 52
	Instance.new("UICorner", bDoneGrid).CornerRadius = UDim.new(0, 6)
	bDoneGrid.MouseButton1Click:Connect(function()
		modalOverlay.Visible = false
	end)

	-- ===== TAB FARM =====
	local bBlock = mkInput(pFarm, "Item ID", tostring(C.blockId or 2), "block / bg", 1)
	local bSeed = mkInput(pFarm, "Seed ID", C.seedId and tostring(C.seedId) or "", "auto", 2)
	local bLimit = mkInput(pFarm, "Limit PNB", C.pnbLimit and tostring(C.pnbLimit) or "", "habis", 3)

	bPnbGrid.LayoutOrder = 10
	bPnbGrid.Size = UDim2.new(1, -4, 0, 28)
	bPnbGrid.BackgroundColor3, bPnbGrid.BorderSizePixel = Color3.fromRGB(58, 105, 190), 0
	bPnbGrid.TextColor3, bPnbGrid.Font, bPnbGrid.TextSize = Color3.fromRGB(245, 248, 255), Enum.Font.GothamBold, 11
	Instance.new("UICorner", bPnbGrid).CornerRadius = UDim.new(0, 6)
	bPnbGrid.MouseButton1Click:Connect(function()
		modalOverlay.Visible = true
	end)
	syncPnbOffsets(true)

	local _, refreshBreakPos = mkPosRow(
		pFarm,
		11,
		function() return C.breakXY end,
		function(xy)
			C.breakXY = xy
			bad, pnbCooldownUntil = {}, 0
		end,
		"Set Break XY = Posisi Sekarang",
		"Break XY (%d, %d)"
	)

	local _, refreshDropPos = mkPosRow(
		pFarm,
		12,
		function() return C.dropXY end,
		function(xy) C.dropXY = xy warnDropSpots() end,
		"Set Drop XY = Posisi Sekarang",
		"Drop XY (%d, %d)"
	)

	local bScan = Instance.new("TextButton", pFarm)
	bScan.LayoutOrder = 13
	bScan.Size = UDim2.new(1, -4, 0, 28)
	bScan.BackgroundColor3, bScan.BorderSizePixel = Color3.fromRGB(42, 82, 118), 0
	bScan.TextColor3, bScan.Font, bScan.TextSize = Color3.fromRGB(235, 242, 250), Enum.Font.GothamMedium, 11
	bScan.Text = ("Scan World (%dx%d)"):format(W.Width, W.Height)
	Instance.new("UICorner", bScan).CornerRadius = UDim.new(0, 6)
	bScan.MouseButton1Click:Connect(function()
		bad = {}
		local nav = scanWorld(nil, nil, true)
		say(("[SCAN] %dx%d: %d/%d tile terjangkau"):format(W.Width, W.Height, nav.reachCount, nav.standCount))
	end)

	-- ===== TAB OPSI =====
	mkToggle(pOpsi, "Auto Collect PNB", function() return C.autoCollectPnb end, function(v) C.autoCollectPnb = v end, 1)
	mkToggle(pOpsi, "Auto Collect Harvest", function() return C.autoCollectHarvest end, function(v) C.autoCollectHarvest = v end, 2)
	mkToggle(pOpsi, "Auto PNB saat Penuh", function() return C.pnbWhenFull end, function(v) C.pnbWhenFull = v end, 3)
	mkToggle(pOpsi, "Break Item World", function() return C.breakWorld end, function(v) C.breakWorld = v end, 4)
	mkToggle(pOpsi, "Cek World Lock", function() return not C.skipLock end, function(v) C.skipLock = not v end, 5)
	mkToggle(pOpsi, "Anti AFK (kick 20 menit)", function() return C.antiAfk end, function(v) C.antiAfk = v setAntiAfk(v) end, 6)
	mkToggle(pOpsi, "Tanam dulu sebelum Panen", function() return C.plantFirst end, function(v) C.plantFirst = v end, 7)

	-- ===== TAB DELAY =====
	local dPnbTrig = mkInput(pDelay, "PNB Trigger (item)", tostring(C.pnbTrigger), "180", 1)
	local dMagRad = mkInput(pDelay, "Sweep Radius Harvest", tostring(C.magnetRadius), "8", 2)
	local dPunch = mkInput(pDelay, "Punch Delay (s)", tostring(C.delays.punch), "0.2", 3)
	local dPlace = mkInput(pDelay, "Place Delay (s)", tostring(C.delays.place), "0.3", 4)
	local dCollect = mkInput(pDelay, "Collect Wait (s)", tostring(C.delays.collectWait), "0.2", 5)
	local dDrop = mkInput(pDelay, "Drop Delay (s)", tostring(C.delays.drop), "1.0", 6)
	local dFetch = mkInput(pDelay, "Fetch Delay (s)", tostring(C.delays.fetch), "1.5", 7)
	local dBuyWl = mkInput(pDelay, "Buy WL Delay (s)", tostring(C.delays.buyWl), "2.0", 8)

	-- ===== TAB WL =====
	mkToggle(pWl, "Auto Buy WL", function() return C.autoBuyWl end, function(v) C.autoBuyWl = v end, 1)
	local wMinGems = mkInput(pWl, "Min Gems Buy WL", tostring(C.wlMinGems), "2000", 2)
	mkToggle(pWl, "Auto Drop WL", function() return C.autoDropWl end, function(v) C.autoDropWl = v end, 3)
	local wMinDrop = mkInput(pWl, "Min Drop WL", tostring(C.wlMinDrop), "10", 4)
	local wItemId = mkInput(pWl, "WL Item ID (opsional)", C.wlItemId and tostring(C.wlItemId) or "", "auto", 5)

	local _, refreshWlDropPos = mkPosRow(
		pWl,
		6,
		function() return C.wlDropXY end,
		function(xy) C.wlDropXY = xy warnDropSpots() end,
		"Set Drop WL XY = Posisi Sekarang",
		"Drop WL XY (%d, %d)"
	)

	local bBuyWlNow = Instance.new("TextButton", pWl)
	bBuyWlNow.LayoutOrder = 7
	bBuyWlNow.Size = UDim2.new(1, -4, 0, 28)
	bBuyWlNow.BackgroundColor3, bBuyWlNow.BorderSizePixel = Color3.fromRGB(58, 105, 190), 0
	bBuyWlNow.TextColor3, bBuyWlNow.Font, bBuyWlNow.TextSize = Color3.fromRGB(245, 248, 255), Enum.Font.GothamBold, 11
	bBuyWlNow.Text = "Beli 1 WL Sekarang"
	Instance.new("UICorner", bBuyWlNow).CornerRadius = UDim.new(0, 6)
	bBuyWlNow.MouseButton1Click:Connect(function()
		buyOneWl(true)
	end)

	-- ===== SYNC INPUTS & AUTO SAVE =====
	local function applyAllInputs(skipSave)
		C.blockId = tonumber(bBlock.Text) or 2
		C.seedId = tonumber(bSeed.Text)
		C.pnbLimit = tonumber(bLimit.Text)
		C.pnbTrigger = math.clamp(math.floor(tonumber(dPnbTrig.Text) or 180), 1, STACK)
		C.magnetRadius = math.max(1, tonumber(dMagRad.Text) or 8)
		C.delays.punch = math.max(0.05, tonumber(dPunch.Text) or 0.2)
		C.delays.place = math.max(0.05, tonumber(dPlace.Text) or 0.3)
		C.delays.collectWait = math.max(0.05, tonumber(dCollect.Text) or 0.2)
		C.delays.drop = math.max(0.1, tonumber(dDrop.Text) or 1.0)
		C.delays.fetch = math.max(0.1, tonumber(dFetch.Text) or 1.5)
		C.delays.buyWl = math.max(0.2, tonumber(dBuyWl.Text) or 2.0)
		C.wlMinGems = math.max(0, math.floor(tonumber(wMinGems.Text) or 2000))
		C.wlMinDrop = math.clamp(math.floor(tonumber(wMinDrop.Text) or 10), 1, STACK)
		C.wlItemId = tonumber(wItemId.Text)
		if not skipSave then
			triggerAutoSave()
		end
	end

	for _, box in ipairs({
		bBlock, bSeed, bLimit,
		dPnbTrig, dMagRad, dPunch, dPlace, dCollect, dDrop, dFetch, dBuyWl,
		wMinGems, wMinDrop, wItemId
	}) do
		box.FocusLost:Connect(function()
			applyAllInputs(false)
		end)
	end

	-- ===== TAB CONFIG =====
	mkToggle(pConfig, "Auto Save Config", function() return C.autoSave end, function(v)
		C.autoSave = v
		if v then saveConfig(false) end
	end, 1)

	mkToggle(pConfig, "Auto Load saat Execute", function() return C.autoLoad end, function(v)
		C.autoLoad = v
		saveMeta()
	end, 2)

	local cNameBox = mkInput(pConfig, "Nama Profile", C.configName, "default", 3)
	cNameBox.FocusLost:Connect(function()
		C.configName = sanitizeProfileName(cNameBox.Text)
		cNameBox.Text = C.configName
		saveMeta()
		triggerAutoSave()
	end)

	local function refreshAllUI()
		bBlock.Text = tostring(C.blockId or 2)
		bSeed.Text = C.seedId and tostring(C.seedId) or ""
		bLimit.Text = C.pnbLimit and tostring(C.pnbLimit) or ""
		dPnbTrig.Text = tostring(C.pnbTrigger)
		dMagRad.Text = tostring(C.magnetRadius)
		dPunch.Text = tostring(C.delays.punch)
		dPlace.Text = tostring(C.delays.place)
		dCollect.Text = tostring(C.delays.collectWait)
		dDrop.Text = tostring(C.delays.drop)
		dFetch.Text = tostring(C.delays.fetch)
		dBuyWl.Text = tostring(C.delays.buyWl)
		wMinGems.Text = tostring(C.wlMinGems)
		wMinDrop.Text = tostring(C.wlMinDrop)
		wItemId.Text = C.wlItemId and tostring(C.wlItemId) or ""
		cNameBox.Text = sanitizeProfileName(C.configName)

		rebuildPnbSelectedFromConfig()
		syncPnbOffsets(true)
		refreshBreakPos()
		refreshDropPos()
		refreshWlDropPos()

		for _, rf in ipairs(toggleRefreshers) do
			rf()
		end
		setAntiAfk(C.antiAfk)
	end

	local bSaveCfg = Instance.new("TextButton", pConfig)
	bSaveCfg.LayoutOrder = 4
	bSaveCfg.Size = UDim2.new(1, -4, 0, 28)
	bSaveCfg.BackgroundColor3, bSaveCfg.BorderSizePixel = Color3.fromRGB(46, 130, 85), 0
	bSaveCfg.TextColor3, bSaveCfg.Font, bSaveCfg.TextSize = Color3.fromRGB(245, 248, 255), Enum.Font.GothamBold, 11
	bSaveCfg.Text = "Save Config Sekarang"
	Instance.new("UICorner", bSaveCfg).CornerRadius = UDim.new(0, 6)
	bSaveCfg.MouseButton1Click:Connect(function()
		C.configName = sanitizeProfileName(cNameBox.Text)
		cNameBox.Text = C.configName
		applyAllInputs(true)
		saveConfig(false)
	end)

	local bLoadCfg = Instance.new("TextButton", pConfig)
	bLoadCfg.LayoutOrder = 5
	bLoadCfg.Size = UDim2.new(1, -4, 0, 28)
	bLoadCfg.BackgroundColor3, bLoadCfg.BorderSizePixel = Color3.fromRGB(58, 105, 190), 0
	bLoadCfg.TextColor3, bLoadCfg.Font, bLoadCfg.TextSize = Color3.fromRGB(245, 248, 255), Enum.Font.GothamBold, 11
	bLoadCfg.Text = "Load Config Sekarang"
	Instance.new("UICorner", bLoadCfg).CornerRadius = UDim.new(0, 6)
	bLoadCfg.MouseButton1Click:Connect(function()
		local target = sanitizeProfileName(cNameBox.Text)
		if loadConfig(target, false) then
			refreshAllUI()
		end
	end)

	local bResetCfg = Instance.new("TextButton", pConfig)
	bResetCfg.LayoutOrder = 6
	bResetCfg.Size = UDim2.new(1, -4, 0, 28)
	bResetCfg.BackgroundColor3, bResetCfg.BorderSizePixel = Color3.fromRGB(130, 52, 52), 0
	bResetCfg.TextColor3, bResetCfg.Font, bResetCfg.TextSize = Color3.fromRGB(245, 245, 245), Enum.Font.GothamMedium, 11
	bResetCfg.Text = "Reset Config ke Default"
	Instance.new("UICorner", bResetCfg).CornerRadius = UDim.new(0, 6)
	bResetCfg.MouseButton1Click:Connect(function()
		local keepRunning = C.running
		local keepName = sanitizeProfileName(cNameBox.Text)
		local keepAutoSave = C.autoSave
		local keepAutoLoad = C.autoLoad
		local def = makeDefaultConfig()
		for k, v in pairs(def) do
			C[k] = v
		end
		C.running = keepRunning
		C.configName = keepName
		C.autoSave = keepAutoSave
		C.autoLoad = keepAutoLoad
		refreshAllUI()
		triggerAutoSave()
		say(("[CFG] reset default (%s)"):format(keepName))
	end)

	-- ===== TOMBOL START / STOP =====
	local bGo = Instance.new("TextButton", sidebar)
	bGo.Position, bGo.Size = UDim2.new(0, 6, 1, -36), UDim2.new(1, -12, 0, 30)
	bGo.BackgroundColor3, bGo.BorderSizePixel = Color3.fromRGB(46, 130, 85), 0
	bGo.TextColor3, bGo.Font, bGo.TextSize, bGo.Text = Color3.fromRGB(255, 255, 255), Enum.Font.GothamBold, 12, "START"
	Instance.new("UICorner", bGo).CornerRadius = UDim.new(0, 6)

	bGo.MouseButton1Click:Connect(function()
		if C.running then
			C.running = false
			ctl.dir, ctl.held, ctl.active = 0, false, false
			bGo.Text = "START"
			bGo.BackgroundColor3 = Color3.fromRGB(46, 130, 85)
			say("berhenti")
			return
		end
		applyAllInputs(false)
		gridCal = nil
		pnbHome, pnbCooldownUntil, selSeed = nil, 0, nil
		holdSeeds, dropCooldownUntil, lastFetch = false, 0, 0
		wlDropCooldownUntil, nextBuyWlAt = 0, 0
		wlWarned, wlBuyFailStreak, wlScanFailUntil = {}, 0, 0
		harvestRow, harvestDir, edgeFail = nil, nil, {}
		bad, badPile, layerCache = {}, {}, {}
		local x, y = me()
		if not x then say("posisi tidak terbaca") return end
		local okA, why = hasAccess()
		if not okA and not C.skipLock then say("berhenti: " .. why) return end
		local nav = scanWorld(x, y, true)
		C.running = true
		bGo.Text = "STOP"
		bGo.BackgroundColor3 = Color3.fromRGB(165, 55, 55)
		say(("scan %dx%d: %d/%d tile | %s"):format(W.Width, W.Height, nav.reachCount, nav.standCount, why))
		task.spawn(function()
			local ok, err = pcall(mainLoop)
			if not ok then say("error: " .. tostring(err)) end
			C.running = false
			ctl.dir, ctl.held, ctl.active = 0, false, false
			bGo.Text = "START"
			bGo.BackgroundColor3 = Color3.fromRGB(46, 130, 85)
		end)
	end)

	selectTab("Farm")
end

if getgenv then
	getgenv().AF_STOP = function()
		C.running, ctl.active = false, false
		ctl.dir, ctl.held = 0, false
		if collectConn then pcall(function() collectConn:Disconnect() end) end
		pcall(setAntiAfk, false)
		for _, cn in ipairs(uiConns) do pcall(function() cn:Disconnect() end) end
		if hook.owner then pcall(debug.setupvalue, hook.owner, hook.idx, hook.orig) end
		if gui then gui:Destroy() end
	end
end
buildUI()
setAntiAfk(C.antiAfk)