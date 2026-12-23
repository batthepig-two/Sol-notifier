--[[
Sol's RNG Fishing Discovery Scraper — GUI edition
Standalone temporary diagnostic. Run separately from Sols_notifier.lua.

START: begin/resume recording. STOP: stop and save.
DOWNLOAD TXT: save SolsNotifier/fishing_discovery.txt and copy report to clipboard if supported.

Passive observation only: this script does not invoke remotes, cast, catch, or sell.
]]
if not game:IsLoaded() then game.Loaded:Wait() end
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CoreGui = game:GetService("CoreGui")
local UIS = game:GetService("UserInputService")
local player = Players.LocalPlayer
while not player do task.wait(0.2); player = Players.LocalPlayer end
local playerGui = player:WaitForChild("PlayerGui")

local DIR, FILE = "SolsNotifier", "SolsNotifier/fishing_discovery.txt"
local SCAN_INTERVAL, MAX_INSTANCES, MAX_LINES = 3, 6000, 2500
local env = (getgenv and getgenv()) or _G
if env.SolsFishingScraper and env.SolsFishingScraper.destroy then pcall(env.SolsFishingScraper.destroy) end
local lines, seen, connections = {}, {}, {}
local recording, destroyed, scanBusy = false, false, false
local startedAt, elapsedBeforeStart, lastScan = 0, 0, 0
local keywords = {"fish","fishing","rod","cast","bait","hook","catch","sell","inventory","pond","lake","bobber","reel","aquarium","merchant","shop"}

local function relevant(s)
    s = tostring(s or ""):lower()
    for _, word in ipairs(keywords) do if s:find(word, 1, true) then return true end end
    return false
end
local function clean(s)
    s = tostring(s or ""):gsub("[%c]", " ")
    if #s > 220 then s = s:sub(1, 220) .. "..." end
    return s
end
local function pathOf(obj)
    local ok, result = pcall(function() return obj:GetFullName() end)
    return ok and result or tostring(obj.Name)
end
local function elapsed()
    return elapsedBeforeStart + (recording and (os.clock() - startedAt) or 0)
end
local function emit(kind, message)
    if recording and #lines < MAX_LINES then
        lines[#lines + 1] = string.format("[%05.1fs] %-12s %s", elapsed(), kind, clean(message))
    end
end
local function reportText()
    local header = {"Sol's RNG Fishing Discovery Report", "Generated: " .. os.date("%Y-%m-%d %H:%M:%S"),
        "PlaceId: " .. tostring(game.PlaceId), "Recorded seconds: " .. string.format("%.1f", elapsed()),
        "Entries: " .. tostring(#lines), string.rep("-", 64)}
    return table.concat(header, "\n") .. "\n" .. table.concat(lines, "\n") .. "\n"
end
local function saveReport()
    if not writefile then return false, "writefile unavailable in this executor" end
    if makefolder and isfolder then pcall(function() if not isfolder(DIR) then makefolder(DIR) end end) end
    local ok, err = pcall(function() writefile(FILE, reportText()) end)
    return ok, ok and FILE or tostring(err)
end
local function valueType(v)
    local ok, t = pcall(function() return typeof(v) end)
    return ok and t or type(v)
end
local function argSummary(...)
    local args, out = {...}, {}
    for i = 1, math.min(#args, 8) do
        local v, t = args[i], valueType(args[i])
        if t == "Instance" then out[#out + 1] = "arg"..i.."=Instance("..clean(pathOf(v))..")"
        elseif t == "string" then
            local s = clean(v); if #s > 80 then s = s:sub(1,80).."..." end
            out[#out + 1] = "arg"..i.."=string("..s..")"
        else out[#out + 1] = "arg"..i.."="..t end
    end
    return table.concat(out, ", ")
end
local function addConnection(c) connections[#connections + 1] = c end

local function describeInstance(obj, source)
    local cls, p, name = obj.ClassName, pathOf(obj), obj.Name
    if cls == "RemoteEvent" or cls == "RemoteFunction" or cls == "BindableEvent" or cls == "BindableFunction" then
        if relevant(name .. " " .. p) then
            if not seen["REMOTE|"..p] then
                seen["REMOTE|"..p] = true; emit("REMOTE", cls .. " " .. p .. " [" .. source .. "]")
            end
            if cls == "RemoteEvent" and not seen["LISTEN|"..p] then
                seen["LISTEN|"..p] = true
                local ok, conn = pcall(function() return obj.OnClientEvent:Connect(function(...) emit("REMOTE_RX", name .. " {" .. argSummary(...) .. "}") end) end)
                if ok and conn then addConnection(conn) end
            end
        end
    end
    if cls == "TextLabel" or cls == "TextButton" or cls == "TextBox" then
        local ok, txt = pcall(function() return obj.Text end)
        if ok and relevant(name .. " " .. tostring(txt)) then
            if not seen["GUI|"..p] then seen["GUI|"..p] = true; emit("GUI_TEXT", cls .. " " .. p .. ' text="' .. clean(txt) .. '"') end
            if not seen["TEXTWATCH|"..p] then
                seen["TEXTWATCH|"..p] = true
                local good, conn = pcall(function()
                    return obj:GetPropertyChangedSignal("Text"):Connect(function()
                        if recording and relevant(obj.Text) then emit("TEXT_CHANGE", p .. ' text="' .. clean(obj.Text) .. '"') end
                    end)
                end)
                if good and conn then addConnection(conn) end
            end
        end
    elseif cls == "ProximityPrompt" then
        local ok, promptText = pcall(function() return obj.ActionText .. " / " .. obj.ObjectText end)
        if ok and relevant(name .. " " .. promptText) and not seen["PROMPT|"..p] then
            seen["PROMPT|"..p] = true; emit("PROMPT", p .. ' "' .. clean(promptText) .. '"')
        end
    end
end
local function scanRoot(root, source)
    if not recording or scanBusy then return end
    scanBusy = true
    local ok, descendants = pcall(function() return root:GetDescendants() end)
    if ok then
        local count = math.min(#descendants, MAX_INSTANCES)
        for i = 1, count do if not recording then break end; pcall(describeInstance, descendants[i], source) end
        emit("SCAN", source .. ": " .. tostring(count) .. " descendants checked")
    else emit("SCAN_ERROR", source .. ": GetDescendants failed") end
    scanBusy = false
end

-- Build compact draggable panel.
local gui = Instance.new("ScreenGui")
gui.Name, gui.ResetOnSpawn, gui.ZIndexBehavior = "SolsFishingDiscoveryGui", false, Enum.ZIndexBehavior.Sibling
local parented = false
pcall(function() if gethui then gui.Parent = gethui(); parented = true end end)
if not parented then pcall(function() gui.Parent = CoreGui; parented = true end) end
if not parented then gui.Parent = playerGui end
local frame = Instance.new("Frame")
frame.Size, frame.Position = UDim2.fromOffset(250, 174), UDim2.new(0.5, -125, 0.18, 0)
frame.BackgroundColor3, frame.BorderSizePixel = Color3.fromRGB(25,27,34), 0
frame.Parent = gui
Instance.new("UICorner", frame).CornerRadius = UDim.new(0,10)
local stroke = Instance.new("UIStroke"); stroke.Color = Color3.fromRGB(75,82,100); stroke.Parent = frame
local title = Instance.new("TextLabel")
title.BackgroundTransparency, title.Position, title.Size = 1, UDim2.fromOffset(12,7), UDim2.new(1,-24,0,24)
title.Font, title.Text, title.TextColor3, title.TextSize = Enum.Font.GothamBold, "Fishing Discovery", Color3.fromRGB(240,242,248), 15
title.TextXAlignment, title.Parent = Enum.TextXAlignment.Left, frame
local status = Instance.new("TextLabel")
status.BackgroundTransparency, status.Position, status.Size = 1, UDim2.fromOffset(12,33), UDim2.new(1,-24,0,20)
status.Font, status.Text, status.TextColor3, status.TextSize = Enum.Font.Gotham, "Status: idle", Color3.fromRGB(190,196,210), 11
status.TextXAlignment, status.Parent = Enum.TextXAlignment.Left, frame
local function setStatus(message)
    status.Text = message or ("Status: " .. (recording and "RECORDING" or "stopped") .. " | " .. #lines .. " entries")
end
local function button(label, x, y, w, callback, color)
    local b = Instance.new("TextButton")
    b.Size, b.Position = UDim2.fromOffset(w,34), UDim2.fromOffset(x,y)
    b.BackgroundColor3, b.BorderSizePixel = color, 0
    b.Font, b.Text, b.TextColor3, b.TextSize = Enum.Font.GothamBold, label, Color3.new(1,1,1), 11
    b.Parent = frame; Instance.new("UICorner", b).CornerRadius = UDim.new(0,7)
    b.Activated:Connect(callback); return b
end
button("START", 12, 61, 108, function()
    if recording then return end
    recording, startedAt = true, os.clock()
    emit("START", "Recording started.")
    scanRoot(playerGui, "PlayerGui"); scanRoot(ReplicatedStorage, "ReplicatedStorage")
    lastScan = os.clock(); setStatus()
end, Color3.fromRGB(34,130,83))
button("STOP", 130, 61, 108, function()
    if not recording then return end
    emit("STOP", "Recording stopped by user.")
    elapsedBeforeStart = elapsed(); recording = false
    local ok, result = saveReport()
    setStatus(ok and ("Saved: " .. result) or ("Save failed: " .. result))
end, Color3.fromRGB(160,61,65))
button("DOWNLOAD TXT", 12, 105, 226, function()
    if recording then emit("EXPORT", "Report exported while recording.") end
    local ok, result = saveReport()
    local clip = setclipboard or toclipboard or (Clipboard and Clipboard.set)
    local copied = false
    if clip then copied = pcall(function() clip(reportText()) end) end
    setStatus(ok and ("Saved: " .. result .. (copied and " | copied" or "")) or ("Export error: " .. result))
end, Color3.fromRGB(65,91,145))
button("CLOSE", 12, 147, 226, function()
    if recording then emit("STOP", "Recording stopped because GUI was closed."); elapsedBeforeStart = elapsed(); recording = false; saveReport() end
    destroyed = true
    for _, c in ipairs(connections) do pcall(function() c:Disconnect() end) end
    pcall(function() gui:Destroy() end)
    if env.SolsFishingScraper then env.SolsFishingScraper.alive = false end
end, Color3.fromRGB(75,78,88))

-- Drag using the title bar.
local dragging, dragStart, startPos = false, nil, nil
 title.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging, dragStart, startPos = true, input.Position, frame.Position
    end
end)
title.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseButton1 then dragging = false end
end)
UIS.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseMovement) then
        local delta = input.Position - dragStart
        frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
    end
end)
env.SolsFishingScraper = {alive = true, destroy = function()
    destroyed, recording = true, false
    for _, c in ipairs(connections) do pcall(function() c:Disconnect() end) end
    pcall(function() gui:Destroy() end)
end}
task.spawn(function()
    while not destroyed do
        task.wait(1)
        if recording and os.clock() - lastScan >= SCAN_INTERVAL then
            lastScan = os.clock(); scanRoot(playerGui, "PlayerGui"); scanRoot(ReplicatedStorage, "ReplicatedStorage")
        end
        if recording and #lines >= MAX_LINES then
            elapsedBeforeStart = elapsed(); recording = false; saveReport(); setStatus("Stopped: report reached entry limit")
        elseif not recording and not destroyed then setStatus() end
    end
end)
setStatus("Status: idle | press START")
print("[Fishing scraper] GUI ready. Press START to record.")
