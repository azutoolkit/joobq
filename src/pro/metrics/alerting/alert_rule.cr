require "json"
require "uuid"

module JoobQPro
  module Alerting
    # JSON converter for Time::Span (stores as seconds)
    module TimeSpanConverter
      def self.from_json(pull : JSON::PullParser) : Time::Span
        Time::Span.new(seconds: pull.read_float.to_i64, nanoseconds: 0)
      end

      def self.to_json(value : Time::Span, json : JSON::Builder)
        json.number(value.total_seconds)
      end
    end

    # Defines an alert rule for monitoring job queue metrics.
    #
    # Example:
    # ```
    # rule = AlertRule.new(
    #   name: "High Error Rate",
    #   metric: "error_rate_trend",
    #   operator: AlertOperator::GreaterThan,
    #   threshold: 5.0,
    #   duration: 5.minutes,
    #   severity: AlertSeverity::Warning
    # )
    # ```
    struct AlertRule
      include JSON::Serializable

      getter id : String
      getter name : String
      getter description : String
      getter metric : String
      getter operator : AlertOperator
      getter threshold : Float64
      @[JSON::Field(converter: JoobQPro::Alerting::TimeSpanConverter)]
      getter duration : Time::Span
      getter severity : AlertSeverity
      getter queue : String? # nil = global
      getter enabled : Bool
      getter created_at : Time
      getter labels : Hash(String, String)

      def initialize(
        @name : String,
        @metric : String,
        @operator : AlertOperator,
        @threshold : Float64,
        @duration : Time::Span = 0.seconds,
        @severity : AlertSeverity = AlertSeverity::Warning,
        @description : String = "",
        @queue : String? = nil,
        @enabled : Bool = true,
        @id : String = UUID.random.to_s,
        @created_at : Time = Time.utc,
        @labels : Hash(String, String) = {} of String => String,
      )
      end

      # Check if a value violates this rule
      def violated?(value : Float64) : Bool
        case @operator
        when .greater_than?
          value > @threshold
        when .greater_than_or_equal?
          value >= @threshold
        when .less_than?
          value < @threshold
        when .less_than_or_equal?
          value <= @threshold
        when .equal?
          value == @threshold
        when .not_equal?
          value != @threshold
        else
          false
        end
      end

      # Human-readable description of the condition
      def condition_string : String
        op_str = case @operator
                 when .greater_than?          then ">"
                 when .greater_than_or_equal? then ">="
                 when .less_than?             then "<"
                 when .less_than_or_equal?    then "<="
                 when .equal?                 then "=="
                 when .not_equal?             then "!="
                 else                              "?"
                 end
        "#{@metric} #{op_str} #{@threshold}"
      end
    end

    enum AlertOperator
      GreaterThan
      GreaterThanOrEqual
      LessThan
      LessThanOrEqual
      Equal
      NotEqual
    end

    enum AlertSeverity
      Info
      Warning
      Error
      Critical
    end

    # Represents an active or resolved alert
    struct Alert
      include JSON::Serializable

      getter id : String
      getter rule_id : String
      getter rule_name : String
      getter status : AlertStatus
      getter severity : AlertSeverity
      getter metric : String
      getter current_value : Float64
      getter threshold : Float64
      getter queue : String?
      getter message : String
      getter triggered_at : Time
      getter resolved_at : Time?
      getter acknowledged_at : Time?
      getter acknowledged_by : String?
      getter labels : Hash(String, String)

      def initialize(
        @rule_id : String,
        @rule_name : String,
        @severity : AlertSeverity,
        @metric : String,
        @current_value : Float64,
        @threshold : Float64,
        @message : String,
        @queue : String? = nil,
        @status : AlertStatus = AlertStatus::Firing,
        @id : String = UUID.random.to_s,
        @triggered_at : Time = Time.utc,
        @resolved_at : Time? = nil,
        @acknowledged_at : Time? = nil,
        @acknowledged_by : String? = nil,
        @labels : Hash(String, String) = {} of String => String,
      )
      end

      # Duration the alert has been active
      def duration : Time::Span
        end_time = @resolved_at || Time.utc
        end_time - @triggered_at
      end

      # Create a resolved copy of this alert
      def resolve : Alert
        Alert.new(
          id: @id,
          rule_id: @rule_id,
          rule_name: @rule_name,
          severity: @severity,
          metric: @metric,
          current_value: @current_value,
          threshold: @threshold,
          message: @message,
          queue: @queue,
          status: AlertStatus::Resolved,
          triggered_at: @triggered_at,
          resolved_at: Time.utc,
          acknowledged_at: @acknowledged_at,
          acknowledged_by: @acknowledged_by,
          labels: @labels
        )
      end

      # Create an acknowledged copy of this alert
      def acknowledge(by : String) : Alert
        Alert.new(
          id: @id,
          rule_id: @rule_id,
          rule_name: @rule_name,
          severity: @severity,
          metric: @metric,
          current_value: @current_value,
          threshold: @threshold,
          message: @message,
          queue: @queue,
          status: AlertStatus::Acknowledged,
          triggered_at: @triggered_at,
          resolved_at: @resolved_at,
          acknowledged_at: Time.utc,
          acknowledged_by: by,
          labels: @labels
        )
      end
    end

    enum AlertStatus
      Pending      # Condition met but duration not yet exceeded
      Firing       # Alert is active
      Acknowledged # Alert acknowledged by user
      Resolved     # Condition no longer met
    end

    # Pre-defined alert rules for common scenarios
    module DefaultAlertRules
      def self.high_error_rate(threshold : Float64 = 5.0) : AlertRule
        AlertRule.new(
          name: "High Error Rate",
          description: "Error rate exceeds #{threshold}%",
          metric: "error_rate_trend",
          operator: AlertOperator::GreaterThan,
          threshold: threshold,
          duration: 5.minutes,
          severity: AlertSeverity::Warning
        )
      end

      def self.critical_error_rate(threshold : Float64 = 10.0) : AlertRule
        AlertRule.new(
          name: "Critical Error Rate",
          description: "Error rate exceeds #{threshold}%",
          metric: "error_rate_trend",
          operator: AlertOperator::GreaterThan,
          threshold: threshold,
          duration: 2.minutes,
          severity: AlertSeverity::Critical
        )
      end

      def self.high_dead_letter_rate(threshold : Float64 = 1.0) : AlertRule
        AlertRule.new(
          name: "High Dead Letter Rate",
          description: "Failed job rate exceeds #{threshold}%",
          metric: "failed_job_rate",
          operator: AlertOperator::GreaterThan,
          threshold: threshold,
          duration: 5.minutes,
          severity: AlertSeverity::Error
        )
      end

      def self.low_worker_utilization(threshold : Float64 = 10.0) : AlertRule
        AlertRule.new(
          name: "Low Worker Utilization",
          description: "Worker utilization below #{threshold}%",
          metric: "worker_utilization",
          operator: AlertOperator::LessThan,
          threshold: threshold,
          duration: 10.minutes,
          severity: AlertSeverity::Info
        )
      end

      def self.high_worker_utilization(threshold : Float64 = 90.0) : AlertRule
        AlertRule.new(
          name: "High Worker Utilization",
          description: "Worker utilization exceeds #{threshold}%",
          metric: "worker_utilization",
          operator: AlertOperator::GreaterThan,
          threshold: threshold,
          duration: 5.minutes,
          severity: AlertSeverity::Warning
        )
      end

      def self.high_queue_size(threshold : Float64 = 10000.0) : AlertRule
        AlertRule.new(
          name: "High Queue Size",
          description: "Queue size exceeds #{threshold.to_i} jobs",
          metric: "current_size",
          operator: AlertOperator::GreaterThan,
          threshold: threshold,
          duration: 5.minutes,
          severity: AlertSeverity::Warning
        )
      end

      def self.high_wait_time_p99(threshold : Float64 = 30.0) : AlertRule
        AlertRule.new(
          name: "High Job Wait Time (p99)",
          description: "p99 wait time exceeds #{threshold}s",
          metric: "wait_time_p99",
          operator: AlertOperator::GreaterThan,
          threshold: threshold,
          duration: 5.minutes,
          severity: AlertSeverity::Warning
        )
      end

      def self.high_execution_time_p99(threshold : Float64 = 60.0) : AlertRule
        AlertRule.new(
          name: "High Execution Time (p99)",
          description: "p99 execution time exceeds #{threshold}s",
          metric: "execution_time_p99",
          operator: AlertOperator::GreaterThan,
          threshold: threshold,
          duration: 5.minutes,
          severity: AlertSeverity::Warning
        )
      end

      def self.all : Array(AlertRule)
        [
          high_error_rate,
          critical_error_rate,
          high_dead_letter_rate,
          low_worker_utilization,
          high_worker_utilization,
          high_queue_size,
          high_wait_time_p99,
          high_execution_time_p99,
        ]
      end
    end
  end
end
