-- Personal bank deposit / withdraw by Shift + right-click on an item slot (manual; requires bank open).
-- Shift + right-click a bag slot: deposit every slot of that item from bags into the personal bank.
-- Shift + right-click a personal bank slot (main bank or bank bags): withdraw every slot of that item into bags.
-- Settings are per-character (char.bankTransfer): interval, chat feedback.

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
local match = string.match
local tonumber = tonumber
local tostring = tostring
local type = type
local tinsert = table.insert
local tremove = table.remove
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

local transferItemID -- item ID of the slot that started the current transfer (for chat feedback)

local function ItemLabel()
    if not transferItemID then
        return L["BankTransfer: unset item"] or "未设置物品"
    end
    local name = GetItemInfo(transferItemID)
    return name or tostring(transferItemID)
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

local function StartTransfer(transferMode, itemID)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then
        return
    end
    if not active then
        Print(L["BankTransfer: module off"] or "请先启用「银行存取」功能。")
        return
    end
    if InCombatLockdown and InCombatLockdown() then
        Print(L["BankTransfer: stop combat"] or "战斗中，已停止银行存取。")
        return
    end
    if not IsBankFrameOpen() then
        Print(L["BankTransfer: need bank"] or "请先打开个人银行，再 Shift+右击物品存取。")
        return
    end

    local itemSet = { [itemID] = true }

    StopTransfer(true)
    mode = transferMode
    transferItemID = itemID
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

function addon.StartBankDeposit(itemID)
    StartTransfer("deposit", itemID)
end

function addon.StartBankWithdraw(itemID)
    StartTransfer("withdraw", itemID)
end

function addon.StopBankTransfer()
    StopTransfer(false)
end

-- ---------------------------------------------------------------------------
-- Shift + right-click on bag / personal bank item slots
--
-- The 3.3.5 templates (ContainerFrameItemButtonTemplate, BankItemButtonGenericTemplate)
-- use inline OnClick scripts that call the global handlers by name, e.g.
--   if ( IsModifiedClick() ) then ContainerFrameItemButton_OnModifiedClick(self, button)
--   else ContainerFrameItemButton_OnClick(self, button) end
-- Shift makes IsModifiedClick() true, so Shift + right-click reaches *ModifiedClick only.
--
-- IMPORTANT: wrap ONLY the *OnModifiedClick globals. Replacing *OnClick taints the
-- click execution path; many 3.3.5 clients then silently block UseContainerItem inside
-- the original handler, so plain right-click (potions, hearthstone, etc.) stops working
-- with no chat error. Slots created later still call these globals by name.
-- ---------------------------------------------------------------------------

local IsShiftKeyDown = IsShiftKeyDown
local IsControlKeyDown = IsControlKeyDown
local IsAltKeyDown = IsAltKeyDown

local function IsPlayerBagID(bag)
    return bag ~= nil and bag >= 0 and bag <= NUM_BAG_SLOTS
end

local function IsPersonalBankBagID(bag)
    if bag == nil then
        return false
    end
    if bag == BANK_CONTAINER then
        return true
    end
    return bag >= NUM_BAG_SLOTS + 1 and bag <= NUM_BAG_SLOTS + NUM_BANKBAGSLOTS
end

-- Returns bag, slot for an item slot button. bankMainTemplate = true when the click came
-- through BankItemButtonGenericTemplate (Blizzard main bank slots; parent may be BankFrame).
local function GetButtonBagSlot(button, bankMainTemplate)
    if not button or button.isBag then
        -- BankItemButtonBagTemplate bag icons (the bank bags themselves), not item slots.
        return nil, nil
    end
    local bag = tonumber(button.bagID)
    local slot = tonumber(button.slotID)
    if bag == nil then
        if bankMainTemplate then
            bag = BANK_CONTAINER
        else
            local parent = button.GetParent and button:GetParent()
            if parent and parent.GetID then
                bag = tonumber(parent:GetID())
            end
        end
    end
    if slot == nil and button.GetID then
        slot = tonumber(button:GetID())
    end
    return bag, slot
end

-- Returns true if the click was consumed (original handler must be skipped).
local function HandleShiftRightClick(button, mouseButton, bankMainTemplate)
    if not active then
        return false
    end
    if mouseButton ~= "RightButton" then
        return false
    end
    if not IsShiftKeyDown or not IsShiftKeyDown() then
        return false
    end
    if (IsControlKeyDown and IsControlKeyDown()) or (IsAltKeyDown and IsAltKeyDown()) then
        return false
    end

    local bag, slot = GetButtonBagSlot(button, bankMainTemplate)
    if not bag or not slot then
        return false
    end

    local transferMode
    if IsPersonalBankBagID(bag) then
        transferMode = "withdraw"
    elseif IsPlayerBagID(bag) then
        transferMode = "deposit"
    else
        -- Keyring or anything else: leave alone.
        return false
    end

    -- Personal bank closed (or only guild bank open): keep the original Shift+right-click.
    if not IsBankFrameOpen() then
        return false
    end

    local itemID = GetSlotItemID(bag, slot)
    if not itemID then
        return false
    end

    StartTransfer(transferMode, itemID)
    return true
end

local slotClickHooksInstalled = false

local function WrapGlobalClickHandler(name, bankMainTemplate)
    local orig = _G[name]
    if type(orig) ~= "function" then
        return false
    end
    _G[name] = function(self, button, ...)
        if HandleShiftRightClick(self, button, bankMainTemplate) then
            return
        end
        return orig(self, button, ...)
    end
    return true
end

local function InstallSlotClickHooks()
    if slotClickHooksInstalled then
        return
    end
    -- Do not wrap *OnClick — that breaks plain right-click UseContainerItem (see comment above).
    local a = WrapGlobalClickHandler("ContainerFrameItemButton_OnModifiedClick", false)
    local b = WrapGlobalClickHandler("BankFrameItemButtonGeneric_OnModifiedClick", true)
    slotClickHooksInstalled = a or b
end

-- ---------------------------------------------------------------------------
-- Remove the old bag toolbar bank button(s) and re-anchor the search box
-- ---------------------------------------------------------------------------

local function RetireToolbarButton(btn)
    if not btn then
        return
    end
    btn:Hide()
    if btn.ClearAllPoints then
        btn:ClearAllPoints()
    end
    btn:SetScript("OnClick", nil)
    btn:SetScript("OnEnter", nil)
    btn:SetScript("OnLeave", nil)
    if btn.EnableMouse then
        btn:EnableMouse(false)
    end
end

-- Leftmost *shown* toolbar button to the right of the search box (other Banbi / ElvUI buttons).
local function LeftmostRemainingToolbarButton(f)
    local candidates = {
        f.banbiChestButton,
        f.banbiSellZoneButton,
        f.vendorGraysButton,
        f.bagsButton,
    }
    for i = 1, #candidates do
        local btn = candidates[i]
        if btn and btn.IsShown and btn:IsShown() then
            return btn
        end
    end
    return nil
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

local function RemoveBankToolbarButtons()
    local B = GetBagsModule()
    local f = B and B.BagFrame
    if not f then
        return false
    end
    local retired = {}
    local function Retire(btn)
        if btn then
            retired[btn] = true
            RetireToolbarButton(btn)
        end
    end
    Retire(f.banbiBankTransferButton)
    Retire(f.banbiBankDepositButton)
    Retire(f.banbiBankWithdrawButton)
    Retire(_G.ElvUI_Banbi_BagBankTransferButton)
    Retire(_G.ElvUI_Banbi_BagBankDepositButton)
    Retire(_G.ElvUI_Banbi_BagBankWithdrawButton)
    f.banbiBankTransferButton = nil
    f.banbiBankDepositButton = nil
    f.banbiBankWithdrawButton = nil

    -- If the search box is anchored to a removed bank button, anchor it to what is left.
    if f.editBox and f.editBox.GetNumPoints and next(retired) then
        for i = 1, f.editBox:GetNumPoints() do
            local _, relativeTo = f.editBox:GetPoint(i)
            if relativeTo and retired[relativeTo] then
                UpdateSearchBox(f, LeftmostRemainingToolbarButton(f))
                break
            end
        end
    end
    return true
end

local function EnsureToolbarCleanup()
    if RemoveBankToolbarButtons() then
        return
    end
    if addon.core and addon.core.ScheduleTimer then
        addon.core:ScheduleTimer(RemoveBankToolbarButtons, 1)
        addon.core:ScheduleTimer(RemoveBankToolbarButtons, 3)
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

local function InstallBankHooks()
    if bankHooksInstalled then
        return
    end
    local B = GetBagsModule()
    if not B then
        return
    end
    -- Cover command/NPC paths that close the ElvUI bank without relying only on events.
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
        if event == "BANKFRAME_CLOSED" then
            OnBankClosed()
        end
    end)
    return eventFrame
end

local function OnEnable()
    active = true
    EnsureFrame()
    eventFrame:RegisterEvent("BANKFRAME_CLOSED")
    InstallBankHooks()
    InstallSlotClickHooks()
    EnsureToolbarCleanup()
    if addon.core and addon.core.ScheduleTimer then
        -- Bags module may initialize after us; retry cleanup.
        addon.core:ScheduleTimer(function()
            if active then
                InstallBankHooks()
                RemoveBankToolbarButtons()
            end
        end, 1)
    end
end

local function OnDisable()
    active = false
    StopTransfer(true)
    -- Slot click wrappers stay installed but pass through while active == false.
    if eventFrame then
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
            or "打开个人银行后，按住 Shift 右击背包物品：把背包中该物品全部存入个人银行；按住 Shift 右击银行（含银行背包）物品：把银行中该物品全部取出到背包。不自动执行。"
    end,
    OnEnable = OnEnable,
    OnDisable = OnDisable,
    BuildOptions = function(section, C)
        C:AddDescription(section, L["Bank Transfer: header"] or "|cff1784d1银行存取（按角色）|r")
        C:AddDescription(section, L["Bank Transfer: usage"]
            or "打开个人银行后：按住 Shift 右击背包里的物品 = 批量存入该物品；按住 Shift 右击银行或银行背包里的物品 = 批量取出该物品。无需填写物品 ID。")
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
