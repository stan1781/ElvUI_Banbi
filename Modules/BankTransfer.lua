-- Multi-item personal bank deposit / withdraw (manual; requires bank open).
-- Settings are per-character (char.bankTransfer).

local addon = ElvUI_Banbi
local L = addon.L

local KEY = "bankTransfer"
local LOCK_RETRY_MAX = 25
local DEFAULT_INTERVAL = 0.2

local CreateFrame = CreateFrame
local ClearCursor = ClearCursor
local CursorHasItem = CursorHasItem
local GetContainerItemID = GetContainerItemID
local GetContainerItemInfo = GetContainerItemInfo
local GetContainerItemLink = GetContainerItemLink
local GetContainerNumFreeSlots = GetContainerNumFreeSlots
local GetContainerNumSlots = GetContainerNumSlots
local GetCursorInfo = GetCursorInfo
local GetItemInfo = GetItemInfo
local InCombatLockdown = InCombatLockdown
local UseContainerItem = UseContainerItem
local format = string.format
local gmatch = string.gmatch
local gsub = string.gsub
local match = string.match
local tonumber = tonumber
local tostring = tostring
local type = type
local unpack = unpack
local tinsert = table.insert
local tremove = table.remove
local tconcat = table.concat
local tsort = table.sort
local pairs = pairs
local next = next

local BANK_CONTAINER = BANK_CONTAINER or -1
local NUM_BAG_SLOTS = NUM_BAG_SLOTS or 4
local NUM_BANKBAGSLOTS = NUM_BANKBAGSLOTS or 7

local active = false
local eventFrame
local ticker
local queue = {}
local mode -- "deposit" | "withdraw"
local movedCount = 0
local warnedCursor = false
local bagButtonsAttached = false

local function Print(msg)
    print("|cff1784d1Banbi|r " .. tostring(msg))
end

local function Cfg()
    if not addon.db or not addon.db.char then
        return nil
    end
    local cfg = addon.db.char.bankTransfer
    if type(cfg) ~= "table" then
        cfg = {}
        addon.db.char.bankTransfer = cfg
    end
    return cfg
end

local function ChatEnabled()
    local cfg = Cfg()
    return not cfg or cfg.chatFeedback ~= false
end

local function TransferInterval()
    local cfg = Cfg()
    local v = cfg and tonumber(cfg.interval)
    if v and v > 0 then
        return v
    end
    return DEFAULT_INTERVAL
end

local function ParseItemID(text)
    if not text or text == "" then
        return nil
    end
    local id = match(text, "|Hitem:(%d+)") or match(text, "item:(%d+)")
    if not id then
        id = match(text, "^%s*(%d+)%s*$")
    end
    return tonumber(id)
end

local function ParseItemIDsText(text)
    local list = {}
    text = tostring(text or "")
    for id in gmatch(text, "|Hitem:(%d+)") do
        id = tonumber(id)
        if id and id > 0 then
            list[id] = true
        end
    end
    -- Strip colorized item links, then collect bare numeric IDs.
    local plain = gsub(text, "|c%x+|H.-|h.-|h|r", " ")
    plain = gsub(plain, "|H.-|h.-|h", " ")
    plain = gsub(plain, "[,;%s]+", "\n")
    for line in gmatch(plain .. "\n", "(.-)\n") do
        local id = match(line, "^%s*(%d+)%s*$")
        id = tonumber(id)
        if id and id > 0 then
            list[id] = true
        end
    end
    return list
end

local function SortedItemIDs(itemSet)
    local ids = {}
    if type(itemSet) == "table" then
        for id in pairs(itemSet) do
            if tonumber(id) and tonumber(id) > 0 then
                tinsert(ids, tonumber(id))
            end
        end
    end
    tsort(ids)
    return ids
end

local function FormatItemIDsText(itemSet)
    return tconcat(SortedItemIDs(itemSet), "\n")
end

local function EnsureItemIDs()
    local cfg = Cfg()
    if not cfg then
        return {}
    end

    if type(cfg.itemIDsText) == "string" and cfg.itemIDsText ~= "" then
        cfg.itemIDs = ParseItemIDsText(cfg.itemIDsText)
        return cfg.itemIDs
    end

    -- Migrate legacy single itemID (ignore empty/0).
    local legacy = tonumber(cfg.itemID)
    if legacy and legacy > 0 then
        cfg.itemIDs = { [legacy] = true }
        cfg.itemIDsText = tostring(legacy)
        cfg.itemID = 0
        return cfg.itemIDs
    end

    if type(cfg.itemIDs) ~= "table" then
        cfg.itemIDs = {}
    end
    cfg.itemIDsText = cfg.itemIDsText or ""
    if cfg.itemIDsText == "" and next(cfg.itemIDs) then
        cfg.itemIDsText = FormatItemIDsText(cfg.itemIDs)
    elseif cfg.itemIDsText == "" then
        cfg.itemIDs = {}
    end
    return cfg.itemIDs
end

local function ConfiguredItemIDs()
    return EnsureItemIDs()
end

local function ItemLabel()
    local ids = SortedItemIDs(ConfiguredItemIDs())
    local n = #ids
    if n == 0 then
        return L["BankTransfer: unset item"] or "未设置物品"
    end
    if n > 3 then
        return format(L["BankTransfer: n items"] or "%d 种物品", n)
    end
    local names = {}
    for i = 1, n do
        local name = GetItemInfo(ids[i])
        tinsert(names, name or tostring(ids[i]))
    end
    return tconcat(names, "/")
end

local function GetSlotItemID(bag, slot)
    if GetContainerItemID then
        local id = GetContainerItemID(bag, slot)
        if id then
            return tonumber(id)
        end
    end
    return ParseItemID(GetContainerItemLink(bag, slot))
end

local function GetBagsModule()
    local E = addon:GetE()
    if not E or not E.GetModule then
        return nil
    end
    return E:GetModule("Bags", true)
end

-- ElvUI replaces Blizzard BankFrame (UnregisterAllEvents + own ElvUI_BankContainerFrame).
-- Command/NPC open both end up showing Bags.BankFrame; Blizzard BankFrame stays hidden.
local function IsBankFrameOpen()
    local B = GetBagsModule()
    if B and B.BankFrame and B.BankFrame.IsShown and B.BankFrame:IsShown() then
        return true
    end
    local elvBank = _G.ElvUI_BankContainerFrame
    if elvBank and elvBank.IsShown and elvBank:IsShown() then
        return true
    end
    if BankFrame and BankFrame.IsShown and BankFrame:IsShown() then
        return true
    end
    return false
end

local function CursorIsBusy()
    if CursorHasItem and CursorHasItem() then
        return true
    end
    if GetCursorInfo and GetCursorInfo() then
        return true
    end
    return false
end

local function ClearCursorSafe()
    if CursorIsBusy() then
        ClearCursor()
    end
end

local function WarnCursor()
    if warnedCursor or not ChatEnabled() then
        return
    end
    warnedCursor = true
    Print(L["BankTransfer: cursor busy"] or "鼠标上已有物品，已跳过本次转移。")
end

local function ClearQueue()
    for i = #queue, 1, -1 do
        queue[i] = nil
    end
end

local function StopTicker()
    if ticker then
        ticker:Hide()
    end
end

local function CountFreeBagSlots()
    local free = 0
    for bag = 0, NUM_BAG_SLOTS do
        free = free + (GetContainerNumFreeSlots(bag) or 0)
    end
    return free
end

local function CountFreeBankSlots()
    local free = GetContainerNumFreeSlots(BANK_CONTAINER) or 0
    local first = NUM_BAG_SLOTS + 1
    local last = NUM_BAG_SLOTS + NUM_BANKBAGSLOTS
    for bag = first, last do
        free = free + (GetContainerNumFreeSlots(bag) or 0)
    end
    return free
end

local function ForEachBagSlot(callback)
    for bag = 0, NUM_BAG_SLOTS do
        local n = GetContainerNumSlots(bag) or 0
        for slot = 1, n do
            if callback(bag, slot) == false then
                return
            end
        end
    end
end

local function ForEachBankSlot(callback)
    local n = GetContainerNumSlots(BANK_CONTAINER) or 0
    for slot = 1, n do
        if callback(BANK_CONTAINER, slot) == false then
            return
        end
    end
    local first = NUM_BAG_SLOTS + 1
    local last = NUM_BAG_SLOTS + NUM_BANKBAGSLOTS
    for bag = first, last do
        n = GetContainerNumSlots(bag) or 0
        for slot = 1, n do
            if callback(bag, slot) == false then
                return
            end
        end
    end
end

local function BuildQueue(transferMode, itemSet)
    ClearQueue()
    local walker = transferMode == "withdraw" and ForEachBankSlot or ForEachBagSlot
    walker(function(bag, slot)
        local id = GetSlotItemID(bag, slot)
        if not id or not itemSet[id] then
            return
        end
        local texture, _, locked = GetContainerItemInfo(bag, slot)
        if not texture or locked then
            return
        end
        tinsert(queue, {
            bag = bag,
            slot = slot,
            id = id,
            lockRetries = 0,
        })
    end)
end

local function FinishTransfer(reason)
    StopTicker()
    ClearQueue()
    if ChatEnabled() then
        if reason == "full" then
            if mode == "deposit" then
                Print(L["BankTransfer: bank full"] or "银行已满，已停止存入。")
            else
                Print(L["BankTransfer: bags full"] or "背包已满，已停止取出。")
            end
        elseif reason == "closed" then
            Print(L["BankTransfer: bank closed"] or "银行已关闭，已停止存取。")
        elseif reason == "combat" then
            Print(L["BankTransfer: stop combat"] or "战斗中，已停止银行存取。")
        elseif movedCount > 0 then
            Print(format(
                L["BankTransfer: done"] or "银行存取完成（已处理 %d 格）。",
                movedCount
            ))
        else
            Print(L["BankTransfer: nothing"] or "没有可存取的目标物品。")
        end
    end
    mode = nil
    movedCount = 0
end

local ProcessQueueHead

local function EnsureTicker()
    if ticker then
        return ticker
    end
    ticker = CreateFrame("Frame", "ElvUI_Banbi_BankTransferTicker")
    ticker:Hide()
    ticker.elapsed = 0
    ticker:SetScript("OnUpdate", function(self, elapsed)
        self.elapsed = self.elapsed + elapsed
        if self.elapsed < TransferInterval() then
            return
        end
        self.elapsed = 0
        ProcessQueueHead()
    end)
    return ticker
end

local function StartTicker(immediate)
    EnsureTicker()
    ticker.elapsed = immediate and TransferInterval() or 0
    ticker:Show()
end

ProcessQueueHead = function()
    if not active then
        FinishTransfer(nil)
        return
    end
    if InCombatLockdown and InCombatLockdown() then
        FinishTransfer("combat")
        return
    end
    if not IsBankFrameOpen() then
        FinishTransfer("closed")
        return
    end

    if mode == "deposit" then
        if CountFreeBankSlots() <= 0 then
            FinishTransfer("full")
            return
        end
    else
        if CountFreeBagSlots() <= 0 then
            FinishTransfer("full")
            return
        end
    end

    if CursorIsBusy() then
        WarnCursor()
        ClearCursorSafe()
        return
    end

    while #queue > 0 do
        local entry = tremove(queue, 1)
        local id = GetSlotItemID(entry.bag, entry.slot)
        if id and id == entry.id then
            local texture, _, locked = GetContainerItemInfo(entry.bag, entry.slot)
            if not texture then
                -- gone
            elseif locked then
                entry.lockRetries = (entry.lockRetries or 0) + 1
                if entry.lockRetries <= LOCK_RETRY_MAX then
                    tinsert(queue, entry)
                end
                return
            else
                UseContainerItem(entry.bag, entry.slot)
                movedCount = movedCount + 1
                if #queue > 0 then
                    return
                end
            end
        end
    end

    FinishTransfer(nil)
end

local function StopTransfer(silent)
    StopTicker()
    ClearQueue()
    mode = nil
    movedCount = 0
    if not silent and ChatEnabled() then
        Print(L["BankTransfer: stopped"] or "已停止银行存取。")
    end
end

local function StartTransfer(transferMode)
    if not active then
        Print(L["BankTransfer: module off"] or "请先启用「银行存取」功能。")
        return
    end
    if InCombatLockdown and InCombatLockdown() then
        Print(L["BankTransfer: stop combat"] or "战斗中，已停止银行存取。")
        return
    end
    if not IsBankFrameOpen() then
        Print(L["BankTransfer: need bank"] or "请先打开个人银行，再点存入/取出。")
        return
    end

    local itemSet = ConfiguredItemIDs()
    if not next(itemSet) then
        Print(L["BankTransfer: no item"] or "请先在设置中填写要存取的物品 ID（或粘贴物品链接）。")
        return
    end

    StopTransfer(true)
    mode = transferMode
    movedCount = 0
    warnedCursor = false
    BuildQueue(transferMode, itemSet)

    if #queue == 0 then
        FinishTransfer(nil)
        return
    end

    if ChatEnabled() then
        local action = transferMode == "deposit"
            and (L["BankTransfer: deposit verb"] or "存入")
            or (L["BankTransfer: withdraw verb"] or "取出")
        Print(format(
            L["BankTransfer: starting"] or "开始%s %s（%d 格）…",
            action,
            ItemLabel(),
            #queue
        ))
    end

    StartTicker(true)
end

function addon.StartBankDeposit()
    StartTransfer("deposit")
end

function addon.StartBankWithdraw()
    StartTransfer("withdraw")
end

function addon.StopBankTransfer()
    StopTransfer(false)
end

-- ---------------------------------------------------------------------------
-- ElvUI bag toolbar buttons
-- ---------------------------------------------------------------------------

local function BagTooltipShow(self)
    local B = GetBagsModule()
    if B and B.Tooltip_Show then
        B.Tooltip_Show(self)
        return
    end
    GameTooltip:SetOwner(self, "ANCHOR_LEFT", 0, 4)
    GameTooltip:ClearLines()
    if self.ttText then
        GameTooltip:AddLine(self.ttText)
    end
    if self.ttText2 then
        GameTooltip:AddLine(self.ttText2, 1, 1, 1, true)
    end
    GameTooltip:Show()
end

local function StyleElvBagButton(btn, texture)
    local E = addon:GetE()
    local border = (E and E.Border) or 1
    local coords = (E and E.TexCoords) or { 0.08, 0.92, 0.08, 0.92 }
    btn:Size(16 + border)
    if btn.SetTemplate then
        btn:SetTemplate()
    end
    btn:SetNormalTexture(texture)
    local nt = btn:GetNormalTexture()
    if nt then
        nt:SetTexCoord(unpack(coords))
        if nt.SetInside then
            nt:SetInside()
        end
    end
    btn:SetPushedTexture(texture)
    local pt = btn:GetPushedTexture()
    if pt then
        pt:SetTexCoord(unpack(coords))
        if pt.SetInside then
            pt:SetInside()
        end
    end
    if btn.StyleButton then
        btn:StyleButton(nil, true)
    end
end

local function RefreshBagButtonTooltips()
    local B = GetBagsModule()
    local f = B and B.BagFrame
    if not f then
        return
    end
    local label = ItemLabel()
    local btn = f.banbiBankTransferButton
    if btn then
        btn.ttText = L["Bag button: bank transfer"] or "银行存取"
        btn.ttText2 = format(
            L["Bag button: bank transfer tip"]
                or "左键：将背包中的「%s」全部存入个人银行。右键：将银行中的「%s」全部取出到背包。需先打开银行。",
            label,
            label
        )
    end
end

local function LeftmostBanbiAnchor(f)
    -- Prefer AutoVendor buttons so bank buttons sit further left.
    return f.banbiChestButton or f.banbiSellZoneButton or f.vendorGraysButton or f.bagsButton
end

local function UpdateSearchBox(f, leftmost)
    local E = addon:GetE()
    if not E or not f or not leftmost or not f.editBox or not f.editBox.ClearAllPoints then
        return
    end
    f.editBox:ClearAllPoints()
    f.editBox:Point("BOTTOMLEFT", f.holderFrame, "TOPLEFT", (E.Border * 2) + 18, E.Border * 2 + 2)
    f.editBox:Point("RIGHT", leftmost, "LEFT", -5, 0)
    if f.editBox.backdrop then
        f.editBox.backdrop:ClearAllPoints()
        f.editBox.backdrop:Point("TOPLEFT", f.editBox, "TOPLEFT", -20, 2)
        f.editBox.backdrop:Point("BOTTOMRIGHT", f.editBox, "BOTTOMRIGHT", 0, -2)
    end
end

local function RetireLegacyBankButtons(f)
    -- Older builds used separate deposit + withdraw buttons.
    if f.banbiBankWithdrawButton then
        f.banbiBankWithdrawButton:Hide()
        f.banbiBankWithdrawButton:ClearAllPoints()
        f.banbiBankWithdrawButton = nil
    end
    if f.banbiBankDepositButton then
        if not f.banbiBankTransferButton then
            f.banbiBankTransferButton = f.banbiBankDepositButton
        else
            f.banbiBankDepositButton:Hide()
            f.banbiBankDepositButton:ClearAllPoints()
        end
        f.banbiBankDepositButton = nil
    end
end

local function BindBankTransferButton(btn)
    StyleElvBagButton(btn, "Interface\\Icons\\INV_Misc_Bag_10")
    btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    btn:SetScript("OnEnter", function(self)
        RefreshBagButtonTooltips()
        BagTooltipShow(self)
    end)
    btn:SetScript("OnLeave", GameTooltip_Hide)
    btn:SetScript("OnClick", function(_, button)
        if button == "RightButton" then
            StartTransfer("withdraw")
        else
            StartTransfer("deposit")
        end
    end)
end

local function AttachBagButtons()
    local E = addon:GetE()
    local B = GetBagsModule()
    if not E or not B or not B.BagFrame or not B.BagFrame.holderFrame then
        return false
    end
    local f = B.BagFrame
    local anchor = LeftmostBanbiAnchor(f)
    if not anchor then
        return false
    end

    RetireLegacyBankButtons(f)

    if f.banbiBankTransferButton then
        BindBankTransferButton(f.banbiBankTransferButton)
        f.banbiBankTransferButton:ClearAllPoints()
        f.banbiBankTransferButton:Point("RIGHT", LeftmostBanbiAnchor(f), "LEFT", -5, 0)
        UpdateSearchBox(f, f.banbiBankTransferButton)
        RefreshBagButtonTooltips()
        f.banbiBankTransferButton:Show()
        bagButtonsAttached = true
        return true
    end

    -- Order (right → left): … / AutoVendor buttons / bank transfer / search
    local transferBtn = CreateFrame("Button", "ElvUI_Banbi_BagBankTransferButton", f.holderFrame)
    BindBankTransferButton(transferBtn)
    transferBtn:Point("RIGHT", anchor, "LEFT", -5, 0)
    f.banbiBankTransferButton = transferBtn

    UpdateSearchBox(f, transferBtn)
    RefreshBagButtonTooltips()
    bagButtonsAttached = true
    return true
end

local function HideBagButtons()
    local B = GetBagsModule()
    local f = B and B.BagFrame
    if not f then
        return
    end
    if f.banbiBankTransferButton then
        f.banbiBankTransferButton:Hide()
    end
    if f.banbiBankDepositButton then
        f.banbiBankDepositButton:Hide()
    end
    if f.banbiBankWithdrawButton then
        f.banbiBankWithdrawButton:Hide()
    end
end

local function EnsureBagButtons()
    if AttachBagButtons() then
        return
    end
    if addon.core and addon.core.ScheduleTimer then
        addon.core:ScheduleTimer(function()
            if active then
                AttachBagButtons()
            end
        end, 1)
        addon.core:ScheduleTimer(function()
            if active then
                AttachBagButtons()
            end
        end, 3)
    end
end

local function OnBankClosed()
    if ticker and ticker:IsShown() then
        FinishTransfer("closed")
    else
        StopTransfer(true)
    end
end

local bankHooksInstalled = false

local function OnBankOpened()
    AttachBagButtons()
    RefreshBagButtonTooltips()
end

local function InstallBankHooks()
    if bankHooksInstalled then
        return
    end
    local B = GetBagsModule()
    if not B then
        return
    end
    -- Cover command/NPC paths that show ElvUI bank without relying only on events.
    if B.OpenBank then
        hooksecurefunc(B, "OpenBank", function()
            if active then
                OnBankOpened()
            end
        end)
    end
    if B.CloseBank then
        hooksecurefunc(B, "CloseBank", function()
            if active then
                OnBankClosed()
            end
        end)
    end
    bankHooksInstalled = true
end

local function EnsureFrame()
    if eventFrame then
        return eventFrame
    end
    eventFrame = CreateFrame("Frame", "ElvUI_Banbi_BankTransfer")
    eventFrame:SetScript("OnEvent", function(_, event)
        if event == "BANKFRAME_OPENED" then
            OnBankOpened()
        elseif event == "BANKFRAME_CLOSED" then
            OnBankClosed()
        end
    end)
    return eventFrame
end

local function OnEnable()
    active = true
    EnsureFrame()
    eventFrame:RegisterEvent("BANKFRAME_OPENED")
    eventFrame:RegisterEvent("BANKFRAME_CLOSED")
    InstallBankHooks()
    EnsureBagButtons()
    if addon.core and addon.core.ScheduleTimer then
        -- Bags module may initialize after us; retry hook + button attach.
        addon.core:ScheduleTimer(function()
            if active then
                InstallBankHooks()
                AttachBagButtons()
            end
        end, 1)
    end
end

local function OnDisable()
    active = false
    StopTransfer(true)
    HideBagButtons()
    if eventFrame then
        eventFrame:UnregisterEvent("BANKFRAME_OPENED")
        eventFrame:UnregisterEvent("BANKFRAME_CLOSED")
    end
end

addon:RegisterFeature(KEY, {
    category = "vendor",
    default = true,
    label = function()
        return L["Bank Transfer"] or "银行存取"
    end,
    desc = function()
        return L["Bank Transfer Desc"]
            or "打开个人银行后，一键将配置的物品全部存入或取出。支持多个 ID。不自动执行。"
    end,
    OnEnable = OnEnable,
    OnDisable = OnDisable,
    BuildOptions = function(section, C)
        C:AddDescription(section, L["Bank Transfer: header"] or "|cff1784d1银行存取（按角色）|r")
        C:AddEditBox(section, {
            label = L["Bank item ID"] or "存取物品 ID",
            desc = L["Bank item ID desc"]
                or "可填多个：每行一个，或用逗号/空格分隔；也可粘贴物品链接。清空则不处理任何物品。",
            multiline = 4,
            getFunc = function()
                EnsureItemIDs()
                local cfg = Cfg()
                return (cfg and cfg.itemIDsText) or ""
            end,
            setFunc = function(val)
                local cfg = Cfg()
                if not cfg then
                    return
                end
                cfg.itemIDsText = tostring(val or "")
                cfg.itemIDs = ParseItemIDsText(cfg.itemIDsText)
                cfg.itemID = 0
                RefreshBagButtonTooltips()
            end,
        })
        C:AddSlider(section, {
            label = L["Bank transfer interval"] or "存取间隔",
            desc = L["Bank transfer interval desc"] or "每格转移之间的间隔（秒）。",
            min = 0.1,
            max = 1.0,
            step = 0.05,
            getFunc = function()
                return TransferInterval()
            end,
            setFunc = function(val)
                local cfg = Cfg()
                if cfg then
                    cfg.interval = val
                end
            end,
        })
        C:AddToggle(section, {
            label = L["Bank chat feedback"] or "银行存取聊天反馈",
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
