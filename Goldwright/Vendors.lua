--- Items vendors sell: the built-in profession supplies (VendorSupplies.lua, generated from the
--- Battle.net item API) plus what the player's own merchant visits taught us. The Crafting panel
--- costs these materials at the vendor price instead of the auction house (thread, dye, salt ...).
---
--- Learning: on MERCHANT_SHOW the merchant's list is read with read-only calls (GetMerchantNumItems,
--- GetMerchantItemInfo, GetMerchantItemLink, GetMerchantItemCostInfo). Only items in unlimited supply
--- for gold alone count (no limited stock, no tokens or currencies). The price is what this character
--- pays, reputation discounts included, per unit of the vendor's stack. Stored in
--- GoldwrightDB.vendorPrices; a learned price wins over the built-in one.
local _, GW = ...

--- The learned prices, created on first use.
---@return table<number, number> prices item id -> copper per unit
local function learned()
  GoldwrightDB = GoldwrightDB or {}
  GoldwrightDB.vendorPrices = GoldwrightDB.vendorPrices or {}
  return GoldwrightDB.vendorPrices
end

--- What a vendor sells an item for, per unit.
---@param itemID number|nil
---@return number|nil copper nil when no vendor we know of sells it
function GW.VendorSellsFor(itemID)
  if not itemID then return nil end
  local seen = GoldwrightDB and GoldwrightDB.vendorPrices and GoldwrightDB.vendorPrices[itemID]
  return seen or (GW.VENDOR_SUPPLIES and GW.VENDOR_SUPPLIES[itemID]) or nil
end

--- Where an item can be bought from a vendor, for the tooltip (goldwright-addon #96).
---@class GoldwrightVendorStock
---@field price number copper per unit: a price seen at a merchant, else the built-in one
---@field limited boolean every vendor the player can buy from has it in limited stock only
---@field vendors { name: string, map: number }[] those vendors (map = UiMap id, 0 = unknown)

--- Whether the player can buy from a vendor of side `vside` ("A", "H" or "N" = both factions).
---@param vside string
---@return boolean
local function reachable(vside)
  local own = GW.House().side
  return vside == "N" or (own ~= "N" and vside == own)
end

--- What vendors the player can buy from sell an item for, and which vendors: the built-in list
--- (VendorStock.lua) for the vendors, a price seen at a merchant (GoldwrightDB.vendorPrices) or a
--- built-in supply price before the list's own. Nil when Goldwright knows no such vendor; that
--- never means no vendor sells it (vendors new on WoW Forever aren't in the list).
---@param itemID number|nil
---@return GoldwrightVendorStock|nil
function GW.VendorStock(itemID)
  if not itemID then return nil end
  local seen = GW.VendorSellsFor(itemID)
  local entry = GW.VENDOR_STOCK and GW.VENDOR_STOCK[itemID]
  local out = { price = seen, limited = false, vendors = {} }
  if entry then
    local price, list = entry:match("^(%d+):(.*)$")
    local anyUnlimited = false
    for n in (list or ""):gmatch("-?%d+") do
      local npc = tonumber(n)
      local v = GW.VENDOR_NPCS and GW.VENDOR_NPCS[math.abs(npc)]
      if v and reachable(v[3]) then
        out.vendors[#out.vendors + 1] = { name = v[1], map = v[2] }
        if npc > 0 then anyUnlimited = true end
      end
    end
    if #out.vendors > 0 then
      out.price = out.price or tonumber(price)
      out.limited = not seen and not anyUnlimited -- a price seen at a merchant is unlimited stock
    end
  end
  if not out.price then return nil end
  return out
end

--- Reads the open merchant's list and remembers the items it sells in unlimited supply for gold.
---@return number count items remembered
function GW.LearnMerchant()
  -- WoW Forever has the modern C_MerchantFrame.GetItemInfo (a table) and no GetMerchantItemInfo
  -- (goldwright-addon #54); other clients the old one.
  local modern = C_MerchantFrame and C_MerchantFrame.GetItemInfo
  if not (GetMerchantNumItems and (modern or GetMerchantItemInfo) and GetMerchantItemLink) then return 0 end
  local prices, count = learned(), 0
  for i = 1, GetMerchantNumItems() or 0 do
    -- price per stack, stack size and numAvailable (-1 = unlimited)
    local price, quantity, numAvailable, extended
    if modern then
      local info = modern(i)
      if info then
        price, quantity, numAvailable, extended = info.price, info.stackCount, info.numAvailable, info.hasExtendedCost
      end
    else
      local _
      _, _, price, quantity, numAvailable = GetMerchantItemInfo(i)
    end
    local link = GetMerchantItemLink(i)
    local id = link and tonumber(link:match("item:(%d+)"))
    -- items or currency asked on top of gold (Merchant's Favor): not a gold price
    local costItems = GetMerchantItemCostInfo and GetMerchantItemCostInfo(i) or 0
    if extended then costItems = math.max(costItems, 1) end
    if id and price and price > 0 and numAvailable == -1 and costItems == 0 then
      prices[id] = math.ceil(price / math.max(1, quantity or 1))
      count = count + 1
    end
  end
  return count
end

local ev = CreateFrame("Frame")
pcall(ev.RegisterEvent, ev, "MERCHANT_SHOW")
ev:SetScript("OnEvent", function()
  -- The list can still be loading on the first frame; read it a moment later too.
  GW.LearnMerchant()
  C_Timer.After(0.5, GW.LearnMerchant)
end)
