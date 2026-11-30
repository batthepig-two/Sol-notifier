--[[
  Sol's RNG Notifier v2  (Delta executor)

  Biome + merchant Discord pings, live merchant shop page (name, time left, trades + cost),
  potato mode, auto-reload after teleport/rejoin, auto-rejoin on disconnect, stats, anti-AFK.

  Detection sources (verified against scraper logs):
    Biome    : PlayerGui.MainInterface.TextLabel.TextLabel  ("[ SNOWY ]", "[ NORMAL ]")
               + system chat "[Snowy]: ..." and the "biome started/ended" log line
    Merchant : remote ReplicatedStorage.Remote.Merchant.MerchantSpawned
               (merchant_name, life_time, product_list)  + chat "[Merchant]: Rin has arrived..."
    Rolls    : Player attribute "Rolls"

  Files are saved in  <executor workspace>/SolsNotifier/
  Never put your webhook URL in this file or in a public repo. Enter it in the Webhook tab.
]]

if not game:IsLoaded() then game.Loaded:Wait() end

local env = (getgenv and getgenv()) or _G

---------------------------------------------------------------------
-- Services / executor functions
---------------------------------------------------------------------
local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local UIS = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local TextChatService = game:GetService("TextChatService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")
local TeleportService = game:GetService("TeleportService")
local GuiService = game:GetService("GuiService")

local player = Players.LocalPlayer
while not player do task.wait(0.2) player = Players.LocalPlayer end
local pg = player:WaitForChild("PlayerGui")

local httpRequest = (syn and syn.request) or (http and http.request) or http_request
    or request or (fluxus and fluxus.request)
local queueTp = queue_on_teleport or (syn and syn.queue_on_teleport)
    or (fluxus and fluxus.queue_on_teleport)
local clipFn = setclipboard or toclipboard or (Clipboard and Clipboard.set)

---------------------------------------------------------------------
-- Persistence
---------------------------------------------------------------------
local DIR = "SolsNotifier"
local MAIN_FILE = DIR .. "/main.lua"

local function ensureDir()
    if makefolder and isfolder and not isfolder(DIR) then pcall(makefolder, DIR) end
end

local function readJson(name)
    if not (isfile and readfile) then return nil end
    local ok, res = pcall(function()
        local p = DIR .. "/" .. name
        if isfile(p) then return HttpService:JSONDecode(readfile(p)) end
    end)
    if ok then return res end
    return nil
end

local function writeJson(name, t)
    if not writefile then return end
    ensureDir()
    pcall(function() writefile(DIR .. "/" .. name, HttpService:JSONEncode(t)) end)
end

local function writeText(name, text)
    if not writefile then return end
    ensureDir()
    pcall(function() writefile(DIR .. "/" .. name, text) end)
end

local function appendText(name, text)
    if not (appendfile or writefile) then return end
    ensureDir()
    pcall(function()
        if appendfile then appendfile(DIR .. "/" .. name, text)
        else writefile(DIR .. "/" .. name, text) end
    end)
end

local function merge(dst, src)
    for k, v in pairs(src) do
        if type(v) == "table" and type(dst[k]) == "table" then
            merge(dst[k], v)
        else
            dst[k] = v
        end
    end
    return dst
end

local BIOME_DEFAULTS = {
    { "WINDY", false }, { "RAINY", false }, { "SNOWY", false },
    { "SAND STORM", true }, { "HELL", true }, { "STARFALL", true },
    { "HEAVEN", true }, { "CORRUPTION", true }, { "NULL", true },
    { "GLITCHED", true }, { "DREAMSPACE", true }, { "CYBERSPACE", true },
}

local cfg = {
    webhook = "",
    privateServer = "",
    biomeRole = "",
    merchantRole = "",
    scriptUrl = "",
    -- core toggles
    antiAfk = true,
    autoReload = true,
    autoRejoin = true,
    rejoinDelay = 6,
    sendBiomeEnd = false,
    sendOnline = true,
    debugChat = false,
    minimized = false,
    userClosed = false,
    -- merchant scan toggles
    autoScan = true,
    scanInWebhook = true,
    captureRaw = true,
    -- potato mode (master + parts)
    potato = false,
    pParticles = true,
    pLights = true,
    pTerrain = true,
    pQuality = true,
    pTextures = false,
    pFps = false,
    fpsCap = 20,
    pNo3D = false,
    biomes = {},
    merchants = {
        Mari   = { notify = true, ping = true },
        Jester = { notify = true, ping = true },
        Rin    = { notify = true, ping = true },
    },
}
for _, b in ipairs(BIOME_DEFAULTS) do
    cfg.biomes[b[1]] = { notify = true, ping = b[2] }
end
do
    local saved = readJson("config.json")
    if saved then merge(cfg, saved) end
end

local function saveCfg() writeJson("config.json", cfg) end

-- A teleport-queued relaunch should not resurrect a script the user closed.
if env.SOLS_QUEUED and cfg.userClosed then return end
cfg.userClosed = false
-- If we were started by the repo loader, remember where we came from (used for auto-reload).
if type(env.SOLS_URL) == "string" and env.SOLS_URL ~= "" then cfg.scriptUrl = env.SOLS_URL end
saveCfg()

-- Stats
local now0 = os.time()
local S = readJson("stats.json") or {}
S.life = S.life or { biomes = {}, merchants = {} }
S.life.biomes = S.life.biomes or {}
S.life.merchants = S.life.merchants or {}
S.log = S.log or {}
if not S.ses or (now0 - (S.ses.lastBeat or 0)) > 900 then
    S.ses = { start = now0, active = 0, biomes = {}, merchants = {}, lastBeat = now0 }
end
S.ses.biomes = S.ses.biomes or {}
S.ses.merchants = S.ses.merchants or {}

local function saveStats() writeJson("stats.json", S) end

---------------------------------------------------------------------
-- Single-instance guard + connection tracking
---------------------------------------------------------------------
if env.SolsNotifier then
    if env.SolsNotifier.alive and (os.clock() - env.SolsNotifier.born) < 8 then return end
    pcall(env.SolsNotifier.destroy)
end

local conns = {}
local alive = true
local function track(c) conns[#conns + 1] = c return c end

---------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------
local function titleCase(s)
    s = tostring(s):lower()
    return (s:gsub("(%a)(%w*)", function(a, b) return a:upper() .. b end))
end

local function fmt(n)
    n = math.floor((n or 0) + 0.5)
    local s, k = tostring(n), 0
    repeat
        s, k = s:gsub("^(-?%d+)(%d%d%d)", "%1,%2")
    until k == 0
    return s
end

local function fmtDur(sec)
    sec = math.floor(sec or 0)
    return string.format("%dh %02dm", math.floor(sec / 3600), math.floor((sec % 3600) / 60))
end

local function fmtClock(sec)
    sec = math.max(0, math.floor(sec or 0))
    return string.format("%d:%02d", math.floor(sec / 60), sec % 60)
end

local function bump(t, k) t[k] = (t[k] or 0) + 1 end

local function normalizeRole(r)
    r = (tostring(r or ""):gsub("%s", ""))
    if r == "" then return nil end
    if r:match("^%d+$") then return "<@&" .. r .. ">" end
    return r
end

local function getRolls()
    local v = player:GetAttribute("Rolls")
    if type(v) == "number" then return v end
    local ls = player:FindFirstChild("leaderstats")
    local r = ls and ls:FindFirstChild("Rolls")
    if r and type(r.Value) == "number" then return r.Value end
    return nil
end

local function serializeFull(v, ind, seen)
    ind = ind or 0
    seen = seen or {}
    local t = typeof and typeof(v) or type(v)
    if t == "table" then
        if seen[v] then return "{<cycle>}" end
        if ind > 8 then return "{...}" end
        seen[v] = true
        local pad = string.rep("  ", ind + 1)
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        local out = {}
        for _, k in ipairs(keys) do
            out[#out + 1] = pad .. tostring(k) .. " = " .. serializeFull(v[k], ind + 1, seen)
        end
        seen[v] = nil
        if #out == 0 then return "{}" end
        return "{\n" .. table.concat(out, "\n") .. "\n" .. string.rep("  ", ind) .. "}"
    elseif t == "string" then
        return '"' .. v .. '"'
    elseif t == "Instance" then
        return "<" .. v:GetFullName() .. ">"
    else
        return tostring(v)
    end
end

---------------------------------------------------------------------
-- Logging (forward declared UI hooks)
---------------------------------------------------------------------
local refreshLog = function() end
local refreshStats = function() end
local rebuildBiomes, rebuildMerchants
local rebuildShop = function() end
local updateShopTimes = function() end

local function addLog(msg)
    local line = os.date("%H:%M:%S") .. "  " .. msg
    table.insert(S.log, 1, line)
    while #S.log > 120 do table.remove(S.log) end
    refreshLog()
end

---------------------------------------------------------------------
-- Discord
---------------------------------------------------------------------
local function webhookValid()
    return cfg.webhook:match("^https://[%w%.]*discord%.com/api/webhooks/")
        or cfg.webhook:match("^https://[%w%.]*discordapp%.com/api/webhooks/")
end

local function joinInfo()
    if cfg.privateServer ~= "" then return cfg.privateServer end
    local url = ("https://www.roblox.com/games/start?placeId=%d&gameInstanceId=%s"):format(game.PlaceId, game.JobId)
    return ("[Join server](%s)\n`JobId: %s`"):format(url, game.JobId)
end

local function sendEmbed(title, desc, color, content, fields)
    if not httpRequest then addLog("Executor has no HTTP request function") return end
    if not webhookValid() then addLog("Webhook URL missing/invalid (Webhook tab)") return end
    local payload = {
        username = "Sol's RNG Notifier",
        content = content,
        allowed_mentions = { parse = { "roles", "users", "everyone" } },
        embeds = { {
            title = title,
            description = desc,
            color = color or 0x5865F2,
            fields = fields,
            footer = { text = player.Name .. " • " .. game.JobId:sub(1, 8) },
            timestamp = DateTime.now():ToIsoDate(),
        } },
    }
    task.spawn(function()
        local ok, res = pcall(httpRequest, {
            Url = cfg.webhook,
            Method = "POST",
            Headers = { ["Content-Type"] = "application/json" },
            Body = HttpService:JSONEncode(payload),
        })
        if not ok then
            addLog("Webhook error: " .. tostring(res))
        elseif res and res.StatusCode and res.StatusCode >= 300 then
            addLog("Webhook HTTP " .. tostring(res.StatusCode))
        end
    end)
end

-- Uploads text as a .txt attachment (multipart). Used for raw merchant data.
local function sendFile(text, caption, fname)
    if not httpRequest then addLog("Executor has no HTTP request function") return end
    if not webhookValid() then addLog("Webhook URL missing/invalid (Webhook tab)") return end
    task.spawn(function()
        local b = "----SolsNotifier" .. tostring(os.time()) .. tostring(math.random(1000, 9999))
        local json = HttpService:JSONEncode({ content = caption, allowed_mentions = { parse = {} } })
        local body = "--" .. b .. "\r\n"
            .. 'Content-Disposition: form-data; name="payload_json"\r\nContent-Type: application/json\r\n\r\n'
            .. json .. "\r\n--" .. b .. "\r\n"
            .. 'Content-Disposition: form-data; name="files[0]"; filename="' .. fname .. '"\r\nContent-Type: text/plain\r\n\r\n'
            .. text .. "\r\n--" .. b .. "--\r\n"
        local ok, res = pcall(httpRequest, {
            Url = cfg.webhook,
            Method = "POST",
            Headers = { ["Content-Type"] = "multipart/form-data; boundary=" .. b },
            Body = body,
        })
        local code = ok and res and (res.StatusCode or res.status_code) or nil
        if ok and (not code or code < 300) then addLog("File sent to Discord (" .. #text .. " chars)")
        else addLog("File upload failed (HTTP " .. tostring(code) .. ")") end
    end)
end

---------------------------------------------------------------------
-- Biomes
---------------------------------------------------------------------
local currentBiome, biomeStart = nil, nil

local function biomeCfg(name)
    local b = cfg.biomes[name]
    if not b then
        b = { notify = true, ping = true }
        cfg.biomes[name] = b
        saveCfg()
        addLog("New biome learned: " .. titleCase(name))
        if rebuildBiomes then rebuildBiomes() end
    end
    return b
end

local function onBiome(name)
    name = tostring(name):upper()
    if name == currentBiome then return end

    local prev, prevStart = currentBiome, biomeStart
    currentBiome, biomeStart = name, os.time()

    -- Anything that was active has now ended
    if prev and prev ~= "NORMAL" then
        local dur = os.time() - (prevStart or os.time())
        addLog("Biome ended: " .. titleCase(prev) .. " (" .. math.floor(dur / 60) .. "m " .. dur % 60 .. "s)")
        if cfg.sendBiomeEnd and biomeCfg(prev).notify then
            sendEmbed("Biome ended: " .. titleCase(prev),
                "Lasted " .. math.floor(dur / 60) .. "m " .. dur % 60 .. "s", 0x95A5A6)
        end
    end

    if name == "NORMAL" then refreshStats() return end

    local b = biomeCfg(name)
    bump(S.ses.biomes, name)
    bump(S.life.biomes, name)
    saveStats()
    addLog("Biome started: " .. titleCase(name))
    refreshStats()

    if b.notify then
        sendEmbed("Biome started: " .. titleCase(name),
            joinInfo(), 0x57F287,
            b.ping and normalizeRole(cfg.biomeRole) or nil,
            { { name = "Seen this session", value = tostring(S.ses.biomes[name]), inline = true },
              { name = "Rolls", value = getRolls() and fmt(getRolls()) or "n/a", inline = true } })
    end
end

local function onBiomeLabel(text)
    local name = tostring(text):match("%[%s*(.-)%s*%]")
    if name and name ~= "" then onBiome(name) end
end

-- 1) Biome label: hooked by signal AND polled every second, and re-resolved if the
--    game ever replaces the label (a stale reference would silently stop updating).
local biomeLabel
local function resolveLabel()
    local mi = pg:FindFirstChild("MainInterface")
    local outer = mi and mi:FindFirstChild("TextLabel")
    return outer and outer:FindFirstChild("TextLabel")
end

local function pollBiomeLabel()
    local label = resolveLabel()
    if not label then return end
    if label ~= biomeLabel then
        biomeLabel = label
        addLog("Biome label hooked: " .. label:GetFullName():gsub("^.*PlayerGui%.", ""))
        track(label:GetPropertyChangedSignal("Text"):Connect(function() onBiomeLabel(label.Text) end))
    end
    local before = currentBiome
    onBiomeLabel(label.Text)
    if currentBiome ~= before then addLog("(change caught by polling, signal missed it)") end
end

task.spawn(function()
    while alive do
        pcall(pollBiomeLabel)
        task.wait(1)
    end
end)

-- 2) Biome log lines ("[12:52] "Null" biome ended.") as a second source for ends/starts.
--    The timestamp check stops old history lines from re-triggering anything.
local function minutesNow()
    return tonumber(os.date("%H")) * 60 + tonumber(os.date("%M"))
end

local function onBiomeLogLine(text)
    text = (text:gsub("<[^>]+>", ""))
    local hh, mm = text:match("%[(%d+):(%d+)%]")
    local name, what = text:match('"(.-)"%s+biome%s+(%a+)')
    if not name or not hh then return end
    local diff = math.abs(minutesNow() - (tonumber(hh) * 60 + tonumber(mm)))
    if math.min(diff, 1440 - diff) > 2 then return end
    name = name:upper()
    if what == "ended" and currentBiome == name then
        addLog("End of " .. titleCase(name) .. " detected via biome log")
        onBiome("NORMAL")
    elseif what == "started" and currentBiome ~= name then
        addLog("Start of " .. titleCase(name) .. " detected via biome log")
        onBiome(name)
    end
end

track(pg.DescendantAdded:Connect(function(d)
    if d:IsA("TextLabel") then
        task.delay(0.15, function()
            if alive and d.Parent and d.Text:find("biome", 1, true) then
                pcall(onBiomeLogLine, d.Text)
            end
        end)
    end
end))

---------------------------------------------------------------------
-- Merchants
--   Primary source : the game's own remote  Remote.Merchant.MerchantSpawned
--                    (merchant_name, life_time, spawned_at, product_list ...)
--   Fallback       : system chat "[Merchant]: Rin has arrived on the island!!"
--   The structure of product_list was never captured in full, so the parser below is tolerant:
--   it looks for common field names, and anything it cannot classify is shown as raw k=v text.
--   The complete raw payload is always saved to SolsNotifier/last_merchant_raw.txt.
---------------------------------------------------------------------
local KNOWN_MERCHANTS = { Mari = true, Jester = true, Rin = true }
local DEFAULT_LIFE = 180

local active = {}       -- id -> merchant record
local lastGone = nil    -- { name, at, n } for the most recent merchant that left
local announced = {}    -- name -> { t = os.time(), hasData = bool }
local lastRaw = ""

local function canonical(name)
    name = tostring(name or "?")
    local l = name:lower()
    if l:find("jester", 1, true) or l:find("black merchant", 1, true) then return "Jester" end
    if l:find("mari", 1, true) then return "Mari" end
    if l == "rin" then return "Rin" end
    return name:sub(1, 1):upper() .. name:sub(2):lower()
end

local function merchantCfg(name)
    local m = cfg.merchants[name]
    if not m then
        m = { notify = true, ping = true }
        cfg.merchants[name] = m
        saveCfg()
        if rebuildMerchants then rebuildMerchants() end
    end
    return m
end

local function remainingOf(m)
    return m.life - m.elapsed0 - (os.clock() - m.recv)
end

local function sortedActive()
    local list = {}
    for _, m in pairs(active) do list[#list + 1] = m end
    table.sort(list, function(a, b) return a.recv < b.recv end)
    return list
end

-- ---- trade parsing ---------------------------------------------------
local NAME_KEYS = { "item_name", "itemname", "display_name", "displayname", "product_name", "productname",
    "name", "title", "item", "product", "item_id", "itemid", "id" }
local COST_KEYS = { "price", "cost", "buy_price", "buyprice", "price_amount", "priceamount",
    "amount_price", "coins", "gold" }
local CUR_KEYS = { "currency", "currency_type", "currencytype", "currency_name", "price_type",
    "pricetype", "cost_type", "costtype", "payment" }
local STOCK_KEYS = { "stock", "quantity", "remaining", "remaining_stock", "max_stock", "maxstock",
    "limit", "count", "amount" }

local function lowerMap(t)
    local m = {}
    for k, v in pairs(t) do
        if type(k) == "string" then m[k:lower()] = v end
    end
    return m
end

local function pick(m, keys)
    for _, k in ipairs(keys) do
        local v = m[k]
        if v ~= nil then return v end
    end
    return nil
end

local function fv(v)
    if typeof and typeof(v) == "Instance" then return v.Name end
    local t = type(v)
    if t == "number" then
        if v == math.floor(v) then return fmt(v) end
        return tostring(math.floor(v * 100 + 0.5) / 100)
    elseif t == "string" then
        return v:gsub("[\r\n]+", " "):sub(1, 60)
    elseif t == "table" then
        local m = lowerMap(v)
        local amt = pick(m, { "amount", "price", "cost", "value", "count", "quantity" })
        local cur = pick(m, { "currency", "currency_type", "type", "name", "id" })
        if amt ~= nil and type(amt) ~= "table" then
            local s = fv(amt)
            if cur ~= nil and type(cur) ~= "table" then s = s .. " " .. fv(cur) end
            return s
        end
        local parts, n = {}, 0
        for k, x in pairs(v) do
            n = n + 1
            if n > 4 then parts[#parts + 1] = "..." break end
            parts[#parts + 1] = tostring(k) .. "=" .. (type(x) == "table" and "{..}" or fv(x))
        end
        return table.concat(parts, ", ")
    end
    return tostring(v)
end

local function prettyName(v)
    local s = fv(v)
    if s:match("^%x+%-%x+%-%x+%-%x+%-%x+$") then return nil end -- a bare GUID is not a name
    if s:find("_", 1, true) and not s:find(" ", 1, true) then
        s = titleCase((s:gsub("_", " ")))
    end
    return s
end

local function extraOf(p)
    local list = {}
    for k, x in pairs(p) do
        if type(x) ~= "table" then list[#list + 1] = tostring(k) .. "=" .. fv(x) end
    end
    table.sort(list)
    return table.concat(list, ", "):sub(1, 110)
end

local function parseProduct(key, p)
    local it = { key = tostring(key) }
    if type(p) ~= "table" then
        it.name = prettyName(p)
        return it
    end
    local m = lowerMap(p)
    local name = pick(m, NAME_KEYS)
    if name == nil then
        for _, v in pairs(p) do
            if type(v) == "table" then
                local n = pick(lowerMap(v), NAME_KEYS)
                if n ~= nil then name = n break end
            end
        end
    end
    if name ~= nil then it.name = prettyName(name) end
    local cost = pick(m, COST_KEYS)
    if cost ~= nil then it.cost = fv(cost) end
    local cur = pick(m, CUR_KEYS)
    if cur ~= nil then it.cur = fv(cur) end
    local stock = pick(m, STOCK_KEYS)
    if stock ~= nil and type(stock) ~= "table" then it.stock = fv(stock) end
    it.extra = extraOf(p)
    return it
end

local function parseProducts(list)
    local out = {}
    if type(list) ~= "table" then return out end
    for key, p in pairs(list) do
        local ok, it = pcall(parseProduct, key, p)
        if ok and it then out[#out + 1] = it end
    end
    table.sort(out, function(a, b) return (a.name or a.key) < (b.name or b.key) end)
    return out
end

local function formatProducts(products, bullet)
    local lines = {}
    for _, it in ipairs(products or {}) do
        local l = bullet .. (it.name or ("Item " .. it.key:sub(1, 6)))
        if it.cost then
            l = l .. " - " .. it.cost
            if it.cur and it.cur ~= "" then l = l .. " " .. it.cur end
        end
        if it.stock then l = l .. " (stock " .. it.stock .. ")" end
        if (not it.name or not it.cost) and it.extra and it.extra ~= "" then
            l = l .. " [" .. it.extra .. "]"
        end
        lines[#lines + 1] = l
    end
    return lines
end

local function chunkLines(lines, maxLen, maxChunks)
    local chunks, cur, len = {}, {}, 0
    for _, l in ipairs(lines) do
        if #l > 300 then l = l:sub(1, 297) .. "..." end
        if len + #l + 1 > maxLen then
            chunks[#chunks + 1] = table.concat(cur, "\n")
            cur, len = {}, 0
            if #chunks >= maxChunks then return chunks end
        end
        cur[#cur + 1] = l
        len = len + #l + 1
    end
    if #cur > 0 and #chunks < maxChunks then chunks[#chunks + 1] = table.concat(cur, "\n") end
    return chunks
end

-- ---- announcing ------------------------------------------------------
local function tradeFields(m)
    local fields = {}
    if not (m and m.dlines and cfg.scanInWebhook) then return fields end
    local lines = m.dlines
    if #lines == 0 then
        fields[1] = { name = "Trades", value = "(none found in the merchant data)", inline = false }
        return fields
    end
    local chunks = chunkLines(lines, 1000, 4)
    for i, c in ipairs(chunks) do
        fields[#fields + 1] = { name = i == 1 and "Trades" or "Trades (cont.)", value = c, inline = false }
    end
    return fields
end

local function leavesText(m)
    return ("Leaves <t:%d:R>"):format(os.time() + math.max(0, math.floor(remainingOf(m))))
end

local function sendMerchantEmbed(name, m, mc)
    local fields = tradeFields(m)
    fields[#fields + 1] = { name = "Seen this session", value = tostring(S.ses.merchants[name] or 1), inline = true }
    sendEmbed("Merchant arrived: " .. name,
        leavesText(m) .. "\n" .. joinInfo(), 0xFEE75C,
        mc.ping and normalizeRole(cfg.merchantRole) or nil, fields)
end

local function announce(name, m)
    local rec = announced[name]
    if rec and os.time() - rec.t < 120 then
        -- already announced (usually by the chat fallback); add the trades once we have them
        if m and not m.stub and not rec.hasData then
            rec.hasData = true
            local mc = merchantCfg(name)
            if mc.notify and cfg.scanInWebhook and m.dlines then
                local fields = tradeFields(m)
                sendEmbed("Trades: " .. name, leavesText(m), 0xFEE75C, nil, fields)
            end
        end
        return
    end
    announced[name] = { t = os.time(), hasData = not m.stub }

    local mc = merchantCfg(name)
    bump(S.ses.merchants, name)
    bump(S.life.merchants, name)
    saveStats()
    addLog("Merchant: " .. name .. " arrived")
    rebuildShop()
    refreshStats()

    if mc.notify then sendMerchantEmbed(name, m, mc) end
end

local function expireMerchant(id)
    local m = active[id]
    if not m then return end
    active[id] = nil
    lastGone = { name = m.name, at = os.time(), n = m.products and #m.products or 0 }
    addLog("Merchant left: " .. m.name)
    rebuildShop()
    refreshStats()
end

local function listFrom(data)
    return data.product_list or data.products or data.items or data.stock or data.shop or data.offers
end

local function handleSpawn(data)
    if type(data) ~= "table" then return end
    local name = canonical(data.merchant_name or data.name)
    local life = tonumber(data.life_time) or DEFAULT_LIFE
    local elapsed = 0
    local sa = tonumber(data.spawned_at)
    if sa then
        -- spawned_at is a real epoch timestamp (verified against logs). Only trust it for a late delivery.
        local e = os.time() - sa
        if e > 0 and e < life - 5 then elapsed = e end
    end

    lastRaw = serializeFull(data)
    if cfg.captureRaw then writeText("last_merchant_raw.txt", lastRaw) end

    local m = {
        id = tostring(data.merchant_id or (name .. os.time())),
        name = name, life = life, recv = os.clock(), elapsed0 = elapsed,
    }
    if cfg.autoScan then
        m.products = parseProducts(listFrom(data))
        m.lines = formatProducts(m.products, "- ")
        m.dlines = formatProducts(m.products, "• ")
        addLog(name .. ": read " .. #m.products .. " trade(s) from merchant data")
    end

    for k, o in pairs(active) do
        if o.stub and o.name == name then active[k] = nil end
    end
    active[m.id] = m
    announce(name, m)
    rebuildShop()
    refreshStats()
end

-- chat fallback: only acts if the remote did not already announce this merchant
local function chatMerchant(name)
    task.delay(2.5, function()
        if not alive then return end
        local rec = announced[name]
        if rec and os.time() - rec.t < 120 then return end
        local m = { id = "chat" .. os.time(), name = name, life = DEFAULT_LIFE,
            recv = os.clock(), elapsed0 = 0, stub = true }
        active[m.id] = m
        announce(name, m)
    end)
end

local function parseMerchant(text)
    local who = text:match("%[Merchant%]:%s*(.-)%s+has%s+arrived")
    if not who then
        local w2 = text:match("^%s*(%a+)%s+has%s+spawned")
        if w2 and KNOWN_MERCHANTS[w2:sub(1, 1):upper() .. w2:sub(2):lower()] then who = w2 end
    end
    if not who then return nil end
    return canonical(who)
end

-- ---- hook the merchant remotes ----------------------------------------
local hookedRemote = setmetatable({}, { __mode = "k" })
local remoteLogCount = 0

local function hookMerchantRemote(r)
    if hookedRemote[r] or not r:IsA("RemoteEvent") then return end
    hookedRemote[r] = true
    track(r.OnClientEvent:Connect(function(...)
        if not alive then return end
        local a1 = ...
        if r.Name == "MerchantSpawned" then
            local ok, err = pcall(handleSpawn, a1)
            if not ok then addLog("Merchant parse error: " .. tostring(err):sub(1, 80)) end
            return
        end
        -- any other merchant remote: log it for discovery, and honour despawn-style events
        pcall(function()
            addLog("Merchant remote fired: " .. r.Name)
            if cfg.captureRaw and remoteLogCount < 60 then
                remoteLogCount = remoteLogCount + 1
                appendText("merchant_remotes.txt", os.date("%H:%M:%S") .. " " .. r.Name .. " "
                    .. serializeFull(a1) .. "\n")
            end
            local l = r.Name:lower()
            if l:find("despawn", 1, true) or l:find("depart", 1, true) or l:find("left", 1, true)
                or l:find("remov", 1, true) then
                local id = type(a1) == "table" and tostring(a1.merchant_id or "") or tostring(a1)
                if active[id] then expireMerchant(id) end
            end
        end)
    end))
end

task.spawn(function()
    local root = ReplicatedStorage:WaitForChild("Remote", 30)
    local folder = root and root:WaitForChild("Merchant", 30)
    if not folder then
        addLog("Merchant remotes not found - using chat detection only")
        return
    end
    local n = 0
    for _, d in ipairs(folder:GetDescendants()) do
        if d:IsA("RemoteEvent") then hookMerchantRemote(d) n = n + 1 end
    end
    track(folder.DescendantAdded:Connect(function(d) pcall(hookMerchantRemote, d) end))
    addLog("Merchant scan ready (" .. n .. " remote(s))")
end)

-- ---- optional: read the shop window if you open it yourself -------------
local function isShown(o)
    local p = o
    while p and p ~= pg do
        if p:IsA("GuiObject") and not p.Visible then return false end
        if p:IsA("ScreenGui") and not p.Enabled then return false end
        p = p.Parent
    end
    return true
end

local SHOP_KEYS = { "merchant", "shop", "trade", "jester", "mari" }

local function scanShop()
    local bestC, bestTexts = nil, {}
    for _, d in ipairs(pg:GetDescendants()) do
        if d:IsA("Frame") or d:IsA("ScreenGui") or d:IsA("ImageLabel") then
            local n = d.Name:lower()
            local hit = n == "rin"
            for _, k in ipairs(SHOP_KEYS) do if n:find(k, 1, true) then hit = true break end end
            if hit and isShown(d) then
                local texts, seen = {}, {}
                for _, t in ipairs(d:GetDescendants()) do
                    if t:IsA("TextLabel") and t.Visible and t.Text ~= "" and #t.Text < 80
                        and not seen[t.Text] and isShown(t) then
                        seen[t.Text] = true
                        texts[#texts + 1] = t.Text
                    end
                end
                if #texts > #bestTexts then bestC, bestTexts = d, texts end
            end
        end
    end
    return bestC, bestTexts
end

local function sendTrades(who, container, texts)
    local list = table.concat(texts, " | "):sub(1, 1000)
    addLog("Trades scanned from " .. container:GetFullName())
    sendEmbed("Trades: " .. who, list ~= "" and list or "(nothing readable)", 0xFEE75C)
end

---------------------------------------------------------------------
-- Chat hooks
---------------------------------------------------------------------
local function onChat(text)
    if type(text) ~= "string" then return end
    text = (text:gsub("<[^>]+>", ""))
    if cfg.debugChat then addLog("chat: " .. text:sub(1, 90)) end
    if text:find("[Tip]", 1, true) then return end

    local m = parseMerchant(text)
    if m then chatMerchant(m) return end

    local tag = text:match("^%s*%[(.-)%]:")
    if tag and cfg.biomes[tag:upper()] then onBiome(tag) end
end

pcall(function()
    track(TextChatService.MessageReceived:Connect(function(msg) onChat(msg.Text) end))
end)
task.spawn(function()
    pcall(function()
        local ev = ReplicatedStorage:WaitForChild("DefaultChatSystemChatEvents", 5)
        local done = ev and ev:FindFirstChild("OnMessageDoneFiltering")
        if done then
            track(done.OnClientEvent:Connect(function(d) onChat(d and d.Message) end))
        end
    end)
end)

---------------------------------------------------------------------
-- Anti-AFK
---------------------------------------------------------------------
local function nudge()
    pcall(function()
        VirtualUser:CaptureController()
        VirtualUser:ClickButton2(Vector2.new(0, 0))
    end)
end
track(player.Idled:Connect(function()
    if cfg.antiAfk then nudge() addLog("Anti-AFK: idle nudge") end
end))
task.spawn(function()
    while alive do
        task.wait(240)
        if cfg.antiAfk then nudge() end
    end
end)

---------------------------------------------------------------------
-- Auto-reload after teleport / rejoin
--   queue_on_teleport re-runs this script in the next server. It survives game-initiated rejoins,
--   server hops and the Roblox "Reconnect" button, as long as the Roblox app itself stays open.
--   If the app is fully closed/crashed, only the executor's own autoexec can start a script.
---------------------------------------------------------------------
local reloadNote = function() end   -- replaced by the GUI to refresh the status text
local lastQueue = -100

local function hasMainFile()
    local ok, r = pcall(function() return isfile and isfile(MAIN_FILE) end)
    return (ok and r) and true or false
end

local function reloadStatus()
    local src
    if cfg.scriptUrl ~= "" then src = "URL" elseif hasMainFile() then src = "saved file" else src = "NONE" end
    return "queue_on_teleport: " .. (queueTp and "yes" or "NO (executor lacks it)")
        .. " | reload source: " .. src
end

local function buildLoader()
    local url = cfg.scriptUrl
    local file = hasMainFile()
    if url == "" and not file then return nil end
    local p = {
        "if not game:IsLoaded() then game.Loaded:Wait() end",
        "getgenv().SOLS_QUEUED = true",
        "local src",
    }
    if url ~= "" then
        p[#p + 1] = ("getgenv().SOLS_URL = %q"):format(url)
        p[#p + 1] = ("pcall(function() src = game:HttpGet(%q) end)"):format(url)
        p[#p + 1] = "if type(src) ~= 'string' or #src < 2000 then src = nil end"
    end
    if file then
        p[#p + 1] = ("if not src then pcall(function() src = readfile(%q) end) end"):format(MAIN_FILE)
    end
    p[#p + 1] = "if src then loadstring(src)() end"
    return table.concat(p, "\n")
end

local function queueReload()
    if not cfg.autoReload or not queueTp then reloadNote() return false end
    local loader = buildLoader()
    if not loader then reloadNote() return false end
    if os.clock() - lastQueue < 3 then return true end
    lastQueue = os.clock()
    local ok = pcall(queueTp, loader)
    reloadNote()
    return ok
end

queueReload()
pcall(function()
    track(player.OnTeleport:Connect(function() queueReload() end))
end)

---------------------------------------------------------------------
-- Auto-rejoin after a disconnect / kick (the Roblox error prompt)
---------------------------------------------------------------------
local rejoinBusy = false

local function recentAttempts()
    local r = readJson("rejoin.json")
    local keep = {}
    if type(r) == "table" then
        for _, t in ipairs(r) do
            if type(t) == "number" and os.time() - t < 600 then keep[#keep + 1] = t end
        end
    end
    return keep
end

local function tryRejoin(reason)
    if not cfg.autoRejoin or rejoinBusy or not alive then return end
    rejoinBusy = true
    task.spawn(function()
        addLog("Disconnected: " .. tostring(reason):sub(1, 80))
        local attempts = recentAttempts()
        if #attempts >= 4 then
            addLog("Auto-rejoin: 4 attempts in 10 min, giving up (rejoin manually)")
            rejoinBusy = false
            return
        end
        attempts[#attempts + 1] = os.time()
        writeJson("rejoin.json", attempts)
        task.wait(math.max(3, tonumber(cfg.rejoinDelay) or 6))
        if not alive then rejoinBusy = false return end
        lastQueue = -100
        queueReload()
        addLog("Auto-rejoin: trying the same server...")
        pcall(function() TeleportService:TeleportToPlaceInstance(game.PlaceId, game.JobId, player) end)
        task.wait(12)
        if alive then
            lastQueue = -100
            queueReload()
            addLog("Auto-rejoin: trying any server...")
            pcall(function() TeleportService:Teleport(game.PlaceId, player) end)
            task.wait(20)
        end
        rejoinBusy = false
    end)
end

pcall(function()
    track(GuiService.ErrorMessageChanged:Connect(function()
        local ok, msg = pcall(function() return GuiService:GetErrorMessage() end)
        if ok and msg and msg ~= "" then tryRejoin(msg) end
    end))
end)
task.spawn(function()
    pcall(function()
        local core = game:GetService("CoreGui")
        local prompt = core:WaitForChild("RobloxPromptGui", 30)
        local overlay = prompt and prompt:WaitForChild("promptOverlay", 30)
        if overlay then
            track(overlay.ChildAdded:Connect(function(c)
                if c.Name == "ErrorPrompt" then tryRejoin("Roblox error prompt") end
            end))
        end
    end)
end)

---------------------------------------------------------------------
-- Potato mode
--   Every part is its own switch. Particles/lights/effects/water/quality/FPS/3D all restore when
--   switched off. Stripped textures cannot be restored without rejoining.
---------------------------------------------------------------------
local syncPotato, potatoShutdown, potatoFpsChanged
do
local P = {
    on = {},
    emit = setmetatable({}, { __mode = "k" }),
    lightfx = setmetatable({}, { __mode = "k" }),
    atmo = setmetatable({}, { __mode = "k" }),
    busy = false,
    dirty = false,
}
local EMIT = { ParticleEmitter = true, Trail = true, Beam = true, Fire = true, Smoke = true, Sparkles = true }
local LIGHTFX = {
    PointLight = true, SpotLight = true, SurfaceLight = true,
    BloomEffect = true, BlurEffect = true, ColorCorrectionEffect = true,
    DepthOfFieldEffect = true, SunRaysEffect = true,
}

local function regFor(inst)
    local c = inst.ClassName
    if P.on.particles and EMIT[c] then return P.emit end
    if P.on.lights and LIGHTFX[c] then return P.lightfx end
    return nil
end

local function squelch(inst, reg)
    local rec = reg[inst]
    if not rec then
        local ok, en = pcall(function() return inst.Enabled end)
        if not ok then return end
        rec = { en = en }
        if inst.ClassName == "ParticleEmitter" then
            local ok2, life = pcall(function() return inst.Lifetime end)
            if ok2 then rec.life = life end
        end
        reg[inst] = rec
    end
    pcall(function()
        if inst.Enabled then inst.Enabled = false end
        if rec.life and inst.Lifetime.Max > 0 then inst.Lifetime = NumberRange.new(0) end
    end)
end

local function restoreReg(reg)
    for inst, rec in pairs(reg) do
        pcall(function()
            inst.Enabled = rec.en
            if rec.life then inst.Lifetime = rec.life end
        end)
        reg[inst] = nil
    end
end

local function atmoApply(a)
    pcall(function()
        if not P.atmo[a] then P.atmo[a] = { d = a.Density, h = a.Haze, g = a.Glare } end
        a.Density = 0
        a.Haze = 0
        a.Glare = 0
    end)
end

local function lightGlobals(on)
    if on then
        pcall(function()
            if P.shadows == nil then P.shadows = Lighting.GlobalShadows end
            Lighting.GlobalShadows = false
        end)
        for _, d in ipairs(Lighting:GetChildren()) do
            if d.ClassName == "Atmosphere" then atmoApply(d) end
        end
    else
        pcall(function()
            if P.shadows ~= nil then Lighting.GlobalShadows = P.shadows end
        end)
        P.shadows = nil
        for a, rec in pairs(P.atmo) do
            pcall(function() a.Density = rec.d a.Haze = rec.h a.Glare = rec.g end)
            P.atmo[a] = nil
        end
    end
end

local function terrainMode(on)
    local t = workspace:FindFirstChildOfClass("Terrain")
    if not t then return end
    if on then
        P.terr = P.terr or {}
        for _, prop in ipairs({ "WaterWaveSize", "WaterWaveSpeed", "WaterReflectance" }) do
            pcall(function()
                if P.terr[prop] == nil then P.terr[prop] = t[prop] end
                t[prop] = 0
            end)
        end
        if sethiddenproperty and gethiddenproperty then
            pcall(function()
                if P.terrDeco == nil then P.terrDeco = gethiddenproperty(t, "Decoration") end
                sethiddenproperty(t, "Decoration", false)
            end)
        end
        for _, c in ipairs(t:GetChildren()) do
            if c:IsA("Clouds") then
                pcall(function()
                    P.clouds = P.clouds or {}
                    if P.clouds[c] == nil then P.clouds[c] = c.Enabled end
                    c.Enabled = false
                end)
            end
        end
    else
        if P.terr then
            for prop, v in pairs(P.terr) do pcall(function() t[prop] = v end) end
            P.terr = nil
        end
        if P.terrDeco ~= nil and sethiddenproperty then
            pcall(function() sethiddenproperty(t, "Decoration", P.terrDeco) end)
            P.terrDeco = nil
        end
        if P.clouds then
            for c, v in pairs(P.clouds) do pcall(function() c.Enabled = v end) end
            P.clouds = nil
        end
    end
end

local function qualityMode(on)
    pcall(function()
        local r = settings().Rendering
        if on then
            if P.q0 == nil then P.q0 = r.QualityLevel end
            r.QualityLevel = Enum.QualityLevel.Level01
        elseif P.q0 ~= nil then
            r.QualityLevel = P.q0
            P.q0 = nil
        end
    end)
end

local function fpsMode(on)
    if not setfpscap then
        if on then addLog("Potato: executor has no setfpscap, FPS cap skipped") end
        return
    end
    pcall(function()
        local v = tonumber(cfg.fpsCap) or 20
        setfpscap(on and v or 60)
    end)
end

local function no3dMode(on)
    pcall(function() RunService:Set3dRenderingEnabled(not on) end)
end

local function stripOne(d)
    pcall(function()
        if d:IsA("BasePart") then
            if d.ClassName ~= "Terrain" then
                d.Material = Enum.Material.SmoothPlastic
                d.Reflectance = 0
                d.CastShadow = false
                if d:IsA("MeshPart") then d.RenderFidelity = Enum.RenderFidelity.Performance end
            end
        elseif d:IsA("Decal") or d:IsA("Texture") then
            d.Transparency = 1
        end
    end)
end

local function onAdded(d)
    local r = regFor(d)
    if r then
        squelch(d, r)
    elseif P.on.lights and d.ClassName == "Atmosphere" then
        atmoApply(d)
    elseif P.on.textures then
        stripOne(d)
    end
end

local function sweepList(list)
    for i = 1, #list do
        local d = list[i]
        local r = regFor(d)
        if r then
            squelch(d, r)
        elseif P.on.lights and d.ClassName == "Atmosphere" then
            atmoApply(d)
        elseif P.on.textures then
            stripOne(d)
        end
        if i % 500 == 0 then task.wait() end
    end
end

local function sweep()
    sweepList(workspace:GetDescendants())
    sweepList(Lighting:GetDescendants())
end

local function updateWatch()
    local need = P.on.particles or P.on.lights or P.on.textures
    if need and not P.conns then
        P.conns = {
            workspace.DescendantAdded:Connect(onAdded),
            Lighting.DescendantAdded:Connect(onAdded),
        }
    elseif (not need) and P.conns then
        for _, c in ipairs(P.conns) do c:Disconnect() end
        P.conns = nil
    end
end

local FEATURES = {
    { id = "particles", key = "pParticles", sweep = true,
      on = function() end, off = function() restoreReg(P.emit) end },
    { id = "lights", key = "pLights", sweep = true,
      on = function() lightGlobals(true) end,
      off = function() restoreReg(P.lightfx) lightGlobals(false) end },
    { id = "terrain", key = "pTerrain",
      on = function() terrainMode(true) end, off = function() terrainMode(false) end },
    { id = "quality", key = "pQuality",
      on = function() qualityMode(true) end, off = function() qualityMode(false) end },
    { id = "textures", key = "pTextures", sweep = true,
      on = function() end,
      off = function() addLog("Textures stay stripped until you rejoin the game") end },
    { id = "fps", key = "pFps",
      on = function() fpsMode(true) end, off = function() fpsMode(false) end },
    { id = "no3d", key = "pNo3D",
      on = function() no3dMode(true) end, off = function() no3dMode(false) end },
}

function syncPotato()
    if P.busy then P.dirty = true return end
    P.busy = true
    repeat
        P.dirty = false
        local needSweep = false
        for _, f in ipairs(FEATURES) do
            local want = (cfg.potato and cfg[f.key]) and true or false
            if want and not P.on[f.id] then
                P.on[f.id] = true
                pcall(f.on)
                if f.sweep then needSweep = true end
            elseif (not want) and P.on[f.id] then
                P.on[f.id] = false
                pcall(f.off)
            end
        end
        updateWatch()
        if needSweep then pcall(sweep) end
    until not P.dirty
    P.busy = false
end

function potatoShutdown()
    for _, f in ipairs(FEATURES) do
        if P.on[f.id] then
            P.on[f.id] = false
            pcall(f.off)
        end
    end
    updateWatch()
end

function potatoFpsChanged()
    if P.on.fps then fpsMode(true) end
end

-- the game re-enables things now and then (new biome effects, lights); re-squelch what we know about
task.spawn(function()
    while alive do
        task.wait(5)
        if cfg.potato then
            pcall(function()
                if P.on.particles then
                    for inst in pairs(P.emit) do squelch(inst, P.emit) end
                end
                if P.on.lights then
                    for inst in pairs(P.lightfx) do squelch(inst, P.lightfx) end
                    lightGlobals(true)
                end
                if P.on.quality then qualityMode(true) end
            end)
        end
    end
end)

end -- potato scope

---------------------------------------------------------------------
-- Rolls tracking loop
---------------------------------------------------------------------
local rollSamples = {}
local lastTick = os.time()
local lastSave = os.time()

task.spawn(function()
    while alive do
        local t = os.time()
        local dt = math.min(t - lastTick, 30)
        lastTick = t
        S.ses.active = S.ses.active + dt
        S.ses.lastBeat = t

        local r = getRolls()
        if r then
            if not S.ses.startRolls then S.ses.startRolls = r end
            S.ses.rolls = r
            rollSamples[#rollSamples + 1] = { t, r }
            while #rollSamples > 1 and t - rollSamples[1][1] > 600 do table.remove(rollSamples, 1) end
        end
        if t - lastSave >= 30 then lastSave = t saveStats() end
        refreshStats()
        task.wait(5)
    end
end)

---------------------------------------------------------------------
-- GUI
---------------------------------------------------------------------
local BG, PANEL, ACCENT = Color3.fromRGB(24, 26, 33), Color3.fromRGB(36, 39, 50), Color3.fromRGB(88, 101, 242)
local TEXT, MUTED = Color3.fromRGB(235, 237, 242), Color3.fromRGB(150, 155, 170)
local GOOD, OFF, BAD = Color3.fromRGB(67, 181, 129), Color3.fromRGB(70, 73, 85), Color3.fromRGB(237, 66, 69)

local function mk(class, props, parent)
    local o = Instance.new(class)
    for k, v in pairs(props or {}) do o[k] = v end
    if parent then o.Parent = parent end
    return o
end
local function corner(o, r) mk("UICorner", { CornerRadius = UDim.new(0, r or 6) }, o) end

local gui = mk("ScreenGui", {
    Name = "SolsNotifier", ResetOnSpawn = false, DisplayOrder = 999,
    ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
})
do
    local ok = false
    if gethui then ok = pcall(function() gui.Parent = gethui() end) end
    if not ok then ok = pcall(function() gui.Parent = game:GetService("CoreGui") end) end
    if not ok then gui.Parent = pg end
end

local WIN_W, WIN_H = 440, 400
local win = mk("Frame", {
    Size = UDim2.fromOffset(WIN_W, WIN_H), Position = UDim2.new(0.5, -WIN_W / 2, 0.5, -WIN_H / 2),
    BackgroundColor3 = BG, BorderSizePixel = 0, ClipsDescendants = true,
}, gui)
corner(win, 8)

local titleBar = mk("Frame", { Size = UDim2.new(1, 0, 0, 30), BackgroundColor3 = PANEL, BorderSizePixel = 0 }, win)
mk("TextLabel", {
    Size = UDim2.new(1, -80, 1, 0), Position = UDim2.fromOffset(10, 0), BackgroundTransparency = 1,
    Text = "Sol's RNG Notifier v2", TextColor3 = TEXT, Font = Enum.Font.GothamBold, TextSize = 13,
    TextXAlignment = Enum.TextXAlignment.Left,
}, titleBar)

local function titleBtn(text, xRight, color)
    local b = mk("TextButton", {
        Size = UDim2.fromOffset(26, 20), AnchorPoint = Vector2.new(1, 0.5),
        Position = UDim2.new(1, -xRight, 0.5, 0), BackgroundColor3 = color, Text = text,
        TextColor3 = TEXT, Font = Enum.Font.GothamBold, TextSize = 13, AutoButtonColor = true,
    }, titleBar)
    corner(b, 4)
    return b
end
local minBtn = titleBtn("-", 38, OFF)
local closeBtn = titleBtn("X", 8, BAD)

-- dragging
do
    local dragging, dragStart, startPos
    titleBar.InputBegan:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
            dragging, dragStart, startPos = true, i.Position, win.Position
            i.Changed:Connect(function()
                if i.UserInputState == Enum.UserInputState.End then dragging = false end
            end)
        end
    end)
    track(UIS.InputChanged:Connect(function(i)
        if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement
            or i.UserInputType == Enum.UserInputType.Touch) then
            local d = i.Position - dragStart
            win.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X,
                startPos.Y.Scale, startPos.Y.Offset + d.Y)
        end
    end))
end

local body = mk("Frame", { Size = UDim2.new(1, 0, 1, -30), Position = UDim2.fromOffset(0, 30), BackgroundTransparency = 1 }, win)
local tabBar = mk("Frame", { Size = UDim2.new(1, -16, 0, 26), Position = UDim2.fromOffset(8, 6), BackgroundTransparency = 1 }, body)
mk("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 3) }, tabBar)
local pageHolder = mk("Frame", { Size = UDim2.new(1, -16, 1, -42), Position = UDim2.fromOffset(8, 36), BackgroundTransparency = 1 }, body)

local TABS = { "Stats", "Biomes", "Shop", "Webhook", "Perf", "Settings", "Log" }
local pages, tabButtons = {}, {}

local function selectTab(name)
    for n, p in pairs(pages) do p.Visible = (n == name) end
    for n, b in pairs(tabButtons) do b.BackgroundColor3 = (n == name) and ACCENT or PANEL end
end

for _, name in ipairs(TABS) do
    local b = mk("TextButton", {
        Size = UDim2.new(1 / #TABS, -3, 1, 0), BackgroundColor3 = PANEL, Text = name,
        TextColor3 = TEXT, Font = Enum.Font.GothamMedium, TextSize = 10, AutoButtonColor = true,
    }, tabBar)
    corner(b, 5)
    tabButtons[name] = b
    local p = mk("ScrollingFrame", {
        Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, BorderSizePixel = 0,
        ScrollBarThickness = 4, CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
        Visible = false,
    }, pageHolder)
    mk("UIListLayout", { Padding = UDim.new(0, 5), SortOrder = Enum.SortOrder.LayoutOrder }, p)
    pages[name] = p
    b.MouseButton1Click:Connect(function() selectTab(name) end)
end

-- widgets ------------------------------------------------------------
local function pill(row, xRight, w, text, getter, setter)
    local b = mk("TextButton", {
        Size = UDim2.fromOffset(w, 20), AnchorPoint = Vector2.new(1, 0.5),
        Position = UDim2.new(1, -xRight, 0.5, 0), Font = Enum.Font.GothamMedium, TextSize = 11,
        TextColor3 = TEXT, AutoButtonColor = true,
    }, row)
    corner(b, 4)
    local function refresh()
        local on = getter()
        b.Text = (text ~= "" and (text .. ": ") or "") .. (on and "ON" or "OFF")
        b.BackgroundColor3 = on and GOOD or OFF
    end
    refresh()
    b.MouseButton1Click:Connect(function() setter(not getter()) refresh() saveCfg() end)
end

local function rowFrame(parent, h, order)
    local r = mk("Frame", { Size = UDim2.new(1, -8, 0, h), BackgroundColor3 = PANEL, BorderSizePixel = 0, LayoutOrder = order or 0 }, parent)
    corner(r, 6)
    return r
end

local function rowLabel(row, text, width)
    return mk("TextLabel", {
        Size = UDim2.new(0, width or 200, 1, 0), Position = UDim2.fromOffset(10, 0), BackgroundTransparency = 1,
        Text = text, TextColor3 = TEXT, Font = Enum.Font.Gotham, TextSize = 12,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row)
end

local function switchRow(parent, text, getter, setter, order)
    local r = rowFrame(parent, 30, order)
    rowLabel(r, text, 290)
    pill(r, 8, 54, "", getter, setter)
    return r
end

local function inputRow(parent, label, getter, setter, placeholder, order)
    local r = rowFrame(parent, 52, order)
    mk("TextLabel", {
        Size = UDim2.new(1, -20, 0, 18), Position = UDim2.fromOffset(10, 3), BackgroundTransparency = 1,
        Text = label, TextColor3 = MUTED, Font = Enum.Font.Gotham, TextSize = 11,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, r)
    local box = mk("TextBox", {
        Size = UDim2.new(1, -20, 0, 24), Position = UDim2.fromOffset(10, 22), BackgroundColor3 = BG,
        Text = tostring(getter() or ""), PlaceholderText = placeholder or "", TextColor3 = TEXT,
        PlaceholderColor3 = MUTED, Font = Enum.Font.Code, TextSize = 12, ClearTextOnFocus = false,
        TextXAlignment = Enum.TextXAlignment.Left, TextTruncate = Enum.TextTruncate.AtEnd,
    }, r)
    corner(box, 4)
    box.FocusLost:Connect(function() setter(box.Text) saveCfg() end)
    return box
end

local function button(parent, text, color, callback, order)
    local b = mk("TextButton", {
        Size = UDim2.new(1, -8, 0, 30), BackgroundColor3 = color, Text = text, TextColor3 = TEXT,
        Font = Enum.Font.GothamMedium, TextSize = 12, AutoButtonColor = true, LayoutOrder = order or 0,
    }, parent)
    corner(b, 6)
    b.MouseButton1Click:Connect(callback)
    return b
end

local function note(parent, text, order)
    return mk("TextLabel", {
        Size = UDim2.new(1, -8, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
        Text = text, TextColor3 = MUTED, Font = Enum.Font.Gotham, TextSize = 11, TextWrapped = true,
        TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = order or 0,
    }, parent)
end

-- Stats page -----------------------------------------------------------
local statsLabel = mk("TextLabel", {
    Size = UDim2.new(1, -8, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = PANEL,
    TextColor3 = TEXT, Font = Enum.Font.Code, TextSize = 12, TextWrapped = true,
    TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, LayoutOrder = 1,
}, pages.Stats)
corner(statsLabel, 6)
mk("UIPadding", { PaddingLeft = UDim.new(0, 8), PaddingTop = UDim.new(0, 6), PaddingBottom = UDim.new(0, 6) }, statsLabel)
button(pages.Stats, "Reset session stats", OFF, function()
    S.ses = { start = os.time(), active = 0, biomes = {}, merchants = {}, lastBeat = os.time(),
        startRolls = getRolls(), rolls = getRolls() }
    rollSamples = {}
    saveStats() addLog("Session stats reset") refreshStats()
end, 2)

refreshStats = function()
    if not alive then return end
    local lines = {}
    local function add(s) lines[#lines + 1] = s end
    local sessionRolls = (S.ses.rolls and S.ses.startRolls) and (S.ses.rolls - S.ses.startRolls) or 0
    local perHr = (S.ses.active >= 60) and (sessionRolls / S.ses.active * 3600) or nil
    local per10
    if #rollSamples >= 2 then
        local a, b = rollSamples[1], rollSamples[#rollSamples]
        if b[1] - a[1] >= 60 then per10 = (b[2] - a[2]) / (b[1] - a[1]) * 3600 end
    end
    add("Biome now   : " .. (currentBiome and titleCase(currentBiome) or "?"))
    add("Rolls total : " .. (getRolls() and fmt(getRolls()) or "n/a (attr not found)"))
    add("Session     : " .. fmt(sessionRolls) .. " rolls in " .. fmtDur(S.ses.active))
    add("Rolls/hr    : " .. (perHr and fmt(perHr) or "--") .. " (session avg)")
    add("Rolls/hr    : " .. (per10 and fmt(per10) or "--") .. " (last 10 min)")
    add("Potato mode : " .. (cfg.potato and "ON" or "off"))
    add("")
    add("MERCHANT NOW")
    local list = sortedActive()
    if #list == 0 then
        if lastGone then
            add("  none (last: " .. lastGone.name .. ", " .. math.floor((os.time() - lastGone.at) / 60) .. "m ago)")
        else
            add("  none yet")
        end
    end
    for _, m in ipairs(list) do
        add("  " .. m.name .. " - leaves in " .. fmtClock(remainingOf(m)))
        local ml = m.lines
        if m.stub then
            add("   (trades unavailable, chat only)")
        elseif not ml then
            add("   (auto-scan is off)")
        elseif #ml == 0 then
            add("   (no trades found in data)")
        else
            for i = 1, math.min(#ml, 8) do add("   " .. ml[i]) end
            if #ml > 8 then add("   ... +" .. (#ml - 8) .. " more (Shop tab)") end
        end
    end
    add("")
    add("BIOMES   session / lifetime")
    local names = {}
    for n in pairs(S.life.biomes) do names[#names + 1] = n end
    for n in pairs(S.ses.biomes) do if not S.life.biomes[n] then names[#names + 1] = n end end
    table.sort(names, function(a, b) return (S.life.biomes[a] or 0) > (S.life.biomes[b] or 0) end)
    if #names == 0 then add("  none yet") end
    for _, n in ipairs(names) do
        add(string.format("  %-12s %4d / %d", titleCase(n), S.ses.biomes[n] or 0, S.life.biomes[n] or 0))
    end
    add("")
    add("MERCHANTS session / lifetime")
    local mn = {}
    for n in pairs(S.life.merchants) do mn[#mn + 1] = n end
    table.sort(mn)
    if #mn == 0 then add("  none yet") end
    for _, n in ipairs(mn) do
        add(string.format("  %-12s %4d / %d", n, S.ses.merchants[n] or 0, S.life.merchants[n] or 0))
    end
    statsLabel.Text = table.concat(lines, "\n")
end

-- Biomes page ----------------------------------------------------------
note(pages.Biomes, "Notify = send a Discord message. Ping = also ping your biome role (set on Webhook tab). New biomes are added automatically.", 0)
local biomeHolder = mk("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, LayoutOrder = 1 }, pages.Biomes)
mk("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, biomeHolder)

rebuildBiomes = function()
    for _, c in ipairs(biomeHolder:GetChildren()) do if c:IsA("Frame") then c:Destroy() end end
    local names = {}
    for n in pairs(cfg.biomes) do names[#names + 1] = n end
    table.sort(names)
    for i, n in ipairs(names) do
        local r = rowFrame(biomeHolder, 28, i)
        rowLabel(r, titleCase(n), 160)
        local b = cfg.biomes[n]
        pill(r, 8, 80, "Ping", function() return b.ping end, function(v) b.ping = v end)
        pill(r, 94, 84, "Notify", function() return b.notify end, function(v) b.notify = v end)
    end
end
rebuildBiomes()

-- Shop page (live merchant: name, time left, trades + cost) ------------------
local shopHolder = mk("Frame", { Size = UDim2.new(1, -8, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, LayoutOrder = 1 }, pages.Shop)
mk("UIListLayout", { Padding = UDim.new(0, 5), SortOrder = Enum.SortOrder.LayoutOrder }, shopHolder)
local timeLabels = {}

local function shopHeader(m)
    return m.name .. "   -   leaves in " .. fmtClock(remainingOf(m))
end

local function addCard(parent, headerText, bodyText, order)
    local card = mk("Frame", {
        Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y,
        BackgroundColor3 = PANEL, BorderSizePixel = 0, LayoutOrder = order,
    }, parent)
    corner(card, 6)
    mk("UIPadding", { PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8),
        PaddingTop = UDim.new(0, 6), PaddingBottom = UDim.new(0, 6) }, card)
    mk("UIListLayout", { Padding = UDim.new(0, 3), SortOrder = Enum.SortOrder.LayoutOrder }, card)
    local header = mk("TextLabel", {
        Size = UDim2.new(1, 0, 0, 18), BackgroundTransparency = 1, Text = headerText, TextColor3 = TEXT,
        Font = Enum.Font.GothamBold, TextSize = 13, TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = 1,
    }, card)
    mk("TextLabel", {
        Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
        Text = bodyText, TextColor3 = TEXT, Font = Enum.Font.Code, TextSize = 11, TextWrapped = true,
        TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, LayoutOrder = 2,
    }, card)
    return header
end

rebuildShop = function()
    if not alive then return end
    for _, c in ipairs(shopHolder:GetChildren()) do if c:IsA("Frame") then c:Destroy() end end
    timeLabels = {}
    local list = sortedActive()
    if #list == 0 then
        local text = "Waiting for a merchant to spawn..."
        if lastGone then
            text = "Last seen: " .. lastGone.name .. ", " .. math.floor((os.time() - lastGone.at) / 60)
                .. "m ago (" .. lastGone.n .. " trades)"
        end
        addCard(shopHolder, "No merchant right now", text, 1)
        return
    end
    for i, m in ipairs(list) do
        local text
        if m.stub then
            text = "Trades unavailable: detected from chat only."
        elseif not m.lines then
            text = "Auto-scan is OFF (switch below)."
        elseif #m.lines == 0 then
            text = "No trades found in the merchant data.\nTap 'Send raw merchant data' so the parser can be fixed."
        else
            text = table.concat(m.lines, "\n")
        end
        timeLabels[m.id] = addCard(shopHolder, shopHeader(m), text, i)
    end
end

updateShopTimes = function()
    for id, lbl in pairs(timeLabels) do
        local m = active[id]
        if m and lbl.Parent then lbl.Text = shopHeader(m) end
    end
end

switchRow(pages.Shop, "Auto-scan trades (reads merchant data)",
    function() return cfg.autoScan end, function(v) cfg.autoScan = v end, 2)
switchRow(pages.Shop, "Include trades in Discord message",
    function() return cfg.scanInWebhook end, function(v) cfg.scanInWebhook = v end, 3)
switchRow(pages.Shop, "Save raw merchant data to file",
    function() return cfg.captureRaw end, function(v) cfg.captureRaw = v end, 4)

local function getRaw()
    if lastRaw ~= "" then return lastRaw end
    local ok, t = pcall(function()
        local p = DIR .. "/last_merchant_raw.txt"
        if isfile and readfile and isfile(p) then return readfile(p) end
    end)
    if ok and t and t ~= "" then return t end
    return nil
end

button(pages.Shop, "Copy raw merchant data", ACCENT, function()
    local raw = getRaw()
    if not raw then addLog("No merchant data captured yet") return end
    if clipFn then clipFn(raw) addLog("Raw merchant data copied (" .. #raw .. " chars)")
    else addLog("Executor has no clipboard function") end
end, 5)
button(pages.Shop, "Send raw merchant data to Discord", ACCENT, function()
    local raw = getRaw()
    if not raw then addLog("No merchant data captured yet") return end
    sendFile(raw, "Raw merchant data", "merchant_raw_" .. os.date("%H%M%S") .. ".txt")
end, 6)
button(pages.Shop, "Read the open shop window -> Discord", OFF, function()
    local c, texts = scanShop()
    if c and #texts > 0 then
        sendTrades("manual scan", c, texts)
    else
        addLog("Scan: no shop-like window is open (open the merchant's shop first)")
    end
end, 7)
note(pages.Shop, "Alerts per merchant (Notify = Discord message, Ping = also ping your merchant role):", 8)
local merchHolder = mk("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, LayoutOrder = 9 }, pages.Shop)
mk("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, merchHolder)

rebuildMerchants = function()
    for _, c in ipairs(merchHolder:GetChildren()) do if c:IsA("Frame") then c:Destroy() end end
    local names = {}
    for n in pairs(cfg.merchants) do names[#names + 1] = n end
    table.sort(names)
    for i, n in ipairs(names) do
        local r = rowFrame(merchHolder, 28, i)
        rowLabel(r, n, 160)
        local m = cfg.merchants[n]
        pill(r, 8, 80, "Ping", function() return m.ping end, function(v) m.ping = v end)
        pill(r, 94, 84, "Notify", function() return m.notify end, function(v) m.notify = v end)
    end
end
rebuildMerchants()
rebuildShop()

-- Webhook page ---------------------------------------------------------
inputRow(pages.Webhook, "Discord webhook URL", function() return cfg.webhook end,
    function(v) cfg.webhook = (v:gsub("%s", "")) end, "https://discord.com/api/webhooks/...", 1)
inputRow(pages.Webhook, "Biome ping (role ID, or @everyone)", function() return cfg.biomeRole end,
    function(v) cfg.biomeRole = v end, "123456789012345678", 2)
inputRow(pages.Webhook, "Merchant ping (role ID, or @everyone)", function() return cfg.merchantRole end,
    function(v) cfg.merchantRole = v end, "123456789012345678", 3)
inputRow(pages.Webhook, "Private server link (optional, shown in embeds)", function() return cfg.privateServer end,
    function(v) cfg.privateServer = (v:gsub("%s", "")) end, "https://www.roblox.com/share?code=...", 4)
button(pages.Webhook, "Send test message", ACCENT, function()
    sendEmbed("Test message", "Webhook works. Biome ping: " .. tostring(normalizeRole(cfg.biomeRole))
        .. " | Merchant ping: " .. tostring(normalizeRole(cfg.merchantRole)), 0x3498DB)
    addLog("Test message sent")
end, 5)
note(pages.Webhook, "The webhook URL is saved on this device only (SolsNotifier/config.json). It is never part of the script.", 6)

-- Perf page (potato mode) ------------------------------------------------
note(pages.Perf, "Potato mode lowers graphics so low-end phones stay smooth. Each part has its own switch; the master switch turns all enabled parts on or off.", 0)
switchRow(pages.Perf, "POTATO MODE (master switch)",
    function() return cfg.potato end,
    function(v) cfg.potato = v task.spawn(syncPotato) end, 1)

local function potatoSwitch(label, key, order)
    switchRow(pages.Perf, label, function() return cfg[key] end,
        function(v) cfg[key] = v task.spawn(syncPotato) end, order)
end
potatoSwitch("Kill particles, trails, beams, fire", "pParticles", 2)
potatoSwitch("Lights, shadows, post-effects, haze", "pLights", 3)
potatoSwitch("Flatten water, grass, clouds", "pTerrain", 4)
potatoSwitch("Lowest quality level", "pQuality", 5)
potatoSwitch("Strip textures + materials (rejoin to undo)", "pTextures", 6)
potatoSwitch("Cap FPS (saves battery and heat)", "pFps", 7)
inputRow(pages.Perf, "FPS cap value (5 to 60)", function() return cfg.fpsCap end,
    function(v)
        local n = tonumber(v)
        if n and n >= 5 and n <= 60 then cfg.fpsCap = math.floor(n) end
        potatoFpsChanged()
    end, "20", 8)
potatoSwitch("Black screen: stop 3D rendering (best for AFK)", "pNo3D", 9)
note(pages.Perf, "Black screen keeps the menus and this window but stops drawing the game world. Turn it off to see the game again.", 10)

-- Settings page --------------------------------------------------------
switchRow(pages.Settings, "Anti-AFK", function() return cfg.antiAfk end, function(v) cfg.antiAfk = v end, 1)
switchRow(pages.Settings, "Auto-reload after rejoin / teleport", function() return cfg.autoReload end,
    function(v) cfg.autoReload = v if v then lastQueue = -100 queueReload() end end, 2)
switchRow(pages.Settings, "Auto-rejoin after disconnect", function() return cfg.autoRejoin end,
    function(v) cfg.autoRejoin = v end, 3)
switchRow(pages.Settings, "Send 'biome ended' messages", function() return cfg.sendBiomeEnd end,
    function(v) cfg.sendBiomeEnd = v end, 4)
switchRow(pages.Settings, "Send 'online' message on start", function() return cfg.sendOnline end,
    function(v) cfg.sendOnline = v end, 5)
switchRow(pages.Settings, "Debug: log all system chat", function() return cfg.debugChat end,
    function(v) cfg.debugChat = v end, 6)
inputRow(pages.Settings, "Script URL for auto-reload (set automatically by the repo loader)",
    function() return cfg.scriptUrl end,
    function(v) cfg.scriptUrl = (v:gsub("%s", "")) lastQueue = -100 queueReload() end,
    "https://raw.githubusercontent.com/.../sols_notifier.lua", 7)
inputRow(pages.Settings, "Auto-rejoin delay in seconds", function() return cfg.rejoinDelay end,
    function(v)
        local n = tonumber(v)
        if n and n >= 3 and n <= 120 then cfg.rejoinDelay = math.floor(n) end
    end, "6", 8)
local reloadLabel = note(pages.Settings, reloadStatus(), 9)
reloadNote = function()
    if alive and reloadLabel and reloadLabel.Parent then reloadLabel.Text = reloadStatus() end
end
note(pages.Settings, "Auto-reload and auto-rejoin work while the Roblox app stays open. If the app is fully closed, the executor itself has to start the script again.", 10)

-- Log page ---------------------------------------------------------------
local logLabel = mk("TextLabel", {
    Size = UDim2.new(1, -8, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = PANEL,
    TextColor3 = TEXT, Font = Enum.Font.Code, TextSize = 11, TextWrapped = true,
    TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, LayoutOrder = 1,
}, pages.Log)
corner(logLabel, 6)
mk("UIPadding", { PaddingLeft = UDim.new(0, 8), PaddingTop = UDim.new(0, 6), PaddingBottom = UDim.new(0, 6) }, logLabel)
refreshLog = function()
    if alive then logLabel.Text = table.concat(S.log, "\n") end
end
button(pages.Log, "Clear log", OFF, function() S.log = {} refreshLog() end, 2)

-- Minimize / close -------------------------------------------------------
local function applyMinimized()
    body.Visible = not cfg.minimized
    win.Size = cfg.minimized and UDim2.fromOffset(200, 30) or UDim2.fromOffset(WIN_W, WIN_H)
    minBtn.Text = cfg.minimized and "+" or "-"
end
minBtn.MouseButton1Click:Connect(function()
    cfg.minimized = not cfg.minimized
    applyMinimized() saveCfg()
end)
applyMinimized()

local function destroy()
    alive = false
    saveStats()
    potatoShutdown()
    for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
    pcall(function() gui:Destroy() end)
    env.SolsNotifier = nil
end

local confirm = mk("Frame", {
    Size = UDim2.fromScale(1, 1), BackgroundColor3 = Color3.new(0, 0, 0), BackgroundTransparency = 0.25,
    Visible = false, ZIndex = 50,
}, win)
local box = mk("Frame", {
    Size = UDim2.fromOffset(340, 150), AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
    BackgroundColor3 = PANEL, ZIndex = 51,
}, confirm)
corner(box, 8)
mk("TextLabel", {
    Size = UDim2.new(1, -24, 0, 80), Position = UDim2.fromOffset(12, 10), BackgroundTransparency = 1, ZIndex = 52,
    Text = "Close the notifier?\n\nBiome and merchant pings will STOP until you run the script again, and auto-reload after rejoin will not bring it back this time.",
    TextColor3 = TEXT, Font = Enum.Font.Gotham, TextSize = 12, TextWrapped = true,
    TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
}, box)
local yes = mk("TextButton", {
    Size = UDim2.fromOffset(150, 30), Position = UDim2.fromOffset(12, 108), BackgroundColor3 = BAD,
    Text = "Close script", TextColor3 = TEXT, Font = Enum.Font.GothamMedium, TextSize = 12, ZIndex = 52,
}, box)
local no = mk("TextButton", {
    Size = UDim2.fromOffset(150, 30), Position = UDim2.fromOffset(178, 108), BackgroundColor3 = OFF,
    Text = "Cancel", TextColor3 = TEXT, Font = Enum.Font.GothamMedium, TextSize = 12, ZIndex = 52,
}, box)
corner(yes, 6) corner(no, 6)

closeBtn.MouseButton1Click:Connect(function()
    if cfg.minimized then cfg.minimized = false applyMinimized() end
    confirm.Visible = true
end)
no.MouseButton1Click:Connect(function() confirm.Visible = false end)
yes.MouseButton1Click:Connect(function()
    cfg.userClosed = true
    saveCfg()
    destroy()
end)

---------------------------------------------------------------------
-- Merchant clock: expires merchants, ticks the countdowns
---------------------------------------------------------------------
task.spawn(function()
    while alive do
        task.wait(1)
        pcall(function()
            for id, m in pairs(active) do
                if remainingOf(m) <= 0 then expireMerchant(id) end
            end
            if next(active) ~= nil then
                updateShopTimes()
                if pages.Stats.Visible and not cfg.minimized then refreshStats() end
            end
        end)
    end
end)

---------------------------------------------------------------------
-- Boot
---------------------------------------------------------------------
env.SolsNotifier = { destroy = destroy, born = os.clock(), alive = true }
selectTab("Stats")
refreshStats()
refreshLog()
addLog("Started v2. HTTP:" .. tostring(httpRequest ~= nil) .. " rolls:" .. tostring(getRolls()))
addLog(reloadStatus())
if cfg.potato then task.spawn(syncPotato) end
if cfg.sendOnline then
    sendEmbed("Notifier online", "Place " .. game.PlaceId .. "\n" .. joinInfo(), 0x3498DB)
end
