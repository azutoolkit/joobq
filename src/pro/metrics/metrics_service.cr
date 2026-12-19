require "./metrics"
require "./redis_info"

module JoobQPro
  module StatsUtils
    def self.percent_of(value : Number, total : Number) : Float64
      if total.to_f == 0 || value.to_f <= 0
        0.0
      else
        percentage = (value.to_f / total.to_f * 100)
        percentage = 100.0 if percentage > 100.0 # Optional: Cap at 100%
        percentage.round(2)
      end
    end

    def self.format_latency(latency_in_seconds : Float64) : String
      if latency_in_seconds >= 1
        "#{latency_in_seconds.round(2)}s"
      else
        "#{(latency_in_seconds * 1000).round(2)}ms"
      end
    end
  end

  # Class to handle overtime series data with Redis persistence
  class OvertimeSeries
    alias SeriesData = Array(NamedTuple(x: String, y: Float64 | Int64))
    alias Series = NamedTuple(name: String, type: String, data: SeriesData)

    # Extended retention: 60 data points = 1 hour at 1-minute intervals
    MAX_DATA_POINTS = 60

    # Every access to the live series and to the completion-rate state (`@last_completed`, `@last_timestamp`) is
    # guarded by `@lock`; `overtime_series` hands readers a deep snapshot, never the live array.
    @overtime_series : Array(Series) = [] of Series
    @redis : Redis::PooledClient
    @last_completed : Int64 = 0_i64
    @last_timestamp : Time = Time.utc
    @lock = Sync::Mutex.new

    @@instance : OvertimeSeries?
    @@instance_lock = Sync::Mutex.new

    def self.instance : OvertimeSeries
      @@instance_lock.synchronize { @@instance ||= new }
    end

    # The process-wide instance if something created it; never creates it.
    def self.instance? : OvertimeSeries?
      @@instance_lock.synchronize { @@instance }
    end

    def initialize(@redis : Redis::PooledClient = JoobQ::RedisStore.instance.redis)
      @overtime_series << {name: "Enqueued", type: "column", data: SeriesData.new(MAX_DATA_POINTS)}
      @overtime_series << {name: "Completed", type: "line", data: SeriesData.new(MAX_DATA_POINTS)}
      @last_timestamp = Time.utc
    end

    # A copy of the series taken under the lock: later updates do not change it.
    def overtime_series : Array(Series)
      @lock.synchronize do
        @overtime_series.map { |series| {name: series[:name], type: series[:type], data: series[:data].dup} }
      end
    end

    # Update with fresh data from Redis
    def update : Nil
      # The queue sizes are read before taking the lock, so no LLEN round trip is made while holding it.
      enqueued = calculate_global_enqueued

      @lock.synchronize do
        # The rate reads and replaces `@last_completed`/`@last_timestamp`, so it runs under the lock (one HGET).
        append(Time.local.to_rfc3339, enqueued, calculate_completion_rate)
      end
    end

    # Backward compatibility - allow manual updates
    def update(enqueued : Float64 | Int64, jobs_completed_per_second : Float64 | Int64) : Nil
      @lock.synchronize { append(Time.local.to_rfc3339, enqueued, jobs_completed_per_second) }
    end

    def current_state : Hash(String, Int32)
      @lock.synchronize do
        {
          "queue_size_points" => @overtime_series.first[:data].size,
          "completed_points"  => @overtime_series.last[:data].size,
          "max_data_points"   => MAX_DATA_POINTS,
        }
      end
    end

    # Appends one point to each series and keeps the last MAX_DATA_POINTS. Callers hold `@lock`.
    private def append(time : String, enqueued : Float64 | Int64, completed : Float64 | Int64) : Nil
      enqueued_data = @overtime_series.first[:data]
      completed_data = @overtime_series.last[:data]

      enqueued_data << {x: time, y: enqueued}
      completed_data << {x: time, y: completed}

      enqueued_data.shift if enqueued_data.size > MAX_DATA_POINTS
      completed_data.shift if completed_data.size > MAX_DATA_POINTS
    end

    # Calculate global enqueued jobs (current size across all queues)
    private def calculate_global_enqueued : Int64
      total_enqueued = 0_i64

      # Get current queue sizes from all queues
      JoobQ.queues.each do |queue_name, queue|
        queue_size = @redis.llen(JoobQ::Keys.queue(queue_name))
        total_enqueued += queue_size
      end

      total_enqueued
    end

    # Calculate jobs completed per second
    private def calculate_completion_rate : Float64
      current_time = Time.utc
      time_diff = (current_time - @last_timestamp).total_seconds

      # Avoid division by zero
      return 0.0 if time_diff <= 0

      # Get current total completed
      total_completed_str = @redis.hget(JoobQ::Keys.stat("total_completed"), "global")
      current_completed = total_completed_str ? total_completed_str.to_i64 : 0_i64

      # Calculate rate
      if @last_completed > 0
        jobs_completed = current_completed - @last_completed
        rate = (jobs_completed.to_f / time_diff).round(2)
      else
        rate = 0.0
      end

      # Update tracking values
      @last_completed = current_completed
      @last_timestamp = current_time

      # Return rate (ensure non-negative)
      rate.clamp(0.0, Float64::MAX)
    end
  end

  class MetricsService
    alias QueueMetricsData = Hash(String, String | Float64 | Int64)
    alias GlobalMetricsData = Hash(String, RedisInfo::Data | Array(OvertimeSeries::Series) | QueueMetricsData)

    NON_METRIC_KEYS = %w[
      instance_id
      process_id
      last_updated
      started_at
      throttle_limit
      name
      job_type
      status
      throttle_period
      redis_info
      overtime_series
    ]
    MAX_METRICS = %w[
      running_workers
    ]
    AVERAGES_METRICS = %w[
      jobs_completed_per_second
      errors_per_second
      enqueued_per_second
      job_wait_time
      job_execution_time
      worker_utilization
      error_rate_trend
      failed_job_rate
      percent_completed
      percent_retried
      percent_dead
      percent_busy
      queue_reduction_rate
      average_jobs_in_flight
    ]

    @redis : Redis::PooledClient
    @queues : Hash(String, JoobQ::BaseQueue)
    @instance_id : String
    @process_id : Int64
    @overtime_series : OvertimeSeries

    # Initialize the manager with Redis and queue details
    def initialize(@instance_id : String = System.hostname,
                   @redis : Redis::PooledClient = JoobQ::RedisStore.instance.redis)
      Licensing.require!("metrics")
      @queues = JoobQ.queues
      @process_id = Process.pid
      @overtime_series = OvertimeSeries.instance
    end

    # Aggregate metrics across all queues
    def all_queue_metrics : Hash(String, QueueMetricsData)
      queue_metrics_data = {} of String => QueueMetricsData

      # Initialize metrics for each queue
      JoobQ.queues.each_key do |queue_name|
        queue_metrics_data[queue_name] = initialize_metric_store
        queue_metrics_data[queue_name]["name"] = queue_name
      end

      # Aggregate queue-specific hash metrics
      aggregate_queue_hash_metrics(queue_metrics_data)

      queue_metrics_data
    end

    # Get metrics for a specific queue
    def get_metrics_for(queue_name : String) : QueueMetricsData
      metrics = initialize_metric_store
      metrics["name"] = queue_name

      # Get metrics from queue-specific hashes
      completed = @redis.hget(JoobQ::Keys.stat("completed"), queue_name)
      metrics["completed"] = completed ? completed.to_i64 : 0_i64

      processed = @redis.hget(JoobQ::Keys.stat("processed"), queue_name)
      metrics["current_size"] = processed ? processed.to_i64 : 0_i64

      retried = @redis.hget(JoobQ::Keys.stat("retries"), queue_name)
      metrics["retried"] = retried ? retried.to_i64 : 0_i64

      dead = @redis.hget(JoobQ::Keys.stat("dead_letter"), queue_name)
      metrics["dead"] = dead ? dead.to_i64 : 0_i64

      # Get error counts
      error_count = @redis.hget(JoobQ::Keys::ERROR_COUNTS, queue_name)
      if error_count
        metrics["errors_per_second"] = error_count.to_f64
      end

      metrics
    end

    # Aggregate global metrics across all queues
    def global_metrics : GlobalMetricsData
      result = GlobalMetricsData.new
      data = initialize_metric_store

      # Get global totals from hash fields
      total_processed = @redis.hget(JoobQ::Keys.stat("total_processed"), "global")
      data["current_size"] = total_processed ? total_processed.to_i64 : 0_i64

      total_completed = @redis.hget(JoobQ::Keys.stat("total_completed"), "global")
      data["completed"] = total_completed ? total_completed.to_i64 : 0_i64

      total_retries = @redis.hget(JoobQ::Keys.stat("total_retries"), "global")
      data["retried"] = total_retries ? total_retries.to_i64 : 0_i64

      total_dead = @redis.hget(JoobQ::Keys.stat("total_dead_letter"), "global")
      data["dead"] = total_dead ? total_dead.to_i64 : 0_i64

      # Also aggregate from queue-level hashes as fallback/verification
      aggregate_hash_totals(data)

      # Aggregate detailed metrics from per-instance/per-process keys
      aggregate_detailed_metrics(data)

      # Update overtime series with fresh data from Redis
      @overtime_series.update

      result["stats"] = data
      result["overtime_series"] = @overtime_series.overtime_series
      result["redis_info"] = RedisInfo.info
      result
    end

    # Aggregate metrics from queue-level hashes
    private def aggregate_queue_hash_metrics(queue_metrics : Hash(String, QueueMetricsData))
      # Aggregate completed counts per queue
      completed_hash = @redis.hgetall(JoobQ::Keys.stat("completed"))
      completed_hash.each do |queue_name, value|
        if queue_metrics.has_key?(queue_name)
          queue_metrics[queue_name]["completed"] = value.to_i64
        end
      end

      # Aggregate processed counts per queue
      processed_hash = @redis.hgetall(JoobQ::Keys.stat("processed"))
      processed_hash.each do |queue_name, value|
        if queue_metrics.has_key?(queue_name)
          queue_metrics[queue_name]["current_size"] = value.to_i64
        end
      end

      # Aggregate retry counts per queue
      retries_hash = @redis.hgetall(JoobQ::Keys.stat("retries"))
      retries_hash.each do |queue_name, value|
        if queue_metrics.has_key?(queue_name)
          queue_metrics[queue_name]["retried"] = value.to_i64
        end
      end

      # Aggregate dead letter counts per queue
      dead_hash = @redis.hgetall(JoobQ::Keys.stat("dead_letter"))
      dead_hash.each do |queue_name, value|
        if queue_metrics.has_key?(queue_name)
          queue_metrics[queue_name]["dead"] = value.to_i64
        end
      end

      # Aggregate error counts per queue
      error_counts = @redis.hgetall(JoobQ::Keys::ERROR_COUNTS)
      error_counts.each do |queue_name, value|
        if queue_metrics.has_key?(queue_name)
          queue_metrics[queue_name]["errors_per_second"] = value.to_f64
        end
      end

      # Aggregate detailed metrics per queue from per-instance/per-process keys
      queue_metrics.each_key do |queue_name|
        aggregate_queue_detailed_metrics(queue_name, queue_metrics[queue_name])
      end
    end

    # Aggregate detailed metrics for a specific queue
    private def aggregate_queue_detailed_metrics(queue_name : String, queue_data : QueueMetricsData)
      # Scan for metrics keys for this specific queue
      metrics_keys = scan_keys(Metrics.process_key("*", "*", queue_name))

      return if metrics_keys.empty?

      # Accumulate metrics for averaging
      total_job_wait_time = 0.0
      total_job_execution_time = 0.0
      total_worker_utilization = 0.0
      total_error_rate_trend = 0.0
      total_failed_job_rate = 0.0
      total_average_jobs_in_flight = 0.0
      total_jobs_completed_per_second = 0.0
      total_enqueued_per_second = 0.0
      total_queue_reduction_rate = 0.0
      total_workers = 0_i64
      max_running_workers = 0_i64
      total_busy = 0_i64
      instance_count = 0

      metrics_keys.each do |key|
        metrics_hash = @redis.hgetall(key)
        next if metrics_hash.empty?

        instance_count += 1

        # Aggregate numeric metrics
        total_job_wait_time += metrics_hash["job_wait_time"]?.try(&.to_f64) || 0.0
        total_job_execution_time += metrics_hash["job_execution_time"]?.try(&.to_f64) || 0.0
        total_worker_utilization += metrics_hash["worker_utilization"]?.try(&.to_f64) || 0.0
        total_error_rate_trend += metrics_hash["error_rate_trend"]?.try(&.to_f64) || 0.0
        total_failed_job_rate += metrics_hash["failed_job_rate"]?.try(&.to_f64) || 0.0
        total_average_jobs_in_flight += metrics_hash["average_jobs_in_flight"]?.try(&.to_f64) || 0.0
        total_jobs_completed_per_second += metrics_hash["jobs_completed_per_second"]?.try(&.to_f64) || 0.0
        total_enqueued_per_second += metrics_hash["enqueued_per_second"]?.try(&.to_f64) || 0.0
        total_queue_reduction_rate += metrics_hash["queue_reduction_rate"]?.try(&.to_f64) || 0.0
        total_workers += metrics_hash["total_workers"]?.try(&.to_i64) || 0_i64
        max_running_workers = [max_running_workers, metrics_hash["running_workers"]?.try(&.to_i64) || 0_i64].max
        total_busy += metrics_hash["busy"]?.try(&.to_i64) || 0_i64
      end

      # Calculate averages if we have instances
      if instance_count > 0
        queue_data["job_wait_time"] = (total_job_wait_time / instance_count).round(2)
        queue_data["job_execution_time"] = (total_job_execution_time / instance_count).round(2)
        queue_data["worker_utilization"] = (total_worker_utilization / instance_count).round(2)
        queue_data["error_rate_trend"] = (total_error_rate_trend / instance_count).round(2)
        queue_data["failed_job_rate"] = (total_failed_job_rate / instance_count).round(2)
        queue_data["average_jobs_in_flight"] = (total_average_jobs_in_flight / instance_count).round(2)
        queue_data["jobs_completed_per_second"] = (total_jobs_completed_per_second / instance_count).round(2)
        queue_data["enqueued_per_second"] = (total_enqueued_per_second / instance_count).round(2)
        queue_data["queue_reduction_rate"] = (total_queue_reduction_rate / instance_count).round(2)
      end

      # Update worker counts
      queue_data["total_workers"] = total_workers
      queue_data["running_workers"] = max_running_workers

      # Calculate percentages based on totals
      total = queue_data["completed"].as(Int64) + queue_data["retried"].as(Int64) + queue_data["dead"].as(Int64)
      if total > 0
        queue_data["percent_completed"] = StatsUtils.percent_of(queue_data["completed"].as(Int64), total)
        queue_data["percent_retried"] = StatsUtils.percent_of(queue_data["retried"].as(Int64), total)
        queue_data["percent_dead"] = StatsUtils.percent_of(queue_data["dead"].as(Int64), total)
      end

      if total_workers > 0
        queue_data["percent_busy"] = StatsUtils.percent_of(total_busy, total_workers)
      end
    end

    # Aggregate totals from queue-level hashes for global metrics
    private def aggregate_hash_totals(data : QueueMetricsData)
      # Sum up all completed jobs across queues
      completed_hash = @redis.hgetall(JoobQ::Keys.stat("completed"))
      total_completed = completed_hash.values.sum { |v| v.to_i64 }
      data["completed"] = [data["completed"].as(Int64), total_completed].max

      # Sum up all processed jobs across queues
      processed_hash = @redis.hgetall(JoobQ::Keys.stat("processed"))
      total_processed = processed_hash.values.sum { |v| v.to_i64 }
      data["current_size"] = [data["current_size"].as(Int64), total_processed].max

      # Sum up all retried jobs across queues
      retries_hash = @redis.hgetall(JoobQ::Keys.stat("retries"))
      total_retries = retries_hash.values.sum { |v| v.to_i64 }
      data["retried"] = [data["retried"].as(Int64), total_retries].max

      # Sum up all dead letter jobs across queues
      dead_hash = @redis.hgetall(JoobQ::Keys.stat("dead_letter"))
      total_dead = dead_hash.values.sum { |v| v.to_i64 }
      data["dead"] = [data["dead"].as(Int64), total_dead].max

      # Sum up all errors across queues
      error_counts = @redis.hgetall(JoobQ::Keys::ERROR_COUNTS)
      total_errors = error_counts.values.sum { |v| v.to_f64 }
      data["errors_per_second"] = total_errors.round(2)
    end

    # Aggregate detailed metrics from per-instance/per-process keys
    private def aggregate_detailed_metrics(data : QueueMetricsData)
      # Scan for all metrics keys (see `Metrics.process_key`: hostname, pid and queue name under JoobQ's stats family)
      metrics_keys = scan_keys(Metrics.process_key("*", "*", "*"))

      return if metrics_keys.empty?

      # Accumulate metrics for averaging
      total_job_wait_time = 0.0
      total_job_execution_time = 0.0
      total_worker_utilization = 0.0
      total_error_rate_trend = 0.0
      total_failed_job_rate = 0.0
      total_average_jobs_in_flight = 0.0
      total_jobs_completed_per_second = 0.0
      total_enqueued_per_second = 0.0
      total_queue_reduction_rate = 0.0
      total_workers = 0_i64
      total_running_workers = 0_i64
      total_busy = 0_i64
      instance_count = 0

      metrics_keys.each do |key|
        # Skip non-metric keys
        next if key.ends_with?(":global") || key.count(':') < 4

        metrics_hash = @redis.hgetall(key)
        next if metrics_hash.empty?

        instance_count += 1

        # Aggregate numeric metrics
        if wait_time = metrics_hash["job_wait_time"]?
          total_job_wait_time += wait_time.to_f64
        end

        if exec_time = metrics_hash["job_execution_time"]?
          total_job_execution_time += exec_time.to_f64
        end

        if utilization = metrics_hash["worker_utilization"]?
          total_worker_utilization += utilization.to_f64
        end

        if error_rate = metrics_hash["error_rate_trend"]?
          total_error_rate_trend += error_rate.to_f64
        end

        if failed_rate = metrics_hash["failed_job_rate"]?
          total_failed_job_rate += failed_rate.to_f64
        end

        if avg_jobs = metrics_hash["average_jobs_in_flight"]?
          total_average_jobs_in_flight += avg_jobs.to_f64
        end

        if completed_per_sec = metrics_hash["jobs_completed_per_second"]?
          total_jobs_completed_per_second += completed_per_sec.to_f64
        end

        if enqueued_per_sec = metrics_hash["enqueued_per_second"]?
          total_enqueued_per_second += enqueued_per_sec.to_f64
        end

        if reduction_rate = metrics_hash["queue_reduction_rate"]?
          total_queue_reduction_rate += reduction_rate.to_f64
        end

        if total_w = metrics_hash["total_workers"]?
          total_workers += total_w.to_i64
        end

        if running_w = metrics_hash["running_workers"]?
          total_running_workers = [total_running_workers, running_w.to_i64].max
        end

        if busy = metrics_hash["busy"]?
          total_busy += busy.to_i64
        end
      end

      # Calculate averages if we have instances
      if instance_count > 0
        data["job_wait_time"] = (total_job_wait_time / instance_count).round(2)
        data["job_execution_time"] = (total_job_execution_time / instance_count).round(2)
        data["worker_utilization"] = (total_worker_utilization / instance_count).round(2)
        data["error_rate_trend"] = (total_error_rate_trend / instance_count).round(2)
        data["failed_job_rate"] = (total_failed_job_rate / instance_count).round(2)
        data["average_jobs_in_flight"] = (total_average_jobs_in_flight / instance_count).round(2)
        data["jobs_completed_per_second"] = (total_jobs_completed_per_second / instance_count).round(2)
        data["enqueued_per_second"] = (total_enqueued_per_second / instance_count).round(2)
        data["queue_reduction_rate"] = (total_queue_reduction_rate / instance_count).round(2)
      end

      # Update worker counts
      data["total_workers"] = total_workers
      data["running_workers"] = total_running_workers

      # Calculate percentages based on totals
      total = data["completed"].as(Int64) + data["retried"].as(Int64) + data["dead"].as(Int64)
      if total > 0
        data["percent_completed"] = StatsUtils.percent_of(data["completed"].as(Int64), total)
        data["percent_retried"] = StatsUtils.percent_of(data["retried"].as(Int64), total)
        data["percent_dead"] = StatsUtils.percent_of(data["dead"].as(Int64), total)
      end

      if total_workers > 0
        data["percent_busy"] = StatsUtils.percent_of(total_busy, total_workers)
      end
    end

    # Efficiently scan Redis keys
    private def scan_keys(pattern : String) : Array(String)
      keys = [] of String
      cursor = "0"

      loop do
        response = @redis.scan(cursor, match: pattern, count: 1000)
        cursor = response[0].to_s
        keys += response[1].as(Array(Redis::RedisValue)).map(&.to_s)
        break if cursor == "0"
      end

      keys
    end

    # Initialize a default metrics hash
    private def initialize_metric_store : QueueMetricsData
      {
        "name"                      => "Global",
        "total_workers"             => 0_i64,
        "current_size"              => 0_i64,
        "completed"                 => 0_i64,
        "retried"                   => 0_i64,
        "dead"                      => 0_i64,
        "running_workers"           => 0_i64,
        "jobs_completed_per_second" => 0.0,
        "queue_reduction_rate"      => 0.0,
        "errors_per_second"         => 0.0,
        "enqueued_per_second"       => 0.0,
        "job_wait_time"             => 0.0,
        "job_execution_time"        => 0.0,
        "worker_utilization"        => 0.0,
        "error_rate_trend"          => 0.0,
        "failed_job_rate"           => 0.0,
        "average_jobs_in_flight"    => 0.0,
        "percent_completed"         => 0.0,
        "percent_retried"           => 0.0,
        "percent_dead"              => 0.0,
        "percent_busy"              => 0.0,
      }
    end

    # Calculate averages for specific metrics
    private def calculate_averages(metrics : QueueMetricsData, count : Int32) : QueueMetricsData
      return metrics if count <= 0

      AVERAGES_METRICS.each do |key|
        metrics[key] = (metrics[key].as(Int64 | Float64) / count).round(2)
      end

      metrics
    end
  end
end
