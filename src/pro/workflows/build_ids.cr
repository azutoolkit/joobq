require "json"

module JoobQPro::Workflows
  class BuildError < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-730"
  end

  # A build id that was never registered (a worker registers its own when it starts).
  class UnknownBuild < BuildError
    joobq_pro_error_code "JQ-731"
  end

  # The build id was retired: it cannot be registered or promoted again.
  class BuildRetired < BuildError
    joobq_pro_error_code "JQ-732"
  end

  # Refused: runs are still pinned to the build set (`pinned`), or it is the default of a workflow (`workflow`).
  class BuildInUse < BuildError
    joobq_pro_error_code "JQ-733"

    getter pinned : Int64
    getter workflow : String?

    def initialize(message : String, @pinned = 0_i64, @workflow = nil)
      super(message)
    end
  end

  # One compatibility set as an operator sees it: the builds whose workers may run each other's runs, the
  # workflows that start new runs on it, and how many open runs are still pinned to it.
  struct BuildInfo
    include JSON::Serializable

    getter set : String
    getter builds : Array(String)
    # The workflows whose new runs are pinned here ("*" = every workflow without a default of its own).
    getter default_for : Array(String)
    # True when `build_ids(workflow)` was asked about a workflow and this is the set it starts new runs on.
    getter current : Bool
    # Open runs pinned to this set. When it is zero for a set that is no longer a default, its workers can be drained.
    getter pinned : Int64
    # Workers of this set that reported in lately, and activities waiting on its queue.
    getter workers : Int32
    getter backlog : Int64

    def initialize(@set, @builds, @default_for, @current, @pinned, @workers, @backlog)
    end

    # Activities are queued for the set but no worker of it is alive: the pinned runs wait (they are never run
    # by another build) until one starts.
    def stalled? : Bool
      workers == 0 && backlog > 0
    end
  end

  # The registry of worker build ids (Temporal's "worker versioning"), in Redis.
  #
  # * A build id names the code a worker carries (`Worker.new(build_id: "2026-10-23.1")`). Builds that can run
  #   each other's runs form a compatibility set (`register(build, compatible_with: older)`); a build that
  #   declares none starts a set of its own. The set is what a run is pinned to.
  # * `promote(workflow, build)` makes the build's set the one new runs of `workflow` start on (`"*"`: every workflow
  #   without a default of its own). A run is pinned when it starts, recorded in its history, and its activities go to
  #   that set's queue, which only that set's workers consume. Without a default a run is not pinned (any worker).
  # * `retire(build)` takes a build out for good, refused while open runs are pinned to its last set member.
  #
  # Decisions are not routed: a definition is data, stored by hash and decided by any process; only the code of
  # activities depends on the build.
  class BuildIds
    # Workers report every `BEAT`; one is alive until `ALIVE` after its last report.
    BEAT  = 3.seconds
    ALIVE = 10.seconds
    ID    = /\A[A-Za-z0-9_.\-]{1,64}\z/

    ANY = "*"

    REGISTER = <<-LUA
      -- KEYS: 1 build => set, 2 set => record, 3 retired builds, 4 known sets; ARGV: build, compatible_with ('' = none), now
      if redis.call('SISMEMBER', KEYS[3], ARGV[1]) == 1 then return {'retired', ARGV[1]} end
      local existing = redis.call('HGET', KEYS[1], ARGV[1])
      if existing then
        if ARGV[2] ~= '' then
          -- a build that restarts may still name an older build it was compatible with, even one retired since
          local other = redis.call('HGET', KEYS[1], ARGV[2])
          if other and other ~= existing then return {'conflict', existing} end
        end
        return {'ok', existing}
      end
      local set = ARGV[1]
      if ARGV[2] ~= '' then
        set = redis.call('HGET', KEYS[1], ARGV[2])
        if not set then return {'unknown', ARGV[2]} end
      end
      local rec = redis.call('HGET', KEYS[2], set)
      local data = {id = set, builds = {}, created_at = tonumber(ARGV[3])}
      if rec then data = cjson.decode(rec) end
      table.insert(data.builds, ARGV[1])
      redis.call('HSET', KEYS[2], set, cjson.encode(data))
      redis.call('HSET', KEYS[1], ARGV[1], set)
      redis.call('SADD', KEYS[4], set)
      return {'ok', set}
      LUA

    PROMOTE = <<-LUA
      -- KEYS: 1 build => set, 2 defaults (workflow => 'set|build'); ARGV: workflow, build
      local set = redis.call('HGET', KEYS[1], ARGV[2])
      if not set then return {'unknown', ARGV[2]} end
      redis.call('HSET', KEYS[2], ARGV[1], set .. '|' .. ARGV[2])
      return {'ok', set}
      LUA

    RETIRE = <<-LUA
      -- KEYS: 1 build => set, 2 set => record, 3 retired builds, 4 defaults, 5 known sets;
      -- ARGV: build, force ('1'), pinned key prefix, list prefix of the set queues, workers key prefix
      local set = redis.call('HGET', KEYS[1], ARGV[1])
      if not set then return {'unknown', ARGV[1]} end
      local data = cjson.decode(redis.call('HGET', KEYS[2], set))
      local rest = {}
      for _, b in ipairs(data.builds) do if b ~= ARGV[1] then table.insert(rest, b) end end
      if #rest == 0 then
        local defaults = redis.call('HGETALL', KEYS[4])
        for i = 1, #defaults, 2 do
          if string.sub(defaults[i + 1], 1, #set + 1) == set .. '|' then return {'default', defaults[i]} end
        end
        local pinned = redis.call('SCARD', ARGV[3] .. set)
        if pinned > 0 and ARGV[2] ~= '1' then return {'pinned', tostring(pinned)} end
        redis.call('HDEL', KEYS[2], set)
        if pinned == 0 then -- nothing is left of the set: its queue, workers and id go too
          redis.call('DEL', ARGV[4] .. set, ARGV[5] .. set)
          redis.call('SREM', KEYS[5], set)
        end
      else
        data.builds = rest
        redis.call('HSET', KEYS[2], set, cjson.encode(data))
      end
      redis.call('HDEL', KEYS[1], ARGV[1])
      redis.call('SADD', KEYS[3], ARGV[1])
      return {'ok', set}
      LUA

    # Reports a worker alive and trims stale ones, by Redis's own clock (processes' clocks may disagree).
    BEAT_LUA = <<-LUA
      -- KEYS: 1 workers zset; ARGV: member, forget after ms, key ttl seconds
      local t = redis.call('TIME')
      local now = t[1] * 1000 + math.floor(t[2] / 1000)
      redis.call('ZADD', KEYS[1], now, ARGV[1])
      redis.call('ZREMRANGEBYSCORE', KEYS[1], '-inf', now - tonumber(ARGV[2]))
      redis.call('EXPIRE', KEYS[1], ARGV[3])
      return 1
      LUA

    COUNT_LUA = <<-LUA
      -- KEYS: 1 workers zset; ARGV: alive window ms
      local t = redis.call('TIME')
      local now = t[1] * 1000 + math.floor(t[2] / 1000)
      return redis.call('ZCOUNT', KEYS[1], now - tonumber(ARGV[1]), '+inf')
      LUA

    # The joobq queue of a build set (in the default namespace unless `scope` is given).
    def self.queue_name(set : String, scope : Namespace = Namespace.new) : String
      scope.build_queue(set)
    end

    # Ids of every set that has a record, a queue or pinned runs (so none is found by scanning keys).
    def self.known_key(store : Store) : String
      store.key("builds", "known")
    end

    def self.pinned_key(store : Store, set : String) : String
      store.key("builds", "pinned", set)
    end

    # Records `pin` (or no pin) in the data of a WorkflowStarted / BuildPinned event.
    def self.record(fields : Hash(String, JSON::Any), pin : BuildPin?) : Nil
      fields["build_set"] = JSON::Any.new(pin.try(&.set))
      fields["build_id"] = JSON::Any.new(pin.try(&.id))
    end

    def self.valid?(build : String) : Bool
      !ID.match(build).nil?
    end

    # The change that pins an open run to `pin` (nil: unpins it). Activities already waiting on the old queue are
    # sent again on the new one (the old copies no longer run: see ActivityRunner).
    def self.pin_change(definition : Definition?, state : State, pin : BuildPin?) : Store::Change
      fields = {} of String => JSON::Any
      record(fields, pin)
      fields["previous_set"] = JSON::Any.new(state.build_set)
      event = HistoryEvent.new(EventType::BuildPinned, JSON::Any.new(fields))
      effects = [] of Effect::Any
      if definition
        effects.concat Decider.pending_effects(definition, state).select(Effect::Dispatch)
      end
      Store::Change.new([event], effects, wake: false)
    end

    getter store : Store

    def initialize(@store : Store = Store.new)
    end

    private def redis
      @store.redis
    end

    private def builds_key : String
      @store.key("builds", "of")
    end

    private def sets_key : String
      @store.key("builds", "sets")
    end

    private def retired_key : String
      @store.key("builds", "retired")
    end

    private def known_key : String
      BuildIds.known_key(@store)
    end

    private def defaults_key : String
      @store.key("builds", "default")
    end

    private def workers_key(set : String) : String
      @store.key("builds", "workers", set)
    end

    # ---- registering and promoting ---------------------------------------------------------------

    # Makes `build` known and returns its set id. A build that is already registered keeps its set. With
    # `compatible_with` (a registered build) it joins that build's set, otherwise it starts a set of its own.
    # Registering does not send runs to it: that is `promote`. Raises BuildRetired, UnknownBuild (no such
    # `compatible_with`) or BuildError (already in another set).
    def register(build : String, compatible_with : String? = nil) : String
      check(build)
      other = compatible_with.try { |b| check(b); b }
      @store.scope.check_build_queue!(build) unless other # the build names its own set
      reply = redis.eval(REGISTER, [builds_key, sets_key, retired_key, known_key], [build, other || "", Time.utc.to_unix_ms.to_s]).as(Array)
      outcome(reply, build)
    end

    # New runs of `workflow` start pinned to the set of `build` (`"*"`: any workflow without a default of its own).
    # Raises UnknownBuild for a build that was never registered or was retired.
    def promote(workflow : String, build : String) : String
      check(build)
      raise ArgumentError.new("invalid workflow name #{workflow.inspect}") unless workflow == ANY || Definition.valid_id?(workflow)

      outcome(redis.eval(PROMOTE, [builds_key, defaults_key], [workflow, build]).as(Array), build)
    end

    # New runs of `workflow` are no longer pinned (any worker runs them). False when it had no default.
    def clear_default(workflow : String) : Bool
      redis.hdel(defaults_key, workflow) == 1
    end

    # Takes `build` out for good: it cannot be registered again, and its workers should be stopped. Removing the last
    # build of a set is refused (BuildInUse) while it is a workflow's default or runs are pinned to it, unless `force`
    # (pinned runs then wait for a worker until they are re-pinned: `Client#repin`).
    def retire(build : String, force : Bool = false) : Nil
      check(build)
      reply = redis.eval(RETIRE, [builds_key, sets_key, retired_key, defaults_key, known_key],
        [build, force ? "1" : "0", pinned_key(""), JoobQ::Keys.queue(@store.scope.build_queue_prefix), workers_key("")]).as(Array)
      code = reply[0].to_s
      case code
      when "default" then raise BuildInUse.new("build #{build} is the default of #{reply[1]}: promote another build first", workflow: reply[1].to_s)
      when "pinned"  then raise BuildInUse.new("#{reply[1]} runs are still pinned to build #{build}'s set", pinned: reply[1].to_s.to_i64)
      else
        outcome(reply, build)
        nil
      end
    end

    private def pinned_key(set : String) : String
      BuildIds.pinned_key(@store, set)
    end

    private def check(build : String) : Nil
      raise ArgumentError.new("invalid build id #{build.inspect}") unless BuildIds.valid?(build)
    end

    private def outcome(reply : Array, build : String) : String
      value = reply[1].to_s
      case reply[0].to_s
      when "ok"       then value
      when "retired"  then raise BuildRetired.new("build #{value} was retired")
      when "unknown"  then raise UnknownBuild.new("build #{value} is not registered")
      when "conflict" then raise BuildError.new("build #{build} already belongs to set #{value}")
      else                 raise BuildError.new("unexpected reply #{reply.inspect}")
      end
    end

    # ---- reading --------------------------------------------------------------------------------------

    # The pin new runs of `workflow` start with: its default build, else the `"*"` default; nil when neither
    # was promoted (runs are not pinned).
    def resolve(workflow : String) : BuildPin?
      raw = redis.hget(defaults_key, workflow) || redis.hget(defaults_key, ANY) || return
      set, build = raw.to_s.split('|', 2)
      BuildPin.new(set, build)
    end

    # The pin for an explicit build id (`Client#start(build:)`, `repin`): the build's set.
    def pin_for(build : String) : BuildPin
      check(build)
      set = redis.hget(builds_key, build) || raise UnknownBuild.new("build #{build} is not registered")
      BuildPin.new(set.to_s, build)
    end

    # Whether the set still has a record (some build of it is registered).
    def set_known?(set : String) : Bool
      redis.hexists(sets_key, set) == 1
    end

    # The set a registered build belongs to.
    def set_of(build : String) : String?
      redis.hget(builds_key, build).try(&.to_s)
    end

    # Every compatibility set, the one `workflow` starts new runs on first (nil: no workflow in mind), with how many
    # open runs are pinned to each, the workers alive and the activities waiting.
    def build_ids(workflow : String? = nil) : Array(BuildInfo)
      defaults = redis.hgetall(defaults_key).to_h { |k, v| {k.to_s, v.to_s.split('|', 2)[0]} }
      current = workflow.try { |w| defaults[w]? || defaults[ANY]? }
      infos = [] of {Int64, BuildInfo}
      sets_with_orphans.each do |set, record|
        info = BuildInfo.new(set, record.try(&.builds) || [] of String, defaults.select { |_, v| v == set }.keys.sort!,
          !current.nil? && current == set, pinned(set), workers(set), backlog(set))
        infos << {record.try(&.created_at) || 0_i64, info}
      end
      infos.sort_by { |created, info| {info.current ? 0 : 1, created} }.map(&.[1])
    end

    # Open runs pinned to each set (sets with none are left out).
    def pinned_counts : Hash(String, Int64)
      counts = {} of String => Int64
      sets_with_orphans.each_key do |set|
        count = pinned(set)
        counts[set] = count if count > 0
      end
      counts
    end

    def pinned(set : String) : Int64
      redis.scard(pinned_key(set))
    end

    # Ids of the open runs pinned to `set` (a sample, not ordered).
    def pinned_runs(set : String, limit : Int32 = 100) : Array(String)
      redis.command(["SRANDMEMBER", pinned_key(set), limit.to_s]).as(Array).map(&.to_s)
    end

    # Workers of `set` that reported in during the last `ALIVE`.
    def workers(set : String) : Int32
      redis.eval(COUNT_LUA, [workers_key(set)], [ALIVE.total_milliseconds.to_i64.to_s]).as(Int).to_i32
    end

    # Activities waiting on the set's queue.
    def backlog(set : String) : Int64
      redis.llen(JoobQ::Keys.queue(queue_name(set)))
    end

    # What a pinned run is waiting on, as `Client#query(id, "build")` answers: nil for a run that is not pinned.
    def status(state : State) : JSON::Any
      set = state.build_set
      return JSON.parse({pinned: false}.to_json) unless set

      count = workers(set)
      queued = backlog(set)
      JSON.parse({pinned: true, set: set, build: state.build_id, workers: count, backlog: queued,
                  waiting: !state.closed? && count == 0}.to_json)
    end

    # ---- workers ---------------------------------------------------------------------------------------

    # A worker of `build` is alive (call every `BEAT`); the build is registered if it is not yet.
    def beat(build : String, worker_id : String) : Nil
      set = set_of(build) || register(build)
      redis.eval(BEAT_LUA, [workers_key(set)], ["#{build}|#{worker_id}", (ALIVE.total_milliseconds.to_i64 * 6).to_s, (ALIVE.total_seconds.to_i * 6).to_s])
    end

    def leave(build : String, worker_id : String) : Nil
      set = set_of(build) || return
      redis.zrem(workers_key(set), "#{build}|#{worker_id}")
    end

    # The joobq queue of `set` in this registry's namespace.
    def queue_name(set : String) : String
      @store.scope.build_queue(set)
    end

    # ---- internals ----------------------------------------------------------------------------------------

    private struct SetRecord
      include JSON::Serializable

      getter id : String
      getter builds : Array(String)
      getter created_at : Int64
    end

    private def sets : Hash(String, SetRecord)
      result = {} of String => SetRecord
      redis.hgetall(sets_key).each { |set, json| result[set.to_s] = SetRecord.from_json(json.to_s) }
      result
    end

    # The known sets: registered ones, plus those that only have pinned runs left (a force-retired set), which wait.
    # A set with nothing left (no record, no pinned runs) is cleaned up here.
    private def sets_with_orphans : Hash(String, SetRecord?)
      records = sets
      result = {} of String => SetRecord?
      (redis.smembers(known_key).map(&.to_s) + records.keys).uniq!.each do |set|
        record = records[set]?
        if record.nil? && pinned(set) == 0
          sweep(set)
          next
        end
        result[set] = record
      end
      result
    end

    # Removes what a retired set left behind once no run is pinned to it any more.
    def sweep(set : String) : Nil
      return unless sets[set]?.nil? && pinned(set) == 0

      redis.del(JoobQ::Keys.queue(queue_name(set)), workers_key(set))
      redis.srem(known_key, set)
    end
  end
end
