module JoobQPro::Workflows
  # The default namespace's activity queue; `Namespace#queue` gives a namespace's own.
  QUEUE = Namespace::QUEUE
  # Published (with the queue's name) whenever an activity is sent to a definition's own task queue, so a remote
  # worker waiting for one wakes at once (see `Definition#task_queue`). Pub/sub is fire-and-forget: a worker must
  # still check the list now and then, and on (re)subscribing. The default namespace's channel; `Namespace#activity_channel`
  # gives a namespace's own.
  ACTIVITY_CHANNEL = Namespace::ACTIVITY_CHANNEL

  # The queue a definition's `task_queue` sends its activities to (the default namespace's unless `scope` is given).
  # Crystal workers never consume it.
  def self.task_queue_name(task_queue : String, scope : Namespace = Namespace.new) : String
    scope.task_queue(task_queue)
  end

  # An activity of one namespace was about to run against a store of another (a job on the wrong queue, or a store
  # that was left out and replaced by `Runtime.store`, which is the default namespace's). Nothing was run or recorded.
  class NamespaceMismatch < ArgumentError
    def self.check!(namespace : String, store : Store) : Nil
      return if namespace == store.namespace

      raise new("an activity of namespace #{label(namespace)} cannot run against a store of namespace #{label(store.namespace)}; " \
                "pass store: for a named namespace (Runtime.store is the default namespace's)")
    end

    private def self.label(namespace : String) : String
      namespace == Namespace::DEFAULT ? "default" : namespace.inspect
    end
  end

  # The single joobq job type that carries every activity execution. joobq is only
  # the transport here: it may deliver twice or lose a job, and the engine copes
  # (see ActivityRunner and Reconciler), so jobs never retry on their own.
  class ActivityJob
    include JoobQ::Job

    property workflow_id : String
    property step_id : String
    property attempt : Int32
    property kind : String
    property activity : String
    property input_json : String
    property timeout_ms : Int64?
    property heartbeat_ms : Int64?
    # The build the run is pinned to (nil: not pinned); the job travels on that build set's queue, and a worker
    # runs it only while the run is still pinned there (see ActivityRunner).
    property build_set : String?
    property build_id : String?
    # The namespace of the run the job belongs to; nil for the default one, so a default job's payload is what earlier
    # versions wrote (and they read). A worker runs a job only against a store of this namespace (see ActivityRunner).
    @[JSON::Field(ignore_serialize: namespace.nil?)]
    property namespace : String?

    def initialize(@workflow_id, @step_id, @attempt, @kind, @activity, @input_json,
                   @timeout_ms = nil, @heartbeat_ms = nil, @build_set = nil, @build_id = nil, namespace : String? = nil)
      @namespace = namespace == Namespace::DEFAULT ? nil : namespace
      @queue = Namespace.new(@namespace).queue
      @retries = 0
      @max_retries = 0
    end

    # The job that carries `effect` for run `workflow_id` of the namespace `scope`, on its queue (the build set's when
    # the run is pinned).
    def self.from(workflow_id : String, effect : Effect::Dispatch, pin : BuildPin? = nil, scope : Namespace = Namespace.new) : ActivityJob
      job = new(workflow_id, effect.step_id, effect.attempt, effect.kind, effect.activity,
        effect.input.to_json, effect.timeout_ms, effect.heartbeat_ms, pin.try(&.set), pin.try(&.id),
        scope.default? ? nil : scope.name)
      job.queue = pin.queue(scope) if pin
      job
    end

    # The name of the namespace the job belongs to ("default" when it carries none).
    def namespace_name : String
      namespace || Namespace::DEFAULT
    end

    # Runs against `Runtime.store`, the default namespace's: a job of a named namespace is refused (`NamespaceMismatch`,
    # which joobq dead-letters, as the job never retries); a Worker runs it with its own store.
    def perform
      ActivityRunner.run(self)
    end
  end
end
