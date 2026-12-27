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

fireRemote.OnServerEvent:Connect(function(player, origin, direction, clientTick)
	local tick = LagComp.ValidateTick(clientTick)
	local hit = LagComp.TraceBullet(origin, direction, tick, { player })
	if hit then
		-- hit.Instance, hit.Part, hit.Position, hit.Distance
		applyDamage(hit.Instance)
	end
end)
```

**Client** — timestamp the shot with the tick you saw:

```lua
local TICKRATE = 64
local tick = math.floor(workspace:GetServerTimeNow() * TICKRATE + 0.5)
fireRemote:FireServer(origin, direction, tick)
```

Never trust client-supplied `origin`/`direction` for anything but the rewind test — validate damage, fire rate and range on the server.

## Tracking non-player entities

Players are tracked automatically. To rewind other objects (vehicles, NPCs, moving cover), register them:

```lua
LagComp.AddAdditionalEntity(npcModel)    -- Model or BasePart
LagComp.RemoveAdditionalEntity(npcModel)
```

## API

| Function | Description |
| --- | --- |
| `Run()` | Snapshot all tracked instances for the current tick and expire old snapshots. Call once per server step. |
| `TraceBullet(origin, direction, tick, ignore?) -> HitResult?` | Ray-vs-OBB test against the snapshot at `tick`. `ignore` is a set `{ [entity] = true }` (or array) of entities to skip. Returns the closest hit or `nil`. |
| `ValidateTick(clientTick) -> number` | Clamp a client-reported tick into `[serverTick - max_ticks, serverTick]`. |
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
| `teleported_distance` | `64` | If a player's average per-part shift between consecutive ticks exceeds this, their history is dropped (teleport guard). |

`tickrate` (default `64`) lives in the internal `Utils` table and must match the rate at which `Run()` is driven and the client computes its tick.

## Notes & limitations

- **Server only.** The module is a singleton; there is one shared history for the whole server.
- **`ValidateTick` is a simple heuristic.** It does not yet account for client interpolation/lerp delay (`-- todo` in source), so the rewind amount is approximate.
- **Tick source is wall-clock based.** Ticks come from `GetServerTimeNow()`, not the frame counter, so at frame rates that don't line up with `tickrate` some tick buckets are skipped. Keep `tickrate` at or below your `Run()` rate.
- **`ShowBacktrack` / debug draw** expect a `workspace.Effects` folder and parent temporary parts there.

## License

MIT © 2026 banan — see [LICENSE](LICENSE).
