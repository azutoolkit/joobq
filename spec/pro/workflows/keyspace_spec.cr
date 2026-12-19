require "./engine_support"

include JoobQPro::Workflows

# Issue #54: the engine reads and writes JoobQ's queue lists by `JoobQ::Keys.queue`, never by the bare queue name 0.7 used.
describe "the engine on the joobq:v1 keyspace" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "binds a leased queue with JoobQ's delivery-bridge marker and drains the v1 waiting list only" do
    transport = JoobQ::RedisStore.instance
    runtime = JoobQ::Delivery::Runtime.new(transport, "keys-#{UUID.random}", capacity: 2, lease: 1.second)
    job = ActivityJob.new("wf", "step", 1, "activity", "DoActivity", "{}")
    stale = ActivityJob.new("wf", "stale", 1, "activity", "DoActivity", "{}")
    transport.redis.rpush(JoobQ::Keys.queue(QUEUE), job.to_json)
    transport.redis.rpush(QUEUE, stale.to_json) # a 0.7 list: nobody reads it any more

    bridge = DeliveryBridge.new(runtime, Wf.store, QUEUE, 30.seconds)

    bridge.marker.should eq(JoobQ::Keys.delivery_bridge(QUEUE))
    transport.redis.get(JoobQ::Keys.delivery_bridge(QUEUE)).should eq(runtime.namespace)
    transport.redis.exists(JoobQ::Keys.legacy_delivery_bridge(QUEUE)).should eq(0)
    bridge.tick.should eq(1)
    transport.redis.llen(JoobQ::Keys.queue(QUEUE)).should eq(0)
    transport.redis.llen(QUEUE).should eq(1)
  ensure
    transport.try(&.redis.del(QUEUE, JoobQ::Keys.legacy_delivery_bridge(QUEUE)))
  end

  it "counts a build set's backlog on the v1 waiting list and sweeps that list with the set" do
    builds = BuildIds.new(Wf.store)
    queue = BuildIds.queue_name("k1")
    Wf.store.redis.rpush(JoobQ::Keys.queue(queue), "job")
    Wf.store.redis.rpush(queue, "stale-0.7")

    builds.backlog("k1").should eq(1)
    builds.sweep("k1")
    Wf.store.redis.exists(JoobQ::Keys.queue(queue)).should eq(0)
  ensure
    Wf.store.redis.del(queue) if queue
  end

  it "sends a dispatched activity to the v1 list and keeps the bare queue empty" do
    flow = Wf.define(Wf.work("only"))
    Wf.with_engine(flow, activity_workers: 0) do |_worker, client|
      client.start("flow")
      eventually { Wf.store.redis.llen(JoobQ::Keys.queue(QUEUE)) == 1 }.should be_true
      Wf.store.redis.exists(QUEUE).should eq(0)
    end
  end
end
