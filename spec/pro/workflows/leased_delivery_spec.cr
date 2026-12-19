require "./engine_support"

include JoobQPro::Workflows

describe "leased workflow delivery" do
  it "runs workflows through the durable outbox without legacy processing-list claims" do
    Wf.clean
    transport = JoobQ::RedisStore.instance
    runtime = JoobQ::Delivery::Runtime.new(transport, "workflow-#{UUID.random}", capacity: 2,
      lease: 1.second, poll: 5.milliseconds, repair_every: 20.milliseconds)
    worker = Worker.new(Wf.store, transport: transport, delivery: runtime, legacy_quiescent: true, scheduler: false)
    worker.register(Wf.define(Wf.work("only")))
    # Poison in the legacy outbox cannot starve the healthy dispatched activity.
    transport.redis.rpush(JoobQ::Keys.queue(QUEUE), "invalid")
    worker.start
    id = worker.client.start("flow")
    eventually { worker.client.describe(id).status.completed? }.should be_true
    transport.redis.llen(JoobQ::Keys.processing(QUEUE)).should eq(0)
    transport.redis.hlen(runtime.ledger(QUEUE).records_key).should eq(1)
    transport.redis.hlen("joobq:v1:#{runtime.namespace}:workflow-bridge:quarantine").should eq(1)
    expect_raises(ArgumentError, /leased delivery/) { JoobQ::Queue(ActivityJob).new(QUEUE, 1).start }
    worker.stop(3.seconds).should be_true
  ensure
    worker.try(&.stop(2.seconds))
    transport.try(&.redis.del(JoobQ::Keys.delivery_bridge(QUEUE)))
    Wf.clean
  end

  it "normalizes reconciler redispatch metadata to a stable admission identity" do
    first = ActivityJob.new("wf", "step", 1, "activity", "DoActivity", %({"n":9223372036854775807}))
    second = ActivityJob.new("wf", "step", 1, "activity", "DoActivity", %({"n":9223372036854775807}))
    first.delivery_payload(QUEUE, 30.seconds).should eq(second.delivery_payload(QUEUE, 30.seconds))
    first.timeout_ms.should eq(30_000)
  end

  describe "workflow namespaces" do
    it "refuses a runtime of another namespace for a named workflow namespace" do
      transport = JoobQ::RedisStore.instance
      runtime = JoobQ::Delivery::Runtime.new(transport, "other-#{UUID.random}")
      store = Store.new(transport.redis, namespace: "acme")
      expect_raises(ArgumentError, /"acme".*same namespace/) do
        Worker.new(store, transport: transport, delivery: runtime, legacy_quiescent: true, scheduler: false)
      end
      expect_raises(ArgumentError, /same namespace/) { DeliveryBridge.new(runtime, store, "acme.wf_activities", 30.seconds) }
      transport.redis.exists(JoobQ::Keys.delivery_bridge("acme.wf_activities")).should eq(0) # refused before anything was bound
    end

    it "keeps the default namespace working with a runtime of any name" do
      transport = JoobQ::RedisStore.instance
      runtime = JoobQ::Delivery::Runtime.new(transport, "any-#{UUID.random}")
      Worker.new(Wf.store, transport: transport, delivery: runtime, legacy_quiescent: true, scheduler: false).should_not be_nil
    ensure
      transport.try(&.redis.del(JoobQ::Keys.delivery_bridge(QUEUE)))
    end

    it "runs a named namespace through a runtime of its name, on its own queue" do
      Wf.clean
      transport = JoobQ::RedisStore.instance
      runtime = JoobQ::Delivery::Runtime.new(transport, "nsdelivery", capacity: 2,
        lease: 1.second, poll: 5.milliseconds, repair_every: 20.milliseconds)
      store = Store.new(transport.redis, namespace: "nsdelivery")
      worker = Worker.new(store, transport: transport, delivery: runtime, legacy_quiescent: true, scheduler: false)
      worker.register(Wf.define(Wf.work("only")))
      # An outbox entry of another namespace is quarantined, not run against this store.
      foreign = ActivityJob.new("wf", "only", 1, "activity", "DoActivity", "{}", namespace: "elsewhere")
      transport.redis.rpush(JoobQ::Keys.queue("nsdelivery.wf_activities"), foreign.to_json)
      worker.start
      id = worker.client.start("flow")
      eventually { worker.client.describe(id).status.completed? }.should be_true
      worker.queue.name.should eq("nsdelivery.wf_activities")
      transport.redis.hlen(runtime.ledger("nsdelivery.wf_activities").records_key).should eq(1)
      transport.redis.hlen("joobq:v1:nsdelivery:workflow-bridge:quarantine").should eq(1)
      transport.redis.get(JoobQ::Keys.delivery_bridge("nsdelivery.wf_activities")).should eq("nsdelivery")
      worker.stop(3.seconds).should be_true
    ensure
      worker.try(&.stop(2.seconds))
      if transport
        keys = transport.redis.keys("joobq:v1:nsdelivery:*").map(&.to_s) + [JoobQ::Keys.delivery_bridge("nsdelivery.wf_activities")]
        transport.redis.command(["DEL"] + keys)
      end
      Wf.clean
    end
  end
end
