-- KEYS: 1 lease key. ARGV: ttl ms, owner token.
-- Takes the lease if it is free; returns 1 on success, else 0. The lease only avoids
-- duplicate work: correctness comes from the sequence check on every append.
if redis.call('SET', KEYS[1], ARGV[2], 'NX', 'PX', ARGV[1]) then return 1 end
return 0
