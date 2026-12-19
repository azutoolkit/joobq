module JoobQPro::Workflows
  # A tenant of the workflow engine: a name that scopes every workflow key of a `Store`, so two tenants can use the
  # same workflow ids on one Redis without seeing each other.
  #
  # The default namespace (no name, or "default") keeps the original keys, `joobq_pro:wf:...`. A named one lives
  # under `joobq_pro:ns:<name>:wf:...`, which no default key can match: a name such as `hist` or `idx` cannot alias
  # `joobq_pro:wf:hist:...`, which a `joobq_pro:wf:<name>:` prefix would.
  #
  # It also names the joobq queues and the wake-up channel a namespace's activities travel on, so a Worker, the
  # engine and a remote worker agree on them (`#queue`, `#build_queue`, `#task_queue`, `#activity_channel`). The default
  # namespace keeps `wf_activities`, `wf_activities~<set>`, `wf_activities:<task queue>` and `joobq_pro:activities`; a
  # named one puts `<name>.` in front of the queues (`acme.wf_activities`) and has the channel `joobq_pro:ns:<name>:activities`.
  # The queue names use only letters, digits and `_.-~` (plus the `:` of a task queue), as joobq's delivery ledger wants,
  # and may be at most `MAX_QUEUE` long (checked when a build is registered). joobq's REST validator accepts only
  # `[a-zA-Z0-9_-]` up to 50, so the joobq REST API and console cannot pause or resize a named queue (`.`) or a build-set
  # queue (`~`, in any namespace).
  struct Namespace
    DEFAULT = "default"
    NAME    = /\A[a-z0-9][a-z0-9_-]{0,62}\z/

    getter name : String
    getter prefix : String

    # The default namespace's activity queue and channel (earlier versions' only ones).
    QUEUE            = "wf_activities"
    ACTIVITY_CHANNEL = "joobq_pro:activities"

    # The longest queue name joobq's delivery ledger accepts (`/\A[a-zA-Z0-9_.~-]{1,128}\z/`).
    MAX_QUEUE = 128

    # Names that belong to the engine: the activity queue of the default namespace or of a namespace-shaped prefix
    # (`<name>.`), followed by anything (`~<set>`, `:<task queue>`). Deliberately wide: a host that hands out queue names
    # (an SDK gateway) refuses every name that starts like this, whatever namespaces exist.
    ENGINE_QUEUE = /\A(?:[a-z0-9][a-z0-9_-]{0,62}\.)?#{QUEUE}/

    # True for a queue name the engine owns: `wf_activities`, `wf_activities~<set>`, `wf_activities:<task queue>`, and the
    # same behind `<namespace>.`. SDK-facing code uses it to keep its own queues off the engine's.
    def self.engine_queue?(name : String) : Bool
      ENGINE_QUEUE.matches?(name)
    end

    # nil and "default" name the default namespace; any other name must match `NAME` (ArgumentError otherwise).
    def initialize(name : String? = nil)
      name = DEFAULT if name.nil?
      raise ArgumentError.new("invalid namespace #{name.inspect}: use 1 to 63 of a-z, 0-9, _ or -, starting with a letter or digit") unless name == DEFAULT || NAME.matches?(name)

      @name = name
      @prefix = name == DEFAULT ? "joobq_pro:wf:" : "joobq_pro:ns:#{name}:wf:"
    end

    def default? : Bool
      @name == DEFAULT
    end

    # The joobq queue of the activities that run on any build (the default namespace: `wf_activities`).
    def queue : String
      default? ? QUEUE : "#{@name}.#{QUEUE}"
    end

    # The queue of the activities of runs pinned to build set `set` (`<queue>~<set>`).
    def build_queue(set : String) : String
      "#{build_queue_prefix}#{set}"
    end

    # What every build-set queue of this namespace starts with.
    def build_queue_prefix : String
      "#{queue}~"
    end

    # `build_queue(set)`, refused (ArgumentError) when it is over `MAX_QUEUE` characters: a namespace name of up to 63
    # characters and a build id of up to 64 can add up to more than the delivery ledger accepts.
    def check_build_queue!(set : String) : Nil
      name = build_queue(set)
      return if name.size <= MAX_QUEUE

      raise ArgumentError.new("queue #{name.inspect} is #{name.size} characters, over the #{MAX_QUEUE} that joobq's delivery ledger accepts: " \
                              "use a shorter namespace or build id")
    end

    # The queue a definition's `task_queue` sends its activities to (`<queue>:<task queue>`): for workers in another
    # process or language, never consumed by a Crystal worker.
    def task_queue(name : String) : String
      "#{queue}:#{name}"
    end

    # Published (with the queue's name) when an activity is sent to a task queue, so a waiting remote worker wakes at once.
    def activity_channel : String
      default? ? ACTIVITY_CHANNEL : "joobq_pro:ns:#{@name}:activities"
    end
  end
end
