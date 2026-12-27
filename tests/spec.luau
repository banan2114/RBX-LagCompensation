local FWD = V.n(0, 0, 1)
local ORIGIN = V.n(0, 0, 0)
local failed = 0

local function test(name, fn)
	reset(M)
	M.pingSmooth = {}
	M.partCache, M.partCacheConns = {}, {}
	M.partInfo = {}
	local ok, err = pcall(fn)
	if not ok then failed += 1 end
	print((if ok then "ok    " else "FAIL  ") .. name .. (if ok then "" else "  -> " .. tostring(err)))
end

for _, hz in { 20, 30, 60, 64, 128 } do
	test("no shots lost to missing ticks at " .. hz .. " Hz", function()
		local s = player("S", ORIGIN)
		player("T", V.n(0, 0, 50))
		math.randomseed(1)
		run(M, 60, hz)
		local missed = 0
		for _ = 1, 2000 do
			run(M, 1, hz / (1 + (math.random() - 0.5) * 0.1))
			s.ping = math.random() * 0.4
			if not M.Resolve(s, ORIGIN, FWD).hit then missed += 1 end
		end
		assert(missed == 0, missed .. " missed")
	end)
end

test("moving target is interpolated to the rewound time", function()
	player("T", ORIGIN)
	local t, start = PLAYERS[1], NOW
	run(M, 40, 30, function() moveto(t, V.n((NOW - start) * 100, 0, 50)) end)
	local tick = math.floor(NOW * 64) - 10
	for i = 0, 9 do
		local want = ((tick + i / 10) / 64 - start) * 100
		local hit = M.TraceBullet(V.n(want, 0, 0), FWD, tick + i / 10)
		assert(hit, "missed")
		assert(math.abs(hit.matrix[t.Character.kids[2]].Position.X - want) < 0.01, "wrong pose")
	end
end)

test("bad ticks return nil", function()
	player("T", V.n(0, 0, 50))
	run(M, 60, 64)
	for _, bad in { 0, 0 / 0, math.huge, -math.huge } do
		assert(M.TraceBullet(ORIGIN, FWD, bad) == nil)
	end
end)

test("shooter without a living character is refused", function()
	local s = player("S", ORIGIN)
	player("T", V.n(0, 0, 50))
	run(M, 60, 64)
	assert(M.Resolve(s, ORIGIN, FWD).hit)
	s.Character.kids[1].Health = 0
	local r = M.Resolve(s, V.n(0, 0, 40), FWD)
	assert(not r.hit and r.invalidShooter, "dead shooter")
	s.Character = nil
	run(M, 60, 64)
	assert(not M.Resolve(s, V.n(0, 0, 40), FWD).hit, "no character")
end)

test("origin cannot be moved into or behind a wall", function()
	local s = player("S", ORIGIN)
	player("T", V.n(0, 0, 50))
	table.insert(WALLS, part("Wall", wsroot, V.n(0, 0, 5), V.n(100, 100, 4)))
	run(M, 60, 64)
	for _, z in { 0, 5, 8 } do
		assert(not M.Resolve(s, V.n(0, 0, z), FWD).hit, "through wall from z=" .. z)
	end
end)

test("origin cannot be moved behind tracked cover", function()
	local s = player("S", ORIGIN)
	player("T", V.n(0, 0, 50))
	local cover = part("Cover", wsroot, V.n(0, 0, 5), V.n(100, 100, 4))
	table.insert(WALLS, cover)
	M.AddAdditionalEntity(cover)
	run(M, 60, 64)
	local r = M.Resolve(s, V.n(0, 0, 8), FWD)
	assert(r.hit and r.hit.Instance == cover)
end)

test("muzzle over low cover is accepted", function()
	local s = player("S", ORIGIN)
	player("T", V.n(0, 1.5, 50))
	table.insert(WALLS, part("Crate", wsroot, V.n(0, -1, 1.5), V.n(10, 4, 1))) -- top at y=1
	run(M, 60, 64)
	local r = M.Resolve(s, V.n(0, 1.5, 3), FWD)
	assert(r.hit and not r.originAdjusted)
end)

test("BasePart entity is recorded and stops bullets", function()
	local s = player("S", ORIGIN)
	player("T", V.n(0, 0, 50))
	local cover = part("Cover", wsroot, V.n(0, 0, 20), V.n(10, 10, 2))
	local child = part("Child", cover, V.n(30, 0, 20))
	table.insert(WALLS, cover)
	M.AddAdditionalEntity(cover)
	run(M, 60, 64)
	local r = M.Resolve(s, ORIGIN, FWD)
	assert(r.hit and r.hit.Instance == cover)
	assert(r.hit.matrix[child], "child parts must still be tracked")
end)

test("fast shooter keeps its origin; far origin snaps to the live position", function()
	for _, speed in { 16, 60, 120, 300 } do
		reset(M)
		local s, x = player("S", ORIGIN, 0.2), 0
		run(M, 64, 60, function() x += speed / 60; moveto(s, V.n(x, 0, 0)) end)
		assert(not M.Resolve(s, V.n(x, 0, 0), FWD).originAdjusted, "speed " .. speed)
		player("T", V.n(x, 0, 50))
		run(M, 40, 60)
		local r = M.Resolve(s, V.n(x, 500, 0), FWD)
		assert(r.originAdjusted and r.hit, "snap")
	end
end)

test("shooter cannot fire from where it stood before a teleport", function()
	local s = player("S", ORIGIN)
	player("T", V.n(0, 0, 50))
	run(M, 60, 64)
	moveto(s, V.n(1000, 0, 0))
	assert(M.Resolve(s, ORIGIN, FWD).originAdjusted, "before next Run")
	run(M, 2, 64)
	assert(M.Resolve(s, ORIGIN, FWD).originAdjusted, "after Run")
end)

test("flinging a part or blinking does not make a player unhittable", function()
	local s = player("S", ORIGIN)
	local t = player("T", V.n(0, 0, 50))
	local extra = part("Handle", t.Character, V.n(0, 0, 50))
	run(M, 60, 64)
	for i = 1, 200 do
		run(M, 1, 64, function()
			if i % 4 == 0 then extra.CFrame = cf(V.n(if i % 8 == 0 then 0 else 100, 900, 50)) end
		end)
		assert(M.Resolve(s, ORIGIN, FWD).hit, "missed at " .. i)
	end
end)

test("no ghost hitbox in the middle of a teleport", function()
	local t = player("T", V.n(0, 0, 50))
	run(M, 30, 30)
	moveto(t, V.n(200, 0, 50))
	run(M, 5, 30)
	local now = NOW * 64
	for i = 0, 3000 do
		assert(not M.TraceBullet(V.n(100, 0, 0), FWD, now - i / 100), "ghost")
	end
	assert(M.TraceBullet(V.n(200, 0, 0), FWD, now) and M.TraceBullet(ORIGIN, FWD, now - 20))
end)

test("no ghost hitbox in the middle of a tracked entity teleport", function()
	local cover = part("Cover", wsroot, V.n(0, 0, 50))
	M.AddAdditionalEntity(cover)
	run(M, 30, 30)
	cover.CFrame = cf(V.n(200, 0, 50))
	run(M, 5, 30)
	local now = NOW * 64
	for i = 0, 3000 do
		assert(not M.TraceBullet(V.n(100, 0, 0), FWD, now - i / 100), "ghost")
	end
	assert(M.TraceBullet(V.n(200, 0, 0), FWD, now) and M.TraceBullet(ORIGIN, FWD, now - 20))
end)

test("destroyed tracked entity is dropped", function()
	local cover = part("Cover", wsroot, V.n(0, 0, 50))
	M.AddAdditionalEntity(cover)
	run(M, 5, 64)
	cover:Destroy()
	run(M, 2, 64)
	assert(next(M.list) == nil, "entity still tracked")
end)

test("per-shot originTolerance accepts a clear far origin but not through a wall", function()
	local s = player("S", ORIGIN)
	player("T", V.n(0, 0, 50))
	run(M, 60, 64)
	local far = V.n(0, 0, 30) -- beyond the default tolerance, clear path
	local def = M.Resolve(s, far, FWD)
	assert(def.originAdjusted, "default tolerance should snap")
	local wide = M.Resolve(s, far, FWD, {originTolerance = 40})
	assert(wide.hit and not wide.originAdjusted, "wide tolerance should keep the origin")
	table.insert(WALLS, part("Wall", wsroot, V.n(0, 0, 5), V.n(100, 100, 4)))
	local thru = M.Resolve(s, far, FWD, {originTolerance = 40})
	assert(not thru.hit and thru.originAdjusted, "still cannot shoot through the wall")
end)

test("partFilter excludes parts from the hitboxes", function()
	local sh = player("S", ORIGIN)
	local t = player("T", V.n(0, 0, 50))
	local acc = part("Handle", t.Character, V.n(0, 0, 25))
	M.partFilter = function(part) return part.Name ~= "Handle" end
	run(M, 60, 64)
	local skipped = M.Resolve(sh, ORIGIN, FWD)
	M.partFilter = nil
	run(M, 64, 64)
	local recorded = M.Resolve(sh, ORIGIN, FWD)
	assert(skipped.hit and skipped.hit.Instance == t and not skipped.hit.matrix[acc], "filtered accessory must not block or be recorded")
	assert(recorded.hit and recorded.hit.matrix[acc], "unfiltered accessory must be recorded")
end)

test("ResolveMany validates once and traces each pellet", function()
	local sh = player("S", ORIGIN)
	local t1 = player("T1", V.n(0, 0, 50))
	local t2 = player("T2", V.n(10, 0, 50))
	run(M, 60, 64)
	local results = M.ResolveMany(sh, V.n(0, 0, 500), {V.n(0, 0, 1), V.n(10, 0, 50), V.n(0, 0, 0)})
	assert(#results == 3, "one result per direction")
	assert(results[1].hit and results[1].hit.Instance == t1 and results[1].originAdjusted, "pellet 1")
	assert(results[2].hit and results[2].hit.Instance == t2, "pellet 2")
	assert(not results[3].hit, "zero direction never hits")
	sh.Character = nil
	local dead = M.ResolveMany(sh, ORIGIN, {FWD, FWD})
	assert(#dead == 2 and dead[1].invalidShooter and dead[2].invalidShooter and not dead[1].hit, "invalid shooter refuses every pellet")
end)

test("Configure sets tickrate and history window together", function()
	M.Configure({tickrate = 10, historySeconds = 1})
	local serverTick, maxTicks = M.ValidateTick(math.huge), M.max_ticks
	M.Configure({tickrate = 64, historySeconds = 0.5})
	assert(serverTick == math.floor(NOW * 10 + 0.5), serverTick)
	assert(maxTicks == 10, maxTicks)
	assert(M.max_ticks == 32, "restored")
end)

test("DrawMatrix without an Effects folder does not error", function()
	local t = player("T", ORIGIN)
	run(M, 5, 64)
	local matrix = M.SampleAt(math.floor(NOW * 64), t)
	assert(matrix, "snapshot exists")
	M.DrawMatrix(matrix) -- mock workspace has no Effects child: warn + skip, never throw
end)

test("unparented (despawned) entity is dropped and no longer hittable", function()
	local npc = new("Model", "NPC", wsroot)
	part("HumanoidRootPart", npc, V.n(0, 0, 50))
	M.AddAdditionalEntity(npc)
	run(M, 30, 64)
	assert(M.TraceBullet(ORIGIN, FWD, math.floor(NOW * 64)), "tracked before despawn")
	npc.Parent = nil
	run(M, 2, 64)
	assert(next(M.list) == nil, "entity still tracked")
	assert(not M.TraceBullet(ORIGIN, FWD, math.floor(NOW * 64)), "ghost hitbox after despawn")
end)

test("ray grazing exactly along a face plane still hits", function()
	local t = player("T", V.n(0, 0, 50)) -- HumanoidRootPart faces at x = +-1
	run(M, 30, 64)
	local tick = math.floor(NOW * 64)
	local graze = M.TraceBullet(V.n(1, 0, 0), FWD, tick)
	assert(graze and graze.Part.Name == "HumanoidRootPart", "grazing ray missed")
	assert(not M.TraceBullet(V.n(2, 0, 0), FWD, tick), "parallel ray outside the slab must miss")
end)

test("ResolveTick smooths ping spikes and returns fractional ticks", function()
	local sh = player("S", ORIGIN, 0.05)
	run(M, 64, 64)
	local before = M.ResolveTick(sh)
	sh.ping = 0.4 -- spike
	run(M, 2, 64)
	local afterSpike = M.ResolveTick(sh)
	local rawTick = NOW * 64 - (0.4 + M.interp_delay) * 64
	run(M, 64, 64)
	local settled = M.ResolveTick(sh)
	assert(math.abs(before % 1) > 0.1, "tick should be fractional, got " .. tostring(before))
	assert(before > afterSpike, "rewind should grow after the spike")
	assert(afterSpike > rawTick + 4, "brief spike must be smoothed, not fully rewound")
	assert(math.abs(settled - (NOW * 64 - (0.4 + M.interp_delay) * 64)) < 2, "smoothed ping should converge to the new level")
end)

test("part cache picks up parts added after the first snapshot", function()
	local sh = player("S", ORIGIN)
	local t = player("T", V.n(0, 0, 50))
	run(M, 30, 64)
	assert(M.partCache[t.Character] ~= nil, "cache should be built")
	local acc = part("Handle", t.Character, V.n(0, 0, 25)) -- fires DescendantAdded in the mock
	assert(M.partCache[t.Character] == nil, "adding a descendant must invalidate the cache")
	run(M, 64, 64)
	local res = M.Resolve(sh, ORIGIN, FWD)
	assert(res.hit and res.hit.matrix[acc], "newly added part should be recorded")
	acc:Destroy() -- fires DescendantRemoving on the character in the mock
	assert(M.partCache[t.Character] == nil, "removing a descendant must invalidate the cache")
end)

test("Resolve refuses malformed vectors instead of erroring", function()
	local sh = player("S", ORIGIN)
	player("T", V.n(0, 0, 50))
	run(M, 30, 64)
	assert(not M.Resolve(sh, "oops", FWD).hit, "string origin")
	assert(not M.Resolve(sh, ORIGIN, V.n(0 / 0, 0, 0)).hit, "NaN direction")
	assert(not M.Resolve(sh, V.n(0, 0, math.huge), FWD).hit, "infinite origin")
	local many = M.ResolveMany(sh, ORIGIN, {FWD, "bad"})
	assert(many[1].hit and not many[2].hit, "ResolveMany per-pellet guard")
	local badOrigin = M.ResolveMany(sh, "bad", {FWD})
	assert(not badOrigin[1].hit and not badOrigin[1].invalidShooter, "malformed origin is not an invalid shooter")
end)

test("Configure and originTolerance are clamped to sane bounds", function()
	local sh = player("S", ORIGIN)
	player("T", V.n(0, 0, 250))
	M.Configure({tickrate = 100000, historySeconds = 100})
	local tickrate, maxTicks = M.tickrate, M.max_ticks
	M.Configure({tickrate = 64, historySeconds = 0.5})
	run(M, 30, 64)
	local wide = M.Resolve(sh, V.n(0, 0, 200), FWD, {originTolerance = 100000})
	assert(tickrate == 240, "tickrate clamped, got " .. tostring(tickrate))
	assert(maxTicks == 480, "history clamped to 2s at 240Hz, got " .. tostring(maxTicks))
	assert(wide.originAdjusted, "tolerance override clamped to 128 < 200, so origin snaps")
end)

test("entries recorded via RecordMatrix still trace (fallback)", function()
	local sh = player("S", ORIGIN)
	local t = player("T", V.n(0, 0, 50))
	run(M, 30, 64)
	local tick = M.ValidateTick(math.huge)
	local matrix = M.GetPlayerMatrix(t)
	assert(matrix ~= nil, "live matrix expected")
	assert(M.RecordMatrix(t, tick, matrix), "manual record into a live bucket should succeed")
	local res = M.Resolve(sh, ORIGIN, FWD)
	assert(res.hit and res.hit.Instance == t, "manual entry should still hit")
end)

test("PlayerRemoving clears per-player state", function()
	local p = player("S", ORIGIN)
	M.pingSmooth[p] = 0.5
	PS.PlayerRemoving:Fire(p)
	assert(M.pingSmooth[p] == nil, "pingSmooth entry should be cleared on leave")
end)

test("ValidateTick clamps", function()
	local now = math.floor(NOW * 64 + 0.5)
	for _, lag in { 0, 3, 11, 32 } do assert(M.ValidateTick(now - lag) == now - lag) end
	assert(M.ValidateTick(now - 100) == now - M.max_ticks and M.ValidateTick(now + 5) == now)
end)

test("history does not grow", function()
	local t = player("T", ORIGIN)
	run(M, 100, 60)
	local recent = M.ValidateTick(math.huge)
	run(M, 1000, 60)
	assert(M.GetEntryAt(recent, t) == nil, "snapshots older than the window should be expired")
	assert(M.GetEntryAt(M.ValidateTick(math.huge), t) ~= nil, "recent snapshot should still exist")
end)

if failed > 0 then error(failed .. " test(s) failed") end
print("all passed")
