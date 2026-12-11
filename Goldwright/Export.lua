--- One item's prices as text to copy into a spreadsheet or another tool (goldwright-addon #98): the
--- Market window's Export button. CSV or JSON, the same numbers the Market window shows, for one
--- item at one auction house: the last 30 days, the hour-of-day profile in the player's own time and
--- the current prices. One item at a time on purpose: there is no export of every item.
---
--- Prices are whole copper. Days and hours without data are left empty (CSV) or null (JSON), never 0.
--- Column names and JSON keys are the same in every game language.
local _, GW = ...

local DAY = 86400

--- A CSV field: quoted when it holds a comma, a quote or a line break.
---@param v any
---@return string
local function csvField(v)
  if v == nil then return "" end
  local s = tostring(v)
  if s:find('[,"\r\n]') then s = '"' .. s:gsub('"', '""') .. '"' end
  return s
end

--- A CSV line.
---@param ... any
---@return string
local function csvLine(...)
  local out = {}
  for i = 1, select("#", ...) do
    out[i] = csvField((select(i, ...)))
  end
  return table.concat(out, ",")
end

--- A JSON value: strings escaped, numbers as whole numbers when whole, nil as null.
---@param v any
---@return string
local function json(v)
  local t = type(v)
  if v == nil then return "null" end
  if t == "number" then
    if v == math.floor(v) then return string.format("%d", v) end
    return string.format("%.2f", v)
  end
  if t == "boolean" then return tostring(v) end
  local s = tostring(v):gsub('[%c"\\]', function(c)
    local named = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
    return named[c] or string.format("\\u%04x", c:byte())
  end)
  return '"' .. s .. '"'
end

--- A JSON object from ordered key / value pairs, on one line.
---@param pairsList table { key1, value1, key2, value2, ... } (values already JSON text)
---@return string
local function object(pairsList)
  local parts = {}
  for i = 1, #pairsList, 2 do
    parts[#parts + 1] = json(pairsList[i]) .. ":" .. pairsList[i + 1]
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

--- A date as "2026-12-06" (UTC, as the charts label days: the data pack's days start at midnight UTC).
---@param t number|nil server time
---@return string|nil
local function day(t)
  if not t then return nil end
  local d = date("!*t", t)
  return string.format("%04d-%02d-%02d", d.year, d.month, d.day)
end

--- A time as "2026-12-06 14:05" in the player's own time.
---@param t number|nil server time
---@return string|nil
local function stamp(t) return t and date("%Y-%m-%d %H:%M", t) or nil end

--- A sales or listed count from the pack: whole units.
---@param v number|nil
---@return number|nil
local function units(v) return v and math.floor(v + 0.5) or nil end

--- The rows of one item's export: what both formats are written from.
---@param key number|string item key (an item id, or "id:bonus" for a gear variant)
---@param side string house ("A", "H", "N")
---@return table rows { days = { {date, price, proven, est, listed} }, hours = { {hour, price, listed} }, now = GoldwrightItemSide|nil }
local function rows(key, side)
  local out = { days = {}, hours = {} }
  local prices, from = GW.History(key, side)
  local daily, dfrom = GW.Daily(key, side)
  from = from or dfrom
  if from then
    local pack = GW.Pack and GW.Pack()
    local last = pack and pack.snapshotAt
    for i = 1, 30 do
      local t = from + (i - 1) * DAY
      if last and t > last then break end
      local r = {
        date = day(t),
        price = prices and prices[i],
        proven = daily and units(daily.proven[i]),
        est = daily and units(daily.est[i]),
        listed = daily and units(daily.listed[i]),
      }
      if r.price or r.proven or r.est or r.listed then out.days[#out.days + 1] = r end
    end
  end
  local profile = GW.Hours(key, side)
  if profile then
    local u, p = GW.LocalHours(profile, GW.UTCOffsetHours())
    for h = 0, 23 do
      if p[h + 1] or u[h + 1] then
        out.hours[#out.hours + 1] = { hour = h, price = p[h + 1], listed = units(u[h + 1]) }
      end
    end
  end
  local d = GW.ItemData and GW.ItemData(key)
  out.now = d and d[side] or nil
  return out
end

--- Where the current prices came from, in words that stay the same in every language.
local SOURCES = { server = "Goldwright Data", scan = "your full scan", search = "your search" }

--- One item's prices as CSV or JSON text.
---@param key number|string item key
---@param side string house ("A", "H", "N")
---@param name string|nil the item's name
---@param format "csv"|"json"
---@return string text
---@return number days days with data in it
function GW.ExportItem(key, side, name, format)
  local r = rows(key, side)
  local house = GW.HOUSE_NAMES[side] or side
  local now = r.now or {}
  local itemID = tonumber(tostring(key):match("^%d+"))
  local variant = tostring(key):match("^%d+:(.+)$")
  local source = now.source and (SOURCES[now.source] or now.source) or nil
  if format == "json" then
    local days, hours = {}, {}
    for i, d in ipairs(r.days) do
      days[i] = object({
        "date",
        json(d.date),
        "price",
        json(d.price),
        "soldProven",
        json(d.proven),
        "soldEstimated",
        json(d.est),
        "listedAvg",
        json(d.listed),
      })
    end
    for i, h in ipairs(r.hours) do
      hours[i] = object({ "hour", json(h.hour), "price", json(h.price), "listedAvg", json(h.listed) })
    end
    local text = "{\n"
      .. '  "item": '
      .. json(name)
      .. ',\n  "itemID": '
      .. json(itemID)
      .. ',\n  "variant": '
      .. json(variant)
      .. ',\n  "house": '
      .. json(house)
      .. ',\n  "prices": "copper",\n  "now": '
      .. object({
        "min",
        json(now.min),
        "avg7",
        json(now.avg7),
        "avg30",
        json(now.avg30),
        "listed",
        json(now.units),
        "source",
        json(source),
        "at",
        json(stamp(now.at)),
      })
      .. ',\n  "days": ['
      .. (#days > 0 and "\n    " .. table.concat(days, ",\n    ") .. "\n  " or "")
      .. '],\n  "hoursYourTime": ['
      .. (#hours > 0 and "\n    " .. table.concat(hours, ",\n    ") .. "\n  " or "")
      .. "]\n}"
    return text, #r.days
  end
  local lines = {
    csvLine("item", "item id", "variant", "house", "prices"),
    csvLine(name, itemID, variant, house, "copper"),
    "",
    csvLine("now: min price", "avg 7 days", "avg 30 days", "listed", "source", "at"),
    csvLine(now.min, now.avg7, now.avg30, now.units, source, stamp(now.at)),
    "",
    csvLine("date (UTC)", "price", "sold (proven)", "sold (estimated)", "listed (avg)"),
  }
  for _, d in ipairs(r.days) do
    lines[#lines + 1] = csvLine(d.date, d.price, d.proven, d.est, d.listed)
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = csvLine("hour (your time)", "price", "listed (avg)")
  for _, h in ipairs(r.hours) do
    lines[#lines + 1] = csvLine(h.hour, h.price, h.listed)
  end
  return table.concat(lines, "\n"), #r.days
end
