--- Prices for other add-ons (goldwright-addon #92): farm and gold-per-hour trackers such as Kiwi Farm
--- value loot with them. The global `GoldwrightAPI` is the public part of Goldwright and keeps
--- working the same way from version to version; everything else (the `Goldwright` table) is
--- internal and changes freely.
---
---   local copper = GoldwrightAPI and GoldwrightAPI.GetPrice(itemLinkOrID)          -- normal price
---   local copper = GoldwrightAPI and GoldwrightAPI.GetPrice(itemLinkOrID, "min")   -- min price now
---   local copper = GoldwrightAPI and GoldwrightAPI.GetPrice(itemLinkOrID, "disenchant")
---   -- version 3: "market", "avg7", "avg30"; GetPriceInfo(item) for every number at once;
---   -- GetHouse() for the auction house and its cut
---
--- Prices are for the player's own auction house (region, realm type, faction) and are the ones the
--- Goldwright tooltip shows: the data pack, or the player's own full scan or search of the item when
--- that is newer. Random-suffix gear gets its exact suffix's price when Goldwright has one, else the
--- price of all suffixes together.
---
--- Knowing when prices exist and when they change (version 2, goldwright-addon #78):
---
---   if GoldwrightAPI and GoldwrightAPI.version >= 2 then
---     GoldwrightAPI.RegisterCallback("READY", function() ... end)          -- prices can be asked for
---     GoldwrightAPI.RegisterCallback("PRICES_CHANGED", function() ... end) -- ask again for new prices
---   end
---
--- READY fires once, after Goldwright has loaded its data at login; registered later, the function
--- is called straight away. PRICES_CHANGED fires after new prices arrive (the daily data, the
--- player's full scan or search, a ruleset switch), at most once a frame. GetPrice works before
--- READY too, but says nil until the data is in.
local _, GW = ...

--- Which price GoldwrightAPI.GetPrice returns.
---@alias GoldwrightPriceKind
---| "normal" # the item's normal price: the 7-day typical price, or the 30-day one without a 7-day price
---| "min" # the cheapest real listing now (bait listings skipped); nil when none is listed now
---| "disenchant" # what disenchanting one is worth on average: its materials at their normal prices
---| "market" # version 3: the market value of what is listed now; nil when none is listed now
---| "avg7" # version 3: the 7-day typical price only
---| "avg30" # version 3: the 30-day typical price only

local KINDS = { normal = true, min = true, disenchant = true, market = true, avg7 = true, avg30 = true }

--- Where the numbers came from, in words that never change (GetPriceInfo).
local SOURCES = { server = "data", scan = "scan", search = "search" }

--- Goldwright's public interface for other add-ons. Stable: a new version only adds things, nothing
--- is ever renamed, removed or changed in meaning.
---@class GoldwrightAPI
---@field version integer interface version; goes up when something is added
GoldwrightAPI = { version = 3 }

--- An item argument as a link and an item id: an id, an item link, an "item:..." string, or a TSM
--- item string "i:2589" (version 3; any bonus part is ignored).
---@param item any
---@return string|nil link
---@return number|nil id
local function itemArg(item)
  if type(item) == "number" then return nil, item end
  if type(item) ~= "string" then return nil, nil end
  local n = tonumber(item) or tonumber(item:match("^i:(%d+)"))
  if n then return nil, n end
  return item, nil
end

--- Whole copper, or nil for anything that isn't a positive price.
---@param v any
---@return number|nil
local function copper(v)
  if type(v) ~= "number" or v <= 0 then return nil end
  return math.floor(v + 0.5)
end

--- The tooltip's own lookup (Tooltip.lua) for an item argument, at the player's auction house.
---@param item any
---@return number|nil itemID
---@return GoldwrightItemSide|nil here the numbers at the player's house
---@return boolean|nil anySuffix the numbers are for all suffixes together
---@return string side
local function lookup(item)
  local link, id = itemArg(item)
  if not (link or id) then return nil, nil, nil, GW.House().side end
  local itemID, _, data, anySuffix = GW.ItemKey(link, id)
  local side = GW.House().side
  return itemID, data and data[side], anySuffix, side
end

--- An item's price in the player's auction house. Never raises an error, so it's safe to call for
--- every looted item; results come from Goldwright's item cache. "disenchant" needs the item in
--- the game's item cache (it is, once looted or seen).
---@param item number|string item id, item link, an "item:..." string or a TSM "i:..." string
---@param kind GoldwrightPriceKind|nil which price (default "normal")
---@return number|nil copper whole copper per item; nil when Goldwright knows no such price: unknown
--- item, an unknown kind, nothing listed now ("min", "market"), no price history yet ("normal",
--- "avg7", "avg30"), or not something that can be disenchanted or none of its materials priced
--- ("disenchant")
function GoldwrightAPI.GetPrice(item, kind)
  kind = kind or "normal"
  if not KINDS[kind] then return nil end
  local ok, price = pcall(function()
    local itemID, here, _, side = lookup(item)
    if kind == "disenchant" then -- the tooltip's Disenchant value (Disenchant.lua)
      local de = itemID and GW.DisenchantValue and GW.DisenchantValue(itemID, side)
      return de and de.value
    end
    if not here then return nil end
    if kind == "min" then return here.mv and here.min end
    if kind == "market" then return here.mv end
    if kind == "avg7" then return here.avg7 end
    if kind == "avg30" then return here.avg30 end
    return here.avg7 or here.avg30
  end)
  if not ok then return nil end
  return copper(price)
end

--- Everything Goldwright knows about an item's price at the player's auction house, in one table
--- (version 3). Fields Goldwright doesn't know are left out (nil); prices are whole copper per item.
---@class GoldwrightPriceInfo
---@field itemID number
---@field exact boolean false when the numbers are for all random suffixes of the item together
---@field normal number|nil as GetPrice "normal"
---@field avg7 number|nil
---@field avg30 number|nil
---@field market number|nil market value of what is listed now
---@field min number|nil cheapest real listing now
---@field listed number units listed now (0 = none)
---@field soldPerDay number|nil estimated sales a day (bought or ended early), from the daily data
---@field provenPerDay number|nil sales a day proven by partial buys, from the daily data
---@field disenchant number|nil as GetPrice "disenchant"
---@field source string|nil where the listing numbers came from: "data" (Goldwright Data), "scan"
--- (the player's full scan) or "search" (the player's search of the item)
---@field time number|nil server time (seconds) of those numbers

--- See GoldwrightPriceInfo. Never raises an error.
---@param item number|string item id, item link, an "item:..." string or a TSM "i:..." string
---@return GoldwrightPriceInfo|nil info nil when Goldwright knows nothing about the item there
function GoldwrightAPI.GetPriceInfo(item)
  local ok, info = pcall(function()
    local itemID, here, anySuffix, side = lookup(item)
    if not (itemID and here) then return nil end
    local de = GW.DisenchantValue and GW.DisenchantValue(itemID, side)
    return {
      itemID = itemID,
      exact = not anySuffix,
      normal = copper(here.avg7 or here.avg30),
      avg7 = copper(here.avg7),
      avg30 = copper(here.avg30),
      market = copper(here.mv),
      min = here.mv and copper(here.min) or nil,
      listed = here.units or 0,
      soldPerDay = here.soldPerDay,
      provenPerDay = here.boughtPerDay,
      disenchant = de and copper(de.value) or nil,
      source = SOURCES[here.source],
      time = here.at,
    }
  end)
  return ok and info or nil
end

--- The auction house GetPrice and GetPriceInfo answer for (version 3): the player's own.
---@return { side: string, name: string, cut: number, region: string, ruleset: string } house side
--- "A" (Alliance), "H" (Horde) or "N" (Blackwater, neutral); name in the game's language; cut =
--- the auction house's share of a sale (0.05 = 5%), measured from the player's sale mail when known
function GoldwrightAPI.GetHouse()
  local h = GW.House()
  return {
    side = h.side,
    name = GW.HOUSE_NAMES[h.side] or h.side,
    cut = GW.CUT[h.side] or 0.05,
    region = h.region,
    ruleset = h.ruleset,
  }
end

local callbacks = { READY = {}, PRICES_CHANGED = {} }
local ready, changePending = false, false

--- Calls one callback; an error in another add-on's function is reported, never stops Goldwright.
---@param fn function
---@param event string
local function call(fn, event)
  local ok, err = pcall(fn, event)
  if not ok and geterrorhandler then geterrorhandler()(err) end
end

--- Calls every function registered for an event, in the order they were registered.
---@param event string
local function fire(event)
  local copy = {} -- a callback may unregister while they run
  for i, fn in ipairs(callbacks[event]) do
    copy[i] = fn
  end
  for _, fn in ipairs(copy) do
    call(fn, event)
  end
end

--- Whether Goldwright has loaded its data, so GetPrice can answer.
---@return boolean
function GoldwrightAPI.IsReady() return ready end

--- Calls `fn(event)` when the event happens: "READY" (once, after login; straight away when it
--- already happened) or "PRICES_CHANGED" (new prices arrived, at most once a frame).
---@param event "READY"|"PRICES_CHANGED"
---@param fn function
---@return boolean registered false for an unknown event or a non-function
function GoldwrightAPI.RegisterCallback(event, fn)
  local list = callbacks[event]
  if not list or type(fn) ~= "function" then return false end
  for _, f in ipairs(list) do
    if f == fn then return true end -- once is enough
  end
  list[#list + 1] = fn
  if event == "READY" and ready then call(fn, event) end
  return true
end

--- Stops calling `fn` for the event.
---@param event "READY"|"PRICES_CHANGED"
---@param fn function
function GoldwrightAPI.UnregisterCallback(event, fn)
  local list = callbacks[event] or {}
  for i = #list, 1, -1 do
    if list[i] == fn then table.remove(list, i) end
  end
end

--- Core.lua, at the end of login: the data is loaded.
function GW.APIReady()
  if ready then return end
  ready = true
  fire("READY")
end

--- Core.lua, whenever cached prices are cleared: one PRICES_CHANGED on the next frame, after READY.
function GW.APIPricesChanged()
  if not ready or changePending then return end
  changePending = true
  C_Timer.After(0, function()
    changePending = false
    fire("PRICES_CHANGED")
  end)
end
