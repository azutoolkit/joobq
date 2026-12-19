-- Lists workflows matching a filter on search attributes, newest first.
-- ARGV[1]: JSON {attr_prefix, wf_prefix, status, workflow, conds, cap, offset, limit}; each cond is
-- {n = name, t = type, op = eq|range|prefix, v = value as text, min, max}. The first condition drives the
-- scan (an index range, at most cap + 1 entries); the rest are checked against each candidate's attributes.
-- Returns {ids, matched, truncated}: "matched" counts matches among the candidates scanned, and truncated
-- is 1 when the scan stopped at the cap (there may be more).
local a = cjson.decode(ARGV[1])
local cap = a.cap
local conds = a.conds or {}

-- the caller sends JSON null for what is not set
for _, field in ipairs({'status', 'workflow'}) do
  if a[field] == cjson.null then a[field] = nil end
end
for _, cond in ipairs(conds) do
  for _, field in ipairs({'min', 'max', 'v'}) do
    if cond[field] == cjson.null then cond[field] = nil end
  end
end

local function split(encoded)
  local at = string.find(encoded, '|', 1, true)
  return string.sub(encoded, 1, at - 1), string.sub(encoded, at + 1)
end

local function number_of(kind, raw)
  if kind == 'bool' then return raw == 'true' and 1 or 0 end
  return tonumber(raw)
end

local function holds(cond, encoded)
  if not encoded then return false end
  local kind, raw = split(encoded)
  if cond.t == 'keyword' then
    if cond.op == 'eq' then return raw == cond.v end
    return string.sub(raw, 1, #cond.v) == cond.v
  end
  local n = number_of(kind, raw)
  if cond.op == 'eq' then return n == tonumber(cond.v) end
  if cond.min and n < tonumber(cond.min) then return false end
  if cond.max and n > tonumber(cond.max) then return false end
  return true
end

local status_key = a.status and (a.wf_prefix .. 'idx:status:' .. a.status) or nil
local all_key = a.wf_prefix .. 'idx:all'
local ids = {}
local truncated = 0

local driver = conds[1]
if driver then
  local key = a.attr_prefix .. driver.n .. (driver.t == 'keyword' and ':s' or ':n')
  if driver.t == 'keyword' then
    local lo, hi
    if driver.op == 'eq' then
      lo, hi = '[' .. driver.v .. '\0', '[' .. driver.v .. '\0\255'
    else
      lo, hi = '[' .. driver.v, '[' .. driver.v .. '\255'
    end
    for _, member in ipairs(redis.call('ZRANGEBYLEX', key, lo, hi, 'LIMIT', 0, cap + 1)) do
      local at = string.find(member, '\0', 1, true)
      ids[#ids + 1] = string.sub(member, at + 1)
    end
  else
    local lo, hi = '-inf', '+inf'
    if driver.op == 'eq' then
      lo, hi = driver.v, driver.v
    else
      lo, hi = driver.min or lo, driver.max or hi
    end
    ids = redis.call('ZRANGEBYSCORE', key, lo, hi, 'LIMIT', 0, cap + 1)
  end
else
  ids = redis.call('ZREVRANGE', status_key or all_key, 0, cap)
end
if #ids > cap then
  truncated = 1
  ids[#ids] = nil
end

local matched = {}
for _, id in ipairs(ids) do
  local ok = true
  if driver and status_key and not redis.call('ZSCORE', status_key, id) then ok = false end
  if ok and a.workflow and redis.call('HGET', a.wf_prefix .. 'meta:' .. id, 'name') ~= a.workflow then ok = false end
  if ok and #conds > 1 then
    local attrs_key = a.wf_prefix .. 'attr:' .. id
    for i = 2, #conds do
      if not holds(conds[i], redis.call('HGET', attrs_key, conds[i].n)) then ok = false; break end
    end
  end
  if ok then
    local started = redis.call('ZSCORE', all_key, id)
    if started then matched[#matched + 1] = {id = id, at = tonumber(started)} end
  end
end

table.sort(matched, function(x, y)
  if x.at ~= y.at then return x.at > y.at end
  return x.id > y.id
end)

local page = {}
for i = a.offset + 1, math.min(#matched, a.offset + a.limit) do page[#page + 1] = matched[i].id end
return {page, #matched, truncated}
