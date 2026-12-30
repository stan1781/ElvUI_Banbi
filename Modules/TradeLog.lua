-- ElvUI_Banbi — Trade history (inspired by TheBurningTrade trade log; Banbi rewrite).
-- Records trades across characters in global DB. Open with /banbi trade or options button.

local ADDON_NAME, addon = ...
local L = addon.L

local KEY = "tradeLog"
local MAX_RECORDS_DEFAULT = 500
local LIST_ROWS = 12
local ROW_HEIGHT = 20

local active = false
local eventFrame
local listFrame
local detailFrame
local currentTrade
local filterChar = "ALL" -- ALL | charKey
local filterChosen = false
local onlyComplete = false
local scrollOffset = 0

-- List-only width; the window grows to the right by DETAIL_WIDTH while a detail is open.
local LIST_WIDTH = 540
local DETAIL_WIDTH = 470
local detailTradeId = nil

local RESULT_SHORT = {
    complete = "成功",
    cancelled = "取消",
    error = "失败",
}

local RESULT_TEXT = {
    complete = "交易成功",
    cancelled = "交易取消",
    error = "交易失败",
}

local CANCEL_REASON = {
    self = "你取消了交易",
    other = "对方取消了交易",
    toofar = "双方距离过远",
    selfrunaway = "你超出了距离",
    selfhideui = "你隐藏了界面,交易窗口关闭",
    unknown = "未知原因",
}

local function Print(msg)
    local prefix = "|cff1784d1ElvUI|r|cffe5e3e3 Banbi|r|cff1784d1:|r"
    local chatFrame = DEFAULT_CHAT_FRAME or ChatFrame1
    chatFrame:AddMessage(prefix .. " " .. tostring(msg))
end

local function EnsureDB()
    if not addon.db or not addon.db.global then
        return {
            records = {},
            nextId = 1,
            maxRecords = MAX_RECORDS_DEFAULT,
            chatFeedback = true,
        }
    end
    local g = addon.db.global
    if type(g.tradeLog) ~= "table" then
        g.tradeLog = {}
    end
    local db = g.tradeLog
    if type(db.records) ~= "table" then
        db.records = {}
    end
    if type(db.nextId) ~= "number" then
        local maxId = 0
        for i = 1, #db.records do
            local id = db.records[i] and db.records[i].id
            if type(id) == "number" and id > maxId then
                maxId = id
            end
        end
        db.nextId = maxId + 1
    end
    if type(db.maxRecords) ~= "number" or db.maxRecords < 50 then
        db.maxRecords = MAX_RECORDS_DEFAULT
    end
    if db.chatFeedback == nil then
        db.chatFeedback = true
    end
    return db
end

local function CharKey(player, realm)
    player = player or UnitName("player") or "?"
    realm = realm or (GetRealmName and GetRealmName()) or (GetCVar and GetCVar("realmName")) or "?"
    return player .. "-" .. realm
end

local function TradeUnitName(unit)
    local name, server = UnitName(unit)
    if not name then
        return nil
    end
    if server and server ~= "" then
        return name .. "-" .. server
    end
    return name
end

local function FormatMoney(copper)
    copper = tonumber(copper) or 0
    if copper <= 0 then
        return ""
    end
    local g = math.floor(copper / 10000)
    local s = math.floor((copper % 10000) / 100)
    local c = copper % 100
    local parts = {}
    if g > 0 then
        parts[#parts + 1] = g .. "|cffffd700金|r"
    end
    if s > 0 then
        parts[#parts + 1] = s .. "|cffc7c7cf银|r"
    end
    if c > 0 or #parts == 0 then
        parts[#parts + 1] = c .. "|cffeda55f铜|r"
    end
    return table.concat(parts, " ")
end

local function TrimRecords(db)
    local maxN = db.maxRecords or MAX_RECORDS_DEFAULT
    local records = db.records
    while #records > maxN do
        table.remove(records, 1)
    end
end

local function CreateNewTrade()
    return {
        id = nil,
        when = nil,
        where = nil,
        who = nil,
        player = UnitName("player"),
        realm = (GetRealmName and GetRealmName()) or (GetCVar and GetCVar("realmName")) or "?",
        charKey = CharKey(),
        playerMoney = 0,
        targetMoney = 0,
        playerItems = {},
        targetItems = {},
        events = {},
        toofar = nil,
        result = nil,
        reason = nil,
    }
end

local function Curr()
    if not currentTrade then
        currentTrade = CreateNewTrade()
    end
    return currentTrade
end

local tradeWindowOpen = false

local function TradeWindowVisible()
    return tradeWindowOpen and TradeFrame and TradeFrame:IsShown()
end

local function UpdateItemInfo(id, unit, items, keepMissing)
    local infoFunc = _G["GetTrade" .. unit .. "ItemInfo"]
    local linkFunc = _G["GetTrade" .. unit .. "ItemLink"]
    if not infoFunc or not linkFunc then
        return
    end

    local name, texture, numItems, quality, isUsable, enchantment
    if unit == "Target" then
        name, texture, numItems, quality, isUsable, enchantment = infoFunc(id)
    else
        name, texture, numItems, quality, enchantment = infoFunc(id)
    end

    if not name then
        if not keepMissing then
            items[id] = nil
        end
        return
    end

    items[id] = {
        name = name,
        texture = texture,
        numItems = numItems,
        isUsable = isUsable,
        enchantment = enchantment,
        itemLink = linkFunc(id),
    }
    local trade = Curr()
    local held
    if unit == "Target" then
        held = trade.heldTargetItems
    else
        held = trade.heldPlayerItems
    end
    if type(held) ~= "table" then
        held = {}
        if unit == "Target" then
            trade.heldTargetItems = held
        else
            trade.heldPlayerItems = held
        end
    end
    held[id] = {
        name = name,
        texture = texture,
        numItems = numItems,
        isUsable = isUsable,
        enchantment = enchantment,
        itemLink = linkFunc(id),
    }
end

local function UpdateMoney(keepIfCleared)
    local t = Curr()
    local playerMoney = GetPlayerTradeMoney() or 0
    local targetMoney = GetTargetTradeMoney() or 0
    if keepIfCleared and playerMoney == 0 and targetMoney == 0 and ((t.playerMoney or 0) > 0 or (t.targetMoney or 0) > 0) then
        return
    end
    t.playerMoney = playerMoney
    t.targetMoney = targetMoney
    if playerMoney > 0 then
        t.heldPlayerMoney = playerMoney
    end
    if targetMoney > 0 then
        t.heldTargetMoney = targetMoney
    end
end

local function SnapshotTradeContents(allowClear)
    local t = Curr()
    local keepMissing = not allowClear
    for i = 1, 7 do
        UpdateItemInfo(i, "Player", t.playerItems, keepMissing)
        UpdateItemInfo(i, "Target", t.targetItems, keepMissing)
    end
    UpdateMoney(keepMissing)
end

local function AcceptUpdateWouldWipe()
    local any = false
    for i = 1, 7 do
        local playerName = GetTradePlayerItemInfo(i)
        local targetName = GetTradeTargetItemInfo(i)
        if playerName or targetName then
            any = true
            break
        end
    end
    local money = (GetPlayerTradeMoney() or 0) + (GetTargetTradeMoney() or 0)
    return (not any) and money == 0
end

local function AnalyseCancelReason()
    local reason = "unknown"
    local e = Curr().events
    if type(e) ~= "table" then
        return reason
    end
    local n = #e
    if n >= 3 and e[n] == "TRADE_REQUEST_CANCEL" and e[n - 1] == "TRADE_CLOSED" and e[n - 2] == "TRADE_CLOSED" then
        reason = "self"
    elseif n >= 3 and e[n] == "TRADE_REQUEST_CANCEL" and e[n - 1] == "TRADE_CLOSED" and e[n - 2] == "TRADE_SHOW" then
        reason = "selfrunaway"
    elseif n >= 3 and e[n] == "TRADE_CLOSED" and e[n - 1] == "TRADE_CLOSED" and e[n - 2] == "TRADE_REQUEST_CANCEL" then
        if Curr().toofar == "yes" then
            reason = "toofar"
        elseif Curr().toofar == "no" then
            reason = "other"
        else
            reason = "unknown"
        end
    elseif n >= 3 and e[n] == "TRADE_REQUEST_CANCEL" and e[n - 1] == "TRADE_SHOW" and e[n - 2] == "TRADE_CLOSED" then
        reason = "selfhideui"
    end
    Curr().events = nil
    return reason
end

local function ChatFeedbackEnabled()
    local db = EnsureDB()
    return db.chatFeedback ~= false
end

local function OutputChat(trade)
    if not ChatFeedbackEnabled() then
        return
    end
    if not trade.who then
        if trade.reason == "selfhideui" then
            Print((L["Trade failed: %r"] or "交易失败: %r"):gsub("%%r", CANCEL_REASON[trade.reason] or trade.reason or "?"))
        end
        return
    end

    local whoLink = "|Hplayer:" .. trade.who .. "|h" .. trade.who .. "|h"
    if trade.result == "complete" then
        local hasSend, hasRecv = false, false
        local strSend, strRecv = "", ""

        if (trade.playerMoney or 0) > 0 then
            hasSend = true
            strSend = FormatMoney(trade.playerMoney)
        end
        for i = 1, 6 do
            local it = trade.playerItems and trade.playerItems[i]
            if it then
                if hasSend then
                    strSend = strSend .. ", "
                end
                hasSend = true
                strSend = strSend .. (it.itemLink or it.name or "?")
                if (it.numItems or 1) > 1 then
                    strSend = strSend .. "x" .. it.numItems
                end
            end
        end
        local enTarget = trade.targetItems and trade.targetItems[7] and trade.targetItems[7].enchantment
        if enTarget then
            if hasSend then
                strSend = strSend .. ", "
            end
            hasSend = true
            strSend = strSend .. (L["Enchant"] or "附魔") .. ":" .. enTarget
        end

        if (trade.targetMoney or 0) > 0 then
            hasRecv = true
            strRecv = FormatMoney(trade.targetMoney)
        end
        for i = 1, 6 do
            local it = trade.targetItems and trade.targetItems[i]
            if it then
                if hasRecv then
                    strRecv = strRecv .. ", "
                end
                hasRecv = true
                strRecv = strRecv .. (it.itemLink or it.name or "?")
                if (it.numItems or 1) > 1 then
                    strRecv = strRecv .. "x" .. it.numItems
                end
            end
        end
        local enPlayer = trade.playerItems and trade.playerItems[7] and trade.playerItems[7].enchantment
        if enPlayer then
            if hasRecv then
                strRecv = strRecv .. ", "
            end
            hasRecv = true
            strRecv = strRecv .. (L["Enchant"] or "附魔") .. ":" .. enPlayer
        end

        if not hasSend and not hasRecv then
            Print((L["Trade with [%t] succeeded, nothing exchanged."] or "与[%t]交易成功, 但是没有做任何交换。"):gsub("%%t", whoLink))
        else
            Print((L["Trade with [%t] succeeded."] or "与[%t]交易成功。"):gsub("%%t", whoLink))
            if hasSend then
                (DEFAULT_CHAT_FRAME or ChatFrame1):AddMessage("|cffffcccc(" .. (L["Gave"] or "交出") .. ") " .. strSend)
            end
            if hasRecv then
                (DEFAULT_CHAT_FRAME or ChatFrame1):AddMessage("|cffccffcc(" .. (L["Received"] or "收到") .. ") " .. strRecv)
            end
        end
    elseif trade.result == "cancelled" then
        local msg = (L["Trade with [%t] cancelled: %r."] or "与[%t]交易取消: %r。")
            :gsub("%%t", whoLink)
            :gsub("%%r", CANCEL_REASON[trade.reason] or trade.reason or "?")
        Print(msg)
    else
        local msg = (L["Trade with [%t] failed: %r."] or "与[%t]交易失败: %r。")
            :gsub("%%t", whoLink)
            :gsub("%%r", tostring(trade.reason or "?"))
        Print(msg)
    end
end

local function LogTradeAndReset()
    local trade = Curr()
    trade.when = date("%Y-%m-%d %H:%M:%S")
    trade.where = GetRealZoneText and GetRealZoneText() or ""
    trade.player = trade.player or UnitName("player")
    trade.realm = trade.realm or (GetRealmName and GetRealmName()) or "?"
    trade.charKey = CharKey(trade.player, trade.realm)

    if trade.result == "cancelled" then
        trade.reason = AnalyseCancelReason()
    end

    SnapshotTradeContents(false)

    if trade.result == "complete" then
        local function RestoreHeld(current, held)
            if type(held) ~= "table" then
                return current
            end
            if type(current) ~= "table" then
                current = {}
            end
            for id, it in pairs(held) do
                if not current[id] then
                    current[id] = it
                end
            end
            return current
        end
        trade.playerItems = RestoreHeld(trade.playerItems, trade.heldPlayerItems)
        trade.targetItems = RestoreHeld(trade.targetItems, trade.heldTargetItems)
        if (trade.playerMoney or 0) == 0 and (trade.heldPlayerMoney or 0) > 0 then
            trade.playerMoney = trade.heldPlayerMoney
        end
        if (trade.targetMoney or 0) == 0 and (trade.heldTargetMoney or 0) > 0 then
            trade.targetMoney = trade.heldTargetMoney
        end
    end
    trade.heldPlayerItems = nil
    trade.heldTargetItems = nil
    trade.heldPlayerMoney = nil
    trade.heldTargetMoney = nil

    if trade.who then
        local db = EnsureDB()
        trade.id = db.nextId or 1
        db.nextId = trade.id + 1
        trade.events = nil
        trade.toofar = nil
        table.insert(db.records, trade)
        TrimRecords(db)
        if listFrame and listFrame:IsShown() then
            addon.TradeLog_RefreshList()
        end
    end

    OutputChat(trade)
    currentTrade = nil
end

local function OnEvent(_, event, arg1)
    if not active then
        return
    end

    if event == "UI_ERROR_MESSAGE" then
        if arg1 == ERR_TRADE_BAG_FULL
            or arg1 == ERR_TRADE_MAX_COUNT_EXCEEDED
            or arg1 == ERR_TRADE_TARGET_BAG_FULL
            or arg1 == ERR_TRADE_TARGET_MAX_COUNT_EXCEEDED
        then
            Curr().result = "error"
            Curr().reason = arg1
            LogTradeAndReset()
        end
        return
    end

    if event == "UI_INFO_MESSAGE" then
        if arg1 == ERR_TRADE_CANCELLED then
            Curr().result = "cancelled"
            LogTradeAndReset()
        elseif arg1 == ERR_TRADE_COMPLETE then
            Curr().result = "complete"
            LogTradeAndReset()
        end
        return
    end

    if event == "TRADE_CLOSED" or event == "TRADE_REQUEST_CANCEL" or event == "TRADE_SHOW" then
        table.insert(Curr().events, event)
    elseif event == "TRADE_PLAYER_ITEM_CHANGED" then
        UpdateItemInfo(arg1, "Player", Curr().playerItems, not TradeWindowVisible())
    elseif event == "TRADE_TARGET_ITEM_CHANGED" then
        UpdateItemInfo(arg1, "Target", Curr().targetItems, not TradeWindowVisible())
    elseif event == "TRADE_MONEY_CHANGED" then
        UpdateMoney(not TradeWindowVisible())
    elseif event == "TRADE_ACCEPT_UPDATE" then
        -- A successful trade can clear the slots and fire this before the completion message.
        -- If every slot and both money amounts are already empty, keep the last recorded contents.
        if AcceptUpdateWouldWipe() then
            SnapshotTradeContents(false)
        else
            SnapshotTradeContents(TradeWindowVisible())
        end
    end

    if event == "TRADE_CLOSED" then
        tradeWindowOpen = false
    end

    if event == "TRADE_REQUEST_CANCEL" then
        if UnitName("NPC") then
            if CheckInteractDistance("npc", 2) then
                Curr().toofar = "no"
            else
                Curr().toofar = "yes"
            end
        end
    end

    if event == "TRADE_SHOW" then
        tradeWindowOpen = true
        Curr().who = TradeUnitName("NPC")
        Curr().player = UnitName("player")
        Curr().realm = (GetRealmName and GetRealmName()) or "?"
        Curr().charKey = CharKey()
    end
end

local function ApplyElvUISkin(frame)
    local E = addon.GetE and addon:GetE()
    if E and frame.SetTemplate then
        pcall(function() frame:SetTemplate("Transparent") end)
        return
    end
    if frame.SetBackdrop then
        frame:SetBackdrop({
            bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
            tile = true,
            tileSize = 16,
            edgeSize = 16,
            insets = { left = 4, right = 4, top = 4, bottom = 4 },
        })
        frame:SetBackdropColor(0.05, 0.05, 0.05, 0.92)
        frame:SetBackdropBorderColor(0.3, 0.3, 0.3, 1)
    end
end

local function EnsureFilter()
    if not filterChosen then
        filterChar = CharKey()
        filterChosen = true
    end
end

local function FilteredRecords()
    EnsureFilter()
    local db = EnsureDB()
    local out = {}
    for i = #db.records, 1, -1 do
        local t = db.records[i]
        if t then
            local okChar = (filterChar == "ALL") or (t.charKey == filterChar)
            local okResult = (not onlyComplete) or (t.result == "complete")
            if okChar and okResult then
                out[#out + 1] = t
            end
        end
    end
    return out
end

local function UniqueCharKeys()
    local db = EnsureDB()
    local seen, list = {}, {}
    local current = CharKey()
    seen[current] = true
    list[#list + 1] = current
    for i = 1, #db.records do
        local key = db.records[i] and db.records[i].charKey
        if key and not seen[key] then
            seen[key] = true
            list[#list + 1] = key
        end
    end
    table.sort(list)
    return list
end

local function CreateItemSlot(parent, name)
    local f = CreateFrame("Frame", name, parent)
    f:SetSize(260, 18)
    f.icon = f:CreateTexture(nil, "ARTWORK")
    f.icon:SetSize(16, 16)
    f.icon:SetPoint("LEFT", 0, 0)
    f.text = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.text:SetPoint("LEFT", f.icon, "RIGHT", 4, 0)
    f.text:SetPoint("RIGHT", f, "RIGHT", 0, 0)
    f.text:SetJustifyH("LEFT")
    f:EnableMouse(true)
    f:SetScript("OnEnter", function(self)
        if self.itemLink then
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetHyperlink(self.itemLink)
            GameTooltip:Show()
        end
    end)
    f:SetScript("OnLeave", function()
        GameTooltip:Hide()
    end)
    return f
end

local function ParentScale(f)
    local fs = f:GetEffectiveScale() or 1
    local ps = UIParent:GetEffectiveScale() or 1
    if fs == 0 or ps == 0 then
        return 1
    end
    return fs / ps
end

-- Re-anchor by the top-left corner so a width change grows or shrinks the right edge only.
local function PinTopLeft(f)
    local left, top = f:GetLeft(), f:GetTop()
    if not left or not top then
        return
    end
    local scale = ParentScale(f)
    f:ClearAllPoints()
    f:SetPoint("TOPLEFT", UIParent, "TOPLEFT", left * scale, top * scale - UIParent:GetHeight())
end

local function SetWindowWidth(f, width)
    if not f or math.abs((f:GetWidth() or 0) - width) < 0.5 then
        return
    end
    PinTopLeft(f)
    f:SetWidth(width)
    -- If the right edge is past the screen, move the whole window left; the detail never covers the list.
    local right, left, top = f:GetRight(), f:GetLeft(), f:GetTop()
    if right and left and top then
        local scale = ParentScale(f)
        local overflow = right * scale - UIParent:GetWidth()
        if overflow > 0 then
            local shift = math.min(overflow, math.max(0, left * scale))
            if shift > 0 then
                f:ClearAllPoints()
                f:SetPoint("TOPLEFT", UIParent, "TOPLEFT", left * scale - shift, top * scale - UIParent:GetHeight())
            end
        end
    end
end

local function CollapseDetail()
    detailTradeId = nil
    if detailFrame and detailFrame:IsShown() then
        detailFrame:Hide()
    end
    if listFrame then
        SetWindowWidth(listFrame, LIST_WIDTH)
        if listFrame.rows then
            for i = 1, LIST_ROWS do
                listFrame.rows[i]:UnlockHighlight()
            end
        end
    end
end

local function ShowDetail(trade)
    if not detailFrame then
        return
    end
    if not trade then
        CollapseDetail()
        return
    end
    detailTradeId = trade.id

    detailFrame.title:SetText(string.format("%s  <->  %s", trade.player or "?", trade.who or "?"))
    detailFrame.meta:SetText(string.format("%s  |  %s  |  %s", trade.when or "?", trade.where or "?", RESULT_TEXT[trade.result] or (trade.result or "?")))
    if trade.result == "cancelled" then
        detailFrame.reason:SetText(CANCEL_REASON[trade.reason] or trade.reason or "")
        detailFrame.reason:Show()
    elseif trade.result == "error" then
        detailFrame.reason:SetText(tostring(trade.reason or ""))
        detailFrame.reason:Show()
    else
        detailFrame.reason:Hide()
    end

    local giveMoneyText = FormatMoney(trade.playerMoney)
    local recvMoneyText = FormatMoney(trade.targetMoney)
    detailFrame.giveMoney:SetText((L["Gave"] or "交出") .. ": " .. (giveMoneyText ~= "" and giveMoneyText or "-"))
    detailFrame.recvMoney:SetText((L["Received"] or "收到") .. ": " .. (recvMoneyText ~= "" and recvMoneyText or "-"))

    local function FillSide(prefix, items)
        for i = 1, 7 do
            local slot = detailFrame[prefix .. i]
            local it = items and items[i]
            if it then
                slot.icon:SetTexture(it.texture or "Interface\\Icons\\INV_Misc_QuestionMark")
                if i == 7 then
                    slot.text:SetText(it.enchantment and ("|cff00ff00" .. it.enchantment .. "|r") or "")
                else
                    local name = it.itemLink or it.name or "?"
                    if (it.numItems or 1) > 1 then
                        name = name .. " x" .. it.numItems
                    end
                    slot.text:SetText(name)
                end
                slot.itemLink = it.itemLink
                slot:Show()
            else
                slot.icon:SetTexture(nil)
                slot.text:SetText("")
                slot.itemLink = nil
                if i == 7 then
                    slot:Show()
                    slot.text:SetText("|cff888888" .. (L["Enchant slot"] or "附魔栏") .. "|r")
                else
                    slot:Hide()
                end
            end
        end
    end

    FillSide("give", trade.playerItems)
    FillSide("recv", trade.targetItems)
    detailFrame:Show()
    SetWindowWidth(listFrame, LIST_WIDTH + DETAIL_WIDTH)
end

function addon.TradeLog_RefreshList()
    if not listFrame then
        return
    end
    local rows = FilteredRecords()
    local count = #rows
    if scrollOffset > math.max(0, count - LIST_ROWS) then
        scrollOffset = math.max(0, count - LIST_ROWS)
    end
    if scrollOffset < 0 then
        scrollOffset = 0
    end

    local db = EnsureDB()
    listFrame.countText:SetText(string.format(L["Trade log: %d records (cap %d)"] or "交易记录: %d 条（最多 %d）", #db.records, db.maxRecords or MAX_RECORDS_DEFAULT))

    for i = 1, LIST_ROWS do
        local row = listFrame.rows[i]
        local trade = rows[scrollOffset + i]
        if trade then
            row.trade = trade
            row.time:SetText(trade.when or "")
            row.who:SetText(trade.who or "?")
            row.result:SetText(RESULT_SHORT[trade.result] or (trade.result or "?"))
            row.char:SetText(trade.charKey or "")
            if detailTradeId ~= nil and trade.id == detailTradeId then
                row:LockHighlight()
            else
                row:UnlockHighlight()
            end
            if trade.result == "complete" then
                row.time:SetTextColor(1, 0.82, 0)
                row.who:SetTextColor(1, 1, 1)
                row.result:SetTextColor(0.2, 1, 0.2)
            elseif trade.result == "cancelled" then
                row.time:SetTextColor(0.55, 0.4, 0.4)
                row.who:SetTextColor(0.55, 0.4, 0.4)
                row.result:SetTextColor(0.7, 0.5, 0.5)
            else
                row.time:SetTextColor(1, 0.3, 0.3)
                row.who:SetTextColor(1, 0.3, 0.3)
                row.result:SetTextColor(1, 0.2, 0.2)
            end
            row:Show()
        else
            row.trade = nil
            row:Hide()
        end
    end

    if listFrame.scrollBar then
        local maxScroll = math.max(0, count - LIST_ROWS)
        listFrame.scrollBar:SetMinMaxValues(0, maxScroll)
        listFrame.scrollBar:SetValue(scrollOffset)
    end
end

local function EnsureDetailFrame()
    if detailFrame then
        return detailFrame
    end
    if not listFrame then
        return nil
    end
    -- Detail pane lives inside the list window, to the right of the list.
    local f = CreateFrame("Frame", "ElvUI_Banbi_TradeLogDetail", listFrame)
    f:SetPoint("TOPLEFT", listFrame, "TOPLEFT", LIST_WIDTH, 0)
    f:SetPoint("BOTTOMLEFT", listFrame, "BOTTOMLEFT", LIST_WIDTH, 0)
    f:SetWidth(DETAIL_WIDTH)
    f:SetFrameLevel(listFrame:GetFrameLevel() + 2)
    f:EnableMouse(true)
    table.insert(UISpecialFrames, f:GetName())

    f.divider = f:CreateTexture(nil, "ARTWORK")
    f.divider:SetTexture(1, 1, 1, 0.15)
    f.divider:SetWidth(1)
    f.divider:SetPoint("TOPLEFT", 0, -10)
    f.divider:SetPoint("BOTTOMLEFT", 0, 10)

    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    f.title:SetPoint("TOP", 0, -12)

    f.meta = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.meta:SetPoint("TOP", f.title, "BOTTOM", 0, -4)

    f.reason = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    f.reason:SetPoint("TOP", f.meta, "BOTTOM", 0, -2)
    f.reason:SetTextColor(1, 0.5, 0.5)

    -- Sits left of the window close button, which is at the window's top-right corner.
    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -40, -2)
    close:SetScript("OnClick", function()
        CollapseDetail()
    end)

    f.giveMoney = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    f.giveMoney:SetPoint("TOPLEFT", 16, -55)
    f.recvMoney = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    f.recvMoney:SetPoint("TOPLEFT", 246, -55)

    local giveHeader = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    giveHeader:SetPoint("TOPLEFT", 16, -78)
    giveHeader:SetText("|cffffcccc" .. (L["Gave"] or "交出") .. "|r")
    local recvHeader = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    recvHeader:SetPoint("TOPLEFT", 246, -78)
    recvHeader:SetText("|cffccffcc" .. (L["Received"] or "收到") .. "|r")

    for i = 1, 7 do
        f["give" .. i] = CreateItemSlot(f, "ElvUI_Banbi_TradeLogGive" .. i)
        f["give" .. i]:SetSize(220, 18)
        f["give" .. i]:SetPoint("TOPLEFT", 16, -95 - (i - 1) * 22)
        f["recv" .. i] = CreateItemSlot(f, "ElvUI_Banbi_TradeLogRecv" .. i)
        f["recv" .. i]:SetSize(214, 18)
        f["recv" .. i]:SetPoint("TOPLEFT", 246, -95 - (i - 1) * 22)
    end

    f:SetScript("OnHide", function()
        if detailTradeId ~= nil then
            CollapseDetail()
        end
    end)

    detailFrame = f
    f:Hide()
    return f
end

local function EnsureListFrame()
    if listFrame then
        return listFrame
    end
    local f = CreateFrame("Frame", "ElvUI_Banbi_TradeLogFrame", UIParent)
    f:SetSize(LIST_WIDTH, 340)
    f:SetPoint("CENTER", -40, 20)
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", function(self) self:StartMoving() end)
    f:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
    f:SetClampedToScreen(true)
    table.insert(UISpecialFrames, f:GetName())
    ApplyElvUISkin(f)

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOP", f, "TOPLEFT", LIST_WIDTH / 2, -12)
    title:SetText(L["Trade Log"] or "交易记录")

    f.countText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.countText:SetPoint("TOP", title, "BOTTOM", 0, -2)

    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -2, -2)
    -- Detail pane is a mouse-enabled child at level +2, so keep the window close button above it.
    close:SetFrameLevel(f:GetFrameLevel() + 6)

    local filterLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    filterLabel:SetPoint("TOPLEFT", 16, -48)
    filterLabel:SetText(L["Character"] or "角色")

    local filterBtn = CreateFrame("Button", "ElvUI_Banbi_TradeLogFilter", f, "UIDropDownMenuTemplate")
    filterBtn:SetPoint("LEFT", filterLabel, "RIGHT", -10, -2)
    UIDropDownMenu_SetWidth(filterBtn, 160)
    UIDropDownMenu_Initialize(filterBtn, function()
        local info = {}
        info.text = L["All characters"] or "全部角色"
        info.checked = (filterChar == "ALL")
        info.func = function()
            filterChosen = true
            filterChar = "ALL"
            UIDropDownMenu_SetText(filterBtn, info.text)
            scrollOffset = 0
            addon.TradeLog_RefreshList()
        end
        UIDropDownMenu_AddButton(info)

        local keys = UniqueCharKeys()
        for i = 1, #keys do
            local key = keys[i]
            info = {}
            info.text = key
            info.checked = (filterChar == key)
            info.func = function()
                filterChosen = true
                filterChar = key
                UIDropDownMenu_SetText(filterBtn, key)
                scrollOffset = 0
                addon.TradeLog_RefreshList()
            end
            UIDropDownMenu_AddButton(info)
        end
    end)
    EnsureFilter()
    UIDropDownMenu_SetText(filterBtn, (filterChar ~= "ALL" and filterChar) or (L["All characters"] or "全部角色"))
    f.filterBtn = filterBtn

    local completeCB = CreateFrame("CheckButton", "ElvUI_Banbi_TradeLogOnlyComplete", f, "UICheckButtonTemplate")
    completeCB:SetPoint("LEFT", filterBtn, "RIGHT", 20, 2)
    completeCB:SetSize(24, 24)
    _G[completeCB:GetName() .. "Text"]:SetText(L["Only successful"] or "仅成功交易")
    completeCB:SetScript("OnClick", function(self)
        onlyComplete = self:GetChecked() and true or false
        scrollOffset = 0
        addon.TradeLog_RefreshList()
    end)
    f.completeCB = completeCB

    local clearBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    clearBtn:SetSize(90, 22)
    clearBtn:SetPoint("TOPLEFT", f, "TOPLEFT", LIST_WIDTH - 126, -48)
    clearBtn:SetText(L["Clear all"] or "清空记录")
    clearBtn:SetScript("OnClick", function()
        StaticPopup_Show("ELVUI_BANBI_TRADELOG_CLEAR")
    end)

    local headerY = -78
    local function Header(text, x)
        local fs = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        fs:SetPoint("TOPLEFT", x, headerY)
        fs:SetText(text)
        return fs
    end
    Header(L["Time"] or "时间", 16)
    Header(L["Partner"] or "对象", 156)
    Header(L["Result"] or "结果", 272)
    Header(L["Character"] or "角色", 322)

    f.rows = {}
    for i = 1, LIST_ROWS do
        local row = CreateFrame("Button", "ElvUI_Banbi_TradeLogRow" .. i, f)
        row:SetSize(LIST_WIDTH - 40, ROW_HEIGHT)
        row:SetPoint("TOPLEFT", 12, -95 - (i - 1) * ROW_HEIGHT)
        row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")

        row.time = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        row.time:SetPoint("LEFT", 4, 0)
        row.time:SetWidth(140)
        row.time:SetJustifyH("LEFT")

        row.who = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        row.who:SetPoint("LEFT", 144, 0)
        row.who:SetWidth(112)
        row.who:SetJustifyH("LEFT")

        row.result = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        row.result:SetPoint("LEFT", 260, 0)
        row.result:SetWidth(46)
        row.result:SetJustifyH("LEFT")

        row.char = row:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        row.char:SetPoint("LEFT", 310, 0)
        row.char:SetWidth(180)
        row.char:SetJustifyH("LEFT")

        row:SetScript("OnClick", function(self)
            if self.trade then
                if detailTradeId ~= nil and detailTradeId == self.trade.id and detailFrame and detailFrame:IsShown() then
                    CollapseDetail()
                else
                    ShowDetail(self.trade)
                    addon.TradeLog_RefreshList()
                end
            end
        end)
        row:SetScript("OnEnter", function(self)
            if not self.trade then
                return
            end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            local t = self.trade
            GameTooltip:AddLine(RESULT_TEXT[t.result] or t.result or "?", 1, 1, 1)
            if t.result == "cancelled" then
                GameTooltip:AddLine(CANCEL_REASON[t.reason] or t.reason or "", 0.8, 0.8, 0.8, 1)
            elseif t.result == "error" then
                GameTooltip:AddLine(tostring(t.reason or ""), 0.8, 0.8, 0.8, 1)
            else
                GameTooltip:AddLine(L["Click to view details"] or "点击查看详情", 0.7, 0.7, 0.7)
            end
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function()
            GameTooltip:Hide()
        end)
        f.rows[i] = row
    end

    local scroll = CreateFrame("Slider", "ElvUI_Banbi_TradeLogScroll", f, "UIPanelScrollBarTemplate")
    scroll:SetPoint("TOPLEFT", f, "TOPLEFT", LIST_WIDTH - 26, -95)
    scroll:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", LIST_WIDTH - 26, 16)
    scroll:SetMinMaxValues(0, 0)
    scroll:SetValueStep(1)
    scroll:SetScript("OnValueChanged", function(self, value)
        scrollOffset = math.floor(value + 0.5)
        addon.TradeLog_RefreshList()
    end)
    f:EnableMouseWheel(true)
    f:SetScript("OnMouseWheel", function(_, delta)
        local minV, maxV = scroll:GetMinMaxValues()
        local v = scroll:GetValue() - delta
        if v < minV then v = minV end
        if v > maxV then v = maxV end
        scroll:SetValue(v)
    end)
    f.scrollBar = scroll

    f:SetScript("OnShow", function()
        addon.TradeLog_RefreshList()
    end)

    f:SetScript("OnHide", function()
        CollapseDetail()
    end)

    listFrame = f
    EnsureDetailFrame()
    f:Hide()
    return f
end

function addon.TradeLog_Toggle()
    EnsureListFrame()
    if listFrame:IsShown() then
        listFrame:Hide()
    else
        listFrame:Show()
        addon.TradeLog_RefreshList()
    end
end

function addon.TradeLog_Show()
    EnsureListFrame()
    listFrame:Show()
    addon.TradeLog_RefreshList()
end

StaticPopupDialogs["ELVUI_BANBI_TRADELOG_CLEAR"] = {
    text = "确定清空全部交易记录？",
    button1 = ACCEPT,
    button2 = CANCEL,
    OnAccept = function()
        local db = EnsureDB()
        wipe(db.records)
        db.nextId = 1
        if detailFrame then
            detailFrame:Hide()
        end
        addon.TradeLog_RefreshList()
        Print(L["Trade log cleared."] or "交易记录已清空。")
    end,
    timeout = 0,
    whileDead = 1,
    hideOnEscape = 1,
    preferredIndex = 3,
}

local EVENTS = {
    "TRADE_SHOW",
    "TRADE_CLOSED",
    "TRADE_REQUEST_CANCEL",
    "TRADE_MONEY_CHANGED",
    "TRADE_TARGET_ITEM_CHANGED",
    "TRADE_PLAYER_ITEM_CHANGED",
    "TRADE_ACCEPT_UPDATE",
    "UI_INFO_MESSAGE",
    "UI_ERROR_MESSAGE",
}

local function EnsureEventFrame()
    if eventFrame then
        return eventFrame
    end
    eventFrame = CreateFrame("Frame", "ElvUI_Banbi_TradeLogEvents")
    eventFrame:SetScript("OnEvent", OnEvent)
    eventFrame:SetScript("OnUpdate", function(self, elapsed)
        if not active or not TradeFrame or not TradeFrame:IsShown() then
            return
        end
        self.elapsed = (self.elapsed or 0) + elapsed
        if self.elapsed < 0.1 then
            return
        end
        self.elapsed = 0
        -- Keep the last items seen while the trade window is open.
        -- Do not treat an empty slot here as a removal; completion can clear slots before the window hides.
        SnapshotTradeContents(false)
    end)
    return eventFrame
end

local function OnEnable()
    active = true
    EnsureDB()
    EnsureEventFrame()
    for i = 1, #EVENTS do
        eventFrame:RegisterEvent(EVENTS[i])
    end
end

local function OnDisable()
    active = false
    currentTrade = nil
    if eventFrame then
        for i = 1, #EVENTS do
            eventFrame:UnregisterEvent(EVENTS[i])
        end
    end
    if listFrame then
        listFrame:Hide()
    end
    if detailFrame then
        detailFrame:Hide()
    end
end

addon:RegisterFeature(KEY, {
    category = "social",
    default = true,
    label = function()
        return L["Trade Log"] or "交易记录"
    end,
    desc = function()
        return L["Trade Log Desc"]
            or "自动记录交易时间、地点、对方、双方金币与物品，并可按角色筛选查看。用 /banbi trade 打开窗口。"
    end,
    OnEnable = OnEnable,
    OnDisable = OnDisable,
    BuildOptions = function(section, C)
        C:AddDescription(section, L["Trade Log: header"] or "|cff1784d1交易记录（账号共享）|r")
        C:AddDescription(section, L["Trade Log: usage"]
            or "启用后自动记录交易。记录保存在账号库，可按角色筛选。默认最多保留最近 500 条。用 /banbi trade 打开列表。")
        C:AddButton(section, {
            label = L["Open trade log"] or "打开交易记录",
            callback = function()
                addon.TradeLog_Show()
            end,
        })
        C:AddToggle(section, {
            label = L["Trade chat feedback"] or "交易聊天反馈",
            desc = L["Trade chat feedback desc"] or "交易结束时在聊天框打印摘要。",
            getFunc = function()
                local db = EnsureDB()
                return db.chatFeedback ~= false
            end,
            setFunc = function(val)
                local db = EnsureDB()
                db.chatFeedback = val and true or false
            end,
        })
        C:AddSlider(section, {
            label = L["Max trade records"] or "最多保留条数",
            desc = L["Max trade records desc"] or "超出后删除最旧的记录。",
            min = 50,
            max = 2000,
            step = 50,
            getFunc = function()
                return EnsureDB().maxRecords or MAX_RECORDS_DEFAULT
            end,
            setFunc = function(val)
                local db = EnsureDB()
                db.maxRecords = val
                TrimRecords(db)
                if listFrame and listFrame:IsShown() then
                        addon.TradeLog_RefreshList()
                end
            end,
        })
    end,
})

do
    -- Minimap button for the trade log, independent of the Banbi settings button.

    local CreateFrame = CreateFrame
    local GetCursorPosition = GetCursorPosition
    local Minimap = Minimap
    local GameTooltip = GameTooltip
    local cos, sin, abs, max = math.cos, math.sin, math.abs, math.max
    local deg, rad, atan2 = math.deg, math.rad, math.atan2

    local button
    local ICON = "Interface\\Icons\\INV_Misc_Coin_02"
    local DEFAULT_ANGLE = 135

    local function InitialAngle()
        local other = addon.db.global.minimapButton
        local otherAngle = (type(other) == "table" and type(other.angle) == "number") and other.angle or 225
        local candidates = { DEFAULT_ANGLE, 45, 315, 180, 270, 90, 0, 225 }
        for i = 1, #candidates do
            local diff = abs((candidates[i] - otherAngle + 180) % 360 - 180)
            if diff >= 30 then
                return candidates[i]
            end
        end
        return DEFAULT_ANGLE
    end

    local function Cfg()
        if not addon.db or not addon.db.global then
            return nil
        end
        local cfg = addon.db.global.tradeLogMinimapButton
        if type(cfg) ~= "table" then
            cfg = { hide = false, angle = InitialAngle() }
            addon.db.global.tradeLogMinimapButton = cfg
        end
        if type(cfg.angle) ~= "number" then
            cfg.angle = InitialAngle()
        end
        return cfg
    end

    function addon:IsTradeLogMinimapButtonShown()
        local cfg = Cfg()
        return not cfg or cfg.hide ~= true
    end

    local function UpdatePosition()
        if not button or not Minimap then
            return
        end
        local cfg = Cfg()
        local angle = rad((cfg and cfg.angle) or DEFAULT_ANGLE)
        local x, y = cos(angle), sin(angle)
        local shape = (GetMinimapShape and GetMinimapShape()) or "ROUND"
        if shape ~= "ROUND" then
            local d = max(abs(x), abs(y))
            if d > 0 then
                x, y = x / d, y / d
            end
        end
        -- Sit just outside the ElvUI minimap backdrop.
        local w = (Minimap:GetWidth() / 2) + 6
        local h = (Minimap:GetHeight() / 2) + 6
        button:ClearAllPoints()
        button:SetPoint("CENTER", Minimap, "CENTER", x * w, y * h)
    end

    local function UpdateVisibility()
        if not button then
            return
        end
        if addon:IsTradeLogMinimapButtonShown() then
            button:Show()
            UpdatePosition()
        else
            button:Hide()
        end
    end

    local function AngleFromCursor()
        local mx, my = Minimap:GetCenter()
        if not mx or not my then
            return DEFAULT_ANGLE
        end
        local scale = Minimap:GetEffectiveScale()
        local cx, cy = GetCursorPosition()
        return deg(atan2(cy - my * scale, cx - mx * scale))
    end

    local function CreateButton()
        if button or not Minimap then
            return button
        end

        local btn = CreateFrame("Button", "ElvUI_BanbiTradeLogMinimapButton", Minimap)
        btn:SetWidth(22)
        btn:SetHeight(22)
        btn:SetFrameStrata("MEDIUM")
        btn:SetFrameLevel((Minimap:GetFrameLevel() or 0) + 8)
        btn:RegisterForClicks("LeftButtonUp")
        btn:RegisterForDrag("LeftButton")
        btn:SetMovable(true)

        if btn.SetTemplate then
            btn:SetTemplate("Default", true)
        else
            btn:SetBackdrop({
                bgFile = "Interface\\Buttons\\WHITE8X8",
                edgeFile = "Interface\\Buttons\\WHITE8X8",
                edgeSize = 1,
            })
            btn:SetBackdropColor(0.06, 0.06, 0.06, 0.9)
            btn:SetBackdropBorderColor(23 / 255, 132 / 255, 209 / 255, 1)
        end

        local icon = btn:CreateTexture(nil, "ARTWORK")
        icon:SetTexture(ICON)
        icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        icon:SetPoint("TOPLEFT", btn, "TOPLEFT", 2, -2)
        icon:SetPoint("BOTTOMRIGHT", btn, "BOTTOMRIGHT", -2, 2)
        btn.icon = icon

        btn:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")

        btn:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            GameTooltip:AddLine("|cff1784d1" .. L["Trade Log"] .. "|r")
            GameTooltip:AddLine(L["Trade log minimap button tip"], 1, 1, 1)
            GameTooltip:AddLine(L["Minimap button tip line2"], 0.7, 0.7, 0.7)
            GameTooltip:Show()
        end)
        btn:SetScript("OnLeave", function()
            GameTooltip:Hide()
        end)

        btn:SetScript("OnMouseDown", function(self)
            self.dragging = nil
        end)
        btn:SetScript("OnDragStart", function(self)
            self.dragging = true
            GameTooltip:Hide()
            self:SetScript("OnUpdate", function()
                local cfg = Cfg()
                if cfg then
                    cfg.angle = AngleFromCursor()
                end
                UpdatePosition()
            end)
        end)
        btn:SetScript("OnDragStop", function(self)
            self:SetScript("OnUpdate", nil)
            UpdatePosition()
        end)
        btn:SetScript("OnClick", function(self)
            if self.dragging then
                self.dragging = nil
                return
            end
            if addon.TradeLog_Toggle then
                addon.TradeLog_Toggle()
            end
        end)

        button = btn
        return btn
    end

    function addon:EnsureTradeLogMinimapButton()
        if not Minimap then
            return
        end
        CreateButton()
        UpdateVisibility()
    end

    function addon:SetTradeLogMinimapButtonShown(shown)
        local cfg = Cfg()
        if cfg then
            cfg.hide = not shown
        end
        if not button then
            addon:EnsureTradeLogMinimapButton()
        else
            UpdateVisibility()
        end
    end

    local init = CreateFrame("Frame")
    -- Create before PLAYER_LOGIN so ElvUI's first minimap-button grab can collect it.
    -- ADDON_LOADED runs after AceAddon OnInitialize, so saved hide/angle are available.
    init:RegisterEvent("ADDON_LOADED")
    init:RegisterEvent("PLAYER_LOGIN")
    init:SetScript("OnEvent", function(self, event, name)
        if event == "ADDON_LOADED" then
            if name ~= ADDON_NAME then
                return
            end
            self:UnregisterEvent("ADDON_LOADED")
        else
            self:UnregisterEvent("PLAYER_LOGIN")
        end
        addon:EnsureTradeLogMinimapButton()
    end)
end
