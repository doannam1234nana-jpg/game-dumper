--[[
    Game Dumper (Roblox, chạy qua executor)
    Xuất ra thư mục workspace của executor: GameDump_<PlaceId>/
        Tree.txt          cây thư mục toàn game (+ Attributes, Tags, Value, ClickDetector, ProximityPrompt)
        Remotes.txt       toàn bộ Remote/Bindable kèm đường dẫn Lua dùng được ngay
        Scripts_All.txt   decompile toàn bộ script client (LocalScript, ModuleScript, Script RunContext=Client)
        Scripts_Custom.txt decompile 1 thư mục tùy chọn
        Scripts/          (tùy chọn) mỗi script một file .lua
        Summary.txt       (khi bấm Dump tất cả) tổng kết từng bước, thời gian, danh sách script lỗi
        Scripts_Retry.txt decompile lại các script lỗi của lần trước

    Khi dump có bảng tiến độ (kéo được) với thanh %, ETA, tốc độ, giờ dự kiến xong và nút Hủy.

    Hàm executor được dùng (tự kiểm tra, thiếu hàm nào thì tính năng đó bị tắt hoặc có fallback):
        writefile, appendfile, makefolder, isfolder, decompile, setclipboard,
        getnilinstances, getscripts, getloadedmodules,
        getscriptbytecode + hàm HTTP request (request/http_request/syn.request) cho lua.expert API
    Script của server (Script chạy phía server) không được replicate về client nên không thể dump.
]]

local Rayfield = loadstring(game:HttpGet("https://sirius.menu/rayfield"))()

local Players = game:GetService("Players")
local CollectionService = game:GetService("CollectionService")
local Workspace = game:GetService("Workspace")
local LocalPlayer = Players.LocalPlayer

local Env = {
    writefile = writefile,
    appendfile = appendfile,
    makefolder = makefolder,
    isfolder = isfolder,
    decompile = decompile,
    setclipboard = setclipboard or toclipboard,
    getnilinstances = getnilinstances,
    getscripts = getscripts,
    getloadedmodules = getloadedmodules,
    getscriptbytecode = getscriptbytecode,
    gethui = gethui,
    protect_gui = (syn and syn.protect_gui) or protect_gui,
    request = request or http_request or (syn and syn.request) or (http and http.request) or (fluxus and fluxus.request),
}

local HttpService = game:GetService("HttpService")

local API_URL = "https://api.lua.expert/v1/decompile"
local API_LIMIT_PER_MINUTE = 450 -- API cho phép 500 request/phút, chừa lề an toàn
local CACHE_LIMIT = 64 * 1024 * 1024 -- trần bộ nhớ cache kết quả decompile (byte)

local BACKEND_AUTO = "Auto: lua.expert, lỗi thì dùng decompile() executor"
local BACKEND_API = "Chỉ lua.expert API"
local BACKEND_EXEC = "Chỉ decompile() của executor"

local Config = {
    GroupNumbered = true,
    GroupMin = 3,
    IncludeAttributes = true,
    IncludeTags = true,
    SkipOtherCharacters = true,
    IncludeNil = true,
    IncludeExtraScripts = true,
    OneFilePerScript = false,
    MaxDepth = 12,
    DecompileTimeout = 20,
    Backend = BACKEND_AUTO,
    ShowHud = true,
    Workers = 4,
    CustomPath = "ReplicatedStorage.Network",
}

local State = {
    busy = false,
    cancel = false,
    waiting = {}, -- thread đang chờ rate limit
    lastFailed = {}, -- script lỗi của lần decompile gần nhất
    cache = {}, -- bytecode -> source
    cacheBytes = 0,
    cacheHits = 0,
}

local OutDir = ("GameDump_%s"):format(tostring(game.PlaceId))
local RULE = string.rep("=", 42)

-- ==========================================================
-- GIAO DIỆN
-- ==========================================================
local Window = Rayfield:CreateWindow({
    Name = "Full Game Structure & Script Dumper",
    Icon = 0,
    LoadingTitle = "Game Architecture Extractor",
    LoadingSubtitle = "Tree + Remotes + Decompiler",
    Theme = "Default",
    ConfigurationSaving = { Enabled = false },
})

local DumpTab = Window:CreateTab("Game Dumper", 4483362458)
DumpTab:CreateSection("Cấu Hình Trích Xuất")

DumpTab:CreateToggle({
    Name = "Gom nhóm object đánh số (VD: Gleerock1..60)",
    CurrentValue = true,
    Flag = "GroupNumToggle",
    Callback = function(v) Config.GroupNumbered = v end,
})
DumpTab:CreateToggle({
    Name = "Kèm Attributes",
    CurrentValue = true,
    Flag = "AttrToggle",
    Callback = function(v) Config.IncludeAttributes = v end,
})
DumpTab:CreateToggle({
    Name = "Kèm CollectionService Tags",
    CurrentValue = true,
    Flag = "TagToggle",
    Callback = function(v) Config.IncludeTags = v end,
})
DumpTab:CreateToggle({
    Name = "Bỏ qua nhân vật người chơi khác",
    CurrentValue = true,
    Flag = "SkipCharToggle",
    Callback = function(v) Config.SkipOtherCharacters = v end,
})
DumpTab:CreateToggle({
    Name = "Quét cả nil instances (cần getnilinstances)",
    CurrentValue = true,
    Flag = "NilToggle",
    Callback = function(v) Config.IncludeNil = v end,
})
DumpTab:CreateToggle({
    Name = "Thêm script từ getscripts/getloadedmodules (loại CoreGui)",
    CurrentValue = true,
    Flag = "ExtraScriptsToggle",
    Callback = function(v) Config.IncludeExtraScripts = v end,
})
DumpTab:CreateToggle({
    Name = "Lưu mỗi script thành 1 file .lua riêng (thư mục Scripts)",
    CurrentValue = false,
    Flag = "PerScriptToggle",
    Callback = function(v) Config.OneFilePerScript = v end,
})
DumpTab:CreateSlider({
    Name = "Độ sâu cây tối đa",
    Range = { 3, 25 },
    Increment = 1,
    Suffix = " cấp",
    CurrentValue = 12,
    Flag = "DepthSlider",
    Callback = function(v) Config.MaxDepth = v end,
})
DumpTab:CreateSlider({
    Name = "Timeout decompile mỗi script",
    Range = { 2, 60 },
    Increment = 1,
    Suffix = " giây",
    CurrentValue = 20,
    Flag = "TimeoutSlider",
    Callback = function(v) Config.DecompileTimeout = v end,
})

DumpTab:CreateToggle({
    Name = "Hiện bảng tiến độ (progress bar + ETA)",
    CurrentValue = true,
    Flag = "HudToggle",
    Callback = function(v) Config.ShowHud = v end,
})
DumpTab:CreateSlider({
    Name = "Số luồng decompile song song (chỉ API)",
    Range = { 1, 8 },
    Increment = 1,
    Suffix = " luồng",
    CurrentValue = 4,
    Flag = "WorkersSlider",
    Callback = function(v) Config.Workers = v end,
})
DumpTab:CreateDropdown({
    Name = "Công cụ decompile",
    Options = { BACKEND_AUTO, BACKEND_API, BACKEND_EXEC },
    CurrentOption = { BACKEND_AUTO },
    MultipleOptions = false,
    Flag = "BackendDropdown",
    Callback = function(opt)
        local v = type(opt) == "table" and opt[1] or opt
        if v == BACKEND_API or v == BACKEND_EXEC or v == BACKEND_AUTO then
            Config.Backend = v
        end
    end,
})

local StatusLabel = DumpTab:CreateLabel("Trạng thái: sẵn sàng")

local function setStatus(text)
    pcall(function() StatusLabel:Set("Trạng thái: " .. text) end)
end

local function notify(title, content, duration)
    pcall(function()
        Rayfield:Notify({
            Title = title,
            Content = content,
            Duration = duration or 5,
            Image = 4483362458,
        })
    end)
end

-- ==========================================================
-- GHI FILE
-- ==========================================================
local function saveWhole(path, content)
    if Env.writefile then
        local ok = pcall(Env.writefile, path, content)
        if ok then return true, "Đã lưu file: " .. path end
    end
    if Env.setclipboard then
        local ok = pcall(Env.setclipboard, content)
        if ok then
            return true, ("Không ghi được file, đã copy %d ký tự vào Clipboard"):format(#content)
        end
    end
    return false, "Executor không hỗ trợ writefile lẫn setclipboard"
end

local function ensureDir(dir)
    if not Env.makefolder then return end
    local exists = false
    if Env.isfolder then
        local ok, res = pcall(Env.isfolder, dir)
        exists = ok and res or false
    end
    if not exists then pcall(Env.makefolder, dir) end
end

local function outPath(name)
    if Env.makefolder then
        return OutDir .. "/" .. name
    end
    return OutDir .. "_" .. (name:gsub("/", "_"))
end

local function sanitizeFileName(s)
    s = s:gsub("[^%w%._%-]", "_")
    if #s > 120 then s = s:sub(1, 120) end
    return s
end

-- Sink ghi theo khối (appendfile) để file lớn không giữ hết trong RAM.
-- Nếu thiếu appendfile thì gom hết rồi ghi 1 lần ở close().
local Sink = {}
Sink.__index = Sink

function Sink.new(path)
    local self = setmetatable({
        path = path,
        buf = {},
        bufSize = 0,
        started = false,
        err = nil,
        total = 0,
    }, Sink)
    if not (Env.writefile and Env.appendfile) then
        self.parts = {}
    end
    return self
end

function Sink:flush()
    if #self.buf == 0 then return true end
    local chunk = table.concat(self.buf, "\n") .. "\n"
    self.buf = {}
    self.bufSize = 0
    if self.parts then
        self.parts[#self.parts + 1] = chunk
        return true
    end
    local ok, err = pcall(function()
        if not self.started then
            Env.writefile(self.path, chunk)
            self.started = true
        else
            Env.appendfile(self.path, chunk)
        end
    end)
    if not ok then self.err = err end
    return ok
end

function Sink:write(text)
    self.total = self.total + #text + 1
    self.buf[#self.buf + 1] = text
    self.bufSize = self.bufSize + #text + 1
    if not self.parts and self.bufSize > 200000 then
        self:flush()
    end
end

function Sink:close()
    local ok = self:flush()
    if self.parts then
        return saveWhole(self.path, table.concat(self.parts))
    end
    if not ok then
        return false, "Lỗi ghi file " .. self.path .. ": " .. tostring(self.err)
    end
    if not self.started then
        return saveWhole(self.path, "")
    end
    return true, "Đã lưu file: " .. self.path
end

-- ==========================================================
-- TIỆN ÍCH INSTANCE
-- ==========================================================
local function tryService(name)
    local ok, svc = pcall(game.GetService, game, name)
    if ok then return svc end
    return nil
end

local function prop(inst, name)
    local ok, v = pcall(function() return inst[name] end)
    if ok then return v end
    return nil
end

local function fullPath(inst)
    local ok, name = pcall(inst.GetFullName, inst)
    if ok then return name end
    return tostring(inst)
end

-- Đường dẫn Lua dùng được ngay trong executor
local function luaPath(inst)
    local chain = {}
    local cur = inst
    while cur and cur ~= game do
        table.insert(chain, 1, cur)
        cur = cur.Parent
    end
    if cur ~= game then
        return "-- [nil-parent] " .. fullPath(inst)
    end
    if #chain == 0 then return "game" end
    local out = ("game:GetService(%q)"):format(chain[1].ClassName)
    for i = 2, #chain do
        out = out .. (":FindFirstChild(%q)"):format(chain[i].Name)
    end
    return out
end

local function extraInfo(inst)
    local tags = {}

    pcall(function()
        if inst:IsA("ValueBase") then
            tags[#tags + 1] = "Val=" .. tostring(inst.Value)
        elseif inst:IsA("ClickDetector") then
            tags[#tags + 1] = "MaxDist=" .. tostring(inst.MaxActivationDistance)
        elseif inst:IsA("ProximityPrompt") then
            tags[#tags + 1] = ("Action='%s', Object='%s', Dist=%s, Hold=%s"):format(
                tostring(inst.ActionText), tostring(inst.ObjectText),
                tostring(inst.MaxActivationDistance), tostring(inst.HoldDuration))
        elseif inst:IsA("RemoteEvent") or inst:IsA("RemoteFunction") or inst:IsA("UnreliableRemoteEvent") then
            tags[#tags + 1] = "REMOTE"
        elseif inst:IsA("BaseScript") then
            local enabled = prop(inst, "Enabled")
            if enabled ~= nil then tags[#tags + 1] = "Enabled=" .. tostring(enabled) end
            local rc = prop(inst, "RunContext")
            if rc ~= nil then tags[#tags + 1] = "RunContext=" .. tostring(rc) end
        end
    end)

    if Config.IncludeAttributes then
        pcall(function()
            local list = {}
            for k, v in pairs(inst:GetAttributes()) do
                list[#list + 1] = tostring(k) .. "=" .. tostring(v)
            end
            if #list > 0 then
                table.sort(list)
                tags[#tags + 1] = "Attrs={" .. table.concat(list, ", ") .. "}"
            end
        end)
    end

    if Config.IncludeTags then
        pcall(function()
            local list = CollectionService:GetTags(inst)
            if #list > 0 then
                table.sort(list)
                tags[#tags + 1] = "Tags={" .. table.concat(list, ", ") .. "}"
            end
        end)
    end

    if #tags > 0 then
        return " [" .. table.concat(tags, " | ") .. "]"
    end
    return ""
end

local function headerLines(title)
    return {
        RULE,
        title,
        ("PlaceId: %s | GameId: %s | JobId: %s"):format(
            tostring(game.PlaceId), tostring(game.GameId), tostring(game.JobId)),
        "Thời gian: " .. os.date("%Y-%m-%d %H:%M:%S") .. " | Người chơi: " .. LocalPlayer.Name,
        RULE,
    }
end

local function getRoots()
    local roots = {}
    local names = {
        "Workspace", "ReplicatedStorage", "ReplicatedFirst", "StarterGui", "StarterPack",
        "StarterPlayer", "Lighting", "SoundService", "Teams", "TextChatService",
    }
    for _, name in ipairs(names) do
        local svc = tryService(name)
        if svc then roots[#roots + 1] = svc end
    end
    roots[#roots + 1] = LocalPlayer
    return roots
end

local function getNilRoots()
    local list = {}
    if not (Config.IncludeNil and Env.getnilinstances) then return list end
    local ok, all = pcall(Env.getnilinstances)
    if not ok or type(all) ~= "table" then return list end
    for _, inst in ipairs(all) do
        if typeof(inst) == "Instance" and inst ~= game and inst.Parent == nil then
            list[#list + 1] = inst
        end
    end
    return list
end

local function byName(a, b) return a.Name < b.Name end

local function fmtNum(n) return ("%.0f"):format(n) end

-- ==========================================================
-- TIẾN ĐỘ: HUD + ETA
-- ==========================================================
local UserInputService = game:GetService("UserInputService")

local lastYield = os.clock()
local function maybeYield()
    if os.clock() - lastYield > 0.05 then
        task.wait()
        lastYield = os.clock()
    end
end

local function descCount(inst)
    local ok, d = pcall(inst.GetDescendants, inst)
    if ok then return #d end
    return 0
end

local function fmtTime(sec)
    sec = math.max(0, math.floor(sec + 0.5))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then return ("%d:%02d:%02d"):format(h, m, s) end
    return ("%d:%02d"):format(m, s)
end

local function fmtBytes(n)
    if n < 1024 then return ("%d B"):format(n) end
    if n < 1048576 then return ("%.1f KB"):format(n / 1024) end
    return ("%.2f MB"):format(n / 1048576)
end

local function textBar(frac, width)
    local filled = math.floor(frac * width + 0.5)
    return string.rep("#", filled) .. string.rep("-", width - filled)
end

local COLORS = {
    bg = Color3.fromRGB(24, 24, 30),
    track = Color3.fromRGB(52, 52, 64),
    run = Color3.fromRGB(80, 170, 255),
    ok = Color3.fromRGB(80, 200, 120),
    warn = Color3.fromRGB(235, 170, 60),
    bad = Color3.fromRGB(220, 80, 80),
    text = Color3.fromRGB(235, 235, 240),
    sub = Color3.fromRGB(160, 165, 180),
}

local Progress = {
    active = false,
    hud = nil,
    label = "",
    stepText = "",
    phaseName = "",
    unit = "",
    total = nil,
    done = 0,
    detail = "",
    stats = "",
    startT = 0,
    lastUi = 0,
    lastLabelT = 0,
    ema = nil,
    lastSampleT = 0,
    lastSampleDone = 0,
    closeToken = 0,
}

local function addCorner(inst, radius)
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, radius)
    c.Parent = inst
end

local function newLabel(parent, pos, size, textSize, color, bold, align)
    local l = Instance.new("TextLabel")
    l.BackgroundTransparency = 1
    l.Position = pos
    l.Size = size
    l.Font = bold and Enum.Font.SourceSansBold or Enum.Font.SourceSans
    l.TextSize = textSize
    l.TextColor3 = color
    l.Text = ""
    l.TextXAlignment = align or Enum.TextXAlignment.Left
    l.TextTruncate = Enum.TextTruncate.AtEnd
    l.Parent = parent
    return l
end

local function createHud()
    local ok, hud = pcall(function()
        local gui = Instance.new("ScreenGui")
        gui.Name = "GameDumperHUD"
        gui.ResetOnSpawn = false
        gui.DisplayOrder = 999
        if Env.protect_gui then pcall(Env.protect_gui, gui) end

        local candidates = {}
        if Env.gethui then
            local okH, h = pcall(Env.gethui)
            if okH and h then candidates[#candidates + 1] = h end
        end
        local cg = tryService("CoreGui")
        if cg then candidates[#candidates + 1] = cg end
        local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
        if pg then candidates[#candidates + 1] = pg end

        local parented = false
        for _, c in ipairs(candidates) do
            local okP = pcall(function() gui.Parent = c end)
            if okP and gui.Parent == c then
                parented = true
                break
            end
        end
        if not parented then
            gui:Destroy()
            error("không có nơi gắn HUD")
        end

        local frame = Instance.new("Frame")
        frame.Name = "Main"
        frame.AnchorPoint = Vector2.new(1, 0)
        frame.Position = UDim2.new(1, -20, 0, 20)
        frame.Size = UDim2.new(0, 380, 0, 186)
        frame.BackgroundColor3 = COLORS.bg
        frame.BorderSizePixel = 0
        frame.Active = true
        frame.Parent = gui
        addCorner(frame, 10)
        local stroke = Instance.new("UIStroke")
        stroke.Color = COLORS.track
        stroke.Thickness = 1
        stroke.Parent = frame

        local title = newLabel(frame, UDim2.new(0, 12, 0, 8), UDim2.new(1, -120, 0, 22), 18, COLORS.text, true)
        local step = newLabel(frame, UDim2.new(1, -112, 0, 8), UDim2.new(0, 76, 0, 22), 14, COLORS.sub, false, Enum.TextXAlignment.Right)

        local closeBtn = Instance.new("TextButton")
        closeBtn.Position = UDim2.new(1, -30, 0, 8)
        closeBtn.Size = UDim2.new(0, 22, 0, 22)
        closeBtn.BackgroundColor3 = COLORS.track
        closeBtn.BorderSizePixel = 0
        closeBtn.Font = Enum.Font.SourceSansBold
        closeBtn.TextSize = 14
        closeBtn.TextColor3 = COLORS.text
        closeBtn.Text = "X"
        closeBtn.Parent = frame
        addCorner(closeBtn, 6)

        local track = Instance.new("Frame")
        track.Position = UDim2.new(0, 12, 0, 40)
        track.Size = UDim2.new(1, -24, 0, 16)
        track.BackgroundColor3 = COLORS.track
        track.BorderSizePixel = 0
        track.Parent = frame
        addCorner(track, 8)

        local fill = Instance.new("Frame")
        fill.Size = UDim2.new(0, 0, 1, 0)
        fill.BackgroundColor3 = COLORS.run
        fill.BorderSizePixel = 0
        fill.Parent = track
        addCorner(fill, 8)

        local pct = newLabel(frame, UDim2.new(0, 12, 0, 62), UDim2.new(0.5, -12, 0, 18), 15, COLORS.text, true)
        local eta = newLabel(frame, UDim2.new(0.5, 0, 0, 62), UDim2.new(0.5, -12, 0, 18), 15, COLORS.sub, false, Enum.TextXAlignment.Right)
        local detail = newLabel(frame, UDim2.new(0, 12, 0, 84), UDim2.new(1, -24, 0, 18), 14, COLORS.sub)
        local stats = newLabel(frame, UDim2.new(0, 12, 0, 104), UDim2.new(1, -24, 0, 18), 14, COLORS.text)
        local timeL = newLabel(frame, UDim2.new(0, 12, 0, 124), UDim2.new(1, -24, 0, 18), 14, COLORS.sub)

        local cancelBtn = Instance.new("TextButton")
        cancelBtn.Position = UDim2.new(0, 12, 1, -34)
        cancelBtn.Size = UDim2.new(1, -24, 0, 26)
        cancelBtn.BackgroundColor3 = COLORS.bad
        cancelBtn.BorderSizePixel = 0
        cancelBtn.Font = Enum.Font.SourceSansBold
        cancelBtn.TextSize = 16
        cancelBtn.TextColor3 = COLORS.text
        cancelBtn.Text = "Hủy"
        cancelBtn.Parent = frame
        addCorner(cancelBtn, 6)

        local conns = {}
        conns[#conns + 1] = cancelBtn.Activated:Connect(function()
            if Progress.active then
                State.cancel = true
                cancelBtn.Text = "Đang hủy..."
            else
                Progress.destroy()
            end
        end)
        conns[#conns + 1] = closeBtn.Activated:Connect(function()
            Progress.destroy()
        end)

        -- kéo thả HUD
        local dragging, dragStart, startPos = false, nil, nil
        conns[#conns + 1] = frame.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
                dragging = true
                dragStart = input.Position
                startPos = frame.Position
                input.Changed:Connect(function()
                    if input.UserInputState == Enum.UserInputState.End then dragging = false end
                end)
            end
        end)
        conns[#conns + 1] = UserInputService.InputChanged:Connect(function(input)
            if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
                local d = input.Position - dragStart
                frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
            end
        end)

        return {
            gui = gui, frame = frame, title = title, step = step, fill = fill, pct = pct,
            eta = eta, detail = detail, stats = stats, time = timeL, cancel = cancelBtn,
            conns = conns,
        }
    end)
    if ok then return hud end
    return nil
end

function Progress.destroy()
    local hud = Progress.hud
    Progress.hud = nil
    if hud then
        for _, c in ipairs(hud.conns) do pcall(function() c:Disconnect() end) end
        pcall(function() hud.gui:Destroy() end)
    end
end

function Progress.render(force)
    local p = Progress
    local now = os.clock()
    if not force and now - p.lastUi < 0.1 then return end
    p.lastUi = now

    local dt = now - p.lastSampleT
    if dt >= 0.5 then
        local instant = (p.done - p.lastSampleDone) / dt
        p.ema = p.ema and (p.ema * 0.7 + instant * 0.3) or instant
        p.lastSampleT = now
        p.lastSampleDone = p.done
    end

    local total = p.total
    local elapsed = now - p.startT
    local frac = (total and total > 0) and math.clamp(p.done / total, 0, 1) or 0
    local overall = elapsed > 0 and p.done / elapsed or 0
    local rate = p.ema and ((overall + p.ema) / 2) or overall
    local etaSec
    if total and rate > 0 and p.done >= 2 and elapsed >= 2 then
        etaSec = math.max(0, (total - p.done) / rate)
    end

    local waitTag = (next(State.waiting) ~= nil) and "  [chờ rate limit]" or ""
    local pctText
    if total then
        pctText = ("%d%% | %d/%d %s"):format(math.floor(frac * 100), p.done, total, p.unit)
    else
        pctText = ("%d %s"):format(p.done, p.unit)
    end
    local etaText = etaSec and ("Còn ~" .. fmtTime(etaSec)) or (total and "Còn: đang tính..." or "")
    local timeText = "Đã chạy " .. fmtTime(elapsed)
    if rate > 0 and p.done >= 2 then
        timeText = timeText .. (" | %.1f %s/s"):format(rate, p.unit)
    end
    if etaSec then
        timeText = timeText .. " | xong lúc " .. os.date("%H:%M:%S", os.time() + math.floor(etaSec))
    end

    local hud = p.hud
    if hud then
        pcall(function()
            hud.title.Text = p.phaseName
            hud.step.Text = p.stepText
            hud.fill.Size = UDim2.new(frac, 0, 1, 0)
            hud.pct.Text = pctText
            hud.eta.Text = etaText
            hud.detail.Text = p.detail .. waitTag
            hud.stats.Text = p.stats
            hud.time.Text = timeText
        end)
    end

    if force or now - p.lastLabelT > 0.5 then
        p.lastLabelT = now
        setStatus(("[%s] %d%% | %s | %s"):format(
            textBar(frac, 16), math.floor(frac * 100),
            total and ("%d/%d"):format(p.done, total) or tostring(p.done),
            etaSec and ("ETA " .. fmtTime(etaSec)) or p.phaseName))
    end
end

function Progress.open(label)
    Progress.destroy()
    local p = Progress
    p.active = true
    p.label = label
    p.stepText = ""
    p.phaseName = label
    p.unit = ""
    p.total = nil
    p.done = 0
    p.detail = ""
    p.stats = ""
    p.startT = os.clock()
    p.ema = nil
    p.lastSampleT = p.startT
    p.lastSampleDone = 0
    p.closeToken = p.closeToken + 1
    if Config.ShowHud then p.hud = createHud() end
    Progress.render(true)
end

function Progress.step(i, n)
    Progress.stepText = ("Bước %d/%d"):format(i, n)
end

function Progress.phase(name, total, unit)
    local p = Progress
    p.phaseName = name
    p.total = total
    p.unit = unit or "mục"
    p.done = 0
    p.detail = ""
    p.stats = ""
    p.startT = os.clock()
    p.ema = nil
    p.lastSampleT = p.startT
    p.lastSampleDone = 0
    Progress.render(true)
end

function Progress.update(done, detail, stats)
    local p = Progress
    if not p.active then return end
    p.done = done
    if detail then p.detail = detail end
    if stats then p.stats = stats end
    Progress.render(false)
end

function Progress.close(kind, text, elapsed)
    local p = Progress
    p.active = false
    local color = (kind == "done" and COLORS.ok) or (kind == "cancel" and COLORS.warn) or COLORS.bad
    local heading = (kind == "done" and "Hoàn tất") or (kind == "cancel" and "Đã hủy") or "Có lỗi"
    local hud = p.hud
    if hud then
        pcall(function()
            hud.fill.BackgroundColor3 = color
            if kind == "done" then
                hud.fill.Size = UDim2.new(1, 0, 1, 0)
                hud.pct.Text = "100%"
            end
            hud.title.Text = heading
            hud.step.Text = ""
            hud.eta.Text = ""
            hud.detail.Text = text
            hud.time.Text = "Tổng thời gian: " .. fmtTime(elapsed)
            hud.cancel.Text = "Đóng"
            hud.cancel.BackgroundColor3 = COLORS.track
        end)
    end
    setStatus(heading .. " | " .. fmtTime(elapsed))
    print("[GameDumper] " .. heading .. " (" .. fmtTime(elapsed) .. "): " .. text)
    p.closeToken = p.closeToken + 1
    local token = p.closeToken
    task.delay(20, function()
        if Progress.closeToken == token and not Progress.active then Progress.destroy() end
    end)
end

-- ==========================================================
-- 1. CÂY THƯ MỤC
-- ==========================================================
local function buildEntries(children)
    local entries = {}
    if not (Config.GroupNumbered and #children > 5) then
        for _, c in ipairs(children) do entries[#entries + 1] = { inst = c } end
        return entries
    end

    local groups, keyOf = {}, {}
    for _, c in ipairs(children) do
        local prefix, num = c.Name:match("^(.-)(%d+)$")
        if prefix and prefix ~= "" then
            local key = prefix .. "|" .. c.ClassName
            local n = tonumber(num) or 0
            local g = groups[key]
            if not g then
                g = { prefix = prefix, className = c.ClassName, members = {}, min = n, max = n }
                groups[key] = g
            end
            g.members[#g.members + 1] = c
            if n < g.min then g.min = n end
            if n > g.max then g.max = n end
            keyOf[c] = key
        end
    end

    local emitted = {}
    for _, c in ipairs(children) do
        local key = keyOf[c]
        local g = key and groups[key]
        if g and #g.members >= Config.GroupMin then
            if not emitted[g] then
                emitted[g] = true
                entries[#entries + 1] = { group = g }
            end
        else
            entries[#entries + 1] = { inst = c }
        end
    end
    return entries
end

local function skipReason(inst)
    if inst:IsA("Terrain") then return "Terrain, bỏ qua chi tiết" end
    if Config.SkipOtherCharacters and inst.Parent == Workspace and inst:IsA("Model") then
        local ok, plr = pcall(Players.GetPlayerFromCharacter, Players, inst)
        if ok and plr and plr ~= LocalPlayer then return "OtherPlayerCharacter" end
    end
    return nil
end

local function dumpTree(sink)
    for _, l in ipairs(headerLines("FULL GAME HIERARCHY DUMP")) do sink:write(l) end
    sink:write("Ghi chú: nhóm [min..max] chỉ mở rộng phần con của object mẫu đầu tiên trong nhóm.")

    local roots = getRoots()
    local nilRoots = getNilRoots()
    local allRoots = {}
    for _, r in ipairs(roots) do allRoots[#allRoots + 1] = r end
    for _, r in ipairs(nilRoots) do allRoots[#allRoots + 1] = r end

    -- đếm trước tổng số object để tính % và ETA
    Progress.phase("Đếm object", #allRoots, "root")
    local total = 0
    for i, r in ipairs(allRoots) do
        if State.cancel then break end
        total = total + 1 + descCount(r)
        Progress.update(i, "Đang đếm: " .. r.Name, ("Tạm tính: %d object"):format(total))
        maybeYield()
    end

    Progress.phase("Quét cây thư mục", total, "object")

    local nodes, covered, tickN = 0, 0, 0
    local classCount = {}
    local currentRoot = ""

    local function traverse(instance, depth, indent)
        if State.cancel then return end

        local ok, children = pcall(instance.GetChildren, instance)
        if not ok or #children == 0 then return end
        if depth > Config.MaxDepth then
            sink:write(indent .. "└── ... (đạt giới hạn độ sâu)")
            covered = covered + descCount(instance)
            return
        end
        table.sort(children, byName)

        local entries = buildEntries(children)
        for i, entry in ipairs(entries) do
            if State.cancel then return end
            local isLast = (i == #entries)
            local branch = isLast and "└── " or "├── "
            local nextIndent = indent .. (isLast and "    " or "│   ")
            local label

            if entry.group then
                local g = entry.group
                local sample = g.members[1]
                nodes = nodes + #g.members
                covered = covered + #g.members
                for m = 2, #g.members do
                    covered = covered + descCount(g.members[m])
                end
                classCount[g.className] = (classCount[g.className] or 0) + #g.members
                label = g.prefix .. "*"
                sink:write(("%s%s%s[%s..%s] (%s) [x%d | mẫu='%s']%s"):format(
                    indent, branch, g.prefix, fmtNum(g.min), fmtNum(g.max),
                    g.className, #g.members, sample.Name, extraInfo(sample)))
                traverse(sample, depth + 1, nextIndent)
            else
                local inst = entry.inst
                nodes = nodes + 1
                covered = covered + 1
                classCount[inst.ClassName] = (classCount[inst.ClassName] or 0) + 1
                label = inst.Name
                local skip = skipReason(inst)
                if skip then
                    covered = covered + descCount(inst)
                    sink:write(("%s%s%s (%s)"):format(indent, branch, inst.Name, skip))
                else
                    sink:write(("%s%s%s (%s)%s"):format(indent, branch, inst.Name, inst.ClassName, extraInfo(inst)))
                    traverse(inst, depth + 1, nextIndent)
                end
            end

            tickN = tickN + 1
            if tickN % 25 == 0 then
                Progress.update(covered, currentRoot .. " > " .. label, ("Đã ghi: %d dòng | %s"):format(nodes, fmtBytes(sink.total)))
            end
            maybeYield()
        end
    end

    for _, root in ipairs(roots) do
        if State.cancel then break end
        currentRoot = root.Name
        covered = covered + 1
        sink:write("")
        sink:write(("[%s] (%s)%s"):format(fullPath(root), root.ClassName, extraInfo(root)))
        traverse(root, 1, "")
        Progress.update(covered, currentRoot)
    end

    if #nilRoots > 0 and not State.cancel then
        sink:write("")
        sink:write(("[NIL INSTANCES] (%d object cha = nil)"):format(#nilRoots))
        table.sort(nilRoots, byName)
        currentRoot = "nil"
        for _, inst in ipairs(nilRoots) do
            if State.cancel then break end
            nodes = nodes + 1
            covered = covered + 1
            classCount[inst.ClassName] = (classCount[inst.ClassName] or 0) + 1
            sink:write(("├── %s (%s)%s"):format(inst.Name, inst.ClassName, extraInfo(inst)))
            traverse(inst, 2, "│   ")
            Progress.update(covered, "nil > " .. inst.Name)
            maybeYield()
        end
    end

    if not State.cancel then Progress.update(math.max(covered, total), "Hoàn tất quét") end

    local classList = {}
    for cls, n in pairs(classCount) do classList[#classList + 1] = { cls, n } end
    table.sort(classList, function(a, b)
        if a[2] ~= b[2] then return a[2] > b[2] end
        return a[1] < b[1]
    end)
    sink:write("")
    sink:write("=== TOP CLASS (số object theo ClassName) ===")
    for i = 1, math.min(25, #classList) do
        sink:write(("%7d  %s"):format(classList[i][2], classList[i][1]))
    end

    sink:write("")
    sink:write(("=== TỔNG SỐ OBJECT ĐÃ QUÉT: %d%s ==="):format(nodes, State.cancel and " (BỊ HỦY, FILE CHƯA ĐẦY ĐỦ)" or ""))
    return nodes
end

-- ==========================================================
-- 2. REMOTES
-- ==========================================================
local REMOTE_CLASSES = { "RemoteEvent", "RemoteFunction", "UnreliableRemoteEvent", "BindableEvent", "BindableFunction" }

local function isRemoteLike(inst)
    for _, cls in ipairs(REMOTE_CLASSES) do
        if inst:IsA(cls) then return true end
    end
    return false
end

local function dumpRemotes(sink)
    for _, l in ipairs(headerLines("REMOTES & BINDABLES")) do sink:write(l) end

    local found, seen = {}, {}
    local function scan(root)
        if isRemoteLike(root) and not seen[root] then
            seen[root] = true
            found[#found + 1] = root
        end
        local ok, desc = pcall(root.GetDescendants, root)
        if not ok then return end
        for _, d in ipairs(desc) do
            if not seen[d] and isRemoteLike(d) then
                seen[d] = true
                found[#found + 1] = d
            end
            maybeYield()
        end
    end

    local allRoots = getRoots()
    for _, r in ipairs(getNilRoots()) do allRoots[#allRoots + 1] = r end

    Progress.phase("Quét Remote/Bindable", #allRoots, "root")
    for i, root in ipairs(allRoots) do
        if State.cancel then break end
        scan(root)
        Progress.update(i, "Đang quét: " .. root.Name, ("Đã tìm thấy: %d"):format(#found))
    end

    local paths = {}
    for _, r in ipairs(found) do paths[r] = fullPath(r) end
    table.sort(found, function(a, b) return paths[a] < paths[b] end)

    for _, r in ipairs(found) do
        sink:write(("[%s] %s%s"):format(r.ClassName, paths[r], extraInfo(r)))
        sink:write("    " .. luaPath(r))
    end
    sink:write("")
    sink:write(("=== TỔNG SỐ: %d%s ==="):format(#found, State.cancel and " (BỊ HỦY)" or ""))
    return #found
end

-- ==========================================================
-- 3. SCRIPTS
-- ==========================================================
local function isClientScript(inst)
    if inst:IsA("ModuleScript") or inst:IsA("LocalScript") then return true end
    if inst:IsA("Script") then
        local rc = prop(inst, "RunContext")
        return rc ~= nil and rc == Enum.RunContext.Client
    end
    return false
end

local function collectScripts(containers, includeExtra)
    local list, seen = {}, {}
    local function consider(inst)
        if typeof(inst) ~= "Instance" or seen[inst] then return end
        if not isClientScript(inst) then return end
        seen[inst] = true
        list[#list + 1] = inst
    end

    for i, c in ipairs(containers) do
        if State.cancel then break end
        consider(c)
        local ok, desc = pcall(c.GetDescendants, c)
        if ok then
            for _, d in ipairs(desc) do
                consider(d)
                maybeYield()
            end
        end
        Progress.update(i, "Đang duyệt: " .. c.Name, ("Tìm thấy: %d script"):format(#list))
    end

    if includeExtra then
        local coreGui = tryService("CoreGui")
        local corePackages = tryService("CorePackages")
        local function considerExtra(inst)
            if typeof(inst) ~= "Instance" then return end
            if coreGui and inst:IsDescendantOf(coreGui) then return end
            if corePackages and inst:IsDescendantOf(corePackages) then return end
            consider(inst)
        end
        if Env.getscripts then
            local ok, res = pcall(Env.getscripts)
            if ok and type(res) == "table" then
                for _, sc in ipairs(res) do considerExtra(sc) end
            end
        end
        if Env.getloadedmodules then
            local ok, res = pcall(Env.getloadedmodules)
            if ok and type(res) == "table" then
                for _, sc in ipairs(res) do considerExtra(sc) end
            end
        end
    end

    local paths = {}
    for _, sc in ipairs(list) do paths[sc] = fullPath(sc) end
    table.sort(list, function(a, b) return paths[a] < paths[b] end)
    return list, paths
end

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_CHARS = {}
for i = 1, 64 do B64_CHARS[i - 1] = B64_ALPHABET:sub(i, i) end

local function b64encodePure(data)
    local out, n = {}, 0
    local len = #data
    local full = len - (len % 3)
    for i = 1, full, 3 do
        local a, b, c = data:byte(i, i + 2)
        local v = a * 65536 + b * 256 + c
        n = n + 1
        out[n] = B64_CHARS[bit32.rshift(v, 18)] .. B64_CHARS[bit32.band(bit32.rshift(v, 12), 63)]
            .. B64_CHARS[bit32.band(bit32.rshift(v, 6), 63)] .. B64_CHARS[bit32.band(v, 63)]
    end
    local rest = len - full
    if rest == 1 then
        local a = data:byte(len)
        local v = a * 65536
        n = n + 1
        out[n] = B64_CHARS[bit32.rshift(v, 18)] .. B64_CHARS[bit32.band(bit32.rshift(v, 12), 63)] .. "=="
    elseif rest == 2 then
        local a, b = data:byte(len - 1, len)
        local v = a * 65536 + b * 256
        n = n + 1
        out[n] = B64_CHARS[bit32.rshift(v, 18)] .. B64_CHARS[bit32.band(bit32.rshift(v, 12), 63)]
            .. B64_CHARS[bit32.band(bit32.rshift(v, 6), 63)] .. "="
    end
    return table.concat(out)
end

-- Dùng base64 có sẵn của executor nếu có, nếu không thì dùng bản Luau thuần ở trên.
local function b64encode(data)
    local candidates = {
        crypt and crypt.base64encode,
        crypt and crypt.base64 and crypt.base64.encode,
        base64_encode,
        base64 and base64.encode,
    }
    for _, fn in ipairs(candidates) do
        if type(fn) == "function" then
            local ok, res = pcall(fn, data)
            if ok and type(res) == "string" and #res > 0 then return res end
        end
    end
    return b64encodePure(data)
end

-- Giới hạn request để không vượt rate limit của API (cửa sổ trượt 60 giây)
local RateWindow = {}
local function throttle()
    while not State.cancel do
        local now = os.clock()
        while #RateWindow > 0 and now - RateWindow[1] >= 60 do
            table.remove(RateWindow, 1)
        end
        if #RateWindow < API_LIMIT_PER_MINUTE then
            RateWindow[#RateWindow + 1] = now
            return
        end
        local me = coroutine.running()
        State.waiting[me] = true
        task.wait(math.max(0.2, 60 - (now - RateWindow[1])))
        State.waiting[me] = nil
    end
end

local function decompileViaApi(scr, noCache)
    if not Env.getscriptbytecode then return false, "thiếu getscriptbytecode()" end
    if not Env.request then return false, "thiếu hàm HTTP request của executor" end

    local okB, bytecode = pcall(Env.getscriptbytecode, scr)
    if not okB or type(bytecode) ~= "string" or #bytecode == 0 then
        return false, "không lấy được bytecode: " .. tostring(bytecode)
    end

    if not noCache then
        local cached = State.cache[bytecode]
        if cached then
            State.cacheHits = State.cacheHits + 1
            return true, cached
        end
    end

    local body = HttpService:JSONEncode({ script = b64encode(bytecode) })

    for attempt = 1, 3 do
        throttle()
        local okR, res = pcall(Env.request, {
            Url = API_URL,
            Method = "POST",
            Headers = { ["Content-Type"] = "application/json" },
            Body = body,
        })
        if not okR or type(res) ~= "table" then
            return false, "lỗi HTTP: " .. tostring(res)
        end
        local code = res.StatusCode
        if code == 429 then
            task.wait(3 * attempt)
        elseif (code == nil or (code >= 200 and code < 300)) and type(res.Body) == "string" and #res.Body > 0 then
            local src = res.Body
            if not noCache and State.cacheBytes + #bytecode + #src <= CACHE_LIMIT then
                State.cache[bytecode] = src
                State.cacheBytes = State.cacheBytes + #bytecode + #src
            end
            return true, src
        else
            return false, ("API trả về %s: %s"):format(tostring(code), tostring(res.Body):sub(1, 200))
        end
    end
    return false, "bị rate limit (429) liên tục"
end

local function runBackend(scr)
    local apiErr
    if Config.Backend ~= BACKEND_EXEC then
        local ok, res = decompileViaApi(scr)
        if ok then return true, res end
        apiErr = res
        if Config.Backend == BACKEND_API then return false, res end
    end
    if Env.decompile then
        local ok, res = pcall(Env.decompile, scr)
        if ok and type(res) == "string" and #res > 0 then return true, res end
        local execErr = ok and "decompile() trả về chuỗi rỗng" or tostring(res)
        if apiErr then
            return false, "lua.expert: " .. tostring(apiErr) .. " | decompile(): " .. execErr
        end
        return false, execErr
    end
    return false, tostring(apiErr or "không có công cụ decompile khả dụng")
end

local function backendAvailable()
    local apiOk = Env.getscriptbytecode ~= nil and Env.request ~= nil
    if Config.Backend == BACKEND_API then
        if apiOk then return true end
        return false, "Thiếu getscriptbytecode() hoặc hàm HTTP request, không gọi được lua.expert API"
    elseif Config.Backend == BACKEND_EXEC then
        if Env.decompile then return true end
        return false, "Executor không hỗ trợ decompile()"
    end
    if apiOk or Env.decompile then return true end
    return false, "Executor thiếu cả (getscriptbytecode + request) lẫn decompile()"
end

-- Timeout không tính thời gian chờ rate limit
local function decompileWithTimeout(scr, timeout)
    local done, ok, result = false, false, nil
    local thread = task.spawn(function()
        local okS, a, b = pcall(runBackend, scr)
        if okS then
            ok, result = a, b
        else
            ok, result = false, tostring(a)
        end
        done = true
    end)

    local deadline = os.clock() + timeout
    local last = os.clock()
    while not done do
        local now = os.clock()
        if next(State.waiting) ~= nil then deadline = deadline + (now - last) end
        last = now
        if now >= deadline then break end
        task.wait()
    end

    if not done then
        State.waiting[thread] = nil
        pcall(task.cancel, thread)
        return false, ("timeout sau %ds"):format(timeout)
    end
    return ok, result
end

local function dumpScripts(scripts, paths, title, fileName)
    local available, why = backendAvailable()
    if not available then return false, why end

    if Config.OneFilePerScript then ensureDir(OutDir .. "/Scripts") end

    local sink = Sink.new(outPath(fileName))
    for _, l in ipairs(headerLines(title)) do sink:write(l) end
    local workers = (Config.Backend == BACKEND_EXEC) and 1 or Config.Workers
    sink:write(("Công cụ decompile: %s | luồng song song: %d"):format(Config.Backend, workers))

    local total = #scripts
    Progress.phase("Decompile script", total, "script")

    local results, inFlight = {}, {}
    local nextIdx, finished, activeWorkers = 1, 0, workers
    local okCount, failCount, bytes = 0, 0, 0
    local hits0 = State.cacheHits
    local failed = {}

    local function worker()
        local okW = pcall(function()
            while not State.cancel do
                local idx = nextIdx
                if idx > total then return end
                nextIdx = idx + 1
                local scr = scripts[idx]
                inFlight[idx] = scr.Name
                local ok, src = decompileWithTimeout(scr, Config.DecompileTimeout)
                inFlight[idx] = nil
                local valid = ok and type(src) == "string" and #src > 0
                local reason
                if valid then
                    okCount = okCount + 1
                    bytes = bytes + #src
                else
                    failCount = failCount + 1
                    if ok and type(src) == "string" then
                        reason = "decompile trả về chuỗi rỗng"
                    else
                        reason = (tostring(src):gsub("%s+", " "))
                    end
                end
                results[idx] = { ok = valid, src = src, reason = reason }
                finished = finished + 1
            end
        end)
        if not okW then failCount = failCount + 0 end
        activeWorkers = activeWorkers - 1
    end

    for _ = 1, workers do task.spawn(worker) end

    local function detailText()
        local names, n = {}, 0
        for _, name in pairs(inFlight) do
            n = n + 1
            if n <= 3 then names[#names + 1] = name end
        end
        if n == 0 then return "Đang ghi kết quả..." end
        return "Đang xử lý: " .. table.concat(names, ", ") .. (n > 3 and (" (+" .. (n - 3) .. ")") or "")
    end

    local function statsText()
        return ("OK %d | Lỗi %d | Cache %d | %s"):format(okCount, failCount, State.cacheHits - hits0, fmtBytes(bytes))
    end

    -- ghi kết quả theo đúng thứ tự script, dù các luồng xong lệch nhau
    local writeIdx = 1
    while true do
        Progress.update(finished, detailText(), statsText())
        local r = results[writeIdx]
        if r then
            local scr = scripts[writeIdx]
            local path = paths[scr]
            sink:write(("\n\n-- [%d/%d] %s (%s)%s"):format(writeIdx, total, path, scr.ClassName, extraInfo(scr)))
            sink:write("-- " .. string.rep("=", 40))
            if r.ok then
                sink:write(r.src)
                if Config.OneFilePerScript and Env.writefile then
                    local fname = ("Scripts/%04d_%s.lua"):format(writeIdx, sanitizeFileName(path))
                    local header = ("-- %s\n-- Class: %s\n\n"):format(path, scr.ClassName)
                    pcall(Env.writefile, outPath(fname), header .. r.src)
                end
            else
                sink:write("-- [Lỗi Decompile]: " .. r.reason)
                failed[#failed + 1] = { inst = scr, path = path, reason = r.reason }
            end
            results[writeIdx] = nil
            writeIdx = writeIdx + 1
            maybeYield()
        elseif writeIdx > total or activeWorkers == 0 then
            break
        else
            task.wait(0.05)
        end
    end

    local processed = writeIdx - 1
    if processed < total then
        sink:write(("\n-- [ĐÃ HỦY] dừng sau %d/%d script"):format(processed, total))
    end
    if #failed > 0 then
        sink:write("")
        sink:write("=== SCRIPT LỖI ===")
        for _, f in ipairs(failed) do
            sink:write(("%s  ->  %s"):format(f.path, f.reason))
        end
    end
    local cached = State.cacheHits - hits0
    sink:write("")
    sink:write(("=== DECOMPILE: %d thành công, %d lỗi, %d/%d script, %d lấy từ cache ==="):format(
        okCount, failCount, processed, total, cached))

    local saved, msg = sink:close()
    State.lastFailed = {}
    for _, f in ipairs(failed) do State.lastFailed[#State.lastFailed + 1] = f.inst end

    local info = {
        ok = okCount, fail = failCount, total = total, processed = processed,
        cached = cached, bytes = sink.total, failed = failed,
    }
    return saved, ("%s (%d/%d script, %d lỗi, %d cache)"):format(msg, okCount, total, failCount, cached), info
end

-- ==========================================================
-- CHẠY TÁC VỤ
-- ==========================================================
local function runTask(label, fn)
    if State.busy then
        notify("Đang bận", "Một tác vụ khác đang chạy, bấm Hủy hoặc đợi nó xong.", 3)
        return
    end
    State.busy = true
    State.cancel = false
    task.spawn(function()
        ensureDir(OutDir)
        State.waiting = {}
        local t0 = os.clock()
        Progress.open(label)
        local pok, success, msg = pcall(fn)
        local elapsed = os.clock() - t0
        local cancelled = State.cancel
        State.busy = false

        if not pok then
            Progress.close("error", "Lỗi script: " .. tostring(success), elapsed)
            notify("Lỗi script", tostring(success), 8)
            return
        end
        local text = tostring(msg)
        local kind = cancelled and "cancel" or (success and "done" or "error")
        Progress.close(kind, (text:gsub("\n", " | ")), elapsed)
        local title = (kind == "done" and "Hoàn tất") or (kind == "cancel" and "Đã hủy (file dở dang)") or "Lỗi"
        notify(title .. " - " .. fmtTime(elapsed), text, 8)
    end)
end

local function resolveInstance(pathStr)
    pathStr = pathStr:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^game%.", "")
    local cur = game
    local first = true
    for part in pathStr:gmatch("[^%.]+") do
        if first and part == "LocalPlayer" then
            cur = LocalPlayer
        else
            cur = cur and cur:FindFirstChild(part)
        end
        first = false
        if not cur then return nil end
    end
    if cur == game then return nil end
    return cur
end

local function allContainers()
    local containers = getRoots()
    for _, n in ipairs(getNilRoots()) do containers[#containers + 1] = n end
    return containers
end

local function actionTree()
    local sink = Sink.new(outPath("Tree.txt"))
    local nodes = dumpTree(sink)
    local ok, msg = sink:close()
    return ok, ("%s (%d object, %s)"):format(msg, nodes, fmtBytes(sink.total)), { nodes = nodes, bytes = sink.total }
end

local function actionRemotes()
    local sink = Sink.new(outPath("Remotes.txt"))
    local n = dumpRemotes(sink)
    local ok, msg = sink:close()
    return ok, ("%s (%d remote/bindable)"):format(msg, n), { count = n }
end

local function actionAllScripts()
    local containers = allContainers()
    Progress.phase("Thu thập script", #containers, "container")
    local scripts, paths = collectScripts(containers, Config.IncludeExtraScripts)
    if State.cancel then return false, "Đã hủy khi đang thu thập script" end
    if #scripts == 0 then return false, "Không tìm thấy script client nào" end
    return dumpScripts(scripts, paths, "FULL GAME CLIENT & MODULE SCRIPTS", "Scripts_All.txt")
end

local function actionCustomScripts()
    local target = resolveInstance(Config.CustomPath)
    if not target then
        return false, "Không tìm thấy đường dẫn: " .. Config.CustomPath
    end
    Progress.phase("Thu thập script", 1, "container")
    local scripts, paths = collectScripts({ target }, false)
    if #scripts == 0 then return false, "Không có script nào trong " .. Config.CustomPath end
    return dumpScripts(scripts, paths, "SCRIPTS: " .. fullPath(target), "Scripts_Custom.txt")
end

local function actionRetryFailed()
    local list = State.lastFailed
    if not list or #list == 0 then
        return false, "Không có script lỗi nào từ lần decompile trước"
    end
    local scripts, paths = {}, {}
    for _, sc in ipairs(list) do
        scripts[#scripts + 1] = sc
        paths[sc] = fullPath(sc)
    end
    return dumpScripts(scripts, paths, "RETRY SCRIPT LỖI", "Scripts_Retry.txt")
end

local function actionEverything()
    local t0 = os.clock()
    local steps = {
        { "Tree", actionTree },
        { "Remotes", actionRemotes },
        { "Scripts", actionAllScripts },
    }
    local results, allOk = {}, true
    for i, step in ipairs(steps) do
        if State.cancel then break end
        Progress.step(i, #steps)
        local stepT0 = os.clock()
        local ok, msg, info = step[2]()
        allOk = allOk and ok
        results[#results + 1] = { name = step[1], ok = ok, msg = tostring(msg), secs = os.clock() - stepT0, info = info }
    end
    Progress.stepText = ""

    local sink = Sink.new(outPath("Summary.txt"))
    for _, l in ipairs(headerLines("DUMP SUMMARY")) do sink:write(l) end
    local lines = {}
    for _, r in ipairs(results) do
        local line = ("[%s] %s | %s | %s"):format(r.ok and "OK" or "LỖI", r.name, fmtTime(r.secs), r.msg)
        sink:write(line)
        lines[#lines + 1] = line
    end
    local totalLine = ("Tổng thời gian: %s%s"):format(fmtTime(os.clock() - t0), State.cancel and " (ĐÃ HỦY)" or "")
    sink:write(totalLine)

    local scriptsInfo = results[3] and results[3].info
    if scriptsInfo and scriptsInfo.failed and #scriptsInfo.failed > 0 then
        sink:write("")
        sink:write(("=== SCRIPT LỖI (%d, hiển thị tối đa 200) ==="):format(#scriptsInfo.failed))
        for i = 1, math.min(200, #scriptsInfo.failed) do
            local f = scriptsInfo.failed[i]
            sink:write(("%s  ->  %s"):format(f.path, f.reason))
        end
        sink:write("Mẹo: bấm nút 'Decompile lại script lỗi', hoặc đổi công cụ decompile rồi thử lại.")
    end
    local _, sumMsg = sink:close()
    lines[#lines + 1] = totalLine
    lines[#lines + 1] = sumMsg
    return allOk, table.concat(lines, "\n")
end

local function actionDiagnose()
    local caps = {
        { "writefile", Env.writefile }, { "appendfile", Env.appendfile },
        { "makefolder", Env.makefolder }, { "isfolder", Env.isfolder },
        { "decompile", Env.decompile }, { "getscriptbytecode", Env.getscriptbytecode },
        { "request (HTTP)", Env.request }, { "getnilinstances", Env.getnilinstances },
        { "getscripts", Env.getscripts }, { "getloadedmodules", Env.getloadedmodules },
        { "setclipboard", Env.setclipboard }, { "gethui", Env.gethui },
    }
    local have, missing = {}, {}
    for _, c in ipairs(caps) do
        if c[2] then have[#have + 1] = c[1] else missing[#missing + 1] = c[1] end
    end
    local lines = { "CÓ: " .. table.concat(have, ", ") }
    if #missing > 0 then lines[#lines + 1] = "THIẾU: " .. table.concat(missing, ", ") end

    Progress.phase("Test lua.expert API", 1, "request")
    local sample
    for _, root in ipairs({ LocalPlayer, tryService("ReplicatedStorage") }) do
        if root and not sample then
            local list = collectScripts({ root }, false)
            if #list > 0 then sample = list[1] end
        end
    end

    if not (Env.getscriptbytecode and Env.request) then
        lines[#lines + 1] = "API: bỏ qua test vì thiếu getscriptbytecode/request"
    elseif not sample then
        lines[#lines + 1] = "API: không có script mẫu để test"
    else
        local t0 = os.clock()
        local ok, res = decompileViaApi(sample, true)
        local dt = os.clock() - t0
        if ok then
            lines[#lines + 1] = ("API: OK trong %.2fs (%d ký tự, script '%s')"):format(dt, #res, sample.Name)
        else
            lines[#lines + 1] = ("API: LỖI sau %.2fs: %s"):format(dt, tostring(res))
        end
    end
    Progress.update(1, "Xong")
    local msg = table.concat(lines, "\n")
    print("[GameDumper] chẩn đoán:\n" .. msg)
    return true, msg
end

-- ==========================================================
-- NÚT BẤM
-- ==========================================================
DumpTab:CreateSection("Trích Xuất Cấu Trúc & Mã Nguồn")

DumpTab:CreateButton({
    Name = "1. Dump cây thư mục toàn game (Tree.txt)",
    Callback = function() runTask("Dump cây thư mục...", actionTree) end,
})
DumpTab:CreateButton({
    Name = "2. Dump danh sách Remote/Bindable (Remotes.txt)",
    Callback = function() runTask("Dump remotes...", actionRemotes) end,
})
DumpTab:CreateButton({
    Name = "3. Decompile TOÀN BỘ script client (Scripts_All.txt)",
    Callback = function() runTask("Decompile toàn bộ script, có thể mất lâu...", actionAllScripts) end,
})
DumpTab:CreateButton({
    Name = "4. Dump TẤT CẢ (Tree + Remotes + Scripts)",
    Callback = function() runTask("Dump tất cả...", actionEverything) end,
})

DumpTab:CreateButton({
    Name = "5. Decompile lại các script bị lỗi (Scripts_Retry.txt)",
    Callback = function() runTask("Decompile lại script lỗi...", actionRetryFailed) end,
})

DumpTab:CreateSection("Decompile Thư Mục Tùy Chọn")

DumpTab:CreateInput({
    Name = "Đường dẫn (VD: ReplicatedStorage.Network)",
    PlaceholderText = "ReplicatedStorage.Network",
    RemoveTextAfterFocusLost = false,
    Callback = function(text)
        if text and text ~= "" then Config.CustomPath = text end
    end,
})
DumpTab:CreateButton({
    Name = "Decompile thư mục đã nhập (Scripts_Custom.txt)",
    Callback = function() runTask("Decompile " .. Config.CustomPath, actionCustomScripts) end,
})

DumpTab:CreateSection("Điều Khiển")

DumpTab:CreateButton({
    Name = "Kiểm tra executor & test lua.expert API",
    Callback = function() runTask("Kiểm tra executor & API...", actionDiagnose) end,
})

DumpTab:CreateButton({
    Name = "Hủy tác vụ đang chạy",
    Callback = function()
        if State.busy then
            State.cancel = true
            setStatus("đang hủy...")
        end
    end,
})
DumpTab:CreateButton({
    Name = "Đóng Menu",
    Callback = function()
        State.cancel = true
        Rayfield:Destroy()
    end,
})