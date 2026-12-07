-- Where To Go: a trail of arrows on the floor leading to the current objective, then to the mission end.
local mod = get_mod("where_to_go")

local Route = mod:io_dofile("where_to_go/scripts/mods/where_to_go/route")
local Nav = mod:io_dofile("where_to_go/scripts/mods/where_to_go/nav")
local Draw = mod:io_dofile("where_to_go/scripts/mods/where_to_go/draw")
local Magic = mod:io_dofile("where_to_go/scripts/mods/where_to_go/magic")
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
end

read_settings()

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
	S.nav, S.nav_state, S.nav_note, S.job, S.refined_share = nil, nil, nil, nil, nil
	S.nav_next_poll, S.nav_deadline = 0, 0
	S.target_leg, S.target_leg_key, S.player_leg, S.player_leg_state = nil, nil, nil, nil
	S.target_leg_route = nil
	S.fix, S.fix_cell = nil, 2
	S.announced, S.announce_deadline = false, 0
	S.test_until, S.test_points, S.test_line = nil, nil, nil
	S.heading, S.motion = 0, nil
	S.live, S.walls_up, S.walls_next = nil, nil, 0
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
		mod:info("%s", string.format("trail on in %s, baked from the game's navmesh (%s%% of the route on floor)%s%s",
			tostring(S.mission), tostring(S.baked.on_floor or "?"), S.roads_note and (", roads " .. S.roads_note) or "",
			S.walls_up and #S.walls_up > 0 and string.format(", round %d of %d walls", round, #S.walls_up) or ""))
	elseif S.nav_state == "ready" then
		mod:info("%s", string.format("trail on in %s, following the walkable floor (%.0f%% of the route)",
			tostring(S.mission), (S.refined_share or 0) * 100))
	elseif S.nav_state == "unavailable" or S.t > S.announce_deadline then
		mod:info("%s", string.format("trail on in %s, basic route (%s)", tostring(S.mission),
			tostring(S.nav_note or "no floor data")))
	else
		return
	end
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
		mod:info("%s", string.format("wall at (%.1f, %.1f, %.1f) %s", w[1], w[2], w[3],
			S.walls_up[changed] and "is up: the trail goes round it" or "is gone: the trail goes through"))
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

-- Join consecutive floor samples into a glowing band. Samples come from the player outwards;
-- neighbours further apart than one step (a different leg) or across a drop are not joined.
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
	for i = 1, #samples do
		local a = samples[i]
		local z = nil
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
			elseif seg <= LINE_STEP * 1.7 and abs(z - prev_z) <= 0.6 then
				along = along + seg
				local fade = 1
				if along > 0.6 * L then
					fade = max(0.25, 1 - 0.75 * (along - 0.6 * L) / (0.4 * L))
				end
				local pulse = 0
				if pulse_at then
					pulse = max(0, 1 - abs(along - pulse_at) / PULSE_LEN)
				end
				local cols = band_colours(palette, prof, a[7] and cfg.hint_colour or cfg.colour, a[7], fade, pulse)
				Draw.band(prev_x, prev_y, prev_z + LINE_LIFT, a[1], a[2], z + LINE_LIFT, prof.offsets, cols)
			end
		end
		if z then
			prev_x, prev_y, prev_z = a[1], a[2], z
		else
			prev_x = nil
		end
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
	if not S.visible then
		return
	end
	if not S.route then
		Draw.clear()
		return
	end
	draw_frame(world, unit)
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

mod.on_game_state_changed = function(status, state_name)
	if state_name == "GameplayStateRun" then
		S.in_gameplay = (status == "enter")
		Draw.forget()
		reset_mission()
	elseif state_name == "StateGameplay" or state_name == "StateLoading" or state_name == "StateMainMenu" then
		S.in_gameplay = false
		Draw.forget()
		reset_mission()
	end
end

mod.on_disabled = function()
	safe_destroy()
end

mod.on_unload = function()
	safe_destroy()
end

mod.toggle_trail = function()
	S.visible = not S.visible
	if not S.visible then
		safe_clear()
	end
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
mod.__test = { state = S, magic = Magic, cfg = cfg, baked_journey = baked_journey }
