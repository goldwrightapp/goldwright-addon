--- Single-item searches (goldwright-addon #70). Every search of one item at the auction house leaves
--- its listings in the client: Goldwright's own (Buy and Sell tabs, shopping lists, My Auctions) and
--- the game's auction house window's alike. This reads them when they arrive, with the client's
--- read-only getters only (it never sends a search), prices them like a full scan (GW.MarketStats,
--- bait skipped) and keeps the result per auction house and item. GW.ItemData (Core.lua) then takes
--- the newest of Goldwright Data, that house's full scan and the item's last search. A search only
--- changes the current-listing numbers: history, the 7-day normal price and sales per day stay
--- Goldwright Data's.
---
--- Saved in GoldwrightScans.searches["US_Normal:A"][itemKey] = "at,mv,minReal,units,baitPrice,baitUnits"
--- in base 36: the server time of the search, then the fields a full scan stores (GW.PackStats).
--- Item keys as everywhere: the item id, or "id:bonus" for a random-suffix variant.
local _, GW = ...

-- Kept at most a week, and at most this many items per house (the newest): a week-old price is
-- stale whatever its source, and the cap keeps the saved file, logging in and tooltips light.
-- A search no newer than its house's full scan or the data pack can never win again and goes too.
local KEEP_DAYS = 7
local MAX_PER_HOUSE = 1000
-- Between logins the cap is enforced once this many more are kept, not on every search.
local SLACK = 100
local SIDES = { "A", "H", "N" }

local counts = {} -- house key ("US_Normal:A") -> searches kept there, counted at the last prune

--- The saved-variables table for searches, created when asked to.
---@param create boolean
---@return table|nil searches by house key
local function store(create)
  if create then
    GoldwrightScans = GoldwrightScans or {}
    GoldwrightScans.searches = GoldwrightScans.searches or {}
  end
  return GoldwrightScans and GoldwrightScans.searches
end

--- Your kept searches for this region and ruleset, by house side.
---@return table<string, table<number|string, string>> searches e.g. { A = { [2589] = "..." } }
function GW.HouseSearches()
  local all = store(false)
  if not all then return {} end
  local pk = GW.House().packKey
  local out = {}
  for _, side in ipairs(SIDES) do
    local t = all[pk .. ":" .. side]
    if t then out[side] = t end
  end
  return out
end

--- Splits a kept search into its time and its packed stats.
---@param s string|nil
---@return number|nil at server time of the search; nil when s isn't a search
---@return string|nil stats "mv,minReal,units,baitPrice,baitUnits" (GW.PackStats)
function GW.UnpackSearch(s)
  if type(s) ~= "string" then return nil end
  local at, rest = s:match("^([^,]*),?(.*)$")
  return GW.N36(at), rest
end

--- Whether a house has item searches newer than `since`: their prices win over the data pack and
--- the full scan (GW.ItemData), so the Crafting panel says they are included (goldwright-addon #93).
---@param side string "A", "H" or "N"
---@param since number server time the searches must be newer than
---@return boolean
function GW.HasSearchesSince(side, since)
  local t = GW.HouseSearches()[side]
  if not t then return false end
  for _, s in pairs(t) do
    local at = GW.UnpackSearch(s)
    if at and at > since then return true end
  end
  return false
end

--- The newest time a house's search must beat to count: its full scan, and for this region and
--- ruleset the data pack.
---@param hk string house key ("US_Normal:A")
---@return number serverTime
local function floorOf(hk)
  local sc = GoldwrightScans and GoldwrightScans.houses and GoldwrightScans.houses[hk]
  local at = sc and sc.at or 0
  local pack = GW.pack
  if pack and pack.snapshotAt and hk:sub(1, #GW.House().packKey + 1) == GW.House().packKey .. ":" then
    at = math.max(at, pack.snapshotAt)
  end
  return at
end

--- Drops a house's searches that are older than a week or than its scan or pack, then the oldest
--- beyond MAX_PER_HOUSE.
---@param hk string house key
---@param t table<number|string, string> that house's searches
local function prune(hk, t)
  local cutoff = math.max(GetServerTime() - KEEP_DAYS * 86400, floorOf(hk))
  local list = {}
  for k, s in pairs(t) do
    local at = GW.UnpackSearch(s)
    if not at or at <= cutoff then
      t[k] = nil
    else
      list[#list + 1] = { k = k, at = at }
    end
  end
  if #list > MAX_PER_HOUSE then
    table.sort(list, function(a, b) return a.at > b.at end)
    for i = MAX_PER_HOUSE + 1, #list do
      t[list[i].k] = nil
    end
  end
  counts[hk] = math.min(#list, MAX_PER_HOUSE)
end

--- Prunes every house's searches (at login, and for tests).
function GW.PruneSearches()
  local all = store(false)
  if not all then return end
  for hk, t in pairs(all) do
    if type(t) == "table" then prune(hk, t) end
    if type(t) ~= "table" or next(t) == nil then all[hk] = nil end
  end
end

--- Keeps one item's stats from a search, for the house it was made at.
---@param key number|string item key
---@param side string "A", "H" or "N"
---@param s GoldwrightMarketStats
local function keep(key, side, s)
  local all = store(true)
  local hk = GW.House().packKey .. ":" .. side
  local t = all[hk]
  if not t then
    t = {}
    all[hk] = t
    counts[hk] = 0
  end
  if not counts[hk] then prune(hk, t) end
  if t[key] == nil then counts[hk] = counts[hk] + 1 end
  t[key] = GW.B36(GetServerTime()) .. "," .. GW.PackStats(s)
  if counts[hk] > MAX_PER_HOUSE + SLACK then prune(hk, t) end
  GW.ResetCache(key) -- tooltips and lists read the new numbers from now on
  GW.Log("search kept: %s at %s, min %s, %s listed", tostring(key), side, tostring(s.minReal), tostring(s.units))
end

--- Prices a search's listings for one item key and keeps them; nothing listed keeps nothing (a
--- search that found nothing may still be on its way, and never erases a price).
---@param key number|string item key
---@param side string
---@param list GoldwrightListing[]
local function priceAndKeep(key, side, list)
  local s = GW.MarketStats(list, GW.RecentPrice(key, side))
  if s then keep(key, side, s) end
end

--- The house the open auction house is (Scan.lua), else your faction's.
---@return string side
local function side() return GW.AuctionSide and GW.AuctionSide() or GW.House().side end

--- A commodity search answered: all its listings are one item.
---@param itemID any the event's item id
local function onCommodity(itemID)
  if type(itemID) ~= "number" then return end
  local list, source = GW.CollectSearchResults(itemID)
  if source == "commodity" then priceAndKeep(itemID, side(), list) end
end

--- An item search answered. Random-suffix gear is kept per variant ("id:bonus", read from each
--- listing's link like a full scan does), and then never under the base id: a search may hold only
--- some variants, and the base id stands for all of them. Rows without a link count as the plain
--- item, unless the search was for one suffix.
---@param itemKey any the event's item key
local function onItem(itemKey)
  if type(itemKey) ~= "table" or type(itemKey.itemID) ~= "number" then return end
  local id = itemKey.itemID
  local list, source = GW.CollectSearchResults(id, itemKey)
  if source ~= "item" then return end
  local oneSuffix = (itemKey.itemSuffix or 0) ~= 0
  local groups, plain, variants = {}, {}, false
  for _, x in ipairs(list) do
    local v = x.link and GW.LinkVariant(x.link)
    if v and v ~= "" then
      variants = true
      local k = GW.SuffixKey(x.link, id)
      if k then
        groups[k] = groups[k] or {}
        table.insert(groups[k], x)
      end
    elseif v == "" or not oneSuffix then
      plain[#plain + 1] = x
    end
  end
  local here = side()
  for k, l in pairs(groups) do
    priceAndKeep(k, here, l)
  end
  if not variants and #plain > 0 then priceAndKeep(id, here, plain) end
end

-- Registered before the market card's (MarketCard.lua loads later), so the tab it tells already
-- reads the kept search.
local ev = CreateFrame("Frame")
for _, e in ipairs({
  "COMMODITY_SEARCH_RESULTS_UPDATED",
  "COMMODITY_SEARCH_RESULTS_ADDED",
  "ITEM_SEARCH_RESULTS_UPDATED",
  "ITEM_SEARCH_RESULTS_ADDED",
}) do
  pcall(ev.RegisterEvent, ev, e)
end
ev:SetScript("OnEvent", function(_, event, arg1)
  local ok, err = pcall(event:find("^COMMODITY") and onCommodity or onItem, arg1)
  if not ok then GW.Log("search not kept (%s): %s", event, tostring(err)) end
end)

GW.OnLogin(GW.PruneSearches)
