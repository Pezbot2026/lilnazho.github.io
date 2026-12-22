-- Fishing Helper V11.3 - menu UI, random timing ranges, rarity catch timing, auto-sell, learn-your-cast
-- Builds the panel immediately; finds the fishing UI only when it exists.
print("[FishHelper] starting...")

local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")
local RunService = game:GetService("RunService")

local Player = Players.LocalPlayer
local PlayerGui = Player:WaitForChild("PlayerGui")

-- clean up a previous copy if you re-run the script
if getgenv and getgenv().__FishHelperCleanup then
    pcall(getgenv().__FishHelperCleanup)
end

---------------------------------------------------------------- SETTINGS
local PRESETS = {
    { name = "Normal",  clearance = 8,  path = 6,  redMin = 14, speed = 45 },
    { name = "Careful", clearance = 14, path = 10, redMin = 20, speed = 35 },
    { name = "Max",     clearance = 22, path = 16, redMin = 26, speed = 28 },
}
local presetIndex = 2
local MIN_SAFE_RADIUS = 10
local REVISIT_COOLDOWN = 0.4
local recastRange = { min = 5, max = 15 }   -- seconds to wait after a catch before casting again (random in range)
local CAST_HOLD = 0.12        -- seconds to hold the button when casting (overridden by what you teach it)
local BITE_TIMEOUT = 40       -- recast if no minigame this many seconds after a cast (0 = never)
local OFFSET = Vector2.new(0, 0)
local WATER_Y_LIFT = 2.2      -- aim at ice surface level above the water part

local hitMode = "Direct"      -- "Direct" (no cursor) or "Cursor"
local SPEEDS = {1, 2, 4}      -- circles hit per frame in Direct mode
local speedIndex = 2
local hitCount = 0

local RARITIES = { "Fabled", "Legendary", "Rare", "Non-common", "Common" }
local RARITY_COLORS = {
    ["Fabled"] = Color3.fromRGB(235, 70, 70),
    ["Legendary"] = Color3.fromRGB(245, 205, 60),
    ["Rare"] = Color3.fromRGB(80, 140, 255),
    ["Non-common"] = Color3.fromRGB(245, 245, 245),
    ["Common"] = Color3.fromRGB(110, 112, 118),
}
local catchRange = {                       -- seconds a catch should take (random in range per fish)
    ["Fabled"] = { min = 15, max = 25 },
    ["Legendary"] = { min = 12, max = 18 },
    ["Rare"] = { min = 8, max = 12 },
    ["Non-common"] = { min = 4, max = 8 },
    ["Common"] = { min = 3, max = 5 },
}
local function rnd(r)
    return r.min + math.random() * (r.max - r.min)
end
local STALL_GUARD = 1.0          -- never sit idle longer than this while circles are available
local mgStart, mgRarity, lastFire = nil, nil, 0
local mgTarget = nil
local lastRarity, lastProgress = nil, nil
local checkOpen = false
local recastEta = nil

-- auto-sell
local sellEnabled = false
local sellInterval = 120          -- seconds between bag checks (30-300, step 15)
local sellQuota = 10              -- minimum fish in the bag before a sell run
local sellDueAt = nil
local selling = false
local sellMsg = ""
local lastBagCount = nil

local binds = { toggle = Enum.KeyCode.F6, hide = Enum.KeyCode.RightShift }

local Running, runId = false, 0
local state = "Idle"
local pondMode = "Auto"      -- "Auto" or "Saved"
local PondSaved = nil
local learnedWorld = nil        -- world position under your cast click (camera independent)
local visited, currentObj, blockedSince = {}, nil, nil
local posX, posY = nil, nil
local conns = {}

local function track(c) conns[#conns + 1] = c return c end
local function P() return PRESETS[presetIndex] end

local focused = true
local function isFocused()
    if isrbxactive then
        local ok, v = pcall(isrbxactive)
        if ok then return v end
    end
    return focused
end
track(UIS.WindowFocused:Connect(function() focused = true end))
track(UIS.WindowFocusReleased:Connect(function() focused = false end))

---------------------------------------------------------------- CORE
local function getCircles()
    local g = PlayerGui:FindFirstChild("FishingGui")
    local c = g and g:FindFirstChild("Circles")
    return g, c
end

local function inset(g)
    if g and not g.IgnoreGuiInset then
        return GuiService:GetGuiInset()
    end
    return Vector2.new(0, 0)
end

local function isRed(obj)
    if obj:FindFirstChild("Mark", true) then return true end
    local c = obj.BackgroundColor3
    return c.R > 0.55 and (c.R - c.G) > 0.25 and (c.R - c.B) > 0.25
end

local function scan(circles)
    local safe, reds = {}, {}
    for _, obj in ipairs(circles:GetDescendants()) do
        if obj.Name == "Circle" and obj:IsA("Frame") and obj.Visible then
            local size = obj.AbsoluteSize
            local c = obj.AbsolutePosition + size / 2
            local r = math.min(size.X, size.Y) / 2
            if isRed(obj) then
                reds[#reds + 1] = { x = c.X, y = c.Y, r = math.max(r, P().redMin), obj = obj }
            elseif r >= MIN_SAFE_RADIUS then
                safe[#safe + 1] = { x = c.X, y = c.Y, r = r, obj = obj }
            end
        end
    end
    return safe, reds
end

local function clearance(px, py, reds)
    local best = math.huge
    for _, red in ipairs(reds) do
        local d = math.sqrt((px - red.x)^2 + (py - red.y)^2) - red.r
        if d < best then best = d end
    end
    return best
end

local function bestSpot(t, reds)
    local k = t.r * 0.5
    local pts = {
        {t.x, t.y}, {t.x + k, t.y}, {t.x - k, t.y},
        {t.x, t.y + k}, {t.x, t.y - k},
    }
    local bx, by, bc = nil, nil, -math.huge
    for _, p in ipairs(pts) do
        local c = clearance(p[1], p[2], reds)
        if c > bc then bx, by, bc = p[1], p[2], c end
    end
    return bx, by, bc
end

local function segDist(px, py, ax, ay, bx, by)
    local dx, dy = bx - ax, by - ay
    local len2 = dx * dx + dy * dy
    local t = 0
    if len2 > 0 then
        t = math.clamp(((px - ax) * dx + (py - ay) * dy) / len2, 0, 1)
    end
    local cx, cy = ax + t * dx, ay + t * dy
    return math.sqrt((px - cx)^2 + (py - cy)^2)
end

local function pathClear(ax, ay, bx, by, reds)
    local m = P().path
    for _, red in ipairs(reds) do
        local startDist = math.sqrt((ax - red.x)^2 + (ay - red.y)^2)
        if startDist >= red.r + m then
            if segDist(red.x, red.y, ax, ay, bx, by) < red.r + m then
                return false
            end
        end
    end
    return true
end

local function moveTo(gx, gy, g)
    local ins = inset(g)
    posX, posY = gx, gy
    mousemoveabs(
        math.floor(gx + ins.X + OFFSET.X),
        math.floor(gy + ins.Y + OFFSET.Y)
    )
end

-- returns (gui, circles) while the minigame is on screen, else nil
local function activeCircles()
    local g, c = getCircles()
    if not g or not c then return nil end
    if not g.Enabled or not c.Visible then return nil end
    for _, obj in ipairs(c:GetDescendants()) do
        if obj.Name == "Circle" and obj:IsA("Frame") and obj.Visible then
            return g, c
        end
    end
    return nil
end

local function minigameActive()
    return activeCircles() ~= nil
end

local function resetMove()
    visited, currentObj, blockedSince = {}, nil, nil
    posX, posY = nil, nil
    mgStart, mgRarity, mgTarget = nil, nil, nil
end

local function stepOnce(g, circles)
    local cfg = P()
    local safe, reds = scan(circles)
    local now = os.clock()

    if not posX then
        local loc, ins = UIS:GetMouseLocation(), inset(g)
        posX, posY = loc.X - ins.X - OFFSET.X, loc.Y - ins.Y - OFFSET.Y
    end

    local target, tx, ty

    if currentObj then
        for _, t in ipairs(safe) do
            if t.obj == currentObj then
                local x, y, c = bestSpot(t, reds)
                if c >= cfg.clearance and pathClear(posX, posY, x, y, reds) then
                    target, tx, ty = t, x, y
                end
                break
            end
        end
        if not target then currentObj = nil end
    end

    if not target then
        local bestD, fbD = math.huge, math.huge
        local fbT, fbX, fbY
        for _, t in ipairs(safe) do
            if now - (visited[t.obj] or 0) > REVISIT_COOLDOWN then
                local x, y, c = bestSpot(t, reds)
                if c >= cfg.clearance then
                    local d = math.sqrt((x - posX)^2 + (y - posY)^2)
                    if pathClear(posX, posY, x, y, reds) then
                        if d < bestD then bestD, target, tx, ty = d, t, x, y end
                    elseif d < fbD then
                        fbD, fbT, fbX, fbY = d, t, x, y
                    end
                end
            end
        end

        if target then
            blockedSince = nil
            currentObj = target.obj
        elseif fbT then
            blockedSince = blockedSince or now
            if now - blockedSince > 0.25 then
                moveTo(fbX, fbY, g)
                visited[fbT.obj] = now
                blockedSince = nil
            end
        end
    end

    if target then
        local dx, dy = tx - posX, ty - posY
        local dist = math.sqrt(dx * dx + dy * dy)
        if dist <= cfg.speed then
            moveTo(tx, ty, g)
            visited[target.obj] = now
            currentObj = nil
        else
            moveTo(posX + dx / dist * cfg.speed, posY + dy / dist * cfg.speed, g)
        end
    end

    RunService.Heartbeat:Wait()
end

local function onScreen(cam, worldPos)
    local sp = cam:WorldToViewportPoint(worldPos)
    local vs = cam.ViewportSize
    if sp.Z > 0 and sp.X > 0 and sp.Y > 0 and sp.X < vs.X and sp.Y < vs.Y then
        return Vector2.new(sp.X, sp.Y)
    end
    return nil
end

-- nearest FishingWater part that is on screen
local function waterPoint(cam)
    local pond = workspace:FindFirstChild("FishPond")
    local fw = pond and pond:FindFirstChild("FishingWater", true)
    if not fw then return nil end
    local char = Player.Character
    local root = char and char:FindFirstChild("HumanoidRootPart")
    local best, bestD
    for _, w in ipairs(fw:GetChildren()) do
        if w:IsA("BasePart") then
            local pt = onScreen(cam, w.Position + Vector3.new(0, WATER_Y_LIFT, 0))
            if pt then
                local d = root and (root.Position - w.Position).Magnitude or 0
                if not bestD or d < bestD then best, bestD = pt, d end
            end
        end
    end
    return best
end

local function getPondPoint()
    if pondMode == "Auto" then
        local cam = workspace.CurrentCamera
        if cam then
            local pt = waterPoint(cam)
            if pt then return pt end
            local pond = workspace:FindFirstChild("FishPond")
            local fx = pond and pond:FindFirstChild("WaterStars", true)
            if fx then
                pt = onScreen(cam, fx.Position)
                if pt then return pt end
            end
        end
    end
    if learnedWorld then
        local cam = workspace.CurrentCamera
        if cam then
            local pt = onScreen(cam, learnedWorld)
            if pt then return pt end
        end
    end
    return PondSaved
end

---------------------------------------------------------------- RARITY + PACING
-- The fish icon at the end of the progress bar is tinted by rarity.
local function findFishIcon(g)
    local reel = g and g:FindFirstChild("Reel")
    if not reel then return nil end
    local fallback
    for _, o in ipairs(reel:GetDescendants()) do
        if o:IsA("GuiObject") and o.Visible
            and (o:IsA("ImageLabel") or o:IsA("ImageButton") or o:IsA("TextLabel")) then
            if o.Name:lower():find("fish", 1, true) then return o end
            if not fallback and (o:IsA("ImageLabel") or o:IsA("ImageButton")) then
                fallback = o
            end
        end
    end
    return fallback
end

local function iconColor(o)
    if o:IsA("TextLabel") then return o.TextColor3 end
    return o.ImageColor3
end

local function hueDist(a, b)
    local d = math.abs(a - b)
    return math.min(d, 1 - d)
end

local function classifyColor(c)
    local h, s, v = c:ToHSV()
    if s < 0.2 then
        if v >= 0.75 then return "Non-common" end   -- white
        return "Common"                              -- grey / black
    end
    local best, bd = "Fabled", hueDist(h, 0.0)       -- red
    local dy = hueDist(h, 0.14)                      -- yellow
    if dy < bd then best, bd = "Legendary", dy end
    local db = hueDist(h, 0.60)                      -- blue
    if db < bd then best, bd = "Rare", db end
    return best
end

local function detectRarity(g)
    local icon = findFishIcon(g)
    if not icon then return nil, nil end
    return classifyColor(iconColor(icon)), icon
end

-- 0..1 progress of the catch bar (uses the fish icon sitting at the end of the fill)
local function readProgress(g)
    local reel = g and g:FindFirstChild("Reel")
    local meter = reel and reel:FindFirstChild("Meter", true)
    if not meter then return nil end
    local mw = meter.AbsoluteSize.X
    if mw <= 0 then return nil end
    local icon = findFishIcon(g)
    if icon then
        local cx = icon.AbsolutePosition.X + icon.AbsoluteSize.X * 0.5
        return math.clamp((cx - meter.AbsolutePosition.X) / mw, 0, 1)
    end
    local best
    for _, o in ipairs(meter:GetDescendants()) do
        if o:IsA("Frame") and o.Visible and o.AbsoluteSize.X > 0 then
            if not best or o.AbsoluteSize.X > best.AbsoluteSize.X then best = o end
        end
    end
    if best then return math.clamp(best.AbsoluteSize.X / mw, 0, 1) end
    return nil
end

-- Direct hover with pacing: the catch is spread over the time you chose for that rarity.
local function stepDirect(g, circles)
    local safe = scan(circles)
    local now = os.clock()
    if not mgStart then
        mgStart, mgRarity, mgTarget, lastFire = now, nil, nil, now
    end
    if not mgRarity or now - mgStart < 1.0 then
        local r = detectRarity(g)
        if r then
            if r ~= mgRarity then mgTarget = nil end
            mgRarity = r
        end
    end
    local rarity = mgRarity or "Common"
    lastRarity = mgRarity
    if not mgTarget then mgTarget = rnd(catchRange[rarity]) end
    local T = mgTarget
    local progress = readProgress(g)
    lastProgress = progress
    local elapsed = now - mgStart
    local finishing = elapsed >= T * 0.85          -- final push: stop pacing, finish the bar
    local allowed = math.min(1, elapsed / (T * 0.85))

    local go
    if T <= 1 or finishing then
        go = true
    elseif progress then
        go = progress + 0.015 < allowed
    else
        go = (now - lastFire) >= (T / 35)
    end
    if not go and now - lastFire > STALL_GUARD then go = true end

    if go then
        local fired = 0
        local limit = (T <= 1 or finishing) and 4 or 1
        local cd = finishing and 0.15 or REVISIT_COOLDOWN
        for _, t in ipairs(safe) do
            if fired >= limit then break end
            if now - (visited[t.obj] or 0) > cd then
                visited[t.obj] = now
                local ok = pcall(firesignal, t.obj.MouseEnter, math.floor(t.x), math.floor(t.y))
                if ok then
                    fired = fired + 1
                    hitCount = hitCount + 1
                else
                    warn("[FishHelper] firesignal failed, switching to Cursor mode")
                    hitMode = "Cursor"
                    break
                end
            end
        end
        if fired > 0 then lastFire = now end
    end
    RunService.Heartbeat:Wait()
end

---------------------------------------------------------------- CAST
-- Three ways to cast:
--   Click    : moves the mouse to the pond spot, then presses / holds / releases the button
--              the same way you did while teaching it (needs Roblox focus)
--   Activate : fires the equipped rod's Activated event (can work alt-tabbed)
--   Replay   : re-sends the remote packets you made. Experimental: it skips the game's own
--              client-side cast code, so the server can see a cast while the client never
--              starts the minigame.
local castMode = "Click"
local learned = nil           -- recorded remote packets
local learnedClick = nil      -- { x, y, hold } from your real cast
local learnedTool = false     -- rod.Activated fired when you cast
local learning = false
local learnTmp, learnFirst = {}, nil
local castMsg = ""
local hookInstalled = false

local function snapshot(v, depth)
    local t = typeof(v)
    if t == "buffer" then
        return { __buf = buffer.tostring(v) }
    elseif t == "table" then
        if depth > 4 then return nil end
        local c = {}
        for k, x in pairs(v) do c[k] = snapshot(x, depth + 1) end
        return { __tbl = c }
    end
    return v
end

local function restore(sn)
    if type(sn) == "table" then
        if sn.__buf ~= nil then return buffer.fromstring(sn.__buf) end
        if sn.__tbl ~= nil then
            local c = {}
            for k, x in pairs(sn.__tbl) do c[k] = restore(x) end
            return c
        end
    end
    return sn
end

local function ensureHook()
    if hookInstalled then return true end
    if not (hookmetamethod and getnamecallmethod and buffer) then return false end
    hookInstalled = true
    local old
    local function hook(self, ...)
        local m = getnamecallmethod()
        if learning and (m == "FireServer" or m == "InvokeServer")
            and not (checkcaller and checkcaller()) then
            local packed = table.pack(...)
            pcall(function()
                local now = os.clock()
                if not learnFirst then learnFirst = now end
                if now - learnFirst <= 1.2 then
                    local args = {}
                    for i = 1, packed.n do args[i] = snapshot(packed[i], 0) end
                    learnTmp[#learnTmp + 1] = {
                        remote = self, method = m, args = args,
                        n = packed.n, t = now - learnFirst,
                    }
                end
            end)
        end
        return old(self, ...)
    end
    old = hookmetamethod(game, "__namecall", newcclosure and newcclosure(hook) or hook)
    return true
end

local function startLearning()
    if learning then return end
    if Running then
        castMsg = "Stop the bot first, then learn the cast"
        return
    end
    local hooked = ensureHook()
    learnTmp, learnFirst, learning = {}, nil, true
    castMsg = "Learning: cast once now, exactly how you normally do"

    local lc = {}
    local downAt, downPos, downWorld, clickRec, clickEnd, toolFired = nil, nil, nil, nil, nil, false
    lc[#lc + 1] = UIS.InputBegan:Connect(function(input, processed)
        if not processed and not downAt and not clickRec
            and input.UserInputType == Enum.UserInputType.MouseButton1 then
            downAt, downPos = os.clock(), UIS:GetMouseLocation()
            pcall(function() downWorld = Player:GetMouse().Hit.Position end)
        end
    end)
    lc[#lc + 1] = UIS.InputEnded:Connect(function(input)
        if downAt and not clickRec and input.UserInputType == Enum.UserInputType.MouseButton1 then
            clickRec = { x = downPos.X, y = downPos.Y, hold = os.clock() - downAt, world = downWorld }
            clickEnd = os.clock() + 1.5
        end
    end)
    local char = Player.Character
    local tool = char and char:FindFirstChildOfClass("Tool")
    if tool then
        lc[#lc + 1] = tool.Activated:Connect(function() toolFired = true end)
    end

    local t0 = os.clock()
    while learning do
        task.wait(0.1)
        local now = os.clock()
        if clickRec and now > clickEnd then break end
        if not downAt and learnFirst and now - learnFirst > 1.5 then break end
        if now - t0 > 30 then break end
    end
    learning = false
    for _, c in ipairs(lc) do pcall(function() c:Disconnect() end) end

    local parts = {}
    if clickRec then
        learnedClick = clickRec
        learnedWorld = clickRec.world
        PondSaved = Vector2.new(clickRec.x, clickRec.y)
        pondMode = "Saved"
        castMode = "Click"
        parts[#parts + 1] = string.format("click (%d,%d) hold %.2fs",
            clickRec.x, clickRec.y, clickRec.hold)
    end
    if toolFired then
        learnedTool = true
        parts[#parts + 1] = "rod Activated"
        if not clickRec then castMode = "Activate" end
    end
    if #learnTmp > 0 then
        learned = learnTmp
        parts[#parts + 1] = #learned .. " packet(s)"
        if not clickRec and not toolFired then castMode = "Replay" end
        for i, c in ipairs(learned) do
            print("[learn]", i, c.remote:GetFullName(), c.method, c.n .. " arg(s)",
                string.format("+%.2fs", c.t))
        end
    elseif not hooked then
        parts[#parts + 1] = "(packet capture unsupported)"
    end
    if clickRec or toolFired or #learnTmp > 0 then
        castMsg = "Learned: " .. table.concat(parts, ", ") .. ". Mode: " .. castMode
    else
        castMsg = "Nothing captured. Click Learn, then cast with the mouse."
    end
    print("[FishHelper] " .. castMsg)
end

local function castByReplay()
    if not learned then return false end
    local prev = 0
    for _, c in ipairs(learned) do
        if c.t > prev then task.wait(c.t - prev) end
        prev = c.t
        local args = {}
        for i = 1, c.n do args[i] = restore(c.args[i]) end
        local ok, err = pcall(function()
            if c.method == "InvokeServer" then
                c.remote:InvokeServer(table.unpack(args, 1, c.n))
            else
                c.remote:FireServer(table.unpack(args, 1, c.n))
            end
        end)
        if not ok then
            warn("[FishHelper] replay error:", err)
            return false
        end
    end
    return true
end

local function castByTool()
    local char = Player.Character
    local tool = char and char:FindFirstChildOfClass("Tool")
    if not tool then
        state = "No rod equipped"
        return false
    end
    local ok, err = pcall(function() tool:Activate() end)
    if not ok then warn("[FishHelper] Activate failed:", err) end
    return ok
end

local function castByClick()
    if not isFocused() then
        state = "Need Roblox focus to click-cast"
        return false
    end
    if not mousemoveabs then
        state = "Executor has no mousemoveabs"
        return false
    end
    local p = getPondPoint()
    if not p then
        state = "No pond point! Use 'Learn cast' or 'Set pond'"
        warn("[FishHelper] No pond target saved.")
        return false
    end
    local hold = math.clamp(learnedClick and learnedClick.hold or CAST_HOLD, 0, 3)
    mousemoveabs(math.floor(p.X), math.floor(p.Y))
    task.wait(0.15)
    if hold > 0.05 and mouse1press and mouse1release then
        mouse1press()
        task.wait(hold)
        mouse1release()
    else
        mouse1click()
    end
    print(string.format("[FishHelper] click-cast at (%d, %d), hold %.2fs", p.X, p.Y, hold))
    return true
end

local function cast()
    if castMode == "Replay" and learned then
        if castByReplay() then return true end
        warn("[FishHelper] cast replay failed, falling back to click")
    elseif castMode == "Activate" then
        if castByTool() then return true end
        warn("[FishHelper] rod Activate failed, falling back to click")
    end
    return castByClick()
end

---------------------------------------------------------------- AUTO-SELL
-- Everything for selling lives in one function so it does not use up top-level locals.
local Sell = (function()
    local S = {}
    local PathfindingService = game:GetService("PathfindingService")

    local BAG_TITLE = { "bolsa de peces", "fish bag" }
    local BAG_NAMES = { "fish%s*bag", "fishbag", "bolsa", "peces" }
    local BACKPACK_NAMES = { "backpack", "inventory", "mochila", "inventario" }
    local OPT1 = { "sell all my fish", "vender todos mis peces", "vender todo" }
    local OPT2 = { "yes, sell them all", "sell them all", "si, vender" }
    local OPT3 = { "that.-s it", "thank you", "eso es todo", "gracias" }

    -------------------------------------------------------------- text helpers
    local function norm(s)
        s = tostring(s or ""):lower()
        s = (s:gsub("<[^>]*>", ""))
        s = (s:gsub("\195\161", "a"))
        s = (s:gsub("\195\169", "e"))
        s = (s:gsub("\195\173", "i"))
        s = (s:gsub("\195\179", "o"))
        s = (s:gsub("\195\186", "u"))
        s = (s:gsub("\195\177", "n"))
        return s
    end

    function S.fmtDur(s)
        s = math.floor(s + 0.5)
        if s >= 60 then
            local m, r = math.floor(s / 60), s % 60
            if r == 0 then return m .. " min" end
            return m .. " min " .. r .. " s"
        end
        return s .. " s"
    end

    local function shown(o)
        local p = o
        while p and p ~= PlayerGui do
            if p:IsA("GuiObject") and not p.Visible then return false end
            if p:IsA("ScreenGui") and (not p.Enabled or p.Name == "FishHelperGui") then
                return false
            end
            p = p.Parent
        end
        return p == PlayerGui
    end

    local function conCount(inst, sig)
        local ok, n = pcall(function() return #getconnections(inst[sig]) end)
        if ok then return n end
        return 0
    end

    local function findGuiText(patterns, buttonsOnly, rootInst)
        for _, o in ipairs((rootInst or PlayerGui):GetDescendants()) do
            if o:IsA("TextButton") or (not buttonsOnly and o:IsA("TextLabel")) then
                local ok, txt = pcall(function() return o.Text end)
                if ok and type(txt) == "string" and txt ~= "" then
                    local t = norm(txt)
                    for _, p in ipairs(patterns) do
                        if t:find(p) and shown(o) then return o end
                    end
                end
            end
        end
        return nil
    end

    local function findButtonByName(patterns)
        for _, o in ipairs(PlayerGui:GetDescendants()) do
            if o:IsA("GuiButton") and shown(o) then
                local n = norm(o.Name)
                for _, p in ipairs(patterns) do
                    if n:find(p) then return o end
                end
                for _, c in ipairs(o:GetChildren()) do
                    if c:IsA("TextLabel") then
                        local t = norm(c.Text)
                        for _, p in ipairs(patterns) do
                            if t:find(p) then return o end
                        end
                    end
                end
            end
        end
        return nil
    end

    -------------------------------------------------------------- clicking GUI
    local function clickTarget(o)
        local p = o
        for _ = 1, 5 do
            if p and p:IsA("GuiButton") then return p end
            p = p and p.Parent
            if not p or p == PlayerGui then break end
        end
        return o
    end

    local function fakeInput(x, y)
        return {
            UserInputType = Enum.UserInputType.MouseButton1,
            UserInputState = Enum.UserInputState.Begin,
            KeyCode = Enum.KeyCode.Unknown,
            Position = Vector3.new(x, y, 0),
            Delta = Vector3.new(0, 0, 0),
        }
    end

    -- fires the game's own listeners first (works without focus); real click as a last resort
    local function clickGui(o)
        local t = clickTarget(o)
        local c = t.AbsolutePosition + t.AbsoluteSize / 2
        if firesignal and getconnections then
            if t:IsA("GuiButton") then
                for _, sig in ipairs({ "Activated", "MouseButton1Click", "MouseButton1Down", "MouseButton1Up" }) do
                    if conCount(t, sig) > 0 and pcall(firesignal, t[sig]) then
                        return true, sig
                    end
                end
            end
            local obj = t
            for _ = 1, 2 do
                if obj and obj:IsA("GuiObject") then
                    if conCount(obj, "InputBegan") > 0
                        and pcall(firesignal, obj.InputBegan, fakeInput(c.X, c.Y)) then
                        return true, "InputBegan"
                    end
                    obj = obj.Parent
                end
            end
        end
        if mousemoveabs and mouse1click and isFocused() then
            local ins = inset(t:FindFirstAncestorOfClass("ScreenGui"))
            mousemoveabs(math.floor(c.X + ins.X), math.floor(c.Y + ins.Y))
            task.wait(0.15)
            mouse1click()
            return true, "mouse"
        end
        return false
    end

    local function waitFor(fn, timeout, alive)
        local t0 = os.clock()
        while os.clock() - t0 < timeout and (not alive or alive()) do
            local r = fn()
            if r then return r end
            task.wait(0.15)
        end
        return fn()
    end

    local function waitClickText(patterns, timeout, alive)
        local t0 = os.clock()
        while os.clock() - t0 < timeout and alive() do
            local o = findGuiText(patterns, false)
            if o and clickGui(o) then return true end
            task.wait(0.25)
        end
        return false
    end

    -------------------------------------------------------------- walking
    local function getChar()
        local ch = Player.Character
        local hum = ch and ch:FindFirstChildOfClass("Humanoid")
        local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
        return ch, hum, hrp
    end
    S.getChar = getChar

    local function flat(a, b)
        return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude
    end

    local function computePoints(from, to)
        local path = PathfindingService:CreatePath({ AgentRadius = 2, AgentHeight = 5, AgentCanJump = true })
        local ok = pcall(function() path:ComputeAsync(from, to) end)
        if ok and path.Status == Enum.PathStatus.Success then
            return path:GetWaypoints()
        end
        return nil
    end

    -- walking into a bench seat sits the character down: jump back out of it
    local function standUp(hum)
        if not hum then return true end
        for _ = 1, 5 do
            if not (hum.SeatPart or hum.Sit) then return true end
            hum.Sit = false
            hum.Jump = true
            pcall(function() hum:ChangeState(Enum.HumanoidStateType.Jumping) end)
            task.wait(0.4)
        end
        return not (hum.SeatPart or hum.Sit)
    end

    local function walkTo(target, stopDist, timeout, alive)
        local _, hum, hrp = getChar()
        if not (hum and hrp) or hum.Health <= 0 then return false, "no character" end
        standUp(hum)
        local t0 = os.clock()
        local points = computePoints(hrp.Position, target)
        if not points then
            local offs = {
                Vector3.new(4, 0, 0), Vector3.new(-4, 0, 0),
                Vector3.new(0, 0, 4), Vector3.new(0, 0, -4),
            }
            for _, off in ipairs(offs) do
                points = computePoints(hrp.Position, target + off)
                if points then break end
            end
        end
        if not points then
            points = { { Position = target, Action = Enum.PathWaypointAction.Walk } }
        end
        for _, wp in ipairs(points) do
            if not alive() then return false, "stopped" end
            if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
            local wt, lastMove = os.clock(), 0
            while alive() and os.clock() - wt < 3 do
                if os.clock() - lastMove > 0.6 then
                    hum:MoveTo(wp.Position)
                    lastMove = os.clock()
                end
                task.wait(0.08)
                if hum.SeatPart or hum.Sit then
                    standUp(hum)
                    lastMove = 0
                end
                if flat(hrp.Position, wp.Position) < 2.5 then break end
                if flat(hrp.Position, target) <= stopDist then break end
            end
            if os.clock() - t0 > timeout then return false, "timeout" end
            if flat(hrp.Position, target) <= stopDist then break end
        end
        return flat(hrp.Position, target) <= stopDist + 2.5
    end
    S.walkTo = walkTo

    local function restoreFacing(savedCF, savedCam)
        local _, _, hrp = getChar()
        if hrp and savedCF then
            hrp.CFrame = CFrame.new(hrp.Position) * (savedCF - savedCF.Position)
        end
        local cam = workspace.CurrentCamera
        if cam and savedCam then
            local prevType = cam.CameraType
            cam.CameraType = Enum.CameraType.Scriptable
            cam.CFrame = savedCam
            task.wait(0.2)
            cam.CameraType = prevType
        end
    end

    local function equipTool(tool)
        local _, hum = getChar()
        if hum and tool and tool.Parent then
            pcall(function() hum:EquipTool(tool) end)
        end
    end

    -------------------------------------------------------------- fish bag
    local function findBagTitle() return findGuiText(BAG_TITLE, false) end
    S.findBagTitle = findBagTitle

    local function findBagTool()
        local containers = { Player.Character, Player:FindFirstChildOfClass("Backpack") }
        for _, c in ipairs(containers) do
            if c then
                for _, t in ipairs(c:GetChildren()) do
                    if t:IsA("Tool") then
                        local n = norm(t.Name)
                        for _, p in ipairs(BAG_NAMES) do
                            if n:find(p) then return t end
                        end
                    end
                end
            end
        end
        return nil
    end

    function S.openBag(alive)
        if findBagTitle() then return true, "already open" end
        local _, hum = getChar()
        local tool = findBagTool()
        if tool and hum then
            pcall(function() hum:EquipTool(tool) end)
            if waitFor(findBagTitle, 1.2, alive) then return true, "tool equipped" end
            pcall(function() tool:Activate() end)
            if waitFor(findBagTitle, 1.5, alive) then return true, "tool activated" end
        end
        local btn = findButtonByName(BAG_NAMES)
        if btn then
            clickGui(btn)
            if waitFor(findBagTitle, 1.5, alive) then return true, "hotbar button" end
        end
        local bp = findButtonByName(BACKPACK_NAMES)
        if bp then
            clickGui(bp)
            task.wait(0.6)
            local item = findGuiText(BAG_NAMES, false)
            if item then
                clickGui(item)
                if waitFor(findBagTitle, 1.5, alive) then return true, "backpack panel" end
            end
        end
        return false, "bag not found, use Scan hotbar in the Test tab"
    end

    function S.readBagCount()
        local title = findBagTitle()
        if not title then return nil end
        local c = title.Parent
        for _ = 1, 6 do
            if not c or c == PlayerGui then break end
            for _, o in ipairs(c:GetDescendants()) do
                if o:IsA("TextLabel") and shown(o) then
                    local a, b = norm(o.Text):match("^%s*(%d+)%s*/%s*(%d+)%s*$")
                    if a then return tonumber(a), tonumber(b) end
                end
            end
            if c:IsA("ScreenGui") then break end
            c = c.Parent
        end
        return nil
    end

    function S.closeBag()
        local _, hum = getChar()
        local patsList = { { "^atras$", "^back$" }, { "^%-$" } }
        for _, pats in ipairs(patsList) do
            local title = findBagTitle()
            if not title then break end
            local box = title
            for _ = 1, 3 do
                if box.Parent and box.Parent ~= PlayerGui and not box.Parent:IsA("ScreenGui") then
                    box = box.Parent
                end
            end
            local b = findGuiText(pats, false, box)
            if b then
                clickGui(b)
                task.wait(0.5)
            end
        end
        if findBagTitle() and hum then
            pcall(function() hum:UnequipTools() end)
            task.wait(0.4)
        end
        return not findBagTitle()
    end

    -------------------------------------------------------------- fisherman
    function S.findNpcPrompt()
        local best, bestScore
        for _, o in ipairs(workspace:GetDescendants()) do
            if o:IsA("ProximityPrompt") then
                local at, ot = norm(o.ActionText), norm(o.ObjectText)
                local full = norm(o:GetFullName())
                local score = 0
                if at:find("hablar") or at:find("talk") then score = score + 2 end
                if ot:find("pescador") or ot:find("fisherman") or full:find("pescador")
                    or full:find("fisherman") then
                    score = score + 3
                end
                if full:find("npc") then score = score + 1 end
                if score > 0 and (not bestScore or score > bestScore) then
                    best, bestScore = o, score
                end
            end
        end
        return best
    end

    function S.findRod()
        local containers = { Player.Character, Player:FindFirstChildOfClass("Backpack") }
        for _, c in ipairs(containers) do
            if c then
                for _, t in ipairs(c:GetChildren()) do
                    if t:IsA("Tool") then
                        local n = norm(t.Name)
                        if n:find("rod") or n:find("cana") or n:find("fishing") or n:find("pesca") then
                            return t
                        end
                    end
                end
            end
        end
        return nil
    end

    function S.promptPos(prompt)
        local p = prompt.Parent
        if p and p:IsA("BasePart") then return p.Position end
        if p and p:IsA("Attachment") then return p.WorldPosition end
        local m = p and p:FindFirstAncestorOfClass("Model")
        if m then return m:GetPivot().Position end
        return nil
    end

    local function triggerPrompt(prompt)
        if fireproximityprompt then
            if pcall(fireproximityprompt, prompt) then return true end
        end
        if keypress and keyrelease and isFocused() then
            keypress(0x45)
            task.wait((prompt.HoldDuration or 0) + 0.35)
            keyrelease(0x45)
            return true
        end
        return false
    end

    -------------------------------------------------------------- diagnostics
    function S.scanHotbar()
        local n = 0
        for _, c in ipairs({ Player.Character, Player:FindFirstChildOfClass("Backpack") }) do
            if c then
                for _, t in ipairs(c:GetChildren()) do
                    if t:IsA("Tool") then print("[hotbar] tool in", c.Name, ":", t.Name) end
                end
            end
        end
        local cam = workspace.CurrentCamera
        local vs = cam and cam.ViewportSize or Vector2.new(1920, 1080)
        for _, o in ipairs(PlayerGui:GetDescendants()) do
            if o:IsA("GuiButton") and shown(o) and o.AbsolutePosition.Y > vs.Y * 0.8 then
                n = n + 1
                local txt = o:IsA("TextButton") and o.Text or ""
                local img = o:IsA("ImageButton") and o.Image or ""
                print("[hotbar]", o:GetFullName(), o.ClassName, "text=" .. tostring(txt),
                    "img=" .. tostring(img),
                    math.floor(o.AbsolutePosition.X) .. "," .. math.floor(o.AbsolutePosition.Y))
            end
        end
        return n
    end

    -- walks to the fisherman and back without selling (for testing the path)
    function S.walkTrip(alive)
        local _, _, hrp = getChar()
        if not hrp then return false, "no character" end
        local savedCF = hrp.CFrame
        local cam = workspace.CurrentCamera
        local savedCam = cam and cam.CFrame
        local prompt = S.findNpcPrompt()
        if not prompt then return false, "fisherman prompt not found" end
        local pos = S.promptPos(prompt)
        if not pos then return false, "could not locate the fisherman" end
        local stop = math.clamp((prompt.MaxActivationDistance or 10) - 3, 3, 9)
        local ok = walkTo(pos, stop, 40, alive)
        task.wait(1)
        walkTo(savedCF.Position, 2.5, 45, function() return true end)
        restoreFacing(savedCF, savedCam)
        return ok, ok and "trip done" or "could not reach the fisherman"
    end

    -------------------------------------------------------------- the sell cycle
    function S.run(alive, force)
        if selling then return end
        selling = true
        sellMsg = ""
        local ch, _, hrp = getChar()
        local prevTool = ch and ch:FindFirstChildOfClass("Tool")
        local savedCF = hrp and hrp.CFrame
        local cam = workspace.CurrentCamera
        local savedCam = cam and cam.CFrame
        local moved = false

        local ok, err = pcall(function()
            if not hrp then sellMsg = "Sell: no character" return end

            state = "Selling: opening the fish bag"
            local opened, how = S.openBag(alive)
            if not opened then sellMsg = "Sell: could not open the fish bag (" .. tostring(how) .. ")" return end
            local count, max = S.readBagCount()
            if not count then
                sellMsg = "Sell: could not read the bag count"
                S.closeBag()
                return
            end
            lastBagCount = count
            S.closeBag()
            if not force and count < sellQuota then
                sellMsg = "Bag " .. count .. "/" .. tostring(max or 50) .. ": below the quota of "
                    .. sellQuota .. ", back to fishing"
                return
            end
            if not alive() then return end

            local prompt = S.findNpcPrompt()
            if not prompt then sellMsg = "Sell: fisherman prompt not found" return end
            local npcPos = S.promptPos(prompt)
            if not npcPos then sellMsg = "Sell: could not locate the fisherman" return end

            state = "Selling: walking to the fisherman"
            moved = true
            local stop = math.clamp((prompt.MaxActivationDistance or 10) - 3, 3, 9)
            if not walkTo(npcPos, stop, 40, alive) then
                sellMsg = "Sell: could not reach the fisherman"
                return
            end

            state = "Selling: talking to the fisherman"
            task.wait(0.4)
            if not triggerPrompt(prompt) then sellMsg = "Sell: could not use the Talk prompt" return end

            local first = waitClickText(OPT1, 5, alive)
            if not first and keypress and keyrelease and isFocused() then
                keypress(0x45)
                task.wait((prompt.HoldDuration or 0) + 0.35)
                keyrelease(0x45)
                first = waitClickText(OPT1, 6, alive)
            end
            if not first then sellMsg = "Sell: dialogue option 1 not found" return end
            task.wait(0.7)
            if not waitClickText(OPT2, 7, alive) then sellMsg = "Sell: dialogue option 2 not found" return end
            task.wait(0.7)
            if not waitClickText(OPT3, 7, alive) then sellMsg = "Sell: dialogue option 3 not found" return end
            task.wait(0.7)
            sellMsg = "Sold " .. count .. " fish"
        end)
        if not ok then sellMsg = "Sell error: " .. tostring(err) end

        if moved and savedCF then
            state = "Selling: walking back"
            pcall(function()
                walkTo(savedCF.Position, 2.5, 45, function() return true end)
                restoreFacing(savedCF, savedCam)
            end)
        end
        equipTool(S.findRod() or prevTool)
        task.wait(0.8)
        sellDueAt = os.clock() + sellInterval
        selling = false
        task.wait(0.3)
    end

    return S
end)()

local function loop(id)
    local wasActive = false
    local needCast = false
    local castAt = os.clock()
    while Running and runId == id do
        local g, circles = activeCircles()
        if selling then
            task.wait(0.2)
        elseif checkOpen then
            state = "Fishing Check is open: answer it yourself"
            task.wait(0.3)
        elseif g then
            wasActive = true
            needCast = false
            castAt = nil
            if hitMode == "Direct" then
                state = "Fishing minigame (direct)"
                stepDirect(g, circles)
            elseif isFocused() then
                state = "Fishing minigame (cursor)"
                stepOnce(g, circles)
            else
                state = "Paused: click back into Roblox"
                task.wait(0.2)
            end
        else
            if wasActive then
                wasActive = false
                resetMove()
                state = "Minigame done, recasting soon"
                local untilT = os.clock() + rnd(recastRange)
                while Running and runId == id and os.clock() < untilT do
                    recastEta = untilT - os.clock()
                    task.wait(0.1)
                end
                recastEta = nil
                needCast = true
            elseif not needCast and castAt and BITE_TIMEOUT > 0
                and os.clock() - castAt > BITE_TIMEOUT then
                state = "No bite, recasting"
                castAt = nil
                needCast = true
            end

            if Running and runId == id and sellEnabled and sellDueAt and os.clock() >= sellDueAt
                and not selling and not minigameActive() then
                Sell.run(function() return Running and runId == id end, false)
                needCast = true
                castAt = nil
            end

            if needCast and Running and runId == id and not minigameActive() then
                if castMode == "Click" and not isFocused() then
                    state = "Click back into Roblox to recast"
                else
                    state = "Casting"
                    if cast() then
                        needCast = false
                        castAt = os.clock()
                        state = "Waiting for a bite"
                    else
                        task.wait(1)
                    end
                end
            elseif not needCast and (state == "Idle" or state:sub(1, 7) == "Fishing"
                or state:sub(1, 6) == "Paused") then
                state = "Waiting for a bite"
            end
            task.wait(0.1)
        end
    end
end

print("[FishHelper] core ready")

---------------------------------------------------------------- ASSETS
local ICON_B64 = { home = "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", rod = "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", flask = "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", gear = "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" }
local TITLE_B64 = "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"

local SHADOW_B64 = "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"

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64MAP = {}
for i = 1, 64 do B64MAP[string.byte(B64, i)] = i - 1 end

local function b64decode(s)
    local out, n = {}, 0
    local buf, bits = 0, 0
    for i = 1, #s do
        local v = B64MAP[string.byte(s, i)]
        if v then
            buf = buf * 64 + v
            bits = bits + 6
            if bits >= 8 then
                bits = bits - 8
                local p = 2 ^ bits
                local byte = math.floor(buf / p)
                buf = buf - byte * p
                n = n + 1
                out[n] = string.char(byte)
            end
        end
    end
    return table.concat(out)
end

-- writes the embedded picture to the executor workspace and returns a usable asset id
local function loadAsset(name, b64)
    if not (writefile and getcustomasset) then return nil end
    local ok, res = pcall(function()
        if makefolder and isfolder and not isfolder("FishingHelper") then
            makefolder("FishingHelper")
        end
        local path = "FishingHelper/" .. name
        writefile(path, b64decode(b64))
        return getcustomasset(path)
    end)
    if ok and type(res) == "string" and res ~= "" then return res end
    return nil
end

local assets = {}
for k, v in pairs(ICON_B64) do assets[k] = loadAsset("icon_" .. k .. ".png", v) end
local titleAsset = loadAsset("title.png", TITLE_B64)
local shadowAsset = loadAsset("shadow.png", SHADOW_B64)
print("[FishHelper] assets:", titleAsset and "title ok" or "no title", assets.home and "icons ok" or "no icons")

---------------------------------------------------------------- GUI
local function guiParent()
    if gethui then
        local ok, h = pcall(gethui)
        if ok and h then return h end
    end
    local ok = pcall(function() return game:GetService("CoreGui"):GetChildren() end)
    if ok then return game:GetService("CoreGui") end
    return PlayerGui
end

local gui = Instance.new("ScreenGui")
gui.Name = "FishHelperGui"
gui.ResetOnSpawn = false
gui.DisplayOrder = 999
gui.IgnoreGuiInset = true
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = guiParent()
if not gui.Parent then gui.Parent = PlayerGui end
print("[FishHelper] GUI parent:", gui.Parent and gui.Parent:GetFullName() or "nil")

local C = {
    white = Color3.fromRGB(255, 255, 255),
    content = Color3.fromRGB(107, 110, 115),
    sidebar = Color3.fromRGB(159, 167, 180),
    tile = Color3.fromRGB(176, 185, 198),
    tileSel = Color3.fromRGB(181, 184, 190),
    sub = Color3.fromRGB(226, 230, 236),
    track = Color3.fromRGB(84, 87, 92),
}

local function corner(o, r)
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, r)
    c.Parent = o
end

local uiReady = false
local currentPage = "Home"
local testMsg = ""
local listening, settingPond = nil, false

local holder = Instance.new("Frame")      -- moves, scales and hides as one unit
holder.Name = "Window"
holder.Size = UDim2.fromOffset(640, 440)
holder.AnchorPoint = Vector2.new(0.5, 0.5)
holder.Position = UDim2.fromScale(0.5, 0.5)
holder.BackgroundTransparency = 1
holder.BorderSizePixel = 0
holder.Visible = false
holder.Parent = gui
local uiScale = Instance.new("UIScale")
uiScale.Parent = holder

local root = Instance.new("Frame")
root.Size = UDim2.fromScale(1, 1)
root.BackgroundColor3 = C.white
root.BorderSizePixel = 0
root.ZIndex = 1
root.Parent = holder

if shadowAsset then
    -- soft, blurred black halo around the menu (lighter than the old hard border)
    local shadow = Instance.new("ImageLabel")
    shadow.BackgroundTransparency = 1
    shadow.Position = UDim2.fromOffset(-36, -36)
    shadow.Size = UDim2.new(1, 72, 1, 72)
    shadow.Image = shadowAsset
    shadow.ImageTransparency = 0.35
    shadow.ScaleType = Enum.ScaleType.Slice
    shadow.SliceCenter = Rect.new(40, 40, 64, 64)
    shadow.ZIndex = 0
    shadow.Parent = holder
else
    local rootStroke = Instance.new("UIStroke")
    rootStroke.Color = Color3.new(0, 0, 0)
    rootStroke.Transparency = 0.8
    rootStroke.Thickness = 6
    rootStroke.Parent = root
end
local function rescale()
    local cam = workspace.CurrentCamera
    local vs = cam and cam.ViewportSize or Vector2.new(1280, 720)
    uiScale.Scale = math.clamp(math.min(vs.X / 1100, vs.Y / 700), 0.6, 1.25)
end
rescale()
if workspace.CurrentCamera then
    track(workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(rescale))
end

local inner = Instance.new("Frame")
inner.Position = UDim2.fromOffset(5, 5)
inner.Size = UDim2.new(1, -10, 1, -10)
inner.BackgroundColor3 = C.content
inner.BorderSizePixel = 0
inner.ClipsDescendants = true
inner.Parent = root

local side = Instance.new("Frame")
side.Size = UDim2.new(0, 90, 1, 0)
side.BackgroundColor3 = C.sidebar
side.BorderSizePixel = 0
side.Parent = inner

local header = Instance.new("TextButton")
header.Position = UDim2.fromOffset(90, 0)
header.Size = UDim2.new(1, -90, 0, 34)
header.BackgroundTransparency = 1
header.Text = ""
header.AutoButtonColor = false
header.Parent = inner
local headerTitle = Instance.new("TextLabel")
headerTitle.Position = UDim2.fromOffset(16, 0)
headerTitle.Size = UDim2.new(1, -16, 1, 0)
headerTitle.BackgroundTransparency = 1
headerTitle.Text = "Home"
headerTitle.TextColor3 = C.white
headerTitle.Font = Enum.Font.GothamBold
headerTitle.TextSize = 17
headerTitle.TextXAlignment = Enum.TextXAlignment.Left
headerTitle.Parent = header

local pagesHolder = Instance.new("Frame")
pagesHolder.Position = UDim2.fromOffset(90, 34)
pagesHolder.Size = UDim2.new(1, -90, 1, -34)
pagesHolder.BackgroundTransparency = 1
pagesHolder.Parent = inner

-- dragging by the header
local dragging, dragStart, startPos
track(header.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging, dragStart, startPos = true, input.Position, holder.Position
    end
end))
track(UIS.InputChanged:Connect(function(input)
    if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
        local d = input.Position - dragStart
        holder.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X,
                                  startPos.Y.Scale, startPos.Y.Offset + d.Y)
    end
end))
track(UIS.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 then dragging = false end
end))

---------------------------------------------------------------- widgets
local dynButtons = {}
local function styleButton(b, stroke, active)
    b.BackgroundColor3 = active and C.tileSel or C.tile
    stroke.Enabled = active
end

local function refreshAll()
    for _, d in ipairs(dynButtons) do
        local t = d.text
        if type(t) == "function" then t = t() end
        d.b.Text = t
        local a = false
        if d.active then a = d.active() and true or false end
        styleButton(d.b, d.stroke, a)
    end
end

local ord = 0
local function nextOrd() ord = ord + 1 return ord end

local function newPage()
    local sf = Instance.new("ScrollingFrame")
    sf.Size = UDim2.fromScale(1, 1)
    sf.BackgroundTransparency = 1
    sf.BorderSizePixel = 0
    sf.ScrollBarThickness = 4
    sf.ScrollBarImageColor3 = C.sub
    sf.CanvasSize = UDim2.new(0, 0, 0, 0)
    sf.AutomaticCanvasSize = Enum.AutomaticSize.Y
    sf.Visible = false
    sf.Parent = pagesHolder
    local l = Instance.new("UIListLayout")
    l.Padding = UDim.new(0, 8)
    l.SortOrder = Enum.SortOrder.LayoutOrder
    l.Parent = sf
    local p = Instance.new("UIPadding")
    p.PaddingTop = UDim.new(0, 4)
    p.PaddingBottom = UDim.new(0, 14)
    p.PaddingLeft = UDim.new(0, 14)
    p.PaddingRight = UDim.new(0, 18)
    p.Parent = sf
    return sf
end

local function section(page, text)
    local f = Instance.new("Frame")
    f.Size = UDim2.new(1, 0, 0, 26)
    f.BackgroundTransparency = 1
    f.LayoutOrder = nextOrd()
    f.Parent = page
    local t = Instance.new("TextLabel")
    t.Size = UDim2.new(1, 0, 0, 22)
    t.BackgroundTransparency = 1
    t.Text = text
    t.TextColor3 = C.white
    t.Font = Enum.Font.GothamBold
    t.TextSize = 14
    t.TextXAlignment = Enum.TextXAlignment.Left
    t.Parent = f
    local line = Instance.new("Frame")
    line.Size = UDim2.new(1, 0, 0, 1)
    line.Position = UDim2.new(0, 0, 1, -2)
    line.BackgroundColor3 = C.white
    line.BackgroundTransparency = 0.7
    line.BorderSizePixel = 0
    line.Parent = f
end

local function label(page, text, size, bold, rich)
    local t = Instance.new("TextLabel")
    t.Size = UDim2.new(1, 0, 0, 0)
    t.AutomaticSize = Enum.AutomaticSize.Y
    t.BackgroundTransparency = 1
    t.Text = text
    t.RichText = rich and true or false
    t.TextWrapped = true
    t.TextColor3 = bold and C.white or C.sub
    t.Font = bold and Enum.Font.GothamBold or Enum.Font.Gotham
    t.TextSize = size or 13
    t.TextXAlignment = Enum.TextXAlignment.Left
    t.TextYAlignment = Enum.TextYAlignment.Top
    t.LayoutOrder = nextOrd()
    t.Parent = page
    return t
end

local function button(page, text, onClick, isActive)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(1, 0, 0, 34)
    b.BackgroundColor3 = C.tile
    b.TextColor3 = C.white
    b.Font = Enum.Font.GothamBold
    b.TextSize = 13
    b.AutoButtonColor = true
    b.LayoutOrder = nextOrd()
    b.Parent = page
    corner(b, 4)
    local stroke = Instance.new("UIStroke")
    stroke.Color = C.white
    stroke.Thickness = 2
    stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    stroke.Enabled = false
    stroke.Parent = b
    dynButtons[#dynButtons + 1] = { b = b, stroke = stroke, text = text, active = isActive }
    track(b.MouseButton1Click:Connect(function()
        onClick()
        refreshAll()
    end))
    refreshAll()
    return b
end

local function slider(page, cfg)
    -- cfg: name, dot (Color3), min, max, step, range (bool), a (value or low), b (high),
    --      fmt(v) -> text, onChange(a [, b])
    local minV, maxV = cfg.min, cfg.max
    local step = cfg.step or 1
    local isRange = cfg.range and true or false
    local fmt = cfg.fmt or function(v) return v .. " s" end
    local va, vb = cfg.a, cfg.b or cfg.a
    local dotColor = cfg.dot

    local holderF = Instance.new("Frame")
    holderF.Size = UDim2.new(1, 0, 0, 46)
    holderF.BackgroundTransparency = 1
    holderF.LayoutOrder = nextOrd()
    holderF.Parent = page

    local dot = Instance.new("Frame")
    dot.Size = UDim2.fromOffset(12, 12)
    dot.Position = UDim2.fromOffset(0, 4)
    dot.BorderSizePixel = 0
    dot.Visible = dotColor ~= nil
    if dotColor then dot.BackgroundColor3 = dotColor end
    dot.Parent = holderF
    corner(dot, 6)
    local dotStroke = Instance.new("UIStroke")
    dotStroke.Color = Color3.fromRGB(60, 62, 66)
    dotStroke.Thickness = 1
    dotStroke.Parent = dot

    local title = Instance.new("TextLabel")
    title.Position = UDim2.fromOffset(dotColor and 20 or 0, 0)
    title.Size = UDim2.new(1, dotColor and -20 or 0, 0, 20)
    title.BackgroundTransparency = 1
    title.TextColor3 = C.white
    title.Font = Enum.Font.GothamBold
    title.TextSize = 13
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.Parent = holderF

    local trackF = Instance.new("Frame")
    trackF.Position = UDim2.new(0, 0, 0, 30)
    trackF.Size = UDim2.new(1, 0, 0, 8)
    trackF.BackgroundColor3 = C.track
    trackF.BorderSizePixel = 0
    trackF.Parent = holderF
    corner(trackF, 4)
    local fill = Instance.new("Frame")
    fill.BackgroundColor3 = C.tile
    fill.BorderSizePixel = 0
    fill.Parent = trackF
    corner(fill, 4)

    local function makeKnob()
        local k = Instance.new("Frame")
        k.Size = UDim2.fromOffset(16, 16)
        k.AnchorPoint = Vector2.new(0.5, 0.5)
        k.BackgroundColor3 = C.white
        k.BorderSizePixel = 0
        k.Parent = trackF
        corner(k, 8)
        return k
    end
    local knob1 = makeKnob()
    local knob2 = isRange and makeKnob() or nil

    local hit = Instance.new("TextButton")
    hit.Position = UDim2.new(0, -6, 0, 24)
    hit.Size = UDim2.new(1, 12, 0, 20)
    hit.BackgroundTransparency = 1
    hit.Text = ""
    hit.AutoButtonColor = false
    hit.Parent = holderF

    local function snap(v)
        v = minV + math.floor((v - minV) / step + 0.5) * step
        return math.clamp(v, minV, maxV)
    end
    local function render()
        local f1 = (va - minV) / (maxV - minV)
        if isRange then
            local f2 = (vb - minV) / (maxV - minV)
            fill.Position = UDim2.new(f1, 0, 0, 0)
            fill.Size = UDim2.new(f2 - f1, 0, 1, 0)
            knob2.Position = UDim2.new(f2, 0, 0.5, 0)
            title.Text = cfg.name .. ":  " .. fmt(va) .. "  to  " .. fmt(vb)
        else
            fill.Position = UDim2.new(0, 0, 0, 0)
            fill.Size = UDim2.new(f1, 0, 1, 0)
            title.Text = cfg.name .. ":  " .. fmt(va)
        end
        knob1.Position = UDim2.new(f1, 0, 0.5, 0)
    end
    local function valueAtMouse()
        local x = UIS:GetMouseLocation().X
        local rel = math.clamp((x - trackF.AbsolutePosition.X) / math.max(1, trackF.AbsoluteSize.X), 0, 1)
        return snap(minV + rel * (maxV - minV))
    end
    local active = 1
    local function apply()
        local v = valueAtMouse()
        if isRange then
            if active == 1 then va = math.min(v, vb) else vb = math.max(v, va) end
        else
            va = v
        end
        render()
        if isRange then cfg.onChange(va, vb) else cfg.onChange(va) end
    end

    local sliding = false
    track(hit.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 then
            sliding = true
            if isRange then
                local v = valueAtMouse()
                local da, db = math.abs(v - va), math.abs(v - vb)
                if da < db then
                    active = 1
                elseif db < da then
                    active = 2
                else
                    active = (v < va) and 1 or 2
                end
            end
            apply()
        end
    end))
    track(UIS.InputChanged:Connect(function(input)
        if sliding and input.UserInputType == Enum.UserInputType.MouseMovement then apply() end
    end))
    track(UIS.InputEnded:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 then sliding = false end
    end))
    render()
end

---------------------------------------------------------------- pages and menu tiles
local pages = {
    Home = newPage(),
    Fishing = newPage(),
    Test = newPage(),
    Settings = newPage(),
}
local tiles = {}

local function showPage(name)
    currentPage = name
    for k, p in pairs(pages) do p.Visible = (k == name) end
    headerTitle.Text = name
    for k, t in pairs(tiles) do
        t.BackgroundColor3 = (k == name) and C.tileSel or C.tile
    end
end

local tileDefs = {
    { key = "Home", icon = "home", fb = "Home" },
    { key = "Fishing", icon = "rod", fb = "Fish" },
    { key = "Test", icon = "flask", fb = "Test" },
    { key = "Settings", icon = "gear", fb = "Set" },
}
for i, d in ipairs(tileDefs) do
    local t = Instance.new("TextButton")
    t.Size = UDim2.fromOffset(80, 80)
    t.Position = UDim2.fromOffset(5, 4 + (i - 1) * 90)
    t.BackgroundColor3 = C.tile
    t.BorderSizePixel = 0
    t.Text = ""
    t.AutoButtonColor = false
    t.Parent = side
    if assets[d.icon] then
        local img = Instance.new("ImageLabel")
        img.AnchorPoint = Vector2.new(0.5, 0.5)
        img.Position = UDim2.fromScale(0.5, 0.5)
        img.Size = UDim2.fromOffset(54, 54)
        img.BackgroundTransparency = 1
        img.Image = assets[d.icon]
        img.Parent = t
    else
        local lb = Instance.new("TextLabel")
        lb.Size = UDim2.fromScale(1, 1)
        lb.BackgroundTransparency = 1
        lb.Text = d.fb
        lb.TextColor3 = C.white
        lb.Font = Enum.Font.GothamBold
        lb.TextSize = 15
        lb.Parent = t
    end
    tiles[d.key] = t
    track(t.MouseButton1Click:Connect(function() showPage(d.key) end))
end

---------------------------------------------------------------- shared actions
local function toggleRunning()
    Running = not Running
    runId = runId + 1
    if Running then
        resetMove()
        sellDueAt = os.clock() + sellInterval
        state = "Waiting for a bite"
        task.spawn(loop, runId)
    else
        state = "Idle"
        recastEta = nil
    end
    refreshAll()
end

local function doTestCast()
    task.spawn(function()
        for i = 3, 1, -1 do
            state = "Test cast in " .. i .. "s (click into Roblox)"
            task.wait(1)
        end
        state = "Test casting..."
        local ok = cast()
        castMsg = ok and ("Test cast sent (" .. castMode .. ")") or "Test cast failed, see status"
        if ok then state = "Test cast sent" end
    end)
end

local findCheckWindow

local function colorHex(c)
    return string.format("#%02x%02x%02x",
        math.floor(c.R * 255 + 0.5), math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5))
end

---------------------------------------------------------------- HOME
local pHome = pages.Home
section(pHome, "Fishing status")
local bigStatus = label(pHome, "Idle", 18, true)
local infoLbl = label(pHome, "", 13, false, true)
button(pHome, function() return Running and "Stop auto fishing" or "Start auto fishing" end,
    toggleRunning, function() return Running end)

---------------------------------------------------------------- FISHING
local pFish = pages.Fishing
section(pFish, "Auto fishing")
button(pFish, function() return Running and "Stop (casts + completes the minigame)" or "Start (casts + completes the minigame)" end,
    toggleRunning, function() return Running end)
button(pFish, function()
    if listening == "toggle" then return "Press a key..." end
    return "Start/Stop hotkey: " .. binds.toggle.Name .. "  (click to change)"
end, function() listening = "toggle" end, function() return listening == "toggle" end)

section(pFish, "Casting")
button(pFish, "Learn cast (click, then cast once)", function() task.spawn(startLearning) end)
button(pFish, function()
    return "Cast mode: " .. castMode .. (castMode == "Click" and " (needs focus)" or " (may work unfocused)")
end, function()
    local modes = { "Click" }
    if learnedTool then modes[#modes + 1] = "Activate" end
    if learned then modes[#modes + 1] = "Replay" end
    local idx = 1
    for i, m in ipairs(modes) do if m == castMode then idx = i end end
    castMode = modes[idx % #modes + 1]
    if #modes == 1 then castMsg = "Only Click is available: use Learn cast to unlock others" end
end)
button(pFish, function() return "Pond target: " .. pondMode .. "  (click to switch)" end, function()
    pondMode = (pondMode == "Auto") and "Saved" or "Auto"
end)
button(pFish, function()
    return settingPond and "Click the water now..." or "Set pond (then click the water)"
end, function() settingPond = true end, function() return settingPond end)

section(pFish, "Time between catching and casting again")
label(pFish, "A random time inside this range is used before every recast.", 12, false)
slider(pFish, { name = "Wait before casting", min = 5, max = 30, step = 1, range = true,
    a = recastRange.min, b = recastRange.max,
    onChange = function(lo, hi) recastRange.min = lo; recastRange.max = hi end })

section(pFish, "Catch time by rarity")
label(pFish, "A random catch time inside each range is picked for every fish. The rarity comes from the fish icon on the bar.", 12, false)
for _, r in ipairs(RARITIES) do
    slider(pFish, { name = r, dot = RARITY_COLORS[r], min = 1, max = 50, step = 1, range = true,
        a = catchRange[r].min, b = catchRange[r].max,
        onChange = function(lo, hi) catchRange[r].min = lo; catchRange[r].max = hi end })
end

section(pFish, "Auto-sell")
button(pFish, function() return "Auto-sell: " .. (sellEnabled and "ON" or "OFF") end, function()
    sellEnabled = not sellEnabled
    sellDueAt = os.clock() + sellInterval
end, function() return sellEnabled end)
slider(pFish, { name = "Check interval", min = 30, max = 300, step = 15, a = sellInterval,
    fmt = Sell.fmtDur,
    onChange = function(v) sellInterval = v; sellDueAt = os.clock() + v end })
slider(pFish, { name = "Fish quota", min = 1, max = 50, step = 1, a = sellQuota,
    fmt = function(v) return v .. " fish" end,
    onChange = function(v) sellQuota = v end })
label(pFish, "When the timer runs out the bot opens the Fish Bag. If it holds at least the quota, it walks to the fisherman, sells everything, walks back and carries on fishing.", 12, false)

---------------------------------------------------------------- TEST
local pTest = pages.Test
section(pTest, "Cast")
button(pTest, "Test cast now (3s delay)", doTestCast)
button(pTest, "Test pond target (moves the mouse)", function()
    local p = getPondPoint()
    if p and mousemoveabs then
        mousemoveabs(math.floor(p.X), math.floor(p.Y))
        testMsg = "Moved to pond target"
    else
        testMsg = "No pond point: use Set pond or Learn cast"
    end
end)

section(pTest, "Minigame")
button(pTest, function()
    return "Hit mode: " .. hitMode .. (hitMode == "Direct" and " (no cursor)" or " (uses cursor)")
end, function() hitMode = (hitMode == "Direct") and "Cursor" or "Direct" end)
button(pTest, function() return "Cursor safety: " .. P().name .. "  (click to change)" end, function()
    presetIndex = presetIndex % #PRESETS + 1
end)
button(pTest, "Detect rarity now (during a minigame)", function()
    local g = getCircles()
    if not g then testMsg = "Fishing UI not loaded yet: start a minigame first" return end
    local r, icon = detectRarity(g)
    if icon then
        local c = iconColor(icon)
        testMsg = "Rarity: " .. tostring(r) .. "  |  icon colour " .. colorHex(c)
        print("[rarity]", r, icon:GetFullName(), icon.ClassName, colorHex(c))
    else
        testMsg = "No fish icon found under FishingGui.Reel"
    end
end)
button(pTest, "Inspect fishing bar (prints to console)", function()
    local g = getCircles()
    local reel = g and g:FindFirstChild("Reel")
    if not reel then testMsg = "No Reel UI right now: start a minigame first" return end
    for _, o in ipairs(reel:GetDescendants()) do
        if o:IsA("GuiObject") then
            local extra = ""
            if o:IsA("ImageLabel") or o:IsA("ImageButton") then
                extra = " img=" .. tostring(o.Image) .. " tint=" .. colorHex(o.ImageColor3)
            elseif o:IsA("TextLabel") then
                extra = " text=" .. tostring(o.Text) .. " tint=" .. colorHex(o.TextColor3)
            else
                extra = " bg=" .. colorHex(o.BackgroundColor3)
            end
            print("[bar]", o:GetFullName(), o.ClassName, "vis=" .. tostring(o.Visible),
                "size=" .. math.floor(o.AbsoluteSize.X) .. "x" .. math.floor(o.AbsoluteSize.Y), extra)
        end
    end
    testMsg = "Bar details printed to the console"
end)

section(pTest, "Auto-sell steps")
local function sellAlive() return true end
button(pTest, "Open fish bag and read the count", function()
    task.spawn(function()
        local ok, how = Sell.openBag(sellAlive)
        if not ok then testMsg = "Could not open the bag: " .. tostring(how) return end
        local c, m = Sell.readBagCount()
        testMsg = "Bag opened (" .. tostring(how) .. "), count " .. tostring(c) .. "/" .. tostring(m)
    end)
end)
button(pTest, "Close fish bag", function()
    task.spawn(function()
        Sell.closeBag()
        testMsg = Sell.findBagTitle() and "Bag is still showing" or "Bag closed"
    end)
end)
button(pTest, "Find the fisherman prompt", function()
    task.spawn(function()
        local p = Sell.findNpcPrompt()
        if p then
            testMsg = "Prompt: " .. p:GetFullName()
            print("[sell]", p:GetFullName(), p.ActionText, p.ObjectText, p.MaxActivationDistance)
        else
            testMsg = "No fisherman prompt found"
        end
    end)
end)
button(pTest, "Walk to the fisherman and back (no selling)", function()
    task.spawn(function()
        local ok, msg = Sell.walkTrip(sellAlive)
        testMsg = tostring(msg)
    end)
end)
button(pTest, "Run a full sell cycle now (ignores quota)", function()
    task.spawn(function()
        Sell.run(sellAlive, true)
        testMsg = sellMsg ~= "" and sellMsg or "Sell cycle finished"
    end)
end)
button(pTest, "Scan hotbar and tools (prints to console)", function()
    local n = Sell.scanHotbar()
    testMsg = "Hotbar scan printed (" .. n .. " buttons)"
end)

section(pTest, "Fishing Check window")
local checkLbl = label(pTest, "", 13, false, true)
label(pTest, "The script does not answer this check. While it is open the bot pauses, so you answer it yourself and it carries on afterwards.", 12, false)
button(pTest, "Scan for the check window now", function()
    local o = findCheckWindow()
    if o then
        testMsg = "Check window found: " .. o:GetFullName()
        print("[check]", o:GetFullName())
    else
        testMsg = "No check window is open right now"
    end
end)

section(pTest, "Result")
local testLbl = label(pTest, "", 13, false)

---------------------------------------------------------------- SETTINGS
local pSet = pages.Settings
section(pSet, "Keybinds")
button(pSet, function()
    if listening == "hide" then return "Press a key..." end
    return "Show/Hide menu key: " .. binds.hide.Name .. "  (click to change)"
end, function() listening = "hide" end, function() return listening == "hide" end)
label(pSet, "Avoid F9, F10, F11, F12 and Escape: Roblox uses them itself. Escape cancels a rebind.", 12, false)

section(pSet, "Script")
local unloadArmed = false
button(pSet, function() return unloadArmed and "Click again to unload" or "Unload script" end, function()
    if unloadArmed then
        if getgenv and getgenv().__FishHelperCleanup then
            getgenv().__FishHelperCleanup()
        end
    else
        unloadArmed = true
        task.delay(3, function() unloadArmed = false end)
    end
end, function() return unloadArmed end)

---------------------------------------------------------------- fishing check detector (pause only)
local function checkVisible(o)
    local p = o
    while p and p ~= PlayerGui do
        if p:IsA("GuiObject") and not p.Visible then return false end
        if p:IsA("ScreenGui") and not p.Enabled then return false end
        p = p.Parent
    end
    return true
end

findCheckWindow = function()
    for _, o in ipairs(PlayerGui:GetDescendants()) do
        if o:IsA("TextLabel") and not o:IsDescendantOf(gui) then
            local ok, txt = pcall(function() return o.Text end)
            if ok and type(txt) == "string" and txt:lower():find("fishing check", 1, true)
                and checkVisible(o) then
                return o
            end
        end
    end
    return nil
end

task.spawn(function()
    while gui.Parent do
        checkOpen = findCheckWindow() ~= nil
        task.wait(1)
    end
end)

---------------------------------------------------------------- status refresh
task.spawn(function()
    while gui.Parent do
        local pondTxt = "none saved"
        if PondSaved then
            pondTxt = "saved (" .. math.floor(PondSaved.X) .. ", " .. math.floor(PondSaved.Y) .. ")"
        end
        local g = getCircles()
        bigStatus.Text = state

        local rarityTxt = "-"
        if lastRarity and mgStart then
            rarityTxt = string.format("<font color='%s'>%s</font> (target %.0f s)",
                colorHex(RARITY_COLORS[lastRarity]), lastRarity, mgTarget or 0)
        elseif mgStart then
            rarityTxt = "not detected (using Common)"
        end
        local barTxt = (mgStart and lastProgress) and (math.floor(lastProgress * 100 + 0.5) .. "%") or "-"
        local nextTxt = recastEta and (math.ceil(recastEta) .. " s") or "-"
        local sellEtaTxt = (sellDueAt and Running) and Sell.fmtDur(math.max(0, sellDueAt - os.clock())) or "-"
        local bagTxt = lastBagCount and tostring(lastBagCount) or "-"
        local lines = {
            "Bot: " .. (Running and "<font color='#a8f0b8'>running</font>" or "<font color='#ffb8b8'>stopped</font>")
                .. "  (" .. binds.toggle.Name .. " to toggle)",
            "Fish: " .. rarityTxt,
            "Catch bar: " .. barTxt,
            "Hits fired: " .. hitCount,
            "Next cast in: " .. nextTxt,
            "Auto-sell: " .. (sellEnabled and ("on, next bag check in " .. sellEtaTxt .. ", last count " .. bagTxt) or "off"),
            "Cast: " .. castMode .. "  |  Pond: " .. pondMode .. " / " .. pondTxt,
            "Fishing UI: " .. (g and "found" or "not loaded yet"),
        }
        if checkOpen then
            lines[#lines + 1] = "<font color='#ffb8b8'>Fishing Check is open: answer it yourself</font>"
        end
        if castMsg ~= "" then lines[#lines + 1] = castMsg end
        if sellMsg ~= "" then lines[#lines + 1] = sellMsg end
        infoLbl.Text = table.concat(lines, "\n")

        checkLbl.Text = "Check window: " .. (checkOpen
            and "<font color='#ffb8b8'>OPEN (bot paused)</font>" or "not showing")
        testLbl.Text = testMsg ~= "" and testMsg or "-"
        refreshAll()
        task.wait(0.2)
    end
end)

---------------------------------------------------------------- keys + pond capture
track(UIS.InputBegan:Connect(function(input, processed)
    if listening and input.UserInputType == Enum.UserInputType.Keyboard then
        if input.KeyCode ~= Enum.KeyCode.Escape then
            binds[listening] = input.KeyCode
        end
        listening = nil
        refreshAll()
        return
    end
    if settingPond and input.UserInputType == Enum.UserInputType.MouseButton1 and not processed then
        PondSaved = UIS:GetMouseLocation()
        learnedWorld = nil
        pcall(function() learnedWorld = Player:GetMouse().Hit.Position end)
        pondMode = "Saved"
        settingPond = false
        refreshAll()
        return
    end
    if processed then return end
    if input.KeyCode == binds.toggle then
        toggleRunning()
    elseif input.KeyCode == binds.hide and uiReady then
        holder.Visible = not holder.Visible
    end
end))

---------------------------------------------------------------- intro
local INTRO_TIME = 5

local function playIntro(done)
    local overlay = Instance.new("Frame")
    overlay.Size = UDim2.fromScale(1, 1)
    overlay.BackgroundColor3 = Color3.new(0, 0, 0)
    overlay.BackgroundTransparency = 1
    overlay.BorderSizePixel = 0
    overlay.ZIndex = 50
    overlay.Parent = gui

    local cam = workspace.CurrentCamera
    local vs = cam and cam.ViewportSize or Vector2.new(1280, 720)
    local W = math.clamp(vs.X * 0.5, 320, 840)
    local H = W * 135 / 720
    local items = {}

    if titleAsset then
        local N = 72
        local sw = W / N
        for i = 0, N - 1 do
            local s = Instance.new("ImageLabel")
            s.BackgroundTransparency = 1
            s.BorderSizePixel = 0
            s.Image = titleAsset
            s.ImageRectOffset = Vector2.new(i * 10, 0)
            s.ImageRectSize = Vector2.new(10, 135)
            s.Size = UDim2.fromOffset(sw + 1, H)
            s.ImageTransparency = 1
            s.ZIndex = 51
            s.Parent = overlay
            items[#items + 1] = { obj = s, x = -W / 2 + i * sw, base = -H / 2, phase = i, img = true }
        end
    else
        local text = "Fishing Helper"
        local font = Enum.Font.GothamBold
        pcall(function() font = Enum.Font.Fondamento end)
        local cw = W / #text
        for i = 1, #text do
            local l = Instance.new("TextLabel")
            l.BackgroundTransparency = 1
            l.Text = text:sub(i, i)
            l.Font = font
            l.TextSize = math.floor(H * 0.8)
            l.TextColor3 = Color3.new(1, 1, 1)
            l.TextStrokeColor3 = Color3.fromRGB(70, 70, 70)
            l.TextStrokeTransparency = 1
            l.TextTransparency = 1
            l.Size = UDim2.fromOffset(cw, H)
            l.ZIndex = 51
            l.Parent = overlay
            items[#items + 1] = { obj = l, x = -W / 2 + (i - 1) * cw, base = -H / 2, phase = i * 4, img = false }
        end
    end

    local t0 = os.clock()
    local conn
    conn = RunService.RenderStepped:Connect(function()
        local t = os.clock() - t0
        if t >= INTRO_TIME then
            conn:Disconnect()
            overlay:Destroy()
            done()
            return
        end
        local alpha
        if t < 0.6 then
            alpha = t / 0.6
        elseif t > INTRO_TIME - 0.9 then
            alpha = (INTRO_TIME - t) / 0.9
        else
            alpha = 1
        end
        local amp = H * 0.07
        overlay.BackgroundTransparency = 1 - 0.25 * alpha
        for _, it in ipairs(items) do
            it.obj.Position = UDim2.new(0.5, it.x, 0.5, it.base + math.sin(t * 4.2 + it.phase * 0.22) * amp)
            if it.img then
                it.obj.ImageTransparency = 1 - alpha
            else
                it.obj.TextTransparency = 1 - alpha
                it.obj.TextStrokeTransparency = 1 - alpha
            end
        end
    end)
    track(conn)
end

---------------------------------------------------------------- unload
if getgenv then
    getgenv().__FishHelperCleanup = function()
        Running = false
        runId = runId + 1
        for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
        gui:Destroy()
        getgenv().__FishHelperCleanup = nil
        print("[FishHelper] unloaded")
    end
end

showPage("Home")
refreshAll()
playIntro(function()
    holder.Visible = true
    uiReady = true
end)
print("[FishHelper] GUI built. Open Fishing > Learn cast, cast once, try Test > Test cast, then Start.")