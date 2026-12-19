module JoobQPro
  class Metrics
    getter completed : Atomic(Int64) = Atomic(Int64).new(0)
    getter retried : Atomic(Int64) = Atomic(Int64).new(0)
    getter dead : Atomic(Int64) = Atomic(Int64).new(0)
    getter busy : Atomic(Int64) = Atomic(Int64).new(0)
    property total_job_wait_time : Atomic(Int64) = Atomic(Int64).new(0_i64)
    property total_job_execution_time : Atomic(Int64) = Atomic(Int64).new(0_i64)
    property last_queue_size : Atomic(Int64) = Atomic(Int64).new(0_i64)
    property last_queue_time : Atomic(Int64) = Atomic(Int64).new(0_i64)
    property start_time : Time::Instant = Time.instant
    property size : Atomic(Int64) = Atomic(Int64).new(0_i64)

    # The hash one process stores a queue's metrics in, among JoobQ's counters (`joobq:v1:stats:`). `MetricsService` finds
    # them by asking for the same key with `*` for the parts it does not know.
    def self.process_key(instance : String | Int, process : String | Int, queue : String) : String
      JoobQ::Keys.stat("#{instance}:#{process}:#{queue}")
    end

    def initialize(
      @name : String,
      @job_type : String,
      @total_workers : Int32,
      @running_workers : Int32,
      @status : String,
      @throttle_limit : NamedTuple(limit: Int32, period: Time::Span)? = nil,
    )
      # Initialize queue tracking for reduction rate calculation
      @last_queue_time.set((Time.instant - start_time).total_nanoseconds.to_i64)
      @last_queue_size.set(0_i64)
    end

    def current_size=(size : Int64)
      @size.set(size)
    end

    def metrics
      data = {
        name:                      @name,
        job_type:                  @job_type,
        total_workers:             @total_workers.to_i64,
        status:                    @status,
        current_size:              @size.get,
        started_at:                (Time.local - elapsed_time).to_s,
        completed:                 completed.get,
        retried:                   retried.get,
        dead:                      dead.get,
        running_workers:           @running_workers.to_i64,
        jobs_completed_per_second: jobs_completed_per_second,
        queue_reduction_rate:      queue_reduction_rate(@size.get),
        errors_per_second:         errors_per_second,
        job_wait_time:             job_wait_time,
        job_execution_time:        job_execution_time,
        worker_utilization:        worker_utilization(@total_workers),
        error_rate_trend:          error_rate_trend,
        failed_job_rate:           failed_job_rate,
        average_jobs_in_flight:    average_jobs_in_flight,
        percent_completed:         percent_completed,
        percent_retried:           percent_retried,
        percent_dead:              percent_dead,
        percent_busy:              percent_busy,
      }.to_h

      data[:throttle_limit] = @throttle_limit.try(&.[:limit]).to_s
      data[:throttle_period] = @throttle_limit.try(&.[:period]).to_s
      data
    end

    # Provides thread-safe methods to update metrics
    def increment_completed
      completed.add(1)
    end

    def increment_retried
      retried.add(1)
    end

    def increment_dead
      dead.add(1)
    end

    def increment_busy
      busy.add(1)
    end

    def decrement_busy
      busy.sub(1)
    end

    def percent_completed
      percentage_rate(completed.get, completed.get + busy.get + retried.get + dead.get)
    end

    def percent_retried
      percentage_rate(retried.get, completed.get + busy.get + retried.get + dead.get)
    end

    def percent_dead
      percentage_rate(dead.get, completed.get + busy.get + retried.get + dead.get)
    end

    def percent_busy
      percentage_rate(busy.get, completed.get + busy.get + retried.get + dead.get)
    end

    def add_job_wait_time(wait_time : Time::Span)
      @total_job_wait_time.add(wait_time.total_nanoseconds.to_i64)
    end

    def add_job_execution_time(execution_time : Time::Span)
      @total_job_execution_time.add(execution_time.total_nanoseconds.to_i64)
    end

    # Calculate elapsed time since the start of the queue
    # This is used to calculate rates per second for metrics
    def elapsed_time : Time::Span
      Time.instant - start_time
    end

    # Metric calculations
    def jobs_completed_per_second : Float64
      # Calculate rate per second based on total completed jobs over elapsed time
      elapsed = elapsed_time.total_seconds
      return 0.0 if elapsed == 0.0

      (completed.get.to_f / elapsed).round(2)
    end

    # Calculate the rate at which jobs are being retried per second for the queue
    # This is used to calculate the rate at which jobs are being retried
    def errors_per_second : Float64
      per_second_rate(retried.get)
    end

    # Calculate the rate at which the queue is being reduced in size per second
    #
    # ## Understanding the queue_reduction_rate Method
    #
    # Definition: The rate at which the queue size is decreasing over time.
    # Purpose: To measure how quickly jobs are being processed and removed from the
    #
    # Positive Reduction Rate: Indicates the queue size is decreasing.
    # Negative Reduction Rate: Indicates the queue size is increasing.
    def queue_reduction_rate(current_queue_size : Int64) : Float64
      current_elapsed_ns = (Time.instant - start_time).total_nanoseconds.to_i64
      last_time_ns = @last_queue_time.get

      # Initialize if this is the first call
      if last_time_ns == 0_i64
        @last_queue_time.set(current_elapsed_ns)
        @last_queue_size.set(current_queue_size)
        return 0.0
      end

      # Calculate time delta in nanoseconds, then convert to seconds
      time_delta_ns = current_elapsed_ns - last_time_ns
      time_delta_seconds = time_delta_ns.to_f / 1_000_000_000.0

      # Need at least 1 second of data to calculate meaningful rate
      return 0.0 if time_delta_seconds < 1.0

      last_size = @last_queue_size.get
      size_delta = last_size - current_queue_size

      # Calculate reduction rate (positive means queue is shrinking, negative means growing)
      reduction_rate = size_delta.to_f / time_delta_seconds

      # Update tracking variables
      @last_queue_size.set(current_queue_size)
      @last_queue_time.set(current_elapsed_ns)

      # Return the rate (positive = jobs being processed per second)
      reduction_rate.round(2)
    end

    # Calculate the average time jobs spend waiting in the queue
    def job_wait_time : Float64
      total_wait_ns = @total_job_wait_time.get
      total_wait_time = Time::Span.new(nanoseconds: total_wait_ns)
      average_time(total_wait_time, completed.get).round(2)
    end

    # Calculate the average time jobs spend being executed
    def job_execution_time : Float64
      total_exec_ns = @total_job_execution_time.get
      total_exec_time = Time::Span.new(nanoseconds: total_exec_ns)
      average_time(total_exec_time, completed.get).round(2)
    end

    # Calculate the utilization of workers in the queue based on the total time spent processing jobs
    # TWorker Utilization measures how effectively your workers are being used over time.
    # In your system, it's calculated as
    #
    # Total Job Execution Time: The cumulative time all workers have spent executing jobs.
    # Total Worker Time: The total time all workers have been available to process jobs
    #
    # E.g. A worker utilization of 0.14% indicates that your workers are idle 99.86% of the time.
    #
    # Possible Reasons for Low Worker Utilization
    def worker_utilization(total_workers : Int32) : Float64
      total_worker_time = total_workers.to_f * elapsed_time.total_seconds
      return 0.0 if total_worker_time == 0.0

      total_exec_ns = @total_job_execution_time.get
      total_exec_time = Time::Span.new(nanoseconds: total_exec_ns)
      utilization = (total_exec_time.total_seconds / total_worker_time) * 100.0
      utilization.clamp(0.0, 100.0).round(2)
    end

    # Calculate the error rate trend for the queue
    # This is used to determine the trend of errors in the queue over time
    # The error rate trend is calculated as the percentage of retried jobs compared to the total number of completed jobs
    def error_rate_trend : Float64
      total_completed_jobs = completed.get
      return 0.0 if total_completed_jobs == 0

      # Error rate trend = (retried jobs / total completed jobs) * 100
      percentage_rate(retried.get, total_completed_jobs)
    end

    # Calculate the rate of failed jobs in the queue
    # This is used to determine the rate of jobs that have failed to be processed in the queue
    # The failed job rate is calculated as the percentage of dead jobs compared to the total number of processed jobs
    def failed_job_rate : Float64
      total_processed_jobs = completed.get + dead.get
      percentage_rate(dead.get, total_processed_jobs)
    end

    # Calculate the average number of jobs in flight in the queue
    # This is used to determine the average number of jobs that are being processed concurrently in the queue
    def average_jobs_in_flight : Float64
      total_completed = completed.get
      return 0.0 if total_completed == 0

      elapsed = elapsed_time.total_seconds
      return 0.0 if elapsed == 0.0

      # Average jobs in flight = total execution time / elapsed time
      # This gives us the average number of jobs being processed at any given time
      total_exec_ns = @total_job_execution_time.get
      total_exec_time = Time::Span.new(nanoseconds: total_exec_ns)

      # If we have execution time, use it; otherwise estimate based on completed jobs
      if total_exec_ns > 0
        avg_in_flight = total_exec_time.total_seconds / elapsed
      else
        # Fallback: estimate based on current busy jobs
        avg_in_flight = busy.get.to_f
      end

      avg_in_flight.round(2)
    end

    private def per_second_rate(count : Int64) : Float64
      total_time = elapsed_time.total_seconds
      return 0.0 if total_time == 0.0
      return 0.0 if count < 0

      rate = count.to_f / total_time
      rate.clamp(0.0, Float64::MAX).round(2)
    end

    private def percentage_rate(part : Int64, total : Int64) : Float64
      return 0.0 if total == 0
      return 0.0 if part < 0

      percentage = (part.to_f / total.to_f * 100.0)
      percentage.clamp(0.0, 100.0).round(2)
    end

    private def average_time(total_time : Time::Span, count : Int64) : Float64
      return 0.0 if count.zero?
      return 0.0 if count < 0

      avg_time = (total_time / count.to_f)
      avg_time.total_seconds > 1 ? avg_time.total_seconds.round(2) : avg_time.total_milliseconds.round(2)
    end
  end
end
