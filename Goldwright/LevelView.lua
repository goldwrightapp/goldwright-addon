--- The Level up tab of the Crafting window (docs/product/level-up-planner.md §1, #69): the route from
--- the open profession's skill to the target (LevelPlan.lua) in the card style of the Sell and Buy
--- tabs. A summary card on top (how far, how much, how many crafts, what to learn, Re-plan), the
--- route on the left (one row per step, the count in its own column; a click opens a step's details
--- in place) and the shopping list with a receipt that adds up on the right. The route style, vendor
--- value and bad-luck counts are set once in Settings › Level up; the status line names the route.
---
--- The plan is worked out when the tab first opens for a profession (or on Re-plan) and kept in
--- GoldwrightDB.levelPlans per character and profession, so it doesn't change under the player after
--- they've bought materials. Steps already done are dimmed, the current one is marked, and the have /
--- need column follows the bags (and bank, as far as the client knows it) and the skill: materials of
--- steps already done drop out (#101).
---
--- A recipe the character doesn't know can be ignored from its step's details (#109): the plan is worked
--- out again without it. "Ignored recipes" under the route opens the list, in place of the shopping
--- list, to use one again.
---
--- Read-only: only our own frames; client getters only (C_TradeSkillUI.GetRecipeInfo, GetItemCount,
--- item info, C_Map.GetAreaInfo, UnitName).
local _, GW = ...
local L = GW.L

local UI = GW.UI
local fs, setColor = UI.FontString, UI.SetColor
local T -- the look's colours (UI.Tokens), set when the tab is built

-- The profession window's own recipe colours.
local COLOURS = {
  orange = { 1, 0.5, 0.25 },
  yellow = { 1, 1, 0 },
  green = { 0.25, 0.75, 0.25 },
  grey = { 0.5, 0.5, 0.5 },
}
local TICK = "|TInterface\\RaidFrame\\ReadyCheck-Ready:14:14|t" -- the game's ready-check tick (fonts may lack a tick)
local ARROW = "|TInterface\\ChatFrame\\ChatFrameExpandArrow:14:14|t" -- fonts may lack an arrow
--- Rank names, translated (the plan keeps the English name).
local RANK_NAMES = { Journeyman = L["Journeyman"], Expert = L["Expert"], Artisan = L["Artisan"] }
--- The status line's words for the route a plan uses (#66).
local ROUTE_NOTES = {
  cheapest = L["Cheapest route · change in Settings"],
  balanced = L["Balanced route · change in Settings"],
  fastest = L["Fastest route · change in Settings"],
}

-- Layout in the Crafting window's inset (764 x 452).
local INNER_W = GW.CRAFT_INNER_W or 764
local SUMMARY_H = 66
local CARDS_TOP = -(6 + SUMMARY_H + 6)
local STEP_W = 422 -- the route card
local LIST_TOP = 30 -- rows start under the card's caption
local STEP_AREA = 312 -- height the route rows can use
local CRAFT_H, LINE_H, DETAIL_H = 36, 24, 76
local IGNORE_H = 28 -- more for the details with Ignore This Recipe (#109)
local OFFER_W = STEP_W - 64 - 100 -- a gap offer's text, left of Use Again
local IGNORED_ROWS, IGNORED_H = 6, 46
local STEP_ROWS = math.floor(STEP_AREA / LINE_H) + 1 -- row frames: enough for a page of short rows
local SHOP_X = 6 + STEP_W + 6
local SHOP_W = INNER_W - SHOP_X - 6
local MAT_ROWS, MAT_H = 6, 26
local COST_W, COUNT_W = 96, 58 -- money with coin icons needs ~96 px ("36g 44s 57c")

---@class LevelViewState
---@field plan GoldwrightLevelPlan|nil the plan shown
---@field at number|nil when it was worked out (server time)
---@field why string|nil why there is no plan
---@field line number|nil skill line shown
---@field stepOffset number scroll offset into the route (rows: steps, then the gap note)
---@field matOffset number scroll offset into the materials
---@field open table|nil the step whose details are open
---@field shopping table|nil GW.LevelPlanShopping rows
---@field ignoredOpen boolean|nil the ignored recipes show in place of the shopping list (#109)
---@field ignoredOffset number|nil scroll offset into them
local state = { stepOffset = 0, matOffset = 0 }
local view -- the frame, built on first Show

GW.LevelView = {}

--- An item's name from the client, or "Item 1234" while it isn't cached.
---@param id number
---@return string
local function itemName(id)
  local name = C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)
  if not name then
    local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
    name = getInfo and getInfo(id)
  end
  return name or string.format(L["Item %s"], id)
end

--- A recipe's name and icon from the open profession window.
---@param spell number
---@return string name
---@return number|string|nil icon
local function recipeInfo(spell)
  local api = C_TradeSkillUI
  local ok, info = pcall(api and api.GetRecipeInfo, spell)
  if ok and type(info) == "table" and info.name then return info.name, info.icon end
  return string.format(L["Recipe %s"], spell), nil
end

--- Whether the character knows a recipe now (the plan says what had to be learned when it was made).
---@param spell number
---@return boolean
local function knowsNow(spell)
  local api = C_TradeSkillUI
  local ok, info = pcall(api and api.GetRecipeInfo, spell)
  return ok and type(info) == "table" and info.learned == true
end

--- Bags and bank (as far as the client knows the bank), like the Sell tab reads its counts.
---@param item number
---@return number
local function have(item)
  if C_Item and C_Item.GetItemCount then return C_Item.GetItemCount(item, true) or 0 end
  return GetItemCount and GetItemCount(item, true) or 0
end

--- Money, rounded to the copper.
---@param c number
---@return string
local function money(c) return GW.Money(math.floor(c + 0.5)) end

--- Where a profession's plan and target are kept for this character:
--- GoldwrightDB.levelPlans / levelTargets["Name~Surname~Region:line"] (GW.CharacterKey, #47).
---@param line number
---@return string
local function planKey(line) return GW.CharacterKey() .. ":" .. line end

--- Where plans were kept before #47: by first name only ("Name-Realm:line", GW.RealmKey).
---@param line number
---@return string
local function oldPlanKey(line)
  local name = UnitName and UnitName("player") or "?"
  return name .. "-" .. GW.RealmKey() .. ":" .. line
end

--- This character's kept plan for a profession. One kept under the old key comes over to the new
--- one (the old entry stays: GW.RealmKey still reads the realm it was saved under).
---@param line number
---@return table|nil kept { plan, at, target }
local function keptPlan(line)
  local plans = GoldwrightDB.levelPlans
  if not plans then return nil end
  local key = planKey(line)
  if not plans[key] and plans[oldPlanKey(line)] then plans[key] = plans[oldPlanKey(line)] end
  return plans[key]
end

--- The skill levels a plan can stop at (#31): the rank caps (150, 225 and 300 also give Legacy points).
local TARGETS = { 75, 150, 225, 300 }

--- The skill this character plans the profession up to: the chosen target, else 300.
---@param line number
---@return number
local function targetOf(line)
  local t = GoldwrightDB.levelTargets and GoldwrightDB.levelTargets[planKey(line)]
  return tonumber(t) or 300
end

--- The open profession's skill line, when it's one the planner covers.
---@return number|nil
local function openLine()
  for _, id in ipairs(GW.RecipeIDs()) do
    for line, list in pairs(GW.RECIPES or {}) do
      if list[id] then return line end
    end
  end
  return nil
end

--- Works the plan out again from today's prices and keeps it.
local function replan()
  local plan, why = GW.LevelPlanNow(state.line and targetOf(state.line) or nil)
  state.plan, state.why, state.stepOffset, state.matOffset, state.open = plan, why, 0, 0, nil
  state.at = GetServerTime and GetServerTime() or nil
  if plan then
    GoldwrightDB.levelPlans = GoldwrightDB.levelPlans or {}
    GoldwrightDB.levelPlans[planKey(plan.skillLine)] = { plan = plan, at = state.at, target = targetOf(plan.skillLine) }
  end
end

--- The kept plan for the open profession, else a new one. A kept plan is used while the skill is
--- still inside it.
local function loadPlan()
  local line = openLine()
  if line ~= state.line then state.ignoredOpen = nil end
  state.line = line
  if not line then
    state.plan, state.why = nil, "no window"
    return
  end
  local kept = keptPlan(line)
  local skill = GW.ProfessionSkill(line)
  local sameTarget = kept and (kept.target or 300) == targetOf(line)
  if sameTarget and kept.plan and skill and skill >= kept.plan.from and skill < kept.plan.to then
    if state.plan ~= kept.plan then state.open = nil end
    state.plan, state.at, state.why = kept.plan, kept.at, nil
    return
  end
  replan()
end

--- The colour a recipe has at a skill in the profession window.
---@param r table|nil GW.RecipeInfo
---@param skill number
---@return number[]
local function colourAt(r, skill)
  if not r then return T.text end
  if skill >= r.grey then return COLOURS.grey end
  if r.green and skill >= r.green then return COLOURS.green end
  if skill >= r.yellow then return COLOURS.yellow end
  return COLOURS.orange
end

--- What a rank step says: where to train, and the character level when it's short.
---@param s GoldwrightLevelStep
---@return string
local function rankText(s)
  local r = s.rank
  local how
  if r.how == "book" then
    how = string.format(L["Read the book %s · %s"], itemName(r.item), money(s.cost or r.cost))
  elseif r.how == "quest" then
    how = string.format(L["Quest: %s · level %d"], r.quest or "?", r.level)
  else
    how = string.format(L["At the trainer · %s"], GW.Money(s.cost or r.cost))
  end
  local text = string.format(L["Skill cap %d: %s rank"], s.from, (RANK_NAMES[r.name] or r.name)) .. GW.SEP .. how
  if s.levelShort then text = text .. GW.SEP .. string.format(L["needs level %d"], r.level) end
  return text
end

--- A zone's name in the player's language ("" when unknown).
---@param zone number|nil area id
---@return string|nil
local function zoneName(zone)
  if not zone or zone <= 0 or not (C_Map and C_Map.GetAreaInfo) then return nil end
  local ok, name = pcall(C_Map.GetAreaInfo, zone)
  return ok and type(name) == "string" and name ~= "" and name or nil
end

--- "Name in Zone", or the name alone when the zone is unknown.
---@param name string
---@param zone number|nil
---@return string
local function atZone(name, zone)
  local z = zoneName(zone)
  return z and string.format(L["%s in %s"], name, z) or name
end

--- A faction's name in the player's language, else the English name from the data.
---@param id number faction id
---@param fallback string|nil
---@return string
local function factionName(id, fallback)
  local name
  if C_Reputation and C_Reputation.GetFactionDataByID then
    local ok, d = pcall(C_Reputation.GetFactionDataByID, id)
    name = ok and type(d) == "table" and d.name or nil
  end
  if not name and GetFactionInfoByID then
    local ok, n = pcall(GetFactionInfoByID, id)
    name = ok and n or nil
  end
  if type(name) ~= "string" or name == "" then name = fallback end
  return (name and name ~= "") and name or string.format(L["Faction %s"], id)
end

--- Where a pattern (recipe item) comes from, for the player's faction (#100): a vendor (with its
--- zone), one of WoW Forever's recipe vendors (with its currency price), a quest, a creature, a world
--- drop, a chest or a container; then the reputation it needs. "Source not known yet" when no source
--- lists it.
---@param p table|nil GW.RecipePattern
---@return string
function GW.PatternWhere(p)
  local horde = UnitFactionGroup and UnitFactionGroup("player") == "Horde"
  local mine = function(v) return (horde and v.horde) or (not horde and v.alliance) end
  local where, rep
  for _, v in ipairs(p and p.vendors or {}) do
    if mine(v) then
      where = atZone(v.name, v.zone)
      break
    end
  end
  local order = { "forever", "quest", "drop", "world", "object", "container" }
  for _, kind in ipairs(order) do
    if where then break end
    for _, src in ipairs(p and p.sources or {}) do
      if src.kind == kind and (kind ~= "forever" or mine(src)) then
        if kind == "forever" then
          where = src.name .. GW.SEP .. string.format("%d %s", src.amount or 0, GW.CurrencyName(src.currency))
        elseif kind == "quest" then
          where = string.format(L["Quest: %s"], src.name)
        elseif kind == "drop" then
          where = string.format(L["Drops from %s"], atZone(src.name, src.zone))
        elseif kind == "world" then
          where = L["World drop"]
        elseif kind == "object" then
          where = string.format(L["Found in %s"], atZone(src.name, src.zone))
        else
          where = string.format(L["Found in %s"], itemName(src.item))
        end
        break
      end
    end
  end
  for _, src in ipairs(p and p.sources or {}) do
    if src.kind == "rep" then
      local standing = _G["FACTION_STANDING_LABEL" .. ((src.standing or 0) + 1)] or tostring(src.standing)
      rep = string.format(L["Needs %s with %s"], standing, factionName(src.faction, src.name))
      break
    end
  end
  where = where or L["Source not known yet"]
  return rep and (where .. GW.SEP .. rep) or where
end

--- How to learn a recipe: its pattern's price and where it comes from, or the trainer and the price.
---@param spell number
---@param learn table { cost, pattern } as in a plan's step
---@return string
local function learnText(spell, learn)
  if learn.pattern then
    local p = GW.RecipePattern and GW.RecipePattern(state.plan.skillLine, spell)
    local price = learn.cost and money(learn.cost) or L["price unknown"]
    return string.format(L["Pattern · %s"], price) .. GW.SEP .. GW.PatternWhere(p)
  end
  return learn.cost and string.format(L["Learn at a trainer · %s"], GW.Money(learn.cost)) or L["Learn at a trainer"]
end

--- How a craft step's recipe is learned. A rank splits a recipe's points into two steps, and only the
--- first carries it.
---@param s GoldwrightLevelStep
---@return table|nil learn
local function learnOf(s)
  if s.learn then return s.learn end
  for _, other in ipairs(state.plan.steps) do
    if other.spell == s.spell and other.learn then return other.learn end
  end
  return nil
end

--- The second line of a craft step: how to learn it, and anything to craft first.
---@param s GoldwrightLevelStep
---@return string
local function stepSub(s)
  local parts = {}
  local learn = learnOf(s)
  if learn and not knowsNow(s.spell) then
    parts[#parts + 1] = learnText(s.spell, learn)
  else
    parts[#parts + 1] = L["Known"]
  end
  -- Anything to craft first; one still to learn at a trainer first of all (#49: Smelt Tin for Bronze).
  local later = {}
  for _, i in ipairs(s.intermediates or {}) do
    local name = (recipeInfo(i.spell))
    if i.learn and not knowsNow(i.spell) then
      local price = i.learn.cost and GW.Money(i.learn.cost) or L["price unknown"]
      parts[#parts + 1] = string.format(L["first craft %d× %s (learn at a trainer · %s)"], i.crafts, name, price)
    else
      later[#later + 1] = string.format(L["first craft %d× %s"], i.crafts, name)
    end
  end
  for _, text in ipairs(later) do
    parts[#parts + 1] = text
  end
  return table.concat(parts, GW.SEP)
end

--- The route's rows: the steps (gather steps where no recipe gives points, #49), then a note where
--- no recipe gives points any more, with the recipes left out that would continue it (#109).
---@return table[]
local function routeRows()
  local t = {}
  for _, s in ipairs(state.plan and state.plan.steps or {}) do
    t[#t + 1] = s
  end
  local plan = state.plan
  if plan and plan.gap then
    local offers = plan.gapOffers or {}
    t[#t + 1] = { kind = "gap", from = plan.gap, to = plan.gapTo, offers = offers[1] and offers or nil }
    for _, o in ipairs(offers) do
      t[#t + 1] = { kind = "offer", from = plan.gap, offer = o }
    end
    if (plan.gapMore or 0) > 0 then t[#t + 1] = { kind = "more", from = plan.gap, n = plan.gapMore } end
  end
  return t
end

--- Height of a route row without its details: two lines of text or one.
---@param s table
---@return number
local function baseHeight(s)
  return (s.kind == "craft" or s.kind == "offer" or (s.kind == "gap" and s.offers)) and CRAFT_H or LINE_H
end

--- Height of a step's details: more with the Ignore button, for a recipe not known yet (#109).
---@param s table
---@return number
local function detailHeight(s) return DETAIL_H + (knowsNow(s.spell) and 0 or IGNORE_H) end

--- Height a route row takes, with its details when open.
---@param s table
---@return number
local function rowHeight(s) return baseHeight(s) + (state.open == s and detailHeight(s) or 0) end

--- The furthest the route scrolls: the last rows fill the card.
---@param rows table[]
---@return number
local function maxOffset(rows)
  local h, i = 0, #rows
  while i >= 1 do
    h = h + rowHeight(rows[i])
    if h > STEP_AREA then return i end
    i = i - 1
  end
  return 0
end

--- Fills the open step's details: where it sits in the recipe's colours, the counts, one craft's
--- materials and cost, and this step's have / need.
---@param d table view.detail
---@param s GoldwrightLevelStep
local function fillDetail(d, s)
  local r = GW.RecipeInfo(state.plan.skillLine, s.spell)
  if not r then return end
  -- The recipe's colours from where it can be learned to a little past grey, and the step on them.
  local lo = math.min(r.learn or r.yellow, s.from)
  local hi = math.max(r.grey + 10, s.to)
  local span = math.max(1, hi - lo)
  local x = 0
  for i, zone in ipairs({
    { lo, r.yellow },
    { r.yellow, r.green or r.grey },
    { r.green or r.grey, r.grey },
    { r.grey, hi },
  }) do
    local w = math.max(0, math.min(zone[2], hi) - math.max(zone[1], lo)) / span * d.barW
    local z = d.zones[i]
    z:ClearAllPoints()
    z:SetPoint("TOPLEFT", d, "TOPLEFT", 12 + x, -6)
    z:SetWidth(math.max(0.01, w))
    z:SetShown(w > 0)
    x = x + w
  end
  d.mark:ClearAllPoints()
  d.mark:SetPoint("TOPLEFT", d, "TOPLEFT", 12 + (s.from - lo) / span * d.barW, -4)
  d.mark:SetWidth(math.max(2, (s.to - s.from) / span * d.barW))
  d.lo:SetText(tostring(lo))
  d.hi:SetText(tostring(hi))
  d.scale:SetText(string.format(L["orange to %d · yellow to %d · green to %d"], r.yellow, r.green or r.grey, r.grey))
  local safe = s.safe or s.crafts
  d.crafts:SetText(
    safe > s.crafts
        and string.format(L["%d on average · %d to be ready for bad luck (49 times in 50)"], s.crafts, safe)
      or string.format(L["%d on average"], s.crafts)
  )
  local mats = {}
  for _, rg in ipairs(r.reagents) do
    mats[#mats + 1] = rg[2] .. " " .. itemName(rg[1])
  end
  local each = table.concat(mats, ", ")
  if s.costPerCraft then each = each .. GW.SEP .. money(s.costPerCraft) end
  if s.vendorEach then each = each .. GW.SEP .. string.format(L["a vendor pays %s"], money(s.vendorEach)) end
  d.each:SetText(each)
  local step = {}
  for _, rg in ipairs(r.reagents) do
    step[#step + 1] = string.format("%s %d / %d", itemName(rg[1]), have(rg[1]), rg[2] * safe)
  end
  d.step:SetText(table.concat(step, GW.SEP))
  d:SetHeight(detailHeight(s))
  d.ignore:SetShown(not knowsNow(s.spell))
end

--- Draws a recipe that would continue the plan at a gap (#109): how far it gives points, how to learn
--- it, and Use Again when the player ignored it.
---@param row table
---@param o table one of the plan's gapOffers
local function drawOffer(row, o)
  local name, icon = recipeInfo(o.spell)
  row.range:SetText("")
  row.icon:SetTexture(icon or "Interface\\Icons\\INV_Misc_QuestionMark")
  row.name:SetText(name .. "  |cff9a9aa2" .. string.format(L["gives points to %d"], o.to) .. "|r")
  setColor(row.name, T.text)
  row.sub:SetText(knowsNow(o.spell) and L["Known"] or learnText(o.spell, o.learn))
  row.again:SetShown(o.ignored == true and GW.LevelIgnored(state.plan.skillLine)[o.spell] == true)
end

--- Draws one route row: a craft step, a rank to train, points to gather (#49), the gap note, or a
--- recipe that would continue the plan there (#109).
---@param row table
---@param s table
---@param skill number the character's skill now
local function drawRow(row, s, skill)
  local craft = s.kind == "craft"
  local done = (craft or s.kind == "gather") and skill >= s.to or (s.kind == "rank" and skill > s.from)
  local offer = s.kind == "offer"
  local atGap = offer or s.kind == "gap" or s.kind == "more"
  local current = not done and not atGap and skill >= s.from and (s.kind == "rank" or skill < s.to)
  local x = offer and 64 or craft and 100 or 68
  local width = offer and OFFER_W or s.kind == "gap" and STEP_W - 68 - 14 or STEP_W - 100 - 56
  row.icon:SetShown(craft or offer)
  row.icon:SetPoint("LEFT", offer and 30 or 66, 0)
  row.sub:SetShown(baseHeight(s) == CRAFT_H)
  row.sub:SetPoint("BOTTOMLEFT", x, 5)
  row.sub:SetWidth(width)
  row.count:SetShown(craft)
  row.again:Hide()
  row.name:ClearAllPoints()
  row.name:SetWidth(width)
  if offer then
    row.name:SetPoint("TOPLEFT", x, -4)
    drawOffer(row, s.offer)
  elseif s.kind == "gap" and s.offers then
    row.range:SetText(string.format("%d-%d", s.from, s.to))
    row.name:SetPoint("TOPLEFT", x, -4)
    local ignored = false
    for _, o in ipairs(s.offers) do
      ignored = ignored or o.ignored
    end
    row.name:SetText(
      ignored and L["Only recipes you left out give points here."] or L["No trainer recipe gives points here."]
    )
    setColor(row.name, T.warnText)
    row.sub:SetText(string.format(L["The plan stops at %d."], s.from))
  elseif s.kind == "more" then
    row.range:SetText("")
    row.name:SetPoint("LEFT", x, 0)
    row.name:SetText(string.format(L["+ %d more"], s.n))
    setColor(row.name, T.faint)
  elseif craft then
    row.range:SetText(string.format("%d-%d", s.from, s.to))
    local name, icon = recipeInfo(s.spell)
    row.icon:SetTexture(icon or "Interface\\Icons\\INV_Misc_QuestionMark")
    row.name:SetPoint("TOPLEFT", 100, -4)
    row.name:SetText(name)
    setColor(row.name, done and T.faint or colourAt(GW.RecipeInfo(state.plan.skillLine, s.spell), s.from))
    row.sub:SetText(stepSub(s))
    row.count:SetText("×" .. (s.safe or s.crafts))
  else
    row.range:SetText(s.kind == "gather" and string.format("%d-%d", s.from, s.to) or tostring(s.from))
    row.name:SetPoint("LEFT", 68, 0)
    if s.kind == "gather" then
      row.name:SetText(L["Mine ore nodes: smelting gives no points here"])
      setColor(row.name, T.muted)
    elseif s.kind == "rank" then
      row.name:SetText(rankText(s))
      setColor(row.name, (s.levelShort or current) and T.warnText or T.muted)
    else
      row.name:SetText(string.format(L["No known recipe gives points past %d."], s.from))
      setColor(row.name, T.warnText)
    end
  end
  row.icon:SetDesaturated(done)
  row:SetAlpha(done and 0.45 or 1)
  row.tick:SetShown(done and craft)
  row.cur:SetShown(current or state.open == s)
  row.bar:SetShown(current)
end

--- Draws the route: rows from the scroll offset down, the open step's details under its row.
local function renderSteps()
  local plan = state.plan
  local skill = plan and GW.ProfessionSkill(plan.skillLine) or 0
  local rows = routeRows()
  state.stepOffset = math.max(0, math.min(state.stepOffset, maxOffset(rows)))
  view.detail:Hide()
  local y, i = 0, state.stepOffset + 1
  for _, row in ipairs(view.steps) do
    local s = rows[i]
    if s and y + baseHeight(s) <= STEP_AREA then
      local h = baseHeight(s)
      row.s = s
      row:ClearAllPoints()
      row:SetPoint("TOPLEFT", view.routeList, "TOPLEFT", 0, -y)
      row:SetHeight(h)
      drawRow(row, s, skill)
      row:Show()
      y = y + h
      if state.open == s and y + detailHeight(s) <= STEP_AREA then
        view.detail:ClearAllPoints()
        view.detail:SetPoint("TOPLEFT", view.routeList, "TOPLEFT", 0, -y)
        fillDetail(view.detail, s)
        view.detail:Show()
        y = y + detailHeight(s)
      end
      i = i + 1
    else
      row.s = nil
      row:Hide()
      i = rows[i] and #rows + 1 or i -- the page is full: no more rows below
    end
  end
  view.routeFoot:SetText(
    state.open and L["Click the step again to close it"] or L["Click a step for its materials and odds"]
  )
end

--- Opens a step's details (or closes them), scrolling so they fit.
---@param s table
local function toggleStep(s)
  state.open = state.open ~= s and s or nil
  if state.open then
    local rows = routeRows()
    for idx, r in ipairs(rows) do
      if r == s then
        -- scroll down until the step and its details fit on the card
        local function bottom()
          local h = 0
          for k = state.stepOffset + 1, idx do
            h = h + rowHeight(rows[k])
          end
          return h
        end
        while bottom() > STEP_AREA and state.stepOffset < idx - 1 do
          state.stepOffset = state.stepOffset + 1
        end
      end
    end
  end
  renderSteps()
end

--- Draws the shopping card: have / need and cost per material, and the receipt.
local function renderShopping()
  local plan = state.plan
  local side = GW.CraftSide()
  local function price(item) return (GW.MaterialPrice(item, side)) end
  local function listed(item) return GW.LevelListed(item, side) end
  local list, total = {}, 0
  if plan then
    list, total = GW.LevelPlanShopping(plan, have, price, listed, GW.ProfessionSkill(plan.skillLine))
  end
  state.shopping = list
  state.matOffset = math.max(0, math.min(state.matOffset, #list - MAT_ROWS))
  for i, row in ipairs(view.mats) do
    local r = list[i + state.matOffset]
    row.r = r
    if not r then
      row:Hide()
    else
      row:Show()
      row.icon:SetTexture(C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(r.item) or 134400)
      row.name:SetText(itemName(r.item))
      local vendor = GW.VendorSellsFor and GW.VendorSellsFor(r.item)
      local sub, tone = nil, "faint"
      if r.listed then
        sub, tone = string.format(L["only %s listed"], GW.Number and GW.Number(r.listed) or r.listed), "warnText"
      elseif vendor then
        sub = L["vendor"]
      end
      row.name:ClearAllPoints()
      if sub then
        row.name:SetPoint("TOPLEFT", 34, -3)
        row.sub:SetText(sub)
        setColor(row.sub, T[tone])
        row.sub:Show()
      else
        row.name:SetPoint("LEFT", 34, 0)
        row.sub:Hide()
      end
      row.counts:SetText(string.format("%d / %d", r.have, r.need))
      setColor(row.counts, r.buy == 0 and COLOURS.green or T.text)
      row.cost:SetText(r.buy == 0 and TICK or (r.cost and money(r.cost) or L["no price"]))
    end
  end
  local back = plan and plan.vendorBack or 0
  view.parts.back:SetShown(back > 0)
  view.parts.backValue:SetShown(back > 0)
  local labels = { view.parts.mats, view.parts.training, view.parts.patterns, back > 0 and view.parts.back or nil }
  for i, l in ipairs(labels) do
    local y = 76 + (#labels - i) * 18
    l:ClearAllPoints()
    l:SetPoint("BOTTOMLEFT", view.shopCard, "BOTTOMLEFT", 12, y)
    l.value:ClearAllPoints()
    l.value:SetPoint("BOTTOMRIGHT", view.shopCard, "BOTTOMRIGHT", -12, y)
  end
  if not plan then
    view.total:SetText("")
    for _, v in ipairs({ view.parts.matsValue, view.parts.trainingValue, view.parts.patternsValue }) do
      v:SetText("")
    end
    view.unknown:SetText("")
    return
  end
  local matCost = total - plan.training - (plan.patternCost or 0) + back
  view.total:SetText(money(total))
  view.parts.matsValue:SetText(money(matCost))
  view.parts.trainingValue:SetText(GW.Money(plan.training))
  view.parts.patternsValue:SetText(money(plan.patternCost or 0))
  view.parts.backValue:SetText("-" .. money(back))
  view.unknown:ClearAllPoints()
  view.unknown:SetPoint("BOTTOMLEFT", view.shopCard, "BOTTOMLEFT", 12, 76 + #labels * 18)
  local unknown = next(plan.unknownPrices or {}) or plan.unknownTraining or plan.unknownPatterns
  view.unknown:SetText(unknown and L["Some prices are unknown; the total leaves them out."] or "")
end

--- The ignored recipes of the open profession (#109), by name. One the character has learned since
--- leaves the list for good.
---@return table[] list { spell, name, icon }
local function ignoredList()
  local list = {}
  if not state.line then return list end
  for spell in pairs(GW.LevelIgnored(state.line)) do
    local name, icon = recipeInfo(spell)
    list[#list + 1] = { spell = spell, name = name, icon = icon }
  end
  for i = #list, 1, -1 do
    if knowsNow(list[i].spell) then
      GW.SetLevelIgnored(state.line, list[i].spell, false)
      table.remove(list, i)
    end
  end
  table.sort(list, function(a, b)
    if a.name ~= b.name then return a.name < b.name end
    return a.spell < b.spell
  end)
  return list
end

--- Draws the link under the route and, when open, the ignored recipes in place of the shopping list.
local function renderIgnored()
  local list = ignoredList()
  if #list == 0 then state.ignoredOpen = nil end
  view.ignoredLink:SetText("|cff8fb0ff" .. string.format(L["Ignored recipes (%d)"], #list) .. "|r")
  local text = view.ignoredLink:GetFontString()
  view.ignoredLink:SetWidth(math.max(40, math.ceil(text and text:GetStringWidth() or 0) + 4))
  view.ignoredLink:SetShown(#list > 0)
  view.shopCard:SetShown(not state.ignoredOpen)
  view.ignoredCard:SetShown(state.ignoredOpen == true)
  if not state.ignoredOpen then return end
  state.ignoredOffset = math.max(0, math.min(state.ignoredOffset or 0, #list - IGNORED_ROWS))
  for i, row in ipairs(view.ignored) do
    local e = list[i + state.ignoredOffset]
    row.e = e
    row:SetShown(e ~= nil)
    if e then
      local r = GW.RecipeInfo(state.line, e.spell)
      local trainer = r and r.trainer
      row.icon:SetTexture(e.icon or "Interface\\Icons\\INV_Misc_QuestionMark")
      row.name:SetText(e.name)
      e.where = trainer and L["Learn at a trainer"]
        or string.format(L["Pattern · %s"], GW.PatternWhere(GW.RecipePattern(state.line, e.spell)))
      row.sub:SetText(e.where)
      local cost
      if trainer then
        cost = r.cost
      else
        cost = GW.PatternPrice(state.line, e.spell)
      end
      row.cost:SetText(cost and money(cost) or L["price unknown"])
    end
  end
  view.ignoredNote:SetText(
    GW.Opt("levelTrainerOnly")
        and L["Use trainer recipes only is on in Settings: the plan also leaves out recipes trainers don't teach."]
      or L["Only for this character. When you learn an ignored recipe, it leaves this list and the next Re-plan can use it."]
  )
end

--- Draws the summary card: how far, the target, the total, crafts left, what to learn, Re-plan.
---@param plan GoldwrightLevelPlan|nil
---@param showStats boolean
local function renderSummary(plan, showStats)
  local skillNow = state.line and GW.ProfessionSkill(state.line) or nil
  local target = state.line and targetOf(state.line) or 300
  view.title:SetText(GW.ProfessionName() or L["Crafting"])
  for _, b in ipairs(view.targets) do
    UI.SetSelected(b, b.target == target)
    b:SetEnabled(not skillNow or b.target > skillNow)
  end
  view.planned:SetText(state.at and string.format(L["planned %s"], GW.Age(state.at)) or "")
  for _, f in ipairs(view.stats) do
    f:SetShown(showStats)
  end
  if not (plan and showStats) then return end
  local skill = math.max(skillNow or plan.from, plan.from)
  view.range:SetText(string.format("%d  %s  %d", skill, ARROW, plan.to))
  UI.SetBar(view.progress, (skill - plan.from) / math.max(1, plan.to - plan.from))
  local crafts, patterns, recipes = 0, 0, 0
  for _, s in ipairs(plan.steps) do
    if s.kind == "craft" and skill < s.to then crafts = crafts + (s.safe or s.crafts) end
    if s.kind == "craft" and s.learn and not knowsNow(s.spell) then
      if s.learn.pattern then
        patterns = patterns + 1
      else
        recipes = recipes + 1
      end
    end
    for _, i in ipairs(s.intermediates or {}) do
      if i.learn and not knowsNow(i.spell) then recipes = recipes + 1 end
    end
  end
  view.crafts:SetText(GW.Number and GW.Number(crafts) or tostring(crafts))
  local learn = {}
  if patterns > 0 then learn[#learn + 1] = GW.Plural(patterns, "%d pattern", "%d patterns") end
  if recipes > 0 then learn[#learn + 1] = GW.Plural(recipes, "%d recipe", "%d recipes") end
  view.learn:SetText(#learn > 0 and table.concat(learn, ", ") or L["Nothing"])
  local _, total = GW.LevelPlanShopping(
    plan,
    have,
    function(item) return (GW.MaterialPrice(item, GW.CraftSide())) end,
    nil,
    GW.ProfessionSkill(plan.skillLine)
  )
  view.about:SetText(money(total))
end

--- Redraws the whole tab.
local function render()
  if not view then return end
  local plan = state.plan
  local msg
  if not plan then
    if state.why == "skill unknown" then
      msg = L["The game didn't say your skill in this profession. Close the profession window and open it again."]
    else
      msg =
        L["Level up covers Alchemy, Blacksmithing, Enchanting, Engineering, Leatherworking, Tailoring, First Aid, Mining and Cooking."]
    end
  elseif plan.from >= plan.to and plan.gap then
    msg = nil -- at the gap itself: the route says what would continue it (#109)
  elseif plan.from >= plan.to and plan.to < 300 then
    msg = string.format(L["You reached %d. Pick a higher target to plan further."], plan.to)
  elseif plan.from >= plan.to then
    msg = string.format(L["You're at %d: nothing left to level."], plan.from)
  end
  view.message:SetText(msg or "")
  view.message:SetShown(msg ~= nil)
  view.body:SetShown(plan ~= nil and msg == nil)
  view.summary:SetShown(state.line ~= nil)
  view.routeNote:SetShown(plan ~= nil and msg == nil)
  renderSummary(plan, msg == nil)
  if not plan or msg then return end
  view.routeNote:SetText(ROUTE_NOTES[plan.route or "cheapest"] or ROUTE_NOTES.cheapest) -- older plans: cheapest
  view.gatherNote:SetShown(plan.trainerOnly == true or GW.PROFESSION_GATHER[plan.skillLine] == true)
  view.gatherNote:SetText(
    plan.trainerOnly and L["Recipes from trainers and ones you know"] or L["Mining ore nodes raises the skill too."]
  )
  renderSteps()
  renderShopping()
  renderIgnored()
end
GW.LevelView.Render = render

--- Ignores a recipe, or uses it again, and plans again (#109).
---@param spell number
---@param on boolean
local function setIgnored(spell, on)
  if not state.line then return end
  GW.SetLevelIgnored(state.line, spell, on)
  replan()
  render()
end

--- Opens the ignored recipes in place of the shopping list, or closes them.
local function toggleIgnored()
  state.ignoredOpen = not state.ignoredOpen or nil
  state.ignoredOffset = 0
  render()
end

--- Turns what's left to buy into a Goldwright shopping list ("Level up: First Aid"), replacing an
--- older one of the same name. Vendor goods are left out: buy those from a vendor.
local function makeShoppingList()
  if not state.plan then return end
  local name = string.format(L["Level up: %s"], GW.ProfessionName() or L["Crafting"])
  local parts = { (name:gsub("[%^;\n]", " ")) }
  for _, r in ipairs(state.shopping or {}) do
    if r.buy > 0 and not (GW.VendorSellsFor and GW.VendorSellsFor(r.item)) then
      local max = r.unit and math.ceil(r.unit * 1.2) or nil
      parts[#parts + 1] = "item;id=" .. r.item .. (max and (";max=" .. max) or "") .. ";qty=" .. r.buy
    end
  end
  if #parts == 1 then
    GW.Print(L["You have everything to buy already."])
    return
  end
  local lists = GW.ImportLists(table.concat(parts, "^"))
  local list = lists[1]
  if not list then return end
  local all = GW.Lists()
  local at
  for i, l in ipairs(all) do
    if l.name == list.name then at = i end
  end
  at = at or (#all + 1)
  all[at] = list
  GW.ShopView.OpenList(at)
  GW.Print(string.format(L['Shopping list "%s" ready: run it at the auction house, Shopping tab.'], list.name))
end

--- A stat in the summary card: a muted label with the value under it.
---@param card table
---@param label string
---@param x number
---@return table value fontString
local function stat(card, label, x)
  local l = UI.Text(card, "GameFontHighlightSmall", "muted", "LEFT")
  l:SetPoint("TOPLEFT", x, -12)
  l:SetText(label)
  local v = UI.Text(card, "GameFontHighlight", "text", "LEFT")
  v:SetPoint("TOPLEFT", x, -32)
  v:SetWordWrap(false)
  view.stats[#view.stats + 1] = l
  view.stats[#view.stats + 1] = v
  return v
end

--- Builds the summary card.
local function buildSummary()
  local card = UI.Card(view)
  view.summary = card
  card:SetPoint("TOPLEFT", 6, -6)
  card:SetPoint("TOPRIGHT", -6, -6)
  card:SetHeight(SUMMARY_H)
  view.stats = {}
  view.title = UI.Caption(card, L["Crafting"], 12, -9)
  view.range = UI.Text(card, "GameFontHighlightLarge", "text", "LEFT")
  view.range:SetPoint("TOPLEFT", 12, -28)
  view.stats[#view.stats + 1] = view.range
  view.progress = UI.Bar(card, 150, 4)
  view.progress:SetPoint("TOPLEFT", 12, -53)
  view.stats[#view.stats + 1] = view.progress

  -- the skill to plan up to (#31): only the ones above your skill can be picked
  view.planTo = UI.Text(card, "GameFontHighlightSmall", "muted", "LEFT")
  view.planTo:SetPoint("TOPLEFT", 204, -12)
  view.planTo:SetText(L["Plan to"])
  view.targets = {}
  for i, t in ipairs(TARGETS) do
    local b = UI.NewToggleButton(card)
    b:SetSize(34, 20)
    b:SetNormalFontObject("GameFontHighlightSmall")
    b:SetText(tostring(t))
    b:SetPoint("TOPLEFT", 204 + (i - 1) * 36, -30)
    b.target = t
    b:SetScript("OnClick", function()
      if not state.line then return end
      GoldwrightDB.levelTargets = GoldwrightDB.levelTargets or {}
      GoldwrightDB.levelTargets[planKey(state.line)] = b.target ~= 300 and b.target or nil
      replan()
      render()
    end)
    view.targets[i] = b
  end
  view.about = stat(card, L["About"], 356)
  view.about:SetWidth(104)
  view.crafts = stat(card, L["Crafts"], 466)
  view.learn = stat(card, L["To learn"], 520)
  -- smaller, and two lines when it needs them ("4 patterns, 6 recipes"), clear of Re-plan
  view.learn:SetFontObject("GameFontHighlightSmall")
  setColor(view.learn, T.text) -- a font object brings its own colour
  view.learn:SetWidth(INNER_W - 12 - 520 - 120)
  view.learn:SetWordWrap(true)

  view.replan = UI.Button(card, L["Re-plan"], 96, 22, function()
    replan()
    render()
  end)
  view.replan:SetPoint("TOPRIGHT", -12, -10)
  view.replan:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOMRIGHT")
    GameTooltip:SetText(L["Re-plan with Today's Prices"])
    GameTooltip:AddLine(
      L["The plan stays as it is while you buy and craft, so it never changes under you. Re-plan when prices have moved or you changed something."],
      1,
      1,
      1,
      true
    )
    GameTooltip:Show()
  end)
  view.replan:SetScript("OnLeave", function() GameTooltip:Hide() end)
  view.planned = UI.Text(card, "GameFontDisableSmall", "faint", "RIGHT")
  view.planned:SetPoint("TOPRIGHT", -12, -38)
end

--- Builds the route card: the rows, the details of an open step, the hint at the foot.
---@param body table
local function buildRoute(body)
  local card = UI.Card(body)
  card:SetPoint("TOPLEFT", 6, CARDS_TOP)
  card:SetPoint("BOTTOMLEFT", 6, 6)
  card:SetWidth(STEP_W)
  local caption = UI.Caption(card, L["Route"], 12, -9)
  local head = UI.Text(card, "GameFontDisableSmall", "faint", "RIGHT")
  head:SetPoint("TOPRIGHT", -14, -11)
  head:SetText(L["crafts"])
  -- Mining (#49): the plan is the smelting route; the other way up, between the caption and "crafts".
  view.gatherNote = UI.Text(card, "GameFontDisableSmall", "faint", "LEFT")
  view.gatherNote:SetPoint("LEFT", caption, "RIGHT", 12, 0)
  view.gatherNote:SetPoint("RIGHT", head, "LEFT", -12, 0)
  view.gatherNote:SetWordWrap(false)
  view.ignoredLink = CreateFrame("Button", nil, card)
  view.ignoredLink:SetSize(140, 16)
  view.ignoredLink:SetPoint("BOTTOMRIGHT", -10, 4)
  view.ignoredLink:SetNormalFontObject("GameFontHighlightSmall")
  view.ignoredLink:SetText(" ")
  view.ignoredLink:GetFontString():SetPoint("RIGHT")
  view.ignoredLink:SetScript("OnClick", toggleIgnored)
  view.routeFoot = UI.Text(card, "GameFontDisableSmall", "faint", "LEFT")
  view.routeFoot:SetPoint("BOTTOMLEFT", 12, 7)
  view.routeFoot:SetPoint("BOTTOMRIGHT", view.ignoredLink, "BOTTOMLEFT", -8, 3)
  view.routeFoot:SetWordWrap(false)

  local list = CreateFrame("Frame", nil, card)
  list:SetPoint("TOPLEFT", 1, -LIST_TOP)
  list:SetSize(STEP_W - 2, STEP_AREA)
  view.routeList = list
  list:EnableMouseWheel(true)
  list:SetScript("OnMouseWheel", function(_, delta)
    state.stepOffset = math.max(0, state.stepOffset - delta) -- renderSteps keeps it from scrolling past the end
    renderSteps()
  end)
  if GW.Gamepad then
    GW.Gamepad.ScrollList(list, function() return view.steps end, function() return state.stepOffset end)
  end -- the D-pad scrolls it too (#57)
  view.steps = {}
  for i = 1, STEP_ROWS do
    local row = CreateFrame("Button", nil, list)
    row:SetSize(STEP_W - 2, CRAFT_H)
    local line = UI.Rule(row, "rowLine")
    line:SetPoint("TOPLEFT")
    line:SetPoint("TOPRIGHT")
    line:SetHeight(1)
    local lit = row:CreateTexture(nil, "HIGHLIGHT")
    lit:SetAllPoints()
    lit:SetColorTexture(T.hover[1], T.hover[2], T.hover[3], T.hover[4])
    row.cur = row:CreateTexture(nil, "BACKGROUND")
    row.cur:SetAllPoints()
    row.cur:SetColorTexture(T.selected[1], T.selected[2], T.selected[3], T.selected[4])
    row.cur:Hide()
    row.bar = row:CreateTexture(nil, "ARTWORK")
    row.bar:SetPoint("TOPLEFT")
    row.bar:SetPoint("BOTTOMLEFT")
    row.bar:SetWidth(2)
    row.bar:SetColorTexture(T.gold[1], T.gold[2], T.gold[3], 1)
    row.bar:Hide()
    row.range = UI.Text(row, "GameFontHighlightSmall", "muted", "LEFT")
    row.range:SetPoint("LEFT", 10, 0)
    row.range:SetWidth(54)
    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(26, 26)
    row.icon:SetPoint("LEFT", 66, 0)
    row.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    row.tick = fs(row, "GameFontHighlight", "CENTER", "OVERLAY")
    row.tick:SetPoint("CENTER", row.icon, "CENTER", 0, 0)
    row.tick:SetText(TICK)
    row.name = fs(row, "GameFontHighlight", "LEFT")
    row.name:SetWidth(STEP_W - 100 - 56)
    row.name:SetWordWrap(false)
    row.sub = UI.Text(row, "GameFontDisableSmall", "faint", "LEFT")
    row.sub:SetPoint("BOTTOMLEFT", 100, 5)
    row.sub:SetWidth(STEP_W - 100 - 56)
    row.sub:SetWordWrap(false)
    row.count = fs(row, "GameFontHighlight", "RIGHT")
    row.count:SetPoint("RIGHT", -12, 0)
    row.count:SetWidth(50)
    row.again = UI.Button(row, L["Use Again"], 84, 20, function()
      if row.s and row.s.offer then setIgnored(row.s.offer.spell, false) end
    end)
    row.again:SetPoint("RIGHT", -10, 0)
    row.again:Hide()
    row:SetScript("OnClick", function(self)
      if self.s and self.s.kind == "craft" then toggleStep(self.s) end
    end)
    view.steps[i] = row
  end

  -- An open step's details, under its row.
  local d = CreateFrame("Frame", nil, list)
  d:SetSize(STEP_W - 2, DETAIL_H)
  UI.Flat(d, T.selected)
  local edge = d:CreateTexture(nil, "ARTWORK")
  edge:SetPoint("TOPLEFT")
  edge:SetPoint("BOTTOMLEFT")
  edge:SetWidth(2)
  edge:SetColorTexture(T.gold[1], T.gold[2], T.gold[3], 1)
  d.barW = STEP_W - 2 - 24
  d.zones = {}
  for i, c in ipairs({ COLOURS.orange, COLOURS.yellow, COLOURS.green, COLOURS.grey }) do
    local z = d:CreateTexture(nil, "ARTWORK")
    z:SetHeight(6)
    z:SetColorTexture(c[1], c[2], c[3], 0.8)
    d.zones[i] = z
  end
  d.mark = d:CreateTexture(nil, "OVERLAY")
  d.mark:SetHeight(10)
  d.mark:SetColorTexture(1, 1, 1, 0.45)
  d.lo = UI.Text(d, "GameFontDisableSmall", "faint", "LEFT")
  d.lo:SetPoint("TOPLEFT", 12, -15)
  d.hi = UI.Text(d, "GameFontDisableSmall", "faint", "RIGHT")
  d.hi:SetPoint("TOPRIGHT", -12, -15)
  d.scale = UI.Text(d, "GameFontDisableSmall", "faint", "CENTER")
  d.scale:SetPoint("TOP", 0, -15)
  local function line(label, y)
    local l = UI.Text(d, "GameFontHighlightSmall", "muted", "LEFT")
    l:SetPoint("TOPLEFT", 12, y)
    l:SetText(label)
    local v = UI.Text(d, "GameFontHighlightSmall", "text", "LEFT")
    v:SetPoint("TOPLEFT", 92, y)
    v:SetWidth(STEP_W - 2 - 92 - 10)
    v:SetWordWrap(false)
    return v
  end
  d.crafts = line(L["Crafts"], -30)
  d.each = line(L["Each craft"], -45)
  d.step = line(L["For this step"], -60)
  d.ignore = UI.Button(d, L["Ignore This Recipe"], 150, 20, function()
    if state.open then setIgnored(state.open.spell, true) end
  end)
  d.ignore:SetPoint("TOPLEFT", 92, -78)
  UI.HoverTip(
    d.ignore,
    L["Plans again without this recipe, at today's prices. To bring it back, click Ignored recipes under the route."]
  )
  d:Hide()
  view.detail = d
end

--- Builds the shopping card: the materials, the receipt and Make Shopping List.
---@param body table
local function buildShopping(body)
  local card = UI.Card(body)
  view.shopCard = card
  card:SetPoint("TOPLEFT", SHOP_X, CARDS_TOP)
  card:SetPoint("BOTTOMRIGHT", -6, 6)
  UI.Caption(card, L["Shopping list"], 12, -9)
  local head = UI.Text(card, "GameFontDisableSmall", "faint", "RIGHT")
  head:SetPoint("TOPRIGHT", -(12 + COST_W), -11)
  head:SetText(L["have / need"])

  view.mats = {}
  local mats = CreateFrame("Frame", nil, card)
  mats:SetPoint("TOPLEFT", 1, -LIST_TOP)
  mats:SetSize(SHOP_W - 2, MAT_ROWS * MAT_H)
  mats:EnableMouseWheel(true)
  mats:SetScript("OnMouseWheel", function(_, delta)
    state.matOffset = math.max(0, state.matOffset - delta) -- renderShopping keeps it from scrolling past the end
    renderShopping()
  end)
  if GW.Gamepad then
    GW.Gamepad.ScrollList(mats, function() return view.mats end, function() return state.matOffset end)
  end -- the D-pad scrolls it too (#57)
  for i = 1, MAT_ROWS do
    local m = CreateFrame("Frame", nil, mats)
    m:SetSize(SHOP_W - 2, MAT_H)
    m:SetPoint("TOPLEFT", 0, -(i - 1) * MAT_H)
    local line = UI.Rule(m, "rowLine")
    line:SetPoint("TOPLEFT")
    line:SetPoint("TOPRIGHT")
    line:SetHeight(1)
    m.icon = m:CreateTexture(nil, "ARTWORK")
    m.icon:SetSize(18, 18)
    m.icon:SetPoint("LEFT", 10, 0)
    m.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    m.name = fs(m, "GameFontHighlightSmall", "LEFT")
    m.name:SetWidth(SHOP_W - 34 - COST_W - COUNT_W - 14)
    m.name:SetWordWrap(false)
    m.sub = UI.Text(m, "GameFontDisableSmall", "faint", "LEFT")
    m.sub:SetPoint("BOTTOMLEFT", 34, 2)
    m.sub:SetWidth(SHOP_W - 34 - COST_W - COUNT_W - 14)
    m.sub:SetWordWrap(false)
    m.counts = fs(m, "GameFontHighlightSmall", "RIGHT")
    m.counts:SetPoint("RIGHT", -(COST_W + 12), 0)
    m.counts:SetWidth(COUNT_W)
    m.cost = fs(m, "GameFontHighlightSmall", "RIGHT")
    m.cost:SetPoint("RIGHT", -10, 0)
    m.cost:SetWidth(COST_W)
    m.cost:SetWordWrap(false)
    -- the item's own tooltip, like the shopping list's rows (#62)
    m:EnableMouse(true)
    m:SetScript("OnEnter", function(self)
      if not self.r then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetItemByID(self.r.item)
      GameTooltip:Show()
    end)
    m:SetScript("OnLeave", function() GameTooltip:Hide() end)
    view.mats[i] = m
  end

  -- The receipt: one row per part (label left, amount right), the total under a line.
  view.parts = {}
  local function part(key, label)
    local l = UI.Text(card, "GameFontHighlightSmall", "muted", "LEFT")
    l:SetText(label)
    local v = fs(card, "GameFontHighlightSmall", "RIGHT")
    v:SetWidth(COST_W + 20)
    v:SetWordWrap(false)
    l.value = v
    view.parts[key], view.parts[key .. "Value"] = l, v
  end
  part("mats", L["Materials"])
  part("training", L["Training and books"])
  part("patterns", L["Patterns"])
  part("back", L["Sell what you make to a vendor"])
  local rule = UI.Rule(card)
  rule:SetPoint("BOTTOMLEFT", 12, 70)
  rule:SetPoint("BOTTOMRIGHT", -12, 70)
  rule:SetHeight(1)
  local about = UI.Text(card, "GameFontNormal", "label", "LEFT")
  about:SetPoint("BOTTOMLEFT", 12, 48)
  about:SetText(L["About"])
  view.total = fs(card, "GameFontHighlight", "RIGHT")
  view.total:SetPoint("BOTTOMRIGHT", -12, 48)
  view.total:SetWidth(COST_W + 40)
  view.total:SetWordWrap(false)
  view.unknown = UI.Text(card, "GameFontDisableSmall", "faint", "LEFT")
  view.unknown:SetWidth(SHOP_W - 24)
  view.shop = UI.PrimaryButton(card, L["Make Shopping List"], SHOP_W - 24, 26, makeShoppingList)
  view.shop:SetPoint("BOTTOMLEFT", 12, 10)
end

--- Builds the ignored recipes' card (#109), in the shopping card's place.
---@param body table
local function buildIgnored(body)
  local card = UI.Card(body)
  view.ignoredCard = card
  card:SetPoint("TOPLEFT", SHOP_X, CARDS_TOP)
  card:SetPoint("BOTTOMRIGHT", -6, 6)
  card:Hide()
  UI.Caption(card, L["Ignored recipes"], 12, -9)
  local close = UI.NewCloseButton(card)
  close:SetSize(22, 22)
  close:SetPoint("TOPRIGHT", -5, -4)
  close:SetScript("OnClick", toggleIgnored)
  view.ignoredClose = close
  local list = CreateFrame("Frame", nil, card)
  list:SetPoint("TOPLEFT", 1, -LIST_TOP)
  list:SetSize(SHOP_W - 2, IGNORED_ROWS * IGNORED_H)
  list:EnableMouseWheel(true)
  list:SetScript("OnMouseWheel", function(_, delta)
    state.ignoredOffset = (state.ignoredOffset or 0) - delta -- renderIgnored keeps it on the list
    renderIgnored()
  end)
  view.ignored = {}
  if GW.Gamepad then
    GW.Gamepad.ScrollList(list, function() return view.ignored end, function() return state.ignoredOffset or 0 end)
  end -- the D-pad scrolls it too (#57)
  local textW = SHOP_W - 2 - 44 - 104
  for i = 1, IGNORED_ROWS do
    local row = CreateFrame("Frame", nil, list)
    row:SetSize(SHOP_W - 2, IGNORED_H)
    row:SetPoint("TOPLEFT", 0, -(i - 1) * IGNORED_H)
    local line = UI.Rule(row, "rowLine")
    line:SetPoint("TOPLEFT")
    line:SetPoint("TOPRIGHT")
    line:SetHeight(1)
    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(26, 26)
    row.icon:SetPoint("LEFT", 10, 0)
    row.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    row.name = fs(row, "GameFontHighlight", "LEFT")
    row.name:SetPoint("TOPLEFT", 44, -4)
    row.name:SetWidth(textW)
    row.name:SetWordWrap(false)
    row.sub = UI.Text(row, "GameFontDisableSmall", "faint", "LEFT")
    row.sub:SetPoint("TOPLEFT", 44, -19)
    row.sub:SetWidth(textW)
    row.sub:SetHeight(24) -- two lines; the tooltip has it all
    row.sub:SetJustifyV("TOP")
    row.cost = fs(row, "GameFontHighlightSmall", "RIGHT")
    row.cost:SetPoint("TOPRIGHT", -10, -5)
    row.cost:SetWidth(COST_W)
    row.cost:SetWordWrap(false)
    row.again = UI.Button(row, L["Use Again"], 92, 20, function()
      if row.e then setIgnored(row.e.spell, false) end
    end)
    row.again:SetPoint("BOTTOMRIGHT", -8, 3)
    row:EnableMouse(true)
    row:SetScript("OnEnter", function(self)
      if not self.e then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText(self.e.name)
      GameTooltip:AddLine(self.e.where, 1, 1, 1, true)
      GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    view.ignored[i] = row
  end
  view.ignoredNote = UI.Text(card, "GameFontDisableSmall", "faint", "LEFT")
  view.ignoredNote:SetPoint("BOTTOMLEFT", 12, 8)
  view.ignoredNote:SetWidth(SHOP_W - 24)
end

--- Builds the tab inside `parent` (the Crafting window's inset).
---@param parent table
local function create(parent)
  T = UI.Tokens()
  view = CreateFrame("Frame", nil, parent)
  view:SetAllPoints()

  buildSummary()
  view.message = fs(view, "GameFontHighlight", "CENTER")
  view.message:SetPoint("TOP", 0, -140)
  view.message:SetWidth(520)

  local body = CreateFrame("Frame", nil, view)
  body:SetAllPoints()
  view.body = body
  buildRoute(body)
  buildShopping(body)
  buildIgnored(body)

  -- The route in use, on the window's status line (right; the prices' source is on the left).
  view.routeNote = UI.Text(view, "GameFontDisableSmall", "faint", "RIGHT")
  view.routeNote:SetPoint("BOTTOMRIGHT", view, "BOTTOMRIGHT", -6, -20)

  -- The bags change while levelling: the have / need column follows; the skill moves the steps.
  local ev = CreateFrame("Frame")
  for _, e in ipairs({ "BAG_UPDATE_DELAYED", "SKILL_LINES_CHANGED", "TRADE_SKILL_LIST_UPDATE" }) do
    pcall(ev.RegisterEvent, ev, e)
  end
  ev:SetScript("OnEvent", function()
    if view:IsShown() and state.plan then render() end
  end)
end

--- Shows the tab in `parent` and plans (or loads the kept plan) for the open profession.
---@param parent table the Crafting window's inset
function GW.LevelView.Show(parent)
  if not view then create(parent) end
  view:Show()
  loadPlan()
  -- Start the list at the current step.
  if state.plan then
    local skill = GW.ProfessionSkill(state.plan.skillLine) or state.plan.from
    for i, s in ipairs(state.plan.steps) do
      if (s.kind == "craft" or s.kind == "gather") and skill < s.to then
        state.stepOffset = math.max(0, i - 2)
        break
      end
    end
  end
  render()
end

--- Redraws the tab when it is shown, with the current prices at the house the panel prices at (the
--- Crafting window's Prices switch, #95). The plan stays until Re-plan.
function GW.LevelView.Refresh()
  if view and view:IsShown() then render() end
end

--- Hides the tab.
function GW.LevelView.Hide()
  if view then view:Hide() end
end

--- For tests: the view and its state.
function GW.LevelView.Debug() return view, state end
