# RBX-LagCompensation

Server-side lag compensation (hitbox rewinding / "backtracking") for Roblox shooters, written in strict Luau.

The server records a per-tick history of every tracked instance's part CFrames. When a client reports a shot, the server rewinds the world to the tick the client saw and performs a ray-vs-OBB test against the rewound hitboxes, so hits are judged against what the shooter actually saw rather than the current server state.

## How it works

1. `Run()` is called every server step. It snapshots the CFrames of all players' query-able parts (plus any additional tracked entities) into `history[tick]`, and drops snapshots older than `max_time`.
2. The client timestamps its shot with the server tick it saw and sends it along with the ray.
3. The server clamps that tick into the valid window with `ValidateTick`, then calls `TraceBullet` to hit-test against the rewound snapshot.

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
	local result = LagComp.Resolve(player, origin, direction)
	if result.hit then
		-- result.hit.Instance, result.hit.Part, result.hit.Position, result.hit.Distance
		applyDamage(result.hit.Instance)
	end
end)
```

**Client** — just send where you aimed:

```lua
fireRemote:FireServer(muzzlePosition, aimDirection)
```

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
	skipLOS = false,                    -- set true to skip the world line-of-sight check
})
-- result.hit            : HitResult?  (nil if nothing hit or the hit was rejected)
-- result.tick           : number      (tick the world was rewound to)
-- result.originAdjusted : boolean     (client origin was snapped to the shooter's position)
-- result.rejectedByLOS  : boolean     (a hit existed but static geometry blocked it)
```

## Tracking non-player entities

Players are tracked automatically. To rewind other objects (vehicles, NPCs, moving cover), register them:

```lua
LagComp.AddAdditionalEntity(npcModel)    -- Model or BasePart
LagComp.RemoveAdditionalEntity(npcModel)
```

## API

| Function | Description |
| --- | --- |
| `Resolve(player, origin, direction, opts?) -> ResolveResult` | **Recommended.** Validated hit resolution: server-estimated rewind, origin clamp, range cap and world line-of-sight check. |
| `Run()` | Snapshot all tracked instances for the current tick and expire old snapshots. Call once per server step. |
| `TraceBullet(origin, direction, tick, ignore?) -> HitResult?` | Raw ray-vs-OBB test against the snapshot at `tick`. Trusts its inputs. `ignore` is a set `{ [entity] = true }`. Returns the closest hit or `nil`. |
| `ResolveTick(player) -> number` | Tick to rewind to, from the server's ping measurement + `interp_delay`, clamped to the window. |
| `ValidateTick(clientTick) -> number` | Clamp a client-reported tick into `[serverTick - max_ticks, serverTick]` (used by the raw path, not by `Resolve`). |
| `IsBlocked(from, to, shooter?) -> boolean` | True if static world geometry sits between two points (players/entities/debug parts excluded). |
| `AddAdditionalEntity(obj)` / `RemoveAdditionalEntity(obj)` | Start / stop tracking a non-player `Model` or `BasePart`. |
| `DropEntity(obj)` | Forget an entity and all its history. |
| `ClearHistory(obj)` | Remove an entity from every stored snapshot. |
| `GetEntryAt(tick, obj) -> Matrix?` | The recorded `Matrix` for `obj` at `tick`, if any. |
| `ShowBacktrack(owner, tick)` | Debug: render every other player's rewound hitboxes at `tick`. Requires a `Folder` named `Effects` in `workspace`. |

### Types

```lua
type CompensatedEntity = Player | BasePart
type Matrix = { [BasePart]: CFrame }

type HitResult = {
	Part: BasePart,          -- the part that was hit
	Instance: CompensatedEntity, -- its owner (Player or entity)
	Position: Vector3,       -- hit point = origin + direction.Unit * Distance
	Distance: number,        -- distance in studs
	matrix: Matrix,          -- the rewound snapshot the hit came from
}
```

## Configuration

Set these fields on the returned module before use:

| Field | Default | Description |
| --- | --- | --- |
| `max_time` | `0.5` | Seconds of history to keep. |
| `max_ticks` | `toTicks(0.5)` | History window in ticks; keep in sync with `max_time`. |
| `teleported_distance` | `64` | If a player's largest per-part shift between consecutive ticks exceeds this, their pre-teleport history is discarded (the current tick is kept, so they stay hittable). |
| `max_range` | `1000` | Studs; hard cap on `Resolve` trace distance. |
| `interp_delay` | `0.1` | Seconds of client interpolation delay added to ping when `Resolve` picks the rewind tick. |
| `origin_tolerance` | `12` | Studs; if the client `origin` is farther than this from the shooter's rewound position, `Resolve` snaps it back. |

`tickrate` (default `64`) lives in the internal `Utils` table and must match the rate at which `Run()` is driven and the client computes its tick.

## Notes & limitations

- **Server only.** The module is a singleton; there is one shared history for the whole server.
- **Line of sight is checked against the *current* static world**, not the rewound one. Walls are fine; fast-moving platforms or doors can produce occasional wrong occlusion. Moving cover that needs rewinding should be tracked as an entity and tested separately.
- **Hits snap to the nearest stored tick.** `Resolve` does not interpolate between the two snapshots bracketing the exact client time, so there is up to ~`1/tickrate` s of positional error at high speeds.
- **Tick source is wall-clock based.** Ticks come from `GetServerTimeNow()`, not the frame counter, so at frame rates that don't line up with `tickrate` some tick buckets are skipped. Keep `tickrate` at or below your `Run()` rate.
- **Recorded positions are only as trustworthy as network ownership.** By default a player's own character is client-authoritative, so their history reflects what their client replicated. For competitive integrity set character network ownership to the server and/or validate movement speed; the teleport guard is a coarse backstop, not full anti-cheat.
- **`ShowBacktrack` / debug draw** expect a `workspace.Effects` folder and parent temporary parts there.

## License

MIT © 2026 banan — see [LICENSE](LICENSE).
