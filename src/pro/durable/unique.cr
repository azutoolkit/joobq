module JoobQPro::Durable
  enum UniqueCode
    Accepted
    Duplicate
    Unknown
  end

  record UniqueResult, code : UniqueCode, owner : String? = nil, request_id : String? = nil

  class UniqueDocument
    include JSON::Serializable
    include JSON::Serializable::Strict
    getter schema : Int32 = 1
    getter id : String
    getter queue : String
    getter payload : String
    getter request_id : String
    getter owner : String
    getter expires_at : Int64
    getter mode : UniquenessMode
    property confirmed : Bool = false
    property released : Bool = false

    def initialize(@id, @queue, @payload, @request_id, @expires_at, @mode, @owner = UUID.random.to_s)
    end
  end

  class UniqueJobs
    getter runtime : JoobQ::Delivery::Runtime
    getter journal : JoobQ::Delivery::Journal(UniqueDocument)
    @cursor = "0"
    @scan_lock = Sync::Mutex.new

    def initialize(@runtime)
      JoobQPro::Licensing.permit!("unique_jobs")
      @journal = JoobQ::Delivery::Journal(UniqueDocument).new(runtime.store.redis, runtime.namespace, "unique")
      runtime.maintain { reconcile; nil }
    end

    def admit(queue : String, key : String, request_id : String, payload : String,
              duration : Time::Span = 1.hour, mode : UniquenessMode = UniquenessMode::UntilExecuting) : UniqueResult
      runtime.ledger(queue)
      raise ArgumentError.new("uniqueness duration must be 1ms..365 days") unless 1.millisecond <= duration <= 365.days
      raise ArgumentError.new("unique request ID must be 1..512 bytes") unless 1 <= request_id.bytesize <= 512
      raise ArgumentError.new("unique payload must not be empty") if payload.empty?
      id = identity(queue, key)
      16.times do
        previous = journal.read(id)
        if previous
          old, raw = previous
          raise ArgumentError.new("unsupported unique schema") unless old.schema == 1
          if old.request_id == request_id
            raise ArgumentError.new("request ID has different payload") unless old.payload == payload
            return publish(old)
          end
          # Pending admission intent must never expire out from under its outbox.
          unless old.confirmed && (old.released || old.expires_at <= now_ms || releasable?(old))
            return UniqueResult.new(UniqueCode::Duplicate, old.owner, old.request_id)
          end
        end
        doc = UniqueDocument.new(id, queue, payload, request_id, now_ms + duration.total_milliseconds.to_i64, mode)
        if journal.write(id, doc, previous.try(&.[1]) || "")
          return publish(doc)
        end
        Fiber.yield
      end
      UniqueResult.new(UniqueCode::Unknown)
    rescue Redis::Error | IO::Error
      UniqueResult.new(UniqueCode::Unknown)
    end

    def enqueue(job : JoobQ::Job, key : String, duration : Time::Span = 1.hour,
                mode : UniquenessMode = UniquenessMode::UntilExecuting) : UniqueResult
      admit(job.queue, key, job.jid.to_s, job.to_json, duration, mode)
    end

    # A stale owner cannot release a successor's reservation. Releasing a
    # pending intent is forbidden: it could discard the only copy of a job.
    def release(queue : String, key : String, owner : String) : Bool
      id = identity(queue, key)
      doc, raw = journal.read(id) || return false
      return false unless doc.owner == owner && doc.confirmed
      doc.released = true
      journal.write(id, doc, raw)
    end

    def reconcile : Nil
      @scan_lock.synchronize do
        @cursor = journal.each_page(@cursor) { |doc| publish(doc) unless doc.confirmed }
      end
    end

    def resolve(queue : String, key : String) : UniqueDocument?
      journal.read(identity(queue, key)).try(&.[0])
    end

    private def publish(doc : UniqueDocument) : UniqueResult
      result = runtime.admit(doc.queue, doc.request_id, doc.payload)
      return UniqueResult.new(UniqueCode::Unknown, doc.owner, doc.request_id) unless result.code.accepted?
      current, raw = journal.read(doc.id) || return UniqueResult.new(UniqueCode::Unknown)
      if current.owner == doc.owner && !current.confirmed
        current.confirmed = true
        journal.write(doc.id, current, raw)
      end
      UniqueResult.new(UniqueCode::Accepted, doc.owner, doc.request_id)
    end

    private def releasable?(doc : UniqueDocument) : Bool
      receipt = runtime.ledger(doc.queue).resolve(doc.request_id) || return false
      case doc.mode
      when .until_executing? then receipt.attempt > 0
      when .until_executed?  then receipt.state.completed?
      else                        false
      end
    end

    private def identity(queue : String, key : String) : String
      Digest::SHA256.hexdigest({queue, key}.to_json)
    end

    private def now_ms : Int64
      values = runtime.store.redis.command(["TIME"]).as(Array)
      values[0].as(String).to_i64 * 1000 + values[1].as(String).to_i64 // 1000
    end

    # Canonical application JSON: object order is irrelevant, array order is
    # significant, Int64 values are retained. Encode exact decimals as strings.
    def self.canonical(value : JSON::Any) : String
      String.build { |io| canonical(value, io) }
    end

    # One output buffer for the entire tree. Sorted object keys and numeric
    # normalization are part of the persisted uniqueness identity contract.
    private def self.canonical(value : JSON::Any, io : IO) : Nil
      case raw = value.raw
      when Hash
        io << '{'
        raw.keys.sort!.each_with_index do |key, index|
          io << ',' unless index == 0
          key.to_json(io)
          io << ':'
          canonical(raw[key], io)
        end
        io << '}'
      when Array
        io << '['
        raw.each_with_index do |entry, index|
          io << ',' unless index == 0
          canonical(entry, io)
        end
        io << ']'
      when Float64
        if raw.finite? && raw == raw.trunc && -9_007_199_254_740_991 <= raw <= 9_007_199_254_740_991
          raw.to_i64.to_s(io)
        else
          value.to_json(io)
        end
      else
        value.to_json(io)
      end
    end
  end
end
