--[[
	VANTA — Chess (RoChess!) v3
	Best-move hint overlay + dynamic-island widget (FPS / ping).

	Reads the game's live session (ChessClient.App.session), asks the game's
	own engine (Chess.Bot) for the best move, and highlights it on the board.
	Click the pill to expand/collapse. Drag the header to move it.

	Re-running unloads the previous copy first.
]]

local function runCleanup(fn)
	if type(fn) == "function" then pcall(fn) end
end
runCleanup(getgenv().__VANTACHESSCleanup)
runCleanup(type(shared) == "table" and shared.__VANTACHESSCleanup)
getgenv().__VANTACHESSCleanup = nil
if type(shared) == "table" then shared.__VANTACHESSCleanup = nil end

--=====================================================================
-- anti-afk — fires every 60s to keep the session alive
--=====================================================================
local VirtualUser = game:GetService("VirtualUser")

-- LocalPlayer isn't defined yet here; grab it from Players later (Players already
-- loaded below). Use a deferred connect so the Idled signal exists.
local antiAfkConn
local antiAfkEnabled = true
local function setupAntiAfk()
	local lp = game:GetService("Players").LocalPlayer
	if not lp then return end
	if antiAfkConn then antiAfkConn:Disconnect() end
	if antiAfkEnabled then
		antiAfkConn = lp.Idled:Connect(function()
			VirtualUser:CaptureController()
			VirtualUser:ClickButton2(Vector2.new())
		end)
	end
end

-- backup: periodic nudge every 60s even if Idled never fires
task.spawn(function()
	while true do
		task.wait(60)
		if antiAfkEnabled then
			VirtualUser:CaptureController()
			VirtualUser:ClickButton2(Vector2.new())
		end
	end
end)

--=====================================================================
-- services
--=====================================================================
local Players          = game:GetService("Players")
local RunService       = game:GetService("RunService")
local TweenService     = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local Stats            = game:GetService("Stats")

local LocalPlayer = Players.LocalPlayer
local RS = game:GetService("ReplicatedStorage")

-- start anti-afk now that LocalPlayer exists
setupAntiAfk()

--=====================================================================
-- helpers
--=====================================================================
local function new(class, props, parent)
	local inst = Instance.new(class)
	for k, v in pairs(props or {}) do inst[k] = v end
	if parent then inst.Parent = parent end
	return inst
end

local function tween(inst, time, props, style, dir)
	local tw = TweenService:Create(inst, TweenInfo.new(time, style or Enum.EasingStyle.Quad, dir or Enum.EasingDirection.Out), props)
	tw:Play()
	return tw
end

local function round(inst, r)
	new("UICorner", { CornerRadius = UDim.new(0, r) }, inst)
end

--=====================================================================
-- theme
--=====================================================================
local C = {
	bg      = Color3.fromRGB(11, 12, 16),
	panel   = Color3.fromRGB(19, 21, 27),
	panel2  = Color3.fromRGB(28, 31, 39),
	accent  = Color3.fromRGB(69, 177, 237),
	accent2 = Color3.fromRGB(156, 100, 246),
	text    = Color3.fromRGB(235, 240, 248),
	dim     = Color3.fromRGB(138, 148, 165),
	good    = Color3.fromRGB(90, 224, 152),
	amber   = Color3.fromRGB(240, 196, 90),
	white   = Color3.fromRGB(250, 251, 255),
}

local W_EXP, H_EXP = 380, 386
local W_MIN, H_MIN = 196, 40
local activeH = H_EXP

--=====================================================================
-- config + state
--=====================================================================
-- engine strength presets (rating is what Chess.Bot uses to pick moves)
local LEVELS = {
	{ name = "Novice", rating = 1000 },
	{ name = "Club",   rating = 1400 },
	{ name = "Expert", rating = 1800 },
	{ name = "Master", rating = 2000 },
	{ name = "GM",     rating = 2500 },
	{ name = "Max",    rating = 3000 },
}

-- auto-play move delay (randomised inside the range so timing looks human)
local DELAYS = {
	{ name = "Instant", min = 0.05, max = 0.15 },
	{ name = "Bullet",  min = 0.35, max = 0.90 },
	{ name = "Blitz",   min = 0.80, max = 2.00 },
	{ name = "Human",   min = 1.50, max = 4.00 },
	{ name = "Casual",  min = 3.00, max = 7.00 },
}

-- opening repertoire: name -> list of UCI moves (white perspective)
local OPENINGS = {
	{ name = "Random",   moves = nil },
	{ name = "Italian",  moves = { "e2e4", "e7e5", "g1f3", "b8c6", "f1c4" } },
	{ name = "Sicilian", moves = { "e2e4", "c7c5" } },
	{ name = "French",   moves = { "e2e4", "e7e6" } },
	{ name = "Caro-Kann", moves = { "e2e4", "c7c6" } },
	{ name = "Ruy Lopez", moves = { "e2e4", "e7e5", "g1f3", "b8c6", "f1b5" } },
	{ name = "Q. Gambit", moves = { "d2d4", "d7d5", "c2c4" } },
	{ name = "K. Indian", moves = { "d2d4", "g8f6", "c2c4", "g7g6" } },
	{ name = "English",  moves = { "c2c4" } },
	{ name = "London",   moves = { "d2d4", "d7d5", "c1f4" } },
	{ name = "Alien",    moves = { "f2f3", "e7e5", "g2g4" } },
}
local ALIEN_OPENINGS = {
	{ name = "Alien-Bongcloud", moves = { "e2e4", "e7e5", "e1e2" } },
	{ name = "Alien-Halloween", moves = { "e2e4", "e7e5", "g1f3", "b8c6", "f3e5" } },
	{ name = "Alien-Grob", moves = { "g2g4" } },
	{ name = "Alien-Dunst", moves = { "b1c3" } },
}

local cfg = {
	highlight = true,
	arrow     = true,
	autoplay  = false,
	autoqueue = false,
	levelIdx   = 5,
	openingIdx = 1,
	thinkIdx   = 3,
	rating    = 2500,
	delayIdx  = 4,
	delayMin  = 1.5,
	delayMax  = 4.0,
	depth     = 20,
	time      = 2.0,
	open      = true,
}

local state = {
	fen     = nil,
	side    = 1,
	kind    = nil,
	bestUci = nil,
	bestSan = nil,
	score   = nil,
	depth   = nil,
	nodes   = nil,
	time    = nil,
	resultFen = nil,
	appliedUci = nil,
	openingProgress = 0,
	openingMoves = nil,
	analyzing = false,
	autoTried = nil,
	autoMoveFen = nil,
	autoAt = nil,
	queueFor = nil,
	queueAt = nil,
	queueKind = nil,
	fps     = 0,
	ping    = 0,
}

-- debug / automation handle (lets a driver script flip toggles and read state)
getgenv().__VANTA_CHESS = { cfg = cfg, state = state }

--=====================================================================
-- module cache
--=====================================================================
local mods = {}
local function getMod(path)
	if mods[path] ~= nil then return mods[path] or nil end
	local ok, m = pcall(function() return require(path) end)
	mods[path] = ok and m or false
	return ok and m or nil
end

local function getApp()
	return getMod(RS:FindFirstChild("ChessClient") and RS.ChessClient:FindFirstChild("App"))
end
local function getBot()
	return getMod(RS:FindFirstChild("Chess") and RS.Chess:FindFirstChild("Bot"))
end
local function getVortex()
	return getMod(RS:FindFirstChild("Chess") and RS.Chess:FindFirstChild("VortexBot"))
end
local function getEngine()
	return getMod(RS:FindFirstChild("Chess") and RS.Chess:FindFirstChild("Engine"))
end

local function getSession()
	local App = getApp()
	if App and App.session and App.session.engine then return App.session end
	return nil
end

--=====================================================================
-- root gui — PlayerGui is always writable after yields; gethui/CoreGui
-- needs a Plugin capability the executor drops across yields, so it is
-- only used as a fallback. Old copies are swept first (getgenv() is not
-- shared between Opiumware script runs, so cleanup cannot be relied on).
--=====================================================================
local function uiRoots()
	local list = {}
	local ok, hui = pcall(function() return gethui and gethui() end)
	if ok and hui then list[#list + 1] = hui end
	local ok2, cg = pcall(function() return game:GetService("CoreGui") end)
	if ok2 and cg then list[#list + 1] = cg end
	list[#list + 1] = LocalPlayer:WaitForChild("PlayerGui")
	return list
end

for _, parent in ipairs(uiRoots()) do
	pcall(function()
		for _, c in ipairs(parent:GetChildren()) do
			if c.Name == "VANTAChess" or c.Name == "VANTAChessV3" then c:Destroy() end
		end
	end)
end

local root = new("ScreenGui", {
	Name = "VANTAChessV3",
	ResetOnSpawn = false,
	IgnoreGuiInset = true,
	ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	DisplayOrder = 999,
})

do
	local pg = LocalPlayer:WaitForChild("PlayerGui")
	local ok = pcall(function() root.Parent = pg end)
	if not (ok and root.Parent) then
		local fallback = uiRoots()[1]
		if fallback then pcall(function() root.Parent = fallback end) end
	end
end

-- unload hook (assigned at the teardown section below)
local doUnload = nil

--=====================================================================
-- window shell (morphs between expanded panel and island pill)
--=====================================================================
local win = new("Frame", {
	Name = "Win",
	AnchorPoint = Vector2.new(0, 0),
	Position = UDim2.fromOffset(20, 20),
	Size = UDim2.fromOffset(W_EXP, H_EXP),
	BackgroundColor3 = C.bg,
	BorderSizePixel = 0,
	ClipsDescendants = true,
}, root)
round(win, 16)

local stroke = new("UIStroke", { Thickness = 1.3, Color = C.accent, Transparency = 0.4 }, win)
new("UIGradient", {
	Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, C.accent),
		ColorSequenceKeypoint.new(0.5, C.accent2),
		ColorSequenceKeypoint.new(1, C.accent),
	}),
}, stroke)

local glow = new("Frame", {
	Name = "Glow",
	AnchorPoint = Vector2.new(0, 0),
	Position = win.Position,
	Size = win.Size,
	BackgroundColor3 = C.accent2,
	BackgroundTransparency = 0.82,
	BorderSizePixel = 0,
	ZIndex = 0,
}, root)
round(glow, 20)

--=====================================================================
-- island (collapsed) content
--=====================================================================
local island = new("Frame", {
	Name = "Island",
	Size = UDim2.fromScale(1, 1),
	BackgroundTransparency = 1,
	ZIndex = 2,
}, win)

local dot = new("Frame", {
	Name = "Dot",
	Size = UDim2.fromOffset(8, 8),
	Position = UDim2.fromOffset(16, 16),
	BackgroundColor3 = C.good,
	BorderSizePixel = 0,
	ZIndex = 3,
}, island)
round(dot, 4)

local islText = new("TextLabel", {
	Size = UDim2.new(1, -40, 1, 0),
	Position = UDim2.fromOffset(32, 0),
	BackgroundTransparency = 1,
	Font = Enum.Font.GothamBold,
	Text = "60 FPS · 0 ms",
	TextColor3 = C.text,
	TextSize = 13,
	TextXAlignment = Enum.TextXAlignment.Left,
	ZIndex = 3,
}, island)

--=====================================================================
-- expanded content
--=====================================================================
local body = new("Frame", {
	Name = "Body",
	Size = UDim2.fromScale(1, 1),
	BackgroundTransparency = 1,
	ZIndex = 2,
}, win)

-- two pages so features don't overlap
local mainPage = new("Frame", {
	Name = "MainPage",
	Size = UDim2.fromScale(1, 1),
	BackgroundTransparency = 1,
	ZIndex = 2,
}, body)
local delayPage = new("Frame", {
	Name = "DelayPage",
	Size = UDim2.fromScale(1, 1),
	BackgroundTransparency = 1,
	ZIndex = 2,
	Visible = false,
}, body)

local header = new("Frame", {
	Size = UDim2.new(1, 0, 0, 44),
	BackgroundTransparency = 1,
	ZIndex = 3,
}, body)

local logo = new("Frame", {
	Size = UDim2.fromOffset(18, 18),
	Position = UDim2.fromOffset(16, 14),
	BackgroundColor3 = C.accent,
	BorderSizePixel = 0,
	ZIndex = 4,
}, header)
round(logo, 5)
local logoGrad = new("UIGradient", { Color = ColorSequence.new(C.accent, C.accent2), Rotation = 45 }, logo)
task.spawn(function()
	while logoGrad.Parent do
		tween(logoGrad, 2, { Rotation = 225 }, Enum.EasingStyle.Sine); task.wait(2)
		tween(logoGrad, 2, { Rotation = 45 }, Enum.EasingStyle.Sine); task.wait(2)
	end
end)

new("TextLabel", {
	Size = UDim2.fromOffset(160, 18),
	Position = UDim2.fromOffset(42, 14),
	BackgroundTransparency = 1,
	Font = Enum.Font.GothamBold,
	Text = "VANTA · CHESS",
	TextColor3 = C.text,
	TextSize = 12,
	TextXAlignment = Enum.TextXAlignment.Left,
	ZIndex = 4,
}, header)

local tabMain = new("TextButton", {
	Size = UDim2.fromOffset(46, 22),
	Position = UDim2.fromOffset(206, 11),
	BackgroundColor3 = C.accent,
	BackgroundTransparency = 0.1,
	Text = "Main",
	Font = Enum.Font.GothamBold,
	TextColor3 = C.white,
	TextSize = 11,
	AutoButtonColor = false,
	ZIndex = 4,
}, header)
round(tabMain, 6)

local tabDelay = new("TextButton", {
	Size = UDim2.fromOffset(50, 22),
	Position = UDim2.fromOffset(256, 11),
	BackgroundColor3 = C.panel2,
	BackgroundTransparency = 0.2,
	Text = "Delay",
	Font = Enum.Font.GothamBold,
	TextColor3 = C.dim,
	TextSize = 11,
	AutoButtonColor = false,
	ZIndex = 4,
}, header)
round(tabDelay, 6)

tabMain.MouseButton1Click:Connect(function()
	mainPage.Visible = true
	delayPage.Visible = false
	tabMain.BackgroundColor3 = C.accent
	tabMain.TextColor3 = C.white
	tabMain.BackgroundTransparency = 0.1
	tabDelay.BackgroundColor3 = C.panel2
	tabDelay.TextColor3 = C.dim
	tabDelay.BackgroundTransparency = 0.2
	-- resize to fit main tab content
	activeH = H_EXP
	tween(win, 0.25, { Size = UDim2.fromOffset(W_EXP, H_EXP) }, Enum.EasingStyle.Quad)
	tween(glow, 0.25, { Size = UDim2.fromOffset(W_EXP, H_EXP) })
end)
tabDelay.MouseButton1Click:Connect(function()
	mainPage.Visible = false
	delayPage.Visible = true
	tabDelay.BackgroundColor3 = C.accent
	tabDelay.TextColor3 = C.white
	tabDelay.BackgroundTransparency = 0.1
	tabMain.BackgroundColor3 = C.panel2
	tabMain.TextColor3 = C.dim
	tabMain.BackgroundTransparency = 0.2
	-- resize to fit delay tab content (compact)
	local h = 160
	activeH = h
	tween(win, 0.25, { Size = UDim2.fromOffset(W_EXP, h) }, Enum.EasingStyle.Quad)
	tween(glow, 0.25, { Size = UDim2.fromOffset(W_EXP, h) })
end)

local minBtn = new("TextButton", {
	Size = UDim2.fromOffset(28, 28),
	Position = UDim2.new(1, -70, 0, 8),
	BackgroundColor3 = C.panel2,
	BackgroundTransparency = 1,
	Text = "–",
	Font = Enum.Font.GothamBold,
	TextColor3 = C.dim,
	TextSize = 18,
	AutoButtonColor = false,
	ZIndex = 4,
}, header)
round(minBtn, 8)
minBtn.MouseEnter:Connect(function() tween(minBtn, 0.15, { BackgroundTransparency = 0.4, TextColor3 = C.text }) end)
minBtn.MouseLeave:Connect(function() tween(minBtn, 0.15, { BackgroundTransparency = 1, TextColor3 = C.dim }) end)
minBtn.MouseButton1Click:Connect(function() setExpanded(false) end)

local closeBtn = new("TextButton", {
	Size = UDim2.fromOffset(28, 28),
	Position = UDim2.new(1, -38, 0, 8),
	BackgroundColor3 = C.panel2,
	BackgroundTransparency = 1,
	Text = "✕",
	Font = Enum.Font.GothamBold,
	TextColor3 = C.dim,
	TextSize = 15,
	AutoButtonColor = false,
	ZIndex = 4,
}, header)
round(closeBtn, 8)
closeBtn.MouseEnter:Connect(function() tween(closeBtn, 0.15, { BackgroundTransparency = 0, TextColor3 = Color3.fromRGB(240, 100, 110) }) end)
closeBtn.MouseLeave:Connect(function() tween(closeBtn, 0.15, { BackgroundTransparency = 1, TextColor3 = C.dim }) end)
closeBtn.MouseButton1Click:Connect(function()
	if doUnload then doUnload() end
end)

-- eval + turn
local evalLbl = new("TextLabel", {
	Size = UDim2.fromOffset(150, 44),
	Position = UDim2.fromOffset(16, 50),
	BackgroundTransparency = 1,
	Font = Enum.Font.GothamBold,
	Text = "—",
	TextColor3 = C.text,
	TextSize = 34,
	TextXAlignment = Enum.TextXAlignment.Left,
	ZIndex = 4,
}, mainPage)

local turnLbl = new("TextLabel", {
	Size = UDim2.fromOffset(140, 18),
	Position = UDim2.fromOffset(18, 94),
	BackgroundTransparency = 1,
	Font = Enum.Font.GothamMedium,
	Text = "waiting…",
	TextColor3 = C.dim,
	TextSize = 12,
	TextXAlignment = Enum.TextXAlignment.Left,
	ZIndex = 4,
}, mainPage)

-- best move card
local card = new("Frame", {
	Size = UDim2.new(1, -32, 0, 58),
	Position = UDim2.fromOffset(16, 116),
	BackgroundColor3 = C.panel2,
	BackgroundTransparency = 0.25,
	BorderSizePixel = 0,
	ZIndex = 3,
}, mainPage)
round(card, 10)
new("UIStroke", { Thickness = 1, Color = C.accent, Transparency = 0.75 }, card)

new("TextLabel", {
	Size = UDim2.fromOffset(80, 16),
	Position = UDim2.fromOffset(12, 8),
	BackgroundTransparency = 1,
	Font = Enum.Font.GothamMedium,
	Text = "BEST MOVE",
	TextColor3 = C.dim,
	TextSize = 10,
	TextXAlignment = Enum.TextXAlignment.Left,
	ZIndex = 4,
}, card)

local bestLbl = new("TextLabel", {
	Size = UDim2.new(1, -24, 0, 26),
	Position = UDim2.fromOffset(12, 22),
	BackgroundTransparency = 1,
	Font = Enum.Font.GothamBold,
	Text = "—",
	TextColor3 = C.good,
	TextSize = 20,
	TextXAlignment = Enum.TextXAlignment.Left,
	ZIndex = 4,
}, card)

local metaLbl = new("TextLabel", {
	Size = UDim2.new(1, -32, 0, 16),
	Position = UDim2.fromOffset(18, 178),
	BackgroundTransparency = 1,
	Font = Enum.Font.Gotham,
	Text = "",
	TextColor3 = C.dim,
	TextSize = 11,
	TextXAlignment = Enum.TextXAlignment.Left,
	ZIndex = 4,
}, mainPage)

-- small toggles row
-- forward declarations (defined in the analysis / highlight sections below)
local clearHighlights, applyHighlight, forceAnalyze

local function miniToggle(x, label, key, y)
	local row = new("Frame", {
		Size = UDim2.fromOffset(110, 22),
		Position = UDim2.fromOffset(x, y or 200),
		BackgroundTransparency = 1,
		ZIndex = 4,
	}, mainPage)
	local lbl = new("TextLabel", {
		Size = UDim2.fromOffset(74, 22),
		BackgroundTransparency = 1,
		Font = Enum.Font.Gotham,
		Text = label,
		TextColor3 = C.text,
		TextSize = 12,
		TextXAlignment = Enum.TextXAlignment.Left,
		ZIndex = 4,
	}, row)
	local track = new("Frame", {
		Size = UDim2.fromOffset(30, 16),
		Position = UDim2.new(1, -30, 0.5, -8),
		BackgroundColor3 = cfg[key] and C.accent or C.panel2,
		BorderSizePixel = 0,
		ZIndex = 4,
	}, row)
	round(track, 8)
	local knob = new("Frame", {
		Size = UDim2.fromOffset(12, 12),
		Position = cfg[key] and UDim2.fromOffset(16, 2) or UDim2.fromOffset(2, 2),
		BackgroundColor3 = C.white,
		BorderSizePixel = 0,
		ZIndex = 5,
	}, track)
	round(knob, 6)
	local hit = new("TextButton", { Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, Text = "", ZIndex = 6 }, row)
	hit.MouseButton1Click:Connect(function()
		cfg[key] = not cfg[key]
		tween(knob, 0.22, { Position = cfg[key] and UDim2.fromOffset(16, 2) or UDim2.fromOffset(2, 2) }, Enum.EasingStyle.Back)
		tween(track, 0.2, { BackgroundColor3 = cfg[key] and C.accent or C.panel2 })
		if key == "highlight" then
			state.appliedUci = nil
			if cfg.highlight then applyHighlight() else clearHighlights() end
		elseif key == "arrow" then
			state.appliedUci = nil
			if cfg.highlight then applyHighlight() end
		end
	end)
	return row
end
miniToggle(16, "Highlight", "highlight", 200)
miniToggle(136, "Arrow", "arrow", 200)
miniToggle(16, "Auto play", "autoplay", 226)
miniToggle(136, "Auto queue", "autoqueue", 226)

-- anti-afk toggle (standalone button, not bound to cfg)
do
	local row = new("Frame", {
		Size = UDim2.fromOffset(110, 22),
		Position = UDim2.fromOffset(246, 226),
		BackgroundTransparency = 1,
		ZIndex = 4,
	}, mainPage)
	local lbl = new("TextLabel", {
		Size = UDim2.fromOffset(74, 22),
		BackgroundTransparency = 1,
		Font = Enum.Font.Gotham,
		Text = "Anti-AFK",
		TextColor3 = C.text,
		TextSize = 12,
		TextXAlignment = Enum.TextXAlignment.Left,
		ZIndex = 4,
	}, row)
	local track = new("Frame", {
		Size = UDim2.fromOffset(30, 16),
		Position = UDim2.new(1, -30, 0.5, -8),
		BackgroundColor3 = antiAfkEnabled and C.good or C.panel2,
		BorderSizePixel = 0,
		ZIndex = 4,
	}, row)
	round(track, 8)
	local knob = new("Frame", {
		Size = UDim2.fromOffset(12, 12),
		Position = antiAfkEnabled and UDim2.fromOffset(16, 2) or UDim2.fromOffset(2, 2),
		BackgroundColor3 = C.white,
		BorderSizePixel = 0,
		ZIndex = 5,
	}, track)
	round(knob, 6)
	local hit = new("TextButton", { Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, Text = "", ZIndex = 6 }, row)
	hit.MouseButton1Click:Connect(function()
		antiAfkEnabled = not antiAfkEnabled
		tween(knob, 0.22, { Position = antiAfkEnabled and UDim2.fromOffset(16, 2) or UDim2.fromOffset(2, 2) }, Enum.EasingStyle.Back)
		tween(track, 0.2, { BackgroundColor3 = antiAfkEnabled and C.good or C.panel2 })
		setupAntiAfk()
	end)
end

-- level / timing selectors
do
	local function choiceRow(y, label, list, getIdx, setIdx, fmt, onChange)
		local row = new("Frame", {
			Size = UDim2.new(1, -32, 0, 22),
			Position = UDim2.fromOffset(16, y),
			BackgroundTransparency = 1,
			ZIndex = 4,
		}, delayPage)
		new("TextLabel", {
			Size = UDim2.fromOffset(64, 22),
			BackgroundTransparency = 1,
			Font = Enum.Font.Gotham,
			Text = label,
			TextColor3 = C.text,
			TextSize = 12,
			TextXAlignment = Enum.TextXAlignment.Left,
			ZIndex = 4,
		}, row)
		local value = new("TextButton", {
			Size = UDim2.new(1, -122, 0, 22),
			Position = UDim2.fromOffset(64, 0),
			BackgroundColor3 = C.panel2,
			BackgroundTransparency = 0.2,
			Font = Enum.Font.GothamBold,
			TextColor3 = C.text,
			TextSize = 11,
			Text = "",
			AutoButtonColor = false,
			ZIndex = 4,
		}, row)
		round(value, 6)
		local function arrow(x, glyph)
			local b = new("TextButton", {
				Size = UDim2.fromOffset(22, 22),
				Position = UDim2.new(1, x, 0, 0),
				BackgroundColor3 = C.panel2,
				BackgroundTransparency = 0.2,
				Font = Enum.Font.GothamBold,
				Text = glyph,
				TextColor3 = C.text,
				TextSize = 12,
				AutoButtonColor = false,
				ZIndex = 4,
			}, row)
			round(b, 6)
			return b
		end
		local prev = arrow(-52, "‹")
		local nxt = arrow(-26, "›")

		local function paint()
			local idx = math.clamp(getIdx(), 1, #list)
			value.Text = fmt(list[idx], idx)
		end
		local function step(d)
			setIdx(((getIdx() - 1 + d) % #list) + 1)
			paint()
			if onChange then onChange() end
		end
		value.MouseButton1Click:Connect(function() step(1) end)
		nxt.MouseButton1Click:Connect(function() step(1) end)
		prev.MouseButton1Click:Connect(function() step(-1) end)
		paint()
		return paint
	end

	choiceRow(50, "Engine", LEVELS, function() return cfg.levelIdx end, function(i) cfg.levelIdx = i end,
		function(L) return string.format("%s · %d", L.name, L.rating) end,
		function()
			cfg.rating = LEVELS[cfg.levelIdx].rating
			if state.fen then forceAnalyze(state.fen) end
		end)
	choiceRow(76, "Opening", OPENINGS, function() return cfg.openingIdx end, function(i) cfg.openingIdx = i end,
		function(O) return O.name end,
		function()
			state.openingProgress = 0
			state.openingMoves = nil
		end)
	choiceRow(102, "Move in", DELAYS, function() return cfg.delayIdx end, function(i) cfg.delayIdx = i end,
		function(D) return string.format("%s · %.1f–%.1fs", D.name, D.min, D.max) end,
		function()
			local D = DELAYS[cfg.delayIdx]
			cfg.delayMin, cfg.delayMax = D.min, D.max
			state.autoMoveFen, state.autoAt = nil, nil
		end)

	local THINK_TIMES = { 0.5, 1.0, 2.0, 3.0, 5.0 }
	choiceRow(128, "Think", THINK_TIMES, function() return cfg.thinkIdx or 3 end, function(i) cfg.thinkIdx = i end,
		function(t) return string.format("%.1fs", t) end,
		function()
			cfg.time = THINK_TIMES[cfg.thinkIdx or 3]
			if state.fen then forceAnalyze(state.fen) end
		end)
end

-- analyze button
local analyzeBtn = new("TextButton", {
	Size = UDim2.new(1, -32, 0, 26),
	Position = UDim2.fromOffset(16, 310),
	BackgroundColor3 = C.accent2,
	BackgroundTransparency = 0.1,
	Text = "Analyze now",
	Font = Enum.Font.GothamBold,
	TextColor3 = C.text,
	TextSize = 12,
	AutoButtonColor = false,
	ZIndex = 4,
}, mainPage)
round(analyzeBtn, 8)
analyzeBtn.MouseEnter:Connect(function() tween(analyzeBtn, 0.15, { BackgroundTransparency = 0 }) end)
analyzeBtn.MouseLeave:Connect(function() tween(analyzeBtn, 0.15, { BackgroundTransparency = 0.1 }) end)
analyzeBtn.MouseButton1Click:Connect(function()
	if state.fen then forceAnalyze(state.fen) end
end)

-- unload button (full width, solid so it cannot get lost in the panel)
local unloadBtn = new("TextButton", {
	Size = UDim2.new(1, -32, 0, 30),
	Position = UDim2.fromOffset(16, 344),
	BackgroundColor3 = Color3.fromRGB(228, 84, 100),
	BackgroundTransparency = 0.08,
	Text = "Unload script",
	Font = Enum.Font.GothamBold,
	TextColor3 = C.white,
	TextSize = 12,
	AutoButtonColor = false,
	ZIndex = 4,
}, mainPage)
round(unloadBtn, 8)
unloadBtn.MouseEnter:Connect(function() tween(unloadBtn, 0.15, { BackgroundTransparency = 0, BackgroundColor3 = Color3.fromRGB(240, 100, 116) }) end)
unloadBtn.MouseLeave:Connect(function() tween(unloadBtn, 0.15, { BackgroundTransparency = 0.08, BackgroundColor3 = Color3.fromRGB(228, 84, 100) }) end)
unloadBtn.MouseButton1Click:Connect(function()
	unloadBtn.Text = "Unloaded"
	unloadBtn.Active = false
	if doUnload then doUnload() end
end)

--=====================================================================
-- board highlight — uses the game's own board view so flips and resizing
-- are always exact (setTint / setArrow take 1-based index64 squares)
--=====================================================================
local boardView = nil

local function getBoardView()
	local App = getApp()
	return App and App.board or nil
end

function clearHighlights()
	state.appliedUci = nil
	local bv = boardView or getBoardView()
	if bv then
		pcall(function()
			bv:setTint("vanta_from", nil)
			bv:setTint("vanta_to", nil)
			bv:setArrow("vanta", nil)
		end)
	end
	boardView = nil
end

function applyHighlight()
	if not cfg.highlight or not state.bestUci then
		clearHighlights()
		return
	end
	local Engine = getEngine()
	local bv = getBoardView()
	if not (Engine and bv) then return end

	local fromIdx = Engine.algToIndex64(string.sub(state.bestUci, 1, 2))
	local toIdx = Engine.algToIndex64(string.sub(state.bestUci, 3, 4))
	if not (fromIdx and toIdx) then return end

	if boardView == bv and state.appliedUci == state.bestUci then return end

	boardView = bv
	state.appliedUci = state.bestUci
	pcall(function()
		bv:setTint("vanta_from", fromIdx, C.amber, 0.4)
		bv:setTint("vanta_to", toIdx, C.good, 0.4)
		if cfg.arrow then
			bv:setArrow("vanta", fromIdx, toIdx, C.accent, 0.2)
		else
			bv:setArrow("vanta", nil)
		end
	end)
end

--=====================================================================
-- labels
--=====================================================================
local function fmtScore(score)
	if score == nil then return "—" end
	if math.abs(score) > 29000 then return (score > 0 and "+M" or "-M") end
	return string.format("%+.2f", score / 100)
end

local function updateLabels()
	local s = state
	if s.bestSan then
		bestLbl.Text = s.bestSan .. "  " .. (s.bestUci or "")
	elseif s.bestUci then
		bestLbl.Text = s.bestUci
	else
		bestLbl.Text = "—"
	end
	evalLbl.Text = fmtScore(s.score)
	evalLbl.TextColor3 = (s.score or 0) >= 0 and C.good or Color3.fromRGB(240, 110, 120)

	if s.fen then
		turnLbl.Text = (s.side == 1) and "White to move" or "Black to move"
		if s.analyzing then
			turnLbl.Text = turnLbl.Text .. "  ·  thinking…"
			turnLbl.TextColor3 = C.accent
		else
			turnLbl.TextColor3 = C.dim
		end
	else
		turnLbl.Text = "waiting for a game…"
		turnLbl.TextColor3 = C.dim
	end

	if s.depth or s.score then
		metaLbl.Text = string.format("depth %s  ·  %s  ·  %s nodes",
			tostring(s.depth or "?"),
			s.time and string.format("%.2fs", s.time) or "—",
			tostring(s.nodes or 0))
	else
		metaLbl.Text = ""
	end
end

--=====================================================================
-- engine analysis
--=====================================================================
local analyzing = false

local function analyze(fen)
	if not fen then return end
	if analyzing then return end
	analyzing = true
	state.analyzing = true
	updateLabels()
	state.fen = fen

	task.spawn(function()
		local Vortex = getVortex()
		local Bot = getBot()
		local uci, info
		-- prefer Vortex (server-side engine, much stronger); fall back to Bot.think
		if Vortex then
			local ok, a, b = pcall(function()
				local noise, blunder
				if cfg.rating >= 2500 then
					noise = 0.02
					blunder = 0
				elseif cfg.rating >= 2000 then
					noise = 0.12
					blunder = 0.01
				elseif cfg.rating >= 1800 then
					noise = 0.25
					blunder = 0.03
				elseif cfg.rating >= 1400 then
					noise = 0.5
					blunder = 0.06
				else
					noise = 0.9
					blunder = 0.12
				end
				return Vortex.think(fen, {}, { rating = cfg.rating, depth = cfg.depth, time = cfg.time, noise = noise, blunder = blunder }, {})
			end)
			if ok and a then uci, info = a, b end
		end
		-- fallback to local bot if vortex failed or returned nothing
		if not uci and Bot then
			local ok, a, b = pcall(function()
				return Bot.think(fen, {}, { rating = cfg.rating, depth = cfg.depth, time = cfg.time, noise = 0, blunder = 0 }, {})
			end)
			if ok then uci, info = a, b end
		end

		if fen == state.fen then
			state.bestUci = uci
			state.bestSan = nil
			if uci then
				state.bestInfo = info
				state.score = info and info.score or nil
				state.depth = info and info.depth or nil
				state.nodes = info and info.nodes or nil
				state.time = info and info.time or nil
				local Engine = getEngine()
				if Engine then
					pcall(function()
						local e = Engine.new(fen)
						local mv = e:moveFromUci(uci)
						if mv then state.bestSan = e:moveToSan(mv) end
					end)
				end
			else
				state.bestInfo = nil
				state.score, state.depth, state.nodes, state.time = nil, nil, nil, nil
			end
			state.resultFen = fen
			-- UI writes happen on the poll thread (this one may have lost
			-- CoreGui capability across the engine's yields)
			state.dirty = true
		end

		analyzing = false
		state.analyzing = false
	end)
end

function forceAnalyze(fen)
	if not fen then return end
	state.bestUci = nil
	state.bestSan = nil
	state.score = nil
	state.depth = nil
	state.nodes = nil
	state.time = nil
	state.appliedUci = nil
	state.resultFen = nil
	state.dirty = true
	if not analyzing then analyze(fen) end
end

-- read the live session
local function readState()
	local s = getSession()
	if not s then return nil end
	local ok, fen = pcall(function() return s.engine:getFen() end)
	if not ok or not fen then return nil end
	state.fen = fen
	state.side = s.engine.side
	state.kind = s.kind
	return fen
end

--=====================================================================
-- auto play / auto queue
--=====================================================================
local promoByChar = { q = 5, r = 4, b = 3, n = 2 }

-- plays the analysed best move through the game's own board-move path, so it
-- behaves exactly like clicking the squares (bot reply, clocks, effects).
local function autoPlay(fen)
	if not cfg.autoplay then
		state.autoMoveFen, state.autoAt = nil, nil
		return
	end
	if not (fen and state.bestUci) then return end
	if state.resultFen ~= fen then return end
	local s = getSession()
	local App = getApp()
	local Engine = getEngine()
	if not (s and App and Engine and App.onBoardMove) then return end
	if s.over or (s.kind ~= "bot" and s.kind ~= "online") then return end
	if not s:isMyTurn() or s.viewPly ~= #s.ucis then return end

	local uci = state.bestUci
	local key = fen .. "|" .. uci
	if state.autoTried == key then return end

	-- opening book: play scripted opening moves before falling back to engine
	if state.openingProgress == 0 and (state.openingMoves == nil) then
		-- pick moves based on selected opening
		local op = OPENINGS[cfg.openingIdx or 1]
		if op and op.name == "Random" then
			local idx = math.random(2, #OPENINGS)
			op = OPENINGS[idx]
		elseif op and op.name == "Alien" then
			local idx = math.random(1, #ALIEN_OPENINGS)
			op = ALIEN_OPENINGS[idx]
		end
		state.openingMoves = op and op.moves or nil
	end

	if state.openingMoves and state.openingProgress < #state.openingMoves then
		-- check if it's our turn and the next move is ours
		local s = getSession()
		if s and s:isMyTurn() then
			local nextIdx = state.openingProgress + 1
			-- white moves are odd indices, black moves are even
			local isWhiteMove = (nextIdx % 2 == 1)
			local weAreWhite = (s.engine.side == 1)
			local isOurMove = (isWhiteMove == weAreWhite)
			if isOurMove then
				local uci = state.openingMoves[nextIdx]
				-- verify the move is legal in current position
				local Engine = getEngine()
				if Engine then
					local e = Engine.new(fen)
					local mv = e:moveFromUci(uci)
					if mv then
						state.openingProgress = nextIdx
						local fromIdx = Engine.algToIndex64(string.sub(uci, 1, 2))
						local toIdx = Engine.algToIndex64(string.sub(uci, 3, 4))
						if fromIdx and toIdx then
							local promo = promoByChar[string.sub(uci, 5, 5)] or 0
							local App = getApp()
							if App and App.onBoardMove then
								pcall(App.onBoardMove, fromIdx, toIdx, promo, false)
								state.autoMoveFen, state.autoAt = nil, nil
								return
							end
						end
					else
						-- illegal: bot deviated, abandon opening
						state.openingProgress = #state.openingMoves
					end
				end
			end
		end
	end

	-- randomised think time per position: looks human, not a machine snap
	if state.autoMoveFen ~= fen then
		state.autoMoveFen = fen
		state.autoAt = os.clock() + cfg.delayMin + math.random() * (cfg.delayMax - cfg.delayMin)
		return
	end
	if os.clock() < (state.autoAt or 0) then return end
	state.autoTried = key

	local fromIdx = Engine.algToIndex64(string.sub(uci, 1, 2))
	local toIdx = Engine.algToIndex64(string.sub(uci, 3, 4))
	if not (fromIdx and toIdx) then return end
	local promo = promoByChar[string.sub(uci, 5, 5)] or 0

	pcall(App.onBoardMove, fromIdx, toIdx, promo, false)
end

	-- reset opening progress on new game (start fen)
	if fen == "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1" then
		state.openingProgress = 0
		state.openingMoves = nil
	end

	-- after a finished game: bot -> new bot game, online -> leave + re-queue.
-- Also covers the idle/home case, because the game auto-homes the finished
-- session quickly and getSession() (engine-gated) comes back nil there.
-- One trigger per state, retried slowly only if the new-game call did not land.
local function autoQueue()
	if not cfg.autoqueue then
		state.queueFor, state.queueAt, state.queueKind = nil, nil, nil
		return
	end
	local App = getApp()
	if not (App and App.newGame) then return end
	-- a search / join in flight is already the queue: stay out of the way
	if App.searching or App.joining then
		state.queueFor, state.queueAt, state.queueKind = nil, nil, nil
		return
	end
	local s = App.session
	local trigger
	if s and s.over and (s.kind == "bot" or s.kind == "online") then
		trigger = "over"
	elseif (not s) or s.kind == "idle" then
		trigger = "idle"
	end
	if not trigger then
		state.queueFor, state.queueAt, state.queueKind = nil, nil, nil
		return
	end
	local key = s or false
	if state.queueFor ~= key or state.queueKind ~= trigger then
		state.queueFor = key
		state.queueKind = trigger
		state.queueAt = os.clock() + (trigger == "over" and 1.2 or 2.5)
		return
	end
	if state.queueAt and os.clock() >= state.queueAt then
		state.queueAt = os.clock() + 5
		pcall(App.newGame)
	end
end


--=====================================================================
-- expand / collapse
--=====================================================================
function setExpanded(expanded)
	cfg.open = expanded
	local vp = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or Vector2.new(1280, 720)
	if expanded then
		island.Visible = false
		body.Visible = true
		local tx = math.max(12, vp.X - W_EXP - 20)
		tween(win, 0.35, { Size = UDim2.fromOffset(W_EXP, activeH), Position = UDim2.fromOffset(tx, 20) }, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
		tween(glow, 0.35, { Size = UDim2.fromOffset(W_EXP, activeH), Position = UDim2.fromOffset(tx, 20) })
	else
		body.Visible = false
		island.Visible = true
		local tx = math.max(12, (vp.X - W_MIN) / 2)
		tween(win, 0.35, { Size = UDim2.fromOffset(W_MIN, H_MIN), Position = UDim2.fromOffset(tx, 14) }, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
		tween(glow, 0.35, { Size = UDim2.fromOffset(W_MIN, H_MIN), Position = UDim2.fromOffset(tx, 14) })
	end
end

island.InputBegan:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		local startInput = input.Position
		local startPos = win.Position
		local moved = false
		local moveConn, endConn
		moveConn = UserInputService.InputChanged:Connect(function(inp)
			if inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch then
				local d = inp.Position - startInput
				if math.abs(d.X) > 4 or math.abs(d.Y) > 4 then
					moved = true
					local np = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
					win.Position = np
					glow.Position = np
				end
			end
		end)
		endConn = UserInputService.InputEnded:Connect(function(inp)
			if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
				if moveConn then moveConn:Disconnect() end
				if endConn then endConn:Disconnect() end
				if not moved then
					setExpanded(true)
				end
			end
		end)
	end
end)

--=====================================================================
-- drag (header)
--=====================================================================
do
	local dragging, startPos, startInput
	header.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			startInput = input.Position
			startPos = win.Position
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local d = input.Position - startInput
			local np = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
			win.Position = np
			glow.Position = np
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = false
		end
	end)
end

--=====================================================================
-- frame loop (fps, pulse) + poll loop (state, ping)
--=====================================================================
local fAcc, fCount = 0, 0

local renderConn = RunService.RenderStepped:Connect(function(dt)
	fAcc = fAcc + dt
	fCount = fCount + 1
	if fAcc >= 0.5 then
		state.fps = fCount / fAcc
		fAcc, fCount = 0, 0
	end
end)

local pollConn = task.spawn(function()
	while root.Parent do
		local fen = readState()
		if fen then
			-- self-healing: keep asking until this exact position has a result
			if not analyzing and state.resultFen ~= fen then
				analyze(fen)
			elseif cfg.highlight and state.bestUci and not boardView then
				applyHighlight()
			end
		else
			state.fen = nil
			state.bestUci = nil
			state.bestSan = nil
			state.score, state.depth, state.nodes, state.time = nil, nil, nil, nil
			state.resultFen = nil
			clearHighlights()
		end

		if state.dirty then
			state.dirty = false
			applyHighlight()
		end

		autoPlay(fen)
		autoQueue()

		-- always repaint text from state so the label can never lag behind
		updateLabels()

		local ping = 0
		pcall(function()
			local item = Stats.Network.ServerStatsItem["Data Ping"]
			if item then ping = item:GetValue() end
		end)
		state.ping = ping

		local fps = math.floor(state.fps + 0.5)
		local pingS = string.format("%d ms", math.floor(ping + 0.5))
		islText.Text = string.format("%d FPS  ·  %s", fps, pingS)
		dot.BackgroundColor3 = state.fen and C.good or C.dim

		task.wait(cfg.autoplay and 0.06 or 0.12)
	end
end)

--=====================================================================
-- boot
--=====================================================================
setExpanded(true)
updateLabels()

--=====================================================================
-- teardown
--=====================================================================
local cleanup
cleanup = function()
	if getgenv().__VANTACHESSCleanup == cleanup then getgenv().__VANTACHESSCleanup = nil end
	if type(shared) == "table" and shared.__VANTACHESSCleanup == cleanup then shared.__VANTACHESSCleanup = nil end
	pcall(function() renderConn:Disconnect() end)
	clearHighlights()
	pcall(function() root:Destroy() end)
	print("[VANTA] chess v3 unloaded")
end
doUnload = cleanup
getgenv().__VANTACHESSCleanup = cleanup
if type(shared) == "table" then shared.__VANTACHESSCleanup = cleanup end

print("[VANTA] chess v3 loaded — click the pill to expand, header to drag")
