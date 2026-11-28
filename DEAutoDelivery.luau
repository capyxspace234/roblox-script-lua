-- DEAutoDelivery v3 — toggle UI + guarded teleport + independent anti-AFK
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
local UIS = game:GetService('UserInputService')
local TS = game:GetService('TweenService')

local plr = Plrs.LocalPlayer
local delivery = require(RS.Modules.Client.Jobs.Tasks.DeliveryJobTask)
local deliveryUtil = require(RS.Modules.Shared.Jobs.Delivery.DeliveryUtil)
local vehicles = require(RS.Modules.Client.Vehicles.VehicleController)
local vehicleUtil = require(RS.Modules.Shared.Vehicles.VehicleUtil)
local towablesUtil = require(RS.Modules.Shared.Towables.TowablesUtil)
local towables = require(RS.Modules.Client.Towables.TowablesController)
local towablesData = require(RS.Modules.Shared.DataManager.Data.TowablesData)
local vehicleData = require(RS.Modules.Shared.DataManager.Data.VehicleData)
local tpGuard = require(RS.Modules.Client.Exploit.VehicleTeleportDetectionController)

-- Anti-AFK cadence (seconds) and key, matching twvl/Anti-AFK's main.py:
--   while True: keyboard.press('space'); keyboard.release('space'); sleep(1)
local AFK_PULSE_INTERVAL = 1
local AFK_KEY = Enum.KeyCode.Space

local DE = {
    Enabled = false,
    AntiAfkEnabled = true,
    _conns = {},
    _loopRunning = false,
    _authPending = false,
    _hover = nil, _hoverPart = nil,
    _carId = nil, _trailerId = nil, _checked = false,
    _spawnAt = nil, _trailerAt = nil, _retryAt = nil,
    _curTarget = nil, _curLoc = nil, _curPhase = nil,
    _lastTick = nil, _lastFire = nil, _progressAt = nil,
    _lastTp = nil, _lastChar = nil, _lastState = nil,
    _afkThread = nil, _afkToken = nil, _afkConn = nil, _keyConn = nil,
    _ui = {},
}
getgenv().DEAutoDelivery = DE

-- ============================================================
-- Helpers
-- ============================================================
local function clearHover()
    if DE._hover then DE._hover:Destroy() end
    DE._hover, DE._hoverPart = nil, nil
end

local function resetRoute()
    DE._curTarget, DE._curLoc, DE._curPhase = nil, nil, nil
    DE._lastTick, DE._lastFire, DE._progressAt = nil, nil, nil
    DE._lastTp, DE._lastState = nil, nil
end

local function resetAll()
    resetRoute(); clearHover()
    DE._spawnAt, DE._trailerAt, DE._retryAt = nil, nil, nil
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
    if DE._authPending then return false end
    DE._authPending = true

    if chassis then chassis.Teleporting = true end
    tpGuard.AuthorizeNextTeleport()

    carModel.PrimaryPart = weightPart
    weightPart.Anchored = false
    carModel:SetPrimaryPartCFrame(cf)

    if trailer and trailer.Parent then
        RunService.Heartbeat:Wait()
        trailer:PivotTo(cf * offset)
        RunService.Heartbeat:Wait()
    end

    for _, model in ipairs({carModel, trailer}) do
        if model then
            for _, v in ipairs(model:GetDescendants()) do
                if v:IsA('BasePart') then
                    v.AssemblyLinearVelocity = Vector3.zero
                    v.AssemblyAngularVelocity = Vector3.zero
                end
            end
        end
    end

    if chassis then chassis.Teleporting = false end
    DE._authPending = false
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

    local car = vehicleUtil.getPlayerData(plr)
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

    local pos = target + Vector3.new(0, math.min(3.5, deliveryUtil.GetPickupRadius() / 2), 0)
    local part = hum.SeatPart or hrp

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
        if not tp(CFrame.new(target + Vector3.new(deliveryUtil.GetPickupRadius() + 8, 3.5, 0))) then return end
        DE._curTarget, DE._curLoc, DE._lastFire = nil, nil, nil
        DE._progressAt, DE._retryAt = tick(), tick() + 0.5
        return
    end

    local busy = state and ((phase == 'drop' and state.IsDropping) or (phase ~= 'drop' and state.IsCollecting))
    if loc ~= DE._curLoc or (not busy and tick() - (DE._lastFire or 0) > 2) then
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
-- Port of twvl/Anti-AFK: press + release the jump key once per second so the
-- idle timer never trips. Real key events (not VirtualUser clicks) are what
-- Roblox counts as user input, which is why the old right-click pulse failed.
-- While driving, Space is ignored by the vehicle seat, so it is harmless.
local function afkPulse()
    local ok = pcall(function()
        VIM:SendKeyEvent(true, AFK_KEY, false, game)
        VIM:SendKeyEvent(false, AFK_KEY, false, game)
    end)
    if ok then return true end

    -- Fallbacks for executors that block VirtualInputManager.
    if mousemoverel then
        local moved = pcall(mousemoverel, 1, 0)
        if moved then return true end
    end

    local char = plr.Character
    local hum = char and char:FindFirstChildOfClass('Humanoid')
    if hum then
        hum.Jump = true
        return true
    end
    return false
end

local function startAntiAfk()
    DE.AntiAfkEnabled = true

    -- A live loop is already pulsing; just make sure the listener exists.
    if DE._afkThread and coroutine.status(DE._afkThread) ~= 'dead' and DE._afkToken then
        if not DE._afkConn then
            DE._afkConn = plr.Idled:Connect(afkPulse)
        end
        return
    end

    if getconnections then
        pcall(function()
            for _, c in ipairs(getconnections(plr.Idled)) do
                pcall(function() c:Disable() end)
            end
        end)
    end

    if DE._afkConn then pcall(function() DE._afkConn:Disconnect() end) end
    DE._afkConn = plr.Idled:Connect(afkPulse)

    -- NOTE: task.spawn runs the function immediately, so the loop must not
    -- test DE._afkThread (it is only assigned after spawn returns). A token
    -- created *before* spawning is the cancel handle.
    local token = {}
    DE._afkToken = token
    DE._afkThread = task.spawn(function()
        while DE._afkToken == token and DE.AntiAfkEnabled do
            afkPulse()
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

    local frame = mk('Frame', {
        Name = 'Main',
        Size = UDim2.fromOffset(220, 130),
        Position = UDim2.new(0, 20, 0, 20),
        BackgroundColor3 = Color3.fromRGB(18, 18, 20),
        BorderSizePixel = 0,
        Active = true,
        Draggable = true,
    }, gui)
    DE._ui.frame = frame

    mk('UICorner', { CornerRadius = UDim.new(0, 6) }, frame)
    mk('UIStroke', { Color = Color3.fromRGB(60, 60, 68), Thickness = 1 }, frame)

    local title = mk('TextLabel', {
        Size = UDim2.new(1, -12, 0, 20),
        Position = UDim2.new(0, 8, 0, 6),
        BackgroundTransparency = 1,
        Font = Enum.Font.Code,
        TextSize = 13,
        TextColor3 = Color3.fromRGB(220, 220, 225),
        TextXAlignment = Enum.TextXAlignment.Left,
        Text = 'DE AutoDelivery',
    }, frame)
    DE._ui.title = title

    local statusDot = mk('Frame', {
        Size = UDim2.fromOffset(8, 8),
        Position = UDim2.new(1, -18, 0, 12),
        BackgroundColor3 = Color3.fromRGB(90, 90, 96),
        BorderSizePixel = 0,
    }, frame)
    mk('UICorner', { CornerRadius = UDim.new(1, 0) }, statusDot)
    DE._ui.dot = statusDot

    -- delivery toggle
    local btn = mk('TextButton', {
        Size = UDim2.new(1, -16, 0, 32),
        Position = UDim2.new(0, 8, 0, 34),
        BackgroundColor3 = Color3.fromRGB(40, 40, 46),
        BorderSizePixel = 0,
        Font = Enum.Font.Code,
        TextSize = 14,
        TextColor3 = Color3.fromRGB(230, 230, 235),
        Text = 'Delivery: OFF',
        AutoButtonColor = false,
    }, frame)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, btn)
    mk('UIStroke', { Color = Color3.fromRGB(70, 70, 78), Thickness = 1 }, btn)
    DE._ui.btn = btn

    -- anti-afk toggle
    local afkBtn = mk('TextButton', {
        Size = UDim2.new(1, -16, 0, 32),
        Position = UDim2.new(0, 8, 0, 72),
        BackgroundColor3 = Color3.fromRGB(40, 40, 46),
        BorderSizePixel = 0,
        Font = Enum.Font.Code,
        TextSize = 14,
        TextColor3 = Color3.fromRGB(230, 230, 235),
        Text = 'Anti-AFK: ON',
        AutoButtonColor = false,
    }, frame)
    mk('UICorner', { CornerRadius = UDim.new(0, 4) }, afkBtn)
    mk('UIStroke', { Color = Color3.fromRGB(70, 70, 78), Thickness = 1 }, afkBtn)
    DE._ui.afkBtn = afkBtn

    local hint = mk('TextLabel', {
        Size = UDim2.new(1, -16, 0, 14),
        Position = UDim2.new(0, 8, 0, 108),
        BackgroundTransparency = 1,
        Font = Enum.Font.Code,
        TextSize = 11,
        TextColor3 = Color3.fromRGB(130, 130, 138),
        TextXAlignment = Enum.TextXAlignment.Left,
        Text = 'RShift = delivery toggle',
    }, frame)
    DE._ui.hint = hint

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

    btn.MouseButton1Click:Connect(function()
        DE.Toggle()
        paint()
    end)
    btn.MouseEnter:Connect(function()
        TS:Create(btn, TweenInfo.new(0.1), { BackgroundColor3 = DE.Enabled and Color3.fromRGB(40, 140, 82) or Color3.fromRGB(52, 52, 60) }):Play()
    end)
    btn.MouseLeave:Connect(function()
        paint()
    end)

    afkBtn.MouseButton1Click:Connect(function()
        DE.ToggleAntiAfk()
        paint()
    end)
    afkBtn.MouseEnter:Connect(function()
        TS:Create(afkBtn, TweenInfo.new(0.1), { BackgroundColor3 = DE.AntiAfkEnabled and Color3.fromRGB(40, 140, 82) or Color3.fromRGB(52, 52, 60) }):Play()
    end)
    afkBtn.MouseLeave:Connect(function()
        paint()
    end)

    paint()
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
    print('[DE] enabled')
end

function DE.Stop()
    DE.Enabled = false
    DE._loopRunning = false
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
-- Keybind (delivery only)
-- ============================================================
DE._keyConn = UIS.InputBegan:Connect(function(input, gp)
    if gp then return end
    if input.KeyCode == Enum.KeyCode.RightShift then
        DE.Toggle()
        if DE._ui.paint then DE._ui.paint() end
    end
end)

-- ============================================================
-- Boot
-- ============================================================
buildUI()
DE.Enabled = false
DE._ui.paint()
startAntiAfk()
