require "json"
require "digest/crc32"

module JoobQPro::Workflows
  class ScheduleError < ArgumentError
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-720"
  end

  class ScheduleNotFound < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-721"

    getter id : String

    def initialize(@id : String)
      super("schedule #{id} not found")
    end
  end

  # What to do when a run is due while the schedule's previous run is still open.
  enum OverlapPolicy
    Skip           # do not start; the fire time is recorded as skipped
    BufferOne      # hold the first fire time that finds the previous run open, start it when that run closes (at most one waits; later ones are skipped)
    AllowAll       # start anyway
    CancelPrevious # ask the previous run to cancel (it unwinds like any cancellation) and start the new one
  end

  # A recurring start of a workflow: either a cron expression in a time zone, or a fixed interval.
  class Schedule
    include JSON::Serializable

    ID_PATTERN = /\A[A-Za-z0-9_\-]{1,64}\z/

    getter id : String
    property workflow : String
    property input : JSON::Any = JSON::Any.new(nil)
    # Exactly one of these two.
    property cron : String?
    property interval_ms : Int64?
    # IANA name ("America/New_York"); decides what a cron expression's wall-clock times mean.
    property timezone : String = "UTC"
    property overlap : OverlapPolicy = OverlapPolicy::Skip
    # Fire times missed during downtime (or a pause of the scheduler) that are at most this old are still run,
    # in order; older ones are recorded as missed and dropped.
    property catchup_window_ms : Int64 = 60_000
    # Each run starts up to this long after its fire time, by a fixed amount derived from the schedule id and fire
    # time (so every scheduler process agrees), to spread out schedules that share a minute.
    property jitter_ms : Int64 = 0
    # Stop after this many runs have started.
    property max_runs : Int64?
    # No fire time before `start_at` or after `end_at` (epoch ms); an interval counts from `start_at`.
    property start_at : Int64?
    property end_at : Int64?
    property paused : Bool = false
    # Search attributes set on every run it starts (names must be registered).
    property search_attributes : Hash(String, JSON::Any) = {} of String => JSON::Any
    property note : String?
    property created_at : Int64
    property updated_at : Int64

    MAX_INTERVAL_MS = 366_i64 * 86_400_000
    MIN_INTERVAL_MS = 1_000_i64

    def initialize(@id : String, @workflow : String, @cron : String? = nil, @interval_ms : Int64? = nil,
                   @input = JSON::Any.new(nil), @timezone = "UTC", @overlap = OverlapPolicy::Skip,
                   @catchup_window_ms = 60_000_i64, @jitter_ms = 0_i64, @max_runs : Int64? = nil,
                   @start_at : Int64? = nil, @end_at : Int64? = nil, @paused = false,
                   @search_attributes = {} of String => JSON::Any, @note : String? = nil,
                   now : Int64 = Time.utc.to_unix_ms)
      @created_at = now
      @updated_at = now
    end

    def validate! : self
      raise ScheduleError.new("invalid schedule id #{id.inspect} (letters, digits, _ and -, at most 64)") unless ID_PATTERN.matches?(id)
      raise ScheduleError.new("a schedule needs a workflow name") if workflow.empty?
      raise ScheduleError.new("give either cron or interval_ms, not both") if cron && interval_ms
      raise ScheduleError.new("give cron or interval_ms") unless cron || interval_ms

      interval_ms.try do |ms|
        raise ScheduleError.new("interval_ms must be between #{MIN_INTERVAL_MS} and #{MAX_INTERVAL_MS}") unless ms.in?(MIN_INTERVAL_MS..MAX_INTERVAL_MS)
      end
      raise ScheduleError.new("catchup_window_ms must not be negative") if catchup_window_ms < 0
      raise ScheduleError.new("jitter_ms must not be negative") if jitter_ms < 0
      raise ScheduleError.new("max_runs must be positive") if max_runs.try { |n| n < 1 }
      if (from = start_at) && (to = end_at)
        raise ScheduleError.new("end_at is before start_at") if to < from
      end
      raise ScheduleError.new("unknown time zone #{timezone.inspect}") if timezone.empty? || timezone == "Local"
      location   # raises on an unknown zone
      expression # raises on a bad cron
      self
    rescue ex : CronError
      raise ScheduleError.new(ex.message.to_s)
    end

    def location : Time::Location
      Time::Location.load(timezone)
    rescue Time::Location::InvalidLocationNameError
      raise ScheduleError.new("unknown time zone #{timezone.inspect}")
    end

    @[JSON::Field(ignore: true)]
    @expression : CronExpression?

    def expression : CronExpression?
      cron.try { |text| @expression ||= CronExpression.parse(text) }
    end

    # The fire time (epoch ms) that follows `after`, or nil when the schedule has no more (past `end_at`).
    def next_fire(after : Int64) : Int64?
      candidate = if (ms = interval_ms)
                    anchor = start_at || created_at
                    after < anchor ? anchor : anchor + ((after - anchor) // ms + 1) * ms
                  else
                    floor = start_at.try { |at| at - 1 }
                    expression.not_nil!.next_after(floor && floor > after ? floor : after, location)
                  end
      return unless candidate
      return if end_at.try { |limit| candidate > limit }

      candidate
    end

    # When the run for `nominal` is due: the fire time plus its fixed jitter.
    def due_at(nominal : Int64) : Int64
      return nominal if jitter_ms == 0

      nominal + Digest::CRC32.checksum("#{id}:#{nominal}").to_i64 % jitter_ms
    end

    # The next `count` fire times after `after`.
    def upcoming(after : Int64, count : Int32 = 5) : Array(Int64)
      times = [] of Int64
      cursor = after
      count.times do
        cursor = next_fire(cursor) || break
        times << cursor
      end
      times
    end

    # The part that decides when it fires: a change here recomputes the next fire time.
    def timing : String
      {cron, interval_ms, timezone, start_at, end_at, interval_ms ? created_at : nil}.to_json
    end

    # The id of the run for a fire time: the same everywhere, so starting twice is a no-op.
    def run_id(nominal : Int64) : String
      "sched-#{id}-#{nominal}"
    end
  end

  # What the scheduler knows about a schedule beyond its settings.
  record ScheduleInfo, schedule : Schedule, next_run : Int64?, upcoming : Array(Int64), last_run : Int64?,
    last_started_at : Int64?, last_workflow_id : String?, last_outcome : String?, running_workflow_id : String?,
    runs : Int64, skipped : Int64, missed : Int64, buffered : Int64?, completed : Bool
end
