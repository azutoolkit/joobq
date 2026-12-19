require "json"

module JoobQPro::Workflows
  # Raise from an activity to fail the step without any further attempts. Core's `JoobQ::NonRetryableError` (which
  # this is) does the same, so one exception class stops retries in a plain job and in an activity alike.
  class NonRetryableError < ::JoobQ::NonRetryableError; end

  # Process-wide wiring that joobq-created ActivityJobs need (they are built from
  # JSON, so they cannot be handed their dependencies).
  #
  # The store is the default namespace's only: a named namespace's activities always get theirs passed (`Worker`
  # does, `RemoteActivities` takes `store:`), so the last store assigned here can never serve another namespace's.
  # Like any class variable it is not synchronized (as before): assign it once, at start-up.
  module Runtime
    class_getter! store : Store

    def self.store=(store : Store) : Store
      unless store.scope.default?
        raise ArgumentError.new("Runtime.store is the default namespace's store, not #{store.namespace.inspect}'s: pass store: to RemoteActivities and ActivityContext")
      end
      @@store = store
    end
  end

  # Handed to a running activity.
  class ActivityContext
    getter workflow_id : String
    getter step_id : String
    getter attempt : Int32

    # The build set the run is pinned to and the build that was current when it was pinned; nil for a run
    # that is not pinned to a build.
    getter build_set : String?
    getter build_id : String?

    # `namespace` is the run's (a job's `namespace_name`); a `store` of another namespace is refused, and so is leaving
    # `store` out for a named one (it would be `Runtime.store`, the default namespace's).
    def initialize(@workflow_id, @step_id, @attempt, @heartbeat_ms : Int64?, @build_set = nil, @build_id = nil,
                   *, @store : Store = Runtime.store, namespace : String = Namespace::DEFAULT)
      NamespaceMismatch.check!(namespace, @store)
    end

    # Stable across attempts: use it to make external side effects idempotent.
    def dedupe_key : String
      "#{workflow_id}:#{step_id}"
    end

    # Tells the engine the activity is alive; extends its heartbeat deadline.
    def heartbeat : Nil
      return unless ms = @heartbeat_ms

      @store.add_deadline(workflow_id, step_id, attempt, DeadlineKind::Heartbeat, Time.utc.to_unix_ms + ms)
    end

    # Sets (and removes) search attributes on this activity's workflow, recorded in its history. See
    # `Client#upsert_search_attributes`.
    def upsert_search_attributes(set = nil, remove : Array(String) = [] of String) : Bool
      values = set.nil? ? {} of String => JSON::Any : JSON.parse(set.to_json).as_h
      Visibility.new(@store).upsert(workflow_id, values, remove)
    end

    # True once the workflow was cancelled or terminated, or the cancellation scope this step belongs to was
    # cancelled; long activities should stop. A step of a `non_cancellable` scope only sees the workflow end.
    def cancel_requested? : Bool
      state, _ = @store.load(workflow_id) || return true
      step = state.step(step_id)
      return state.closed? if step.shielded
      return true if step.scope.try { |id| state.scopes[id]?.try(&.cancelled_or_cancelling?) }

      state.cancel_requested || state.closed?
    end
  end

  # Name -> implementation of every activity this process can run.
  module Activities
    alias Handler = Proc(JSON::Any, ActivityContext, JSON::Any)

    @@handlers = {} of String => Handler
    @@lock = Sync::Mutex.new

    def self.register(name : String, &handler : Handler) : Nil
      @@lock.synchronize do
        if @@dsl_types.has_key?(name)
          raise DefinitionError.new("activity #{name}: a typed DSL binding already owns this name; choose a distinct alias")
        end
        @@activity_types.delete(name)
        @@handlers[name] = handler
      end
    end

    def self.fetch(name : String) : Handler
      # Retryable: during a rolling deploy an older worker may pull a job it cannot run yet.
      @@lock.synchronize { @@handlers[name]? } || raise "no activity registered as #{name}"
    end
  end

  # Registers a class whose `perform(input : In, ctx : ActivityContext)` returns
  # something JSON-serializable. The input type is read from the signature.
  macro register_activity(klass, name = nil)
    {% perform = klass.resolve.methods.find { |m| m.name == "perform" } %}
    {% raise "#{klass} must define perform(input, ctx)" unless perform %}
    JoobQPro::Workflows::Activities.register_typed({{ name || klass.stringify.split("::").last }}, {{klass.resolve.name.stringify}}) do |raw, ctx|
      output = {{ klass }}.new.perform({{ perform.args[0].restriction }}.from_json(raw.to_json), ctx)
      JSON.parse(output.to_json).as(JSON::Any)
    end
  end

  # Executes one ActivityJob delivered by joobq and records the outcome in the
  # history. Delivery may be duplicated or late: only the attempt that is
  # currently scheduled/running is allowed to change the workflow.
  module ActivityRunner
    Log = ::Log.for("workflows.activity")

    # Refuses (`NamespaceMismatch`) a job of another namespace than `store`'s before anything is read or written; any
    # other failure is logged and swallowed (see below).
    def self.run(job : ActivityJob, store : Store = Runtime.store) : Nil
      NamespaceMismatch.check!(job.namespace_name, store)
      execute(job, store)
    end

    private def self.execute(job : ActivityJob, store : Store) : Nil
      return unless begin_step(store, job)

      context = ActivityContext.new(job.workflow_id, job.step_id, job.attempt, job.heartbeat_ms, job.build_set, job.build_id,
        store: store, namespace: job.namespace_name)
      output, error = begin
        {Activities.fetch(job.activity).call(JSON.parse(job.input_json), context), nil}
      rescue ex
        {nil, ex}
      end
      # Recording happens outside the rescue above: a failure to record a finished
      # activity must never be mistaken for the activity failing.
      if error
        finish(store, job, EventType::StepFailed, type: error.class.name, message: error.message,
          retryable: !error.is_a?(::JoobQ::NonRetryableError))
      else
        finish(store, job, EventType::StepCompleted, output: output.not_nil!)
      end
    rescue ex
      # The engine itself failed (e.g. Redis down). The step's deadline will fail
      # it; raising here would only make joobq retry something it must not.
      Log.error &.emit("Could not record activity outcome", workflow: job.workflow_id, step: job.step_id, error: ex.message)
    end

    # :nodoc: (use `RemoteActivities.begin` outside this module)
    # Starts the step `job` carries (StepStarted, plus its start-to-close and heartbeat deadlines) when that attempt is
    # the one the run is waiting for and the run may still start it; false otherwise (the job is stale, a duplicate,
    # or the run or its scope is being cancelled), and then it must not run.
    def self.begin_step(store : Store, job : ActivityJob) : Bool
      NamespaceMismatch.check!(job.namespace_name, store)
      now = Time.utc.to_unix_ms
      scheduled_at = nil.as(Int64?)
      result = store.modify(job.workflow_id) do |state, _|
        step = state.step(job.step_id)
        next unless step.attempt == job.attempt && step.status.scheduled?
        scheduled_at = step.scheduled_at
        # A job from before the run was re-pinned (it sits on another build's queue): the copy sent to the
        # right queue runs instead, so a run never executes on a build it is no longer pinned to.
        # (A compensation sent to the shared queue because no worker of the pinned build was alive carries no build.)
        next unless state.build_set == job.build_set || (job.build_set.nil? && job.step_id.starts_with?(State::COMPENSATION_PREFIX))
        next if (state.cancel_requested || state.compensating) && !job.step_id.starts_with?(State::COMPENSATION_PREFIX) && !step.shielded
        next if step.scope.try { |id| state.scopes[id]?.try(&.cancelled_or_cancelling?) }

        effects = [] of Effect::Any
        job.timeout_ms.try { |ms| effects << Effect::Deadline.new(job.step_id, job.attempt, DeadlineKind::StartToClose, now + ms) }
        job.heartbeat_ms.try { |ms| effects << Effect::Deadline.new(job.step_id, job.attempt, DeadlineKind::Heartbeat, now + ms) }
        Store::Change.new([HistoryEvent.build(EventType::StepStarted, step_id: job.step_id, attempt: job.attempt)],
          effects, wake: false)
      end
      return false unless result.try(&.ok?)
      scheduled_at.try { |at| Prometheus::SCHEDULE_TO_START_SECONDS.observe(Math.max(now - at, 0_i64).milliseconds) }
      true
    end

    # :nodoc: (use `RemoteActivities.complete` / `fail` outside this module)
    # Records the outcome of the attempt `job` carries; false when that attempt is no longer the running one (it timed
    # out, or the run moved on), and the outcome is dropped. A completion whose event is over the store's
    # `max_event_bytes` is recorded instead as a non-retryable StepFailed of type `EventTooLarge`; a failure that is
    # over it keeps the first `FAILURE_MESSAGE_BYTES` of its message, and becomes that typed failure if it is still over.
    def self.finish(store : Store, job : ActivityJob, event_type : EventType, **data) : Bool
      NamespaceMismatch.check!(job.namespace_name, store)
      record(store, job, event_type, **data)
    rescue ex : EventTooLarge
      if event_type.step_failed? && (message = data[:message]?) && message.bytesize > FAILURE_MESSAGE_BYTES
        begin
          return record(store, job, event_type, **data.merge(message: cut(message, FAILURE_MESSAGE_BYTES)))
        rescue EventTooLarge
        end
      end
      record(store, job, EventType::StepFailed, type: ex.class.name, message: ex.message, retryable: false)
    end

    # The bytes of an oversized failure's message that are kept: half the smallest `max_event_bytes`.
    FAILURE_MESSAGE_BYTES = 512

    # The bytes of a failure's type that are kept (a remote worker names it): a type is a class or error name, so
    # anything longer is cut, and the failure still fits the smallest `max_event_bytes`.
    FAILURE_TYPE_BYTES = 512

    ELLIPSIS = "…"

    # `text` cut to at most `bytes` bytes (the ellipsis that marks a cut included) on a character boundary.
    def self.cut(text : String, bytes : Int32) : String
      return text if text.bytesize <= bytes

      room = bytes - ELLIPSIS.bytesize
      size = 0
      text.each_char do |char|
        break if size + char.bytesize > room
        size += char.bytesize
      end
      text.byte_slice(0, size) + ELLIPSIS
    end

    private def self.record(store : Store, job : ActivityJob, event_type : EventType, **data) : Bool
      result = store.modify(job.workflow_id) do |state, _|
        step = state.step(job.step_id)
        next unless step.attempt == job.attempt && step.status.running?

        Store::Change.new([HistoryEvent.build(event_type, **{step_id: job.step_id, attempt: job.attempt}.merge(data))])
      end
      !!result.try(&.ok?)
    end
  end

  # Runs activities outside this process: a worker (in any language) that takes the ActivityJobs of a definition's
  # `task_queue` reports through these, with exactly the checks `ActivityRunner` applies to a Crystal worker.
  #
  # Each takes the job exactly as the engine queued it (`ActivityJob.from_json` of the list entry): its deadlines,
  # build and step come from it. A gateway must keep that entry on its side and pass it back, never a job rebuilt
  # from what a remote worker sends.
  module RemoteActivities
    # Call before running the activity; false means do not run it (stale, duplicate, or the run is winding down).
    def self.begin(job : ActivityJob, store : Store = Runtime.store) : Bool
      ActivityRunner.begin_step(store, job)
    end

    # The activity returned `output`. False when the attempt is no longer the running one (the outcome is dropped).
    def self.complete(job : ActivityJob, output : JSON::Any, store : Store = Runtime.store) : Bool
      ActivityRunner.finish(store, job, EventType::StepCompleted, output: output)
    end

    # The activity raised. `type` names the error (retry policies match `non_retryable` on it); `retryable: false`
    # ends the step without further attempts, as `NonRetryableError` does. A `type` over
    # `ActivityRunner::FAILURE_TYPE_BYTES` is cut to it.
    def self.fail(job : ActivityJob, type : String, message : String?, retryable : Bool = true, store : Store = Runtime.store) : Bool
      ActivityRunner.finish(store, job, EventType::StepFailed, type: ActivityRunner.cut(type, ActivityRunner::FAILURE_TYPE_BYTES),
        message: message, retryable: retryable)
    end

    # The activity is alive: pushes its heartbeat deadline back. Answers whether it should stop (the run, or its
    # scope, was cancelled or closed), like `ActivityContext#cancel_requested?`.
    def self.heartbeat(job : ActivityJob, store : Store = Runtime.store) : Bool
      context = ActivityContext.new(job.workflow_id, job.step_id, job.attempt, job.heartbeat_ms, job.build_set, job.build_id,
        store: store, namespace: job.namespace_name)
      context.heartbeat
      context.cancel_requested?
    end
  end
end
