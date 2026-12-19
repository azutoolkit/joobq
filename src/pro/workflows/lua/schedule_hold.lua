-- Holds a fire time for later (the first hold keeps its place), in one step.
-- KEYS: 1 the schedule's state hash, 2 the buffered zset. ARGV: 1 id, 2 the fire time. Returns 1 when it was held.
if redis.call('HSETNX', KEYS[1], 'buffered', ARGV[2]) == 1 then
  redis.call('ZADD', KEYS[2], ARGV[2], ARGV[1])
  return 1
end
return 0
