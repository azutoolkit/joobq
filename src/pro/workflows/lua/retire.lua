-- Deletes a finished workflow completely: history, snapshot, meta, every index entry (status, all, ready and
-- the search-attribute indexes). Does nothing (returns 0) while the workflow is open or unknown;
-- a status-less meta hash (a leftover, see below) is deleted.
-- ARGV: 1 id, 2 key prefix (Store#prefix), 3 optional expected status. Returns 1 when it deleted something.
local id, prefix = ARGV[1], ARGV[2]
local meta = prefix .. 'meta:' .. id
-- A meta hash without a status is not a run: an earlier version let a child that closed after its parent was
-- retired leave one behind (holding only `wake`). It can never be closed, so it is swept here.
if redis.call('HEXISTS', meta, 'status') == 0 then
  if redis.call('EXISTS', meta) == 1 then
    redis.call('DEL', meta)
    redis.call('ZREM', prefix .. 'ready', id)
    return 1
  end
  return 0
end
if redis.call('HGET', meta, 'closed') ~= '1' then return 0 end

local status = redis.call('HGET', meta, 'status')
-- ARGV 3: the status the caller saw when it decided whether to archive; a run that closed since was never exported.
if ARGV[3] and ARGV[3] ~= '' and ARGV[3] ~= status then return 0 end
if status then redis.call('ZREM', prefix .. 'idx:status:' .. status, id) end
redis.call('ZREM', prefix .. 'idx:all', id)
-- ARGV 4: the build pin index the run belonged to, if any (closing already removes it; this heals a missed one)
if ARGV[4] and ARGV[4] ~= '' then redis.call('SREM', ARGV[4], id) end
redis.call('ZREM', prefix .. 'ready', id)
redis.call('ZREM', prefix .. 'attr_dirty', id)

local attrs = prefix .. 'attr:' .. id
local old = redis.call('HGETALL', attrs)
for i = 1, #old, 2 do
  local name, encoded = old[i], old[i + 1]
  local at = string.find(encoded, '|', 1, true)
  local kind, raw = string.sub(encoded, 1, at - 1), string.sub(encoded, at + 1)
  if kind == 'keyword' then
    redis.call('ZREM', prefix .. 'idx:attr:' .. name .. ':s', raw .. '\0' .. id)
  else
    redis.call('ZREM', prefix .. 'idx:attr:' .. name .. ':n', id)
  end
end

redis.call('DEL', prefix .. 'attr_seq:' .. id, prefix .. 'hist:' .. id, meta, prefix .. 'snap:' .. id, attrs, prefix .. 'poison:' .. id,
  prefix .. 'lease:' .. id)
return 1
