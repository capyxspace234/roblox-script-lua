--!nocheck
-- DEAutoDelivery v9 — toggle UI + guarded teleport + independent anti-AFK
-- Anti-AFK ported from twvl/Anti-AFK (dx9bloob): presses + releases Space every
-- 1 second, and disables the game's Idled handlers.
-- Requires: getgenv, getconnections (optional), VirtualInputManager

if getgenv().DEAutoDelivery then
    pcall(function() getgenv().DEAutoDelivery.Stop() end)
    pcall(function() getgenv().DEAutoDelivery.DestroyUI() end)
    pcall(function()
        local old = getgenv().DEAutoDelivery
        if old._keyConn then old._keyConn:Disconnect() end
        if old._afkConn then old._afkConn:Disconnect() end
        old.AntiAfkEnabled = false
        old._afkToken = nil
        old._afkThread = nil
    end)
end

local Plrs = game:GetService('Players')
local RunService = game:GetService('RunService')
local CS = game:GetService('CollectionService')
local RS = game:GetService('ReplicatedStorage')
local VIM = game:GetService('VirtualInputManager')
local VU = game:GetService('VirtualUser')
local UIS = game:GetService('UserInputService')
local TS = game:GetService('TweenService')

local plr = Plrs.LocalPlayer
local Env = (getgenv and getgenv()) or _G
local CLEANUP_KEY = '__DEAutoDeliveryCleanup'
local delivery = require(RS.Modules.Client.Jobs.Tasks.DeliveryJobTask)
local deliveryUtil = require(RS.Modules.Shared.Jobs.Delivery.DeliveryUtil)
local vehicles = require(RS.Modules.Client.Vehicles.VehicleController)
local vehicleUtil = require(RS.Modules.Shared.Vehicles.VehicleUtil)
local towablesUtil = require(RS.Modules.Shared.Towables.TowablesUtil)
local towables = require(RS.Modules.Client.Towables.TowablesController)
local towablesData = require(RS.Modules.Shared.DataManager.Data.TowablesData)
local vehicleData = require(RS.Modules.Shared.DataManager.Data.VehicleData)
local tpGuard = require(RS.Modules.Client.Exploit.VehicleTeleportDetectionController)

local DE = {
    Enabled = false,
    AntiAfkEnabled = true,
    _conns = {},
    _loopRunning = false,
    _hover = nil, _hoverPart = nil,
    _carId = nil, _trailerId = nil, _checked = false,
    _spawnAt = nil, _trailerAt = nil, _retryAt = nil,
    _curTarget = nil, _curLoc = nil, _curPhase = nil,
    _lastTick = nil, _lastFire = nil, _progressAt = nil,
    _lastTp = nil, _lastChar = nil, _lastState = nil,
    _dropReadyAt = nil, _trailerHover = nil, _trailerHoverPart = nil,
    _afkThread = nil, _afkToken = nil, _afkConn = nil, _keyConn = nil,
    _ui = {},
    _theme = { accent = Color3.fromRGB(34, 120, 70), glass = false },
}
getgenv().DEAutoDelivery = DE

-- ============================================================
-- Helpers
-- ============================================================
local function clearHover()
    if DE._hover then DE._hover:Destroy() end
    DE._hover, DE._hoverPart = nil, nil
    if DE._trailerHover then DE._trailerHover:Destroy() end
    DE._trailerHover, DE._trailerHoverPart = nil, nil
end

local function resetRoute()
    DE._curTarget, DE._curLoc, DE._curPhase = nil, nil, nil
    DE._lastTick, DE._lastFire, DE._progressAt = nil, nil, nil
    DE._lastTp, DE._lastState = nil, nil
    DE._dropReadyAt = nil
end

local function resetAll()
    resetRoute(); clearHover()
    DE._spawnAt, DE._trailerAt, DE._retryAt = nil, nil, nil
    DE._dropReadyAt = nil
end

local function getLoc(pos, skipLast, towing)
    local loc, dist
    for _, v in ipairs(CS:GetTagged('DeliveryLocation')) do
        if v:IsA('BasePart') and v.Parent
            and (towing == nil or deliveryUtil.IsLocationAllowedForTrailer(v, towing)) then
            if not skipLast or not deliveryUtil.IsLastDeliveryLocation(plr, v) then
                local d = (v.Position - pos).Magnitude
                if not dist or d < dist then loc, dist = v, d end
            end
        end
    end
    return loc
end

-- ============================================================
-- Guarded teleport
-- ============================================================
local function guardedTeleport(carModel, weightPart, cf, trailer, offset)
    local chassis = vehicles.getActiveChassisController()
    if chassis then chassis.Teleporting = true end

    task.defer(function()
        if chassis then chassis.Teleporting = false end
    end)

    tpGuard.AuthorizeNextTeleport()
    carModel.PrimaryPart = weightPart
    carModel:SetPrimaryPartCFrame(cf)
    if trailer and trailer.Parent then trailer:PivotTo(cf * offset) end

    -- Anchor only the trailer during settle so gravity can't pull it into the
    -- ground; the car stays unanchored so delivery interactions keep working.
    -- Restore collisions after the hold.
    local anchoredParts = {}
    local collParts = {}
    for _, model in ipairs({carModel, trailer}) do
        if model then
            for _, v in ipairs(model:GetDescendants()) do
                if v:IsA('BasePart') then
                    v.AssemblyLinearVelocity = Vector3.zero
                    v.AssemblyAngularVelocity = Vector3.zero
                    if model == trailer and not v.Anchored then
                        v.Anchored = true
                        table.insert(anchoredParts, v)
                    end
                    if v.CanCollide then
                        v.CanCollide = false
                        table.insert(collParts, v)
                    end
                end
            end
        end
    end
    weightPart.Anchored = false
    task.delay(2, function()
        for _, v in ipairs(anchoredParts) do
            pcall(function() v.Anchored = false end)
        end
        for _, v in ipairs(collParts) do
            pcall(function() v.CanCollide = true end)
        end
    end)
    return true
end

local function tp(cf)
    local char = plr.Character
    if not char then return false end
    local car = vehicleUtil.getPlayerData(plr)

    if car and car.Model and car.WeightPart then
        if not car.Model.Parent or not car.WeightPart.Parent then return false end
        local trailer = towablesUtil.GetAttachedTrailerFromVehicle(car.Model)
        local offset = trailer and car.WeightPart.CFrame:ToObjectSpace(trailer:GetPivot())
        local hum = char:FindFirstChildOfClass('Humanoid')
        if hum and hum.SeatPart then cf = cf * hum.SeatPart.CFrame:ToObjectSpace(car.WeightPart.CFrame) end

        if not guardedTeleport(car.Model, car.WeightPart, cf, trailer, offset) then return false end

        clearHover()
        DE._hover = Instance.new('BodyVelocity')
        DE._hover.MaxForce = Vector3.new(1e9, 1e9, 1e9)
        DE._hover.Velocity = Vector3.zero
        DE._hover.Parent = car.WeightPart
        DE._hoverPart = car.WeightPart
        -- Hold the trailer in place too so it doesn't settle into the ground.
        local _tr = towablesUtil.GetAttachedTrailerFromVehicle(car.Model)
        if _tr and _tr.Parent then
            local _tp = _tr.PrimaryPart or _tr:FindFirstChildWhichIsA('BasePart')
            if _tp then
                DE._trailerHover = Instance.new('BodyVelocity')
                DE._trailerHover.MaxForce = Vector3.new(1e9, 1e9, 1e9)
                DE._trailerHover.Velocity = Vector3.zero
                DE._trailerHover.Parent = _tp
                DE._trailerHoverPart = _tp
            end
        end
    else
        local hum = char:FindFirstChildOfClass('Humanoid')
        if hum and hum.SeatPart then return false end
        char:PivotTo(cf)
        local hrp = char:FindFirstChild('HumanoidRootPart')
        if hrp then
            clearHover()
            DE._hover = Instance.new('BodyVelocity')
            DE._hover.MaxForce = Vector3.new(1e9, 1e9, 1e9)
            DE._hover.Velocity = Vector3.zero
            DE._hover.Parent = hrp
            DE._hoverPart = hrp
            hrp.AssemblyLinearVelocity = Vector3.zero
            hrp.AssemblyAngularVelocity = Vector3.zero
        end
    end
    return true
end

-- ============================================================
-- Vehicle setup
-- ============================================================
local function setupVehicle(hum, state)
    -- If the player is already driving a vehicle, adopt it (no auto-spawn).
    local car = vehicleUtil.getPlayerData(plr)
    if car and car.Model and car.Model.Parent and car.WeightPart and car.WeightPart.Parent
        and hum and hum.SeatPart and hum.SeatPart:IsDescendantOf(car.Model) then
        return true
    end

    -- Otherwise fall back to v3 auto-spawn logic.
    if not DE._checked then
        local owned = vehicleData.GetOwnedVehicleIds(plr, true)
        local capacity = 0
        for id, v in pairs(towablesUtil.GetEnabledTowables()) do
            if v.ChassisType == 'Generic' and (v.CargoCapacity or 0) > capacity
                and towablesData.IsTowableUnlocked(plr, id) then
                for _, vehicleId in ipairs(owned) do
                    if towablesUtil.CanVehicleTowTowable(vehicleId, id, plr) then
                        DE._carId, DE._trailerId, capacity = vehicleId, id, v.CargoCapacity
                        break
                    end
                end
            end
        end
        DE._checked = true
    end

    if not DE._carId then
        if hum.SeatPart then
            clearHover(); hum.Sit = false; hum.Jump = true
            return false
        end
        return true
    end

    local model = vehicleUtil.GetPlayerSpawnedVehicle(plr)
    local carType = model and model:FindFirstChild('CarType')

    if not carType or carType.Value ~= DE._carId then
        if state and ((state.ItemsCarried or 0) > 0 or state.IsDropping) then return false end
        if not DE._spawnAt or tick() - DE._spawnAt > 10 then
            clearHover(); DE._spawnAt, DE._trailerAt = tick(), nil
            RS.Remotes.VehicleEvent:FireServer('Spawn', DE._carId)
        end
        return false
    end

    car = vehicleUtil.getPlayerData(plr)
    if not car or car.Model ~= model then
        clearHover()
        local seat = model:FindFirstChild('VehicleSeat')
        if seat and not seat.Occupant then seat:Sit(hum) end
        return false
    end

    local trailer = towablesUtil.GetAttachedTrailerFromVehicle(model)
    if not trailer or trailer:GetAttribute('TowableId') ~= DE._trailerId then
        if state and ((state.ItemsCarried or 0) > 0 or state.IsDropping) then return false end
        if not DE._trailerAt or tick() - DE._trailerAt > 10 then
            clearHover(); DE._trailerAt = tick()
            local ok, err = towables.AttemptToSpawnTowable(DE._trailerId)
            if not ok then warn('[DE] ' .. tostring(err)) end
        end
        return false
    end
    return true
end

-- ============================================================
-- Step
-- ============================================================
local function step()
    local char = plr.Character
    local hrp = char and char:FindFirstChild('HumanoidRootPart')
    local hum = char and char:FindFirstChildOfClass('Humanoid')

    if char ~= DE._lastChar then
        clearHover(); resetRoute()
        DE._lastChar = char
        DE._spawnAt, DE._trailerAt, DE._retryAt = nil, nil, nil
    end

    if not (hrp and hum and hum.Health > 0) then return end
    if DE._retryAt and tick() < DE._retryAt then return end
    DE._retryAt = nil

    local state = delivery.GetCurrentDeliveryState()
    if not setupVehicle(hum, state) then return end

    if plr:GetAttribute('JobId') ~= 'Delivery' then
        RS.Remotes.RequestStartJobSession:FireServer('Delivery', 'deliveryHub', 'HighRisk')
        clearHover(); resetRoute()
        task.wait(0.5)
        return
    end

    local target, phase
    local remaining = state and state.ExpirationTime and state.ExpirationTime - workspace:GetServerTimeNow()

    local newRoute = state and (not DE._lastState
        or state.PickupPosition ~= DE._lastState.PickupPosition
        or state.DestinationPosition ~= DE._lastState.DestinationPosition
        or state.DeliveryStartTime ~= DE._lastState.DeliveryStartTime)

    if newRoute then
        DE._curTarget, DE._curLoc, DE._curPhase, DE._lastFire = nil, nil, nil, nil
        DE._dropReadyAt = nil
    end

    if not DE._progressAt or newRoute or (state == nil) ~= (DE._lastState == nil)
        or (state and DE._lastState and (state.ItemsCarried ~= DE._lastState.ItemsCarried
            or state.PackagesRemainingAtPickup ~= DE._lastState.PackagesRemainingAtPickup
            or state.IsPlanned ~= DE._lastState.IsPlanned)) then
        DE._progressAt = tick()
    end

    DE._lastState = state

    if state then
        DE._lastTick = nil
        local carried = state.ItemsCarried or 0
        local cap = state.MaxCapacity or carried
        local full = carried >= cap
        local noMore = state.PackagesRemainingAtPickup == 0

        if state.IsDropping or DE._curPhase == 'drop'
            or (carried > 0 and (full or noMore or (remaining and remaining <= 5))) then
            phase = 'drop'; target = state.DestinationPosition
        else
            phase = 'pickup'; target = state.PickupPosition
        end
    else
        DE._lastTick = DE._lastTick or tick()
        if tick() - DE._lastTick > 0.25 then
            local car = vehicleUtil.getPlayerData(plr)
            local towing = car and towablesUtil.GetAttachedTrailerFromVehicle(car.Model) ~= nil or false
            local loc = getLoc(hrp.Position, true, towing)
            phase = 'new'; target = loc and loc.Position
        end
    end

    if not target then return end

    local offsetY = 8
    local _car = vehicleUtil.getPlayerData(plr)
    if _car and _car.Model and _car.Model.Parent then
        local h = _car.Model:GetExtentsSize().Y
        local trailer = towablesUtil.GetAttachedTrailerFromVehicle(_car.Model)
        if trailer and trailer.Parent then
            h = math.max(h, trailer:GetExtentsSize().Y)
        end
        offsetY = math.clamp(h / 2 + 2, 4, 9)
    end
    local pos = target + Vector3.new(0, offsetY, 0)
    local part = hum.SeatPart or hrp

    -- 3s delay after pickup before teleporting to the destination, so the
    -- server registers travel time instead of awarding $0 for instant delivery.
    if phase == 'drop' and DE._curPhase ~= 'drop' then
        if not DE._dropReadyAt then DE._dropReadyAt = tick() + 3 end
        if tick() < DE._dropReadyAt then return end
    end
    if phase ~= 'drop' then DE._dropReadyAt = nil end

    if target ~= DE._curTarget or phase ~= DE._curPhase
        or ((part.Position - pos).Magnitude > deliveryUtil.GetPickupRadius() / 2
            and tick() - (DE._lastTp or 0) > 2) then
        if DE._curLoc then RS.Remotes.DeliveryLocationLeft:FireServer(DE._curLoc) end
        if not tp(CFrame.new(pos)) then return end
        DE._curTarget, DE._curPhase, DE._lastTp = target, phase, tick()
        DE._curLoc, DE._lastFire = nil, nil
    end

    if tick() - (DE._lastTp or 0) < 0.5 then return end

    local loc = getLoc(target)
    if not (loc and (loc.Position - target).Magnitude < 1
        and (part.Position - loc.Position).Magnitude <= deliveryUtil.GetPickupRadius()) then
        return
    end

    if loc ~= DE._curLoc then DE._progressAt = tick() end

    local timeout = math.max(10, deliveryUtil.GetItemCollectTime(plr) * 3)
    if phase == 'drop' and remaining then timeout = math.min(timeout, math.max(2, remaining / 2)) end

    if loc == DE._curLoc and tick() - DE._progressAt > timeout then
        RS.Remotes.DeliveryLocationLeft:FireServer(loc)
        if not tp(CFrame.new(target + Vector3.new(deliveryUtil.GetPickupRadius() + 8, offsetY, 0))) then return end
        DE._curTarget, DE._curLoc, DE._lastFire = nil, nil, nil
        DE._progressAt, DE._retryAt = tick(), tick() + 0.5
        return
    end

    local busy = state and ((phase == 'drop' and state.IsDropping) or (phase ~= 'drop' and state.IsCollecting))
    -- Delay the drop interaction so the server registers travel time instead of
    -- awarding $0 for an impossibly fast teleport delivery.
    local canInteract = true
    if phase == 'drop' and (tick() - (DE._lastTp or 0)) < 4 then
        canInteract = false
    end
    if canInteract and (loc ~= DE._curLoc or (not busy and tick() - (DE._lastFire or 0) > 2)) then
        RS.Remotes.DeliveryLocationInteracted:FireServer(loc)
        DE._curLoc, DE._lastFire = loc, tick()
    end
end

local function onHeartbeat()
    local char = plr.Character
    local hrp = char and char:FindFirstChild('HumanoidRootPart')
    local hum = char and char:FindFirstChildOfClass('Humanoid')

    if DE._hoverPart and (not DE._hoverPart.Parent or not hrp
        or plr:GetAttribute('JobId') ~= 'Delivery'
        or (DE._hoverPart ~= hrp and (not hum or not hum.SeatPart))) then
        clearHover()
    end

    if hrp then hrp.Anchored = false end
    if hum and DE._hover and DE._hover.Parent == hrp then
        hum:ChangeState(Enum.HumanoidStateType.Freefall)
    end
end

-- ============================================================
-- Anti-AFK (independent, self-cadenced)
-- ============================================================
-- Robust anti-AFK: disable the game's Idled handlers AND proactively
-- simulate real user input every ~1s so the server-side idle timer never
-- accumulates (Roblox kicks after ~20 min of no input). Uses multiple
-- input methods so it works across executors; real key events (VIM) are
-- preferred because synthetic clicks may not reset the idle timer.
local AFK_PULSE_INTERVAL = 1
local AFK_KEY = Enum.KeyCode.Space

local function disableIdledHandlers()
    if getconnections then
        pcall(function()
            for _, c in ipairs(getconnections(plr.Idled)) do
                pcall(function() c:Disable() end)
            end
        end)
    end
end

local function afkPulse()
    disableIdledHandlers()
    -- Method 1: OS-level key press (OpiumwareMac) - counts as real input
    pcall(function()
        if keypress then keypress(32) end
        task.wait(0.05)
        if keyrelease then keyrelease(32) end
    end)
    -- Method 2: key tap helper (press+release in one call)
    pcall(function()
        if keytap then keytap(32) end
    end)
    -- Method 3: VIM key event (counts on most executors)
    pcall(function()
        VIM:SendKeyEvent(true, AFK_KEY, false, game)
        VIM:SendKeyEvent(false, AFK_KEY, false, game)
    end)
    -- Method 4: mouse movement (real cursor move)
    pcall(function()
        if mousemoverel then mousemoverel(1, 0) end
    end)
    -- Method 5: VirtualUser click (fallback)
    pcall(function()
        VU:CaptureController()
        VU:ClickButton2(Vector2.zero)
    end)
    -- Method 6: humanoid jump nudge
    pcall(function()
        local char = plr.Character
        local hum = char and char:FindFirstChildOfClass('Humanoid')
        if hum then hum.Jump = true end
    end)
end

local function startAntiAfk()
    DE.AntiAfkEnabled = true
    disableIdledHandlers()

    -- Already pulsing? just make sure the listener exists.
    if DE._afkThread and coroutine.status(DE._afkThread) ~= 'dead' and DE._afkToken then
        if not DE._afkConn then
            DE._afkConn = plr.Idled:Connect(afkPulse)
        end
        return
    end

    if DE._afkConn then pcall(function() DE._afkConn:Disconnect() end) end
    DE._afkConn = plr.Idled:Connect(afkPulse)

    -- NOTE: task.spawn runs the function immediately, so the loop must not
    -- test DE._afkThread (assigned only after spawn returns). Token created
    -- before spawning is the cancel handle.
    local token = {}
    DE._afkToken = token
    DE._afkThread = task.spawn(function()
        local lastBurst = tick() - 19 * 60  -- fire a full burst on first iteration
        while DE._afkToken == token and DE.AntiAfkEnabled do
            -- Safety net: tiny mouse nudge every second (harmless, keeps the
            -- platform idle timer from ever reaching 20 min).
            pcall(function()
                if mousemoverel then mousemoverel(1, 0) end
            end)
            -- Requested: a full anti-AFK burst every 19 min for safety margin.
            if tick() - lastBurst >= 19 * 60 then
                afkPulse()
                lastBurst = tick()
            end
            task.wait(AFK_PULSE_INTERVAL)
        end
        if DE._afkToken == token then
            DE._afkToken = nil
            DE._afkThread = nil
        end
    end)
end

local function stopAntiAfk()
    DE.AntiAfkEnabled = false
    DE._afkToken = nil
    DE._afkThread = nil
    if DE._afkConn then pcall(function() DE._afkConn:Disconnect() end) end
    DE._afkConn = nil
end

function DE.ToggleAntiAfk()
    if DE.AntiAfkEnabled then stopAntiAfk() else startAntiAfk() end
    return DE.AntiAfkEnabled
end


-- ============================================================
-- Money (from live HUD)
-- ============================================================
local _moneyNode = nil
local function findMoneyNode()
    if _moneyNode and _moneyNode.Parent then return _moneyNode end
    local pg = plr:FindFirstChild('PlayerGui')
    if not pg then return nil end
    local hud = pg:FindFirstChild('HUD')
    if not hud then return nil end
    for _, path in ipairs({
        'HUD.MainHUD.SideHUD.BL-Row3.Money_KEYSOLE.Holder.Money',
        'HUD.MainHUD.SideHUD.BL-Row3.Money_MOBILE.Holder.Money',
    }) do
        local node = hud
        for seg in string.gmatch(path, '[^.]+') do
            node = node and node:FindFirstChild(seg)
        end
        if node and node:IsA('TextLabel') then _moneyNode = node; return node end
    end
    for _, d in ipairs(hud:GetDescendants()) do
        if d:IsA('TextLabel') and d.Name == 'Money' then
            _moneyNode = d; return d
        end
    end
    return nil
end

local function getMoney()
    local node = findMoneyNode()
    if node then
        local txt = (node.Text or ''):gsub('[^%d]', '')
        local n = tonumber(txt)
        if n then return n end
    end
    local candidates = { 'Money', 'Cash', 'Coins', 'Credits', 'Dollars' }
    local ls = plr:FindFirstChild('leaderstats')
    if ls then
        for _, name in ipairs(candidates) do
            local v = ls:FindFirstChild(name)
            if v and (v:IsA('IntValue') or v:IsA('NumberValue')) then return v.Value end
        end
    end
    for _, name in ipairs(candidates) do
        local a = plr:GetAttribute(name)
        if type(a) == 'number' then return a end
    end
    return nil
end

-- ============================================================
-- UI
-- ============================================================
local function mk(class, props, parent)
    local o = Instance.new(class)
    for k, v in pairs(props) do o[k] = v end
    o.Parent = parent
    return o
end

local function buildUI()
    local gui = Instance.new('ScreenGui')
    gui.Name = 'DEAutoDeliveryUI'
    gui.ResetOnSpawn = false
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    gui.IgnoreGuiInset = true
    gui.DisplayOrder = 100
    gui.Parent = plr:WaitForChild('PlayerGui')
    DE._ui.gui = gui

    -- 3D render overlay (big stats when rendering disabled)
    local overlay = Instance.new('Frame')
    overlay.Name = 'RenderOverlay'
    overlay.Size = UDim2.fromScale(1, 1)
    overlay.Position = UDim2.fromScale(0, 0)
    overlay.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
    overlay.BorderSizePixel = 0
    overlay.Visible = false
    overlay.ZIndex = 0
    overlay.Parent = gui
    DE._ui.overlay = overlay

    local overlayTitle = mk('TextLabel', {
        Size = UDim2.new(1, 0, 0, 40),
        Position = UDim2.new(0, 0, 0.06, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.GothamBold,
        TextSize = 28,
        TextColor3 = Color3.fromRGB(255, 255, 255),
        Text = 'DE Auto Delivery',
    }, overlay)
    DE._ui.overlayTitle = overlayTitle

    local function makeBigLabel(yScale, text)
        local l = mk('TextLabel', {
            Size = UDim2.new(1, 0, 0, 30),
            Position = UDim2.new(0, 0, yScale, 0),
            BackgroundTransparency = 1,
            Font = Enum.Font.Code,
            TextSize = 24,
            TextColor3 = Color3.fromRGB(200, 255, 200),
            Text = text,
        }, overlay)
        return l
    end

    local bigLabels = {}
    local bigKeys = { 'money', 'rate', 'timer', 'fps', 'ping', 'players', 'status' }
    local bigY = { 0.14, 0.21, 0.28, 0.35, 0.42, 0.49, 0.56 }
    for i, k in ipairs(bigKeys) do
        bigLabels[k] = makeBigLabel(bigY[i], k .. ': --')
    end
    DE._ui.bigLabels = bigLabels

    -- frame
    local frame = mk('Frame', {
        Name = 'Main',
        Size = UDim2.fromOffset(260, 180),
        Position = UDim2.new(0, 20, 0, 20),
        BackgroundColor3 = Color3.fromRGB(18, 18, 20),
        BorderSizePixel = 0,
        Active = true,
        Draggable = true,
    }, gui)
    DE._ui.frame = frame
    mk('UICorner', { CornerRadius = UDim.new(0, 6) }, frame)
    DE._ui.frameStroke = mk('UIStroke', { Color = Color3.fromRGB(60, 60, 68), Thickness = 1 }, frame)

    local uiScale = Instance.new('UIScale')
    uiScale.Scale = 0.85
    uiScale.Parent = frame
    TS:Create(uiScale, TweenInfo.new(0.25, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Scale = 1 }):Play()

    -- title
    local title = mk('TextLabel', {
        Size = UDim2.new(1, -12, 0, 18),
        Position = UDim2.new(0, 8, 0, 4),
        BackgroundTransparency = 1,
        Font = Enum.Font.Code,
        TextSize = 13,
        TextColor3 = Color3.fromRGB(220, 220, 225),
        TextXAlignment = Enum.TextXAlignment.Left,
        Text = 'DE Auto Delivery  v9',
    }, frame)
    DE._ui.title = title

    local statusDot = mk('Frame', {
        Size = UDim2.fromOffset(8, 8),
        Position = UDim2.new(1, -18, 0, 9),
        BackgroundColor3 = Color3.fromRGB(90, 90, 96),
        BorderSizePixel = 0,
    }, frame)
    mk('UICorner', { CornerRadius = UDim.new(1, 0) }, statusDot)
    DE._ui.dot = statusDot

    -- tab bar
    local tabBar = mk('Frame', {
        Size = UDim2.new(1, -16, 0, 24),
        Position = UDim2.new(0, 8, 0, 26),
        BackgroundTransparency = 1,
    }, frame)
    local tabs = { 'Main', 'Config', 'Keys', 'Theme' }
    local tabBtns = {}
    local panels = {}
    for i, tname in ipairs(tabs) do
        local tb = mk('TextButton', {
            Size = UDim2.new(1/4, -4, 1, 0),
            Position = UDim2.new((i-1)/4, 2, 0, 0),
            BackgroundColor3 = Color3.fromRGB(40, 40, 46),
            BorderSizePixel = 0,
            Font = Enum.Font.Code,
            TextSize = 11,
            TextColor3 = Color3.fromRGB(200, 200, 210),
            Text = tname,
            AutoButtonColor = false,
        }, tabBar)
        mk('UICorner', { CornerRadius = UDim.new(0, 4) }, tb)
        tabBtns[tname] = tb
    end

    local contentY = 54
    local contentH = 126
    for _, tname in ipairs(tabs) do
        local p = mk('Frame', {
            Size = UDim2.new(1, -16, 0, contentH),
            Position = UDim2.new(0, 8, 0, contentY),
            BackgroundTransparency = 1,
            Visible = (tname == 'Main'),
        }, frame)
        panels[tname] = p
    end

    local function showTab(name)
        DE._ui.currentTab = name
        for _, tname in ipairs(tabs) do
            panels[tname].Visible = (tname == name)
            local tb = tabBtns[tname]
            local inactive = Color3.new(DE._theme.accent.R * 0.28, DE._theme.accent.G * 0.28, DE._theme.accent.B * 0.28)
            TS:Create(tb, TweenInfo.new(0.1), { BackgroundColor3 = (tname == name) and DE._theme.accent or inactive }):Play()
        end
    end
    for _, tname in ipairs(tabs) do
        tabBtns[tname].MouseButton1Click:Connect(function() showTab(tname) end)
    end
    showTab('Main')

    -- ============================================================
    -- Main panel
    -- ============================================================
    local main = panels['Main']
    local btn = mk('TextButton', {
        Size = UDim2.new(1, 0, 0, 28),
        Position = UDim2.new(0, 0, 0, 0),
        BackgroundColor3 = Color3.fromRGB(40, 40, 46),
        BorderSizePixel = 0,
        Font = Enum.Font.Code,
        TextSize = 14,
        TextColor3 = Color3.fromRGB(230, 230, 235),
        Text = 'Delivery: OFF',
        AutoButtonColor = false,
    }, main)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, btn)
    mk('UIStroke', { Color = Color3.fromRGB(70, 70, 78), Thickness = 1 }, btn)
    DE._ui.btn = btn

    local afkBtn = mk('TextButton', {
        Size = UDim2.new(1, 0, 0, 24),
        Position = UDim2.new(0, 0, 0, 32),
        BackgroundColor3 = Color3.fromRGB(40, 40, 46),
        BorderSizePixel = 0,
        Font = Enum.Font.Code,
        TextSize = 12,
        TextColor3 = Color3.fromRGB(230, 230, 235),
        Text = 'Anti-AFK: ON',
        AutoButtonColor = false,
    }, main)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, afkBtn)
    mk('UIStroke', { Color = Color3.fromRGB(70, 70, 78), Thickness = 1 }, afkBtn)
    DE._ui.afkBtn = afkBtn

    local renderBtn = mk('TextButton', {
        Size = UDim2.new(0.62, -4, 0, 22),
        Position = UDim2.new(0, 0, 0, 60),
        BackgroundColor3 = Color3.fromRGB(40, 40, 46),
        BorderSizePixel = 0,
        Font = Enum.Font.Code,
        TextSize = 11,
        TextColor3 = Color3.fromRGB(230, 230, 235),
        Text = '3D Render: ON',
        AutoButtonColor = false,
    }, main)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, renderBtn)
    DE._ui.renderBtn = renderBtn

    local colorBtn = mk('TextButton', {
        Size = UDim2.new(0.38, -4, 0, 22),
        Position = UDim2.new(0.62, 4, 0, 60),
        BackgroundColor3 = Color3.fromRGB(20, 20, 24),
        BorderSizePixel = 0,
        Font = Enum.Font.Code,
        TextSize = 11,
        TextColor3 = Color3.fromRGB(230, 230, 235),
        Text = 'Black',
        AutoButtonColor = false,
    }, main)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, colorBtn)
    DE._ui.colorBtn = colorBtn

    local hint = mk('TextLabel', {
        Size = UDim2.new(1, 0, 0, 14),
        Position = UDim2.new(0, 0, 0, 86),
        BackgroundTransparency = 1,
        Font = Enum.Font.Code,
        TextSize = 10,
        TextColor3 = Color3.fromRGB(130, 130, 138),
        TextXAlignment = Enum.TextXAlignment.Left,
        Text = 'RShift = delivery  ·  Insert = minimize',
    }, main)
    DE._ui.hint = hint

    local unloadBtn = mk('TextButton', {
        Size = UDim2.new(1, 0, 0, 20),
        Position = UDim2.new(0, 0, 0, 104),
        BackgroundColor3 = Color3.fromRGB(52, 24, 28),
        BorderSizePixel = 0,
        Font = Enum.Font.Code,
        TextSize = 11,
        TextColor3 = Color3.fromRGB(255, 150, 150),
        Text = 'UNLOAD',
        AutoButtonColor = false,
    }, main)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, unloadBtn)
    DE._ui.unloadBtn = unloadBtn

    local minBtn = mk('TextButton', {
        Name = 'Min',
        AnchorPoint = Vector2.new(1, 0),
        Position = UDim2.new(1, -8, 0, 8),
        Size = UDim2.fromOffset(20, 20),
        BackgroundColor3 = Color3.fromRGB(40, 40, 46),
        BorderSizePixel = 0,
        Text = '–',
        TextColor3 = Color3.fromRGB(200, 200, 210),
        Font = Enum.Font.GothamBold,
        TextSize = 14,
        AutoButtonColor = false,
    }, frame)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, minBtn)
    DE._ui.minBtn = minBtn

    -- ============================================================
    -- Config panel
    -- ============================================================
    local config = panels['Config']
    local function makeToggle(y, label, getter, setter)
        local t = mk('TextButton', {
            Size = UDim2.new(1, 0, 0, 24),
            Position = UDim2.new(0, 0, 0, y),
            BackgroundColor3 = Color3.fromRGB(40, 40, 46),
            BorderSizePixel = 0,
            Font = Enum.Font.Code,
            TextSize = 11,
            TextColor3 = Color3.fromRGB(230, 230, 235),
            Text = label .. ': ' .. (getter() and 'ON' or 'OFF'),
            AutoButtonColor = false,
        }, config)
        mk('UICorner', { CornerRadius = UDim.new(0, 4) }, t)
        t.MouseButton1Click:Connect(function()
            setter(not getter())
            t.Text = label .. ': ' .. (getter() and 'ON' or 'OFF')
            TS:Create(t, TweenInfo.new(0.1), { BackgroundColor3 = getter() and Color3.fromRGB(34,120,70) or Color3.fromRGB(40,40,46) }):Play()
        end)
        return t
    end

    DE._config = DE._config or { streaming = false, quality = true, statsHud = true }
    makeToggle(0, 'Low Streaming Radius', function() return DE._config.streaming end, function(v)
        DE._config.streaming = v
        pcall(function()
            if v then
                workspace.StreamingMinRadius = 64
                workspace.StreamingTargetRadius = 320
            else
                workspace.StreamingMinRadius = 128
                workspace.StreamingTargetRadius = 1050
            end
        end)
    end)
    makeToggle(28, 'Low Quality (Level01)', function() return DE._config.quality end, function(v)
        DE._config.quality = v
        pcall(function()
            settings().Rendering.QualityLevel = v and Enum.QualityLevel.Level01 or Enum.QualityLevel.Automatic
        end)
    end)
    makeToggle(56, 'Stats HUD Visible', function() return DE._config.statsHud end, function(v)
        DE._config.statsHud = v
        if DE._ui.statsHud then DE._ui.statsHud.Visible = v end
    end)

    -- ============================================================
    -- Keys panel
    -- ============================================================
    local keys = panels['Keys']
    DE._keybinds = DE._keybinds or { delivery = Enum.KeyCode.RightShift, minimize = Enum.KeyCode.Insert }
    local keyFeatures = { { 'delivery', 'Delivery Toggle' }, { 'minimize', 'Minimize' } }
    local rebindTarget = nil
    local keyBtns = {}
    for i, kf in ipairs(keyFeatures) do
        local fname, flabel = kf[1], kf[2]
        local kb = mk('TextButton', {
            Size = UDim2.new(1, 0, 0, 24),
            Position = UDim2.new(0, 0, 0, (i-1)*28),
            BackgroundColor3 = Color3.fromRGB(40, 40, 46),
            BorderSizePixel = 0,
            Font = Enum.Font.Code,
            TextSize = 11,
            TextColor3 = Color3.fromRGB(230, 230, 235),
            Text = flabel .. ': ' .. tostring(DE._keybinds[fname].Name),
            AutoButtonColor = false,
        }, keys)
        mk('UICorner', { CornerRadius = UDim.new(0, 4) }, kb)
        keyBtns[fname] = { btn = kb, label = flabel }
        kb.MouseButton1Click:Connect(function()
            rebindTarget = fname
            kb.Text = flabel .. ': press a key...'
        end)
    end
    DE._ui.keyBtns = keyBtns
    DE._ui.tabBtns = tabBtns
    -- rebind listener
    DE._rebindConn = UIS.InputBegan:Connect(function(input, gp)
        if gp then return end
        if rebindTarget and input.KeyCode ~= Enum.KeyCode.Unknown then
            DE._keybinds[rebindTarget] = input.KeyCode
            local info = keyBtns[rebindTarget]
            if info then
                info.btn.Text = info.label .. ': ' .. tostring(input.KeyCode.Name)
            end
            rebindTarget = nil
        end
    end)

    -- Theme panel
    -- ============================================================
    local theme = panels['Theme']
    local themeColors = {
        { name = 'Green', color = Color3.fromRGB(34, 120, 70) },
        { name = 'Blue', color = Color3.fromRGB(40, 100, 200) },
        { name = 'Purple', color = Color3.fromRGB(120, 60, 180) },
        { name = 'Pink', color = Color3.fromRGB(200, 80, 140) },
        { name = 'Orange', color = Color3.fromRGB(220, 130, 40) },
        { name = 'Red', color = Color3.fromRGB(200, 60, 60) },
        { name = 'Cyan', color = Color3.fromRGB(40, 180, 180) },
        { name = 'Yellow', color = Color3.fromRGB(200, 180, 40) },
    }
    local function applyTheme()
        local acc = DE._theme.accent
        local dark = Color3.new(acc.R * 0.12, acc.G * 0.12, acc.B * 0.12)
        local mid = Color3.new(acc.R * 0.28, acc.G * 0.28, acc.B * 0.28)
        if DE._ui.frame then
            DE._ui.frame.BackgroundColor3 = dark
            DE._ui.frame.BackgroundTransparency = DE._theme.glass and 0.35 or 0
        end
        if DE._ui.frameStroke then DE._ui.frameStroke.Color = mid end
        if DE._ui.tabBtns then
            for _, tb in pairs(DE._ui.tabBtns) do
                if tb ~= nil then tb.BackgroundColor3 = mid end
            end
        end
        if DE._ui.btn then DE._ui.btn.BackgroundColor3 = acc end
        if DE._ui.afkBtn then DE._ui.afkBtn.BackgroundColor3 = acc end
        if DE._ui.renderBtn then DE._ui.renderBtn.BackgroundColor3 = acc end
        showTab(DE._ui.currentTab or 'Main')
        local Lighting = game:GetService('Lighting')
        local blur = Lighting:FindFirstChild('DEThemeBlur')
        if DE._theme.glass then
            if not blur then
                blur = Instance.new('BlurEffect')
                blur.Name = 'DEThemeBlur'
                blur.Size = 10
                blur.Parent = Lighting
            end
        else
            if blur then blur:Destroy() end
        end
    end
    DE._ui.applyTheme = applyTheme
    for i, tc in ipairs(themeColors) do
        local cb = mk('TextButton', {
            Size = UDim2.fromOffset(46, 22),
            Position = UDim2.new(0, ((i - 1) % 4) * 50, 0, math.floor((i - 1) / 4) * 26),
            BackgroundColor3 = tc.color,
            BorderSizePixel = 0,
            Font = Enum.Font.Code,
            TextSize = 9,
            TextColor3 = Color3.fromRGB(255, 255, 255),
            Text = tc.name,
            AutoButtonColor = false,
        }, theme)
        mk('UICorner', { CornerRadius = UDim.new(0, 4) }, cb)
        cb.MouseButton1Click:Connect(function()
            DE._theme.accent = tc.color
            applyTheme()
            showTab('Theme')
        end)
    end
    local glassBtn = mk('TextButton', {
        Size = UDim2.new(1, 0, 0, 24),
        Position = UDim2.new(0, 0, 0, 2 * 26 + 4),
        BackgroundColor3 = Color3.fromRGB(40, 40, 46),
        BorderSizePixel = 0,
        Font = Enum.Font.Code,
        TextSize = 11,
        TextColor3 = Color3.fromRGB(230, 230, 235),
        Text = 'Glass: OFF',
        AutoButtonColor = false,
    }, theme)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, glassBtn)
    glassBtn.MouseButton1Click:Connect(function()
        DE._theme.glass = not DE._theme.glass
        glassBtn.Text = 'Glass: ' .. (DE._theme.glass and 'ON' or 'OFF')
        applyTheme()
    end)

    -- Dynamic island
    local island = Instance.new('Frame')
    island.Name = 'Island'
    island.AnchorPoint = Vector2.new(0.5, 0)
    island.Position = UDim2.new(0.5, 0, 0, 8)
    island.Size = UDim2.fromOffset(58, 32)
    island.BackgroundColor3 = Color3.fromRGB(5, 7, 9)
    island.BackgroundTransparency = 0.05
    island.BorderSizePixel = 0
    island.Visible = false
    island.Parent = gui
    Instance.new('UICorner', island).CornerRadius = UDim.new(0, 16)
    mk('UIStroke', { Color = Color3.fromRGB(42, 52, 62), Thickness = 1 }, island)
    local islandDot = Instance.new('Frame')
    islandDot.AnchorPoint = Vector2.new(0.5, 0.5)
    islandDot.Position = UDim2.new(0, 16, 0.5, 0)
    islandDot.Size = UDim2.fromOffset(7, 7)
    islandDot.BackgroundColor3 = Color3.fromRGB(80, 220, 130)
    islandDot.BorderSizePixel = 0
    islandDot.Parent = island
    Instance.new('UICorner', islandDot).CornerRadius = UDim.new(0, 4)
    local islandText = mk('TextLabel', {
        Size = UDim2.new(1, -32, 1, 0),
        Position = UDim2.new(0, 28, 0, 0),
        BackgroundTransparency = 1,
        Font = Enum.Font.Code,
        TextSize = 11,
        TextColor3 = Color3.fromRGB(230, 230, 235),
        TextXAlignment = Enum.TextXAlignment.Left,
        Text = '-- FPS  ·  -- ms',
    }, island)
    local islandClick = Instance.new('TextButton')
    islandClick.Name = 'Click'
    islandClick.BackgroundTransparency = 1
    islandClick.Size = UDim2.fromScale(1, 1)
    islandClick.Text = ''
    islandClick.Parent = island
    DE._ui.island = island
    DE._ui.islandText = islandText

    local function setMenuVisible(visible)
        if visible then
            island.Visible = false
            frame.Visible = true
        else
            frame.Visible = false
            island.Visible = true
            island.Size = UDim2.fromOffset(58, 32)
            TS:Create(island, TweenInfo.new(0.3, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
                Size = UDim2.fromOffset(196, 34),
            }):Play()
        end
    end
    DE._ui.setMenuVisible = setMenuVisible
    minBtn.MouseButton1Click:Connect(function() setMenuVisible(false) end)
    islandClick.MouseButton1Click:Connect(function() setMenuVisible(true) end)

    -- 3D rendering toggle
    DE._3dEnabled = true
    DE._3dColor = Color3.fromRGB(0, 0, 0)

    local function updateOverlayTextColors()
        local dark = (DE._3dColor == Color3.fromRGB(255, 255, 255))
        local c = dark and Color3.fromRGB(20, 20, 20) or Color3.fromRGB(200, 255, 200)
        local titleC = dark and Color3.fromRGB(10, 10, 10) or Color3.fromRGB(255, 255, 255)
        if DE._ui.overlayTitle then DE._ui.overlayTitle.TextColor3 = titleC end
        if DE._ui.bigLabels then
            for _, l in pairs(DE._ui.bigLabels) do
                l.TextColor3 = c
            end
        end
    end

    local function set3dRendering(enabled)
        DE._3dEnabled = enabled
        pcall(function() RunService:Set3dRenderingEnabled(enabled) end)
        overlay.Visible = not enabled
        if enabled then DE._3dColor = Color3.fromRGB(0, 0, 0) end
        overlay.BackgroundColor3 = DE._3dColor
        renderBtn.Text = '3D Render: ' .. (enabled and 'ON' or 'OFF')
        colorBtn.Text = (DE._3dColor == Color3.fromRGB(0, 0, 0)) and 'Black' or 'White'
        updateOverlayTextColors()
    end
    DE._ui.set3dRendering = set3dRendering

    colorBtn.MouseButton1Click:Connect(function()
        if DE._3dColor == Color3.fromRGB(0, 0, 0) then
            DE._3dColor = Color3.fromRGB(255, 255, 255)
        else
            DE._3dColor = Color3.fromRGB(0, 0, 0)
        end
        overlay.BackgroundColor3 = DE._3dColor
        colorBtn.Text = (DE._3dColor == Color3.fromRGB(0, 0, 0)) and 'Black' or 'White'
        if not DE._3dEnabled then overlay.BackgroundColor3 = DE._3dColor end
        updateOverlayTextColors()
    end)

    renderBtn.MouseButton1Click:Connect(function()
        set3dRendering(not DE._3dEnabled)
    end)

    unloadBtn.MouseButton1Click:Connect(function()
        if type(Env[CLEANUP_KEY]) == 'function' then
            pcall(Env[CLEANUP_KEY])
        end
    end)

    local function paint()
        local on = DE.Enabled
        local targetColor = on and Color3.fromRGB(34, 120, 70) or Color3.fromRGB(40, 40, 46)
        TS:Create(btn, TweenInfo.new(0.15), { BackgroundColor3 = targetColor }):Play()
        btn.Text = 'Delivery: ' .. (on and 'ON' or 'OFF')
        TS:Create(statusDot, TweenInfo.new(0.15), {
            BackgroundColor3 = on and Color3.fromRGB(80, 220, 130) or Color3.fromRGB(90, 90, 96),
        }):Play()

        local afkOn = DE.AntiAfkEnabled
        local afkColor = afkOn and Color3.fromRGB(34, 120, 70) or Color3.fromRGB(40, 40, 46)
        TS:Create(afkBtn, TweenInfo.new(0.15), { BackgroundColor3 = afkColor }):Play()
        afkBtn.Text = 'Anti-AFK: ' .. (afkOn and 'ON' or 'OFF')
    end
    DE._ui.paint = paint

    btn.MouseButton1Click:Connect(function() DE.Toggle(); paint() end)
    afkBtn.MouseButton1Click:Connect(function() DE.ToggleAntiAfk(); paint() end)

    paint()
end

local function buildStatsHud()
    local gui = DE._ui.gui
    if not gui then return end
    local hud = Instance.new('Frame')
    hud.Name = 'StatsHud'
    hud.AnchorPoint = Vector2.new(1, 0)
    hud.Position = UDim2.new(1, -12, 0, 12)
    hud.Size = UDim2.fromOffset(170, 160)
    hud.BackgroundColor3 = Color3.fromRGB(10, 10, 12)
    hud.BackgroundTransparency = 0.25
    hud.BorderSizePixel = 0
    hud.Parent = gui
    DE._ui.statsHud = hud
    mk('UICorner', { CornerRadius = UDim.new(0, 6) }, hud)
    mk('UIStroke', { Color = Color3.fromRGB(60, 60, 68), Thickness = 1 }, hud)

    local function mkLabel(y, text)
        local l = mk('TextLabel', {
            Size = UDim2.new(1, -12, 0, 16),
            Position = UDim2.new(0, 6, 0, y),
            BackgroundTransparency = 1,
            Font = Enum.Font.Code,
            TextSize = 12,
            TextColor3 = Color3.fromRGB(220, 220, 225),
            TextXAlignment = Enum.TextXAlignment.Left,
            Text = text,
        }, hud)
        return l
    end

    DE._stats = {
        user = mkLabel(4, 'User: ' .. plr.Name),
        money = mkLabel(22, 'Money: 0'),
        rate = mkLabel(40, '$/hr: 0'),
        timer = mkLabel(58, 'Time: 00:00'),
        fps = mkLabel(76, 'FPS: 0'),
        ping = mkLabel(94, 'Ping: 0 ms'),
        players = mkLabel(112, 'Players: 0'),
        status = mkLabel(130, 'Status: idle'),
    }
end

DE._startMoney = 0
DE._runStart = nil
local _fps = 0
local _fpsAccum = 0
local _fpsFrames = 0
local _statsAccum = 0

local function updateStats()
    local s = DE._stats
    if not s then return end
    local ok, ping = pcall(function() return game:GetService('Stats').Network.ServerStatsItem['Data Ping']:GetValue() end)
    if not ok then ping = 0 end

    local m = getMoney()
    if m then
        s.money.Text = 'Money: ' .. tostring(m)
        if DE._ui.bigLabels and DE._ui.bigLabels.money then DE._ui.bigLabels.money.Text = 'Money: ' .. tostring(m) end
        if DE._runStart and DE.Enabled then
            local gained = m - (DE._startMoney or m)
            local elapsed = math.max(tick() - DE._runStart, 0.001)
            local rate = math.floor((gained / elapsed) * 3600)
            s.rate.Text = '$/hr: ' .. tostring(rate)
            if DE._ui.bigLabels and DE._ui.bigLabels.rate then DE._ui.bigLabels.rate.Text = '$/hr: ' .. tostring(rate) end
        end
    end

    if DE._runStart then
        local el = math.floor(tick() - DE._runStart)
        local mm = math.floor(el / 60)
        local ss = el % 60
        s.timer.Text = string.format('Time: %02d:%02d', mm, ss)
        if DE._ui.bigLabels and DE._ui.bigLabels.timer then DE._ui.bigLabels.timer.Text = string.format('Time: %02d:%02d', mm, ss) end
    end

    s.fps.Text = 'FPS: ' .. tostring(_fps)
    s.ping.Text = 'Ping: ' .. tostring(math.floor(ping or 0)) .. ' ms'
    s.players.Text = 'Players: ' .. tostring(#Plrs:GetPlayers())
    s.status.Text = 'Status: ' .. (DE.Enabled and 'running' or 'idle')

    if DE._ui.islandText then
        DE._ui.islandText.Text = string.format('%d FPS  ·  %d ms', _fps, math.floor(ping or 0))
    end
    if DE._ui.bigLabels then
        DE._ui.bigLabels.fps.Text = 'FPS: ' .. tostring(_fps)
        DE._ui.bigLabels.ping.Text = 'Ping: ' .. tostring(math.floor(ping or 0)) .. ' ms'
        DE._ui.bigLabels.players.Text = 'Players: ' .. tostring(#Plrs:GetPlayers())
        DE._ui.bigLabels.status.Text = 'Status: ' .. (DE.Enabled and 'running' or 'idle')
    end
end

local _fpsLast = tick()
local _fpsCount = 0
RunService.RenderStepped:Connect(function()
    _fpsCount = _fpsCount + 1
    local now = tick()
    if now - _fpsLast >= 1 then
        _fps = _fpsCount
        _fpsCount = 0
        _fpsLast = now
    end
end)

local function startStatsLoop()
    if DE._statsConn then DE._statsConn:Disconnect() end
    _statsAccum = 0
    DE._statsConn = RunService.Heartbeat:Connect(function(dt)
        _statsAccum = _statsAccum + (dt or 0)
        if _statsAccum < 0.25 then return end
        _statsAccum = 0
        pcall(updateStats)
    end)
end

function DE.DestroyUI()
    if DE._ui.gui then DE._ui.gui:Destroy() end
    DE._ui = {}
end

-- ============================================================
-- Start / Stop / Toggle
-- ============================================================
function DE.Start()
    if DE._loopRunning then return end
    DE.Enabled = true
    DE._startMoney = getMoney() or 0
    DE._runStart = tick()

    startAntiAfk()
    table.insert(DE._conns, RunService.Heartbeat:Connect(onHeartbeat))
    table.insert(DE._conns, RS.Remotes.DeliveryCompleted.OnClientEvent:Connect(function(result)
        if result and result.FailureReason then
            warn('[DE] delivery failed: ' .. tostring(result.FailureReason)
                .. ', phase=' .. tostring(DE._curPhase)
                .. ', packages=' .. tostring(DE._lastState and DE._lastState.ItemsCarried)
                .. ', collecting=' .. tostring(DE._lastState and DE._lastState.IsCollecting)
                .. ', dropping=' .. tostring(DE._lastState and DE._lastState.IsDropping))
        end
    end))

    DE._loopRunning = true
    task.spawn(function()
        while DE._loopRunning and DE.Enabled do
            local ok, err = pcall(step)
            if not ok then
                resetAll()
                warn('[DE] ' .. tostring(err))
                task.wait(1)
            end
            task.wait(0.1)
        end
    end)
    if DE._ui.paint then DE._ui.paint() end
    print('[DE] v9 enabled')
end

function DE.Stop()
    DE.Enabled = false
    DE._loopRunning = false
    DE._runStart = nil
    for _, c in ipairs(DE._conns) do pcall(function() c:Disconnect() end) end
    DE._conns = {}
    resetAll()
    if DE._ui.paint then DE._ui.paint() end
    print('[DE] disabled')
end

function DE.Toggle()
    if DE.Enabled then DE.Stop() else DE.Start() end
    return DE.Enabled
end

-- ============================================================
-- Keybind (delivery + minimize)
-- ===========================================================
DE._keybinds = DE._keybinds or { delivery = Enum.KeyCode.RightShift, minimize = Enum.KeyCode.Insert }
DE._keyConn = UIS.InputBegan:Connect(function(input, gp)
    if gp then return end
    local kb = DE._keybinds
    if input.KeyCode == kb.delivery then
        DE.Toggle()
        if DE._ui.paint then DE._ui.paint() end
    elseif input.KeyCode == kb.minimize then
        if DE._ui.setMenuVisible then
            DE._ui.setMenuVisible(DE._ui.island and DE._ui.island.Visible)
        end
    end
end)

-- ============================================================
-- Cleanup (unload)
-- ============================================================
local function cleanup()
    pcall(function() DE.Stop() end)
    stopAntiAfk()
    pcall(function() RunService:Set3dRenderingEnabled(true) end)
    if DE._statsConn then pcall(function() DE._statsConn:Disconnect() end) end
    if DE._keyConn then pcall(function() DE._keyConn:Disconnect() end) end
    DE.DestroyUI()
    if Env[CLEANUP_KEY] == cleanup then Env[CLEANUP_KEY] = nil end
end
Env[CLEANUP_KEY] = cleanup

-- ============================================================
-- Boot
-- ============================================================
    pcall(function()
        -- Keep normal streaming radius so distant delivery locations still
        -- stream in while teleporting across the map (low radius caused missed
        -- pickups over long AFK runs).
        workspace.StreamingMinRadius = 128
        workspace.StreamingTargetRadius = 1050
        settings().Rendering.QualityLevel = Enum.QualityLevel.Level01
    end)

buildUI()
buildStatsHud()
startStatsLoop()
DE.Enabled = false
if DE._ui.paint then DE._ui.paint() end
startAntiAfk()
