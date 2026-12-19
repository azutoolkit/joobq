require "json"

module JoobQPro::Workflows
  # What `Client#migrate` did: the replay of the run's history against the target definition, and whether the run
  # was moved onto it.
  struct Migration
    include JSON::Serializable

    getter replay : ReplayResult
    getter migrated : Bool
    getter from : String
    getter to : String
    # True when the run was also pinned to the workflow's current build (`migrate(repin: true)`).
    getter repinned : Bool = false

    def initialize(@replay, @migrated, @from, @to, @repinned = false)
    end

    # The same result with the replay's divergence redacted (see `Divergence#redacted`).
    def redacted : Migration
      Migration.new(replay.redacted, migrated, from, to, repinned)
    end
  end

  # Raised before a history is loaded for replay or migration when it is larger than the caller allows.
  class HistoryTooLarge < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-711"

    getter events : Int64
    getter estimated_bytes : Int64

    def initialize(@events, @estimated_bytes, message : String)
      super(message)
    end
  end

  # Raised by `Client#migrate` when the run's history kept changing under it (more than `MIGRATE_ATTEMPTS` replays).
  class MigrationConflict < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-713"
  end

  # Run-level operations that go beyond a single history: versioning (moving open runs onto new code),
  # continue-as-new chains, updates and replay.
  class Client
    MAX_CHAIN = 10_000
    # Defaults for `replay` / `migrate`: a history beyond either is refused (pass nil to lift the limit).
    REPLAY_MAX_EVENTS =     50_000_i64
    REPLAY_MAX_BYTES  = 33_554_432_i64 # 32 MiB, estimated from a sample of the events
    # A migration replays again only when the history grew meanwhile; this many replays at most.
    MIGRATE_ATTEMPTS = 3
    # Events measured (exactly, inside Redis) for the byte estimate; a longer history is judged by its newest ones.
    SIZE_SCAN = 5_000
    SIZE      = <<-LUA
      local n = redis.call('LLEN', KEYS[1])
      if n == 0 then return {0, 0} end
      local cap = tonumber(ARGV[1])
      local from = 0
      if n > cap then from = n - cap end
      local total, count = 0, 0
      local chunk = 500
      local at = from
      while at < n do
        local items = redis.call('LRANGE', KEYS[1], at, math.min(at + chunk, n) - 1)
        for i = 1, #items do total = total + #items[i] end
        count = count + #items
        at = at + chunk
      end
      return {n, math.floor(total / count * n)}
      LUA

    # The number of events in a run's history (exact) and an estimate of its size in bytes: the exact size of its
    # newest `SIZE_SCAN` events (all of them for a shorter history) scaled to the whole count. Nothing is
    # transferred, but the estimate can miss large events outside that window. The event count is the primary
    # guard; the byte figure is a second line of defence.
    def history_size(id : String) : {Int64, Int64}
      reply = @store.redis.eval(SIZE, [@store.key("hist", id)], [SIZE_SCAN.to_s]).as(Array)
      {reply[0].as(Int).to_i64, reply[1].as(Int).to_i64}
    end

    private def bounded_history(id : String, max_events : Int64?, max_bytes : Int64?) : Array(HistoryEvent)
      count, bytes = history_size(id)
      if (limit = max_events) && count > limit
        raise HistoryTooLarge.new(count, bytes, "history of #{id} has #{count} events (limit #{limit})")
      end
      if (limit = max_bytes) && bytes > limit
        raise HistoryTooLarge.new(count, bytes, "history of #{id} is about #{bytes} bytes (limit #{limit})")
      end
      @store.events(id, 0, Int32::MAX)
    end

    # The run that is open at the end of a continue-as-new chain starting at `id` (`id` itself for any other
    # run). A run that closed into a next run which does not exist yet (a crash) gets that run started.
    def current_run(id : String) : String
      current = id
      MAX_CHAIN.times do
        state = describe(current)
        return current unless state.status.continued_as_new?

        current = Continuations.ensure_started(@store, @definitions, state) || return current
      end
      current
    end

    # Every run of the chain `id` belongs to, oldest first.
    def runs(id : String) : Array(String)
      current = id # walk back to the oldest run that still exists (older ones may have been pruned)
      MAX_CHAIN.times do
        previous = describe(current).continued_from || break
        break unless @store.exists?(previous)

        current = previous
      end
      ids = [] of String
      MAX_CHAIN.times do
        ids << current
        state = @store.load(current).try(&.first) || break
        current = state.continued_to || break
      end
      ids
    end

    # Closes the open run `id` now and starts a fresh run of the same workflow (its latest registered definition)
    # whose input is `input`; the run's unconsumed signals go with it. Returns the new run's id, or nil when the
    # run is closed, is a child, or has activities in flight (wait for them, or cancel).
    def continue_as_new(id : String, input : JSON::Any? = nil) : String?
      raise WorkflowNotFound.new(id) unless @store.exists?(id)

      result = @store.modify(id) do |state, _|
        next if state.closed? || state.parent_id || !Continuations.quiescent?(state)

        Store::Change.new([Continuations.event(state, input || state.input)])
      end
      return unless result.try(&.ok?)

      Continuations.ensure_started(@store, @definitions, describe(id))
    end

    def continue_as_new(id : String, input) : String?
      continue_as_new(id, JSON.parse(input.to_json))
    end

    # Moves an open run onto `to` (default: the latest registered definition of its workflow) after replaying its
    # whole history against it: a run is only migrated when the new code would have made every decision the run
    # made (patch or gate what changed; see `Change`). `force` migrates regardless. The result says what the
    # replay found; nothing is changed when the run is closed or already on that definition.
    #
    # `max_events` / `max_bytes` refuse a history larger than that (HistoryTooLarge, before it is loaded; nil
    # lifts the limit). The replay runs outside the store's retry loop: it is repeated only if the history grew
    # while it ran, at most `MIGRATE_ATTEMPTS` times (then MigrationConflict).
    #
    # `repin` also moves the run onto the workflow's current build (see `BuildIds`) in the same append, when the
    # migration goes through: new code usually needs the new build's activities. Without it the run keeps its pin
    # (the migration is a decision about definitions, the pin about workers). A run already on that build, or a
    # workflow without a default build, is left as it is.
    def migrate(id : String, to : Definition? = nil, force : Bool = false,
                max_events : Int64? = REPLAY_MAX_EVENTS, max_bytes : Int64? = REPLAY_MAX_BYTES,
                repin : Bool = false) : Migration
      name = describe(id).name
      target = to ? register(to) : (@definitions.latest(name) || raise KeyError.new("workflow #{name} is not registered"))
      MIGRATE_ATTEMPTS.times do
        events = bounded_history(id, max_events, max_bytes)
        replayed = Workflows.replay(events, target)
        outcome : Migration? = nil
        stale = false
        repinned = false
        result = @store.modify(id) do |state, seq|
          # Every pass of the store's own retry starts from nothing: only the pass that was committed (or
          # deliberately skipped) counts.
          outcome = nil
          stale = false
          repinned = false
          if seq != events.size # the history grew since it was replayed: replay again
            stale = true
            next
          end
          outcome = Migration.new(replayed, false, state.def_hash, target.hash_id)
          next if state.closed? || (!replayed.ok? && !force)

          events = [] of HistoryEvent
          effects = [] of Effect::Any
          unless state.def_hash == target.hash_id
            events << HistoryEvent.build(EventType::DefinitionChanged, def_hash: target.hash_id, previous: state.def_hash)
          end
          pin = repin ? builds.resolve(name) : nil
          if pin && state.build_set != pin.set
            change = BuildIds.pin_change(target, state, pin)
            events.concat change.events
            effects.concat change.effects
            repinned = true
          end
          next if events.empty?

          Store::Change.new(events, effects)
        end
        raise WorkflowNotFound.new(id) if result.nil? && outcome.nil? && !stale
        next if stale
        if result && result.ok? # committed: the run really moved
          moved = outcome.not_nil!
          return Migration.new(replayed, true, moved.from, target.hash_id, repinned)
        elsif result.nil? # a decision not to migrate (closed, same definition, or the replay diverged)
          return outcome.not_nil!
        end
      end
      raise MigrationConflict.new("history of #{id} kept changing during #{MIGRATE_ATTEMPTS} replays; try again")
    end

    # Pins the open run `id` (the open run of its chain) to `build`'s set, or to its workflow's current build when
    # none is given, recorded in its history; the activities waiting for a worker are sent to the new set's
    # queue. This is the operator's statement that the build can carry the run (`migrate(repin: true)` checks the
    # definition first). Returns false when the run is closed. Raises BuildError when there is no build to pin to.
    #
    # `cascade` also re-pins the children the run is waiting for (and theirs), each to `build` or to its own workflow's
    # current build; without it a child keeps the build it was started on.
    def repin(id : String, build : String? = nil, cascade : Bool = false) : Bool
      run = current_run(id)
      state = describe(run)
      pin = build ? builds.pin_for(build) : (builds.resolve(state.name) || raise BuildError.new("workflow #{state.name} has no default build"))
      result = @store.modify(run) do |current, _|
        next if current.closed? || (current.build_set == pin.set && current.build_id == pin.id)

        BuildIds.pin_change(@definitions.for(current), current, pin)
      end
      moved = !result.nil? && result.ok?
      if cascade
        children = (@store.load(run).try(&.first) || state).steps.values.select { |s| s.kind == "child_workflow" && s.status.running? }
        children.each { |step| step.child_id.try { |child| repin(child, build, true) rescue nil } }
      end
      moved
    end

    # `repin` for every open run pinned to the set of `from` (a registered or retired build id is not needed: the
    # set id itself works too), onto `to` or each run's workflow default. Returns how many runs moved. Use it to
    # drain a build that is going away.
    def repin_pinned(from : String, to : String? = nil, limit : Int32 = 1000) : Int32
      set = builds.set_of(from) || from
      moved = 0
      builds.pinned_runs(set, limit).each do |run|
        moved += 1 if repin(run, to)
      rescue BuildError
        next
      end
      moved
    end

    # Replays the recorded history of `id` against `definition` (default: the latest registered definition of its
    # workflow, i.e. the code that is deployed now).
    #
    # `max_events` / `max_bytes` refuse a larger history with HistoryTooLarge before loading it (nil lifts the limit).
    def replay(id : String, definition : Definition? = nil, max_events : Int64? = REPLAY_MAX_EVENTS,
               max_bytes : Int64? = REPLAY_MAX_BYTES) : ReplayResult
      state = @store.load(id).try(&.first)
      return replay_archived(id, definition, max_events, max_bytes) unless state

      target = definition || @definitions.latest(state.name) || raise KeyError.new("workflow #{state.name} is not registered")
      Workflows.replay(bounded_history(id, max_events, max_bytes), target)
    end

    # A run that is no longer in Redis is replayed from the archive (WorkflowNotFound when that has no copy either;
    # ArchiveRedacted when the copy was redacted).
    private def replay_archived(id : String, definition : Definition?, max_events : Int64?, max_bytes : Int64?) : ReplayResult
      archived = @archive.try(&.read(id)) || raise WorkflowNotFound.new(id)
      raise ArchiveRedacted.new("the archived history of #{id} was redacted; it cannot be replayed") if archived.redacted

      events = archived.events
      if (limit = max_events) && events.size > limit
        raise HistoryTooLarge.new(events.size.to_i64, 0_i64, "history of #{id} has #{events.size} events (limit #{limit})")
      end
      if (limit = max_bytes) && (bytes = events.sum { |event| event.to_json.bytesize.to_i64 }) > limit
        raise HistoryTooLarge.new(events.size.to_i64, bytes, "history of #{id} is about #{bytes} bytes (limit #{limit})")
      end
      target = definition || @definitions.latest(archived.summary.name) || raise KeyError.new("workflow #{archived.summary.name} is not registered")
      Workflows.replay(events, target)
    end

    # Sends a validated, tracked request into a running workflow and waits for its answer. The run accepts or
    # rejects it (UpdateAccepted / UpdateRejected), then answers (UpdateCompleted). Reusing an `update_id` never
    # applies the update twice: the earlier outcome is returned (waiting for it if it is still running).
    # A continue-as-new chain is followed to its open run. Raises `UpdateTimeout` if no answer comes within
    # `timeout` (the update keeps running; ask again with the same id), `WorkflowNotFound` for an unknown id,
    # `EventTooLarge` (nothing written) when its event is over the store's `max_event_bytes`.
    def update(id : String, name : String, input = nil, update_id : String = UUID.random.to_s,
               timeout : Time::Span = 30.seconds) : UpdateOutcome
      raise ArgumentError.new("invalid update name #{name.inspect}") unless Definition.valid_id?(name)
      raise ArgumentError.new("invalid update id #{update_id.inspect}") unless Definition.valid_id?(update_id)

      run = current_run(id)
      json = JSON.parse(input.to_json)
      refused : UpdateOutcome? = nil
      begin
        @store.modify(run) do |state, _|
          next if state.updates.has_key?(update_id)      # idempotent: already recorded
          if carried = state.carried_updates[update_id]? # ... in an earlier run of the chain
            refused = UpdateOutcome.of(carried)
            next
          end

          definition = @definitions.for(state) || raise "unknown definition #{state.name}:#{state.def_hash}"
          rejection = Updates.rejection(definition, state, name, update_id, json)
          if state.closed?
            refused = UpdateOutcome.new(update_id, name, UpdateStatus::Rejected, reason: rejection.try(&.[0]), message: rejection.try(&.[1]))
            next
          end
          data = {update_id: update_id, name: name, input: json}
          event = if rejection
                    HistoryEvent.build(EventType::UpdateRejected, **data.merge({reason: rejection[0], message: rejection[1]}))
                  else
                    HistoryEvent.build(EventType::UpdateAccepted, **data)
                  end
          Store::Change.new([event])
        end
      rescue ex : EventTooLarge
        raise ex.naming("update #{name}")
      end
      raise WorkflowNotFound.new(run) unless refused || @store.exists?(run)
      return refused.not_nil! if refused

      await_update(run, update_id, name, timeout)
    end

    # The recorded outcome of an update, or nil while it is unknown. Looks through the continue-as-new chain `id`
    # belongs to (the update may have been applied in an earlier or a later run than `id`): `id`'s own run first,
    # then the chain from its newest run back, stopping at the first run that has a finished record (a run's own
    # record wins over one carried from its predecessor). An unfinished record is returned only if no run has a
    # finished one.
    def update_outcome(id : String, update_id : String) : UpdateOutcome?
      state = describe(id)
      pending : UpdateState? = nil
      lookup = ->(candidate : State) { candidate.updates[update_id]? || candidate.carried_updates[update_id]? }
      checked = ->(candidate : State) do
        found = lookup.call(candidate)
        pending ||= found if found
        found && found.closed? ? found : nil
      end
      if done = checked.call(state)
        return UpdateOutcome.of(done)
      end
      newer = [] of State
      cursor = state
      MAX_CHAIN.times do
        following = cursor.continued_to || break
        cursor = @store.load(following).try(&.first) || break
        newer << cursor
      end
      newer.reverse_each do |run|
        if done = checked.call(run)
          return UpdateOutcome.of(done)
        end
      end
      cursor = state
      MAX_CHAIN.times do
        previous = cursor.continued_from || break
        cursor = @store.load(previous).try(&.first) || break
        if done = checked.call(cursor)
          return UpdateOutcome.of(done)
        end
      end
      pending.try { |u| UpdateOutcome.of(u) }
    end

    private def await_update(run : String, update_id : String, name : String, timeout : Time::Span) : UpdateOutcome
      deadline = Time.instant + timeout
      loop do
        state = describe(run)
        update = state.updates[update_id]?
        return UpdateOutcome.of(update) if update && update.closed?
        if state.closed? # ended without answering (terminated): nothing more will come
          error = JSON.parse({type: "workflow_closed", message: "the workflow ended before the update finished", retryable: false}.to_json)
          return UpdateOutcome.new(update_id, name, UpdateStatus::Failed, error: error)
        end
        raise UpdateTimeout.new("update #{update_id} on #{run} not answered within #{timeout}") if Time.instant >= deadline

        sleep POLL
      end
    end
  end
end
