--[[
	CAPZ — aimbot and silent aim for [FPS] Flick

	Loads WindUI from GitHub and builds a two-tab menu.

	How it works
	  · Aimbot  — picks the closest player to your crosshair inside the aim
	              circle and turns the camera towards the chosen hitbox.
	  · Silent  — hooks the game's weapon RemoteEvent. Flick reports hits
	              itself ("Hit", shotId, cameraCFrame, hitPos, hitInstance), so
	              every shot that lands inside the circle is rewritten to hit
	              the chosen body part without moving your camera.

	Toggle key: RightShift
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local TweenService = game:GetService("TweenService")
local CoreGui = game:GetService("CoreGui")
local Workspace = workspace

-- Re-running the script unloads the previous copy first, so nothing stacks.
if type(getgenv().__CAPZCleanup) == "function" then
	pcall(getgenv().__CAPZCleanup)
	getgenv().__CAPZCleanup = nil
end
-- Older builds used this name; unload those too.
if type(getgenv().__FlickAimCleanup) == "function" then
	pcall(getgenv().__FlickAimCleanup)
	getgenv().__FlickAimCleanup = nil
end

local LocalPlayer = Players.LocalPlayer

--------------------------------------------------------------------
-- Small helpers
--------------------------------------------------------------------

local function isTextBoxFocused()
	local ok, focused = pcall(function()
		return UserInputService:GetFocusedTextBox() ~= nil
	end)
	return ok and focused
end

local function aliveCharacter(player)
	local char = player.Character
	if not char then
		return nil
	end
	local humanoid = char:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 then
		return nil
	end
	return char
end

local function localCharacter()
	local char = LocalPlayer.Character
	if char and char:FindFirstChildOfClass("Humanoid") then
		return char
	end
	return nil
end

local function viewportCenter()
	local camera = Workspace.CurrentCamera
	local size = camera.ViewportSize
	return Vector2.new(size.X / 2, size.Y / 2)
end

local function screenOffset(worldPosition)
	local camera = Workspace.CurrentCamera
	local point, onScreen = camera:WorldToViewportPoint(worldPosition)
	if not onScreen then
		return math.huge
	end
	return (Vector2.new(point.X, point.Y) - viewportCenter()).Magnitude
end

local function isVisible(targetChar, worldPosition)
	local camera = Workspace.CurrentCamera
	local origin = camera.CFrame.Position
	local direction = worldPosition - origin
	if direction.Magnitude < 0.01 then
		return true
	end

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.IgnoreWater = true
	local ignore = { camera }
	local own = localCharacter()
	if own then
		table.insert(ignore, own)
	end
	params.FilterDescendantsInstances = ignore

	local result = Workspace:Raycast(origin, direction, params)
	return result == nil or result.Instance:IsDescendantOf(targetChar)
end

--------------------------------------------------------------------
-- Config
--------------------------------------------------------------------

local UtilityState = { antiAfk = nil }

local Config = {
	Aimbot = {
		Enabled = false,
		Track = true,
		Mode = "Camera",
		Activation = "Always",
		Fov = 220,
		Smoothness = 5,
		Distance = 1200,
		VisibleOnly = true,
		TeamCheck = true,
		Hitbox = "Head",
		Height = 100,
		DrawCircle = true,
	},
	Silent = {
		Enabled = false,
		Activation = "Always",
		Fov = 260,
		Distance = 1500,
		VisibleOnly = false,
		TeamCheck = true,
		Hitbox = "Head",
		Height = 100,
		DrawCircle = true,
	},
	Esp = {
		Enabled = false,
		Names = true,
		Color = Color3.fromRGB(0, 170, 255),
	},
	ShowIsland = true,
	MenuKey = Enum.KeyCode.RightShift,
}

--------------------------------------------------------------------
-- Targeting
--------------------------------------------------------------------

-- Part used for the "Nearest" mode: whatever piece is closest to the cursor.
local function nearestPart(char)
	local best, bestScore
	for _, part in ipairs(char:GetChildren()) do
		if part:IsA("BasePart") and part.Transparency < 1 then
			local score = screenOffset(part.Position)
			if not bestScore or score < bestScore then
				best = part
				bestScore = score
			end
		end
	end
	return best
end

local function resolveHitbox(char, hitbox)
	if hitbox == "Nearest" then
		return nearestPart(char)
	elseif hitbox == "Torso" then
		return char:FindFirstChild("UpperTorso")
			or char:FindFirstChild("Torso")
			or char:FindFirstChild("HumanoidRootPart")
	elseif hitbox == "Crit" then
		return char:FindFirstChild("Crit") or char:FindFirstChild("Head")
	end
	return char:FindFirstChild(hitbox) or char:FindFirstChild("Head")
end

-- Height 0 = body, 100 = head, everything between slides up the model.
local function aimPosition(char, part, height)
	local head = char:FindFirstChild("Head")
	local base = part.Position
	if head and height < 100 then
		return base:Lerp(head.Position, math.clamp(height, 0, 100) / 100)
	end
	if head and height >= 100 then
		return head.Position
	end
	return base
end

local function activationHeld(activation)
	if activation == "Always" then
		return true
	end
	if activation == "Hold RMB" then
		return UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)
	end
	if activation == "Hold LMB" then
		return UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton1)
	end
	if activation == "Hold LeftAlt" then
		return UserInputService:IsKeyDown(Enum.KeyCode.LeftAlt)
	end
	return true
end

-- Fresh snapshot of one player, or nil if they are not a usable target.
local function snapshotTarget(cfg, player, ignoreCircle)
	local camera = Workspace.CurrentCamera
	if not camera then
		return nil
	end

	local char = aliveCharacter(player)
	local teamOk = not cfg.TeamCheck
		or player.Team == nil
		or LocalPlayer.Team == nil
		or player.Team ~= LocalPlayer.Team
	if not (char and teamOk) then
		return nil
	end

	local part = resolveHitbox(char, cfg.Hitbox)
	if not part then
		return nil
	end

	local position = aimPosition(char, part, cfg.Height)
	local point, onScreen = camera:WorldToViewportPoint(position)
	local distance = (camera.CFrame.Position - position).Magnitude
	if not onScreen or point.Z <= 0 or distance > cfg.Distance then
		return nil
	end

	local score = (Vector2.new(point.X, point.Y) - viewportCenter()).Magnitude
	if not ignoreCircle and score > cfg.Fov then
		return nil
	end
	if cfg.VisibleOnly and not isVisible(char, position) then
		return nil
	end

	return {
		Player = player,
		Character = char,
		Part = part,
		Position = position,
		Screen = Vector2.new(point.X, point.Y),
		Score = score,
		Distance = distance,
	}
end

-- Closest eligible player to the crosshair inside the circle, unless a locked
-- player is still valid (that is what keeps the crosshair glued to them).
local function findTarget(cfg, lockedPlayer)
	if lockedPlayer then
		local locked = snapshotTarget(cfg, lockedPlayer, true)
		if locked then
			return locked
		end
	end

	local best, bestScore
	for _, player in ipairs(Players:GetPlayers()) do
		if player ~= LocalPlayer then
			local candidate = snapshotTarget(cfg, player, false)
			if candidate and (not bestScore or candidate.Score < bestScore) then
				best, bestScore = candidate, candidate.Score
			end
		end
	end

	return best
end

--------------------------------------------------------------------
-- Circles (Drawing API with a GUI fallback)
--------------------------------------------------------------------

local Circles = {}
local CircleGui = nil

-- FPS / ping shown in the minimised island.
local Perf = { frames = 0, lastAt = 0, fps = 0, ping = 0 }

-- GUI circles instead of the Drawing library, which is not available here.
local function ensureCircle(name)
	if Circles[name] then
		return Circles[name]
	end

	if not CircleGui then
		local gui = Instance.new("ScreenGui")
		gui.Name = "CAPZCircles"
		gui.IgnoreGuiInset = true
		gui.ResetOnSpawn = false
		gui.DisplayOrder = 200
		gui.Parent = CoreGui
		CircleGui = gui
	end

	local frame = Instance.new("Frame")
	frame.Name = name
	frame.AnchorPoint = Vector2.new(0.5, 0.5)
	frame.BackgroundTransparency = 1
	frame.BorderSizePixel = 0
	frame.Visible = false
	frame.Parent = CircleGui

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(1, 0)
	corner.Parent = frame

	local stroke = Instance.new("UIStroke")
	stroke.Thickness = 1.5
	stroke.Transparency = 0.2
	stroke.Parent = frame

	Circles[name] = { frame = frame, stroke = stroke }
	return Circles[name]
end

local function updateCircle(name, enabled, radius, color)
	local circle = ensureCircle(name)
	local camera = Workspace.CurrentCamera
	circle.frame.Visible = enabled and camera ~= nil
	if not circle.frame.Visible then
		return
	end
	local center = viewportCenter()
	circle.frame.Position = UDim2.fromOffset(center.X, center.Y)
	circle.frame.Size = UDim2.fromOffset(radius * 2, radius * 2)
	circle.stroke.Color = color
end

--------------------------------------------------------------------
-- Aimbot
--------------------------------------------------------------------

local AimbotState = { bound = false, locked = nil }

local function stepAimbot(dt)
	if not Config.Aimbot.Enabled or isTextBoxFocused() then
		AimbotState.locked = nil
		return
	end
	if not activationHeld(Config.Aimbot.Activation) then
		AimbotState.locked = nil
		return
	end

	-- Hold the same player until they die or leave range, then re-acquire.
	local target
	if Config.Aimbot.Track and AimbotState.locked then
		target = snapshotTarget(Config.Aimbot, AimbotState.locked, true)
		if not target then
			AimbotState.locked = nil
		end
	end
	if not target then
		target = findTarget(Config.Aimbot)
		AimbotState.locked = target and target.Player or nil
	end
	if not target then
		return
	end

	local camera = Workspace.CurrentCamera
	if not camera then
		return
	end

	if Config.Aimbot.Mode == "Mouse" and mousemoverel then
		-- Mouse deltas accumulate through the game's camera, so smoothing works here.
		local alpha = math.clamp(dt * 30 / math.max(Config.Aimbot.Smoothness, 1), 0, 1)
		local delta = target.Screen - viewportCenter()
		mousemoverel(delta.X * alpha, delta.Y * alpha)
	else
		-- Flick rebuilds the camera every frame before this runs, so a partial
		-- step would leave a permanent offset. Snap instead.
		local origin = camera.CFrame.Position
		camera.CFrame = CFrame.lookAt(origin, target.Position)
	end
end

--------------------------------------------------------------------
-- Silent aim
--------------------------------------------------------------------

local SilentState = { remote = nil, hooked = false, redirects = 0, error = nil }

-- The hook must not call instance methods: a namecall made from inside a
-- __namecall hook re-enters the hook and makes the game's shot call fail.
-- So the target is resolved here, once per frame, and the hook only reads it.
local SilentCache = {
	target = nil,
	cameraPosition = Vector3.new(),
	aim = nil,
	hitPart = nil,
	hitPosition = nil,
	nextAt = 0,
}

-- Flick validates hits against its own ray, so cache exactly what a real shot
-- aimed at the target would hit: the aim CFrame plus the ray's part/position.
local function refreshSilentCache()
	local camera = Workspace.CurrentCamera
	if not camera then
		return
	end
	SilentCache.cameraPosition = camera.CFrame.Position
	SilentCache.aim = nil
	SilentCache.hitPart = nil
	SilentCache.hitPosition = nil

	if not (Config.Silent.Enabled and activationHeld(Config.Silent.Activation)) then
		SilentCache.target = nil
		return
	end

	local target = findTarget(Config.Silent)
	SilentCache.target = target
	if not target then
		return
	end

	local origin = camera.CFrame.Position
	local aim = CFrame.lookAt(origin, target.Position)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.IgnoreWater = true

	local ignore = { camera }
	local own = localCharacter()
	if own then
		table.insert(ignore, own)
	end
	params.FilterDescendantsInstances = ignore

	local distance = (target.Position - origin).Magnitude + 4
	local result = Workspace:Raycast(origin, aim.LookVector * distance, params)

	if result and result.Instance and result.Instance:IsDescendantOf(target.Character) then
		SilentCache.aim = aim
		SilentCache.hitPart = result.Instance
		SilentCache.hitPosition = result.Position
	end
end

local function findWeaponRemote()
	local shared = ReplicatedStorage:FindFirstChild("Shared")
	local weapons = shared and shared:FindFirstChild("Weapons")
	local net = weapons and weapons:FindFirstChild("Net")
	return net and net:FindFirstChild("Remote") or nil
end

-- Rewrites the hit payload the client sends for its own bullets.
local function installSilentAim()
	if SilentState.hooked then
		return true
	end

	local remote = findWeaponRemote()
	if not remote then
		SilentState.error = "weapon remote not found"
		return false
	end
	SilentState.remote = remote

	local function executorFn(name)
		for _, env in ipairs({ getfenv and getfenv() or nil, getgenv and getgenv() or nil }) do
			if type(env) == "table" then
				local ok, fn = pcall(function()
					return env[name]
				end)
				if ok and type(fn) == "function" then
					return fn
				end
			end
		end
		return nil
	end

	local hook = executorFn("hookmetamethod")
	local namecall = executorFn("getnamecallmethod")
	local wrap = executorFn("newcclosure") or function(fn)
		return fn
	end
	local fromExecutor = executorFn("checkcaller")

	if type(hook) ~= "function" or type(namecall) ~= "function" then
		SilentState.error = "executor has no namecall hook"
		return false
	end

	local oldNamecall
	oldNamecall = hook(game, "__namecall", wrap(function(self, ...)
		local method = namecall()

		if method == "FireServer" and (rawequal(self, remote) or self == remote) then
			local caller = type(fromExecutor) == "function" and fromExecutor() or false
			if not caller then
				local args = table.pack(...)

				-- Never let a redirect error stop the shot itself.
				if args[1] == "Hit" then
					pcall(function()
						local aim = SilentCache.aim
						local part = SilentCache.hitPart
						if aim and part and part.Parent then
							args[3] = aim
							args[4] = SilentCache.hitPosition
							args[5] = part
							SilentState.redirects += 1
						end
					end)
				end

				return oldNamecall(self, table.unpack(args, 1, args.n))
			end
		end

		return oldNamecall(self, ...)
	end))

	SilentState.hooked = true
	SilentState.error = nil
	return true
end

--------------------------------------------------------------------
-- Render loop (aimbot + circles)
--------------------------------------------------------------------

-- Filled in after the UI exists (render loop runs later than the definitions).
local FrameHooks = { esp = nil, island = nil }

local function step(dt)
	if not AimbotState.bound then
		return
	end

	updateCircle("aim", Config.Aimbot.DrawCircle and Config.Aimbot.Enabled, Config.Aimbot.Fov, Color3.fromRGB(80, 200, 255))
	updateCircle("silent", Config.Silent.DrawCircle and Config.Silent.Enabled, Config.Silent.Fov, Color3.fromRGB(255, 90, 90))

	local now = os.clock()
	if now >= SilentCache.nextAt then
		SilentCache.nextAt = now + 0.05
		refreshSilentCache()
	end

	if FrameHooks.esp then
		FrameHooks.esp(now)
	end
	Perf.frames += 1
	if now - Perf.lastAt >= 0.5 then
		Perf.fps = math.floor(Perf.frames / (now - Perf.lastAt) + 0.5)
		Perf.frames = 0
		Perf.lastAt = now
		local ok, ping = pcall(function()
			return game:GetService("Stats").Network.ServerStatsItem["Data Ping"]:GetValue()
		end)
		if ok and ping then
			Perf.ping = math.floor(ping + 0.5)
		end
	end

	if FrameHooks.island then
		FrameHooks.island(now)
	end

	-- Also aim here: whichever slot the game writes from, one of these two runs
	-- after it, so the camera stays on the target.
	stepAimbot(dt)

	-- Stay last in the RenderStepped queue so the game cannot write over the aim.
	if AimbotState.renderConn and now >= (AimbotState.reconnectAt or 0) then
		AimbotState.reconnectAt = now + 1
		pcall(function()
			AimbotState.renderConn:Disconnect()
		end)
		AimbotState.renderConn = RunService.RenderStepped:Connect(function(delta)
			stepAimbot(delta)
		end)
	end
end

local function bindLoop()
	if AimbotState.bound then
		return
	end
	AimbotState.bound = true
	RunService:BindToRenderStep("CAPZLoop", 1e6, step)

	-- Flick writes the camera from its own render step; RenderStepped callbacks
	-- run after those, so the aim write has to happen here to actually stick.
	AimbotState.renderConn = RunService.RenderStepped:Connect(function(dt)
		stepAimbot(dt)
	end)
end

--------------------------------------------------------------------
-- ESP
--------------------------------------------------------------------

local EspState = { Highlights = {}, Labels = {}, nextAt = 0 }

local function clearEsp()
	for _, object in pairs(EspState.Highlights) do
		pcall(function()
			object:Destroy()
		end)
	end
	for _, object in pairs(EspState.Labels) do
		pcall(function()
			object:Destroy()
		end)
	end
	table.clear(EspState.Highlights)
	table.clear(EspState.Labels)
end

local function addEspFor(player)
	local char = player.Character
	if not char or char == LocalPlayer.Character then
		return
	end

	local highlight = EspState.Highlights[char]
	if highlight and highlight.Parent == nil then
		EspState.Highlights[char] = nil
		highlight = nil
	end

	if not highlight then
		local ok, created = pcall(function()
			local hl = Instance.new("Highlight")
			hl.Name = "CAPZESP"
			hl.Adornee = char
			hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
			hl.FillTransparency = 0.6
			hl.OutlineTransparency = 0
			hl.FillColor = Config.Esp.Color
			hl.OutlineColor = Config.Esp.Color
			hl.Parent = char
			return hl
		end)
		if ok and created then
			EspState.Highlights[char] = created
		end
	end

	local label = EspState.Labels[char]
	if label and label.Parent == nil then
		EspState.Labels[char] = nil
		label = nil
	end

	if Config.Esp.Names and not label then
		local head = char:FindFirstChild("Head") or char:FindFirstChild("HumanoidRootPart")
		if head then
			local ok, created = pcall(function()
				local billboard = Instance.new("BillboardGui")
				billboard.Name = "CAPZESPName"
				billboard.Adornee = head
				billboard.Size = UDim2.fromOffset(220, 26)
				billboard.StudsOffset = Vector3.new(0, 1.6, 0)
				billboard.AlwaysOnTop = true
				billboard.LightInfluence = 0
				billboard.MaxDistance = 1500
				billboard.Parent = head

				local text = Instance.new("TextLabel")
				text.Name = "Name"
				text.BackgroundTransparency = 1
				text.Size = UDim2.fromScale(1, 1)
				text.Font = Enum.Font.GothamBold
				text.TextScaled = true
				text.TextStrokeTransparency = 0.4
				text.TextColor3 = Config.Esp.Color
				text.Text = player.DisplayName
				text.Parent = billboard
				return billboard
			end)
			if ok and created then
				EspState.Labels[char] = created
			end
		end
	end
end

local function applyEspColor()
	for _, highlight in pairs(EspState.Highlights) do
		pcall(function()
			highlight.FillColor = Config.Esp.Color
			highlight.OutlineColor = Config.Esp.Color
		end)
	end
	for _, billboard in pairs(EspState.Labels) do
		local text = billboard:FindFirstChild("Name")
		if text then
			text.TextColor3 = Config.Esp.Color
		end
	end
end

local function setEsp(enabled)
	Config.Esp.Enabled = enabled
	clearEsp()
	if enabled then
		for _, player in ipairs(Players:GetPlayers()) do
			if player ~= LocalPlayer then
				addEspFor(player)
			end
		end
	else
		applyEspColor()
	end
end

FrameHooks.esp = function(now)
	if not Config.Esp.Enabled then
		return
	end
	if now < EspState.nextAt then
		return
	end
	EspState.nextAt = now + 0.4
	for _, player in ipairs(Players:GetPlayers()) do
		if player ~= LocalPlayer then
			addEspFor(player)
		end
	end
end

--------------------------------------------------------------------
-- Saved configs
--------------------------------------------------------------------

local ConfigPath = "CAPZHub/configs.json"
local ConfigStore = { configs = {}, autoload = nil }
local PendingName = ""

local function fileApi()
	return type(writefile) == "function" and type(readfile) == "function"
end

local function loadStore()
	if fileApi() and type(isfile) == "function" and isfile(ConfigPath) then
		local ok, body = pcall(readfile, ConfigPath)
		if ok and body and body ~= "" then
			pcall(function()
				local decoded = HttpService:JSONDecode(body)
				if decoded then
					ConfigStore.configs = decoded.configs or {}
					ConfigStore.autoload = decoded.autoload
				end
			end)
		end
	end
	ConfigStore.configs = ConfigStore.configs or {}
end

local function saveStore()
	if not fileApi() then
		return false
	end
	if type(isfolder) == "function" and type(makefolder) == "function" and not isfolder("CAPZHub") then
		pcall(makefolder, "CAPZ")
	end
	return (pcall(writefile, ConfigPath, HttpService:JSONEncode({
		configs = ConfigStore.configs,
		autoload = ConfigStore.autoload,
	})))
end

local function snapshot()
	local color = Config.Esp.Color
	local function copy(source)
		local out = {}
		for key, value in pairs(source) do
			out[key] = value
		end
		return out
	end

	local data = {
		Aimbot = copy(Config.Aimbot),
		Silent = copy(Config.Silent),
		Esp = copy(Config.Esp),
		ShowIsland = Config.ShowIsland,
	}
	data.Esp.Color = { color.R, color.G, color.B }
	return data
end

local function applyConfig(data)
	if type(data) ~= "table" then
		return false
	end
	for key, value in pairs(data.Aimbot or {}) do
		if Config.Aimbot[key] ~= nil then
			Config.Aimbot[key] = value
		end
	end
	for key, value in pairs(data.Silent or {}) do
		if Config.Silent[key] ~= nil then
			Config.Silent[key] = value
		end
	end
	local esp = data.Esp
	if type(esp) == "table" then
		if esp.Enabled ~= nil then Config.Esp.Enabled = esp.Enabled end
		if esp.Names ~= nil then Config.Esp.Names = esp.Names end
		if type(esp.Color) == "table" and esp.Color[1] then
			Config.Esp.Color = Color3.new(esp.Color[1], esp.Color[2], esp.Color[3])
		end
	end
	if data.ShowIsland ~= nil then
		Config.ShowIsland = data.ShowIsland
	end
	AimbotState.locked = nil
	setEsp(Config.Esp.Enabled)
	bindLoop()
	return true
end

loadStore()

if ConfigStore.autoload and ConfigStore.configs[ConfigStore.autoload] then
	applyConfig(ConfigStore.configs[ConfigStore.autoload])
end

--------------------------------------------------------------------
-- Load WindUI
--------------------------------------------------------------------

local function loadWindUI()
	local sources = {
		"https://github.com/Footagesus/WindUI/releases/latest/download/main.lua",
		"https://raw.githubusercontent.com/Footagesus/WindUI/main/dist/main.lua",
	}

	local lastError
	for _, url in ipairs(sources) do
		local ok, result = pcall(function()
			local source = game:HttpGet(url, true)
			local chunk = loadstring(source)
			if not chunk then
				error("loadstring returned nil")
			end
			return chunk()
		end)
		if ok and type(result) == "table" then
			return result
		end
		lastError = result
	end

	error("WindUI failed to load: " .. tostring(lastError))
end

local loaded, result = pcall(loadWindUI)
if not loaded then
	warn("[CAPZ] " .. tostring(result))
	return
end

local WindUI = result

pcall(function()
	WindUI:SetNotificationLower(true)
end)

local function notify(title, content, duration, icon)
	pcall(function()
		WindUI:Notify({
			Title = title,
			Content = content,
			Duration = duration or 4,
			Icon = icon or "crosshair",
		})
	end)
end

--------------------------------------------------------------------
-- Build the window
--------------------------------------------------------------------

local windowOk, Window = pcall(function()
	return WindUI:CreateWindow({
		Title = "CAPZ HUB",
		Icon = "crosshair",
		Author = "by Buffy",
		Folder = "CAPZHub",
		Size = UDim2.fromOffset(620, 460),
		MinSize = Vector2.new(540, 360),
		MaxSize = Vector2.new(880, 620),
		ToggleKey = Config.MenuKey,
		Transparent = true,
		Theme = "Dark",
		Resizable = true,
		SideBarWidth = 180,
		ScrollBarEnabled = true,
	})
end)

if not windowOk or not Window then
	warn("[CAPZ] CreateWindow failed: " .. tostring(Window))
	return
end

pcall(function()
	Window:Tag({ Title = "flick", Icon = "crosshair", Color = Color3.fromHex("#30ff6a"), Radius = 6 })
end)

local function add(container, method, config)
	if not container then
		return nil
	end
	local fn = container[method]
	if type(fn) ~= "function" then
		return nil
	end
	local ok, element = pcall(fn, container, config)
	if not ok then
		warn(("[CAPZ] %s failed: %s"):format(method, tostring(element)))
		return nil
	end
	return element
end

local function section(tab, title)
	return add(tab, "Section", { Title = title, Opened = true }) or tab
end

local Hitboxes = { "Head", "Torso", "Crit", "HumanoidRootPart", "Nearest" }

----------------------------------------------------------------
-- Aimbot tab
----------------------------------------------------------------
local aimTab = add(Window, "Tab", { Title = "Aimbot", Icon = "crosshair" })
if aimTab then
	local main = section(aimTab, "Aimbot")

	add(main, "Toggle", {
		Title = "Enable aimbot",
		Desc = "Moves your camera onto the closest target",
		Value = false,
		Callback = function(enabled)
			Config.Aimbot.Enabled = enabled
			bindLoop()
			if enabled then
				installSilentAim()
			end
		end,
	})

	add(main, "Dropdown", {
		Title = "Activation",
		Values = { "Hold RMB", "Hold LMB", "Always" },
		Value = Config.Aimbot.Activation,
		Callback = function(value)
			Config.Aimbot.Activation = value
		end,
	})

	add(main, "Dropdown", {
		Title = "Aim mode",
		Values = { "Camera", "Mouse" },
		Value = Config.Aimbot.Mode,
		Callback = function(value)
			Config.Aimbot.Mode = value
		end,
	})

	local aimShape = section(aimTab, "Target")

	add(aimShape, "Dropdown", {
		Title = "Hitbox",
		Desc = "Where the aimbot points",
		Values = Hitboxes,
		Value = Config.Aimbot.Hitbox,
		Callback = function(value)
			Config.Aimbot.Hitbox = value
		end,
	})

	add(aimShape, "Slider", {
		Title = "Body → Head",
		Desc = "0 = body, 100 = head",
		Step = 5,
		Value = { Min = 0, Max = 100, Default = 100 },
		Callback = function(value)
			Config.Aimbot.Height = value
		end,
	})

	add(aimShape, "Toggle", {
		Title = "Track target",
		Desc = "Stay glued to one player until they die",
		Value = true,
		Callback = function(enabled)
			Config.Aimbot.Track = enabled
			AimbotState.locked = nil
		end,
	})

	local tuning = section(aimTab, "Tuning")

	add(tuning, "Slider", {
		Title = "Aim circle (px)",
		Step = 5,
		Value = { Min = 20, Max = 800, Default = 220 },
		Callback = function(value)
			Config.Aimbot.Fov = value
		end,
	})

	add(tuning, "Slider", {
					Title = "Smoothness",
			Desc = "Mouse mode · 1 = instant, 20 = slow",
		Step = 1,
		Value = { Min = 1, Max = 20, Default = 5 },
		Callback = function(value)
			Config.Aimbot.Smoothness = value
		end,
	})

	add(tuning, "Slider", {
		Title = "Max distance (studs)",
		Step = 50,
		Value = { Min = 100, Max = 3000, Default = 1200 },
		Callback = function(value)
			Config.Aimbot.Distance = value
		end,
	})

	add(tuning, "Toggle", {
		Title = "Visible only",
		Desc = "Skip players behind walls",
		Value = true,
		Callback = function(enabled)
			Config.Aimbot.VisibleOnly = enabled
		end,
	})

	add(tuning, "Toggle", {
		Title = "Team check",
		Desc = "Ignore teammates",
		Value = true,
		Callback = function(enabled)
			Config.Aimbot.TeamCheck = enabled
		end,
	})

	add(tuning, "Toggle", {
		Title = "Show aim circle",
		Value = true,
		Callback = function(enabled)
			Config.Aimbot.DrawCircle = enabled
			bindLoop()
		end,
	})
end

----------------------------------------------------------------
-- Silent aim tab
----------------------------------------------------------------
local silentTab = add(Window, "Tab", { Title = "Silent Aim", Icon = "target" })
if silentTab then
	local main = section(silentTab, "Silent aim")

	add(main, "Toggle", {
		Title = "Enable silent aim",
		Desc = "Redirects your shots without moving the camera",
		Value = false,
		Callback = function(enabled)
			Config.Silent.Enabled = enabled
			if enabled then
				local ok = installSilentAim()
				if ok then
					notify("Silent aim", "Hooked: shots inside the circle are redirected.", 4, "target")
				else
					notify("Silent aim", "Hook failed: " .. tostring(SilentState.error), 6, "alert-triangle")
				end
			end
			bindLoop()
		end,
	})

	add(main, "Dropdown", {
		Title = "Activation",
		Values = { "Always", "Hold RMB", "Hold LMB", "Hold LeftAlt" },
		Value = Config.Silent.Activation,
		Callback = function(value)
			Config.Silent.Activation = value
		end,
	})

	local shape = section(silentTab, "Target")

	add(shape, "Dropdown", {
		Title = "Hitbox",
		Desc = "Body part every redirected shot lands on",
		Values = Hitboxes,
		Value = Config.Silent.Hitbox,
		Callback = function(value)
			Config.Silent.Hitbox = value
		end,
	})

	add(shape, "Slider", {
		Title = "Body → Head",
		Desc = "0 = body, 100 = head",
		Step = 5,
		Value = { Min = 0, Max = 100, Default = 100 },
		Callback = function(value)
			Config.Silent.Height = value
		end,
	})

	local tuning = section(silentTab, "Tuning")

	add(tuning, "Slider", {
		Title = "Silent aim circle (px)",
		Desc = "How far from your crosshair shots get redirected",
		Step = 5,
		Value = { Min = 20, Max = 800, Default = 260 },
		Callback = function(value)
			Config.Silent.Fov = value
		end,
	})

	add(tuning, "Slider", {
		Title = "Max distance (studs)",
		Step = 50,
		Value = { Min = 100, Max = 3000, Default = 1500 },
		Callback = function(value)
			Config.Silent.Distance = value
		end,
	})

	add(tuning, "Toggle", {
		Title = "Visible only",
		Desc = "Skip players behind walls",
		Value = false,
		Callback = function(enabled)
			Config.Silent.VisibleOnly = enabled
		end,
	})

	add(tuning, "Toggle", {
		Title = "Team check",
		Value = true,
		Callback = function(enabled)
			Config.Silent.TeamCheck = enabled
		end,
	})

	add(tuning, "Toggle", {
		Title = "Show silent circle",
		Value = true,
		Callback = function(enabled)
			Config.Silent.DrawCircle = enabled
			bindLoop()
		end,
	})
end

----------------------------------------------------------------
-- Visuals tab
----------------------------------------------------------------
local visTab = add(Window, "Tab", { Title = "Visuals", Icon = "eye" })
if visTab then
	local espSection = section(visTab, "Player ESP")

	add(espSection, "Toggle", {
		Title = "Enable ESP",
		Desc = "Highlight every other player",
		Value = false,
		Callback = setEsp,
	})

	add(espSection, "Toggle", {
		Title = "Show names",
		Desc = "Name tag above each player",
		Value = true,
		Callback = function(enabled)
			Config.Esp.Names = enabled
			if Config.Esp.Enabled then
				setEsp(true)
			end
		end,
	})

	add(espSection, "Colorpicker", {
		Title = "ESP color",
		Default = Config.Esp.Color,
		Callback = function(color)
			Config.Esp.Color = color
			applyEspColor()
		end,
	})
end

----------------------------------------------------------------
-- Config tab
----------------------------------------------------------------
local configTab = add(Window, "Tab", { Title = "Config", Icon = "save" })
if configTab then
	local saveSection = section(configTab, "Save & load")

	add(saveSection, "Input", {
		Title = "Config name",
		Placeholder = "e.g. main",
		Value = "",
		Callback = function(value)
			PendingName = tostring(value)
		end,
	})

	local function namesList()
		local names = {}
		for name in pairs(ConfigStore.configs) do
			table.insert(names, name)
		end
		table.sort(names)
		if #names == 0 then
			table.insert(names, "(none saved)")
		end
		return names
	end

	local starting = namesList()
	local selected = ConfigStore.autoload or starting[1]
	local dropdown = add(saveSection, "Dropdown", {
		Title = "Saved configs",
		Values = starting,
		Value = selected,
		Callback = function(value)
			selected = value
		end,
	})

	local function refreshList()
		local names = namesList()
		if not selected or not table.find(names, selected) then
			selected = names[1]
		end
		if dropdown then
			pcall(function()
				dropdown:Refresh(names)
				dropdown:Select(selected)
			end)
		end
	end

	add(saveSection, "Button", {
		Title = "Save config",
		Desc = "Stores every toggle and slider under the name above",
		Icon = "save",
		Callback = function()
			local name = (PendingName ~= "" and PendingName) or selected
			if not name or name == "(none saved)" then
				notify("Config", "Type a name first.", 3, "alert-triangle")
				return
			end
			ConfigStore.configs[name] = snapshot()
			saveStore()
			selected = name
			refreshList()
			notify("Config", "Saved \"" .. name .. "\".", 4, "save")
		end,
	})

	add(saveSection, "Button", {
		Title = "Load config",
		Desc = "Applies the selected config",
		Icon = "download",
		Callback = function()
			local data = ConfigStore.configs[selected]
			if not data then
				notify("Config", "No config selected.", 3, "alert-triangle")
				return
			end
			applyConfig(data)
			notify("Config", "Loaded \"" .. selected .. "\".", 4, "download")
		end,
	})

	add(saveSection, "Button", {
		Title = "Delete config",
		Icon = "trash-2",
		Callback = function()
			if not ConfigStore.configs[selected] then
				return
			end
			ConfigStore.configs[selected] = nil
			if ConfigStore.autoload == selected then
				ConfigStore.autoload = nil
			end
			saveStore()
			refreshList()
			notify("Config", "Deleted \"" .. selected .. "\".", 3, "trash-2")
		end,
	})

	local autoSection = section(configTab, "Auto load")

	add(autoSection, "Toggle", {
		Title = "Auto load this config",
		Desc = "Applied automatically when the script is executed",
		Value = ConfigStore.autoload ~= nil,
		Callback = function(enabled)
			if enabled then
				if not selected or selected == "(none saved)" then
					notify("Config", "Save a config first.", 3, "alert-triangle")
					return
				end
				ConfigStore.autoload = selected
			else
				ConfigStore.autoload = nil
			end
			saveStore()
			notify(
				"Config",
				enabled and ("Auto load set to \"" .. tostring(selected) .. "\".") or "Auto load disabled.",
				4,
				"save"
			)
		end,
	})

	add(autoSection, "Paragraph", {
		Title = "Storage",
		Desc = fileApi() and "Saved to CAPZHub/configs.json" or "File API unavailable: configs last for this session only.",
	})
end

----------------------------------------------------------------
-- Server tab
----------------------------------------------------------------
local serverTab = add(Window, "Tab", { Title = "Server", Icon = "server" })
if serverTab then
	local info = section(serverTab, "This server")

	local function placeName()
		local ok, product = pcall(function()
			return game:GetService("MarketplaceService"):GetProductInfo(game.PlaceId)
		end)
		return ok and product and product.Name or "Unknown"
	end

	add(info, "Paragraph", {
		Title = "Connection",
		Desc = string.format(
			"%d players online · JobId %s",
			#Players:GetPlayers(),
			game.JobId ~= "" and string.sub(game.JobId, 1, 8) or "studio"
		),
	})

	add(info, "Button", {
		Title = "Copy JobId",
		Desc = "Share or save this server's id",
		Icon = "clipboard",
		Callback = function()
			if setclipboard then
				setclipboard(game.JobId)
			end
			notify("Server", "JobId copied to clipboard.", 3, "clipboard")
		end,
	})

	add(info, "Button", {
		Title = "Server info",
		Icon = "info",
		Callback = function()
			notify(
				"Server",
				("%s · PlaceId %d · version %d · %d players"):format(placeName(), game.PlaceId, game.PlaceVersion, #Players:GetPlayers()),
				6,
				"info"
			)
		end,
	})

	local travel = section(serverTab, "Travel")

	add(travel, "Button", {
		Title = "Rejoin this server",
		Desc = "Back into the same server",
		Icon = "refresh-cw",
		Callback = function()
			local ok = pcall(function()
				TeleportService:TeleportToPlaceInstance(game.PlaceId, game.JobId, LocalPlayer)
			end)
			notify("Server", ok and "Rejoining…" or "Rejoin failed.", 3, ok and "refresh-cw" or "alert-triangle")
		end,
	})

	add(travel, "Button", {
		Title = "Server hop",
		Desc = "Jump to another public server",
		Icon = "shuffle",
		Callback = function()
			task.spawn(function()
				local ok, body = pcall(function()
					return game:HttpGet(
						"https://games.roblox.com/v1/games/" .. tostring(game.PlaceId) .. "/servers/Public?sortOrder=Asc&limit=100"
					)
				end)
				if not ok or not body then
					notify("Server", "Hop failed: request blocked.", 4, "alert-triangle")
					return
				end

				local decoded
				pcall(function()
					decoded = HttpService:JSONDecode(body)
				end)
				local data = decoded and decoded.data
				if not data then
					notify("Server", "Hop failed: bad response.", 4, "alert-triangle")
					return
				end

				local choices = {}
				for _, server in ipairs(data) do
					if server.id ~= game.JobId and (server.playing or 0) < (server.maxPlayers or 0) then
						table.insert(choices, server)
					end
				end

				if #choices == 0 then
					notify("Server", "No open servers found.", 4, "alert-triangle")
					return
				end

				local pick = choices[math.random(1, #choices)]
				notify("Server", "Hopping to " .. string.sub(pick.id, 1, 8) .. "…", 4, "shuffle")
				pcall(function()
					TeleportService:TeleportToPlaceInstance(game.PlaceId, pick.id, LocalPlayer)
				end)
			end)
		end,
	})

	local people = section(serverTab, "Players")
	local spectateTarget = nil

	local function otherNames()
		local names = {}
		for _, player in ipairs(Players:GetPlayers()) do
			if player ~= LocalPlayer then
				table.insert(names, player.Name)
			end
		end
		table.sort(names)
		if #names == 0 then
			table.insert(names, "(nobody else here)")
		end
		return names
	end

	local starting = otherNames()
	local list = add(people, "Dropdown", {
		Title = "Player",
		Values = starting,
		Value = starting[1],
		SearchBarEnabled = true,
		Callback = function(value)
			spectateTarget = value ~= "(nobody else here)" and value or nil
		end,
	})

	local function refreshList()
		local names = otherNames()
		if not spectateTarget or not table.find(names, spectateTarget) then
			spectateTarget = names[1] ~= "(nobody else here)" and names[1] or nil
		end
		if list then
			pcall(function()
				list:Refresh(names)
				list:Select(spectateTarget or names[1])
			end)
		end
	end

	Players.PlayerAdded:Connect(function()
		task.wait(1)
		refreshList()
	end)
	Players.PlayerRemoving:Connect(function()
		task.wait()
		refreshList()
	end)

	add(people, "Button", {
		Title = "Spectate player",
		Desc = "Attach the camera to them",
		Icon = "eye",
		Callback = function()
			local player = spectateTarget and Players:FindFirstChild(spectateTarget)
			local humanoid = player and player.Character and player.Character:FindFirstChildOfClass("Humanoid")
			if not humanoid then
				notify("Server", "That player has no character.", 3, "alert-triangle")
				return
			end
			local camera = Workspace.CurrentCamera
			camera.CameraSubject = humanoid
			camera.CameraType = Enum.CameraType.Custom
			notify("Server", "Spectating " .. player.Name, 3, "eye")
		end,
	})

	add(people, "Button", {
		Title = "Teleport to player",
		Desc = "Moves your character next to them",
		Icon = "map-pin",
		Callback = function()
			local player = spectateTarget and Players:FindFirstChild(spectateTarget)
			local root = player and player.Character and (player.Character:FindFirstChild("HumanoidRootPart") or player.Character:FindFirstChild("Torso"))
			local ownRoot = LocalPlayer.Character and (LocalPlayer.Character:FindFirstChild("HumanoidRootPart") or LocalPlayer.Character:FindFirstChild("Torso"))
			if not (root and ownRoot) then
				notify("Server", "Character not ready.", 3, "alert-triangle")
				return
			end
			ownRoot.CFrame = root.CFrame * CFrame.new(0, 0, 3)
			notify("Server", "Teleported to " .. player.Name, 3, "map-pin")
		end,
	})

	local utility = section(serverTab, "Utility")

	add(utility, "Toggle", {
		Title = "Anti AFK",
		Desc = "Stops the 20 minute kick",
		Value = false,
		Callback = function(enabled)
			if enabled then
				if not UtilityState.antiAfk then
					UtilityState.antiAfk = LocalPlayer.Idled:Connect(function()
						local vu = game:GetService("VirtualUser")
						vu:CaptureController()
						vu:ClickButton2(Vector2.new(0, 0))
					end)
				end
			elseif UtilityState.antiAfk then
				UtilityState.antiAfk:Disconnect()
				UtilityState.antiAfk = nil
			end
		end,
	})
end

----------------------------------------------------------------
-- Settings tab
----------------------------------------------------------------
local settingsTab = add(Window, "Tab", { Title = "Settings", Icon = "settings" })
if settingsTab then
	local ui = section(settingsTab, "Menu")

	add(ui, "Keybind", {
		Title = "Toggle key",
		Desc = "Key that opens this menu",
		Value = "RightShift",
		Callback = function(key)
			local keyName = typeof(key) == "EnumItem" and key.Name or tostring(key)
			local ok = pcall(function()
				Window:SetToggleKey(Enum.KeyCode[keyName])
			end)
			if not ok then
				notify("Settings", "Invalid key: " .. keyName, 3, "alert-triangle")
			end
		end,
	})

	add(ui, "Button", {
		Title = "Reinstall silent aim hook",
		Icon = "refresh-cw",
		Callback = function()
			SilentState.hooked = false
			local ok = installSilentAim()
			notify("Silent aim", ok and "Hook reinstalled." or ("Hook failed: " .. tostring(SilentState.error)), 4, "refresh-cw")
		end,
	})

	add(ui, "Slider", {
		Title = "UI scale",
		Step = 0.05,
		Value = { Min = 0.6, Max = 1.6, Default = 1 },
		Callback = function(value)
			pcall(function()
				Window:SetUIScale(value)
			end)
		end,
	})

	add(ui, "Dropdown", {
		Title = "Theme",
		Values = { "Dark", "Light" },
		Value = "Dark",
		Callback = function(value)
			local ok = pcall(function()
				WindUI:SetTheme(value)
			end)
			if not ok then
				notify("Settings", "Theme unavailable: " .. tostring(value), 3, "alert-triangle")
			end
		end,
	})

	add(ui, "Toggle", {
		Title = "Show minimised island",
		Desc = "FPS/ping pill while the menu is hidden",
		Value = true,
		Callback = function(enabled)
			Config.ShowIsland = enabled
		end,
	})

	add(ui, "Button", {
		Title = "Test notification",
		Icon = "bell",
		Callback = function()
			notify("CAPZ", "Notifications are working.", 4, "bell")
		end,
	})

	add(ui, "Button", {
		Title = "Reset defaults",
		Desc = "Aimbot and silent aim back to stock",
		Icon = "rotate-ccw",
		Callback = function()
			Config.Aimbot.Enabled = false
			Config.Aimbot.Fov = 220
			Config.Aimbot.Smoothness = 5
			Config.Aimbot.Distance = 1200
			Config.Aimbot.Hitbox = "Head"
			Config.Aimbot.Height = 100
			Config.Aimbot.Track = true
			Config.Aimbot.Activation = "Always"
			Config.Silent.Enabled = false
			Config.Silent.Fov = 260
			Config.Silent.Distance = 1500
			Config.Silent.Hitbox = "Head"
			Config.Silent.Height = 100
			Config.Silent.Activation = "Always"
			Config.ShowIsland = true
			AimbotState.locked = nil
			notify("Settings", "Defaults restored.", 4, "rotate-ccw")
		end,
	})

	local debugSection = section(settingsTab, "Debug")

	add(debugSection, "Button", {
		Title = "Show target info",
		Icon = "info",
		Callback = function()
			local target = findTarget(Config.Aimbot.Enabled and Config.Aimbot or Config.Silent)
			if target then
				notify(
					"Target",
					("%s · %s · %.0f studs · %.0fpx from center")
						:format(target.Player.Name, target.Part.Name, target.Distance, target.Score),
					5,
					"crosshair"
				)
			else
				notify("Target", "Nobody inside the circle right now.", 4, "alert-triangle")
			end
		end,
	})

	add(debugSection, "Paragraph", {
		Title = "Silent aim hook",
		Desc = "Status is logged to the developer console on first shot.",
	})

	add(settingsTab, "Button", {
		Title = "Unload CAPZ HUB",
		Desc = "Stops the loop and closes the menu",
		Icon = "power",
		Color = Color3.fromRGB(200, 60, 60),
		Callback = function()
			if type(getgenv().__CAPZCleanup) == "function" then
				pcall(getgenv().__CAPZCleanup)
			end
			if UtilityState.antiAfk then
				pcall(function()
					UtilityState.antiAfk:Disconnect()
				end)
				UtilityState.antiAfk = nil
			end
			getgenv().__CAPZCleanup = nil
			getgenv().CAPZ = nil
			warn("[CAPZ] unloaded.")
		end,
	})
end

--------------------------------------------------------------------
-- Minimize island (iPhone style pill)
--------------------------------------------------------------------

local Island = { gui = nil, pill = nil, nextAt = 0 }

local function winduiScreen()
	local ok, gui = pcall(function()
		return CoreGui:FindFirstChild("WindUI")
	end)
	return ok and gui or nil
end

-- Unknown means "still loading", which should not pop the island open.
local function isWindowOpen()
	local gui = winduiScreen()
	if not gui then
		return true
	end
	if gui:IsA("LayerCollector") and not gui.Enabled then
		return false
	end

	-- WindUI hides its own window frame when minimised.
	local win = gui:FindFirstChild("Window")
	local frame = win and win:FindFirstChild("Frame")
	if frame and frame:IsA("GuiObject") then
		return frame.Visible
	end

	for _, descendant in ipairs(gui:GetDescendants()) do
		if descendant:IsA("GuiObject")
			and descendant.Visible
			and descendant.AbsoluteSize.X > 320
			and descendant.AbsoluteSize.Y > 200 then
			return true
		end
	end
	return false
end

local function restoreWindow()
	if pcall(function()
		Window:Open()
	end) then
		return
	end
	if pcall(function()
		Window:Toggle()
	end) then
		return
	end
	pcall(function()
		local vim = game:GetService("VirtualInputManager")
		vim:SendKeyEvent(true, Enum.KeyCode.RightShift, false, game)
		vim:SendKeyEvent(false, Enum.KeyCode.RightShift, false, game)
	end)
end

local function buildIsland()
	local gui = Instance.new("ScreenGui")
	gui.Name = "CAPZIsland"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 250
	gui.Parent = CoreGui

	local pill = Instance.new("Frame")
	pill.Name = "Pill"
	pill.AnchorPoint = Vector2.new(0.5, 0)
	pill.Position = UDim2.new(0.5, 0, 0, 6)
	pill.Size = UDim2.fromOffset(58, 32)
	pill.BackgroundColor3 = Color3.new(0, 0, 0)
	pill.BackgroundTransparency = 1
	pill.BorderSizePixel = 0
	pill.ClipsDescendants = true
	pill.Visible = false
	pill.Parent = gui

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(1, 0)
	corner.Parent = pill

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(48, 48, 52)
	stroke.Thickness = 1
	stroke.Transparency = 1
	stroke.Parent = pill

	local stats = Instance.new("TextLabel")
	stats.Name = "Stats"
	stats.AnchorPoint = Vector2.new(0, 0.5)
	stats.Position = UDim2.new(0, 14, 0.5, 0)
	stats.Size = UDim2.new(0.55, -14, 1, 0)
	stats.BackgroundTransparency = 1
	stats.Font = Enum.Font.GothamMedium
	stats.TextSize = 13
	stats.TextXAlignment = Enum.TextXAlignment.Left
	stats.TextColor3 = Color3.fromRGB(235, 235, 240)
	stats.Text = "-- FPS  ·  -- ms"
	stats.Parent = pill

	-- Face ID style capsule
	local faceId = Instance.new("Frame")
	faceId.Name = "FaceId"
	faceId.AnchorPoint = Vector2.new(0.5, 0.5)
	faceId.Position = UDim2.new(0.74, 0, 0.5, 0)
	faceId.Size = UDim2.fromOffset(24, 7)
	faceId.BackgroundColor3 = Color3.fromRGB(14, 14, 16)
	faceId.BorderSizePixel = 0
	faceId.Parent = pill

	local faceCorner = Instance.new("UICorner")
	faceCorner.CornerRadius = UDim.new(1, 0)
	faceCorner.Parent = faceId

	-- Camera lens
	local lens = Instance.new("Frame")
	lens.Name = "Lens"
	lens.AnchorPoint = Vector2.new(0.5, 0.5)
	lens.Position = UDim2.new(0.91, 0, 0.5, 0)
	lens.Size = UDim2.fromOffset(9, 9)
	lens.BackgroundColor3 = Color3.fromRGB(14, 14, 16)
	lens.BorderSizePixel = 0
	lens.Parent = pill

	local lensCorner = Instance.new("UICorner")
	lensCorner.CornerRadius = UDim.new(1, 0)
	lensCorner.Parent = lens

	local glint = Instance.new("Frame")
	glint.AnchorPoint = Vector2.new(0.5, 0.5)
	glint.Position = UDim2.fromScale(0.42, 0.42)
	glint.Size = UDim2.fromOffset(3, 3)
	glint.BackgroundColor3 = Color3.fromRGB(52, 58, 90)
	glint.BorderSizePixel = 0
	glint.Parent = lens

	local glintCorner = Instance.new("UICorner")
	glintCorner.CornerRadius = UDim.new(1, 0)
	glintCorner.Parent = glint

	local click = Instance.new("TextButton")
	click.Name = "Click"
	click.BackgroundTransparency = 1
	click.Size = UDim2.fromScale(1, 1)
	click.Text = ""
	click.Parent = pill
	click.MouseButton1Click:Connect(restoreWindow)

	Island.gui = gui
	Island.pill = pill
	Island.stroke = stroke
	Island.label = stats
	return pill
end

local function showIsland()
	if not Island.pill or Island.pill.Visible then
		return
	end
	local pill = Island.pill
	pill.Visible = true
	pill.Size = UDim2.fromOffset(58, 32)
	pill.BackgroundTransparency = 0.35
	Island.stroke.Transparency = 1

	TweenService:Create(pill, TweenInfo.new(0.45, Enum.EasingStyle.Back, Enum.EasingDirection.Out), {
		Size = UDim2.fromOffset(212, 34),
		BackgroundTransparency = 0,
	}):Play()
	TweenService:Create(Island.stroke, TweenInfo.new(0.45, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Transparency = 0,
	}):Play()
end

local function hideIsland()
	if not Island.pill or not Island.pill.Visible then
		return
	end
	local pill = Island.pill
	local tween = TweenService:Create(pill, TweenInfo.new(0.28, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
		Size = UDim2.fromOffset(58, 32),
		BackgroundTransparency = 1,
	})
	tween.Completed:Connect(function()
		pill.Visible = false
	end)
	tween:Play()
	TweenService:Create(Island.stroke, TweenInfo.new(0.2), { Transparency = 1 }):Play()
end

buildIsland()

FrameHooks.island = function(now)
	if now < Island.nextAt then
		return
	end
	Island.nextAt = now + 0.15

	if Island.label then
		Island.label.Text = ("%d FPS  ·  %d ms"):format(Perf.fps, Perf.ping)
	end

	if not Config.ShowIsland then
		hideIsland()
		return
	end

	if isWindowOpen() then
		hideIsland()
	else
		showIsland()
	end
end

bindLoop()
installSilentAim()

notify("CAPZ HUB loaded", "RightShift toggles the menu.", 6, "crosshair")

-- Small surface used by the live test harness.
getgenv().__CAPZCleanup = function()
	pcall(function()
		RunService:UnbindFromRenderStep("CAPZLoop")
	end)
	if AimbotState.renderConn then
		pcall(function()
			AimbotState.renderConn:Disconnect()
		end)
		AimbotState.renderConn = nil
	end
	AimbotState.bound = false
	pcall(clearEsp)
	for _, circle in pairs(Circles) do
		pcall(function()
			circle.frame:Destroy()
		end)
	end
	table.clear(Circles)
	if CircleGui then
		pcall(function()
			CircleGui:Destroy()
		end)
		CircleGui = nil
	end
	if Island.gui then
		pcall(function()
			Island.gui:Destroy()
		end)
	end
	pcall(function()
		Window:Destroy()
	end)
end

getgenv().CAPZ = {
	Config = Config,
	State = SilentState,
	Window = Window,
	Island = Island,
	SetEsp = setEsp,
	FindTarget = findTarget,
	LockedPlayer = function()
		return AimbotState.locked
	end,
	SilentTarget = function()
		return SilentCache.target
	end,
	IsHooked = function()
		return SilentState.hooked
	end,
	ActiveHook = function()
		return SilentState.error
	end,
	Redirects = function()
		return SilentState.redirects
	end,
}

return true
