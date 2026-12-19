module JoobQPro
  # Internal job that executes batch callbacks
  # This job is automatically enqueued when a batch reaches completion
  struct BatchCallbackJob
    include JoobQ::Job

    property bid : String
    property callback_class : String
    property callback_type : String

    @queue = "joobq_pro_callbacks"
    @retries = 3

    def initialize(@bid : String, @callback_class : String, @callback_type : String)
    end

    def perform
      raise "Batch callbacks must execute through the durable runtime's registered callback queue"
    end
  end

  # Abstract base class for batch callbacks
  abstract class BatchCallback
    abstract def call(batch : Batch)
  end

  # Registry for batch callback classes
  # Users must register their callback classes for them to be invokable
  module BatchCallbackRegistry
    @@lock = Sync::Mutex.new
    @@callbacks = {} of String => BatchCallback.class

    def self.register(klass : BatchCallback.class)
      @@lock.synchronize { @@callbacks[klass.name] = klass }
    end

    def self.get(class_name : String) : BatchCallback?
      klass = @@lock.synchronize { @@callbacks[class_name]? }
      return nil unless klass
      klass.new
    end

    def self.registered?(class_name : String) : Bool
      @@lock.synchronize { @@callbacks.has_key?(class_name) }
    end
  end

  # Macro to simplify callback registration
  macro register_batch_callback(klass)
    JoobQPro::BatchCallbackRegistry.register({{klass}})
  end
end
