-- Route maths for Where To Go. Pure Lua: no engine calls, so it can be tested offline.
-- Points are plain numbers; a route is a polyline with cumulative distances.

local Route = {}

local sqrt, abs, floor, min, max, huge = math.sqrt, math.abs, math.floor, math.min, math.max, math.huge

local VERT_TOL = 1.2   -- metres of height difference treated as "same floor"
local VERT_W = 4.0     -- cost per metre of height mismatch beyond VERT_TOL
local LIFT_RATIO = 1.5 -- an edge climbing faster than this (vertical / horizontal) is drawn as a lift
local MAX_SKIP = 250   -- metres of lift, drop, jump or ride the trail may continue past (longest: the
                       -- 218 m moving-platform ride in core_research)
local LEG_ON_H = 4.0   -- this close (across) to the way to an objective, you are already on it
local LEG_ON_V = 2.5   -- ... and this close in height
local FIX_ON_H = 2.0   -- this close (across) to the nearest route point, you are on the route
local FIX_ON_V = 1.5   -- ... and this close in height
local BACK_W = 2.0     -- continuity: a metre back along the route weighs this many metres forward
local DIR_W = 1.0      -- metres added for a route piece running against the way you are walking

-- polylines: array of arrays of { x, y, z [, gap = true] }. Consecutive polylines further apart
-- than join_gap metres are joined by a "break" edge, and so is any point flagged gap (a drop,
-- ladder or lift the walkable floor does not connect); break edges get no floor arrows.
function Route.build(polylines, join_gap)
	join_gap = join_gap or 25
	local r = { x = {}, y = {}, z = {}, d = {}, brk = {}, n = 0, length = 0 }
	local n, d = 0, 0
	for li = 1, #polylines do
		local line = polylines[li]
		for i = 1, #line do
			local p = line[i]
			local x, y, z = p[1], p[2], p[3]
			local add = true
			local is_break = false
			if n > 0 then
				local dx, dy, dz = x - r.x[n], y - r.y[n], z - r.z[n]
				local len = sqrt(dx * dx + dy * dy + dz * dz)
				if len < 0.01 then
					add = false
				else
					d = d + len
					is_break = (i == 1 and len > join_gap) or p.gap == true
				end
			end
			if add then
				n = n + 1
				r.x[n], r.y[n], r.z[n], r.d[n], r.brk[n] = x, y, z, d, is_break
			end
		end
	end
	r.n, r.length = n, d
	return r
end

-- Baked flat array { x1, y1, z1, gap1, x2, ... } -> array of { x, y, z, gap = true|nil }
function Route.unflatten4(flat)
	local pts = {}
	for i = 1, #flat - 3, 4 do
		pts[#pts + 1] = { flat[i], flat[i + 1], flat[i + 2], gap = flat[i + 3] == 1 or nil }
	end
	return pts
end

-- Flat number array { x1, y1, z1, x2, ... } -> array of { x, y, z }
function Route.unflatten(flat)
	local pts = {}
	for i = 1, #flat - 2, 3 do
		pts[#pts + 1] = { flat[i], flat[i + 1], flat[i + 2] }
	end
	return pts
end

-- Edge index k such that d[k-1] <= dist <= d[k]
local function edge_at(r, dist)
	local lo, hi = 2, r.n
	while lo < hi do
		local mid = floor((lo + hi) / 2)
		if r.d[mid] < dist then
			lo = mid + 1
		else
			hi = mid
		end
	end
	return lo
end

-- Route edge k (from point k-1 to k) projected onto (px, py, pz): d, cx, cy, cz, h, v, then the edge's
-- horizontal direction ex, ey and its squared horizontal length l2.
local function project(r, k, px, py, pz)
	local X, Y, Z, D = r.x, r.y, r.z, r.d
	local ax, ay, az = X[k - 1], Y[k - 1], Z[k - 1]
	local ex, ey, ez = X[k] - ax, Y[k] - ay, Z[k] - az
	local l2 = ex * ex + ey * ey
	local t = 0
	if l2 > 1e-6 then
		t = ((px - ax) * ex + (py - ay) * ey) / l2
	elseif abs(ez) > 1e-6 then
		t = (pz - az) / ez
	end
	if t < 0 then t = 0 elseif t > 1 then t = 1 end
	local cx, cy, cz = ax + ex * t, ay + ey * t, az + ez * t
	local hx, hy = px - cx, py - cy
	return D[k - 1] + (D[k] - D[k - 1]) * t, cx, cy, cz, sqrt(hx * hx + hy * hy), abs(pz - cz), ex, ey, l2
end

-- Closest route point to (px, py, pz). Height mismatch is penalised so stacked floors
-- do not swap, and hint_d (the last known along-distance) keeps the answer stable.
-- lo, hi (optional): only look between these along-distances (where you can really walk to).
-- vx, vy (optional): how you are walking. Where the route passes one spot twice (out to a dead end
-- and back), the pass running your way wins once its along-distance is close enough.
-- Returns d, cx, cy, cz, horizontal_distance, vertical_distance.
function Route.locate(r, px, py, pz, hint_d, cont_w, lo, hi, vx, vy)
	if r.n < 2 then
		return nil
	end
	cont_w = cont_w or 0
	local best, bd, bx, by, bz, bh, bv = huge
	local k0, k1 = 2, r.n
	if lo then
		k0 = max(2, edge_at(r, max(0, lo)))
		k1 = min(r.n, edge_at(r, min(r.length, hi)))
	end
	for k = k0, k1 do
		local d, cx, cy, cz, h, v, ex, ey, l2 = project(r, k, px, py, pz)
		local cost = h + VERT_W * max(0, v - VERT_TOL)
		if vx and l2 > 1e-6 then
			local c = (ex * vx + ey * vy) / sqrt(l2 * (vx * vx + vy * vy))
			cost = cost + DIR_W * (1 - c) / 2
		end
		if hint_d then
			-- going back costs more than going on: where the route runs out to a dead end and back
			-- along the same corridor, the way back wins once you have reached the turn
			cost = cost + cont_w * ((d >= hint_d) and (d - hint_d) or BACK_W * (hint_d - d))
		end
		if cost < best then
			best, bd, bx, by, bz, bh, bv = cost, d, cx, cy, cz, h, v
		end
	end
	return bd, bx, by, bz, bh, bv
end

-- Where the route first passes (px, py, pz): the earliest point no more than slack (default 1.5)
-- metres further than the closest one. Where the route runs out to a dead end and back past an
-- objective, you reach the objective on the way out.
function Route.locate_first(r, px, py, pz, slack)
	local d, cx, cy, cz, h, v = Route.locate(r, px, py, pz)
	if not d then
		return nil
	end
	local limit = h + VERT_W * max(0, v - VERT_TOL) + (slack or 1.5)
	for k = 2, r.n do
		local fd, fx, fy, fz, fh, fv = project(r, k, px, py, pz)
		if fd < d and fh + VERT_W * max(0, fv - VERT_TOL) <= limit then
			return fd, fx, fy, fz, fh, fv
		end
	end
	return d, cx, cy, cz, h, v
end

-- Position and unit direction (towards increasing distance) at along-distance dist.
function Route.sample(r, dist)
	dist = max(0, min(r.length, dist))
	local k = edge_at(r, dist)
	local d0, d1 = r.d[k - 1], r.d[k]
	local t = (d1 > d0) and (dist - d0) / (d1 - d0) or 0
	local ax, ay, az = r.x[k - 1], r.y[k - 1], r.z[k - 1]
	local ex, ey, ez = r.x[k] - ax, r.y[k] - ay, r.z[k] - az
	local len = sqrt(ex * ex + ey * ey + ez * ez)
	if len < 1e-6 then
		len = 1
	end
	local hl = sqrt(ex * ex + ey * ey)
	local lift = abs(ez) > LIFT_RATIO * hl
	local gap = r.brk[k] or lift
	return ax + ex * t, ay + ey * t, az + ez * t, ex / len, ey / len, ez / len, gap, gap
end

local function edge_is_gap(r, k)
	if r.brk[k] then
		return true
	end
	local ex, ey, ez = r.x[k] - r.x[k - 1], r.y[k] - r.y[k - 1], r.z[k] - r.z[k - 1]
	return abs(ez) > LIFT_RATIO * sqrt(ex * ex + ey * ey)
end

-- Route distance reached after max_len metres of drawable route from from_d towards to_d.
-- Lifts, drops and jumps are never drawn, so they do not use up the trail: without this the
-- trail vanished whenever the next 40 m were a lift shaft or a drop, and came back at the bottom.
-- Returns the end distance and the drawable metres covered.
local function walk_to(r, from_d, to_d, max_len)
	if r.n < 2 then
		return from_d, 0
	end
	local dir = (to_d >= from_d) and 1 or -1
	local k = edge_at(r, max(0, min(r.length, from_d)))
	local d, walked, skipped = from_d, 0, 0
	while true do
		local edge_end = (dir > 0) and r.d[k] or r.d[k - 1]
		local stop = (dir > 0) and min(edge_end, to_d) or max(edge_end, to_d)
		local len = (stop - d) * dir
		if len > 0 then
			if edge_is_gap(r, k) then
				if skipped + len > MAX_SKIP then
					return d, walked
				end
				skipped = skipped + len
			elseif walked + len >= max_len then
				return d + dir * (max_len - walked), max_len
			else
				walked = walked + len
			end
			d = stop
		end
		if d == to_d then
			return d, walked
		end
		k = k + dir
		if k < 2 or k > r.n then
			return d, walked
		end
	end
end

-- Arrows along the route from from_d towards to_d: max_len metres of drawable route, plus any
-- lifts, drops and jumps on the way (those are never drawn).
-- Arrows sit at fixed route distances (multiples of spacing), so they stay put in the world while
-- the player walks past them; phase (0..spacing) only slides them slowly towards the target.
-- Each arrow: { x, y, z, dx, dy, dz, hint, frac, gap, straight, s }: frac is 0 at the player, 1 at
-- the trail end; gap = on a drop/lift/unconnected edge (never drawn); straight = an unverified
-- straight-line hint (drawn only where the game's collision says the way is clear); s = the
-- arrow's fixed distance along its own path (anchors animations to the world).
function Route.trail(r, from_d, to_d, max_len, spacing, phase, out)
	out = out or {}
	local dir = (to_d >= from_d) and 1 or -1
	local end_d, walked = walk_to(r, from_d, to_d, max_len)
	local span = abs(end_d - from_d)
	local reached = end_d == to_d
	local shift = ((phase or 0) % spacing) * dir
	local lo, hi
	if dir > 0 then
		lo, hi = from_d + 0.5, from_d + span
	else
		lo, hi = from_d - span, from_d - 0.5
	end
	local n = #out
	if hi < lo then
		return out, span, reached, walked
	end
	local k0 = math.ceil((lo - shift) / spacing)
	local k1 = floor((hi - shift) / spacing)
	local first, last, step = k0, k1, 1
	if dir < 0 then
		first, last, step = k1, k0, -1
	end
	for k = first, last, step do
		local d = k * spacing + shift
		local x, y, z, dx, dy, dz, hint, gap = Route.sample(r, d)
		n = n + 1
		out[n] = { x, y, z, dx * dir, dy * dir, dz * dir, hint, abs(d - from_d) / max(max_len, 1), gap, false, d }
	end
	return out, span, reached, walked
end

-- Arrows from a (the player) to b (a point on the route), anchored at b so they do not follow
-- the player around. They point and flow towards b.
function Route.leg_to(ax, ay, az, bx, by, bz, max_len, spacing, phase, out)
	out = out or {}
	local ex, ey, ez = bx - ax, by - ay, bz - az
	local len = sqrt(ex * ex + ey * ey + ez * ez)
	if len < 0.6 then
		return out
	end
	local ux, uy, uz = ex / len, ey / len, ez / len
	local s = spacing - ((phase or 0) % spacing)
	local n = #out
	local reach = min(len, max_len)
	while s <= len do
		local from_player = len - s
		if from_player <= reach and from_player > 0.5 then
			n = n + 1
			out[n] = { bx - ux * s, by - uy * s, bz - uz * s, ux, uy, uz, true, from_player / max(max_len, 1), false, true, s }
		end
		s = s + spacing
	end
	return out
end

-- Arrows on a straight leg a -> b, anchored at a (used when no walkable path is known).
-- They are hints: the drawing step drops any that are not over a floor.
function Route.leg(ax, ay, az, bx, by, bz, max_len, spacing, phase, out)
	out = out or {}
	local ex, ey, ez = bx - ax, by - ay, bz - az
	local len = sqrt(ex * ex + ey * ey + ez * ez)
	if len < 0.3 then
		return out
	end
	local ux, uy, uz = ex / len, ey / len, ez / len
	local s = (phase or 0) % spacing
	if s < 0.3 then
		s = s + spacing
	end
	local n = #out
	while s <= len and s <= max_len do
		n = n + 1
		out[n] = { ax + ux * s, ay + uy * s, az + uz * s, ux, uy, uz, true, s / max(max_len, 1), false, true, s }
		s = s + spacing
	end
	return out
end

-- Arrows along a walkable path (from the floor navigation). anchor_end = true keeps them fixed
-- relative to the path's end and lets them grow from the start (player -> route leg); otherwise
-- they are fixed relative to the start (route -> objective leg). soft = true: a path from Strikemap's
-- simplified floor, which can clip a corner; a wall across it skips that piece (arrow[12]) instead
-- of ending the whole trail there.
function Route.path_arrows(points, anchor_end, max_len, spacing, phase, out, hint, soft)
	out = out or {}
	if not points or #points < 2 then
		return out
	end
	local pts = points
	if anchor_end then
		pts = {}
		for i = #points, 1, -1 do
			pts[#pts + 1] = points[i]
		end
	end
	local mini = Route.build({ pts }, 1e9)
	if mini.n < 2 then
		return out
	end
	local n0 = #out
	if anchor_end then
		Route.trail(mini, mini.length, 0, max_len, spacing, phase, out)
	else
		Route.trail(mini, 0, mini.length, max_len, spacing, phase, out)
	end
	if hint or soft then
		for i = n0 + 1, #out do
			if hint then
				out[i][7] = true
				out[i][10] = true
			end
			out[i][12] = soft or nil
		end
	end
	return out
end

-- Pick the target the player should go to next: the candidate closest along the route.
-- candidates: array of { x, y, z }. place (optional): function(candidate) returning d, cx, cy, cz,
-- off for a candidate whose way off the route is known (where its walkable leg starts, and how far
-- that leg is); others are placed at their nearest route point.
-- Returns index, d, cx, cy, cz, off_route_distance.
function Route.pick(r, player_d, candidates, place)
	local bi, bd, bx, by, bz, boff
	local best = huge
	for i = 1, #candidates do
		local c = candidates[i]
		local d, cx, cy, cz, off
		if place then
			d, cx, cy, cz, off = place(c)
		end
		if not d then
			local h, v
			d, cx, cy, cz, h, v = Route.locate_first(r, c[1], c[2], c[3])
			off = d and sqrt(h * h + v * v)
		end
		if d then
			local score = abs(d - player_d) + 0.5 * off
			if score < best then
				best, bi, bd, bx, by, bz, boff = score, i, d, cx, cy, cz, off
			end
		end
	end
	return bi, bd, bx, by, bz, boff
end

-- Plan everything to draw this frame.
-- p: { x, y, z }, target: { x, y, z } or nil (then the route end), opts: trail settings.
-- opts.player_leg / opts.target_leg: walkable paths (player -> route, route -> target) from the
-- floor navigation; without them the legs are straight hints.
-- Returns arrows, info.
function Route.plan(r, p, player_d, target, target_d, target_cx, target_cy, target_cz, opts, phase, out)
	out = out or {}
	for i = #out, 1, -1 do
		out[i] = nil
	end
	local info = {}
	local max_len, spacing = opts.trail_length, opts.spacing
	local cont = player_d and (opts.continuity or 0.04) or 0
	local vx, vy = opts.vx, opts.vy
	local d, cx, cy, cz, h, v = Route.locate(r, p[1], p[2], p[3], player_d, cont, nil, nil, vx, vy)
	if opts.d_lo and d and (h > FIX_ON_H or v > FIX_ON_V) then
		-- off the route at a spot where the nearest route point in a straight line (through a wall
		-- or a floor) is not the one you can walk to: look only near the one you can. On the route
		-- itself the straight-line pick is right (the route can pass one spot twice, e.g. on stairs).
		local fd, fx, fy, fz, fh, fv = Route.locate(r, p[1], p[2], p[3], player_d, cont, opts.d_lo, opts.d_hi, vx, vy)
		if fd then
			d, cx, cy, cz, h, v = fd, fx, fy, fz, fh, fv
			info.fixed = true
		end
	end
	if not d then
		return out, info
	end
	info.d, info.off_h, info.off_v, info.cx, info.cy, info.cz = d, h, v, cx, cy, cz
	-- Already on the way from the route to the objective (its side room, its stairs): lead on along
	-- that way, not back to the route first. opts.target_leg_route: that way as a route.
	local lr = target and opts.target_leg_route
	if lr and lr.n >= 2 then
		local s, _, _, _, lh, lv = Route.locate(lr, p[1], p[2], p[3])
		if s and lh <= LEG_ON_H and lv <= LEG_ON_V and lh < h and s > 1 then
			info.on_leg, info.off_route = true, false
			info.to_d, info.remaining = target_d or r.length, lr.length - s
			local qx, qy, qz = target[1] - p[1], target[2] - p[2], target[3] - p[3]
			info.arrived = qx * qx + qy * qy + qz * qz < 4 * 4
			if not info.arrived then
				Route.trail(lr, s, lr.length, max_len, spacing, phase, out)
			end
			return out, info
		end
	end
	-- off the route: lead back to it first
	info.off_route = h > 8 or v > 4
	if info.off_route then
		if opts.player_leg then
			Route.path_arrows(opts.player_leg, true, max_len, spacing, phase, out, opts.player_leg_hint == true, true)
		elseif opts.hints then
			Route.leg_to(p[1], p[2], p[3], cx, cy, cz, max_len, spacing, phase, out)
		end
	end
	local to_d = target_d or r.length
	info.to_d = to_d
	local _, _, reached, walked = Route.trail(r, d, to_d, max_len, spacing, phase, out)
	info.remaining = abs(to_d - d)
	-- final leg from the route to the target itself
	if target and reached then
		local tx, ty, tz = target[1], target[2], target[3]
		local ox, oy, oz = tx - target_cx, ty - target_cy, tz - target_cz
		local qx, qy, qz = tx - p[1], ty - p[2], tz - p[3]
		local arrived = qx * qx + qy * qy + qz * qz < 4 * 4
		info.arrived = arrived
		if not arrived and ox * ox + oy * oy + oz * oz > 2.5 * 2.5 then
			local left = max(max_len - walked, 15)
			if opts.target_leg then
				Route.path_arrows(opts.target_leg, false, left, spacing, phase, out, false, opts.target_leg_soft)
			elseif opts.hints then
				Route.leg(target_cx, target_cy, target_cz, tx, ty, tz, left, spacing, phase, out)
			end
		end
	end
	return out, info
end

return Route
