-- ElvUI_Banbi — Rune spell popup (WotLK 3.3.5a / Interface 30300).
-- 换装、在装备上镶嵌/切换符文、或聊天提示学会新技能时，弹出可拖图标。
-- 左键拖到动作条，右键关闭。不再记住动作条格子，也不再自动 PlaceAction 回填。

local ADDON_NAME, addon = ...
local L = addon.L

local KEY = "runeBar"
local RuneActionBar = {}
local enabled = false
local initialized = false
local eventFrame
local tip
local popup
local buttons = {}
local debugMode = false
local slashRegistered = false

local NUM_ACTION_SLOTS = 120
local MAX_BUTTONS = 12
local ICON_SIZE = 36
local ICON_GAP = 4
local PAD = 8
local TITLE_HEIGHT = 14
local TITLE_GAP = 4
local EQUIP_WATCH_SECONDS = 2.0
local SCAN_INTERVAL = 0.2
local LOGIN_GRACE_SECONDS = 6
local RECENT_ADD_SECONDS = 2.0
local GLOW_KEY = "BanbiRuneSpell"
local COMBAT_MSG_THROTTLE = 2.0
local INTRO_DURATION = 0.25
local INTRO_OFFSET = 20
local QUESTION_ICON = "Interface\\Icons\\INV_Misc_QuestionMark"

local spellSnap = {} -- [officialName] = info
local pendingPopup = {} -- [officialName] = info
local pendingLearn = {} -- [officialName] = true  -- 聊天/学会事件点名、技能书尚未刷出
local dismissed = {} -- [officialName] = true
local recentAdds = {} -- array of { at=, info= }
local appeared = {} -- [officialName] = true  -- 本轮已播过入场动画
local enteredWorldAt = 0
local watchUntil = 0
local scanElapsed = 0
local combatMsgAt = 0
local snapshotReady = false

local function Debug(...)
	if not debugMode then return end
	local parts = { "|cff00ff00[符文技能]|r" }
	for i = 1, select("#", ...) do
		parts[#parts + 1] = tostring(select(i, ...))
	end
	DEFAULT_CHAT_FRAME:AddMessage(table.concat(parts, " "))
end

local function PrintMsg(msg)
	print("|cff00ff00[符文技能]|r " .. tostring(msg))
end

local function Cfg()
	return addon:GetFeatureConfig(KEY)
end

local function WipeTable(t)
	for k in pairs(t) do
		t[k] = nil
	end
end

local function InLoginGrace()
	-- 尚未进世界时也视为宽限，避免登录阶段技能书抖动误弹
	if enteredWorldAt <= 0 then
		return true
	end
	return (GetTime() - enteredWorldAt) < LOGIN_GRACE_SECONDS
end

local function EnsureTooltip()
	if tip then return tip end
	tip = CreateFrame("GameTooltip", "ElvUI_Banbi_RuneTip", nil, "GameTooltipTemplate")
	tip:SetOwner(UIParent, "ANCHOR_NONE")
	return tip
end

local function StripColors(text)
	if not text then return nil end
	text = text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|H.-|h", ""):gsub("|h", "")
	text = text:match("^%s*(.-)%s*$") or text
	if text == "" then return nil end
	return text
end

local function NormalizeOfficialSpellName(spellName)
	spellName = StripColors(spellName)
	if not spellName then
		return nil
	end
	local plain = spellName:match("^(.-)%s*%(") or spellName
	plain = plain:match("^%s*(.-)%s*$") or plain
	if plain == "" then
		return nil
	end
	return plain
end

local function RankNumber(rank)
	if not rank or rank == "" then
		return 0
	end
	local n = tonumber(rank:match("(%d+)"))
	return n or 0
end

local function SpellPickupStringFromBookIndex(bookIndex)
	if not bookIndex or bookIndex == 0 then
		return nil, nil
	end
	local name, rank = GetSpellName(bookIndex, BOOKTYPE_SPELL)
	name = NormalizeOfficialSpellName(name)
	if not name or name == "" then
		return nil, nil
	end
	if rank and rank ~= "" then
		return name, name .. "(" .. rank .. ")"
	end
	return name, name
end

local function FindSpellBookIndexByName(spellName)
	local official = NormalizeOfficialSpellName(spellName)
	if not official then
		return nil
	end

	local bestIndex, bestOfficial, bestWithRank, bestRankNum
	local exactIndex, exactOfficial, exactWithRank

	local i = 1
	while true do
		local name, rank = GetSpellName(i, BOOKTYPE_SPELL)
		if not name then
			break
		end
		local bookOfficial = NormalizeOfficialSpellName(name)
		if not bookOfficial then
			i = i + 1
		else
			local withRank = (rank and rank ~= "") and (bookOfficial .. "(" .. rank .. ")") or bookOfficial
			local rn = RankNumber(rank)

			if withRank == spellName or (rank and rank ~= "" and (official .. "(" .. rank .. ")") == spellName) then
				exactIndex, exactOfficial, exactWithRank = i, bookOfficial, withRank
			end

			if bookOfficial == official then
				if not bestIndex or rn > bestRankNum or (rn == bestRankNum and i > bestIndex) then
					bestIndex = i
					bestOfficial = bookOfficial
					bestWithRank = withRank
					bestRankNum = rn
				end
			end
			i = i + 1
		end
	end

	if exactIndex then
		return exactIndex, exactOfficial, exactWithRank
	end
	if bestIndex then
		return bestIndex, bestOfficial, bestWithRank
	end
	return nil
end

local function GetActionSlotName(slot)
	EnsureTooltip()
	tip:ClearLines()
	tip:SetAction(slot)
	local text = _G["ElvUI_Banbi_RuneTipTextLeft1"]
	local name = text and text:GetText() or nil
	tip:Hide()
	return StripColors(name)
end

local function IsPassiveBookSpell(bookIndex)
	if not IsPassiveSpell or not bookIndex then
		return false
	end
	local ok, passive = pcall(IsPassiveSpell, bookIndex, BOOKTYPE_SPELL)
	return ok and passive and true or false
end

local function ScanSpellBook()
	local snap = {}
	local i = 1
	while true do
		local name, rank = GetSpellName(i, BOOKTYPE_SPELL)
		if not name then
			break
		end
		local official = NormalizeOfficialSpellName(name)
		if official then
			local pickup = (rank and rank ~= "") and (official .. "(" .. rank .. ")") or official
			local texture
			if GetSpellTexture then
				texture = GetSpellTexture(i, BOOKTYPE_SPELL)
			end
			local info = {
				name = official,
				pickup = pickup,
				rank = rank or "",
				bookIndex = i,
				texture = texture,
				passive = IsPassiveBookSpell(i),
			}
			local prev = snap[official]
			if not prev or RankNumber(info.rank) >= RankNumber(prev.rank) then
				snap[official] = info
			end
		end
		i = i + 1
	end
	return snap
end

local function CollectActionBarSpellNames()
	local names = {}
	for slot = 1, NUM_ACTION_SLOTS do
		if HasAction(slot) then
			local matched = false
			if GetActionInfo then
				local actionType, id = GetActionInfo(slot)
				if actionType == "spell" then
					local official = SpellPickupStringFromBookIndex(id)
					if official then
						names[official] = true
						matched = true
					end
				end
			end
			if not matched then
				local official = NormalizeOfficialSpellName(GetActionSlotName(slot))
				if official then
					names[official] = true
				end
			end
		end
	end
	return names
end

local function IsSpellOnActionBar(spellName, barNames)
	local official = NormalizeOfficialSpellName(spellName)
	if not official then
		return false
	end
	if barNames then
		return barNames[official] and true or false
	end
	return CollectActionBarSpellNames()[official] and true or false
end

local function ApplyButtonSkin(btn)
	if not btn then
		return
	end
	local E = addon.GetE and addon:GetE()
	if btn.icon then
		if E and E.TexCoords then
			btn.icon:SetTexCoord(unpack(E.TexCoords))
		else
			btn.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
		end
	end
end

local function PersistPosition()
	if not popup then
		return
	end
	local cfg = Cfg()
	if not cfg then
		return
	end
	local point, _, relPoint, x, y = popup:GetPoint(1)
	cfg.anchor = point or "CENTER"
	cfg.relPoint = relPoint or "CENTER"
	cfg.posX = x or 0
	cfg.posY = y or -180
end

local function ApplyPosition()
	if not popup then
		return
	end
	local cfg = Cfg() or {}
	popup:ClearAllPoints()
	popup:SetPoint(cfg.anchor or "CENTER", UIParent, cfg.relPoint or "CENTER", cfg.posX or 0, cfg.posY or -180)
end

local function CursorHoldingSpell()
	if GetCursorInfo then
		local cursorType = GetCursorInfo()
		return cursorType == "spell"
	end
	if _G.CursorHasSpell then
		return _G.CursorHasSpell() and true or false
	end
	return false
end

local function TryPickupSpell(info)
	if not info then
		return false
	end
	if InCombatLockdown and InCombatLockdown() then
		local now = GetTime()
		if now - combatMsgAt >= COMBAT_MSG_THROTTLE then
			combatMsgAt = now
			PrintMsg(L["Cannot drag rune spells in combat."] or "战斗中无法拖动符文技能，请脱战后操作。")
		end
		return false
	end

	local attempts = {}
	if info.pickup and info.pickup ~= "" then
		attempts[#attempts + 1] = info.pickup
	end
	local bookIndex, _, withRank = FindSpellBookIndexByName(info.pickup or info.name)
	if withRank then
		attempts[#attempts + 1] = withRank
	end
	if info.name then
		attempts[#attempts + 1] = info.name
	end
	if bookIndex then
		attempts[#attempts + 1] = bookIndex
	end

	local seen = {}
	ClearCursor()
	for _, spellArg in ipairs(attempts) do
		if spellArg and not seen[spellArg] then
			seen[spellArg] = true
			-- 本客户端 PickupSpell 优先吃技能名；再试带 bookType 的写法
			pcall(PickupSpell, spellArg)
			if not CursorHoldingSpell() then
				pcall(PickupSpell, spellArg, BOOKTYPE_SPELL)
			end
			if CursorHoldingSpell() then
				Debug("拿起技能", info.name, spellArg)
				return true
			end
			ClearCursor()
		end
	end
	Debug("拿起技能失败", info.name)
	return false
end

local function StopButtonGlow(btn)
	if btn and addon.StopPixelGlow then
		addon:StopPixelGlow(btn, GLOW_KEY)
	end
end

local function StartButtonGlow(btn)
	if btn and addon.StartPixelGlow then
		addon:StartPixelGlow(btn, GLOW_KEY)
	end
end

local function SnapButton(btn)
	if not btn or not popup then
		return
	end
	btn:SetScript("OnUpdate", nil)
	btn.introElapsed = nil
	btn:SetAlpha(1)
	if btn.finalX and btn.finalY then
		btn:ClearAllPoints()
		btn:SetPoint("TOPLEFT", popup, "TOPLEFT", btn.finalX, btn.finalY)
	end
end

local function StopIntro(btn)
	if not btn then
		return
	end
	btn:SetScript("OnUpdate", nil)
	btn.introElapsed = nil
	btn:SetAlpha(1)
end

local function StartIntro(btn, finalX, finalY)
	if not btn or not popup then
		return
	end
	btn.finalX = finalX
	btn.finalY = finalY
	btn.introElapsed = 0
	btn:SetAlpha(0)
	btn:ClearAllPoints()
	btn:SetPoint("TOPLEFT", popup, "TOPLEFT", finalX, finalY + INTRO_OFFSET)
	btn:SetScript("OnUpdate", function(self, dt)
		self.introElapsed = (self.introElapsed or 0) + dt
		local t = self.introElapsed / INTRO_DURATION
		if t >= 1 then
			SnapButton(self)
			return
		end
		-- ease-out：先快后慢落到最终位置
		local e = 1 - (1 - t) * (1 - t)
		self:SetAlpha(e)
		self:ClearAllPoints()
		self:SetPoint("TOPLEFT", popup, "TOPLEFT", self.finalX, self.finalY + INTRO_OFFSET * (1 - e))
	end)
end

local function PlaceButton(btn, finalX, finalY, playIntro)
	if not btn then
		return
	end
	btn.finalX = finalX
	btn.finalY = finalY
	if playIntro then
		StartIntro(btn, finalX, finalY)
		return
	end
	if btn.introElapsed then
		-- 动画未结束时若格子重排，只改落点，不重播
		return
	end
	SnapButton(btn)
end

local function HideSpellButton(btn)
	if not btn then
		return
	end
	StopIntro(btn)
	StopButtonGlow(btn)
	btn.spellInfo = nil
	btn:Hide()
end

local function RefreshPopup()
	if not popup then
		return
	end

	local list = {}
	local barNames = CollectActionBarSpellNames()
	for name, info in pairs(pendingPopup) do
		if dismissed[name] or not spellSnap[name] then
			pendingPopup[name] = nil
		elseif IsSpellOnActionBar(name, barNames) then
			pendingPopup[name] = nil
			Debug("已在动作条，隐藏", name)
		else
			pendingPopup[name] = spellSnap[name] or info
			list[#list + 1] = pendingPopup[name]
		end
	end

	table.sort(list, function(a, b)
		return (a.name or "") < (b.name or "")
	end)

	local count = math.min(#list, MAX_BUTTONS)
	if count == 0 then
		for i = 1, MAX_BUTTONS do
			HideSpellButton(buttons[i])
		end
		WipeTable(appeared)
		popup:Hide()
		return
	end

	local width = PAD * 2 + count * ICON_SIZE + (count - 1) * ICON_GAP
	if popup.title then
		local titleWidth = (popup.title:GetStringWidth() or 0) + PAD * 2
		if titleWidth > width then
			width = titleWidth
		end
	end
	local height = PAD * 2 + TITLE_HEIGHT + TITLE_GAP + ICON_SIZE
	popup:SetWidth(width)
	popup:SetHeight(height)

	local iconTop = -(PAD + TITLE_HEIGHT + TITLE_GAP)
	local iconRowWidth = count * ICON_SIZE + (count - 1) * ICON_GAP
	local iconLeft = math.floor((width - iconRowWidth) / 2)

	local stillShown = {}
	for i = 1, MAX_BUTTONS do
		local btn = buttons[i]
		local info = list[i]
		if btn and info and i <= count then
			local finalX = iconLeft + (i - 1) * (ICON_SIZE + ICON_GAP)
			local finalY = iconTop
			local playIntro = not appeared[info.name]
			btn.spellInfo = info
			if btn.icon then
				btn.icon:SetTexture(info.texture or QUESTION_ICON)
			end
			PlaceButton(btn, finalX, finalY, playIntro)
			btn:Show()
			if not btn._banbiGlowOn then
				StartButtonGlow(btn)
			end
			stillShown[info.name] = true
		else
			HideSpellButton(btn)
		end
	end
	appeared = stillShown

	popup:Show()
end

local function ConsiderPopup(info)
	if not info or not info.name then
		return
	end
	-- 聊天/学会事件点名的技能，即使客户端标成被动也弹出，避免私服标记不准漏掉
	if info.passive and not pendingLearn[info.name] then
		Debug("跳过被动", info.name)
		return
	end
	if dismissed[info.name] then
		Debug("已关闭，跳过", info.name)
		return
	end
	if IsSpellOnActionBar(info.name) then
		Debug("已在动作条，跳过", info.name)
		return
	end
	pendingPopup[info.name] = info
	pendingLearn[info.name] = nil
	Debug("待弹出", info.name, info.pickup)
end

local function FlushPendingLearn()
	for name in pairs(pendingLearn) do
		local info = spellSnap[name]
		if info then
			ConsiderPopup(info)
		end
	end
end

local LEARNED_PATTERNS = {
	"学习了新技能",
	"学会了新技能",
	"学会新的技能",
	"学会新的法术",
	"学会了技能",
	"学会了法术",
	"你学会了",
	"learned a new spell",
	"learned a new ability",
	"You have learned",
}

local function IsLearnedSpellMessage(msg)
	local plain = StripColors(msg)
	if not plain then
		return false
	end
	local lower = string.lower(plain)
	for i = 1, #LEARNED_PATTERNS do
		local pat = LEARNED_PATTERNS[i]
		if plain:find(pat, 1, true) or lower:find(string.lower(pat), 1, true) then
			return true
		end
	end
	return false
end

local function ParseLearnedSpellName(msg)
	if not msg or msg == "" then
		return nil
	end
	local linkName = msg:match("|h%[(.-)%]|h")
	if linkName then
		return NormalizeOfficialSpellName(linkName)
	end
	local plain = StripColors(msg)
	if not plain then
		return nil
	end
	local name = plain:match("[：:]%s*(.+)$")
	if not name then
		name = plain:match("学习了新技能%s*(.+)$")
			or plain:match("学会了新技能%s*(.+)$")
			or plain:match("learned a new spell:%s*(.+)$")
			or plain:match("learned a new ability:%s*(.+)$")
	end
	if not name then
		return nil
	end
	name = name:gsub("%p+$", "")
	return NormalizeOfficialSpellName(name)
end

local function RememberLearnedSpell(spellName)
	local official = NormalizeOfficialSpellName(spellName)
	if not official then
		return
	end
	pendingLearn[official] = true
	Debug("点名新技能", official)
end

local function PruneRecentAdds()
	local now = GetTime()
	local kept = {}
	for i = 1, #recentAdds do
		local entry = recentAdds[i]
		if entry and entry.at and (now - entry.at) <= RECENT_ADD_SECONDS then
			kept[#kept + 1] = entry
		end
	end
	recentAdds = kept
end

local function ProcessSpellBookChange(allowPopup)
	local newSnap = ScanSpellBook()

	for name in pairs(spellSnap) do
		if not newSnap[name] then
			pendingPopup[name] = nil
			dismissed[name] = nil
			Debug("技能消失", name)
		end
	end

	local added = {}
	for name, info in pairs(newSnap) do
		if snapshotReady and not spellSnap[name] then
			added[#added + 1] = info
		end
	end

	spellSnap = newSnap
	snapshotReady = true

	if InLoginGrace() then
		WipeTable(pendingPopup)
		RefreshPopup()
		Debug("登录宽限期，只同步技能书")
		return
	end

	if allowPopup then
		for i = 1, #added do
			ConsiderPopup(added[i])
		end
		FlushPendingLearn()
	elseif #added > 0 then
		local now = GetTime()
		for i = 1, #added do
			recentAdds[#recentAdds + 1] = { at = now, info = added[i] }
		end
		PruneRecentAdds()
	end

	RefreshPopup()
end

local function FlushRecentAdds()
	PruneRecentAdds()
	if InLoginGrace() then
		recentAdds = {}
		return
	end
	for i = 1, #recentAdds do
		local entry = recentAdds[i]
		if entry and entry.info then
			local current = spellSnap[entry.info.name]
			if current then
				ConsiderPopup(current)
			end
		end
	end
	recentAdds = {}
	RefreshPopup()
end

local function StopWatch()
	watchUntil = 0
	scanElapsed = 0
	if eventFrame then
		eventFrame:SetScript("OnUpdate", nil)
	end
end

local function StartSpellWatch(reason)
	if not enabled then
		return
	end
	watchUntil = GetTime() + EQUIP_WATCH_SECONDS
	scanElapsed = 0
	Debug("技能监视", reason or "")
	FlushRecentAdds()
	ProcessSpellBookChange(true)
	FlushPendingLearn()
	RefreshPopup()

	eventFrame:SetScript("OnUpdate", function(_, dt)
		if GetTime() > watchUntil then
			StopWatch()
			return
		end
		scanElapsed = scanElapsed + dt
		if scanElapsed < SCAN_INTERVAL then
			return
		end
		scanElapsed = 0
		ProcessSpellBookChange(true)
	end)
end

local function OnSpellButtonEnter(self)
	local info = self.spellInfo
	if not info then
		return
	end
	GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
	local bookIndex = FindSpellBookIndexByName(info.pickup or info.name)
	if bookIndex then
		GameTooltip:SetSpell(bookIndex, BOOKTYPE_SPELL)
	else
		GameTooltip:SetText(info.name or "")
	end
	GameTooltip:Show()
end

local function OnSpellButtonLeave()
	GameTooltip:Hide()
end

local function OnSpellButtonClick(self, button)
	if button ~= "RightButton" then
		return
	end
	local info = self.spellInfo
	if not info or not info.name then
		return
	end
	dismissed[info.name] = true
	pendingPopup[info.name] = nil
	Debug("右键关闭", info.name)
	RefreshPopup()
end

local function OnSpellButtonDragStart(self)
	SnapButton(self)
	TryPickupSpell(self.spellInfo)
end

local function CreateSpellButton(parent, index)
	local btn = CreateFrame("Button", "ElvUI_Banbi_RuneSpellBtn" .. index, parent)
	btn:SetWidth(ICON_SIZE)
	btn:SetHeight(ICON_SIZE)
	btn:RegisterForClicks("RightButtonUp")
	btn:RegisterForDrag("LeftButton")
	btn:SetScript("OnClick", OnSpellButtonClick)
	btn:SetScript("OnDragStart", OnSpellButtonDragStart)
	btn:SetScript("OnEnter", OnSpellButtonEnter)
	btn:SetScript("OnLeave", OnSpellButtonLeave)

	local icon = btn:CreateTexture(nil, "ARTWORK")
	icon:SetAllPoints(btn)
	icon:SetTexture(QUESTION_ICON)
	btn.icon = icon

	btn:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
	ApplyButtonSkin(btn)
	btn:Hide()
	return btn
end

local function EnsurePopup()
	if popup then
		return popup
	end

	popup = CreateFrame("Frame", "ElvUI_Banbi_RuneSpellPopup", UIParent)
	popup:SetFrameStrata("DIALOG")
	popup:SetClampedToScreen(true)
	popup:SetMovable(true)
	popup:EnableMouse(true)
	popup:RegisterForDrag("LeftButton")
	popup:SetScript("OnDragStart", function(self)
		if InCombatLockdown and InCombatLockdown() then
			return
		end
		self:StartMoving()
	end)
	popup:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		PersistPosition()
	end)
	popup:Hide()

	ApplyPosition()

	popup.title = popup:CreateFontString(nil, "OVERLAY")
	popup.title:SetFont(STANDARD_TEXT_FONT, 12, "OUTLINE")
	popup.title:SetPoint("TOP", popup, "TOP", 0, -PAD)
	popup.title:SetText(L["Newly learned skills"] or "新学习的技能")
	popup.title:SetTextColor(1, 0.82, 0)

	for i = 1, MAX_BUTTONS do
		buttons[i] = CreateSpellButton(popup, i)
	end
	return popup
end

local function OnEvent(_, event, ...)
	if not enabled then
		return
	end

	if event == "ACTIONBAR_SLOT_CHANGED" then
		if next(pendingPopup) then
			RefreshPopup()
		end
	elseif event == "PLAYER_EQUIPMENT_CHANGED" or event == "EQUIPMENT_SWAP_FINISHED" then
		StartSpellWatch(event)
	elseif event == "LEARNED_SPELL_IN_TAB" then
		local spellID = ...
		if spellID and GetSpellInfo then
			RememberLearnedSpell(GetSpellInfo(spellID))
		end
		StartSpellWatch(event)
	elseif event == "SPELLS_CHANGED" then
		local watching = watchUntil > 0 and GetTime() <= watchUntil
		ProcessSpellBookChange(watching)
	elseif event == "CHAT_MSG_SYSTEM" or event == "CHAT_MSG_SKILL" then
		local msg = ...
		if IsLearnedSpellMessage(msg) then
			RememberLearnedSpell(ParseLearnedSpellName(msg))
			Debug("聊天学会", StripColors(msg) or msg)
			StartSpellWatch(event)
		end
	elseif event == "PLAYER_ENTERING_WORLD" then
		enteredWorldAt = GetTime()
		WipeTable(pendingPopup)
		WipeTable(pendingLearn)
		WipeTable(dismissed)
		recentAdds = {}
		WipeTable(appeared)
		snapshotReady = false
		spellSnap = ScanSpellBook()
		snapshotReady = true
		StopWatch()
		for i = 1, MAX_BUTTONS do
			HideSpellButton(buttons[i])
		end
		if popup then
			popup:Hide()
		end
		Debug("进入世界，同步技能书")
	elseif event == "PLAYER_LOGIN" then
		spellSnap = ScanSpellBook()
		snapshotReady = true
	end
end

function RuneActionBar:Enable()
	if enabled then
		return
	end
	if not initialized then
		self:Initialize()
	end
	enabled = true
	EnsurePopup()
	ApplyPosition()
	if eventFrame then
		eventFrame:RegisterEvent("ACTIONBAR_SLOT_CHANGED")
		eventFrame:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
		eventFrame:RegisterEvent("EQUIPMENT_SWAP_FINISHED")
		eventFrame:RegisterEvent("SPELLS_CHANGED")
		eventFrame:RegisterEvent("LEARNED_SPELL_IN_TAB")
		eventFrame:RegisterEvent("CHAT_MSG_SYSTEM")
		eventFrame:RegisterEvent("CHAT_MSG_SKILL")
		eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
		eventFrame:RegisterEvent("PLAYER_LOGIN")
	end
	spellSnap = ScanSpellBook()
	snapshotReady = true
	WipeTable(pendingPopup)
	WipeTable(pendingLearn)
	WipeTable(dismissed)
	WipeTable(appeared)
	recentAdds = {}
	RefreshPopup()
end

function RuneActionBar:Disable()
	if not enabled then
		return
	end
	enabled = false
	StopWatch()
	WipeTable(pendingPopup)
	WipeTable(pendingLearn)
	WipeTable(dismissed)
	WipeTable(appeared)
	recentAdds = {}
	if eventFrame then
		eventFrame:UnregisterAllEvents()
	end
	for i = 1, MAX_BUTTONS do
		HideSpellButton(buttons[i])
	end
	if popup then
		popup:Hide()
	end
end

function RuneActionBar:IsEnabled()
	return enabled
end

function RuneActionBar:Initialize()
	if initialized then
		return
	end
	initialized = true
	eventFrame = CreateFrame("Frame")
	eventFrame:SetScript("OnEvent", OnEvent)
	EnsurePopup()
end

function RuneActionBar:Dump()
	PrintMsg(enabled and "状态: 开启" or "状态: 关闭")
	local pendingCount = 0
	for name, info in pairs(pendingPopup) do
		pendingCount = pendingCount + 1
		print(string.format("  待分配: %s pickup=%s", name, tostring(info.pickup)))
	end
	if pendingCount == 0 then
		print("  （当前没有待拖放的符文技能）")
	end
	local known = 0
	for _ in pairs(spellSnap) do
		known = known + 1
	end
	print("  技能书条目: " .. known)
end

local function HandleRuneSlash(msg)
	if not addon:IsFeatureEnabled(KEY) then
		PrintMsg("功能未启用。")
		return
	end
	local input = msg and msg:match("^%s*(.-)%s*$") or ""
	input = string.lower(input)
	if input == "debug" then
		debugMode = not debugMode
		PrintMsg("调试: " .. (debugMode and "开" or "关"))
	elseif input == "dump" or input == "status" then
		RuneActionBar:Dump()
	else
		PrintMsg("/bbrune dump|debug")
	end
end

local function RegisterSlash()
	if slashRegistered then return end
	SLASH_banbiRUNE1 = "/bbrune"
	SLASH_banbiRUNE2 = "/bbrunes"
	SlashCmdList.banbiRUNE = HandleRuneSlash
	if hash_SlashCmdList then
		hash_SlashCmdList["/bbrune"] = nil
		hash_SlashCmdList["/bbrunes"] = nil
	end
	slashRegistered = true
end

local function OnEnable()
	RuneActionBar:Initialize()
	RegisterSlash()
	RuneActionBar:Enable()
end

local function OnDisable()
	RuneActionBar:Disable()
end

addon:RegisterFeature(KEY, {
	category = "combat",
	default = true,
	label = function() return L["Rune Action Bar Restore"] end,
	desc = function()
		return L["Show newly available rune spells after gear swaps so you can drag them to the action bar."]
	end,
	OnEnable = OnEnable,
	OnDisable = OnDisable,
	BuildOptions = function(section, C)
		C:AddDescription(section, L["After equipping a rune, new spells pop up. Left-drag to the action bar, right-click to hide."]
			or "装上符文后若出现新技能会弹出图标。左键拖到动作条，右键关闭。")
	end,
})

addon.RuneActionBar = RuneActionBar
