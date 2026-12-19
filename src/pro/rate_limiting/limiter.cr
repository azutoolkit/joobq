require "json"

module JoobQPro
  # Rate limiting for job execution
  #
  # Provides configurable rate limits per job class or queue to prevent
  # overwhelming external services or databases.
  #
  # Example:
  # ```
  # # In your job class
  # struct APICallJob
  #   include JoobQ::Job
  #   include JoobQPro::RateLimited
  #
  #   # Allow max 100 jobs per 60 seconds
  #   rate_limit count: 100, period: 60.seconds
  #
  #   def perform
  #     # Make API call
  #   end
  # end
  # ```
  module RateLimiter
    REDIS_KEY_PREFIX = "joobq_pro:rate_limit"

    record Permit, allowed : Bool, retry_after_ms : Int64

    RESERVE = <<-LUA
      local clock = redis.call('TIME')
      local now = tonumber(clock[1]) * 1000 + math.floor(tonumber(clock[2]) / 1000)
      local period = tonumber(ARGV[1])
      redis.call('ZREMRANGEBYSCORE', KEYS[1], '-inf', now - period)
      if redis.call('ZCARD', KEYS[1]) >= tonumber(ARGV[2]) then
        local oldest = redis.call('ZRANGE', KEYS[1], 0, 0, 'WITHSCORES')
        return {0, math.max(1, tonumber(oldest[2]) + period - now)}
      end
      redis.call('ZADD', KEYS[1], now, ARGV[3])
      redis.call('PEXPIRE', KEYS[1], period)
      return {1, 0}
    LUA

    # Reserve before invoking user code. Failed executions consume the permit;
    # unknown Redis outcomes fail closed. No separate check/increment race.
    def self.reserve(key : String, limit : RateLimit, client : Redis::PooledClient = redis) : Permit
      Licensing.permit!("rate_limiting")
      admit(key, limit, client)
    end

    # :nodoc:
    # `reserve` without the license check, for `RateLimitMiddleware`, which checked the license when it was built.
    def self.admit(key : String, limit : RateLimit, client : Redis::PooledClient = redis) : Permit
      result = client.eval(RESERVE, ["#{REDIS_KEY_PREFIX}:v1:#{key}"],
        [limit.period.total_milliseconds.to_i64.to_s, limit.count.to_s, UUID.random.to_s]).as(Array)
      Permit.new(result[0].as(Int64) == 1, result[1].as(Int64))
    end

    # Check if a job can be executed within rate limits
    # Returns true if allowed, false if rate limited
    @[Deprecated("Advisory only; use reserve for atomic admission")]
    def self.allow?(key : String, limit : RateLimit) : Bool
      current_count = get_count(key, limit.period)
      current_count < limit.count
    end

    # Increment the counter for a rate limit key
    @[Deprecated("Use reserve before execution; separate increments do not enforce a limit")]
    def self.increment(key : String, limit : RateLimit)
      reserve(key, limit)
    end

    WINDOW = <<-LUA
      local clock = redis.call('TIME')
      local now = tonumber(clock[1]) * 1000 + math.floor(tonumber(clock[2]) / 1000)
      local period = tonumber(ARGV[1])
      redis.call('ZREMRANGEBYSCORE', KEYS[1], '-inf', now - period)
      local count = redis.call('ZCARD', KEYS[1])
      if count == 0 then return {0, 0} end
      local oldest = redis.call('ZRANGE', KEYS[1], 0, 0, 'WITHSCORES')
      return {count, math.max(1, tonumber(oldest[2]) + period - now)}
    LUA

    # Observations do not grant a permit; callers must still reserve atomically.
    def self.get_count(key : String, period : Time::Span) : Int64
      window(key, period)[0].as(Int64)
    end

    def self.retry_after(key : String, limit : RateLimit) : Int64
      (window(key, limit.period)[1].as(Int64) + 999) // 1000
    end

    private def self.window(key : String, period : Time::Span)
      raise ArgumentError.new("period must be positive") unless period >= 1.millisecond
      redis.eval(WINDOW, ["#{REDIS_KEY_PREFIX}:v1:#{key}"], [period.total_milliseconds.to_i64.to_s]).as(Array)
    end

    # Clear rate limit counters for a key
    def self.clear(key : String)
      redis.del("#{REDIS_KEY_PREFIX}:#{key}", "#{REDIS_KEY_PREFIX}:v1:#{key}")
    end

    # Get Redis client
    private def self.redis : Redis::PooledClient
      JoobQ::RedisStore.instance.redis
    end
  end

  # Rate limit configuration
  struct RateLimit
    include JSON::Serializable

    getter count : Int32
    getter period : Time::Span
    getter key_suffix : String?

    def initialize(
      @count : Int32,
      @period : Time::Span,
      @key_suffix : String? = nil,
    )
      raise ArgumentError.new("rate limit count must be positive") unless @count > 0
      raise ArgumentError.new("rate limit period must be 1ms..24h") unless 1 <= @period.total_milliseconds <= 86_400_000
    end

    # Create rate limit key for a job
    def key_for(job_class : String, queue : String? = nil) : String
      base = job_class.gsub("::", "_").downcase
      if suffix = @key_suffix
        "#{base}:#{suffix}"
      elsif q = queue
        "#{base}:#{q}"
      else
        base
      end
    end
  end

  # Module to include in jobs that need rate limiting
  module RateLimited
    macro included
      @@rate_limit : JoobQPro::RateLimit?

      # Define rate limit for this job class
      macro rate_limit(count, period, key_suffix = nil)
        @@rate_limit = JoobQPro::RateLimit.new(
          count: \{{count}},
          period: \{{period}},
          key_suffix: \{{key_suffix}}
        )
      end

      def self.rate_limit : JoobQPro::RateLimit?
        @@rate_limit
      end
    end

    def reserve_rate_limit(client : Redis::PooledClient) : RateLimiter::Permit
      limit = self.class.rate_limit
      return RateLimiter::Permit.new(true, 0_i64) unless limit
      RateLimiter.admit(limit.key_for(self.class.name, queue_name), limit, client)
    end

    # Check if this job is rate limited
    def rate_limited? : Bool
      limit = self.class.rate_limit
      return false unless limit

      key = limit.key_for(self.class.name, queue_name)
      !JoobQPro::RateLimiter.allow?(key, limit)
    end

    # Get queue name (should be implemented by job)
    def queue_name : String?
      nil
    end

    # Increment rate limit counter after job execution
    def increment_rate_limit
      limit = self.class.rate_limit
      return unless limit

      key = limit.key_for(self.class.name, queue_name)
      JoobQPro::RateLimiter.increment(key, limit)
    end

    # Get time until rate limit resets
    def retry_after : Int64
      limit = self.class.rate_limit
      return 0_i64 unless limit

      key = limit.key_for(self.class.name, queue_name)
      JoobQPro::RateLimiter.retry_after(key, limit)
    end
  end

  # Middleware for rate limiting
  class RateLimitMiddleware
    include JoobQ::Middleware

    def initialize
      Licensing.permit!("rate_limiting")
    end

    def matches?(job : JoobQ::Job, queue : JoobQ::BaseQueue) : Bool
      # Apply to jobs that have rate limiting configured
      job.responds_to?(:rate_limited?)
    end

    def call(job : JoobQ::Job, queue : JoobQ::BaseQueue, worker_id : String, next_middleware : ->) : Nil
      if job.responds_to?(:reserve_rate_limit)
        permit = job.reserve_rate_limit(queue.store.as(JoobQ::RedisStore).redis)
        unless permit.allowed
          # Deferral is not an execution failure and must not consume retries.
          return unless JoobQ::InFlight.settle
          job.scheduled!
          queue.store.schedule(job, Time.utc.to_unix_ms + permit.retry_after_ms,
            delay_set: JoobQ::RedisStore::DELAYED_SET)
          return
        end
      end
      next_middleware.call
    end
  end

  # Exception raised when rate limit is exceeded
  class RateLimitExceeded < Exception
  end
end
