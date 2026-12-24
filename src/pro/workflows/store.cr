require "json"

module JoobQPro::Workflows
  class ConflictError < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-712"
  end

  # Persistence for workflow histories. The history list is the source of truth;
  # writes run in one Lua script with sequence checks and key-type preflight.
  # Redis isolates scripts but does not roll back runtime failures: persistence,
  # restricted key access and reconciliation remain part of the delivery contract.
  #
  # `Store.new(redis, namespace: "acme")` scopes every workflow key of the store to that tenant (see `Namespace`):
  # the same workflow ids may exist in two namespaces on one Redis. The `Client`, `Schedules`, `BuildIds` and
  # `Visibility` built on a store take its namespace; none has an option of its own. Without a `namespace:` (or
  # with "default") the keys are the ones earlier versions wrote, so nothing needs migrating.
  #
  # A Worker, Reconciler, Schedules and BuildIds on a named store work in that namespace only: the activity, build-set
  # and task queues and the task-queue wake-up channel are the namespace's (`Namespace#queue`, `#build_queue`,
  # `#task_queue`, `#activity_channel`; `#scope` is the value), and an ActivityJob of another namespace is refused.
  # Still shared by every namespace: the event stream and channel the store announces to, the archive, and JoobQ's own
  # global keys (the dead-letter set). `Runtime.store` is the default namespace's: pass `store:` for a named one.
  class Store
    # The default namespace's prefix; a store's own is `#prefix`.
    PREFIX         = "joobq_pro:wf:"
    SNAPSHOT_EVERY =     50
    CONFLICT_TRIES =     60
    LEASE_MS       = 15_000
    WAKE_BUMP_MS   = 30_000
    # When a run whose lease another orchestrator held is looked at again.
    LEASE_RETRY_MS = 100

    # Where a guarded write that was dropped (the run is gone) is noted, at debug level.
    GuardLog = ::Log.for("workflows.store")

    APPEND       = {{ read_file("#{__DIR__}/lua/append.lua") }}
    CLAIM        = {{ read_file("#{__DIR__}/lua/claim_due.lua") }}
    SETTLE       = {{ read_file("#{__DIR__}/lua/settle_ready.lua") }}
    ZADD_IF_RUN  = {{ read_file("#{__DIR__}/lua/zadd_if_run.lua") }}
    SET_IF_RUN   = {{ read_file("#{__DIR__}/lua/set_if_run.lua") }}
    ACQUIRE      = {{ read_file("#{__DIR__}/lua/acquire_lease.lua") }}
    NOTE_FAILURE = "local n = redis.call('INCR', KEYS[1]); redis.call('EXPIRE', KEYS[1], ARGV[1]); return n"
    RELEASE      = {{ read_file("#{__DIR__}/lua/release_lease.lua") }}

    enum Code
      Ok
      Exists
      Missing
      Closed
      SeqConflict
      Capped
    end

    record Appended, code : Code, seq : Int64 do
      def ok? : Bool
        code.ok?
      end
    end

    # Identity of a workflow being created.
    record Starting, name : String, def_hash : String, parent_id : String?

    # What a `modify` block asks to commit.
    # `count` names a field of the stats hash the change increments in the same step, only if it lands.
    record Change, events : Array(HistoryEvent), effects : Array(Effect::Any) = [] of Effect::Any, wake : Bool = true,
      count : String? = nil

    getter redis : Redis::PooledClient
    getter namespace : String
    getter prefix : String
    # The namespace as a value: it names the activity queues and channel too (`Namespace#queue`, ...).
    getter scope : Namespace

    # With `announce`, every appended event and status change is also written to the JoobQ event stream and
    # channel (what the console follows), atomically with the append. Turn it off where nothing watches.
    # An event whose JSON is longer than `announce_limit` bytes is announced in its `HistoryEvent#trimmed`
    # form (the stored history keeps it whole), so the shared, count-capped stream cannot fill with payloads.
    def initialize(@redis : Redis::PooledClient = JoobQ::RedisStore.instance.redis, @announce : Bool = true,
                   @announce_limit : Int32 = HistoryEvent::ANNOUNCE_BYTES,
                   @max_history_events : Int64? = MAX_HISTORY_EVENTS, @max_event_bytes : Int32? = MAX_EVENT_BYTES,
                   namespace : String? = nil)
      @scope = Namespace.new(namespace)
      @namespace = @scope.name
      @prefix = @scope.prefix
      if (bytes = @max_event_bytes) && bytes < MIN_EVENT_BYTES
        raise ArgumentError.new("max_event_bytes must be nil or at least #{MIN_EVENT_BYTES}, got #{bytes}")
      end
    end

    # ---- keys ---------------------------------------------------------------

    def key(*parts) : String
      @prefix + parts.join(':')
    end

    private def hist(id) : String
      key("hist", id)
    end

    private def meta(id) : String
      key("meta", id)
    end

    # ---- definitions ----------------------------------------------------------

    def save_definition(definition : Definition) : Nil
      @redis.set(key("def", definition.name, definition.hash_id), definition.to_json)
    end

    # Saves the definition and makes it what `latest_definition` returns. Only
    # registration does this, so a process running older code that merely starts
    # a run cannot roll the pointer back during a rolling deploy.
    def publish_definition(definition : Definition) : Nil
      save_definition(definition)
      @redis.set(key("def", definition.name, "latest"), definition.hash_id)
    end

    # The newest definition registered under `name` by any process.
    def latest_definition(name : String) : Definition?
      @redis.get(key("def", name, "latest")).try { |hash| definition(name, hash) }
    end

    def definition(name : String, hash : String) : Definition?
      @redis.get(key("def", name, hash)).try { |json| Definition.from_json(json) }
    end

    # ---- reading --------------------------------------------------------------

    # Current state and the sequence number it reflects; nil for unknown ids.
    def load(id : String) : {State, Int64}?
      snapshot = @redis.get(key("snap", id)).try { |json| Snapshot.from_json(json) }
      from = snapshot ? snapshot.seq : 0_i64
      tail = events(id, from, Int32::MAX)
      return if snapshot.nil? && tail.empty?

      state = snapshot ? snapshot.state : State.new
      tail.each { |event| state.apply(event) }
      save_snapshot(id, state) if tail.size >= SNAPSHOT_EVERY
      {state, state.seq}
    end

    # Events after `after_seq`, oldest first.
    def events(id : String, after_seq : Int64 = 0, limit : Int32 = 200) : Array(HistoryEvent)
      stop = limit == Int32::MAX ? -1_i64 : after_seq + limit - 1
      sequenced(@redis.lrange(hist(id), after_seq, stop), after_seq)
    end

    # True while the run exists: its meta hash has a `status` (the definition `append.lua` uses). A hash holding
    # only a `wake` count, which an old version could leave behind for a retired run, does not count.
    def exists?(id : String) : Bool
      @redis.hexists(meta(id), "status") == 1
    end

    # Workflow ids newest first, optionally narrowed to one status.
    def ids(status : WorkflowStatus? = nil, offset : Int32 = 0, limit : Int32 = 50) : Array(String)
      set = status ? key("idx", "status", status.to_s.underscore) : key("idx", "all")
      @redis.zrevrange(set, offset, offset + limit - 1).map(&.to_s)
    end

    def count(status : WorkflowStatus? = nil) : Int64
      @redis.zcard(status ? key("idx", "status", status.to_s.underscore) : key("idx", "all"))
    end

    # ---- writing ----------------------------------------------------------------

    # Starts a workflow; returns false when the id already exists (idempotent).
    #
    # `search_attributes` (already normalized, see Visibility) and `schedule` (what started the run) are recorded
    # in the WorkflowStarted event when given. `capped` (`Client#start`) raises `EventTooLarge` before anything is
    # written when that event is over `max_event_bytes`; a run's starting write is otherwise exempt.
    def start(definition : Definition, id : String, input : JSON::Any, parent_id : String? = nil,
              now : Int64 = Time.utc.to_unix_ms, search_attributes : Hash(String, JSON::Any)? = nil,
              schedule : JSON::Any? = nil, build : BuildPin? = nil, capped : Bool = false) : Bool
      started = HistoryEvent.build(EventType::WorkflowStarted, ts: now, workflow_id: id, name: definition.name,
        def_hash: definition.hash_id, input: input, parent_id: parent_id)
      if (search_attributes && !search_attributes.empty?) || schedule || build
        fields = started.data.as_h.dup
        fields["search_attributes"] = JSON::Any.new(search_attributes) if search_attributes && !search_attributes.empty?
        fields["schedule"] = schedule if schedule
        BuildIds.record(fields, build)
        started = HistoryEvent.new(started.type, JSON::Any.new(fields), ts: now)
      end
      refuse_oversized(started.with_seq(1_i64).to_json) if capped
      save_definition(definition)
      timeout = definition.timeout_ms.try { |ms| [Effect::Deadline.new("", 0, DeadlineKind::WorkflowTimeout, now + ms)] of Effect::Any }
      result = commit(id, State.new, 0_i64, Change.new([started], timeout || [] of Effect::Any),
        starting: Starting.new(definition.name, definition.hash_id, parent_id), now: now)
      result.ok?
    end

    # Appends `change.events` after `seq` (which `state` reflects) together with
    # their effects. Fails with SeqConflict if someone else appended first.
    def commit(id : String, state : State, seq : Int64, change : Change,
               starting : Starting? = nil, now : Int64 = Time.utc.to_unix_ms) : Appended
      events = change.events.map_with_index { |event, i| event.with_seq(seq + 1 + i) }
      after = State.from_json(state.to_json)
      events.each { |event| after.apply(event) }
      stored = events.map(&.to_json)
      pinned_from, pinned_to, pinned_set = pin_index(state, after)

      run(id, Command.new(
        id: id, expected_seq: seq, now: now, status: after.status.to_s.underscore,
        closed: after.closed?, wake: change.wake, status_index: key("idx", "status") + ":",
        events: stored, announced: announced(events, stored), dispatch: dispatches(id, change.effects, after),
        timers: timers(id, change.effects), deadlines: deadlines(id, change.effects),
        drop_deadlines: closed_deadlines(id, events),
        init: !starting.nil?, name: starting.try(&.name), def_hash: starting.try(&.def_hash),
        parent_id: starting.try(&.parent_id), announce: @announce,
        pinned_from: pinned_from, pinned_to: pinned_to,
        pinned_known: pinned_set ? BuildIds.known_key(self) : nil, pinned_set: pinned_set,
        stats: change.count ? key("stats") : nil, count: change.count))
    end

    # The runs pinned to each build set are an index (a Redis set of run ids per set) kept in the same script
    # as the append: a run is in the set of its pin while it is open. Returns the keys to leave and to join.
    private def pin_index(before : State, after : State) : {String?, String?, String?}
      from = before.build_set
      to = after.closed? ? nil : after.build_set
      return {nil, nil, nil} if from == to

      {from.try { |set| BuildIds.pinned_key(self, set) }, to.try { |set| BuildIds.pinned_key(self, set) }, to}
    end

    # Appends events that do not depend on the current state (a signal, say), so
    # concurrent callers never conflict. The workflow's status is left unchanged.
    def append_blind(id : String, events : Array(HistoryEvent), wake : Bool = true,
                     now : Int64 = Time.utc.to_unix_ms) : Appended
      stored = events.map(&.to_json)
      run(id, Command.new(id: id, expected_seq: -1_i64, now: now, wake: wake, status_index: key("idx", "status") + ":",
        events: stored, announced: announced(events, stored), announce: @announce))
    end

    # Optimistic update: loads the state, lets the block decide, commits, and
    # retries from a fresh load when another writer got in between. The block
    # returns nil to do nothing (e.g. a stale activity result).
    def modify(id : String, & : State, Int64 -> Change?) : Appended?
      CONFLICT_TRIES.times do
        state, seq = load(id) || return
        change = yield(state, seq) || return
        result = commit(id, state, seq, change)
        return result unless result.code.seq_conflict?

        sleep Random.rand(1..8).milliseconds # jitter, so competing writers spread out
      end
      raise ConflictError.new("workflow #{id}: too many concurrent writers")
    end

    # ---- scheduling -----------------------------------------------------------------

    # Workflows that need a decision, leased so a crash makes them due again.
    def claim_ready(limit : Int32 = 10, now : Int64 = Time.utc.to_unix_ms) : Array(String)
      claim(key("ready"), limit, now, WAKE_BUMP_MS)
    end

    def wake(id : String, now : Int64 = Time.utc.to_unix_ms) : Nil
      zadd_if_run(id, key("ready"), now.to_s, id, "")
    end

    def wake_unless_waiting(id : String, now : Int64 = Time.utc.to_unix_ms) : Nil
      zadd_if_run(id, key("ready"), now.to_s, id, "NX")
    end

    # For a run claimed while another orchestrator held its lease. `claim_ready` put it `WAKE_BUMP_MS` ahead, and
    # the holder may be done with it already, so without this nobody looks at the run until then. An earlier wake-up
    # stays; when the holder has dropped the entry, the one added here costs an empty pass.
    def wake_after_lease(id : String, now : Int64 = Time.utc.to_unix_ms) : Nil
      zadd_if_run(id, key("ready"), (now + LEASE_RETRY_MS).to_s, id, "LT")
    end

    def drop_ready(id : String) : Nil
      @redis.zrem(key("ready"), id)
    end

    # Drops the ready entry if nothing was appended since `seq`, else re-wakes it.
    def settle(id : String, seq : Int64, wake_mark : String, now : Int64 = Time.utc.to_unix_ms) : Nil
      if @redis.eval(SETTLE, [key("ready"), meta(id)], [id, seq.to_s, now.to_s, wake_mark]) == 0
        GuardLog.debug &.emit("Settled a run that is gone", workflow: id)
      end
    end

    # Counts wake-ups that do not advance `seq` (a child closing); read it before
    # loading and hand it to `settle` so such a wake-up is never lost.
    def wake_mark(id : String) : String
      @redis.hget(meta(id), "wake") || "0"
    end

    def claim_timers(limit : Int32 = 100, now : Int64 = Time.utc.to_unix_ms) : Array(String)
      claim(key("timers"), limit, now, LEASE_MS)
    end

    def claim_deadlines(limit : Int32 = 100, now : Int64 = Time.utc.to_unix_ms) : Array(String)
      claim(key("deadlines"), limit, now, LEASE_MS)
    end

    def drop_timer(member : String) : Nil
      @redis.zrem(key("timers"), member)
    end

    def drop_deadline(member : String) : Nil
      @redis.zrem(key("deadlines"), member)
    end

    def add_deadline(workflow_id : String, step_id : String, attempt : Int32, kind : DeadlineKind, at : Int64) : Nil
      zadd_if_run(workflow_id, key("deadlines"), at.to_s, deadline_member(workflow_id, step_id, attempt, kind), "")
    end

    # ---- leases -------------------------------------------------------------------------

    # True when this owner now holds the lease on `id`.
    def acquire(id : String, owner : String) : Bool
      @redis.eval(ACQUIRE, [key("lease", id)], [LEASE_MS.to_s, owner]) == 1
    end

    def release(id : String, owner : String) : Nil
      @redis.eval(RELEASE, [key("lease", id)], [owner])
    end

    # Counts consecutive failures to decide a workflow; resets itself after a quiet period.
    def note_decide_failure(id : String) : Int64
      @redis.eval(NOTE_FAILURE, [key("poison", id)], ["300"]).as(Int64)
    end

    def clear_decide_failures(id : String) : Nil
      @redis.del(key("poison", id))
    end

    # ---- encoding of timer / deadline members ------------------------------------------------

    def timer_member(workflow_id : String, timer_id : String) : String
      "#{workflow_id}|#{timer_id}"
    end

    def deadline_member(workflow_id : String, step_id : String, attempt : Int32, kind : DeadlineKind) : String
      "#{workflow_id}|#{step_id}|#{attempt}|#{kind.wire}"
    end

    def parse_timer(member : String) : {String, String}
      workflow_id, timer_id = member.split('|', 2)
      {workflow_id, timer_id}
    end

    def parse_deadline(member : String) : {String, String, Int32, DeadlineKind}
      workflow_id, step_id, attempt, kind = member.split('|', 4)
      {workflow_id, step_id, attempt.to_i, DeadlineKind.from_wire(kind)}
    end

    # The argument of append.lua. Nil fields are omitted from the JSON, which is
    # what the script expects (a JSON null would arrive as a truthy Lua value).
    private struct Command
      include JSON::Serializable

      getter id : String
      getter expected_seq : Int64
      getter now : Int64
      getter status_index : String
      getter events : Array(String)
      getter status : String?
      getter closed : Bool = false
      getter wake : Bool = true
      getter dispatch = [] of NamedTuple(queue: String, list: String, payload: String, notify: String?)
      getter timers = [] of NamedTuple(member: String, at: Int64)
      getter deadlines = [] of NamedTuple(member: String, at: Int64)
      getter drop_deadlines = [] of String
      getter init : Bool = false
      getter name : String?
      getter def_hash : String?
      getter parent_id : String?
      getter announce : Bool = false
      getter announced = [] of String # parallel to `events`; "" = announce the stored string
      getter pinned_from : String?    # set of run ids the workflow leaves / joins (build pin index)
      getter pinned_to : String?
      getter pinned_known : String? # the registry's set of known build sets, and the set id to add to it
      getter pinned_set : String?
      getter stream : String = JoobQ::RedisEventSink::STREAM
      getter live : String = JoobQ::RedisEventSink::LIVE
      getter stream_max : Int32 = JoobQ::RedisEventSink::MAX_LEN
      property max_seq : Int64? = nil # refuse (capped) an open, non-closing write that would pass it
      getter stats : String?          # a hash whose `count` field is incremented once the write lands
      getter count : String?

      def initialize(@id, @expected_seq, @now, @status_index, @events, @status = nil, @closed = false, @wake = true,
                     @dispatch = [] of NamedTuple(queue: String, list: String, payload: String, notify: String?),
                     @timers = [] of NamedTuple(member: String, at: Int64),
                     @deadlines = [] of NamedTuple(member: String, at: Int64),
                     @drop_deadlines = [] of String, @init = false, @name = nil, @def_hash = nil, @parent_id = nil,
                     @announce = false, @announced = [] of String, @pinned_from = nil, @pinned_to = nil,
                     @pinned_known = nil, @pinned_set = nil, @stats = nil, @count = nil)
      end
    end

    # A history position is its sequence number; events are stored without one so
    # state-independent appends need no coordination.
    private def sequenced(raw : Array, from : Int64) : Array(HistoryEvent)
      raw.map_with_index { |json, i| HistoryEvent.from_json(json.to_s).with_seq(from + 1 + i) }
    end

    private struct Snapshot
      include JSON::Serializable

      getter seq : Int64
      getter state : State

      def initialize(@seq, @state)
      end
    end

    private def save_snapshot(id : String, state : State) : Nil
      if @redis.eval(SET_IF_RUN, [meta(id), key("snap", id)], [Snapshot.new(state.seq, state).to_json]) == 0
        GuardLog.debug &.emit("Dropped a snapshot write for a run that is gone", workflow: id)
      end
    end

    # Writes to a scheduling zset only while the run exists, so a late write (the run was retired after the caller
    # read it) cannot bring a deleted run back.
    private def zadd_if_run(id : String, zset : String, score : String, member : String, mode : String) : Nil
      if @redis.eval(ZADD_IF_RUN, [meta(id), zset], [score, member, mode]) == 0
        GuardLog.debug &.emit("Dropped a scheduling write for a run that is gone", workflow: id, set: zset)
      end
    end

    private def claim(set : String, limit : Int32, now : Int64, lease_ms : Int32) : Array(String)
      @redis.eval(CLAIM, [set], [now.to_s, limit.to_s, lease_ms.to_s]).as(Array).map(&.to_s)
    end

    # What to announce for each event: nothing different ("") unless it is over the limit.
    private def announced(events : Array(HistoryEvent), stored : Array(String)) : Array(String)
      return [] of String unless @announce

      events.zip(stored).map do |(event, json)|
        next "" if json.bytesize <= @announce_limit

        slim = event.trimmed(@announce_limit).to_json
        slim == json ? "" : slim # nothing could be left out: do not send the same text twice
      end
    end

    private def run(id : String, command : Command) : Appended
      refuse_oversized(command)
      command.max_seq = @max_history_events
      keys = [hist(id), meta(id), key("ready"), key("timers"), key("deadlines"), key("idx", "all")]
      reply = @redis.eval(APPEND, keys, [command.to_json]).as(Array)
      result = Appended.new(Code.parse(reply[0].to_s.camelcase), reply[1].as(Int64))
      fail_capped(id, result.seq) if result.code.capped?
      Prometheus::WORKFLOW_CONFLICTS.inc if result.code.seq_conflict?
      result
    end

    # Activities of a pinned run travel on its build set's queue, the rest on the shared one. `queue` is the queue's name
    # (what a task queue's wake-up message carries), `list` the Redis list JoobQ keeps its waiting jobs in.
    #
    # Compensations are the exception when no worker of the pinned build is alive: a cancelled or timed-out run
    # must be able to unwind, so they go to the shared queue (and run on any build; see ActivityRunner).
    private def dispatches(id : String, effects, after : State)
      pin = BuildPin.of(after)
      dispatching = effects.compact_map(&.as?(Effect::Dispatch))
      unserved = pin && dispatching.any? { |d| d.kind == "compensation" && d.task_queue.nil? } && BuildIds.new(self).workers(pin.set) == 0
      dispatching.map do |d|
        target = unserved && d.kind == "compensation" ? nil : pin
        # A definition's own task queue wins over the build set's: its workers are not Crystal workers of a build.
        # The job still carries the pin, so only the attempt the run expects may start.
        if remote = d.task_queue
          queue = @scope.task_queue(remote)
          job = ActivityJob.from(id, d, target, @scope)
          job.queue = queue # the list it is on, which the job's own `queue` must name
          {queue: queue, list: JoobQ::Keys.queue(queue), payload: job.to_json, notify: @scope.activity_channel}
        else
          queue = target ? target.queue(@scope) : @scope.queue
          {queue: queue, list: JoobQ::Keys.queue(queue), payload: ActivityJob.from(id, d, target, @scope).to_json, notify: nil}
        end
      end
    end

    private def timers(id : String, effects)
      effects.compact_map(&.as?(Effect::Timer)).map { |t| {member: timer_member(id, t.timer_id), at: t.fire_at} }
    end

    private def deadlines(id : String, effects)
      effects.compact_map(&.as?(Effect::Deadline)).map do |d|
        {member: deadline_member(id, d.step_id, d.attempt, d.kind), at: d.at}
      end
    end

    # Deadlines that no longer matter once a step starts, finishes, fails or times out.
    private def closed_deadlines(id : String, events : Array(HistoryEvent)) : Array(String)
      events.flat_map do |e|
        kinds = case e.type
                when .step_started? then [DeadlineKind::ScheduleToStart]
                when .step_completed?, .step_failed?, .step_timed_out?, .step_cancelled?
                  DeadlineKind.values - [DeadlineKind::WorkflowTimeout, DeadlineKind::ScopeTimeout]
                when .scope_completed?, .scope_cancelled? then [DeadlineKind::ScopeTimeout]
                else                                           [] of DeadlineKind
                end
        next kinds.map { |kind| deadline_member(id, e.data["scope_id"].as_s, 0, kind) } if e.type.scope_completed? || e.type.scope_cancelled?

        kinds.map { |kind| deadline_member(id, e.step_id.to_s, e.attempt || 1, kind) }
      end
    end
  end
end
