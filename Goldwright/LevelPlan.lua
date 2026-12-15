-- Level up planner: the route (cheapest, balanced or fastest, #66) to take a crafting profession from
-- the current skill to 300
-- (docs/product/level-up-planner.md §3). GW.LevelPlan is a pure calculation over the recipe table
-- (RecipeData.lua) and the prices it is given; GW.LevelPlanNow fills those in from the game for
-- the open profession window. The plan is worked out once and kept: the Level up tab shows it,
-- and only the "have / buy" column follows the bags (GW.LevelPlanShopping).
local _, GW = ...

--- Profession ranks: train at `skill` (and character `level`) to raise the cap from `cap` to the next.
--- `how`: "trainer" (default), "book" (an item to buy and use: `item`, `cost` = its vendor price; the
--- auction house is used when cheaper) or "quest" (free, `quest` names it).
GW.PROFESSION_RANKS = {
  { name = "Journeyman", cap = 75, skill = 50, level = 10, cost = 500 },
  { name = "Expert", cap = 150, skill = 125, level = 20, cost = 5000 },
  { name = "Artisan", cap = 225, skill = 200, level = 35, cost = 50000 },
}

--- Professions whose ranks work differently, by base skill line. First Aid on Forever
--- (wow-professions.com, 2026-11-14): Journeyman from any trainer at 50 for 5s, no level; Expert
--- from the book "Expert First Aid - Under Wraps" at 125 (1g from Deneb Walker in Arathi Highlands
--- or Balai Lok'Wein in Dustwallow Marsh); Artisan from the quest Triage at 225 and level 35.
GW.PROFESSION_RANKS_BY_LINE = {
  [129] = {
    { name = "Journeyman", cap = 75, skill = 50, level = 0, cost = 500 },
    { name = "Expert", cap = 150, skill = 125, level = 0, cost = 10000, how = "book", item = 16084 },
    { name = "Artisan", cap = 225, skill = 225, level = 35, cost = 0, how = "quest", quest = "Triage" },
  },
  -- Mining (#49): trainer recordings in Stormwind, Ironforge, Loch Modan and Dun Morogh list the
  -- ranks at the usual skill and price but with no character level, like the other gathering
  -- professions (crafting ranks there say 10, 20 and 35).
  [186] = {
    { name = "Journeyman", cap = 75, skill = 50, level = 0, cost = 500 },
    { name = "Expert", cap = 150, skill = 125, level = 0, cost = 5000 },
    { name = "Artisan", cap = 225, skill = 200, level = 0, cost = 50000 },
  },
  -- Cooking (#99), like First Aid: trainer recordings in Ironforge, Stormwind and Elwynn list
  -- Journeyman at 50 for 5s with no level; Expert from the "Expert Cookbook" at 125 (1g at a vendor);
  -- Artisan from the quest Clamlette Surprise at 225 and level 35 (vmangos).
  [185] = {
    { name = "Journeyman", cap = 75, skill = 50, level = 0, cost = 500 },
    { name = "Expert", cap = 150, skill = 125, level = 0, cost = 10000, how = "book", item = 16072 },
    { name = "Artisan", cap = 225, skill = 225, level = 35, cost = 0, how = "quest", quest = "Clamlette Surprise" },
  },
}

--- Professions whose skill also rises by gathering, by base skill line (#49): Mining's ore nodes.
--- Where none of their recipes gives points, the plan goes on with a "gather" step instead of
--- stopping (smelting gives nothing from 140 to 155, nor past 185).
GW.PROFESSION_GATHER = { [186] = true }

local MAX_DEPTH = 3 -- how deep intermediates are crafted (Light Leather -> Cured Light Hide -> ...)
-- Yellow recipes don't give a point every time, so the average count runs short about half the
-- time (2026-11-16: a player following a guide kept walking back across Stormwind for more).
-- Counts are planned to be enough 49 times in 50: average + 2.054 spreads (normal approximation).
local SAFE_Z = 2.054
-- Route styles (#66). Balanced counts every craft as costing this share of the cheapest option's
-- gold per point, so a recipe that saves a little gold with twice the crafts doesn't win. Fastest
-- takes the fewest crafts; options within FAST_SAME of each other count as the same, and gold
-- decides between them.
local BALANCED_CRAFT = 0.25
local FAST_SAME = 0.05
-- Needing more than the auction house has listed (#68): the extra counts this many times its price
-- while choosing the route (the price climbs through the listings, or there isn't enough).
local OVER_LISTED = 2
-- Recipes a plan names at a gap (#109); the rest are only counted.
local GAP_OFFERS = 3

--- Chance that one craft at `skill` gives a skill point: orange (below yellow) always; yellow to
--- grey falls in a straight line; grey never (classic rule, to confirm in game).
---@param r table recipe from GW.RecipeInfo
---@param skill number
---@return number chance 0..1
function GW.SkillUpChance(r, skill)
  if skill >= r.grey then return 0 end
  if skill < r.yellow or r.grey <= r.yellow then return 1 end
  return (r.grey - skill) / (r.grey - r.yellow)
end

--- The plan.
---@class GoldwrightLevelStep
---@field kind string "craft", "rank" or "gather" (no recipe gives points: gather instead, #49)
---@field spell number|nil recipe (craft steps)
---@field from number skill at the start
---@field to number skill at the end
---@field crafts number|nil how many to craft on average (rounded up)
---@field safe number|nil how many to be ready for: enough 49 times in 50 (plans from before 2026-11-16 lack it)
---@field learn table|nil { skill, cost, pattern } when the recipe has to be learned first: at a trainer
---  (cost nil = unknown), or from a recipe item (pattern = true; only where no trainer recipe gives points)
---@field costPerCraft number|nil materials per craft at plan time (nil = a price is missing)
---@field vendorEach number|nil what a vendor pays for one craft's product (#67; nil = not counted)
---@field mats table<number, number>|nil base materials of the step's average crafts (#101: the shopping
---  list leaves out steps already done; plans from before lack it)
---@field intermediates table|nil { {spell, crafts, learn}, ... } to craft first for this step; learn =
---  { skill, cost } when that trainer recipe has to be learned first (cost nil = unknown)
---@field rank table|nil GW.PROFESSION_RANKS entry (rank steps)
---@field levelShort boolean|nil the character's level is below the rank's

---@class GoldwrightLevelPlan
---@field skillLine number
---@field from number
---@field to number
---@field steps GoldwrightLevelStep[]
---@field materials table<number, number> item id -> count to buy in all (base materials), enough 49 times in 50
---@field averageMaterials table<number, number>|nil item id -> count needed on average
---@field training number copper for recipes and ranks (known prices)
---@field unknownTraining boolean a recipe's trainer price is unknown
---@field unknownPrices table<number, boolean> materials without a price
---@field patterns number[] recipes the plan learns from a recipe item (pattern, plans ...), in order
---@field patternCost number copper for those patterns (known prices)
---@field unknownPatterns boolean a pattern's price is unknown
---@field gap number|nil skill at which no recipe gives points any more (plan stops there; never for
---  gathering professions, whose plan has gather steps there)
---@field route string|nil "cheapest", "balanced" or "fastest" (#66; plans from before lack it)
---@field vendorBack number|nil copper vendors pay for what the steps make (#67)
---@field badLuck boolean|nil false when the counts are averages (Be ready for bad luck off)
---@field trainerOnly boolean|nil planned with trainer recipes and known ones only (#109)
---@field gapOffers table[]|nil at a gap, up to GAP_OFFERS recipes the plan left out that give points there,
---  known prices first: { spell, to = skill they give points to, ignored = the player ignored it (else the
---  trainer setting left it out), learn = { skill, cost, pattern } } (#109)
---@field gapMore number|nil how many more of them there are
---@field gapTo number|nil where the recipes the plan may use give points again, else the target

--- Works out the route.
---@param o table { skillLine, skill, target (default 300), known = {[spell]=true}, price = fn(item) -> copper|nil,
---   specializations = {[spell]=true}, level = character level,
---   maxSkill = the current cap (default: from the ranks), spells = list (default GW.RecipeSpells),
---   patternPrice = fn(spell, recipe) -> copper|nil (what the recipe item teaching it costs),
---   have = fn(item) -> count already owned (free to the plan until used up; default none),
---   route = "cheapest" (default), "balanced" or "fastest" (#66),
---   vendor = fn(item) -> copper a vendor pays for one (#67; default: not counted),
---   listed = fn(item) -> units listed at the auction house, nil = unknown or a vendor sells it (#68),
---   badLuck = false to plan average counts (default: enough 49 times in 50),
---   ignored = {[spell]=true} recipes to leave out, known or not (#109, #116),
---   trainerOnly = true to leave out every recipe trainers don't teach, until known (#109) }
---@return GoldwrightLevelPlan plan
function GW.LevelPlan(o)
  local line, target = o.skillLine, o.target or 300
  local known, specs = o.known or {}, o.specializations or {}
  local price = o.price or function() return nil end
  local route = (o.route == "balanced" or o.route == "fastest") and o.route or "cheapest"
  local z = o.badLuck == false and 0 or SAFE_Z
  -- What you already have (in your bags) counts as free until the plan has used it up, so a recipe
  -- whose materials you own wins while they last (2026-11-16: 13 Wool Cloth in the bags while the
  -- plan sent the player to buy herbs). Read once per item, when the plan first looks at it.
  local owned, stock = {}, {} -- item -> count at the start / still unused
  local function left(item)
    if owned[item] == nil then
      owned[item] = o.have and o.have(item) or 0
      stock[item] = owned[item]
    end
    return stock[item]
  end
  local recipes, makers, material = {}, {}, {}
  for _, spell in ipairs(o.spells or GW.RecipeSpells(line)) do
    local r = GW.RecipeInfo(line, spell)
    if r then
      recipes[#recipes + 1] = r
      if r.item and r.item > 0 then
        makers[r.item] = makers[r.item] or {}
        table.insert(makers[r.item], r)
      end
      for _, rg in ipairs(r.reagents) do
        material[rg[1]] = true
      end
    end
  end
  -- What a vendor pays for one craft's product (#67). Not for products the profession uses as a
  -- material (Bolts of cloth, cured hides, ...): the plan may need them later, so they aren't sold.
  local function vendorBack(r)
    if not o.vendor or not r.item or r.item <= 0 or material[r.item] then return 0 end
    return (o.vendor(r.item) or 0) * (r.makes or 1)
  end
  -- While the route is chosen, buying past what the auction house has listed costs OVER_LISTED
  -- times the price for the extra (#68). The plan's own totals use the real price.
  local choosing = true
  local listedCache = {}
  local function listedOf(item)
    if listedCache[item] == nil then listedCache[item] = o.listed and o.listed(item) or false end
    return listedCache[item] or nil
  end
  local learned = {} -- learned on the way (trainer recipes and patterns the plan picks)
  -- What the pattern (recipe item) for a recipe costs: vendor or auction house (nil = unknown).
  local patternPrices = {}
  local function patternCost(r)
    if r.trainer or not o.patternPrice then return nil end
    if patternPrices[r.spell] == nil then patternPrices[r.spell] = o.patternPrice(r.spell, r) or false end
    return patternPrices[r.spell] or nil
  end
  -- What learning a recipe costs: trainer price or pattern price (nil = unknown).
  local function learnCost(r)
    if r.trainer then return r.cost end
    return patternCost(r)
  end
  -- Recipes taught by a recipe item (pattern, plans ...) count like trainer recipes when the pattern
  -- has a price (a vendor sells it or it's on the auction house; for a recipe no source lists, that
  -- price is what shows it can be had). Without a price they're a last resort (`fallback`), used
  -- only where nothing else gives points or has prices (Leatherworking past 250).
  -- Recipes the player ignored don't count, known or not (#116); ones the trainer setting leaves out
  -- don't count until known (#109). `anyway` counts them (what could continue the plan at a gap).
  local function leftOut(r)
    if o.trainerOnly and not r.trainer and not known[r.spell] then return "setting" end
    return o.ignored and o.ignored[r.spell] and "ignored" or nil
  end
  local function available(r, skill, fallback, anyway)
    if not anyway and leftOut(r) then return false end
    if known[r.spell] or learned[r.spell] then return true end
    if not r.learn or r.learn > skill then return false end
    if r.trainer then return not r.unknown and (not r.specialization or specs[r.specialization] == true) end
    if patternCost(r) then return true end
    return fallback == true and not r.unknown
  end

  -- Cost of one unit of an item at a skill, when `need` of them are wanted: buying it, or crafting
  -- it when that's cheaper (or the only way). Returns cost (nil = unknown) and the recipe to craft it
  -- with (nil = buy). What you own is free only when it covers all `need` (#65: 6 Heavy Leather made
  -- 80 Thick Leather look free to craft, and 20 Medium Leather then made 480 Heavy Leather look free:
  -- 3,102 Medium Leather for one plan).
  -- Price per unit when `need` more are wanted: the real price, or while choosing, with the part
  -- past the listings at OVER_LISTED times (what the plan has bought so far counts first).
  local function cost(item, need)
    local p = price(item)
    if not p or not choosing or need <= 0 then return p end
    local listed = listedOf(item)
    if not listed then return p end
    local bought = math.max(0, -left(item)) -- used past what you own so far
    local buy = need - math.max(0, left(item))
    if buy <= 0 then return p end
    local over = math.max(0, bought + buy - listed) - math.max(0, bought - listed)
    return p * (1 + (OVER_LISTED - 1) * over / need)
  end
  local memo
  local function unitCost(item, skill, depth, seen, need)
    need = need or 1
    local key = item .. ":" .. need
    if memo[key] ~= nil then return memo[key][1], memo[key][2] end
    local best, via = cost(item, need), nil
    if left(item) >= need then best = 0 end -- yours already: free, and nothing to craft
    if best ~= 0 and depth < MAX_DEPTH then
      for _, m in ipairs(makers[item] or {}) do
        if available(m, skill) and not seen[m.spell] then
          seen[m.spell] = true
          local total = 0
          local crafts = need / (m.makes or 1)
          for _, rg in ipairs(m.reagents) do
            local c = unitCost(rg[1], skill, depth + 1, seen, rg[2] * crafts)
            if not c then
              total = nil
              break
            end
            total = total + c * rg[2]
          end
          seen[m.spell] = nil
          if total then
            total = total / (m.makes or 1)
            if not best or total < best then
              best, via = total, m
            end
          end
        end
      end
    end
    memo[key] = { best or false, via }
    return best, via
  end
  -- `perPoint`: crafts this point takes on average. What you own is free only while it covers the
  -- whole point, so the plan never counts on more of it than you have.
  local function craftCost(r, skill, perPoint)
    local total = 0
    for _, rg in ipairs(r.reagents) do
      local c = unitCost(rg[1], skill, 1, { [r.spell] = true }, rg[2] * (perPoint or 1))
      if c == 0 and perPoint and left(rg[1]) < rg[2] * perPoint then c = cost(rg[1], rg[2] * perPoint) end
      if not c then return nil end
      total = total + c * rg[2]
    end
    return total
  end
  -- The base materials behind `count` of an item (crafting the parts that are cheaper to craft),
  -- added into `into`.
  local function expand(item, count, skill, depth, into)
    memo = {}
    local _, via = unitCost(item, skill, depth, {}, count)
    if via then
      local crafts = math.ceil(count / (via.makes or 1))
      for _, rg in ipairs(via.reagents) do
        expand(rg[1], rg[2] * crafts, skill, depth + 1, into)
      end
      return via, crafts
    end
    into[item] = (into[item] or 0) + count
  end
  -- What crafting a recipe's materials adds per craft of it (#102): the points those crafts give at
  -- this skill (a Bolt of Linen Cloth is orange at 20, so each one is a point) and how many crafts
  -- they are. Only materials the plan would craft: what you own, or buying when cheaper, gives none.
  -- `perPoint`: crafts of the recipe this point takes on its own (to price the materials as
  -- craftCost does).
  local function materialPoints(r, skill, perPoint)
    local points, crafts = 0, 0
    local function walk(m, per, depth, seen)
      for _, rg in ipairs(m.reagents) do
        local _, via = unitCost(rg[1], skill, depth, seen, rg[2] * per * perPoint)
        if via then
          local n = rg[2] * per / (via.makes or 1)
          crafts = crafts + n
          points = points + n * GW.SkillUpChance(via, skill) * (via.skillUps or 1)
          if depth < MAX_DEPTH then
            seen[via.spell] = true
            walk(via, n, depth + 1, seen)
            seen[via.spell] = nil
          end
        end
      end
    end
    walk(r, 1, 1, { [r.spell] = true })
    return points, crafts
  end
  local function use(mats)
    for item, n in pairs(mats) do
      stock[item] = left(item) - n
    end
  end

  -- Greedy, one skill point at a time: the recipe with the lowest expected cost per point, counting
  -- what you spend (materials and training). Selling what you make at the auction house isn't: until
  -- 2026-11-16 it was, and recipes that make several at a time looked nearly free, so the plan
  -- made 1,017 Anti-Venom (and hundreds of nearly grey bandages) to sell into markets that can't
  -- take them; First Aid 5 to 300 cost about 25g up front instead of 16g.
  --
  -- What a vendor pays for the product comes off (#67), never below free: unlike auction house
  -- resale it's fixed and always there. The route style (#66) then weighs crafts against gold.
  local function pickFrom(cands)
    -- A recipe with known prices beats one without; green only when nothing orange or yellow is left.
    local anyKnown, anyColour = false, false
    for _, c in ipairs(cands) do
      anyKnown = anyKnown or c.per ~= nil
    end
    for _, c in ipairs(cands) do
      if (c.per ~= nil) == anyKnown and not c.green then anyColour = true end
    end
    local class, cheapest = {}, nil
    for _, c in ipairs(cands) do
      if (c.per ~= nil) == anyKnown and (c.green == false or not anyColour) then
        class[#class + 1] = c
        if c.per and (not cheapest or c.per < cheapest) then cheapest = c.per end
      end
    end
    local craftValue = route == "balanced" and cheapest and BALANCED_CRAFT * cheapest or 0
    local function better(a, b)
      if anyKnown then
        if route == "fastest" and math.abs(a.crafts - b.crafts) > FAST_SAME * math.min(a.crafts, b.crafts) then
          return a.crafts < b.crafts
        end
        local sa, sb = a.per + a.crafts * craftValue, b.per + b.crafts * craftValue
        if sa ~= sb then return sa < sb end
      end
      if a.chance ~= b.chance then return a.chance > b.chance end
      return a.r.spell < b.r.spell
    end
    local best
    for _, c in ipairs(class) do
      if not best or better(c, best) then best = c end
    end
    return best, anyKnown
  end

  local picks = {}
  local skill = o.skill
  local gap
  while skill < target do
    memo = {}
    local best, byPattern
    for pass = 1, 2 do
      local cands = {}
      for _, r in ipairs(recipes) do
        local chance = available(r, skill, pass == 2) and GW.SkillUpChance(r, skill) or 0
        if chance > 0 then
          local p = chance * (r.skillUps or 1)
          local extra, extraCrafts = materialPoints(r, skill, 1 / p)
          local q = p + extra
          local c = craftCost(r, skill, 1 / q)
          local per
          if c then
            per = math.max(0, c - vendorBack(r)) / q
            if not (known[r.spell] or learned[r.spell]) then
              -- Training cost spread over the points this recipe can still give.
              per = per + (learnCost(r) or 0) / math.max(1, math.min(r.grey, target) - skill)
            end
          end
          cands[#cands + 1] = {
            r = r,
            per = per,
            chance = chance,
            points = q,
            crafts = (1 + extraCrafts) / q,
            green = r.green ~= nil and skill >= r.green,
          }
        end
      end
      local bestKnown
      best, bestKnown = pickFrom(cands)
      -- Patterns are looked at only when no trainer or known recipe gives points, or none of those
      -- has a known price (pass 2 sees them all again, so a priced pattern beats them).
      if best and (bestKnown or pass == 2) then
        byPattern = pass == 2 and not best.r.trainer and not known[best.r.spell] and not learned[best.r.spell]
        break
      end
    end
    if not best and not GW.PROFESSION_GATHER[line] then
      gap = skill
      break
    end
    if not best then
      picks[#picks + 1] = { skill = skill } -- gathering raises this point (#49)
    else
      local r = best.r
      if not known[r.spell] then learned[r.spell] = true end
      -- Points per craft, with those from crafting its materials (#102).
      local p = best.points
      -- Crafts until the point comes: 1/p on average, with spread (1-p)/p^2 (a geometric count).
      picks[#picks + 1] =
        { r = r, skill = skill, crafts = 1 / p, spread = math.max(0, 1 - p) / (p * p), pattern = byPattern }
      -- What this point uses: from what you own first, then bought (counted against the listings).
      if o.have or o.listed then
        local mats = {}
        for _, rg in ipairs(r.reagents) do
          expand(rg[1], rg[2] / p, skill, 1, mats)
        end
        use(mats)
      end
    end
    skill = skill + 1
  end
  -- At a gap: the recipes left out that would continue the plan, and where the others do again (#109).
  local offers, more, gapTo = nil, nil, nil
  if gap then
    local all = {}
    for _, r in ipairs(recipes) do
      local why = leftOut(r)
      if why and available(r, gap, true, true) and GW.SkillUpChance(r, gap) > 0 then
        all[#all + 1] = {
          spell = r.spell,
          to = math.min(r.grey, 300),
          ignored = why == "ignored" or nil,
          learn = { skill = r.learn, cost = known[r.spell] and 0 or learnCost(r), pattern = not r.trainer or nil },
        }
      end
    end
    if #all > 0 then
      table.sort(all, function(a, b)
        local ca, cb = a.learn.cost, b.learn.cost
        if (ca ~= nil) ~= (cb ~= nil) then return ca ~= nil end
        if ca ~= cb then return ca < cb end
        return a.spell < b.spell
      end)
      offers, more = {}, math.max(0, #all - GAP_OFFERS)
      for k = 1, math.min(#all, GAP_OFFERS) do
        offers[k] = all[k]
      end
      for s = gap + 1, target - 1 do
        for _, r in ipairs(recipes) do
          if available(r, s, true) and GW.SkillUpChance(r, s) > 0 then
            gapTo = s
            break
          end
        end
        if gapTo then break end
      end
      gapTo = gapTo or target
    end
  end
  -- The steps below use what you have again from the start, in the same order, at real prices.
  choosing = false
  for item, n in pairs(owned) do
    stock[item] = n
  end

  -- Merge the points into steps, add rank training, and add up the materials.
  local plan = {
    skillLine = line,
    from = o.skill,
    to = gap or target,
    gap = gap,
    steps = {},
    materials = {},
    training = 0,
    unknownTraining = false,
    unknownPrices = {},
    patterns = {},
    patternCost = 0,
    unknownPatterns = false,
    route = route,
    vendorBack = 0,
    badLuck = z > 0,
    trainerOnly = o.trainerOnly and true or nil,
    gapOffers = offers,
    gapMore = more,
    gapTo = gapTo,
  }
  local maxSkill = o.maxSkill
  local ranks = GW.PROFESSION_RANKS_BY_LINE[line] or GW.PROFESSION_RANKS
  local function rankAt(s)
    for _, rank in ipairs(ranks) do
      if s == rank.cap and (not maxSkill or maxSkill <= rank.cap) then return rank end
    end
  end
  -- Per material, the average count and its spread, added up over the steps that use it.
  -- `exact`: the same average before steps round their crafts up.
  local average, exact, spread, stepMats = {}, {}, {}, {}
  local taught = {}
  local i = 1
  while i <= #picks do
    local p = picks[i]
    local rank = rankAt(p.skill)
    if rank then
      -- A rank book costs the cheaper of its vendor price and the auction house.
      local cost = rank.cost
      if rank.how == "book" and rank.item then
        local ah = price(rank.item)
        if ah and ah < cost then cost = ah end
      end
      plan.steps[#plan.steps + 1] = {
        kind = "rank",
        rank = rank,
        cost = cost,
        from = p.skill,
        to = p.skill,
        levelShort = o.level ~= nil and o.level < rank.level or nil,
      }
      plan.training = plan.training + cost
    end
    if not p.r then
      -- Points no recipe gives (gathering professions, #49): one step up to the next rank or recipe.
      local step = { kind = "gather", from = p.skill, to = p.skill + 1 }
      i = i + 1
      while i <= #picks and not picks[i].r and not rankAt(picks[i].skill) do
        step.to = picks[i].skill + 1
        i = i + 1
      end
      plan.steps[#plan.steps + 1] = step
    else
      local step = { kind = "craft", spell = p.r.spell, from = p.skill, to = p.skill + 1 }
      local expected, stepSpread = p.crafts, p.spread
      i = i + 1
      while i <= #picks and picks[i].r == p.r and not rankAt(picks[i].skill) do
        expected = expected + picks[i].crafts
        stepSpread = stepSpread + picks[i].spread
        step.to = picks[i].skill + 1
        i = i + 1
      end
      step.crafts = math.ceil(expected - 1e-9)
      -- From the rounded average, like the materials below, so a step's count and its materials agree.
      step.safe = math.ceil(step.crafts + z * math.sqrt(stepSpread) - 1e-9)
      memo = {}
      step.costPerCraft = craftCost(p.r, step.from)
      local back = vendorBack(p.r)
      if back > 0 then
        step.vendorEach = back
        plan.vendorBack = plan.vendorBack + back * step.crafts
      end
      if not known[p.r.spell] and not taught[p.r.spell] then
        taught[p.r.spell] = true
        step.learn = { skill = p.r.learn, cost = learnCost(p.r), pattern = not p.r.trainer or nil }
        if step.learn.pattern then
          -- Taught by a recipe item: its price (vendor or auction house) when known.
          plan.patterns[#plan.patterns + 1] = p.r.spell
          if step.learn.cost then
            plan.patternCost = plan.patternCost + step.learn.cost
          else
            plan.unknownPatterns = true
          end
        elseif p.r.cost then
          plan.training = plan.training + p.r.cost
        else
          plan.unknownTraining = true
        end
      end
      local inter, mats = {}, {}
      for _, rg in ipairs(p.r.reagents) do
        local via, crafts = expand(rg[1], rg[2] * step.crafts, step.from, 1, mats)
        if via then
          local e = { spell = via.spell, crafts = crafts }
          -- A trainer recipe the step needs first is learned too, and its price counts (#49: Smelt
          -- Tin for the Bronze Bars).
          if via.trainer and not known[via.spell] and not taught[via.spell] then
            taught[via.spell] = true
            e.learn = { skill = via.learn, cost = via.cost }
            if via.cost then
              plan.training = plan.training + via.cost
            else
              plan.unknownTraining = true
            end
          end
          inter[#inter + 1] = e
        end
      end
      use(mats)
      for item, n in pairs(mats) do
        local per = n / step.crafts
        average[item] = (average[item] or 0) + n
        exact[item] = (exact[item] or 0) + per * expected
        spread[item] = (spread[item] or 0) + per * per * stepSpread
      end
      if #inter > 0 then step.intermediates = inter end
      stepMats[step] = mats
      step.mats = {}
      for item, n in pairs(mats) do
        step.mats[item] = n
      end
      plan.steps[#plan.steps + 1] = step
    end
  end
  -- What to buy: enough 49 times in 50. Steps that share a material share the extra, so luck on
  -- one evens out against another; spares sell back for about what they cost. Not for steps made
  -- only from what you own enough of on average: the plan only uses them because it's all yours, and
  -- if it runs out the next step simply starts a point or two earlier, so buying more of it would
  -- defeat the point. Such a step has as many crafts as that covers, nothing extra to be ready for.
  -- A step you buy anything for gets the extra of all its materials, yours too (#124: the list said
  -- 59 / 59 Rough Stone where it asked for 67 with none in the bags).
  plan.averageMaterials = average
  local mine, withBought = {}, {}
  for item in pairs(average) do
    mine[item] = (owned[item] or 0) >= exact[item] - 1e-9
  end
  for step, mats in pairs(stepMats) do
    local all = next(mats) ~= nil
    for item in pairs(mats) do
      all = all and mine[item]
    end
    if all then
      step.safe = step.crafts
    else
      for item in pairs(mats) do
        withBought[item] = true
      end
    end
  end
  for item, n in pairs(average) do
    local safe = math.max(n, math.ceil(n + z * math.sqrt(spread[item]) - 1e-9))
    plan.materials[item] = mine[item] and not withBought[item] and math.min(safe, owned[item]) or safe
    -- A missing price matters only for what you'll have to buy.
    if not price(item) and plan.materials[item] > (owned[item] or 0) then plan.unknownPrices[item] = true end
  end
  return plan
end

--- Per material, the share of the plan's materials still ahead at a skill (#101): steps done count
--- nothing, the current step the part of its points still to go. nil when the plan's steps don't
--- carry their materials (plans from before) or no skill is given.
---@param plan GoldwrightLevelPlan
---@param skill number|nil the profession's skill now
---@return table<number, number>|nil share item -> 0..1
local function shareLeft(plan, skill)
  if not skill or skill <= plan.from then return nil end
  local all, ahead = {}, {}
  for _, s in ipairs(plan.steps) do
    if s.kind == "craft" then
      if not s.mats then return nil end
      local part = skill >= s.to and 0 or skill <= s.from and 1 or (s.to - skill) / (s.to - s.from)
      for item, n in pairs(s.mats) do
        all[item] = (all[item] or 0) + n
        ahead[item] = (ahead[item] or 0) + n * part
      end
    end
  end
  local share = {}
  for item, n in pairs(all) do
    share[item] = n > 0 and ahead[item] / n or 0
  end
  return share
end

--- What to buy for the rest of a plan, given what the player has: per material the count needed,
--- had, to buy, its unit price and the cost; plus the gold total (materials + training + patterns,
--- less what vendors pay for what the plan makes). With the skill now, materials of steps already
--- done drop out (#101): crafting uses them up, so counting them would ask to buy them again.
---@param plan GoldwrightLevelPlan
---@param have fun(item: number): number count in your bags
---@param price fun(item: number): number|nil copper per unit
---@param listed? fun(item: number): number|nil units listed at the auction house (nil = unknown or vendor goods)
---@param skill? number the profession's skill now (nil: the whole plan)
---@return table list { {item, need, have, buy, unit, cost, listed}, ... } most expensive first; listed only
---  when there is more to buy than that
---@return number total copper (known prices only)
function GW.LevelPlanShopping(plan, have, price, listed, skill)
  local list, total = {}, plan.training + (plan.patternCost or 0) - (plan.vendorBack or 0)
  local share = shareLeft(plan, skill)
  for item, full in pairs(plan.materials) do
    local need = full
    if share then need = math.ceil(full * (share[item] or 0) - 1e-9) end
    local got = math.min(need, have(item) or 0)
    local unit = price(item)
    local row = { item = item, need = need, have = got, buy = need - got, unit = unit }
    -- More to buy than the auction house has listed (#68).
    local n = listed and row.buy > 0 and listed(item)
    if n and row.buy > n then row.listed = n end
    row.cost = unit and row.buy * unit or nil
    if row.cost then total = total + row.cost end
    if need > 0 then list[#list + 1] = row end
  end
  table.sort(list, function(a, b)
    if (a.cost or -1) ~= (b.cost or -1) then return (a.cost or -1) > (b.cost or -1) end
    return a.item < b.item
  end)
  return list, total
end

--- The open profession's skill and cap. The profession window's own info first; it has been seen
--- saying skill 0 for a character at 80 (2026-11-14), and nobody with a profession is at 0, so
--- then the profession by its skill line, the classic trade skill line, and the character's skill
--- list by name. Read-only getters only.
---@param line number|nil base profession skill line (Leatherworking 165), when known
---@return number|nil skill nil when no source gives a real skill
---@return number|nil max cap
---@return string|nil source which getter answered
function GW.ProfessionSkill(line)
  local api = C_TradeSkillUI or {}
  local ok, base = pcall(api.GetBaseProfessionInfo)
  base = ok and type(base) == "table" and base or {}
  local function real(skill, max, source)
    skill = tonumber(skill)
    if skill and skill > 0 then return skill, tonumber(max), source end
  end
  local s, m, src = real(base.skillLevel, base.maxSkillLevel, "profession window")
  if s then return s, m, src end
  local name = type(base.professionName) == "string" and base.professionName ~= "" and base.professionName or nil
  if line and api.GetProfessionInfoBySkillLineID then
    local okP, info = pcall(api.GetProfessionInfoBySkillLineID, line)
    if okP and type(info) == "table" then
      s, m, src = real(info.skillLevel, info.maxSkillLevel, "skill line")
      if s then return s, m, src end
      name = name
        or (type(info.professionName) == "string" and info.professionName ~= "" and info.professionName)
        or nil
    end
  end
  if GetTradeSkillLine then
    local okT, tName, rank, max = pcall(GetTradeSkillLine)
    if okT and tName ~= "UNKNOWN" then
      s, m, src = real(rank, max, "trade skill line")
      if s then return s, m, src end
    end
  end
  if name and GetNumSkillLines and GetSkillLineInfo then
    for i = 1, GetNumSkillLines() or 0 do
      local n, header, _, rank, _, _, max = GetSkillLineInfo(i)
      if not header and n == name then
        s, m, src = real(rank, max, "skill list")
        if s then return s, m, src end
      end
    end
  end
  return nil, nil, nil
end

--- Units of a material listed at the house its price comes from (GW.MaterialPrice; #68). nil when
--- a vendor sells it or there is no price.
---@param item number
---@param side? string house the Crafting panel prices at (default GW.CraftSide())
---@return number|nil units
function GW.LevelListed(item, side)
  local _, from = GW.MaterialPrice(item, side or GW.CraftSide())
  if not from or from == "vendor" then return nil end
  local d = GW.ItemData(item)
  return d and d[from] and d[from].units or nil
end

--- What the pattern (recipe item) teaching a recipe costs today: the cheaper of a vendor of the
--- player's faction and the auction house (any item teaching it). nil = no item, or no price.
---@param line number profession skill line
---@param spell number
---@param side? string house the Crafting panel prices at (default GW.CraftSide())
---@return number|nil copper
function GW.PatternPrice(line, spell, side)
  local p = GW.RecipePattern(line, spell)
  if not p then return nil end
  local best = p[UnitFactionGroup and UnitFactionGroup("player") == "Horde" and "H" or "A"]
  for _, item in ipairs(p.items) do
    local ah = GW.MaterialPrice(item, side or GW.CraftSide())
    if ah and (not best or ah < best) then best = ah end
  end
  return best
end

--- The recipes this character ignored in a profession's plans (#109):
--- GoldwrightDB.levelIgnored["Name~Surname~Region:line"] = { [spell] = true }.
---@param line number profession skill line
---@return table<number, boolean> read only; change it with GW.SetLevelIgnored
function GW.LevelIgnored(line)
  local all = GoldwrightDB and GoldwrightDB.levelIgnored
  return all and all[GW.CharacterKey() .. ":" .. line] or {}
end

--- Ignores a recipe in this character's plans, or stops ignoring it (#109).
---@param line number profession skill line
---@param spell number
---@param on boolean
function GW.SetLevelIgnored(line, spell, on)
  local key = GW.CharacterKey() .. ":" .. line
  GoldwrightDB.levelIgnored = GoldwrightDB.levelIgnored or {}
  local all = GoldwrightDB.levelIgnored
  all[key] = all[key] or {}
  all[key][spell] = on and true or nil
  if not next(all[key]) then all[key] = nil end
end

--- The plan for the open profession window, from today's prices at the house the Crafting panel
--- prices at. nil when no profession window is open, the profession isn't in the table, or no
--- source gives the skill (then the second result says "skill unknown").
--- Calls only read-only client getters (C_TradeSkillUI.GetAllRecipeIDs, GetRecipeInfo;
--- GW.ProfessionSkill's; IsPlayerSpell; UnitLevel; UnitFactionGroup; C_Item.GetItemCount, GetItemInfo).
--- The Settings › Level up choices apply: route (#66), vendor value (#67), trainer recipes only
--- (#109), bad luck; and the recipes the player ignored are left out (#109).
---@param target number|nil the skill to plan up to (default 300, #31)
---@return GoldwrightLevelPlan|nil plan with .skillSource = where the skill came from
---@return string|nil why "no window" or "skill unknown" when there's no plan
function GW.LevelPlanNow(target)
  local api = C_TradeSkillUI
  if not api then return nil, "no window" end
  local known, line = {}, nil
  for _, id in ipairs(GW.RecipeIDs()) do
    local ok, info = pcall(api.GetRecipeInfo, id)
    if ok and type(info) == "table" and info.learned then known[id] = true end
    if not line then
      for l, list in pairs(GW.RECIPES or {}) do
        if list[id] then line = l end
      end
    end
  end
  if not line then return nil, "no window" end
  local skill, maxSkill, source = GW.ProfessionSkill(line)
  if not skill then return nil, "skill unknown" end
  local specs = {}
  for _, spell in ipairs(GW.RecipeSpells(line)) do
    local s = GW.RecipeInfo(line, spell).specialization
    if s and specs[s] == nil then specs[s] = IsPlayerSpell and IsPlayerSpell(s) or false end
  end
  local side = GW.CraftSide()
  local function price(item) return (GW.MaterialPrice(item, side)) end
  -- Bags only, like the Level up tab's have column (#124).
  local function have(item)
    if C_Item and C_Item.GetItemCount then return C_Item.GetItemCount(item, false) or 0 end
    return GetItemCount and GetItemCount(item) or 0
  end
  local plan = GW.LevelPlan({
    route = GW.Opt("levelRoute"),
    vendor = GW.Opt("levelVendor") and GW.VendorPrice or nil,
    listed = function(item) return GW.LevelListed(item, side) end,
    badLuck = GW.Opt("levelBadLuck") ~= false,
    have = have,
    patternPrice = function(spell) return GW.PatternPrice(line, spell, side) end,
    ignored = GW.LevelIgnored(line),
    trainerOnly = GW.Opt("levelTrainerOnly"),
    skillLine = line,
    skill = skill,
    target = target or 300,
    maxSkill = maxSkill,
    known = known,
    price = price,
    specializations = specs,
    level = UnitLevel and UnitLevel("player") or nil,
  })
  plan.skillSource = source
  return plan
end
