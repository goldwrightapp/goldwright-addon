--- The Sales window (B1): your sales record from Ledger.lua. It doesn't need the auction house, so it
--- is a window of its own, opened from the launcher, /gw sales, the Goldwright panel's Sales button
--- and a button beside the mailbox (setting "mailButton"), where new sales come in. Shows totals for
--- 7 / 30 / 90 days, best sellers, items that keep coming back unsold, and the latest events, of this
--- character or of all characters (the top bar, #79). Two tabs (goldwright-addon #34): Overview (the
--- summary) and Ledger, every sale, purchase, expired and cancelled auction in one table to sort and
--- filter.
local _, GW = ...
local L = GW.L

local UI = GW.UI
local fs, setColor = UI.FontString, UI.SetColor
local GREY = UI.GREY

local PERIODS = { 7, 30, 90 }
local BEST_ROWS, BACK_ROWS, RECENT_ROWS = 12, 5, 6
--- Items count as "keeps coming back" from this many returns, when at most this share sold.
local BACK_MIN, BACK_MAX_RATE = 2, 0.5
local LEDGER_ROWS, LEDGER_ROW_H = 17, 18
local SORT_ARROW = "Interface\\Buttons\\UI-SortArrow"

local view, window
local period = 30
local render, showIO -- defined below

--- The Ledger tab's state (#34): the column it's sorted by, which kinds of event and which item
--- names are shown, the scroll offset and the rows of the last draw.
local led = {
  sort = "t",
  desc = true,
  kinds = { sold = true, bought = true, expired = true, cancelled = true },
  filter = "",
  offset = 0,
  rows = {},
}
local KINDS = { "sold", "bought", "expired", "cancelled" }
local KIND_LABEL = { sold = L["Sold"], bought = L["Bought"], expired = L["Expired"], cancelled = L["Cancelled"] }
--- The Ledger's columns; `key` is what a click on the header sorts by.
local LEDGER_COLS = {
  { key = "t", label = L["Date"], x = 16, w = 70 },
  { key = "kind", label = L["Event"], x = 90, w = 80 },
  { key = "item", label = L["Item"], x = 174, w = 200 },
  { key = "qty", label = L["Quantity"], x = 378, w = 72, justify = "RIGHT" },
  { key = "each", label = L["Each"], x = 456, w = 96, justify = "RIGHT" },
  { key = "total", label = L["Total"], x = 558, w = 106, justify = "RIGHT" },
  { key = "char", label = L["Character"], x = 676, w = 96 },
}

--- The Sales window's tab: "overview" (default) or "ledger".
---@return string
local function salesTab() return GoldwrightDB and GoldwrightDB.salesTab == "ledger" and "ledger" or "overview" end

--- Everything below the top bar (whose sales are shown, Export and Import) starts this far down (#79).
local TOP = 40

--- A label above a big value (the totals row).
---@param parent table
---@param x number
---@param label string
---@return table value font string
local function kpi(parent, x, label)
  local l = fs(parent, "GameFontHighlightSmall", "LEFT")
  l:SetPoint("TOPLEFT", x, -44 - TOP)
  l:SetText(label)
  setColor(l, GREY)
  local v = fs(parent, "GameFontHighlightLarge", "LEFT")
  v:SetPoint("TOPLEFT", x, -60 - TOP)
  return v
end

--- A row of font strings at fixed x offsets.
---@param parent table
---@param y number
---@param columns { x: number, w: number, justify: string }[]
---@return table[] cells
local function row(parent, y, columns)
  local cells = {}
  for i, c in ipairs(columns) do
    local f = fs(parent, "GameFontHighlightSmall", c.justify or "LEFT")
    f:SetPoint("TOPLEFT", c.x, y)
    f:SetWidth(c.w)
    f:SetWordWrap(false)
    cells[i] = f
  end
  return cells
end

local BEST_COLS = {
  { x = 16, w = 170 },
  { x = 190, w = 55, justify = "RIGHT" },
  { x = 250, w = 95, justify = "RIGHT" },
  { x = 350, w = 95, justify = "RIGHT" },
}

--- One line about an event: "Nov 12 · Sold 20 × Thick Leather · 99s 40c", and " · Name" (the
--- character) when every character's sales are shown.
---@param e GoldwrightLedgerEvent
---@param withChar boolean|nil
---@return string
local function eventText(e, withChar)
  local what
  if e.kind == "sold" then
    what = string.format(L["Sold %s × %s · %s"], GW.Number(e.qty), e.item, GW.Money(e.money - (e.cut or 0)))
  elseif e.kind == "bought" then
    what = string.format(L["Bought %s × %s · %s"], GW.Number(e.qty), e.item, GW.Money(e.money))
  elseif e.kind == "expired" then
    what = string.format(L["Expired %s × %s"], GW.Number(e.qty), e.item)
  else
    what = string.format(L["Cancelled %s × %s"], GW.Number(e.qty), e.item)
  end
  local line = GW.DateLabel(e.t) .. GW.SEP .. what
  if withChar and e.char then line = line .. GW.SEP .. "|cff9fc3e8" .. e.char .. "|r" end
  return line
end

--- This character's house in words: "US Normal Alliance".
---@return string
local function houseLabel()
  local h = GW.House()
  local ruleset = ({ Normal = L["Normal"], PvP = L["PvP"], Roleplay = L["RP"], ["Roleplay PvP"] = L["RP-PvP"] })[h.ruleset]
    or h.ruleset
  local faction = h.side == "H" and (FACTION_HORDE or "Horde") or (FACTION_ALLIANCE or "Alliance")
  return string.format("%s %s %s", h.region, ruleset, faction)
end

--- Sets a button's label and widens it to fit.
---@param b table
---@param text string
local function fitButton(b, text)
  b:SetText(text)
  local f = b.GetFontString and b:GetFontString()
  local w = f and f.GetStringWidth and f:GetStringWidth() or 0
  b:SetWidth(math.max(90, math.floor(w + 28)))
end

---------------------------------------------------------------------------
-- the Ledger (#34)
---------------------------------------------------------------------------
--- What an event brought in or cost: sales after the cut, purchases what was paid; nil for expired
--- and cancelled auctions.
---@param e GoldwrightLedgerEvent
---@return number|nil copper
local function eventTotal(e)
  if e.kind == "sold" then return e.money - (e.cut or 0) end
  if e.kind == "bought" then return e.money end
  return nil
end

--- An event's item name in lower case, for the filter box and sorting by item: worked out once per
--- event (weak keys: forgotten with the event).
local lowered = setmetatable({}, { __mode = "k" })
---@param e GoldwrightLedgerEvent
---@return string
local function lowerItem(e)
  local s = lowered[e]
  if not s then
    s = (e.item or ""):lower()
    lowered[e] = s
  end
  return s
end

--- An event's value in a column, for sorting.
---@param e GoldwrightLedgerEvent
---@param key string a LEDGER_COLS key
---@return number|string|nil
local function sortValue(e, key)
  if key == "t" or key == "qty" then return e[key] end
  if key == "total" then return eventTotal(e) end
  if key == "each" then
    local total = eventTotal(e)
    return total and total / math.max(1, e.qty) or nil
  end
  if key == "kind" then return KIND_LABEL[e.kind] end
  return key == "item" and lowerItem(e) or (e[key] or ""):lower()
end

--- The item an event is about, as a data key and name, when Goldwright knows its name.
---@param name string
---@return number|string|nil key
local function itemKeyOf(name)
  local want = name:lower()
  for _, m in ipairs(GW.ItemNames.Match(name, 8)) do
    if m.name:lower() == want then return m.key end
  end
  return nil
end

--- The events of the period and character choice, sorted by the Ledger's column. Each row's sort
--- value is worked out once before sorting, not in every comparison: 90 days of a busy seller is
--- tens of thousands of events. The sorted list is kept until the period, whose events, the column,
--- the order or the record changes, so typing in the filter box and the kind buttons only filter it.
---@param who GoldwrightLedgerWho|nil
---@return GoldwrightLedgerEvent[]
local function sortedEvents(who)
  local all = GW.LedgerEvents(nil)
  local first, last = all[1], all[#all]
  local stamp = table.concat({
    period,
    who and who.char or "",
    who and who.hk or "",
    led.sort,
    tostring(led.desc),
    #all,
    first and first.t or 0,
    last and last.t or 0,
    math.floor(GetServerTime() / 3600), -- the period's start moves on: read again every hour
  }, "|")
  if led.sorted and led.sortedStamp == stamp then return led.sorted end
  local key, list = led.sort, {}
  for i, e in ipairs(GW.LedgerEvents(period, who)) do
    list[i] = { e = e, v = sortValue(e, key), t = e.t, i = i }
  end
  local desc = led.desc
  table.sort(list, function(a, b)
    local va, vb = a.v, b.v
    if va == vb then -- ties: newest first, then the record's order
      if a.t ~= b.t then return a.t > b.t end
      return a.i < b.i
    end
    if va == nil then return false end -- no money (expired, cancelled): always last
    if vb == nil then return true end
    if desc then return va > vb end
    return va < vb
  end)
  local sorted = {}
  for n, x in ipairs(list) do
    sorted[n] = x.e
  end
  led.sorted, led.sortedStamp = sorted, stamp
  return sorted
end

--- The events of the period and character choice that pass the Ledger's filters, sorted.
---@param who GoldwrightLedgerWho|nil
---@return GoldwrightLedgerEvent[]
local function ledgerRows(who)
  local want, kinds, rows = led.filter:lower(), led.kinds, {}
  for _, e in ipairs(sortedEvents(who)) do
    if kinds[e.kind] and (want == "" or lowerItem(e):find(want, 1, true)) then rows[#rows + 1] = e end
  end
  return rows
end

--- Draws the Ledger's rows, headers and the line under it from led.rows.
local function drawLedger()
  local lv = view.ledger
  local rows = led.rows
  led.offset = math.max(0, math.min(led.offset, #rows - LEDGER_ROWS))
  for _, h in ipairs(lv.heads) do
    local on = h.key == led.sort
    setColor(h.text, on and UI.WHITE or GREY)
    h.arrow:SetShown(on)
    if led.desc then
      h.arrow:SetTexCoord(0, 0.5625, 0, 1)
    else
      h.arrow:SetTexCoord(0, 0.5625, 1, 0)
    end
  end
  for i, r in ipairs(lv.rows) do
    local e = rows[led.offset + i]
    r.e = e
    if e then
      local total = eventTotal(e)
      r.cells[1]:SetText(GW.DateLabel(e.t))
      r.cells[2]:SetText(KIND_LABEL[e.kind] or "")
      r.cells[3]:SetText(e.item or "")
      r.cells[4]:SetText(GW.Number(e.qty))
      r.cells[5]:SetText(total and GW.Money(math.floor(total / math.max(1, e.qty) + 0.5)) or "")
      r.cells[6]:SetText(total and GW.Money(total) or "")
      r.cells[7]:SetText(e.char or "")
      r:Show()
    else
      r:Hide()
    end
  end
  lv.none:SetShown(#rows == 0)
  local earned, spent = 0, 0
  for _, e in ipairs(rows) do
    if e.kind == "sold" then
      earned = earned + eventTotal(e)
    elseif e.kind == "bought" then
      spent = spent + e.money
    end
  end
  lv.sum:SetText(
    GW.PluralCount(#rows, "%s event", "%s events")
      .. GW.SEP
      .. string.format(L["Earned %s"], GW.Money(earned))
      .. GW.SEP
      .. string.format(L["Spent %s"], GW.Money(spent))
  )
end

--- Reads the Ledger's rows again and draws them.
---@param who GoldwrightLedgerWho|nil
local function renderLedger(who)
  local lv = view.ledger
  for _, b in ipairs(lv.kindButtons) do
    UI.SetSelected(b, led.kinds[b.kind] == true)
  end
  led.rows = ledgerRows(who)
  drawLedger()
end

--- Builds the Ledger tab's frames on `parent`.
---@param parent table
local function buildLedger(parent)
  local lv = CreateFrame("Frame", nil, parent)
  lv:SetAllPoints()
  view.ledger = lv

  -- Which kinds of event are shown: each a toggle, all on at first.
  lv.kindButtons = {}
  local prev
  for i, kind in ipairs(KINDS) do
    local b = UI.ToggleButton(lv, KIND_LABEL[kind], 90, 22, function()
      led.kinds[kind] = not led.kinds[kind] or nil
      led.offset = 0
      render()
    end)
    b.kind = kind
    if i == 1 then
      b:SetPoint("TOPLEFT", 16, -44 - 40)
    else
      b:SetPoint("LEFT", prev, "RIGHT", 4, 0)
    end
    lv.kindButtons[i] = b
    prev = b
  end
  lv.filter = UI.NewEditBox(lv)
  lv.filter:SetSize(180, 20)
  lv.filter:SetPoint("TOPRIGHT", -16, -45 - 40)
  lv.filter:SetAutoFocus(false)
  lv.filter:SetMaxLetters(40)
  lv.filter.placeholder = fs(lv.filter, "GameFontDisable", "LEFT")
  lv.filter.placeholder:SetPoint("LEFT", 2, 0)
  lv.filter.placeholder:SetText(L["Filter items"])
  lv.filter:SetScript("OnTextChanged", function(self)
    local text = self:GetText() or ""
    self.placeholder:SetShown(text == "")
    if text == led.filter then return end
    led.filter = text
    led.offset = 0
    render()
  end)
  lv.filter:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  lv.filter:SetScript("OnEscapePressed", function(self)
    self:SetText("")
    self:ClearFocus()
  end)

  -- Column headers: a click sorts by the column, a second click turns the order around.
  lv.heads = {}
  for i, c in ipairs(LEDGER_COLS) do
    local h = CreateFrame("Button", nil, lv)
    h:SetPoint("TOPLEFT", c.x, -76 - 40)
    h:SetSize(c.w, 16)
    h.key = c.key
    h.text = fs(h, "GameFontHighlightSmall", c.justify or "LEFT")
    h.text:SetAllPoints()
    h.text:SetText(c.label)
    h.text:SetWordWrap(false)
    h.arrow = h:CreateTexture(nil, "ARTWORK")
    h.arrow:SetTexture(SORT_ARROW)
    h.arrow:SetSize(9, 8)
    if c.justify == "RIGHT" then
      h.arrow:SetPoint("RIGHT", h, "LEFT", -2, 0)
    else
      h.arrow:SetPoint("LEFT", h.text, "LEFT", math.min(c.w - 10, h.text:GetStringWidth() + 3), 0)
    end
    h:SetScript("OnClick", function()
      if led.sort == c.key then
        led.desc = not led.desc
      else
        -- numbers and dates start highest first, words A to Z
        led.sort, led.desc = c.key, not (c.key == "kind" or c.key == "item" or c.key == "char")
      end
      led.offset = 0
      render()
    end)
    lv.heads[i] = h
  end

  local list = CreateFrame("Frame", nil, lv)
  list:SetPoint("TOPLEFT", 8, -96 - 40)
  list:SetSize(768, LEDGER_ROWS * LEDGER_ROW_H)
  list:EnableMouseWheel(true)
  list:SetScript("OnMouseWheel", function(_, delta)
    led.offset = math.max(0, math.min(led.offset - delta * 3, math.max(0, #led.rows - LEDGER_ROWS)))
    drawLedger()
  end)
  lv.list = list
  lv.rows = {}
  for i = 1, LEDGER_ROWS do
    local r = CreateFrame("Button", nil, list)
    r:SetSize(768, LEDGER_ROW_H)
    r:SetPoint("TOPLEFT", 0, -(i - 1) * LEDGER_ROW_H)
    r:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    UI.Stripe(r, i)
    r.cells = {}
    for j, c in ipairs(LEDGER_COLS) do
      local f = fs(r, "GameFontHighlightSmall", c.justify or "LEFT")
      f:SetPoint("LEFT", c.x - 8, 0)
      f:SetWidth(c.w)
      f:SetWordWrap(false)
      r.cells[j] = f
    end
    -- A click opens the item's Market window on Your trades, when Goldwright knows the item.
    r:SetScript("OnClick", function(self)
      local e = self.e
      local key = e and itemKeyOf(e.item or "")
      if not (key and GW.SellCharts) then return end
      GW.SellCharts.OpenMarket(key, e.item, period == 7 and 7 or 30)
      GW.SellCharts.MarketTab("trades")
    end)
    r:SetScript("OnEnter", function(self)
      local e = self.e
      if not e then return end
      local key = itemKeyOf(e.item or "")
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      local id = key and tonumber(tostring(key):match("^%d+"))
      if id and GameTooltip.SetItemByID then
        GameTooltip:SetItemByID(id)
      else
        GameTooltip:SetText(e.item or "")
      end
      if key then GameTooltip:AddLine(L["Click: open in the Market window"], 0.5, 0.8, 1) end
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    lv.rows[i] = r
  end
  if GW.Gamepad then GW.Gamepad.ScrollList(list, function() return lv.rows end, function() return led.offset end) end
  lv.none = fs(lv, "GameFontDisable", "LEFT")
  lv.none:SetPoint("TOPLEFT", 16, -100 - 40)
  lv.none:SetText(L["No events match."])
  lv.sum = fs(lv, "GameFontHighlightSmall", "LEFT")
  lv.sum:SetPoint("BOTTOMLEFT", 16, 30)
  lv.sum:SetWidth(720)
end

--- Fills the view from the record.
render = function()
  if not (view and view:IsShown()) then return end
  -- Whose sales: this character, or all your characters in its house (#79). Everything below the
  -- top bar follows.
  local who = GW.LedgerWho()
  local all = GW.LedgerScope() == "all"
  local _, name = GW.CharacterKey()
  local house = houseLabel()
  fitButton(view.charButton, name or L["This character"])
  fitButton(view.allButton, string.format(L["All %s characters (%d)"], house, GW.LedgerCharacterCount(who and who.hk)))
  UI.SetSelected(view.charButton, not all)
  UI.SetSelected(view.allButton, all)
  view.note:SetText(
    all
        and string.format(
          L["Sales of your %s characters, from auction mail read when you open a mailbox. Export and Import always take every character's sales. Buyer names are never stored."],
          house
        )
      or string.format(
        L["Sales of %s only, from auction mail read when you open a mailbox. Export and Import always take every character's sales. Buyer names are never stored."],
        name or L["This character"]
      )
  )
  for _, b in ipairs(view.periodButtons) do
    UI.SetSelected(b, b.days == period)
  end
  local ledger = salesTab() == "ledger"
  UI.SetSelected(view.overviewButton, not ledger)
  UI.SetSelected(view.ledgerButton, ledger)
  if ledger then
    view.note:SetText(
      L["Click a column's name to sort by it, or a row to open the item's Market window. Export takes the events shown; Import always merges everything."]
    )
  end
  local record = GW.LedgerEvents(nil) -- the whole record: empty means no auction mail read yet
  view.empty:SetShown(#record == 0)
  view.content:SetShown(#record > 0 and not ledger)
  view.ledger:SetShown(#record > 0 and ledger)
  view.session:SetText(GW.Plural(GW.session.sold, "This session: %d sale", "This session: %d sales"))
  if #record == 0 then return end
  if ledger then return renderLedger(who) end

  local t = GW.LedgerTotals(period, who)
  view.net:SetText(GW.Money(t.net))
  view.sold:SetText(GW.PluralCount(t.sold, "%s unit", "%s units"))
  view.spent:SetText(GW.Money(t.spent))
  view.unsold:SetText(GW.PluralCount(t.unsold, "%s unit", "%s units"))

  local items = GW.LedgerItems(period, who)
  local shown = 0
  for _, x in ipairs(items) do
    if x.sold > 0 and shown < BEST_ROWS then
      shown = shown + 1
      local r = view.best[shown]
      r[1]:SetText(x.item)
      r[2]:SetText(GW.Number(x.sold))
      r[3]:SetText(GW.Money(x.net))
      r[4]:SetText(string.format("%d%%", math.floor(x.rate * 100 + 0.5)))
    end
  end
  for i = shown + 1, BEST_ROWS do
    for _, c in ipairs(view.best[i]) do
      c:SetText("")
    end
  end
  view.bestNone:SetShown(shown == 0)

  local back = {}
  for _, x in ipairs(items) do
    if x.returns >= BACK_MIN and x.rate <= BACK_MAX_RATE then back[#back + 1] = x end
  end
  table.sort(back, function(a, b) return a.returns > b.returns end)
  for i = 1, BACK_ROWS do
    local x = back[i]
    view.back[i]:SetText(
      x
          and string.format(
            L["%s · back %s · %d%% of yours sold"],
            x.item,
            GW.Plural(x.returns, "%d time", "%d times"),
            math.floor(x.rate * 100 + 0.5)
          )
        or ""
    )
  end
  view.backNone:SetShown(#back == 0)
  view.backHint:SetShown(#back > 0)

  local recent = GW.LedgerEvents(nil, who)
  for i = 1, RECENT_ROWS do
    local e = recent[#recent - i + 1]
    view.recent[i]:SetText(e and eventText(e, all) or "")
    view.recentHit[i]:SetShown(e ~= nil)
  end

  -- Earlier months are kept as totals per house, not per character, so only that view shows them.
  local months = all and GW.LedgerMonths(who and who.hk) or {}
  local parts = {}
  for i = 1, math.min(3, #months) do
    parts[#parts + 1] = string.format("%s %s", months[i].month, GW.Money(months[i].net))
  end
  view.months:SetText(#parts > 0 and string.format(L["Earlier months, earned: %s"], table.concat(parts, GW.SEP)) or "")
end

--- The export / import window (built on first use), like the shopping lists'.
local io

--- Opens the window: export shows the record as text to copy; import merges pasted text.
---@param mode "export"|"import"
showIO = function(mode)
  if not io then
    io = UI.Window("GoldwrightSalesIO", 520, 360, { strata = "FULLSCREEN_DIALOG" }) -- above the Sales window
    io:SetPoint("CENTER")
    io.hint = fs(io, "GameFontHighlightSmall", "LEFT")
    io.hint:SetPoint("TOPLEFT", 18, -32)
    io.hint:SetWidth(480)
    local area
    area, io.box = UI.TextArea(io, 440)
    area:SetPoint("TOPLEFT", 14, -54)
    area:SetPoint("BOTTOMRIGHT", -14, 48)
    io.box:SetScript("OnEditFocusGained", function(self)
      if io.mode == "export" then self:HighlightText() end
    end)
    io.ok = UI.Button(io, "", 120, 24, function()
      if io.mode == "import" then
        local added, skipped, problem = GW.ImportLedger(io.box:GetText())
        local msg = GW.Plural(added, "Merged: %d new entry.", "Merged: %d new entries.")
          .. " "
          .. GW.Plural(skipped, "%d was already here.", "%d were already here.")
        if problem then msg = (added + skipped > 0 and msg .. " " or "") .. problem end
        if view then
          view.toast:SetText(msg)
          setColor(view.toast, (added + skipped > 0 and not problem) and GW.SIGNAL_BLUE or GW.SIGNAL_ORANGE)
        end
        GW.Print("%s", msg)
      end
      io:Hide()
      render()
    end)
    io.ok:SetPoint("BOTTOMRIGHT", -16, 16)
  end
  io.mode = mode
  UI.SetTitle(io, mode == "import" and L["Import Sales"] or L["Export Sales"])
  if mode == "import" then
    io.hint:SetText(L["Paste the text from Export on your other computer. Entries already here are skipped."])
    io.box:SetText("")
    if io.box.SetMaxLetters then io.box:SetMaxLetters(GW.LEDGER_IMPORT_LIMITS.chars + 1) end
    io.ok:SetText(L["Merge"])
  else
    -- The period chosen in the window (7 / 30 / 90 days): merging often keeps the text short. On
    -- the Ledger tab only the events it shows (#34).
    local keep
    if view and salesTab() == "ledger" then
      local shown = {}
      for _, e in ipairs(ledgerRows(GW.LedgerWho())) do
        shown[e] = true
      end
      keep = function(e) return shown[e] == true end
    end
    local text, count = GW.ExportLedger(period, keep)
    io.hint:SetText(
      GW.PluralCount(count, "%s entry", "%s entries")
        .. GW.SEP
        .. GW.Plural(period, "the last %d day", "the last %d days")
        .. ". "
        .. L["Copy this text (Ctrl+A, then Ctrl+C), then use Import on your other computer."]
    )
    if io.box.SetMaxLetters then io.box:SetMaxLetters(0) end
    io.box:SetText(text)
    io.ok:SetText(L["Close"])
    io.box:HighlightText()
  end
  io:Show()
  io.box:SetFocus()
end

--- Creates the view's frames on `parent`.
---@param parent table
local function build(parent)
  view = CreateFrame("Frame", nil, parent)
  view:SetAllPoints()

  -- The top bar (#79): whose sales the rest of the window shows, and Export / Import, which always
  -- take the whole record.
  local showing = fs(view, "GameFontHighlightSmall", "LEFT")
  showing:SetPoint("TOPLEFT", 16, -15)
  showing:SetText(L["Showing"])
  setColor(showing, GREY)
  view.charButton = UI.ToggleButton(view, "", 130, 22, function()
    GW.SetLedgerScope("char")
    render()
  end)
  view.charButton:SetPoint("LEFT", showing, "RIGHT", 8, 0)
  view.allButton = UI.ToggleButton(view, "", 150, 22, function()
    GW.SetLedgerScope("all")
    render()
  end)
  view.allButton:SetPoint("LEFT", view.charButton, "RIGHT", 4, 0)
  view.importButton = UI.Button(view, L["Import"], 80, 22, function() showIO("import") end)
  view.importButton:SetPoint("TOPRIGHT", -16, -10)
  view.exportButton = UI.Button(view, L["Export"], 80, 22, function() showIO("export") end)
  view.exportButton:SetPoint("RIGHT", view.importButton, "LEFT", -4, 0)
  UI.HoverTip(
    view.exportButton,
    L["Copy your record to merge it into Goldwright on another computer (Import there). WoW keeps add-on data per computer."]
  )
  local rule = UI.Rule(view)
  rule:SetPoint("TOPLEFT", 8, -TOP + 2)
  rule:SetPoint("TOPRIGHT", -8, -TOP + 2)
  rule:SetHeight(1)

  view.periodButtons = {}
  local prev
  for i, days in ipairs(PERIODS) do
    local b = UI.ToggleButton(view, GW.Plural(days, "%d day", "%d days"), 80, 22, function()
      period = days
      render()
    end)
    b.days = days
    if i == 1 then
      b:SetPoint("TOPLEFT", 16, -10 - TOP)
    else
      b:SetPoint("LEFT", prev, "RIGHT", 4, 0)
    end
    view.periodButtons[i] = b
    prev = b
  end
  -- Overview / Ledger (#34), apart from the period buttons.
  local function setTab(key)
    GoldwrightDB.salesTab = key == "ledger" and "ledger" or nil
    render()
  end
  view.overviewButton = UI.ToggleButton(view, L["Overview"], 100, 22, function() setTab("overview") end)
  view.overviewButton:SetPoint("LEFT", prev, "RIGHT", 28, 0)
  view.ledgerButton = UI.ToggleButton(view, L["Ledger"], 100, 22, function() setTab("ledger") end)
  view.ledgerButton:SetPoint("LEFT", view.overviewButton, "RIGHT", 4, 0)
  view.session = fs(view, "GameFontHighlightSmall", "RIGHT")
  view.session:SetPoint("TOPRIGHT", -16, -15 - TOP)
  -- The merge result, on its own line above the footer (the top row is full).
  view.toast = fs(view, "GameFontHighlightSmall", "LEFT")
  view.toast:SetPoint("BOTTOMLEFT", 16, 48)
  view.toast:SetWidth(720)

  -- Nothing recorded yet.
  view.empty = CreateFrame("Frame", nil, view)
  view.empty:SetAllPoints()
  local et = fs(view.empty, "GameFontNormalLarge", "LEFT")
  et:SetPoint("TOPLEFT", 16, -60 - TOP)
  et:SetText(L["No auction mail read yet"])
  local ed = fs(view.empty, "GameFontHighlight", "LEFT")
  ed:SetPoint("TOPLEFT", 16, -88 - TOP)
  ed:SetWidth(720)
  ed:SetText(
    L["Open a mailbox: Goldwright reads your auction mail (sales, purchases and items that came back unsold) and keeps your record from now on. Nothing is taken out of the mail."]
  )

  local c = CreateFrame("Frame", nil, view)
  c:SetAllPoints()
  view.content = c
  view.net = kpi(c, 16, L["Earned after the cut"])
  view.sold = kpi(c, 200, L["Sold"])
  view.spent = kpi(c, 340, L["Spent buying"])
  view.unsold = kpi(c, 500, L["Came back unsold"])

  UI.Header(c, L["Best sellers"], 16, -100 - TOP)
  local head = row(c, -122 - TOP, BEST_COLS)
  head[1]:SetText(L["Item"])
  head[2]:SetText(L["Sold"])
  head[3]:SetText(L["Earned"])
  head[4]:SetText(L["Of yours sold"])
  for _, h in ipairs(head) do
    setColor(h, GREY)
  end
  view.best = {}
  for i = 1, BEST_ROWS do
    view.best[i] = row(c, -122 - TOP - i * 18, BEST_COLS)
  end
  view.bestNone = fs(c, "GameFontDisable", "LEFT")
  view.bestNone:SetPoint("TOPLEFT", 16, -144 - TOP)
  view.bestNone:SetText(L["Nothing sold in this period."])

  UI.Header(c, L["Keeps coming back unsold"], 460, -100 - TOP)
  view.back = {}
  for i = 1, BACK_ROWS do
    local l = fs(c, "GameFontHighlightSmall", "LEFT")
    l:SetPoint("TOPLEFT", 460, -104 - TOP - i * 18)
    l:SetWidth(300)
    l:SetWordWrap(false)
    view.back[i] = l
  end
  view.backNone = fs(c, "GameFontDisable", "LEFT")
  view.backNone:SetPoint("TOPLEFT", 460, -122 - TOP)
  view.backNone:SetText(L["Nothing so far."])
  view.backHint = fs(c, "GameFontDisableSmall", "LEFT")
  view.backHint:SetPoint("TOPLEFT", 460, -104 - TOP - (BACK_ROWS + 1) * 18)
  view.backHint:SetWidth(300)
  view.backHint:SetText(L["Price it lower, or sell it to a vendor."])

  UI.Header(c, L["Latest"], 460, -250 - TOP)
  view.recent = {}
  view.recentHit = {}
  for i = 1, RECENT_ROWS do
    local l = fs(c, "GameFontHighlightSmall", "LEFT")
    l:SetPoint("TOPLEFT", 460, -254 - TOP - i * 18)
    l:SetWidth(300)
    l:SetWordWrap(false)
    view.recent[i] = l
    -- a click on an event opens the Ledger (#34)
    local hit = CreateFrame("Button", nil, c)
    hit:SetPoint("TOPLEFT", l, "TOPLEFT", -2, 2)
    hit:SetSize(304, 16)
    hit:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    hit:SetScript("OnClick", function()
      GoldwrightDB.salesTab = "ledger"
      render()
    end)
    UI.HoverTip(hit, L["Click: see every event in the Ledger"])
    view.recentHit[i] = hit
  end

  view.months = fs(c, "GameFontHighlightSmall", "LEFT")
  view.months:SetPoint("BOTTOMLEFT", 16, 30)
  view.months:SetWidth(720)
  -- Whose sales are shown, in words (filled by render).
  view.note = fs(view, "GameFontDisableSmall", "LEFT")
  view.note:SetPoint("BOTTOMLEFT", 16, 12)
  view.note:SetWidth(720)
  buildLedger(view)
end

--- Redraws when the record changes (new mail, a sale message).
function GW.OnLedgerChanged() render() end

--- The Sales view, shown and hidden by the panel's tab bar (SellPanel.lua) and by its own window.
GW.SalesView = {}

--- Shows the view on `parent` (the panel's inset or the Sales window), building it on first use.
---@param parent table
function GW.SalesView.Show(parent)
  if not view then build(parent) end
  if view:GetParent() ~= parent then
    view:SetParent(parent)
    view:ClearAllPoints()
    view:SetAllPoints()
  end
  view:Show()
  render()
end

--- Hides the view.
function GW.SalesView.Hide()
  if view then view:Hide() end
end

--- For tests and /dump: the view's frames.
---@return table|nil view
---@return table|nil window
function GW.SalesView.Debug() return view, window end

--- Opens the Sales window (from the launcher, /gw sales, the panel's Sales button or the mailbox).
function GW.OpenSales()
  if not window then
    -- The same strata as the Goldwright panel: it opens in front, and a click brings either one
    -- forward (UI.Window: top-level).
    window =
      UI.Window("GoldwrightSalesFrame", 800, 560, { title = "Goldwright" .. GW.SEP .. L["Sales"], movable = true })
    window:SetPoint("CENTER")
    local inset = window.Inset or window
    if window.Inset then
      window.Inset:ClearAllPoints()
      window.Inset:SetPoint("TOPLEFT", 8, -30)
      window.Inset:SetPoint("BOTTOMRIGHT", -8, 8)
    end
    window.inset = inset
    window:SetScript("OnHide", function()
      if view and view:GetParent() == inset then view:Hide() end
    end)
  end
  window:Show()
  window:Raise() -- already open behind the panel: bring it forward
  GW.SalesView.Show(window.inset)
end

-- A small button beside the mailbox, shown with it (setting "mailButton"). It only opens our window:
-- nothing of the game's mail window is changed.
local mailButton
local mailEvents = CreateFrame("Frame")
pcall(mailEvents.RegisterEvent, mailEvents, "MAIL_SHOW")
mailEvents:SetScript("OnEvent", function()
  if not (MailFrame and GW.Opt("mailButton")) then
    if mailButton then mailButton:Hide() end
    return
  end
  if not mailButton then
    mailButton = UI.Button(MailFrame, L["Your Sales"], 100, 22, function() GW.OpenSales() end)
    mailButton:SetPoint("TOPLEFT", MailFrame, "TOPRIGHT", 4, -30)
    UI.HoverTip(mailButton, "Goldwright")
  end
  mailButton:Show()
end)

--- For tests: the mailbox button, once the mailbox has been opened.
---@return table|nil
function GW.SalesView.MailButton() return mailButton end
