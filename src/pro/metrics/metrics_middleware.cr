require "joobq"
require "./metrics"
require "./metrics_collector"
require "./registry"
require "./percentiles/*"
require "./alerting/*"

module JoobQPro
  module Middleware
    class Metrics
      include ::JoobQ::Middleware
      @@instance : Metrics?
      @@instance_lock = Sync::Mutex.new

      def self.instance : Metrics
        @@instance_lock.synchronize { @@instance ||= new }
      end

      # The process-wide instance if something created it; never creates it.
      def self.instance? : Metrics?
        @@instance_lock.synchronize { @@instance }
      end

      # A snapshot for inspection. Counters remain shared; changing the returned
      # map cannot race registration or the collector.
      def metrics_by_queue : Hash(String, JoobQPro::Metrics)
        @registry.snapshot
      end

      # Metrics collector for background data collection
      getter metrics_collector : MetricsCollector

      # Percentile tracker for p50/p95/p99 calculations
      getter percentile_tracker : JoobQPro::Percentiles::PercentileTracker

      # Alert manager for threshold monitoring
      getter alert_manager : JoobQPro::Alerting::AlertManager

      # Stops the process-wide metrics loops that exist, and builds none to stop it (asking for `instance` just to
      # stop it would start its loops first): the middleware singleton (collector, evaluator, snapshots), and the
      # alert manager and percentile tracker even when they were created without it. False when nothing existed.
      #
      # The loops are stopped at the same time, each given `wait`. Returns true when every loop that existed has
      # ended (also when none existed), false when one was still in a pass after its time.
      def self.stop_if_started(wait : Time::Span = 5.seconds) : Bool
        steps = [] of Proc(Bool)
        instance?.try { |metrics| steps.concat(metrics.stop_steps(wait)) }
        JoobQPro::Alerting::AlertManager.instance?.try { |manager| steps << -> { manager.stop_evaluator_within(wait) } }
        JoobQPro::Percentiles::PercentileTracker.instance?.try { |tracker| steps << -> { tracker.stop_snapshot_collector_within(wait) } }
        stop_together(steps, wait)
      end

      # Runs the steps at the same time; false when one answers false, fails, or is not done shortly after `wait`.
      def self.stop_together(steps : Array(Proc(Bool)), wait : Time::Span) : Bool
        return true if steps.empty?

        done = Channel(Bool).new(steps.size)
        steps.each do |step|
          spawn do
            done.send(step.call)
          rescue ex
            ::Log.warn &.emit("A metrics loop could not be stopped", error: ex.message)
            done.send(false)
          end
        end
        all = true
        deadline = Time.instant + wait + 500.milliseconds
        steps.size.times do
          select
          when ok = done.receive
            all &&= ok
          when timeout({deadline - Time.instant, Time::Span.zero}.max)
            return false
          end
        end
        all
      end

      def initialize
        Licensing.require!("metrics")
        @registry = MetricsRegistry.new
        @metrics_collector = MetricsCollector.new(@registry)
        @metrics_collector.start_metrics_collection
        @percentile_tracker = JoobQPro::Percentiles::PercentileTracker.instance
        @alert_manager = JoobQPro::Alerting::AlertManager.instance
        register_endpoints
        start_alert_evaluator
      end

      # Stops the loops this middleware started: the metrics collector, the alert evaluator and the percentile
      # snapshots (each waits for an iteration under way). The middleware is a process-wide singleton
      # (`Metrics.instance`); `JoobQPro.shutdown` stops it, and so can an embedder or a spec.
      def stop(wait : Time::Span = 5.seconds) : Bool
        self.class.stop_together(stop_steps(wait), wait)
      end

      # The three loops' stop steps, for `stop` and `stop_if_started`.
      protected def stop_steps(wait : Time::Span) : Array(Proc(Bool))
        steps = [] of Proc(Bool)
        steps << -> { @metrics_collector.stop_within(wait) }
        steps << -> { @alert_manager.stop_evaluator_within(wait) }
        steps << -> { @percentile_tracker.stop_snapshot_collector_within(wait) }
        steps
      end

      def matches?(job : JoobQ::Job, queue : JoobQ::BaseQueue) : Bool
        true
      end

      private def queue_metrics(queue : JoobQ::BaseQueue) : JoobQPro::Metrics
        @registry.fetch(queue.name, queue) do
          JoobQPro::Metrics.new(
            name: queue.name, job_type: queue.job_type,
            total_workers: queue.total_workers, running_workers: queue.running_workers,
            status: queue.status, throttle_limit: queue.throttle_limit)
        end
      end

      def call(job : JoobQ::Job, queue : JoobQ::BaseQueue, worker_id : String, next_middleware : ->) : Nil
        metrics = queue_metrics(queue)
        # Queue depth is sampled by the collector; an LLEN for every job adds
        # a network round trip and competes with delivery for pool capacity.
        metrics.increment_busy
        wait_time = Time.instant - job.enqueue_time
        metrics.add_job_wait_time(wait_time)

        # Record wait time for percentile tracking
        @percentile_tracker.record_wait_time(queue.name, wait_time.total_seconds)

        start_time = Time.instant
        begin
          next_middleware.call
          execution_time = Time.instant - start_time
          metrics.add_job_execution_time(execution_time)
          metrics.increment_completed

          # Record execution time for percentile tracking
          @percentile_tracker.record_execution_time(queue.name, execution_time.total_seconds)
        rescue ex : Exception
          execution_time = Time.instant - start_time
          metrics.add_job_execution_time(execution_time)

          # Record execution time even on failure for percentile tracking
          @percentile_tracker.record_execution_time(queue.name, execution_time.total_seconds)

          # Note: Retry and dead counters are synced from Redis stats every second
          # in the metrics collector, as they are tracked by the Redis store operations
          raise ex
        ensure
          metrics.decrement_busy
        end
      end

      private def register_endpoints
        JoobQ::APIHandler.register_endpoint "GET", "/joobq/queues", ->(context : HTTP::Server::Context) do
          context.response.content_type = "application/json"
          context.response.print(MetricsService.new.all_queue_metrics.to_json)
        end

        JoobQ::APIHandler.register_endpoint "GET", "/joobq/metrics", ->(context : HTTP::Server::Context) do
          context.response.content_type = "application/json"

          # Create a fresh MetricsService instance to avoid caching issues
          # and ensure we get the most current metrics data
          metrics_service = MetricsService.new

          # Get fresh global metrics - now includes all detailed metrics aggregated
          # from per-instance/per-process keys
          global_metrics = metrics_service.global_metrics

          context.response.print(global_metrics.to_json)
        end

        # Percentile metrics endpoint
        JoobQ::APIHandler.register_endpoint "GET", "/joobq/percentiles", ->(context : HTTP::Server::Context) do
          context.response.content_type = "application/json"
          tracker = JoobQPro::Percentiles::PercentileTracker.instance

          result = {
            global:  tracker.global_percentiles,
            queues:  tracker.all_queue_percentiles,
            history: tracker.historical_snapshots(12),
          }

          context.response.print(result.to_json)
        end

        # Alerts endpoint
        JoobQ::APIHandler.register_endpoint "GET", "/joobq/alerts", ->(context : HTTP::Server::Context) do
          context.response.content_type = "application/json"
          manager = JoobQPro::Alerting::AlertManager.instance

          result = {
            summary: manager.summary,
            active:  manager.active_alerts,
            pending: manager.pending_alerts_info,
            history: manager.alert_history(50),
            rules:   manager.rules,
          }

          context.response.print(result.to_json)
        end

        # Alert acknowledgment endpoint
        JoobQ::APIHandler.register_endpoint "POST", "/joobq/alerts/:id/acknowledge", ->(context : HTTP::Server::Context) do
          context.response.content_type = "application/json"
          alert_id = context.request.path.split("/")[-2]

          # Parse body for acknowledger name
          body = context.request.body.try(&.gets_to_end) || "{}"
          json = JSON.parse(body)
          by = json["by"]?.try(&.as_s) || "api"

          manager = JoobQPro::Alerting::AlertManager.instance
          if alert = manager.acknowledge_alert(alert_id, by)
            context.response.print({success: true, alert: alert}.to_json)
          else
            context.response.status = HTTP::Status::NOT_FOUND
            context.response.print({success: false, error: "Alert not found"}.to_json)
          end
        end
      end

      # Start background alert evaluation
      private def start_alert_evaluator
        @alert_manager.start_evaluator(->build_metrics_hash)
      end

      # Build a metrics hash for alert evaluation
      private def build_metrics_hash : Hash(String, Float64 | Int64 | String)
        result = {} of String => Float64 | Int64 | String

        metrics_service = MetricsService.new
        global = metrics_service.global_metrics

        # Extract stats from global metrics
        if stats = global["stats"]?.as?(Hash(String, String | Float64 | Int64))
          stats.each do |key, value|
            case value
            when Float64
              result[key] = value
            when Int64
              result[key] = value
            when String
              result[key] = value
            end
          end
        end

        # Add percentile data
        percentiles = @percentile_tracker.global_percentiles
        result["wait_time_p50"] = percentiles.wait_time.p50
        result["wait_time_p95"] = percentiles.wait_time.p95
        result["wait_time_p99"] = percentiles.wait_time.p99
        result["execution_time_p50"] = percentiles.execution_time.p50
        result["execution_time_p95"] = percentiles.execution_time.p95
        result["execution_time_p99"] = percentiles.execution_time.p99

        result
      end
    end
  end
end
