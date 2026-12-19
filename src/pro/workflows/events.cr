require "json"

module JoobQPro::Workflows
  # Everything that can happen to a workflow. The history is the append-only
  # sequence of these; all state is derived from it.
  enum EventType
    WorkflowStarted
    WorkflowCompleted
    WorkflowFailed
    WorkflowTerminated
    WorkflowCancelRequested
    WorkflowCancelled
    WorkflowTimedOut
    StepScheduled
    StepStarted
    StepHeartbeat
    StepCompleted
    StepFailed
    StepRetrying
    StepSkipped
    StepTimedOut
    TimerStarted
    TimerFired
    SignalReceived
    ChildWorkflowStarted
    ChildWorkflowCompleted
    CompensationStarted
    CompensationFailed
    SearchAttributesUpserted
    # Lifecycle: versioning, continue-as-new, updates (see versioning.cr, continuation.cr, updates.cr)
    VersionMarked
    DefinitionChanged
    WorkflowContinuedAsNew
    UpdateAccepted
    UpdateRejected
    UpdateCompleted
    # Build ids: the run is (re)pinned to a build set (see build_ids.cr)
    BuildPinned
    # Cancellation scopes (see scopes.cr)
    ScopeStarted
    ScopeCompleted
    ScopeCancelRequested
    ScopeCancelled
    StepCancelled
  end

  struct HistoryEvent
    include JSON::Serializable

    getter seq : Int64 = 0
    getter ts : Int64
    getter type : EventType
    getter step_id : String?
    getter attempt : Int32?
    getter data : JSON::Any

    def initialize(@type, @data = JSON::Any.new(nil), @step_id = nil, @attempt = nil,
                   @ts = Time.utc.to_unix_ms, @seq = 0_i64)
    end

    # Builds an event whose payload is the given named values.
    def self.build(event_type : EventType, step_id : String? = nil, attempt : Int32? = nil,
                   ts : Int64 = Time.utc.to_unix_ms, **data) : HistoryEvent
      new(event_type, JSON.parse(data.to_json), step_id, attempt, ts)
    end

    def with_seq(seq : Int64) : HistoryEvent
      HistoryEvent.new(type, data, step_id, attempt, ts, seq)
    end

    def with_ts(ts : Int64) : HistoryEvent
      HistoryEvent.new(type, data, step_id, attempt, ts, seq)
    end

    # Values over this many bytes are left out of the announced copy of an oversized event; if that is not
    # enough the allowance shrinks, down to keeping only the shortest values (ids, kinds, flags, numbers).
    TRIM_VALUE_BYTES = 1024
    TRIM_TEXT_CHARS  = 1000
    TRIM_ALLOWANCES  = {TRIM_VALUE_BYTES, 256, 16}
    SHORT_TEXT_BYTES =  128 # ids, kinds, type names: always kept, whatever the allowance
    ANNOUNCE_BYTES   = 8192

    # The copy of this event that live observers get when it is too big to announce whole (`limit` bytes of
    # JSON). Top-level values over the allowance are replaced by `{"$truncated": <bytes>}` (long text is cut
    # instead, and the same goes for the values of an `error` object), and `data.truncated` lists the keys
    # touched so a reader knows to fetch the full event (`Store#events(id, seq - 1, 1)`). Small values (types,
    # ids, kinds, flags) stay. The stored event is never touched. Returns self when the event is within the
    # limit, `data` is not an object (no current event is), nothing can be left out, or leaving things out would
    # not make the event smaller.
    def trimmed(limit : Int32 = ANNOUNCE_BYTES) : HistoryEvent
      fields = data.as_h? || return self
      return self if to_json.bytesize <= limit

      TRIM_ALLOWANCES.each do |allowance|
        touched = [] of String
        slim = fields.to_h { |key, value| {key, shrink(value, allowance, key, touched)} }
        next if touched.empty?

        slim["truncated"] = JSON::Any.new(touched.map { |key| JSON::Any.new(key) })
        candidate = HistoryEvent.new(type, JSON::Any.new(slim), step_id, attempt, ts, seq)
        size = candidate.to_json.bytesize
        return candidate if size <= limit || (allowance == TRIM_ALLOWANCES.last && size < to_json.bytesize)
      end
      self
    end

    private def shrink(value : JSON::Any, allowance : Int32, key : String, touched : Array(String)) : JSON::Any
      result = if (text = value.as_s?)
                 text.bytesize <= Math.max(allowance, SHORT_TEXT_BYTES) ? value : cut(text, allowance)
               elsif (error = value.as_h?) && key == "error"
                 JSON::Any.new(error.to_h { |name, inner| {name, shrink(inner, allowance, name, [] of String)} })
               elsif value.to_json.bytesize <= allowance
                 value
               else
                 placeholder(value.to_json.bytesize)
               end
      touched << key unless result == value
      result
    end

    private def cut(text : String, allowance : Int32) : JSON::Any
      allowance < 64 ? placeholder(text.bytesize) : JSON::Any.new(text[0, Math.min(allowance, TRIM_TEXT_CHARS)] + "…")
    end

    private def placeholder(bytes : Int32) : JSON::Any
      JSON::Any.new({"$truncated" => JSON::Any.new(bytes.to_i64)})
    end
  end
end
