--- Full scan (SCAN-1..5) and the Scan tab: C_AuctionHouse.ReplicateItems reads every listing at this
--- auction house, the result is stored per house in GoldwrightScans as market stats per item (not the
--- raw listings) and replaces the data pack's current prices for that house (Core.lua GW.ItemData).
local _, GW = ...
local L = GW.L

-- ReplicateItems on Forever, verified 2026-11-09 with the GoldwrightDev tool:
-- - the server answers in ~17-18 s with REPLICATE_ITEM_LIST_UPDATE, ~172,000 rows, 0-based;
-- - the item id is the 17th value of GetReplicateItemInfo;
-- - buyout is the listing's total (commodities come split into rows);
-- - one scan that returns data per ~15 min per account is allowed (rejected requests don't count);
-- - that's per account whichever add-on asks, and every add-on gets the answer (#51): Goldwright
--   counts other add-ons' scans in its 15 minutes and reads their listings too;
-- - a request the server refuses (too early) gets no answer at all: no error event (tested 2026-11-24),
--   so only TIMEOUT tells; "Internal auction error" also follows failed purchases, so it can't tell;
-- - REPLICATE_ITEM_LIST_UPDATE fires again and again for the same list as the game loads its items
--   (55,595 times in 20 s after a 278,008-row answer, measured 2026-11-24), and the list arrives
--   whole: its count never changed in those 20 s, and 10 saved scans matched the hourly API
--   snapshots within 4%.
-- Reading and pricing work for a fixed time each frame, then let the game draw (#53): a fast PC gets
-- more done per frame and a slow one less, but no frame is held up much longer than BUDGET_MS. Game
-- engines, browsers and TradeSkillMaster spread heavy work the same way.
local BUDGET_MS = 8 -- half a frame at 60 fps
-- A listing's link (the only thing that names its random suffix) is there only while the game holds the
-- item's details, and it holds a limited number of items at a time: reading 300,000 listings loads
-- thousands, each new one pushing out an old one, so an item's first listings miss their link again
-- every time it comes up (#111: 44% of suffix gear, some listings of every single item). Those listings
-- are read afterwards item by item: the game is asked for MAX_LOADING items at once, and an item's
-- listings are all read the moment it has loaded.
local MAX_LOADING = 100
local LINK_TRIES, LINK_RETRY = 3, 0.4 -- an item whose links don't come with its details is asked for again
local LINK_IDLE, LINK_MAX = 5, 45 -- seconds without any new link, and in all, before giving up
local ROWS_PER_CHECK = 50 -- listings read between looks at the clock
local ITEMS_PER_CHECK = 10 -- items priced between looks (an item with many prices takes longer)
-- No data after this many seconds: the server ignored the request. Answers take longer the bigger the
-- house, faster than its size grows: ~20 s at 200,000 rows, 44 s at 326,000 (US, 2026-11); EU houses
-- have up to ~60% more listings, so likely 80-100 s or more. At 60 s a player saw "didn't send data",
-- scanned again, and the second request lost the first one's answer every time (#71). Small houses
-- answer in seconds, so a long wait costs them nothing. An answer after it is still read (#51), and
-- each scan's answer time is kept and shown in /gw bug.
local TIMEOUT = 180
-- "Internal auction error" this soon after Goldwright's scan request, with no other request in
-- between, is the server rejecting the scan: no listings follow, so waiting is pointless (#75; a
-- player's report had the error 2.2 s after the request). The same error also follows a failed
-- purchase, hence "no other request in between".
local REJECT_WINDOW = 10
local KEEP_HISTORY = 10 -- recent scans kept and listed on the Scan tab (as many as fit above its note)
GW.SCAN_COOLDOWN = 15 * 60

-- Q2 (open): which auction houses are Blackwater. Until confirmed, the neutral towns count, found by
-- map ID so it works in every client language (zone names are translated). Classic map IDs: the dev
-- tool recorded Stormwind as 1453 on Forever (2026-11-12). The towns have no map of their own, and
-- their zones have no other auction house.
local NEUTRAL_MAPS = {
  [1434] = true, -- Stranglethorn Vale (Booty Bay)
  [1446] = true, -- Tanaris (Gadgetzan)
  [1452] = true, -- Winterspring (Everlook)
}
-- English names, for when the map can't be read.
local NEUTRAL_ZONES = { ["Booty Bay"] = true, ["Gadgetzan"] = true, ["Everlook"] = true }

local UI = GW.UI
local fs, setColor = UI.FontString, UI.SetColor
local GREY = UI.GREY

--- The scan in progress. Fields appear as the scan moves through its phases.
---@class ScanRun
---@field counted boolean? its request started the 15 minutes (#114)
---@field phase "waiting"|"reading"|"pricing" waiting for the server, reading rows, or pricing items
---@field started number GetTime() when the scan was requested
---@field requestedAt number server time of the request
---@field side string house the scan is for: "A", "H" or "N"
---@field by string? the add-on that asked, when it wasn't Goldwright (#51): Goldwright reads its listings
---@field unknownStart boolean? no request seen for this answer (a /reload in between): its wait is unknown
---@field dataAfter number? seconds from the request until the server sent data
---@field total number? number of rows the server sent
---@field dataAt number? server time the data arrived
---@field index number? next row to read
---@field first number? first row index (0 on Forever, 1 if the client is 1-based)
---@field last number? last row index
---@field agg table<number|string, table<number, number>>? itemID or suffix key ("id:bonus") -> unit price -> quantity; nil once saved
---@field itemCount number? distinct items seen so far
---@field skipped number? rows skipped (bid-only or no item id)
---@field keys (number|string)[]? item ids and suffix keys to price
---@field ki number? next index into keys
---@field out table<number|string, string>? itemID or suffix key -> packed stats string, as stored in GoldwrightScans
---@field gear table<number, boolean>? itemID -> can carry a random suffix
---@field suffixed table<number, boolean>? items with at least one listing read by suffix
---@field noLink table<number, boolean>? items with a listing whose link couldn't be read
---@field late table<number, table[]>? itemID -> its gear listings without a link { row, unit, count } (#111)
---@field lateRows number? how many those are
---@field lateAt number? GetTime() when the rest had been read
---@field linkAt number? GetTime() of the last link that came
---@field queue number[]? items to ask the game for; qi = the next one
---@field qi number?
---@field loading table<number, boolean>? items asked for and not read yet; loadingCount = how many
---@field loadingCount number?
---@field retrying number? items waiting LINK_RETRY before they are asked for again
---@field tries table<number, number>? how often an item was read with links still missing
---@field matched table<number, boolean>? items with a scanned suffix key the data pack also has
---@field suffixRows number? listings read by suffix
---@field suffixes table<number, boolean>? items whose every suffix the scan could tell apart (#9)
local run -- nil when idle
---@type { by: string, t: number }|nil the last full-scan request anyone sent: who, GetTime()
local lastRequest
--- A full-scan request went out since the last answer was taken: the next list is a new answer (#51).
local awaiting = false
--- An answer was taken since the UI loaded.
local taken = false
--- At an auctioneer, from the game's own AUCTION_HOUSE_SHOW / _CLOSED: add-ons that replace the game's
--- auction house window hide that window, but these still fire (#51).
local atAuctioneer = false

--- Whether the player is at an auctioneer, whichever window shows the auction house.
---@return boolean
local function atAuctionHouse()
  return atAuctioneer or (GW.AuctionHouseOpen and GW.AuctionHouseOpen()) or false -- after a /reload there
end
local view -- the Scan tab

--- The saved-variables table for scans, with its sub-tables created.
---@return table GoldwrightScans
local function db()
  GoldwrightScans = GoldwrightScans or {}
  GoldwrightScans.houses = GoldwrightScans.houses or {}
  GoldwrightScans.history = GoldwrightScans.history or {}
  return GoldwrightScans
end

---------------------------------------------------------------------------
-- shared helpers (tooltip, Sell, launcher)
---------------------------------------------------------------------------

--- Which house the open auction house is: Blackwater in neutral towns, else your faction's.
---@return string side "A", "H" or "N"
function GW.AuctionSide()
  local map = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
  if map and NEUTRAL_MAPS[map] then return "N" end
  local sub = GetSubZoneText and GetSubZoneText() or ""
  local zone = GetZoneText and GetZoneText() or ""
  if NEUTRAL_ZONES[sub] or NEUTRAL_ZONES[zone] then return "N" end
  return GW.House().side
end

--- Your saved scans for this region and ruleset, by house side.
---@return table<string, { at: number, total: number, items: table<number, string> }> scans e.g. { A = ..., N = ... }
function GW.HouseScans()
  local houses = GoldwrightScans and GoldwrightScans.houses
  if not houses then return {} end
  local h = GW.House()
  local out = {}
  for _, side in ipairs({ "A", "H", "N" }) do
    local s = houses[h.packKey .. ":" .. side]
    if s and s.items and s.at then out[side] = s end
  end
  return out
end

--- Account-wide: when a full scan last returned data (also counts scans by the GoldwrightDev tool).
---@return number serverTime 0 when there was none
function GW.LastScanDataAt()
  local a = GoldwrightScans and GoldwrightScans.lastDataAt or 0
  local b = type(GoldwrightDevAH) == "table" and GoldwrightDevAH.lastDataAt or 0
  return math.max(a, b)
end

--- When the next full scan is expected to be allowed: 15 minutes after the last one's listings came, or
--- after it was requested when none came. The server counts a scan from its request, also when the
--- auction house is closed before the listings come (seen 2026-12-12, #114).
---@return number serverTime 0 when no scan is known
function GW.NextScanAt()
  local last = math.max(GW.LastScanDataAt(), GoldwrightScans and GoldwrightScans.lastRequestAt or 0)
  return last > 0 and last + GW.SCAN_COOLDOWN or 0
end

--- Seconds until the next full scan is expected to be allowed.
---@return number seconds 0 when a scan can be requested now
function GW.ScanCooldownLeft() return math.max(0, GW.NextScanAt() - GetServerTime()) end

--- Starts the 15 minutes for a full scan that was just requested, by any add-on (#114). Not while they
--- are already running: the server ignores that request, and it doesn't start them over.
---@param by string the add-on that asked
---@return boolean counted
local function countRequest(by)
  if GW.ScanCooldownLeft() > 0 then return false end
  local d = db()
  d.lastRequestAt, d.lastRequestBy = GetServerTime(), by
  return true
end

--- The last full scan when it was counted but its listings never came, while its 15 minutes run.
---@return number|nil requestedAt server time
---@return string|nil by the add-on that asked
local function unfinishedScan()
  local d = GoldwrightScans
  local at = d and d.lastRequestAt
  if not at or at <= GW.LastScanDataAt() or GW.ScanCooldownLeft() == 0 then return nil end
  return at, d.lastRequestBy or "?"
end

--- Formats seconds as "m:ss".
---@param sec number seconds
---@return string text
function GW.ClockText(sec)
  sec = math.max(0, math.floor(sec + 0.5))
  return string.format("%d:%02d", math.floor(sec / 60), sec % 60)
end

--- Whether a full scan is in progress.
---@return boolean
function GW.ScanRunning() return run ~= nil end

--- When a house was last scanned, e.g. "14:03 (5 min ago)".
---@param side string|nil house ("A", "H", "N"); default your faction's
---@return string|nil text nil when that house has no saved scan
function GW.LastScanText(side)
  local s = GW.HouseScans()[side or (GW.house and GW.house.side) or "A"]
  if not s then return nil end
  return string.format("%s (%s)", date("%H:%M", s.at), GW.Age(s.at))
end

--- How long the server took to answer the recent scans, newest first, for the bug report:
--- "Alliance 18.2 s, Horde rejected, Blackwater 3.1 s" (rejected: the server refused it, #75).
---@return string|nil text nil when no recent scan has an answer time or was rejected
function GW.ScanAnswerTimes()
  local parts = {}
  for _, x in ipairs((GoldwrightScans and GoldwrightScans.history) or {}) do
    local house = (tostring(x.house or ""):match("([^·]+)$") or "?"):gsub("^%s+", "") -- saved text (#82)
    if x.rejected then
      parts[#parts + 1] = house .. " rejected"
    elseif x.wait then
      parts[#parts + 1] = string.format("%s %.1f s", house, x.wait)
    end
  end
  return #parts > 0 and table.concat(parts, ", ") or nil
end

local n = GW.Number

---------------------------------------------------------------------------
-- the scan
---------------------------------------------------------------------------
local render -- defined with the view

--- Whether this frame's share of work is used up (#53). debugprofilestop is a millisecond timer
--- shared by every add-on, and one may reset it (debugprofilestart): a reading below the slice's
--- start counts as used up, so a reset never keeps a frame waiting.
---@param started number debugprofilestop() when the slice began
---@return boolean
local function sliceUsed(started)
  local used = debugprofilestop() - started
  return used >= BUDGET_MS or used < 0
end

--- Adds a scan to the recent scans (newest first), keeping KEEP_HISTORY.
---@param entry table { at, total?, secs, house, by?, wait?, rejected? }
local function addHistory(entry)
  local d = db()
  table.insert(d.history, 1, entry)
  while #d.history > KEEP_HISTORY do
    table.remove(d.history)
  end
end

--- "EU · PvP · Horde": the house a scan was for, as recent scans name it. Saved as is, with the
--- dot; shown through GW.Glyphs for fonts without it (#82).
---@param side string "A", "H" or "N"
---@return string
local function houseName(side)
  local h = GW.House()
  return string.format("%s · %s · %s", h.region, h.ruleset, GW.HOUSE_NAMES[side]) -- saved text (#82)
end

--- Ends the running scan, records the outcome in GW.lastScan and redraws the tab.
---@param outcome string "saved", "empty", "timeout", "closed", "rejected" or "error"
---@param detail any extra information (the error message for "error")
local function finish(outcome, detail)
  local r = run
  if not r then return end
  run = nil
  if r.by and outcome ~= "saved" and outcome ~= "error" then
    -- another add-on's scan that brought nothing: nothing of Goldwright's failed (#51)
    GW.Log("scan by %s: %s", r.by, outcome)
    if render then render() end
    return
  end
  if not r.by then GW.ScanEnded(outcome) end
  GW.lastScan = {
    outcome = outcome,
    by = r.by,
    detail = detail,
    requestedAt = r.requestedAt,
    dataAt = r.dataAt,
    total = r.total,
    items = r.itemCount,
    secs = GetTime() - r.started,
    side = r.side,
  }
  if outcome == "rejected" then
    -- listed with the scans, so the player and the bug report see how often it happens (#75)
    addHistory({
      at = GetServerTime(),
      secs = math.floor(GetTime() - r.started + 0.5),
      house = houseName(r.side),
      rejected = true,
    })
  end
  GW.Log(
    "scan %s: %s rows, data after %s s, %s",
    outcome,
    tostring(r.total),
    r.dataAfter and string.format("%.1f", r.dataAfter) or "-",
    tostring(detail)
  )
  if render then render() end
end

--- Wraps a step so an error ends the scan with a message instead of a Lua error.
---@param fn function the step
---@return function wrapped
local function guarded(fn)
  return function()
    local ok, err = pcall(fn)
    if not ok then finish("error", tostring(err)) end
  end
end

--- Pricing phase: turns each item's price/quantity totals into market stats for BUDGET_MS a frame,
--- then saves the result for this house.
local priceStep
priceStep = guarded(function()
  local r = run
  if not (r and r.phase == "pricing") then return end
  local started = debugprofilestop()
  while r.keys[r.ki] do
    local id = r.keys[r.ki]
    local list = {}
    for price, qty in pairs(r.agg[id]) do
      list[#list + 1] = { price = price, qty = qty }
    end
    local s = GW.MarketStats(list, GW.RecentPrice(id, r.side))
    -- stored as "mv,minReal,units,baitPrice,baitUnits" in base 36 (searches store the same, #70)
    if s then r.out[id] = GW.PackStats(s) end
    r.ki = r.ki + 1
    if r.ki % ITEMS_PER_CHECK == 0 and sliceUsed(started) then break end
  end
  if r.ki <= #r.keys then
    if render then render() end
    C_Timer.After(0, priceStep)
    return
  end
  -- done: store, and let tooltips and the Sell panel use it right away (SCAN-3)
  local d = db()
  local h = GW.House()
  d.houses[h.packKey .. ":" .. r.side] = { at = r.dataAt, total = r.total, items = r.out, suffixes = r.suffixes }
  addHistory({
    at = r.dataAt,
    total = r.total,
    secs = math.floor(GetTime() - r.started + 0.5),
    house = houseName(r.side),
    by = r.by,
    -- seconds from the request until the server answered (for /gw bug)
    wait = not r.unknownStart and r.dataAfter and math.floor(r.dataAfter * 10 + 0.5) / 10 or nil,
  })
  r.agg = nil
  GW.ResetCache()
  finish("saved")
  GW.ApplyOptions() -- open panels redraw with the new prices
  if GW.RefreshGaps then GW.RefreshGaps() end -- an open Blackwater gaps window too (#35)
  if GW.WatchIfNew then GW.WatchIfNew() end -- watched shopping lists: anything below max now?
end)

local getInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local getLink -- C_AuctionHouse.GetReplicateItemLink, read when a scan's data arrives
local packItems -- the data pack's items, to check suffix keys against

--- Whether an item can carry a random suffix: weapons and armour (true when the client can't tell).
--- Remembered per item for the scan.
---@param r ScanRun
---@param itemID number
---@return boolean
local function mayHaveSuffix(r, itemID)
  local g = r.gear[itemID]
  if g == nil then
    local classID = getInstant and select(6, getInstant(itemID))
    g = classID == nil or classID == 2 or classID == 4
    r.gear[itemID] = g
  end
  return g
end

local suffixKey = GW.SuffixKey -- "id:bonus" from a listing's link (Core.lua, #9)

--- Adds one gear listing to its suffix's totals. Links without a bonus id add nothing.
---@param r ScanRun
---@param link string
---@param itemID number
---@param unit number copper per item
---@param count number
local function addSuffixListing(r, link, itemID, unit, count)
  local k = suffixKey(link, itemID)
  if not k then return end
  local agg = r.agg
  local sm = agg[k]
  if not sm then
    sm = {}
    agg[k] = sm
    -- The data pack keys this suffix the same way: proof the link's bonus ids are the ones
    -- the pack and tooltips use, not some other form.
    if packItems and packItems[k] then r.matched[itemID] = true end
  end
  sm[unit] = (sm[unit] or 0) + count
  r.suffixed[itemID] = true
  r.suffixRows = r.suffixRows + 1
end

--- Every listing is read: works out which items had all their suffixes told apart, and starts the
--- pricing phase.
---@param r ScanRun
local function startPricing(r)
  -- Items whose every listing had a readable link, with at least one suffix keyed like the data
  -- pack: the scan saw each of their suffixes, so a suffix it didn't see isn't listed (Core.lua
  -- GW.ItemData). Anything less and the item works as before #9.
  r.suffixes = {}
  local families = 0
  for id in pairs(r.suffixed) do
    if not r.noLink[id] and r.matched[id] then
      r.suffixes[id] = true
      families = families + 1
    end
  end
  GW.Log("scan: %d suffix listings in %d items, %d never told apart", r.suffixRows, families, r.lateRows)
  r.phase = "pricing"
  r.keys, r.ki, r.out = {}, 1, {}
  for id in pairs(r.agg) do
    r.keys[#r.keys + 1] = id
  end
  if render then render() end
  C_Timer.After(0, priceStep)
end

--- Prices the scan although some links never came: the items in `late` work as before #9, since their
--- suffixes can't all be told apart.
---@param r ScanRun
local function giveUpOnLinks(r)
  for id in pairs(r.late) do
    r.noLink[id] = true
  end
  startPricing(r)
end

--- Reads an item's listings again while the game holds its details. Those still without a link wait for
--- another try, LINK_TRIES times.
---@param r ScanRun
---@param id number
local function readLate(r, id)
  r.loadingCount = r.loadingCount - 1
  local left = {}
  for _, x in ipairs(r.late[id]) do
    local link = getLink(x[1])
    if link then
      addSuffixListing(r, link, id, x[2], x[3])
      r.lateRows = r.lateRows - 1
      r.linkAt = GetTime()
    else
      left[#left + 1] = x
    end
  end
  r.late[id] = #left > 0 and left or nil
  if #left == 0 then return end
  r.tries[id] = (r.tries[id] or 0) + 1
  if r.tries[id] < LINK_TRIES then
    r.retrying = r.retrying + 1
    C_Timer.After(LINK_RETRY, function()
      r.retrying = r.retrying - 1
      r.queue[#r.queue + 1] = id
    end)
  end
end

--- ITEM_DATA_LOAD_RESULT: the item's details came. Its listings are read at once, before the next items
--- can push it out again.
---@param itemID number
local function onItemLoaded(itemID)
  local r = run
  if r and r.phase == "reading" and r.loading[itemID] then
    r.loading[itemID] = nil
    readLate(r, itemID)
  end
end

--- Reads the listings whose link was missing, item by item (#111): keeps MAX_LOADING items asked for
--- until every link is there or no more come.
local lateStep
lateStep = guarded(function()
  local r = run
  if not (r and r.phase == "reading") then return end
  local started = debugprofilestop()
  while r.qi <= #r.queue and r.loadingCount < MAX_LOADING do
    local id = r.queue[r.qi]
    r.qi = r.qi + 1
    r.loading[id] = true
    r.loadingCount = r.loadingCount + 1
    if C_Item and C_Item.RequestLoadItemDataByID then
      C_Item.RequestLoadItemDataByID(id) -- an item the game still holds may answer right here
    else
      onItemLoaded(id)
    end
    if sliceUsed(started) then break end
  end
  local now = GetTime()
  local nothingLeft = r.qi > #r.queue and r.loadingCount == 0 and r.retrying == 0
  if nothingLeft or now - r.linkAt > LINK_IDLE or now - r.lateAt > LINK_MAX then
    GW.Log("scan: missing links read in %.1f s", now - r.lateAt)
    return giveUpOnLinks(r)
  end
  C_Timer.After(0.01, lateStep)
end)

--- Reading phase: adds up quantity per item and unit price for BUDGET_MS a frame, then starts the
--- pricing phase. Gear listings are also added up per suffix ("id:bonus"), read from each
--- listing's link: the item id alone can't tell "of the Bear" from "of the Eagle" (#9).
local readStep
readStep = guarded(function()
  local r = run
  if not (r and r.phase == "reading") then return end
  local started = debugprofilestop()
  local agg = r.agg
  local i = r.index
  while i <= r.last do
    local _, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, itemID = C_AuctionHouse.GetReplicateItemInfo(i)
    if type(itemID) == "number" and buyout and buyout > 0 and count and count > 0 then
      local unit = math.floor(buyout / count + 0.5)
      local m = agg[itemID]
      if not m then
        m = {}
        agg[itemID] = m
        r.itemCount = r.itemCount + 1
      end
      m[unit] = (m[unit] or 0) + count
      if getLink and mayHaveSuffix(r, itemID) then
        local link = getLink(i)
        if link then
          addSuffixListing(r, link, itemID, unit, count)
        else
          -- the game doesn't hold this item's details now (#111)
          local late = r.late[itemID]
          if not late then
            late = {}
            r.late[itemID] = late
            r.queue[#r.queue + 1] = itemID
          end
          late[#late + 1] = { i, unit, count }
          r.lateRows = r.lateRows + 1
        end
      end
    else
      r.skipped = r.skipped + 1 -- bid-only or no item id
    end
    i = i + 1
    if i % ROWS_PER_CHECK == 0 and sliceUsed(started) then break end
  end
  r.index = i
  if r.index <= r.last then
    if render then render() end
    C_Timer.After(0, readStep)
    return
  end
  if r.lateRows == 0 then return startPricing(r) end
  r.lateAt, r.linkAt = GetTime(), GetTime()
  GW.Log("scan: %d gear listings of %d items without a link yet", r.lateRows, #r.queue)
  C_Timer.After(0, lateStep)
end)

--- A scan Goldwright follows without having asked for it (#51).
---@param started number GetTime() of the request
---@param by string|nil the add-on that asked; nil for Goldwright
---@return ScanRun
local function followRun(started, by)
  return {
    phase = "waiting",
    started = started,
    requestedAt = GetServerTime() - math.floor(GetTime() - started + 0.5),
    side = GW.AuctionSide(),
    by = by,
  }
end

--- REPLICATE_ITEM_LIST_UPDATE: the server sent the listings; starts the reading phase.
local function onData()
  local r = run
  if r and r.phase ~= "waiting" then return end -- already reading this answer
  local total = C_AuctionHouse.GetNumReplicateItems() or 0
  -- for the bug report (#108), also when Goldwright had stopped waiting
  if r and not r.by or not r and awaiting and lastRequest and lastRequest.by == "Goldwright" then
    GW.ScanAnswered(total)
  end
  if not r then
    -- Nobody here was waiting: another add-on's scan, or Goldwright's after it stopped waiting (#51).
    -- The server counts it either way, and its listings are as good as ours. The event repeats for a
    -- list already taken, so a list is new only after a request, or, with none seen (a /reload in
    -- between), when the last data is older than the 15 minutes.
    local requested = awaiting
    local new = requested or (not taken and GetServerTime() - GW.LastScanDataAt() >= GW.SCAN_COOLDOWN)
    if total == 0 or not new then return end
    awaiting, taken = false, true
    if not atAuctionHouse() then
      -- closed before they came: the list may be emptied while it's read, so it isn't
      db().lastDataAt = GetServerTime()
      return
    end
    -- the request this answers, however long the server took: the last one, sent since the last answer
    local q = requested and lastRequest or nil
    local by = not q and L["Another add-on"] or q.by ~= "Goldwright" and q.by or nil
    r = followRun(q and q.t or GetTime(), by)
    r.unknownStart = not q
    run = r
  end
  awaiting, taken = false, true
  r.dataAfter = GetTime() - r.started
  if total == 0 then return finish("empty") end
  r.total = total
  r.dataAt = GetServerTime()
  db().lastDataAt = r.dataAt -- the cooldown counts from scans that returned data (SCAN-5)
  r.index = 0
  -- 0-based on Forever; tolerate 1-based
  if
    select(17, C_AuctionHouse.GetReplicateItemInfo(0)) == nil
    and select(17, C_AuctionHouse.GetReplicateItemInfo(total)) ~= nil
  then
    r.index = 1
  end
  r.first = r.index
  r.last = r.index + total - 1
  r.agg, r.itemCount, r.skipped = {}, 0, 0
  r.gear, r.suffixed, r.noLink, r.matched, r.suffixRows = {}, {}, {}, {}, 0
  r.late, r.lateRows, r.lateAt = {}, 0, nil
  r.queue, r.qi, r.loading, r.loadingCount = {}, 1, {}, 0
  r.tries, r.retrying = {}, 0
  getLink = C_AuctionHouse.GetReplicateItemLink
  packItems = GW.pack and GW.pack.items
  r.phase = "reading"
  if render then render() end
  C_Timer.After(0, readStep)
end

--- Requests a full scan (SCAN-1). Prints why when it can't start.
--- Not before the 15 minutes are up: the server ignores such a request, and the player would wait
--- TIMEOUT for nothing (#112). Only "/gw scan anyway" does, for testing.
---@param anyway boolean|nil request even though the 15 minutes aren't up
function GW.StartScan(anyway)
  if run then return GW.Print(L["A full scan is already running."]) end
  if not (GW.AuctionHouseOpen and GW.AuctionHouseOpen()) then return GW.Print(L["Open the auction house first."]) end
  if not (C_AuctionHouse and C_AuctionHouse.ReplicateItems) then
    return GW.Print(L["This client has no full-scan API."])
  end
  local left = GW.ScanCooldownLeft()
  if left > 0 and not anyway then
    return GW.Print(L["The next full scan is available in %s (15 minutes after your last one)."], GW.ClockText(left))
  end
  ---@type ScanRun
  local r = { phase = "waiting", started = GetTime(), requestedAt = GetServerTime(), side = GW.AuctionSide() }
  run = r
  GW.lastScan = nil
  r.counted = countRequest("Goldwright") -- before the request: its watcher (OnFullScanRequest) counts any other
  GW.TraceScan(GW.HOUSE_NAMES[r.side], function() C_AuctionHouse.ReplicateItems() end)
  lastRequest = { by = "Goldwright", t = GetTime() }
  awaiting = true
  GW.Log("scan requested (side %s, cooldown left %d s)", r.side, left)
  if render then render() end
  C_Timer.After(TIMEOUT, function()
    if run == r and r.phase == "waiting" then finish("timeout") end
  end)
end

--- Another add-on asked for a full scan (Diagnostics.lua watches the request, #51): it uses the
--- account's one per 15 minutes, so Goldwright follows it and reads the listings when they come.
---@param who string the caller, as GW.CallerOf names it
function GW.OnFullScanRequest(who)
  if who == "Goldwright" then return end -- StartScan follows its own
  local counted = countRequest(who)
  lastRequest = { by = who, t = GetTime() }
  awaiting = true
  if run or not atAuctionHouse() then return end
  local r = followRun(GetTime(), who)
  r.counted = counted
  run = r
  GW.Log("scan requested by %s", who)
  if render then render() end
  C_Timer.After(TIMEOUT, function()
    if run == r and r.phase == "waiting" then finish("timeout") end
  end)
end

--- AUCTION_HOUSE_SHOW_ERROR: ends the waiting scan when the error is the server rejecting it (#75):
--- "Internal auction error" within REJECT_WINDOW of the request, and the request is still the last one
--- anyone sent. A rejected scan doesn't count toward the 15 minutes; its listings are still read if they
--- come after all (#51). The same error can follow closing the auction house during a scan. That scan
--- does count (#114), and by then none is waiting here any more.
---@param code any the error code
local function onAuctionError(code)
  local r = run
  if not (r and r.phase == "waiting") then return end
  if GetTime() - r.started > REJECT_WINDOW then return end
  if not (GW.AuctionErrorName and GW.AuctionErrorName(code) == "DatabaseError") then return end
  local trail = GW.RequestTrail and GW.RequestTrail() or {}
  local newest = trail[#trail]
  if not (newest and newest.fn == "ReplicateItems" and newest.by == (r.by or "Goldwright")) then return end
  if r.counted then db().lastRequestAt = nil end
  finish("rejected")
end

local events = CreateFrame("Frame")
pcall(events.RegisterEvent, events, "REPLICATE_ITEM_LIST_UPDATE")
pcall(events.RegisterEvent, events, "AUCTION_HOUSE_SHOW_ERROR")
events:RegisterEvent("AUCTION_HOUSE_CLOSED")
pcall(events.RegisterEvent, events, "AUCTION_HOUSE_SHOW")
pcall(events.RegisterEvent, events, "ITEM_DATA_LOAD_RESULT")
events:SetScript("OnEvent", function(_, event, a1)
  if event == "ITEM_DATA_LOAD_RESULT" then
    -- fires for every item the game loads, so nothing is done for those the scan didn't ask for
    if run and run.loading and run.loading[a1] then guarded(function() onItemLoaded(a1) end)() end
  elseif event == "REPLICATE_ITEM_LIST_UPDATE" then
    guarded(onData)()
  elseif event == "AUCTION_HOUSE_SHOW_ERROR" then
    onAuctionError(a1)
  elseif event == "AUCTION_HOUSE_SHOW" then
    atAuctioneer = true
  elseif event == "AUCTION_HOUSE_CLOSED" then
    atAuctioneer = false
    if run and run.phase == "reading" and run.lateAt then
      giveUpOnLinks(run) -- only links were missing: saved with what it has (#111)
    elseif run then
      finish("closed")
    end
  end
end)

---------------------------------------------------------------------------
-- the Scan tab
---------------------------------------------------------------------------

--- What the tab shows for the running scan, the last outcome, or the idle state.
---@return string title
---@return string detail
---@return number progress 0..1 for the progress bar
---@return number[] color title colour {r, g, b}
--- How long the server took to answer the last scan of this house that has an answer time, in
--- seconds (#71), or nil.
---@param side string "A", "H" or "N"
---@return number|nil
local function lastWaitHere(side)
  local h = GW.House()
  local house = string.format("%s · %s · %s", h.region, h.ruleset, GW.HOUSE_NAMES[side]) -- saved text (#82)
  for _, x in ipairs((GoldwrightScans and GoldwrightScans.history) or {}) do
    if x.house == house and x.wait then return x.wait end
  end
  return nil
end

local function statusText()
  local h = GW.House()
  if run then
    if run.phase == "waiting" then
      -- how long it may take: this house's last answer when known, else that big houses take minutes
      local last = lastWaitHere(run.side)
      local parts = {
        last and string.format(
          L["%d s · the last scan here took %d s"],
          math.floor(GetTime() - run.started),
          math.ceil(last)
        ) or string.format(
          L["%d s · big auction houses can take up to 3 minutes"],
          math.floor(GetTime() - run.started)
        ),
        L["keep the auction house open"],
      }
      return run.by and string.format(L["%s asked for a full scan. Waiting for the server…"], run.by)
        or L["Waiting for the server…"],
        table.concat(parts, GW.SEP),
        0,
        GREY
    elseif run.phase == "reading" then
      local p = (run.index - run.first) / run.total
      return string.format(L["Reading %s listings… %d%%"], n(run.total), math.floor(p * 100)),
        L["Keep the auction house open"],
        p * 0.8,
        GREY
    else
      local p = (run.ki - 1) / math.max(1, #run.keys)
      return string.format(L["Working out prices for %s items… %d%%"], n(#run.keys), math.floor(p * 100)),
        L["Keep the auction house open"],
        0.8 + p * 0.2,
        GREY
    end
  end
  local last = GW.lastScan
  local at, by = unfinishedScan()
  if at and not (last and last.requestedAt >= at) then
    return L["The last full scan didn't finish"],
      string.format(
        L["%s started it at %s. The server still counts it: the next one is available at %s."],
        by,
        date("%H:%M", at),
        date("%H:%M", GW.NextScanAt())
      ),
      0,
      { 1, 1, 1 }
  end
  if last then
    if last.outcome == "saved" then
      return last.by and string.format(
        L["%s scanned %s listings at %s"],
        last.by,
        n(last.total),
        date("%H:%M", last.dataAt)
      ) or string.format(L["Scanned %s listings at %s"], n(last.total), date("%H:%M", last.dataAt)),
        string.format(
          L["Your prices are now current for %s · %s · %s."],
          h.region,
          h.ruleset,
          GW.HOUSE_NAMES[last.side]
        ),
        1,
        GW.SIGNAL_BLUE
    elseif last.outcome == "empty" or last.outcome == "timeout" then
      local next = GW.NextScanAt()
      return L["The server didn't send data"],
        next > GetServerTime() and string.format(
          L["Full scans are limited to one every 15 minutes per account. Try again at %s."],
          date("%H:%M", next)
        ) or L["Full scans are limited to one every 15 minutes per account. Try again in a few minutes."],
        0,
        GW.SIGNAL_ORANGE
    elseif last.outcome == "rejected" then
      return L["The auction house rejected the scan"],
        L["It answered with an internal error and sent no listings. This doesn't count toward the 15 minutes: try again in a minute."],
        0,
        GW.SIGNAL_ORANGE
    elseif last.outcome == "closed" then
      return L["The auction house closed before the scan finished"],
        string.format(
          L["Nothing was saved. The server still counts the scan: the next one is available at %s."],
          date("%H:%M", GW.NextScanAt())
        ),
        0,
        GW.SIGNAL_ORANGE
    else
      return L["The scan failed"], tostring(last.detail or ""), 0, GW.SIGNAL_ORANGE
    end
  end
  return L["Full scan"],
    L["Reads every listing at this auction house, about 170,000, in roughly 40 seconds. Tooltips and Sell then use prices current to the minute."],
    0,
    { 1, 1, 1 }
end

--- Redraws the Scan tab: status, progress bar, start button and recent scans.
render = function()
  if not (view and view:IsShown()) then return end
  local title, detail, progress, color = statusText()
  view.title:SetText(title)
  setColor(view.title, color)
  view.detail:SetText(detail)
  view.bar:SetValue(progress)
  view.bar:SetShown(run ~= nil or (GW.lastScan and GW.lastScan.outcome == "saved") or false)

  local left = GW.ScanCooldownLeft()
  if run then
    view.start:SetText(L["Scanning…"])
    view.start:Disable()
  elseif left > 0 then
    view.start:SetText(string.format(L["Next Scan in %s"], GW.ClockText(left)))
    view.start:Disable()
  else
    view.start:SetText(L["Start Full Scan"])
    view.start:Enable()
  end

  local hist = (GoldwrightScans and GoldwrightScans.history) or {}
  for i, line in ipairs(view.history) do
    local x = hist[i]
    line:SetText(
      x
          and x.rejected
          and string.format(
            L["%s  ·  rejected by the auction house  ·  %s"],
            date("%H:%M", x.at),
            GW.Glyphs(x.house or "")
          )
        or x and string.format(
          L["%s  ·  %s listings  ·  %d s  ·  %s"],
          date("%H:%M", x.at),
          n(x.total),
          x.secs or 0,
          GW.Glyphs(x.house or "")
        ) .. (x.by and ("  " .. GW.DOT .. "  " .. string.format(L["by %s"], x.by)) or "")
        or ""
    )
  end
  view.histHeader:SetShown(#hist > 0)
end

--- Redraws once a second while the tab is shown (countdown and waiting time). One loop at a time:
--- showing the tab again while the loop is still going (back within a second) doesn't start another.
local ticking = false
local function tick()
  if not (view and view:IsShown()) then
    ticking = false
    return
  end
  render()
  C_Timer.After(1, tick)
end

--- Creates the Scan tab's frames.
---@param parent table the panel's inset frame
local function build(parent)
  view = CreateFrame("Frame", nil, parent)
  view:SetAllPoints()

  view.title = fs(view, "GameFontNormalHuge", "LEFT")
  view.title:SetPoint("TOPLEFT", 40, -40)
  view.title:SetWidth(880)
  view.detail = fs(view, "GameFontHighlight", "LEFT")
  view.detail:SetPoint("TOPLEFT", 40, -76)
  view.detail:SetWidth(880)

  view.bar = CreateFrame("StatusBar", nil, view)
  view.bar:SetSize(600, 14)
  view.bar:SetPoint("TOPLEFT", 40, -112)
  view.bar:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
  view.bar:SetStatusBarColor(GW.GOLD[1], GW.GOLD[2], GW.GOLD[3])
  view.bar:SetMinMaxValues(0, 1)
  local bg = view.bar:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(1, 1, 1, 0.08)

  view.start = UI.NewButton(view)
  view.start:SetSize(240, 32)
  view.start:SetPoint("TOPLEFT", 40, -146)
  view.start:SetScript("OnClick", function() GW.StartScan() end)

  -- Controller (#74): Start full scan isn't under the Scan tab, so the D-pad's down from the tab
  -- went nowhere. Down from the tab goes to it, up from it back to the tab.
  local tab
  for _, b in ipairs(GW.panel and GW.panel.tabButtons or {}) do
    if b.key == "scan" then tab = b end
  end
  if tab and GW.Gamepad and GW.Gamepad.Jump then
    GW.Gamepad.Jump(tab, "DOWN", function() return view.start end)
    GW.Gamepad.Jump(view.start, "UP", function() return tab end)
  end

  view.histHeader = fs(view, "GameFontNormal", "LEFT")
  view.histHeader:SetPoint("TOPLEFT", 40, -210)
  view.histHeader:SetText(L["Recent scans"])
  view.history = {}
  for i = 1, KEEP_HISTORY do
    local l = fs(view, "GameFontHighlight", "LEFT")
    l:SetPoint("TOPLEFT", 40, -210 - i * 20)
    view.history[i] = l
  end
  local note = fs(view, "GameFontDisableSmall", "LEFT")
  note:SetPoint("BOTTOMLEFT", 40, 20)
  note:SetWidth(880)
  note:SetText(
    L["The server allows one full scan every 15 minutes per account. Results are kept per auction house and replace the data pack's current prices until the next data pack is newer."]
  )
end

--- The Scan tab, shown and hidden by the panel's tab bar (SellPanel.lua).
GW.ScanView = {}

--- Shows the tab, building it on first use.
---@param parent table the panel's inset frame
function GW.ScanView.Show(parent)
  if not view then build(parent) end
  view:Show()
  if ticking then
    render()
  else
    ticking = true
    tick()
  end
end

--- Hides the tab (a running scan keeps going).
function GW.ScanView.Hide()
  if view then view:Hide() end
end

--- For tests and /dump: the running scan and the tab's frame.
---@return ScanRun|nil run
---@return table|nil view
function GW.ScanView.Debug() return run, view end
