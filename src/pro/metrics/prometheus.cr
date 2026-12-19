module JoobQPro
  # Workflow engine metrics in the Prometheus text format. The counters and histograms are kept in this process's
  # memory (they restart at zero), so scrape every process and aggregate in the query; the queue backlog is read
  # from Redis at render time and is the same in every process. Recording is lock-free and allocates nothing; only
  # `render` allocates and checks the license. There is no scrape route: serve `render` from your own HTTP handler
  # with content type `text/plain; version=0.0.4`.
  module Prometheus
    Log = ::Log.for("joobq_pro.prometheus")

    # A monotonic count.
    class Counter
      @value = Atomic(Int64).new(0)

      def inc(n : Int64 = 1) : Nil
        @value.add(n)
      end

      def value : Int64
        @value.get
      end
    end

    # A histogram of durations with `N` fixed upper bounds in seconds, plus the implicit `+Inf` bucket. Samples are
    # stored per bucket and written cumulatively, as Prometheus expects; the sum is kept in nanoseconds.
    class Histogram(N)
      @bounds : StaticArray(Int64, N)
      @buckets : StaticArray(Counter, N)
      @inf = Counter.new
      @sum_ns = Atomic(Int64).new(0)

      def initialize(bounds : StaticArray(Float64, N))
        @bounds = bounds.map { |seconds| (seconds * 1e9).round.to_i64 }
        @buckets = StaticArray(Counter, N).new { Counter.new }
      end

      def observe(span : Time::Span) : Nil
        ns = span.to_i * 1_000_000_000 + span.nanoseconds
        @sum_ns.add(ns)
        N.times { |i| return @buckets[i].inc if ns <= @bounds[i] }
        @inf.inc
      end

      # Writes the bucket, sum and count samples of `name`.
      def write(io : IO, name : String) : Nil
        total = 0_i64
        N.times do |i|
          total += @buckets[i].value
          io << name << "_bucket{le=\"" << @bounds[i] / 1e9 << "\"} " << total << '\n'
        end
        total += @inf.value
        io << name << "_bucket{le=\"+Inf\"} " << total << '\n'
        io << name << "_sum " << @sum_ns.get / 1e9 << '\n'
        io << name << "_count " << total << '\n'
      end
    end

    # One orchestrator pass that commits a decision: load, decide and commit; a pass with nothing to decide is not
    # observed (1 ms to 5 s).
    DECISION_SECONDS = Histogram.new(StaticArray[0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0])
    # From scheduling an activity attempt to its start (10 ms to 300 s, the default schedule-to-start deadline).
    SCHEDULE_TO_START_SECONDS = Histogram.new(StaticArray[0.01, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0, 60.0, 300.0])
    # History appends refused because the writer's sequence was stale.
    WORKFLOW_CONFLICTS = Counter.new
    # Retries committed by the retry policy; a manual `Client#retry_step` is not counted.
    ACTIVITY_RETRIES = Counter.new

    # Writes the metrics as Prometheus text exposition; raises `LicenseError` (before writing anything) unless the
    # license grants `metrics`. The backlog of `queues` (default: every configured JoobQ queue) is read now, in one
    # pipelined round trip, before anything is written; when Redis does not answer the backlog family is left out.
    def self.render(io : IO, queues : Array(String)? = nil) : Nil
      Licensing.require!("metrics")
      queues ||= JoobQ.queues.keys
      sizes = backlog_sizes(queues)
      histogram io, "joobq_pro_workflow_decision_seconds", "Time of an orchestrator pass that commits a decision: load, decide and commit.", DECISION_SECONDS
      histogram io, "joobq_pro_schedule_to_start_seconds", "Time from scheduling an activity attempt to its start.", SCHEDULE_TO_START_SECONDS
      counter io, "joobq_pro_workflow_conflicts_total", "Workflow history appends refused for a stale sequence.", WORKFLOW_CONFLICTS
      counter io, "joobq_pro_activity_retries_total", "Activity retries committed by the retry policy.", ACTIVITY_RETRIES
      backlog io, queues, sizes if sizes
    end

    # :ditto:
    def self.render(queues : Array(String)? = nil) : String
      String.build { |io| render(io, queues) }
    end

    private def self.histogram(io : IO, name : String, help : String, metric : Histogram) : Nil
      io << "# HELP " << name << ' ' << help << "\n# TYPE " << name << " histogram\n"
      metric.write(io, name)
    end

    # The jobs waiting in each queue: the only gauge and the only labelled metric (`queue`).
    private def self.backlog(io : IO, queues : Array(String), sizes : Hash(String, Int64)) : Nil
      name = "joobq_pro_queue_backlog"
      io << "# HELP " << name << " Jobs waiting in the queue.\n# TYPE " << name << " gauge\n"
      queues.each do |queue|
        io << name << "{queue=\""
        label_value(io, queue)
        io << "\"} " << sizes[queue] << '\n'
      end
    end

    private def self.backlog_sizes(queues : Array(String)) : Hash(String, Int64)?
      JoobQ::RedisStore.instance.queue_sizes_batch(queues)
    rescue ex : Redis::Error
      Log.warn &.emit("Queue backlog left out of the metrics: Redis did not answer", error: ex.message)
      nil
    end

    # Escapes a label value per the text exposition format.
    private def self.label_value(io : IO, value : String) : Nil
      value.each_char do |char|
        case char
        when '\\' then io << "\\\\"
        when '"'  then io << "\\\""
        when '\n' then io << "\\n"
        else           io << char
        end
      end
    end

    private def self.counter(io : IO, name : String, help : String, metric : Counter) : Nil
      io << "# HELP " << name << ' ' << help << "\n# TYPE " << name << " counter\n" << name << ' ' << metric.value << '\n'
    end
  end
end
