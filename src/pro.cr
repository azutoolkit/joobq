# JoobQ Pro: durable workflows, batches, unique jobs, rate limits across processes, metrics and alert rules, on top
# of JoobQ. It is part of the `joobq` shard and loaded on request: `require "joobq/pro"`. `require "joobq"` alone
# does not load it.
require "./joobq"
require "json"

require "./pro/error_codes"
require "./pro/log/*"
require "./pro/metrics/*"
require "./pro/timeout/*"
require "./pro/batches/*"
require "./pro/rate_limiting/*"
require "./pro/unique_jobs/*"
require "./pro/durable/*"
require "./pro/workflows/workflows"

module JoobQPro
  # The version of the `joobq` shard, which this is part of.
  VERSION = {{ read_file("#{__DIR__}/../shard.yml").lines.find(&.starts_with?("version:")).split(":")[1].strip }}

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
end
