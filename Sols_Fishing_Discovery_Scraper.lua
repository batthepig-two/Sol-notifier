--[[
Sol's RNG fishing discovery scraper (standalone / temporary)
Purpose: passively map fishing-related UI and replicated remote names, and
record visible fishing-related UI text changes / server-to-client RemoteEvent
signals while you manually test the fishing flow.

Output: SolsNotifier/fishing_discovery.txt (Delta workspace)
This does NOT invoke remotes, cast, catch, sell, or modify game state.
Run this separately from Sols_notifier.lua. Stop it by re-executing the
script only if your executor supports task cancellation, or simply leave
the 3-minute run to finish.
]]

if not game:IsLoaded() then game.Loaded:Wait() end

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")
local player = Players.LocalPlayer
while not player do task.wait(0.2); player = Players.LocalPlayer end
local playerGui = player:WaitForChild("PlayerGui")

local folder = "SolsNotifier"
local filename = folder .. "/fishing_discovery.txt"
local DURATION = 180
local SCAN_INTERVAL = 3
local MAX_INSTANCES = 6000
local MAX_LINES = 1200

local function ensureFolder()
    if makefolder and isfolder then
        pcall(function()
            if not isfolder(folder) then makefolder(folder) end
        end)
    end
end

local lines = {}
local seen = {}
local connections = {}
local started = os.clock()
local stopped = false

local keywords = {
    "fish", "fishing", "rod", "cast", "bait", "hook", "catch",
    "sell", "inventory", "pond", "lake", "bobber", "reel",
    "aquarium", "merchant", "shop"
}

local function relevant(s)
    s = tostring(s or ""):lower()
    for _, word in ipairs(keywords) do
        if s:find(word, 1, true) then return true end
    end
    return false
end

local function clean(s)
    s = tostring(s or "")
    s = s:gsub("[%c]", " ")
    if #s > 220 then s = s:sub(1, 220) .. "..." end
    return s
end

local function pathOf(obj)
    local ok, result = pcall(function() return obj:GetFullName() end)
    return ok and result or obj.Name
end

local function emit(kind, message)
    if stopped or #lines >= MAX_LINES then return end
    local elapsed = math.floor(os.clock() - started)
    lines[#lines + 1] = string.format("[%03ds] %-12s %s", elapsed, kind, clean(message))
end

local function flush()
    ensureFolder()
    local body = table.concat(lines, "\n") .. "\n"
    if writefile then
        pcall(function() writefile(filename, body) end)
    elseif appendfile then
        pcall(function() appendfile(filename, body) end)
    end
end

local function valueType(v)
    local ok, t = pcall(function() return typeof(v) end)
    return ok and t or type(v)
end

local function argSummary(...)
    local args = {...}
    local out = {}
    for i = 1, math.min(#args, 8) do
        local v = args[i]
        local t = valueType(v)
        if t == "Instance" then
            out[#out + 1] = "arg" .. i .. "=Instance(" .. clean(pathOf(v)) .. ")"
        elseif t == "string" then
            -- Keep only short strings that look like labels/state names.
            local s = clean(v)
            if #s > 80 then s = s:sub(1, 80) .. "..." end
            out[#out + 1] = "arg" .. i .. "=string(" .. s .. ")"
        else
            out[#out + 1] = "arg" .. i .. "=" .. t
        end
    end
    return table.concat(out, ", ")
end

local function describeInstance(obj, source)
    local cls = obj.ClassName
    local p = pathOf(obj)
    local name = obj.Name
    if cls == "RemoteEvent" or cls == "RemoteFunction" or cls == "BindableEvent" or cls == "BindableFunction" then
        if relevant(name .. " " .. p) then
            local key = "REMOTE|" .. p
            if not seen[key] then
                seen[key] = true
                emit("REMOTE", cls .. " " .. p .. " [" .. source .. "]")
            end
            if cls == "RemoteEvent" and not seen["LISTEN|" .. p] then
                seen["LISTEN|" .. p] = true
                local ok, conn = pcall(function()
                    return obj.OnClientEvent:Connect(function(...)
                        emit("REMOTE_RX", name .. " {" .. argSummary(...) .. "}")
                        flush()
                    end)
                end)
                if ok and conn then connections[#connections + 1] = conn end
            end
        end
    end

    if cls == "TextLabel" or cls == "TextButton" or cls == "TextBox" then
        local ok, txt = pcall(function() return obj.Text end)
        if ok and relevant(name .. " " .. tostring(txt)) then
            local key = "GUI|" .. p
            if not seen[key] then
                seen[key] = true
                emit("GUI_TEXT", cls .. " " .. p .. ' text="' .. clean(txt) .. '"')
            end
            if not seen["TEXTWATCH|" .. p] then
                seen["TEXTWATCH|" .. p] = true
                local good, conn = pcall(function()
                    return obj:GetPropertyChangedSignal("Text"):Connect(function()
                        local t = obj.Text
                        if relevant(t) then
                            emit("TEXT_CHANGE", p .. ' text="' .. clean(t) .. '"')
                            flush()
                        end
                    end)
                end)
                if good and conn then connections[#connections + 1] = conn end
            end
        end
    elseif cls == "ProximityPrompt" then
        local ok, text = pcall(function()
            return obj.ActionText .. " / " .. obj.ObjectText
        end)
        if ok and relevant(name .. " " .. text) then
            local key = "PROMPT|" .. p
            if not seen[key] then
                seen[key] = true
                emit("PROMPT", p .. ' "' .. clean(text) .. '"')
            end
        end
    end
end

emit("START", "Fishing discovery scraper started; passive observation only.")
emit("PLAYER", "PlayerGui and ReplicatedStorage scan begins.")
emit("PLACE", "PlaceId=" .. tostring(game.PlaceId) .. " | JobId omitted")

local function scan(root, source)
    local ok, descendants = pcall(function() return root:GetDescendants() end)
    if not ok then
        emit("SCAN_ERROR", source .. ": GetDescendants failed")
        return
    end
    local count = math.min(#descendants, MAX_INSTANCES)
    for i = 1, count do
        if stopped then break end
        pcall(describeInstance, descendants[i], source)
    end
    emit("SCAN", source .. ": " .. tostring(count) .. " descendants checked")
end

scan(playerGui, "PlayerGui")
scan(ReplicatedStorage, "ReplicatedStorage")
flush()

-- Re-scan periodically for dynamically-created fishing UI/remotes.
local lastScan = 0
while os.clock() - started < DURATION and #lines < MAX_LINES do
    task.wait(1)
    if os.clock() - lastScan >= SCAN_INTERVAL then
        lastScan = os.clock()
        scan(playerGui, "PlayerGui")
        scan(ReplicatedStorage, "ReplicatedStorage")
        flush()
    end
end

stopped = true
for _, conn in ipairs(connections) do pcall(function() conn:Disconnect() end) end
emit("DONE", "Finished 180-second observation window.")
flush()

if setclipboard then
    pcall(function() setclipboard(table.concat(lines, "\n")) end)
elseif toclipboard then
    pcall(function() toclipboard(table.concat(lines, "\n")) end)
end

print("[Fishing scraper] Finished. Report: " .. filename)
