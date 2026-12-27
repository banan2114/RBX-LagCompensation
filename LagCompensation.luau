--!strict

export type CompensatedEntity = Player | BasePart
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
	ignore: IgnoreSet?,     -- extra entities to skip (the shooter is always skipped)
	skipLOS: boolean?,      -- skip the world line-of-sight check
	range: number?,         -- override module.max_range for this shot
}

export type ResolveResult = {
	hit: HitResult?,        -- nil if nothing was hit or the hit was rejected
	tick: number,           -- the tick the world was rewound to
	originAdjusted: boolean,-- true if the client origin was snapped to the shooter's position
	rejectedByLOS: boolean, -- true if a hit existed but world geometry blocked it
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

		-- guard against division by zero for rays parallel to a slab axis:
		-- a zero component would produce inf (ok) or 0/0 = NaN (breaks min/max)
		local EPS = 1e-9
		local invX = if math.abs(ld.X) > EPS then 1 / ld.X else math.huge
		local invY = if math.abs(ld.Y) > EPS then 1 / ld.Y else math.huge
		local invZ = if math.abs(ld.Z) > EPS then 1 / ld.Z else math.huge

		local t0 = Vector3.new((-h.X - lp.X) * invX, (-h.Y - lp.Y) * invY, (-h.Z - lp.Z) * invZ)
		local t1 = Vector3.new((h.X - lp.X) * invX, (h.Y - lp.Y) * invY, (h.Z - lp.Z) * invZ)

		-- idk how stack works in luau, so this ok
		local minX, maxX = math_min(t0.X, t1.X), math_max(t0.X, t1.X)
		local minY, maxY = math_min(t0.Y, t1.Y), math_max(t0.Y, t1.Y)
		local minZ, maxZ = math_min(t0.Z, t1.Z), math_max(t0.Z, t1.Z)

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
	list = {},
	max_time = 0.5,
	max_ticks = Utils.toTicks(0.5),
	teleported_distance = 64,

	-- safe-resolve layer config (see module.Resolve)
	max_range = 1000,        -- studs; hard cap on trace distance
	interp_delay = 0.1,      -- seconds; client interpolation delay added to ping when rewinding
	origin_tolerance = 12,   -- studs; max allowed gap between client origin and the shooter's rewound position
}

module.ClearHistory = function(obj: CompensatedEntity)
	for _, snapshot in pairs(module.history) do
		snapshot[obj] = nil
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

module.ValidateTick = function(clientTick: number): number
	local serverTick = Utils.getTickcount()
	local maxLag = module.max_ticks

	-- todo: calculate lerpTime
	local delay = (serverTick - clientTick) * 2
	clientTick = clientTick - delay

	if clientTick > serverTick or clientTick < (serverTick - maxLag) then
		clientTick = serverTick
	end

	return clientTick
end

module.GetPlayerMatrix = function(player: Player): Matrix?
	local char = player.Character
	local humanoid = char and char:FindFirstChildOfClass("Humanoid")

	if not (humanoid and humanoid.Health > 0) then
		return
	end

	local result = {}

	for _, part in char:GetDescendants() do
		if part:IsA("BasePart") and part.CanQuery then
			result[part] = part.CFrame
		end
	end

	return result
end

module.GetEntityMatrix = function(obj: CompensatedEntity, itself: boolean?): Matrix?
	if not obj then
		return
	end

	if itself and obj:IsA("BasePart") and obj.CanQuery then
		return {
			[obj] = obj.CFrame
		}
	end

	local result = {}

	for _, part in obj:GetDescendants() do
		if part:IsA("BasePart") and part.CanQuery then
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
			clone.Parent = workspace.Effects

			Debris:AddItem(clone, module.max_time)
		end
	end
end

module.ShowBacktrack = function(owner: Player, tick: number)
	for _, player in Players:GetPlayers() do
		if player == owner then
			continue
		end

		local matrix = module.GetEntryAt(tick, player)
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
-- stayed put, otherwise the teleport guard can be trivially evaded.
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

module.Backtrack = function(obj: CompensatedEntity, tick: number): boolean
	local matrix = module.GetMatrix(obj)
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

	if obj:IsA("Player") then
		local prevRecord = module.GetEntryAt(tick - 1, obj)

		-- only compare when we actually have a previous snapshot; otherwise
		-- GetMatrixShift(nil, ...) would error on pairs(nil)
		if prevRecord then
			local shift = module.GetMatrixShift(prevRecord, curRecord :: Matrix, 0.1)

			-- Teleport: discard the now-meaningless pre-teleport history so nobody
			-- can backtrack a shot through the jump, but KEEP the current tick so
			-- the player stays hittable at their new position right away.
			if shift > module.teleported_distance then
				module.ClearHistory(obj)
				module.history[tick][obj] = matrix
			end
		end
	end

	return true
end

module.Run = function()
	local tick = Utils.getTickcount()

	-- create the history bucket for this tick; RecordMatrix refuses to write
	-- into a bucket that does not exist, so without this nothing is ever recorded
	if not module.history[tick] then
		module.history[tick] = {}
	end

	for _, player in Players:GetPlayers() do
		module.Backtrack(player, tick)
	end

	for obj in pairs(module.list) do
		module.Backtrack(obj, tick)
	end

	module.ClearExpired()
end

module.TraceBullet = function(origin: Vector3, direction: Vector3, tick: number, ignore: IgnoreSet?): HitResult?
	local skip = ignore or {}

	local dirUnit = direction.Unit
	local closestHit: HitResult? = nil
	local closestDist = math.huge

	local tickdata = module.history[tick]
	if not tickdata then
		return closestHit
	end

	for obj, matrix in pairs(tickdata) do
		if skip[obj] then
			continue
		end

		for part, CFrame in pairs(matrix) do
			if not (part and part.Parent) then
				continue
			end

			-- use dirUnit so `dist` comes back in studs, consistent with the
			-- Position computed below (origin + dirUnit * dist)
			local hit, dist = Utils.IntersectRayWithOBB(origin, dirUnit, CFrame, part.Size)
			if not dist then
				continue
			end

			if hit and dist < closestDist then
				closestDist = dist
				closestHit = {
					Part = part,
					Instance = obj,

					Position = origin + (dirUnit * dist),
					Distance = dist,
					-- shallow copy so callers can't mutate the live history snapshot
					matrix = table.clone(matrix),
				}
			end
		end
	end

	return closestHit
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
module.ResolveTick = function(player: Player): number
	local serverTick = Utils.getTickcount()
	local rewind = Utils.toTicks(player:GetNetworkPing() + module.interp_delay)

	local tick = serverTick - rewind
	local oldest = serverTick - module.max_ticks

	return math_max(oldest, math_min(serverTick, tick))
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

-- High-level, validated hit resolution. Prefer this over calling TraceBullet
-- directly from a remote handler: it fixes the rewind amount server-side,
-- clamps a spoofed origin to the shooter's real position, caps range, and
-- rejects shots that have no line of sight through the static world.
module.Resolve = function(player: Player, origin: Vector3, direction: Vector3, opts: ResolveOptions?): ResolveResult
	local options = opts or {}
	local tick = module.ResolveTick(player)

	local result: ResolveResult = {
		hit = nil,
		tick = tick,
		originAdjusted = false,
		rejectedByLOS = false,
	}

	if direction.Magnitude < 1e-4 then
		return result
	end
	local dirUnit = direction.Unit

	-- clamp a spoofed origin to where the shooter actually was at this tick
	local shooterMatrix = module.GetEntryAt(tick, player) or module.GetMatrix(player)
	if shooterMatrix then
		local ref = module.GetReferencePosition(shooterMatrix)
		if ref and (origin - ref).Magnitude > module.origin_tolerance then
			origin = ref
			result.originAdjusted = true
		end
	end

	local skip: IgnoreSet = { [player :: CompensatedEntity] = true }
	if options.ignore then
		for obj in pairs(options.ignore) do
			skip[obj] = true
		end
	end

	local range = options.range or module.max_range
	-- TraceBullet re-normalizes direction and returns an unbounded distance, so
	-- the range cap must be enforced here on the returned Distance.
	local hit = module.TraceBullet(origin, dirUnit, tick, skip)
	if hit and hit.Distance > range then
		hit = nil
	end

	if hit and not options.skipLOS and module.IsBlocked(origin, hit.Position, player) then
		hit = nil
		result.rejectedByLOS = true
	end

	result.hit = hit
	return result
end

return module
