--[[
    FIKIRLERLE SAVAS - WISH INTELLIGENCE / DEVELOPER PLUS / FLUENT
    Target PlaceId: 90504535298738

    Main features:
      1) Reads the game's live GameConfig counter dictionary and attack/defense lists.
      2) Indexes AnimeKits.WORD_KIT, NAMES and KITS as a separate kit/name library.
      3) Detects the current arena, phase, role and NextWord from replicated attributes.
      4) Waits for the game's real defense typing window (Alive / TypeOpen / TypeClose).
      5) Matches longest known attack phrases before considering shorter phrases.
      6) Prioritizes counter words that belong to the game's DICE_DEFEND/BuiltWords pools.
      7) Respects per-round UsedDefense and avoids stale WordTyped fallback data.
      8) Keeps a small in-session history and a searchable library browser.
      9) Adds authorized, read-only CrateDrops highlight/labels/rarity filters.

    SAFETY / SCOPE:
      - Read-only game-state inspection.
      - Does not call gameplay remotes; it may call FWS_DebugAuth once to verify developer permission.
      - Does NOT auto-submit a word or modify server state.
      - The Copy button uses an executor clipboard function when available.
      - Drop visuals require a server-side FWS_DebugAuth RemoteFunction allowlist check.
      - Drop visuals read Workspace.CrateDrops; no pickup, teleport, or remote calls.

    Runtime requirement:
      - Fluent 1.1.0-compatible executor environment with loadstring + game:HttpGet.
]]

--// Target guard -------------------------------------------------------------
local TARGET_PLACE_ID = 90504535298738
if game.PlaceId ~= TARGET_PLACE_ID then
    warn(('[Wish Intelligence] Wrong PlaceId. Expected %d, got %d.'):format(TARGET_PLACE_ID, game.PlaceId))
    return
end

--// Services -----------------------------------------------------------------
local Players = game:GetService('Players')
local ReplicatedStorage = game:GetService('ReplicatedStorage')
local Workspace = game:GetService('Workspace')

local LocalPlayer = Players.LocalPlayer
local Shared = ReplicatedStorage:WaitForChild('Shared', 10)
local Remotes = ReplicatedStorage:FindFirstChild('Remotes')
if not Shared then
    warn('[Wish Intelligence] ReplicatedStorage.Shared bulunamadı.')
    return
end

local function safeRequire(module)
    if not module or not module:IsA('ModuleScript') then
        return nil, 'ModuleScript bulunamadı'
    end
    local ok, result = pcall(require, module)
    if not ok then
        return nil, tostring(result)
    end
    if type(result) ~= 'table' then
        return nil, 'Modül bir table döndürmedi'
    end
    return result
end

local GameConfig, gameConfigError = safeRequire(Shared:FindFirstChild('GameConfig'))
if not GameConfig then
    warn('[Wish Intelligence] GameConfig yüklenemedi: ' .. tostring(gameConfigError))
    return
end

local AnimeKits, animeKitsError = safeRequire(Shared:FindFirstChild('AnimeKits'))
if not AnimeKits then
    warn('[Wish Intelligence] AnimeKits yüklenemedi; counter analiz yine çalışabilir: ' .. tostring(animeKitsError))
    AnimeKits = { WORD_KIT = {}, NAMES = {}, KITS = {}, TEAM_NAMES = {}, TEAM_WORD = {} }
end

-- Optional item metadata used only to name already-replicated crate results.
local Cosmetics = safeRequire(Shared:FindFirstChild('Cosmetics')) or { RARITY = {} }
local Season1 = safeRequire(Shared:FindFirstChild('Season1')) or {}

--// Fluent loader ------------------------------------------------------------
local FLUENT_URL = 'https://github.com/dawid-scripts/Fluent/releases/latest/download/main.lua'
local fluentOk, FluentOrError = pcall(function()
    local source = game:HttpGet(FLUENT_URL)
    assert(type(source) == 'string' and #source > 1000, 'Fluent kaynağı boş veya eksik')
    local chunk = loadstring(source)
    assert(type(chunk) == 'function', 'loadstring kullanılamıyor')
    return chunk()
end)

if not fluentOk or type(FluentOrError) ~= 'table' then
    warn('[Wish Intelligence] Fluent yüklenemedi:', FluentOrError)
    return
end

local Fluent = FluentOrError
local viewport = Workspace.CurrentCamera and Workspace.CurrentCamera.ViewportSize
local responsiveSize = (viewport and viewport.X <= 720) and UDim2.new(0.94, 0, 0.82, 0) or UDim2.fromOffset(590, 520)

local Window = Fluent:CreateWindow({
    Title = 'Fikirlerle Savaş | Wish Intelligence',
    SubTitle = 'GameConfig Counter Matrix • Read-only assistant',
    TabWidth = 140,
    Size = responsiveSize,
    Acrylic = false,
    Theme = 'Dark',
    MinimizeKey = Enum.KeyCode.RightControl
})

local Tabs = {
    Overview = Window:AddTab({ Title = 'Genel', Icon = 'layout-dashboard' }),
    Wish = Window:AddTab({ Title = 'Wish Counter', Icon = 'shield-check' }),
    Library = Window:AddTab({ Title = 'Kütüphane', Icon = 'book-open' }),
    Rounds = Window:AddTab({ Title = 'Tur Takibi', Icon = 'refresh-cw' }),
    Drops = Window:AddTab({ Title = 'Drop Debug', Icon = 'package' }),
    Settings = Window:AddTab({ Title = 'Ayarlar', Icon = 'settings' })
}

--// State --------------------------------------------------------------------
local destroyed = false
local connections = {}
local history = {}
local recentFeed = {}
local lastControlValues = setmetatable({}, { __mode = 'k' })
local currentDefensePhrase = ''
local typedAttackText = ''
local searchText = ''
local maxHistory = 60
local analysisOutput, defenseOutput, counterOutput, historyOutput, availabilityOutput

-- Authorized, read-only supply-crate visualization. A server-side
-- FWS_DebugAuth RemoteFunction must approve a trusted developer/tester UserId.
local dropSettings = {
    Chams = false,
    Labels = false,
    XRay = false,
    HighRarityOnly = false,
    JackpotOnly = false,
    RareAlerts = true,
    MaxDistance = 650
}
local dropVisuals = setmetatable({}, { __mode = 'k' })
local dropSeen = setmetatable({}, { __mode = 'k' })
local dropAlerted = setmetatable({}, { __mode = 'k' })
local dropFolder = nil
local dropFeed = {}
local dropStatusOutput, dropListOutput, dropFeedOutput
local lastDropUpdate = 0
local safeSetValue
local dropDebugAuthorized = false
local DEBUG_AUTH_REMOTE = 'FWS_DebugAuth'

local function notify(title, content, duration)
    if destroyed then return end
    pcall(function()
        Fluent:Notify({
            Title = title,
            Content = tostring(content),
            Duration = duration or 4
        })
    end)
end


local function copyDefensePhrase(text)
    local value = tostring(text or '')
    if value == '' then
        return false, 'Kopyalanacak savunma metni yok.'
    end
    local clipboard = setclipboard or toclipboard
    if type(clipboard) ~= 'function' then
        return false, 'Bu çalışma ortamı pano API sağlamıyor.'
    end
    local ok, err = pcall(clipboard, value)
    if ok then
        return true
    end
    return false, tostring(err)
end

local function addConnection(connection)
    if connection then
        table.insert(connections, connection)
    end
    return connection
end

--// Authorized supply-drop visualizer ---------------------------------------
-- This reads only Workspace.CrateDrops and replicated attributes. The sole
-- remote request is a server-side permission query; no gameplay action is sent.
local DROP_RARITY_COLORS = {
    Common = Color3.fromRGB(214, 214, 214),
    Rare = Color3.fromRGB(96, 222, 255),
    Epic = Color3.fromRGB(234, 120, 255),
    Legendary = Color3.fromRGB(255, 232, 92),
    Mythic = Color3.fromRGB(255, 96, 80),
    Divine = Color3.fromRGB(120, 255, 230)
}

local function hasDropDebugPermission()
    return dropDebugAuthorized == true
end

local function requestDropDebugPermission()
    local remote = ReplicatedStorage:FindFirstChild(DEBUG_AUTH_REMOTE)
    if not remote or not remote:IsA('RemoteFunction') then
        dropDebugAuthorized = false
        return false, 'ReplicatedStorage.FWS_DebugAuth RemoteFunction bulunamadı.'
    end

    local ok, result = pcall(function()
        return remote:InvokeServer()
    end)
    if not ok then
        dropDebugAuthorized = false
        return false, tostring(result)
    end

    dropDebugAuthorized = result == true
    if dropDebugAuthorized then
        return true, 'Sunucu geliştirici iznini onayladı.'
    end
    return false, 'Sunucu bu UserId için geliştirici izni vermedi.'
end

local function getDropRarity(model)
    local value = model:GetAttribute('Rarity')
    if type(value) ~= 'string' or value == '' then
        return 'Common'
    end
    return value
end

local function getDropColor(rarity)
    local cfg = type(Cosmetics) == 'table' and type(Cosmetics.RARITY) == 'table'
        and Cosmetics.RARITY[rarity]
    if type(cfg) == 'table' and typeof(cfg.color) == 'Color3' then
        return cfg.color
    end
    return DROP_RARITY_COLORS[rarity] or Color3.fromRGB(255, 255, 255)
end

local function resolveDropItemName(resultId)
    if resultId == nil or tostring(resultId) == '' then
        return nil
    end
    resultId = tostring(resultId)

    local item
    if type(Cosmetics) == 'table' and type(Cosmetics.byId) == 'function' then
        local ok, result = pcall(Cosmetics.byId, resultId)
        if ok and type(result) == 'table' then
            item = result
        end
    end
    if not item and type(Season1) == 'table' and type(Season1.byId) == 'function' then
        local ok, result = pcall(Season1.byId, resultId)
        if ok and type(result) == 'table' then
            item = result
        end
    end

    if item and type(item.name) == 'string' and item.name ~= '' then
        return item.name
    end
    return resultId
end

local function getDropAnchor(model)
    if model.PrimaryPart and model.PrimaryPart:IsA('BasePart') then
        return model.PrimaryPart
    end
    local body = model:FindFirstChild('Body', true)
    if body and body:IsA('BasePart') then
        return body
    end
    return model:FindFirstChildWhichIsA('BasePart', true)
end

local function destroyDropVisual(model)
    local record = dropVisuals[model]
    if record then
        if record.Highlight then pcall(function() record.Highlight:Destroy() end) end
        if record.Gui then pcall(function() record.Gui:Destroy() end) end
        dropVisuals[model] = nil
    else
        if model and model.Parent then
            local oldHighlight = model:FindFirstChild('FWS_DropDebug_Highlight')
            if oldHighlight and oldHighlight:IsA('Highlight') then
                oldHighlight:Destroy()
            end
        end
    end
end

local function clearDropVisuals()
    local models = {}
    for model in pairs(dropVisuals) do
        table.insert(models, model)
    end
    for _, model in ipairs(models) do
        destroyDropVisual(model)
    end
end

local function getDropRecord(model)
    local record = dropVisuals[model]
    if record then return record end
    record = {}
    dropVisuals[model] = record
    return record
end

local function ensureDropHighlight(model, record)
    if record.Highlight and record.Highlight.Parent then
        return record.Highlight
    end
    local highlight = Instance.new('Highlight')
    highlight.Name = 'FWS_DropDebug_Highlight'
    highlight.Adornee = model
    highlight.FillTransparency = 0.82
    highlight.OutlineTransparency = 0.05
    highlight.DepthMode = dropSettings.XRay
        and Enum.HighlightDepthMode.AlwaysOnTop
        or Enum.HighlightDepthMode.Occluded
    highlight.Parent = model
    record.Highlight = highlight
    return highlight
end

local function ensureDropLabel(model, record)
    if record.Gui and record.Gui.Parent then
        return record.Gui, record.Text
    end
    local playerGui = LocalPlayer:FindFirstChildOfClass('PlayerGui')
    if not playerGui then return nil, nil end

    local gui = Instance.new('BillboardGui')
    gui.Name = 'FWS_DropDebug_Label'
    gui.Size = UDim2.fromOffset(210, 58)
    gui.StudsOffsetWorldSpace = Vector3.new(0, 4.3, 0)
    gui.LightInfluence = 0
    gui.AlwaysOnTop = false
    gui.MaxDistance = dropSettings.MaxDistance
    gui.Enabled = false
    gui.Parent = playerGui

    local label = Instance.new('TextLabel')
    label.Name = 'Text'
    label.BackgroundColor3 = Color3.fromRGB(18, 20, 26)
    label.BackgroundTransparency = 0.18
    label.BorderSizePixel = 0
    label.Size = UDim2.fromScale(1, 1)
    label.Font = Enum.Font.GothamSemibold
    label.TextColor3 = Color3.fromRGB(255, 255, 255)
    label.TextStrokeTransparency = 0.65
    label.TextSize = 12
    label.TextWrapped = true
    label.Text = 'SUPPLY DROP'
    label.Parent = gui

    local corner = Instance.new('UICorner')
    corner.CornerRadius = UDim.new(0, 7)
    corner.Parent = label

    record.Gui = gui
    record.Text = label
    return gui, label
end

local function addDropFeedLine(model, rarity, itemName)
    if dropSeen[model] then return end
    if model:GetAttribute('Rarity') == nil
        and model:GetAttribute('ResultId') == nil
        and model:GetAttribute('Jackpot') == nil then
        return
    end
    dropSeen[model] = true
    local dropId = tostring(model:GetAttribute('DropId') or '?')
    local line = ('[%s] %s | %s | ID %s'):format(
        os.date('%H:%M:%S'), rarity, itemName or 'Supply Drop', dropId
    )
    table.insert(dropFeed, 1, line)
    while #dropFeed > 18 do
        table.remove(dropFeed)
    end
end

local function updateOneDrop(model, cameraPosition, nearestList)
    if not model:IsA('Model') or not model.Parent then return nil end

    local rarity = getDropRarity(model)
    local isJackpot = model:GetAttribute('Jackpot') == true
    local resultId = model:GetAttribute('ResultId')
    local itemName = resolveDropItemName(resultId)
    local phaseValue = model:GetAttribute('Phase')
    local phase = type(phaseValue) == 'string' and phaseValue or 'unknown'
    local dropId = tostring(model:GetAttribute('DropId') or '?')
    local t0 = tonumber(model:GetAttribute('T0'))
    local elapsedLabel = ''
    if t0 then
        local serverNow = Workspace:GetServerTimeNow()
        elapsedLabel = (' | %.1fs'):format(math.max(0, serverNow - t0))
    end

    local pivotOk, pivot = pcall(function() return model:GetPivot() end)
    if not pivotOk then return nil end
    local distance = (cameraPosition - pivot.Position).Magnitude
    local allowedRarity = not dropSettings.HighRarityOnly
        or rarity == 'Epic' or rarity == 'Legendary' or rarity == 'Mythic' or rarity == 'Divine'
    local allowedJackpot = not dropSettings.JackpotOnly or isJackpot
    local visible = distance <= dropSettings.MaxDistance and allowedRarity and allowedJackpot

    local displayName = itemName or (isJackpot and 'JACKPOT SUPPLY DROP' or 'SUPPLY DROP')
    local infoLine = ('%s | %s | %.0f studs%s'):format(rarity, phase, distance, elapsedLabel)
    if isJackpot then
        infoLine = 'JACKPOT | ' .. infoLine
    end
    local labelText = displayName .. '\n' .. infoLine .. '\nDropId: ' .. dropId

    addDropFeedLine(model, rarity, displayName)

    local highValue = rarity == 'Mythic' or rarity == 'Divine' or isJackpot
    if dropSettings.RareAlerts and highValue and not dropAlerted[model] then
        dropAlerted[model] = true
        notify('Nadir drop algılandı', displayName .. ' | ' .. rarity .. ' | ' .. math.floor(distance) .. ' studs', 5)
    end

    if not dropSettings.Chams and not dropSettings.Labels then
        return true
    end

    local record = getDropRecord(model)
    if dropSettings.Chams then
        local highlight = ensureDropHighlight(model, record)
        highlight.FillColor = getDropColor(rarity)
        highlight.OutlineColor = getDropColor(rarity)
        highlight.DepthMode = dropSettings.XRay
            and Enum.HighlightDepthMode.AlwaysOnTop
            or Enum.HighlightDepthMode.Occluded
        highlight.Enabled = visible
    elseif record.Highlight then
        record.Highlight:Destroy()
        record.Highlight = nil
    end

    if dropSettings.Labels then
        local gui, textLabel = ensureDropLabel(model, record)
        local anchor = getDropAnchor(model)
        if gui and textLabel and anchor then
            gui.Adornee = anchor
            gui.MaxDistance = dropSettings.MaxDistance
            gui.Enabled = visible
            textLabel.Text = labelText
            textLabel.TextColor3 = getDropColor(rarity)
        elseif gui then
            gui.Enabled = false
        end
    elseif record.Gui then
        record.Gui:Destroy()
        record.Gui = nil
        record.Text = nil
    end

    if visible then
        table.insert(nearestList, {
            distance = distance,
            rarity = rarity,
            name = displayName,
            id = dropId,
            phase = phase,
            age = t0 and math.max(0, Workspace:GetServerTimeNow() - t0) or nil,
            jackpot = isJackpot
        })
    end
    return true
end

local function updateDropVisuals()
    local authorized = hasDropDebugPermission()
    if not authorized then
        clearDropVisuals()
        if dropStatusOutput then
            safeSetValue(dropStatusOutput, 'Geliştirici izni doğrulanmadı. FWS_DebugAuth kontrolü gerekli.')
        end
        if dropListOutput then safeSetValue(dropListOutput, 'Yetki doğrulanana kadar drop listesi gizli.') end
        if dropFeedOutput then safeSetValue(dropFeedOutput, 'Yetki doğrulanana kadar drop geçmişi gizli.') end
        return
    end

    local folder = dropFolder or Workspace:FindFirstChild('CrateDrops')
    if not folder or (not folder:IsA('Folder') and not folder:IsA('Model')) then
        clearDropVisuals()
        if dropStatusOutput then safeSetValue(dropStatusOutput, 'Workspace.CrateDrops klasörü/modeli bulunamadı.') end
        if dropListOutput then safeSetValue(dropListOutput, 'Aktif drop bulunmuyor.') end
        if dropFeedOutput then safeSetValue(dropFeedOutput, 'Drop klasörü bulunamadı.') end
        return
    end

    local camera = Workspace.CurrentCamera
    if not camera then return end
    local cameraPosition = camera.CFrame.Position
    local nearest = {}
    local seenThisPass = {}
    local activeCount = 0

    for _, child in ipairs(folder:GetChildren()) do
        if child:IsA('Model') then
            activeCount += 1
            seenThisPass[child] = true
            if activeCount <= 100 then
                updateOneDrop(child, cameraPosition, nearest)
            end
        end
    end

    local stale = {}
    for model in pairs(dropVisuals) do
        if not model.Parent or model.Parent ~= folder or not seenThisPass[model] then
            table.insert(stale, model)
        end
    end
    for _, model in ipairs(stale) do
        destroyDropVisual(model)
    end

    table.sort(nearest, function(a, b) return a.distance < b.distance end)
    local lines = {}
    for index = 1, math.min(#nearest, 14) do
        local entry = nearest[index]
        table.insert(lines, ('%2d) %s | %s | %.0f studs | ID %s%s%s'):format(
            index, entry.name, entry.rarity, entry.distance, entry.id,
            entry.age and (' | ' .. string.format('%.1fs', entry.age)) or '',
            entry.jackpot and ' | JACKPOT' or ''
        ))
    end
    if #lines == 0 then
        table.insert(lines, 'Filtrelere ve mesafe sınırına uyan drop yok.')
    end

    if dropStatusOutput then
        safeSetValue(dropStatusOutput, ('Yetki: AÇIK | Aktif crate: %d | Görüntülenen: %d | Sınır: %d studs'):format(
            activeCount, #nearest, dropSettings.MaxDistance
        ))
    end
    if dropListOutput then
        safeSetValue(dropListOutput, table.concat(lines, '\n'))
    end
    if dropFeedOutput then
        safeSetValue(dropFeedOutput, #dropFeed > 0 and table.concat(dropFeed, '\n') or 'Henüz drop olayı kaydedilmedi.')
    end
end

local function bindDropFolder(folder)
    if not folder or (not folder:IsA('Folder') and not folder:IsA('Model')) or dropFolder == folder then return end
    dropFolder = folder
    addConnection(folder.ChildAdded:Connect(function(child)
        if child:IsA('Model') then
            task.delay(0.15, function()
                if not destroyed and child.Parent == folder and hasDropDebugPermission() then
                    local camera = Workspace.CurrentCamera
                    if camera then
                        updateOneDrop(child, camera.CFrame.Position, {})
                    end
                end
            end)
        end
    end))
    addConnection(folder.ChildRemoved:Connect(function(child)
        destroyDropVisual(child)
        dropSeen[child] = nil
        dropAlerted[child] = nil
    end))
end

local initialDropFolder = Workspace:FindFirstChild('CrateDrops')
if initialDropFolder then bindDropFolder(initialDropFolder) end
addConnection(Workspace.ChildAdded:Connect(function(child)
    if child.Name == 'CrateDrops' and (child:IsA('Folder') or child:IsA('Model')) then
        bindDropFolder(child)
    end
end))
addConnection(Workspace.ChildRemoved:Connect(function(child)
    if child == dropFolder then
        dropFolder = nil
        clearDropVisuals()
    end
end))

safeSetValue = function(control, value)
    if not control or type(control.SetValue) ~= 'function' then
        return false
    end
    local textValue = tostring(value or '')
    if lastControlValues[control] == textValue then
        return true
    end
    local ok = pcall(function()
        control:SetValue(textValue)
    end)
    if ok then
        lastControlValues[control] = textValue
    end
    return ok
end

local function countKeys(t)
    local count = 0
    if type(t) == 'table' then
        for _ in pairs(t) do
            count += 1
        end
    end
    return count
end

local function countList(t)
    return type(t) == 'table' and #t or 0
end

local function countTrue(t)
    local count = 0
    if type(t) == 'table' then
        for _, value in pairs(t) do
            if value == true then
                count += 1
            end
        end
    end
    return count
end

--// Text normalization -------------------------------------------------------
local CHAR_MAP = {
    ['Ç'] = 'c', ['ç'] = 'c', ['Ğ'] = 'g', ['ğ'] = 'g',
    ['İ'] = 'i', ['I'] = 'i', ['ı'] = 'i', ['Ö'] = 'o', ['ö'] = 'o',
    ['Ş'] = 's', ['ş'] = 's', ['Ü'] = 'u', ['ü'] = 'u'
}

local function normalize(value)
    local text = tostring(value or '')
    for from, to in pairs(CHAR_MAP) do
        text = text:gsub(from, to)
    end
    text = string.lower(text)
    text = text:gsub('[^%w%s]', ' ')
    text = text:gsub('%s+', ' ')
    text = text:match('^%s*(.-)%s*$') or ''
    return text
end

local function containsPhrase(text, phrase)
    local normalizedText = normalize(text)
    local normalizedPhrase = normalize(phrase)
    if normalizedText == '' or normalizedPhrase == '' then
        return false
    end
    return (' ' .. normalizedText .. ' '):find(' ' .. normalizedPhrase .. ' ', 1, true) ~= nil
end

local function splitCsv(value)
    local result = {}
    if type(value) ~= 'string' then
        return result
    end
    for token in string.gmatch(value, '[^,]+') do
        local cleaned = normalize(token)
        if cleaned ~= '' then
            result[cleaned] = true
        end
    end
    return result
end

local function wordCount(value)
    local normalized = normalize(value)
    if normalized == '' then return 0 end
    local count = 0
    for _ in string.gmatch(normalized, '%S+') do
        count += 1
    end
    return count
end

--// Live game libraries ------------------------------------------------------
local Counters = type(GameConfig.COUNTERS) == 'table' and GameConfig.COUNTERS or {}
local DiceAttack = type(GameConfig.DICE_ATTACK) == 'table' and GameConfig.DICE_ATTACK or {}
local DiceDefend = type(GameConfig.DICE_DEFEND) == 'table' and GameConfig.DICE_DEFEND or {}
local CrazyWords = type(GameConfig.CRAZY) == 'table' and type(GameConfig.CRAZY.CRAZY_WORDS) == 'table' and GameConfig.CRAZY.CRAZY_WORDS or {}
local TameWords = type(GameConfig.CRAZY) == 'table' and type(GameConfig.CRAZY.TAME_WORDS) == 'table' and GameConfig.CRAZY.TAME_WORDS or {}
local CounterSets = type(GameConfig.COUNTER_SETS) == 'table' and GameConfig.COUNTER_SETS or {}
local AnimeNames = type(AnimeKits.NAMES) == 'table' and AnimeKits.NAMES or {}
local AnimeKitsTable = type(AnimeKits.KITS) == 'table' and AnimeKits.KITS or {}
local WordKits = type(AnimeKits.WORD_KIT) == 'table' and AnimeKits.WORD_KIT or {}
local TeamNames = type(AnimeKits.TEAM_NAMES) == 'table' and AnimeKits.TEAM_NAMES or {}
local TeamWords = type(AnimeKits.TEAM_WORD) == 'table' and AnimeKits.TEAM_WORD or {}

local MaxWords = tonumber(GameConfig.WORD_MAX_WORDS) or 3
local MaxChars = tonumber(GameConfig.WORD_MAX_CHARS) or 30
MaxWords = math.max(1, math.floor(MaxWords))
MaxChars = math.max(1, math.floor(MaxChars))

local ATTACK_ALIASES = {
    ['godzilla'] = 'kaiju',
    ['king of monsters'] = 'kaiju',
    ['giant lizard'] = 'kaiju',
    ['dev canavar'] = 'kaiju',
    ['dev kertenkele'] = 'kaiju',
    ['ejderha'] = 'dragon',
    ['gok tasi'] = 'meteor',
    ['goktasi'] = 'meteor',
    ['hortum'] = 'tornado',
    ['dev dalga'] = 'tsunami',
    ['sel'] = 'flood',
    ['volkan'] = 'volcano',
    ['kara delik'] = 'black hole',
    ['yildirim'] = 'lightning',
    ['simsek'] = 'lightning',
    ['uzayli'] = 'alien'
}

local DEFENSE_ORDER = {
    bunker = 1,
    shield = 2,
    teleport = 3,
    inside = 4,
    ['glass dome'] = 5,
    ['fire extinguisher'] = 6,
    ['life jacket'] = 7,
    ['shark cage'] = 8,
    ['gas mask'] = 9,
    wall = 10,
    armor = 11,
    house = 12,
    castle = 13,
    igloo = 14,
    cave = 15,
    fort = 16,
    boat = 17,
    tower = 18,
    helicopter = 19,
    ['scuba gear'] = 20,
    surfboard = 21,
    ['hard hat'] = 22,
    reflect = 23,
    ['space suit'] = 24,
}

local CATEGORY_WORDS = {
    ['Doğal olay / afet'] = {
        'tornado', 'tsunami', 'flood', 'earthquake', 'avalanche', 'landslide',
        'volcano', 'lava', 'wildfire', 'hurricane', 'blizzard', 'geyser', 'sandstorm'
    },
    ['Yaratık / canlı'] = {
        'kaiju', 'dragon', 'demon', 'alien', 'kraken', 'shark', 'zombie', 'giant',
        'golem', 'spider', 't rex', 'titan', 'ghost', 'monster', 'werewolf', 'hydra'
    },
    ['Kozmik / doğaüstü'] = {
        'black hole', 'supernova', 'antimatter', 'dark matter', 'god', 'angel',
        'outer space', 'white void', 'time stop', 'void orb', 'underworld'
    },
    ['Enerji / element'] = {
        'lightning', 'laser', 'fire', 'heat wave', 'solar flare', 'poison gas',
        'freeze', 'shockwave', 'acid rain', 'nuke'
    },
    ['Araç / mekanik nesne'] = {
        'train', 'tank', 'airplane', 'helicopter', 'monster truck', 'missile',
        'cannon', 'robot', 'piano', 'anvil', 'wrecking ball', 'bulldozer'
    }
}

local function classifyAttack(canonical, kitMatch)
    if kitMatch then
        return 'Anime karakteri / kit'
    end
    for category, terms in pairs(CATEGORY_WORDS) do
        for _, term in ipairs(terms) do
            if canonical == term then
                return category
            end
        end
    end
    for _, word in ipairs(DiceAttack) do
        if normalize(word) == canonical then
            return 'DICE_ATTACK saldırı kelimesi'
        end
    end
    return 'Oyun kütüphanesi girdisi'
end

local function isInSet(setTable, key)
    return type(setTable) == 'table' and setTable[key] == true
end

local function defenseTags(defenseName)
    local tags = {}
    for setName, values in pairs(CounterSets) do
        if isInSet(values, defenseName) then
            table.insert(tags, setName)
        end
    end
    table.sort(tags)
    return #tags > 0 and table.concat(tags, '/') or 'özel karşılık'
end

local function getSortedDefenses(defenseSet)
    local result = {}
    if type(defenseSet) ~= 'table' then
        return result
    end
    for defenseName, enabled in pairs(defenseSet) do
        if enabled == true and type(defenseName) == 'string' then
            table.insert(result, normalize(defenseName))
        end
    end
    table.sort(result, function(a, b)
        local pa = DEFENSE_ORDER[a] or 1000
        local pb = DEFENSE_ORDER[b] or 1000
        if pa == pb then
            return a < b
        end
        return pa < pb
    end)
    return result
end

local function buildDefensePhrase(defenseList)
    local chosen = {}
    local usedWords = 0
    for _, defense in ipairs(defenseList) do
        local candidateWords = wordCount(defense)
        local proposed = #chosen > 0 and (table.concat(chosen, ' ') .. ' ' .. defense) or defense
        if candidateWords > 0 and usedWords + candidateWords <= MaxWords and #proposed <= MaxChars then
            table.insert(chosen, defense)
            usedWords += candidateWords
        end
        if usedWords >= MaxWords then
            break
        end
    end
    return table.concat(chosen, ' ')
end

--// Matching: exact COUNTERS first, then explicit semantic aliases -----------
local function getPhraseSpans(normalizedText, phrase)
    local spans = {}
    local normalizedPhrase = normalize(phrase)
    if normalizedText == '' or normalizedPhrase == '' then
        return spans
    end

    local paddedText = ' ' .. normalizedText .. ' '
    local needle = ' ' .. normalizedPhrase .. ' '
    local searchFrom = 1
    while true do
        local first, last = string.find(paddedText, needle, searchFrom, true)
        if not first then break end
        table.insert(spans, { first = first, last = last })
        searchFrom = first + 1
    end
    return spans
end

local function findCounterMatches(text)
    local normalizedText = normalize(text)
    local rawMatches = {}
    local seenCanonical = {}
    if normalizedText == '' then
        return rawMatches
    end

    local function addMatch(phrase, canonicalName, source, exact, defenseSet)
        local canonical = normalize(canonicalName)
        local spans = getPhraseSpans(normalizedText, phrase)
        if #spans == 0 or type(defenseSet) ~= 'table' then return end

        local existingIndex = seenCanonical[canonical]
        if existingIndex then
            local existing = rawMatches[existingIndex]
            -- A direct GameConfig.COUNTERS key is preferred over a manual alias.
            if exact and not existing.exact then
                rawMatches[existingIndex] = {
                    canonical = canonical,
                    phrase = normalize(phrase),
                    source = source,
                    exact = true,
                    defenses = defenseSet,
                    spans = spans
                }
            end
            return
        end

        seenCanonical[canonical] = #rawMatches + 1
        table.insert(rawMatches, {
            canonical = canonical,
            phrase = normalize(phrase),
            source = source,
            exact = exact,
            defenses = defenseSet,
            spans = spans
        })
    end

    for attackName, defenseSet in pairs(Counters) do
        if type(attackName) == 'string' and type(defenseSet) == 'table' then
            addMatch(attackName, attackName, 'COUNTERS anahtar ifadesi', true, defenseSet)
        end
    end

    for alias, canonicalName in pairs(ATTACK_ALIASES) do
        local canonical = normalize(canonicalName)
        if type(alias) == 'string' and type(Counters[canonical]) == 'table' then
            addMatch(alias, canonical, 'Anlamsal eşleştirme: ' .. alias, false, Counters[canonical])
        end
    end

    -- GameConfig may contain compound attack phrases that have no direct
    -- COUNTERS entry (for example "giant spider"). Do not split those into
    -- unrelated shorter counters such as "giant" + "spider".
    local protectedPhrases = {}
    local function addProtectedPhrases(list)
        if type(list) ~= 'table' then return end
        for _, phrase in ipairs(list) do
            if type(phrase) == 'string' then
                local normalizedPhrase = normalize(phrase)
                if normalizedPhrase ~= '' and type(Counters[normalizedPhrase]) ~= 'table' then
                    local spans = getPhraseSpans(normalizedText, normalizedPhrase)
                    if #spans > 0 then
                        table.insert(protectedPhrases, {
                            phrase = normalizedPhrase,
                            spans = spans
                        })
                    end
                end
            end
        end
    end
    addProtectedPhrases(DiceAttack)
    addProtectedPhrases(CrazyWords)

    local function spanIsInside(inner, outer)
        return inner.first >= outer.first and inner.last <= outer.last
    end

    local filtered = {}
    for _, candidate in ipairs(rawMatches) do
        local keptSpans = {}
        for _, candidateSpan in ipairs(candidate.spans) do
            local shadowed = false
            for _, other in ipairs(rawMatches) do
                if other ~= candidate and #other.phrase > #candidate.phrase then
                    for _, otherSpan in ipairs(other.spans) do
                        if spanIsInside(candidateSpan, otherSpan) then
                            shadowed = true
                            break
                        end
                    end
                end
                if shadowed then break end
            end
            if not shadowed then
                for _, protected in ipairs(protectedPhrases) do
                    if #protected.phrase > #candidate.phrase then
                        for _, protectedSpan in ipairs(protected.spans) do
                            if spanIsInside(candidateSpan, protectedSpan) then
                                shadowed = true
                                break
                            end
                        end
                    end
                    if shadowed then break end
                end
            end
            if not shadowed then
                table.insert(keptSpans, candidateSpan)
            end
        end
        if #keptSpans > 0 then
            candidate.spans = keptSpans
            table.insert(filtered, candidate)
        end
    end

    table.sort(filtered, function(a, b)
        if a.exact ~= b.exact then return a.exact end
        if #a.phrase ~= #b.phrase then return #a.phrase > #b.phrase end
        return a.canonical < b.canonical
    end)
    return filtered
end

local function mergeCounterSets(matches)
    if #matches == 0 then
        return {}, false
    end

    if #matches == 1 then
        return getSortedDefenses(matches[1].defenses), false
    end

    local frequency = {}
    local all = {}
    local common = nil

    for _, match in ipairs(matches) do
        local thisSet = {}
        for defense, enabled in pairs(match.defenses) do
            if enabled == true and type(defense) == 'string' then
                defense = normalize(defense)
                thisSet[defense] = true
                frequency[defense] = (frequency[defense] or 0) + 1
                all[defense] = true
            end
        end
        if common == nil then
            common = thisSet
        else
            for defense in pairs(common) do
                if not thisSet[defense] then
                    common[defense] = nil
                end
            end
        end
    end

    local selected = common or {}
    local isCommon = common ~= nil and next(common) ~= nil
    if not isCommon then
        selected = all
    end

    local result = {}
    for defense in pairs(selected) do
        table.insert(result, defense)
    end
    table.sort(result, function(a, b)
        local fa, fb = frequency[a] or 0, frequency[b] or 0
        if fa ~= fb then return fa > fb end
        local pa, pb = DEFENSE_ORDER[a] or 1000, DEFENSE_ORDER[b] or 1000
        if pa ~= pb then return pa < pb end
        return a < b
    end)
    return result, isCommon
end

local function findAnimeKitMatches(text)
    local normalizedText = normalize(text)
    local result = {}
    local seen = {}

    for kitName, aliases in pairs(AnimeNames) do
        if type(kitName) == 'string' and type(aliases) == 'table' then
            local matchedAlias = nil
            if containsPhrase(normalizedText, kitName) then
                matchedAlias = kitName
            else
                for _, alias in ipairs(aliases) do
                    if type(alias) == 'string' and containsPhrase(normalizedText, alias) then
                        matchedAlias = alias
                        break
                    end
                end
            end
            if matchedAlias and not seen[kitName] then
                seen[kitName] = true
                table.insert(result, { kit = kitName, alias = matchedAlias })
            end
        end
    end

    for phrase, kitName in pairs(WordKits) do
        if type(phrase) == 'string' and type(kitName) == 'string' and containsPhrase(normalizedText, phrase) and not seen[kitName] then
            seen[kitName] = true
            table.insert(result, { kit = kitName, alias = phrase })
        end
    end

    table.sort(result, function(a, b) return a.kit < b.kit end)
    return result
end

local function findAnimeTeamMatches(text)
    local normalizedText = normalize(text)
    local result = {}
    local seen = {}
    local teamWordKeyCount = countKeys(TeamWords)

    for teamKey, teamWords in pairs(TeamWords) do
        if type(teamKey) == 'string' and type(teamWords) == 'table' then
            local rootName = normalize(teamKey):gsub('^anime%s+', '')
            local aliases = { rootName }

            -- The current client library exposes one TEAM_WORD entry and a
            -- separate alias list. Associate that alias list only while the
            -- mapping remains unambiguous (a single team entry).
            if teamWordKeyCount == 1 then
                for _, alias in ipairs(TeamNames) do
                    if type(alias) == 'string' then
                        table.insert(aliases, alias)
                    end
                end
            end

            for _, alias in ipairs(aliases) do
                if type(alias) == 'string' and containsPhrase(normalizedText, alias) and not seen[teamKey] then
                    seen[teamKey] = true
                    local words = {}
                    for _, word in ipairs(teamWords) do
                        if type(word) == 'string' then table.insert(words, word) end
                    end
                    table.sort(words)
                    table.insert(result, {
                        team = teamKey,
                        alias = alias,
                        words = words
                    })
                    break
                end
            end
        end
    end

    table.sort(result, function(a, b) return a.team < b.team end)
    return result
end

local function kitMoveProfile(kitName)
    local kitData = AnimeKitsTable[kitName]
    if type(kitData) ~= 'table' or type(kitData.moves) ~= 'table' then
        return 'Hareket verisi yok'
    end

    local kinds = {}
    local seenKinds = {}
    for _, move in ipairs(kitData.moves) do
        if type(move) == 'table' and type(move.kind) == 'string' and not seenKinds[move.kind] then
            seenKinds[move.kind] = true
            table.insert(kinds, move.kind)
        end
    end
    table.sort(kinds)
    if #kinds == 0 then return 'Hareket türü belirtilmemiş' end
    return table.concat(kinds, ', ')
end

local function getCategoryForMatch(match, kitMatches)
    local kitMatch = false
    for _, kit in ipairs(kitMatches) do
        if kit.kit == match.canonical then
            kitMatch = true
            break
        end
    end
    return classifyAttack(match.canonical, kitMatch)
end

--// Library search and summary ----------------------------------------------
local function makeLibrarySummary()
    local counterCount = countKeys(Counters)
    local defenseLinks = 0
    for _, setTable in pairs(Counters) do
        defenseLinks += countTrue(setTable)
    end
    local kitCount = countKeys(AnimeKitsTable)
    local aliasCount = 0
    for _, aliases in pairs(AnimeNames) do
        aliasCount += countList(aliases)
    end
    return table.concat({
        ('Counter saldırı girdisi: %d'):format(counterCount),
        ('Counter-savunma bağlantısı: %d'):format(defenseLinks),
        ('DICE_ATTACK: %d'):format(countList(DiceAttack)),
        ('DICE_DEFEND: %d'):format(countList(DiceDefend)),
        ('Anime kit: %d'):format(kitCount),
        ('Anime alternatif isim: %d'):format(aliasCount),
        ('WORD_KIT kuralı: %d'):format(countKeys(WordKits)),
        ('Anime takım aliası: %d | TEAM_WORD kuralı: %d'):format(countList(TeamNames), countKeys(TeamWords)),
        ('Karakter sınırı: %d kelime / %d karakter'):format(MaxWords, MaxChars)
    }, '\n')
end

local function searchLibrary(query)
    local q = normalize(query)
    if q == '' then
        return 'Arama alanına bir kelime yaz.'
    end

    local lines = {}
    local seen = {}
    local function addLine(key, line)
        if not seen[key] and #lines < 45 then
            seen[key] = true
            table.insert(lines, line)
        end
    end

    for attackName, defenseSet in pairs(Counters) do
        if type(attackName) == 'string' and string.find(normalize(attackName), q, 1, true) then
            local defenses = getSortedDefenses(defenseSet)
            addLine('counter:' .. attackName, ('[COUNTERS] %s -> %s'):format(attackName, #defenses > 0 and table.concat(defenses, ', ') or 'savunma listesi boş'))
        end
    end

    for alias, canonical in pairs(ATTACK_ALIASES) do
        if string.find(normalize(alias), q, 1, true) or string.find(q, normalize(alias), 1, true) then
            local defenses = getSortedDefenses(Counters[canonical])
            addLine('alias:' .. alias, ('[ALIAS] %s -> %s -> %s'):format(alias, canonical, table.concat(defenses, ', ')))
        end
    end

    for kitName, aliases in pairs(AnimeNames) do
        local aliasFound = nil
        if string.find(normalize(kitName), q, 1, true) then
            aliasFound = kitName
        elseif type(aliases) == 'table' then
            for _, alias in ipairs(aliases) do
                if type(alias) == 'string' and string.find(normalize(alias), q, 1, true) then
                    aliasFound = alias
                    break
                end
            end
        end
        if aliasFound then
            addLine('kit:' .. kitName, ('[ANIME KIT] %s | eşleşen ad: %s | moves: %s'):format(kitName, aliasFound, kitMoveProfile(kitName)))
        end
    end

    for _, teamName in ipairs(TeamNames) do
        if type(teamName) == 'string' and string.find(normalize(teamName), q, 1, true) then
            addLine('teamalias:' .. teamName, '[TEAM NAME] ' .. teamName)
        end
    end
    for teamKey, words in pairs(TeamWords) do
        if type(teamKey) == 'string' and string.find(normalize(teamKey), q, 1, true) then
            local wordList = {}
            if type(words) == 'table' then
                for _, word in ipairs(words) do
                    if type(word) == 'string' then table.insert(wordList, word) end
                end
            end
            addLine('teamword:' .. teamKey, ('[TEAM WORD] %s -> %s'):format(teamKey, table.concat(wordList, ', ')))
        end
    end

    for _, listInfo in ipairs({
        { name = 'DICE_ATTACK', values = DiceAttack },
        { name = 'DICE_DEFEND', values = DiceDefend },
        { name = 'CRAZY_WORDS', values = CrazyWords },
        { name = 'TAME_WORDS', values = TameWords }
    }) do
        for _, value in ipairs(listInfo.values) do
            if type(value) == 'string' and string.find(normalize(value), q, 1, true) then
                addLine(listInfo.name .. ':' .. value, ('[%s] %s'):format(listInfo.name, value))
            end
        end
    end

    if #lines == 0 then
        return 'Bu ifadeyle eşleşen kayıt bulunamadı. Bu, oyunun sunucusunun kelimeyi reddettiği anlamına gelmez; yalnızca istemcideki görünür kütüphanede eşleşme yok.'
    end
    return table.concat(lines, '\n')
end

--// Arena and turn detection -------------------------------------------------
local function getCurrentArena()
    local arenaId = LocalPlayer:GetAttribute('Arena')
    if arenaId == nil then return nil end
    local map = Workspace:FindFirstChild('Map')
    local arenas = map and map:FindFirstChild('Arenas')
    if not arenas then return nil end
    return arenas:FindFirstChild('Arena' .. tostring(arenaId))
end

local function readGameState()
    local arena = getCurrentArena()
    if not arena then
        return {
            inMatch = false,
            role = 'bekleniyor',
            target = '',
            alive = false,
            typingWindowOpen = false,
            summary = 'Şu anda aktif Arena bulunamadı.'
        }
    end

    local localTeam = tostring(LocalPlayer:GetAttribute('Team') or '')
    -- The game's own client defaults Attackers to Red when the attribute is absent.
    local attackTeam = tostring(arena:GetAttribute('Attackers') or 'Red')
    local role = LocalPlayer:GetAttribute('TypeAs')
    if role ~= 'attack' and role ~= 'defend' then
        if localTeam ~= '' and attackTeam ~= '' then
            role = localTeam == attackTeam and 'attack' or 'defend'
        else
            role = 'unknown'
        end
    end

    -- NextWord is the same replicated arena attribute used by the game's own UI.
    -- Never substitute an old WordTyped event: a stale attack could be copied.
    local target = tostring(arena:GetAttribute('NextWord') or '')
    local phase = tostring(arena:GetAttribute('Phase') or '?')
    local step = tostring(arena:GetAttribute('Step') or '?')
    local round = tostring(arena:GetAttribute('Round') or '?')
    local turn = tostring(arena:GetAttribute('Turn') or '?')
    local attackerValue = arena:GetAttribute('Attacker')
    local attacker = tostring(attackerValue or (attackTeam ~= '' and attackTeam or '?'))
    local defender = tostring(arena:GetAttribute('Defender') or '')
    local nextDefense = tostring(arena:GetAttribute('Defense') or '')
    local eachDefends = arena:GetAttribute('EachDefends') == true
    local usedDefense = eachDefends and tostring(LocalPlayer:GetAttribute('UsedDefense') or '') or tostring(arena:GetAttribute('UsedDefense') or '')
    local builtWords = tostring(Shared:GetAttribute('BuiltWords') or '')

    local alive = LocalPlayer:GetAttribute('Alive') == true
    local typeOpen = tonumber(LocalPlayer:GetAttribute('TypeOpen'))
    local typeClose = tonumber(LocalPlayer:GetAttribute('TypeClose'))
    local serverNow = nil
    pcall(function()
        serverNow = Workspace:GetServerTimeNow()
    end)
    local typingWindowOpen = alive
        and role == 'defend'
        and phase == 'round'
        and typeOpen ~= nil
        and typeClose ~= nil
        and serverNow ~= nil
        and serverNow >= typeOpen
        and serverNow < typeClose

    local roleLabel = role == 'attack' and 'SALDIRAN'
        or (role == 'defend' and 'SAVUNAN' or string.upper(tostring(role)))
    local windowText = typingWindowOpen and 'AÇIK' or 'KAPALI / HENÜZ AÇILMADI'
    local summary = table.concat({
        ('Arena: %s'):format(tostring(LocalPlayer:GetAttribute('Arena'))),
        ('Takımın: %s | Saldıran takım: %s'):format(localTeam ~= '' and localTeam or '?', attackTeam ~= '' and attackTeam or '?'),
        ('Rolün: %s | Saldıran: %s | Savunan: %s'):format(roleLabel, attacker, defender ~= '' and defender or '?'),
        ('Round: %s | Turn: %s | Phase: %s | Step: %s'):format(round, turn, phase, step),
        ('Canlı: %s | Savunma yazma penceresi: %s'):format(tostring(alive), windowText),
        ('TypeOpen: %s | TypeClose: %s'):format(tostring(typeOpen or '-'), tostring(typeClose or '-')),
        ('Hedef dilek: %s'):format(target ~= '' and target or 'henüz algılanmadı'),
        ('EachDefends: %s | Görünen savunma: %s'):format(tostring(eachDefends), nextDefense ~= '' and nextDefense or '-'),
        ('UsedDefense: %s'):format(usedDefense ~= '' and usedDefense or '-'),
        ('BuiltWords girdisi: %d karakter'):format(#builtWords)
    }, '\n')

    return {
        inMatch = true,
        arena = arena,
        arenaId = tostring(LocalPlayer:GetAttribute('Arena') or ''),
        localTeam = localTeam,
        attackTeam = attackTeam,
        role = role,
        phase = phase,
        step = step,
        round = round,
        turn = turn,
        attacker = attacker,
        defender = defender,
        target = target,
        defense = nextDefense,
        usedDefense = usedDefense,
        builtWords = builtWords,
        eachDefends = eachDefends,
        alive = alive,
        typeOpen = typeOpen,
        typeClose = typeClose,
        serverNow = serverNow,
        typingWindowOpen = typingWindowOpen,
        summary = summary
    }
end

local function parseWordSet(raw)
    local result = {}
    if type(raw) ~= 'string' then
        return result
    end
    for token in string.gmatch(raw, '[^,]+') do
        local cleaned = normalize(token)
        if cleaned ~= '' then
            result[cleaned] = true
        end
    end
    return result
end

local function getBuiltWordSet()
    local raw = nil
    pcall(function()
        raw = Shared:GetAttribute('BuiltWords')
    end)
    return parseWordSet(raw)
end

local function getUsedDefenseSet(state)
    local raw = ''
    local arena = state and state.arena or getCurrentArena()
    if arena then
        local eachDefends = arena:GetAttribute('EachDefends') == true
        if eachDefends and LocalPlayer:GetAttribute('UsedDefense') ~= nil then
            raw = tostring(LocalPlayer:GetAttribute('UsedDefense') or '')
        else
            raw = tostring(arena:GetAttribute('UsedDefense') or '')
        end
    end
    return parseWordSet(raw)
end

local function getDefenseCandidates(counterDefenses, state)
    if #counterDefenses == 0 then
        return {}, 'Görünür COUNTERS tablosunda bu dilek için karşılık yok.', 0, 0
    end

    local builtWords = getBuiltWordSet()
    local usedWords = getUsedDefenseSet(state)
    local diceDefendSet = {}
    for _, word in ipairs(DiceDefend) do
        diceDefendSet[normalize(word)] = true
    end

    local function collect(predicate, allowUsed)
        local result = {}
        for _, defense in ipairs(counterDefenses) do
            if (allowUsed or not usedWords[defense]) and predicate(defense) then
                table.insert(result, defense)
            end
        end
        return result
    end

    -- This follows the client's dice pools in order, then falls back to
    -- mapped words that may be manually typeable but are not dice options.
    local candidates = collect(function(defense)
        return diceDefendSet[defense] == true and builtWords[defense] == true
    end, false)
    local status = 'DICE_DEFEND + BuiltWords havuzunda bulunan kullanılmamış karşılık.'

    if #candidates == 0 then
        candidates = collect(function(defense)
            return diceDefendSet[defense] == true
        end, false)
        status = 'BuiltWords içinde uygun karşılık yok; kullanılmamış DICE_DEFEND karşılıkları seçildi.'
    end

    if #candidates == 0 then
        candidates = collect(function(defense)
            return diceDefendSet[defense] == true
        end, true)
        status = 'DICE_DEFEND karşılıklarının tümü kullanılmış; oyun zarının son fallback davranışına uygun tekrar adayı.'
    end

    if #candidates == 0 then
        candidates = collect(function(defense)
            return builtWords[defense] == true
        end, false)
        status = 'Yalnızca BuiltWords içinde bulunan, DICE_DEFEND listesinde olmayan kaynak karşılığı. Manuel kabul durumu doğrulanmadı.'
    end

    if #candidates == 0 then
        candidates = collect(function()
            return true
        end, false)
        status = 'COUNTERS eşleşmesi var ancak DICE_DEFEND / BuiltWords uygunluğu doğrulanamadı; düşük güvenli öneri.'
    end

    if #candidates == 0 then
        candidates = table.clone(counterDefenses)
        status = 'Tüm eşleşmeler UsedDefense içinde; tekrar kullanım öneriliyor. Sunucu kabulü doğrulanmadı.'
    end

    local ownedCount = 0
    local usedCount = 0
    local counterSet = {}
    for _, defense in ipairs(counterDefenses) do counterSet[defense] = true end
    for defense in pairs(builtWords) do
        if counterSet[defense] then ownedCount += 1 end
    end
    for defense in pairs(usedWords) do
        if counterSet[defense] then usedCount += 1 end
    end

    return candidates, status, ownedCount, usedCount
end

local function addHistory(entry)
    table.insert(history, 1, entry)
    while #history > maxHistory do
        table.remove(history)
    end
end

local function formatHistory()
    local lines = {}
    for index = 1, math.min(#history, 25) do
        local entry = history[index]
        table.insert(lines, ('%02d. [%s] %s -> %s'):format(
            index,
            entry.kind or 'WISH',
            entry.attack or '?',
            entry.defense or '-'
        ))
    end
    return #lines > 0 and table.concat(lines, '\n') or 'Henüz oturum geçmişi yok.'
end

--// Wish analysis ------------------------------------------------------------
local function analyzeWish(text, sourceLabel)
    local normalizedText = normalize(text)
    if normalizedText == '' then
        notify('Wish Counter', 'Önce rakip dileğini gir veya algılanan dileği kullan.', 4)
        return false
    end

    local matches = findCounterMatches(normalizedText)
    local kitMatches = findAnimeKitMatches(normalizedText)
    local teamMatches = findAnimeTeamMatches(normalizedText)
    local defenses, isCommon = mergeCounterSets(matches)
    local liveState = readGameState()
    local candidates, availabilityStatus, ownedCount, usedCount
    local phrase = ''
    local planCoverage = nil

    if #matches > 1 and not isCommon then
        -- No single counter covers every detected attack. Select one valid
        -- counter per attack instead of pretending the union is a shared counter.
        candidates = {}
        local chosenSet = {}
        local planLines = {}
        local covered = 0
        ownedCount, usedCount = 0, 0

        for _, match in ipairs(matches) do
            local perAttack = getSortedDefenses(match.defenses)
            local perCandidates, perStatus, perOwned, perUsed = getDefenseCandidates(perAttack, liveState)
            ownedCount += perOwned
            usedCount += perUsed

            local selected = nil
            for _, candidate in ipairs(perCandidates) do
                if not chosenSet[candidate] then
                    local proposed = #candidates > 0 and (table.concat(candidates, ' ') .. ' ' .. candidate) or candidate
                    if wordCount(proposed) <= MaxWords and #proposed <= MaxChars then
                        selected = candidate
                        table.insert(candidates, candidate)
                        chosenSet[candidate] = true
                        covered += 1
                        break
                    end
                end
            end

            if selected then
                table.insert(planLines, match.canonical .. ' -> ' .. selected)
            else
                table.insert(planLines, match.canonical .. ' -> uygun karşılık seçilemedi (' .. perStatus .. ')')
            end
        end

        phrase = table.concat(candidates, ' ')
        availabilityStatus = 'Ortak savunma yok; her saldırı için ayrı karşılık seçildi. ' .. table.concat(planLines, ' | ')
        planCoverage = ('Ayrı karşılık planı: %d/%d saldırı, %d kelime / %d karakter sınırında.'):format(covered, #matches, wordCount(phrase), #phrase)
    else
        candidates, availabilityStatus, ownedCount, usedCount = getDefenseCandidates(defenses, liveState)
        phrase = buildDefensePhrase(candidates)
    end

    local matchLines = {}
    for _, match in ipairs(matches) do
        table.insert(matchLines, ('%s (%s)'):format(match.canonical, match.source))
    end
    for _, kitMatch in ipairs(kitMatches) do
        table.insert(matchLines, ('Anime kit: %s | bulunan ad: %s | moves: %s'):format(
            kitMatch.kit,
            kitMatch.alias,
            kitMoveProfile(kitMatch.kit)
        ))
    end
    for _, teamMatch in ipairs(teamMatches) do
        table.insert(matchLines, ('Anime takım: %s | bulunan ad: %s | takım kelimeleri: %s'):format(
            teamMatch.team,
            teamMatch.alias,
            #teamMatch.words > 0 and table.concat(teamMatch.words, ', ') or 'tanımlı değil'
        ))
    end

    local category = 'Bilinmeyen / doğrudan eşleşmeyen ifade'
    if #matches > 0 then
        category = getCategoryForMatch(matches[1], kitMatches)
    elseif #kitMatches > 0 then
        category = 'Anime karakteri / kit'
    elseif #teamMatches > 0 then
        category = 'Anime takımı / takım kiti'
    end

    local counterList = {}
    if #matches > 0 then
        for _, match in ipairs(matches) do
            local list = getSortedDefenses(match.defenses)
            local tagged = {}
            for _, defenseName in ipairs(list) do
                local tags = defenseTags(defenseName)
                table.insert(tagged, defenseName .. (tags ~= 'özel karşılık' and (' [' .. tags .. ']') or ''))
            end
            table.insert(counterList, match.canonical .. ': ' .. (#tagged > 0 and table.concat(tagged, ', ') or 'savunma yok'))
        end
    end

    local report
    if #matches > 0 then
        local matchType = 'GameConfig.COUNTERS anahtar ifadesi bulundu'
        for _, match in ipairs(matches) do
            if not match.exact then
                matchType = 'Anlamsal alias kullanıldı; saldırı adı kaynak tabloda birebir yok'
                break
            end
        end
        local counterMode = #matches > 1 and (isCommon and 'Birden fazla eşleşmenin ortak savunmaları' or 'Ortak savunma yok; saldırı başına ayrı karşılık planı') or 'Kaynakta tanımlı karşılıklar'
        local reportLines = {
            'Eşleşme: ' .. matchType,
            'Sınıf: ' .. category,
            'Eşleşen saldırı: ' .. table.concat((function()
                local names = {}
                for _, match in ipairs(matches) do table.insert(names, match.canonical) end
                return names
            end)(), ', '),
            counterMode .. ': ' .. (#defenses > 0 and table.concat(defenses, ', ') or 'yok'),
            'Kullanılabilirlik: ' .. availabilityStatus,
            ('BuiltWords eşleşmesi: %d | Turda daha önce kullanılmış karşılık: %d'):format(ownedCount, usedCount),
            ('Öneri sınırı: %d kelime / %d karakter.'):format(MaxWords, MaxChars),
            'Öneri, istemci COUNTERS verisinden üretildi. Sıralama sabit bir tercih sırasıdır; gerçek maçta daha güçlü olacağı garanti edilmez.'
        }
        if planCoverage then table.insert(reportLines, planCoverage) end
        report = table.concat(reportLines, '\n')
    elseif #kitMatches > 0 or #teamMatches > 0 then
        local recognized = {}
        for _, kit in ipairs(kitMatches) do table.insert(recognized, kit.kit) end
        for _, team in ipairs(teamMatches) do table.insert(recognized, team.team) end
        report = table.concat({
            'Anime kit/takım eşleşmesi bulundu; ancak bu eşleşme için GameConfig.COUNTERS içinde doğrudan saldırı karşılığı bulunamadı.',
            'Bulunan kayıtlar: ' .. table.concat(recognized, ', '),
            'AnimeKits isim ve hareket verisi tek başına savunma eşlemesi değildir; bu nedenle savunma uydurulmadı.'
        }, '\n')
    else
        report = 'Görünür COUNTERS / AnimeKits kütüphanesinde eşleşme yok. Sunucunun serbest metni nasıl yorumladığı bu istemci arşivinden doğrulanamıyor; rastgele karşılık uydurulmadı.'
    end

    if #matchLines > 0 then
        report = report .. '\n\nKütüphane ayrıntısı:\n' .. table.concat(matchLines, '\n')
    end

    if phrase == '' then
        phrase = '(Otomatik savunma metni üretilemedi)'
    end

    currentDefensePhrase = phrase ~= '(Otomatik savunma metni üretilemedi)' and phrase or ''
    addHistory({
        kind = sourceLabel or 'MANUAL',
        attack = text,
        defense = currentDefensePhrase ~= '' and currentDefensePhrase or 'eşleşme yok',
        at = os.date('%H:%M:%S')
    })

    safeSetValue(analysisOutput, report)
    safeSetValue(defenseOutput, currentDefensePhrase)
    safeSetValue(counterOutput, #counterList > 0 and table.concat(counterList, ' | ') or 'Doğrudan counter eşleşmesi yok.')
    safeSetValue(availabilityOutput, availabilityStatus)
    safeSetValue(historyOutput, formatHistory())

    if currentDefensePhrase ~= '' then
        -- Auto-copy immediately so the player can paste the suggestion during the short wish window.
        local copied, copyError = copyDefensePhrase(currentDefensePhrase)
        if copied then
            notify('Wish Counter', 'Öneri hazır ve panoya kopyalandı: ' .. currentDefensePhrase, 5)
        else
            notify('Wish Counter', 'Öneri hazır; pano otomatik kopyalanamadı. Kopyala düğmesini kullan. ' .. copyError, 6)
        end
    else
        notify('Wish Counter', 'Doğrudan counter bulunamadı; analiz raporunu kontrol et.', 5)
    end
    return true
end

--// UI: Overview -------------------------------------------------------------
Tabs.Overview:AddParagraph({
    Title = 'Kaynak analizi',
    Content = 'Bu panel oyunun ReplicatedStorage.Shared.GameConfig içindeki COUNTERS tablosunu ve AnimeKits modülünü canlı okur. Öneriler önce oyunun kendi counter verisinden üretilir.'
})

local librarySummary = Tabs.Overview:AddInput('FWS_LibrarySummary', {
    Title = 'Yüklenen kütüphane',
    Default = makeLibrarySummary(),
    Placeholder = 'Kütüphane özeti',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

local roundSummary = Tabs.Overview:AddInput('FWS_RoundSummary', {
    Title = 'Canlı maç durumu',
    Default = 'Maç durumu okunuyor...',
    Placeholder = 'Arena / rol / tur',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

Tabs.Overview:AddButton({
    Title = 'Kütüphaneyi yeniden oku',
    Description = 'Counter ve AnimeKits veri sayılarını yeniler.',
    Callback = function()
        safeSetValue(librarySummary, makeLibrarySummary())
        notify('Kütüphane', 'Kütüphane özeti yenilendi.')
    end
})

--// UI: Wish Counter ---------------------------------------------------------
Tabs.Wish:AddParagraph({
    Title = 'Otomatik karşı dilek üretimi',
    Content = ('Arena.NextWord değerini 0,1 sn aralıkla izler; yalnızca oyunun savunma yazma penceresi gerçekten açıkken (Alive + TypeOpen/TypeClose) analiz edip panoya kopyalar. Sınır: %d kelime / %d karakter.'):format(MaxWords, MaxChars)
})

local detectedAttackInput = Tabs.Wish:AddInput('FWS_DetectedAttack', {
    Title = 'Oyunun algılanan saldırı dileği',
    Default = '',
    Placeholder = 'Arena NextWord / son saldırı',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

local manualAttackInput = Tabs.Wish:AddInput('FWS_ManualAttack', {
    Title = 'Rakibin dileği (manuel giriş)',
    Default = '',
    Placeholder = 'Örn. Godzilla, dragon, meteor, tsunami...',
    Numeric = false,
    Finished = false,
    Callback = function(value)
        typedAttackText = value
    end
})

analysisOutput = Tabs.Wish:AddInput('FWS_AnalysisReport', {
    Title = 'Eşleşme ve analiz raporu',
    Default = 'Henüz analiz yapılmadı.',
    Placeholder = 'Eşleşme raporu',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

defenseOutput = Tabs.Wish:AddInput('FWS_DefenseOutput', {
    Title = 'Önerilen savunma dileği',
    Default = '',
    Placeholder = 'Savunma kelimeleri burada oluşacak',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

availabilityOutput = Tabs.Wish:AddInput('FWS_AvailabilityOutput', {
    Title = 'Kelime kullanılabilirliği',
    Default = 'Henüz analiz yapılmadı.',
    Placeholder = 'BuiltWords / DICE_DEFEND / UsedDefense kontrolü',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

counterOutput = Tabs.Wish:AddInput('FWS_CounterList', {
    Title = 'Kaynakta bulunan savunmalar',
    Default = '',
    Placeholder = 'Bütün karşılıklar',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

Tabs.Wish:AddButton({
    Title = 'Girilen dileği analiz et',
    Description = 'Yazdığın metni counter ve kit kitaplıklarıyla eşleştirir.',
    Callback = function()
        local value = typedAttackText
        if value == '' then
            value = manualAttackInput.Value or ''
        end
        analyzeWish(value, 'MANUAL')
    end
})

Tabs.Wish:AddButton({
    Title = 'Algılanan saldırıyı analiz et',
    Description = 'Mevcut arenadaki NextWord değerini kullanır.',
    Callback = function()
        local state = readGameState()
        local target = state.target or ''
        if target == '' then
            notify('Wish Counter', 'Şu anda arena hedef dileği algılanmadı.', 4)
            return
        end
        safeSetValue(detectedAttackInput, target)
        safeSetValue(manualAttackInput, target)
        typedAttackText = target
        analyzeWish(target, 'AUTO')
    end
})

Tabs.Wish:AddButton({
    Title = 'Savunma metnini kopyala',
    Description = 'Yalnızca panoya kopyalar; oyuna otomatik gönderim yapmaz.',
    Callback = function()
        if currentDefensePhrase == '' then
            notify('Wish Counter', 'Önce bir saldırıyı analiz et.', 4)
            return
        end
        local ok, err = copyDefensePhrase(currentDefensePhrase)
        if ok then
            notify('Wish Counter', 'Savunma metni panoya kopyalandı.', 4)
        else
            notify('Wish Counter', 'Pano işlemi başarısız: ' .. tostring(err), 5)
        end
    end
})

Tabs.Wish:AddParagraph({
    Title = 'Önemli not',
    Content = 'Counter tablosu oyunun paylaşılan istemci konfigürasyonundan okunur. Listedeki kelimeler oyunun kendi karşılıklarıdır; bu, her turun sonucunun garanti edildiği anlamına gelmez. Panel SendWord veya başka bir RemoteEvent çağırmaz.'
})

--// UI: Library --------------------------------------------------------------
Tabs.Library:AddParagraph({
    Title = 'Kütüphane araması',
    Content = 'Counter saldırıları, savunma kategorileri, DICE_ATTACK / DICE_DEFEND listeleri, AnimeKits adları ve takım aliasları aranabilir.'
})

local librarySearchInput = Tabs.Library:AddInput('FWS_LibrarySearch', {
    Title = 'Kelime / karakter / nesne ara',
    Default = '',
    Placeholder = 'Örn. Godzilla, kaiju, Goku, dragon...',
    Numeric = false,
    Finished = false,
    Callback = function(value)
        searchText = value
    end
})

local librarySearchOutput = Tabs.Library:AddInput('FWS_LibraryResults', {
    Title = 'Arama sonuçları',
    Default = '',
    Placeholder = 'Kütüphane sonuçları',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

Tabs.Library:AddButton({
    Title = 'Kütüphanede ara',
    Description = 'Tam counter eşleşmeleri ve AnimeKits adlarını bulur.',
    Callback = function()
        local query = searchText
        if query == '' then query = librarySearchInput.Value or '' end
        safeSetValue(librarySearchOutput, searchLibrary(query))
    end
})

Tabs.Library:AddButton({
    Title = 'Saldırı ve savunma kelime havuzlarını göster',
    Callback = function()
        local attack = {}
        local defend = {}
        for _, word in ipairs(DiceAttack) do table.insert(attack, tostring(word)) end
        for _, word in ipairs(DiceDefend) do table.insert(defend, tostring(word)) end
        local output = 'DICE_ATTACK:\n' .. table.concat(attack, ', ') .. '\n\nDICE_DEFEND:\n' .. table.concat(defend, ', ')
        safeSetValue(librarySearchOutput, output)
    end
})

Tabs.Library:AddButton({
    Title = 'Tüm counter anahtarlarını göster',
    Description = 'GameConfig.COUNTERS içindeki saldırı adlarını listeler.',
    Callback = function()
        local names = {}
        for attackName, defenseSet in pairs(Counters) do
            if type(attackName) == 'string' and type(defenseSet) == 'table' then
                table.insert(names, attackName)
            end
        end
        table.sort(names)
        safeSetValue(librarySearchOutput, table.concat(names, ', '))
    end
})

Tabs.Library:AddButton({
    Title = 'Tüm Anime kitlerini listele',
    Description = 'AnimeKits.KITS içindeki kit adlarını ve hareket özetlerini listeler.',
    Callback = function()
        local names = {}
        for kitName in pairs(AnimeKitsTable) do
            if type(kitName) == 'string' then table.insert(names, kitName) end
        end
        table.sort(names)
        local lines = {}
        for index = 1, math.min(#names, 100) do
            local kitName = names[index]
            table.insert(lines, kitName .. ' | ' .. kitMoveProfile(kitName))
        end
        if #names > 100 then
            table.insert(lines, ('... toplam %d kit; kalanlar aramayla bulunabilir.'):format(#names))
        end
        safeSetValue(librarySearchOutput, table.concat(lines, '\n'))
    end
})

Tabs.Library:AddButton({
    Title = 'Tüm Anime adlarını / aliasları listele',
    Description = 'AnimeKits.NAMES ve WORD_KIT eşleştirmelerini gösterir.',
    Callback = function()
        local lines = {}
        local keys = {}
        for kitName in pairs(AnimeNames) do
            if type(kitName) == 'string' then table.insert(keys, kitName) end
        end
        table.sort(keys)
        for index = 1, math.min(#keys, 100) do
            local kitName = keys[index]
            local aliases = AnimeNames[kitName]
            local cleanAliases = {}
            if type(aliases) == 'table' then
                for _, alias in ipairs(aliases) do
                    if type(alias) == 'string' then table.insert(cleanAliases, alias) end
                end
            end
            table.insert(lines, kitName .. ': ' .. table.concat(cleanAliases, ', '))
        end
        local wordKitKeys = {}
        for phrase in pairs(WordKits) do
            if type(phrase) == 'string' then table.insert(wordKitKeys, phrase) end
        end
        table.sort(wordKitKeys)
        table.insert(lines, '')
        table.insert(lines, 'WORD_KIT:')
        for index = 1, math.min(#wordKitKeys, 100) do
            local phrase = wordKitKeys[index]
            table.insert(lines, phrase .. ' -> ' .. tostring(WordKits[phrase]))
        end
        table.insert(lines, '')
        table.insert(lines, 'TEAM_NAMES:')
        for _, teamName in ipairs(TeamNames) do
            if type(teamName) == 'string' then table.insert(lines, teamName) end
        end
        table.insert(lines, 'TEAM_WORD:')
        local teamWordKeys = {}
        for teamKey in pairs(TeamWords) do
            if type(teamKey) == 'string' then table.insert(teamWordKeys, teamKey) end
        end
        table.sort(teamWordKeys)
        for _, teamKey in ipairs(teamWordKeys) do
            local words = {}
            local teamWordList = TeamWords[teamKey]
            if type(teamWordList) == 'table' then
                for _, word in ipairs(teamWordList) do
                    if type(word) == 'string' then table.insert(words, word) end
                end
            end
            table.insert(lines, teamKey .. ' -> ' .. table.concat(words, ', '))
        end
        safeSetValue(librarySearchOutput, table.concat(lines, '\n'))
    end
})

--// UI: Rounds ---------------------------------------------------------------
Tabs.Rounds:AddParagraph({
    Title = 'Tur / takım algılama',
    Content = 'Arena / NextWord yanında Alive, TypeOpen ve TypeClose kontrol edilir. Otomatik analiz yalnızca gerçek savunma yazma penceresi açıkken çalışır.'
})

local liveRoundInput = Tabs.Rounds:AddInput('FWS_LiveRound', {
    Title = 'Canlı tur bilgisi',
    Default = 'Maç durumu okunuyor...',
    Placeholder = 'Canlı tur bilgisi',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

local recentWordsInput = Tabs.Rounds:AddInput('FWS_RecentWords', {
    Title = 'Son görülen kelimeler',
    Default = 'Henüz kelime olayı alınmadı.',
    Placeholder = 'WordTyped akışı',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

historyOutput = Tabs.Rounds:AddInput('FWS_History', {
    Title = 'Bu oturumdaki analiz geçmişi',
    Default = 'Henüz geçmiş yok.',
    Placeholder = 'Analiz geçmişi',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

Tabs.Rounds:AddButton({
    Title = 'Algılanan dileği kullan ve analiz et',
    Description = 'Tur takibinde görünen hedef kelimeyi Wish Counter sekmesine gönderir.',
    Callback = function()
        local state = readGameState()
        if not state.target or state.target == '' then
            notify('Tur Takibi', 'Algılanan hedef kelime bulunamadı.', 4)
            return
        end
        safeSetValue(detectedAttackInput, state.target)
        safeSetValue(manualAttackInput, state.target)
        typedAttackText = state.target
        analyzeWish(state.target, 'AUTO')
        Window:SelectTab(2)
    end
})

--// Drop item catalogue search ----------------------------------------------
local function searchDropItemCatalog(query)
    local needle = normalize(query or '')
    local found = {}
    local seenIds = {}
    local sourceLists = {
        type(Cosmetics) == 'table' and Cosmetics.ITEMS or {},
        type(Season1) == 'table' and Season1.ITEMS or {}
    }

    for _, itemList in ipairs(sourceLists) do
        if type(itemList) == 'table' then
            for _, item in ipairs(itemList) do
                if type(item) == 'table' then
                    local id = tostring(item.id or '')
                    local name = tostring(item.name or '')
                    local kind = tostring(item.kind or '')
                    local rarity = tostring(item.rarity or '')
                    local desc = tostring(item.desc or '')
                    local from = tostring(item.from or '')
                    local haystack = normalize(table.concat({name, id, kind, rarity, from, desc}, ' '))
                    local matches = needle == '' or haystack:find(needle, 1, true) ~= nil
                    if matches and id ~= '' and not seenIds[id] then
                        seenIds[id] = true
                        table.insert(found, {
                            id = id,
                            name = name ~= '' and name or id,
                            kind = kind,
                            rarity = rarity,
                            from = from,
                            desc = desc
                        })
                    end
                end
            end
        end
    end

    table.sort(found, function(a, b)
        local ar = a.rarity
        local br = b.rarity
        local rank = { Common = 1, Rare = 2, Epic = 3, Legendary = 4, Mythic = 5, Divine = 6 }
        local aRank = rank[ar] or 99
        local bRank = rank[br] or 99
        if aRank == bRank then return a.name < b.name end
        return aRank < bRank
    end)

    local lines = {}
    for index = 1, math.min(#found, 70) do
        local item = found[index]
        table.insert(lines, ('%s | %s | %s | %s | %s'):format(
            item.name, item.rarity ~= '' and item.rarity or '?',
            item.kind ~= '' and item.kind or '?',
            item.from ~= '' and item.from or 'source: n/a', item.id
        ))
        if item.desc ~= '' then
            table.insert(lines, '  ' .. item.desc)
        end
    end
    if #found == 0 then
        return 'Eşleşen eşya bulunamadı. Arama alanını boş bırakarak tüm katalogu listeleyebilirsin.'
    end
    if #found > 70 then
        table.insert(lines, ('... %d sonuçtan ilk 70 tanesi gösteriliyor.'):format(#found))
    end
    table.insert(lines, ('\nToplam eşleşme: %d'):format(#found))
    return table.concat(lines, '\n')
end

--// UI: Drop Debug -----------------------------------------------------------
Tabs.Drops:AddParagraph({
    Title = 'Supply Drop görselleştirmesi',
    Content = 'Kaynak arşivindeki Workspace.CrateDrops modellerini izler. Rarity, DropId, Phase, Jackpot ve ResultId alanlarını okur. Görseller yereldir. Tek sunucu çağrısı yalnızca geliştirici yetkisini doğrular; oyun eylemi veya drop toplama yapmaz.'
})

dropStatusOutput = Tabs.Drops:AddInput('FWS_DropStatus', {
    Title = 'Drop durumu',
    Default = 'Yetki kontrol ediliyor...',
    Placeholder = 'Drop durumu',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

dropListOutput = Tabs.Drops:AddInput('FWS_DropList', {
    Title = 'En yakın drop listesi',
    Default = 'Henüz taranmadı.',
    Placeholder = 'Drop listesi',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

dropFeedOutput = Tabs.Drops:AddInput('FWS_DropFeed', {
    Title = 'Son drop olayları',
    Default = 'Henüz drop olayı kaydedilmedi.',
    Placeholder = 'Son 18 drop olayı',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

local dropChamsToggle
dropChamsToggle = Tabs.Drops:AddToggle('FWS_DropChams', {
    Title = 'Drop Chams / Highlight',
    Description = 'Sandık modellerini rarity rengine göre vurgular. Varsayılan görünüm duvar arkasını göstermez.',
    Default = false,
    Callback = function(value)
        if value and not hasDropDebugPermission() then
            notify('Drop Debug', 'Bu özellik için sunucu geliştirici izni gerekli.', 5)
            task.defer(function()
                if dropChamsToggle then pcall(function() dropChamsToggle:SetValue(false) end) end
            end)
            return
        end
        dropSettings.Chams = value == true
        if not dropSettings.Chams then
            for model, record in pairs(dropVisuals) do
                if record.Highlight then record.Highlight:Destroy(); record.Highlight = nil end
            end
        end
    end
})

local dropLabelsToggle
dropLabelsToggle = Tabs.Drops:AddToggle('FWS_DropLabels', {
    Title = 'Drop bilgisi / mesafe etiketleri',
    Description = 'Sandığın rarity, aşama, DropId ve varsa sonuç eşyasının adını gösterir.',
    Default = false,
    Callback = function(value)
        if value and not hasDropDebugPermission() then
            notify('Drop Debug', 'Bu özellik için sunucu geliştirici izni gerekli.', 5)
            task.defer(function()
                if dropLabelsToggle then pcall(function() dropLabelsToggle:SetValue(false) end) end
            end)
            return
        end
        dropSettings.Labels = value == true
        if not dropSettings.Labels then
            for _, record in pairs(dropVisuals) do
                if record.Gui then record.Gui:Destroy(); record.Gui = nil; record.Text = nil end
            end
        end
    end
})

local dropXRayToggle
dropXRayToggle = Tabs.Drops:AddToggle('FWS_DropXRay', {
    Title = 'X-Ray Highlight',
    Description = 'Yalnızca yetkili geliştirici testlerinde Highlight katmanını AlwaysOnTop yapar. Varsayılan kapalıdır.',
    Default = false,
    Callback = function(value)
        if value and not hasDropDebugPermission() then
            notify('Drop Debug', 'Bu özellik için sunucu geliştirici izni gerekli.', 5)
            task.defer(function()
                if dropXRayToggle then pcall(function() dropXRayToggle:SetValue(false) end) end
            end)
            return
        end
        dropSettings.XRay = value == true
    end
})

local highRarityToggle
highRarityToggle = Tabs.Drops:AddToggle('FWS_DropHighRarity', {
    Title = 'Yalnızca Epic ve üzeri',
    Description = 'Common ve Rare sandıkları filtreler.',
    Default = false,
    Callback = function(value)
        if value and not hasDropDebugPermission() then
            notify('Drop Debug', 'Bu özellik için sunucu geliştirici izni gerekli.', 5)
            task.defer(function()
                if highRarityToggle then pcall(function() highRarityToggle:SetValue(false) end) end
            end)
            return
        end
        dropSettings.HighRarityOnly = value == true
    end
})

local jackpotOnlyToggle
jackpotOnlyToggle = Tabs.Drops:AddToggle('FWS_DropJackpotOnly', {
    Title = 'Yalnızca Jackpot',
    Description = 'Jackpot Attribute değeri true olan crate modellerini gösterir.',
    Default = false,
    Callback = function(value)
        if value and not hasDropDebugPermission() then
            notify('Drop Debug', 'Bu özellik için sunucu geliştirici izni gerekli.', 5)
            task.defer(function()
                if jackpotOnlyToggle then pcall(function() jackpotOnlyToggle:SetValue(false) end) end
            end)
            return
        end
        dropSettings.JackpotOnly = value == true
    end
})

local dropAlertToggle
dropAlertToggle = Tabs.Drops:AddToggle('FWS_DropRareAlerts', {
    Title = 'Mythic / Divine / Jackpot bildirimi',
    Description = 'Yeni yüksek nadirlikte bir drop eklendiğinde bildirim verir.',
    Default = true,
    Callback = function(value)
        if value and not hasDropDebugPermission() then
            notify('Drop Debug', 'Bu özellik için sunucu geliştirici izni gerekli.', 5)
            task.defer(function()
                if dropAlertToggle then pcall(function() dropAlertToggle:SetValue(false) end) end
            end)
            return
        end
        dropSettings.RareAlerts = value == true
    end
})

Tabs.Drops:AddSlider('FWS_DropDistance', {
    Title = 'Maksimum görselleştirme mesafesi',
    Description = 'Mobil performans için gereksiz uzak etiketleri sınırlar.',
    Default = 650,
    Min = 50,
    Max = 2000,
    Rounding = 0,
    Callback = function(value)
        dropSettings.MaxDistance = math.clamp(tonumber(value) or 650, 50, 2000)
    end
})

Tabs.Drops:AddButton({
    Title = 'Geliştirici yetkisini doğrula',
    Description = 'Sunucudaki FWS_DebugAuth RemoteFunction üzerinden yalnızca izin kontrolü yapar.',
    Callback = function()
        local allowed, message = requestDropDebugPermission()
        if allowed then
            notify('Drop Debug', message, 4)
            updateDropVisuals()
        else
            clearDropVisuals()
            notify('Drop Debug', message, 5)
            if dropStatusOutput then safeSetValue(dropStatusOutput, message) end
        end
    end
})

Tabs.Drops:AddButton({
    Title = 'Drop listesini yenile',
    Description = 'Mevcut Workspace.CrateDrops modellerini tekrar tarar.',
    Callback = function()
        if not hasDropDebugPermission() then
            notify('Drop Debug', 'Sunucu geliştirici izni bulunamadı.', 5)
            return
        end
        updateDropVisuals()
        notify('Drop Debug', 'Drop taraması yenilendi.', 3)
    end
})

Tabs.Drops:AddButton({
    Title = 'Yakındaki drop listesini panoya kopyala',
    Description = 'Yalnızca görünür drop bilgilerini kopyalar.',
    Callback = function()
        if not hasDropDebugPermission() then
            notify('Drop Debug', 'Sunucu geliştirici izni bulunamadı.', 5)
            return
        end
        local value = dropListOutput and tostring(dropListOutput.Value or '') or ''
        local ok, err = copyDefensePhrase(value)
        if ok then
            notify('Drop Debug', 'Drop listesi panoya kopyalandı.', 3)
        else
            notify('Drop Debug', 'Pano işlemi başarısız: ' .. tostring(err), 5)
        end
    end
})

Tabs.Drops:AddButton({
    Title = 'Tüm drop görsellerini temizle',
    Description = 'Oluşturulan yerel Highlight ve BillboardGui nesnelerini kaldırır.',
    Callback = function()
        clearDropVisuals()
        notify('Drop Debug', 'Drop görselleri temizlendi.', 3)
    end
})

local dropCatalogQuery = ''
local dropCatalogInput = Tabs.Drops:AddInput('FWS_DropCatalogSearch', {
    Title = 'Eşya kataloğunda ara',
    Default = '',
    Placeholder = 'İsim, ID, tür veya rarity ara...',
    Numeric = false,
    Finished = false,
    Callback = function(value)
        dropCatalogQuery = tostring(value or '')
    end
})

local dropCatalogOutput = Tabs.Drops:AddInput('FWS_DropCatalogResults', {
    Title = 'Kozmetik / drop eşya kataloğu',
    Default = 'Arama bekleniyor.',
    Placeholder = 'Katalog sonuçları',
    Numeric = false,
    Finished = false,
    Callback = function() end
})

Tabs.Drops:AddButton({
    Title = 'Eşya kataloğunda ara',
    Description = 'Cosmetics ve Season1 modüllerindeki ad, tür, rarity, kaynak ve ID alanlarını arar.',
    Callback = function()
        local query = dropCatalogQuery
        if query == '' and dropCatalogInput then
            query = tostring(dropCatalogInput.Value or '')
        end
        safeSetValue(dropCatalogOutput, searchDropItemCatalog(query))
    end
})

Tabs.Drops:AddButton({
    Title = 'Tüm eşya kataloğunu göster',
    Description = 'İstemci modüllerinde bulunan eşya adlarını, rarity, kaynak türü ve ID değerlerini listeler.',
    Callback = function()
        safeSetValue(dropCatalogOutput, searchDropItemCatalog(''))
    end
})

Tabs.Drops:AddButton({
    Title = 'Katalog sonucunu panoya kopyala',
    Callback = function()
        local value = dropCatalogOutput and tostring(dropCatalogOutput.Value or '') or ''
        local ok, err = copyDefensePhrase(value)
        if ok then
            notify('Eşya kataloğu', 'Katalog panoya kopyalandı.', 3)
        else
            notify('Eşya kataloğu', 'Pano işlemi başarısız: ' .. tostring(err), 5)
        end
    end
})

Tabs.Drops:AddParagraph({
    Title = 'Veri sınırı',
    Content = 'ResultId oyunun kendisi tarafından modele yazılmadıysa içerik adı gösterilmez. Henüz açılmamış sandığın gizli ödülü tahmin edilmez. Bu panel otomatik toplama, teleport veya Remote çağrısı içermez.'
})

--// Incoming word feed listener (read-only OnClientEvent) --------------------
if Remotes then
    local wordTyped = Remotes:FindFirstChild('WordTyped')
    if wordTyped and wordTyped:IsA('RemoteEvent') then
        addConnection(wordTyped.OnClientEvent:Connect(function(payload)
            if type(payload) ~= 'table' then return end
            local word = tostring(payload.word or '')
            local team = tostring(payload.team or '')
            if word == '' then return end

            table.insert(recentFeed, 1, {
                word = word,
                team = team,
                name = tostring(payload.name or ''),
                me = payload.me == true,
                time = os.date('%H:%M:%S')
            })
            while #recentFeed > 20 do table.remove(recentFeed) end

            -- WordTyped is retained as a feed/confirmation source only.
            -- NextWord remains the canonical target; event payloads are not
            -- used as a stale fallback across rounds or turns.
        end))
    end
end

--// Poll live match state ----------------------------------------------------
local lastAutoAnalyzedKey = ''
local POLL_INTERVAL = 0.1
local lastLoopWarning = 0

task.spawn(function()
    while not destroyed and not Fluent.Unloaded do
        local iterationOk, iterationError = pcall(function()
            local state = readGameState()

            safeSetValue(roundSummary, state.summary)
            safeSetValue(liveRoundInput, state.summary)
            safeSetValue(detectedAttackInput, state.target or '')

            local dropNow = os.clock()
            if dropNow - lastDropUpdate >= 0.25 then
                lastDropUpdate = dropNow
                updateDropVisuals()
            end

            local feedLines = {}
            for index = 1, math.min(#recentFeed, 12) do
                local entry = recentFeed[index]
                table.insert(feedLines, ('[%s] %s | %s%s'):format(
                    entry.time,
                    entry.team ~= '' and entry.team or '?',
                    entry.word,
                    entry.me and ' (sen)' or ''
                ))
            end
            safeSetValue(recentWordsInput, #feedLines > 0 and table.concat(feedLines, '\n') or 'Henüz kelime olayı alınmadı.')

            local shouldAutoAnalyze = state.inMatch
                and state.role == 'defend'
                and state.phase == 'round'
                and state.typingWindowOpen == true
                and state.target ~= ''

            if shouldAutoAnalyze then
                local autoKey = table.concat({
                    tostring(state.arenaId), tostring(state.round), tostring(state.turn),
                    tostring(state.step), tostring(state.target), tostring(state.typeOpen),
                    tostring(state.typeClose), tostring(state.role)
                }, '|')

                if autoKey ~= lastAutoAnalyzedKey then
                    typedAttackText = state.target
                    safeSetValue(detectedAttackInput, state.target)
                    safeSetValue(manualAttackInput, state.target)
                    local analyzed = analyzeWish(state.target, 'AUTO')
                    if analyzed then
                        lastAutoAnalyzedKey = autoKey
                    end
                end
            else
                -- Re-arm on the next valid defense window, even when the same
                -- text/turn attributes are reused by the game.
                lastAutoAnalyzedKey = ''
            end
        end)

        if not iterationOk then
            local now = os.clock()
            if now - lastLoopWarning >= 3 then
                lastLoopWarning = now
                warn('[Wish Intelligence] Poll döngüsü hatası; sonraki kontrolde devam edilecek: ' .. tostring(iterationError))
            end
        end
        task.wait(POLL_INTERVAL)
    end

    if Fluent.Unloaded and not destroyed then
        destroyed = true
        clearDropVisuals()
        for _, connection in ipairs(connections) do
            pcall(function() connection:Disconnect() end)
        end
        table.clear(connections)
    end
end)

--// UI: Settings / cleanup ---------------------------------------------------
Tabs.Settings:AddParagraph({
    Title = 'Güvenli çalışma kapsamı',
    Content = 'Wish Counter oyun Remote çağrısı göndermez. Drop Debug yalnızca FWS_DebugAuth RemoteFunction ile sunucudan yetki onayı ister; diğer sistemler salt okunur çalışır. Otomatik öneri yalnızca Alive + TypeOpen/TypeClose savunma penceresinde oluşur.'
})

Tabs.Settings:AddButton({
    Title = 'Analiz geçmişini temizle',
    Callback = function()
        table.clear(history)
        safeSetValue(historyOutput, 'Geçmiş temizlendi.')
        notify('Ayarlar', 'Oturum analiz geçmişi temizlendi.')
    end
})

Tabs.Settings:AddButton({
    Title = 'Paneli kapat ve bağlantıları temizle',
    Description = 'WordTyped dinleyicisini ve panel kaynaklı bağlantıları kapatır.',
    Callback = function()
        if destroyed then return end
        destroyed = true
        clearDropVisuals()
        for _, connection in ipairs(connections) do
            pcall(function() connection:Disconnect() end)
        end
        table.clear(connections)
        pcall(function() Fluent:Destroy() end)
    end
})

--// Initial state ------------------------------------------------------------
safeSetValue(librarySummary, makeLibrarySummary())
safeSetValue(historyOutput, formatHistory())
Window:SelectTab(1)
notify('Wish Intelligence', 'Panel hazır. Savunma penceresi açıldığında öneri otomatik panoya kopyalanır (pano API destekleniyorsa).', 6)

task.spawn(function()
    local allowed, message = requestDropDebugPermission()
    if allowed then
        notify('Drop Debug', message, 4)
    elseif dropStatusOutput then
        safeSetValue(dropStatusOutput, message)
    end
end)
