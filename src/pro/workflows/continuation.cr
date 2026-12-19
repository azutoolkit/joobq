require "json"

module JoobQPro::Workflows
  # Declarative continue-as-new: when the run would complete (or its history has grown past `max_events`, at a
  # moment nothing is in flight) it closes as `continued_as_new` and a fresh run of the same workflow starts, so
  # a workflow that loops forever never has an unbounded history.
  #
  # `input` is resolved against the closing run's context (`${input}`, `${steps.x.output}`, ...) and becomes the
  # next run's input. `when` is an expression that must be truthy to continue at completion (otherwise the run
  # completes normally); `max_runs` ends the chain after that many runs (the last run completes normally).
  struct ContinuePolicy
    include JSON::Serializable

    getter input : JSON::Any = JSON::Any.new("${input}")
    @[JSON::Field(key: "when")]
    getter condition : String?
    getter max_events : Int32?
    getter max_runs : Int32?
    # Which build the next run is pinned to: the chain's own (`Pinned`, the default) or the workflow's current
    # default (`Upgrade`: a chain that loops forever moves to the new build at each run boundary).
    @[JSON::Field(ignore_serialize: build.pinned?)]
    getter build : BuildPolicy = BuildPolicy::Pinned

    # A run with `steps` steps writes about three events per step (scheduled, started, completed) plus its start and
    # end, so `max_events` below this would end runs before they can finish. Retries, signals and updates add more:
    # keep `max_events` well above it.
    def self.min_events(steps : Int32) : Int32
      steps * 3 + 2
    end

    def initialize(@input = JSON::Any.new("${input}"), @condition = nil, @max_events = nil, @max_runs = nil,
                   @build = BuildPolicy::Pinned)
    end
  end

  module Continuations
    RUN_SEPARATOR = "--r"
    # Moves a schedule's `running_id` from a run to its successor (only when it still points at that run).
    FOLLOW = <<-LUA
      if redis.call('HGET', KEYS[1], 'running_id') == ARGV[1] then redis.call('HSET', KEYS[1], 'running_id', ARGV[2]) end
      return 1
      LUA
    # How many update outcomes a run passes on to its successor (the most recent ones).
    MAX_CARRIED_UPDATES = 100

    # Id of the run that follows `state`: `<root>--r<n>` (valid as a workflow id).
    def self.next_id(state : State) : String
      "#{root_of(state)}#{RUN_SEPARATOR}#{state.run + 1}"
    end

    # The id of the chain's first run. A run recorded before chains existed has none: it is its own root.
    def self.root_of(state : State) : String
      state.root_id.empty? ? state.workflow_id : state.root_id
    end

    # The WorkflowContinuedAsNew event for `state`: the next run's id and input, and the signals nothing has
    # consumed yet (they travel with it, so none is lost).
    def self.event(state : State, input : JSON::Any) : HistoryEvent
      carried = state.signals.flat_map do |name, payloads|
        payloads.map { |payload| {name: name, payload: payload} }
      end
      updates = (state.carried_updates.values + state.updates.values).last(MAX_CARRIED_UPDATES).map { |u| JSON::Any.new(u.carry) }
      HistoryEvent.build(EventType::WorkflowContinuedAsNew, new_run_id: next_id(state), name: state.name,
        input: input, signals: carried, run: state.run + 1, root_id: root_of(state), updates: updates)
    end

    # Nothing in flight that closing the run would orphan.
    def self.quiescent?(state : State) : Bool
      !state.compensating && !state.cancel_requested &&
        state.steps.values.none? { |s| (s.kind == "activity" || s.kind == "child_workflow") && (s.status.scheduled? || s.status.running?) } &&
        state.update_steps.values.none? { |s| s.status.scheduled? || s.status.running? } &&
        state.compensations.values.none? { |s| s.status.scheduled? || s.status.running? } &&
        state.scopes.values.none?(&.status.cancelling?)
    end

    # Starts the run `closed` continued into, if it does not exist yet (idempotent: a crash between closing
    # and starting is healed by whoever sees the closed run next). Returns the next run's id.
    def self.ensure_started(store : Store, definitions : DefinitionCache, closed : State,
                            now : Int64 = Time.utc.to_unix_ms) : String?
      data = closed.continuation.try(&.as_h?) || return
      new_id = closed.continued_to || return
      if store.exists?(new_id)
        follow_schedule(store, closed, new_id)
        return new_id
      end

      # The successor keeps what the chain is about: the search attributes (including the schedule's own) and the
      # schedule origin. Both indexes are marked first, so a crash before they are written is repaired.
      visibility = Visibility.new(store)
      visibility.mark(new_id)
      visibility.mark(closed.workflow_id)
      definition = definitions.latest(closed.name) || definitions.for(closed) || raise "unknown definition #{closed.name}"
      upgrade = definition.continue_as_new.try(&.build.upgrade?)
      builds = BuildIds.new(store)
      pin = upgrade ? builds.resolve(closed.name) : BuildPin.of(closed)
      # a chain kept on its build whose set was retired while the run was closing moves to the current build
      pin = builds.resolve(closed.name) if pin && !upgrade && !builds.set_known?(pin.set)
      store.start_continuation(definition, new_id, data["input"]? || JSON::Any.new(nil), closed.workflow_id,
        root_of(closed), closed.run + 1, data["signals"]?.try(&.as_a?) || [] of JSON::Any, now,
        closed.search_attributes, closed.schedule, data["updates"]?.try(&.as_a?), pin)
      # The superseded run leaves the search indexes, so a query finds the chain's current run only.
      visibility.reindex(new_id)
      visibility.reindex(closed.workflow_id)
      follow_schedule(store, closed, new_id)
      new_id
    end

    # A schedule remembers the run it started (`running_id`). When that run continues as new, the pointer moves to
    # the successor, so the schedule keeps finding the open run of its chain after the first runs are pruned.
    # Idempotent: repeated for a successor that already exists, it repairs a crash between start and pointer.
    def self.follow_schedule(store : Store, closed : State, new_id : String) : Nil
      origin = closed.schedule || return
      schedule_id = origin["schedule_id"]?.try(&.as_s?) || return
      key = store.key("sched", "st", schedule_id)
      # Read first: polling a chain whose pointer is already right costs one HGET, not a script.
      return unless store.redis.hget(key, "running_id") == closed.workflow_id

      store.redis.eval(FOLLOW, [key], [closed.workflow_id, new_id])
      nil
    end

    # The last run of the chain that exists, starting from `id` (which is `id` itself for a run that did not
    # continue, or whose successor is not started yet). Does not start anything.
    def self.tail(store : Store, id : String) : String
      current = id
      Client::MAX_CHAIN.times do
        state = store.load(current).try(&.first) || return current
        following = state.continued_to || return current
        return current unless store.exists?(following)

        current = following
      end
      current
    end
  end

  class Store
    # Creates the next run of a continue-as-new chain: a fresh history that begins with the carried input and
    # the carried signals. False when it already exists.
    def start_continuation(definition : Definition, id : String, input : JSON::Any, continued_from : String,
                           root_id : String, run : Int32, signals : Array(JSON::Any),
                           now : Int64 = Time.utc.to_unix_ms, search_attributes : Hash(String, JSON::Any)? = nil,
                           schedule : JSON::Any? = nil, updates : Array(JSON::Any)? = nil,
                           build : BuildPin? = nil) : Bool
      save_definition(definition)
      started = HistoryEvent.build(EventType::WorkflowStarted, ts: now, workflow_id: id, name: definition.name,
        def_hash: definition.hash_id, input: input, parent_id: nil, continued_from: continued_from,
        root_id: root_id, run: run)
      if (search_attributes && !search_attributes.empty?) || schedule || (updates && !updates.empty?) || build
        fields = started.data.as_h.dup
        BuildIds.record(fields, build)
        fields["carried_updates"] = JSON::Any.new(updates) if updates && !updates.empty?
        fields["search_attributes"] = JSON::Any.new(search_attributes) if search_attributes && !search_attributes.empty?
        fields["schedule"] = schedule if schedule
        started = HistoryEvent.new(started.type, JSON::Any.new(fields), ts: now)
      end
      events = [started]
      signals.each do |signal|
        events << HistoryEvent.build(EventType::SignalReceived, ts: now, name: signal["name"].as_s, payload: signal["payload"]?)
      end
      timeout = definition.timeout_ms.try { |ms| [Effect::Deadline.new("", 0, DeadlineKind::WorkflowTimeout, now + ms)] of Effect::Any }
      commit(id, State.new, 0_i64, Change.new(events, timeout || [] of Effect::Any),
        starting: Starting.new(definition.name, definition.hash_id, nil), now: now).ok?
    end
  end
end
