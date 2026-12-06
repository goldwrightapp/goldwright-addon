--- Prices for other add-ons (goldwright-addon #92): farm and gold-per-hour trackers such as Kiwi Farm
--- value loot with them. The global `GoldwrightAPI` is the public part of Goldwright and keeps
--- working the same way from version to version; everything else (the `Goldwright` table) is
--- internal and changes freely.
---
---   local copper = GoldwrightAPI and GoldwrightAPI.GetPrice(itemLinkOrID)          -- normal price
---   local copper = GoldwrightAPI and GoldwrightAPI.GetPrice(itemLinkOrID, "min")   -- min price now
---   local copper = GoldwrightAPI and GoldwrightAPI.GetPrice(itemLinkOrID, "disenchant")
---
--- Prices are for the player's own auction house (region, realm type, faction) and are the ones the
--- Goldwright tooltip shows: the data pack, or the player's own full scan or search of the item when
--- that is newer. Random-suffix gear gets its exact suffix's price when Goldwright has one, else the
--- price of all suffixes together.
local _, GW = ...

--- Which price GoldwrightAPI.GetPrice returns.
---@alias GoldwrightPriceKind
---| "normal" # the item's normal price: the 7-day typical price, or the 30-day one without a 7-day price
---| "min" # the cheapest real listing now (bait listings skipped)
---| "disenchant" # what disenchanting one is worth on average: its materials at their normal prices

local KINDS = { normal = true, min = true, disenchant = true }

--- Goldwright's public interface for other add-ons. Stable: a new version only adds things, nothing
--- is ever renamed, removed or changed in meaning.
---@class GoldwrightAPI
---@field version integer interface version; goes up when something is added
GoldwrightAPI = { version = 1 }

--- An item's price in the player's auction house. Never raises an error, so it's safe to call for
--- every looted item; results come from Goldwright's item cache. "disenchant" needs the item in
--- the game's item cache (it is, once looted or seen).
---@param item number|string item id, item link, or an "item:..." string
---@param kind GoldwrightPriceKind|nil which price (default "normal")
---@return number|nil copper whole copper per item; nil when Goldwright knows no such price: unknown
--- item, an unknown kind, nothing listed now ("min"), no price history yet ("normal"), or not
--- something that can be disenchanted or none of its materials priced ("disenchant")
function GoldwrightAPI.GetPrice(item, kind)
  kind = kind or "normal"
  if not KINDS[kind] then return nil end
  local link, id
  if type(item) == "number" then
    id = item
  elseif type(item) == "string" then
    id = tonumber(item)
    if not id then link = item end
  else
    return nil
  end
  local ok, price = pcall(function()
    local itemID, _, data = GW.ItemKey(link, id) -- the tooltip's own lookup (Tooltip.lua)
    local side = GW.House().side
    if kind == "disenchant" then -- the tooltip's Disenchant value (Disenchant.lua)
      local de = itemID and GW.DisenchantValue and GW.DisenchantValue(itemID, side)
      return de and de.value
    end
    local here = data and data[side]
    if not here then return nil end
    if kind == "min" then return here.mv and here.min end
    return here.avg7 or here.avg30
  end)
  if not ok or type(price) ~= "number" or price <= 0 then return nil end
  return math.floor(price + 0.5)
end
