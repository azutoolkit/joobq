-- Stores a value under a key of a run (its snapshot) only while the run still exists.
-- KEYS: 1 the run's meta hash, 2 the key to set. ARGV: 1 the value. Returns 1 when written, 0 when the run is gone.
if redis.call('HEXISTS', KEYS[1], 'status') == 0 then return 0 end
redis.call('SET', KEYS[2], ARGV[1])
return 1
