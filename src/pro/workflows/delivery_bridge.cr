module JoobQPro::Workflows
  # History's dispatch list is a durable outbox. Peek -> idempotent admission ->
  # remove the exact source bytes. A crash at any point retains one authority;
  # losing the admission response never calls destructive LPOP.
  class DeliveryBridge
    getter marker : String
    # JoobQ's waiting list of the queue: the durable outbox the bridge drains.
    @list : String

    def initialize(@runtime : JoobQ::Delivery::Runtime, @history : Store, @queue : String,
                   @timeout : Time::Span)
      JoobQPro::Licensing.permit!("delivery_bridge")
      raise ArgumentError.new("bridge history/runtime mismatch") unless @runtime.store.redis.same?(@history.redis)
      raise ArgumentError.new("activity timeout must be positive") unless @timeout >= 1.millisecond
      # One namespace concept: a named workflow namespace runs only on the delivery runtime of the same name (the
      # default one keeps working with any runtime, as before).
      unless @history.scope.default? || @runtime.namespace == @history.namespace
        raise ArgumentError.new("workflow namespace #{@history.namespace.inspect} needs a delivery runtime of the same namespace, not #{@runtime.namespace.inspect}")
      end
      @marker = JoobQ::Keys.delivery_bridge(@queue)
      @list = JoobQ::Keys.queue(@queue)
      redis = @history.redis
      unless redis.get(marker) == @runtime.namespace || redis.set(marker, @runtime.namespace, nx: true) == "OK"
        raise ArgumentError.new("workflow dispatch queue is already bound to a different runtime namespace")
      end
      history = @history
      runtime.register(queue) do |payload, context|
        context.check!
        job = ActivityJob.from_json(payload)
        ActivityRunner.run(job, history)
        JoobQ::Delivery::Outcome.new
      end
      runtime.maintain { tick; nil }
    end

    QUARANTINE = <<-LUA
      if not redis.call('LPOS', KEYS[1], ARGV[1]) then return 0 end
      redis.call('HSET', KEYS[2], ARGV[2], ARGV[1])
      redis.call('LREM', KEYS[1], 1, ARGV[1])
      return 1
    LUA

    def tick : Int32
      count = 0
      @history.redis.lrange(@list, 0, 99).each do |value|
        raw = value.as(String)
        begin
          job = ActivityJob.from_json(raw)
          NamespaceMismatch.check!(job.namespace_name, @history)
          request, payload = job.delivery_payload(@queue, @timeout)
        rescue JSON::Error | ArgumentError
          key = "#{JoobQ::Keys::PREFIX}:#{@runtime.namespace}:workflow-bridge:quarantine"
          @history.redis.eval(QUARANTINE, [@list, key], [raw, Digest::SHA256.hexdigest(raw)])
          next
        end
        result = @runtime.admit(@queue, request, payload)
        raise JoobQ::Delivery::AdmissionFailed.new(result) unless result.code.accepted?
        count += @history.redis.lrem(@list, 1, raw).to_i
      end
      count
    end
  end

  class ActivityJob
    def delivery_payload(queue : String, default_timeout : Time::Span) : {String, String}
      # A named namespace's identity includes it (the default's is what it always was).
      logical = (namespace ? {workflow_id, step_id, attempt, kind, build_set, build_id, namespace} : {workflow_id, step_id, attempt, kind, build_set, build_id}).to_json
      digest = Digest::SHA256.hexdigest(logical)
      # Reconciler redispatches of the same attempt have new legacy transport
      # UUIDs; normalize that metadata to the workflow attempt's stable identity.
      @jid = UUID.new(digest.byte_slice(0, 32))
      @queue = queue
      @timeout_ms ||= default_timeout.total_milliseconds.to_i64
      raise ArgumentError.new("activity execution timeout must be positive") unless @timeout_ms.not_nil! > 0
      # expires is legacy transport metadata, not the workflow's deadline. It
      # varies across redispatches and must not change admission identity bytes.
      @expires = Int64::MAX
      {"workflow:#{digest}", to_json}
    end
  end
end
