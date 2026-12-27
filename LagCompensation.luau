--!strict

export type CompensatedEntity = Player | BasePart | Model
export type Matrix = {[BasePart]: CFrame}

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

local math_min, math_max = math.min, math.max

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

	Utils.IntersectRayWithOBB = function(rayOrigin: Vector3, rayDir: Vector3, partCFrame: CFrame, partSize: Vector3): (boolean, number?)
	local lp = partCFrame:PointToObjectSpace(rayOrigin)
	local ld = partCFrame:VectorToObjectSpace(rayDir)
	local h = partSize * 0.5

	-- Slab test per axis. A (near-)parallel axis is handled without
	-- division: multiplying by inf used to produce NaN (`0 * inf`) when
	-- the origin sat exactly on a face plane, missing grazing hits.
	local EPS = 1e-9
	local function slab(pos: number, dir: number, half: number): (number, number, boolean)
		if math.abs(dir) <= EPS then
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

	local minX, maxX, okX = slab(lp.X, ld.X, h.X)
	if not okX then
		return false, nil
	end
	local minY, maxY, okY = slab(lp.Y, ld.Y, h.Y)
	if not okY then
		return false, nil
	end
	local minZ, maxZ, okZ = slab(lp.Z, ld.Z, h.Z)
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
	breaks = {} :: {[number]: IgnoreSet}, -- entities that teleported right before a snapshot
	pingSmooth = {} :: {[Player]: number}, -- exponential moving average of GetNetworkPing, sampled in Run()
	list = {},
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

-- One-call setup for values that must stay in sync. Call before the first Run():
-- changing tickrate later would reinterpret the stamps already recorded.
module.Configure = function(opts: ConfigureOptions?)
	opts = opts or {}
	if opts.tickrate and opts.tickrate > 0 then
		Utils.tickrate = opts.tickrate
	end
	if opts.historySeconds and opts.historySeconds > 0 then
		module.max_time = opts.historySeconds
		module.max_ticks = Utils.toTicks(opts.historySeconds)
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

module.GetPlayerMatrix = function(player: Player): Matrix?
	local char = player.Character
	local humanoid = char and char:FindFirstChildOfClass("Humanoid")

	if not (humanoid and humanoid.Health > 0) then
		return
	end

	local result = {}

	for _, part in char:GetDescendants() do
		if part:IsA("BasePart") and isRecordable(part) then
			result[part] = part.CFrame
		end
	end

	return result
end

module.GetEntityMatrix = function(obj: CompensatedEntity, itself: boolean?): Matrix?
	if not obj then
		return
	end

	-- Not parented into the game (destroyed, or despawned by unparenting):
	-- its descendants may still point at it, but there is nothing in the
	-- world to record. Returning nil lets Backtrack drop the entity;
	-- re-register it after parenting it back in.
	if not obj.Parent then
		return
	end

	local result = {}

	-- GetDescendants() does not include the object itself; a part without a
	-- parent was destroyed (or never added to the game), so do not record it
	if itself and obj:IsA("BasePart") and isRecordable(obj) then
		result[obj] = obj.CFrame
	end

	for _, part in obj:GetDescendants() do
		if part:IsA("BasePart") and isRecordable(part) then
			result[part] = part.CFrame
		end
	end

	return result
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
	for _, player in Players:GetPlayers() do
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
	if tick ~= tick or math.abs(tick) == math.huge then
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
local function bracketFor(obj: CompensatedEntity, lo: number?, hi: number?, alpha: number): (Matrix?, Matrix?, number)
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

	return base, other, weight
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
	local matrix = module.GetMatrix(obj, true)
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

	-- the previous snapshot is not necessarily tick - 1
	local prevRecord: Matrix? = nil
	for t = tick - 1, tick - module.max_ticks, -1 do
		if module.history[t] then
			prevRecord = module.history[t][obj]
			break
		end
	end

	-- Teleport: mark a break so nothing is interpolated through the jump. Older
	-- snapshots are kept and only the reference point counts; otherwise a client
	-- could wipe its own history (and become unhittable) by flinging a part around.
	local from = prevRecord and entityReference(obj, prevRecord)
	local to = entityReference(obj, matrix)
	local jumped = from and to and (to - from).Magnitude > module.teleported_distance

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
	end)
end

module.Run = function()
	local now = workspace:GetServerTimeNow()
	local tick = Utils.toTicks(now)

	-- create the history bucket for this tick; RecordMatrix refuses to write
	-- into a bucket that does not exist, so without this nothing is ever recorded
	if not module.history[tick] then
		module.history[tick] = {}
	end
	module.stamps[tick] = now * Utils.tickrate

	local pingDt = if lastSampleNow then now - lastSampleNow else 0

	for _, player in Players:GetPlayers() do
		samplePing(player, pingDt)
		module.Backtrack(player, tick)
	end

	lastSampleNow = now

	for obj in pairs(module.list) do
		module.Backtrack(obj, tick)
	end

	module.ClearExpired()
end

module.TraceBullet = function(origin: Vector3, direction: Vector3, tick: number, ignore: IgnoreSet?): HitResult?
	local skip = ignore or {}

	local dirUnit = direction.Unit
	local winnerPart: BasePart? = nil
	local winnerObj: CompensatedEntity? = nil
	local winnerDist = math.huge

	local lo, hi, alpha = findBracket(tick)

	-- everything present in either snapshot
	local candidates: IgnoreSet = {}
	for _, t in { lo or hi, hi or lo } do
		for obj in pairs(module.history[t]) do
			candidates[obj] = true
		end
	end

	for obj in pairs(candidates) do
		if skip[obj] then
			continue
		end

		local base, other, weight = bracketFor(obj, lo, hi, alpha)
		if not base then
			continue
		end

		for part, cf in pairs(base) do
			if not (part and part.Parent) then
				continue
			end

			local size = part.Size
			local otherCF = other and other[part]

			-- Broadphase: the interpolated centre stays within `travel` of the
			-- base centre, and every point of the box is within half its
			-- diagonal of its centre. When the ray passes farther than that
			-- from the base centre, the part cannot be hit and the accurate
			-- interpolated pose is never built.
			local travel = if otherCF then (otherCF.Position - cf.Position).Magnitude else 0
			local rel = cf.Position - origin
			local proj = rel.X * dirUnit.X + rel.Y * dirUnit.Y + rel.Z * dirUnit.Z
			local along = math_max(proj, 0)
			if (rel - dirUnit * along).Magnitude > size.Magnitude * 0.5 + travel then
				continue
			end

			local pose = if otherCF then cf:Lerp(otherCF, weight) else cf

			-- use dirUnit so `dist` comes back in studs, consistent with the
			-- Position computed below (origin + dirUnit * dist)
			local hit, dist = Utils.IntersectRayWithOBB(origin, dirUnit, pose, size)
			if not dist then
				continue
			end

			if hit and dist < winnerDist then
				winnerDist = dist
				winnerPart = part
				winnerObj = obj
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

	local filter: {Instance} = {}
	for _, p in Players:GetPlayers() do
		if p.Character then
			table.insert(filter, p.Character)
		end
	end
	for obj in pairs(module.list) do
		table.insert(filter, obj :: Instance)
	end
	local effects = Workspace:FindFirstChild("Effects")
	if effects then
		table.insert(filter, effects)
	end
	if shooter and shooter:IsA("Instance") then
		table.insert(filter, shooter)
	end

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = filter
	params.IgnoreWater = true

	return Workspace:Raycast(from, delta, params) ~= nil
end

-- True if the shooter's body can reach `origin` without crossing geometry. Checked
-- from the root and the head, so a muzzle held over low cover is still accepted.
-- Unlike IsBlocked, tracked entities (moving cover) do block here.
local function canReach(matrix: Matrix, ref: Vector3, origin: Vector3, ignore: IgnoreSet?): boolean
	local filter: {Instance} = {}
	for _, p in Players:GetPlayers() do
		if p.Character then
			table.insert(filter, p.Character)
		end
	end
	for obj in pairs(ignore or {}) do
		table.insert(filter, obj :: Instance)
	end
	local effects = Workspace:FindFirstChild("Effects")
	if effects then
		table.insert(filter, effects)
	end

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = filter
	params.IgnoreWater = true

	if not Workspace:Raycast(ref, origin - ref, params) then
		return true
	end
	for part, cf in pairs(matrix) do
		if part.Name == "Head" then
			return not Workspace:Raycast(cf.Position, origin - cf.Position, params)
		end
	end

	return false
end

-- Is `origin` a place the shooter could have fired from? Shooters see themselves
-- without delay, so compare with the live position first, then with the closest
-- one since the rewound tick (never reaching back past a teleport).
local function isOriginValid(player: Player, live: Matrix, liveRef: Vector3, origin: Vector3, tick: number, ignore: IgnoreSet?, toleranceOverride: number?): boolean
	local tolerance = toleranceOverride or module.origin_tolerance

	if (origin - liveRef).Magnitude <= tolerance and canReach(live, liveRef, origin, ignore) then
		return true
	end

	local best: Matrix?, bestRef: Vector3?, bestDist = nil, nil, tolerance
	local newerRef = liveRef

	for t = Utils.getTickcount(), math.floor(tick), -1 do
		local matrix = module.GetEntryAt(t, player)
		local ref = matrix and module.GetReferencePosition(matrix)
		if not (matrix and ref) then
			continue
		end
		if (newerRef - ref).Magnitude > module.teleported_distance then
			break
		end
		newerRef = ref

		local dist = (origin - ref).Magnitude
		if dist <= bestDist then
			best, bestRef, bestDist = matrix, ref, dist
		end
	end

	return best ~= nil and bestRef ~= nil and canReach(best, bestRef, origin, ignore)
end

-- Validates the shooter and clamps a spoofed origin. Returns the origin to
-- trace from (nil when the shooter has no living character) and whether it
-- was adjusted. Shooters see themselves without delay, so the live position
-- is the reference; see isOriginValid for the recent-positions fallback.
local function checkedOrigin(player: Player, origin: Vector3, tick: number, options: ResolveOptions): (Vector3?, boolean)
	local shooterMatrix = module.GetPlayerMatrix(player)
	local ref = shooterMatrix and module.GetReferencePosition(shooterMatrix)
	if not (shooterMatrix and ref) then
		return nil, false
	end

	if not isOriginValid(player, shooterMatrix, ref, origin, tick, options.ignore, options.originTolerance) then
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

local function traceShot(player: Player, origin: Vector3, dirUnit: Vector3, tick: number, skip: IgnoreSet, options: ResolveOptions): (HitResult?, boolean)
	local range = options.range or module.max_range
	local hit = module.TraceBullet(origin, dirUnit, tick, skip)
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

	if direction.Magnitude < 1e-4 then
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
	local checked, adjusted = checkedOrigin(player, origin, tick, options)
	local skip = buildSkip(player, options)

	local results: {ResolveResult} = {}
	for i, direction in ipairs(directions) do
		local result: ResolveResult = {
			hit = nil,
			tick = tick,
			originAdjusted = false,
			rejectedByLOS = false,
			invalidShooter = checked == nil,
		}

		if checked and direction.Magnitude >= 1e-4 then
			local hit, rejectedByLOS = traceShot(player, checked, direction.Unit, tick, skip, options)
			result.originAdjusted = adjusted
			result.rejectedByLOS = rejectedByLOS
			result.hit = hit
		end

		results[i] = result
	end

	return results
end

return module
