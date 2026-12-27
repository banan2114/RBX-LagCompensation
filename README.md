# RBX-LagCompensation

Server-side lag compensation (hitbox rewinding / "backtracking") for Roblox shooters, written in strict Luau.

The server records a per-tick history of every tracked instance's part CFrames. When a client reports a shot, the server rewinds the world to the tick the client saw and performs a ray-vs-OBB test against the rewound hitboxes, so hits are judged against what the shooter actually saw rather than the current server state.

## How it works

1. `Run()` is called every server step. It snapshots the CFrames of all players' query-able parts (plus any additional tracked entities) into a ring buffer of per-tick snapshots, dropping those older than the configured history window (see Configuration).
2. The client sends only the ray. `Resolve` works out the rewind tick from the server's own ping measurement.
3. The two snapshots around that tick are interpolated and the ray is tested against the resulting hitboxes.

`tick` is an integer derived from `workspace:GetServerTimeNow()` at `tickrate` (default 64): `floor(time * tickrate + 0.5)`.

## Installation

Drop `LagCompensation.luau` into `ServerScriptService` (or a server-only module container) and `require` it. It is server-authoritative — do not run it on the client.

## Usage

**Server** — record history and resolve shots:

```lua
local RunService = game:GetService("RunService")
local LagComp = require(path.to.LagCompensation)

RunService.Heartbeat:Connect(function()
	LagComp.Run()
end)

fireRemote.OnServerEvent:Connect(function(player, origin, direction)
	-- remote arguments are client-controlled: check types before use
	if typeof(origin) ~= "Vector3" or typeof(direction) ~= "Vector3" then
		return
	end
	local result = LagComp.Resolve(player, origin, direction)
	if result.invalidShooter or not result.hit then
		return
	end
	-- result.hit.Instance, result.hit.Part, result.hit.Position, result.hit.Distance
	applyDamage(result.hit.Instance)
end)
```

**Client** — just send where you aimed:

```lua
local camera = workspace.CurrentCamera
local cf = camera:GetRenderCFrame()
fireRemote:FireServer(cf.Position, cf.LookVector) -- first person: camera sits at the head
```

In third person, sending the camera position often lands farther than
`origin_tolerance` from the character (and behind walls the camera sees
through). Send the muzzle/tool position instead, or pass a per-shot
`{originTolerance = ...}` — the line-of-sight check from the body to the
origin still applies, so a larger tolerance cannot be used to shoot
through walls.

`Resolve` fixes the rewind amount from the server's own ping measurement, so the
client does **not** send a timestamp. It also clamps a spoofed `origin` to the
shooter's real position, caps range, and rejects shots with no line of sight —
see [Safe resolution](#safe-resolution). Still enforce damage, fire rate and
ammo on the server yourself.

### Safe resolution

`Resolve` is the recommended entry point. `TraceBullet` is the raw primitive it
is built on and trusts its inputs completely — only call it directly if you are
doing your own validation.

```lua
local result = LagComp.Resolve(player, origin, direction, {
	ignore  = { [otherEntity] = true }, -- extra entities to skip (shooter always skipped)
	range   = 500,                      -- override module.max_range for this shot
	originTolerance = 20,               -- override module.origin_tolerance for this shot
	skipLOS = false,                    -- set true to skip the world line-of-sight check
})
-- result.hit            : HitResult?  (nil if nothing hit or the hit was rejected)
-- result.tick           : number      (tick the world was rewound to)
-- result.originAdjusted : boolean     (client origin was snapped to the shooter's position)
-- result.rejectedByLOS  : boolean     (a hit existed but static geometry blocked it)
-- result.invalidShooter : boolean     (shooter had no living character; shot refused)
```

## Tracking non-player entities

Players are tracked automatically. To rewind other objects (vehicles, NPCs, moving cover), register them:

```lua
LagComp.AddAdditionalEntity(npcModel)    -- Model or BasePart
LagComp.RemoveAdditionalEntity(npcModel)
```

Tracked entities must be parented into the game. Destroying an entity — or despawning it by setting its `Parent` to `nil` — drops it from tracking automatically (its history is erased); register it again after parenting it back in if it should be tracked again.

## API

| Function | Description |
| --- | --- |
| `Resolve(player, origin, direction, opts?) -> ResolveResult` | **Recommended.** Validated hit resolution: server-estimated rewind, origin clamp, range cap and world line-of-sight check. |
| `ResolveMany(player, origin, directions, opts?) -> {ResolveResult}` | Like `Resolve`, but validates the shooter/origin once and traces many directions at the same tick (shotgun pellets). One result per direction, in order. |
| `Configure({tickrate?, historySeconds?})` | One-call setup: sets `tickrate` (clamped 8..240) and the history window (`max_time` + `max_ticks`, clamped 0.1..2 s) together. Call before the first `Run()`. |
| `InvalidatePartCache(obj)` | Drop the cached part list for a character/entity root (automatic on descendant add/remove in-game); also resamples part sizes used for the internal bounding spheres. |
| `Run()` | Snapshot all tracked instances for the current tick and expire old snapshots. Call once per server step. |
| `TraceBullet(origin, direction, tick, ignore?) -> HitResult?` | Raw ray-vs-OBB test against the world interpolated to `tick` (may be fractional). Trusts its inputs. `ignore` is a set `{ [entity] = true }`. Returns the closest hit or `nil`. |
| `ResolveTick(player) -> number` | Fractional tick to rewind to: server time minus (smoothed ping + `interp_delay`), clamped to the window. Ping is an exponential moving average sampled in `Run()` (~0.25 s), so spikes do not jerk the rewind. |
| `ValidateTick(clientTick) -> number` | Clamp a client-reported tick into `[serverTick - max_ticks, serverTick]` (used by the raw path, not by `Resolve`). |
| `IsBlocked(from, to, shooter?) -> boolean` | True if static world geometry sits between two points (players/entities/debug parts excluded). |
| `AddAdditionalEntity(obj)` / `RemoveAdditionalEntity(obj)` | Start / stop tracking a non-player `Model` or `BasePart`. |
| `DropEntity(obj)` | Forget an entity and all its history. |
| `ClearHistory(obj)` | Remove an entity from every stored snapshot. |
| `GetEntryAt(tick, obj) -> Matrix?` | The raw recorded `Matrix` for `obj` at exactly `tick`, if any. |
| `SampleAt(tick, obj) -> Matrix?` | Interpolated `Matrix` for `obj` at `tick`; works for ticks that have no snapshot of their own. Outside the stored window it clamps to the nearest snapshot within `max_ticks`, otherwise returns `nil`. |
| `ShowBacktrack(owner, tick)` | Debug: render every other player's rewound hitboxes at `tick`. Requires a `Folder` named `Effects` in `workspace`. |

### Types

```lua
type CompensatedEntity = Player | BasePart | Model
type Matrix = { [BasePart]: CFrame }

type HitResult = {
	Part: BasePart,          -- the part that was hit
	Instance: CompensatedEntity, -- its owner (Player or entity)
	Position: Vector3,       -- hit point = origin + direction.Unit * Distance
	Distance: number,        -- distance in studs
	matrix: Matrix,          -- the rewound snapshot the hit came from
}
```

## Scope & boundaries

The library does one thing: record snapshots and resolve hitscan shots against rewound poses. It intentionally does not handle aim-direction validation against the camera/facing (do that in your weapon handler if your game needs it), fire rate/ammo/reload, damage/armor/team rules, movement anti-cheat or network ownership, or projectile simulation.

At its boundary, `Resolve`/`ResolveMany` refuse malformed shots (non-`Vector3` or non-finite `origin`/`direction`) with a normal no-hit result instead of erroring. `TraceBullet` is a raw primitive and trusts its inputs — validate before calling it with client-supplied values. `Configure` clamps `tickrate` to 8..240 and the history window to 0.1..2 s, and the effective origin tolerance (including the per-shot override) is clamped to 128 studs.

## Configuration

Set these fields on the returned module before use:

| Field | Default | Description |
| --- | --- | --- |
| `max_time` | `0.5` | Seconds of history to keep. |
| `max_ticks` | `toTicks(0.5)` | History window in ticks; keep in sync with `max_time`. |
| `teleported_distance` | `64` | If a tracked entity's reference point (root for players, the part itself for BasePart entities) moves farther than this between two snapshots, it counts as a teleport: nothing is interpolated through the jump. Older snapshots are kept. |
| `max_range` | `1000` | Studs; hard cap on `Resolve` trace distance. |
| `interp_delay` | `0.1` | Seconds of client interpolation delay added to ping when `Resolve` picks the rewind tick. |
| `origin_tolerance` | `12` | Studs; `origin` must be this close to where the shooter is, or recently was, with a clear path from their body. Otherwise `Resolve` snaps it to their current position. Override per shot with `ResolveOptions.originTolerance` (e.g. third-person cameras); the effective value is clamped to 128 studs. |
| `partFilter` | `nil` | Optional `(part: BasePart) -> boolean`, consulted for every recorded part on top of `CanQuery`. Return `false` to keep parts (accessories, held tools, purely cosmetic parts) out of the hitboxes. Set before use; it runs inside `Run()`, so keep it cheap and non-erroring. Part lists are cached per character/entity and invalidated automatically when descendants are added or removed (`module.InvalidatePartCache(obj)` forces it). |

`tickrate` (default `64`, clamped to 8..240 by `Configure`) is mirrored from `module.tickrate` into the internal `Utils` table on every `Run()`; set it with `Configure({tickrate = ...})` (or the module field) before the first `Run()`. Calling `Run()` at a lower rate than `tickrate` still works — poses interpolate across the gaps — but movement sampling gets coarser.

## Notes & limitations

- **Server only.** The module is a singleton; there is one shared history for the whole server.
- **Line of sight is checked against the *current* static world**, not the rewound one. Walls are fine; fast-moving platforms or doors can produce occasional wrong occlusion. Moving cover that needs rewinding should be tracked as an entity and tested separately.
- **The rewind tick is fractional**, but it is still an estimate: it assumes in/out network delay is symmetric and the client adds exactly `interp_delay` of interpolation, and the smoothed ping lags real ping changes by a few hundred milliseconds after a step change.
- **Tick source is wall-clock based.** Ticks come from `GetServerTimeNow()`, not the frame counter, so some ticks have no snapshot. Hits are interpolated across the gap, but a lower `Run()` rate still means coarser movement.
- **Recorded positions are only as trustworthy as network ownership.** By default a player's own character is client-authoritative, so their history reflects what their client replicated. For competitive integrity set character network ownership to the server and/or validate movement speed; the teleport guard is a coarse backstop, not full anti-cheat.
- **`ShowBacktrack` / debug draw** expect a `workspace.Effects` folder and parent temporary parts there; without one they warn once and draw nothing.
- **No hits at all?** Check, in order: `Run()` runs on the server every `Heartbeat`; character parts have `CanQuery = true` (parts failing `partFilter` are also skipped); the shooter has a living character (`result.invalidShooter`); `result.originAdjusted` — the client origin was snapped because it was too far from the shooter's body or behind geometry (see `origin_tolerance`).
- **Shots land where the target *was*:** tune `interp_delay` against how your client actually renders remote players; the rewind is the smoothed `GetNetworkPing()` (round trip, sampled in `Run()`) + `interp_delay`, clamped to the history window, so very high ping players are under-compensated once they hit the window cap.

## Tests

`LUAU=/path/to/luau tests/run.sh` runs the specs against a mocked Roblox API using the [Luau CLI](https://github.com/luau-lang/luau/releases).

## License

MIT © 2026 banan — see [LICENSE](LICENSE).
