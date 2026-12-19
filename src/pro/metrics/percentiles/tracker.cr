require "log"

module JoobQPro
  module Percentiles
    # Tracks percentile metrics for job wait times and execution times.
    #
    # Provides per-queue and global percentile tracking with automatic
    # periodic snapshots for historical analysis.
    #
    # Example:
    # ```
    # tracker = PercentileTracker.instance
    # tracker.record_wait_time("email", 0.150)    # 150ms wait
    # tracker.record_execution_time("email", 2.5) # 2.5s execution
    #
    # stats = tracker.wait_time_percentiles("email")
    # puts "p99 wait time: #{stats.p99}"
    # ```
    class PercentileTracker
      Log = ::Log.for("joobq_pro.percentiles")

      REDIS_KEY_PREFIX = "joobq_pro:percentiles"

      # How often to take snapshots (for historical data)
      SNAPSHOT_INTERVAL = 5.minutes

      # How long to retain historical snapshots
      RETENTION_PERIOD = 24.hours

      # Maximum number of historical snapshots to keep
      MAX_SNAPSHOTS = 288 # 24 hours at 5-minute intervals

      @@instance : PercentileTracker?
      @@instance_lock = Sync::Mutex.new

      def self.instance : PercentileTracker
        @@instance_lock.synchronize { @@instance ||= new }
      end

      # The process-wide instance if something created it; never creates it.
      def self.instance? : PercentileTracker?
        @@instance_lock.synchronize { @@instance }
      end

      # Per-queue histograms
      @wait_time_histograms : Hash(String, Histogram)
      @execution_time_histograms : Hash(String, Histogram)

      # Global histograms
      @global_wait_time : Histogram
      @global_execution_time : Histogram

      # Historical snapshots
      @snapshots : Array(PercentileSnapshot)
      @last_snapshot_time : Time

      # Mutex for thread safety
      @mutex : Mutex

      def initialize
        Licensing.require!("metrics")
        @wait_time_histograms = {} of String => Histogram
        @execution_time_histograms = {} of String => Histogram
        @global_wait_time = Histogram.new("global_wait_time")
        @global_execution_time = Histogram.new("global_execution_time")
        @snapshots = [] of PercentileSnapshot
        @last_snapshot_time = Time.utc
        @mutex = Mutex.new
        @collector = JoobQ::BackgroundLoop.new("percentile_snapshots")
        @snapshotting = Atomic(Int32).new(0)

        # Start background snapshot collection
        spawn_snapshot_collector
      end

      # Record a job wait time (time from enqueue to start processing)
      def record_wait_time(queue : String, seconds : Float64)
        @mutex.synchronize do
          # Per-queue histogram
          histogram = @wait_time_histograms[queue]? || begin
            h = Histogram.new("wait_time:#{queue}")
            @wait_time_histograms[queue] = h
            h
          end
          histogram.observe(seconds)

          # Global histogram
          @global_wait_time.observe(seconds)
        end
      end

      # Record a job execution time
      def record_execution_time(queue : String, seconds : Float64)
        @mutex.synchronize do
          # Per-queue histogram
          histogram = @execution_time_histograms[queue]? || begin
            h = Histogram.new("execution_time:#{queue}")
            @execution_time_histograms[queue] = h
            h
          end
          histogram.observe(seconds)

          # Global histogram
          @global_execution_time.observe(seconds)
        end
      end

      # Get wait time percentiles for a specific queue
      def wait_time_percentiles(queue : String) : PercentileStats?
        @mutex.synchronize do
          @wait_time_histograms[queue]?.try(&.percentiles)
        end
      end

      # Get execution time percentiles for a specific queue
      def execution_time_percentiles(queue : String) : PercentileStats?
        @mutex.synchronize do
          @execution_time_histograms[queue]?.try(&.percentiles)
        end
      end

      # Get global wait time percentiles
      def global_wait_time_percentiles : PercentileStats
        @mutex.synchronize do
          @global_wait_time.percentiles
        end
      end

      # Get global execution time percentiles
      def global_execution_time_percentiles : PercentileStats
        @mutex.synchronize do
          @global_execution_time.percentiles
        end
      end

      # Get all queue percentiles
      def all_queue_percentiles : Hash(String, QueuePercentiles)
        @mutex.synchronize do
          result = {} of String => QueuePercentiles
          queues = (@wait_time_histograms.keys + @execution_time_histograms.keys).uniq

          queues.each do |queue|
            result[queue] = QueuePercentiles.new(
              queue: queue,
              wait_time: @wait_time_histograms[queue]?.try(&.percentiles),
              execution_time: @execution_time_histograms[queue]?.try(&.percentiles)
            )
          end

          result
        end
      end

      # Get combined global percentiles data
      def global_percentiles : GlobalPercentiles
        @mutex.synchronize do
          GlobalPercentiles.new(
            wait_time: @global_wait_time.percentiles,
            execution_time: @global_execution_time.percentiles,
            snapshot_time: Time.utc
          )
        end
      end

      # Get historical snapshots
      def historical_snapshots(limit : Int32 = 12) : Array(PercentileSnapshot)
        @mutex.synchronize do
          @snapshots.last(limit)
        end
      end

      # Reset all histograms (useful for testing)
      def reset
        @mutex.synchronize do
          @wait_time_histograms.clear
          @execution_time_histograms.clear
          @global_wait_time.reset
          @global_execution_time.reset
          @snapshots.clear
        end
      end

      # Reset histograms for a specific queue
      def reset_queue(queue : String)
        @mutex.synchronize do
          @wait_time_histograms[queue]?.try(&.reset)
          @execution_time_histograms[queue]?.try(&.reset)
        end
      end

      # Take a snapshot of current percentiles
      private def take_snapshot
        @mutex.synchronize do
          snapshot = PercentileSnapshot.new(
            timestamp: Time.utc,
            global_wait_time: @global_wait_time.percentiles,
            global_execution_time: @global_execution_time.percentiles,
            queue_percentiles: all_queue_percentiles_unlocked
          )

          @snapshots << snapshot

          # Trim old snapshots
          if @snapshots.size > MAX_SNAPSHOTS
            @snapshots.shift(@snapshots.size - MAX_SNAPSHOTS)
          end

          @last_snapshot_time = Time.utc
        end
      end

      private def all_queue_percentiles_unlocked : Hash(String, QueuePercentiles)
        result = {} of String => QueuePercentiles
        queues = (@wait_time_histograms.keys + @execution_time_histograms.keys).uniq

        queues.each do |queue|
          result[queue] = QueuePercentiles.new(
            queue: queue,
            wait_time: @wait_time_histograms[queue]?.try(&.percentiles),
            execution_time: @execution_time_histograms[queue]?.try(&.percentiles)
          )
        end

        result
      end

      # Stops the periodic snapshot fiber (it starts with the tracker). False when it was not running.
      def stop_snapshot_collector : Bool
        @collector.stop
      end

      # Stops the snapshot fiber, waiting up to `wait`; true when no snapshot is under way afterwards.
      def stop_snapshot_collector_within(wait : Time::Span) : Bool
        @collector.stop(wait)
        @snapshotting.get == 0
      end

      # Background fiber for periodic snapshots
      private def spawn_snapshot_collector
        first = true
        @collector.start do
          if first
            first = false
            next SNAPSHOT_INTERVAL
          end

          @snapshotting.add(1)
          begin
            take_snapshot
          rescue ex
            Log.error { "Percentile snapshot failed: #{ex.message}" }
          ensure
            @snapshotting.sub(1)
          end
          SNAPSHOT_INTERVAL
        end
      end
    end

    # Percentiles for a specific queue
    struct QueuePercentiles
      include JSON::Serializable

      getter queue : String
      getter wait_time : PercentileStats?
      getter execution_time : PercentileStats?

      def initialize(@queue, @wait_time, @execution_time)
      end
    end

    # Global percentiles data
    struct GlobalPercentiles
      include JSON::Serializable

      getter wait_time : PercentileStats
      getter execution_time : PercentileStats
      getter snapshot_time : Time

      def initialize(@wait_time, @execution_time, @snapshot_time)
      end
    end

    # Historical snapshot of percentile data
    struct PercentileSnapshot
      include JSON::Serializable

      getter timestamp : Time
      getter global_wait_time : PercentileStats
      getter global_execution_time : PercentileStats
      getter queue_percentiles : Hash(String, QueuePercentiles)

      def initialize(
        @timestamp,
        @global_wait_time,
        @global_execution_time,
        @queue_percentiles,
      )
      end
    end
  end
end
