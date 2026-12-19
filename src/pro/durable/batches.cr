module JoobQPro::Durable
  struct Dispatch
    include JSON::Serializable
    getter queue : String
    getter payload : String

    def initialize(@queue, @payload)
    end
  end

  class BatchDocument
    include JSON::Serializable
    include JSON::Serializable::Strict
    getter schema : Int32 = 1
    getter id : String
    getter description : String
    property sealed : Bool = false
    property members = {} of String => Dispatch
    property outcomes = {} of String => JoobQ::Delivery::State
    getter callbacks : Hash(String, Dispatch)

    def initialize(@id, @description, @callbacks)
    end

    def completed : Int32
      outcomes.count { |_, state| state.completed? }
    end

    def failed : Int32
      outcomes.count { |_, state| state.dead? }
    end

    def pending : Int32
      members.size - outcomes.size
    end

    def complete? : Bool
      sealed && pending == 0
    end
  end

  # Canonical membership is committed before any child is admitted. Sealing
  # closes membership; a replayable outbox repairs dispatch and callback gaps.
  # Terminal counts are projections of fenced core receipts, never increments.
  class Batches
    getter runtime : JoobQ::Delivery::Runtime
    getter journal : JoobQ::Delivery::Journal(BatchDocument)
    @cursor = "0"
    @scan_lock = Sync::Mutex.new

    def initialize(@runtime)
      JoobQPro::Licensing.permit!("batches")
      @journal = JoobQ::Delivery::Journal(BatchDocument).new(runtime.store.redis, runtime.namespace, "batches")
      service = self
      runtime.register("joobq_pro_callbacks") do |payload, context|
        begin
          job = BatchCallbackJob.from_json(payload)
          batch = Batch.find(job.bid, service) || raise KeyError.new("callback batch not found")
          callback = BatchCallbackRegistry.get(job.callback_class) || raise KeyError.new("callback is not registered")
          callback.call(batch)
          JoobQ::Delivery::Outcome.new
        rescue ::JoobQ::NonRetryableError
          JoobQ::Delivery::Outcome.new(JoobQ::Delivery::State::Dead)
        rescue
          context.claim.attempt < 5 ? JoobQ::Delivery::Outcome.retry(1.second) : JoobQ::Delivery::Outcome.new(JoobQ::Delivery::State::Dead)
        end
      end
      runtime.maintain { reconcile; nil }
    end

    def create(id : String = UUID.random.to_s, description : String = "", callbacks = {} of String => Dispatch) : BatchDocument
      JoobQPro::Licensing.require!("batches") # a new batch is new work: refused on a lapsed license
      raise ArgumentError.new("batch ID must be 1..128 bytes") unless 1 <= id.bytesize <= 128
      callbacks.each do |kind, dispatch|
        raise ArgumentError.new("callback must be on_complete, on_success or on_failure") unless {"on_complete", "on_success", "on_failure"}.includes?(kind)
        runtime.ledger(dispatch.queue)
      end
      doc = BatchDocument.new(id, description, callbacks)
      return doc if journal.write(id, doc)
      existing = snapshot(id)
      unless existing.description == description && existing.callbacks.to_json == callbacks.to_json
        raise ArgumentError.new("batch ID already has a different definition")
      end
      existing
    end

    def snapshot(id : String) : BatchDocument
      doc = journal.read(id).try(&.[0]) || raise KeyError.new("unknown batch")
      raise ArgumentError.new("unsupported batch schema") unless doc.schema == 1
      doc.outcomes.each do |member, state|
        unless doc.members.has_key?(member) && (state.completed? || state.dead?)
          raise ArgumentError.new("invalid terminal batch outcome; repair the retained journal document")
        end
      end
      doc
    end

    def add(id : String, queue : String, request_id : String, payload : String) : Nil
      JoobQPro::Licensing.require!("batches") # so is a new member
      runtime.ledger(queue)
      raise ArgumentError.new("member ID must be 1..512 bytes") unless 1 <= request_id.bytesize <= 512
      raise ArgumentError.new("empty member payload") if payload.empty?
      change(id) do |doc|
        if existing = doc.members[request_id]?
          raise ArgumentError.new("member ID has different payload/queue") unless existing.queue == queue && existing.payload == payload
        else
          raise ArgumentError.new("batch membership is sealed") if doc.sealed
          raise ArgumentError.new("batch supports at most 1000 members") if doc.members.size >= 1000
          doc.members[request_id] = Dispatch.new(queue, payload)
        end
      end
      nil
    end

    def add(id : String, queue : String, job : JoobQ::Job) : Nil
      job.queue = queue
      job.batch_id = id if job.responds_to?(:batch_id=)
      add(id, queue, job.jid.to_s, job.to_json)
    end

    def callback(id : String, kind : String, dispatch : Dispatch) : Nil
      runtime.ledger(dispatch.queue)
      change(id) do |doc|
        raise ArgumentError.new("callbacks must be configured before sealing") if doc.sealed
        raise ArgumentError.new("unsupported callback") unless {"on_complete", "on_success", "on_failure"}.includes?(kind)
        doc.callbacks[kind] = dispatch
      end
      nil
    end

    def seal(id : String) : Nil
      change(id) { |doc| doc.sealed = true }
      reconcile_one(id)
    end

    def reconcile : Nil
      # Only the scan cursor is serialized; individual batch CAS operations remain concurrent.
      @scan_lock.synchronize do
        @cursor = journal.each_page(@cursor) { |doc| reconcile_one(doc.id) if doc.sealed }
      end
    end

    def member_receipt(id : String, member : String) : JoobQ::Delivery::Record?
      dispatch = snapshot(id).members[member]
      runtime.ledger(dispatch.queue).resolve(member_identity(id, member))
    end

    def reconcile_one(id : String) : Nil
      doc = snapshot(id)
      return unless doc.sealed
      observed = {} of String => JoobQ::Delivery::State
      doc.members.each do |member, dispatch|
        # Terminal outcomes are immutable projections of fenced receipts. Keep
        # replaying pending admissions after response loss, but never republish
        # members already committed terminal in this batch's journal.
        next if doc.outcomes.has_key?(member)
        result = runtime.admit(dispatch.queue, member_identity(id, member), dispatch.payload)
        raise JoobQ::Delivery::AdmissionFailed.new(result) unless result.code.accepted?
        if receipt = result.entry
          if receipt.state.completed? || receipt.state.dead?
            observed[member] = receipt.state
          end
        end
      end
      # Admission already returned a checked receipt: no second Redis read per
      # member. Merge only monotonic observations through the existing CAS; a
      # competing reconciler's outcomes cannot be overwritten by an old snapshot.
      current = if observed.empty?
                  doc
                else
                  change(id) { |latest| observed.each { |member, state| latest.outcomes[member] = state } }
                end
      current.callbacks.each do |kind, dispatch|
        eligible = case kind
                   when "on_failure"  then current.failed > 0
                   when "on_complete" then current.complete?
                   when "on_success"  then current.complete? && current.failed == 0
                   else                    false
                   end
        next unless eligible
        identity = "batch-callback:#{Digest::SHA256.hexdigest(id + ":" + kind)}"
        result = runtime.admit(dispatch.queue, identity, dispatch.payload)
        raise JoobQ::Delivery::AdmissionFailed.new(result) unless result.code.accepted?
      end
    end

    private def member_identity(batch : String, member : String) : String
      "batch-member:#{Digest::SHA256.hexdigest({batch, member}.to_json)}"
    end

    private def change(id : String, &block : BatchDocument ->) : BatchDocument
      16.times do
        doc, raw = journal.read(id) || raise KeyError.new("unknown batch")
        block.call(doc)
        return doc if journal.write(id, doc, raw)
        Fiber.yield
      end
      raise "batch is contended; retry the same operation"
    end
  end
end
