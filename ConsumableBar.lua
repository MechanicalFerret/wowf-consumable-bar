local ADDON, ns = ...

local CATEGORIES = { "wellFed", "food", "water", "bandage", "healthPotion", "manaPotion", "rejuvPotion", "healthstone", "racial" }
local LABELS = {
	wellFed = "Well Fed Food",
	food = "Food",
	water = "Water",
	bandage = "Bandage",
	healthPotion = "Healing Potion",
	manaPotion = "Mana Potion",
	rejuvPotion = "Rejuvenation Potion",
	healthstone = "Healthstone",
	racial = "Racial abilities",
}
local EMPTY_ICON = "Interface\\Icons\\INV_Misc_QuestionMark"

local DEFAULTS = {
	direction = "LTR", -- LTR: grows right, anchored on its left edge; RTL: grows left, anchored on its right edge
	size = 36,
	spacing = 4,
	scale = 1,
	locked = true,
	hideEmpty = true,
	showCount = true,
	showTooltip = true,
	wellFedMode = "DIM", -- while Well Fed: DIM (dim + time left), HIDE (hide the button), OFF (ignore)
	stackPref = "SMALL", -- tie between equal items: SMALL uses up the smaller stack first, LARGE the larger
	preferMage = true, -- conjured food and water beat any other food and water
	show = { wellFed = true, food = true, water = true, bandage = true, healthPotion = true, manaPotion = true, rejuvPotion = true, healthstone = true, racial = true },
	pos = { 0, -200 }, -- anchor edge: x, y from the screen centre, in UIParent units
}

-- Healthstones, weakest to strongest (talent-improved ranks sit above their base rank)
local HEALTHSTONES = {
	5512, 19004, 19005,
	5511, 19006, 19007,
	5509, 19008, 19009,
	5510, 19010, 19011,
	9421, 19012, 19013,
	22103, 22104, 22105,
	36889, 36890, 36891, 36892,
}
local HEALTHSTONE_RANK = {}
for rank, id in ipairs(HEALTHSTONES) do HEALTHSTONE_RANK[id] = rank end

-- Warlock "Create Healthstone" ranks, strongest first (unknown ids are simply skipped)
local CREATE_HEALTHSTONE = { 47879, 47878, 27230, 11730, 11729, 5699, 6202, 6201 }
-- Racial abilities that restore something (Forsaken, Trolls, Skyelf). Looked up by name, then
-- confirmed against the spellbook, so no spell ids are needed.
local RACIALS = { "Cannibalize", "Rapid Regeneration", "Read Leyline" }
-- Skyelf Windstones: Rejuvenation-slot items that only work in Zephras Isle, so they are
-- matched by item id and only offered while you are in that zone.
local WINDSTONES = { [255663] = true }
local WINDSTONE_ZONE = "Zephras Isle"
local lastInZone
local function InWindstoneZone()
	return GetRealZoneText() == WINDSTONE_ZONE or GetZoneText() == WINDSTONE_ZONE
end
local CREATE_TINT = { 0.6, 0.45, 1 }
local CLASS = select(2, UnitClass("player"))
local IS_WARLOCK = CLASS == "WARLOCK"
-- Warriors and Rogues have no mana at all (druid forms don't count), so these never show
local HIDDEN = {}
if CLASS == "WARRIOR" or CLASS == "ROGUE" then
	HIDDEN.water, HIDDEN.manaPotion = true, true
end

local CLASS_CONSUMABLE, SUB_GENERIC, SUB_POTION, SUB_FOOD, SUB_BANDAGE = 0, 0, 1, 5, 7

local GetItemInfoInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetItemCount = (C_Item and C_Item.GetItemCount) or GetItemCount
local GetItemCooldown = (C_Item and C_Item.GetItemCooldown) or GetItemCooldown
local function SpellTexture(id)
	return (C_Spell and C_Spell.GetSpellTexture and C_Spell.GetSpellTexture(id)) or (GetSpellTexture and GetSpellTexture(id))
end
local function SpellIDByName(name)
	if C_Spell and C_Spell.GetSpellInfo then
		local info = C_Spell.GetSpellInfo(name)
		return info and info.spellID
	end
	return select(7, GetSpellInfo(name))
end
local function SpellKnown(id)
	if IsPlayerSpell then return IsPlayerSpell(id) end
	return IsSpellKnown and IsSpellKnown(id)
end
local function SpellCooldown(id)
	if C_Spell and C_Spell.GetSpellCooldown then
		local info = C_Spell.GetSpellCooldown(id)
		if info then return info.startTime, info.duration end
		return
	end
	return GetSpellCooldown(id)
end
local NumSlots = (C_Container and C_Container.GetContainerNumSlots) or GetContainerNumSlots
local function SlotItemID(bag, slot)
	if C_Container and C_Container.GetContainerItemInfo then
		local info = C_Container.GetContainerItemInfo(bag, slot)
		return info and info.itemID
	end
	return GetContainerItemID and GetContainerItemID(bag, slot)
end

local db
local bar
local buttons = {}
local slots = {} -- category -> itemID of the current best
local minLevels = {} -- itemID -> required level, cached once the client knows the item
local createSpell -- warlock fallback for the healthstone slot
local racialSpell -- first known racial from RACIALS
local misses = {} -- itemID -> failed tooltip reads
local analysis = {} -- itemID -> { food=, water=, hp=, mp= } (false when not a candidate)
local needsLayout, needsRetry = false, false
local editMode = false
local selected, ignoreClear = false, false -- Edit Mode style selection (declared early: Layout reads it)

local function Movable() return editMode or not db.locked end

ns.CATEGORIES, ns.LABELS, ns.DEFAULTS, ns.HIDDEN = CATEGORIES, LABELS, DEFAULTS, HIDDEN

local function CopyDefaults(dst, src)
	for k, v in pairs(src) do
		if type(v) == "table" then
			if type(dst[k]) ~= "table" then dst[k] = {} end
			CopyDefaults(dst[k], v)
		elseif dst[k] == nil then
			dst[k] = v
		end
	end
end

---------------------------------------------------------------------------
-- Item analysis (tooltip based so every food, drink and potion tier works)
---------------------------------------------------------------------------
local scanTip = CreateFrame("GameTooltip", "ConsumableBarScanTip", UIParent, "GameTooltipTemplate")

local function ParseUseLine(text, subclass, out)
	text = text:gsub("(%d),(%d)", "%1%2") -- "1,344" -> "1344"
	if subclass == SUB_FOOD or subclass == SUB_GENERIC then
		local h, m = text:match("Restores (%d+) health and (%d+) mana over")
		if h then
			out.food, out.water = tonumber(h), tonumber(m)
			return
		end
		h = text:match("Restores (%d+) health over")
		m = text:match("Restores (%d+) mana over")
		if h then out.food = tonumber(h) end
		if m then out.water = tonumber(m) end
	elseif subclass == SUB_BANDAGE then
		local n = text:match("Heals (%d+) damage over")
		if n then out.bandage = tonumber(n) end
	elseif subclass == SUB_POTION and not text:find(" over ", 1, true) then
		local lo, hi = text:match("(%d+) to (%d+) health and mana")
		if lo then
			local avg = (tonumber(lo) + tonumber(hi)) / 2
			out.hp, out.mp = avg, avg
			return
		end
		lo, hi = text:match("(%d+) to (%d+) health")
		if lo then
			out.hp = (tonumber(lo) + tonumber(hi)) / 2
		else
			lo = text:match("Restores (%d+) health")
			if lo then out.hp = tonumber(lo) end
		end
		lo, hi = text:match("(%d+) to (%d+) mana")
		if lo then
			out.mp = (tonumber(lo) + tonumber(hi)) / 2
		else
			lo = text:match("Restores (%d+) mana")
			if lo then out.mp = tonumber(lo) end
		end
	end
end

local function Analyze(id)
	local cached = analysis[id]
	if cached ~= nil then return cached end

	local _, _, _, _, _, class, subclass = GetItemInfoInstant(id)
	if class == nil then
		needsRetry = true
		return false
	end
	if class ~= CLASS_CONSUMABLE or (subclass ~= SUB_POTION and subclass ~= SUB_FOOD and subclass ~= SUB_BANDAGE and subclass ~= SUB_GENERIC) then
		analysis[id] = false
		return false
	end

	-- At login the item cache is cold and the tooltip is only a placeholder. Don't
	-- analyse (or cache a "not a candidate" result) until the client has the item.
	if not GetItemInfo(id) then
		needsRetry = true
		return false
	end

	scanTip:SetOwner(UIParent, "ANCHOR_NONE")
	scanTip:ClearLines()
	scanTip:SetHyperlink("item:" .. id)
	local lines = scanTip:NumLines()
	if lines == 0 then
		needsRetry = true
		return false
	end

	local out = {}
	for i = 2, lines do
		local fs = _G["ConsumableBarScanTipTextLeft" .. i]
		local text = fs and fs:GetText()
		if text then
			if text:find("Use:", 1, true) then
				ParseUseLine(text, subclass, out)
				if text:lower():find("well fed", 1, true) then out.wellFed = true end
			elseif text == "Conjured Item" then
				out.conjured = true
			end
		end
	end
	if not (out.food or out.water or out.bandage or out.hp or out.mp) then
		-- the tooltip may not be complete yet: only give up on the item after a few tries
		misses[id] = (misses[id] or 0) + 1
		if misses[id] < 4 then
			needsRetry = true
			return false
		end
		out = false
	end
	analysis[id] = out
	return out
end

-- Bag contents -> the best item per category
local function ScanItems()
	needsRetry = false
	local best = {}
	local function consider(cat, id, value)
		local cur = best[cat]
		-- Value already includes the Mage and Well Fed bonuses, so those win first.
		-- Only on an exact tie does stack size decide (smaller first unless set to LARGE).
		local better = not cur or value > cur.value
		if not better and value == cur.value then
			local n, curN = GetItemCount(id) or 0, GetItemCount(cur.id) or 0
			better = db.stackPref == "LARGE" and n > curN or db.stackPref ~= "LARGE" and n < curN
		end
		if better then best[cat] = { id = id, value = value } end
	end

	local playerLevel = UnitLevel("player")
	local seen = {}
	for bag = 0, (NUM_BAG_SLOTS or 4) do
		for slot = 1, (NumSlots(bag) or 0) do
			local id = SlotItemID(bag, slot)
			if id and not seen[id] then
				seen[id] = true
				local rank = HEALTHSTONE_RANK[id]
				local windstone = WINDSTONES[id] and InWindstoneZone()
				local info = not rank and not WINDSTONES[id] and Analyze(id)
				if rank or info or windstone then
					local minLevel = minLevels[id]
					if not minLevel then
						local name, _, _, _, level = GetItemInfo(id)
						if name then
							minLevel = level or 0
							minLevels[id] = minLevel
						else
							needsRetry = true
						end
					end
					if minLevel and minLevel <= playerLevel then
						if windstone then
							-- usable here and nowhere else, so it outranks any ordinary rejuvenation potion
							consider("rejuvPotion", id, 1e9)
						elseif rank then
							consider("healthstone", id, rank)
						else
							-- conjured (mage) food and water outrank everything else when preferred
							local bonus = (db.preferMage and info.conjured) and 1e9 or 0
							-- Well Fed food has its own button; with that button off it is ordinary food
							if info.food then consider(info.wellFed and db.show.wellFed and "wellFed" or "food", id, info.food + bonus) end
							if info.water and not HIDDEN.water then consider("water", id, info.water + bonus) end
							if info.bandage then consider("bandage", id, info.bandage) end
							if info.hp and info.mp then
								-- restores both: its own slot, not a healing or mana potion
								consider("rejuvPotion", id, info.hp + info.mp)
							elseif info.hp then
								consider("healthPotion", id, info.hp)
							elseif info.mp and not HIDDEN.manaPotion then
								consider("manaPotion", id, info.mp)
							end
						end
					end
				end
			end
		end
	end

	for _, cat in ipairs(CATEGORIES) do
		slots[cat] = best[cat] and best[cat].id or nil
	end
end

-- Spellbook -> racial ability and the warlock's Create Healthstone fallback
local function ScanSpells()
	racialSpell = nil
	for _, name in ipairs(RACIALS) do
		local id = SpellIDByName(name)
		if id and SpellKnown(id) then
			racialSpell = id
			break
		end
	end

	createSpell = nil
	if IS_WARLOCK then
		for _, id in ipairs(CREATE_HEALTHSTONE) do
			if SpellKnown(id) then
				createSpell = id
				break
			end
		end
	end
end

---------------------------------------------------------------------------
-- Bar
---------------------------------------------------------------------------
-- The bar is anchored by one edge (left when growing right, right when growing left)
-- so adding or removing buttons only extends the free side.
local function AnchorPoint() return db.direction == "RTL" and "RIGHT" or "LEFT" end

local function ApplyPosition()
	local x, y = db.pos[1], db.pos[2]
	local scale = bar:GetScale()
	bar:ClearAllPoints()
	bar:SetPoint(AnchorPoint(), UIParent, "CENTER", x / scale, y / scale)
end

-- Reads the anchor edge's current screen position into db.pos
local function CapturePosition()
	local edge = db.direction == "RTL" and bar:GetRight() or bar:GetLeft()
	local _, cy = bar:GetCenter()
	if not edge then return end
	local ratio = bar:GetEffectiveScale() / UIParent:GetEffectiveScale()
	db.pos = {
		edge * ratio - UIParent:GetWidth() / 2,
		cy * ratio - UIParent:GetHeight() / 2,
	}
end

local function SavePosition()
	CapturePosition()
	ApplyPosition()
end

-- When the Well Fed buff runs out: nil without the buff, 0 when it has no timer
local function WellFedExpiry()
	for i = 1, 64 do
		local name, expires
		if C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
			local d = C_UnitAuras.GetAuraDataByIndex("player", i, "HELPFUL")
			if d then name, expires = d.name, d.expirationTime end
		else
			local n, _, _, _, _, e = UnitBuff("player", i)
			name, expires = n, e
		end
		if not name then return end
		if name == "Well Fed" then return expires or 0 end
	end
end
local lastExpiry

local function FormatTime(sec)
	if sec >= 3600 then return string.format("%dh", math.ceil(sec / 3600)) end
	if sec >= 60 then return string.format("%dm", math.ceil(sec / 60)) end
	return string.format("%d", math.max(sec, 0))
end

-- DIM mode: dims the Well Fed button while the buff is up and shows its time left
local function ApplyWellFed(b)
	if InCombatLockdown() or not b.itemID then return end
	local expires = db.wellFedMode == "DIM" and WellFedExpiry()
	b.icon:SetAlpha(expires and 0.45 or 1)
	b.timer:SetText(expires and expires > 0 and FormatTime(expires - GetTime()) or "")
end

local function CreateButton(cat)
	local b = CreateFrame("Button", "ConsumableBarButton" .. cat, bar, "SecureActionButtonTemplate")
	b.category = cat
	b:RegisterForClicks("AnyUp", "AnyDown")
	b:SetAttribute("type", "item")

	b.icon = b:CreateTexture(nil, "BACKGROUND")
	b.icon:SetAllPoints()
	b.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)

	b.count = b:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
	b.count:SetPoint("BOTTOMRIGHT", -2, 2)

	b.cooldown = CreateFrame("Cooldown", nil, b, "CooldownFrameTemplate")
	b.cooldown:SetAllPoints()

	if cat == "wellFed" then
		b.timer = b:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
		b.timer:SetPoint("TOP", 0, -3)
		local acc = 0
		b:SetScript("OnUpdate", function(self, elapsed)
			acc = acc + elapsed
			if acc < 1 then return end
			acc = 0
			ApplyWellFed(self)
		end)
	end

	-- same border, pressed and hover textures as the stock action buttons
	b:SetNormalTexture("Interface\\Buttons\\UI-Quickslot2")
	b:SetPushedTexture("Interface\\Buttons\\UI-Quickslot-Depress")
	b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
	b:GetPushedTexture():SetAllPoints()

	b:SetScript("OnEnter", function(self)
		if not db.showTooltip then return end
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		if self.itemID then
			GameTooltip:SetHyperlink("item:" .. self.itemID)
		elseif self.spellID then
			GameTooltip:SetSpellByID(self.spellID)
		else
			GameTooltip:SetText(LABELS[self.category])
			GameTooltip:AddLine("None in your bags.", 0.7, 0.7, 0.7)
		end
		GameTooltip:Show()
	end)
	b:SetScript("OnLeave", function() GameTooltip:Hide() end)

	-- Using a bar item or ability in combat is the one thing allowed to update the bar.
	-- Protected so a restricted cooldown or count value can never raise an error.
	b:HookScript("PostClick", function(self)
		if InCombatLockdown() then
			C_Timer.After(0.2, function() pcall(ns.UpdateButton, self) end)
		end
	end)
	return b
end

local function UpdateCooldown(b)
	local start, duration
	if b.itemID then
		start, duration = GetItemCooldown(b.itemID)
	elseif b.spellID then
		start, duration = SpellCooldown(b.spellID)
	else
		return
	end
	if start and duration and duration > 0 then
		b.cooldown:SetCooldown(start, duration)
	else
		b.cooldown:Clear()
	end
end

local function UpdateButton(b)
	local id = b.itemID
	if id then
		local _, _, _, _, icon = GetItemInfoInstant(id)
		b.icon:SetTexture(icon)
		b.icon:SetVertexColor(1, 1, 1)
		b.icon:SetDesaturated(false)
		b.icon:SetAlpha(1)
		local n = db.showCount and GetItemCount(id) or 0
		b.count:SetText(n > 1 and n or "")
	elseif b.spellID then
		b.icon:SetTexture(SpellTexture(b.spellID))
		-- the healthstone "create" button is tinted; a racial shows its normal icon
		if b.category == "healthstone" then
			b.icon:SetDesaturated(true)
			b.icon:SetVertexColor(unpack(CREATE_TINT))
		else
			b.icon:SetDesaturated(false)
			b.icon:SetVertexColor(1, 1, 1)
		end
		b.icon:SetAlpha(1)
		b.count:SetText("")
	else
		b.icon:SetTexture(EMPTY_ICON)
		b.icon:SetVertexColor(1, 1, 1)
		b.icon:SetDesaturated(true)
		b.icon:SetAlpha(0.4)
		b.count:SetText("")
		b.cooldown:Clear()
		if b.timer then b.timer:SetText("") end
		return
	end
	if b.timer then ApplyWellFed(b) end
	UpdateCooldown(b)
end

ns.UpdateButton = UpdateButton

-- What a click does: cast the spell, bandage a friendly target (else yourself), or use the item
local function SetClickAttributes(b)
	for _, a in ipairs({ "type", "spell", "item", "macrotext" }) do b:SetAttribute(a, nil) end
	if b.spellID then
		b:SetAttribute("type", "spell")
		b:SetAttribute("spell", b.spellID)
	elseif b.itemID and b.category == "bandage" then
		b:SetAttribute("type", "macro")
		b:SetAttribute("macrotext", "/use [@target,help,nodead][@player] item:" .. b.itemID)
	elseif b.itemID then
		b:SetAttribute("type", "item")
		b:SetAttribute("item", "item:" .. b.itemID)
	end
end

-- HIDE mode: the Well Fed button leaves the bar while the buff is up
local function WellFedHidden()
	return db.wellFedMode == "HIDE" and not Movable() and WellFedExpiry() ~= nil
end

-- Resizes, repositions and re-targets the secure buttons. Protected, so never in combat.
local function Layout()
	if InCombatLockdown() then
		needsLayout = true
		return
	end
	needsLayout = false

	local size, spacing = db.size, db.spacing
	bar:SetScale(db.scale)
	ApplyPosition()

	local shown = 0
	local hideWellFed = WellFedHidden()
	for _, cat in ipairs(CATEGORIES) do
		local b = buttons[cat]
		b.itemID = slots[cat]
		if cat == "healthstone" then
			b.spellID = not b.itemID and createSpell or nil
		else
			b.spellID = cat == "racial" and racialSpell or nil
		end
		-- the racial slot only ever appears when you actually have one
		local visible = db.show[cat] and not HIDDEN[cat] and (b.itemID or b.spellID or (not db.hideEmpty and cat ~= "racial"))
			and not (cat == "wellFed" and hideWellFed)
		if visible then
			local offset = shown * (size + spacing)
			b:ClearAllPoints()
			if db.direction == "RTL" then
				b:SetPoint("TOPRIGHT", bar, "TOPRIGHT", -offset, 0)
			else
				b:SetPoint("TOPLEFT", bar, "TOPLEFT", offset, 0)
			end
			b:SetSize(size, size)
			local border = b:GetNormalTexture()
			border:ClearAllPoints()
			border:SetPoint("CENTER", 0, -size / 36)
			border:SetSize(size * 64 / 36, size * 64 / 36)
			SetClickAttributes(b)
			b:Show()
			shown = shown + 1
			UpdateButton(b)
		else
			b:Hide()
			SetClickAttributes(b) -- a hidden button must not keep a stale action
		end
	end

	local n = math.max(shown, 1)
	bar:SetSize(n * size + (n - 1) * spacing, size)
	bar.overlay:SetShown(Movable())
	if not Movable() and selected then ns.SetSelected(false) end
	bar:SetShown(shown > 0 or Movable())
end

-- What is on the bar, so an unchanged bar skips the re-layout
local lastSignature
local function Signature()
	local t = {}
	for i, cat in ipairs(CATEGORIES) do t[i] = tostring(slots[cat] or "-") end
	t[#t + 1] = tostring(racialSpell)
	t[#t + 1] = tostring(createSpell)
	t[#t + 1] = tostring(WellFedHidden())
	return table.concat(t, ",")
end

local retries = 0
-- items / spells: which scans to redo
local function Refresh(items, spells)
	-- nothing touches bags, tooltips or cooldowns in combat; PLAYER_REGEN_ENABLED re-runs this
	if InCombatLockdown() then return end
	if items then ScanItems() end
	if spells then ScanSpells() end
	local sig = Signature()
	if sig ~= lastSignature or needsLayout then
		lastSignature = sig
		Layout()
	else
		for _, cat in ipairs(CATEGORIES) do
			local b = buttons[cat]
			if b:IsShown() then UpdateButton(b) end
		end
	end
	if needsRetry and retries < 15 then
		retries = retries + 1
		C_Timer.After(1, function() ns.Refresh(true, false) end)
	elseif not needsRetry then
		retries = 0
	end
end

-- Debounced; no arguments rescans everything
local pending, pendingItems, pendingSpells
function ns.Refresh(items, spells)
	if not db or InCombatLockdown() then return end
	if items == nil and spells == nil then items, spells = true, true end
	pendingItems = pendingItems or items
	pendingSpells = pendingSpells or spells
	if pending then return end
	pending = true
	C_Timer.After(0.1, function()
		pending = false
		local i, sp = pendingItems, pendingSpells
		pendingItems, pendingSpells = nil, nil
		Refresh(i, sp)
	end)
end

-- Settings changes: re-layout only, items stay the same
function ns.ApplySettings()
	if db then Layout() end
end

function ns.GetDB() return db end

-- Switches the growth direction without moving the bar on screen
function ns.SetDirection(dir)
	if db.direction == dir then return end
	if InCombatLockdown() then
		print("Consumable Bar: can't change direction in combat.")
		return
	end
	db.direction = dir
	CapturePosition()
	Layout()
end

function ns.ResetPosition()
	db.pos = { DEFAULTS.pos[1], DEFAULTS.pos[2] }
	if bar then ApplyPosition() end
end

function ns.SetLocked(locked)
	db.locked = locked and true or false
	Layout()
end

local function UpdateCooldowns()
	if InCombatLockdown() then return end
	for _, cat in ipairs(CATEGORIES) do
		local b = buttons[cat]
		if b:IsShown() then UpdateCooldown(b) end
	end
end

-- Edit Mode style highlight: blue when available, gold when selected (opens the settings dialog)

function ns.SetSelected(sel)
	selected = sel and true or false
	local o = bar.overlay
	local r, g, b = 0.4, 0.7, 1
	if selected then r, g, b = 1, 0.82, 0 end
	o.fill:SetColorTexture(0.25, 0.55, 1, selected and 0.45 or 0.3)
	for _, e in ipairs(o.edges) do e:SetColorTexture(r, g, b, 1) end
	if selected then
		if EditModeManagerFrame and EditModeManagerFrame.ClearSelectedSystem then
			ignoreClear = true
			pcall(EditModeManagerFrame.ClearSelectedSystem, EditModeManagerFrame)
			ignoreClear = false
		end
		if ns.ShowEditDialog then ns.ShowEditDialog(bar) end
	elseif ns.HideEditDialog then
		ns.HideEditDialog()
	end
end

local function Build()
	bar = CreateFrame("Frame", "ConsumableBarFrame", UIParent)
	bar:SetMovable(true)
	bar:SetClampedToScreen(true)
	bar:SetFrameStrata("MEDIUM")

	-- Covers the buttons while the bar is movable so dragging never uses an item
	local o = CreateFrame("Frame", nil, bar)
	o:SetPoint("TOPLEFT", -3, 3)
	o:SetPoint("BOTTOMRIGHT", 3, -3)
	o:SetFrameLevel(bar:GetFrameLevel() + 20)
	o:EnableMouse(true)
	o:RegisterForDrag("LeftButton")
	o:Hide()
	o.fill = o:CreateTexture(nil, "OVERLAY")
	o.fill:SetAllPoints()
	o.edges = {}
	for i, p in ipairs({ { "TOPLEFT", "TOPRIGHT", true }, { "BOTTOMLEFT", "BOTTOMRIGHT", true },
		{ "TOPLEFT", "BOTTOMLEFT" }, { "TOPRIGHT", "BOTTOMRIGHT" } }) do
		local e = o:CreateTexture(nil, "OVERLAY")
		e:SetPoint(p[1])
		e:SetPoint(p[2])
		if p[3] then e:SetHeight(2) else e:SetWidth(2) end
		o.edges[i] = e
	end
	local label = o:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	label:SetPoint("CENTER")
	label:SetText("Consumable Bar")
	o:SetScript("OnMouseDown", function() ns.SetSelected(true) end)
	o:SetScript("OnDragStart", function()
		ns.SetSelected(true)
		if not InCombatLockdown() then bar:StartMoving() end
	end)
	o:SetScript("OnDragStop", function()
		bar:StopMovingOrSizing()
		if not InCombatLockdown() then SavePosition() end
	end)
	bar.overlay = o
	ns.SetSelected(false)

	for _, cat in ipairs(CATEGORIES) do buttons[cat] = CreateButton(cat) end
	ApplyPosition()

	-- Show the drag overlay whenever the game's Edit Mode is open
	if EditModeManagerFrame then
		local function sync(active)
			editMode = active
			Layout()
		end
		hooksecurefunc(EditModeManagerFrame, "EnterEditMode", function() sync(true) end)
		hooksecurefunc(EditModeManagerFrame, "ExitEditMode", function() sync(false) end)
		if EditModeManagerFrame.ClearSelectedSystem then
			-- another Edit Mode element was picked
			hooksecurefunc(EditModeManagerFrame, "ClearSelectedSystem", function()
				if selected and not ignoreClear then ns.SetSelected(false) end
			end)
		end
		if EditModeManagerFrame.IsEditModeActive and EditModeManagerFrame:IsEditModeActive() then editMode = true end
	end
end

local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:SetScript("OnEvent", function(_, event, arg1)
	if event == "ADDON_LOADED" then
		if arg1 ~= ADDON then return end
		ConsumableBarDB = ConsumableBarDB or {}
		db = ConsumableBarDB
		CopyDefaults(db, DEFAULTS)
		events:UnregisterEvent("ADDON_LOADED")
		Build()
		-- pcall: an event this client doesn't know must not stop the rest registering
		for _, e in ipairs({
			"PLAYER_ENTERING_WORLD", "PLAYER_LEVEL_UP", "PLAYER_REGEN_ENABLED",
			"GET_ITEM_INFO_RECEIVED", "BAG_UPDATE_COOLDOWN", "SPELL_UPDATE_COOLDOWN", "SPELLS_CHANGED",
			"ZONE_CHANGED_NEW_AREA", "ZONE_CHANGED_INDOORS", "ZONE_CHANGED",
			"BAG_UPDATE_DELAYED", -- fires once after any change to what is in the bags
		}) do
			pcall(events.RegisterEvent, events, e)
		end
		if events.RegisterUnitEvent then
			pcall(events.RegisterUnitEvent, events, "UNIT_AURA", "player")
		else
			pcall(events.RegisterEvent, events, "UNIT_AURA")
		end
		if ns.BuildOptions then ns.BuildOptions() end
	elseif event == "BAG_UPDATE_COOLDOWN" or event == "SPELL_UPDATE_COOLDOWN" then
		UpdateCooldowns()
	elseif event == "ZONE_CHANGED_NEW_AREA" or event == "ZONE_CHANGED_INDOORS" or event == "ZONE_CHANGED" then
		-- these fire constantly while travelling: only rescan when we cross into or out of the Windstone zone
		local inZone = InWindstoneZone()
		if inZone ~= lastInZone then
			lastInZone = inZone
			ns.Refresh(true, false)
		end
	elseif event == "UNIT_AURA" then
		-- only the Well Fed buff matters (combat is handled on leaving it)
		if arg1 == "player" and not InCombatLockdown() then
			local expires = WellFedExpiry()
			if expires ~= lastExpiry then
				lastExpiry = expires
				ns.Refresh(false, false)
			end
		end
	elseif event == "BAG_UPDATE_DELAYED" then
		ns.Refresh(true, false)
	elseif event == "SPELLS_CHANGED" then
		ns.Refresh(false, true)
	elseif event == "GET_ITEM_INFO_RECEIVED" then
		-- only matters while we are waiting on item data
		if needsRetry then ns.Refresh(true, false) end
	else
		-- login, level up, leaving combat: rescan everything
		if event == "PLAYER_ENTERING_WORLD" then
			-- bags and item data can still be filling in right after login
			C_Timer.After(3, ns.Refresh)
		end
		ns.Refresh()
	end
end)

function ns.Debug()
	local function p(...) print("|cff33ff99CBar:|r", ...) end
	p("retry pending:", tostring(needsRetry), "retries:", retries, "level:", UnitLevel("player"))
	for _, cat in ipairs(CATEGORIES) do
		p(cat, "->", tostring(slots[cat]), cat == "healthstone" and ("spell " .. tostring(createSpell)) or "",
			cat == "racial" and ("spell " .. tostring(racialSpell)) or "")
	end
	local seen = {}
	for bag = 0, (NUM_BAG_SLOTS or 4) do
		for slot = 1, (NumSlots(bag) or 0) do
			local id = SlotItemID(bag, slot)
			if id and not seen[id] then
				seen[id] = true
				local _, _, _, _, _, class, sub = GetItemInfoInstant(id)
				if class == CLASS_CONSUMABLE or HEALTHSTONE_RANK[id] or class == nil then
					local a = analysis[id]
					local r = a == nil and "NOT ANALYSED" or (a == false and "rejected" or
						string.format("food=%s water=%s bandage=%s hp=%s mp=%s conj=%s wf=%s", tostring(a.food), tostring(a.water),
							tostring(a.bandage), tostring(a.hp), tostring(a.mp), tostring(a.conjured), tostring(a.wellFed)))
					local name, _, _, _, minLevel = GetItemInfo(id)
					p(id, name or "(name not loaded)", "class", tostring(class), "sub", tostring(sub), "minLvl", tostring(minLevel), r, "misses", misses[id] or 0)
				end
			end
		end
	end
end

SLASH_CONSUMABLEBAR1 = "/cbar"
SLASH_CONSUMABLEBAR2 = "/consumablebar"
SlashCmdList.CONSUMABLEBAR = function(input)
	if not db then return end
	input = (input or ""):lower():match("^%s*(.-)%s*$")
	if input == "lock" then
		ns.SetLocked(true)
	elseif input == "unlock" then
		ns.SetLocked(false)
	elseif input == "debug" then
		ns.Debug()
	elseif input == "reset" then
		ns.ResetPosition()
	elseif ns.OpenOptions then
		ns.OpenOptions()
	end
end
