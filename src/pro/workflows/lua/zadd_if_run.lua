-- Adds one member to a scheduling zset on behalf of a run, only while the run still exists.
-- KEYS: 1 the run's meta hash (its `status` field says the run is still there, as in append.lua), 2 the zset.
-- ARGV: 1 score, 2 member, 3 a ZADD option: 'NX' to add only when the member is absent, 'LT' to only ever bring it
-- forward (an absent member is added), '' for neither.
-- A run retired between the caller deciding to schedule it and this write gets nothing back into the zset.
-- Returns 1 when the zset was written to, 0 when the run is gone.
if redis.call('HEXISTS', KEYS[1], 'status') == 0 then return 0 end
if ARGV[3] == '' then
  redis.call('ZADD', KEYS[2], ARGV[1], ARGV[2])
else
  redis.call('ZADD', KEYS[2], ARGV[3], ARGV[1], ARGV[2])
end
return 1
