--!nonstrict
-- One bar for all of the RAM, then who holds what and why.
local COLORS = { green = "primary", yellow = "tertiary", red = "error" }
local open = false

local function size(bytes)
	if bytes < 1048576 then
		return "0 bytes"
	elseif bytes < 1073741824 then
		return string.format("%d MB", math.floor(bytes / 1048576 + 0.5))
	end
	return string.format("%.1f GB", bytes / 1073741824)
end

local function text(value, color, weight, more)
	local label = { text = value, fontSize = 13, color = color, fontWeight = weight }
	for key, setting in more or {} do
		label[key] = setting
	end
	return ui.label(label)
end

-- The parts of the RAM, in the order you'd want to know them.
local function parts(m)
	return {
		{ name = "Apps and system", bytes = math.max(m.inUse - m.compressed, 0), color = "primary", note = "really in use" },
		{ name = "Squeezed", bytes = m.compressed, color = "tertiary", note = m.original >= 1048576 and size(m.original) .. " of idle apps, made small" or "nothing yet" },
		{ name = "Ready to give back", bytes = m.ready, color = "secondary/0.55", note = "files kept: the drive is slow" },
		{ name = "Free", bytes = m.free, color = "on_surface/0.12", note = "not used for anything" },
	}
end

local function whole(m)
	local pieces = {}
	for _, part in parts(m) do
		if part.bytes > m.total * 0.004 then
			table.insert(pieces, ui.box({ fill = part.color, height = 14, flexGrow = part.bytes / m.total * 100, radius = 2 }))
		end
	end
	return ui.row({ gap = 2 }, pieces)
end

local function legend(m)
	local rows = {}
	for _, part in parts(m) do
		table.insert(rows, ui.row({ gap = 10, align = "center" }, {
			ui.box({ fill = part.color, width = 10, height = 10, radius = 2 }),
			text(part.name, "on_surface"),
			text(part.note, "on_surface_variant", nil, { fontSize = 12, flexGrow = 1, maxLines = 1 }),
			text(size(part.bytes), "on_surface", "semibold"),
		}))
	end
	return ui.column({ gap = 6 }, rows)
end

local function who(m)
	local rows = {}
	for i, app in m.apps do
		if i > 7 then
			break
		end
		table.insert(rows, ui.row({ gap = 10, align = "center" }, {
			text(app.name, "on_surface", nil, { maxLines = 1, maxWidth = 190 }),
			text(app.why, "on_surface_variant", nil, { fontSize = 12, flexGrow = 1, maxLines = 1 }),
			text(app.squeezed >= 1048576 and "+" .. size(app.squeezed) .. " squeezed" or "", "tertiary", nil, { fontSize = 12 }),
			text(size(app.held), "on_surface", "semibold"),
		}))
	end
	if #rows == 0 then
		return text("ram-tender isn't running, so apps can't be told apart.", "on_surface_variant")
	end
	return ui.column({ gap = 6 }, rows)
end

local function show()
	local m = noctalia.state.get("memory")
	if m == nil then
		return
	end
	local color = COLORS[m.level]
	local blocks = {
		ui.row({ align = "center", justify = "space_between" }, {
			text("Memory", "on_surface", "bold", { fontSize = 15 }),
			text(size(m.inUse) .. " of " .. size(m.total) .. " in use", color, "bold", { fontSize = 15 }),
		}),
		whole(m),
		legend(m),
		ui.separator({}),
		who(m),
	}
	if m.room ~= nil then
		table.insert(blocks, 2, text("Making room for " .. m.room, "tertiary", "semibold"))
	end
	if m.stall >= 1 then
		table.insert(blocks, 2, text(string.format("Programs are waiting for memory %.0f%% of the time", m.stall), color, "semibold"))
	end
	table.insert(blocks, ui.graph({ values = m.history, color = color, lineWidth = 2, fillOpacity = 0.3, height = 44 }))
	local said = {}
	for _, line in m.said do
		table.insert(said, text(line, "on_surface_variant", nil, { fontSize = 11, maxLines = 1 }))
	end
	if #said > 0 then
		table.insert(blocks, ui.column({ gap = 3 }, said))
	end
	panel.render(ui.column({ gap = 12, padding = 16 }, blocks))
end

function onOpen()
	open = true
	show()
end

function onClose()
	open = false
end

noctalia.state.watch("memory", function()
	if open then
		show()
	end
end)
