-- ElvUI_Banbi — Heart of Azeroth (shirt) artifact point presets per talent group.

local ADDON_NAME, addon = ...
local L = addon.L

local KEY = "shirtArtifact"
local SHIRT_SLOT_DEFAULT = 4 -- INVSLOT_BODY（衬衣默认槽；实际以名称匹配为准）
local HEART_TOKEN = "艾泽拉斯之心" -- 含前缀，如「野熊之艾泽拉斯之心」
local GOSSIP_TITLE = "艾泽拉斯之心"
local DELAY = 0.45
local TALENT_DELAY = 0.8
local ATTR_MAX = 50

local ATTR_NAMES = {
    "力量",
    "敏捷",
    "耐力",
    "智力",
    "精神",
    "命中等级",
    "爆击等级",
    "急速等级",
    "攻击强度",
    "法术强度",
}

local CreateFrame = CreateFrame
local GetTime = GetTime
local GetActiveTalentGroup = GetActiveTalentGroup
local GetInventoryItemLink = GetInventoryItemLink
local GetGossipOptions = GetGossipOptions
local SelectGossipOption = SelectGossipOption
local CloseGossip = CloseGossip
local InCombatLockdown = InCombatLockdown
local UnitName = UnitName
local GetRealmName = GetRealmName
local format = string.format
local find = string.find
local match = string.match
local gsub = string.gsub
local lower = string.lower
local wipe = wipe

local ProcessGossip -- forward
local running = false
local busy = false
local runMode = nil -- "apply" | "scan"
local didReset = false
local scanTargetGroup = nil
local pendingApply = false
local waitingManualOpen = false
local pendingTimer = nil
local talentTimer = nil
local eventFrame = nil
local lastActionAt = 0
local lastSelName = nil
local lastSelCur = nil
local stagnantClicks = 0
local pointsExhausted = false
local unallocatedPoints = nil -- from「未分配的神器点数：N」; nil = unknown
local useBtn = nil
local lastPopupClickAt = 0
local MAX_STAGNANT = 2
local POPUP_CLICK_GAP = 0.12
local _tempCharDB = nil

-- ---------------------------------------------------------------------------
-- Char DB
-- ---------------------------------------------------------------------------

local function GetCharKey()
    local name = UnitName("player")
    local realm = GetRealmName()
    if not name or name == "" or not realm or realm == "" then
        return nil
    end
    return name .. "-" .. realm
end

local function EmptyPreset()
    local p = {}
    for i = 1, #ATTR_NAMES do
        p[ATTR_NAMES[i]] = 0
    end
    return p
end

local function DefaultCharDB()
    return {
        autoOnTalent = true,
        presets = {
            [1] = EmptyPreset(),
            [2] = EmptyPreset(),
        },
        lastAppliedGroup = nil,
        lastAppliedHash = nil,
    }
end

local function EnsureRoot()
    if not addon.db then
        return nil
    end
    local g = addon.db.global
    g.shirtArtifact = g.shirtArtifact or { chars = {} }
    g.shirtArtifact.chars = g.shirtArtifact.chars or {}
    return g.shirtArtifact
end

local function NormalizePreset(src)
    local p = EmptyPreset()
    if type(src) ~= "table" then
        return p
    end
    for i = 1, #ATTR_NAMES do
        local name = ATTR_NAMES[i]
        local n = tonumber(src[name]) or 0
        if n < 0 then
            n = 0
        end
        if n > ATTR_MAX then
            n = ATTR_MAX
        end
        p[name] = math.floor(n)
    end
    return p
end

local function GetCharDB()
    local root = EnsureRoot()
    if not root then
        _tempCharDB = _tempCharDB or DefaultCharDB()
        return _tempCharDB
    end
    local key = GetCharKey()
    if not key then
        _tempCharDB = _tempCharDB or DefaultCharDB()
        return _tempCharDB
    end
    local charDB = root.chars[key]
    if not charDB then
        charDB = DefaultCharDB()
        root.chars[key] = charDB
    end
    if charDB.autoOnTalent == nil then
        charDB.autoOnTalent = true
    end
    charDB.presets = charDB.presets or {}
    charDB.presets[1] = NormalizePreset(charDB.presets[1])
    charDB.presets[2] = NormalizePreset(charDB.presets[2])
    if _tempCharDB then
        local temp = _tempCharDB
        if temp.autoOnTalent ~= nil then
            charDB.autoOnTalent = temp.autoOnTalent
        end
        if temp.presets then
            charDB.presets[1] = NormalizePreset(temp.presets[1])
            charDB.presets[2] = NormalizePreset(temp.presets[2])
        end
        _tempCharDB = nil
    end
    return charDB
end

local function PresetHash(preset)
    local parts = {}
    for i = 1, #ATTR_NAMES do
        local name = ATTR_NAMES[i]
        parts[#parts + 1] = name .. "=" .. tostring((preset and preset[name]) or 0)
    end
    return table.concat(parts, ";")
end

local function PresetHasPoints(preset)
    if type(preset) ~= "table" then
        return false
    end
    for i = 1, #ATTR_NAMES do
        if (tonumber(preset[ATTR_NAMES[i]]) or 0) > 0 then
            return true
        end
    end
    return false
end

local function ActiveTalentGroup()
    local tg = GetActiveTalentGroup and GetActiveTalentGroup() or 1
    if tg ~= 1 and tg ~= 2 then
        tg = 1
    end
    return tg
end

local function GetActivePreset()
    local charDB = GetCharDB()
    return NormalizePreset(charDB.presets[ActiveTalentGroup()])
end

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function Print(msg)
    print("|cff1784d1Banbi|r " .. tostring(msg))
end

local function After(delay, fn)
    if pendingTimer then
        if addon.core and addon.core.CancelTimer then
            addon.core:CancelTimer(pendingTimer, true)
        end
        pendingTimer = nil
    end
    if addon.core and addon.core.ScheduleTimer then
        pendingTimer = addon.core:ScheduleTimer(function()
            pendingTimer = nil
            fn()
        end, delay)
        return
    end
    local f = CreateFrame("Frame")
    local t = 0
    f:SetScript("OnUpdate", function(_, elapsed)
        t = t + elapsed
        if t >= delay then
            f:SetScript("OnUpdate", nil)
            fn()
        end
    end)
end

local function CancelTalentTimer()
    if talentTimer and addon.core and addon.core.CancelTimer then
        addon.core:CancelTimer(talentTimer, true)
    end
    talentTimer = nil
end

local IDEOGRAPHIC_SPACE = "　"

local function NormalizeSpaces(s)
    if not s then
        return ""
    end
    return (gsub(s, IDEOGRAPHIC_SPACE, " "))
end

local function Trim(s)
    if not s then
        return ""
    end
    s = NormalizeSpaces(s)
    return (gsub(s, "^%s*(.-)%s*$", "%1"))
end

local function StripColors(text)
    if not text then
        return ""
    end
    text = gsub(text, "|c%x%x%x%x%x%x%x%x", "")
    text = gsub(text, "|r", "")
    text = gsub(text, "|T.-|t", "")
    return NormalizeSpaces(text)
end

local function GossipOpen()
    return GossipFrame and GossipFrame:IsShown()
end

local function GossipTitleText()
    if type(GetGossipText) == "function" then
        local t = GetGossipText()
        if t and t ~= "" then
            return Trim(StripColors(t))
        end
    end
    local fs = _G.GossipFrameNpcText or (_G.GossipFrameNpc and _G.GossipFrameNpc.NpcText)
    if fs and fs.GetText then
        return Trim(StripColors(fs:GetText() or ""))
    end
    return ""
end

local function CollectGossipOptions()
    local list = {}
    for i = 1, 32 do
        local btn = _G["GossipTitleButton" .. i]
        if not btn then
            break
        end
        if btn:IsShown() then
            local text = StripColors(btn:GetText() or "")
            if text ~= "" then
                list[#list + 1] = {
                    index = i,
                    text = text,
                    button = btn,
                }
            end
        end
    end
    if #list > 0 then
        return list
    end
    if GetGossipOptions then
        local raw = { GetGossipOptions() }
        local idx = 0
        for i = 1, #raw, 2 do
            idx = idx + 1
            local text = StripColors(raw[i] or "")
            if text ~= "" then
                list[#list + 1] = { index = idx, text = text }
            end
        end
    end
    return list
end

local function ClickOption(indexOrEntry)
    local index, button
    if type(indexOrEntry) == "table" then
        index = indexOrEntry.index
        button = indexOrEntry.button
    else
        index = indexOrEntry
    end
    if not index and not button then
        return false
    end
    lastActionAt = GetTime()
    if not button and index then
        button = _G["GossipTitleButton" .. index]
    end
    if button and button.Click and button:IsShown() then
        button:Click()
        return true
    end
    if index and SelectGossipOption then
        SelectGossipOption(index)
        return true
    end
    return false
end

local function FindOptionBySubstr(options, ...)
    local n = select("#", ...)
    for i = 1, #options do
        local text = options[i].text
        local ok = true
        for j = 1, n do
            local needle = select(j, ...)
            if needle and needle ~= "" and not find(text, needle, 1, true) then
                ok = false
                break
            end
        end
        if ok then
            return options[i]
        end
    end
    return nil
end

local function FindBackOption(options)
    for i = 1, #options do
        local text = options[i].text
        if find(text, "返回", 1, true) then
            return options[i]
        end
    end
    return nil
end

local ATTR_PATTERN = "^(.-)%s*%((%d+)%s*/%s*(%d+)%)%s*$"

local function ParseAttrLine(text)
    if not text then
        return nil
    end
    if find(text, "已选择", 1, true) or find(text, "请选择", 1, true) then
        return nil
    end
    if find(text, "每提升", 1, true) or find(text, "将获得", 1, true) then
        return nil
    end
    local name, cur, maxv = match(text, ATTR_PATTERN)
    if not name then
        return nil
    end
    name = Trim(name)
    if name == "" then
        return nil
    end
    -- Only known shirt attrs
    local known = false
    for i = 1, #ATTR_NAMES do
        if ATTR_NAMES[i] == name then
            known = true
            break
        end
    end
    if not known then
        return nil
    end
    return {
        name = name,
        cur = tonumber(cur) or 0,
        max = tonumber(maxv) or ATTR_MAX,
    }
end

local function ExtractSelectedAttr(options)
    for i = 1, #options do
        local text = NormalizeSpaces(options[i].text)
        local name, cur, maxv = match(
            text,
            "已选择需要提升的属性%s*[：:]%s*(.-)%s*%((%d+)%s*/%s*(%d+)%)"
        )
        if not name then
            name, cur, maxv = match(
                text,
                "已选择.-属性%s*[：:]%s*(.-)%s*%((%d+)%s*/%s*(%d+)%)"
            )
        end
        if name then
            name = Trim(name)
            if name ~= "" then
                return name, tonumber(cur), tonumber(maxv)
            end
        end
    end
    return nil
end

-- Parse main-page status lines, e.g.「未分配的神器点数：0」
local function ParseShirtStats(options)
    local blob = GossipTitleText() or ""
    if options then
        for i = 1, #options do
            blob = blob .. "\n" .. (options[i].text or "")
        end
    end
    blob = NormalizeSpaces(blob)
    local level = match(blob, "神器等级%s*[：:]%s*(%d+)")
    local allocated = match(blob, "已分配的神器点数%s*[：:]%s*(%d+)")
    local unalloc = match(blob, "未分配的神器点数%s*[：:]%s*(%d+)")
    return {
        level = tonumber(level),
        allocated = tonumber(allocated),
        unallocated = tonumber(unalloc),
    }
end

local function UpdateUnallocatedFromOptions(options)
    local stats = ParseShirtStats(options)
    if stats.unallocated ~= nil then
        unallocatedPoints = stats.unallocated
    end
    return stats
end

local function HasNoUnallocatedPoints()
    return unallocatedPoints ~= nil and unallocatedPoints <= 0
end

local function CollectAttrs(options)
    local attrs = {}
    for i = 1, #options do
        local parsed = ParseAttrLine(options[i].text)
        if parsed then
            attrs[#attrs + 1] = {
                index = options[i].index,
                button = options[i].button,
                name = parsed.name,
                cur = parsed.cur,
                max = parsed.max,
                text = options[i].text,
            }
        end
    end
    return attrs
end

local function IsAmountOptionText(text)
    if not text or text == "" then
        return false
    end
    if find(text, "返回", 1, true) then
        return false
    end
    if find(text, "每提升", 1, true) or find(text, "将获得", 1, true) then
        return false
    end
    if find(text, "已选择", 1, true) or find(text, "可以提升", 1, true) then
        return false
    end
    if find(text, "请选择", 1, true) then
        return false
    end
    -- 「提升 N 级…消耗 N x 神器点数」
    if find(text, "提升", 1, true) and (find(text, "级", 1, true) or find(text, "神器点数", 1, true)) then
        return true
    end
    if find(text, "消耗", 1, true) and find(text, "神器点数", 1, true) then
        return true
    end
    return false
end

local function ParseAmount(text)
    if not IsAmountOptionText(text) then
        return nil
    end
    local n = match(text, "提升%s*(%d+)%s*级")
    if not n then
        n = match(text, "消耗%s*(%d+)")
    end
    if not n then
        n = match(text, "(%d+)%s*[xX×]%s*神器点数")
    end
    n = tonumber(n)
    if not n or n < 1 then
        return nil
    end
    return n
end

local function CollectAmountOptions(options)
    local list = {}
    for i = 1, #options do
        local n = ParseAmount(options[i].text)
        if n then
            list[#list + 1] = {
                index = options[i].index,
                button = options[i].button,
                amount = n,
                text = options[i].text,
            }
        end
    end
    return list
end

local function PickBestAmount(amountOpts, need)
    local best
    for i = 1, #amountOpts do
        local a = amountOpts[i]
        if a.amount <= need and (not best or a.amount > best.amount) then
            best = a
        end
    end
    return best
end

local function DetectPage(options)
    local hasReset = FindOptionBySubstr(options, "重新设定") ~= nil
    local hasAlloc = FindOptionBySubstr(options, "分配神器点数") ~= nil
    local hasRefresh = FindOptionBySubstr(options, "刷新") ~= nil
    local amounts = CollectAmountOptions(options)
    local attrs = CollectAttrs(options)
    local selected = ExtractSelectedAttr(options)
    local hasSelectHint = FindOptionBySubstr(options, "请选择需要提升的属性") ~= nil
        or FindOptionBySubstr(options, "请选择") ~= nil

    if #amounts > 0 or selected then
        return "amount", attrs, amounts
    end
    if #attrs > 0 or hasSelectHint then
        return "attr", attrs, amounts
    end
    if hasReset or hasAlloc or hasRefresh then
        return "main", attrs, amounts
    end
    -- Confirm / misc pages after reset
    if FindOptionBySubstr(options, "确认") or FindOptionBySubstr(options, "确定") then
        return "confirm", attrs, amounts
    end
    return "unknown", attrs, amounts
end

-- 名称含「艾泽拉斯之心」即视为目标（支持「野熊之艾泽拉斯之心」等前缀）
local function IsHeartItemName(name)
    return type(name) == "string" and find(name, HEART_TOKEN, 1, true) ~= nil
end

-- 扫描全身装备：优先衬衣槽 4，否则任意槽位上名称匹配的「艾泽拉斯之心」
local function ResolveHeartEquip()
    local fallback
    for slot = 1, 19 do
        local link = GetInventoryItemLink and GetInventoryItemLink("player", slot)
        if link and link ~= "" then
            local name = match(link, "%[(.-)%]")
            if IsHeartItemName(name) then
                local info = {
                    slot = slot,
                    link = link,
                    name = name,
                    id = tonumber(match(link, "item:(%d+)")),
                }
                if slot == SHIRT_SLOT_DEFAULT then
                    return info
                end
                fallback = fallback or info
            end
        end
    end
    return fallback
end

local function HasShirtEquipped()
    return ResolveHeartEquip() ~= nil
end

local function IsShirtGossipOpen()
    if not GossipOpen() then
        return false
    end
    local title = GossipTitleText()
    local options = CollectGossipOptions()
    if FindOptionBySubstr(options, "分配神器点数")
        or FindOptionBySubstr(options, "重新设定")
        or FindOptionBySubstr(options, "神器点数") then
        return true
    end
    if title ~= "" and find(title, GOSSIP_TITLE, 1, true) then
        return true
    end
    -- Status/amount pages often omit title match but show selected attr
    if ExtractSelectedAttr(options) or #CollectAttrs(options) > 0 then
        return true
    end
    return false
end

local function HideOpenPrompt()
    if useBtn then
        useBtn:Hide()
    end
end

-- 动作栏格（若有）优先绑到中央按钮；否则 /use 完整名称或装备槽
local function FindShirtActionSlot()
    if not HasAction or not GetActionInfo then
        return nil
    end
    local info = ResolveHeartEquip()
    local shirtId = info and info.id
    for slot = 1, 120 do
        if HasAction(slot) then
            local actionType, id = GetActionInfo(slot)
            if actionType == "item" and id then
                if shirtId and id == shirtId then
                    return slot
                end
                local itemName = GetItemInfo and GetItemInfo(id)
                if IsHeartItemName(itemName) then
                    return slot
                end
            end
        end
    end
    return nil
end

local function RefreshUseButtonAttributes(btn)
    if not btn or (InCombatLockdown and InCombatLockdown()) then
        return
    end
    local actionSlot = FindShirtActionSlot()
    if actionSlot then
        btn:SetAttribute("type", "action")
        btn:SetAttribute("action", actionSlot)
        btn:SetAttribute("macrotext", nil)
        return
    end
    local info = ResolveHeartEquip()
    if info and info.name then
        btn:SetAttribute("type", "macro")
        btn:SetAttribute("macrotext", "/use " .. info.name)
        return
    end
    btn:SetAttribute("type", "macro")
    btn:SetAttribute("macrotext", "/use " .. tostring(SHIRT_SLOT_DEFAULT))
end

local function EnsureUseButton()
    if useBtn then
        RefreshUseButtonAttributes(useBtn)
        return useBtn
    end
    useBtn = CreateFrame("Button", "ElvUI_Banbi_ShirtUseBtn", UIParent, "SecureActionButtonTemplate")
    useBtn:SetSize(220, 48)
    useBtn:SetPoint("CENTER", UIParent, "CENTER", 0, 80)
    useBtn:SetFrameStrata("FULLSCREEN_DIALOG")
    useBtn:RegisterForClicks("AnyUp")
    if useBtn.SetBackdrop then
        useBtn:SetBackdrop({
            bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
            tile = true,
            tileSize = 16,
            edgeSize = 12,
            insets = { left = 3, right = 3, top = 3, bottom = 3 },
        })
        useBtn:SetBackdropColor(0, 0, 0, 0.9)
    end
    local label = useBtn:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    label:SetPoint("CENTER")
    label:SetText(L["Shirt: click to open"] or "点击打开衬衣")
    useBtn.label = label
    useBtn:SetScript("PreClick", function(self)
        RefreshUseButtonAttributes(self)
    end)
    useBtn:Hide()
    RefreshUseButtonAttributes(useBtn)
    return useBtn
end

local function ShowOpenPrompt()
    if InCombatLockdown and InCombatLockdown() then
        Print(L["Shirt: not in combat"] or "战斗中无法打开衬衣")
        return
    end
    waitingManualOpen = true
    local btn = EnsureUseButton()
    RefreshUseButtonAttributes(btn)
    local info = ResolveHeartEquip()
    if btn.label then
        if info and info.name then
            btn.label:SetText((L["Shirt: click to open"] or "点击打开衬衣") .. "\n|cffaaaaaa" .. info.name .. "|r")
        else
            btn.label:SetText(L["Shirt: click to open"] or "点击打开衬衣")
        end
    end
    btn:Show()
    btn:Raise()
end

local function DescribeHeartEquip()
    local info = ResolveHeartEquip()
    if not info then
        return L["Shirt: no shirt"] or "未找到名称含「艾泽拉斯之心」的已装备物品"
    end
    local actionSlot = FindShirtActionSlot()
    return format(
        L["Shirt: found %s slot %d action %s"]
            or "已找到：%s（装备槽 %d，动作栏 %s）",
        info.name or "?",
        info.slot or -1,
        actionSlot and tostring(actionSlot) or (L["Shirt: not on bar"] or "未上栏")
    )
end

-- 不自动 UseItem：已打开则继续，否则只弹出中央「点击打开衬衣」
local function RequestShirtGossip()
    if IsShirtGossipOpen() then
        waitingManualOpen = false
        HideOpenPrompt()
        return true
    end
    if not HasShirtEquipped() then
        return false, L["Shirt: no shirt"] or "未找到名称含「艾泽拉斯之心」的已装备物品"
    end
    ShowOpenPrompt()
    Print(L["Shirt: click prompt"] or "请点击屏幕中央按钮打开衬衣，打开后将自动继续加点")
    return true
end

-- 「重新设定」会弹 StaticPopup（不是 Gossip 选项）。手动脚本点 StaticPopup1Button1 才能继续。
local function GetStaticPopupText(frame)
    if not frame then
        return ""
    end
    local parts = {}
    local name = frame.GetName and frame:GetName()
    if name then
        local fs = _G[name .. "Text"]
        if fs and fs.GetText then
            parts[#parts + 1] = fs:GetText() or ""
        end
    end
    if frame.text and frame.text.GetText then
        parts[#parts + 1] = frame.text:GetText() or ""
    end
    return StripColors(table.concat(parts, " "))
end

local function IsShirtRelatedPopup(text)
    if not text or text == "" then
        -- Custom servers often leave blank/which unknown; while we own the run, accept it.
        return true
    end
    return find(text, "神器", 1, true)
        or find(text, "重新", 1, true)
        or find(text, "设定", 1, true)
        or find(text, "艾泽拉斯", 1, true)
        or find(text, "是否", 1, true)
        or find(text, "确认", 1, true)
        or find(text, "确定", 1, true)
        or find(text, "点数", 1, true)
end

local function TryConfirmStaticPopup()
    if not running then
        return false
    end
    local now = GetTime()
    if (now - lastPopupClickAt) < POPUP_CLICK_GAP then
        return false
    end
    for i = 1, 4 do
        local frame = _G["StaticPopup" .. i]
        if frame and frame.IsShown and frame:IsShown() then
            local text = GetStaticPopupText(frame)
            if IsShirtRelatedPopup(text) then
                local btn = frame.button1 or _G["StaticPopup" .. i .. "Button1"]
                if btn and btn.IsShown and btn:IsShown() then
                    lastPopupClickAt = now
                    if StaticPopup_OnClick then
                        StaticPopup_OnClick(frame, 1)
                    elseif btn.Click then
                        btn:Click()
                    end
                    return true
                end
            end
        end
    end
    return false
end

local function ScheduleContinue(delay)
    After(delay or DELAY, function()
        busy = false
        if not running then
            return
        end
        if TryConfirmStaticPopup() then
            ScheduleContinue(DELAY)
            return
        end
        if pointsExhausted then
            -- Finish gracefully: treat remaining as done
            local preset = GetActivePreset()
            MarkApplied(ActiveTalentGroup(), preset)
            StopRun(L["Shirt: points exhausted"] or "神器点数不足，已停止分配", true)
            return
        end
        if IsShirtGossipOpen() then
            ProcessGossip()
        elseif running and not waitingManualOpen then
            -- Mid-run gossip closed: ask user to click center button again
            ShowOpenPrompt()
        end
        -- else wait for GOSSIP_SHOW after user clicks center button
    end)
end

local function SetPopupWatcher(enabled)
    if not eventFrame then
        return
    end
    if enabled then
        eventFrame:SetScript("OnUpdate", function()
            if not running then
                eventFrame:SetScript("OnUpdate", nil)
                return
            end
            -- Same idea as: StaticPopup1Button1:Click() on a short throttle
            TryConfirmStaticPopup()
        end)
    else
        eventFrame:SetScript("OnUpdate", nil)
    end
end

local function StopRun(reason, success)
    running = false
    busy = false
    runMode = nil
    didReset = false
    scanTargetGroup = nil
    waitingManualOpen = false
    pointsExhausted = false
    unallocatedPoints = nil
    lastSelName = nil
    lastSelCur = nil
    stagnantClicks = 0
    lastPopupClickAt = 0
    SetPopupWatcher(false)
    HideOpenPrompt()
    if pendingTimer and addon.core and addon.core.CancelTimer then
        addon.core:CancelTimer(pendingTimer, true)
        pendingTimer = nil
    end
    if reason then
        Print(reason)
    end
    if success and CloseGossip then
        CloseGossip()
    end
end

local function MarkApplied(tg, preset)
    local charDB = GetCharDB()
    charDB.lastAppliedGroup = tg
    charDB.lastAppliedHash = PresetHash(preset)
end

-- ---------------------------------------------------------------------------
-- Gossip FSM
-- ---------------------------------------------------------------------------

ProcessGossip = function()
    if not running or busy then
        return
    end

    -- Reset confirm is a StaticPopup; must accept before gossip advances
    if TryConfirmStaticPopup() then
        busy = true
        ScheduleContinue(DELAY)
        return
    end

    if not GossipOpen() then
        return
    end

    local options = CollectGossipOptions()
    if #options == 0 then
        return
    end

    -- Soft title check when we can read it
    local title = GossipTitleText()
    if title ~= "" and not find(title, GOSSIP_TITLE, 1, true)
        and not FindOptionBySubstr(options, "分配神器点数")
        and not FindOptionBySubstr(options, "神器点数")
        and DetectPage(options) == "unknown" then
        busy = false
        StopRun(L["Shirt: wrong gossip"] or "当前对话不是艾泽拉斯之心，已停止")
        return
    end

    local page, attrs, amounts = DetectPage(options)
    busy = true

    if page == "confirm" then
        -- Prefer StaticPopup; fall back to gossip confirm rows
        if TryConfirmStaticPopup() then
            ScheduleContinue(DELAY)
            return
        end
        local conf = FindOptionBySubstr(options, "确认")
            or FindOptionBySubstr(options, "确定")
            or FindOptionBySubstr(options, "是")
        if conf and ClickOption(conf) then
            ScheduleContinue()
            return
        end
        busy = false
        StopRun(L["Shirt: confirm failed"] or "无法确认重新设定")
        return
    end

    if page == "main" then
        local stats = UpdateUnallocatedFromOptions(options)

        if runMode == "scan" then
            local alloc = FindOptionBySubstr(options, "分配神器点数")
            if alloc and ClickOption(alloc) then
                ScheduleContinue()
                return
            end
            busy = false
            StopRun(L["Shirt: no alloc option"] or "未找到「分配神器点数」")
            return
        end

        -- apply: reset once, then allocate
        if not didReset then
            local reset = FindOptionBySubstr(options, "重新设定")
            if reset then
                if ClickOption(reset) then
                    didReset = true
                    unallocatedPoints = nil -- will re-read after reset
                    ScheduleContinue()
                    return
                end
                busy = false
                StopRun(L["Shirt: reset click failed"] or "点击「重新设定」失败")
                return
            end
            -- No reset button (already empty?) — continue to allocate
            didReset = true
        end

        -- After reset/alloc loop: 未分配=0 means nothing left to spend
        if HasNoUnallocatedPoints() then
            local preset = GetActivePreset()
            MarkApplied(ActiveTalentGroup(), preset)
            busy = false
            StopRun(L["Shirt: apply done"] or "衬衣神器点数已按方案分配完成", true)
            return
        end

        local alloc = FindOptionBySubstr(options, "分配神器点数")
        if alloc and ClickOption(alloc) then
            ScheduleContinue()
            return
        end
        busy = false
        StopRun(L["Shirt: no alloc option"] or "未找到「分配神器点数」")
        return
    end

    if page == "attr" then
        UpdateUnallocatedFromOptions(options)

        if runMode == "scan" then
            local preset = EmptyPreset()
            for i = 1, #attrs do
                preset[attrs[i].name] = attrs[i].cur or 0
            end
            local charDB = GetCharDB()
            local tg = scanTargetGroup or ActiveTalentGroup()
            charDB.presets[tg] = NormalizePreset(preset)
            MarkApplied(tg, charDB.presets[tg])
            busy = false
            local groupLabel = (tg == 1)
                and (L["Shirt: primary"] or "主")
                or (L["Shirt: secondary"] or "副")
            StopRun(
                format(L["Shirt: saved preset"] or "已保存当前加点到%s天赋方案", groupLabel),
                true
            )
            return
        end

        local preset = GetActivePreset()

        -- No free points left → done (even if preset wants more)
        if HasNoUnallocatedPoints() then
            MarkApplied(ActiveTalentGroup(), preset)
            busy = false
            StopRun(L["Shirt: apply done"] or "衬衣神器点数已按方案分配完成", true)
            return
        end

        local nextAttr
        for i = 1, #ATTR_NAMES do
            local name = ATTR_NAMES[i]
            local target = preset[name] or 0
            if target > 0 then
                for j = 1, #attrs do
                    local a = attrs[j]
                    if a.name == name and (a.cur or 0) < target then
                        nextAttr = a
                        break
                    end
                end
            end
            if nextAttr then
                break
            end
        end

        if not nextAttr then
            -- All done (or nothing to allocate)
            local tg = ActiveTalentGroup()
            MarkApplied(tg, preset)
            busy = false
            StopRun(L["Shirt: apply done"] or "衬衣神器点数已按方案分配完成", true)
            return
        end

        if ClickOption(nextAttr) then
            ScheduleContinue()
            return
        end
        busy = false
        StopRun(L["Shirt: click failed"] or "点击属性选项失败")
        return
    end

    if page == "amount" then
        UpdateUnallocatedFromOptions(options)

        if runMode == "scan" then
            local back = FindBackOption(options)
            if back and ClickOption(back) then
                ScheduleContinue()
                return
            end
            busy = false
            StopRun(L["Shirt: need attr page"] or "请回到属性列表页再保存")
            return
        end

        local preset = GetActivePreset()
        local selName, selCur = ExtractSelectedAttr(options)
        if not selName then
            -- Fall back: if only one amount page without status, go back
            local back = FindBackOption(options)
            if back and ClickOption(back) then
                ScheduleContinue()
                return
            end
            busy = false
            StopRun(L["Shirt: no selected attr"] or "无法识别当前属性")
            return
        end

        if pointsExhausted or HasNoUnallocatedPoints() then
            local back = FindBackOption(options)
            if back and ClickOption(back) then
                -- After back, attr/main will see unallocated=0 and finish
                ScheduleContinue()
                return
            end
            busy = false
            MarkApplied(ActiveTalentGroup(), preset)
            StopRun(L["Shirt: apply done"] or "衬衣神器点数已按方案分配完成", true)
            return
        end

        local target = preset[selName] or 0
        local need = target - (selCur or 0)
        -- Never try to spend more than known free points
        if unallocatedPoints ~= nil and need > unallocatedPoints then
            need = unallocatedPoints
        end

        -- Stagnation: same attr/cur after a click means server rejected (no points)
        if lastSelName == selName and lastSelCur ~= nil and selCur == lastSelCur then
            stagnantClicks = stagnantClicks + 1
        else
            stagnantClicks = 0
        end
        if stagnantClicks >= MAX_STAGNANT then
            pointsExhausted = true
            unallocatedPoints = 0
            local back = FindBackOption(options)
            if back and ClickOption(back) then
                ScheduleContinue()
                return
            end
            busy = false
            MarkApplied(ActiveTalentGroup(), preset)
            StopRun(L["Shirt: points exhausted"] or "神器点数不足，已停止分配", true)
            return
        end

        if need <= 0 then
            lastSelName = nil
            lastSelCur = nil
            stagnantClicks = 0
            local back = FindBackOption(options)
            if back and ClickOption(back) then
                ScheduleContinue()
                return
            end
            busy = false
            StopRun(L["Shirt: back failed"] or "无法返回属性列表")
            return
        end

        local best = PickBestAmount(amounts, need)
        if not best then
            -- No fitting option — go back and continue other attrs
            lastSelName = nil
            lastSelCur = nil
            stagnantClicks = 0
            local back = FindBackOption(options)
            if back and ClickOption(back) then
                ScheduleContinue()
                return
            end
            busy = false
            StopRun(format(
                L["Shirt: no amount for %s need %d"] or "%s 还需 %d 点，但没有合适档位",
                selName,
                need
            ))
            return
        end

        lastSelName = selName
        lastSelCur = selCur
        if ClickOption(best) then
            -- Optimistic budget; main page will correct via「未分配的神器点数」
            if unallocatedPoints ~= nil then
                unallocatedPoints = math.max(0, unallocatedPoints - best.amount)
            end
            ScheduleContinue()
            return
        end
        busy = false
        StopRun(L["Shirt: click failed"] or "点击分配档位失败")
        return
    end

    -- unknown: try back, else stop
    local back = FindBackOption(options)
    if back and ClickOption(back) then
        ScheduleContinue()
        return
    end
    busy = false
    StopRun(L["Shirt: unknown page"] or "无法识别衬衣对话页面")
end

-- ---------------------------------------------------------------------------
-- Start / schedule
-- ---------------------------------------------------------------------------

local function StartRun(mode, talentGroup)
    if not addon:IsFeatureEnabled(KEY) then
        Print(L["Shirt: enable first"] or "请先在选项中启用「衬衣神器加点」")
        return false
    end
    if InCombatLockdown and InCombatLockdown() then
        Print(L["Shirt: not in combat"] or "战斗中无法操作衬衣加点")
        return false
    end
    if running then
        Print(L["Shirt: already running"] or "衬衣加点正在进行中")
        return false
    end
    if not HasShirtEquipped() then
        Print(L["Shirt: no shirt"] or "衬衣槽没有装备")
        return false
    end

    mode = mode or "apply"
    if mode == "apply" then
        local preset = GetActivePreset()
        if not PresetHasPoints(preset) then
            Print(L["Shirt: empty preset"] or "当前天赋方案点数全为 0，已跳过")
            return false
        end
    end

    running = true
    busy = false
    runMode = mode
    didReset = false
    scanTargetGroup = talentGroup
    lastActionAt = 0
    waitingManualOpen = false
    pointsExhausted = false
    unallocatedPoints = nil
    lastSelName = nil
    lastSelCur = nil
    stagnantClicks = 0
    lastPopupClickAt = 0
    SetPopupWatcher(true)

    Print(mode == "scan"
        and (L["Shirt: scanning"] or "正在读取当前衬衣加点…")
        or (L["Shirt: applying"] or "正在按方案重置并分配衬衣加点…"))

    local ok, err = RequestShirtGossip()
    if not ok then
        StopRun(err or (L["Shirt: no shirt"] or "未找到名称含「艾泽拉斯之心」的已装备物品"))
        return false
    end
    if IsShirtGossipOpen() then
        ProcessGossip()
    end
    -- else: center button shown; GOSSIP_SHOW will continue
    return true
end

local function ShouldAutoApply()
    if not addon:IsFeatureEnabled(KEY) then
        return false
    end
    local charDB = GetCharDB()
    if not charDB.autoOnTalent then
        return false
    end
    local tg = ActiveTalentGroup()
    local preset = NormalizePreset(charDB.presets[tg])
    if not PresetHasPoints(preset) then
        return false
    end
    local hash = PresetHash(preset)
    if charDB.lastAppliedGroup == tg and charDB.lastAppliedHash == hash then
        return false
    end
    return true
end

local function ScheduleApplyAfterTalent()
    if not ShouldAutoApply() then
        return
    end
    if InCombatLockdown and InCombatLockdown() then
        pendingApply = true
        Print(L["Shirt: pending after combat"] or "脱战后将自动重分配衬衣加点")
        return
    end
    CancelTalentTimer()
    if addon.core and addon.core.ScheduleTimer then
        talentTimer = addon.core:ScheduleTimer(function()
            talentTimer = nil
            if ShouldAutoApply() and not (InCombatLockdown and InCombatLockdown()) then
                StartRun("apply")
            end
        end, TALENT_DELAY)
    else
        After(TALENT_DELAY, function()
            if ShouldAutoApply() and not (InCombatLockdown and InCombatLockdown()) then
                StartRun("apply")
            end
        end)
    end
end

local function ApplyNow()
    pendingApply = false
    return StartRun("apply")
end

local function SaveCurrentToGroup(tg)
    tg = tg or ActiveTalentGroup()
    if tg ~= 1 and tg ~= 2 then
        tg = 1
    end
    return StartRun("scan", tg)
end

-- ---------------------------------------------------------------------------
-- Events / feature
-- ---------------------------------------------------------------------------

local function OnEvent(_, event, arg1)
    if not addon:IsFeatureEnabled(KEY) then
        return
    end
    if event == "GOSSIP_SHOW" then
        if running and not busy then
            waitingManualOpen = false
            HideOpenPrompt()
            After(0.05, function()
                if running and not busy and IsShirtGossipOpen() then
                    ProcessGossip()
                end
            end)
        end
    elseif event == "UI_ERROR_MESSAGE" or event == "UI_INFO_MESSAGE" or event == "CHAT_MSG_SYSTEM" then
        if running then
            local msg = tostring(arg1 or "")
            if msg == "" and event == "UI_ERROR_MESSAGE" then
                -- Some 3.3.5 builds put text only on the errors frame
                local fs = UIErrorsFrame and UIErrorsFrame.GetText and UIErrorsFrame:GetText()
                msg = tostring(fs or "")
            end
            if find(msg, "没有足够的神器点数", 1, true) then
                pointsExhausted = true
            end
        end
    elseif event == "PLAYER_TALENT_UPDATE" then
        ScheduleApplyAfterTalent()
    elseif event == "PLAYER_REGEN_ENABLED" then
        if pendingApply then
            pendingApply = false
            if ShouldAutoApply() then
                After(0.3, function()
                    StartRun("apply")
                end)
            end
        end
    elseif event == "GOSSIP_CLOSED" then
        if running and not busy and not pointsExhausted and not waitingManualOpen then
            After(DELAY, function()
                if running and not IsShirtGossipOpen() and not pointsExhausted then
                    ShowOpenPrompt()
                end
            end)
        end
    elseif event == "PLAYER_REGEN_DISABLED" then
        if running then
            StopRun(L["Shirt: combat stop"] or "进入战斗，已停止衬衣加点")
            pendingApply = true
        end
    end
end

local slashRegistered = false

local function HandleShirtSlash(input)
    input = lower(gsub(input or "", "^%s*(.-)%s*$", "%1"))
    local sub = match(input, "^(%S*)") or ""
    if not addon:IsFeatureEnabled(KEY) and sub ~= "help" then
        Print(L["Shirt: enable first"] or "请先在选项中启用「衬衣神器加点」")
        return
    end
    if sub == "save1" or sub == "saveprimary" then
        SaveCurrentToGroup(1)
    elseif sub == "save2" or sub == "savesecondary" then
        SaveCurrentToGroup(2)
    elseif sub == "stop" then
        if running then
            StopRun(L["Shirt: stopped"] or "已停止衬衣加点")
        else
            Print(L["Shirt: not running"] or "当前没有进行中的衬衣加点")
        end
    elseif sub == "where" or sub == "find" then
        Print(DescribeHeartEquip())
    elseif sub == "help" then
        Print(L["Shirt: slash help"] or "用法：/shirt | save1 | save2 | stop | where")
    else
        ApplyNow()
    end
end

local function OnEnable()
    if not eventFrame then
        eventFrame = CreateFrame("Frame")
        eventFrame:SetScript("OnEvent", OnEvent)
    end
    eventFrame:RegisterEvent("GOSSIP_SHOW")
    eventFrame:RegisterEvent("GOSSIP_CLOSED")
    eventFrame:RegisterEvent("UI_ERROR_MESSAGE")
    eventFrame:RegisterEvent("UI_INFO_MESSAGE")
    eventFrame:RegisterEvent("CHAT_MSG_SYSTEM")
    eventFrame:RegisterEvent("PLAYER_TALENT_UPDATE")
    eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
    eventFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
    if not slashRegistered and addon.core and addon.core.RegisterChatCommand then
        slashRegistered = true
        addon.core:RegisterChatCommand("shirt", HandleShirtSlash)
    end
end

local function OnDisable()
    CancelTalentTimer()
    pendingApply = false
    SetPopupWatcher(false)
    if running then
        StopRun()
    end
    if eventFrame then
        eventFrame:UnregisterAllEvents()
    end
end

-- Public for slash / other modules
addon.ShirtArtifact_Apply = ApplyNow
addon.ShirtArtifact_Save = SaveCurrentToGroup
addon.ShirtArtifact_Describe = DescribeHeartEquip
addon.ShirtArtifact_HandleSlash = HandleShirtSlash
addon.ShirtArtifact_Stop = function()
    if running then
        StopRun(L["Shirt: stopped"] or "已停止衬衣加点")
        return true
    end
    return false
end
addon.ShirtArtifact_GetCharDB = GetCharDB
addon.ShirtArtifact_IsRunning = function()
    return running
end

addon:RegisterFeature(KEY, {
    category = "equipment",
    default = false,
    label = function()
        return L["Shirt Artifact"] or "衬衣神器加点"
    end,
    desc = function()
        return L["Shirt Artifact Desc"]
            or "按主/副天赋保存艾泽拉斯之心加点方案；换天赋后可自动重置并重分配。"
    end,
    OnEnable = OnEnable,
    OnDisable = OnDisable,
    BuildOptions = function(_, C)
        C:AddDescription(_, L["Shirt Artifact Help"]
            or "先编辑或「保存当前加点」到主/副天赋方案，再启用自动或点「立即应用」。需穿戴可打开「艾泽拉斯之心」的衬衣。命令：/shirt")

        C:AddToggle(_, {
            label = L["Shirt: auto on talent"] or "换天赋自动重分配",
            desc = L["Shirt: auto on talent desc"]
                or "检测到天赋切换后，延迟片刻自动「重新设定」并按当前天赋方案分配。",
            getFunc = function()
                return GetCharDB().autoOnTalent
            end,
            setFunc = function(val)
                GetCharDB().autoOnTalent = val and true or false
            end,
        })

        C:AddDescription(_, L["Shirt: edit preset header"]
            or "编辑方案（当前激活天赋组）：")

        local function AttrSlider(attrName)
            C:AddSlider(_, {
                label = attrName,
                min = 0,
                max = ATTR_MAX,
                step = 1,
                getFunc = function()
                    local tg = ActiveTalentGroup()
                    local p = GetCharDB().presets[tg]
                    return (p and p[attrName]) or 0
                end,
                setFunc = function(val)
                    local tg = ActiveTalentGroup()
                    local charDB = GetCharDB()
                    charDB.presets[tg] = charDB.presets[tg] or EmptyPreset()
                    charDB.presets[tg][attrName] = math.floor(tonumber(val) or 0)
                    -- Invalidate applied cache so next switch/apply runs
                    if charDB.lastAppliedGroup == tg then
                        charDB.lastAppliedHash = nil
                    end
                end,
            })
        end

        for i = 1, #ATTR_NAMES do
            AttrSlider(ATTR_NAMES[i])
        end

        C:AddButton(_, {
            label = L["Shirt: save to primary"] or "保存当前加点 → 主天赋",
            desc = L["Shirt: save desc"] or "打开衬衣对话，读取属性列表写入主天赋方案。",
            callback = function()
                SaveCurrentToGroup(1)
            end,
        })
        C:AddButton(_, {
            label = L["Shirt: save to secondary"] or "保存当前加点 → 副天赋",
            desc = L["Shirt: save desc"] or "打开衬衣对话，读取属性列表写入副天赋方案。",
            callback = function()
                SaveCurrentToGroup(2)
            end,
        })
        C:AddButton(_, {
            label = L["Shirt: apply now"] or "立即按当前天赋方案应用",
            desc = L["Shirt: apply now desc"] or "重新设定后按当前天赋方案贪心分配（1/10/50/剩余）。",
            callback = ApplyNow,
        })
        C:AddButton(_, {
            label = L["Shirt: stop"] or "停止",
            callback = function()
                if running then
                    StopRun(L["Shirt: stopped"] or "已停止衬衣加点")
                end
            end,
        })
    end,
})
