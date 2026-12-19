require "./metrics"
require "./metrics_service"
require "./registry"

module JoobQPro
  class MetricsCollector
    @process_id : Int64
    @registry : MetricsRegistry
    @loop = JoobQ::BackgroundLoop.new("metrics_collector")
    @passing = Atomic(Int32).new(0) # passes under way, to tell a loop that has really ended

    def initialize(
      metrics : Hash(String, JoobQPro::Metrics) | MetricsRegistry,
      @instance_id : String = System.hostname,
      @redis : Redis::PooledClient = JoobQ::RedisStore.instance.redis,
      @interval : Time::Span = 1.second,
      @error_backoff : Time::Span = 5.seconds,
    )
      Licensing.require!("metrics")
      # A supplied Hash is copied. Use a shared registry for dynamic registration.
      @registry = metrics.is_a?(MetricsRegistry) ? metrics : MetricsRegistry.new(metrics)
      @process_id = Process.pid
    end

    # Start metrics collection process. A failing collection (a Redis outage,
    # say) is logged and retried after a backoff instead of ending the loop.
    # Returns false when already running.
    def start_metrics_collection : Bool
      @loop.start do
        @passing.add(1)
        begin
          collect_and_store_metrics
          @interval
        rescue ex
          ::Log.warn &.emit("Metrics collection failed",
            error_class: ex.class.name, error: ex.message)
          @error_backoff
        ensure
          @passing.sub(1)
        end
      end
    end

    # Stops the collection loop and waits up to 5 seconds for an in-flight
    # collection to finish (BackgroundLoop#stop logs a warning and gives up
    # after that). Returns false when the loop was not running.
    def stop_metrics_collection : Bool
      @loop.stop
    end

    # Stops the loop, waiting up to `wait`; true when no pass is under way afterwards (whether or not it was running).
    def stop_within(wait : Time::Span) : Bool
      @loop.stop(wait)
      @passing.get == 0
    end

    # Collect and store per-queue metrics into Redis
    def collect_and_store_metrics
      @registry.snapshot.each do |queue_name, queue_metrics|
        # Update queue metrics from actual queue to ensure accuracy
        if queue = @registry.queue(queue_name) || JoobQ.queues[queue_name]?
          queue_metrics.current_size = queue.size
          # Note: Worker counts are set during metrics initialization and should be accurate
          # as they come from the queue configuration
        end

        # Sync retry and dead counts from Redis stats
        sync_retry_and_dead_counts(queue_name, queue_metrics)

        metrics_key = Metrics.process_key(@instance_id, @process_id, queue_name)
        @redis.hmset metrics_key, collect_queue_metrics(queue_metrics)
      end
    end

    # Sync retry and dead counts from Redis statistics
    private def sync_retry_and_dead_counts(queue_name : String, queue_metrics : JoobQPro::Metrics)
      begin
        counts = @redis.pipelined do |pipe|
          pipe.hget(JoobQ::Keys.stat("retries"), queue_name)
          pipe.hget(JoobQ::Keys.stat("dead_letter"), queue_name)
        end
        retry_count = counts[0].as(String?)
        if retry_count
          retries = retry_count.to_i64
          # Update the metrics atomic counter to match Redis
          current_retried = queue_metrics.retried.get
          if retries > current_retried
            queue_metrics.retried.set(retries)
            ::Log.debug &.emit("Synced retry count from Redis",
              queue: queue_name,
              redis_count: retries,
              previous_count: current_retried)
          end
        end

        # Get dead letter count from Redis
        dead_count = counts[1].as(String?)
        if dead_count
          dead = dead_count.to_i64
          # Update the metrics atomic counter to match Redis
          current_dead = queue_metrics.dead.get
          if dead > current_dead
            queue_metrics.dead.set(dead)
            ::Log.debug &.emit("Synced dead count from Redis",
              queue: queue_name,
              redis_count: dead,
              previous_count: current_dead)
          end
        end

        # Log if no stats found in Redis
        if retry_count.nil? && dead_count.nil?
          ::Log.debug &.emit("No retry/dead stats found in Redis for queue", queue: queue_name)
        end
      rescue ex
        ::Log.warn &.emit("Failed to sync retry/dead counts from Redis", queue: queue_name, error: ex.message)
      end
    end

    # Collect metrics for a single queue
    def collect_queue_metrics(queue_metrics)
      metrics = queue_metrics.metrics.to_h

      # Validate and sanitize metrics data
      metrics.each do |key, value|
        case key.to_s
        when "percent_completed", "percent_retried", "percent_dead", "percent_busy",
             "worker_utilization", "error_rate_trend", "failed_job_rate"
          metrics[key] = value.to_f.clamp(0.0, 100.0)
        when "jobs_completed_per_second", "errors_per_second", "queue_reduction_rate",
             "job_wait_time", "job_execution_time", "average_jobs_in_flight"
          metrics[key] = value.to_f.clamp(0.0, Float64::MAX)
        when "completed", "retried", "dead", "busy", "current_size", "total_workers", "running_workers"
          metrics[key] = value.to_i64.clamp(0_i64, Int64::MAX)
        end
      end

      metrics[:instance_id] = @instance_id
      metrics[:process_id] = @process_id
      metrics[:last_updated] = Time.local.to_unix
      metrics
    end
  end
end
