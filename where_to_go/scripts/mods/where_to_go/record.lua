-- Where To Go: your own trail (points you add with a hotkey) and a recording of each mission
-- (your walk, your points, the trail the mod showed), so a wrong trail can be found and fixed.
--
-- Files go to %APPDATA%\Fatshark\Darktide\where_to_go\, one per mission, plain text:
--   w t x y z d          your position every metre (d = where the mod placed you along its route, - unknown)
--   m t x y z            you added a point (hotkey)
--   u t                  you removed your last point (hotkey)
--   a t x y z x y z ...  the trail drawn in front of you at that moment (a point about every 4 m)
--   e t text             what the mod did (target changes, walls, trail shown or hidden)
--   route t n why        the mod's route, then n lines "r x y z" ("r x y z gap" where it jumps)
-- t is seconds since the recording started.
local Record = {}

local sqrt, floor, abs, min = math.sqrt, math.floor, math.abs, math.min
local concat = table.concat

local WALK_STEP = 1.0     -- metres between recorded positions
local LOOP_CLOSE = 1.5    -- your line: coming back this close to an earlier point cuts out the loop
local LOOP_DZ = 0.8       -- ... if it is on the same floor
local LOOP_SKIP = 4       -- ... not counting the last few points (they are always close)
local SIMPLIFY = 0.15     -- your line: drop points that sit this close to a straight run
local FLUSH_EVERY = 5     -- seconds between writes to the file
local KEEP_FILES = 50     -- older recordings are deleted
local TRAIL_EVERY = 3     -- seconds between snapshots of the trail drawn
local TRAIL_STEP = 4      -- metres between snapshot points

local R = {
	io = nil, os = nil, dir = nil, ok = false,
	mission = nil, file = nil, t0 = 0, buf = {}, nbuf = 0, last_flush = 0, failed = false,
	last = nil, mine = {}, marks = {}, pending = {}, route = nil, next_trail = 0, enabled = true,
}

local function safe(fn, ...)
	local ok, r = pcall(fn, ...)
	if ok then
		return r
	end
	return nil
end

local function put(line)
	R.nbuf = R.nbuf + 1
	R.buf[R.nbuf] = line
end

local function f2(v)
	return string.format("%.2f", v)
end

local function stamp(t)
	return string.format("%.1f", t - R.t0)
end

-- io_lib/os_lib: Darktide's mod loader exposes the real ones as Mods.lua.io / Mods.lua.os.
function Record.setup(io_lib, os_lib)
	R.io, R.os = io_lib, os_lib
	R.ok = false
	if not (io_lib and io_lib.open and os_lib and os_lib.getenv) then
		return false
	end
	local appdata = safe(os_lib.getenv, "APPDATA")
	if type(appdata) ~= "string" or appdata == "" then
		return false
	end
	R.dir = appdata:gsub("\\", "/"):gsub("/+$", "") .. "/Fatshark/Darktide/where_to_go/"
	local probe = safe(io_lib.open, R.dir .. "index.txt", "a")
	if not probe and os_lib.execute then
		safe(os_lib.execute, 'mkdir "' .. R.dir:gsub("/", "\\"):gsub("\\+$", "") .. '" 2>nul')
		probe = safe(io_lib.open, R.dir .. "index.txt", "a")
	end
	if not probe then
		return false
	end
	safe(probe.close, probe)
	R.ok = true
	return true
end

function Record.set_enabled(on)
	R.enabled = on and true or false
end

-- index.txt lists the recordings, oldest first; keep the newest KEEP_FILES.
local function add_to_index(name)
	local io_lib = R.io
	local names = {}
	local f = safe(io_lib.open, R.dir .. "index.txt", "r")
	if f then
		local text = safe(f.read, f, "*a") or ""
		safe(f.close, f)
		for line in text:gmatch("[^\r\n]+") do
			names[#names + 1] = line
		end
	end
	names[#names + 1] = name
	local drop = #names - KEEP_FILES
	if drop > 0 and R.os.remove then
		for i = 1, drop do
			safe(R.os.remove, R.dir .. names[i])
		end
	end
	local keep = {}
	for i = math.max(1, drop + 1), #names do
		keep[#keep + 1] = names[i]
	end
	f = safe(io_lib.open, R.dir .. "index.txt", "w")
	if f then
		safe(f.write, f, concat(keep, "\n") .. "\n")
		safe(f.close, f)
	end
end

function Record.flush(t, force)
	if R.nbuf == 0 or not R.file then
		return
	end
	if not force and t and t - R.last_flush < FLUSH_EVERY then
		return
	end
	R.last_flush = t or R.last_flush
	local f = safe(R.io.open, R.dir .. R.file, "a")
	if not f then
		R.failed = true
		R.buf, R.nbuf = {}, 0
		return
	end
	safe(f.write, f, concat(R.buf, "\n", 1, R.nbuf) .. "\n")
	safe(f.close, f)
	R.buf, R.nbuf = {}, 0
end

-- ------------------------------------------------------------------ your own trail

local function d3(a, x, y, z)
	local dx, dy, dz = a[1] - x, a[2] - y, a[3] - z
	return sqrt(dx * dx + dy * dy + dz * dz)
end

-- Add a walked point to the line since your last point; walking back over it removes the loop.
local function pending_add(x, y, z)
	local p = R.pending
	local last = p[#p]
	if last and d3(last, x, y, z) < 0.05 then
		return
	end
	for i = 1, #p - LOOP_SKIP do
		local q = p[i]
		local dx, dy = q[1] - x, q[2] - y
		if dx * dx + dy * dy < LOOP_CLOSE * LOOP_CLOSE and abs(q[3] - z) < LOOP_DZ then
			for k = #p, i + 1, -1 do
				p[k] = nil
			end
			return
		end
	end
	p[#p + 1] = { x, y, z }
end

-- Drop points that lie on a straight run between their neighbours.
local function simplify(pts)
	if #pts < 3 then
		return pts
	end
	local out = { pts[1] }
	for i = 2, #pts - 1 do
		local a, b, c = out[#out], pts[i], pts[i + 1]
		local ex, ey, ez = c[1] - a[1], c[2] - a[2], c[3] - a[3]
		local len2 = ex * ex + ey * ey + ez * ez
		local keep = true
		if len2 > 1e-6 then
			local s = ((b[1] - a[1]) * ex + (b[2] - a[2]) * ey + (b[3] - a[3]) * ez) / len2
			if s > 0 and s < 1 then
				local px, py, pz = a[1] + ex * s, a[2] + ey * s, a[3] + ez * s
				keep = d3(b, px, py, pz) > SIMPLIFY
			end
		end
		if keep then
			out[#out + 1] = b
		end
	end
	out[#out + 1] = pts[#pts]
	return out
end

function Record.mark(t, x, y, z)
	if not R.mission then
		return false
	end
	local mine, marks = R.mine, R.marks
	if #marks == 0 then
		mine[1] = { x, y, z }
	else
		pending_add(x, y, z)
		local seg = simplify(R.pending)
		for i = 2, #seg do
			mine[#mine + 1] = seg[i]
		end
		local tail = mine[#mine]
		if d3(tail, x, y, z) > 0.05 then
			mine[#mine + 1] = { x, y, z }
		end
	end
	marks[#marks + 1] = { x, y, z, at = #mine }
	R.pending = { { x, y, z } }
	if R.enabled then
		put(string.format("m %s %s %s %s", stamp(t), f2(x), f2(y), f2(z)))
	end
	return true
end

function Record.undo(t)
	local mine, marks = R.mine, R.marks
	local n = #marks
	if n == 0 then
		return false
	end
	local from = n > 1 and marks[n - 1].at or 1
	-- what you walked from the point before to here comes back as the line in progress
	local walked = {}
	for i = from, #mine do
		walked[#walked + 1] = mine[i]
	end
	for i = 2, #R.pending do
		walked[#walked + 1] = R.pending[i]
	end
	marks[n] = nil
	if n == 1 then
		R.mine = {}
		R.pending = {}
	else
		for i = #mine, from + 1, -1 do
			mine[i] = nil
		end
		R.pending = { walked[1] }
		for i = 2, #walked do
			pending_add(walked[i][1], walked[i][2], walked[i][3])
		end
	end
	if R.enabled then
		put("u " .. stamp(t))
	end
	return true
end

-- Your committed line, the line since your last point, and your points.
function Record.lists()
	return R.mine, (#R.marks > 0) and R.pending or {}, R.marks
end

-- ------------------------------------------------------------------ the recording

function Record.begin(mission, t, header)
	if R.mission == mission then
		return
	end
	Record.finish(t)
	R.mission, R.t0, R.last_flush, R.next_trail = mission, t, t, 0
	R.last, R.mine, R.marks, R.pending, R.route = nil, {}, {}, {}, nil
	R.buf, R.nbuf, R.failed, R.file = {}, 0, false, nil
	if not (R.ok and R.enabled) then
		return
	end
	local os_lib = R.os
	local when = os_lib.date and safe(os_lib.date, "%Y-%m-%d_%H-%M-%S") or tostring(safe(os_lib.time) or floor(t))
	R.file = when .. "_" .. tostring(mission):gsub("[^%w_%-]", "_") .. ".txt"
	add_to_index(R.file)
	put("where_to_go recording 1")
	put("mission " .. tostring(mission))
	put("started " .. (os_lib.date and safe(os_lib.date, "%Y-%m-%d %H:%M:%S") or when))
	for i = 1, #(header or {}) do
		put(header[i])
	end
	Record.flush(t, true)
end

function Record.finish(t)
	if not R.mission then
		return
	end
	if R.file then
		put(string.format("end %s marks %d", stamp(t or R.t0), #R.marks))
		Record.flush(t, true)
	end
	R.mission, R.file = nil, nil
	R.mine, R.marks, R.pending, R.route = {}, {}, {}, nil
end

function Record.active()
	return R.mission ~= nil
end

function Record.mission()
	return R.mission
end

function Record.file()
	return R.file and (R.dir .. R.file) or nil
end

-- Your position, every frame; recorded every metre.
function Record.step(t, x, y, z, d)
	if not R.mission then
		return
	end
	local last = R.last
	if last and d3(last, x, y, z) < WALK_STEP then
		return
	end
	R.last = { x, y, z }
	if #R.marks > 0 then
		pending_add(x, y, z)
	end
	if R.file then
		put(string.format("w %s %s %s %s %s", stamp(t), f2(x), f2(y), f2(z), d and string.format("%.1f", d) or "-"))
		Record.flush(t)
	end
end

function Record.event(t, text)
	if R.file then
		put(string.format("e %s %s", stamp(t), text))
	end
end

-- The route the trail follows (route.lua's structure); written again whenever it changes.
function Record.route(t, r, why)
	if not R.file or r == R.route then
		return
	end
	R.route = r
	put(string.format("route %s %d %s", stamp(t), r.n, why or ""))
	for i = 1, r.n do
		put(string.format("r %s %s %s%s", f2(r.x[i]), f2(r.y[i]), f2(r.z[i]), r.brk[i] and " gap" or ""))
	end
	Record.flush(t, true)
end

-- The trail drawn in front of you (route samples: x, y, z first); a point about every 4 m.
function Record.trail(t, samples)
	if not R.file or t < R.next_trail then
		return
	end
	R.next_trail = t + TRAIL_EVERY
	local out = { "a", stamp(t) }
	local px, py, pz
	for i = 1, min(#samples, 400) do
		local s = samples[i]
		if not px or d3(s, px, py, pz) >= TRAIL_STEP or i == #samples then
			px, py, pz = s[1], s[2], s[3]
			out[#out + 1] = string.format("%.1f %.1f %.1f", px, py, pz)
		end
	end
	put(concat(out, " "))
end

Record._state = R
return Record
