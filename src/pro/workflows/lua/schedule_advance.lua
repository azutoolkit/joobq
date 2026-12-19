-- Moves a schedule past one fire time, once: it succeeds only for the process that finds the schedule still
-- waiting at that fire time, so however many schedulers race, each fire time is accounted for exactly once.
-- KEYS: 1 the schedule's state hash, 2 the due zset, 3 the buffered zset.
-- ARGV: 1 schedule id, 2 the fire time the caller handled, 3 JSON of text values:
--   next/due (the following fire time and when it is due; none = the schedule is finished),
--   fired/skipped/missed (counter increments), last_nominal, started_at, workflow_id, outcome, buffer (a fire
--   time to hold for later).
-- Returns 1 when applied, 0 when another process already moved the schedule on.
local st, id = KEYS[1], ARGV[1]
if redis.call('HGET', st, 'next') ~= ARGV[2] then return 0 end
local o = cjson.decode(ARGV[3])

if o.next then
  redis.call('HSET', st, 'next', o.next)
  redis.call('ZADD', KEYS[2], o.due, id)
else
  redis.call('HDEL', st, 'next')
  redis.call('ZREM', KEYS[2], id)
  redis.call('HSET', st, 'completed', '1')
end
if o.fired then redis.call('HINCRBY', st, 'fired', o.fired) end
if o.skipped then redis.call('HINCRBY', st, 'skipped', o.skipped) end
if o.missed then redis.call('HINCRBY', st, 'missed', o.missed) end
if o.last_nominal then redis.call('HSET', st, 'last_nominal', o.last_nominal) end
if o.started_at then redis.call('HSET', st, 'last_started_at', o.started_at) end
if o.workflow_id then redis.call('HSET', st, 'last_workflow_id', o.workflow_id, 'running_id', o.workflow_id) end
if o.outcome then redis.call('HSET', st, 'last_outcome', o.outcome) end
if o.buffer then
  redis.call('HSET', st, 'buffered', o.buffer)
  redis.call('ZADD', KEYS[3], o.buffer, id)
end
return 1
