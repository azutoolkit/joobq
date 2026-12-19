require "./spec_helper"

private def service_runtime
  JoobQ::Delivery::Runtime.new(JoobQ::RedisStore.instance, "pro-#{UUID.random}", capacity: 4,
    lease: 1.second, poll: 5.milliseconds, repair_every: 20.milliseconds)
end

describe "durable Pro operations" do
  it "persists sealed membership and deduplicates terminal counts and callback dispatch" do
    runtime = service_runtime
    callbacks = Atomic(Int32).new(0)
    work = runtime.register("work") { |payload, context| JoobQ::Delivery::Outcome.new }
    callback_ledger = runtime.register("callbacks") do |payload, context|
      callbacks.add(1)
      JoobQ::Delivery::Outcome.new
    end
    service = JoobQPro::Durable::Batches.new(runtime)
    service.create("batch", callbacks: {"on_success" => JoobQPro::Durable::Dispatch.new("callbacks", "done")})
    20.times { |i| service.add("batch", "work", i.to_s, "payload-#{i}") }
    service.add("batch", "work", "0", "payload-0")
    service.snapshot("batch").members.size.should eq(20)
    work.resolve("0").should be_nil # no publication before seal
    service.seal("batch")
    runtime.start
    eventually { service.snapshot("batch").complete? && callbacks.get == 1 }.should be_true
    3.times { service.reconcile_one("batch") }
    service.snapshot("batch").completed.should eq(20)
    callbacks.get.should eq(1)
    expect_raises(ArgumentError) { service.add("batch", "work", "late", "payload") }
    runtime.stop(2.seconds).clean.should be_true
    # A separately constructed producer reads persisted state without local counters.
    # The authoritative state is on the original namespace, independent of handles.
    JoobQ::Delivery::Journal(JoobQPro::Durable::BatchDocument).new(runtime.store.redis, runtime.namespace, "batches")
      .read("batch").not_nil![0].completed.should eq(20)
  ensure
    runtime.try(&.stop(2.seconds))
  end

  it "repairs a crash between sealed membership and dispatch" do
    runtime = service_runtime
    ledger = runtime.register("work") { |raw, context| JoobQ::Delivery::Outcome.new }
    service = JoobQPro::Durable::Batches.new(runtime)
    service.create("batch")
    service.add("batch", "work", "member", "payload")
    doc, raw = service.journal.read("batch").not_nil!
    doc.sealed = true
    service.journal.write("batch", doc, raw).should be_true
    # Simulates a new process finding committed membership without any dispatch.
    service.reconcile
    receipt = service.member_receipt("batch", "member").not_nil!
    receipt.state.should eq(JoobQ::Delivery::State::Ready)
    service.reconcile
    runtime.store.redis.hlen(ledger.records_key).should eq(1)
  end

  it "admits one competing unique owner and fences old-owner release" do
    runtime = service_runtime
    ledger = runtime.register("work") { |raw, context| JoobQ::Delivery::Outcome.new }
    unique = JoobQPro::Durable::UniqueJobs.new(runtime)
    done = Channel(JoobQPro::Durable::UniqueResult | Exception).new(30)
    30.times do |i|
      spawn do
        done.send(unique.admit("work", "same-key", i.to_s, "payload", mode: JoobQPro::UniquenessMode::WhileLocked))
      rescue ex
        done.send(ex)
      end
    end
    winners = [] of JoobQPro::Durable::UniqueResult
    30.times do
      select
      when result = done.receive
        raise result if result.is_a?(Exception)
        winners << result if result.code.accepted?
      when timeout(5.seconds)
        fail "unique admission hung"
      end
    end
    winners.size.should eq(1)
    owner = winners.first.owner.not_nil!
    runtime.store.redis.hlen(ledger.records_key).should eq(1)
    unique.release("work", "same-key", owner).should be_true
    next_owner = unique.admit("work", "same-key", "new", "payload", mode: JoobQPro::UniquenessMode::WhileLocked)
    next_owner.code.accepted?.should be_true
    unique.release("work", "same-key", owner).should be_false
  end

  it "retains an unconfirmed unique intent after index failure and replays its receipt" do
    runtime = service_runtime
    ledger = runtime.register("work") { |raw, context| JoobQ::Delivery::Outcome.new }
    unique = JoobQPro::Durable::UniqueJobs.new(runtime)
    runtime.store.redis.set(ledger.ready_key, "wrong type")
    result = unique.admit("work", "key", "request", "payload", duration: 1.millisecond)
    result.code.unknown?.should be_true
    sleep 5.milliseconds
    unique.admit("work", "key", "other", "payload").code.duplicate?.should be_true
    runtime.store.redis.del(ledger.ready_key)
    ledger.repair
    unique.reconcile
    unique.resolve("work", "key").not_nil!.confirmed.should be_true
    runtime.store.redis.hlen(ledger.records_key).should eq(1)
  end

  it "canonicalizes application objects without rounding Int64 payloads" do
    a = JSON.parse(%({"b":1.0,"a":9223372036854775807}))
    b = JSON.parse(%({"a":9223372036854775807,"b":1}))
    JoobQPro::Durable::UniqueJobs.canonical(a).should eq(JoobQPro::Durable::UniqueJobs.canonical(b))
    JoobQPro::Durable::UniqueJobs.canonical(a).should contain("9223372036854775807")
  end
end

class DurablePublicSpecJob
  include JoobQ::Job
  include JoobQPro::BatchJob
  include JoobQPro::UniqueJob
  getter account : Int64

  def initialize(@account)
  end

  def perform
  end
end

class DurablePublicSpecCallback < JoobQPro::BatchCallback
  @@called = Atomic(Int32).new(0)

  def self.called
    @@called.get
  end

  def call(batch : JoobQPro::Batch)
    raise "premature callback" unless batch.pending_jobs == 0
    @@called.add(1)
  end
end

class DurableDeclinedSpecCallback < JoobQPro::BatchCallback
  @@called = Atomic(Int32).new(0)

  def self.called
    @@called.get
  end

  def call(batch : JoobQPro::Batch)
    @@called.add(1)
    raise JoobQ::NonRetryableError.new("declined for good")
  end
end

describe "durable public APIs" do
  it "dead-letters a callback that raises JoobQ::NonRetryableError on its first attempt" do
    runtime = service_runtime
    runtime.register("work", DurablePublicSpecJob)
    service = JoobQPro::Durable::Batches.new(runtime)
    batch = JoobQPro::Batch.new(service, description: "non-retryable callback")
    before = DurableDeclinedSpecCallback.called
    batch.on_success(DurableDeclinedSpecCallback)
    batch.jobs { batch.add_job("work", DurablePublicSpecJob.new(7_i64)) }
    runtime.start
    identity = "batch-callback:#{Digest::SHA256.hexdigest(batch.bid + ":on_success")}"
    callbacks = runtime.ledger("joobq_pro_callbacks")
    eventually { callbacks.resolve(identity).try(&.state.dead?) }.should be_true
    callbacks.resolve(identity).not_nil!.attempt.should eq(1)
    DurableDeclinedSpecCallback.called.should eq(before + 1)
  ensure
    runtime.try(&.stop(2.seconds))
  end

  it "executes explicitly added typed batch jobs and a registered callback" do
    runtime = service_runtime
    runtime.register("work", DurablePublicSpecJob)
    service = JoobQPro::Durable::Batches.new(runtime)
    batch = JoobQPro::Batch.new(service, description: "public API")
    before = DurablePublicSpecCallback.called
    batch.on_success(DurablePublicSpecCallback)
    batch.jobs { batch.add_job("work", DurablePublicSpecJob.new(42_i64)) }
    runtime.start
    eventually { batch.completed_jobs == 1 && DurablePublicSpecCallback.called == before + 1 }.should be_true
    JoobQPro::Batch.find(batch.bid, service).not_nil!.description.should eq("public API")
  ensure
    runtime.try(&.stop(2.seconds))
  end

  it "deduplicates public unique enqueue by application arguments rather than generated metadata" do
    runtime = service_runtime
    runtime.register("work", DurablePublicSpecJob)
    service = JoobQPro::Durable::UniqueJobs.new(runtime)
    first = DurablePublicSpecJob.new(9_223_372_036_854_775_807_i64)
    second = DurablePublicSpecJob.new(9_223_372_036_854_775_807_i64)
    first.queue = second.queue = "work"
    second.retries = 0
    second.batch_id = "different-batch"
    first.unique_key.should eq(second.unique_key)
    JoobQPro::UniqueEnqueue.perform_unique(first, service).code.accepted?.should be_true
    JoobQPro::UniqueEnqueue.perform_unique(second, service).code.duplicate?.should be_true
    DurablePublicSpecJob.new(42_i64).unique_key.should_not eq(first.unique_key)
  end

  it "preserves poisoned outbox bytes and processes healthy documents in the same scan" do
    runtime = service_runtime
    runtime.register("work") { |raw, context| JoobQ::Delivery::Outcome.new }
    service = JoobQPro::Durable::Batches.new(runtime)
    service.create("healthy")
    service.add("healthy", "work", "member", "payload")
    doc, raw = service.journal.read("healthy").not_nil!
    doc.sealed = true
    service.journal.write("healthy", doc, raw).should be_true
    runtime.store.redis.hset(service.journal.key, "broken", "invalid JSON")
    10.times { service.reconcile }
    service.member_receipt("healthy", "member").should_not be_nil
    runtime.store.redis.hget(service.journal.quarantine_key, "broken").should eq("invalid JSON")
    runtime.store.redis.hget(service.journal.key, "broken").should eq("invalid JSON")
  end
end
