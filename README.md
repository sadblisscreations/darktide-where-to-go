# Where To Go — a Darktide mod

A glowing line on the floor that leads you to the current objective, then to where the mission
ends. It switches on by itself in every mission: no commands, no chat messages.

- **Follows the level itself.** Each mission's route is baked from the game's own navigation mesh and fitted to the level's 3D collision. The line goes around walls, props and railings instead of through them, climbs stairs and ramps, and stops at an objective's face rather than inside it.
- **Checks the world live.** Every piece of line is tested against the physics world as you play. If something solid stands across the way with no way round, the trail stops there and comes back once the way opens. Doors and event gates count as the way through, so the trail carries on past them.
- **Goes round walls the game's own route runs through.** In a few places the game's route crosses solid scenery a player can't pass, such as the tall fence on `hm_complex` that enemies climb over. The bake finds the walkable way round each one, and the trail takes it whenever the wall is really there. If an event removes the wall, the trail goes straight through again.
- **Green when you're on track, red when you're not.** While you move along the trail it turns green. Head the opposite way and it turns red. Stand still and it shows its normal colour.
- **Leads you back.** If you wander off the route, it guides you back to it.
- **Takes your run's road.** Where a mission's route forks, the mod asks the game which road this run uses.
- **Starts each objective's way where you'd really walk off.** The way to each objective begins at the route point you'd reach by walking, worked out on the navmesh offline. It's not the nearest point in a straight line, which can be through a wall or on another floor. The trail ends right where that way begins.
- **Knows which part of the route you're on.** On stacked floors and in rooms beside the route, a baked map from the navmesh keeps the trail from starting on a part of the route you can't walk to. Where the route runs out to a dead end and back along the same corridor, the trail follows the way back once you turn round.
- **Stairs, not ledges.** The trail only walks where the game's navmesh itself connects the floor (steps of at most 0.5 m). Where the game's route drops off a ledge but stairs or a ramp lead down close by, the trail takes the stairs. It only leads you off a ledge where there is no walkable way down, or where the way down goes through a door that may be shut.
- **No holes.** The trail carries on past lifts, drops and rides such as the moving platform on `core_research`. Short walkable joins between the game's route sections are walked, not skipped.

## Install

1. Install the Darktide Mod Loader and the Darktide Mod Framework (DMF).
2. Copy the `where_to_go` folder into `Warhammer 40,000 DARKTIDE\mods\`.
3. Add a line `where_to_go` to `mods\mod_load_order.txt`.
4. Start the game. The trail appears when a mission starts.

## Settings

All in the game's Options → Mod Options → Where To Go:

| Setting | Default |
|---|---|
| Show / hide trail | keybind (unset) |
| Lead to the current objective | on (off = always lead to the mission end) |
| Style | Glowing line (also: Magic trail, Arrows, Floor discs) |
| Trail colour / off-route hint colour | gold / white |
| Green when on track, red when going the wrong way | on |
| Trail length, line width, light pulse | 40 m, 0.25, on |

## Files

| Path | What it is |
|---|---|
| `where_to_go/where_to_go.mod` | Mod entry point for DMF |
| `where_to_go/scripts/mods/where_to_go/where_to_go.lua` | Main logic: target choice, live wall checks, drawing, heading colours |
| `where_to_go/scripts/mods/where_to_go/route.lua` | Route maths: locating you on the route, the trail ahead, legs to objectives |
| `where_to_go/scripts/mods/where_to_go/nav.lua` | Floor pathfinding (A* plus a pull-taut funnel) on navmesh triangles |
| `where_to_go/scripts/mods/where_to_go/draw.lua`, `magic.lua` | Line drawing: the glowing line and the Magic trail |
| `where_to_go/scripts/mods/where_to_go/maps/*.lua` | Each mission's baked journey: route, intro, extraction stretch, objective legs, joins between route sections, and the section fix map |
| `where_to_go/scripts/mods/where_to_go/map_data.lua` | Spawn points, mission ends and routes for every mission |

The files in `maps/` and `map_data.lua` were generated from Darktide's own game files (navigation
mesh, level collision and mission routes). Darktide and its content belong to Fatshark.

## Licence

The mod's code is released under the [MIT licence](LICENSE). The licence does not cover
Darktide's own content, including the game data the files above were generated from.
