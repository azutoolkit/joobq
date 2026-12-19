require "digest/sha256"
require "json"

module JoobQPro::Workflows
  class DefinitionError < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-760"
  end

  enum StepKind
    Activity
    Signal
    Timer
    ChildWorkflow
  end

  struct RetryPolicy
    include JSON::Serializable

    getter max_attempts : Int32 = 1
    getter initial_ms : Int64 = 1_000
    getter backoff : Float64 = 2.0
    getter max_ms : Int64 = 60_000
    getter non_retryable : Array(String) = [] of String

    def initialize(@max_attempts = 1, @initial_ms = 1_000_i64, @backoff = 2.0,
                   @max_ms = 60_000_i64, @non_retryable = [] of String)
    end

    # Whether a failure of `attempt` (1-based) may be tried again.
    def retry?(attempt : Int32, error_type : String?) : Bool
      attempt < max_attempts && !non_retryable.includes?(error_type)
    end

    # Delay before the attempt that follows `attempt`.
    def delay_ms(attempt : Int32) : Int64
      Math.min(initial_ms * backoff ** (attempt - 1), max_ms.to_f).to_i64 # floats cannot overflow
    end
  end

  # Undo action for a completed step, run when the workflow fails or is cancelled.
  struct Compensation
    include JSON::Serializable

    getter activity : String
    getter input : JSON::Any = JSON::Any.new(nil)

    def initialize(@activity, @input = JSON::Any.new(nil))
    end
  end

  # A group of steps that can be cancelled as a unit (`Client#cancel_scope`) while the rest of the workflow goes on.
  # Steps join a scope with `scope:`. A `non_cancellable` scope is shielded: its steps still run when the workflow is
  # cancelled, times out or fails, before the completed steps are compensated (cleanup that must happen).
  struct Scope
    include JSON::Serializable

    MAX_TIMEOUT_MS = 366_i64 * 24 * 3600 * 1000

    getter id : String
    # How long the scope may run, counted from the moment its first step starts; then it is cancelled like an operator would.
    @[JSON::Field(ignore_serialize: timeout_ms.nil?)]
    getter timeout_ms : Int64?
    @[JSON::Field(ignore_serialize: !non_cancellable)]
    getter non_cancellable : Bool = false

    def initialize(@id, @timeout_ms = nil, @non_cancellable = false)
    end
  end

  struct Step
    include JSON::Serializable

    getter id : String
    getter kind : StepKind
    getter depends_on : Array(String) = [] of String
    getter activity : String?
    getter signal : String?
    getter workflow : String?
    getter duration_ms : Int64?
    getter input : JSON::Any = JSON::Any.new(nil)
    getter retry : RetryPolicy = RetryPolicy.new
    getter compensate : Compensation?
    @[JSON::Field(key: "when")]
    getter condition : String?
    # start-to-close for activities, wait limit for signals (milliseconds).
    getter timeout_ms : Int64?
    getter heartbeat_ms : Int64?
    getter schedule_to_start_ms : Int64?
    # Which runs take this step, by their version of a change (see `Change`); others skip it.
    getter gate : VersionGate?
    # The cancellation scope this step belongs to (see `Scope`).
    @[JSON::Field(ignore_serialize: scope.nil?)]
    getter scope : String?

    def self.activity(id : String, activity : String, depends_on = [] of String, **options) : Step
      new(id, StepKind::Activity, depends_on, **{activity: activity}.merge(options))
    end

    def self.signal(id : String, signal : String, depends_on = [] of String, **options) : Step
      new(id, StepKind::Signal, depends_on, **{signal: signal}.merge(options))
    end

    def self.timer(id : String, duration_ms : Int64, depends_on = [] of String, **options) : Step
      new(id, StepKind::Timer, depends_on, **{duration_ms: duration_ms}.merge(options))
    end

    def self.child(id : String, workflow : String, depends_on = [] of String, **options) : Step
      new(id, StepKind::ChildWorkflow, depends_on, **{workflow: workflow}.merge(options))
    end

    def initialize(@id, @kind, @depends_on = [] of String, @activity = nil, @signal = nil,
                   @workflow = nil, @duration_ms = nil, @input = JSON::Any.new(nil),
                   @retry = RetryPolicy.new, @compensate = nil, @condition = nil,
                   @timeout_ms = nil, @heartbeat_ms = nil, @schedule_to_start_ms = nil, @gate = nil, @scope = nil)
    end
  end

  struct Definition
    include JSON::Serializable

    getter name : String
    getter version : Int32 = 1
    getter timeout_ms : Int64?
    getter steps : Array(Step)
    # Named queries: label => "${path}" evaluated against the workflow state.
    getter queries : Hash(String, String) = {} of String => String
    # Changes that open runs may or may not have seen (versioning); steps are tied to them with `gate`.
    @[JSON::Field(ignore_serialize: changes.empty?)]
    getter changes : Array(Change) = [] of Change
    # Update handlers by name (`Client#update`).
    @[JSON::Field(ignore_serialize: updates.empty?)]
    getter updates : Hash(String, UpdateHandler) = {} of String => UpdateHandler
    # Loop forever without growing a history: close and start a fresh run (see `ContinuePolicy`).
    getter continue_as_new : ContinuePolicy?
    # Groups of steps that can be cancelled as a unit (see `Scope`).
    @[JSON::Field(ignore_serialize: scopes.empty?)]
    getter scopes : Array(Scope) = [] of Scope
    # Where this workflow's activities, compensations and update handlers are sent: nil keeps the queue that Crystal
    # workers consume; a name sends them to `Namespace#task_queue(name)` instead, for workers in another process or
    # language that report back through `RemoteActivities`. Left out of the JSON when nil (the hash is unchanged).
    @[JSON::Field(ignore_serialize: task_queue.nil?)]
    getter task_queue : String?

    def initialize(@name, @steps, @version = 1, @timeout_ms = nil, @queries = {} of String => String,
                   @changes = [] of Change, @updates = {} of String => UpdateHandler, @continue_as_new = nil,
                   @scopes = [] of Scope, @task_queue = nil)
    end

    def scope(id : String) : Scope
      scopes.find { |s| s.id == id } || raise DefinitionError.new("#{name}: unknown scope #{id}")
    end

    def change(id : String) : Change
      changes.find { |c| c.id == id } || raise DefinitionError.new("#{name}: unknown change #{id}")
    end

    ID_PATTERN = /\A[\w\-]+\z/

    # Ids end up in Redis keys, timer members and paths: keep them boring.
    def self.valid_id?(id : String) : Bool
      !ID_PATTERN.match(id).nil?
    end

    def step(id : String) : Step
      steps.find { |s| s.id == id } || raise DefinitionError.new("unknown step #{id}")
    end

    TASK_QUEUE_PATTERN = /\A[A-Za-z0-9_.\-]{1,128}\z/

    # Content hash: runs are pinned to the exact definition they started with.
    def hash_id : String
      Digest::SHA256.hexdigest(to_json)[0, 16]
    end

    def validate! : self
      raise DefinitionError.new("#{name}: no steps") if steps.empty?
      ids = steps.map(&.id)
      bad = ids.find { |id| !Definition.valid_id?(id) }
      raise DefinitionError.new("#{name}: invalid step id #{bad.inspect} (use letters, digits, _ and -)") if bad
      raise DefinitionError.new("#{name}: duplicate step ids") unless ids.uniq.size == ids.size
      task_queue.try do |queue|
        raise DefinitionError.new("#{name}: invalid task queue #{queue.inspect} (1-128 letters, digits, _ . and -)") unless TASK_QUEUE_PATTERN.matches?(queue)
      end
      steps.each { |s| validate_step!(s, ids) }
      validate_lifecycle!
      validate_scopes!
      raise DefinitionError.new("#{name}: dependency cycle") if cyclic?
      self
    end

    private def validate_lifecycle! : Nil
      change_ids = changes.map(&.id)
      raise DefinitionError.new("#{name}: duplicate change ids") unless change_ids.uniq.size == change_ids.size
      changes.each do |c|
        raise DefinitionError.new("#{name}: invalid change id #{c.id.inspect}") unless Definition.valid_id?(c.id)
        raise DefinitionError.new("#{name}: change #{c.id} has min above max") if c.min > c.max
      end
      steps.each do |step|
        gate = step.gate || next
        raise DefinitionError.new("#{step.id}: gate on unknown change #{gate.change}") unless change_ids.includes?(gate.change)
      end
      updates.each do |update_name, handler|
        raise DefinitionError.new("#{name}: invalid update name #{update_name.inspect}") unless Definition.valid_id?(update_name)
        raise DefinitionError.new("#{name}: update #{update_name} needs a positive timeout") unless handler.timeout_ms > 0
      end
      continue_as_new.try do |policy|
        raise DefinitionError.new("#{name}: continue_as_new max_events must be positive") if (policy.max_events || 1) < 1
        if (limit = policy.max_events) && limit < (floor = ContinuePolicy.min_events(steps.size) + 3 * scopes.size + 3 * steps.count { |s| s.scope && s.compensate })
          raise DefinitionError.new("#{name}: continue_as_new max_events #{limit} is too low for #{steps.size} steps (at least #{floor}, or a run would move on before it can finish)")
        end
        raise DefinitionError.new("#{name}: continue_as_new max_runs must be positive") if (policy.max_runs || 1) < 1
      end
    end

    private def validate_scopes! : Nil
      scope_ids = scopes.map(&.id)
      raise DefinitionError.new("#{name}: duplicate scope ids") unless scope_ids.uniq.size == scope_ids.size
      scopes.each do |scope|
        raise DefinitionError.new("#{name}: invalid scope id #{scope.id.inspect}") unless Definition.valid_id?(scope.id)
        raise DefinitionError.new("#{name}: scope #{scope.id} needs a positive timeout") if (scope.timeout_ms || 1) <= 0
        raise DefinitionError.new("#{name}: scope #{scope.id} has no steps") unless steps.any? { |step| step.scope == scope.id }
        if (limit = scope.timeout_ms) && limit > Scope::MAX_TIMEOUT_MS
          raise DefinitionError.new("#{name}: scope #{scope.id} timeout_ms is above #{Scope::MAX_TIMEOUT_MS} (a year)")
        end
        if scope.non_cancellable && scope.timeout_ms
          raise DefinitionError.new("#{name}: scope #{scope.id} is non_cancellable and cannot time out (bound its steps with timeout_ms)")
        end
      end
      steps.each do |step|
        id = step.scope || next
        raise DefinitionError.new("#{step.id}: unknown scope #{id}") unless scope_ids.includes?(id)
        if step.kind.signal? && step.timeout_ms.nil? && scope(id).non_cancellable
          raise DefinitionError.new("#{step.id}: a signal step in the non_cancellable scope #{id} needs a timeout_ms (it would block the unwinding of a cancelled workflow)")
        end
      end
    end

    private def validate_step!(step : Step, ids : Array(String)) : Nil
      missing = step.depends_on - ids
      raise DefinitionError.new("#{step.id}: unknown dependency #{missing.first}") unless missing.empty?
      required = case step.kind
                 in .activity?       then step.activity
                 in .signal?         then step.signal
                 in .timer?          then step.duration_ms
                 in .child_workflow? then step.workflow
                 end
      raise DefinitionError.new("#{step.id}: #{step.kind} step is missing its target") unless required
    end

    private def cyclic? : Bool
      resolved = Set(String).new
      remaining = steps.dup
      loop do
        ready = remaining.select { |s| s.depends_on.all? { |d| resolved.includes?(d) } }
        break if ready.empty?
        ready.each { |s| resolved << s.id }
        remaining -= ready
      end
      !remaining.empty?
    end
  end
end
