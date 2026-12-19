require "./spec_helper"

private class ReviewMetricsJob
  include JoobQ::Job

  def initialize
  end

  def perform
  end
end

describe "performance review regressions" do
  it "fails closed on nonterminal journal outcomes instead of suppressing admission" do
    runtime = JoobQ::Delivery::Runtime.new(JoobQ::RedisStore.instance, "review-#{UUID.random}")
    work = runtime.register("work") { |_, _| JoobQ::Delivery::Outcome.new }
    service = JoobQPro::Durable::Batches.new(runtime)
    service.create("batch")
    service.add("batch", "work", "member", "payload")
    doc, raw = service.journal.read("batch").not_nil!
    doc.sealed = true
    doc.outcomes["member"] = JoobQ::Delivery::State::Ready
    service.journal.write("batch", doc, raw).should be_true
    expect_raises(ArgumentError, /invalid terminal batch outcome/) { service.reconcile_one("batch") }
    runtime.store.redis.hlen(work.records_key).should eq(0)
    service.journal.read("batch").not_nil![0].members.size.should eq(1)
  ensure
    runtime.try(&.stop)
  end

  it "keeps canonical unique-key bytes stable for nested and escaped application values" do
    value = JSON.parse(%q({"z":[1.0,-0.0,null,true,{"b":"☃\n\"\\","a":9223372036854775807}],"a":{"y":1.25,"x":-9223372036854775808}}))
    expected = %q({"a":{"x":-9223372036854775808,"y":1.25},"z":[1,0,null,true,{"a":9223372036854775807,"b":"☃\n\"\\"}]})
    JoobQPro::Durable::UniqueJobs.canonical(value).should eq(expected)
  end

  it "does not republish terminal members but still repairs missing callback admission" do
    runtime = JoobQ::Delivery::Runtime.new(JoobQ::RedisStore.instance, "review-#{UUID.random}")
    work = runtime.register("work") { |_, _| JoobQ::Delivery::Outcome.new }
    callbacks = runtime.register("callbacks") { |_, _| JoobQ::Delivery::Outcome.new }
    service = JoobQPro::Durable::Batches.new(runtime)
    service.create("batch", callbacks: {"on_success" => JoobQPro::Durable::Dispatch.new("callbacks", "done")})
    service.add("batch", "work", "member", "payload")
    service.seal("batch")
    claim = work.claim("test").not_nil!
    work.settle(claim, JoobQ::Delivery::State::Completed).applied?.should be_true
    # Simulate a crash after committing terminal projection but before callback admission.
    doc, raw = service.journal.read("batch").not_nil!
    doc.outcomes["member"] = JoobQ::Delivery::State::Completed
    service.journal.write("batch", doc, raw).should be_true
    prior = runtime.metrics.prometheus
    prior.should contain("admission_accepted_total 1\n")
    2.times { service.reconcile_one("batch") }
    # Two callback admission attempts, no member readmission; only one callback receipt.
    runtime.metrics.prometheus.should contain("admission_accepted_total 3\n")
    runtime.store.redis.hlen(callbacks.records_key).should eq(1)
    service.snapshot("batch").completed.should eq(1)
  ensure
    runtime.try(&.stop)
  end

  it "merges terminal projections from concurrent reconcilers without duplicate counts" do
    runtime = JoobQ::Delivery::Runtime.new(JoobQ::RedisStore.instance, "review-#{UUID.random}")
    work = runtime.register("work") { |_, _| JoobQ::Delivery::Outcome.new }
    service = JoobQPro::Durable::Batches.new(runtime)
    service.create("batch")
    10.times { |i| service.add("batch", "work", i.to_s, "payload") }
    service.seal("batch")
    10.times do
      work.settle(work.claim("test").not_nil!, JoobQ::Delivery::State::Completed).applied?.should be_true
    end
    done = Channel(Exception?).new(8)
    8.times do
      spawn do
        service.reconcile_one("batch")
        done.send(nil)
      rescue ex
        done.send(ex)
      end
    end
    8.times do
      select
      when error = done.receive
        raise error if error
      when timeout(5.seconds)
        fail "reconciler stalled"
      end
    end
    service.snapshot("batch").completed.should eq(10)
    service.snapshot("batch").complete?.should be_true
  ensure
    runtime.try(&.stop)
  end

  it "shares one metrics instance per queue during threaded registration and snapshots" do
    registry = JoobQPro::MetricsRegistry.new
    {% unless flag?(:preview_mt) && !flag?(:execution_context) %}
      context = Fiber::ExecutionContext::Parallel.new("registry-review", 6)
    {% end %}
    done = Channel(Exception?).new(24)
    24.times do
      work = -> do
        1000.times do |i|
          name = "queue-#{i % 8}"
          metrics = registry.fetch(name) { JoobQPro::Metrics.new(name, "job", 1, 1, "Running") }
          metrics.increment_completed
          registry.snapshot if i % 31 == 0
        end
        done.send(nil)
    rescue ex
      done.send(ex)
      end
      {% if flag?(:preview_mt) && !flag?(:execution_context) %}
        spawn &work
      {% else %}
        context.spawn &work
      {% end %}
    end
    24.times do
      select
      when error = done.receive
        raise error if error
      when timeout(10.seconds)
        fail "metrics registry stalled"
      end
    end
    snapshot = registry.snapshot
    snapshot.size.should eq(8)
    snapshot.each_value { |value| value.completed.get.should eq(3000) }
    snapshot.clear
    registry.snapshot.size.should eq(8)
  end

  it "records hot-path metrics without per-job Redis reads and balances failed executions" do
    middleware = JoobQPro::Middleware::Metrics.new
    middleware.stop.should be_true
    queue = JoobQ::Queue(ReviewMetricsJob).new("review-metrics-#{UUID.random}", 0)
    job = ReviewMetricsJob.new
    noop = -> { nil }
    middleware.call(job, queue, "worker", noop) # initialize once, including status
    redis = JoobQ::RedisStore.instance.redis
    before = redis.info("stats")["total_commands_processed"].to_i64
    100.times { middleware.call(job, queue, "worker", noop) }
    expect_raises(Exception, "handler failed") do
      middleware.call(job, queue, "worker", -> { raise "handler failed"; nil })
    end
    after = redis.info("stats")["total_commands_processed"].to_i64
    (after - before).should eq(1) # only the second INFO itself
    metrics = middleware.metrics_by_queue[queue.name]
    metrics.completed.get.should eq(101)
    metrics.busy.get.should eq(0)
    # Standalone queues need sampling too, even without a global queue registration.
    redis.rpush(JoobQ::Keys.queue(queue.name), job.to_json)
    middleware.metrics_collector.collect_and_store_metrics
    metrics.size.get.should eq(1)
  ensure
    redis.try(&.del(JoobQ::Keys.queue(queue.name))) if queue
    middleware.try(&.stop)
  end
end
