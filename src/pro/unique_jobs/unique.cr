require "json"
require "digest/sha256"

module JoobQPro
  # Unique Jobs prevents duplicate job enqueueing within a configurable time window.
  #
  # When a job is enqueued, a unique lock is created in Redis based on the job's
  # unique key. If the same job is enqueued again within the lock period, the
  # duplicate is rejected.
  #
  # Example:
  # ```
  # struct ImportUserJob
  #   include JoobQ::Job
  #   include JoobQPro::UniqueJob
  #
  #   property user_id : Int64
  #
  #   # Combined DSL: duration, mode, and key generator in one line
  #   unique for: 1.hour, mode: UntilExecuted { |job| job.user_id.to_s }
  #
  #   def perform
  #     # Import user data
  #   end
  # end
  #
  # # Alternative: unique across all instances of this job class
  # struct DailyReportJob
  #   include JoobQ::Job
  #   include JoobQPro::UniqueJob
  #
  #   # Just duration (uses default mode and job class name for uniqueness)
  #   unique for: 24.hours
  #
  #   def perform
  #     # Generate daily report
  #   end
  # end
  #
  # # With custom key but default mode
  # struct ProcessOrderJob
  #   include JoobQ::Job
  #   include JoobQPro::UniqueJob
  #
  #   property order_id : Int64
  #
  #   unique for: 30.minutes { |job| job.order_id.to_s }
  #
  #   def perform
  #     # Process order
  #   end
  # end
  # ```
  module UniqueJob
    REDIS_KEY_PREFIX = "joobq_pro:unique"

    macro included
      # Default uniqueness duration (can be overridden)
      @@unique_duration : Time::Span = 1.hour

      # Custom key generator (optional)
      @@unique_key_proc : Proc(self, String)? = nil

      # Uniqueness mode
      @@unique_mode : JoobQPro::UniquenessMode = JoobQPro::UniquenessMode::UntilExecuting

      # Define uniqueness duration
      macro unique_for(duration)
        @@unique_duration = \{{duration}}
      end

      # Define custom unique key generator
      macro unique_key(&block)
        @@unique_key_proc = \{{block}}
      end

      # Define uniqueness mode
      macro unique_mode(mode)
        @@unique_mode = \{{mode}}
      end

      # Combined DSL for unique jobs
      # Usage:
      #   unique for: 24.hours
      #   unique for: 24.hours, mode: UntilExecuted
      #   unique for: 1.hour { |job| job.user_id.to_s }
      #   unique for: 1.hour, mode: UntilExecuted { |job| job.user_id.to_s }
      macro unique(*, for duration, mode mode_val = JoobQPro::UniquenessMode::UntilExecuting, &block)
        @@unique_duration = \{{duration}}
        @@unique_mode = \{{mode_val}}
        \{% if block %}
          @@unique_key_proc = \{{block}}
        \{% end %}
      end

      # Get the uniqueness duration
      def self.unique_duration : Time::Span
        @@unique_duration
      end

      # Get the unique key proc
      def self.unique_key_proc : Proc(self, String)?
        @@unique_key_proc
      end

      # Get the uniqueness mode
      def self.unique_mode : JoobQPro::UniquenessMode
        @@unique_mode
      end

      # Check if this job class has uniqueness configured
      def self.unique? : Bool
        true
      end
    end

    # Generate the unique key for this job instance
    def unique_key : String
      if proc = self.class.unique_key_proc
        custom_key = proc.call(self)
        "#{self.class.name}:#{custom_key}"
      else
        # Default: use job class name + serialized arguments hash
        "#{self.class.name}:#{arguments_hash}"
      end
    end

    # Generate a hash of the job's arguments for uniqueness
    def arguments_hash : String
      args = {} of String => JSON::Any
      {% for ivar in @type.instance_vars %}
        {% ann = ivar.annotation(JSON::Field) %}
        {% unless ["jid", "queue", "retries", "max_retries", "expires", "status", "error", "enqueue_time", "batch_id"].includes?(ivar.name.stringify) || (ann && ann[:ignore]) %}
          args[{{ivar.name.stringify}}] = JSON.parse(@{{ivar.name}}.to_json)
        {% end %}
      {% end %}
      Digest::SHA256.hexdigest(JoobQPro::Durable::UniqueJobs.canonical(JSON::Any.new(args)))
    end

    # Get the full Redis key for this job's unique lock
    def unique_redis_key : String
      "#{REDIS_KEY_PREFIX}:#{Digest::SHA256.hexdigest(unique_key)[0, 32]}"
    end

    # Check if this job can be enqueued (no existing lock)
    def can_enqueue? : Bool
      !JoobQPro::UniqueLock.locked?(unique_redis_key)
    end

    # Acquire the unique lock for this job
    def acquire_unique_lock : Bool
      JoobQPro::UniqueLock.acquire(
        unique_redis_key,
        self.class.unique_duration,
        jid.to_s
      )
    end

    # Release the unique lock (call after job completes if using UntilExecuted mode)
    def release_unique_lock
      JoobQPro::UniqueLock.release(unique_redis_key, jid.to_s)
    end

    # Get remaining lock time in seconds
    def unique_lock_ttl : Int64
      JoobQPro::UniqueLock.ttl(unique_redis_key)
    end
  end

  # Uniqueness modes determine when the lock is released
  enum UniquenessMode
    # Lock is released when job starts executing (allows re-enqueue while running)
    UntilExecuting

    # Lock is held until job completes successfully
    UntilExecuted

    # Lock is held for the full duration regardless of execution
    WhileLocked
  end

  # Manages unique job locks in Redis
  module UniqueLock
    # Check if a lock exists
    def self.locked?(key : String) : Bool
      result = redis.exists(key)
      result.as(Int64) > 0
    end

    # Acquire a lock with expiration
    def self.acquire(key : String, duration : Time::Span, job_key : String) : Bool
      Licensing.permit!("unique_jobs")
      raise ArgumentError.new("unique duration must be positive") unless duration >= 1.millisecond
      result = redis.set(key, job_key, px: duration.total_milliseconds.to_i64, nx: true)
      !result.nil?
    end

    # Release a lock
    RELEASE = "if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) end return 0"

    def self.release(key : String, owner : String) : Bool
      redis.eval(RELEASE, [key], [owner]) == 1
    end

    # Get remaining TTL for a lock
    def self.ttl(key : String) : Int64
      ttl = redis.ttl(key)
      ttl.as(Int64)
    end

    # Get the job key stored in a lock (for debugging)
    def self.get_job_key(key : String) : String?
      redis.get(key).as?(String)
    end

    # Delete all unique locks (use with caution!)
    def self.clear_all
      cursor = "0"
      loop do
        result = redis.scan(cursor, match: "#{UniqueJob::REDIS_KEY_PREFIX}:*", count: 1000)
        cursor = result[0].as(String)
        keys = result[1].as(Array(Redis::RedisValue))

        keys.each do |key|
          redis.del(key.as(String))
        end

        break if cursor == "0"
      end
    end

    private def self.redis : Redis::PooledClient
      JoobQ::RedisStore.instance.redis
    end
  end

  # Result of attempting to enqueue a unique job
  enum UniqueEnqueueResult
    Enqueued  # Job was enqueued successfully
    Duplicate # Job was rejected as duplicate
    Error     # An error occurred
  end

  # Middleware for enforcing unique jobs
  class UniqueJobMiddleware
    include JoobQ::Middleware

    def initialize
      Licensing.permit!("unique_jobs")
    end

    def matches?(job : JoobQ::Job, queue : JoobQ::BaseQueue) : Bool
      job.responds_to?(:unique_key)
    end

    def call(job : JoobQ::Job, queue : JoobQ::BaseQueue, worker_id : String, next_middleware : ->) : Nil
      if job.responds_to?(:unique_key) && job.responds_to?(:release_unique_lock)
        mode = job.class.responds_to?(:unique_mode) ? job.class.unique_mode : UniquenessMode::UntilExecuting

        case mode
        when UniquenessMode::UntilExecuting
          # Release lock when job starts executing
          job.release_unique_lock
          next_middleware.call
        when UniquenessMode::UntilExecuted
          # Release lock only after successful completion
          begin
            next_middleware.call
            job.release_unique_lock
          rescue ex
            # Keep lock on failure so job can be retried
            raise ex
          end
        when UniquenessMode::WhileLocked
          # Don't release lock - let it expire naturally
          next_middleware.call
        else
          next_middleware.call
        end
      else
        next_middleware.call
      end
    end
  end

  # Helper module for enqueuing unique jobs
  module UniqueEnqueue
    # Enqueue a job only if it's unique
    def self.perform_unique(job : JoobQ::Job, service : Durable::UniqueJobs) : Durable::UniqueResult
      if job.responds_to?(:unique_key)
        service.enqueue(job, job.unique_key, job.class.unique_duration, job.class.unique_mode)
      else
        service.runtime.enqueue(job.queue, job)
        Durable::UniqueResult.new(Durable::UniqueCode::Accepted, request_id: job.jid.to_s)
      end
    end
  end
end
