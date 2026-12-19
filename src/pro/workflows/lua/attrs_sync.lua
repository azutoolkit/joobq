-- Makes the search-attribute indexes of one workflow match exactly the given set (idempotent).
-- KEYS: 1 the workflow's attribute hash (name -> "type|value").
-- KEYS: 2 the history position the indexes reflect.
-- KEYS: 3 the workflow's meta hash (its `status` field is what says the run is still there).
-- ARGV: 1 index key prefix, 2 workflow id, 3 JSON array of {n = name, t = type, v = value as text},
--   4 the history position the set was read at ('' = unconditional). A set older than the recorded position is
--   refused (returns -1). A positioned set for a run that no longer exists (retired after the caller read it) is
--   refused too (returns -2), so a late sync cannot bring a deleted run's attribute record or index entries back.
-- Numeric kinds (int, float, bool, time) live in a zset per attribute scored by value; keywords live in a
-- zset per attribute whose members are "value\0id" (score 0), so exact and prefix lookups are lex ranges.
local prefix, id = ARGV[1], ARGV[2]
local desired = cjson.decode(ARGV[3])
if ARGV[4] ~= '' then
  if redis.call('HEXISTS', KEYS[3], 'status') == 0 then return -2 end
  local seen = tonumber(redis.call('GET', KEYS[2]) or '-1')
  if tonumber(ARGV[4]) < seen then return -1 end
  redis.call('SET', KEYS[2], ARGV[4])
else
  redis.call('DEL', KEYS[2])
end

local function index_key(name, kind)
  if kind == 'keyword' then return prefix .. name .. ':s' end
  return prefix .. name .. ':n'
end

local function split(encoded)
  local at = string.find(encoded, '|', 1, true)
  return string.sub(encoded, 1, at - 1), string.sub(encoded, at + 1)
end

local want = {}
for _, d in ipairs(desired) do want[d.n] = d.t .. '|' .. d.v end

local old = redis.call('HGETALL', KEYS[1])
for i = 1, #old, 2 do
  local name, encoded = old[i], old[i + 1]
  if want[name] ~= encoded then
    local kind, raw = split(encoded)
    if kind == 'keyword' then
      redis.call('ZREM', index_key(name, kind), raw .. '\0' .. id)
    else
      redis.call('ZREM', index_key(name, kind), id)
    end
    if want[name] == nil then redis.call('HDEL', KEYS[1], name) end
  end
end

for _, d in ipairs(desired) do
  local encoded = d.t .. '|' .. d.v
  if redis.call('HGET', KEYS[1], d.n) ~= encoded then
    redis.call('HSET', KEYS[1], d.n, encoded)
    if d.t == 'keyword' then
      redis.call('ZADD', index_key(d.n, d.t), 0, d.v .. '\0' .. id)
    elseif d.t == 'bool' then
      redis.call('ZADD', index_key(d.n, d.t), d.v == 'true' and 1 or 0, id)
    else
      -- the value is passed on as text: a Lua number would lose digits past 14
      redis.call('ZADD', index_key(d.n, d.t), d.v, id)
    end
  end
end
return #desired
