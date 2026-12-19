-- Creates a schedule in one step: the configuration, the listing entry, a fresh state hash and its first fire time.
-- KEYS: 1 the config hash, 2 the listing zset, 3 the due zset, 4 the schedule's state hash.
-- ARGV: 1 id, 2 config JSON, 3 created_at, 4 most schedules allowed, 5 first fire time ('' = none), 6 when it is due,
--   7 '1' when paused.
-- Returns 1 when created, 0 when the id is taken, -1 when there are too many schedules.
local id = ARGV[1]
if redis.call('ZCARD', KEYS[2]) >= tonumber(ARGV[4]) then return -1 end
if redis.call('HSETNX', KEYS[1], id, ARGV[2]) == 0 then return 0 end
redis.call('ZADD', KEYS[2], ARGV[3], id)
redis.call('DEL', KEYS[4])
if ARGV[5] ~= '' then
  redis.call('HSET', KEYS[4], 'next', ARGV[5])
  if ARGV[7] ~= '1' then redis.call('ZADD', KEYS[3], ARGV[6], id) end
else
  redis.call('HSET', KEYS[4], 'completed', '1')
  redis.call('ZREM', KEYS[3], id)
end
return 1
