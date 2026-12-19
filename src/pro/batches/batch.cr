require "json"
require "uuid"

module JoobQPro
  # Durable v1 batch facade. Explicit service injection replaces process-global
  # enqueue interception: membership is persisted by #add_job before #jobs seals.
  class Batch
    enum BatchStatus
      Pending
      Running
      Complete
      Success
      Failed
    end

    getter bid : String
    getter service : Durable::Batches

    def initialize(@service : Durable::Batches, description : String = "", @bid : String = UUID.random.to_s)
      service.create(bid, description)
    end

    private def initialize(@service : Durable::Batches, @bid : String, *, existing : Bool)
    end

    def self.find(bid : String, service : Durable::Batches) : Batch?
      return unless service.journal.read(bid)
      new(service, bid, existing: true)
    end

    def description : String
      service.snapshot(bid).description
    end

    def total_jobs : Int32
      service.snapshot(bid).members.size
    end

    def pending_jobs : Int32
      service.snapshot(bid).pending
    end

    def completed_jobs : Int32
      service.snapshot(bid).completed
    end

    def failed_jobs : Int32
      service.snapshot(bid).failed
    end

    def status : BatchStatus
      doc = service.snapshot(bid)
      return BatchStatus::Pending unless doc.sealed
      return BatchStatus::Running unless doc.complete?
      doc.failed == 0 ? BatchStatus::Success : BatchStatus::Complete
    end

    def add_job(queue : String, job : JoobQ::Job) : Nil
      service.add(bid, queue, job)
    end

    def add_job(queue : String, request_id : String, payload : String) : Nil
      service.add(bid, queue, request_id, payload)
    end

    def jobs(&) : self
      previous = Batch.current_batch
      Batch.current_batch = self
      begin
        yield
        service.seal(bid)
      ensure
        Batch.current_batch = previous
      end
      self
    end

    def on_complete(klass : BatchCallback.class) : self
      callback("on_complete", klass)
    end

    def on_success(klass : BatchCallback.class) : self
      callback("on_success", klass)
    end

    def on_failure(klass : BatchCallback.class) : self
      callback("on_failure", klass)
    end

    private def callback(kind : String, klass : BatchCallback.class) : self
      BatchCallbackRegistry.register(klass)
      job = BatchCallbackJob.new(bid, klass.name, kind)
      service.callback(bid, kind, Durable::Dispatch.new("joobq_pro_callbacks", job.to_json))
      self
    end

    # Receipts and callback intent are retained. Deleting a live batch would
    # destroy admission evidence; administrative archival is an explicit operation.
    def delete : NoReturn
      raise ArgumentError.new("batch deletion is unsupported; archive verified terminal receipts instead")
    end

    def self.current_batch : Batch?
      Fiber.current.joobq_pro_batch
    end

    def self.current_batch=(batch : Batch?)
      Fiber.current.joobq_pro_batch = batch
    end
  end

  module BatchJob
    macro included
      property batch_id : String?
    end
  end
end

class Fiber
  property joobq_pro_batch : JoobQPro::Batch?
end
