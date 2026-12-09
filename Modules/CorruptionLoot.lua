-- ElvUI_Banbi — farm mode: auto-loot every corpse slot (gear/mats/coin).

local ADDON_NAME, addon = ...
local L = addon.L

local KEY = "corruptionLoot"

local CreateFrame = CreateFrame
local GetLootSlotLink = GetLootSlotLink
local GetNumLootItems = GetNumLootItems
local LootSlot = LootSlot
local LootSlotIsCoin = LootSlotIsCoin
local ConfirmLootSlot = ConfirmLootSlot
local StaticPopup_OnClick = StaticPopup_OnClick
local SendChatMessage = SendChatMessage
local format = string.format

local AOELOOT_CMD = ".aoeloot on"
local AOELOOT_DELAY = 2

local active = false
local eventFrame
local lootPass = 0
local reportedSlots = {}
local aoeLootToken = 0
local aoeLootSent = false

local function Cfg()
    return addon:GetFeatureConfig(KEY)
end

local PREFIX = "|cff1784d1全拾取|r"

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

local function AutoAoeLootOn()
    local cfg = Cfg()
    return not cfg or cfg.autoAoeLoot ~= false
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

local function SendAoeLootOn()
    if not active or not AutoAoeLootOn() then
        return
    end
    if not SendChatMessage then
        return
    end
    SendChatMessage(AOELOOT_CMD, "SAY")
    aoeLootSent = true
    Print(L["CorruptionLoot: aoeloot on"] or "已发送 .aoeloot on")
end

-- force=true：设置里刚打开开关时再发一次；默认每会话只发一次，避免进出副本刷屏。
local function ScheduleAoeLootOn(force)
    if not active or not AutoAoeLootOn() then
        return
    end
    if aoeLootSent and not force then
        return
    end
    aoeLootToken = aoeLootToken + 1
    local token = aoeLootToken
    After(AOELOOT_DELAY, function()
        if token == aoeLootToken then
            SendAoeLootOn()
        end
    end)
end

local function ClickLootBindPopups()
    for i = 1, 4 do
        local frame = _G["StaticPopup" .. i]
        if frame and frame:IsShown() and frame.which == "LOOT_BIND" then
            if StaticPopup_OnClick then
                StaticPopup_OnClick(frame, 1)
            end
        end
    end
end

local function ConfirmSlot(slot)
    if slot and ConfirmLootSlot then
        ConfirmLootSlot(slot)
    end
    ClickLootBindPopups()
end

local function SlotLabel(slot, link)
    if link and link ~= "" then
        return link
    end
    if LootSlotIsCoin and LootSlotIsCoin(slot) then
        return L["CorruptionLoot: coin"] or "金币"
    end
    return format("#%d", slot)
end

-- Loot every remaining slot. BoP items fire LOOT_BIND_CONFIRM and pause the rest;
-- after auto-confirm we call this again to continue.
local function ProcessLootWindow(chatReport)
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

    for i = n, 1, -1 do
        if chatReport and not reportedSlots[i] then
            reportedSlots[i] = true
            local link = GetLootSlotLink and GetLootSlotLink(i)
            Print(format(L["CorruptionLoot: loot"] or "拾取 %s", SlotLabel(i, link)))
        end
        LootSlot(i)
        ConfirmSlot(i)
    end
end

local function ScheduleContinue()
    After(0.05, function()
        ClickLootBindPopups()
        ProcessLootWindow(false)
    end)
    After(0.2, function()
        ClickLootBindPopups()
        ProcessLootWindow(false)
    end)
end

local function OnEvent(_, event, arg1)
    if event == "PLAYER_ENTERING_WORLD" then
        ScheduleAoeLootOn()
        return
    end
    if event == "LOOT_BIND_CONFIRM" then
        if not active or not FarmModeOn() then
            return
        end
        ConfirmSlot(arg1)
        ScheduleContinue()
        return
    end
    if event == "LOOT_OPENED" then
        lootPass = lootPass + 1
        reportedSlots = {}
        local pass = lootPass
        After(0, function()
            if pass == lootPass then
                ProcessLootWindow(true)
                ScheduleContinue()
            end
        end)
        return
    end
    if event == "LOOT_CLOSED" then
        reportedSlots = {}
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
    f:RegisterEvent("PLAYER_ENTERING_WORLD")
    f:RegisterEvent("LOOT_OPENED")
    f:RegisterEvent("LOOT_CLOSED")
    f:RegisterEvent("LOOT_BIND_CONFIRM")
    ScheduleAoeLootOn()
end

local function OnDisable()
    active = false
    aoeLootToken = aoeLootToken + 1
    reportedSlots = {}
    if eventFrame then
        eventFrame:UnregisterAllEvents()
    end
end

function addon.ToggleCorruptionLootFarmMode()
    if not addon:IsFeatureEnabled(KEY) then
        print(PREFIX .. "：" .. (L["CorruptionLoot: enable feature first"]
            or "请先在设置中启用「自动全拾取」。"))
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
        return L["Corruption Loot"] or "自动全拾取"
    end,
    desc = function()
        return L["Corruption Loot Desc"]
            or "模式开启时自动拾取尸体上全部物品（含金币材料）；腐蚀装备由自动出售保留。"
    end,
    OnEnable = OnEnable,
    OnDisable = OnDisable,
    BuildOptions = function(section, C)
        C:AddDescription(
            section,
            L["Corruption Loot Help"]
                or "启用后用 /banbi ac 开关。开：打开尸体即全捡。建议关闭游戏自动拾取以免冲突。"
        )
        C:AddToggle(section, {
            label = L["Corruption farm mode"] or "全拾取模式",
            desc = L["Corruption farm mode desc"]
                or "与 /banbi ac 同步。开：自动拾取尸体全部物品。",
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
        C:AddToggle(section, {
            label = L["CorruptionLoot auto aoeloot"] or "登录开启范围拾取",
            desc = L["CorruptionLoot auto aoeloot desc"]
                or "功能启用后，登录/重载约 2 秒自动发送 .aoeloot on。",
            getFunc = function()
                return AutoAoeLootOn()
            end,
            setFunc = function(val)
                local cfg = Cfg()
                if cfg then
                    cfg.autoAoeLoot = val and true or false
                end
                if val then
                    ScheduleAoeLootOn(true)
                end
            end,
            disabled = function()
                return not addon:IsFeatureEnabled(KEY)
            end,
        })
        C:AddToggle(section, {
            label = L["Chat feedback"] or "聊天栏反馈",
            desc = L["CorruptionLoot chat feedback desc"]
                or "拾取与模式开关时在聊天栏提示。",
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
