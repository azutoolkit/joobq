require "./spec_helper"

class RateLimitedSpecJob
  include JoobQ::Job
  include JoobQPro::RateLimited
  rate_limit count: 1, period: 1.second

  def initialize
  end

  def perform
  end
end

describe "enterprise concurrency primitives" do
  it "reserves no more than the configured permits under contention" do
    key = "spec-#{UUID.random}"
    limit = JoobQPro::RateLimit.new(7, 2.seconds)
    done = Channel(JoobQPro::RateLimiter::Permit | Exception).new(60)
    60.times do
      spawn do
        done.send(JoobQPro::RateLimiter.reserve(key, limit))
      rescue ex
        done.send(ex)
      end
    end
    allowed = 0
    60.times do
      select
      when result = done.receive
        raise result if result.is_a?(Exception)
        if result.allowed
          allowed += 1
        else
          result.retry_after_ms.should be > 0
        end
      when timeout(5.seconds)
        fail "rate-limit reservation hung"
      end
    end
    allowed.should eq(7)
    JoobQPro::RateLimiter.get_count(key, limit.period).should eq(7)
    JoobQPro::RateLimiter.retry_after(key, limit).should be > 0
  ensure
    JoobQPro::RateLimiter.clear(key) if key
  end

  it "expires permits using millisecond windows and rejects invalid settings" do
    key = "spec-#{UUID.random}"
    # A sub-second window, wide enough that a slow runner cannot let it pass between the two reservations.
    limit = JoobQPro::RateLimit.new(1, 500.milliseconds)
    JoobQPro::RateLimiter.reserve(key, limit).allowed.should be_true
    JoobQPro::RateLimiter.reserve(key, limit).allowed.should be_false
    sleep 600.milliseconds
    JoobQPro::RateLimiter.reserve(key, limit).allowed.should be_true
    expect_raises(ArgumentError) { JoobQPro::RateLimit.new(0, 1.second) }
    expect_raises(ArgumentError) { JoobQPro::RateLimit.new(1, Time::Span.zero) }
  ensure
    JoobQPro::RateLimiter.clear(key) if key
  end

  it "defers denied jobs without invoking user code or decrementing retries" do
    job = RateLimitedSpecJob.new
    key = RateLimitedSpecJob.rate_limit.not_nil!.key_for(RateLimitedSpecJob.name)
    JoobQPro::RateLimiter.clear(key)
    queue = JoobQ::Queue(RateLimitedSpecJob).new("rate-spec-#{UUID.random}", 1)
    job.queue = queue.name
    middleware = JoobQPro::RateLimitMiddleware.new
    calls = 0
    retries = job.retries
    middleware.call(job, queue, "worker", -> { calls += 1; nil })
    middleware.call(job, queue, "worker", -> { calls += 1; nil })
    calls.should eq(1)
    job.retries.should eq(retries)
    job.scheduled?.should be_true
    JoobQ::RedisStore.instance.redis.zscore(JoobQ::RedisStore::DELAYED_SET, job.to_json).should_not be_nil
  ensure
    JoobQPro::RateLimiter.clear(key) if key
    JoobQ::RedisStore.instance.redis.zrem(JoobQ::RedisStore::DELAYED_SET, job.to_json) if job
  end

  it "restores nested batch scope and does not leak it to another fiber" do
    outer = JoobQPro::Batch.new(durable_batch_service)
    inner = JoobQPro::Batch.new(durable_batch_service)
    outer.jobs do
      JoobQPro::Batch.current_batch.should be(outer)
      inner.jobs { JoobQPro::Batch.current_batch.should be(inner) }
      JoobQPro::Batch.current_batch.should be(outer)
      observed = Channel(JoobQPro::Batch?).new(1)
      spawn { observed.send(JoobQPro::Batch.current_batch) }
      select
      when current = observed.receive
        current.should be_nil
      when timeout(2.seconds)
        fail "batch scope check hung"
      end
    end
    JoobQPro::Batch.current_batch.should be_nil
    expect_raises(Exception, "builder failed") do
      outer.jobs { raise "builder failed" }
    end
    JoobQPro::Batch.current_batch.should be_nil
  end
end
