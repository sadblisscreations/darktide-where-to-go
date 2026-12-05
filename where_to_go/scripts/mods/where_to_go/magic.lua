-- Where To Go: the magical trail.
--
-- Draws, from floor points the caller has already checked (on a floor, nothing in the way):
--   * a ribbon of light: a white-hot core melting into a coloured glow and a deep outer haze,
--     smoothed through the corners. Lines are 1 pixel wide in game, so the ribbon is woven from
--     as many strands as it takes to look solid at its distance from your eyes,
--   * a braid: two threads of a second colour spiralling around the ribbon towards the target,
--   * surges: bright waves of light racing along the ribbon, with a spray of sparks at the front,
--   * embers: motes of light rising from the ribbon and twinkling out,
--   * runes: slowly turning circles of light on the floor every few metres,
--   * a beacon: a column of light wrapped in spirals, with rising halos, where the trail ends.
-- Everything is anchored to the world (fixed route distance and floor position); only time
-- animates. Pure maths: every line goes through add(x1, y1, z1, x2, y2, z2, colour).

local Magic = {}

local sqrt, sin, cos, floor, min, max, pi = math.sqrt, math.sin, math.cos, math.floor, math.min, math.max, math.pi
local TAU = 2 * pi

-- core: the white-hot centre, glow: the main colour, aura: the deep outer haze,
-- braid: the two spiralling threads, spark: embers and sparks.
Magic.THEMES = {
	gold = { core = { 255, 250, 232 }, glow = { 255, 204, 88 }, aura = { 255, 120, 20 },
		braid = { { 120, 220, 255 }, { 214, 140, 255 } }, spark = { 255, 238, 170 } },
	amber = { core = { 255, 244, 220 }, glow = { 255, 156, 40 }, aura = { 228, 72, 12 },
		braid = { { 255, 230, 140 }, { 255, 104, 150 } }, spark = { 255, 214, 150 } },
	cyan = { core = { 236, 255, 255 }, glow = { 86, 220, 255 }, aura = { 36, 104, 255 },
		braid = { { 214, 150, 255 }, { 150, 255, 210 } }, spark = { 200, 246, 255 } },
	green = { core = { 240, 255, 236 }, glow = { 112, 255, 140 }, aura = { 20, 176, 84 },
		braid = { { 236, 255, 130 }, { 110, 220, 255 } }, spark = { 214, 255, 200 } },
	white = { core = { 255, 255, 255 }, glow = { 222, 234, 255 }, aura = { 128, 152, 255 },
		braid = { { 255, 214, 136 }, { 170, 202, 255 } }, spark = { 255, 255, 255 } },
	red = { core = { 255, 236, 224 }, glow = { 255, 86, 60 }, aura = { 190, 14, 40 },
		braid = { { 255, 196, 70 }, { 255, 110, 180 } }, spark = { 255, 204, 150 } },
	purple = { core = { 250, 236, 255 }, glow = { 204, 124, 255 }, aura = { 112, 44, 236 },
		braid = { { 255, 120, 220 }, { 100, 220, 255 } }, spark = { 242, 204, 255 } },
}

local RIBBON = 0.1        -- half-width of the ribbon at the default width, metres
local PX_PER_M = 900      -- screen pixels per metre seen from 1 m away (about 1080p at the usual FOV)
local STRAND_PX = 2.5     -- wanted gap between strands on screen
local MAX_LEVEL = 4       -- at most 2^5 + 1 = 33 strands across the ribbon
local RAMP_IN = 1.2       -- metres over which the trail grows in at the player's feet
local TAIL = 0.3          -- the last 30 % of a trail that does not reach its target dissolves
local DETAIL = 22         -- braid and embers only this far ahead (beyond, they are sub-pixel)
local SMOOTH_REACH = 16   -- corners are rounded this far ahead (beyond, 0.6 m pieces look smooth)
local BRAID_WAVE = 1.7    -- metres per twist of the braid
local BRAID_FLOW = 0.65   -- twists per second, flowing towards the target
local BRAID_R = 0.15      -- braid radius at the default width
local MOTE_SPEED = 0.42   -- ember lifetimes per second
local MOTE_RISE = 0.8     -- metres an ember rises
local RUNE_GAP = 10       -- metres between floor runes
local RUNE_R = 0.42
local RUNE_REACH = 30
local MAX_RUNES = 3
local SURGE_SPEED = 8     -- metres per second
local SURGE_TAIL = 5
local SURGE_HEAD = 0.6
local BEACON_H = 3.2
local MAX_LINES = 2200    -- hard cap per frame

-- Strand layout per level: offsets u in [-1, 1], outermost first so the bright core is drawn
-- last (on top). Levels nest: a finer level keeps every strand of the coarser one, so strands do
-- not jump when the level changes as you walk.
local LEVELS = {}
for L = 0, MAX_LEVEL do
	local n = 2 ^ (L + 1)
	local list = {}
	for k = 0, n do
		list[#list + 1] = 2 * k / n - 1
	end
	table.sort(list, function(a, b)
		local aa, ab = math.abs(a), math.abs(b)
		if aa ~= ab then
			return aa > ab
		end
		return a < b
	end)
	LEVELS[L] = list
end

local function hash(x, y, k)
	local v = sin(floor(x * 20) * 12.9898 + floor(y * 20) * 78.233 + k * 37.719) * 43758.5453
	return v - floor(v)
end

-- ------------------------------------------------------------------ colours

-- per-frame colour cache (engine colours are only valid for the frame they were made in)
local make_colour, cache

local function rgb(r, g, b)
	r = min(255, max(0, floor(r / 4 + 0.5) * 4))
	g = min(255, max(0, floor(g / 4 + 0.5) * 4))
	b = min(255, max(0, floor(b / 4 + 0.5) * 4))
	local key = r * 65536 + g * 256 + b
	local v = cache[key]
	if not v then
		v = make_colour(r, g, b)
		cache[key] = v
	end
	return v
end

-- colour c scaled by k, then blended towards white by w
local function col(c, k, w)
	local r, g, b = c[1] * k, c[2] * k, c[3] * k
	if w and w > 0 then
		if w > 1 then
			w = 1
		end
		r, g, b = r + (255 - r) * w, g + (255 - g) * w, b + (255 - b) * w
	end
	return rgb(r, g, b)
end

-- Ribbon colour across its width: au = 0 (centre) .. 1 (edge).
local ribbon_cache
local function ribbon_colour(theme, au, k, w)
	local band = floor(au * 8 + 0.5)
	local kq, wq = floor(k * 12 + 0.5), floor(w * 10 + 0.5)
	local key = band * 10000 + kq * 100 + wq
	local v = ribbon_cache[key]
	if v then
		return v
	end
	local a = band / 8
	local c1, c2, t, bright
	if a <= 0.13 then
		c1, c2, t, bright = theme.core, theme.core, 0, 1
	elseif a <= 0.5 then
		c1, c2, t, bright = theme.core, theme.glow, (a - 0.13) / 0.37, 1
	else
		c1, c2, t, bright = theme.glow, theme.aura, (a - 0.5) / 0.5, 1 - 0.5 * (a - 0.5) / 0.5
	end
	local s = kq / 12 * bright
	local r = (c1[1] + (c2[1] - c1[1]) * t) * s
	local g = (c1[2] + (c2[2] - c1[2]) * t) * s
	local b = (c1[3] + (c2[3] - c1[3]) * t) * s
	local ww = wq / 10 * (1 - 0.6 * a)
	v = rgb(r + (255 - r) * ww, g + (255 - g) * ww, b + (255 - b) * ww)
	ribbon_cache[key] = v
	return v
end

-- ------------------------------------------------------------------ path

-- Smooth a run of floor points through its corners (Catmull-Rom), never straying more than a
-- few centimetres from the checked straight pieces. Output points:
-- { x, y, z, along, P, is_sample, index in the run (samples only) }.
local function smooth(run, out)
	local n = #run
	local m = 0
	local function emit(x, y, z, along, P, sample, idx)
		m = m + 1
		local o = out[m]
		if not o then
			o = {}
			out[m] = o
		end
		o[1], o[2], o[3], o[4], o[5], o[6], o[7] = x, y, z, along, P, sample, idx
	end
	for i = 1, n - 1 do
		local p0, p1, p2, p3 = run[max(1, i - 1)], run[i], run[i + 1], run[min(n, i + 2)]
		emit(p1[1], p1[2], p1[3], p1[4], p1[5], true, i)
		local ax, ay = p1[1] - p0[1], p1[2] - p0[2]
		local bx, by = p2[1] - p1[1], p2[2] - p1[2]
		local cx, cy = p3[1] - p2[1], p3[2] - p2[2]
		local la, lb, lc = sqrt(ax * ax + ay * ay), sqrt(bx * bx + by * by), sqrt(cx * cx + cy * cy)
		local bend = 0
		if la > 1e-3 and lb > 1e-3 then
			bend = max(bend, 1 - (ax * bx + ay * by) / (la * lb))
		end
		if lc > 1e-3 and lb > 1e-3 then
			bend = max(bend, 1 - (bx * cx + by * cy) / (lb * lc))
		end
		if bend > 0.01 and lb > 0.3 and p1[4] < SMOOTH_REACH then
			local extra = bend > 0.05 and 2 or 1 -- one point rounds a gentle bend, two a sharp one
			for s = 1, extra do
				local t = s / (extra + 1)
				local t2, t3 = t * t, t * t * t
				local x = 0.5 * (2 * p1[1] + (p2[1] - p0[1]) * t + (2 * p0[1] - 5 * p1[1] + 4 * p2[1] - p3[1]) * t2
					+ (3 * p1[1] - p0[1] - 3 * p2[1] + p3[1]) * t3)
				local y = 0.5 * (2 * p1[2] + (p2[2] - p0[2]) * t + (2 * p0[2] - 5 * p1[2] + 4 * p2[2] - p3[2]) * t2
					+ (3 * p1[2] - p0[2] - 3 * p2[2] + p3[2]) * t3)
				-- stay close to the checked chord
				local lx, ly = p1[1] + bx * t, p1[2] + by * t
				local dx, dy = x - lx, y - ly
				local d = sqrt(dx * dx + dy * dy)
				if d > 0.1 then
					x, y = lx + dx * 0.1 / d, ly + dy * 0.1 / d
				end
				emit(x, y, p1[3] + (p2[3] - p1[3]) * t, p1[4] + (p2[4] - p1[4]) * t, p1[5] + (p2[5] - p1[5]) * t, false, nil)
			end
		end
	end
	local pn = run[n]
	emit(pn[1], pn[2], pn[3], pn[4], pn[5], true, n)
	return m
end

-- sideways unit normal and unit tangent at point j of a smoothed path
local function normal(c, j, m)
	local a, b = c[max(1, j - 1)], c[min(m, j + 1)]
	local tx, ty = b[1] - a[1], b[2] - a[2]
	local l = sqrt(tx * tx + ty * ty)
	if l < 1e-6 then
		return 0, 1, 1, 0
	end
	tx, ty = tx / l, ty / l
	return -ty, tx, tx, ty
end

-- ------------------------------------------------------------------ pieces

local fade_tail = true

local function visibility(along, L)
	local v = min(1, along / RAMP_IN)
	local tail_start = (1 - TAIL) * L
	if fade_tail and along > tail_start then
		v = v * max(0, 1 - (along - tail_start) / (TAIL * L))
	end
	return v
end

local surge_heads = { 0, 0 }
local function surge(along)
	local best = 0
	for i = 1, 2 do
		local x = along - surge_heads[i]
		local v = 0
		if x >= 0 and x < SURGE_HEAD then
			v = 1 - x / SURGE_HEAD
		elseif x < 0 and x > -SURGE_TAIL then
			local u = 1 + x / SURGE_TAIL
			v = u * u
		end
		if v > best then
			best = v
		end
	end
	return best
end

local eye_x, eye_y, eye_z
local function eye_dist(x, y, z, along)
	if not eye_x then
		return along + 1
	end
	local dx, dy, dz = x - eye_x, y - eye_y, z - eye_z
	return sqrt(dx * dx + dy * dy + dz * dz)
end

local function ribbon_level(dist, half)
	local need = 2 * half * PX_PER_M / max(dist, 0.5) / STRAND_PX
	local L = 0
	while L < MAX_LEVEL and 2 ^ (L + 1) + 1 < need do
		L = L + 1
	end
	return L
end

local function star(add, x, y, z, s, tx, ty, c)
	add(x, y, z - s, x, y, z + s, c)
	add(x - tx * s, y - ty * s, z, x + tx * s, y + ty * s, z, c)
	add(x + ty * s * 0.7, y - tx * s * 0.7, z, x - ty * s * 0.7, y + tx * s * 0.7, z, c)
end

-- a rising ember: a bright head with a fading streak below it
local function ember(add, x, y, z, len, c_head, c_tail)
	add(x, y, z - len * 0.45, x, y, z, c_head)
	add(x, y, z - len, x, y, z - len * 0.45, c_tail)
end

local function ring(add, x, y, z, r, segs, c, a0)
	a0 = a0 or 0
	local px, py = x + r * cos(a0), y + r * sin(a0)
	for k = 1, segs do
		local a = a0 + TAU * k / segs
		local qx, qy = x + r * cos(a), y + r * sin(a)
		add(px, py, z, qx, qy, z, c)
		px, py = qx, qy
	end
end

-- A rune circle on the floor: two rings, a turning hexagram, counter-turning marks.
local function rune(add, x, y, z, r, angle, glow, theme, k)
	local outer = col(theme.glow, 0.8 * k, 0.3 * glow)
	local inner = col(theme.braid[1], 0.85 * k, 0.3 * glow)
	local star_c = col(theme.braid[2], 0.9 * k, 0.4 * glow)
	local marks = col(theme.spark, 0.95 * k, 0.3 * glow)
	ring(add, x, y, z, r, 28, outer, angle * 0.25)
	ring(add, x, y, z, r * 0.8, 24, inner, -angle * 0.25)
	for tri = 0, 1 do
		local a0 = angle + tri * pi / 3
		for e = 0, 2 do
			local a1, a2 = a0 + e * TAU / 3, a0 + (e + 1) * TAU / 3
			add(x + 0.76 * r * cos(a1), y + 0.76 * r * sin(a1), z, x + 0.76 * r * cos(a2), y + 0.76 * r * sin(a2), z, star_c)
		end
	end
	for e = 0, 11 do
		local a = -angle * 0.5 + e * TAU / 12
		local ca, sa = cos(a), sin(a)
		add(x + 0.85 * r * ca, y + 0.85 * r * sa, z, x + 0.97 * r * ca, y + 0.97 * r * sa, z, marks)
	end
end

local function beacon(add, b, t, theme, spot_ok)
	local x, y, z = b[1], b[2], b[3]
	local H = b.h or BEACON_H -- shorter under a low ceiling
	if H < 0.8 then
		return
	end
	local wide = spot_ok(x, y, z, 0.8)
	-- the column: a white-hot core fading into the glow colour as it rises
	local seg = 5
	for k = 0, 4 do
		local ox, oy = 0, 0
		if k > 0 then
			local a = k * TAU / 4 + t * 0.8
			ox, oy = 0.03 * cos(a), 0.03 * sin(a)
		end
		for s = 0, seg - 1 do
			local f = s / seg
			add(x + ox, y + oy, z + H * f, x + ox, y + oy, z + H * (s + 1) / seg,
				col(theme.core, 1 - 0.55 * f, 0.1 * (1 - f)))
		end
	end
	-- spirals wound around the column, turning and narrowing as they rise
	local turns = 1.6
	local steps = 26
	for k = 0, 2 do
		local c0 = (k == 0 and theme.glow) or theme.braid[k]
		local px, py, pz
		for s = 0, steps do
			local f = s / steps
			local a = t * 1.4 + k * TAU / 3 + f * turns * TAU
			local r = 0.24 - 0.12 * f
			local qx, qy, qz = x + r * cos(a), y + r * sin(a), z + 0.05 + f * (H - 0.2)
			if px then
				add(px, py, pz, qx, qy, qz, col(c0, 1 - 0.65 * f, 0.25 * (1 - f)))
			end
			px, py, pz = qx, qy, qz
		end
	end
	-- a short well of light at the base
	for k = 0, 15 do
		local a = k * TAU / 16 + t * 0.3
		local r = 0.32
		add(x + r * cos(a), y + r * sin(a), z + 0.02, x + r * cos(a), y + r * sin(a), z + 0.35 + 0.15 * sin(t * 3 + k),
			col(theme.aura, 0.75, 0.1))
	end
	-- halos rising up the column
	for k = 0, 1 do
		local life = (t * 0.45 + k * 0.5) % 1
		local h = 0.1 + life * max(0.2, H - 0.4)
		local fade = sin(pi * life)
		local c = col(theme.braid[k + 1], 0.3 + 0.7 * fade, 0.25 * fade)
		ring(add, x, y, z + h, 0.3 + 0.14 * life, 20, c, t)
	end
	-- embers spiralling up
	for k = 0, 9 do
		local life = (t * 0.35 + k / 10) % 1
		local a = k * TAU / 10 + t * 1.3 + life * 2
		local r = 0.3 + 0.25 * life
		local glow = sin(pi * life)
		ember(add, x + r * cos(a), y + r * sin(a), z + 0.1 + life * min(2.4, H - 0.3), 0.12,
			col(theme.spark, 0.5 + 0.5 * glow, 0.4 * glow), col(theme.glow, 0.35 * glow + 0.15, 0))
	end
	if wide then
		rune(add, x, y, z + 0.02, 0.75, t * 0.5, 0.3 + 0.3 * sin(t * 2.2), theme, 1)
	end
end

-- ------------------------------------------------------------------ main

local paths, path_len = {}, {}

-- runs: arrays of floor points { x, y, z, along, P } (run.hint = an off-route hint): along =
-- metres from the player along the drawn trail, P = fixed distance (anchors the animation).
-- opts: t (seconds), length (trail length), width (scale, 1 = default), theme, hint_theme,
-- eye = { x, y, z } (sets how many strands the ribbon needs), pulse (surges), sparkle (braid,
-- embers, runes, beacon), spot_ok(x, y, z, r) -> true when a circle of radius r around a floor
-- point is level and clear, beacon = { x, y, z, h = headroom } or nil.
-- Drawn in order of importance (ribbon, beacon, runes, braid, embers), so if a frame ever hits
-- the line cap, only the finest detail is left out. Returns the number of lines drawn.
Magic.counts = {} -- lines per part in the last frame (for /wtg_status)

function Magic.draw(add_line, colour_fn, runs, opts)
	Magic.counts.ribbon, Magic.counts.beacon, Magic.counts.runes, Magic.counts.braid = 0, 0, 0, 0
	make_colour, cache, ribbon_cache = colour_fn, {}, {}
	local lines = 0
	local function add(x1, y1, z1, x2, y2, z2, c)
		if lines < MAX_LINES then
			lines = lines + 1
			add_line(x1, y1, z1, x2, y2, z2, c)
		end
	end
	local t = opts.t or 0
	local L = max(opts.length or 40, 1)
	local ws = opts.width or 1
	local sparkle = opts.sparkle ~= false
	local main = opts.theme
	fade_tail = not opts.beacon -- a trail that reaches its target stays bright to the end
	if opts.eye then
		eye_x, eye_y, eye_z = opts.eye[1], opts.eye[2], opts.eye[3]
	else
		eye_x, eye_y, eye_z = nil, nil, nil
	end
	local cycle = L + SURGE_TAIL + 10
	if opts.pulse ~= false then
		surge_heads[1] = (t * SURGE_SPEED) % cycle - 1
		surge_heads[2] = (t * SURGE_SPEED + cycle / 2) % cycle - 1
	else
		surge_heads[1], surge_heads[2] = -1e9, -1e9
	end
	for ri = 1, #runs do
		paths[ri] = paths[ri] or {}
		path_len[ri] = smooth(runs[ri], paths[ri])
	end

	-- 1) the ribbon
	for ri = 1, #runs do
		local hint = runs[ri].hint
		local theme = hint and opts.hint_theme or main
		local half = RIBBON * ws * (hint and 0.6 or 1)
		local path, m = paths[ri], path_len[ri]
		for j = 1, m - 1 do
			local a, b = path[j], path[j + 1]
			local nax, nay = normal(path, j, m)
			local nbx, nby = normal(path, j + 1, m)
			local mid = (a[4] + b[4]) * 0.5
			local v = visibility(mid, L)
			local sg = surge(mid)
			local k = 0.5 + 0.5 * v
			local reach = 0.25 + 0.75 * v -- the outer strands fade in and out with the trail
			local lvl = ribbon_level(eye_dist((a[1] + b[1]) * 0.5, (a[2] + b[2]) * 0.5, a[3], mid), half)
			local strands = LEVELS[lvl]
			local ax, ay, az, bx, by, bz = a[1], a[2], a[3], b[1], b[2], b[3]
			for s = 1, #strands do
				local u = strands[s]
				local au = u < 0 and -u or u
				if au <= reach then
					local o = u * half
					local h = 0.018 * (1 - au * au)
					add(ax + nax * o, ay + nay * o, az + h, bx + nbx * o, by + nby * o, bz + h,
						ribbon_colour(theme, au, k, 0.75 * sg))
				end
			end
			-- the front of a surge throws sparks
			if sg > 0.9 and sparkle then
				local tx, ty = -nay, nax
				for q = 0, 2 do
					local hq = hash(ax + q, ay, 7)
					local lift = (t * 3 + hq) % 1
					star(add, ax + nax * (hq - 0.5) * 0.3, ay + nay * (hq - 0.5) * 0.3, az + 0.05 + 0.3 * lift,
						0.015 + 0.02 * (1 - lift), tx, ty, col(theme.spark, 1, 0.5))
				end
			end
		end
	end
	Magic.counts.ribbon = lines
	if not sparkle then
		make_colour, cache, ribbon_cache = nil, nil, nil
		return lines
	end

	-- 2) the beacon where the trail ends
	if opts.beacon then
		beacon(add, opts.beacon, t, main, opts.spot_ok)
	end

	Magic.counts.beacon = lines - Magic.counts.ribbon
	-- 3) runes on the floor every few metres (never at the ends of a stretch)
	local runes_left = MAX_RUNES
	for ri = 1, #runs do
		if not runs[ri].hint then
			local path, m, n = paths[ri], path_len[ri], #runs[ri]
			for j = 2, m do
				local p, q = path[j - 1], path[j]
				local qi = q[7]
				if qi and qi >= 3 and qi <= n - 2 and runes_left > 0 and q[4] < RUNE_REACH and q[4] > 2.5
					and floor(p[5] / RUNE_GAP) ~= floor(q[5] / RUNE_GAP) then
					local v = visibility(q[4], L)
					if v > 0.3 and opts.spot_ok(q[1], q[2], q[3], RUNE_R + 0.05) then
						runes_left = runes_left - 1
						local h = hash(q[1], q[2], 5)
						rune(add, q[1], q[2], q[3] + 0.012, RUNE_R * min(1.4, ws), t * 0.4 + h * TAU,
							0.25 + 0.25 * sin(t * 2 + h * 6) + surge(q[4]), main, 0.6 + 0.4 * v)
					end
				end
			end
		end
	end

	Magic.counts.runes = lines - Magic.counts.ribbon - Magic.counts.beacon
	local before = lines
	-- 4) the braid
	local R = BRAID_R * ws
	for ri = 1, #runs do
		if not runs[ri].hint then
			local path, m = paths[ri], path_len[ri]
			for j = 1, m - 1 do
				local a, b = path[j], path[j + 1]
				local mid = (a[4] + b[4]) * 0.5
				local v = visibility(mid, L)
				if v > 0.35 and mid < DETAIL then
					local nax, nay = normal(path, j, m)
					local nbx, nby = normal(path, j + 1, m)
					local dx, dy, dz = b[1] - a[1], b[2] - a[2], b[3] - a[3]
					local len = sqrt(dx * dx + dy * dy)
					local steps = max(1, floor(len / (mid < 8 and 0.1 or 0.2) + 0.5))
					local sg = surge(mid)
					for strand = 0, 1 do
						local c0 = main.braid[strand + 1]
						local px, py, pz
						for s = 0, steps do
							local u = s / steps
							local P = a[5] + (b[5] - a[5]) * u
							local ph = TAU * (P / BRAID_WAVE - BRAID_FLOW * t) + strand * pi
							local nx, ny = nax + (nbx - nax) * u, nay + (nby - nay) * u
							local lat, up = R * sin(ph), 0.07 + 0.055 * cos(ph)
							local x = a[1] + dx * u + nx * lat
							local y = a[2] + dy * u + ny * lat
							local z = a[3] + dz * u + up
							if px then
								local front = 0.5 + 0.5 * cos(ph)
								add(px, py, pz, x, y, z, col(c0, (0.4 + 0.6 * front) * (0.55 + 0.45 * v), 0.3 * front + 0.5 * sg))
							end
							px, py, pz = x, y, z
						end
					end
				end
			end
		end
	end

	Magic.counts.braid = lines - before
	-- 5) embers rising from the ribbon, thicker where the trail dissolves
	for ri = 1, #runs do
		if not runs[ri].hint then
			local path, m = paths[ri], path_len[ri]
			for j = 2, m - 1 do
				local p = path[j]
				if p[6] and p[4] < DETAIL + 4 then
					local x, y = p[1], p[2]
					local h1 = hash(x, y, 1)
					local v = visibility(p[4], L)
					if h1 < ((v < 0.7) and 0.95 or 0.6) and v > 0.03 then
						local h2, h3, h4 = hash(x, y, 2), hash(x, y, 3), hash(x, y, 4)
						local life = (t * MOTE_SPEED * (0.7 + 0.6 * h2) + h3) % 1
						local tw = 0.65 + 0.35 * sin(t * 9 + h3 * TAU)
						local glow = sin(pi * life) * tw
						if glow > 0.12 then
							local nx, ny, tx, ty = normal(path, j, m)
							local lat = (h2 - 0.5) * 0.3 * ws + 0.04 * sin(t * 1.3 + h1 * TAU)
							local c0 = (h4 < 0.2 and main.braid[1]) or (h4 < 0.4 and main.braid[2]) or main.spark
							local ex, ey = x + nx * lat, y + ny * lat
							local ez = p[3] + 0.06 + life * MOTE_RISE * (0.6 + 0.4 * h4)
							ember(add, ex, ey, ez, 0.05 + 0.1 * glow, col(c0, 0.55 + 0.45 * glow, 0.35 * glow),
								col(c0, 0.3 * glow + 0.1, 0))
							if tw > 0.93 and glow > 0.5 then
								star(add, ex, ey, ez, 0.025, tx, ty, col(main.spark, 1, 0.6))
							end
						end
					end
				end
			end
		end
	end
	make_colour, cache, ribbon_cache = nil, nil, nil
	return lines
end

return Magic
