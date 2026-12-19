require "log"

module JoobQPro
  module Alerting
    # Manages alert rules, evaluates conditions, and tracks alert state.
    #
    # Example:
    # ```
    # manager = AlertManager.instance
    #
    # # Add a custom rule
    # manager.add_rule(AlertRule.new(
    #   name: "Custom Alert",
    #   metric: "error_rate_trend",
    #   operator: AlertOperator::GreaterThan,
    #   threshold: 3.0
    # ))
    #
    # # Evaluate rules against current metrics
    # manager.evaluate(metrics)
    #
    # # Get active alerts
    # alerts = manager.active_alerts
    # ```
    class AlertManager
      Log = ::Log.for("joobq_pro.alerting")

      REDIS_KEY_PREFIX       = "joobq_pro:alerts"
      EVALUATION_INTERVAL    = 30.seconds
      ALERT_RETENTION_PERIOD = 7.days

      @@instance : AlertManager?
      @@instance_lock = Sync::Mutex.new

      def self.instance : AlertManager
        @@instance_lock.synchronize { @@instance ||= new }
      end

      # The process-wide instance if something created it; never creates it.
      def self.instance? : AlertManager?
        @@instance_lock.synchronize { @@instance }
      end

      # Registered alert rules
      @rules : Hash(String, AlertRule)

      # Active alerts (keyed by rule_id)
      @active_alerts : Hash(String, Alert)

      # Pending alerts (condition met but duration not exceeded)
      @pending_alerts : Hash(String, PendingAlert)

      # Alert history (recent resolved alerts)
      @alert_history : Array(Alert)

      # Notification handlers
      @handlers : Array(AlertHandler)

      # Mutex for thread safety
      @mutex : Mutex

      # Last evaluation time
      @last_evaluation : Time

      def initialize
        Licensing.require!("alerting")
        @rules = {} of String => AlertRule
        @active_alerts = {} of String => Alert
        @pending_alerts = {} of String => PendingAlert
        @alert_history = [] of Alert
        @handlers = [] of AlertHandler
        @mutex = Mutex.new
        @last_evaluation = Time.utc

        # Add default rules
        load_default_rules
      end

      # Add a new alert rule
      def add_rule(rule : AlertRule)
        @mutex.synchronize do
          @rules[rule.id] = rule
          Log.info { "Alert rule added: #{rule.name}" }
        end
      end

      # Remove an alert rule
      def remove_rule(rule_id : String)
        @mutex.synchronize do
          if rule = @rules.delete(rule_id)
            Log.info { "Alert rule removed: #{rule.name}" }
            # Clear any associated alerts
            @active_alerts.delete(rule_id)
            @pending_alerts.delete(rule_id)
          end
        end
      end

      # Enable/disable a rule
      def set_rule_enabled(rule_id : String, enabled : Bool)
        @mutex.synchronize do
          if rule = @rules[rule_id]?
            @rules[rule_id] = AlertRule.new(
              id: rule.id,
              name: rule.name,
              description: rule.description,
              metric: rule.metric,
              operator: rule.operator,
              threshold: rule.threshold,
              duration: rule.duration,
              severity: rule.severity,
              queue: rule.queue,
              enabled: enabled,
              created_at: rule.created_at,
              labels: rule.labels
            )
          end
        end
      end

      # Get all rules
      def rules : Array(AlertRule)
        @mutex.synchronize { @rules.values }
      end

      # Get a specific rule
      def get_rule(rule_id : String) : AlertRule?
        @mutex.synchronize { @rules[rule_id]? }
      end

      # Register a notification handler
      def add_handler(handler : AlertHandler)
        @mutex.synchronize do
          @handlers << handler
        end
      end

      # Evaluate all rules against current metrics
      def evaluate(metrics : Hash(String, Float64 | Int64 | String))
        @mutex.synchronize do
          @last_evaluation = Time.utc

          @rules.each_value do |rule|
            next unless rule.enabled

            # Get the metric value
            value = get_metric_value(metrics, rule.metric, rule.queue)
            next unless value

            evaluate_rule(rule, value)
          end
        end
      end

      # Evaluate a single rule
      private def evaluate_rule(rule : AlertRule, value : Float64)
        violated = rule.violated?(value)

        if violated
          handle_violation(rule, value)
        else
          handle_resolution(rule)
        end
      end

      # Handle a rule violation
      private def handle_violation(rule : AlertRule, value : Float64)
        if rule.duration.total_seconds > 0
          # Rule has a duration requirement
          if pending = @pending_alerts[rule.id]?
            # Check if duration exceeded
            if (Time.utc - pending.started_at) >= rule.duration
              # Promote to active alert
              fire_alert(rule, value)
              @pending_alerts.delete(rule.id)
            else
              # Update pending alert value
              @pending_alerts[rule.id] = PendingAlert.new(
                rule_id: rule.id,
                started_at: pending.started_at,
                last_value: value
              )
            end
          elsif !@active_alerts.has_key?(rule.id)
            # Start pending alert
            @pending_alerts[rule.id] = PendingAlert.new(
              rule_id: rule.id,
              started_at: Time.utc,
              last_value: value
            )
          end
        else
          # No duration requirement, fire immediately
          fire_alert(rule, value) unless @active_alerts.has_key?(rule.id)
        end
      end

      # Fire a new alert
      private def fire_alert(rule : AlertRule, value : Float64)
        alert = Alert.new(
          rule_id: rule.id,
          rule_name: rule.name,
          severity: rule.severity,
          metric: rule.metric,
          current_value: value,
          threshold: rule.threshold,
          queue: rule.queue,
          message: "#{rule.name}: #{rule.metric} is #{value} (threshold: #{rule.condition_string})",
          labels: rule.labels
        )

        @active_alerts[rule.id] = alert
        Log.warn { "Alert fired: #{alert.message}" }

        # Notify handlers
        @handlers.each do |handler|
          spawn { handler.on_alert_fired(alert) }
        end
      end

      # Handle resolution (condition no longer met)
      private def handle_resolution(rule : AlertRule)
        # Clear pending alert
        @pending_alerts.delete(rule.id)

        # Resolve active alert
        if active = @active_alerts.delete(rule.id)
          resolved = active.resolve
          @alert_history << resolved
          trim_history

          Log.info { "Alert resolved: #{resolved.rule_name}" }

          # Notify handlers
          @handlers.each do |handler|
            spawn { handler.on_alert_resolved(resolved) }
          end
        end
      end

      # Get active alerts
      def active_alerts : Array(Alert)
        @mutex.synchronize { @active_alerts.values }
      end

      # Get pending alerts
      def pending_alerts_info : Array(PendingAlertInfo)
        @mutex.synchronize do
          @pending_alerts.map do |rule_id, pending|
            rule = @rules[rule_id]?
            PendingAlertInfo.new(
              rule_id: rule_id,
              rule_name: rule.try(&.name) || "Unknown",
              started_at: pending.started_at,
              duration_remaining: rule ? (rule.duration - (Time.utc - pending.started_at)) : 0.seconds,
              last_value: pending.last_value
            )
          end
        end
      end

      # Get alert history
      def alert_history(limit : Int32 = 100) : Array(Alert)
        @mutex.synchronize { @alert_history.last(limit) }
      end

      # Acknowledge an alert
      def acknowledge_alert(alert_id : String, by : String) : Alert?
        @mutex.synchronize do
          @active_alerts.each do |rule_id, alert|
            if alert.id == alert_id
              acknowledged = alert.acknowledge(by)
              @active_alerts[rule_id] = acknowledged
              Log.info { "Alert acknowledged: #{alert.rule_name} by #{by}" }

              # Notify handlers
              @handlers.each do |handler|
                spawn { handler.on_alert_acknowledged(acknowledged) }
              end

              return acknowledged
            end
          end
          nil
        end
      end

      # Get a summary of alert status
      def summary : AlertSummary
        @mutex.synchronize do
          AlertSummary.new(
            total_rules: @rules.size,
            enabled_rules: @rules.count { |_, r| r.enabled },
            active_alerts: @active_alerts.size,
            pending_alerts: @pending_alerts.size,
            critical_alerts: @active_alerts.count { |_, a| a.severity.critical? },
            error_alerts: @active_alerts.count { |_, a| a.severity.error? },
            warning_alerts: @active_alerts.count { |_, a| a.severity.warning? },
            info_alerts: @active_alerts.count { |_, a| a.severity.info? },
            last_evaluation: @last_evaluation
          )
        end
      end

      # Load default alert rules
      private def load_default_rules
        DefaultAlertRules.all.each do |rule|
          @rules[rule.id] = rule
        end
      end

      # Get metric value from metrics hash
      private def get_metric_value(
        metrics : Hash(String, Float64 | Int64 | String),
        metric_name : String,
        queue : String?,
      ) : Float64?
        # Try to get the value
        value = metrics[metric_name]?
        return nil unless value

        case value
        when Float64
          value
        when Int64
          value.to_f64
        else
          nil
        end
      end

      # Trim alert history to prevent memory growth
      private def trim_history
        max_history = 1000
        if @alert_history.size > max_history
          @alert_history.shift(@alert_history.size - max_history)
        end
      end

      @evaluator = JoobQ::BackgroundLoop.new("alert_evaluator")
      @evaluating = Atomic(Int32).new(0)

      # Start the background evaluator (the first evaluation comes after one interval). Does nothing when it
      # already runs.
      def start_evaluator(metrics_provider : -> Hash(String, Float64 | Int64 | String)) : Bool
        first = true
        @evaluator.start do
          if first
            first = false
            next EVALUATION_INTERVAL
          end

          @evaluating.add(1)
          begin
            evaluate(metrics_provider.call)
          rescue ex
            Log.error { "Alert evaluation failed: #{ex.message}" }
          ensure
            @evaluating.sub(1)
          end
          EVALUATION_INTERVAL
        end
      end

      # Stops the evaluator and waits for an evaluation under way. False when it was not running.
      def stop_evaluator : Bool
        @evaluator.stop
      end

      # Stops the evaluator, waiting up to `wait`; true when no evaluation is under way afterwards.
      def stop_evaluator_within(wait : Time::Span) : Bool
        @evaluator.stop(wait)
        @evaluating.get == 0
      end
    end

    # Tracks a pending alert (condition met but duration not exceeded)
    struct PendingAlert
      getter rule_id : String
      getter started_at : Time
      getter last_value : Float64

      def initialize(@rule_id, @started_at, @last_value)
      end
    end

    # Info about a pending alert for display
    struct PendingAlertInfo
      include JSON::Serializable

      getter rule_id : String
      getter rule_name : String
      getter started_at : Time
      getter duration_remaining_seconds : Float64
      getter last_value : Float64

      def initialize(@rule_id, @rule_name, @started_at, duration_remaining : Time::Span, @last_value)
        @duration_remaining_seconds = duration_remaining.total_seconds
      end
    end

    # Summary of alert system status
    struct AlertSummary
      include JSON::Serializable

      getter total_rules : Int32
      getter enabled_rules : Int32
      getter active_alerts : Int32
      getter pending_alerts : Int32
      getter critical_alerts : Int32
      getter error_alerts : Int32
      getter warning_alerts : Int32
      getter info_alerts : Int32
      getter last_evaluation : Time

      def initialize(
        @total_rules,
        @enabled_rules,
        @active_alerts,
        @pending_alerts,
        @critical_alerts,
        @error_alerts,
        @warning_alerts,
        @info_alerts,
        @last_evaluation,
      )
      end
    end

    # Abstract handler for alert notifications
    abstract class AlertHandler
      abstract def on_alert_fired(alert : Alert)
      abstract def on_alert_resolved(alert : Alert)
      abstract def on_alert_acknowledged(alert : Alert)
    end

    # Log-based alert handler (default)
    class LogAlertHandler < AlertHandler
      Log = ::Log.for("joobq_pro.alerts")

      def on_alert_fired(alert : Alert)
        case alert.severity
        when .critical?
          Log.error { "[CRITICAL] #{alert.message}" }
        when .error?
          Log.error { "[ERROR] #{alert.message}" }
        when .warning?
          Log.warn { "[WARNING] #{alert.message}" }
        else
          Log.info { "[INFO] #{alert.message}" }
        end
      end

      def on_alert_resolved(alert : Alert)
        Log.info { "[RESOLVED] #{alert.rule_name} (was active for #{format_duration(alert.duration)})" }
      end

      def on_alert_acknowledged(alert : Alert)
        Log.info { "[ACKNOWLEDGED] #{alert.rule_name} by #{alert.acknowledged_by}" }
      end

      private def format_duration(span : Time::Span) : String
        if span.total_hours >= 1
          "#{span.total_hours.round(1)}h"
        elsif span.total_minutes >= 1
          "#{span.total_minutes.round(1)}m"
        else
          "#{span.total_seconds.round(1)}s"
        end
      end
    end

    # Webhook-based alert handler
    class WebhookAlertHandler < AlertHandler
      Log = ::Log.for("joobq_pro.alerts.webhook")

      getter url : String
      getter headers : Hash(String, String)

      def initialize(@url : String, @headers : Hash(String, String) = {} of String => String)
      end

      def on_alert_fired(alert : Alert)
        send_webhook("fired", alert)
      end

      def on_alert_resolved(alert : Alert)
        send_webhook("resolved", alert)
      end

      def on_alert_acknowledged(alert : Alert)
        send_webhook("acknowledged", alert)
      end

      private def send_webhook(event : String, alert : Alert)
        # HTTP client implementation would go here
        # For now, just log the intent
        Log.info { "Would send webhook to #{@url}: #{event} - #{alert.rule_name}" }
      end
    end
  end
end
