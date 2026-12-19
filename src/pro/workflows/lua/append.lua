-- Atomically appends events to a workflow history and applies their side effects.
-- KEYS: 1 history list, 2 meta hash, 3 ready zset, 4 timers zset, 5 deadlines zset, 6 all-workflows zset
-- ARGV[1]: JSON command (see Store::Command). Events are opaque strings and are never re-encoded.
-- expected_seq -1 appends blindly (the caller does not depend on the current state); a missing
-- status keeps the current one. A history position is the event's sequence number. With `announce`, every
-- appended event and a status change are also written to the event stream and channel (see below).
-- Returns {code, seq}: ok | exists | missing | closed | seq_conflict | capped.
local a = cjson.decode(ARGV[1])
local meta = KEYS[2]

local seq = tonumber(redis.call('HGET', meta, 'seq') or '0')
local status = redis.call('HGET', meta, 'status')

if a.init then
  if status then return {'exists', seq} end
elseif not status then
  return {'missing', 0}
elseif redis.call('HGET', meta, 'closed') == '1' then
  return {'closed', seq}
end

if a.expected_seq >= 0 and seq ~= a.expected_seq then return {'seq_conflict', seq} end
-- max_history_events: a write that would pass the cap is refused, unless it starts or closes the run
if a.max_seq and not a.init and not a.closed and seq + #a.events > a.max_seq then return {'capped', seq} end

-- Lua isolation does not imply rollback. Check every authoritative key's type
-- before the first write so a malformed dispatch/index cannot half-commit history.
-- This guards WRONGTYPE, not arbitrary OOM/ACL errors: durability still requires
-- operational controls and reconciliation (see design/production-v1-audit.md).
local expected = {}
local function require_type(key, want)
  if expected[key] and expected[key] ~= want then
    error('conflicting workflow key types: ' .. key)
  end
  expected[key] = want
  local actual = redis.call('TYPE', key).ok
  if actual ~= 'none' and actual ~= want then
    error('invalid workflow key type: ' .. key .. ' (expected ' .. want .. ')')
  end
end
require_type(KEYS[1], 'list')
require_type(meta, 'hash')
for i = 3, 6 do require_type(KEYS[i], 'zset') end
local target_status = a.status or status or 'running'
if status ~= target_status then
  if status then require_type(a.status_index .. status, 'zset') end
  require_type(a.status_index .. target_status, 'zset')
end
for _, d in ipairs(a.dispatch) do require_type(d.list, 'list') end
if a.pinned_from then require_type(a.pinned_from, 'set') end
if a.stats then require_type(a.stats, 'hash') end
if a.pinned_to then
  require_type(a.pinned_to, 'set')
  if a.pinned_known then require_type(a.pinned_known, 'set') end
end
if a.closed then
  local parent = redis.call('HGET', meta, 'parent_id')
  if parent then
    local parent_meta = string.sub(meta, 1, #meta - #a.id) .. parent
    require_type(parent_meta, 'hash')
    local wake = redis.call('HGET', parent_meta, 'wake')
    -- Keep well below Int64 overflow and Lua's precision boundary.
    if wake and (not string.match(wake, '^%d+$') or #wake > 15) then
      error('invalid parent wake counter: ' .. parent_meta)
    end
  end
end

for _, event in ipairs(a.events) do redis.call('RPUSH', KEYS[1], event) end
local new_seq = seq + #a.events
local new_status = a.status or status or 'running'
redis.call('HSET', meta, 'seq', new_seq, 'status', new_status)

if a.init then
  redis.call('HSET', meta, 'name', a.name, 'def_hash', a.def_hash, 'started_at', a.now)
  if a.parent_id then redis.call('HSET', meta, 'parent_id', a.parent_id) end
  redis.call('ZADD', KEYS[6], a.now, a.id)
end
if a.closed then redis.call('HSET', meta, 'closed', '1', 'closed_at', a.now) end

if status ~= new_status then
  if status then redis.call('ZREM', a.status_index .. status, a.id) end
  redis.call('ZADD', a.status_index .. new_status, a.now, a.id)
end

-- Tell live observers (the console) what was just appended, in the same step as the append: an event is
-- announced if and only if it is in the history, and in history order. Each entry is one JoobQ event ({v,id,ts,type,data};
-- the id is the stream's) on the capped stream for replay and on the channel for the live feed.
if a.announce then
  -- Best effort: observers must never be able to fail or half-apply a write (a stream key of the wrong type,
  -- say), so errors here are dropped and the append stands.
  local function announce(kind, data)
    local ok, id = pcall(redis.call, 'XADD', a.stream, 'MAXLEN', '~', a.stream_max, '*', 'ts', a.now, 'type', kind, 'data', data)
    if ok then
      pcall(redis.call, 'PUBLISH', a.live, '{"v":1,"id":"' .. id .. '","ts":' .. a.now .. ',"type":"' .. kind .. '","data":' .. data .. '}')
    end
  end
  local who = string.gsub(cjson.encode(a.id), '\\/', '/') -- cjson escapes '/', the event encoder does not
  local slims = a.announced or {}
  for i, event in ipairs(a.events) do
    -- an event is stored without its position when the caller could not know it (a blind append)
    -- an oversized event is announced in the slimmer form the caller prepared
    local slim = slims[i]
    if slim == nil or slim == '' then slim = event end
    local positioned = string.gsub(slim, '^{"seq":%-?%d+', '{"seq":' .. (seq + i), 1)
    announce('history.appended', '{"workflow_id":' .. who .. ',"event":' .. positioned .. '}')
  end
  if status ~= new_status then
    announce('workflow.updated', '{"id":' .. who .. ',"status":"' .. new_status .. '","seq":' .. new_seq .. '}')
  end
end

for _, d in ipairs(a.dispatch) do
  redis.call('RPUSH', d.list, d.payload)
  -- a remote task queue's workers wait on this channel (a JSON null arrives as cjson.null, which is truthy)
  if d.notify and d.notify ~= cjson.null then redis.call('PUBLISH', d.notify, d.queue) end
end
for _, t in ipairs(a.timers) do redis.call('ZADD', KEYS[4], t.at, t.member) end
for _, d in ipairs(a.deadlines) do redis.call('ZADD', KEYS[5], d.at, d.member) end
for _, m in ipairs(a.drop_deadlines) do redis.call('ZREM', KEYS[5], m) end
-- the build pin index: the set of open runs pinned to a build set (the run leaves one and joins another)
if a.pinned_from then redis.call('SREM', a.pinned_from, a.id) end
if a.pinned_to then
  redis.call('SADD', a.pinned_to, a.id)
  if a.pinned_known then redis.call('SADD', a.pinned_known, a.pinned_set) end
end

if a.closed then
  -- Left in the ready set for one last pass, so a workflow that ends by any route still stops the
  -- children it leaves behind (the pass drops the entry once it has).
  redis.call('ZADD', KEYS[3], a.now, a.id)
  -- A finished child must tell its parent, whoever closed it.
  local parent = redis.call('HGET', meta, 'parent_id')
  if parent then
    -- the parent's meta key is this one with the id swapped
    local parent_meta = string.sub(meta, 1, #meta - #a.id) .. parent
    -- a parent that was retired meanwhile is not told: HINCRBY would leave a meta hash with only `wake` behind
    -- (no status), which no retirement ever removes, and the ready entry would bring the id back
    if redis.call('HEXISTS', parent_meta, 'status') == 1 then
      redis.call('ZADD', KEYS[3], a.now, parent)
      redis.call('HINCRBY', parent_meta, 'wake', 1)
    end
  end
elseif a.wake then
  redis.call('ZADD', KEYS[3], a.now, a.id)
end
-- counted only by the write that lands: a run that was closed meanwhile answered 'closed' above
if a.stats then redis.call('HINCRBY', a.stats, a.count, 1) end
return {'ok', new_seq}
