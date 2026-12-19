-- Leases up to ARGV[2] members of KEYS[1] whose score is due by ARGV[1].
-- They are re-scored ARGV[3] ms ahead instead of removed, so a crash before the
-- member is handled makes it due again (at-least-once, never lost).
local due = redis.call('ZRANGEBYSCORE', KEYS[1], '-inf', ARGV[1], 'LIMIT', 0, ARGV[2])
for _, member in ipairs(due) do
  redis.call('ZADD', KEYS[1], tonumber(ARGV[1]) + tonumber(ARGV[3]), member)
end
return due
