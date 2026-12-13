-- Ways round shut doors for Where To Go. Pure Lua: no engine calls, testable offline.
--
-- The game's route runs through doors: they are the way. But events shut some and lock them
-- (cm_archives' basement lockdowns shut part of a maze of shutters, and you go round through
-- the rooms beside them). A trail into a door you cannot open is wrong for as long as it stays
-- shut. With the walkable floor known (nav.lua on Strikemap's triangles) and the shut doors
-- closed off in it (Nav.block_segment), each run of shut doors on the route gets the way round
-- traced on the floor and put in place of that stretch of route.
--
-- A door: { x = , y = , z0 = , z1 = , hx = , hy = }: centre, floor and top height, and half the
-- doorway as a vector (the door spans x - hx, y - hy to x + hx, y + hy).

local Doors = {}

local sqrt, abs, min, max, floor = math.sqrt, math.abs, math.min, math.max, math.floor

Doors.GROUP = 40       -- shut doors closer than this along the route are gone round together
Doors.BACK = 60        -- the way round may leave the route up to this far before the first door
Doors.AHEAD = 60       -- and rejoin it up to this far after the last
Doors.ON = 1.0         -- a point this close to the route (and within 1 m of its height) is on it
Doors.EXTRA = 500      -- a way round at most this much longer than the stretch it replaces
Doors.EXPAND = 40000   -- floor search size for one way round
Doors.MARGIN = 0.45    -- distance kept from walls
Doors.STEP = 0.5       -- the way round is compared with the route every this many metres

local function d3(a, b)
	local dx, dy, dz = b[1] - a[1], b[2] - a[2], b[3] - a[3]
	return sqrt(dx * dx + dy * dy + dz * dz)
end

local function cross(px, py, qx, qy, rx, ry)
	return (qx - px) * (ry - py) - (qy - py) * (rx - px)
end

-- Does the piece of route p -> q pass through the door?
function Doors.crosses(door, p, q)
	if max(p[3], q[3]) < door.z0 - 1.0 or min(p[3], q[3]) > door.z0 + 2.0 then
		return false
	end
	local ax, ay, bx, by = door.x - door.hx, door.y - door.hy, door.x + door.hx, door.y + door.hy
	local d1, d2 = cross(p[1], p[2], q[1], q[2], ax, ay), cross(p[1], p[2], q[1], q[2], bx, by)
	local d3_, d4 = cross(ax, ay, bx, by, p[1], p[2]), cross(ax, ay, bx, by, q[1], q[2])
	return ((d1 >= 0 and d2 <= 0) or (d1 <= 0 and d2 >= 0)) and ((d3_ > 0 and d4 < 0) or (d3_ < 0 and d4 > 0))
end

-- Close every door off in the floor. Returns how many triangles that took.
function Doors.block(Nav, nav, doors)
	Nav.clear_blocked(nav)
	local n = 0
	for k = 1, #doors do
		local d = doors[k]
		n = n + Nav.block_segment(nav, d.x - d.hx, d.y - d.hy, d.x + d.hx, d.y + d.hy, d.z0 - 1.0, d.z0 + 2.0)
	end
	return n
end

-- Nearest route piece j - 1 -> j (j in j0 .. j1) to point q, if q is on it: j and the point on it.
local function on_route(pts, j0, j1, q)
	local best, bj, bx, by, bz = Doors.ON, nil, nil, nil, nil
	for j = max(j0, 2), j1 do
		local a, b = pts[j - 1], pts[j]
		if not b.gap then
			local ex, ey = b[1] - a[1], b[2] - a[2]
			local l2 = ex * ex + ey * ey
			local u = l2 > 1e-9 and ((q[1] - a[1]) * ex + (q[2] - a[2]) * ey) / l2 or 0
			u = u < 0 and 0 or (u > 1 and 1 or u)
			local x, y, z = a[1] + ex * u, a[2] + ey * u, a[3] + (b[3] - a[3]) * u
			local h = sqrt((q[1] - x) ^ 2 + (q[2] - y) ^ 2)
			if h <= best and abs(q[3] - z) <= 1.0 then
				best, bj, bx, by, bz = h, j, x, y, z
			end
		end
	end
	if bj then
		return bj, { bx, by, bz }
	end
end

-- Points every STEP metres along a walk: { x, y, z, seg = k } (on walk[k] -> walk[k + 1]).
local function samples(walk)
	local out = {}
	for k = 1, #walk - 1 do
		local a, b = walk[k], walk[k + 1]
		local n = max(1, floor(d3(a, b) / Doors.STEP))
		for i = 0, n - 1 do
			local u = i / n
			out[#out + 1] = { a[1] + (b[1] - a[1]) * u, a[2] + (b[2] - a[2]) * u, a[3] + (b[3] - a[3]) * u, seg = k }
		end
	end
	local e = walk[#walk]
	out[#out + 1] = { e[1], e[2], e[3], seg = #walk }
	return out
end

-- The way round the shut doors on pieces first .. last of the route (never before point lo):
-- { ia, ib, walk }: keep the route to point ia, walk, carry on from point ib. Or nil.
local function way_round(Nav, nav, pts, s, first, last, lo)
	local n = #pts
	local ia0 = first - 1
	for k = first - 2, lo, -1 do
		if pts[k + 1].gap or s[first - 1] - s[k] > Doors.BACK then
			break
		end
		ia0 = k
	end
	local ib0 = last
	for k = last + 1, n do
		if pts[k].gap or s[k] - s[last] > Doors.AHEAD then
			break
		end
		ib0 = k
	end
	local A, B = pts[ia0], pts[ib0]
	local walk, reached = Nav.path(nav, A[1], A[2], A[3], B[1], B[2], B[3], Doors.EXPAND, Doors.MARGIN, false)
	if not (walk and reached and #walk >= 2) then
		return nil
	end
	-- where the walk leaves the route behind the doors, and where it comes back on after them
	local sm = samples(walk)
	local pre, post
	for i = 1, #sm do
		local j, X = on_route(pts, ia0 + 1, first - 1, sm[i])
		if not j then
			break
		end
		pre = { j = j, at = X, i = i }
	end
	for i = #sm, 1, -1 do
		local j, Y = on_route(pts, last + 1, ib0, sm[i])
		if not j then
			break
		end
		post = { j = j, at = Y, i = i }
	end
	if not pre then
		pre = { j = ia0 + 1, at = { A[1], A[2], A[3] }, i = 1 }
	end
	if not post then
		post = { j = ib0, at = { B[1], B[2], B[3] }, i = #sm }
	end
	if pre.i >= post.i then
		return nil -- the walk never leaves the route: nothing to go round
	end
	local way = { pre.at }
	for k = sm[pre.i].seg + 1, sm[post.i].seg do
		local w = walk[k]
		way[#way + 1] = { w[1], w[2], w[3] }
	end
	way[#way + 1] = post.at
	local wl = 0
	for k = 2, #way do
		wl = wl + d3(way[k - 1], way[k])
	end
	if wl - (s[post.j - 1] - s[pre.j - 1]) > Doors.EXTRA then
		return nil
	end
	return { ia = pre.j - 1, ib = post.j, walk = way }
end

-- The route with every run of shut doors on it ahead of you gone round (at = { x, y, z }, where
-- you are: runs more than BEHIND metres back along the route from the nearest point are left;
-- without it, every run). At most MAX_RUNS are gone round. Returns the new points, how many runs
-- were gone round and how many had no way round.
Doors.BEHIND = 30
Doors.MAX_RUNS = 6
function Doors.reroute(Nav, nav, pts, doors, at)
	local n = #pts
	if #doors == 0 or n < 2 then
		return pts, 0, 0
	end
	local s = { 0 }
	for i = 2, n do
		s[i] = s[i - 1] + d3(pts[i - 1], pts[i])
	end
	local from_d = -math.huge
	if at then
		local best
		for i = 1, n do
			local p = pts[i]
			local c = sqrt((p[1] - at[1]) ^ 2 + (p[2] - at[2]) ^ 2) + 2 * abs(p[3] - at[3])
			if not best or c < best then
				best, from_d = c, s[i] - Doors.BEHIND
			end
		end
	end
	local runs = {}
	for i = 2, n do
		if not pts[i].gap and s[i] >= from_d and #runs <= Doors.MAX_RUNS then
			for k = 1, #doors do
				if Doors.crosses(doors[k], pts[i - 1], pts[i]) then
					local r = runs[#runs]
					if r and s[i - 1] - s[r.last] <= Doors.GROUP then
						r.last = i
					else
						runs[#runs + 1] = { first = i, last = i }
					end
					break
				end
			end
		end
	end
	local splices, lo, failed = {}, 1, 0
	for q = 1, min(#runs, Doors.MAX_RUNS) do
		local r = runs[q]
		if r.first - 1 >= lo then
			local sp = way_round(Nav, nav, pts, s, r.first, r.last, lo)
			if sp and sp.ia >= lo then
				splices[#splices + 1] = sp
				lo = sp.ib
			else
				failed = failed + 1
			end
		end
	end
	if #splices == 0 then
		return pts, 0, failed
	end
	local out, i = {}, 1
	local function put(p)
		if #out == 0 or d3(out[#out], p) >= 0.05 then
			out[#out + 1] = p
		end
	end
	for _, sp in ipairs(splices) do
		for k = i, sp.ia do
			put(pts[k])
		end
		for k = 1, #sp.walk do
			put(sp.walk[k])
		end
		i = sp.ib
	end
	for k = i, n do
		put(pts[k])
	end
	return out, #splices, failed
end

return Doors
