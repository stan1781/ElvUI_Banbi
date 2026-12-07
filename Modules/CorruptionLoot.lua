-- ElvUI_Banbi — farm mode: Need/loot corrupted gear, Pass/skip normal gear.

local ADDON_NAME, addon = ...
local L = addon.L

local KEY = "corruptionLoot"
local TIP_NAME = "ElvUI_Banbi_CorruptionLootTip"
local CORRUPTION_PATTERN = "%+(%d+)%s*腐蚀"

local CreateFrame = CreateFrame
local GetItemInfo = GetItemInfo
local GetLootRollItemInfo = GetLootRollItemInfo
local GetLootRollItemLink = GetLootRollItemLink
local GetLootSlotLink = GetLootSlotLink
local GetNumLootItems = GetNumLootItems
local LootSlot = LootSlot
local LootSlotIsCoin = LootSlotIsCoin
local LootSlotIsItem = LootSlotIsItem
local RollOnLoot = RollOnLoot
local ConfirmLootRoll = ConfirmLootRoll
local ConfirmLootSlot = ConfirmLootSlot
local StaticPopup_OnClick = StaticPopup_OnClick
local format = string.format
local gsub = string.gsub
local match = string.match
local tonumber = tonumber
local pairs = pairs
local pcall = pcall
local wipe = wipe

local SKIP_EQUIP = {
    INVTYPE_BAG = true,
    INVTYPE_QUIVER = true,
    INVTYPE_AMMO = true,
    INVTYPE_TABARD = true,
}

local active = false
local eventFrame
local scanTip
local handledRolls = {}
local pendingConfirmRollID
local pendingConfirmRollType
local pendingLootSlot
local lootPass = 0

local function Cfg()
    return addon:GetFeatureConfig(KEY)
end

local PREFIX = "|cff1784d1腐蚀模式|r"

local function Print(msg)
    local cfg = Cfg()
    if cfg and cfg.chatFeedback == false then
        return
    end
    print(PREFIX .. "：" .. tostring(msg))
end

local function FarmModeOn()
    local cfg = Cfg()
    return cfg and cfg.farmMode and true or false
end

local function MinCorruption()
    local cfg = Cfg()
    local n = cfg and tonumber(cfg.minCorruption)
    if not n or n < 1 then
        return 1
    end
    return n
end

local function MeetsCorruptionThreshold(value)
    return value and value >= MinCorruption()
end

local function StripColors(text)
    if not text then
        return ""
    end
    text = gsub(text, "|c%x%x%x%x%x%x%x%x", "")
    text = gsub(text, "|r", "")
    return text
end

local function EnsureScanTip()
    if scanTip then
        return scanTip
    end
    scanTip = CreateFrame("GameTooltip", TIP_NAME, UIParent, "GameTooltipTemplate")
    scanTip:SetOwner(UIParent, "ANCHOR_NONE")
    return scanTip
end

local function ScanTipCorruption()
    local tip = EnsureScanTip()
    local value
    local num = tip:NumLines() or 0
    for i = 2, num do
        local line = _G[TIP_NAME .. "TextLeft" .. i]
        local text = line and line:GetText()
        if text and text ~= "" then
            local n = match(StripColors(text), CORRUPTION_PATTERN)
            if n then
                value = tonumber(n)
                break
            end
        end
    end
    tip:Hide()
    return value
end

local function CorruptionFromLink(link)
    if not link or link == "" then
        return nil
    end
    local tip = EnsureScanTip()
    tip:Hide()
    tip:SetOwner(UIParent, "ANCHOR_NONE")
    tip:ClearLines()
    pcall(tip.SetHyperlink, tip, link)
    return ScanTipCorruption()
end

local function CorruptionFromLootSlot(slot)
    local tip = EnsureScanTip()
    tip:Hide()
    tip:SetOwner(UIParent, "ANCHOR_NONE")
    tip:ClearLines()
    if not pcall(tip.SetLootItem, tip, slot) then
        tip:Hide()
        return nil
    end
    return ScanTipCorruption()
end

-- Returns: true / false / nil (unknown — do not auto-act)
local function IsEquipmentLink(link)
    if not link or link == "" then
        return nil
    end
    local equipLoc = select(9, GetItemInfo(link))
    if equipLoc == nil then
        local tip = EnsureScanTip()
        tip:Hide()
        tip:SetOwner(UIParent, "ANCHOR_NONE")
        tip:ClearLines()
        pcall(tip.SetHyperlink, tip, link)
        tip:Hide()
        equipLoc = select(9, GetItemInfo(link))
    end
    if equipLoc == nil then
        return nil
    end
    if equipLoc == "" or SKIP_EQUIP[equipLoc] then
        return false
    end
    return true
end

local function After(delay, fn)
    if addon.core and addon.core.ScheduleTimer then
        return addon.core:ScheduleTimer(fn, delay)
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

local function TryConfirmPopups()
    if pendingConfirmRollID and ConfirmLootRoll then
        ConfirmLootRoll(pendingConfirmRollID, pendingConfirmRollType or 1)
    end
    if pendingLootSlot and ConfirmLootSlot then
        ConfirmLootSlot(pendingLootSlot)
    end

    for i = 1, 4 do
        local frame = _G["StaticPopup" .. i]
        if frame and frame:IsShown() then
            local which = frame.which
            if which == "CONFIRM_LOOT_ROLL" or which == "CONFIRM_DISENCHANT_ROLL" then
                if pendingConfirmRollID and (frame.data == pendingConfirmRollID or frame.data == nil) then
                    if StaticPopup_OnClick then
                        StaticPopup_OnClick(frame, 1)
                    end
                end
            elseif which == "LOOT_BIND" then
                if pendingLootSlot and (frame.data == pendingLootSlot or frame.data == nil) then
                    if StaticPopup_OnClick then
                        StaticPopup_OnClick(frame, 1)
                    end
                end
            end
        end
    end
end

local function ScheduleConfirm()
    After(0.05, TryConfirmPopups)
    After(0.2, TryConfirmPopups)
    After(0.5, function()
        TryConfirmPopups()
        pendingConfirmRollID = nil
        pendingConfirmRollType = nil
        pendingLootSlot = nil
    end)
end

-- ElvUI keeps roll bars until CANCEL_LOOT_ROLL; after we already RollOnLoot the
-- buttons are dead and the bar can stick if CANCEL fired before the bar existed.
local function DismissRollFrame(rollID)
    if not rollID then
        return
    end

    local E = addon.GetE and addon:GetE()
    local M = E and E.GetModule and E:GetModule("Misc", true)
    if M and M.RollBars and M.ReleaseFrame then
        for i = 1, #M.RollBars do
            local frame = M.RollBars[i]
            if frame and frame.rollID == rollID then
                M:ReleaseFrame(frame)
                break
            end
        end
    end

    for i = 1, 4 do
        local frame = _G["GroupLootFrame" .. i]
        if frame and frame:IsShown() and frame.rollID == rollID then
            frame.rollID = nil
            frame:Hide()
        end
        local elv = _G["ElvUI_GroupLootFrame" .. i]
        if elv and elv:IsShown() and elv.rollID == rollID and M and M.ReleaseFrame then
            M:ReleaseFrame(elv)
        end
    end
end

local function ScheduleDismiss(rollID)
    DismissRollFrame(rollID)
    After(0, function()
        DismissRollFrame(rollID)
    end)
    After(0.15, function()
        DismissRollFrame(rollID)
    end)
end

local function HandleLootRoll(rollID)
    if not active or not FarmModeOn() then
        return
    end
    if handledRolls[rollID] then
        return
    end

    local link = GetLootRollItemLink(rollID)
    local isEquip = IsEquipmentLink(link)
    if isEquip == nil then
        return
    end
    if not isEquip then
        return
    end

    local _, _, _, _, _, canNeed = GetLootRollItemInfo(rollID)
    local corruption = CorruptionFromLink(link)
    local want = MeetsCorruptionThreshold(corruption)

    handledRolls[rollID] = true

    if want then
        if canNeed then
            pendingConfirmRollID = rollID
            pendingConfirmRollType = 1
            RollOnLoot(rollID, 1)
            ScheduleConfirm()
            ScheduleDismiss(rollID)
            Print(format(L["CorruptionLoot: need"] or "需求 %s", link or "?"))
        else
            RollOnLoot(rollID, 0)
            ScheduleDismiss(rollID)
            Print(format(L["CorruptionLoot: pass cannot need"] or "无法需求，放弃 %s", link or "?"))
        end
    else
        RollOnLoot(rollID, 0)
        ScheduleDismiss(rollID)
        Print(format(L["CorruptionLoot: pass"] or "放弃普通装备 %s", link or "?"))
    end
end

local function ProcessLootWindow()
    if not active or not FarmModeOn() then
        return
    end
    if not GetNumLootItems then
        return
    end

    local n = GetNumLootItems() or 0
    if n <= 0 then
        return
    end

    -- Collect first, then loot high→low so slot indices stay valid.
    local toLoot = {}
    for i = 1, n do
        if LootSlotIsCoin and LootSlotIsCoin(i) then
            -- leave for manual
        elseif LootSlotIsItem and not LootSlotIsItem(i) then
            -- leave for manual
        else
            local link = GetLootSlotLink and GetLootSlotLink(i)
            local isEquip = IsEquipmentLink(link)
            if isEquip == true then
                local corruption = CorruptionFromLootSlot(i) or CorruptionFromLink(link)
                if MeetsCorruptionThreshold(corruption) then
                    toLoot[#toLoot + 1] = { slot = i, link = link }
                end
            end
        end
    end

    for j = #toLoot, 1, -1 do
        local entry = toLoot[j]
        pendingLootSlot = entry.slot
        LootSlot(entry.slot)
        ScheduleConfirm()
        Print(format(L["CorruptionLoot: loot"] or "拾取 %s", entry.link or "?"))
    end
end

local function OnEvent(_, event, arg1)
    if event == "START_LOOT_ROLL" then
        -- Let ElvUI create its bar first, then roll + dismiss so the UI does not stick.
        local rollID = arg1
        After(0, function()
            HandleLootRoll(rollID)
        end)
        return
    end
    if event == "CANCEL_LOOT_ROLL" then
        if arg1 then
            handledRolls[arg1] = nil
        end
        if pendingConfirmRollID == arg1 then
            pendingConfirmRollID = nil
            pendingConfirmRollType = nil
        end
        return
    end
    if event == "LOOT_OPENED" then
        lootPass = lootPass + 1
        local pass = lootPass
        After(0, function()
            if pass == lootPass then
                ProcessLootWindow()
            end
        end)
        return
    end
    if event == "LOOT_CLOSED" then
        pendingLootSlot = nil
        return
    end
end

local function EnsureFrame()
    if eventFrame then
        return eventFrame
    end
    eventFrame = CreateFrame("Frame", "ElvUI_Banbi_CorruptionLoot")
    eventFrame:SetScript("OnEvent", OnEvent)
    return eventFrame
end

local function OnEnable()
    active = true
    local f = EnsureFrame()
    f:RegisterEvent("START_LOOT_ROLL")
    f:RegisterEvent("CANCEL_LOOT_ROLL")
    f:RegisterEvent("LOOT_OPENED")
    f:RegisterEvent("LOOT_CLOSED")
end

local function WipeTable(t)
    if wipe then
        wipe(t)
        return
    end
    for k in pairs(t) do
        t[k] = nil
    end
end

local function OnDisable()
    active = false
    pendingConfirmRollID = nil
    pendingConfirmRollType = nil
    pendingLootSlot = nil
    WipeTable(handledRolls)
    if eventFrame then
        eventFrame:UnregisterAllEvents()
    end
end

function addon.ToggleCorruptionLootFarmMode()
    if not addon:IsFeatureEnabled(KEY) then
        print(PREFIX .. "：" .. (L["CorruptionLoot: enable feature first"]
            or "请先在设置中启用「刷腐蚀拾取」。"))
        return false
    end
    local cfg = Cfg()
    if not cfg then
        return false
    end
    cfg.farmMode = not cfg.farmMode
    if cfg.farmMode then
        print(PREFIX .. "：" .. (L["CorruptionLoot: farm on"] or "开（/banbi ac 关闭）"))
    else
        print(PREFIX .. "：" .. (L["CorruptionLoot: farm off"] or "关"))
    end
    return true
end

function addon.IsCorruptionLootFarmMode()
    return FarmModeOn()
end

addon:RegisterFeature(KEY, {
    category = "equipment",
    default = false,
    label = function()
        return L["Corruption Loot"] or "刷腐蚀拾取"
    end,
    desc = function()
        return L["Corruption Loot Desc"]
            or "刷本时自动需求/拾取腐蚀装备，放弃普通装备；非装备留给手动。"
    end,
    OnEnable = OnEnable,
    OnDisable = OnDisable,
    BuildOptions = function(section, C)
        C:AddDescription(
            section,
            L["Corruption Loot Help"]
                or "开启功能后，用 /banbi ac 切换刷腐蚀模式。模式开：腐蚀装 Need/拾取，普通装 Pass/不捡；金币材料等不自动处理。尸体选择性拾取需关闭游戏自动拾取。"
        )
        C:AddToggle(section, {
            label = L["Corruption farm mode"] or "刷腐蚀模式",
            desc = L["Corruption farm mode desc"]
                or "与 /banbi ac 同步。开：自动处理腐蚀/普通装备掷骰与尸体拾取。",
            getFunc = function()
                local cfg = Cfg()
                return cfg and cfg.farmMode and true or false
            end,
            setFunc = function(val)
                local cfg = Cfg()
                if cfg then
                    cfg.farmMode = val and true or false
                end
            end,
            disabled = function()
                return not addon:IsFeatureEnabled(KEY)
            end,
        })
        C:AddSlider(section, {
            label = L["Min corruption"] or "腐蚀阈值",
            desc = L["Min corruption desc"]
                or "腐蚀 ≥ 此值才自动需求/拾取；低于阈值的装备按普通装备放弃/不捡。",
            min = 1,
            max = 100,
            step = 1,
            getFunc = function()
                return MinCorruption()
            end,
            setFunc = function(val)
                local cfg = Cfg()
                if cfg then
                    cfg.minCorruption = tonumber(val) or 1
                    if cfg.minCorruption < 1 then
                        cfg.minCorruption = 1
                    end
                end
            end,
            disabled = function()
                return not addon:IsFeatureEnabled(KEY)
            end,
        })
        C:AddToggle(section, {
            label = L["Chat feedback"] or "聊天栏反馈",
            desc = L["CorruptionLoot chat feedback desc"]
                or "需求、放弃、拾取与模式开关时在聊天栏提示。",
            getFunc = function()
                local cfg = Cfg()
                return not cfg or cfg.chatFeedback ~= false
            end,
            setFunc = function(val)
                local cfg = Cfg()
                if cfg then
                    cfg.chatFeedback = val and true or false
                end
            end,
        })
    end,
})
