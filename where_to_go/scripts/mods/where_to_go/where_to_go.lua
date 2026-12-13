-- Where To Go: a trail of arrows on the floor leading to the current objective, then to the mission end.
local mod = get_mod("where_to_go")

local Route = mod:io_dofile("where_to_go/scripts/mods/where_to_go/route")
local Nav = mod:io_dofile("where_to_go/scripts/mods/where_to_go/nav")
local Doors = mod:io_dofile("where_to_go/scripts/mods/where_to_go/doors")
local Draw = mod:io_dofile("where_to_go/scripts/mods/where_to_go/draw")
local Magic = mod:io_dofile("where_to_go/scripts/mods/where_to_go/magic")
local Record = mod:io_dofile("where_to_go/scripts/mods/where_to_go/record")
local MAPS = mod:io_dofile("where_to_go/scripts/mods/where_to_go/map_data")
-- Missions whose whole journey was baked from the game's own navmesh (tools/bake_maps.py).
-- Only files listed here are ever loaded: DMF reports a missing file as an error in chat.
local BAKED = mod:io_dofile("where_to_go/scripts/mods/where_to_go/maps/index") or {}

local sqrt, floor, abs, max, min = math.sqrt, math.floor, math.abs, math.max, math.min
local sin, cos, pi = math.sin, math.cos, math.pi
local clock = (os and os.clock) or function()
	return 0
end

local RECOMPUTE_INTERVAL = 0.2
local FLOW_SPEED = 1.0          -- metres per second, only when "Animate arrows" is on
local SNAP_FILTER = "filter_player_mover"  -- the floor the player stands on (incl. smooth stair ramps)
local BLOCK_FILTER = "filter_player_mover"  -- what stops the player: walls, props, closed doors
local BLOCK_HEIGHT = 0.5                    -- test the line this far above the floor
-- The player's body: knee height (lower things can be stepped over) and waist height (railings,
-- fences, pipes: too low to crouch under). Matches tools/check_walls.py BODY_HEIGHTS (the bake).
local BODY_HEIGHTS = { BLOCK_HEIGHT, 1.0 }
local BLOCK_RECHECK = 1                     -- seconds before a blocked piece is tested again
local FLOOR_RECHECK = 1.5                   -- seconds before a point with no floor found is tested again
local FLOOR_REFRESH = 10                    -- seconds a found floor height is trusted
local REACHED = 3                           -- an objective marker this close counts as reached
local FLOOR_LIFT = 0.06
local JOB_BUDGET = 0.003        -- seconds of floor-navigation work per frame
local NAV_WAIT = 60             -- seconds to wait for Strikemap to load the map
local LEG_MARGIN = 0.6          -- keep paths this far from walls and props
local LEG_MOVE = 3              -- re-plan the way back to the route after moving this far
local TOL_FLOOR = 1.2           -- floor must be this close to a floor-traced arrow
local TOL_BASIC = 2.0           -- ... or to an arrow on the game's coarse route
local LINE_STEP = 0.6           -- glowing line: metres between floor samples
local LINE_LIFT = 0.04          -- glowing line: height above the floor
local PULSE_SPEED = 9           -- metres per second the light pulse travels
local PULSE_LEN = 3.5           -- half-length of the light pulse, metres
local MAX_STRANDS = 9           -- keeps a 40 m line to about 600 lines per frame
local MAGIC_LIFT = 0.02         -- magic trail: base height above the floor (layers add 1-4 cm)
local BEACON_REACH = 2.5        -- the beacon stands where the trail ends, if that is this close to the target
local BEACON_MAX = 3.2          -- beacon height, lowered under a ceiling
local FIX_WINDOW = 25           -- metres of route searched around the walked-to point in a fix cell

local COLOURS = {
	gold = { 255, 196, 64 },
	amber = { 255, 140, 0 },
	cyan = { 64, 224, 255 },
	green = { 96, 255, 96 },
	white = { 255, 255, 255 },
	red = { 255, 72, 72 },
	purple = { 200, 110, 255 },
}

local cfg = {}

local function read_settings()
	cfg.follow_objectives = mod:get("follow_objectives") ~= false
	cfg.show_hints = mod:get("show_hints") ~= false
	cfg.animate = mod:get("animate") == true
	cfg.snap = mod:get("snap_to_floor") ~= false
	cfg.trail_length = tonumber(mod:get("trail_length")) or 40
	cfg.spacing = tonumber(mod:get("arrow_spacing")) or 2.5
	cfg.size = tonumber(mod:get("arrow_size")) or 0.9
	cfg.strokes = floor(tonumber(mod:get("thickness")) or 4)
	cfg.style = mod:get("style") or "line"
	if cfg.style == "lines" or cfg.style == "simple" then
		cfg.style = "line" -- values from earlier versions: the glowing line
	end
	cfg.sparkles = mod:get("sparkles") ~= false
	cfg.line_width = tonumber(mod:get("line_width")) or 0.25
	cfg.pulse = mod:get("pulse") ~= false
	cfg.colour_key = COLOURS[mod:get("colour") or "gold"] and mod:get("colour") or "gold"
	cfg.hint_key = COLOURS[mod:get("hint_colour") or "white"] and mod:get("hint_colour") or "white"
	cfg.colour = COLOURS[cfg.colour_key]
	cfg.hint_colour = COLOURS[cfg.hint_key]
	cfg.start_visible = mod:get("start_visible") ~= false
	cfg.direction_colours = mod:get("direction_colours") ~= false
	cfg.base_colour, cfg.base_hint_colour = cfg.colour, cfg.hint_colour
	cfg.mine_colour = COLOURS[mod:get("mine_colour") or "cyan"] or COLOURS.cyan
	cfg.record = mod:get("record_walk") ~= false
	Record.set_enabled(cfg.record)
end

read_settings()

-- Recordings are written through the mod loader's io/os (the mod environment has no usable io).
do
	local mods = rawget(_G, "Mods")
	local lua = mods and mods.lua
	pcall(Record.setup, lua and lua.io, lua and lua.os)
end

-- ------------------------------------------------------------------ state

local S = {
	visible = cfg.start_visible,
	t = 0,
	next_compute = 0,
	in_gameplay = false,
	errors = 0,
	last_error = nil,
}

local function reset_mission()
	S.mission, S.main_path, S.route, S.source, S.source_note = nil, nil, nil, nil, nil
	S.base_lines, S.baked, S.baked_legs = nil, nil, nil
	S.player_d, S.target, S.target_kind = nil, nil, nil
	S.end_points, S.objectives, S.arrows, S.info = {}, {}, {}, {}
	S.floor_cache, S.floor_cache_n = {}, 0
	S.clear_cache, S.clear_cache_n = {}, 0
	S.spot_cache, S.spot_cache_n, S.headroom_cache = {}, 0, {}
	S.surf_cache, S.surf_cache_n, S.surf_lines, S.surf_lines_n = {}, 0, {}, 0
	S.ladder_units, S.ladder_cache, S.ladder_cache_n = {}, {}, 0
	S.nav, S.nav_state, S.nav_note, S.job, S.refined_share = nil, nil, nil, nil, nil
	S.nav_next_poll, S.nav_deadline = 0, 0
	S.target_leg, S.target_leg_key, S.player_leg, S.player_leg_state = nil, nil, nil, nil
	S.target_leg_route = nil
	S.fix, S.fix_cell = nil, 2
	S.announced, S.announce_deadline = false, 0
	S.test_until, S.test_points, S.test_line = nil, nil, nil
	S.heading, S.motion = 0, nil
	S.live, S.walls_up, S.walls_next = nil, nil, 0
	S.rec_target = nil
	S.shut_doors, S.doors_key, S.doors_nav, S.doors_next, S.door_shapes, S.doors_at = nil, nil, nil, 0, {}, nil
	S.base_pts = nil
	S.doors_round, S.doors_failed = 0, 0
end

reset_mission()

-- ------------------------------------------------------------------ game access (all guarded)

local function xyz(v)
	if v == nil then
		return nil
	end
	if type(v) == "table" and type(v[1]) == "number" then
		return v[1], v[2], v[3]
	end
	if type(v) == "table" and v.unbox then
		v = v:unbox()
	end
	return v.x, v.y, v.z
end

local function mission_name()
	local m = Managers.state and Managers.state.mission
	if not m then
		return nil
	end
	local ok, name = pcall(m.mission_name, m)
	return ok and name or nil
end

-- Only true while a level is actually running. Outside it (boot, title screen, loading) asking the
-- player manager for the local player makes the engine read a network peer that does not exist yet,
-- which is a native crash that pcall cannot catch.
local function in_gameplay()
	if not S.in_gameplay then
		return false
	end
	local st = Managers.state
	return st ~= nil and st.mission ~= nil and st.extension ~= nil and Managers.player ~= nil
end

local function local_player_unit()
	if not in_gameplay() then
		return nil
	end
	local pm = Managers.player
	if not pm.local_player_safe then
		return nil
	end
	local player = pm:local_player_safe(1)
	local unit = player and player.player_unit
	if unit and Unit.alive(unit) then
		return unit
	end
	return nil
end

local function live_polylines(main_path)
	local segs
	local ok, res = pcall(main_path.main_path_segments, main_path)
	if ok and type(res) == "table" then
		segs = res
	else
		segs = rawget(main_path, "_main_path_segments")
	end
	if type(segs) ~= "table" then
		return nil
	end
	local lines = {}
	for i = 1, #segs do
		local nodes = segs[i] and segs[i].nodes
		local line = {}
		for j = 1, nodes and #nodes or 0 do
			local okx, x, y, z = pcall(xyz, nodes[j])
			if okx and type(x) == "number" then
				line[#line + 1] = { x, y, z }
			end
		end
		if #line >= 2 then
			lines[#lines + 1] = line
		end
	end
	return #lines > 0 and lines or nil
end

local function data_polylines(entry, main_path)
	local lines, skipped = {}, 0
	for i = 1, #entry.segments do
		local seg = entry.segments[i]
		local use = true
		if seg.road then
			use = false
			local id, road = string.match(seg.road, "^(.-):(%d+)$")
			if main_path and id and main_path.is_crossroad_segment_available then
				local ok, avail = pcall(main_path.is_crossroad_segment_available, main_path, id, tonumber(road))
				use = ok and avail == true
			end
			if not use then
				skipped = skipped + 1
			end
		end
		if use then
			lines[#lines + 1] = Route.unflatten(seg.n)
		end
	end
	return lines, skipped
end

local function project_end_points()
	S.end_points = {}
	local entry = S.mission and MAPS[S.mission]
	if entry and S.route then
		for i = 1, #entry.end_points do
			local e = entry.end_points[i]
			local d, cx, cy, cz = Route.locate(S.route, e[1], e[2], e[3])
			if d then
				S.end_points[#S.end_points + 1] = { e[1], e[2], e[3], d = d, cx = cx, cy = cy, cz = cz }
			end
		end
	end
end

-- Which alternate roads (crossroads, e.g. Spillway) this run takes: one road per crossroad,
-- preferring the game's own answer, then a match with the live route's segment starts.
local function chosen_roads(b, main_path, live)
	local starts = {}
	for i = 1, live and #live or 0 do
		starts[i] = live[i][1]
	end
	local by_id = {}
	for i = 1, #b.segments do
		local seg = b.segments[i]
		-- (two statements: "seg.road and string.match(...)" would keep only the first capture)
		local id, road
		if seg.road then
			id, road = string.match(seg.road, "^(.-):(%d+)$")
		end
		if id then
			local c = by_id[id] or { live = {} }
			by_id[id] = c
			-- The game picks each crossroad's road from the level seed, on every machine, and says
			-- which. Its live route cannot tell us: the chosen road is stitched into the sections
			-- around it, so no live section starts where the road does.
			if main_path and main_path.crossroad_road_id and not c.api then
				local ok, chosen = pcall(main_path.crossroad_road_id, main_path, id)
				if ok and tonumber(chosen) == tonumber(road) then
					c.api = seg.road
				end
			end
			if main_path and main_path.is_crossroad_segment_available and not c.api then
				local ok, avail = pcall(main_path.is_crossroad_segment_available, main_path, id, tonumber(road))
				if ok and avail == true then
					c.api = seg.road
				end
			end
			for k = 1, #starts do
				local s, f = starts[k], seg.first
				if f and abs(s[1] - f[1]) < 1 and abs(s[2] - f[2]) < 1 and abs(s[3] - f[3]) < 1.5 then
					c.live[#c.live + 1] = seg.road
					break
				end
			end
		end
	end
	-- with no word from the game at all (no live route), take each crossroad's first road rather
	-- than none, so the trail stays continuous
	local know = (live ~= nil) or (main_path ~= nil and main_path.is_crossroad_segment_available ~= nil)
	local taken, log = {}, {}
	for id, c in pairs(by_id) do
		local road = c.api or c.live[1] or (not know and (id .. ":1")) or nil
		if road then
			taken[road] = true
		end
		log[#log + 1] = string.format("%s=%s(%s)", id, road and string.match(road, ":(%d+)$") or "?",
			c.api and "game" or c.live[1] and "live" or road and "default" or "unknown")
	end
	table.sort(log)
	S.roads_note = #log > 0 and table.concat(log, " ") or nil
	return taken
end

-- Is a baked way round a wall needed now (is its wall really there)? Set once wall_across exists.
local wall_up

-- The whole baked journey as one list of points: spawn -> route (this run's roads) -> mission end.
local function baked_journey(b, main_path, live, wall_up)
	local taken = chosen_roads(b, main_path, live)
	local pts, skipped = {}, 0
	-- Baked walks across the joins between route stretches (where one stretch ends a few metres
	-- from the next one's start, and the floor connects them). Where the join is a drop with stairs
	-- close by, the walk takes the stairs: it may leave the first stretch early (cut: points dropped
	-- from its end) and join the next one late (skip: points skipped at its start).
	local function bridge(last, q)
		local br = b.bridges
		for k = 1, br and #br or 0 do
			local e = br[k]
			if e.a and e.b and e.n
				and abs(e.a[1] - last[1]) < 0.05 and abs(e.a[2] - last[2]) < 0.05 and abs(e.a[3] - last[3]) < 0.05
				and abs(e.b[1] - q[1]) < 0.05 and abs(e.b[2] - q[2]) < 0.05 and abs(e.b[3] - q[3]) < 0.05 then
				return e
			end
		end
	end
	local function add(flat, force_gap)
		local p = Route.unflatten4(flat)
		local i0 = 1
		if #pts > 0 and #p > 0 then
			local last, q = pts[#pts], p[1]
			local dx, dy, dz = q[1] - last[1], q[2] - last[2], q[3] - last[3]
			local d = sqrt(dx * dx + dy * dy + dz * dz)
			local e = d > 1.0 and bridge(last, q)
			if d < 0.05 then
				i0 = 2
			elseif e and (e.cut or 0) < #pts and (e.skip or 0) < #p then
				for _ = 1, e.cut or 0 do
					pts[#pts] = nil
				end
				local walk = Route.unflatten4(e.n)
				for k = 2, #walk - 1 do
					pts[#pts + 1] = walk[k]
				end
				i0 = (e.skip or 0) + 1
			elseif force_gap or d > 1.0 then
				q.gap = true
			end
		end
		for i = i0, #p do
			pts[#pts + 1] = p[i]
		end
	end
	if b.intro then
		add(b.intro.n)
	end
	local first = true
	for i = 1, #b.segments do
		local seg = b.segments[i]
		if not seg.road or taken[seg.road] then
			add(seg.n, first and b.intro ~= nil and not b.intro.reached)
			first = false
		else
			skipped = skipped + 1
		end
	end
	if b.outro then
		add(b.outro.n)
	end
	-- Ways round walls the game's route runs through (fences the AI climbs over, partitions the
	-- navmesh passes): each replaces the route between two of its own points, and is taken only
	-- while its wall is really there (wall_up tests it). up[k] is that test's answer.
	local up = {}
	local dt = b.detours
	for k = 1, dt and #dt or 0 do
		local e = dt[k]
		up[k] = (wall_up and e.wall and wall_up(e)) and true or false
		if up[k] and e.a and e.b and e.n then
			local function at(p, q)
				return abs(p[1] - q[1]) < 0.05 and abs(p[2] - q[2]) < 0.05 and abs(p[3] - q[3]) < 0.05
			end
			local ia, ib
			for i = 1, #pts do
				if at(pts[i], e.a) then
					ia = i
					break
				end
			end
			for i = (ia or #pts) + 1, #pts do
				if at(pts[i], e.b) then
					ib = i
					break
				end
			end
			if ia and ib then
				local walk = Route.unflatten4(e.n)
				local new = {}
				for i = 1, ia do
					new[#new + 1] = pts[i]
				end
				for i = 2, #walk - 1 do
					new[#new + 1] = walk[i]
				end
				for i = ib, #pts do
					new[#new + 1] = pts[i]
				end
				pts = new
			end
		end
	end
	return pts, skipped, taken, up
end

-- The route from a baked map: this run's roads, and ways round the walls that are up now. Also
-- what hangs on route distances: objective legs and the section fix map.
local function use_baked(b, main_path, live)
	local pts, skipped, taken, up = baked_journey(b, main_path, live, wall_up)
	if #pts < 2 then
		return false
	end
	-- doors that are shut and locked now: the way round them on the walkable floor
	S.base_pts = pts
	S.doors_round, S.doors_failed = 0, 0
	if S.nav and S.shut_doors and #S.shut_doors > 0 then
		pts, S.doors_round, S.doors_failed = Doors.reroute(Nav, S.nav, pts, S.shut_doors, S.doors_at)
	end
	S.baked, S.walls_up = b, up
	S.route = Route.build({ pts })
	-- Objective legs start where you really leave the route for them (nearest by walking).
	-- Keep those on this run's roads; the trail will end exactly where the leg starts.
	-- Spots where the nearest route point in a straight line (through a wall or floor) is not
	-- the one you can walk to: baked from the navmesh, each with the route point you can.
	S.fix, S.fix_cell = {}, b.fix and b.fix.cell or 2
	local placed = {}
	local fx = b.fix and b.fix.n or {}
	for i = 1, #fx - 5, 6 do
		local rk = fx[i + 3] .. ":" .. fx[i + 4] .. ":" .. fx[i + 5]
		local fd = placed[rk]
		if fd == nil then
			local d, _, _, _, h, v = Route.locate(S.route, fx[i + 3], fx[i + 4], fx[i + 5])
			fd = (d and h <= 1.5 and v <= 1.5) and d or false
			placed[rk] = fd
		end
		if fd then
			local key = fx[i] .. ":" .. fx[i + 1]
			local list = S.fix[key] or {}
			S.fix[key] = list
			list[#list + 1] = { fx[i + 2], fd }
		end
	end
	S.baked_legs = {}
	for i = 1, #(b.legs or {}) do
		local lg = b.legs[i]
		if not lg.road or taken[lg.road] then
			local lpts = Route.unflatten4(lg.n)
			local p0 = lpts[1]
			-- the first time the route passes the leg's start (it can pass it again on the way back)
			local d, cx, cy, cz, h, v = Route.locate_first(S.route, p0[1], p0[2], p0[3])
			if d and h <= 2 and v <= 2 then
				S.baked_legs[#S.baked_legs + 1] = { lg.target[1], lg.target[2], lg.target[3], pts = lpts,
					d = d, cx = cx, cy = cy, cz = cz, walk = lg.walk or 0, path = Route.build({ lpts }, 1e9) }
			end
		end
	end
	S.source = "the game's navmesh (baked)"
	if skipped > 0 then
		S.source_note = string.format("%d alternate-road segments not taken this run", skipped)
	end
	return true
end

local function build_route(name)
	reset_mission()
	local main_path = Managers.state and Managers.state.main_path
	S.mission, S.main_path = name, main_path
	local entry = MAPS[name]
	local live = main_path and live_polylines(main_path)
	local lines
	if BAKED[name] then
		local b = mod:io_dofile("where_to_go/scripts/mods/where_to_go/maps/" .. name)
		if type(b) == "table" and type(b.segments) == "table" then
			S.live = live
			use_baked(b, main_path, live)
		end
	end
	if not S.route then
		if main_path then
			lines = live
			if lines then
				S.source = "live"
			else
				S.source_note = "the game's main path had no points"
			end
		else
			S.source_note = "the game has no main path manager here"
		end
	end
	if not S.route and not lines and entry then
		local skipped
		lines, skipped = data_polylines(entry, main_path)
		if #lines > 0 then
			S.source = "map data"
			if skipped > 0 then
				S.source_note = (S.source_note or "") .. string.format("; %d alternate-road segments left out", skipped)
			end
		else
			lines = nil
		end
	end
	if lines and not S.route then
		S.route = Route.build(lines)
		if S.route.n < 2 then
			S.route = nil
		end
	end
	if S.route then
		S.base_lines = lines
		S.nav_state = "waiting"
		S.nav_note = S.baked and "baked route; waiting for Strikemap's floor data for detours"
			or "waiting for Strikemap's floor data"
		S.nav_next_poll = S.t
		S.nav_deadline = S.t + NAV_WAIT
		S.announce_deadline = S.t + 15
	end
	project_end_points()
end

local function collect_objectives(out)
	local n = 0
	local em = Managers.state and Managers.state.extension
	local sys
	if em then
		local ok, has = pcall(em.has_system, em, "mission_objective_system")
		if ok and has then
			sys = em:system("mission_objective_system")
		end
	end
	if sys then
		local ok, active = pcall(sys.active_objectives, sys)
		if ok and type(active) == "table" then
			for objective in pairs(active) do
				local ok_side, side = pcall(objective.is_side_mission, objective)
				if not (ok_side and side) then
					local ok_units, units = pcall(objective.marked_units, objective)
					if ok_units and type(units) == "table" then
						for k, v in pairs(units) do
							local unit = (type(k) == "number") and v or k
							local ok_pos, x, y, z = pcall(function()
								if Unit.alive(unit) then
									local p = Unit.world_position(unit, 1)
									return p.x, p.y, p.z
								end
							end)
							if ok_pos and x then
								n = n + 1
								out[n] = { x, y, z }
							end
						end
					end
				end
			end
		end
	end
	for i = #out, n + 1, -1 do
		out[i] = nil
	end
	return n
end

-- ------------------------------------------------------------------ walkable floor (Strikemap)

local function strikemap_api()
	local ok, sm = pcall(get_mod, "strikemap")
	if not ok or type(sm) ~= "table" or type(sm.get_compatibility_api) ~= "function" then
		return nil, "Strikemap is not installed"
	end
	local ok_api, api = pcall(sm.get_compatibility_api, sm)
	if not ok_api or type(api) ~= "table" or api.api_version ~= 1 then
		return nil, "this Strikemap version does not share floor data"
	end
	return api
end

local function start_job(ctx)
	local lines = S.base_lines
	S.nav_state = "building"
	S.nav_note = "tracing the route across the walkable floor"
	S.job = coroutine.create(function()
		local function pause()
			if clock() - S.job_start > JOB_BUDGET then
				coroutine.yield()
			end
		end
		local nav = Nav.new(ctx)
		Nav.build(nav, pause)
		if S.baked then
			return nav -- the route is already baked; Strikemap's floor only serves detours
		end
		local refined, on, total = {}, 0, 0
		for i = 1, #lines do
			local pts, share = Nav.refine(nav, lines[i], pause)
			refined[i] = pts
			local l = Nav.length(lines[i])
			on, total = on + share * l, total + l
		end
		return nav, refined, total > 0 and on / total or 0
	end)
end

local function poll_strikemap()
	if S.t > S.nav_deadline then
		S.nav_state, S.nav_note = "unavailable", "Strikemap did not load a map for this mission"
		return
	end
	local api, why = strikemap_api()
	if not api then
		S.nav_state, S.nav_note = "unavailable", why
		return
	end
	local ok, st = pcall(api.get_status)
	if not ok or type(st) ~= "table" then
		S.nav_state, S.nav_note = "unavailable", "Strikemap did not answer"
		return
	end
	local available, status, mission = st.available, st.status, st.mission_name
	if not available then
		S.nav_state, S.nav_note = "unavailable", "Strikemap's 'Allow External Mods to Use Strikemap Geometry' is off"
		return
	end
	if status == "map_unavailable" then
		S.nav_state, S.nav_note = "unavailable", "Strikemap has no floor data for this map"
		return
	end
	if status == "error" then
		S.nav_state, S.nav_note = "unavailable", "Strikemap could not load this map"
		return
	end
	if status ~= "map_loaded" or mission ~= S.mission then
		S.nav_note = "waiting for Strikemap (" .. tostring(status) .. ")"
		return
	end
	local ok_ctx, ctx = pcall(api.get_map_context)
	if ok_ctx and type(ctx) == "table" and type(ctx.triangles) == "table" and (ctx.tri_count or 0) > 0 then
		start_job(ctx)
	end
end

local function run_job()
	S.job_start = clock()
	local ok, nav, refined, share = coroutine.resume(S.job)
	if not ok then
		S.job = nil
		S.nav_state, S.nav_note = "unavailable", "floor navigation failed: " .. tostring(nav)
		mod:error("%s", S.nav_note)
		return
	end
	if coroutine.status(S.job) ~= "dead" then
		return
	end
	S.job = nil
	if S.baked then
		S.nav = nav
		S.nav_state = "ready"
		S.nav_note = "baked route; Strikemap's floor data used for detours"
		S.target_leg, S.target_leg_key, S.player_leg, S.player_leg_state = nil, nil, nil, nil
		return
	end
	S.nav, S.refined_share = nav, share
	S.nav_state = "ready"
	S.nav_note = string.format("%.0f%% of the route follows the walkable floor", (share or 0) * 100)
	S.route = Route.build(refined)
	project_end_points()
	S.player_d = nil
	S.target, S.target_leg, S.target_leg_key, S.player_leg, S.player_leg_state = nil, nil, nil, nil, nil
	S.floor_cache, S.floor_cache_n = {}, 0
	S.next_compute = 0
end

-- Nothing goes to chat unless it is an error. This line goes to the game's console log only
-- (DMF's info level), once per mission, for diagnosing from the log file.
local function log_ready()
	if S.announced or not S.route then
		return
	end
	local entry = MAPS[S.mission]
	if not (entry and #entry.end_points > 0) then
		return
	end
	if S.baked then
		local round = 0
		for k = 1, S.walls_up and #S.walls_up or 0 do
			round = round + (S.walls_up[k] and 1 or 0)
		end
		S.ready_note = string.format("trail on in %s, baked from the game's navmesh (%s%% of the route on floor)%s%s",
			tostring(S.mission), tostring(S.baked.on_floor or "?"), S.roads_note and (", roads " .. S.roads_note) or "",
			S.walls_up and #S.walls_up > 0 and string.format(", round %d of %d walls", round, #S.walls_up) or "")
	elseif S.nav_state == "ready" then
		S.ready_note = string.format("trail on in %s, following the walkable floor (%.0f%% of the route)",
			tostring(S.mission), (S.refined_share or 0) * 100)
	elseif S.nav_state == "unavailable" or S.t > S.announce_deadline then
		S.ready_note = string.format("trail on in %s, basic route (%s)", tostring(S.mission),
			tostring(S.nav_note or "no floor data"))
	else
		return
	end
	mod:info("%s", S.ready_note)
	Record.event(S.t, S.ready_note)
	S.announced = true
end

-- ------------------------------------------------------------------ floor snapping

local function ray_down(pw, x, y, top, len)
	local ok, hit, pos = pcall(PhysicsWorld.raycast, pw, Vector3(x, y, top), Vector3(0, 0, -1), len, "closest",
		"collision_filter", SNAP_FILTER)
	if ok and hit and pos then
		return pos.z
	end
	return nil
end

-- Floor height under (x, y) closest to the expected height z, or nil when there is no floor
-- within tol (the arrow is then not drawn rather than left floating).
local function floor_z(world, x, y, z, tol)
	if not cfg.snap then
		return z
	end
	-- Cached, but never for good: a miss (something passing under the point, a door moving) is
	-- tested again shortly, so the line does not stay broken for the rest of the mission.
	local key = floor(x * 4) .. ":" .. floor(y * 4) .. ":" .. floor(z * 2) .. ":" .. tol
	local cached = S.floor_cache[key]
	if cached and S.t < cached[2] then
		return cached[1] or nil
	end
	local pw = World.get_data(world, "physics_world")
	local best
	if pw then
		local a = ray_down(pw, x, y, z + 0.5, 2.3)
		local b = ray_down(pw, x, y, z + 1.6, 3.6)
		for _, hz in ipairs({ a or false, b or false }) do
			if hz and abs(hz - z) <= tol and (not best or abs(hz - z) < abs(best - z)) then
				best = hz
			end
		end
	else
		best = z
	end
	if S.floor_cache_n > 8000 then
		S.floor_cache, S.floor_cache_n = {}, 0
	end
	if not cached then
		S.floor_cache_n = S.floor_cache_n + 1
	end
	S.floor_cache[key] = { best or false, S.t + (best and FLOOR_REFRESH or FLOOR_RECHECK) }
	return best
end

-- The floor you walk on is often a smooth ramp over stairs and low steps, and the steps you see
-- stand up through it (cm_archives' start: step edges 7 cm above the ramp on the staircase, treads
-- up to 17 cm above it on the low steps), so a line laid on the ramp runs into them. What you see
-- is what bullets hit: the line is laid on whichever is higher, the floor or a visible surface up
-- to SURFACE_UP above it, sampled every SURFACE_STEP metres; each sample also lifts its
-- neighbours by as much, so the line passes over a step edge between two samples; on stairs it
-- rides at least STAIR_LIFT above the floor (narrow step edges between samples).
local SURFACE_FILTER = "filter_player_character_shooting_raycast_statics"
local SURFACE_UP = 0.3
local SURFACE_STEP = 0.2
local STAIR_SLOPE = 0.25   -- a piece of floor rising faster than this is stairs or a ramp
local STAIR_LIFT = 0.1

local function surface_z(pw, x, y, z)
	local key = floor(x * 10) .. ":" .. floor(y * 10) .. ":" .. floor(z * 10)
	local cached = S.surf_cache[key]
	if cached == nil then
		cached = false
		local ok, hit, pos, dist = pcall(PhysicsWorld.raycast, pw, Vector3(x, y, z + SURFACE_UP), Vector3(0, 0, -1),
			SURFACE_UP + 0.05, "closest", "types", "statics", "collision_filter", SURFACE_FILTER)
		if ok and hit and pos and (dist == nil or dist > 0.01) then
			cached = pos.z - z
		end
		if S.surf_cache_n > 20000 then
			S.surf_cache, S.surf_cache_n = {}, 0
		end
		S.surf_cache[key] = cached
		S.surf_cache_n = S.surf_cache_n + 1
	end
	if cached and cached > 0 then
		return z + cached
	end
	return z
end

-- The piece of line a -> b (floor heights az, bz) as points on the visible surface: a flat list
-- x, y, z, x, y, z, ... from a to b. Cached per piece.
local function surface_line(world, ax, ay, az, bx, by, bz)
	local key = floor(ax * 20) .. ":" .. floor(ay * 20) .. ":" .. floor(az * 20) .. ":" ..
		floor(bx * 20) .. ":" .. floor(by * 20) .. ":" .. floor(bz * 20)
	local line = S.surf_lines[key]
	if line then
		return line
	end
	local pw = cfg.snap and World.get_data(world, "physics_world")
	local dx, dy = bx - ax, by - ay
	local len = sqrt(dx * dx + dy * dy)
	if not pw or len < 0.05 then
		line = { ax, ay, az, bx, by, bz }
	else
		local n = max(1, math.ceil(len / SURFACE_STEP))
		local lift = abs(bz - az) / len > STAIR_SLOPE and STAIR_LIFT or 0
		local xs, ys, zf, over = {}, {}, {}, {}
		for i = 0, n do
			local u = i / n
			xs[i], ys[i], zf[i] = ax + dx * u, ay + dy * u, az + (bz - az) * u
			over[i] = max(lift, surface_z(pw, xs[i], ys[i], zf[i]) - zf[i])
		end
		-- each sample lifts its neighbours as far above the floor as it is; then points in a
		-- straight line are merged
		local up = {}
		for i = 0, n do
			up[i] = zf[i] + max(over[i], over[i > 0 and i - 1 or 0], over[i < n and i + 1 or n])
		end
		line = { xs[0], ys[0], up[0] }
		local lx, ly, lz = xs[0], ys[0], up[0]
		for i = 1, n - 1 do
			local tx, ty = xs[i + 1] - lx, ys[i + 1] - ly
			local tot = sqrt(tx * tx + ty * ty)
			local u = tot > 1e-6 and sqrt((xs[i] - lx) ^ 2 + (ys[i] - ly) ^ 2) / tot or 0
			if abs(up[i] - (lz + (up[i + 1] - lz) * u)) > 0.015 then
				line[#line + 1], line[#line + 2], line[#line + 3] = xs[i], ys[i], up[i]
				lx, ly, lz = xs[i], ys[i], up[i]
			end
		end
		line[#line + 1], line[#line + 2], line[#line + 3] = xs[n], ys[n], up[n]
	end
	if S.surf_lines_n > 4000 then
		S.surf_lines, S.surf_lines_n = {}, 0
	end
	S.surf_lines[key] = line
	S.surf_lines_n = S.surf_lines_n + 1
	return line
end

-- Is the straight piece of line a -> b free of walls and props? Tested against the game's own 3D
-- collision (the physics world), with a ray each way so a piece leaving a wall is caught too.
-- Results are cached; blocked pieces are re-tested after a few seconds (doors open).
local function seg_clear(world, ax, ay, az, bx, by, bz)
	local key = floor(ax * 10) .. ":" .. floor(ay * 10) .. ":" .. floor(az * 10) .. ":" ..
		floor(bx * 10) .. ":" .. floor(by * 10) .. ":" .. floor(bz * 10)
	local cached = S.clear_cache[key]
	if cached == true then
		return true
	end
	if cached and S.t < cached then
		return false
	end
	local clear = true
	local pw = World.get_data(world, "physics_world")
	local dx, dy, dz = bx - ax, by - ay, bz - az
	local len = sqrt(dx * dx + dy * dy + dz * dz)
	if pw and len > 0.01 then
		local ux, uy, uz = dx / len, dy / len, dz / len
		for i = 1, #BODY_HEIGHTS do
			local h = BODY_HEIGHTS[i]
			local ok1, hit1 = pcall(PhysicsWorld.raycast, pw, Vector3(ax, ay, az + h), Vector3(ux, uy, uz),
				len, "closest", "collision_filter", BLOCK_FILTER)
			local ok2, hit2 = pcall(PhysicsWorld.raycast, pw, Vector3(bx, by, bz + h), Vector3(-ux, -uy, -uz),
				len, "closest", "collision_filter", BLOCK_FILTER)
			if (ok1 and hit1) or (ok2 and hit2) then
				clear = false
				break
			end
		end
	end
	if S.clear_cache_n > 8000 then
		S.clear_cache, S.clear_cache_n = {}, 0
	end
	S.clear_cache[key] = clear or (S.t + BLOCK_RECHECK)
	S.clear_cache_n = S.clear_cache_n + 1
	return clear
end

-- Solid scenery only: fixed, visible walls and props. Not doors (you open them), not barricades
-- you smash, not the invisible blockers events switch off, not anything that moves, and not
-- floors or ceilings (a low ceiling is crouched under, not a wall). Matches check_walls.py.
local WALL_FILTER = "filter_simple_geometry"
local PASSABLE_SYSTEMS = { "door_system", "destructible_system" }
local WALL_MAX_NZ = 0.7  -- a surface tilted further from upright than this is a floor or ceiling
local function passable_unit(actor)
	local ok, unit = pcall(Actor.unit, actor)
	if not ok or not unit then
		return false
	end
	for i = 1, #PASSABLE_SYSTEMS do
		local ok2, ext = pcall(ScriptUnit.has_extension, unit, PASSABLE_SYSTEMS[i])
		if ok2 and ext ~= nil and ext ~= false then
			return true
		end
	end
	return false
end

local function solid_ray(pw, from, dir, len)
	local ok, hits, n = pcall(PhysicsWorld.raycast, pw, from, dir, len, "all", "types", "statics",
		"collision_filter", WALL_FILTER)
	if not ok or type(hits) ~= "table" then
		return false
	end
	for i = 1, n or #hits do
		local h = hits[i]
		local normal, actor = h and h[3], h and h[4]
		local ok_n, nz = pcall(function()
			return normal and Vector3.z(normal) or 0
		end)
		if not (ok_n and abs(nz) > WALL_MAX_NZ) and not (actor and passable_unit(actor)) then
			return true
		end
	end
	return false
end

-- Does solid scenery stand on the straight piece a -> b (body heights, a ray each way)? Cached.
local function solid_between(world, ax, ay, az, bx, by, bz)
	local key = "s" .. floor(ax * 10) .. ":" .. floor(ay * 10) .. ":" .. floor(az * 10) .. ":" ..
		floor(bx * 10) .. ":" .. floor(by * 10) .. ":" .. floor(bz * 10)
	local cached = S.clear_cache[key]
	if cached == true then
		return false
	end
	if cached and S.t < cached then
		return true
	end
	local solid = false
	local pw = World.get_data(world, "physics_world")
	local dx, dy, dz = bx - ax, by - ay, bz - az
	local len = sqrt(dx * dx + dy * dy + dz * dz)
	if pw and len > 0.01 then
		local ux, uy, uz = dx / len, dy / len, dz / len
		for i = 1, #BODY_HEIGHTS do
			local h = BODY_HEIGHTS[i]
			if solid_ray(pw, Vector3(ax, ay, az + h), Vector3(ux, uy, uz), len)
				or solid_ray(pw, Vector3(bx, by, bz + h), Vector3(-ux, -uy, -uz), len) then
				solid = true
				break
			end
		end
	end
	if S.clear_cache_n > 8000 then
		S.clear_cache, S.clear_cache_n = {}, 0
	end
	S.clear_cache[key] = (not solid) or (S.t + BLOCK_RECHECK)
	S.clear_cache_n = S.clear_cache_n + 1
	return solid
end

-- A blocked piece is a solid wall across the whole way (a sealed partition) rather than a prop you
-- can step round, or a door or event gate (the trail carries on through those: it is the way).
-- The piece itself must hit solid scenery, and so must probes beside it: each runs WALL_REACH
-- metres before and after the piece along its slope (a thin wall crossed at an angle is still
-- reached; stairs are not), shifted sideways. The trail stops at such a wall.
local WALL_SIDESTEP = { 0.8, -0.8, 1.6, -1.6 }
local WALL_REACH = 1.5
local function wall_across(world, ax, ay, az, bx, by, bz)
	local dx, dy = bx - ax, by - ay
	local len = sqrt(dx * dx + dy * dy)
	if len < 0.01 or not solid_between(world, ax, ay, az, bx, by, bz) then
		return false
	end
	local ux, uy = dx / len, dy / len
	local nx, ny = -uy, ux
	local mx, my = (ax + bx) / 2, (ay + by) / 2
	local half = WALL_REACH + len / 2
	local rise = (bz - az) / len * WALL_REACH
	for i = 1, #WALL_SIDESTEP do
		local o = WALL_SIDESTEP[i]
		local sx, sy = mx + nx * o, my + ny * o
		if not solid_between(world, sx - ux * half, sy - uy * half, az - rise, sx + ux * half, sy + uy * half, bz + rise) then
			return false
		end
	end
	return true
end

wall_up = function(e)
	local w = e.wall
	return S.world ~= nil and w ~= nil and wall_across(S.world, w[1], w[2], w[3], w[4], w[5], w[6])
end

-- A wall a baked way round goes round can come and go (events open some). Test them every few
-- seconds; when one changes, lay the route out again from the baked map.
local WALLS_RECHECK = 2
local function recheck_walls()
	local b = S.baked
	if not (b and b.detours and S.walls_up) or S.t < (S.walls_next or 0) then
		return
	end
	S.walls_next = S.t + WALLS_RECHECK
	local changed
	for k = 1, #b.detours do
		if (wall_up(b.detours[k]) and true or false) ~= (S.walls_up[k] or false) then
			changed = k
			break
		end
	end
	if changed and use_baked(b, S.main_path, S.live) then
		local w = b.detours[changed].wall
		local text = string.format("wall at (%.1f, %.1f, %.1f) %s", w[1], w[2], w[3],
			S.walls_up[changed] and "is up: the trail goes round it" or "is gone: the trail goes through")
		mod:info("%s", text)
		Record.event(S.t, text)
		project_end_points()
		S.player_d, S.target, S.target_kind = nil, nil, nil
		S.arrows, S.info = {}, {}
		S.target_leg, S.target_leg_key, S.target_leg_route, S.target_leg_soft = nil, nil, nil, nil
		S.player_leg, S.player_leg_state = nil, nil
	end
end

-- ------------------------------------------------------------------ shut doors

-- Doors events shut and lock (cm_archives' basement lockdowns shut part of a maze of shutters).
-- While one is on the route, the trail goes round it on the walkable floor (doors.lua). A door
-- counts when it is shut and you cannot open it: no active interaction of its own and no active
-- control panel. Needs the walkable floor (Strikemap); without it the trail goes through as before.
local DOORS_RECHECK = 1

local function system_units(name)
	local ok, map = pcall(function()
		return Managers.state.extension:system(name):unit_to_extension_map()
	end)
	return ok and type(map) == "table" and map or nil
end

-- The doorway as doors.lua wants it (from the unit's bounding box, which turns with the unit).
local function door_shape(unit)
	local c = S.door_shapes[unit]
	if c ~= nil then
		return c
	end
	local ok, res = pcall(function()
		local tm, half = Unit.box(unit)
		local sc = Matrix4x4.scale(tm)
		local hx, hy, hz = half.x * sc.x, half.y * sc.y, half.z * sc.z
		local pos = Matrix4x4.translation(tm)
		local axis = hx >= hy and Matrix4x4.x(tm) or Matrix4x4.y(tm)
		local h = hx >= hy and hx or hy
		local l = sqrt(axis.x * axis.x + axis.y * axis.y)
		if l < 1e-6 or h < 0.3 then
			return false
		end
		return { x = pos.x, y = pos.y, z0 = pos.z - hz, z1 = pos.z + hz, hx = axis.x / l * h, hy = axis.y / l * h }
	end)
	c = ok and res or false
	S.door_shapes[unit] = c
	return c
end

local function shut_doors()
	local doors = system_units("door_system")
	if not doors then
		return {}
	end
	local by_panel = {}
	for _, pe in pairs(system_units("door_control_panel_system") or {}) do
		local du = type(pe) == "table" and rawget(pe, "_door_unit")
		if du then
			local ok, active = pcall(pe.is_active, pe)
			if ok and active then
				by_panel[du] = true
			end
		end
	end
	local out = {}
	for unit, ext in pairs(doors) do
		if type(ext) == "table" and rawget(ext, "_current_state") == "closed" and not by_panel[unit] then
			local ie = rawget(ext, "_interactee_extension")
			local ok, active = false, false
			if ie then
				ok, active = pcall(ie.active, ie)
			end
			if not (ok and active) then
				local d = door_shape(unit)
				if d then
					out[#out + 1] = d
				end
			end
		end
	end
	table.sort(out, function(a, b)
		if a.x ~= b.x then
			return a.x < b.x
		end
		return a.y < b.y
	end)
	return out
end

-- Doors in one list and not the other (shut or opened since the last check).
local function changed_doors(old, new)
	local function keyed(list)
		local set = {}
		for k = 1, #list do
			local d = list[k]
			set[string.format("%.1f,%.1f,%.1f", d.x, d.y, d.z0)] = d
		end
		return set
	end
	local a, b, out = keyed(old), keyed(new), {}
	for k, d in pairs(a) do
		if not b[k] then
			out[#out + 1] = d
		end
	end
	for k, d in pairs(b) do
		if not a[k] then
			out[#out + 1] = d
		end
	end
	return out
end

-- Does one of these doors stand on the trail ahead of you, or on the baked route ahead (where a
-- way round may have replaced it)? From DOORS_BEHIND metres back.
local DOORS_BEHIND = 30
local function doors_on_trail(doors, px, py, pz)
	if #doors == 0 then
		return false
	end
	local function hits(a, b)
		for k = 1, #doors do
			if Doors.crosses(doors[k], a, b) then
				return true
			end
		end
		return false
	end
	local r = S.route
	if r then
		local from = (S.player_d or 0) - DOORS_BEHIND
		for i = 2, r.n do
			if r.d[i] >= from and not r.brk[i]
				and hits({ r.x[i - 1], r.y[i - 1], r.z[i - 1] }, { r.x[i], r.y[i], r.z[i] }) then
				return true
			end
		end
	end
	local base = S.base_pts
	if base and #base > 1 then
		local best, i0, acc, from = nil, 1, { 0 }, 0
		for i = 1, #base do
			local p = base[i]
			if i > 1 then
				local q = base[i - 1]
				acc[i] = acc[i - 1] + sqrt((p[1] - q[1]) ^ 2 + (p[2] - q[2]) ^ 2 + (p[3] - q[3]) ^ 2)
			end
			local c = sqrt((p[1] - px) ^ 2 + (p[2] - py) ^ 2) + 2 * abs(p[3] - pz)
			if not best or c < best then
				best, i0 = c, i
			end
		end
		from = acc[i0] - DOORS_BEHIND
		for i = 2, #base do
			if acc[i] >= from and not base[i].gap and hits(base[i - 1], base[i]) then
				return true
			end
		end
	end
	return false
end

-- Every second: which doors are shut and locked. When that changes, close them off in the
-- walkable floor and lay the route out again from the baked map (going round the shut doors
-- ahead of where you are then).
local function recheck_doors(px, py, pz)
	if not (S.baked and S.nav) or S.t < (S.doors_next or 0) then
		return
	end
	S.doors_next = S.t + DOORS_RECHECK
	local list = shut_doors()
	local parts = {}
	for k = 1, #list do
		parts[k] = string.format("%.1f,%.1f,%.1f", list[k].x, list[k].y, list[k].z0)
	end
	local key = table.concat(parts, " ")
	S.doors_at = { px, py, pz }
	if key == S.doors_key and S.nav == S.doors_nav then
		return
	end
	local first = S.doors_key == nil and #list == 0
	local same_nav = S.nav == S.doors_nav and S.doors_key ~= nil
	local old = S.shut_doors or {}
	S.doors_key, S.doors_nav = key, S.nav
	S.shut_doors = list
	Doors.block(Nav, S.nav, list)
	if first then
		return -- nothing shut, nothing was: the route stands
	end
	-- Some maps open and shut doors at random all mission long. Only a door that opened or shut
	-- on the trail ahead (or on the baked route a way round replaced) lays the route out again.
	if same_nav and not doors_on_trail(changed_doors(old, list), px, py, pz) then
		S.player_leg, S.player_leg_state = nil, nil
		Record.event(S.t, string.format("%d doors shut and locked; none changed on the trail ahead", #list))
		return
	end
	if use_baked(S.baked, S.main_path, S.live) then
		local text = string.format("%d doors shut and locked%s; the trail goes round %d run%s of them ahead%s",
			#list, #list > 0 and (" (" .. table.concat(parts, " ", 1, min(#parts, 12)) .. (#parts > 12 and " ..." or "") .. ")") or "",
			S.doors_round or 0, (S.doors_round or 0) == 1 and "" or "s",
			(S.doors_failed or 0) > 0 and string.format(", no way round %d", S.doors_failed) or "")
		mod:info("%s", text)
		Record.event(S.t, text)
		project_end_points()
		S.player_d, S.target, S.target_kind = nil, nil, nil
		S.arrows, S.info = {}, {}
		S.target_leg, S.target_leg_key, S.target_leg_route, S.target_leg_soft = nil, nil, nil, nil
		S.player_leg, S.player_leg_state = nil, nil
	end
end

-- Room for a rune of radius r on the floor at (x, y, z): the floor is level all round (8 points)
-- and nothing stands in the circle. Cached like seg_clear.
local function spot_ok(world, x, y, z, r)
	local key = floor(x * 10) .. ":" .. floor(y * 10) .. ":" .. floor(z * 10) .. ":" .. floor(r * 10)
	local cached = S.spot_cache[key]
	if cached == true then
		return true
	end
	if cached and S.t < cached then
		return false
	end
	local z0 = floor_z(world, x, y, z, 0.6)
	local ok = z0 ~= nil
	for k = 0, 7 do
		if not ok then
			break
		end
		local a = k * pi / 4
		local qx, qy = x + r * cos(a), y + r * sin(a)
		local zq = floor_z(world, qx, qy, z, 0.6)
		ok = zq ~= nil and abs(zq - z0) <= 0.12 and seg_clear(world, x, y, z0, qx, qy, zq)
	end
	if S.spot_cache_n > 2000 then
		S.spot_cache, S.spot_cache_n = {}, 0
	end
	S.spot_cache[key] = ok or (S.t + BLOCK_RECHECK)
	S.spot_cache_n = S.spot_cache_n + 1
	return ok
end

-- Height of free space above a floor point (for the beacon), at most BEACON_MAX.
local function headroom(world, x, y, z)
	local key = floor(x * 4) .. ":" .. floor(y * 4) .. ":" .. floor(z * 4)
	local h = S.headroom_cache[key]
	if h then
		return h
	end
	h = BEACON_MAX
	local pw = World.get_data(world, "physics_world")
	if pw then
		local ok, hit, pos = pcall(PhysicsWorld.raycast, pw, Vector3(x, y, z + 0.3), Vector3(0, 0, 1), BEACON_MAX,
			"closest", "collision_filter", BLOCK_FILTER)
		if ok and hit and pos then
			h = min(h, pos.z - z - 0.15)
		end
	end
	S.headroom_cache[key] = h
	return h
end

-- ------------------------------------------------------------------ per-frame logic

-- Objective markers you are already standing at are skipped while others remain, so the trail
-- leads on to the next one instead of vanishing.
local function skip_reached(list, px, py, pz)
	local far = {}
	for i = 1, #list do
		local o = list[i]
		local dx, dy, dz = o[1] - px, o[2] - py, o[3] - pz
		if dx * dx + dy * dy + dz * dz > REACHED * REACHED then
			far[#far + 1] = o
		end
	end
	return (#far > 0) and far or list
end

local baked_leg_for

-- Where on the route a marker is reached from: the start of its baked leg (the route point nearest by
-- walking), else nothing (Route.pick then uses the nearest route point).
local function leg_place(c)
	local lg = baked_leg_for(c)
	if lg then
		return lg.d, lg.cx, lg.cy, lg.cz, lg.walk
	end
end

-- The route distance you can really walk to from here, if this is a spot where the nearest route
-- point in a straight line is not it (nil elsewhere).
local function fix_at(px, py, pz)
	local list = S.fix and S.fix[floor(px / S.fix_cell) .. ":" .. floor(py / S.fix_cell)]
	if not list then
		return nil
	end
	local best, bz
	for i = 1, #list do
		local e = list[i]
		local dz = abs(e[1] - pz)
		if dz <= 2 and (not bz or dz < bz) then
			best, bz = e[2], dz
		end
	end
	return best
end

local function pick_target(px, py, pz)
	S.target, S.target_kind = nil, nil
	local r = S.route
	if cfg.follow_objectives and collect_objectives(S.objectives) > 0 then
		local candidates = px and skip_reached(S.objectives, px, py, pz) or S.objectives
		local i, d, cx, cy, cz = Route.pick(r, S.player_d or 0, candidates, leg_place)
		if i then
			local o = candidates[i]
			S.target = { o[1], o[2], o[3], d = d, cx = cx, cy = cy, cz = cz, leg = baked_leg_for(o) }
			S.target_kind = "objective"
			return
		end
	end
	local best
	for i = 1, #S.end_points do
		local e = S.end_points[i]
		if not best or e.d > best.d then
			best = e
		end
	end
	if best then
		S.target, S.target_kind = best, "mission end"
	end
	-- No objective and no known mission end (hub, Psykhanium, unknown modes): draw nothing rather
	-- than lead to the arbitrary last point of the route.
end

-- Walkable legs: route -> target (fixed while the target is) and player -> route (re-planned
-- only after you move a few metres, so the arrows do not swing around).
-- Baked leg (traced offline on the game's navmesh) to an objective object at this position.
baked_leg_for = function(t)
	local legs = S.baked_legs
	if not legs then
		return nil
	end
	-- the marker's own legs: those baked for the object nearest the marker (within 3 m; markers
	-- often stand in clusters a metre apart, each with its own leg)
	local near
	for i = 1, #legs do
		local lg = legs[i]
		local dx, dy, dz = lg[1] - t[1], lg[2] - t[2], lg[3] - t[3]
		local d = sqrt(dx * dx + dy * dy + dz * dz)
		if d < 3 and (not near or d < near) then
			near = d
		end
	end
	if not near then
		return nil
	end
	-- several legs for one marker (one per road): this run's shortest walk
	local best
	for i = 1, #legs do
		local lg = legs[i]
		local dx, dy, dz = lg[1] - t[1], lg[2] - t[2], lg[3] - t[3]
		if sqrt(dx * dx + dy * dy + dz * dz) <= near + 0.05 and (not best or (lg.walk or 0) < (best.walk or 0)) then
			best = lg
		end
	end
	return best
end

local function update_legs(px, py, pz)
	local t = S.target
	if t then
		local key = string.format("%.1f:%.1f:%.1f:%.1f:%.1f:%.1f", t[1], t[2], t[3], t.cx, t.cy, t.cz)
		if key ~= S.target_leg_key then
			S.target_leg_key = key
			local lg = t.leg or baked_leg_for(t)
			S.target_leg = lg and lg.pts
			S.target_leg_route = lg and lg.path
			S.target_leg_soft = false
			if not S.target_leg and S.nav then
				S.target_leg = Nav.path(S.nav, t.cx, t.cy, t.cz, t[1], t[2], t[3], 4000, LEG_MARGIN, true)
				S.target_leg_route = S.target_leg and Route.build({ S.target_leg }, 1e9) or nil
				S.target_leg_soft = true
			end
		end
	else
		S.target_leg, S.target_leg_key, S.target_leg_route = nil, nil, nil
	end
	-- Off the route: the way back is walkable when the floor is known, otherwise a straight hint.
	-- Either way it is locked until you move a few metres, so the arrows stay put.
	local info = S.info
	if info and info.off_route and info.cx and (S.nav or cfg.show_hints) then
		local pl = S.player_leg_state
		local dx, dy, dz = pl and (px - pl.x) or 0, pl and (py - pl.y) or 0, pl and (pz - pl.z) or 0
		if not pl or dx * dx + dy * dy + dz * dz > LEG_MOVE * LEG_MOVE or abs((info.d or 0) - pl.d) > 6 then
			local path = S.nav and Nav.path(S.nav, px, py, pz, info.cx, info.cy, info.cz, 4000, LEG_MARGIN, true)
			S.player_leg_hint = not path
			if not path and cfg.show_hints then
				path = { { px, py, pz }, { info.cx, info.cy, info.cz } }
			end
			S.player_leg = path
			S.player_leg_state = { x = px, y = py, z = pz, d = info.d or 0 }
		end
	else
		S.player_leg, S.player_leg_state = nil, nil
	end
end

local function compute(px, py, pz)
	local name = mission_name()
	if name ~= S.mission or (Managers.state and Managers.state.main_path) ~= S.main_path then
		if name then
			build_route(name)
		else
			reset_mission()
		end
	end
	if not S.route then
		S.arrows = {}
		return
	end
	if S.nav_state == "waiting" and S.t >= S.nav_next_poll then
		S.nav_next_poll = S.t + 1
		poll_strikemap()
	end
	recheck_walls()
	recheck_doors(px, py, pz)
	pick_target(px, py, pz)
	update_legs(px, py, pz)
	log_ready()
end

-- ------------------------------------------------------------------ glowing line

-- Strand layout across the band: sideways offsets and a glow class per strand
-- (1 = white-hot core, 2 = bright, 3 = edge, 4 = faint halo).
local band_cache = {}
local function band_profile(width)
	local key = floor(width * 100 + 0.5)
	local prof = band_cache[key]
	if prof then
		return prof
	end
	local n = floor(width / 0.03) + 1
	n = max(5, min(MAX_STRANDS, n))
	if n % 2 == 0 then
		n = n + 1
	end
	local offsets, classes = {}, {}
	for i = 1, n do
		local u = (i - 1) / (n - 1) - 0.5
		offsets[i] = u * width
		local r = abs(u) * 2
		classes[i] = (r < 0.2 and 1) or (r < 0.5 and 2) or (r < 0.8 and 3) or 4
	end
	prof = { offsets = offsets, classes = classes }
	band_cache[key] = prof
	return prof
end

local CLASS_SCALE = { 1.0, 1.0, 0.6, 0.3 }
local CLASS_WHITE = { 0.55, 0.15, 0, 0 }

-- Colours for one stretch of band, quantised so a frame needs only a few dozen colour values.
local function band_colours(palette, prof, base, hint, fade, pulse)
	local lf, lp = floor(fade * 10 + 0.5), floor(pulse * 5 + 0.5)
	local key = (hint and 1000 or 0) + lf * 10 + lp
	local cols = palette[key]
	if cols then
		return cols
	end
	local k = (lf / 10) * (1 + 0.6 * lp / 5)
	local per_class = {}
	for cl = 1, 4 do
		local s = CLASS_SCALE[cl] * k
		local w = min(1, CLASS_WHITE[cl] + 0.35 * lp / 5)
		local rgb = {}
		for ch = 1, 3 do
			local v = base[ch] * s
			v = v + (255 - v) * w
			rgb[ch] = max(0, min(255, floor(v + 0.5)))
		end
		per_class[cl] = Color(255, rgb[1], rgb[2], rgb[3])
	end
	cols = {}
	for i = 1, #prof.classes do
		cols[i] = per_class[prof.classes[i]]
	end
	palette[key] = cols
	return cols
end

-- Jumps and drops: where the route leaves the floor (a drop to the floor below, a jump across a
-- gap, a climb onto a ledge) the line goes over it as an arc from where you leave the floor to
-- where you land, so you can see you have to jump. Ladders get a line up them (find_ladder);
-- lift shafts get nothing. Not a jump: higher than JUMP_UP,
-- deeper than JUMP_DOWN, or straight up or down a shaft (a route gap less than JUMP_SHAFT across).
local JUMP_UP = 1.8         -- highest ledge you climb
local JUMP_DOWN = 12        -- deepest drop drawn
local JUMP_REACH = 10       -- furthest jump or drop, horizontally
local JUMP_SHAFT = 0.8
local JUMP_HOP = 0.5        -- the arc rises this much over a straight line (so it clears the edge)
local JUMP_SAMPLES = 30     -- you land at most this many line samples after a route gap begins
local JUMP_NO_FLOOR = 10    -- ... or after the floor ran out somewhere else

-- The arc a -> b as a flat list x, y, z, ..., or nil when it is not a jump you make.
local function jump_arc(ax, ay, az, bx, by, bz, gap)
	local dx, dy, dz = bx - ax, by - ay, bz - az
	local hl = sqrt(dx * dx + dy * dy)
	if dz > JUMP_UP or dz < -JUMP_DOWN or hl > JUMP_REACH or hl < (gap and JUMP_SHAFT or 0.3) then
		return nil
	end
	local n = max(6, math.ceil((hl + abs(dz)) / 0.3))
	local out = {}
	for i = 0, n do
		local u = i / n
		local z
		if dz < 0 then
			z = az + dz * u * u + 4 * JUMP_HOP * u * (1 - u) -- off the edge, then falling
		else
			z = az + dz * u + 4 * (JUMP_HOP + 0.5 * dz) * u * (1 - u) -- up and over
		end
		out[#out + 1], out[#out + 2], out[#out + 3] = ax + dx * u, ay + dy * u, z
	end
	return out
end

-- Ladders: where the route climbs or drops further than a jump there may be one of the level's
-- ladders (a unit with nodes node_bottom and node_top on the line you climb, node_leave where you
-- step off at the top). The game finds them with this collision filter; so do we. The line goes
-- to the foot, straight up the ladder, and off at the top (or the other way down).
local LADDER_FILTER = "filter_ladder_climb_collision"
local LADDER_NEAR = 3       -- where the route leaves and lands lies this close to the ladder's ends
local LADDER_FRONT = 0.25   -- the line runs this far from the climbing line towards the rungs
local LADDER_MIN = 1.2      -- climbs and drops of at least this much look for a ladder
local LADDER_SAMPLES = 60   -- you land at most this many line samples after leaving the floor

local function ladder_info(unit)
	local info = S.ladder_units[unit]
	if info ~= nil then
		return info
	end
	info = false
	local ok = pcall(function()
		if not (Unit.has_node(unit, "node_bottom") and Unit.has_node(unit, "node_top")) then
			return
		end
		local b = Unit.world_position(unit, Unit.node(unit, "node_bottom"))
		local bx, by, bz = b.x, b.y, b.z
		local t = Unit.world_position(unit, Unit.node(unit, "node_top"))
		local tx, ty, tz = t.x, t.y, t.z
		local lx, ly, lz = tx, ty, tz
		if Unit.has_node(unit, "node_leave") then
			local l = Unit.world_position(unit, Unit.node(unit, "node_leave"))
			lx, ly, lz = l.x, l.y, l.z
		end
		local f = Quaternion.forward(Unit.world_rotation(unit, 1))
		local fx, fy = f.x, f.y
		local fl = sqrt(fx * fx + fy * fy)
		if fl < 1e-3 then
			fx, fy, fl = lx - tx, ly - ty, sqrt((lx - tx) ^ 2 + (ly - ty) ^ 2)
		end
		if fl < 1e-3 or tz - bz < 1 then
			return
		end
		info = { bx, by, bz, tx, ty, tz, lx, ly, lz, fx / fl, fy / fl }
	end)
	if not ok then
		info = false
	end
	S.ladder_units[unit] = info
	return info
end

local function hdist(ax, ay, bx, by)
	return sqrt((ax - bx) ^ 2 + (ay - by) ^ 2)
end

-- The ladder between a (where the route leaves the floor) and b (where it lands, or with landed =
-- false the last point over the gap when the trail ends first), or false.
local function find_ladder(world, ax, ay, az, bx, by, bz, landed)
	local key = string.format("%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%s", ax * 2, ay * 2, az * 2, bx * 2, by * 2, bz * 2, landed and 1 or 0)
	local hit = S.ladder_cache[key]
	if hit ~= nil then
		return hit
	end
	local pw = World.get_data(world, "physics_world")
	local up = bz > az
	local lx, ly, lz, hx, hy, hz = ax, ay, az, bx, by, bz
	if not up then
		lx, ly, lz, hx, hy, hz = bx, by, bz, ax, ay, az
	end
	local found = false
	if pw then
		for q = 0, 2 do
			local u = q / 2
			local ok, actors = pcall(PhysicsWorld.immediate_overlap, pw, "shape", "sphere",
				"position", Vector3(lx + (hx - lx) * u, ly + (hy - ly) * u, lz + (hz - lz) * u + 1), "size", 2,
				"collision_filter", LADDER_FILTER)
			if ok and type(actors) == "table" then
				for i = 1, #actors do
					local ok2, unit = pcall(Actor.unit, actors[i])
					local L = ok2 and unit and ladder_info(unit)
					if L then
						-- the low end at the foot (or on the ladder: you are climbing it) ...
						local low_ok = (hdist(lx, ly, L[1], L[2]) <= LADDER_NEAR and abs(lz - L[3]) <= 1.5)
							or (hdist(lx, ly, L[1], L[2]) <= 1 and lz > L[3] and lz < L[6])
						-- ... and the high end at the top (or, with the trail ending first, beside the ladder)
						local high_ok
						if landed or not up then
							high_ok = (hdist(hx, hy, L[4], L[5]) <= LADDER_NEAR or hdist(hx, hy, L[7], L[8]) <= LADDER_NEAR)
								and abs(hz - L[6]) <= 1.5
						end
						if not landed then
							local near = hdist(bx, by, L[1], L[2]) <= LADDER_NEAR and bz >= L[3] - 1 and bz <= L[6] + 1
							if up then
								high_ok = near
							else
								low_ok = near
							end
						end
						if low_ok and high_ok then
							found = L
							break
						end
					end
				end
			end
			if found then
				break
			end
		end
	end
	if S.ladder_cache_n > 2000 then
		S.ladder_cache, S.ladder_cache_n = {}, 0
	end
	S.ladder_cache[key] = found
	S.ladder_cache_n = S.ladder_cache_n + 1
	return found
end

-- The line from a, to the ladder L, up or down it, and on to b (left out when not landed).
-- Returns the metres drawn.
local function draw_ladder(L, ax, ay, az, bx, by, bz, landed, offsets, cols)
	local ox, oy = L[10] * LADDER_FRONT, L[11] * LADDER_FRONT
	local foot = { L[1] + ox, L[2] + oy, L[3] + LINE_LIFT }
	local top = { L[4] + ox, L[5] + oy, L[6] + LINE_LIFT }
	local off = { L[7], L[8], L[9] + LINE_LIFT }
	local a, b = { ax, ay, az + LINE_LIFT }, landed and { bx, by, bz + LINE_LIFT } or nil
	local pts
	if bz > az then
		pts = { a, foot, top, off, b }
	else
		pts = { a, off, top, foot, b }
	end
	-- on the ladder now: only the way off it is drawn (a line up the ladder would run through you)
	local e = S.eye
	local climbing = e and hdist(e[1], e[2], L[1], L[2]) <= 0.6 and e[3] - 1.6 > L[3] + 0.6 and e[3] - 1.6 < L[6] - 0.2
	local drawn = 0
	for k = 2, #pts do
		local p, q = pts[k - 1], pts[k]
		local vertical = (p == foot and q == top) or (p == top and q == foot)
		local skip = climbing and (vertical or p == a)
		if vertical and not skip then
			Draw.band(p[1], p[2], p[3], q[1], q[2], q[3], offsets, cols, -L[11], L[10])
			drawn = drawn + abs(q[3] - p[3])
		elseif not vertical and not skip and hdist(p[1], p[2], q[1], q[2]) <= LADDER_NEAR + 1 then
			Draw.band(p[1], p[2], p[3], q[1], q[2], q[3], offsets, cols)
			drawn = drawn + hdist(p[1], p[2], q[1], q[2])
		end
	end
	return drawn
end

-- Join consecutive floor samples into a glowing band. Samples come from the player outwards;
-- neighbours further apart than one step (a different leg) are not joined; a drop, jump or climb
-- between them is drawn as an arc (jump_arc).
local function draw_simple_line(world, samples)
	if not Draw.begin(world) then
		return
	end
	local prof = band_profile(cfg.line_width)
	local route_tol = (S.baked or S.nav) and TOL_FLOOR or TOL_BASIC
	local L = max(cfg.trail_length, 1)
	local cycle = L + 2 * PULSE_LEN + 6
	local pulse_at = cfg.pulse and ((S.t * PULSE_SPEED) % cycle - PULSE_LEN) or nil
	local palette = {}
	local prev_x, prev_y, prev_z
	local along = 0
	local straight_blocked = false
	local function colours_at(hint)
		local fade = 1
		if along > 0.6 * L then
			fade = max(0.25, 1 - 0.75 * (along - 0.6 * L) / (0.4 * L))
		end
		local pulse = 0
		if pulse_at then
			pulse = max(0, 1 - abs(along - pulse_at) / PULSE_LEN)
		end
		return band_colours(palette, prof, hint and cfg.hint_colour or cfg.colour, hint, fade, pulse)
	end
	-- a jump or drop: the arc from the floor where you leave to the floor where you land
	local function jump(ax, ay, az, bx, by, bz, gap, landed)
		if abs(bz - az) >= LADDER_MIN then
			local L = find_ladder(world, ax, ay, az, bx, by, bz, landed ~= false)
			if L then
				along = along + draw_ladder(L, ax, ay, az, bx, by, bz, landed ~= false, prof.offsets, colours_at(false))
				return true
			end
		end
		if landed == false then
			return false
		end
		local pts = jump_arc(ax, ay, az, bx, by, bz, gap)
		if not pts then
			return false
		end
		along = along + sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
		local cols = colours_at(false)
		for k = 4, #pts, 3 do
			Draw.band(pts[k - 3], pts[k - 2], pts[k - 1] + LINE_LIFT, pts[k], pts[k + 1], pts[k + 2] + LINE_LIFT, prof.offsets, cols)
		end
		return true
	end
	-- where the floor ran out (a drop, jump or lift on the route, or no floor under it), and how many
	-- samples since
	local left, left_n, left_gap, last_over
	-- standing right at the edge, the first sample is already over the drop: leave from your feet
	local feet = S.eye and { S.eye[1], S.eye[2], S.eye[3] - 1.6, S.eye[3] - 1.6 }
	-- away from a route gap the route itself has to go up or down as much, so a floor point that
	-- snapped to another floor is not taken for a ledge
	local prev_rz
	local function route_steps(rz0, rz1, dz)
		return (rz1 - rz0) * dz > 0 and abs(rz1 - rz0) >= 0.5
	end
	for i = 1, #samples do
		local a = samples[i]
		local z = nil
		local walled = false
		if not a[10] then
			straight_blocked = false
		end
		-- never across a drop, lift or unconnected floor, never past a wall on a straight hint
		if not a[9] and not (a[10] and straight_blocked) and abs(a[6]) <= 0.8 then
			z = floor_z(world, a[1], a[2], a[3], a[7] and TOL_FLOOR or route_tol)
		end
		if z and prev_x then
			local dx, dy = a[1] - prev_x, a[2] - prev_y
			local seg = sqrt(dx * dx + dy * dy)
			if seg <= LINE_STEP * 1.7 and abs(z - prev_z) <= 0.6
				and not seg_clear(world, prev_x, prev_y, prev_z, a[1], a[2], z) then
				-- a wall or prop is in the way: the line stops here
				if a[10] then
					straight_blocked = true
				elseif not a[12] and wall_across(world, prev_x, prev_y, prev_z, a[1], a[2], z) then
					break
				end
				z = nil
				walled = true
			elseif seg <= LINE_STEP * 1.7 and abs(z - prev_z) <= 0.6 then
				along = along + seg
				local cols = colours_at(a[7])
				local ln = surface_line(world, prev_x, prev_y, prev_z, a[1], a[2], z)
				for k = 4, #ln, 3 do
					Draw.band(ln[k - 3], ln[k - 2], ln[k - 1] + LINE_LIFT, ln[k], ln[k + 1], ln[k + 2] + LINE_LIFT, prof.offsets, cols)
				end
			elseif seg <= LINE_STEP * 1.7 and not a[7] and route_steps(prev_rz, a[3], z - prev_z) then
				-- a ledge between two neighbouring floor points
				jump(prev_x, prev_y, prev_z, a[1], a[2], z, false)
			end
		elseif z and left then
			-- landed after a drop or jump (or a short stretch with no floor)
			if left_gap and left_n <= JUMP_SAMPLES
				or left_n <= JUMP_NO_FLOOR and abs(z - left[3]) >= 0.6 and route_steps(left[4], a[3], z - left[3]) then
				jump(left[1], left[2], left[3], a[1], a[2], z, left_gap)
			elseif left_n <= LADDER_SAMPLES and abs(z - left[3]) >= LADDER_MIN then
				-- a long ladder
				local L = find_ladder(world, left[1], left[2], left[3], a[1], a[2], z, true)
				if L then
					along = along + draw_ladder(L, left[1], left[2], left[3], a[1], a[2], z, true, prof.offsets, colours_at(false))
				end
			end
		end
		-- (route gap samples come flagged as hints too: a hint here is a straight guess off the route)
		local guess = a[7] and not a[9]
		if z then
			left = nil
		elseif (prev_x or (i == 1 and feet)) and not walled and not guess then
			left, left_n, left_gap = prev_x and { prev_x, prev_y, prev_z, prev_rz } or feet, 1, a[9] and true or false
		elseif left then
			left_n = left_n + 1
			left_gap = left_gap or (a[9] and true or false)
			if walled or guess then
				left = nil
			end
		end
		if z then
			prev_x, prev_y, prev_z, prev_rz = a[1], a[2], z, a[3]
		else
			prev_x = nil
		end
		last_over = a[9] and a or nil
	end
	-- the trail ends on a ladder: draw the ladder anyway
	if left and left_gap and last_over and left_n <= LADDER_SAMPLES and abs(last_over[3] - left[3]) >= LADDER_MIN then
		jump(left[1], left[2], left[3], last_over[1], last_over[2], last_over[3], true, false)
	end
	Draw.finish()
end

-- The trail as runs of floor points for the magic renderer, using the same rules as the simple
-- line: on a floor, never across a drop, lift or unconnected floor, never through a wall or prop.
-- Each point: { x, y, z, along (m from the player), P (fixed distance, anchors the animation) }.
local function trail_runs(world, samples)
	local route_tol = (S.baked or S.nav) and TOL_FLOOR or TOL_BASIC
	local L = max(cfg.trail_length, 1)
	local runs = {}
	local run
	local prev_x, prev_y, prev_z
	local raw_prev
	local along = 0
	local straight_blocked = false
	for i = 1, #samples do
		local a = samples[i]
		-- distance from the player along the trail (continuous while you walk)
		if raw_prev then
			local dx, dy, dz = a[1] - raw_prev[1], a[2] - raw_prev[2], a[3] - raw_prev[3]
			along = along + sqrt(dx * dx + dy * dy + dz * dz)
		else
			along = (a[8] or 0) * L
		end
		raw_prev = a
		if not a[10] then
			straight_blocked = false
		end
		local z
		if not a[9] and not (a[10] and straight_blocked) and abs(a[6]) <= 0.8 then
			z = floor_z(world, a[1], a[2], a[3], a[7] and TOL_FLOOR or route_tol)
		end
		local joined = false
		if z and prev_x then
			local dx, dy = a[1] - prev_x, a[2] - prev_y
			if dx * dx + dy * dy <= (LINE_STEP * 1.7) ^ 2 and abs(z - prev_z) <= 0.6 then
				if seg_clear(world, prev_x, prev_y, prev_z, a[1], a[2], z) then
					joined = true
				else
					-- a wall or prop is in the way: the line stops here
					if a[10] then
						straight_blocked = true
					elseif not a[12] and wall_across(world, prev_x, prev_y, prev_z, a[1], a[2], z) then
						break
					end
					z = nil
				end
			end
		end
		if z then
			local hint = a[7] and true or false
			local pt = { a[1], a[2], z + MAGIC_LIFT, along, 0, nil, nil, a[11] }
			if joined and run.hint ~= hint then
				-- the colour changes here: the next run starts where this one ends
				local last = run[#run]
				run = { hint = hint, { last[1], last[2], last[3], last[4], 0, nil, nil, last[8] } }
				runs[#runs + 1] = run
			elseif not joined then
				run = { hint = hint }
				runs[#runs + 1] = run
			end
			run[#run + 1] = pt
			prev_x, prev_y, prev_z = a[1], a[2], z
		else
			prev_x = nil
		end
	end
	-- fixed distances: increasing towards the target, the same world point keeps the same value
	local out = {}
	for ri = 1, #runs do
		local r = runs[ri]
		if #r >= 2 then
			local p1 = r[1]
			local sgn = (r[2][8] and p1[8] and r[2][8] < p1[8]) and -1 or 1
			local P = p1[8] and sgn * p1[8] or p1[4]
			p1[5] = P
			for k = 2, #r do
				local p, q = r[k - 1], r[k]
				local ds
				if p[8] and q[8] and abs(q[8] - p[8]) <= 1.5 then
					ds = abs(q[8] - p[8])
				else
					local dx, dy, dz = q[1] - p[1], q[2] - p[2], q[3] - p[3]
					ds = sqrt(dx * dx + dy * dy + dz * dz)
				end
				P = P + ds
				q[5] = P
			end
			out[#out + 1] = r
		end
	end
	return out
end

local function magic_colour(r, g, b)
	return Color(255, r, g, b)
end

local function draw_magic_line(world, samples)
	if not Draw.begin(world) then
		return
	end
	local runs = trail_runs(world, samples)
	local beacon
	local t = S.target
	local last_run = runs[#runs]
	if t and last_run and not last_run.hint and not S.test_until then
		local e = last_run[#last_run]
		local dx, dy, dz = e[1] - t[1], e[2] - t[2], e[3] - t[3]
		if dx * dx + dy * dy + dz * dz <= BEACON_REACH * BEACON_REACH then
			beacon = { e[1], e[2], e[3], h = headroom(world, e[1], e[2], e[3] - MAGIC_LIFT) }
		end
	end
	Magic.draw(Draw.line, magic_colour, runs, {
		t = S.t,
		length = cfg.trail_length,
		width = cfg.line_width / 0.25,
		theme = cfg.theme_override or Magic.THEMES[cfg.colour_key] or Magic.THEMES.gold,
		hint_theme = cfg.hint_theme_override or Magic.THEMES[cfg.hint_key] or Magic.THEMES.white,
		eye = S.eye,
		pulse = cfg.pulse,
		sparkle = cfg.sparkles,
		spot_ok = function(x, y, z, r)
			return spot_ok(world, x, y, z - MAGIC_LIFT, r)
		end,
		beacon = beacon,
	})
	Draw.finish()
end

local function draw_line(world, samples)
	if cfg.style == "magic" then
		draw_magic_line(world, samples)
	else
		draw_simple_line(world, samples)
	end
end

local function is_line_style()
	return cfg.style == "line" or cfg.style == "magic"
end

-- Arrows / discs that may be drawn: on a floor, not on a drop or lift, and with no wall or prop
-- between neighbouring marks (straight hints stop for good at the first one).
local function visible_marks(world, marks, route_tol)
	local keep = {}
	local prev
	local straight_blocked = false
	local reach = cfg.spacing * 1.7
	for i = 1, #marks do
		local a = marks[i]
		if not a[10] then
			straight_blocked = false
		end
		local z
		if not a[9] and not (a[10] and straight_blocked) and abs(a[6]) <= 0.8 then
			z = floor_z(world, a[1], a[2], a[3], a[7] and TOL_FLOOR or route_tol)
		end
		if z and prev then
			local dx, dy = a[1] - prev[1], a[2] - prev[2]
			if dx * dx + dy * dy <= reach * reach and not seg_clear(world, prev[1], prev[2], prev[3], a[1], a[2], z) then
				if a[10] then
					straight_blocked = true
				elseif not a[12] and wall_across(world, prev[1], prev[2], prev[3], a[1], a[2], z) then
					break
				end
				z = nil
			end
		end
		if z then
			keep[#keep + 1] = { a, z }
			prev = { a[1], a[2], z }
		else
			prev = nil
		end
	end
	return keep
end

-- ------------------------------------------------------------------ heading colours

-- Which way you are moving compared with the trail ahead of you: S.heading eases towards +1 while
-- you move along it, -1 while you move away from it, and 0 while you stand still or strafe across.
-- The trail colour is blended towards green or red by that much.
local HEADING_PROBE = 3        -- compare with the direction to the trail point this far ahead
local HEADING_MIN_SPEED = 1.2  -- metres per second; slower counts as standing still
local HEADING_GOOD = 0.5       -- cosine between your motion and the trail at or above which you are on track
local HEADING_BAD = -0.05      -- ... at or below which you are going the wrong way
local HEADING_RATE = 3         -- how fast the colour follows (full swing in about 1/3 s)
local GOOD_COLOUR, BAD_COLOUR = COLOURS.green, COLOURS.red

local function trail_direction(px, py, arrows)
	local last
	for i = 1, #arrows do
		local a = arrows[i]
		local dx, dy = a[1] - px, a[2] - py
		if dx * dx + dy * dy >= HEADING_PROBE * HEADING_PROBE then
			return dx, dy
		end
		last = a
	end
	if last then
		local dx, dy = last[1] - px, last[2] - py
		if dx * dx + dy * dy >= 1.5 * 1.5 then
			return dx, dy
		end
	end
	return nil
end

local function update_heading(px, py, arrows)
	local now = S.t
	local m = S.motion
	if not m then
		S.motion = { x = px, y = py, t = now, vx = 0, vy = 0 }
		return
	end
	local dt = now - m.t
	if dt <= 0 then
		return
	end
	if dt > 1 then
		m.vx, m.vy = 0, 0 -- a pause, a respawn or a teleport: start again
	else
		local k = min(1, dt * 8)
		m.vx = m.vx + ((px - m.x) / dt - m.vx) * k
		m.vy = m.vy + ((py - m.y) / dt - m.vy) * k
	end
	m.x, m.y, m.t = px, py, now
	local want = 0
	local speed = sqrt(m.vx * m.vx + m.vy * m.vy)
	local wx, wy = trail_direction(px, py, arrows)
	if wx and speed >= HEADING_MIN_SPEED then
		local cosv = (m.vx * wx + m.vy * wy) / (speed * sqrt(wx * wx + wy * wy))
		if cosv >= HEADING_GOOD then
			want = 1
		elseif cosv <= HEADING_BAD then
			want = -1
		end
	end
	local h = S.heading or 0
	local step = HEADING_RATE * min(dt, 0.25)
	if h < want then
		h = min(want, h + step)
	elseif h > want then
		h = max(want, h - step)
	end
	S.heading = h
end

local function blend(base, to, a)
	return {
		floor(base[1] + (to[1] - base[1]) * a + 0.5),
		floor(base[2] + (to[2] - base[2]) * a + 0.5),
		floor(base[3] + (to[3] - base[3]) * a + 0.5),
	}
end

local theme_cache = {}
local function blend_theme(base, to, a, key)
	local k = key .. ":" .. floor(a * 20 + 0.5)
	local th = theme_cache[k]
	if not th then
		a = floor(a * 20 + 0.5) / 20
		th = {
			core = blend(base.core, to.core, a),
			glow = blend(base.glow, to.glow, a),
			aura = blend(base.aura, to.aura, a),
			braid = { blend(base.braid[1], to.braid[1], a), blend(base.braid[2], to.braid[2], a) },
			spark = blend(base.spark, to.spark, a),
		}
		theme_cache[k] = th
	end
	return th
end

-- The colours to draw with this frame (cfg.colour / cfg.hint_colour, and the magic themes).
local function apply_heading_colours()
	local h = cfg.direction_colours and (S.heading or 0) or 0
	local a = floor(abs(h) * 20 + 0.5) / 20
	if a <= 0 then
		cfg.colour, cfg.hint_colour = cfg.base_colour, cfg.base_hint_colour
		cfg.theme_override, cfg.hint_theme_override = nil, nil
		return
	end
	local to = h > 0 and GOOD_COLOUR or BAD_COLOUR
	cfg.colour = blend(cfg.base_colour, to, a)
	cfg.hint_colour = blend(cfg.base_hint_colour, to, a)
	local to_theme = Magic.THEMES[h > 0 and "green" or "red"]
	local base = Magic.THEMES[cfg.colour_key] or Magic.THEMES.gold
	local hint = Magic.THEMES[cfg.hint_key] or Magic.THEMES.white
	cfg.theme_override = blend_theme(base, to_theme, a, cfg.colour_key .. (h > 0 and "+" or "-"))
	cfg.hint_theme_override = blend_theme(hint, to_theme, a, "h" .. cfg.hint_key .. (h > 0 and "+" or "-"))
end

local function draw_frame(world, unit)
	local r = S.route
	local t = S.target
	if not t then
		Draw.clear()
		return
	end
	-- Fresh this frame: POSITION_LOOKUP can hand back a vector the engine has already invalidated.
	local p = Unit.world_position(unit, 1)
	local px, py, pz = p.x, p.y, p.z
	S.eye = { px, py, pz + 1.6 }
	local is_line = is_line_style()
	local phase = (cfg.animate and not is_line) and (S.t * FLOW_SPEED) or 0
	local opts = {
		trail_length = cfg.trail_length,
		spacing = is_line and LINE_STEP or cfg.spacing,
		hints = cfg.show_hints,
		continuity = 0.04,
		player_leg = S.player_leg,
		player_leg_hint = S.player_leg_hint,
		target_leg = S.target_leg,
		target_leg_route = S.target_leg_route,
		target_leg_soft = S.target_leg_soft,
	}
	local fd = fix_at(px, py, pz)
	if fd then
		opts.d_lo, opts.d_hi = fd - FIX_WINDOW, fd + FIX_WINDOW
	end
	local m = S.motion
	if m and m.vx * m.vx + m.vy * m.vy >= HEADING_MIN_SPEED * HEADING_MIN_SPEED then
		opts.vx, opts.vy = m.vx, m.vy
	end
	local arrows, info = Route.plan(r, { px, py, pz }, S.player_d, t, t.d, t.cx, t.cy, t.cz, opts, phase, S.arrows)
	S.arrows, S.info = arrows, info
	if info.d then
		S.player_d = info.d
	end
	update_heading(px, py, arrows)
	apply_heading_colours()
	if #arrows == 0 then
		Draw.clear()
		return
	end
	if is_line then
		draw_line(world, arrows)
		return
	end
	local c, hc = cfg.colour, cfg.hint_colour
	local route_tol = (S.baked or S.nav) and TOL_FLOOR or TOL_BASIC
	if cfg.style == "discs" then
		if not Draw.begin_decals(world) then
			return
		end
		local keep = visible_marks(world, arrows, route_tol)
		for i = 1, #keep do
			local a, z = keep[i][1], keep[i][2]
			local col = a[7] and hc or c
			Draw.disc(a[1], a[2], z, cfg.size, col[1], col[2], col[3], 1)
		end
		Draw.finish_decals()
		return
	end
	if not Draw.begin(world) then
		return
	end
	local main_colour = Color(255, c[1], c[2], c[3])
	local hint_colour = Color(255, hc[1], hc[2], hc[3])
	local keep = visible_marks(world, arrows, route_tol)
	for i = 1, #keep do
		local a, z = keep[i][1], keep[i][2]
		Draw.chevron(a[1], a[2], z + FLOOR_LIFT, a[4], a[5], a[6], cfg.size,
			a[7] and hint_colour or main_colour, cfg.strokes, 0.14)
	end
	Draw.finish()
end

-- Test arrows are placed once, in front of where you stood, and then stay fixed in the world
-- so you can walk around them and check they sit on the floor.
local function draw_test(world, unit)
	if not S.test_points then
		local p = Unit.world_position(unit, 1)
		local fwd = Quaternion.forward(Unit.world_rotation(unit, 1))
		local fx, fy = fwd.x, fwd.y
		local l = sqrt(fx * fx + fy * fy)
		if l < 1e-3 then
			fx, fy, l = 0, 1, 1
		end
		fx, fy = fx / l, fy / l
		S.test_points = {}
		for i = 1, 4 do
			local x, y = p.x + fx * (1 + i * 1.5), p.y + fy * (1 + i * 1.5)
			S.test_points[i] = { x, y, floor_z(world, x, y, p.z, TOL_BASIC) or p.z, fx, fy }
		end
	end
	if is_line_style() then
		-- an 8 m glowing line straight ahead, through the same drawing path as the real trail
		if not S.test_line then
			local a, b = S.test_points[1], S.test_points[4]
			local fx, fy = a[4], a[5]
			S.test_line = {}
			for k = 0, 16 do
				local x, y = a[1] - fx * 1.5 + fx * k * LINE_STEP, a[2] - fy * 1.5 + fy * k * LINE_STEP
				S.test_line[#S.test_line + 1] = { x, y, a[3], fx, fy, 0, false, k / 16 }
			end
		end
		local p = Unit.world_position(unit, 1)
		S.eye = { p.x, p.y, p.z + 1.6 }
		draw_line(world, S.test_line)
		return
	end
	if not Draw.begin(world) then
		return
	end
	local c = cfg.colour
	local colour = Color(255, c[1], c[2], c[3])
	for i = 1, #S.test_points do
		local tp = S.test_points[i]
		Draw.chevron(tp[1], tp[2], tp[3] + FLOOR_LIFT, tp[4], tp[5], 0, cfg.size, colour, cfg.strokes, 0.14)
	end
	Draw.finish()
end

-- ------------------------------------------------------------------ your own trail and the recording

-- Your own trail has its own line object, so it shows whether the main trail is on or off.
local MINE = { world = nil, lo = nil, shown = false }
local MINE_LIFT = 0.08     -- height above where you stood
local MINE_SIDE = 0.05     -- the two side strands, metres from the middle one
local MINE_NEAR = 90       -- only the part within this distance of you is drawn
local MINE_MAX = 700       -- pieces per frame
local MINE_POST = 1.1      -- height of the post at each of your points

local function mine_clear()
	if MINE.lo and MINE.world then
		pcall(LineObject.reset, MINE.lo)
		pcall(LineObject.dispatch, MINE.world, MINE.lo)
	end
	MINE.shown = false
end

local function mine_strip(lo, pts, px, py, budget, mid, edge)
	local near2 = MINE_NEAR * MINE_NEAR
	for i = 2, #pts do
		if budget <= 0 then
			return 0
		end
		local a, b = pts[i - 1], pts[i]
		local ax, ay, bx, by = a[1] - px, a[2] - py, b[1] - px, b[2] - py
		if ax * ax + ay * ay <= near2 or bx * bx + by * by <= near2 then
			local dx, dy = b[1] - a[1], b[2] - a[2]
			local l = sqrt(dx * dx + dy * dy)
			local az, bz = a[3] + MINE_LIFT, b[3] + MINE_LIFT
			LineObject.add_line(lo, mid, Vector3(a[1], a[2], az), Vector3(b[1], b[2], bz))
			if l > 1e-3 then
				local sx, sy = -dy / l * MINE_SIDE, dx / l * MINE_SIDE
				LineObject.add_line(lo, edge, Vector3(a[1] + sx, a[2] + sy, az), Vector3(b[1] + sx, b[2] + sy, bz))
				LineObject.add_line(lo, edge, Vector3(a[1] - sx, a[2] - sy, az), Vector3(b[1] - sx, b[2] - sy, bz))
			end
			budget = budget - 1
		end
	end
	return budget
end

local function shade(c, k)
	return Color(255, floor(c[1] * k), floor(c[2] * k), floor(c[3] * k))
end

local function draw_mine(world, px, py)
	local mine, pending, marks = Record.lists()
	if #marks == 0 then
		if MINE.shown then
			mine_clear()
		end
		return
	end
	if MINE.world ~= world then
		MINE.world, MINE.lo = world, nil
	end
	if not MINE.lo then
		local ok, lo = pcall(World.create_line_object, world, false)
		if not ok or not lo then
			return
		end
		MINE.lo = lo
	end
	local lo = MINE.lo
	LineObject.reset(lo)
	local c = cfg.mine_colour
	local bright = Color(255, c[1], c[2], c[3])
	local budget = mine_strip(lo, mine, px, py, MINE_MAX, bright, shade(c, 0.6))
	-- the way you have walked since your last point: fainter, it becomes part of the line at your next point
	local dim = shade(c, 0.35)
	mine_strip(lo, pending, px, py, budget, dim, dim)
	local near2 = MINE_NEAR * MINE_NEAR
	for i = 1, #marks do
		local m = marks[i]
		local dx, dy = m[1] - px, m[2] - py
		if dx * dx + dy * dy <= near2 then
			local top = m[3] + MINE_POST
			LineObject.add_line(lo, bright, Vector3(m[1], m[2], m[3] + 0.03), Vector3(m[1], m[2], top))
			LineObject.add_line(lo, bright, Vector3(m[1] - 0.15, m[2], top), Vector3(m[1] + 0.15, m[2], top))
			LineObject.add_line(lo, bright, Vector3(m[1], m[2] - 0.15, top), Vector3(m[1], m[2] + 0.15, top))
		end
	end
	LineObject.dispatch(world, lo)
	MINE.shown = true
end

-- Missions only: the hub has nothing to fix.
local function recording_wanted(name)
	return type(name) == "string" and not name:find("^hub")
end

local function record_frame(px, py, pz)
	if not recording_wanted(S.mission) then
		if Record.active() then
			Record.finish(S.t)
		end
		return
	end
	if Record.mission() ~= S.mission then
		Record.begin(S.mission, S.t, {
			"source " .. tostring(S.source),
			"note " .. tostring(S.source_note),
			"trail " .. (S.visible and "shown" or "hidden"),
		})
	end
	Record.step(S.t, px, py, pz, S.player_d)
	if S.route then
		Record.route(S.t, S.route, S.source)
	end
	local t = S.target
	local key = t and string.format("%s %.1f %.1f %.1f", tostring(S.target_kind), t[1], t[2], t[3]) or "none"
	if key ~= S.rec_target then
		S.rec_target = key
		Record.event(S.t, "target " .. key)
	end
	Record.flush(S.t)
end

local function update(dt)
	S.t = S.t + (dt or 0)
	local unit = local_player_unit()
	if not unit then
		return
	end
	local world = Unit.world(unit)
	S.world = world
	if S.job then
		run_job()
	end
	if S.test_until then
		if S.t < S.test_until then
			draw_test(world, unit)
			return
		end
		S.test_until = nil
		S.test_points, S.test_line = nil, nil
		Draw.clear()
	end
	if S.t >= S.next_compute then
		S.next_compute = S.t + RECOMPUTE_INTERVAL
		local p = Unit.world_position(unit, 1)
		compute(p.x, p.y, p.z)
	end
	local p = Unit.world_position(unit, 1)
	local px, py, pz = p.x, p.y, p.z
	record_frame(px, py, pz)
	draw_mine(world, px, py)
	if not S.visible then
		return
	end
	if not S.route then
		Draw.clear()
		return
	end
	draw_frame(world, unit)
	if S.arrows and #S.arrows > 0 then
		Record.trail(S.t, S.arrows)
	end
end

mod.update = function(dt)
	local ok, err = pcall(update, dt)
	if not ok then
		S.errors = S.errors + 1
		S.last_error = tostring(err)
		if S.errors == 1 or S.errors % 600 == 0 then
			mod:error("update failed (%d): %s", S.errors, S.last_error)
		end
	end
end

-- ------------------------------------------------------------------ lifecycle

-- Touch engine drawing objects only while their world is known to be alive.
local function safe_clear()
	if in_gameplay() then
		pcall(Draw.clear)
	else
		Draw.forget()
	end
end

local function safe_destroy()
	if in_gameplay() then
		pcall(Draw.destroy)
	else
		Draw.forget()
	end
end

mod.on_setting_changed = function()
	read_settings()
	S.floor_cache, S.floor_cache_n = {}, 0
	safe_clear()
end

local function mine_forget()
	MINE.world, MINE.lo, MINE.shown = nil, nil, false
end

local function mine_destroy()
	if in_gameplay() and MINE.lo and MINE.world then
		pcall(LineObject.reset, MINE.lo)
		pcall(LineObject.dispatch, MINE.world, MINE.lo)
		pcall(World.destroy_line_object, MINE.world, MINE.lo)
	end
	mine_forget()
end

mod.on_game_state_changed = function(status, state_name)
	if state_name == "GameplayStateRun" then
		S.in_gameplay = (status == "enter")
		pcall(Record.finish, S.t)
		Draw.forget()
		mine_forget()
		reset_mission()
	elseif state_name == "StateGameplay" or state_name == "StateLoading" or state_name == "StateMainMenu" then
		S.in_gameplay = false
		pcall(Record.finish, S.t)
		Draw.forget()
		mine_forget()
		reset_mission()
	end
end

mod.on_disabled = function()
	pcall(Record.finish, S.t)
	mine_destroy()
	safe_destroy()
end

mod.on_unload = function()
	pcall(Record.finish, S.t)
	mine_destroy()
	safe_destroy()
end

mod.toggle_trail = function()
	S.visible = not S.visible
	if not S.visible then
		safe_clear()
	end
	pcall(Record.event, S.t, S.visible and "trail shown" or "trail hidden")
end

-- Hotkeys for your own trail. Silent: the line itself shows what happened.
local function hotkey(what, fn)
	local ok, err = pcall(function()
		if not Record.active() then
			return
		end
		local unit = local_player_unit()
		if not unit then
			return
		end
		local p = Unit.world_position(unit, 1)
		fn(p.x, p.y, p.z)
	end)
	if not ok then
		mod:error("%s failed: %s", what, tostring(err))
	end
end

mod.mark_point = function()
	hotkey("adding a point to your trail", function(x, y, z)
		Record.mark(S.t, x, y, z)
	end)
end

mod.undo_point = function()
	hotkey("removing your last point", function()
		Record.undo(S.t)
	end)
end

-- ------------------------------------------------------------------ commands

local function fmt_v(x, y, z)
	return string.format("(%.1f, %.1f, %.1f)", x, y, z)
end

local function dist(ax, ay, az, bx, by, bz)
	local dx, dy, dz = ax - bx, ay - by, az - bz
	return sqrt(dx * dx + dy * dy + dz * dz)
end

mod:command("wtg_status", mod:localize("cmd_status"), function()
	if not in_gameplay() then
		mod:echo("Where To Go: not in a mission or the hub yet.")
		return
	end
	local name = mission_name()
	local entry = name and MAPS[name]
	mod:echo("Where To Go: mission %s, map data %s, trail %s", tostring(name), entry and "yes" or "no",
		S.visible and "on" or "off")
	if name and name ~= S.mission then
		build_route(name)
	end
	if not S.route then
		mod:echo("No route: %s", S.source_note or "not in a mission")
		return
	end
	mod:echo("Route from %s: %d points, %.0f m%s", S.source, S.route.n, S.route.length,
		S.source_note and (" (" .. S.source_note .. ")") or "")
	mod:echo("Walkable floor: %s (%s)", tostring(S.nav_state), tostring(S.nav_note))
	local unit = local_player_unit()
	if unit then
		local p = Unit.world_position(unit, 1)
		local d, cx, cy, cz, h, v = Route.locate(S.route, p.x, p.y, p.z, S.player_d, S.player_d and 0.04 or 0)
		mod:echo("You: %s, %.0f m along the route, %.1f m from it (%.1f m height)", fmt_v(p.x, p.y, p.z), d or -1,
			h or -1, v or -1)
		if entry then
			for i = 1, #entry.end_points do
				local e = entry.end_points[i]
				mod:echo("Mission end (%s) %s is %.0f m away", entry.end_kind, fmt_v(e[1], e[2], e[3]),
					dist(p.x, p.y, p.z, e[1], e[2], e[3]))
			end
		end
	end
	local n = collect_objectives(S.objectives)
	mod:echo("Objective markers: %d. Leading to: %s", n, S.target
		and (S.target_kind .. " " .. fmt_v(S.target[1], S.target[2], S.target[3]))
		or "nothing (no objective marker and no known mission end here)")
	local st = Draw.stats()
	mod:echo("Drawing: style %s, %d arrows planned, %d lines last frame, errors %d%s", cfg.style, #(S.arrows or {}),
		st.lines, S.errors, S.last_error and (" (" .. S.last_error .. ")") or "")
end)

mod:command("wtg_test", mod:localize("cmd_test"), function()
	S.test_until = S.t + 20
	S.test_points, S.test_line = nil, nil
	mod:echo("%s", is_line_style()
		and "Placing a test line on the floor in front of you for 20 seconds. Walk around it: it should stay put."
		or "Placing 4 test arrows on the floor in front of you for 20 seconds. Walk around them: they should stay put.")
end)

mod:command("wtg_toggle", mod:localize("cmd_toggle"), function()
	mod.toggle_trail()
end)

-- For the offline test harness (tools/test_where_to_go.py); unused in game.
mod.__test = { state = S, magic = Magic, cfg = cfg, baked_journey = baked_journey, record = Record, surface_line = surface_line, jump_arc = jump_arc }
