--!strict

export type CompensatedEntity = Player | BasePart | Model
export type Matrix = {[BasePart]: CFrame}
export type SnapMeta = {ref: Vector3?, head: Vector3?, radiusSq: number} -- per-snapshot reference/head + conservative bounding-sphere radius squared

export type HitResult = {
	Part: BasePart,
	Instance: CompensatedEntity,
	Position: Vector3,
	Distance: number,
	matrix: Matrix,
}

-- a set of entities to skip during a trace
export type IgnoreSet = {[CompensatedEntity]: boolean}

export type ResolveOptions = {
	ignore: IgnoreSet?,          -- extra entities to skip (the shooter is always skipped)
	skipLOS: boolean?,           -- skip the world line-of-sight check
	range: number?,              -- override module.max_range for this shot
	originTolerance: number?,    -- override module.origin_tolerance for this shot (e.g. third-person cameras)
}

export type ConfigureOptions = {
	tickrate: number?,        -- snapshots per second; set via Configure before the first Run()
	historySeconds: number?,  -- seconds of history to keep; sets max_time and max_ticks together
}

export type ResolveResult = {
	hit: HitResult?,        -- nil if nothing was hit or the hit was rejected
	tick: number,           -- the tick the world was rewound to
	originAdjusted: boolean,-- true if the client origin was snapped to the shooter's position
	rejectedByLOS: boolean, -- true if a hit existed but world geometry blocked it
	invalidShooter: boolean,-- true if the shooter had no living character, so the shot was refused
}

local math_min, math_max, math_abs, math_sqrt = math.min, math.max, math.abs, math.sqrt

-- forward-declared so it is a module-local (not a global) yet visible everywhere below
local warnf: (string, ...any) -> ()

local Debris = game:GetService("Debris")
local Players = game:GetService("Players")
local Workspace = workspace

local DEBUG_TRANSPARENCY = 0.9
local DEBUG_COLOR = Color3.new(1, 1, 1)

local Utils = {
	tickrate = 64,
}; do
	Utils.toTicks = function(time: number): number
		return math.floor(time * Utils.tickrate + 0.5)
	end

	Utils.toTime = function(tick: number): number
		return tick / Utils.tickrate
	end

	Utils.getTickcount = function(): number
		return Utils.toTicks(workspace:GetServerTimeNow())
	end

	local EPS = 1e-9

	-- Slab test per axis. A (near-)parallel axis is handled without
	-- division: multiplying by inf used to produce NaN (`0 * inf`) when
	-- the origin sat exactly on a face plane, missing grazing hits.
	local function slab(pos: number, dir: number, half: number): (number, number, boolean)
		if math_abs(dir) <= EPS then
			if pos < -half or pos > half then
				return 0, 0, false
			end
			return -math.huge, math.huge, true
		end
		local inv = 1 / dir
		local t1 = (-half - pos) * inv
		local t2 = (half - pos) * inv
		return math_min(t1, t2), math_max(t1, t2), true
	end

	Utils.IntersectRayWithOBB = function(rayOrigin: Vector3, rayDir: Vector3, partCFrame: CFrame, partSize: Vector3): (boolean, number?)
		local lp = partCFrame:PointToObjectSpace(rayOrigin)
		local ld = partCFrame:VectorToObjectSpace(rayDir)
		local hx, hy, hz = partSize.X * 0.5, partSize.Y * 0.5, partSize.Z * 0.5

local minX, maxX, okX = slab(lp.X, ld.X, hx)
	if not okX then
		return false, nil
	end
	local minY, maxY, okY = slab(lp.Y, ld.Y, hy)
	if not okY then
		return false, nil
	end
	local minZ, maxZ, okZ = slab(lp.Z, ld.Z, hz)
	if not okZ then
		return false, nil
	end

	local tMin = math_max(minX, minY, minZ, 0)
	local tMax = math_min(maxX, maxY, maxZ)

	return tMin <= tMax, tMin
end

	warnf = function(s: string, ...: any)
		return warn(string.format(s, ...))
	end
end

local module = {
	history = {} :: {[number]: {[CompensatedEntity]: Matrix}},
	stamps = {} :: {[number]: number},  -- exact (fractional) tick each snapshot was taken at
	snapMeta = {} :: {[number]: {[CompensatedEntity]: SnapMeta}}, -- per-tick ref/head/bounding-sphere metadata, set in Backtrack
	breaks = {} :: {[number]: IgnoreSet}, -- entities that teleported right before a snapshot
	pingSmooth = {} :: {[Player]: number}, -- exponential moving average of GetNetworkPing, sampled in Run()
	partCache = {} :: {[Instance]: {BasePart}}, -- descendant BaseParts per tracked root, rebuilt on change
	partCacheConns = {} :: {[Instance]: {RBXScriptConnection}}, -- cache invalidation subscriptions per root
	partInfo = {} :: {[Instance]: {hrp: BasePart?, head: BasePart?, first: BasePart?, maxHalfDiagSq: number}}, -- ref/head part identities + largest half-diagonal squared per root, rebuilt with partCache
	list = {},
	tickrate = 64, -- mirrored into Utils.tickrate on every Run(); prefer Configure()
	max_time = 0.5,
	max_ticks = Utils.toTicks(0.5),
	teleported_distance = 64,

	-- optional predicate consulted for every recorded part (on top of
	-- CanQuery): return false to keep parts (accessories, held tools, ...)
	-- out of the hitboxes. Set before use; nil means record everything queryable.
	partFilter = nil :: ((BasePart) -> boolean)?,

	-- safe-resolve layer config (see module.Resolve)
	max_range = 1000,        -- studs; hard cap on trace distance
	interp_delay = 0.1,      -- seconds; client interpolation delay added to ping when rewinding
	origin_tolerance = 12,   -- studs; max allowed gap between client origin and the shooter's rewound position
}

-- Player list + raycast filter/params caches. syncPlayers() polls
-- Players:GetPlayers() (once per Run, as before) but keeps its own copy, so
-- per-shot LOS checks only rebuild their exclude filters when the player
-- set or a character actually changed. The RaycastParams objects are created
-- once and reused; per-call extras (the shooter, an ignore set) are appended
-- to the cached filter arrays for the duration of the raycast only.
local trackedPlayers: {Player} = {}
local connectedPlayers: {[Player]: boolean} = setmetatable({} :: {[Player]: boolean}, { __mode = "k" }) -- weak keys: departed players must not be retained
local playersFilterDirty = true

local function syncPlayers(): {Player}
	local players = Players:GetPlayers()
	local changed = #players ~= #trackedPlayers
	if not changed then
		for i = 1, #players do
			if players[i] ~= trackedPlayers[i] then
				changed = true
				break
			end
		end
	end
	if changed then
		for i = 1, #trackedPlayers do
			trackedPlayers[i] = nil
		end
		for i = 1, #players do
			trackedPlayers[i] = players[i]
		end
		playersFilterDirty = true
		for _, player in ipairs(trackedPlayers) do
			if not connectedPlayers[player] then
				connectedPlayers[player] = true
				-- A respawn keeps the same Player object, so player-list
				-- polling alone would miss the character swap.
				if player.CharacterAdded then
					player.CharacterAdded:Connect(function()
						playersFilterDirty = true
					end)
				end
			end
		end
	end
	return trackedPlayers
end

local blockedParams = RaycastParams.new()
blockedParams.FilterType = Enum.RaycastFilterType.Exclude
blockedParams.IgnoreWater = true
local reachParams = RaycastParams.new()
reachParams.FilterType = Enum.RaycastFilterType.Exclude
reachParams.IgnoreWater = true

local blockedFilter: {Instance} = {}
local reachFilter: {Instance} = {}

local function ensureFilters()
	local players = syncPlayers()
	if not playersFilterDirty then
		return
	end
	playersFilterDirty = false

	for i = 1, #blockedFilter do
		blockedFilter[i] = nil
	end
	for i = 1, #reachFilter do
		reachFilter[i] = nil
	end

	local effects = Workspace:FindFirstChild("Effects")
	for _, player in ipairs(players) do
		local char = player.Character
		if char then
			blockedFilter[#blockedFilter + 1] = char
			reachFilter[#reachFilter + 1] = char
		end
	end
	for obj in pairs(module.list) do
		blockedFilter[#blockedFilter + 1] = obj :: Instance
	end
	if effects then
		blockedFilter[#blockedFilter + 1] = effects
		reachFilter[#reachFilter + 1] = effects
	end
end

if Workspace.ChildAdded then
	Workspace.ChildAdded:Connect(function(child)
		if child.Name == "Effects" then
			playersFilterDirty = true
		end
	end)
end

-- One-call setup for values that must stay in sync. Call before the first Run():
-- changing tickrate later would reinterpret the stamps already recorded.
module.Configure = function(opts: ConfigureOptions?)
	opts = opts or {}
	if opts.tickrate and opts.tickrate == opts.tickrate and math.abs(opts.tickrate) < math.huge then
		module.tickrate = math.clamp(opts.tickrate, 8, 240)
		Utils.tickrate = module.tickrate
	end
	if opts.historySeconds and opts.historySeconds == opts.historySeconds and math.abs(opts.historySeconds) < math.huge then
		module.max_time = math.clamp(opts.historySeconds, 0.1, 2)
		module.max_ticks = Utils.toTicks(module.max_time)
	end
end

-- Descendant BaseParts of a tracked root (character / entity), cached so
-- Run() does not rescan every descendant every step. CanQuery / partFilter
-- are still evaluated at record time from this list. DescendantAdded /
-- DescendantRemoving drop the entry; AncestryChanged to nil also tears
-- down the subscriptions. Where signals are unavailable the cache is used
-- as-is until InvalidatePartCache is called.
local function getCachedParts(root: Instance): {BasePart}
	local cached = module.partCache[root]
	if cached then
		return cached
	end

	if not module.partCacheConns[root] then
		local conns: {RBXScriptConnection} = {}
		module.partCacheConns[root] = conns

		local function invalidate()
			module.partCache[root] = nil
			if module.partInfo then
				module.partInfo[root] = nil
			end
		end

		if root.DescendantAdded then
			table.insert(conns, root.DescendantAdded:Connect(invalidate))
		end
		if root.DescendantRemoving then
			table.insert(conns, root.DescendantRemoving:Connect(invalidate))
		end
		if root.AncestryChanged then
			table.insert(conns, root.AncestryChanged:Connect(function(_, parent)
				if parent == nil then
					module.partCache[root] = nil
					if module.partInfo then
						module.partInfo[root] = nil
					end
					local list = module.partCacheConns[root]
					if list then
						for _, conn in ipairs(list) do
							conn:Disconnect()
						end
					end
					module.partCacheConns[root] = nil
				end
			end))
		end
	end

	local parts: {BasePart} = {}
	local hrpPart: BasePart? = nil
	local headPart: BasePart? = nil
	local firstPart: BasePart? = nil
	local maxHalfDiagSq = 0

	-- Sizes are sampled only when the part list is (re)built: rig part
	-- sizes are effectively constant, and this keeps Size reads out of
	-- the per-tick recording path. InvalidatePartCache resamples.
	local function notePart(part: BasePart)
		if not firstPart then
			firstPart = part
		end
		if part.Name == "HumanoidRootPart" and not hrpPart then
			hrpPart = part
		elseif part.Name == "Head" and not headPart then
			headPart = part
		end
		local sz = part.Size
		local halfDiagSq = (sz.X * sz.X + sz.Y * sz.Y + sz.Z * sz.Z) * 0.25
		if halfDiagSq > maxHalfDiagSq then
			maxHalfDiagSq = halfDiagSq
		end
	end

	if root:IsA("BasePart") then
		table.insert(parts, root)
		notePart(root)
	end
	for _, descendant in ipairs(root:GetDescendants()) do
		if descendant:IsA("BasePart") then
			table.insert(parts, descendant)
			notePart(descendant)
		end
	end

	if not module.partInfo then
		module.partInfo = {}
	end
	module.partInfo[root] = {
		hrp = hrpPart,
		head = headPart,
		first = firstPart,
		maxHalfDiagSq = maxHalfDiagSq,
	}

	module.partCache[root] = parts
	return parts
end

-- Drop the cached part list for a player (its current character) or an
-- entity root. Automatic via signals in-game; call this if you mutate a
-- character's hierarchy in ways that should be picked up immediately.
-- Also resamples the part sizes used for the bounding spheres.
module.InvalidatePartCache = function(obj: CompensatedEntity)
	local root: Instance? = obj
	if obj:IsA("Player") then
		root = obj.Character
	end
	if root then
		module.partCache[root] = nil
		if module.partInfo then
			module.partInfo[root] = nil
		end
	end
end

local function isRecordable(part: BasePart): boolean
	return part.CanQuery and part.Parent ~= nil and (not module.partFilter or module.partFilter(part))
end

module.ClearHistory = function(obj: CompensatedEntity)
	for _, snapshot in pairs(module.history) do
		snapshot[obj] = nil
	end
	for _, broken in pairs(module.breaks) do
		broken[obj] = nil
	end
	local metaBuckets = module.snapMeta
	if metaBuckets then
		for _, bucket in pairs(metaBuckets) do
			bucket[obj] = nil
		end
	end
end

module.AddAdditionalEntity = function(obj: CompensatedEntity)
	module.list[obj] = true
end

module.RemoveAdditionalEntity = function(obj: CompensatedEntity)
	module.list[obj] = nil
end

module.GetEntryAt = function(tick: number, obj: CompensatedEntity): Matrix?
	local snapshot = module.history[tick]
	if not snapshot then
		return
	end

	return snapshot[obj]
end

module.RestoreMatrix = function(matrix: Matrix)
	for part, CFrame in matrix do
		-- no parent -> part got destroyed
		if part and part.Parent then
			part.CFrame = CFrame
		end
	end
end

-- Clamp a client-reported tick into the stored window.
module.ValidateTick = function(clientTick: number): number
	local serverTick = Utils.getTickcount()
	return math.clamp(clientTick, serverTick - module.max_ticks, serverTick)
end

-- Scratch buffers for metadata collection while a matrix is built (builds
-- are sequential, never nested, so a single set is enough).
local metaPX: {number} = {}
local metaPY: {number} = {}
local metaPZ: {number} = {}

local function finishMeta(hrpPos: Vector3?, headPos: Vector3?, firstPos: Vector3?, ownPos: Vector3?, count: number, maxHalfDiagSq: number): SnapMeta
	local ref = ownPos or hrpPos or headPos or firstPos
	local radiusSq = 0
	if ref then
		local rx, ry, rz = ref.X, ref.Y, ref.Z
		for i = 1, count do
			local dx = metaPX[i] - rx
			local dy = metaPY[i] - ry
			local dz = metaPZ[i] - rz
			-- Conservative bound (d + h)^2 <= 2(d^2 + h^2) with h^2 bounded by
			-- the largest half-diagonal squared: recording needs no sqrt at
			-- all, traces convert radiusSq to a radius once per entity.
			local cand = 2 * (dx * dx + dy * dy + dz * dz + maxHalfDiagSq)
			if cand > radiusSq then
				radiusSq = cand
			end
		end
	end
	return { ref = ref, head = headPos, radiusSq = radiusSq }
end

local function buildPlayerMatrix(player: Player): (Matrix?, SnapMeta?)
	local char = player.Character
	local humanoid = char and char:FindFirstChildOfClass("Humanoid")

	if not (humanoid and humanoid.Health > 0) then
		return nil, nil
	end

	local result: Matrix = {}
	local hrpPos: Vector3? = nil
	local headPos: Vector3? = nil
	local firstPos: Vector3? = nil
	local count = 0

	local parts = getCachedParts(char)
	local info = module.partInfo and module.partInfo[char]
	local hrpPart = info and info.hrp
	local headPart = info and info.head
	local maxHalfDiagSq = (info and info.maxHalfDiagSq) or 0

	for _, part in ipairs(parts) do
		if isRecordable(part) then
			local cf = part.CFrame
			result[part] = cf
			local pos = cf.Position
			count += 1
			metaPX[count] = pos.X
			metaPY[count] = pos.Y
			metaPZ[count] = pos.Z
			if not firstPos then
				firstPos = pos
			end
			if part == hrpPart then
				hrpPos = pos
			elseif part == headPart then
				headPos = pos
			end
		end
	end

	return result, finishMeta(hrpPos, headPos, firstPos, nil, count, maxHalfDiagSq)
end

local function buildEntityMatrix(obj: CompensatedEntity, itself: boolean?): (Matrix?, SnapMeta?)
	if not obj then
		return nil, nil
	end

	-- Not parented into the game (destroyed, or despawned by unparenting):
	-- its descendants may still point at it, but there is nothing in the
	-- world to record. Returning nil lets Backtrack drop the entity;
	-- re-register it after parenting it back in.
	if not obj.Parent then
		return nil, nil
	end

	local result: Matrix = {}
	local hrpPos: Vector3? = nil
	local headPos: Vector3? = nil
	local firstPos: Vector3? = nil
	local ownPos: Vector3? = nil
	local count = 0

	-- GetDescendants() does not include the object itself; a part without a
	-- parent was destroyed (or never added to the game), so do not record it
	if itself and obj:IsA("BasePart") and isRecordable(obj) then
		local cf = obj.CFrame
		result[obj] = cf
		local pos = cf.Position
		ownPos = pos
		count += 1
		metaPX[count] = pos.X
		metaPY[count] = pos.Y
		metaPZ[count] = pos.Z
		if not firstPos then
			firstPos = pos
		end
	end

	local parts = getCachedParts(obj)
	local info = module.partInfo and module.partInfo[obj]
	local hrpPart = info and info.hrp
	local headPart = info and info.head
	local maxHalfDiagSq = (info and info.maxHalfDiagSq) or 0

	for _, part in ipairs(parts) do
		if part ~= obj and isRecordable(part) then
			local cf = part.CFrame
			result[part] = cf
			local pos = cf.Position
			count += 1
			metaPX[count] = pos.X
			metaPY[count] = pos.Y
			metaPZ[count] = pos.Z
			if not firstPos then
				firstPos = pos
			end
			if part == hrpPart then
				hrpPos = pos
			elseif part == headPart then
				headPos = pos
			end
		end
	end

	return result, finishMeta(hrpPos, headPos, firstPos, ownPos, count, maxHalfDiagSq)
end

module.GetPlayerMatrix = function(player: Player): Matrix?
	local matrix = buildPlayerMatrix(player)
	return matrix
end

module.GetEntityMatrix = function(obj: CompensatedEntity, itself: boolean?): Matrix?
	local matrix = buildEntityMatrix(obj, itself)
	return matrix
end

module.GetMatrix = function(obj: CompensatedEntity, itself: boolean?): Matrix?
	if obj:IsA("Player") then
		return module.GetPlayerMatrix(obj)
	else
		return module.GetEntityMatrix(obj, itself)
	end
end


module.RecordMatrix = function(obj: CompensatedEntity, tick: number, matrix: Matrix): boolean | Matrix
	if not (obj and tick and matrix) then
		return false
	end

	if not module.history[tick] then
		warnf("RecordMatrix missing history bucket tick=%d obj=%s historySize=%d", tick, obj.Name, table.count(module.history))
		return false
	end

	module.history[tick][obj] = matrix

	return module.history[tick][obj]
end

module.DrawMatrix = function(matrix: Matrix)
	local effects = Workspace:FindFirstChild("Effects")
	if not effects then
		warnf("DrawMatrix: workspace.Effects not found, debug draw skipped (create a Folder named Effects)")
		return
	end

	for part, CFrame in matrix do
		if part and part.Parent then
			local clone = Instance.new("Part")
			clone.Size = part.Size
			clone.CFrame = CFrame
			clone.Anchored = true
			clone.CanCollide = false
			clone.CanQuery = false
			clone.CanTouch = false
			clone.Transparency = DEBUG_TRANSPARENCY
			clone.Color = DEBUG_COLOR
			clone.Material = Enum.Material.SmoothPlastic
			clone.Parent = effects

			Debris:AddItem(clone, module.max_time)
		end
	end
end

module.ShowBacktrack = function(owner: Player, tick: number)
	for _, player in ipairs(syncPlayers()) do
		if player == owner then
			continue
		end

		local matrix = module.SampleAt(tick, player)
		if not matrix then
			continue
		end

		module.DrawMatrix(matrix)
	end
end

module.ClearExpired = function()
	local max_ticks = module.max_ticks
	local min_past_tick = Utils.getTickcount() - max_ticks

	for tick, _ in pairs(module.history) do
		if tick < min_past_tick then
			module.history[tick] = nil
			module.stamps[tick] = nil
			module.breaks[tick] = nil
			if module.snapMeta then
				module.snapMeta[tick] = nil
			end
		end
	end
end

module.DropEntity = function(obj: CompensatedEntity): boolean
	module.ClearHistory(obj)
	module.RemoveAdditionalEntity(obj)
	return false
end

-- Largest per-part positional delta between two snapshots. Returns the MAX (not
-- the average): a single teleporting part must not be diluted by parts that
-- stayed put.
module.GetMatrixShift = function(a: Matrix, b: Matrix, tolerance: number): number
	local maxShift = 0

	for part, cfA in pairs(a) do
		local cfB = b[part]
		if cfB and part.Parent then
			local len = (cfA.Position - cfB.Position).Magnitude
			if len > tolerance and len > maxShift then
				maxShift = len
			end
		end
	end

	return maxShift
end

-- The two stored snapshots around `tick` and how far (0..1) `tick` lies between
-- them. Ticks can be missing (Run() slower than tickrate), so search outwards.
local function findBracket(tick: number): (number?, number?, number)
	if tick ~= tick or math_abs(tick) == math.huge then
		return nil, nil, 0
	end

	local lo: number?, hi: number? = nil, nil

	local first = math.floor(tick + 0.5)
	for t = first, first - module.max_ticks, -1 do
		if module.history[t] and (module.stamps[t] or t) <= tick then
			lo = t
			break
		end
	end

	first = math.ceil(tick - 0.5)
	for t = first, first + module.max_ticks do
		if module.history[t] and (module.stamps[t] or t) > tick then
			hi = t
			break
		end
	end

	local alpha = 0
	if lo and hi then
		local a, b = module.stamps[lo] or lo, module.stamps[hi] or hi
		alpha = (tick - a) / (b - a)
	end

	return lo, hi, alpha
end

-- Pose of `obj` inside a bracket. The nearest snapshot decides whether the entity
-- (and each part) exists; poses are interpolated unless it teleported in between.
-- Returns the nearest snapshot (`base`), the other one (`other`, nil when the
-- pose must not be interpolated) and the weight towards `other`.
local function bracketFor(obj: CompensatedEntity, lo: number?, hi: number?, alpha: number): (Matrix?, Matrix?, number, number?, number?)
	local a = if lo then module.history[lo][obj] else nil
	local b = if hi then module.history[hi][obj] else nil

	local useHi = lo == nil or (hi ~= nil and alpha >= 0.5)
	local base = if useHi then b else a
	local other = if useHi then a else b

	local broken = hi and module.breaks[hi]
	if not other or (broken and broken[obj]) then
		other = nil
	end

	local weight = if useHi then 1 - alpha else alpha

	local baseTick = if useHi then hi else lo
	local otherTick = if useHi then lo else hi

	return base, other, weight, baseTick, otherTick
end

local function sampleBracket(obj: CompensatedEntity, lo: number?, hi: number?, alpha: number): Matrix?
	local base, other, weight = bracketFor(obj, lo, hi, alpha)
	if not base then
		return nil
	end

	if not other then
		return table.clone(base)
	end

	local result: Matrix = {}
	for part, cf in pairs(base) do
		local otherCF = other[part]
		result[part] = if otherCF then cf:Lerp(otherCF, weight) else cf
	end

	return result
end

-- Interpolated Matrix of `obj` at `tick`; unlike GetEntryAt it works for ticks
-- that have no snapshot of their own. Always returns a fresh table.
module.SampleAt = function(tick: number, obj: CompensatedEntity): Matrix?
	local lo, hi, alpha = findBracket(tick)
	return sampleBracket(obj, lo, hi, alpha)
end

-- Per-snapshot metadata computed once at record time: the reference and
-- head positions used by teleport/origin checks, and a bounding-sphere
-- radius (around the reference) covering every recorded part. Traces and
-- origin validation then avoid rescanning matrices and comparing part
-- names on every shot.
local function computeMeta(obj: CompensatedEntity, matrix: Matrix): SnapMeta
	local hrpPos: Vector3? = nil
	local headPos: Vector3? = nil
	local firstPos: Vector3? = nil
	local ownPos: Vector3? = nil
	local count = 0
	local maxHalfDiagSq = 0

	if obj:IsA("BasePart") then
		local own = matrix[obj]
		if own then
			ownPos = own.Position
		end
	end

	for part, cf in pairs(matrix) do
		local pos = cf.Position
		count += 1
		metaPX[count] = pos.X
		metaPY[count] = pos.Y
		metaPZ[count] = pos.Z
		local sz = part.Size
		local halfDiagSq = (sz.X * sz.X + sz.Y * sz.Y + sz.Z * sz.Z) * 0.25
		if halfDiagSq > maxHalfDiagSq then
			maxHalfDiagSq = halfDiagSq
		end
		if not firstPos then
			firstPos = pos
		end
		if part.Name == "HumanoidRootPart" and not hrpPos then
			hrpPos = pos
		elseif part.Name == "Head" and not headPos then
			headPos = pos
		end
	end

	return finishMeta(hrpPos, headPos, firstPos, ownPos, count, maxHalfDiagSq)
end

local function metaAt(tick: number, obj: CompensatedEntity, matrix: Matrix?): SnapMeta?
	local buckets = module.snapMeta
	local bucket = buckets and buckets[tick]
	local meta = bucket and bucket[obj]
	if meta then
		return meta
	end
	-- Entries recorded directly via RecordMatrix carry no metadata;
	-- derive it on the fly (same result, just not cached).
	if matrix then
		return computeMeta(obj, matrix)
	end
	return nil
end

local function matrixHead(matrix: Matrix): Vector3?
	for part, cf in pairs(matrix) do
		if part.Name == "Head" then
			return cf.Position
		end
	end
	return nil
end

-- Anchor point for teleport detection: the part itself for BasePart entities,
-- otherwise the usual root/head reference position.
local function entityReference(obj: CompensatedEntity, matrix: Matrix): Vector3?
	if obj:IsA("BasePart") then
		local own = matrix[obj]
		if own then
			return own.Position
		end
	end

	return module.GetReferencePosition(matrix)
end

module.Backtrack = function(obj: CompensatedEntity, tick: number): boolean
	local matrix: Matrix?
	local meta: SnapMeta?
	if obj:IsA("Player") then
		matrix, meta = buildPlayerMatrix(obj)
	else
		matrix, meta = buildEntityMatrix(obj, true)
	end
	if not matrix then
		-- A player with no character yet, or dead, is a normal state, not an
		-- error: skip this tick quietly and keep whatever history already exists
		-- (so a shot aimed at a still-valid past tick can still resolve). Only a
		-- tracked non-player entity that has genuinely vanished gets dropped.
		if obj:IsA("Player") then
			return true
		end
		return module.DropEntity(obj)
	end

	local curRecord = module.RecordMatrix(obj, tick, matrix)

	if not curRecord or type(curRecord) ~= "table" then
		warnf("failed to record matrix for %s at %s tick", obj.Name, tick)
		return module.DropEntity(obj)
	end

	if not meta then
		meta = computeMeta(obj, matrix)
	end
	if not module.snapMeta then
		module.snapMeta = {}
	end
	local metaBucket = module.snapMeta[tick]
	if not metaBucket then
		metaBucket = {}
		module.snapMeta[tick] = metaBucket
	end
	metaBucket[obj] = meta

	-- the previous snapshot is not necessarily tick - 1
	local prevRecord: Matrix? = nil
	local prevTick: number? = nil
	for t = tick - 1, tick - module.max_ticks, -1 do
		if module.history[t] then
			prevRecord = module.history[t][obj]
			prevTick = t
			break
		end
	end

	-- Teleport: mark a break so nothing is interpolated through the jump. Older
	-- snapshots are kept and only the reference point counts; otherwise a client
	-- could wipe its own history (and become unhittable) by flinging a part around.
	local from: Vector3? = nil
	if prevRecord then
		local prevMeta = prevTick and module.snapMeta[prevTick] and module.snapMeta[prevTick][obj]
		from = (prevMeta and prevMeta.ref) or entityReference(obj, prevRecord)
	end
	local to = meta.ref
	local jumped = false
	if from and to then
		local jx = to.X - from.X
		local jy = to.Y - from.Y
		local jz = to.Z - from.Z
		local td = module.teleported_distance
		jumped = jx * jx + jy * jy + jz * jz > td * td
	end

	local broken = module.breaks[tick]
	if not broken then
		broken = {}
		module.breaks[tick] = broken
	end
	if jumped then
		broken[obj] = true
	else
		broken[obj] = nil
	end

	return true
end

-- Ping smoothing: a spike between shots would otherwise make the rewind
-- tick jump around. Sampled every Run() per player with a ~0.25s time
-- constant; ResolveTick falls back to the raw value for players that have
-- not been sampled yet (e.g. Run() has not been called yet).
local PING_TAU = 0.25
local lastSampleNow: number? = nil

local function samplePing(player: Player, dt: number)
	local sampled = player:GetNetworkPing()
	local prev = module.pingSmooth[player]
	if prev == nil then
		module.pingSmooth[player] = sampled
	elseif dt > 0 then
		local alpha = 1 - math.exp(-dt / PING_TAU)
		module.pingSmooth[player] = prev + (sampled - prev) * alpha
	end
end

local playerRemoving = Players.PlayerRemoving
if playerRemoving then
	playerRemoving:Connect(function(player)
		module.pingSmooth[player] = nil
		connectedPlayers[player] = nil
	end)
end

module.Run = function()
	-- the module field is the poked-by-hand equivalent of Configure()
	module.tickrate = math.clamp(module.tickrate, 8, 240)
	Utils.tickrate = module.tickrate

	local now = workspace:GetServerTimeNow()
	local tick = Utils.toTicks(now)

	-- create the history bucket for this tick; RecordMatrix refuses to write
	-- into a bucket that does not exist, so without this nothing is ever recorded
	if not module.history[tick] then
		module.history[tick] = {}
	end
	module.stamps[tick] = now * Utils.tickrate

	local pingDt = if lastSampleNow then now - lastSampleNow else 0

	local backtrack = module.Backtrack
	for _, player in ipairs(syncPlayers()) do
		samplePing(player, pingDt)
		backtrack(player, tick)
	end

	lastSampleNow = now

	for obj in pairs(module.list) do
		backtrack(obj, tick)
	end

	module.ClearExpired()
end

local EMPTY_SKIP: IgnoreSet = {}

type Survivor = {
	obj: CompensatedEntity,
	base: Matrix,
	other: Matrix?,
	weight: number,
	proj: number,
	radius: number,
}

local function survivorProjLess(a: Survivor, b: Survivor): boolean
	return a.proj < b.proj
end

-- Scratch state reused across traces. Tracing never re-enters (no user
-- callbacks run while it executes), so a shot allocates no candidate
-- tables: entities are marked with an epoch instead of a union set, and
-- survivor records come from a reused pool.
local traceEpoch = 0
local seenMark: {[CompensatedEntity]: number} = setmetatable({} :: {[CompensatedEntity]: number}, { __mode = "k" }) -- weak keys: epochs of long-gone entities must not retain them
local entityScratch: {CompensatedEntity} = {}
local survivorPool: {Survivor} = {}

local function traceAt(origin: Vector3, dirUnit: Vector3, lo: number?, hi: number?, alpha: number, skip: IgnoreSet): HitResult?
	local dirX, dirY, dirZ = dirUnit.X, dirUnit.Y, dirUnit.Z
	local winnerPart: BasePart? = nil
	local winnerObj: CompensatedEntity? = nil
	local winnerDist = math.huge

	traceEpoch += 1
	local epoch = traceEpoch
	local entityCount = 0
	for step = 1, 2 do
		local t = if step == 1 then (lo or hi) else (hi or lo)
		local bucket = t and module.history[t]
		if bucket then
			for obj in pairs(bucket) do
				if seenMark[obj] ~= epoch then
					seenMark[obj] = epoch
					entityCount += 1
					entityScratch[entityCount] = obj
				end
			end
		end
	end

	local survivors: {Survivor} = {}
	for i = 1, entityCount do
		local obj = entityScratch[i]
		if skip[obj] then
			continue
		end

		local base, other, weight, baseTick, otherTick = bracketFor(obj, lo, hi, alpha)
		if not base then
			continue
		end

		local baseMeta = baseTick and metaAt(baseTick, obj, base)
		local otherMeta = if other and otherTick then metaAt(otherTick, obj, other) else nil
		if not (baseMeta and baseMeta.ref) then
			continue
		end

		-- Bounding sphere around the base snapshot's reference point. The
		-- other snapshot's sphere is folded in by expanding the radius by
		-- the centre displacement, which covers interpolated poses and
		-- parts that exist in only one of the two snapshots.
		local centerRef = baseMeta.ref
		local radius = math_sqrt(baseMeta.radiusSq)
		if other and otherMeta and otherMeta.ref then
			local dx = otherMeta.ref.X - centerRef.X
			local dy = otherMeta.ref.Y - centerRef.Y
			local dz = otherMeta.ref.Z - centerRef.Z
			local expanded = math_sqrt(otherMeta.radiusSq) + math_sqrt(dx * dx + dy * dy + dz * dz)
			if expanded > radius then
				radius = expanded
			end
		end

		-- Entity sphere test with scalar math only (no sqrt): reject when
		-- the ray's closest approach to the centre exceeds the radius, or
		-- the sphere cannot beat the current winner.
		local rx = centerRef.X - origin.X
		local ry = centerRef.Y - origin.Y
		local rz = centerRef.Z - origin.Z
		local proj = rx * dirX + ry * dirY + rz * dirZ
		local along = if proj > 0 then proj else 0
		local px = rx - dirX * along
		local py = ry - dirY * along
		local pz = rz - dirZ * along
		if px * px + py * py + pz * pz > radius * radius or proj - radius > winnerDist then
			continue
		end

		local s = survivorPool[#survivors + 1]
		if not s then
			s = {} :: Survivor
			survivorPool[#survivors + 1] = s
		end
		s.obj = obj
		s.base = base
		s.other = other
		s.weight = weight
		s.proj = proj
		s.radius = radius
		survivors[#survivors + 1] = s
	end

	-- Nearest entity first, so winnerDist pruning cuts the rest early.
	table.sort(survivors, survivorProjLess)

	for si = 1, #survivors do
		local s = survivors[si]
		if s.proj - s.radius > winnerDist then
			continue
		end

		for part, cf in pairs(s.base) do
			local otherCF = s.other and s.other[part]
			local cpos = cf.Position

			-- Per-part broadphase with scalar math (no temporary vectors,
			-- no sqrt): the interpolated centre stays within `travel` of
			-- the base centre and every box point within half the diagonal
			-- of its centre, so when the ray passes farther than that from
			-- the base centre — or cannot beat the winner — the accurate
			-- interpolated pose is never built.
			local rx = cpos.X - origin.X
			local ry = cpos.Y - origin.Y
			local rz = cpos.Z - origin.Z
			local proj = rx * dirX + ry * dirY + rz * dirZ
			local along = if proj > 0 then proj else 0
			local px = rx - dirX * along
			local py = ry - dirY * along
			local pz = rz - dirZ * along
			local perpSq = px * px + py * py + pz * pz

			local travel = 0
			if otherCF then
				local ocpos = otherCF.Position
				local tx = ocpos.X - cpos.X
				local ty = ocpos.Y - cpos.Y
				local tz = ocpos.Z - cpos.Z
				travel = math_sqrt(tx * tx + ty * ty + tz * tz)
			end

			if not (part and part.Parent) then
				continue
			end

			local size = part.Size
			local rr = size.Magnitude * 0.5 + travel
			if perpSq > rr * rr or proj - rr > winnerDist then
				continue
			end

			local pose = if otherCF then cf:Lerp(otherCF, s.weight) else cf

			-- use dirUnit so `dist` comes back in studs, consistent with the
			-- Position computed below (origin + dirUnit * dist)
			local hit, dist = Utils.IntersectRayWithOBB(origin, dirUnit, pose, size)
			if not dist then
				continue
			end

			if hit and dist < winnerDist then
				winnerDist = dist
				winnerPart = part
				winnerObj = s.obj
			end
		end
	end

	if winnerObj and winnerPart then
		return {
			Part = winnerPart,
			Instance = winnerObj,
			Position = origin + (dirUnit * winnerDist),
			Distance = winnerDist,
			-- sampled once, only for the winner, so callers cannot mutate history
			matrix = sampleBracket(winnerObj, lo, hi, alpha) or ({} :: Matrix),
		}
	end

	return nil
end

module.TraceBullet = function(origin: Vector3, direction: Vector3, tick: number, ignore: IgnoreSet?): HitResult?
	local lo, hi, alpha = findBracket(tick)
	return traceAt(origin, direction.Unit, lo, hi, alpha, ignore or EMPTY_SKIP)
end

-- Best position to treat as the shooter's muzzle within a rewound snapshot:
-- the root part if present, else the head, else any part.
module.GetReferencePosition = function(matrix: Matrix): Vector3?
	local fallback: Vector3? = nil

	for part, cf in pairs(matrix) do
		if part.Name == "HumanoidRootPart" then
			return cf.Position
		elseif part.Name == "Head" then
			fallback = cf.Position
		elseif not fallback then
			fallback = cf.Position
		end
	end

	return fallback
end

-- Server-estimated rewind: how far back the shooter actually saw the world,
-- derived from the SERVER's ping measurement (not a client-declared timestamp)
-- plus the client interpolation delay, clamped to the history window.
-- The tick is fractional (poses interpolate to it exactly) and the ping is
-- the smoothed value sampled in Run(), so spikes do not jerk the rewind.
module.ResolveTick = function(player: Player): number
	local now = workspace:GetServerTimeNow() * Utils.tickrate
	local ping = module.pingSmooth[player] or player:GetNetworkPing()
	local tick = now - (ping + module.interp_delay) * Utils.tickrate
	local oldest = now - module.max_ticks

	return math_max(oldest, math_min(now, tick))
end

-- True if solid world geometry sits between `from` and `to`. Players, tracked
-- entities and debug parts are excluded, so only static map geometry blocks the
-- shot (their live positions differ from the rewound ones anyway).
module.IsBlocked = function(from: Vector3, to: Vector3, shooter: CompensatedEntity?): boolean
	local delta = to - from
	if delta.Magnitude < 1e-4 then
		return false
	end

	ensureFilters()
	local base = #blockedFilter
	if shooter and shooter:IsA("Instance") then
		blockedFilter[base + 1] = shooter :: Instance
	end
	blockedParams.FilterDescendantsInstances = blockedFilter
	local blocked = Workspace:Raycast(from, delta, blockedParams) ~= nil
	for i = base + 1, #blockedFilter do
		blockedFilter[i] = nil
	end
	return blocked
end

-- True if the shooter's body can reach `origin` without crossing geometry. Checked
-- from the root (refPos) and the head (headPos), so a muzzle held over low
-- cover is still accepted. Unlike IsBlocked, tracked entities (moving
-- cover) do block here; `ignore` is applied on top of the cached filter.
local function canReach(refPos: Vector3, headPos: Vector3?, origin: Vector3, ignore: IgnoreSet?): boolean
	ensureFilters()
	local base = #reachFilter
	if ignore then
		for obj in pairs(ignore) do
			reachFilter[#reachFilter + 1] = obj :: Instance
		end
	end
	reachParams.FilterDescendantsInstances = reachFilter

	local ok = not Workspace:Raycast(refPos, origin - refPos, reachParams)
	if not ok and headPos and headPos ~= refPos then
		ok = not Workspace:Raycast(headPos, origin - headPos, reachParams)
	end

	for i = base + 1, #reachFilter do
		reachFilter[i] = nil
	end
	return ok
end

-- Is `origin` a place the shooter could have fired from? Shooters see themselves
-- without delay, so compare with the live position first, then with the closest
-- one since the rewound tick (never reaching back past a teleport). Past
-- positions come from the per-snapshot metadata when available.
local function isOriginValid(player: Player, liveRef: Vector3, liveHead: Vector3?, origin: Vector3, tick: number, ignore: IgnoreSet?, toleranceOverride: number?): boolean
	local tolerance = math.clamp(toleranceOverride or module.origin_tolerance, 0, 128)
	local toleranceSq = tolerance * tolerance

	local dx = origin.X - liveRef.X
	local dy = origin.Y - liveRef.Y
	local dz = origin.Z - liveRef.Z
	if dx * dx + dy * dy + dz * dz <= toleranceSq and canReach(liveRef, liveHead, origin, ignore) then
		return true
	end

	local bestRef: Vector3? = nil
	local bestHead: Vector3? = nil
	local bestDistSq = toleranceSq
	local newerRef = liveRef
	local teleportSq = module.teleported_distance * module.teleported_distance

	for t = Utils.getTickcount(), math.floor(tick), -1 do
		local ref: Vector3? = nil
		local headPos: Vector3? = nil
		local metaBucket = module.snapMeta and module.snapMeta[t]
		local meta = metaBucket and metaBucket[player]
		if meta then
			ref, headPos = meta.ref, meta.head
		else
			local matrix = module.GetEntryAt(t, player)
			if matrix then
				ref = module.GetReferencePosition(matrix)
				headPos = matrixHead(matrix)
			end
		end
		if not ref then
			continue
		end
		local jx = newerRef.X - ref.X
		local jy = newerRef.Y - ref.Y
		local jz = newerRef.Z - ref.Z
		if jx * jx + jy * jy + jz * jz > teleportSq then
			break
		end
		newerRef = ref

		local ox = origin.X - ref.X
		local oy = origin.Y - ref.Y
		local oz = origin.Z - ref.Z
		local distSq = ox * ox + oy * oy + oz * oz
		if distSq <= bestDistSq then
			bestRef, bestHead, bestDistSq = ref, headPos, distSq
		end
	end

	return bestRef ~= nil and canReach(bestRef :: Vector3, bestHead, origin, ignore)
end

-- Validates the shooter and clamps a spoofed origin. Returns the origin to
-- trace from (nil when the shooter has no living character) and whether it
-- was adjusted. Shooters see themselves without delay, so the live position
-- is the reference; see isOriginValid for the recent-positions fallback.
-- Boundary check for client-supplied vectors: Resolve/ResolveMany refuse
-- malformed shots instead of erroring on arithmetic. TraceBullet stays raw.
local function isUsableVector(v: Vector3): boolean
	return typeof(v) == "Vector3"
		and v.X == v.X and v.Y == v.Y and v.Z == v.Z
		and math.abs(v.X) < math.huge and math.abs(v.Y) < math.huge and math.abs(v.Z) < math.huge
end

-- Live shooter reference/head positions without building a whole matrix per
-- shot: the humanoid and the ref/head part choices are cached per character
-- (weak keys, so destroyed characters do not leak), while recordability is
-- still re-checked on the chosen parts, with a scan fallback if it changed.
local humanoidByChar: {[Instance]: Humanoid} = setmetatable({} :: {[Instance]: Humanoid}, { __mode = "k" })
local refPartsByChar: {[Instance]: {ref: BasePart?, head: BasePart?, first: BasePart?}} =
	setmetatable({} :: {[Instance]: {ref: BasePart?, head: BasePart?, first: BasePart?}}, { __mode = "k" })

local function liveReference(player: Player): (Vector3?, Vector3?)
	local char = player.Character
	if not char then
		return nil, nil
	end

	local humanoid = humanoidByChar[char]
	if not humanoid then
		humanoid = char:FindFirstChildOfClass("Humanoid")
		if humanoid then
			humanoidByChar[char] = humanoid
		end
	end
	if not (humanoid and humanoid.Health > 0) then
		return nil, nil
	end

	local cached = refPartsByChar[char]
	if not cached then
		cached = { ref = nil, head = nil, first = nil }
		for _, part in ipairs(getCachedParts(char)) do
			if not cached.first then
				cached.first = part
			end
			if part.Name == "HumanoidRootPart" and not cached.ref then
				cached.ref = part
			elseif part.Name == "Head" and not cached.head then
				cached.head = part
			end
		end
		refPartsByChar[char] = cached
	end

	local refPart: BasePart? = nil
	if cached.ref and isRecordable(cached.ref) then
		refPart = cached.ref
	elseif cached.head and isRecordable(cached.head) then
		refPart = cached.head
	elseif cached.first and isRecordable(cached.first) then
		refPart = cached.first
	else
		-- Recordability changed since the cache was built: rescan with
		-- the same priority as GetReferencePosition (root > head > any).
		local headPart: BasePart? = nil
		local foundRoot = false
		for _, part in ipairs(getCachedParts(char)) do
			if isRecordable(part) then
				if part.Name == "HumanoidRootPart" then
					refPart = part
					foundRoot = true
					break
				elseif part.Name == "Head" and not headPart then
					headPart = part
				elseif not refPart then
					refPart = part
				end
			end
		end
		if not foundRoot and headPart then
			refPart = headPart
		end
	end
	if not refPart then
		return nil, nil
	end

	local headPos: Vector3? = nil
	if cached.head and isRecordable(cached.head) then
		headPos = cached.head.CFrame.Position
	end
	return refPart.CFrame.Position, headPos
end

local function checkedOrigin(player: Player, origin: Vector3, tick: number, options: ResolveOptions): (Vector3?, boolean)
	local ref, headPos = liveReference(player)
	if not ref then
		return nil, false
	end

	if not isOriginValid(player, ref, headPos, origin, tick, options.ignore, options.originTolerance) then
		return ref, true
	end

	return origin, false
end

local function buildSkip(player: Player, options: ResolveOptions): IgnoreSet
	local skip: IgnoreSet = { [player :: CompensatedEntity] = true }
	if options.ignore then
		for obj in pairs(options.ignore) do
			skip[obj] = true
		end
	end
	return skip
end

local function traceShot(player: Player, origin: Vector3, dirUnit: Vector3, tick: number, skip: IgnoreSet, options: ResolveOptions, bracket: {[number]: number?}?): (HitResult?, boolean)
	local range = options.range or module.max_range
	local lo: number?, hi: number?, alpha: number = nil, nil, 0
	if bracket then
		lo, hi, alpha = bracket[1], bracket[2], bracket[3]
	else
		lo, hi, alpha = findBracket(tick)
	end
	local hit = traceAt(origin, dirUnit, lo, hi, alpha, skip)
	if hit and hit.Distance > range then
		hit = nil
	end

	if hit and not options.skipLOS and module.IsBlocked(origin, hit.Position, player) then
		return nil, true
	end

	return hit, false
end

-- High-level, validated hit resolution. Prefer this over calling TraceBullet
-- directly from a remote handler: it fixes the rewind amount server-side,
-- refuses shooters without a living character, clamps a spoofed origin to the
-- shooter's real position, caps range, and rejects shots that have no line of
-- sight through the static world.
module.Resolve = function(player: Player, origin: Vector3, direction: Vector3, opts: ResolveOptions?): ResolveResult
	local options = opts or {}
	local tick = module.ResolveTick(player)

	local result: ResolveResult = {
		hit = nil,
		tick = tick,
		originAdjusted = false,
		rejectedByLOS = false,
		invalidShooter = false,
	}

	if not isUsableVector(origin) or not isUsableVector(direction) or direction.Magnitude < 1e-4 then
		return result
	end
	local dirUnit = direction.Unit

	-- without a living character there is nothing to validate the origin against
	local checked, adjusted = checkedOrigin(player, origin, tick, options)
	if not checked then
		result.invalidShooter = true
		return result
	end
	result.originAdjusted = adjusted

	local hit, rejectedByLOS = traceShot(player, checked, dirUnit, tick, buildSkip(player, options), options)
	result.hit = hit
	result.rejectedByLOS = rejectedByLOS
	return result
end

-- Resolve several directions (shotgun pellets, burst fire) with ONE shooter
-- validation and ONE rewind tick. Returns one result per direction, in order;
-- zero-length directions simply never hit.
module.ResolveMany = function(player: Player, origin: Vector3, directions: {Vector3}, opts: ResolveOptions?): {ResolveResult}
	local options = opts or {}
	local tick = module.ResolveTick(player)
	local originOk = isUsableVector(origin)
	local checked: Vector3? = nil
	local adjusted = false
	if originOk then
		checked, adjusted = checkedOrigin(player, origin, tick, options)
	end
	local skip = buildSkip(player, options)

	local lo, hi, alpha = findBracket(tick)
	local bracket = { lo, hi, alpha }

	local results: {ResolveResult} = {}
	for i, direction in ipairs(directions) do
		local result: ResolveResult = {
			hit = nil,
			tick = tick,
			originAdjusted = false,
			rejectedByLOS = false,
			invalidShooter = originOk and checked == nil,
		}

		if checked and isUsableVector(direction) and direction.Magnitude >= 1e-4 then
			local hit, rejectedByLOS = traceShot(player, checked, direction.Unit, tick, skip, options, bracket)
			result.originAdjusted = adjusted
			result.rejectedByLOS = rejectedByLOS
			result.hit = hit
		end

		results[i] = result
	end

	return results
end

return module
