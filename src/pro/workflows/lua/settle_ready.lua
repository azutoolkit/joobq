-- KEYS: 1 ready zset, 2 meta hash. ARGV: workflow id, seq decided on, now, wake mark read before loading.
-- Drops the ready entry only if nothing was appended and nobody woke it since; otherwise re-wakes it.
-- A run whose meta hash is gone was retired after the caller loaded it: its entry is dropped, never re-added
-- (HGET seq would be nil, never equal to ARGV[2], and the re-wake would bring a deleted run back into the ready set).
if redis.call('HEXISTS', KEYS[2], 'status') == 0 then
  redis.call('ZREM', KEYS[1], ARGV[1])
  return 0
end
if redis.call('HGET', KEYS[2], 'seq') == ARGV[2] and (redis.call('HGET', KEYS[2], 'wake') or '0') == ARGV[4] then
  redis.call('ZREM', KEYS[1], ARGV[1])
else
  redis.call('ZADD', KEYS[1], ARGV[3], ARGV[1])
end
return 1
