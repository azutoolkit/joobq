require "joobq"
require "json"

require "./error_codes"
require "./license/*"
require "./log/*"
require "./metrics/*"
require "./timeout/*"
require "./batches/*"
require "./rate_limiting/*"
require "./unique_jobs/*"
require "./durable/*"
require "./workflows/workflows"

module JoobQPro
  VERSION = {{ read_file("#{__DIR__}/../shard.yml").lines.find(&.starts_with?("version:")).split(":")[1].strip }}

  # Verifies the license now and logs the outcome; true when it is valid. Optional: every Pro entry point checks
  # the license itself (`Licensing.require!`) and raises `LicenseError` without one.
  def self.init : Bool
    validate_license
  end

  # Verifies the license now and logs the outcome; true when it is valid.
  def self.validate_license : Bool
    Licensing.validate_license!
  end

  # How long `shutdown` waits for all workers to stop.
  SHUTDOWN_TIMEOUT = 15.seconds

  @@shutdown_lock = Sync::Mutex.new

  # Stops what JoobQ Pro runs in this process, within `timeout`: every started `Workflows::Worker` (its scheduler
  # loop stops first and the scheduler lease is resigned, so another process takes over at once; then its queues and
  # loops) and the process-wide metrics (collector, alert evaluator, percentile snapshots). Call it before
  # `JoobQ.shutdown` so that the activity queues stop first.
  #
  # Returns true when everything stopped in time and false when the timeout passed first (logged; what was left
  # has been told to stop, and the lease is already resigned). It can be called again, also after new workers were
  # started: it stops what is running then, and concurrent callers take turns. A worker started while the call is
  # at its end is picked up by a second look at `Worker.running`.
  def self.shutdown(timeout : Time::Span = SHUTDOWN_TIMEOUT) : Bool
    @@shutdown_lock.synchronize do
      deadline = Time.instant + timeout
      in_time = shutdown_steps(deadline) do
        steps = Workflows::Worker.running.map { |worker| -> { worker.stop({deadline - Time.instant, Time::Span.zero}.max) } }
        steps << -> { Middleware::Metrics.stop_if_started({deadline - Time.instant, Time::Span.zero}.max) }
        steps
      end
      # workers started meanwhile
      in_time = shutdown_steps(deadline) do
        Workflows::Worker.running.map { |worker| -> { worker.stop({deadline - Time.instant, Time::Span.zero}.max) } }
      end && in_time
      ::Log.warn { "JoobQ Pro did not stop within #{timeout.total_seconds} seconds" } unless in_time
      in_time && Workflows::Worker.running.empty?
    end
  end

  # Runs the steps the block returns at the same time; false when one failed or they were not all done by the deadline.
  private def self.shutdown_steps(deadline : Time::Instant, & : -> Array(Proc(Bool))) : Bool
    steps = yield
    return true if steps.empty?

    done = Channel(Bool).new(steps.size) # buffered: a step that ends after the deadline must not block
    steps.each do |step|
      spawn do
        done.send(step.call)
      rescue ex
        ::Log.error &.emit("JoobQ Pro shutdown step failed", error: ex.message)
        done.send(false)
      end
    end
    all = true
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

  # True when a valid license is present.
  def self.licensed? : Bool
    Licensing.licensed?
  end

  # The valid license, or nil.
  def self.license : License?
    Licensing.current_license
  end

  # True when the license allows `feature`.
  def self.feature?(feature : String) : Bool
    Licensing.feature_available?(feature)
  end

  # The plan's name, or nil without a valid license.
  def self.tier : String?
    Licensing.tier
  end

  # Runs the block when the license allows `feature`; otherwise logs why and returns nil.
  def self.with_feature(feature : String, &)
    if feature?(feature)
      yield
    else
      Licensing::Log.warn { "JoobQ Pro feature #{feature} needs a valid license. Get a key at #{Licensing::GET_KEY_URL}" }
      nil
    end
  end
end
