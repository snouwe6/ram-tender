--!nonstrict
-- One sample every 3 s, shared with the bar gauge and the panel.
-- MemAvailable already counts file cache as free-able, so
-- 1 - available/total is the share of RAM that is really spoken for.
local HISTORY = 60
local history = {}

local function sample()
	local text = noctalia.readFile("/proc/meminfo")
	if text == nil then
		return
	end
	local m = {}
	for key, value in string.gmatch(text, "([%w_%(%)]+):%s+(%d+)") do
		m[key] = tonumber(value) * 1024
	end

	-- PSI: % of the last 10 s in which something was stuck waiting for memory.
	local psi = noctalia.readFile("/proc/pressure/memory") or ""
	local stall = tonumber(string.match(psi, "some avg10=([%d%.]+)")) or 0

	-- zram: original size, compressed size, RAM it really takes.
	local original, resident = 0, 0
	local zram = noctalia.readFile("/sys/block/zram0/mm_stat")
	if zram ~= nil then
		local a, _, c = string.match(zram, "(%d+)%s+(%d+)%s+(%d+)")
		original, resident = tonumber(a) or 0, tonumber(c) or 0
	end
	-- zswap, if the kernel has it switched on, holds pages before zram does.
	original += m.Zswapped or 0
	resident += m.Zswap or 0

	-- Swap on a real disk: every swap device that is not zram.
	local disk = 0
	for name, used in string.gmatch(noctalia.readFile("/proc/swaps") or "", "\n(%S+)%s+%S+%s+%d+%s+(%d+)") do
		if string.find(name, "zram", 1, true) == nil then
			disk += tonumber(used) * 1024
		end
	end

	local cached = m.Cached + m.Buffers + m.SReclaimable - m.Shmem
	local used = m.MemTotal - m.MemFree - cached
	local app = m.AnonPages + m.Shmem
	local free = m.MemAvailable / m.MemTotal

	local level = "green"
	if stall >= 25 or free < 0.07 then
		level = "red"
	elseif stall >= 5 or free < 0.15 then
		level = "yellow"
	end

	local pressure = math.clamp(1 - free, 0, 1)
	table.insert(history, pressure)
	if #history > HISTORY then
		table.remove(history, 1)
	end

	-- What ram-tender knows: every app, and what it is doing about it.
	local apps, room = {}, nil
	local notes = (noctalia.getenv("XDG_RUNTIME_DIR") or "/run/user/1000") .. "/ram-tender/"
	for line in string.gmatch(noctalia.readFile(notes .. "state") or "", "[^\n]+") do
		local name, held, squeezed, why = string.match(line, "^app\t([^\t]*)\t(%d+)\t(%d+)\t(.*)$")
		if name ~= nil then
			table.insert(apps, { name = name, held = tonumber(held) * 1048576, squeezed = tonumber(squeezed) * 1048576, why = why })
		else
			room = string.match(line, "^room\t(.+)$") or room
		end
	end
	table.sort(apps, function(a, b)
		return a.held + a.squeezed > b.held + b.squeezed
	end)
	local said = {}
	for line in string.gmatch(noctalia.readFile(notes .. "log") or "", "[^\n]+") do
		table.insert(said, line)
	end

	noctalia.state.set("memory", {
		apps = apps,
		room = room,
		said = { said[#said - 2], said[#said - 1], said[#said] },
		ready = m.MemAvailable - m.MemFree, -- files kept in RAM, given back at once
		free = m.MemFree,
		inUse = m.MemTotal - m.MemAvailable,
		level = level,
		pressure = pressure,
		stall = stall,
		history = history,
		total = m.MemTotal,
		used = used,
		cached = cached,
		app = app,
		wired = math.max(used - app - resident, 0), -- kernel and graphics
		compressed = resident,
		original = original,
		disk = disk,
	})
end

noctalia.setUpdateInterval(3000)
function update()
	sample()
end
sample()
