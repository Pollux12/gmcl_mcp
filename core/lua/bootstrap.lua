--[[
	gmod-mcp in-game agent

	Loaded by core.dll into the client Lua state (and the menu state, before a map
	is loaded). The native pump calls MCP._dispatch(name, argJson) on the main
	thread.

	Every in-game tool is a function in TOOLS. A tool call and a gmod_lua_run script
	both start a "run": a coroutine stepped once per frame, so tools can wait for the
	game to react, and scripts can call the same tools by name.
]]

MCP = MCP or {}
MCP.version = "0.2.0"

local native = _mcp_native
local launched = native.session ~= "attached"

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------
local function v2t(v) return { x = v.x, y = v.y, z = v.z } end
local function a2t(a) return { pitch = a.p, yaw = a.y, roll = a.r } end

local function entInfo(e, fromPos)
	if not IsValid(e) then return nil end
	local info = { id = e:EntIndex(), class = e:GetClass(), pos = v2t(e:GetPos()) }
	if fromPos then info.dist = math.floor(fromPos:Distance(e:GetPos())) end
	local mdl = e.GetModel and e:GetModel()
	if mdl then info.model = mdl end
	if e:IsPlayer() then
		info.isPlayer = true
		info.name = e:Nick()
		info.health = e:Health()
	elseif e:IsNPC() then
		info.isNPC = true
		info.health = e:Health()
	end
	return info
end

local function safeText(panel)
	if not panel.GetText then return nil end
	local ok, t = pcall(panel.GetText, panel)
	if ok and type(t) == "string" and t ~= "" then return t end
	return nil
end

-- Lets the game advance: ends this frame's step of the current run.
local function yieldFrames(count)
	for _ = 1, count do coroutine.yield() end
end

local function yieldFor(seconds)
	local finish = SysTime() + seconds
	repeat coroutine.yield() until SysTime() >= finish
end

----------------------------------------------------------------------
-- Panels: geometry, lookup, description
----------------------------------------------------------------------
-- Screen rect of a panel clipped by all its ancestors (scroll panels etc.), or nil.
local function visibleRect(p)
	local x, y = p:LocalToScreen(0, 0)
	local w, h = p:GetSize()
	local x0, y0, x1, y1 = x, y, x + w, y + h
	local par = p:GetParent()
	while IsValid(par) do
		local px, py = par:LocalToScreen(0, 0)
		local pw, ph = par:GetSize()
		x0, y0 = math.max(x0, px), math.max(y0, py)
		x1, y1 = math.min(x1, px + pw), math.min(y1, py + ph)
		par = par:GetParent()
	end
	x0, y0 = math.max(x0, 0), math.max(y0, 0)
	x1, y1 = math.min(x1, ScrW()), math.min(y1, ScrH())
	if x1 - x0 < 4 or y1 - y0 < 4 then return nil end
	return x0, y0, x1 - x0, y1 - y0
end

local function isInteractivePanel(p)
	if p == vgui.GetWorldPanel() then return false end
	if p.IsMouseInputEnabled and not p:IsMouseInputEnabled() then return false end
	local cls = p:GetClassName() or ""
	return p.DoClick ~= nil or p.DoRightClick ~= nil or p.OnEnter ~= nil
		or cls == "TextEntry" or cls == "RichText"
end

-- The panel a click at a screen point would reach: the deepest visible panel
-- containing it that takes mouse input (later children win, matching draw
-- order). Mouse-disabled panels (labels, HUD overlays) don't intercept clicks,
-- so they're ignored. nil if nothing but the world is there.
local function topPanelAt(x, y)
	local best
	local function walk(p)
		if not IsValid(p) or not p:IsVisible() then return end
		local px, py = p:LocalToScreen(0, 0)
		local pw, ph = p:GetSize()
		if x >= px and y >= py and x < px + pw and y < py + ph then
			if p:IsMouseInputEnabled() then best = p end
			for _, c in ipairs(p:GetChildren()) do walk(c) end
		end
	end
	local world = vgui.GetWorldPanel()
	for _, c in ipairs(world:GetChildren()) do walk(c) end
	return best
end

local function className(p)
	return p.ClassName or p:GetClassName() or "?"
end

local function panelName(p)
	local name = p.GetName and p:GetName()
	return name ~= "" and name ~= className(p) and name or nil
end

-- One-line identification used in results and error messages.
local function describe(p)
	if p == vgui.GetWorldPanel() then return "the game world" end
	local text, name = safeText(p), panelName(p)
	return className(p) .. (name and (" name=" .. name) or "") .. (text and (' "' .. string.sub(text, 1, 60) .. '"') or "")
end

-- True if a click landing on `hit` reaches `target` (itself, a child such as its
-- label, or the button a label belongs to).
local function sameControl(hit, target)
	return IsValid(hit) and (hit == target or target:IsOurChild(hit) or hit:IsOurChild(target) and hit.DoClick ~= nil)
end

local function centerOf(p)
	local x, y, w, h = visibleRect(p)
	if x then return math.floor(x + w / 2), math.floor(y + h / 2) end
end

local function matchScore(p, needle)
	local text = string.lower(safeText(p) or "")
	local class, name = string.lower(className(p)), string.lower(panelName(p) or "")
	if text == needle then return 4 end
	if class == needle or name == needle then return 3 end
	if string.find(text, needle, 1, true) then return 2 end
	if string.find(class, needle, 1, true) or string.find(name, needle, 1, true) then return 1 end
	return 0
end

-- Best visible match for a class, name or text: exact beats partial, text beats
-- class, and a panel that isn't covered beats one that is.
local function findPanel(query)
	local needle = string.lower(query)
	local best, bestScore = nil, 0
	local function walk(p)
		if not p:IsVisible() then return end
		local score = matchScore(p, needle)
		if score > 0 then
			local x, y = centerOf(p)
			if x and sameControl(topPanelAt(x, y), p) then score = score + 0.5 end
			if score > bestScore then
				local parent = p:GetParent()
				-- A window's title stands for the window.
				best, bestScore = parent.lblTitle == p and parent or p, score
			end
		end
		for _, child in ipairs(p:GetChildren()) do walk(child) end
	end
	for _, child in ipairs(vgui.GetWorldPanel():GetChildren()) do walk(child) end
	return best
end

-- The panel named by args.panel (a panel object, "@focus", or a class/name/text) or
-- args.mark. nil if neither is given; errors if nothing matches.
local function targetPanel(args)
	if args.mark then
		local mark = MCP.lastMarks and MCP.lastMarks[tonumber(args.mark)]
		if not mark or not IsValid(mark.panel) then
			error("mark " .. tostring(args.mark) .. " is not a panel on screen; take a new screenshot with marks", 0)
		end
		return mark.panel
	end
	if args.panel == nil then return nil end
	if ispanel(args.panel) then
		if not IsValid(args.panel) then error("the target panel no longer exists", 0) end
		return args.panel
	end
	local found
	if args.panel == "@focus" then found = vgui.GetKeyboardFocus() else found = findPanel(tostring(args.panel)) end
	if not IsValid(found) then error('no visible panel matches "' .. tostring(args.panel) .. '"', 0) end
	return found
end

-- Lua files defining a panel's behaviour. Garry's Mod's own controls are only named
-- when nothing more specific is known.
local function panelSource(p)
	local source, stock = {}, {}
	for _, name in ipairs({ "Init", "DoClick", "Paint", "PerformLayout", "Think", "OnChange", "OnEnter", "OnValueChanged" }) do
		local fn = p[name]
		local info = isfunction(fn) and debug.getinfo(fn, "S")
		if info and info.what ~= "C" then
			local isStock = string.find(info.short_src, "^lua/vgui/") or string.find(info.short_src, "^lua/derma/")
			local into = isStock and stock or source
			into[name] = info.short_src .. ":" .. info.linedefined
		end
	end
	return next(source) and source or stock
end

local function panelDetails(p)
	local x, y = p:LocalToScreen(0, 0)
	local w, h = p:GetSize()
	local out = {
		panel = describe(p), x = x, y = y, w = w, h = h,
		enabled = p:IsEnabled(), mouseInput = p:IsMouseInputEnabled(), keyboardInput = p:IsKeyboardInputEnabled(),
		focused = p:HasFocus(), source = panelSource(p), parents = {},
	}
	local parent = p:GetParent()
	while IsValid(parent) and parent ~= vgui.GetWorldPanel() do
		out.parents[#out.parents + 1] = describe(parent)
		parent = parent:GetParent()
	end
	local cx, cy = centerOf(p)
	local top = cx and topPanelAt(cx, cy)
	if not cx then out.notClickable = "off-screen or scrolled out of view"
	elseif not vgui.CursorVisible() then out.notClickable = "the mouse cursor is not active"
	elseif not out.enabled then out.notClickable = "disabled"
	elseif not sameControl(top, p) then
		out.notClickable = IsValid(top) and ("covered by " .. describe(top)) or "takes no mouse input"
	end
	out.clickable = out.notClickable == nil
	return out
end

local function panelTree(args)
	local filter = args.filter and string.lower(args.filter)
	local maxDepth, limit = args.maxDepth or 12, args.limit or 300
	local lines, total = {}, 0

	-- Returns the lines for p and its descendants, or nil if nothing matched.
	local function walk(p, depth)
		if depth > maxDepth or not (args.includeInvisible or p:IsVisible()) then return nil end
		local block = {}
		for _, child in ipairs(p:GetChildren()) do
			for _, line in ipairs(walk(child, depth + 1) or {}) do block[#block + 1] = line end
		end
		if filter and matchScore(p, filter) == 0 and #block == 0 then return nil end
		local x, y = p:LocalToScreen(0, 0)
		local w, h = p:GetSize()
		local flags = (p:IsVisible() and "" or " hidden") .. (p:IsEnabled() and "" or " disabled")
		table.insert(block, 1, string.rep("  ", depth) .. describe(p) .. string.format(" [%d,%d %dx%d]", x, y, w, h) .. flags)
		return block
	end

	for _, child in ipairs(vgui.GetWorldPanel():GetChildren()) do
		for _, line in ipairs(walk(child, 0) or {}) do
			total = total + 1
			if total <= limit then lines[total] = line end
		end
	end
	return { tree = table.concat(lines, "\n"), shown = #lines, total = total }
end

-- JSON-friendly summary of an arbitrary Lua value (hook arguments etc.).
local function summarize(v, depth)
	depth = depth or 0
	local t = type(v)
	if v == nil then return "nil" end
	if t == "string" then return #v > 300 and (string.sub(v, 1, 300) .. "...") or v end
	if t == "number" or t == "boolean" then return v end
	if isentity(v) then
		if not IsValid(v) then return { entity = "NULL" } end
		local o = { entity = v:EntIndex(), class = v:GetClass() }
		if v:IsPlayer() then o.name = v:Nick() end
		return o
	end
	if isvector(v) then return { x = v.x, y = v.y, z = v.z } end
	if isangle(v) then return { pitch = v.p, yaw = v.y, roll = v.r } end
	if ispanel(v) then return IsValid(v) and describe(v) or "[NULL Panel]" end
	if t == "table" and depth < 3 then
		local o, n = {}, 0
		for k, val in pairs(v) do
			n = n + 1
			if n > 50 then o["..."] = "truncated"; break end
			o[isnumber(k) and k or tostring(k)] = summarize(val, depth + 1)
		end
		return o
	end
	return tostring(v)
end

----------------------------------------------------------------------
-- Player actions, applied to the player command every tick
----------------------------------------------------------------------
MCP.player = MCP.player or { buttons = {}, move = nil, look = nil }

local BUTTONS = {
	attack = IN_ATTACK, attack2 = IN_ATTACK2, jump = IN_JUMP, duck = IN_DUCK,
	forward = IN_FORWARD, back = IN_BACK, moveleft = IN_MOVELEFT, moveright = IN_MOVERIGHT,
	use = IN_USE, reload = IN_RELOAD, speed = IN_SPEED, walk = IN_WALK, zoom = IN_ZOOM,
	turnleft = IN_LEFT, turnright = IN_RIGHT, score = IN_SCORE, weapon1 = IN_WEAPON1, weapon2 = IN_WEAPON2,
}

hook.Add("CreateMove", "gmod_mcp_createmove", function(cmd)
	local state, now = MCP.player, SysTime()

	local buttons = cmd:GetButtons()
	for name, expire in pairs(state.buttons) do
		if expire > now then buttons = bit.bor(buttons, BUTTONS[name]) else state.buttons[name] = nil end
	end
	cmd:SetButtons(buttons)

	local move = state.move
	if move and move.expire > now then
		if move.forward ~= 0 then cmd:SetForwardMove(move.forward) end
		if move.side ~= 0 then cmd:SetSideMove(move.side) end
		if move.up ~= 0 then cmd:SetUpMove(move.up) end
	else
		state.move = nil
	end

	local look = state.look
	if look then
		local current = cmd:GetViewAngles()
		local angles = Angle(
			math.Clamp(current.p + math.Clamp(look.pitch - current.p, -look.speed, look.speed), -89, 89),
			current.y + math.Clamp(math.AngleDifference(look.yaw, current.y), -look.speed, look.speed), 0)
		cmd:SetViewAngles(angles)
		if math.abs(look.pitch - angles.p) < 0.15 and math.abs(math.AngleDifference(look.yaw, angles.y)) < 0.15 then
			state.look = nil
		end
	end
end)

----------------------------------------------------------------------
-- Virtual keyboard and mouse
----------------------------------------------------------------------
local KEYS = {
	ENTER = 0x0D, ESCAPE = 0x1B, ESC = 0x1B, SPACE = 0x20, TAB = 0x09, BACKSPACE = 0x08, CAPSLOCK = 0x14,
	SHIFT = 0xA0, LSHIFT = 0xA0, RSHIFT = 0xA1, CTRL = 0xA2, LCONTROL = 0xA2, RCONTROL = 0xA3,
	ALT = 0xA4, LALT = 0xA4, RALT = 0xA5,
	UP = 0x26, DOWN = 0x28, LEFT = 0x25, RIGHT = 0x27, HOME = 0x24, END = 0x23, PAGEUP = 0x21, PAGEDOWN = 0x22,
	INSERT = 0x2D, DELETE = 0x2E,
	["`"] = 0xC0, ["-"] = 0xBD, ["="] = 0xBB, ["["] = 0xDB, ["]"] = 0xDD, ["\\"] = 0xDC,
	[";"] = 0xBA, ["'"] = 0xDE, [","] = 0xBC, ["."] = 0xBE, ["/"] = 0xBF,
}
for i = 1, 12 do KEYS["F" .. i] = 0x6F + i end
for i = 0, 9 do KEYS[tostring(i)] = 0x30 + i; KEYS["PAD_" .. i] = 0x60 + i end
for i = 65, 90 do KEYS[string.char(i)] = i end

local MOUSE_BUTTONS = { left = 1, right = 2, middle = 3 }

-- How long a press is held when the caller doesn't say: long enough for code that
-- polls once per frame or tick to see it.
local TAP_SECONDS = 0.06

-- Things currently held, each with the time it expires and how to let go of it.
MCP.held = MCP.held or {}

local function hold(id, seconds, release)
	MCP.held[id] = { expire = SysTime() + seconds, release = release }
end

local function releaseHeld(onlyExpired)
	local now = SysTime()
	for id, entry in pairs(MCP.held) do
		if not onlyExpired or entry.expire <= now then
			MCP.held[id] = nil
			entry.release()
		end
	end
end

local function releaseAll()
	releaseHeld(false)
	MCP.player.buttons, MCP.player.move, MCP.player.look = {}, nil, nil
end

local function parseKeys(combo)
	local codes = {}
	for part in string.gmatch(string.upper(combo), "[^+]+") do
		local name = string.gsub(string.Trim(part), "^KEY_", "")
		if not KEYS[name] then error('unknown key "' .. part .. '"; use names such as F4, E, ENTER, LSHIFT or CTRL+A', 0) end
		codes[#codes + 1] = KEYS[name]
	end
	if #codes == 0 then error("key is empty", 0) end
	return codes
end

local function pressKeys(combo, holdMs)
	local codes = parseKeys(combo)
	for _, code in ipairs(codes) do native.key(code, true) end
	local function release()
		for i = #codes, 1, -1 do native.key(codes[i], false) end
	end
	if holdMs then
		hold("key:" .. string.upper(combo), holdMs / 1000, release)
	else
		yieldFor(TAP_SECONDS)
		release()
		yieldFrames(2)
	end
end

local function typeText(text)
	local sent = 0
	for _, code in utf8.codes(text) do
		if code == 10 then code = 13 end
		if code > 0xFFFF then
			code = code - 0x10000
			native.char(0xD800 + bit.rshift(code, 10))
			native.char(0xDC00 + bit.band(code, 0x3FF))
		else
			native.char(code)
		end
		sent = sent + 1
		if sent % 64 == 0 then yieldFrames(1) end
	end
	yieldFrames(2)
end

-- The screen point args refer to, and the panel if one was named.
local function targetPoint(args)
	local panel = targetPanel(args)
	if panel then
		local x, y = centerOf(panel)
		if not x then error(describe(panel) .. " is off-screen or scrolled out of view", 0) end
		return x, y, panel
	end
	if args.x and args.y then return math.floor(args.x), math.floor(args.y) end
	error("give a target: panel, mark, or x and y", 0)
end

-- Errors unless input at the cursor would reach `panel`.
local function checkReachable(hit, panel)
	if not vgui.CursorVisible() then error("the mouse cursor is not active, so a player could not use " .. describe(panel), 0) end
	if not sameControl(hit, panel) then
		error(describe(panel) .. " cannot be reached; the mouse is over " .. (IsValid(hit) and describe(hit) or "nothing"), 0)
	end
	if not panel:IsEnabled() or not hit:IsEnabled() then error(describe(panel) .. " is disabled", 0) end
end

local function dragDestination(args, x, y)
	if args.dragTo then return targetPoint(args.dragTo) end
	return x + (args.drag.x or 0), y + (args.drag.y or 0)
end

local function useMouse(args)
	if native.userControls() then error("the user is using this game; the mouse works again once they leave its window", 0) end
	local x, y, panel = targetPoint(args)
	local button = MOUSE_BUTTONS[args.button or "left"]
	if not button then error('button must be "left", "right" or "middle"', 0) end

	native.mouse("move", x, y)
	yieldFrames(2)
	local hit = vgui.GetHoveredPanel()
	if panel then checkReachable(hit, panel) end
	local result = { x = x, y = y, over = IsValid(hit) and describe(hit) or "the game world" }

	local function press(event)
		native.mouse(event, x, y, button)
		yieldFor(TAP_SECONDS)
		native.mouse("up", x, y, button)
		yieldFrames(2)
	end

	if args.drag or args.dragTo then
		local toX, toY = dragDestination(args, x, y)
		native.mouse("down", x, y, button)
		yieldFor(TAP_SECONDS)
		local steps = 10
		for i = 1, steps do
			native.mouse("move", math.Round(Lerp(i / steps, x, toX)), math.Round(Lerp(i / steps, y, toY)))
			yieldFrames(1)
		end
		yieldFor(TAP_SECONDS)
		native.mouse("up", toX, toY, button)
		yieldFrames(2)
		result.draggedTo = { x = toX, y = toY }
	elseif args.holdMs then
		native.mouse("down", x, y, button)
		hold("mouse:" .. button, args.holdMs / 1000, function()
			local cx, cy = input.GetCursorPos()
			native.mouse("up", cx, cy, button)
		end)
	elseif args.click or args.double then
		press("down")
		if args.double then press("double") end
	end
	if args.scroll then
		local direction = args.scroll > 0 and 1 or -1
		for _ = 1, math.abs(args.scroll) do
			native.mouse("wheel", x, y, direction)
			yieldFrames(1)
		end
		yieldFrames(2)
	end
	return result
end

-- A game the user opened follows their real mouse. Clicks call the panel's handler
-- instead, which needs no cursor.
local function useMouseDirectly(args)
	if args.drag or args.dragTo or args.scroll or args.holdMs then
		error("dragging, scrolling and holding need a game started by gmod_launch", 0)
	end
	local x, y, panel = targetPoint(args)
	local hit = topPanelAt(x, y)
	if panel then checkReachable(hit, panel) end
	local result = { x = x, y = y, over = IsValid(hit) and describe(hit) or "the game world" }
	if not (args.click or args.double) then return result end

	local right = args.button == "right"
	local handler = args.double and "DoDoubleClick" or right and "DoRightClick" or "DoClick"
	local node = hit
	while IsValid(node) and not node[handler] do node = node:GetParent() end
	if IsValid(node) then
		node[handler](node)
	elseif IsValid(hit) then
		local code = right and MOUSE_RIGHT or MOUSE_LEFT
		hit:OnMousePressed(code)
		if IsValid(hit) then hit:OnMouseReleased(code) end
	end
	yieldFrames(2)
	return result
end

----------------------------------------------------------------------
-- Screenshots. render.Capture only works inside a render pass, so captures are
-- queued by runs and taken from DrawOverlay.
----------------------------------------------------------------------
local captures = {}

-- Capture a screen rect and return the image (or an error table).
local function captureRegion(x, y, w, h, fmt, quality)
	local ok, data = pcall(render.Capture, {
		format = fmt,
		x = x, y = y, w = w, h = h,
		quality = quality, alpha = false,
	})
	if not ok or not data then
		return { error = "render.Capture failed (not in a render pass): " .. tostring(data) }
	end
	return { format = fmt, width = w, height = h, base64 = util.Base64Encode(data, true) }
end

----------------------------------------------------------------------
-- Marks ("set-of-marks"): numbered labels over entities and clickable panels,
-- drawn into an off-screen copy of the frame so the player never sees them.
----------------------------------------------------------------------
local markFonts = {}
local function markFont()
	local size = math.max(14, math.floor(ScrH() / 60))
	local name = "gmod_mcp_mark_" .. size
	if not markFonts[name] then
		surface.CreateFont(name, { font = "Arial", size = size, weight = 800, antialias = true })
		markFonts[name] = true
	end
	return name
end

local function collectPanelMarks(limit)
	local out = {}
	-- alpha: product of ancestor alphas (0..1); faded-out panels are skipped.
	local function walk(p, alpha)
		if #out >= limit or not IsValid(p) or not p:IsVisible() then return end
		alpha = alpha * (p:GetAlpha() / 255)
		if alpha < 0.05 then return end
		if isInteractivePanel(p) then
			local x, y, w, h = visibleRect(p)
			if x then
				-- Skip panels covered by another window: the topmost panel at the
				-- centre must be this one or one of its children (e.g. its label).
				local top = topPanelAt(math.floor(x + w / 2), math.floor(y + h / 2))
				if top == p or (IsValid(top) and p:IsOurChild(top)) then
					out[#out + 1] = { panel = p, x = x, y = y, w = w, h = h }
				end
			end
		end
		for _, c in ipairs(p:GetChildren()) do walk(c, alpha) end
	end
	walk(vgui.GetWorldPanel(), 1)
	return out
end

local SKIP_MARK_CLASS = { viewmodel = true, gmod_hands = true, physgun_beam = true, worldspawn = true }

local function collectEntityMarks(limit, radius, includeOccluded)
	local ply = (type(LocalPlayer) == "function") and LocalPlayer() or nil
	if not IsValid(ply) then return {} end
	local eye = ply:EyePos()
	local sw, sh = ScrW(), ScrH()
	local out = {}
	for _, e in ipairs(ents.FindInSphere(eye, radius)) do
		if IsValid(e) and e ~= ply and not SKIP_MARK_CLASS[e:GetClass()] and not e:GetNoDraw()
			and not (e:IsWeapon() and IsValid(e:GetOwner())) and e:GetParent() ~= ply then
			local mdl = e:GetModel()
			if mdl and mdl ~= "" then
				local center = e:WorldSpaceCenter()
				local sp = center:ToScreen()
				if sp.visible and sp.x >= 0 and sp.y >= 0 and sp.x < sw and sp.y < sh
					and not topPanelAt(math.floor(sp.x), math.floor(sp.y)) then
					local visible = true
					if not includeOccluded then
						local tr = util.TraceLine({ start = eye, endpos = center, filter = ply, mask = MASK_SHOT })
						visible = (tr.Entity == e) or tr.Fraction > 0.98
					end
					if visible then
						out[#out + 1] = { entity = e, x = math.floor(sp.x), y = math.floor(sp.y),
							dist = math.floor(eye:Distance(center)) }
					end
				end
			end
		end
	end
	table.sort(out, function(a, b) return a.dist < b.dist end)
	while #out > limit do table.remove(out) end
	return out
end

-- above=true places the label just above (x, y) so it doesn't cover the panel's
-- own content; clamping keeps it on screen at the top edge. `placed` collects
-- drawn label rects: a label that would overlap one is nudged down until clear.
local function drawLabel(font, text, x, y, bg, fg, above, placed)
	surface.SetFont(font)
	local tw, th = surface.GetTextSize(text)
	local pad = 3
	local lw, lh = tw + pad * 2, th + pad * 2
	if above then y = y - lh end
	local bx = math.Clamp(x, 0, ScrW() - lw)
	local by = math.Clamp(y, 0, ScrH() - lh)
	for _ = 1, 8 do
		local hit = false
		for _, r in ipairs(placed) do
			if bx < r[1] + r[3] and r[1] < bx + lw and by < r[2] + r[4] and r[2] < by + lh then
				by = math.min(r[2] + r[4] + 1, ScrH() - lh); hit = true; break
			end
		end
		if not hit then break end
	end
	placed[#placed + 1] = { bx, by, lw, lh }
	surface.SetDrawColor(bg.r, bg.g, bg.b, 235)
	surface.DrawRect(bx, by, tw + pad * 2, th + pad * 2)
	surface.SetDrawColor(0, 0, 0, 255)
	surface.DrawOutlinedRect(bx, by, tw + pad * 2, th + pad * 2)
	surface.SetTextColor(fg.r, fg.g, fg.b, 255)
	surface.SetTextPos(bx + pad, by + pad)
	surface.DrawText(text)
end

local ENT_BG, PANEL_BG = Color(255, 215, 0), Color(0, 200, 255)
local BLACK = Color(0, 0, 0)

-- Builds marks for `which` ("entities" | "panels" | "both"), draws them into a
-- copy of the current frame, captures the region, and returns the image plus a
-- legend. The real back buffer is left untouched.
local function captureWithMarks(which, x, y, w, h, fmt, quality, args)
	local limit = math.Clamp(math.floor(args.maxMarks or 60), 1, 200)
	local wantPanels = which == "panels" or which == "both"
	local wantEnts = which == "entities" or which == "both"

	local panels = wantPanels and collectPanelMarks(limit) or {}
	local entsM = wantEnts and collectEntityMarks(math.max(0, limit - #panels), args.radius or 2048,
		args.includeOccluded) or {}

	local legend, lookup = {}, {}
	local n = 0
	for _, m in ipairs(panels) do
		n = n + 1; m.n = n
		local p = m.panel
		local item = { mark = n, kind = "panel", class = p.ClassName or p:GetClassName(),
			x = m.x, y = m.y, w = m.w, h = m.h,
			cx = math.floor(m.x + m.w / 2), cy = math.floor(m.y + m.h / 2) }
		item.name = panelName(p)
		local txt = safeText(p)
		if txt then item.text = string.sub(txt, 1, 80) end
		legend[#legend + 1] = item
		lookup[n] = { panel = p }
	end
	for _, m in ipairs(entsM) do
		n = n + 1; m.n = n
		local e = m.entity
		local item = { mark = n, kind = "entity", id = e:EntIndex(), class = e:GetClass(),
			model = e:GetModel(), dist = m.dist, x = m.x, y = m.y }
		if e:IsPlayer() then item.name = e:Nick() end
		legend[#legend + 1] = item
		lookup[n] = { entity = e }
	end

	local sw, sh = ScrW(), ScrH()
	local rt = GetRenderTargetEx("gmod_mcp_marks_" .. sw .. "x" .. sh, sw, sh, RT_SIZE_LITERAL,
		MATERIAL_RT_DEPTH_NONE, 0, 0, IMAGE_FORMAT_RGB888)
	render.CopyRenderTargetToTexture(rt)
	render.PushRenderTarget(rt)
	local res
	local ok, err = pcall(function()
		cam.Start2D()
		local font = markFont()
		local placed = {}
		for _, m in ipairs(panels) do
			surface.SetDrawColor(PANEL_BG.r, PANEL_BG.g, PANEL_BG.b, 255)
			surface.DrawOutlinedRect(m.x, m.y, m.w, m.h, 2)
			drawLabel(font, tostring(m.n), m.x, m.y, PANEL_BG, BLACK, true, placed)
		end
		for _, m in ipairs(entsM) do
			surface.SetDrawColor(ENT_BG.r, ENT_BG.g, ENT_BG.b, 255)
			surface.DrawRect(m.x - 3, m.y - 3, 6, 6)
			drawLabel(font, tostring(m.n), m.x + 5, m.y - 10, ENT_BG, BLACK, false, placed)
		end
		cam.End2D()
		res = captureRegion(x, y, w, h, fmt, quality)
	end)
	render.PopRenderTarget()
	if not ok then return { error = "marked capture failed: " .. tostring(err) } end
	if res.error then return res end

	-- Only list marks whose anchor lies inside the captured region.
	local inRegion = {}
	for _, item in ipairs(legend) do
		local ax, ay = item.cx or item.x, item.cy or item.y
		if ax >= x and ay >= y and ax < x + w and ay < y + h then inRegion[#inRegion + 1] = item end
	end
	MCP.lastMarks = lookup
	res.marks = inRegion
	return res
end

local function captureNow(args)
	local x, y, w, h = args.x or 0, args.y or 0, args.w or ScrW(), args.h or ScrH()
	if args.rect then x, y, w, h = unpack(args.rect) end
	local format = args.format == "png" and "png" or "jpeg"
	if args.marks and args.marks ~= "none" then
		return captureWithMarks(args.marks, x, y, w, h, format, args.quality or 80, args)
	end
	return captureRegion(x, y, w, h, format, args.quality or 80)
end

-- The pause menu blocks render.Capture and is still drawn on the frame that hides
-- it, so captures wait for the frame after.
local function takeCaptures()
	if #captures == 0 then return end
	if gui.IsGameUIVisible() then gui.HideGameUI() return end
	for _, request in ipairs(captures) do request.result = captureNow(request.args) end
	captures = {}
end

local function panelRect(panel, padding)
	local x, y, w, h = visibleRect(panel)
	if not x then error(describe(panel) .. " is off-screen or scrolled out of view", 0) end
	local x0, y0 = math.max(x - padding, 0), math.max(y - padding, 0)
	return { x0, y0, math.min(x + w + padding, ScrW()) - x0, math.min(y + h + padding, ScrH()) - y0 }
end

----------------------------------------------------------------------
-- Tools
----------------------------------------------------------------------
local TOOLS = {}
local currentRun

function TOOLS.mouse(args)
	return (launched and useMouse or useMouseDirectly)(args)
end

function TOOLS.keyboard(args)
	local panel = targetPanel(args)
	if not args.text and not args.key and not args.release then error("give text, key, or release", 0) end
	if args.release then releaseHeld(false) end
	if panel then
		if launched then useMouse({ panel = panel, click = true }) else panel:RequestFocus() end
	end
	if args.text then
		local focus = vgui.GetKeyboardFocus()
		if not IsValid(focus) then error("nothing has keyboard focus; name a panel to type into", 0) end
		if panel and not args.append then
			if focus.SelectAllText then focus:SelectAllText() else pressKeys("CTRL+A") end
			if args.text == "" then pressKeys("DELETE") end
		end
		typeText(args.text)
	end
	if args.key then pressKeys(args.key, args.holdMs) end
	local focus = vgui.GetKeyboardFocus()
	return { focus = IsValid(focus) and describe(focus) or "the game" }
end

function TOOLS.player(args)
	local ply = LocalPlayer()
	if not IsValid(ply) then error("no local player yet", 0) end
	local state = MCP.player
	if args.release then releaseAll() end

	local expire = SysTime() + (args.holdMs or 100) / 1000
	for _, name in ipairs(istable(args.buttons) and args.buttons or { args.buttons }) do
		if not BUTTONS[name] then
			error('unknown button "' .. tostring(name) .. '"; use ' .. table.concat(table.GetKeys(BUTTONS), ", "), 0)
		end
		state.buttons[name] = expire
	end
	if args.forward or args.side or args.up then
		local speed = math.max(ply:GetRunSpeed(), 1)
		state.move = { forward = (args.forward or 0) * speed, side = (args.side or 0) * speed,
			up = (args.up or 0) * speed, expire = expire }
	end
	if args.look then
		local current, look = ply:EyeAngles(), args.look
		local base = look.relative and current or Angle(look.pitch and 0 or current.p, look.yaw and 0 or current.y, 0)
		state.look = { pitch = math.Clamp(base.p + (look.pitch or 0), -89, 89), yaw = base.y + (look.yaw or 0),
			speed = look.instant and 360 or look.speed or 8 }
		local limit = SysTime() + 3
		repeat yieldFrames(1) until not state.look or SysTime() > limit
	end
	if not args.holdMs then yieldFor(math.max(expire - SysTime(), 0)) end
	yieldFrames(1)
	local pos, angles = ply:GetPos(), ply:EyeAngles()
	return { pos = v2t(pos), eyeAngles = a2t(angles) }
end

function TOOLS.screenshot(args)
	if not render or not render.Capture then error("screenshots need a loaded map", 0) end
	local request = { args = args }
	local panel = targetPanel(args)
	if panel then request.args = table.Merge({ rect = panelRect(panel, args.padding or 0) }, args) end
	captures[#captures + 1] = request
	repeat yieldFrames(1) until request.result
	local image = request.result
	if image.error then error(image.error, 0) end
	if panel then image.panel = describe(panel) end
	local images = currentRun.images
	images[#images + 1] = image
end

function TOOLS.panels(args)
	if args.x and args.y then
		local top = topPanelAt(args.x, args.y)
		return IsValid(top) and panelDetails(top) or { panel = "the game world" }
	end
	local panel = targetPanel(args)
	return panel and panelDetails(panel) or panelTree(args)
end

local function getState(args)
	args = args or {}
	local radius = args.radius or 1024
	local maxEntities = args.maxEntities or 30
	-- During a map/server load the client realm exists but its gameplay globals
	-- (LocalPlayer, CurTime, ...) aren't installed yet, so LocalPlayer() throws
	-- "attempt to call global 'LocalPlayer' (a nil value)". Report a loading
	-- state instead of erroring when called mid-transition.
	if type(LocalPlayer) ~= "function" then
		return { loading = true, map = (game and game.GetMap and game.GetMap()) or nil }
	end
	local ply = LocalPlayer()
	if not IsValid(ply) then return { loading = true, error = "no local player (in menu or loading)" } end

	local origin = ply:GetPos()
	local s = {
		map = game.GetMap(),
		curtime = CurTime(),
		player = {
			name = ply:Nick(),
			steamid = ply:SteamID(),
			pos = v2t(origin),
			eyePos = v2t(ply:EyePos()),
			eyeAngles = a2t(ply:EyeAngles()),
			velocity = v2t(ply:GetVelocity()),
			health = ply:Health(),
			armor = ply:Armor(),
			alive = ply:Alive(),
			team = ply:Team(),
			onGround = ply:IsOnGround(),
			crouching = ply:Crouching(),
		},
	}

	local wep = ply:GetActiveWeapon()
	if IsValid(wep) then
		s.weapon = {
			class = wep:GetClass(),
			clip1 = wep:Clip1(),
			ammo1 = ply:GetAmmoCount(wep:GetPrimaryAmmoType()),
		}
	end

	local tr = ply:GetEyeTrace()
	if tr and tr.Hit then
		s.aim = {
			hit = true,
			pos = v2t(tr.HitPos),
			dist = math.floor(ply:EyePos():Distance(tr.HitPos)),
			entity = IsValid(tr.Entity) and entInfo(tr.Entity, origin) or nil,
		}
	end

	local nearby = {}
	for _, e in ipairs(ents.FindInSphere(origin, radius)) do
		if e ~= ply and IsValid(e) then
			local info = entInfo(e, origin)
			if info then nearby[#nearby + 1] = info end
		end
	end
	table.sort(nearby, function(a, b) return (a.dist or 0) < (b.dist or 0) end)
	while #nearby > maxEntities do table.remove(nearby) end
	s.entities = nearby

	s.ui = {
		cursorVisible = vgui.CursorVisible(),
		gameUIVisible = gui.IsGameUIVisible and gui.IsGameUIVisible() or false,
	}
	return s
end

----------------------------------------------------------------------
-- Epoch: identifies this Lua state. The MCP table survives agent hot-reloads
-- but not map loads (new state), so a changed epoch tells the server that
-- sequence numbers (errors, events) restarted.
----------------------------------------------------------------------
MCP.epoch = MCP.epoch or (tostring(math.floor(SysTime() * 1000)) .. "-" .. tostring(math.random(1, 1e6)))

----------------------------------------------------------------------
-- Lua errors: structured capture via OnLuaError (client realm), de-duplicated
-- by message + top frame. `seq` bumps on every occurrence so "since" queries
-- also see repeats of a known error.
----------------------------------------------------------------------
MCP.errors = MCP.errors or { seq = 0, list = {}, byKey = {} }
local MAX_ERRORS = 200

local function recordError(err, realm, stack, addonName, addonId)
	local E = MCP.errors
	E.seq = E.seq + 1
	local frames = {}
	if type(stack) == "table" then
		for i, f in ipairs(stack) do
			if i > 16 then break end
			frames[#frames + 1] = { file = f.File, line = f.Line, fn = (f.Function ~= "" and f.Function) or nil }
		end
	end
	local msg = tostring(err)
	-- Location = first Lua frame (skip "[C]" frames such as `error` itself).
	local top
	for _, f in ipairs(frames) do
		if f.file and f.file ~= "[C]" then top = f; break end
	end
	top = top or frames[1]
	local key = msg .. "|" .. (top and (tostring(top.file) .. ":" .. tostring(top.line)) or "")
	local e = E.byKey[key]
	if e then
		e.count = e.count + 1
		e.seq = E.seq
		e.lastTime = os.time()
		return
	end
	e = { seq = E.seq, firstSeq = E.seq, message = msg, realm = realm, stack = frames,
		count = 1, firstTime = os.time(), lastTime = os.time() }
	if top then e.file, e.line = top.file, top.line end
	if addonName then e.addon = addonName end
	if addonId and addonId ~= "" then e.addonId = addonId end
	E.byKey[key] = e
	E.list[#E.list + 1] = e
	if #E.list > MAX_ERRORS then
		local old = table.remove(E.list, 1)
		for k, v in pairs(E.byKey) do if v == old then E.byKey[k] = nil; break end end
	end
end

hook.Add("OnLuaError", "gmod_mcp_errors", function(err, realm, stack, addonName, addonId)
	pcall(recordError, err, realm, stack, addonName, addonId)
end)

-- args: { since?, epoch?, limit?, clear? }. If `epoch` differs from this state's,
-- `since` is ignored (the state was recreated and seqs restarted).
function MCP.LuaErrors(args)
	local E = MCP.errors
	local since = (args.epoch == nil or args.epoch == MCP.epoch) and (args.since or 0) or 0
	local limit = math.Clamp(math.floor(args.limit or 20), 1, MAX_ERRORS)
	local out = {}
	for _, e in ipairs(E.list) do
		if e.seq > since then out[#out + 1] = e end
	end
	table.sort(out, function(a, b) return a.seq < b.seq end)
	local total = #out
	while #out > limit do table.remove(out, 1) end -- keep the most recent
	local res = { epoch = MCP.epoch, nextSeq = E.seq, total = total, errors = out }
	if args.clear then MCP.errors = { seq = E.seq, list = {}, byKey = {} } end
	return res
end

----------------------------------------------------------------------
-- Hook events: record the calls of watched hooks into a ring buffer so the
-- server can wait for them (gmod_wait_for with `hook`).
----------------------------------------------------------------------
MCP.events = MCP.events or { seq = 0, list = {}, watched = {} }
local MAX_EVENTS = 500

local function watchHook(name)
	local EV = MCP.events
	if EV.watched[name] then return end
	EV.watched[name] = true
	hook.Add(name, "gmod_mcp_watch", function(...)
		local n = select("#", ...)
		local a = {}
		for i = 1, math.min(n, 8) do a[i] = summarize((select(i, ...))) end
		EV.seq = EV.seq + 1
		EV.list[#EV.list + 1] = { seq = EV.seq, hook = name, args = a, time = CurTime() }
		if #EV.list > MAX_EVENTS then table.remove(EV.list, 1) end
		-- return nothing: never alter the hook's outcome
	end)
end

-- args: { hook, since?, epoch? } -> { epoch, seq, events[] }. Registers the watch
-- if needed (idempotent), so the first call doubles as "start watching".
function MCP.Events(args)
	local name = tostring(args.hook or "")
	if name == "" then return { error = "hook required" } end
	watchHook(name)
	local EV = MCP.events
	local since = (args.epoch == MCP.epoch) and (args.since or 0) or nil
	local out = {}
	if since then
		for _, ev in ipairs(EV.list) do
			if ev.seq > since and ev.hook == name then out[#out + 1] = ev end
		end
	end
	return { epoch = MCP.epoch, seq = EV.seq, events = out }
end

----------------------------------------------------------------------
-- Condition evaluation for gmod_wait_for: an expression ("IsValid(LocalPlayer())")
-- or a chunk with its own `return`. Compiled once per string.
----------------------------------------------------------------------
local condCache = {}
function MCP.EvalCondition(args)
	local expr = tostring(args.expr or "")
	if expr == "" then return { error = "expr required" } end
	local fn = condCache[expr]
	if not fn then
		local f = CompileString("return (" .. expr .. ")", "gmod_mcp_wait", false)
		if type(f) ~= "function" then f = CompileString(expr, "gmod_mcp_wait", false) end
		if type(f) ~= "function" then return { error = "compile error: " .. tostring(f) } end
		fn = f
		condCache[expr] = fn
	end
	local ok, v = pcall(fn)
	if not ok then return { truthy = false, error = tostring(v) } end
	return { truthy = v ~= nil and v ~= false, value = summarize(v) }
end

----------------------------------------------------------------------
-- Runs: one coroutine per tool call or script
----------------------------------------------------------------------
MCP.runs = MCP.runs or { nextId = 1, active = {} }

-- wait(seconds), or wait(fn, timeoutSeconds) until fn returns something truthy.
local function wait(condition, timeout)
	if isnumber(condition) then return yieldFor(condition) end
	if not isfunction(condition) then error("wait needs a number of seconds or a function", 2) end
	local limit = SysTime() + (timeout or 10)
	while true do
		local value = condition()
		if value then return value end
		if SysTime() >= limit then error("wait timed out after " .. (timeout or 10) .. "s", 2) end
		coroutine.yield()
	end
end

-- Globals for a script: the game's, plus wait(), state() and the tools. Tools are
-- callable tables so that one sharing a library's name (player) keeps the library.
local function scriptEnvironment(run)
	local env = { wait = wait, state = getState }
	for name, tool in pairs(TOOLS) do
		local function call(_, args)
			local ok, result = pcall(tool, args or {})
			if not ok then error(name .. ": " .. tostring(result), 2) end
			return result
		end
		env[name] = setmetatable({}, { __index = _G[name], __call = call })
	end
	function env.print(...)
		if run.finished then return print(...) end
		local parts = {}
		for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
		run.output[#run.output + 1] = table.concat(parts, "\t")
	end
	return setmetatable(env, { __index = _G, __newindex = _G })
end

local function newErrors(since)
	local out = {}
	for _, e in ipairs(MCP.errors.list) do
		if e.seq > since and #out < 5 then
			out[#out + 1] = { message = e.message, file = e.file, line = e.line, count = e.count }
		end
	end
	return out
end

local function finishRun(run, failure, returns)
	run.finished = true
	run.error, run.returns = failure, returns
	run.errors = newErrors(run.errorsBefore)
	if run.isScript then releaseAll() end
end

local function stepRun(run)
	if run.finished then return end
	if SysTime() > run.deadline then
		return finishRun(run, "timed out after " .. run.timeout .. "s\n" .. debug.traceback(run.thread))
	end
	currentRun = run
	local results = { n = 0 }
	local function collect(...) results = { n = select("#", ...), ... } end
	collect(coroutine.resume(run.thread))
	currentRun = nil
	if not results[1] then
		return finishRun(run, tostring(results[2]) .. (run.isScript and ("\n" .. debug.traceback(run.thread)) or ""))
	end
	if coroutine.status(run.thread) == "dead" then
		local returns = {}
		for i = 2, results.n do returns[i - 1] = summarize(results[i]) end
		finishRun(run, nil, returns)
	end
end

local function stepRuns()
	releaseHeld(true)
	for _, run in pairs(MCP.runs.active) do stepRun(run) end
end

local METHODS = {}

-- args: { code } or { tool, args }, and timeoutMs -> { run }
function METHODS.start(args)
	local run = { output = {}, images = {}, errorsBefore = MCP.errors.seq, isScript = args.code ~= nil,
		timeout = (args.timeoutMs or 15000) / 1000 }
	run.deadline = SysTime() + run.timeout
	local fn
	if run.isScript then
		if not CompileString then return { error = "Lua scripts need a loaded map" } end
		fn = CompileString(args.code, "script", false)
		if not isfunction(fn) then return { error = tostring(fn) } end
		setfenv(fn, scriptEnvironment(run))
	else
		local tool = TOOLS[args.tool]
		if not tool then return { error = "no such tool: " .. tostring(args.tool) } end
		fn = function() return tool(args.args or {}) end
	end
	run.thread = coroutine.create(fn)
	local id = MCP.runs.nextId
	MCP.runs.nextId = id + 1
	MCP.runs.active[id] = run
	return { run = id }
end

-- args: { run } -> { finished } and, once finished, everything the run produced.
function METHODS.poll(args)
	local run = MCP.runs.active[args.run]
	if not run then return { finished = true, error = "the run was lost: the map changed while it was in progress" } end
	if not run.finished then return { finished = false } end
	MCP.runs.active[args.run] = nil
	return { finished = true, output = table.concat(run.output, "\n"), returns = run.returns, error = run.error,
		errors = run.errors, images = run.images }
end

----------------------------------------------------------------------
-- Frame hooks. Runs are stepped from Think, where changing the world is safe, and
-- commands are drained from DrawOverlay, after all HUD and VGUI painting.
-- PostRender stands in if another addon stops DrawOverlay reaching us, and
-- DrawOverlay steps runs while the game is paused.
----------------------------------------------------------------------
local lastThink, lastOverlay, lastFrame, smoothFrames = 0, 0, 0, 0

hook.Add("Think", "gmod_mcp_runs", function()
	lastThink = SysTime()
	stepRuns()
end)

-- Shows a watching user where the agent's cursor is.
local function drawCursor()
	if native.session ~= "visible" or native.userControls() or not vgui.CursorVisible() then return end
	local x, y = input.GetCursorPos()
	draw.NoTexture()
	surface.SetDrawColor(0, 0, 0)
	surface.DrawPoly({ { x = x - 2, y = y - 4 }, { x = x + 19, y = y + 17 }, { x = x - 2, y = y + 26 } })
	surface.SetDrawColor(255, 200, 0)
	surface.DrawPoly({ { x = x, y = y }, { x = x + 15, y = y + 15 }, { x = x, y = y + 21 } })
end

local function overlay()
	local now = SysTime()
	smoothFrames = now - lastFrame < 0.1 and smoothFrames + 1 or 0
	lastFrame = now
	native.pump()
	if now - lastThink > 0.25 then stepRuns() end
	takeCaptures()
	if not MENU_DLL then drawCursor() end
end

hook.Add("DrawOverlay", "gmod_mcp_pump", function()
	lastOverlay = SysTime()
	overlay()
end)
hook.Add("PostRender", "gmod_mcp_pump", function()
	if SysTime() - lastOverlay > 0.25 then overlay() end
end)

-- Whether the main menu is up, or the player has fully joined and the hitches that
-- follow a map load have settled.
function METHODS.ready()
	if MENU_DLL then return { ready = IsValid(pnlMainMenu) and gui.IsGameUIVisible(), realm = "menu" } end
	local ply = isfunction(LocalPlayer) and LocalPlayer()
	if not IsValid(ply) or ply:Nick() == "unconnected" then return { ready = false, realm = "client" } end
	MCP.joinedAt = MCP.joinedAt or SysTime()
	local settled = smoothFrames >= 30 or SysTime() - MCP.joinedAt > 15
	return { ready = settled, realm = "client", map = game.GetMap(), player = ply:Nick() }
end

----------------------------------------------------------------------
-- Dispatcher (single native entry point)
----------------------------------------------------------------------
METHODS.lua_errors = MCP.LuaErrors
METHODS.events = MCP.Events
METHODS.eval_condition = MCP.EvalCondition

function MCP._dispatch(name, argJson)
	local method = METHODS[name]
	if not method then return util.TableToJSON({ ok = false, error = "no such method: " .. tostring(name) }) end
	local ok, result = pcall(method, util.JSONToTable(argJson) or {})
	if not ok then return util.TableToJSON({ ok = false, error = tostring(result) }) end
	if result.error and table.Count(result) == 1 then return util.TableToJSON({ ok = false, error = result.error }) end
	return util.TableToJSON({ ok = true, result = result })
end

MsgN("[gmod-mcp] in-game agent loaded (v" .. MCP.version .. ")")
