-- Drawing for Where To Go: chevrons as world lines (default) or projected floor discs (fallback).
local mod = get_mod("where_to_go")

local Draw = {}

local sqrt = math.sqrt

-- Floor-disc fallback uses the same decal and package as the Danger Zone mod.
local DECAL_UNIT = "content/levels/training_grounds/fx/decal_aoe_indicator"
local DECAL_PACKAGE = "content/levels/training_grounds/missions/mission_tg_basic_combat_01"
local DECAL_POOL = 24
local HIDDEN_Z = -10000

local S = {
	world = nil,
	line_object = nil,
	decals = {},
	decal_world = nil,
	package_state = nil, -- nil | "loading" | "loaded" | "failed"
	used_decals = 0,
	lines = 0,
}

local function valid_world(world)
	return world ~= nil and Managers.world ~= nil
end

-- ------------------------------------------------------------------ lines

function Draw.begin(world)
	if S.world ~= world then
		S.line_object = nil
		S.world = world
	end
	if not S.line_object then
		local ok, lo = pcall(World.create_line_object, world, false)
		if not ok or not lo then
			return false
		end
		S.line_object = lo
	end
	LineObject.reset(S.line_object)
	S.lines = 0
	return true
end

-- One chevron centred at (x, y, z) pointing along (dx, dy, dz).
-- side_x/side_y: horizontal vector used for vertical (lift) arrows so they face the player.
function Draw.chevron(x, y, z, dx, dy, dz, size, color, strokes, thickness, side_x, side_y)
	local lo = S.line_object
	if not lo then
		return
	end
	local hl = sqrt(dx * dx + dy * dy)
	local fx, fy, fz, px, py
	if hl > 0.25 * math.abs(dz) and hl > 1e-4 then
		-- lie flat on the floor, tilted to follow slopes and stairs
		local slope = dz / hl
		if slope > 0.7 then slope = 0.7 elseif slope < -0.7 then slope = -0.7 end
		fx, fy, fz = dx / hl, dy / hl, slope
		px, py = -fy, fx
	else
		fx, fy, fz = 0, 0, (dz >= 0) and 1 or -1
		px, py = side_x or 1, side_y or 0
	end
	local h = size * 0.5
	strokes = strokes or 1
	for i = 0, strokes - 1 do
		local o = (strokes > 1) and (i / (strokes - 1) - 0.5) * thickness or 0
		local cx, cy, cz = x + fx * o, y + fy * o, z + fz * o
		local tip = Vector3(cx + fx * h, cy + fy * h, cz + fz * h)
		local bx, by, bz = cx - fx * h, cy - fy * h, cz - fz * h
		LineObject.add_line(lo, color, Vector3(bx + px * h, by + py * h, bz), tip)
		LineObject.add_line(lo, color, Vector3(bx - px * h, by - py * h, bz), tip)
		S.lines = S.lines + 2
	end
end

-- One stretch of the glowing band a -> b: parallel strands at the given sideways offsets, each
-- with its own colour (bright core, darker edges), lying on the floor.
-- sx, sy (optional): the sideways direction, for a band going straight up (a ladder).
function Draw.band(ax, ay, az, bx, by, bz, offsets, colours, sx, sy)
	local lo = S.line_object
	if not lo then
		return
	end
	local px, py = sx, sy
	if not px then
		local dx, dy = bx - ax, by - ay
		local l = sqrt(dx * dx + dy * dy)
		if l < 1e-4 then
			return
		end
		px, py = -dy / l, dx / l
	end
	for i = 1, #offsets do
		local o = offsets[i]
		LineObject.add_line(lo, colours[i], Vector3(ax + px * o, ay + py * o, az), Vector3(bx + px * o, by + py * o, bz))
	end
	S.lines = S.lines + #offsets
end

-- One plain line (the magical trail is built from these).
function Draw.line(ax, ay, az, bx, by, bz, colour)
	local lo = S.line_object
	if not lo then
		return
	end
	LineObject.add_line(lo, colour, Vector3(ax, ay, az), Vector3(bx, by, bz))
	S.lines = S.lines + 1
end

function Draw.finish()
	if S.line_object and S.world then
		LineObject.dispatch(S.world, S.line_object)
	end
end

-- Empty the lines (keeps the object for reuse).
function Draw.clear()
	if S.line_object and S.world then
		pcall(LineObject.reset, S.line_object)
		pcall(LineObject.dispatch, S.world, S.line_object)
	end
	Draw.hide_decals()
end

-- Call when the world is about to go away or already has: drop references only.
function Draw.forget()
	S.line_object = nil
	S.world = nil
	S.decals = {}
	S.decal_world = nil
	S.used_decals = 0
end

-- Call while the world is still alive (mod disabled/unloaded).
function Draw.destroy()
	if S.line_object and S.world then
		pcall(LineObject.reset, S.line_object)
		pcall(LineObject.dispatch, S.world, S.line_object)
		pcall(World.destroy_line_object, S.world, S.line_object)
	end
	if S.decal_world then
		for i = 1, #S.decals do
			pcall(World.destroy_unit, S.decal_world, S.decals[i])
		end
	end
	Draw.forget()
end

function Draw.stats()
	return {
		line_object = S.line_object ~= nil,
		lines = S.lines,
		package = S.package_state,
		decals = #S.decals,
		used_decals = S.used_decals,
	}
end

-- ------------------------------------------------------------------ floor discs (fallback)

local function ensure_package()
	if S.package_state == "loaded" then
		return true
	end
	if S.package_state == "loading" or S.package_state == "failed" then
		return false
	end
	local pm = Managers.package
	if not pm then
		return false
	end
	local ok_has, has = pcall(pm.has_loaded, pm, DECAL_PACKAGE)
	if ok_has and has then
		S.package_state = "loaded"
		return true
	end
	S.package_state = "loading"
	local ok = pcall(pm.load, pm, DECAL_PACKAGE, "where_to_go", function()
		S.package_state = "loaded"
	end)
	if not ok then
		S.package_state = "failed"
		mod:error("could not load the floor-disc package")
	end
	return false
end

function Draw.begin_decals(world)
	if not ensure_package() then
		return false
	end
	if S.decal_world ~= world then
		S.decals = {}
		S.decal_world = world
	end
	while #S.decals < DECAL_POOL do
		local ok, unit = pcall(World.spawn_unit_ex, world, DECAL_UNIT, nil, Vector3(0, 0, HIDDEN_Z))
		if not ok or not unit then
			S.package_state = "failed"
			return false
		end
		S.decals[#S.decals + 1] = unit
	end
	S.used_decals = 0
	return true
end

function Draw.disc(x, y, z, diameter, r, g, b, alpha)
	if S.used_decals >= #S.decals then
		return
	end
	S.used_decals = S.used_decals + 1
	local unit = S.decals[S.used_decals]
	pcall(function()
		Unit.set_local_position(unit, 1, Vector3(x, y, z + 0.1))
		Unit.set_local_scale(unit, 1, Vector3(diameter, diameter, 1))
		local colour = Quaternion.identity()
		Quaternion.set_xyzw(colour, r / 255, g / 255, b / 255, 0)
		Unit.set_vector4_for_material(unit, "projector", "particle_color", colour, true)
		Unit.set_scalar_for_material(unit, "projector", "color_multiplier", alpha)
	end)
end

function Draw.finish_decals()
	for i = S.used_decals + 1, #S.decals do
		pcall(Unit.set_local_position, S.decals[i], 1, Vector3(0, 0, HIDDEN_Z))
	end
end

function Draw.hide_decals()
	S.used_decals = 0
	if S.decal_world then
		Draw.finish_decals()
	end
end

Draw.valid_world = valid_world

return Draw
