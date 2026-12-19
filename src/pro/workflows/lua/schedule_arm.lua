-- Sets a schedule's next fire time and queues it (unless paused or finished), in one step.
-- KEYS: 1 the schedule's state hash, 2 the due zset. ARGV: 1 id, 2 next fire time ('' = none), 3 when it is due,
--   4 '1' when paused.
redis.call('HDEL', KEYS[1], 'completed')
if ARGV[2] ~= '' then
  redis.call('HSET', KEYS[1], 'next', ARGV[2])
  if ARGV[4] ~= '1' then redis.call('ZADD', KEYS[2], ARGV[3], ARGV[1]) end
else
  redis.call('HDEL', KEYS[1], 'next')
  redis.call('HSET', KEYS[1], 'completed', '1')
  redis.call('ZREM', KEYS[2], ARGV[1])
end
return 1
