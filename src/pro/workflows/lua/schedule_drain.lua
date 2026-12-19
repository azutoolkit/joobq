-- Records that the buffered fire time ARGV[2] of schedule ARGV[1] has been started as workflow ARGV[3] (once).
-- KEYS: 1 the schedule's state hash, 2 the buffered zset. ARGV[4]: now (ms). Returns 1 when it applied.
local st, id = KEYS[1], ARGV[1]
if redis.call('HGET', st, 'buffered') ~= ARGV[2] then return 0 end
redis.call('HDEL', st, 'buffered')
redis.call('ZREM', KEYS[2], id)
redis.call('HINCRBY', st, 'fired', 1)
redis.call('HSET', st, 'last_workflow_id', ARGV[3], 'running_id', ARGV[3], 'last_started_at', ARGV[4],
  'last_nominal', ARGV[2], 'last_outcome', 'started')
return 1
