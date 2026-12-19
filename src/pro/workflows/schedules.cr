require "json"

module JoobQPro::Workflows
  enum Launch
    Started
    Skipped
    Buffered
  end

  # The result of trying to start a run: what happened and, when it started, the workflow id.
  # `created` is false when the run already existed (an earlier attempt, backfill or scheduler got there first).
  record Launched, outcome : Launch, workflow_id : String?, created : Bool = true

  # One page of `Schedules#page`: the schedules (as many as asked for unless the end was reached) and where the next
  # page starts (nil at the end). Use `next_offset`, not `offset + limit`, to continue.
  record SchedulePage, items : Array(ScheduleInfo), next_offset : Int32?

  # What `Schedules#backfill` did: the runs it started now, the ones that already existed (a fire time the
  # scheduler handled, or an earlier backfill), how many fire times the overlap policy left unstarted, and `ids`:
  # every run of the range that exists afterwards (started or existing), in fire-time order, oldest first.
  record BackfillResult, started : Array(String), existing : Array(String), skipped : Int32, ids : Array(String)

  # Manages workflow schedules in Redis: create, update, pause, delete, list, trigger and backfill. Running them
  # is the `Scheduler`'s job (every `Worker` runs one).
  #
  # Each run gets the id `sched-<schedule>-<fire time in ms>`, so starting the same fire time twice is a no-op,
  # and its WorkflowStarted event, `State#schedule` and the `schedule_id` / `scheduled_at` search attributes say
  # which schedule and which fire time it was.
  class Schedules
    Log = ::Log.for("workflows.schedules")

    ADVANCE = {{ read_file("#{__DIR__}/lua/schedule_advance.lua") }}
    DRAIN   = {{ read_file("#{__DIR__}/lua/schedule_drain.lua") }}
    CREATE  = {{ read_file("#{__DIR__}/lua/schedule_create.lua") }}
    ARM     = {{ read_file("#{__DIR__}/lua/schedule_arm.lua") }}
    HOLD    = {{ read_file("#{__DIR__}/lua/schedule_hold.lua") }}

    MAX_SCHEDULES    =   1000
    MAX_BACKFILL     =   1000
    MAX_FAST_FORWARD = 10_000
    # A fire time this late (on top of the catch-up window) is missed: the scheduler looks about once a second,
    # so a window of zero still runs what is merely a tick late.
    LATE_GRACE_MS = 5_000_i64

    getter store : Store
    getter client : Client

    def initialize(@store : Store = Store.new, client : Client? = nil)
      JoobQPro::Licensing.permit!("workflow_schedules")
      @client = client || Client.new(@store)
      # One store, one namespace: a client of another store would start a schedule's runs in another namespace.
      raise ArgumentError.new("the client must use the schedules' store") unless @client.store.same?(@store)
    end

    private def redis
      @store.redis
    end

    def cfg_key : String
      @store.key("sched", "cfg")
    end

    def all_key : String
      @store.key("sched", "all")
    end

    def due_key : String
      @store.key("sched", "due")
    end

    def buffered_key : String
      @store.key("sched", "buffered")
    end

    def state_key(id : String) : String
      @store.key("sched", "st", id)
    end

    # ---- managing ------------------------------------------------------------------------

    def create(id : String, workflow : String, **options) : Schedule
      create(Schedule.new(id, workflow, **options))
    end

    # Raises ScheduleError for a bad definition or an id that is taken.
    def create(schedule : Schedule, now : Int64 = Time.utc.to_unix_ms) : Schedule
      JoobQPro::Licensing.require!("workflow_schedules") # new work: refused on a lapsed license
      schedule.validate!
      check_attributes(schedule)
      following = schedule.next_fire(now)
      created = redis.eval(CREATE, [cfg_key, all_key, due_key, state_key(schedule.id)],
        [schedule.id, schedule.to_json, schedule.created_at.to_s, MAX_SCHEDULES.to_s, following.to_s,
         following ? schedule.due_at(following).to_s : "", schedule.paused ? "1" : "0"])
      raise ScheduleError.new("at most #{MAX_SCHEDULES} schedules") if created == -1
      raise ScheduleError.new("schedule #{schedule.id} already exists") if created == 0

      schedule
    end

    # Saves changed settings (take the schedule from `get`, change it, pass it back). A change to when it fires
    # (cron, interval, zone, start or end) recomputes the next fire time from now; pausing stops it firing, and
    # resuming continues from now (fire times during the pause are not run).
    def update(schedule : Schedule, now : Int64 = Time.utc.to_unix_ms) : Schedule
      # Changing or resuming a schedule is new work; pausing one is always allowed.
      JoobQPro::Licensing.require!("workflow_schedules") unless schedule.paused
      current = get(schedule.id) || raise ScheduleNotFound.new(schedule.id)
      schedule.created_at = current.created_at
      schedule.updated_at = now
      schedule.validate!
      check_attributes(schedule)
      redis.hset(cfg_key, schedule.id, schedule.to_json)

      if schedule.paused
        redis.zrem(due_key, schedule.id)
      elsif current.paused || current.timing != schedule.timing
        arm(schedule, now)
      end
      schedule
    end

    def pause(id : String, now : Int64 = Time.utc.to_unix_ms) : Schedule
      update((get(id) || raise ScheduleNotFound.new(id)).tap(&.paused = true), now)
    end

    def resume(id : String, now : Int64 = Time.utc.to_unix_ms) : Schedule
      update((get(id) || raise ScheduleNotFound.new(id)).tap(&.paused = false), now)
    end

    # Removes the schedule. Runs it already started are left alone.
    def delete(id : String) : Bool
      removed = redis.hdel(cfg_key, id) == 1
      redis.zrem(all_key, id)
      redis.zrem(due_key, id)
      redis.zrem(buffered_key, id)
      redis.del(state_key(id))
      removed
    end

    def get(id : String) : Schedule?
      redis.hget(cfg_key, id).try { |json| Schedule.from_json(json) }
    end

    def count : Int64
      redis.zcard(all_key)
    end

    # In creation order. Unlike a plain slice of the index, a page holds `limit` schedules unless fewer remain: one
    # deleted while the page is read is replaced by the next in line. To read on, use `page` and its `next_offset`.
    def list(offset : Int32 = 0, limit : Int32 = 50, upcoming : Int32 = 3, now : Int64 = Time.utc.to_unix_ms) : Array(ScheduleInfo)
      page(offset, limit, upcoming, now).items
    end

    # Like `list`, and says where the next page starts: `next_offset` is the position of the next schedule that
    # still exists (nil when there is none). Callers continue from `next_offset`, not `offset + limit`: ids are paged,
    # so a schedule deleted meanwhile neither shortens the page nor makes the next one repeat. (A schedule created
    # or deleted between two pages can still shift later positions; the order is creation order.)
    def page(offset : Int32 = 0, limit : Int32 = 50, upcoming : Int32 = 3, now : Int64 = Time.utc.to_unix_ms) : SchedulePage
      items = [] of ScheduleInfo
      position = offset
      while items.size < limit
        ids = redis.zrange(all_key, position, position + (limit - items.size) - 1)
        break if ids.empty?

        ids.each do |id|
          position += 1
          describe(id.to_s, upcoming, now).try { |info| items << info }
        end
      end
      SchedulePage.new(items, next_live(position))
    end

    # The schedule with its next and last runs and counters; nil for an unknown id.
    def describe(id : String, upcoming : Int32 = 3, now : Int64 = Time.utc.to_unix_ms) : ScheduleInfo?
      schedule = get(id) || return
      st = redis.hgetall(state_key(id))
      next_run = st["next"]?.try(&.to_i64)
      following = if schedule.paused || next_run.nil?
                    [] of Int64
                  else
                    [next_run] + schedule.upcoming(next_run, Math.max(upcoming - 1, 0))
                  end
      ScheduleInfo.new(schedule, next_run, following.first(upcoming), st["last_nominal"]?.try(&.to_i64),
        st["last_started_at"]?.try(&.to_i64), st["last_workflow_id"]?, st["last_outcome"]?, running_workflow(st),
        st["fired"]?.try(&.to_i64) || 0_i64, st["skipped"]?.try(&.to_i64) || 0_i64, st["missed"]?.try(&.to_i64) || 0_i64,
        st["buffered"]?.try(&.to_i64), st["completed"]? == "1")
    end

    # ---- starting runs by hand -----------------------------------------------------------------

    # Starts a run now, whatever the clock says. The overlap policy applies (`overlap` overrides the schedule's
    # own); it does not move the next fire time and does not count towards `max_runs`.
    # Raises ScheduleError for a paused or completed schedule unless `force`.
    def trigger(id : String, overlap : OverlapPolicy? = nil, now : Int64 = Time.utc.to_unix_ms, force : Bool = false) : Launched
      schedule = get(id) || raise ScheduleNotFound.new(id)
      refuse_inactive(schedule) unless force
      run_id = "sched-#{id}-manual-#{now}-#{Random::Secure.hex(3)}"
      st = redis.hgetall(state_key(id))
      launched = launch(schedule, now, "manual", run_id, overlap || schedule.overlap, st)
      case launched.outcome
      in .started?
        redis.hset(state_key(id), {"last_workflow_id" => run_id, "running_id" => Continuations.tail(@store, run_id), "last_started_at" => now.to_s,
                                   "last_outcome" => "triggered"})
      in .buffered?
        hold(id, now)
      in .skipped?
        nil
      end
      launched
    end

    # Starts a run for every fire time from `from` to `to` (inclusive), as if the scheduler had been running. Runs
    # that already exist (a fire time the scheduler already handled, or an earlier backfill) are not started
    # again. Returns a `BackfillResult` (`started`, `existing`, `skipped`, and `ids` in fire-time order). The next
    # fire time and the counters are untouched.
    #
    # `overlap` defaults to AllowAll: every fire time of the range is started. Skip and BufferOne are allowed and
    # mean what they say for a backfill: a fire time that meets an open run is not started and is counted in
    # `skipped` (BufferOne never buffers here). CancelPrevious is refused with ScheduleError, since it would cancel
    # the live run and every backfilled run but the last. Raises ScheduleError for a paused or completed
    # schedule unless `force`.
    def backfill(id : String, from : Time, to : Time, overlap : OverlapPolicy = OverlapPolicy::AllowAll, force : Bool = false) : BackfillResult
      schedule = get(id) || raise ScheduleNotFound.new(id)
      refuse_inactive(schedule) unless force
      raise ScheduleError.new("a backfill cannot use cancel_previous: it would cancel the live run and its own runs") if overlap.cancel_previous?
      cursor = from.to_unix_ms - 1
      limit = to.to_unix_ms
      nominals = [] of Int64
      while (fire = schedule.next_fire(cursor)) && fire <= limit
        raise ScheduleError.new("a backfill covers at most #{MAX_BACKFILL} fire times") if nominals.size >= MAX_BACKFILL

        nominals << fire
        cursor = fire
      end

      st = redis.hgetall(state_key(id))
      started = [] of String
      existing = [] of String
      ids = [] of String
      skipped = 0
      nominals.each do |nominal|
        run_id = schedule.run_id(nominal)
        launched = launch(schedule, nominal, "backfill", run_id, overlap, st)
        if launched.outcome.started?
          (launched.created ? started : existing) << run_id
          ids << run_id
          st["running_id"] = run_id if launched.created
        else
          skipped += 1
        end
      end
      BackfillResult.new(started, existing, skipped, ids)
    end

    private def next_live(from : Int32) : Int32?
      position = from
      loop do
        ids = redis.zrange(all_key, position, position + 99)
        return if ids.empty?

        ids.each do |id|
          return position if redis.hexists(cfg_key, id.to_s) == 1
          position += 1
        end
      end
    end

    private def refuse_inactive(schedule : Schedule) : Nil
      raise ScheduleError.new("schedule #{schedule.id} is paused (pass force: true to run it anyway)") if schedule.paused
      raise ScheduleError.new("schedule #{schedule.id} has completed (pass force: true to run it anyway)") if redis.hget(state_key(schedule.id), "completed") == "1"
    end

    # ---- used by the Scheduler ---------------------------------------------------------------------

    # Starts the run for a fire time, honouring the overlap policy. `st` is the schedule's state hash as read.
    def launch(schedule : Schedule, nominal : Int64, trigger : String, run_id : String, policy : OverlapPolicy,
               st : Hash(String, String)) : Launched
      return Launched.new(Launch::Started, run_id, false) if @store.exists?(run_id) # an earlier attempt got this far

      # Firing is new work: refused on a lapsed license, before an overlap policy can cancel the previous run.
      JoobQPro::Licensing.require!("workflow_schedules")

      if policy != OverlapPolicy::AllowAll && (previous = running_workflow(st))
        case policy
        in .skip?
          return Launched.new(Launch::Skipped, nil)
        in .buffer_one?
          return Launched.new(Launch::Buffered, nil)
        in .cancel_previous?
          @client.cancel(@client.current_run(previous), "replaced by schedule #{schedule.id}")
        in .allow_all?
          nil
        end
      end
      origin = JSON.parse({schedule_id: schedule.id, scheduled_at: nominal, trigger: trigger}.to_json)
      _, created = @client.try_start(schedule.workflow, schedule.input, run_id, search_attributes: schedule.search_attributes, schedule: origin)
      Launched.new(Launch::Started, run_id, created)
    end

    # The previous run's id while it is still open. A run that continued as new is still the schedule's run: the
    # answer is the open run at the end of its chain (or the closed one whose successor is not started yet).
    def running_workflow(st : Hash(String, String)) : String?
      id = st["running_id"]? || return
      Client::MAX_CHAIN.times do
        state = @store.load(id).try(&.first) || return
        return state.closed? ? nil : id unless state.status.continued_as_new?

        following = state.continued_to || return id
        return id unless @store.exists?(following) # not started yet: the chain is still open

        id = following
      end
      id
    end

    # The run a schedule should remember for `run_id`: the end of its continue-as-new chain as it is now, so a
    # late write cannot name a run that has long continued.
    def tail_of(run_id : String) : String
      Continuations.tail(@store, run_id)
    end

    def state(id : String) : Hash(String, String)
      redis.hgetall(state_key(id)).transform_keys(&.to_s).transform_values(&.to_s)
    end

    # Moves the schedule past `expected`; false when another process already did.
    def advance(id : String, expected : Int64, following : Int64?, schedule : Schedule, **changes) : Bool
      ops = {} of String => String
      if following
        ops["next"] = following.to_s
        ops["due"] = schedule.due_at(following).to_s
      end
      changes.each { |name, value| ops[name.to_s] = value.to_s unless value.nil? }
      redis.eval(ADVANCE, [state_key(id), due_key, buffered_key], [id, expected.to_s, ops.to_json]) == 1
    end

    # Starts the held fire time if the previous run has closed.
    def start_buffered(id : String, now : Int64) : Bool
      schedule = get(id)
      st = state(id)
      held = st["buffered"]?.try(&.to_i64)
      if schedule.nil? || held.nil?
        redis.zrem(buffered_key, id)
        return false
      end
      return false if schedule.paused || running_workflow(st)

      if (limit = schedule.max_runs) && (st["fired"]?.try(&.to_i64) || 0_i64) >= limit
        redis.hdel(state_key(id), "buffered")
        redis.zrem(buffered_key, id)
        return false
      end
      run_id = schedule.run_id(held)
      launch(schedule, held, "buffered", run_id, OverlapPolicy::AllowAll, st)
      redis.eval(DRAIN, [state_key(id), buffered_key], [id, held.to_s, tail_of(run_id), now.to_s]) == 1
    end

    # Holds one fire time for later (an earlier hold keeps its place).
    private def hold(id : String, nominal : Int64) : Nil
      redis.eval(HOLD, [state_key(id), buffered_key], [id, nominal.to_s])
    end

    # Sets the first fire time after `now` and queues the schedule (unless paused or finished).
    private def arm(schedule : Schedule, now : Int64) : Nil
      following = schedule.next_fire(now)
      redis.eval(ARM, [state_key(schedule.id), due_key],
        [schedule.id, following.to_s, following ? schedule.due_at(following).to_s : "", schedule.paused ? "1" : "0"])
    end

    private def check_attributes(schedule : Schedule) : Nil
      return if schedule.search_attributes.empty?

      normalized = @client.visibility.normalize(schedule.search_attributes)
      Visibility.apply({} of String => JSON::Any, normalized, [] of String)
    end
  end

  # Fires schedules. Every process may run one: a lease picks a single leader at a time, and, since every fire
  # time is claimed with a script that only one process can win and every run has an id derived from its fire
  # time, a second scheduler (a deposed leader, a lease that lapsed mid-tick) cannot start a run twice.
  class Scheduler
    Log = ::Log.for("workflows.scheduler")

    LEADER_MS      = 10_000
    CLAIM_LEASE_MS = 30_000
    BATCH          =    100
    FIRES_PER_TICK =    100
    LEADER         = <<-LUA
      if redis.call('GET', KEYS[1]) == ARGV[1] then redis.call('PEXPIRE', KEYS[1], ARGV[2]); return 1 end
      if redis.call('SET', KEYS[1], ARGV[1], 'NX', 'PX', ARGV[2]) then return 1 end
      return 0
      LUA

    RESIGN = <<-LUA
      if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) end
      return 0
      LUA

    getter owner : String

    def initialize(@schedules : Schedules, @owner : String = UUID.random.to_s)
      JoobQPro::Licensing.permit!("workflow_schedules")
      @buffered_offset = 0
      @closed = false
      @lease_lock = Sync::Mutex.new
    end

    # Specs only: called while the lease lock is held, after the closed check and before the lease is taken.
    property before_lease : Proc(Nil)? = nil

    private def store : Store
      @schedules.store
    end

    # True while this process holds (or has just taken) the scheduler lease.
    def leader? : Bool
      # Under one lock with `close`: either this runs first (and `close` then resigns the lease it took) or `close`
      # runs first (and this sees the flag); no tick can take the lease between the two
      @lease_lock.synchronize do
        return false if @closed

        before_lease.try(&.call)
        store.redis.eval(LEADER, [store.key("sched", "leader")], [@owner, LEADER_MS.to_s]) == 1
      end
    end

    # Whether some process holds the scheduler lease right now, and for how many more milliseconds it is good
    # (it is renewed every tick). Read-only: it never takes the lease. Use it to show "scheduler is running".
    def self.leader_status(store : Store) : NamedTuple(alive: Bool, ms_left: Int64)
      left = store.redis.pttl(store.key("sched", "leader")).as(Int).to_i64
      left > 0 ? {alive: true, ms_left: left} : {alive: false, ms_left: 0_i64}
    end

    def leader_status : NamedTuple(alive: Bool, ms_left: Int64)
      Scheduler.leader_status(store)
    end

    # Resigns for good: the lease is given up and this scheduler never takes it again, so a tick that is still
    # running when its owner shut down (a loop that did not stop in time) cannot get it back. `resign` alone
    # lets the next tick take the lease again.
    def close : Nil
      @lease_lock.synchronize do
        @closed = true
        resign
      end
    end

    # Gives up the lease so another process can take over at once.
    def resign : Nil
      store.redis.eval(RESIGN, [store.key("sched", "leader")], [@owner])
      nil
    end

    # Fires everything due by `now`; returns how many runs it started or accounted for (0 when not the leader).
    def tick(now : Int64 = Time.utc.to_unix_ms) : Int32
      return 0 unless leader?
      # On a lapsed license nothing fires: due times stay where they are, for the schedule's catch-up rules to
      # handle once a valid key is back.
      return 0 unless JoobQPro::Licensing.feature_available?("workflow_schedules")

      claimed = store.redis.eval(Store::CLAIM, [@schedules.due_key], [now.to_s, BATCH.to_s, CLAIM_LEASE_MS.to_s]).as(Array).map(&.to_s)
      handled = 0
      claimed.each do |id|
        break unless leader? # deposed mid-tick (a slow schedule): leave the rest to the new leader

        handled += fire(id, now)
      rescue ex
        Log.error &.emit("Schedule failed; it will be tried again", schedule: id, error: ex.message)
      end
      held = store.redis.zrange(@schedules.buffered_key, @buffered_offset, @buffered_offset + BATCH - 1).map(&.to_s)
      # Held fire times whose previous run is still open stay in the set; the window moves on so the ones behind
      # them are looked at too (a full page: next page next tick; a short one: back to the start).
      @buffered_offset = held.size < BATCH ? 0 : @buffered_offset + BATCH
      held.each do |id|
        break unless leader?
        handled += 1 if @schedules.start_buffered(id, now)
      rescue ex
        Log.error &.emit("Buffered run failed; it will be tried again", schedule: id, error: ex.message)
      end
      handled
    end

    # Handles one schedule's due fire times, oldest first; returns how many it accounted for. Safe to call from
    # several processes at once: each fire time is won by exactly one.
    def fire(id : String, now : Int64 = Time.utc.to_unix_ms) : Int32
      redis = store.redis
      schedule = @schedules.get(id)
      if schedule.nil?
        @schedules.delete(id)
        return 0
      end
      if schedule.paused
        redis.zrem(@schedules.due_key, id)
        return 0
      end

      handled = 0
      st = @schedules.state(id)
      FIRES_PER_TICK.times do
        nominal = st["next"]?.try(&.to_i64) || break
        break if schedule.due_at(nominal) > now

        fired = st["fired"]?.try(&.to_i64) || 0_i64
        if (limit = schedule.max_runs) && fired >= limit
          @schedules.advance(id, nominal, nil, schedule)
          break
        end

        # Lateness counts from when the run was due (its jitter included), not from the nominal fire time.
        window_start = now - schedule.catchup_window_ms - Schedules::LATE_GRACE_MS
        if schedule.due_at(nominal) < window_start
          # Missed during downtime and too old to run: count them and jump to the first one still in the window.
          missed = 0_i64
          cursor = nominal.as(Int64?)
          while cursor && schedule.due_at(cursor) < window_start && missed < Schedules::MAX_FAST_FORWARD
            missed += 1
            cursor = schedule.next_fire(cursor)
          end
          break unless @schedules.advance(id, nominal, cursor, schedule, missed: missed, outcome: "missed")

          handled += 1
        else
          launched = @schedules.launch(schedule, nominal, "schedule", schedule.run_id(nominal), schedule.overlap, st)
          following = schedule.next_fire(nominal)
          following = nil if launched.outcome.started? && (limit = schedule.max_runs) && fired + 1 >= limit
          changed = case launched.outcome
                    in .started?
                      @schedules.advance(id, nominal, following, schedule, fired: 1, last_nominal: nominal,
                        started_at: Time.utc.to_unix_ms, workflow_id: launched.workflow_id.try { |run| @schedules.tail_of(run) }, outcome: "started")
                    in .skipped?
                      @schedules.advance(id, nominal, following, schedule, skipped: 1, last_nominal: nominal, outcome: "skipped")
                    in .buffered?
                      held = st["buffered"]?
                      @schedules.advance(id, nominal, following, schedule, last_nominal: nominal,
                        skipped: held ? 1 : nil, buffer: held ? nil : nominal, outcome: held ? "skipped" : "buffered")
                    end
          break unless changed

          handled += 1
        end
        st = @schedules.state(id)
      end

      # Make sure what is left is due when it should be (the claim leased it ahead).
      if (left = @schedules.state(id)["next"]?.try(&.to_i64))
        redis.zadd(@schedules.due_key, schedule.due_at(left), id)
      end
      handled
    end
  end
end
