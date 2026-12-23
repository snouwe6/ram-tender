--!nonstrict
local COLORS = { green = "primary", yellow = "tertiary", red = "error" }
local NAMES = { green = "Normal", yellow = "Getting tight", red = "Critical" }

local function gb(bytes)
	return string.format("%.1f GB", bytes / 1073741824)
end

local function show(m)
	if m == nil then
		return
	end
	local color = COLORS[m.level]
	barWidget.render(ui.row({ gap = 6, align = "center" }, {
		ui.glyph({ name = "cpu-2", size = 14, color = color }),
		ui.progress({ progress = m.pressure, fill = color, track = "on_surface/0.15", width = 34, height = 5, radius = 3 }),
	}))
	barWidget.setTooltip({
		{ key = "Pressure", value = NAMES[m.level] },
		{ key = "Really in use", value = gb(m.inUse) },
		{ key = "Ready to give back", value = gb(m.ready) },
		{ key = "Free", value = gb(m.free) },
	})
end

function onClick()
	noctalia.togglePanel("snouwe/memory:panel")
end

function onRightClick()
	noctalia.runInTerminal("btop")
end

noctalia.state.watch("memory", show)
show(noctalia.state.get("memory"))
