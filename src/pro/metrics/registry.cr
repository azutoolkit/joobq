require "./metrics"

module JoobQPro
  # One shared counter object per queue. Only registry access is serialized;
  # construction (which may inspect a Redis-backed queue) and collection I/O are outside the lock.
  class MetricsRegistry
    @lock = Sync::Mutex.new
    @queues = {} of String => JoobQ::BaseQueue

    def initialize(values = {} of String => Metrics)
      @values = values.dup
    end

    def fetch(name : String, queue : JoobQ::BaseQueue? = nil, & : -> Metrics) : Metrics
      existing = @lock.synchronize { @values[name]? }
      return existing if existing
      candidate = yield
      @lock.synchronize do
        @queues[name] ||= queue if queue
        @values[name] ||= candidate
      end
    end

    def queue(name : String) : JoobQ::BaseQueue?
      @lock.synchronize { @queues[name]? }
    end

    def snapshot : Hash(String, Metrics)
      @lock.synchronize { @values.dup }
    end
  end
end
