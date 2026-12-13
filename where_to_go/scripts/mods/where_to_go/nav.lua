-- Walkable-floor pathfinding for Where To Go, on the navmesh triangles that the Strikemap mod
-- shares through its compatibility API. Pure Lua: no engine calls, testable offline.
--
-- Triangles come as a flat array, 7 numbers each: x1, y1, x2, y2, x3, y3, z (one floor height
-- per triangle). With ctx.links (offline bakes: the game navmesh's own floor connections, 6
-- numbers each: i, j, ax, ay, bx, by) only those triangles are neighbours. Without it (Strikemap's
-- floor in game) neighbours share an edge (same two vertices) and differ by at most LINK_DZ in
-- height. Paths are A* over triangles, then pulled taut through the shared edges ("funnel"),
-- kept a little away from walls and props.

local Nav = {}

local sqrt, floor, abs, min, max, huge = math.sqrt, math.floor, math.abs, math.min, math.max, math.huge

local Q = 100        -- vertex quantisation: 1 cm
local LINK_DZ = 2.5  -- neighbouring triangles may differ this much in stored height (stairs)
local NEAR = 2.0     -- a point this close to a triangle (horizontally) counts as on it

function Nav.new(ctx)
	local t = ctx.triangles
	return {
		t = t,
		n = ctx.tri_count or floor(#t / 7),
		grid = ctx.grid_cell or 16,
		index = ctx.spatial_index or {},
		links = ctx.links,
		cells = {},
		adj = {},
		cx = {},
		cy = {},
		seen = {},
		search = 0,
		ready = false,
	}
end

local function vkey(x, y)
	return floor(x * Q + 0.5) * 1000000 + floor(y * Q + 0.5)
end

local function link(adj, i, j, ax, ay, bx, by)
	local a = adj[i]
	a[#a + 1] = j; a[#a + 1] = ax; a[#a + 1] = ay; a[#a + 1] = bx; a[#a + 1] = by
	local b = adj[j]
	b[#b + 1] = i; b[#b + 1] = ax; b[#b + 1] = ay; b[#b + 1] = bx; b[#b + 1] = by
end

-- Build neighbours. yield (optional) is called every few thousand triangles so the caller can
-- spread the work over several frames.
function Nav.build(nav, yield)
	local t, n, adj, cx, cy = nav.t, nav.n, nav.adj, nav.cx, nav.cy
	local edges = {}
	for i = 1, n do
		adj[i] = {}
	end
	local L = nav.links
	if L then
		-- the navmesh's own connections; every other triangle edge is a wall or a ledge
		local mine = {}
		for k = 1, #L, 6 do
			local i, j, ax, ay, bx, by = L[k], L[k + 1], L[k + 2], L[k + 3], L[k + 4], L[k + 5]
			link(adj, i, j, ax, ay, bx, by)
			local ka, kb = vkey(ax, ay), vkey(bx, by)
			for _, o in ipairs({ i, j }) do
				local e = mine[o]
				if not e then
					e = {}
					mine[o] = e
				end
				e[#e + 1] = ka
				e[#e + 1] = kb
			end
		end
		local wall = {}
		for i = 1, n do
			local b = (i - 1) * 7
			local x1, y1, x2, y2, x3, y3 = t[b + 1], t[b + 2], t[b + 3], t[b + 4], t[b + 5], t[b + 6]
			cx[i], cy[i] = (x1 + x2 + x3) / 3, (y1 + y2 + y3) / 3
			local k1, k2, k3 = vkey(x1, y1), vkey(x2, y2), vkey(x3, y3)
			local e = mine[i] or {}
			for _, pr in ipairs({ { k1, k2 }, { k2, k3 }, { k3, k1 } }) do
				local ka, kb = pr[1], pr[2]
				local linked = false
				for q = 1, #e, 2 do
					if (e[q] == ka and e[q + 1] == kb) or (e[q] == kb and e[q + 1] == ka) then
						linked = true
						break
					end
				end
				if not linked then
					wall[ka], wall[kb] = true, true
				end
			end
			if yield and i % 2000 == 0 then
				yield()
			end
		end
		nav.wall = wall
		nav.ready = true
		return
	end
	for i = 1, n do
		local b = (i - 1) * 7
		local x1, y1, x2, y2, x3, y3, z = t[b + 1], t[b + 2], t[b + 3], t[b + 4], t[b + 5], t[b + 6], t[b + 7]
		cx[i], cy[i] = (x1 + x2 + x3) / 3, (y1 + y2 + y3) / 3
		for e = 1, 3 do
			local ax, ay, bx, by
			if e == 1 then
				ax, ay, bx, by = x1, y1, x2, y2
			elseif e == 2 then
				ax, ay, bx, by = x2, y2, x3, y3
			else
				ax, ay, bx, by = x3, y3, x1, y1
			end
			local ka, kb = vkey(ax, ay), vkey(bx, by)
			if ka > kb then
				ka, kb = kb, ka
			end
			local row = edges[ka]
			if not row then
				row = {}
				edges[ka] = row
			end
			local list = row[kb]
			if list then
				for k = 1, #list do
					local j = list[k]
					if abs(t[(j - 1) * 7 + 7] - z) <= LINK_DZ then
						link(adj, i, j, ax, ay, bx, by)
						list.linked = true
					end
				end
				list[#list + 1] = i
			else
				row[kb] = { i }
			end
		end
		if yield and i % 2000 == 0 then
			yield()
		end
	end
	-- Vertices on an unlinked edge are wall or prop corners; paths keep their distance from them.
	local wall = {}
	local count = 0
	for ka, row in pairs(edges) do
		for kb, list in pairs(row) do
			if not list.linked then
				wall[ka], wall[kb] = true, true
			end
		end
		count = count + 1
		if yield and count % 4000 == 0 then
			yield()
		end
	end
	nav.wall = wall
	nav.ready = true
end

local function cell_list(nav, gx, gy)
	local key = gx .. ":" .. gy
	local list = nav.cells[key]
	if list == nil then
		list = {}
		local packed = nav.index[key]
		if type(packed) == "string" then
			for id in string.gmatch(packed, "%d+") do
				list[#list + 1] = tonumber(id)
			end
		end
		nav.cells[key] = list
	end
	return list
end

local function seg_dist(px, py, ax, ay, bx, by)
	local ex, ey = bx - ax, by - ay
	local l2 = ex * ex + ey * ey
	local u = 0
	if l2 > 1e-9 then
		u = ((px - ax) * ex + (py - ay) * ey) / l2
		if u < 0 then u = 0 elseif u > 1 then u = 1 end
	end
	local dx, dy = px - (ax + ex * u), py - (ay + ey * u)
	return sqrt(dx * dx + dy * dy)
end

-- Horizontal distance from (px, py) to triangle i (0 when inside).
local function tri_dist(t, i, px, py)
	local b = (i - 1) * 7
	local x1, y1, x2, y2, x3, y3 = t[b + 1], t[b + 2], t[b + 3], t[b + 4], t[b + 5], t[b + 6]
	local d1 = (x2 - x1) * (py - y1) - (y2 - y1) * (px - x1)
	local d2 = (x3 - x2) * (py - y2) - (y3 - y2) * (px - x2)
	local d3 = (x1 - x3) * (py - y3) - (y1 - y3) * (px - x3)
	local neg = d1 < 0 or d2 < 0 or d3 < 0
	local pos = d1 > 0 or d2 > 0 or d3 > 0
	if not (neg and pos) then
		return 0
	end
	return min(seg_dist(px, py, x1, y1, x2, y2), seg_dist(px, py, x2, y2, x3, y3), seg_dist(px, py, x3, y3, x1, y1))
end

-- Triangle under (x, y) on the floor nearest height z, or nil.
function Nav.tri_at(nav, x, y, z, max_dz, near)
	max_dz = max_dz or 2.5
	near = near or NEAR
	local t, g, blk = nav.t, nav.grid, nav.blocked
	local gx, gy = floor(x / g), floor(y / g)
	local best, best_cost
	for ox = -1, 1 do
		for oy = -1, 1 do
			local list = cell_list(nav, gx + ox, gy + oy)
			for k = 1, #list do
				local i = list[k]
				local dz = abs(t[(i - 1) * 7 + 7] - z)
				if dz <= max_dz and not (blk and blk[i]) then
					local d = tri_dist(t, i, x, y)
					if d <= near then
						local cost = d + 0.3 * dz
						if not best_cost or cost < best_cost then
							best, best_cost = i, cost
						end
					end
				end
			end
		end
	end
	return best
end

-- ------------------------------------------------------------------ shut doors

-- Does the 2D segment a -> b touch triangle i?
local function seg_hits_tri(t, i, ax, ay, bx, by)
	if tri_dist(t, i, ax, ay) == 0 or tri_dist(t, i, bx, by) == 0 then
		return true
	end
	local b = (i - 1) * 7
	local function cross(px, py, qx, qy, rx, ry)
		return (qx - px) * (ry - py) - (qy - py) * (rx - px)
	end
	for e = 0, 2 do
		local f = (e + 1) % 3
		local cx, cy = t[b + 1 + e * 2], t[b + 2 + e * 2]
		local dx, dy = t[b + 1 + f * 2], t[b + 2 + f * 2]
		local d1, d2 = cross(ax, ay, bx, by, cx, cy), cross(ax, ay, bx, by, dx, dy)
		local d3, d4 = cross(cx, cy, dx, dy, ax, ay), cross(cx, cy, dx, dy, bx, by)
		if ((d1 > 0 and d2 < 0) or (d1 < 0 and d2 > 0)) and ((d3 > 0 and d4 < 0) or (d3 < 0 and d4 > 0)) then
			return true
		end
	end
	return false
end

-- Close the floor along the line a -> b (a shut door, seen from above) for every path until
-- Nav.clear_blocked: triangles the line crosses whose height is between z0 and z1 are left out.
-- Returns how many triangles it closed.
function Nav.block_segment(nav, ax, ay, bx, by, z0, z1)
	local blk = nav.blocked or {}
	nav.blocked = blk
	local t, g = nav.t, nav.grid
	local n = 0
	for gx = floor(min(ax, bx) / g) - 1, floor(max(ax, bx) / g) + 1 do
		for gy = floor(min(ay, by) / g) - 1, floor(max(ay, by) / g) + 1 do
			local list = cell_list(nav, gx, gy)
			for k = 1, #list do
				local i = list[k]
				local z = t[(i - 1) * 7 + 7]
				if not blk[i] and z >= z0 and z <= z1 and seg_hits_tri(t, i, ax, ay, bx, by) then
					blk[i] = true
					n = n + 1
				end
			end
		end
	end
	return n
end

function Nav.clear_blocked(nav)
	nav.blocked = nil
end

-- ------------------------------------------------------------------ A*

local function heap_push(h, f, node, score)
	local n = #h + 1
	h[n], f[n] = node, score
	while n > 1 do
		local p = floor(n / 2)
		if f[p] <= f[n] then
			break
		end
		h[p], h[n] = h[n], h[p]
		f[p], f[n] = f[n], f[p]
		n = p
	end
end

local function heap_pop(h, f)
	local n = #h
	local top = h[1]
	h[1], f[1] = h[n], f[n]
	h[n], f[n] = nil, nil
	n = n - 1
	local i = 1
	while true do
		local l, r, s = i * 2, i * 2 + 1, i
		if l <= n and f[l] < f[s] then s = l end
		if r <= n and f[r] < f[s] then s = r end
		if s == i then
			break
		end
		h[i], h[s] = h[s], h[i]
		f[i], f[s] = f[s], f[i]
		i = s
	end
	return top
end

-- Costs are measured between the points where the path crosses into each triangle (the middle
-- of the shared edge), which follows real walking distance far better than triangle centres.
local function astar(nav, s, goal, ax, ay, gx, gy, max_expand)
	local t, adj, seen, blk = nav.t, nav.adj, nav.seen, nav.blocked
	nav.search = nav.search + 1
	local sid = nav.search
	local gcost, came = { [s] = 0 }, {}
	local ex, ey = { [s] = ax }, { [s] = ay }
	local h, f = {}, {}
	heap_push(h, f, s, 0)
	seen[s] = sid
	local expanded = 0
	-- closest triangle to the goal reached so far (for partial paths up to a ledge or lift)
	local best, best_d = s, huge
	local gz = nav.goal_z or 0
	local function chain_to(node)
		local chain = { node }
		while came[chain[1]] do
			table.insert(chain, 1, came[chain[1]])
		end
		return chain
	end
	while #h > 0 do
		local cur = heap_pop(h, f)
		if cur == goal then
			return chain_to(goal), true
		end
		local bx, by = gx - nav.cx[cur], gy - nav.cy[cur]
		local bd = sqrt(bx * bx + by * by) + 0.5 * abs(t[(cur - 1) * 7 + 7] - gz)
		if bd < best_d then
			best, best_d = cur, bd
		end
		expanded = expanded + 1
		if expanded > max_expand then
			break
		end
		local a = adj[cur]
		local gc = gcost[cur]
		local zc = t[(cur - 1) * 7 + 7]
		local px, py = ex[cur], ey[cur]
		for k = 1, #a, 5 do
			local j = a[k]
			local mx, my = (a[k + 1] + a[k + 3]) * 0.5, (a[k + 2] + a[k + 4]) * 0.5
			local dx, dy = mx - px, my - py
			local dz = t[(j - 1) * 7 + 7] - zc
			local ng = gc + sqrt(dx * dx + dy * dy + dz * dz)
			if not (blk and blk[j]) and (seen[j] ~= sid or ng < gcost[j]) then
				seen[j] = sid
				gcost[j] = ng
				came[j] = cur
				ex[j], ey[j] = mx, my
				local hx, hy = gx - mx, gy - my
				heap_push(h, f, j, ng + sqrt(hx * hx + hy * hy))
			end
		end
	end
	return chain_to(best), false
end

-- Shared edge between neighbouring triangles i and j.
local function portal(nav, i, j)
	local a = nav.adj[i]
	for k = 1, #a, 5 do
		if a[k] == j then
			return a[k + 1], a[k + 2], a[k + 3], a[k + 4]
		end
	end
end

local function cross(ax, ay, bx, by, px, py)
	return (bx - ax) * (py - ay) - (by - ay) * (px - ax)
end

-- Pull the path taut through the portals (simple stupid funnel algorithm).
local function funnel(nav, chain, ax, ay, az, bx, by, bz, margin)
	local t, cx, cy, wall = nav.t, nav.cx, nav.cy, nav.wall or {}
	local L, R, Z = { { ax, ay } }, { { ax, ay } }, { az }
	for k = 1, #chain - 1 do
		local i, j = chain[k], chain[k + 1]
		local px, py, qx, qy = portal(nav, i, j)
		local dx, dy = cx[j] - cx[i], cy[j] - cy[i]
		-- p on the left of the travel direction?
		if cross(0, 0, dx, dy, px - cx[i], py - cy[i]) < 0 then
			px, py, qx, qy = qx, qy, px, py
		end
		-- pull in only the ends that are wall/prop corners; open-floor ends stay where they are
		local ex, ey = qx - px, qy - py
		local len = sqrt(ex * ex + ey * ey)
		local ml = wall[vkey(px, py)] and margin or 0
		local mr = wall[vkey(qx, qy)] and margin or 0
		if len > 1e-6 and ml + mr > 0 then
			local ux, uy = ex / len, ey / len
			if ml + mr >= len - 0.05 then
				local u = len * ml / (ml + mr)
				px, py = px + ux * u, py + uy * u
				qx, qy = px, py
			else
				px, py, qx, qy = px + ux * ml, py + uy * ml, qx - ux * mr, qy - uy * mr
			end
		end
		L[#L + 1] = { px, py }
		R[#R + 1] = { qx, qy }
		Z[#Z + 1] = (t[(i - 1) * 7 + 7] + t[(j - 1) * 7 + 7]) / 2
	end
	L[#L + 1] = { bx, by }
	R[#R + 1] = { bx, by }
	Z[#Z + 1] = bz
	-- A start or end point lying on a portal is degenerate for the funnel (it makes a false
	-- corner), and that portal adds nothing: drop it.
	local first, last = 2, #L - 1
	while first <= last and seg_dist(ax, ay, L[first][1], L[first][2], R[first][1], R[first][2]) < 0.02 do
		first = first + 1
	end
	while last >= first and seg_dist(bx, by, L[last][1], L[last][2], R[last][1], R[last][2]) < 0.02 do
		last = last - 1
	end
	if first > 2 or last < #L - 1 then
		local L2, R2, Z2 = { L[1] }, { R[1] }, { Z[1] }
		for k = first, last do
			L2[#L2 + 1], R2[#R2 + 1], Z2[#Z2 + 1] = L[k], R[k], Z[k]
		end
		L2[#L2 + 1], R2[#R2 + 1], Z2[#Z2 + 1] = L[#L], R[#R], Z[#Z]
		L, R, Z = L2, R2, Z2
	end
	local n = #L
	local pts = { { ax, ay, az } }
	local apx, apy = ax, ay
	local lx, ly, rx, ry = ax, ay, ax, ay
	local api, li, ri = 1, 1, 1
	local i = 2
	local guard = 0
	while i <= n do
		guard = guard + 1
		if guard > n * 4 + 50 then
			break
		end
		local nlx, nly, nrx, nry = L[i][1], L[i][2], R[i][1], R[i][2]
		local restart = false
		-- right side
		if cross(apx, apy, rx, ry, nrx, nry) >= 0 then
			if (apx == rx and apy == ry) or cross(apx, apy, lx, ly, nrx, nry) < 0 then
				rx, ry, ri = nrx, nry, i
			else
				pts[#pts + 1] = { lx, ly, Z[li] }
				apx, apy, api = lx, ly, li
				rx, ry, ri = apx, apy, api
				i = api + 1
				restart = true
			end
		end
		if not restart then
			-- left side
			if cross(apx, apy, lx, ly, nlx, nly) <= 0 then
				if (apx == lx and apy == ly) or cross(apx, apy, rx, ry, nlx, nly) > 0 then
					lx, ly, li = nlx, nly, i
				else
					pts[#pts + 1] = { rx, ry, Z[ri] }
					apx, apy, api = rx, ry, ri
					lx, ly, li = apx, apy, api
					i = api + 1
					restart = true
				end
			end
		end
		if not restart then
			i = i + 1
		end
	end
	pts[#pts + 1] = { bx, by, bz }
	-- drop points that sit on a straight line (or on top of each other)
	local clean = { pts[1] }
	for k = 2, #pts - 1 do
		local a, b, c = clean[#clean], pts[k], pts[k + 1]
		local ex, ey, ez = c[1] - a[1], c[2] - a[2], c[3] - a[3]
		local l2 = ex * ex + ey * ey + ez * ez
		local keep = true
		local cx2, cy2, cz2 = c[1] - b[1], c[2] - b[2], c[3] - b[3]
		if l2 < 1e-6 or cx2 * cx2 + cy2 * cy2 + cz2 * cz2 < 0.05 * 0.05 then
			keep = false
		else
			local u = ((b[1] - a[1]) * ex + (b[2] - a[2]) * ey + (b[3] - a[3]) * ez) / l2
			local qx, qy, qz = a[1] + ex * u - b[1], a[2] + ey * u - b[2], a[3] + ez * u - b[3]
			keep = u <= 0 or u >= 1 or qx * qx + qy * qy + qz * qz > 0.05 * 0.05
		end
		if keep then
			clean[#clean + 1] = b
		end
	end
	clean[#clean + 1] = pts[#pts]
	return clean
end

-- Point of triangle i closest to (px, py), pulled `inset` metres towards its centre.
local function tri_closest(nav, i, px, py, inset)
	local t = nav.t
	local b = (i - 1) * 7
	local x1, y1, x2, y2, x3, y3 = t[b + 1], t[b + 2], t[b + 3], t[b + 4], t[b + 5], t[b + 6]
	local qx, qy = px, py
	if tri_dist(t, i, px, py) > 0 then
		local best = huge
		for _, e in ipairs({ { x1, y1, x2, y2 }, { x2, y2, x3, y3 }, { x3, y3, x1, y1 } }) do
			local ex, ey = e[3] - e[1], e[4] - e[2]
			local l2 = ex * ex + ey * ey
			local u = l2 > 1e-9 and ((px - e[1]) * ex + (py - e[2]) * ey) / l2 or 0
			if u < 0 then u = 0 elseif u > 1 then u = 1 end
			local cx, cy = e[1] + ex * u, e[2] + ey * u
			local d = (cx - px) * (cx - px) + (cy - py) * (cy - py)
			if d < best then
				best, qx, qy = d, cx, cy
			end
		end
	end
	local mx, my = nav.cx[i] - qx, nav.cy[i] - qy
	local ml = sqrt(mx * mx + my * my)
	if ml > 1e-6 then
		local k = min(inset, ml * 0.5) / ml
		qx, qy = qx + mx * k, qy + my * k
	end
	return qx, qy, t[b + 7]
end

-- Walkable path a -> b as points { x, y, z } plus whether b was reached.
-- With partial = true, when the floor does not connect a to b (a drop, ladder or lift), the path
-- still walks as far towards b as the floor allows (up to the ledge or the lift) and returns
-- reached = false. Without it, an unreachable b gives nil.
function Nav.path(nav, ax, ay, az, bx, by, bz, max_expand, margin, partial)
	if not nav.ready then
		return nil
	end
	local s = Nav.tri_at(nav, ax, ay, az)
	if not s then
		return nil
	end
	local g = Nav.tri_at(nav, bx, by, bz)
	-- Start and end on the walkable floor itself: an objective marker is often on a console or a
	-- wall, and running the line all the way to it would take it into the object.
	if tri_dist(nav.t, s, ax, ay) > 0 then
		ax, ay, az = tri_closest(nav, s, ax, ay, 0.05)
	end
	if g and tri_dist(nav.t, g, bx, by) > 0 then
		bx, by, bz = tri_closest(nav, g, bx, by, 0.05)
	end
	if s == g then
		return { { ax, ay, az }, { bx, by, bz } }, true
	end
	nav.goal_z = bz
	local chain, reached = astar(nav, s, g or -1, ax, ay, bx, by, max_expand or 3000)
	if reached then
		return funnel(nav, chain, ax, ay, az, bx, by, bz, margin or 0.45), true
	end
	if not partial or not chain or #chain == 0 then
		return nil
	end
	local px, py, pz = tri_closest(nav, chain[#chain], bx, by, 0.3)
	if #chain == 1 then
		return { { ax, ay, az }, { px, py, pz } }, false
	end
	return funnel(nav, chain, ax, ay, az, px, py, pz, margin or 0.45), false
end

local function plen(pts)
	local l = 0
	for k = 2, #pts do
		local dx, dy, dz = pts[k][1] - pts[k - 1][1], pts[k][2] - pts[k - 1][2], pts[k][3] - pts[k - 1][3]
		l = l + sqrt(dx * dx + dy * dy + dz * dz)
	end
	return l
end
Nav.length = plen

-- Re-trace a polyline across the walkable floor, node pair by node pair. Pairs the floor does
-- not connect (drops, ladders, lifts) stay straight and are flagged gap = true.
-- Returns the new points and the share of the length that follows the floor.
-- max_expand (optional, offline bakes): when the quick 800-triangle search runs out before
-- reaching the next node, search again this far; used if the floor reaches it at walking length.
function Nav.refine(nav, pts, yield, max_expand)
	local out = { { pts[1][1], pts[1][2], pts[1][3] } }
	local on, total = 0, 0
	for k = 2, #pts do
		local a, b = pts[k - 1], pts[k]
		local dx, dy, dz = b[1] - a[1], b[2] - a[2], b[3] - a[3]
		local straight = sqrt(dx * dx + dy * dy + dz * dz)
		total = total + straight
		local path, reached = Nav.path(nav, a[1], a[2], a[3], b[1], b[2], b[3], 800, 0.45, true)
		if not reached and max_expand and max_expand > 800 then
			local full, ok = Nav.path(nav, a[1], a[2], a[3], b[1], b[2], b[3], max_expand, 0.45, false)
			if full and ok and plen(full) <= straight * 2.5 + 10 then
				path, reached = full, true
			end
		end
		if path and plen(path) <= straight * 2.5 + 10 then
			for m = 2, #path do
				out[#out + 1] = path[m]
			end
			if reached then
				on = on + straight
			else
				-- walked up to the ledge / lift; the rest is a jump, climb or ride
				out[#out + 1] = { b[1], b[2], b[3], gap = true }
			end
		else
			out[#out + 1] = { b[1], b[2], b[3], gap = true }
		end
		if yield and k % 6 == 0 then
			yield()
		end
	end
	return out, total > 0 and on / total or 0
end

return Nav
