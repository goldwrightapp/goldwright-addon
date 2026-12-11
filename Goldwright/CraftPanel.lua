--- The Goldwright Crafting panel beside Blizzard's profession window (ProfessionsFrame): the open
--- profession's recipes with a profit badge each (CRAFT-1), sortable by profit or name and filtered by
--- name (goldwright-addon #91), and the selected recipe's materials, cost, output value, profit after
--- the cut and sell rate (CRAFT-2), with currencies such as Merchant's Favor listed apart from gold
--- (CRAFT-3), and for gear that can be disenchanted what disenchanting it is worth (goldwright-addon
--- #73, Disenchant.lua). Rules without UI live in Crafting.lua.
---
--- Read-only and taint-safe: the panel is our own window anchored beside ProfessionsFrame. It never
--- hooks or changes Blizzard's frames or recipe rows, assigns no Blizzard globals and calls no
--- crafting or protected functions. It opens on TRADE_SKILL_SHOW (setting craftAutoShow; else /gw craft) and closes on TRADE_SKILL_CLOSE.
local _, GW = ...
local L = GW.L

local W, H = 780, 540
GW.CRAFT_INNER_W = W - 16 -- the inset width the Level up tab (LevelView.lua) lays out in
local ROWS, ROW_H = 15, 28
local LIST_W = 300
local MAX_MATS = 8 -- material rows shown (Forever recipes seen in game use at most 4)
local REFRESH_DELAY = 0.2 -- seconds: TRADE_SKILL_LIST_UPDATE fires in bursts
local NAMES_DELAY = 0.5 -- seconds: item names arrive one GET_ITEM_INFO_RECEIVED at a time
local STATUS_FONT = "GameFontDisableSmall" -- the status line at the bottom
local statusSmall -- its font one point smaller (smallStatusFont); false = the client can't make one
local GAP, MIN_GAP = 60, 6 -- pixels right of the profession window: clear of its side tabs, less if the screen is narrow
local ANCHOR_TRIES, ANCHOR_DELAY = 10, 0.1 -- wait up to a second for the profession window to show

local UI = GW.UI
local fs, setColor, header = UI.FontString, UI.SetColor, UI.Header
local GREY, WHITE = UI.GREY, UI.WHITE

local panel -- the frame, created on first use
local onDragStop -- defined with the anchoring below; the window built before it calls it on drag

--- State of the Crafting panel.
---@class CraftState
---@field open boolean the profession window is open (between TRADE_SKILL_SHOW and TRADE_SKILL_CLOSE)
---@field autoPending boolean|nil opening on its own waits for the recipe list (#48)
---@field rows GoldwrightRecipeRow[] the recipe list, in display order
---@field hidden number unlearned recipes left out of the list
---@field offset number scroll offset into rows
---@field sel number|nil recipe id of the selected recipe
---@field token number bumped to cancel pending refresh timers
---@field namesToken number bumped to cancel pending redraws for item names
---@field filter string text typed in the filter box: only recipes whose name has it are listed (#91)
local state = { open = false, rows = {}, hidden = 0, offset = 0, token = 0, namesToken = 0, filter = "" }

--- The list order setting: "profit" (default) or "name".
---@return string by
local function sortBy() return GoldwrightDB and GoldwrightDB.craftSort == "name" and "name" or "profit" end

--- Whether the list shows recipes the character hasn't learned.
---@return boolean
local function showUnlearned() return GoldwrightDB and GoldwrightDB.craftUnlearned == true or false end

--- An item's name from the client, or "Item 1234" while it isn't cached.
---@param itemID number|nil
---@return string name
local function itemName(itemID)
  if not itemID then return L["Unknown material"] end
  local name = C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(itemID)
  if not name then
    local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
    name = getInfo and getInfo(itemID)
  end
  return name or string.format(L["Item %s"], itemID)
end

--- The badge for a recipe row: "+9c profit" (blue), "−4c loss" (orange), or a grey note ("No sales"
--- when the output doesn't sell at the house the panel prices at, #72).
---@param p GoldwrightCraftPrice
---@return string text
---@return number[] color {r, g, b}
function GW.ProfitBadge(p)
  if p.profit then
    if p.profit >= 0.5 then return string.format(L["%s profit"], GW.SignedMoney(p.profit)), GW.SIGNAL_BLUE end
    if p.profit <= -0.5 then return string.format(L["%s loss"], GW.SignedMoney(p.profit)), GW.SIGNAL_ORANGE end
    return L["Break even"], GREY
  end
  if p.noSales then return L["No sales"], GREY end -- the output doesn't sell at this house (#72)
  if p.noOutput then return L["No item made"], GREY end
  return L["No price data"], GREY
end

--- The detail's profit line: the badge "per craft" (when the profit is known), plus the recipe's
--- currencies when it takes any. One whole sentence per case, so each can be translated.
---@param p GoldwrightCraftPrice
---@param cur string|nil the currencies (GW.CurrencyText), nil without any
---@return string text
local function profitLine(p, cur)
  local money = p.profit and GW.SignedMoney(p.profit)
  if cur then
    if p.profit then
      if p.profit >= 0.5 then return string.format(L["%s profit per craft, plus %s"], money, cur) end
      if p.profit <= -0.5 then return string.format(L["%s loss per craft, plus %s"], money, cur) end
      return string.format(L["Break even per craft, plus %s"], cur)
    end
    if p.noSales then
      return string.format(L["No recent sales at %s, plus %s"], GW.HOUSE_NAMES[p.outputSide] or "?", cur)
    end
    if p.noOutput then return string.format(L["No item made, plus %s"], cur) end
    return string.format(L["No price data, plus %s"], cur)
  end
  if p.noSales then return string.format(L["No recent sales at %s"], GW.HOUSE_NAMES[p.outputSide] or "?") end
  if p.profit then
    if p.profit >= 0.5 then return string.format(L["%s profit per craft"], money) end
    if p.profit <= -0.5 then return string.format(L["%s loss per craft"], money) end
    return L["Break even per craft"]
  end
  return (GW.ProfitBadge(p))
end

--- The house name for a side ("Alliance", "Blackwater").
---@param side string|nil
---@return string name "" without a side
local function houseName(side)
  if side == "vendor" then return L["Vendor"] end
  return side and GW.HOUSE_NAMES[side] or ""
end

--- A count or percentage without a needless ".0": 2 -> "2", 1.5 -> "1.5".
---@param n number
---@return string text
local function qtyText(n)
  local r = math.floor(n * 10 + 0.5) / 10
  if r == math.floor(r) then return string.format("%d", r) end
  return GW.Decimal(r)
end

--- The short row hint for a recipe whose output pays more at the other house: "+40% at Blackwater".
---@param hint GoldwrightCraftHint|nil
---@return string|nil text
local function hintShort(hint)
  if not hint then return nil end
  if hint.pct then return string.format(L["+%d%% at %s"], hint.pct, houseName(hint.side)) end
  return string.format(L["Sells at %s"], houseName(hint.side))
end

--- When today's listings are far from the normal price the output is valued at (#72): "Listed now at
--- 1g 43s, above its normal price. " (signalPct setting), so today's price stays visible.
---@param p GoldwrightCraftPrice
---@return string|nil text with a trailing space, nil when close to normal or not known
local function listedNote(p)
  local now, normal = p.outputNow, p.outputNormal
  if not (now and normal and normal > 0) then return nil end
  local pct = (now / normal - 1) * 100
  if math.abs(pct) < GW.Opt("signalPct") then return nil end
  if p.outputBasis == "now" then -- valued at today's listings (#90): the normal price stays visible
    local fmt = pct > 0 and L["Its normal price is %s, below today's lowest listing."]
      or L["Its normal price is %s, above today's lowest listing."]
    return string.format(fmt, GW.Money(math.floor(normal + 0.5))) .. " "
  end
  if p.outputBasis ~= "normal" then return nil end
  local fmt = pct > 0 and L["Listed now at %s, above its normal price."]
    or L["Listed now at %s, below its normal price."]
  return string.format(fmt, GW.Money(math.floor(now + 0.5))) .. " "
end

--- The detail note: where the prices come from, or why the other house is worth a look.
---@param p GoldwrightCraftPrice
---@return string text
local function hintNote(p)
  local h = p.hint
  if not h then return string.format(L["Prices from the %s auction house."], houseName(p.side)) end
  local sold = h.boughtPerDay and GW.SoldText(h.boughtPerDay)
  if h.pct then
    if sold then
      return string.format(
        L["Nets ~%d%% more at %s after its cut (%s there). Switch with the Prices button above."],
        h.pct,
        houseName(h.side),
        sold
      )
    end
    return string.format(
      L["Nets ~%d%% more at %s after its cut. Switch with the Prices button above."],
      h.pct,
      houseName(h.side)
    )
  end
  if sold then
    return string.format(
      L["No price at %s, but %s has proven buyers (%s there). Switch with the Prices button above."],
      houseName(p.side),
      houseName(h.side),
      sold
    )
  end
  return string.format(
    L["No price at %s, but %s has proven buyers. Switch with the Prices button above."],
    houseName(p.side),
    houseName(h.side)
  )
end

--- The selected row, if it is still in the list.
---@return GoldwrightRecipeRow|nil row
local function selectedRow()
  for _, row in ipairs(state.rows) do
    if row.recipe.id == state.sel then return row end
  end
  return nil
end

---------------------------------------------------------------------------
-- rendering
---------------------------------------------------------------------------
--- Redraws the recipe list (CRAFT-1).
local function renderList()
  local n = #state.rows
  state.offset = math.max(0, math.min(state.offset, n - ROWS))
  for i, row in ipairs(panel.rows) do
    local r = state.rows[state.offset + i]
    row.r = r
    if r then
      local rec = r.recipe
      row.icon:SetTexture(rec.icon)
      row.name:SetText(rec.name)
      setColor(row.name, rec.learned and WHITE or GREY)
      local cur = GW.CurrencyText(rec.currencies)
      local hint = hintShort(r.price.hint)
      setColor(row.sub, GREY)
      if not rec.learned then
        row.sub:SetText(L["Not learned"])
      elseif hint then
        row.sub:SetText(hint)
        setColor(row.sub, GW.SIGNAL_BLUE)
      elseif cur then
        row.sub:SetText(string.format(L["Also needs %s"], cur))
      else
        row.sub:SetText("")
      end
      local text, color = GW.ProfitBadge(r.price)
      row.badge:SetText(text)
      setColor(row.badge, color)
      row.sel:SetShown(rec.id == state.sel)
      row:Show()
    else
      row:Hide()
    end
  end
  if n > 0 then
    panel.empty:SetText("")
  elseif state.filter ~= "" then
    panel.empty:SetText(string.format(L["No recipes match “%s”."], state.filter))
  elseif state.hidden > 0 then
    panel.empty:SetText(L["No learned recipes yet. Click Show Unlearned to see the rest."])
  else
    panel.empty:SetText(L["No recipes yet: they load when the profession window opens."])
  end
  panel.sortProfit:SetEnabled(sortBy() ~= "profit")
  panel.sortName:SetEnabled(sortBy() ~= "name")
  panel.unlearned:SetText(showUnlearned() and L["Hide Unlearned"] or L["Show Unlearned"])
  local shownText = GW.Plural(n, "%d recipe", "%d recipes")
  if state.hidden > 0 then
    shownText = shownText .. GW.SEP .. string.format(L["%s not learned hidden"], GW.Number(state.hidden))
  end
  panel.count:SetText(shownText)
end

--- Sets a summary line's value text and colour.
---@param line table summary line (label + value font strings)
---@param text string
---@param color number[]|nil {r, g, b} (default white)
local function setLine(line, text, color)
  line.value:SetText(text)
  setColor(line.value, color or WHITE)
end

--- Stacks the summary lines under "Per Craft" and the note below them. The Disenchant value line
--- (with its materials underneath) takes room only when it is shown.
---@param d table panel.detail
---@param disenchant boolean show the Disenchant value line
local function placeLines(d, disenchant)
  local ly = d.linesY
  for _, key in ipairs(d.order) do
    local line = d.lines[key]
    local shown = key ~= "disenchant" or disenchant
    line.label:SetShown(shown)
    line.value:SetShown(shown)
    if line.sub then line.sub:SetShown(shown) end
    if shown then
      line.label:ClearAllPoints()
      line.label:SetPoint("TOPLEFT", d.x, ly)
      line.value:ClearAllPoints()
      line.value:SetPoint("TOPRIGHT", d.view, "TOPLEFT", d.x + d.colW, ly)
      ly = ly - 20
      if line.sub then
        line.sub:ClearAllPoints()
        line.sub:SetPoint("TOPRIGHT", d.view, "TOPLEFT", d.x + d.colW, ly + 4)
        ly = ly - 12
      end
    end
  end
  d.note:ClearAllPoints()
  d.note:SetPoint("TOPLEFT", d.x, ly - 6)
end

--- The Disenchant value line: the average worth of disenchanting what the recipe makes, at the
--- normal prices of the house the panel prices at, and the materials it gives (goldwright-addon #73).
--- A fact beside the output value; profit stays based on selling.
---@param d table panel.detail
---@param rec GoldwrightRecipe
---@param p GoldwrightCraftPrice
---@return boolean shown false when the output can't be disenchanted
local function renderDisenchant(d, rec, p)
  local de = rec.outputItemID and GW.DisenchantValue(rec.outputItemID, p.side)
  if not de then return false end
  local line = d.lines.disenchant
  if de.value then
    setLine(line, "~" .. GW.Money(de.value * p.avgQty))
  else
    setLine(line, L["No price data"], GREY)
  end
  local priced, unpriced = {}, {}
  for _, m in ipairs(de.materials) do
    local list = (m.unit or not de.value) and priced or unpriced
    list[#list + 1] = itemName(m.itemID)
  end
  local text = table.concat(priced, ", ")
  if #unpriced > 0 then
    text = text .. GW.SEP .. string.format(L["Not counted, no price data: %s"], table.concat(unpriced, ", "))
  end
  line.sub:SetText(text)
  return true
end

--- Redraws the selected recipe's detail (CRAFT-2, CRAFT-3).
local function renderDetail()
  local d = panel.detail
  local r = selectedRow()
  if not r then
    d.title:SetText(L["Select a recipe"])
    d.makes:SetText(L["Its materials, cost and profit show here."])
    for _, m in ipairs(d.mats) do
      m:Hide()
    end
    d.more:SetText("")
    d.currency:SetText("")
    for _, line in pairs(d.lines) do
      line.label:Hide()
      line.value:Hide()
      if line.sub then line.sub:Hide() end
    end
    d.note:SetText("")
    return
  end
  local rec, p = r.recipe, r.price
  placeLines(d, renderDisenchant(d, rec, p))
  d.title:SetText(rec.name)
  local makes
  if rec.outputItemID then
    local qty = rec.qtyMin == rec.qtyMax and tostring(rec.qtyMin) or (rec.qtyMin .. "–" .. rec.qtyMax)
    makes = string.format(
      rec.qtyAssumed and L["Makes %s × %s (count unknown, 1 assumed)"] or L["Makes %s × %s"],
      qty,
      itemName(rec.outputItemID)
    )
  elseif rec.noSchematic then
    makes = L["The game didn't say what this recipe makes."]
  else
    makes = L["Makes no item to sell."]
  end
  if not rec.learned then makes = makes .. GW.SEP .. L["Not learned"] end
  d.makes:SetText(makes)

  -- materials table: name ×qty | cost | house
  for i, m in ipairs(d.mats) do
    local mat = p.materials[i]
    if mat then
      m.name:SetText(string.format("%s ×%s", itemName(mat.itemID), mat.qty and tostring(mat.qty) or "?"))
      if mat.total then
        m.cost:SetText(GW.Money(mat.total))
        setColor(m.cost, WHITE)
        m.house:SetText(houseName(mat.side))
      else
        m.cost:SetText(L["No price data"])
        setColor(m.cost, GREY)
        m.house:SetText("")
      end
      m:Show()
    else
      m:Hide()
    end
  end
  local extra = #p.materials - MAX_MATS
  if extra > 0 then
    d.more:SetText(string.format(L["+ %d more"], extra))
  elseif #p.materials == 0 then
    d.more:SetText(rec.noSchematic and L["Materials unknown."] or L["No materials."])
  else
    d.more:SetText("")
  end
  local cur = GW.CurrencyText(p.currencies)
  d.currency:SetText(cur and string.format(L["Also needs %s (not counted in gold)"], cur) or "")

  -- summary
  if p.cost then
    setLine(d.lines.cost, GW.Money(p.cost))
  elseif p.missing > 0 and #p.materials > 1 then
    setLine(d.lines.cost, string.format(L["No price data for %d of %d"], p.missing, #p.materials), GREY)
  else
    setLine(d.lines.cost, L["No price data"], GREY)
  end
  if p.value then
    local each = p.avgQty == 1 and "" or string.format(" (%s × %s)", qtyText(p.avgQty), GW.Money(p.outputUnit))
    -- what the value is based on (#72): the normal price, today's listings (the setting, #90), or
    -- today's for an item without history
    local basis = ({ normal = L["normal price"], now = L["lowest now"] })[p.outputBasis]
      or L["today's price, no history yet"]
    setLine(d.lines.value, GW.Money(p.value) .. each .. GW.SEP .. basis)
    setLine(
      d.lines.cut,
      string.format(
        L["−%s (%s%% at %s)"],
        GW.Money(p.cut),
        qtyText((GW.CUT[p.outputSide] or 0.05) * 100),
        houseName(p.outputSide)
      )
    )
  else
    setLine(d.lines.value, p.noOutput and L["No item made"] or L["No price data"], GREY)
    setLine(d.lines.cut, "", GREY)
  end
  local _, color = GW.ProfitBadge(p)
  setLine(d.lines.profit, profitLine(p, cur), color)
  if p.rateText then
    setLine(d.lines.rate, p.rateText)
  else
    setLine(d.lines.rate, L["Unknown"], GREY)
  end
  d.note:SetText((listedNote(p) or "") .. hintNote(p))
end

--- The tab the window shows: "recipes" (default) or "level" (Level up, LevelView.lua).
---@return string
local function currentTab() return GoldwrightDB and GoldwrightDB.craftTab == "level" and "level" or "recipes" end

--- The status line's font one point smaller, for a line too long for the panel; nil when the client
--- can't make one.
---@return table|nil font
local function smallStatusFont()
  if statusSmall == nil then
    statusSmall = false
    local base = _G[STATUS_FONT]
    if CreateFont and base and base.GetFont then
      local path, size, flags = base:GetFont()
      if path and size then
        local f = CreateFont("GoldwrightCraftStatusSmall")
        f:SetFontObject(base)
        f:SetFont(path, size - 1, flags or "")
        statusSmall = f
      end
    end
  end
  return statusSmall or nil
end

--- Shows `text` in the status line, one point smaller when it is wider than the panel.
---@param text string
local function setStatus(text)
  panel.status:SetFontObject(STATUS_FONT)
  panel.status:SetText(text)
  if panel.status:GetStringWidth() > W - 28 then
    local small = smallStatusFont()
    if small then panel.status:SetFontObject(small) end
  end
end

--- The data status line under the panel: where the market values come from (#93), at the house the
--- panel prices at. Sentences in a row, without a space in Chinese.
local function renderStatus()
  local src = GW.MarketSource(GW.CraftSide())
  if not src then return setStatus(L["No data pack: install Goldwright Data for prices."]) end
  local text
  if src.source == "scan" then
    text = src.searches and L["Market values from your full scan, %s, and your searches."]
      or L["Market values from your full scan, %s."]
  else
    text = src.searches and L["Market values from Goldwright Data, snapshot %s, and your searches."]
      or L["Market values from Goldwright Data, snapshot %s."]
  end
  local parts = { string.format(text, GW.Age(src.at)) }
  -- the normal price is history, only in Goldwright Data: worth saying once anything else is newer
  if src.source == "scan" or src.searches then parts[#parts + 1] = L["Normal prices from Goldwright Data."] end
  -- deposits matter to the recipes' profit, not to levelling (#69)
  if currentTab() ~= "level" then parts[#parts + 1] = L["Deposits not included."] end
  local gap = (GW.LOCALE == "zhCN" or GW.LOCALE == "zhTW") and "" or " "
  setStatus(table.concat(parts, gap))
end

--- Redraws everything.
local function render()
  if not panel then return end
  UI.SetTitle(panel, "Goldwright" .. GW.SEP .. (GW.ProfessionName() or L["Crafting"]))
  -- the house switch belongs to both tabs: drawn here, not with the list (#95)
  panel.house:SetText(string.format(L["Prices: %s"], houseName(GW.CraftSide())))
  panel.house:SetShown(GW.House().side ~= "N")
  renderStatus()
  if currentTab() == "level" then
    -- a house switch or new prices redraw the plan's costs too (#95); the plan itself stays
    if GW.LevelView and GW.LevelView.Refresh then GW.LevelView.Refresh() end
    return
  end
  renderList()
  renderDetail()
end

--- Switches the window between the recipe list and the Level up plan. The recipe buttons (sorting,
--- unlearned) only belong to the list; the house switch and Settings stay.
---@param key string "recipes" or "level"
local function showTab(key)
  GoldwrightDB.craftTab = key == "level" and "level" or nil
  local level = key == "level"
  for _, b in ipairs(panel.tabs) do
    UI.SetSelected(b, b.key == key)
  end
  panel.recipesView:SetShown(not level)
  for _, b in ipairs({ panel.sortProfit, panel.sortName, panel.unlearned, panel.filter }) do
    b:SetShown(not level)
  end
  if GW.LevelView then
    if level then
      GW.LevelView.Show(panel.Inset or panel)
    else
      GW.LevelView.Hide()
    end
  end
  renderStatus()
  -- The list isn't drawn while Level up shows (render), so a profession switched meanwhile would
  -- leave the old profession's rows on screen: draw it from what was read last (#50).
  if not level then render() end
end
GW.ShowCraftTab = function(key)
  if panel then showTab(key) end
end

--- Reads the recipes again, keeps the selection when it is still listed (else selects the first) and
--- redraws.
local function refresh()
  if not panel then return end
  state.rows, state.hidden = GW.CraftRows(sortBy(), showUnlearned())
  -- the filter box (#91): plain text, any case, anywhere in the name
  local want = state.filter:lower()
  if want ~= "" then
    local kept = {}
    for _, r in ipairs(state.rows) do
      if (r.recipe.name or ""):lower():find(want, 1, true) then kept[#kept + 1] = r end
    end
    state.rows = kept
  end
  if not selectedRow() then state.sel = state.rows[1] and state.rows[1].recipe.id or nil end
  render()
end

--- On show: the remembered tab, filled in.
local function onShow()
  refresh()
  showTab(currentTab())
end
GW.RefreshCraftPanel = refresh

--- Refreshes after `delay` seconds; a newer call replaces an older one (debounce).
---@param delay number seconds
local function scheduleRefresh(delay)
  state.token = state.token + 1
  local token = state.token
  C_Timer.After(delay, function()
    if token == state.token and panel and panel:IsShown() then refresh() end
  end)
end

--- Selects a recipe and shows its detail.
---@param id number recipe id
function GW.SelectRecipe(id)
  state.sel = id
  if panel then
    renderList()
    renderDetail()
  end
end

---------------------------------------------------------------------------
-- the window
---------------------------------------------------------------------------
--- Builds the panel window: sort buttons, the house switch, the recipe list, the detail column and the
--- status line.
--- The panel starts hidden.
local function createPanel()
  panel = UI.Window("GoldwrightCraftFrame", W, H, { title = "Goldwright", movable = true })
  GW.craftPanel = panel

  panel.sortProfit = UI.Button(panel, L["Sort by Profit"], 110, 22, function()
    GoldwrightDB.craftSort = nil
    refresh()
  end)
  panel.sortProfit:SetPoint("TOPLEFT", 14, -30)
  panel.sortName = UI.Button(panel, L["Sort by Name"], 110, 22, function()
    GoldwrightDB.craftSort = "name"
    refresh()
  end)
  panel.sortName:SetPoint("LEFT", panel.sortProfit, "RIGHT", 4, 0)
  panel.unlearned = UI.Button(panel, L["Show Unlearned"], 120, 22, function()
    GoldwrightDB.craftUnlearned = not showUnlearned() or nil
    state.offset = 0
    refresh()
  end)
  panel.unlearned:SetPoint("LEFT", panel.sortName, "RIGHT", 4, 0)
  panel.house = UI.Button(panel, string.format(L["Prices: %s"], GW.HOUSE_NAMES.A), 150, 22, function()
    GW.SetCraftSide(GW.CraftSide() == "N" and GW.House().side or "N")
    refresh()
  end)
  panel.house:SetPoint("LEFT", panel.unlearned, "RIGHT", 8, 0)
  panel.house:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
    GameTooltip:SetText(L["Auction house for prices"])
    GameTooltip:AddLine(L["Materials, output value and the cut all come from this house."], 1, 1, 1, true)
    GameTooltip:AddLine(L["Click to switch between your faction's house and Blackwater."], 1, 1, 1, true)
    GameTooltip:Show()
  end)
  panel.house:SetScript("OnLeave", function() GameTooltip:Hide() end)
  local gear = UI.Button(panel, L["Settings"], 90, 22, function()
    if GW.OpenSettings then GW.OpenSettings() end
  end)
  gear:SetPoint("TOPRIGHT", -14, -30)
  -- Filter the open profession's recipes by name (#91). Only this profession's: to look up any
  -- item's value there's the Buy tab.
  panel.filter = UI.NewEditBox(panel)
  panel.filter:SetSize(130, 20)
  panel.filter:SetPoint("RIGHT", gear, "LEFT", -10, 0)
  panel.filter:SetAutoFocus(false)
  panel.filter:SetMaxLetters(40)
  panel.filter.placeholder = fs(panel.filter, "GameFontDisable", "LEFT")
  panel.filter.placeholder:SetPoint("LEFT", 2, 0)
  panel.filter.placeholder:SetText(L["Filter recipes"])
  panel.filter:SetScript("OnTextChanged", function(self)
    local text = self:GetText() or ""
    self.placeholder:SetShown(text == "")
    if text == state.filter then return end
    state.filter = text
    state.offset = 0
    refresh()
  end)
  panel.filter:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  panel.filter:SetScript("OnEscapePressed", function(self)
    self:SetText("")
    self:ClearFocus()
  end)

  local inset = panel.Inset or panel
  if panel.Inset then
    panel.Inset:ClearAllPoints()
    panel.Inset:SetPoint("TOPLEFT", 8, -58)
    panel.Inset:SetPoint("BOTTOMRIGHT", -8, 30)
  end
  local view = CreateFrame("Frame", nil, inset)
  view:SetAllPoints()
  panel.recipesView = view

  -- Tabs under the window, like the game's own windows: the recipe list and the Level up plan.
  panel.tabs = {}
  for i, t in ipairs({ { key = "recipes", label = L["Recipes"] }, { key = "level", label = L["Level up"] } }) do
    local b = UI.TabButton(panel, t.label, 110, 24, function() showTab(t.key) end)
    b.key = t.key
    b:SetPoint("TOPLEFT", panel, "BOTTOMLEFT", 12 + (i - 1) * 114, 2)
    panel.tabs[i] = b
  end

  -- recipe list (CRAFT-1) -----------------------------------------------------
  panel.rows = {}
  local list = CreateFrame("Frame", nil, view)
  list:SetPoint("TOPLEFT", 6, -6)
  list:SetSize(LIST_W, ROWS * ROW_H)
  list:EnableMouseWheel(true)
  list:SetScript("OnMouseWheel", function(_, delta)
    state.offset = math.max(0, math.min(state.offset - delta, math.max(0, #state.rows - ROWS)))
    renderList()
  end)
  if GW.Gamepad then
    GW.Gamepad.ScrollList(list, function() return panel.rows end, function() return state.offset end)
  end -- the D-pad scrolls it too (#57)
  for i = 1, ROWS do
    local row = CreateFrame("Button", nil, list)
    row:SetSize(LIST_W, ROW_H)
    row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
    row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    UI.Stripe(row, i)
    row.sel = row:CreateTexture(nil, "BACKGROUND")
    row.sel:SetAllPoints()
    row.sel:SetColorTexture(0.24, 0.37, 0.66, 0.35)
    row.sel:Hide()
    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(22, 22)
    row.icon:SetPoint("LEFT", 4, 0)
    row.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    row.name = fs(row, "GameFontHighlight", "LEFT")
    row.name:SetPoint("TOPLEFT", 32, -2)
    row.name:SetWidth(LIST_W - 36)
    row.name:SetWordWrap(false)
    row.sub = fs(row, "GameFontDisableSmall", "LEFT")
    row.sub:SetPoint("BOTTOMLEFT", 32, 2)
    row.sub:SetWidth(130)
    row.sub:SetWordWrap(false)
    row.badge = fs(row, "GameFontHighlightSmall", "RIGHT")
    row.badge:SetPoint("BOTTOMRIGHT", -4, 2)
    row:SetScript("OnClick", function(self)
      if self.r then GW.SelectRecipe(self.r.recipe.id) end
    end)
    row:SetScript("OnEnter", function(self)
      local r = self.r
      if not r then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      if r.recipe.outputItemID and GameTooltip.SetItemByID then
        GameTooltip:SetItemByID(r.recipe.outputItemID) -- our tooltip lines add the prices
      else
        GameTooltip:SetText(r.recipe.name)
      end
      GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    panel.rows[i] = row
  end
  panel.empty = fs(view, "GameFontDisable", "CENTER")
  panel.empty:SetPoint("TOPLEFT", 16, -60)
  panel.empty:SetWidth(LIST_W - 20)
  panel.count = fs(view, "GameFontDisableSmall", "LEFT")
  panel.count:SetPoint("BOTTOMLEFT", 10, 8)

  UI.Divider(view, LIST_W + 12)

  -- detail (CRAFT-2, CRAFT-3) -------------------------------------------------
  local x = LIST_W + 24
  local colW = W - 16 - x - 12
  local d = {}
  panel.detail = d
  d.title = fs(view, "GameFontNormalLarge", "LEFT")
  d.title:SetPoint("TOPLEFT", x, -10)
  d.title:SetWidth(colW)
  d.title:SetWordWrap(false)
  d.makes = fs(view, "GameFontHighlightSmall", "LEFT")
  d.makes:SetPoint("TOPLEFT", x, -32)
  d.makes:SetWidth(colW)
  header(view, L["Materials"], x, -56)
  d.mats = {}
  for i = 1, MAX_MATS do
    local m = CreateFrame("Frame", nil, view)
    m:SetSize(colW, 18)
    m:SetPoint("TOPLEFT", x, -74 - (i - 1) * 18)
    m.name = fs(m, "GameFontHighlightSmall", "LEFT")
    m.name:SetPoint("LEFT", 0, 0)
    m.name:SetWidth(colW - 180)
    m.name:SetWordWrap(false)
    m.cost = fs(m, "GameFontHighlightSmall", "RIGHT")
    m.cost:SetPoint("RIGHT", -80, 0)
    m.cost:SetWidth(100)
    m.house = fs(m, "GameFontDisableSmall", "RIGHT")
    m.house:SetPoint("RIGHT", 0, 0)
    m.house:SetWidth(76)
    m:Hide()
    d.mats[i] = m
  end
  local y = -74 - MAX_MATS * 18
  d.more = fs(view, "GameFontDisableSmall", "LEFT")
  d.more:SetPoint("TOPLEFT", x, y - 2)
  d.currency = fs(view, "GameFontNormalSmall", "LEFT")
  d.currency:SetPoint("TOPLEFT", x, y - 18)
  d.currency:SetWidth(colW)

  header(view, L["Per Craft"], x, y - 44)
  d.lines = {}
  local labels = {
    { key = "cost", label = L["Total cost"] },
    { key = "value", label = L["Output value"] },
    { key = "cut", label = L["Auction house cut"] },
    { key = "profit", label = L["Profit"] },
    { key = "rate", label = L["Sell rate"] },
    -- only for gear that can be disenchanted; after the selling lines, so value − cut = profit reads
    -- as one sum
    { key = "disenchant", label = L["Disenchant value"] },
  }
  d.order, d.x, d.colW, d.linesY, d.view = {}, x, colW, y - 64, view
  for i, l in ipairs(labels) do
    local label = fs(view, "GameFontHighlight", "LEFT")
    label:SetText(l.label)
    setColor(label, GREY)
    local value = fs(view, "GameFontHighlight", "RIGHT")
    value:SetWidth(colW - 130)
    d.lines[l.key] = { label = label, value = value }
    d.order[i] = l.key
  end
  -- The materials a disenchant gives, small under its value.
  local gives = fs(view, "GameFontDisableSmall", "RIGHT")
  gives:SetWidth(colW)
  gives:SetWordWrap(false)
  d.lines.disenchant.sub = gives
  d.note = fs(view, "GameFontDisableSmall", "LEFT")
  d.note:SetWidth(colW)
  placeLines(d, false)

  panel.status = fs(panel, STATUS_FONT, "LEFT")
  panel.status:SetPoint("BOTTOMLEFT", 14, 10)

  panel:SetScript("OnShow", onShow)
  panel:SetScript("OnDragStop", function(self) onDragStop(self) end)
  GW.OnOptionsChanged(function()
    if panel:IsShown() then refresh() end
  end)
  -- New frames start shown, so the first Show() wouldn't fire OnShow; start hidden instead.
  panel:Hide()
end

--- How far right of the profession window the panel starts: GAP, clear of the profession tabs on the
--- window's right edge, or as much as the screen leaves room for (at least MIN_GAP).
---@param pf table the profession window
---@return number gap pixels, in the panel's scale
local function defaultGap(pf)
  local right, screen = pf:GetRight(), UIParent:GetRight()
  if not (right and screen) then return GAP end
  local s = panel:GetEffectiveScale()
  local room = screen * UIParent:GetEffectiveScale() / s - right * pf:GetEffectiveScale() / s - panel:GetWidth()
  return math.max(MIN_GAP, math.min(GAP, math.floor(room)))
end

--- Places the panel beside the profession window: where the player last dragged it (an offset from
--- the window's top-right corner, GoldwrightDB.craftPos), else defaultGap() right of it. Anchored to the
--- window, so it follows when the window moves. While the window isn't shown yet (it can show a
--- moment after TRADE_SKILL_SHOW), the panel waits centred and tries again, up to ANCHOR_TRIES times.
---@param tries number|nil attempts so far
local function anchorToProfessions(tries)
  tries = tries or 0
  panel:ClearAllPoints()
  local pf = ProfessionsFrame
  if pf and pf:IsShown() then
    local pos = GoldwrightDB and GoldwrightDB.craftPos
    panel:SetPoint("TOPLEFT", pf, "TOPRIGHT", pos and pos.x or defaultGap(pf), pos and pos.y or 0)
    return
  end
  panel:SetPoint("CENTER")
  if tries < ANCHOR_TRIES then
    C_Timer.After(ANCHOR_DELAY, function()
      if panel:IsShown() then anchorToProfessions(tries + 1) end
    end)
  end
end

--- After the player drags the panel: remembers where it sits relative to the profession window's
--- top-right corner and anchors it there again (dragging anchors it to the screen instead).
---@param self table the panel
onDragStop = function(self)
  self:StopMovingOrSizing()
  local pf = ProfessionsFrame
  local left, top = self:GetLeft(), self:GetTop()
  local right, pfTop = pf and pf:IsShown() and pf:GetRight(), pf and pf:GetTop()
  if not (left and top and right and pfTop) then return end
  local k = pf:GetEffectiveScale() / self:GetEffectiveScale()
  GoldwrightDB.craftPos = { x = math.floor(left - right * k + 0.5), y = math.floor(top - pfTop * k + 0.5) }
  anchorToProfessions()
end

--- Puts the panel back just right of the profession window (/gw craft reset).
function GW.ResetCraftPosition()
  if GoldwrightDB then GoldwrightDB.craftPos = nil end
  if panel and panel:IsShown() then anchorToProfessions() end
end

--- Shows the panel beside the profession window.
local function showPanel()
  if not panel then createPanel() end
  anchorToProfessions()
  if panel:IsShown() then
    onShow() -- another profession opened: the Level up tab plans for it
  else
    panel:Show() -- OnShow refreshes
  end
end

--- Shows or hides the panel (/gw craft); only while a profession window is open.
function GW.ToggleCraftPanel()
  if not state.open then
    GW.Print(L["Open a profession first."])
    return
  end
  if panel and panel:IsShown() then
    panel:Hide()
  else
    showPanel()
  end
end

---------------------------------------------------------------------------
-- events
---------------------------------------------------------------------------
-- Gathering professions with nothing to craft (#48): Herbalism, Skinning (skill line ids). Mining
-- opens Smelting, which has recipes; Fishing has Camping on Forever.
local NO_RECIPES = { [182] = true, [393] = true }

--- Whether the open profession has recipes to show, for opening the panel on its own (#48): not a
--- gathering profession without recipes, and its recipe list isn't empty (it can still be loading).
---@return boolean
local function hasRecipes()
  local api = C_TradeSkillUI
  local ok, info = pcall(function() return api and api.GetBaseProfessionInfo and api.GetBaseProfessionInfo() end)
  if ok and type(info) == "table" and NO_RECIPES[info.professionID] then return false end
  return #GW.RecipeIDs() > 0
end

local ev = CreateFrame("Frame")
for _, e in ipairs({
  "TRADE_SKILL_SHOW",
  "TRADE_SKILL_CLOSE",
  "TRADE_SKILL_LIST_UPDATE",
  "TRADE_SKILL_DATA_SOURCE_CHANGED",
  "GET_ITEM_INFO_RECEIVED",
}) do
  pcall(ev.RegisterEvent, ev, e)
end
ev:SetScript("OnEvent", function(_, event)
  if event == "TRADE_SKILL_SHOW" then
    state.open = true
    state.autoPending = false
    -- A moment later, so Blizzard's window is shown and placed first (like the Sell panel). With
    -- the setting off it waits for /gw craft. A profession without recipes doesn't open it (#48);
    -- while its recipe list is still loading, the list's update decides.
    if GW.Opt("craftAutoShow") then
      C_Timer.After(0.1, function()
        if not state.open then return end
        if hasRecipes() then
          showPanel()
        else
          state.autoPending = true
        end
      end)
    end
  elseif event == "TRADE_SKILL_CLOSE" then
    state.open = false
    state.autoPending = false
    state.token = state.token + 1
    if panel then panel:Hide() end
  elseif event == "TRADE_SKILL_LIST_UPDATE" or event == "TRADE_SKILL_DATA_SOURCE_CHANGED" then
    if state.autoPending and state.open and hasRecipes() then -- the list arrived late (#48)
      state.autoPending = false
      showPanel()
    end
    if event == "TRADE_SKILL_DATA_SOURCE_CHANGED" then -- another profession: start from the top, unfiltered
      state.offset = 0
      state.filter = ""
      if panel then panel.filter:SetText("") end
    end
    scheduleRefresh(REFRESH_DELAY)
  elseif event == "GET_ITEM_INFO_RECEIVED" then
    if not (panel and panel:IsShown()) then return end
    state.namesToken = state.namesToken + 1
    local token = state.namesToken
    C_Timer.After(NAMES_DELAY, function()
      if token == state.namesToken and panel:IsShown() then renderDetail() end
    end)
  end
end)
