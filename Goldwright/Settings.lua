--- Settings pages (SET) in the game's Options > AddOns > Goldwright, also opened by /gw config, the
--- launcher and the panel's Settings button. The main page (money, look, launcher, data, Reset) has
--- three pages under its + (goldwright-addon #104): Tooltip, Selling and Crafting. A client without
--- sub-pages gets everything on the one page. Built from plain UI templates (check buttons, buttons,
--- edit boxes), not the newer settings widgets. Every change applies at once (GW.SetOpt ->
--- GW.ApplyOptions), without /reload.
local _, GW = ...
local L = GW.L

local frame = CreateFrame("Frame", "GoldwrightSettingsFrame")
frame.name = "Goldwright"
local category -- the Settings category (newer clients only)
local controls = {} -- refresh functions, one per control of a built page: each sets it from the saved options
local split = false -- true once the sub-pages are registered under Goldwright's +

local UI = GW.UI
local fs, setColor = UI.FontString, UI.SetColor
local GREY = UI.GREY

---------------------------------------------------------------------------
-- widgets: each registers a refresh function in `controls`
---------------------------------------------------------------------------
local Y -- cursor while building
local content

--- A section heading at the cursor.
---@param text string
local function heading(text)
  Y = Y - 14
  local h = fs(content, "GameFontNormal", "LEFT")
  h:SetPoint("TOPLEFT", 16, Y)
  h:SetText(text)
  Y = Y - 22
end

--- A small grey note at the cursor (two lines of space when it wraps).
---@param text string
---@param x? number left offset (default 40)
---@return table fontString
local function note(text, x)
  local f = fs(content, "GameFontDisableSmall", "LEFT")
  f:SetPoint("TOPLEFT", x or 40, Y + 4)
  f:SetWidth(560)
  f:SetText(text)
  -- one line 18, two lines 30; a third (longer languages) makes room instead of running into the next setting
  local h = f:GetStringHeight()
  Y = Y - (h > 26 and math.ceil(h) + 8 or h > 14 and 30 or 18)
  return f
end

-- Texts that name the Expanded view key (#45): one with %s for the key, one for None.
local AVG_KEY = L["The 7- and 30-day average price (hold %s), and a line when the min price is well above or below it."]
local AVG_NOKEY =
  L["A line when the min price is well above or below the average price. The 7- and 30-day averages need an Expanded view key."]
local STACK_KEY =
  L["Whole Stack: shows the price of the whole stack (hold %s to see one item's price). One Item: shows the price of one item (hold %s to see the stack's price). Both: shows both prices."]
local STACK_NOKEY =
  L["Whole Stack: shows the price of the whole stack. One Item: shows the price of one item. Both: shows both prices."]

--- The name of the Expanded view key in the client's language, or nil when it is None.
---@return string|nil
local function expandKeyName()
  local k = GW.Opt("expandKey")
  return (k == "SHIFT" and L["Shift"]) or (k == "CTRL" and L["Ctrl"]) or (k == "ALT" and L["Alt"]) or nil
end

--- A settings text naming the Expanded view key the player picked (every %s), or the text without
--- a key when it is None: a note never tells you to hold a key you didn't pick (#45).
---@param withKey string translated text with %s for the key
---@param noKey string translated text for None
---@return string
local function keyText(withKey, noKey)
  local key = expandKeyName()
  if not key then return noKey end
  return (withKey:gsub("%%s", function() return key end))
end

--- A check button bound to a boolean option.
---@param label string
---@param key string option key (GW.Opt / GW.SetOpt)
---@param tip? string|fun(): string tooltip text (a function: read each time it shows)
---@return table checkButton
local function check(label, key, tip)
  local cb = UI.NewCheckButton(content)
  cb:SetSize(24, 24)
  cb:SetPoint("TOPLEFT", 16, Y)
  local text = cb.Text or cb.text
  if not text then
    text = fs(cb, "GameFontHighlight", "LEFT")
    text:SetPoint("LEFT", cb, "RIGHT", 4, 0)
  end
  text:SetText(label)
  cb.label = text
  cb:SetScript("OnClick", function(self) GW.SetOpt(key, self:GetChecked() and true or false) end)
  if tip then
    cb:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText(type(tip) == "function" and tip() or tip, 1, 1, 1, 1, true)
      GameTooltip:Show()
    end)
    cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
  end
  table.insert(controls, function() cb:SetChecked(GW.Opt(key) and true or false) end)
  Y = Y - 26
  return cb
end

--- A row of buttons acting as radio buttons for one option; the button of the current value stays
--- highlighted.
---@param label string
---@param key string option key
---@param options table[] { value, buttonText } pairs
---@param onChange? fun(value: any) called after the option is set
local function choice(label, key, options, onChange)
  local l = fs(content, "GameFontHighlight", "LEFT")
  l:SetPoint("TOPLEFT", 20, Y - 4)
  l:SetText(label)
  local buttons = {}
  local x = 220
  for _, o in ipairs(options) do
    local b = UI.NewButton(content)
    b:SetText(o[2])
    b:SetSize(math.max(64, (b:GetFontString() and b:GetFontString():GetStringWidth() or 40) + 24), 22)
    b:SetPoint("TOPLEFT", x, Y)
    x = x + b:GetWidth() + 4
    b:SetScript("OnClick", function()
      GW.SetOpt(key, o[1])
      if onChange then onChange(o[1]) end
    end)
    buttons[#buttons + 1] = { b = b, value = o[1] }
  end
  table.insert(controls, function()
    for _, x2 in ipairs(buttons) do
      if GW.Opt(key) == x2.value then
        x2.b:LockHighlight()
      else
        x2.b:UnlockHighlight()
      end
    end
  end)
  Y = Y - 28
end

--- A whole-number box (up to 3 digits) with a unit after it. Enter or leaving the box saves the
--- value clamped to min..max; Escape restores the saved value.
---@param label string
---@param key string option key
---@param min number
---@param max number
---@param unit? string text after the box
---@param tip? string grey hint after the unit
local function number(label, key, min, max, unit, tip)
  local l = fs(content, "GameFontHighlight", "LEFT")
  l:SetPoint("TOPLEFT", 20, Y - 4)
  l:SetText(label)
  local box = UI.NewEditBox(content)
  box:SetSize(44, 22)
  box:SetPoint("TOPLEFT", 226, Y)
  box:SetAutoFocus(false)
  box:SetNumeric(true)
  box:SetMaxLetters(3)
  local u = fs(content, "GameFontHighlight", "LEFT")
  u:SetPoint("LEFT", box, "RIGHT", 6, 0)
  u:SetText(unit or "")
  local function commit(self)
    local v = tonumber(self:GetText())
    if v then GW.SetOpt(key, math.max(min, math.min(max, math.floor(v)))) end
    self:SetText(tostring(GW.Opt(key)))
    self:ClearFocus()
  end
  box:SetScript("OnEnterPressed", commit)
  box:SetScript("OnEditFocusLost", commit)
  box:SetScript("OnEscapePressed", function(self)
    self:SetText(tostring(GW.Opt(key)))
    self:ClearFocus()
  end)
  if tip then
    local t = fs(content, "GameFontDisableSmall", "LEFT")
    t:SetPoint("LEFT", u, "RIGHT", 10, 0)
    t:SetText(tip)
  end
  table.insert(controls, function()
    if not box:HasFocus() then box:SetText(tostring(GW.Opt(key))) end
  end)
  Y = Y - 28
end

--- A button at the cursor (the caller moves the cursor).
---@param label string
---@param x? number left offset (default 20)
---@param width? number (default 140)
---@param onClick function
---@return table button
local function button(label, x, width, onClick)
  local b = UI.Button(content, label, width or 140, 22, onClick)
  b:SetPoint("TOPLEFT", x or 20, Y)
  return b
end

--- Sets every control of the built pages from the saved options.
local function refresh()
  for _, fn in ipairs(controls) do
    fn()
  end
end

---------------------------------------------------------------------------
-- the page
---------------------------------------------------------------------------
StaticPopupDialogs.GOLDWRIGHT_RESET = {
  text = L["Reset all Goldwright settings to their defaults?\nYour hidden items and remembered durations stay."],
  button1 = YES or "Yes",
  button2 = NO or "No",
  OnAccept = function()
    GW.ResetOptions()
    GW.Print(L["Settings reset to defaults."])
  end,
  timeout = 0,
  whileDead = true,
  hideOnEscape = true,
}

--- Makes a page's scroll frame on first show and points the widgets (content, Y) at it.
---@param page table frame
local function scaffold(page)
  -- Blizzard's Options window is see-through (about 70% in Forever). A dark layer behind the page
  -- keeps a little of that but makes the text readable over a busy world (decided 2026-11-10).
  local shade = page:CreateTexture(nil, "BACKGROUND")
  shade:SetAllPoints()
  shade:SetColorTexture(0.03, 0.03, 0.04, 0.6)
  local scroll
  local ok = pcall(function() scroll = CreateFrame("ScrollFrame", nil, page, "UIPanelScrollFrameTemplate") end)
  if not ok or not scroll then scroll = CreateFrame("ScrollFrame", nil, page, "ScrollFrameTemplate") end
  UI.Skin("scrollbar", scroll.ScrollBar)
  scroll:SetPoint("TOPLEFT", 0, -8)
  scroll:SetPoint("BOTTOMRIGHT", -28, 8)
  content = CreateFrame("Frame", nil, scroll)
  content:SetSize(620, 1200)
  scroll:SetScrollChild(content)
  Y = -4
end

--- A page's large title at the cursor, with an optional line after it.
---@param text string
---@param tagline? string
local function pageTitle(text, tagline)
  local title = fs(content, "GameFontNormalLarge", "LEFT")
  title:SetPoint("TOPLEFT", 16, Y)
  title:SetText(text)
  if tagline then
    local tag = fs(content, "GameFontHighlightSmall", "LEFT")
    tag:SetPoint("LEFT", title, "RIGHT", 10, 0)
    tag:SetText(tagline)
  end
  Y = Y - 24
end

--- Tooltip page: what the tooltip shows, other auction houses and the signals.
local function buildTooltip()
  check(
    L["Min price (cheapest real listing)"],
    "ttNow",
    L["The cheapest listing right now, after skipping likely bait."]
  )
  check(L["Average prices and buy / sell signal"], "ttNormal", function() return keyText(AVG_KEY, AVG_NOKEY) end)
  check(
    L["Sell rate and price trend"],
    "ttTrend",
    L["How fast it sells (proven sales, else an estimate) and how the average price moved this week."]
  )
  choice(
    L["Stack prices"],
    "ttStack",
    { { "stack", L["Whole Stack"] }, { "one", L["One Item"] }, { "both", L["Both"] } }
  )
  local stackNote = note(keyText(STACK_KEY, STACK_NOKEY), 20)
  table.insert(controls, function() stackNote:SetText(keyText(STACK_KEY, STACK_NOKEY)) end)
  check(L["Vendor comparison"], "ttVendor")
  check(
    L["Sell Price for one item"],
    "ttVendorPays",
    L["On a stack, the game's Sell Price line also shows what a vendor pays for one."]
  )
  check(
    L["Vendor sells for"],
    "ttVendorSells",
    L["What a vendor asks for the item, when Goldwright knows one you can buy from. The expanded view names the vendors and where they are."]
  )
  check(
    L["Disenchant value"],
    "ttDisenchant",
    L["What disenchanting gear gives on average at this auction house's normal prices."]
  )
  check(
    L["Your sales (expanded view)"],
    "ttSales",
    L["What you sold of the item, your last price and how much of yours sold, from your auction mail."]
  )
  check(
    L["Your purchases (expanded view)"],
    "ttBought",
    L["What you bought of the item, your last price for one and at which auction house, from your auction mail."]
  )
  check(string.format(L['"%s" for unknown items'], L["No auction data yet"]), "ttNoData")
  choice(
    L["Expanded view key"],
    "expandKey",
    { { "SHIFT", L["Shift"] }, { "CTRL", L["Ctrl"] }, { "ALT", L["Alt"] }, { "NONE", L["None"] } }
  )

  -- #24: one box per house with a fixed meaning; your own faction's box is ticked and locked.
  heading(L["Other auction houses"])
  local own = function() return GW.house and GW.house.side end
  for _, h in ipairs({
    { "A", L["Alliance prices"], L["Alliance auction house prices in tooltips and under the Sell tab's chart."] },
    { "H", L["Horde prices"], L["Horde auction house prices in tooltips and under the Sell tab's chart."] },
    {
      "N",
      L["Blackwater prices"],
      L["The neutral auction house, open to both factions: in tooltips and under the Sell tab's chart."],
    },
  }) do
    local side, label = h[1], h[2]
    local cb = check(label, GW.HOUSE_OPTION[side])
    note(h[3])
    table.insert(controls, function()
      local mine = own() == side
      local text = cb.label
      if text then
        text:SetText(mine and string.format(L["%s (your faction, always shown)"], label) or label)
        text:SetFontObject(mine and "GameFontDisable" or "GameFontHighlight")
      end
      if mine then
        cb:SetChecked(true)
        cb:Disable()
      else
        cb:Enable()
      end
    end)
  end
  check(L["Hint when another house pays more"], "ttBetter")
  note(
    L["When Blackwater (or, at Blackwater, your faction's house) pays clearly more after cuts, with proven buyers: in tooltips, on the Sell tab's bag list and in the Crafting panel."]
  )

  heading(L["Signals"])
  number(L["Tooltip signal outside"], "signalPct", 1, 90, L["% of average"], string.format(L["default %d"], 15))
  number(L["Better-house hint from"], "betterPct", 1, 500, L["% more, after cuts"], string.format(L["default %d"], 20))
end

--- Selling page: undercut, warnings, duration, mailbox and bait detection.
local function buildSelling()
  choice(L["Undercut by"], "undercut", { { "1c", L["1 Copper"] }, { "match", L["Match"] }, { "pct", L["Percent"] } })
  number(L["Percent under"], "undercutPct", 1, 50, L["%"], L["used with Percent"])
  number(L["Warn when below"], "belowPct", 1, 99, L["% of normal"], string.format(L["default %d"], 70))
  number(L["Note when above"], "abovePct", 101, 999, L["% of normal"], string.format(L["default %d"], 150))
  choice(L["Default duration"], "duration", { { 3, L["24 Hours"] }, { 2, L["8 Hours"] }, { 1, L["2 Hours"] } })
  check(L["Open Goldwright with the auction house"], "autoShow")
  check(L["Sound when an auction sells"], "saleSound")
  check(L["Sales button on the mailbox"], "mailButton")
  check(
    L["Mailbox summary in chat"],
    "mailSummary",
    L['One line after new auction mail is read, e.g. "Mailbox: 12 sales for 3g 40s · 4 expired".']
  )
  note(
    L["Key bindings for Post, Cancel next undercut and opening Goldwright: Options › Keybindings › AddOns › Goldwright."],
    20
  )

  heading(L["Bait detection"])
  check(
    L["Skip thin cheap listings when pricing"],
    "bait",
    L["Sellers price against the first real listing; buyers see bait as a deal."]
  )
  number(L["Thin = at most"], "baitShare", 1, 20, L["% of units listed"], string.format(L["default %d"], 1))
  number(L["...and more than"], "baitGap", 5, 90, L["% below the 5% depth price"], string.format(L["default %d"], 30))
  note(L["Applies to live listings in game. Data pack prices use the server's fixed rule (1%, 30%)."], 20)
end

--- Crafting page: the Crafting panel and the Level up planner.
local function buildCrafting()
  check(
    L["Open the Crafting panel with your professions"],
    "craftAutoShow",
    L["When this is off, open it with /gw craft while a profession window is open."]
  )
  choice(
    L["Value what you craft at"],
    "craftOutput",
    { { "normal", L["Normal price"] }, { "now", L["Lowest now"] } },
    function()
      if GW.RefreshCraftPanel then GW.RefreshCraftPanel() end
    end
  )
  note(
    L["Output value and profit in the Crafting panel. Normal price: what it usually sells for. Lowest now: today's cheapest listing, which can be far from what buyers pay."]
  )

  -- The Level up planner (LevelPlan.lua, #66, #67): set once, used the next time you plan, so a
  -- plan you have never changes by itself.
  heading(L["Level up"])
  choice(
    L["Route"],
    "levelRoute",
    { { "cheapest", L["Cheapest"] }, { "balanced", L["Balanced"] }, { "fastest", L["Fastest"] } }
  )
  note(L["Cheapest: the least gold. Balanced: a little more gold to save many crafts. Fastest: the fewest crafts."], 20)
  check(L["Count what vendors pay for what you make"], "levelVendor")
  note(L["Takes the vendor price of what you craft off the cost. Auction house resale is never counted."])
  check(L["Use trainer recipes only"], "levelTrainerOnly")
  note(
    L["Leaves out recipes trainers don't teach. Ones you know are still used. Where trainers teach nothing that helps, the route stops and names recipes that would continue it."]
  )
  check(L["Be ready for bad luck"], "levelBadLuck")
  note(L["Counts are enough 49 times in 50. Off: the average, so you may run short about half the time."])
  note(L["Used the next time you click Re-plan or pick a target."], 20)
end

-- The pages under Goldwright's + (#104), in the list's order.
local SUBPAGES = {
  { id = "Tooltip", name = L["Tooltip"], build = buildTooltip },
  { id = "Selling", name = L["Selling"], build = buildSelling },
  { id = "Crafting", name = L["Crafting"], build = buildCrafting },
}

--- Main page: money and look, launcher, data and Reset. Without sub-pages it holds their sections too.
local function buildMain()
  pageTitle("Goldwright", L["Auction house prices for WoW Forever"])
  if split then
    note(
      L["Tooltip, Selling and Crafting settings have their own pages: click the + next to Goldwright in this list."],
      20
    )
  else
    for _, p in ipairs(SUBPAGES) do
      heading(p.name)
      p.build()
    end
  end

  -- Goldwright's own look (Skin.lua): Blizzard flat or Goldwright dark.
  heading(L["Look"])
  choice(L["Money"], "money", { { "coins", L["Coin Icons"] }, { "letters", L["1g 23s 47c"] } })
  choice(L["Window look"], "look", { { "blizzard", L["Blizzard"] }, { "dark", L["Goldwright dark"] } })
  -- #23: smaller windows for the Steam Deck and small screens; applies at once
  choice(
    L["Window size"],
    "windowScale",
    { { 0.6, "60%" }, { 0.7, "70%" }, { 0.8, "80%" }, { 0.9, "90%" }, { 1, "100%" } },
    function() UI.ApplyWindowScale() end
  )
  note(L["Takes effect after /reload. With ElvUI or EllesmereUI, their look comes first."], 20)
  -- #86: off by default
  check(
    L["Highlight weekends"],
    "chartWeekends",
    L["A light band behind Saturday and Sunday on the daily price charts, to spot weekly patterns."]
  )
  -- Only with ElvUI installed: Goldwright's windows take ElvUI's look (UI.Skin in UI.lua).
  if type(ElvUI) == "table" then
    check(
      L["Match ElvUI's look"],
      "elvSkin",
      L["Goldwright's windows, buttons and boxes use ElvUI's style. Takes effect after /reload."]
    )
  end

  heading(L["Launcher"])
  local mm =
    check(L["Minimap button"], "minimap", L["Also in the add-on menu next to the minimap, when the game has one."])
  mm:SetScript("OnClick", function(self)
    if GW.SetMinimapShown then GW.SetMinimapShown(self:GetChecked() and true or false) end
  end)
  table.insert(controls, function() mm:SetChecked(GW.MinimapShown and GW.MinimapShown() or false) end)

  heading(L["Data"])
  local house = fs(content, "GameFontHighlight", "LEFT")
  house:SetPoint("TOPLEFT", 20, Y)
  house:SetWidth(580)
  Y = Y - 20
  local packLine = fs(content, "GameFontHighlightSmall", "LEFT")
  packLine:SetPoint("TOPLEFT", 20, Y)
  packLine:SetWidth(580)
  Y = Y - 26
  table.insert(controls, function()
    local h = GW.House()
    local override = GoldwrightDB and GoldwrightDB.rulesetOverride
    if (h.realm or "") == "" then
      -- WoW Forever hides the realm name (goldwright-addon #83): no empty quotes.
      local text = table.concat({ h.region, h.ruleset, GW.HOUSE_NAMES[h.side] }, GW.SEP)
      house:SetText(override and (text .. "  |cff9a9aa2" .. L["(ruleset set by you)"] .. "|r") or text)
    else
      local fmt = override and L["%s · %s · %s  |cff9a9aa2(realm “%s”, ruleset set by you)|r"]
        or L["%s · %s · %s  |cff9a9aa2(realm “%s”)|r"]
      house:SetText(string.format(fmt, h.region, h.ruleset, GW.HOUSE_NAMES[h.side], h.realm))
    end
    local pack = GW.Pack()
    if pack then
      packLine:SetText(
        string.format(
          L["Goldwright Data (%s) %s · snapshot %s"],
          h.packKey,
          pack.version or "",
          GW.Age(pack.snapshotAt)
        )
      )
      setColor(packLine, GREY)
    else
      packLine:SetText(
        string.format(
          L["No data pack loaded for %s %s. Install Goldwright Data in your add-on manager (CurseForge or Wago)."],
          h.region,
          h.ruleset
        )
      )
      setColor(packLine, GW.SIGNAL_ORANGE)
    end
  end)

  -- Ruleset override (if detection from the realm name is wrong): stored outside opt so it survives Reset.
  local l = fs(content, "GameFontHighlight", "LEFT")
  l:SetPoint("TOPLEFT", 20, Y - 4)
  l:SetText(L["Ruleset"])
  local rules = {
    { nil, L["Detect"] },
    { "Normal", L["Normal"] },
    { "PvP", L["PvP"] },
    { "Roleplay", L["RP"] },
    { "Roleplay PvP", L["RP-PvP"] },
  }
  local rb = {}
  local x = 220
  for _, o in ipairs(rules) do
    local b = UI.NewButton(content)
    b:SetText(o[2])
    b:SetSize(64, 22)
    b:SetPoint("TOPLEFT", x, Y)
    x = x + 68
    b:SetScript("OnClick", function()
      GoldwrightDB.rulesetOverride = o[1]
      local pack = GW.ReloadPack()
      local h = GW.house
      if pack then
        GW.Print(L["Using the %s %s data pack."], h.region, h.ruleset)
      else
        GW.PrintPackProblem()
      end
      GW.ApplyOptions()
    end)
    rb[#rb + 1] = { b = b, value = o[1] }
  end
  table.insert(controls, function()
    local cur = GoldwrightDB and GoldwrightDB.rulesetOverride
    for _, x2 in ipairs(rb) do
      if x2.value == cur then
        x2.b:LockHighlight()
      else
        x2.b:UnlockHighlight()
      end
    end
  end)
  Y = Y - 32

  button(L["Forget My Scans"], 20, 160, function()
    if GoldwrightDB then GoldwrightDB.searchLog = nil end
    local old = GoldwrightScans or {}
    -- the server's 15 minutes still apply
    GoldwrightScans =
      { lastDataAt = old.lastDataAt, lastRequestAt = old.lastRequestAt, lastRequestBy = old.lastRequestBy }
    GW.ResetCache()
    GW.ApplyOptions()
    GW.Print(L["Your local search history is cleared."])
  end)
  button(L["Show Welcome Again"], 186, 180, function()
    if GW.ShowWelcome then GW.ShowWelcome() end
  end)
  button(L["Report a Bug"], 372, 130, function()
    if GW.ShowBugReport then GW.ShowBugReport() end
  end)
  Y = Y - 36

  heading(L["Reset"])
  button(L["Reset All Settings"], 20, 160, function() StaticPopup_Show("GOLDWRIGHT_RESET") end)
  Y = Y - 40
end

--- Builds a page on its first show, then sets its controls from the saved options. The page starts
--- hidden: a new frame counts as shown, so the game's Show() would fire no OnShow when it swaps the
--- page in for another add-on page, and it stayed blank (#123).
---@param page table frame
---@param builder function
local function hookPage(page, builder)
  page:Hide()
  page:SetScript("OnShow", function(self)
    if not self.built then
      self.built = true
      scaffold(self)
      builder()
      content:SetHeight(-Y + 20)
    end
    refresh()
  end)
end

hookPage(frame, buildMain)
for _, p in ipairs(SUBPAGES) do
  p.frame = CreateFrame("Frame", "GoldwrightSettings" .. p.id)
  p.frame.name = p.name
  p.frame.parent = frame.name -- the old Interface Options list
  hookPage(p.frame, function()
    pageTitle(p.name)
    p.build()
  end)
end

GW.OnOptionsChanged(function()
  local shown = frame:IsShown()
  for _, p in ipairs(SUBPAGES) do
    shown = shown or p.frame:IsShown()
  end
  if shown then refresh() end
end)

GW.OnLogin(function()
  if Settings and Settings.RegisterCanvasLayoutCategory then
    category = Settings.RegisterCanvasLayoutCategory(frame, "Goldwright")
    if Settings.RegisterCanvasLayoutSubcategory then
      split = true
      for _, p in ipairs(SUBPAGES) do
        local ok = pcall(Settings.RegisterCanvasLayoutSubcategory, category, p.frame, p.name)
        split = split and ok
      end
    end
    Settings.RegisterAddOnCategory(category)
  elseif InterfaceOptions_AddCategory then
    InterfaceOptions_AddCategory(frame)
    for _, p in ipairs(SUBPAGES) do
      InterfaceOptions_AddCategory(p.frame)
    end
    split = true
  end
end)

--- Opens the Goldwright settings page (not in combat).
function GW.OpenSettings()
  if InCombatLockdown and InCombatLockdown() then
    GW.Print(L["Settings open after combat."])
    return
  end
  if category and Settings and Settings.OpenToCategory then
    Settings.OpenToCategory(category:GetID())
  elseif InterfaceOptionsFrame_OpenToCategory then
    InterfaceOptionsFrame_OpenToCategory(frame)
    InterfaceOptionsFrame_OpenToCategory(frame) -- the old panel needs two calls the first time
  else
    GW.Print(L["Couldn't open the settings page; use /gw commands instead."])
  end
end
