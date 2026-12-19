require "./engine_support"

include JoobQPro::Workflows

# A store that runs a hook between `load` and whatever the caller does next, to land a retirement exactly in the
# window a late settle, wake, deadline or snapshot write leaves open (it read the run, the run was deleted, then it writes).
class RetireBetweenStore < JoobQPro::Workflows::Store
  property after_load : Proc(String, Nil)?
  property after_events : Proc(String, Nil)?

  def load(id : String) : {State, Int64}?
    loaded = super
    after_load.try(&.call(id))
    loaded
  end

  # Between reading the history and whatever `load` does with it (a snapshot write).
  def events(id : String, after_seq : Int64 = 0, limit : Int32 = 200) : Array(HistoryEvent)
    found = super
    after_events.try(&.call(id))
    found
  end
end

module Wf
  SNAPSHOT_SIGNALS = JoobQPro::Workflows::Store::SNAPSHOT_EVERY
end

# Reaches the private snapshot write.
class ZombieProbe < JoobQPro::Workflows::Store
  def snapshot(id : String) : Nil
    save_snapshot(id, State.new)
  end
end

private def hold : Definition
  Definition.new("hold", [Step.signal("wait", "go")]).validate!
end

private def start_finished(client, store, id : String)
  client.start("hold", id: id)
  store.redis.hset(store.key("meta", id), "closed", "1")
end

private def scheduled?(store, id : String) : Bool
  !store.redis.zscore(store.key("ready"), id).nil?
end

describe "scheduling a run that was retired after it was read" do
  store = RetireBetweenStore.new(Wf.store.redis)
  client = Client.new(store)

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
    store.after_load = nil
    store.after_events = nil
    client.register(hold)
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "does not put a retired run back into the ready set when it settles (orchestrator pass, real retirement)" do
    client.start("hold", id: "late")
    client.terminate("late").should be_true
    scheduled?(store, "late").should be_true # a closed run is left in the ready set for one last pass

    store.after_load = ->(id : String) do
      store.after_load = nil
      Retention.new(store).retire(id).should be_true
      nil
    end
    Orchestrator.new(store, DefinitionCache.new(store)).process("late")

    scheduled?(store, "late").should be_false
    store.redis.exists(store.key("meta", "late")).should eq(0)
  end

  it "drops the ready entry when settling a run that is gone, whatever the seq" do
    store.redis.zadd(store.key("ready"), 1, "ghost")
    store.settle("ghost", 4_i64, "0")
    scheduled?(store, "ghost").should be_false
  end

  it "still re-wakes a live run that was appended to since it was read" do
    client.start("hold", id: "busy")
    store.redis.zrem(store.key("ready"), "busy")
    store.settle("busy", 0_i64, "0") # seq is 1, not 0: something was appended since
    scheduled?(store, "busy").should be_true
  end

  it "still drops the ready entry of a live run nothing happened to" do
    client.start("hold", id: "calm")
    state, seq = store.load("calm").not_nil!
    state.workflow_id.should eq("calm")
    store.settle("calm", seq, store.wake_mark("calm"))
    scheduled?(store, "calm").should be_false
  end

  it "does not wake a retired run (wake and wake_unless_waiting)" do
    start_finished(client, store, "w")
    Retention.new(store).retire("w").should be_true
    store.wake("w")
    store.wake_unless_waiting("w")
    scheduled?(store, "w").should be_false
    client.start("hold", id: "live")
    store.redis.zrem(store.key("ready"), "live")
    store.wake_unless_waiting("live")
    scheduled?(store, "live").should be_true
  end

  it "does not add a deadline for a retired run, and still adds one for a live run" do
    start_finished(client, store, "d")
    Retention.new(store).retire("d").should be_true
    store.add_deadline("d", "wait", 1, DeadlineKind::Heartbeat, 5_i64)
    store.redis.zcard(store.key("deadlines")).should eq(0)

    client.start("hold", id: "dl")
    store.add_deadline("dl", "wait", 1, DeadlineKind::Heartbeat, 5_i64)
    store.redis.zcard(store.key("deadlines")).should eq(1)
  end

  it "does not recreate the snapshot of a run that was retired after its history was read" do
    client.start("hold", id: "big")
    Wf::SNAPSHOT_SIGNALS.times { |i| client.signal("big", "noise-#{i}") }
    store.redis.exists(store.key("snap", "big")).should eq(0)

    store.after_events = ->(id : String) do
      store.after_events = nil
      # what retiring a run does to its keys (an open run is used here: only a closed one can be retired)
      store.redis.del(store.key("meta", id), store.key("hist", id), store.key("snap", id))
      nil
    end
    store.load("big")

    store.redis.exists(store.key("snap", "big")).should eq(0)
  end

  it "still writes the snapshot of a live run" do
    client.start("hold", id: "alive")
    Wf::SNAPSHOT_SIGNALS.times { |i| client.signal("alive", "noise-#{i}") }
    store.load("alive")
    store.redis.exists(store.key("snap", "alive")).should eq(1)
  end

  it "does not bring a retired parent back when its child closes (no ready entry, no meta key)" do
    store.start(hold, "kid", JSON::Any.new(nil), parent_id: "gone-parent")
    client.terminate("kid").should be_true

    scheduled?(store, "gone-parent").should be_false
    store.redis.exists(store.key("meta", "gone-parent")).should eq(0)
    scheduled?(store, "kid").should be_true # the child itself still gets its last pass
  end

  it "still wakes a live parent when its child closes" do
    client.start("hold", id: "parent")
    store.redis.zrem(store.key("ready"), "parent")
    store.start(hold, "kid2", JSON::Any.new(nil), parent_id: "parent")
    client.terminate("kid2").should be_true

    scheduled?(store, "parent").should be_true
    store.wake_mark("parent").should eq("1")
  end

  describe "a meta hash that holds only a wake count (what an old version left for a retired parent)" do
    it "is not a run: no guarded write brings anything back, and it does not exist" do
      store.redis.hincrby(store.key("meta", "zombie"), "wake", 1)
      store.exists?("zombie").should be_false

      store.wake("zombie")
      store.wake_unless_waiting("zombie")
      store.settle("zombie", 1_i64, "1")
      store.add_deadline("zombie", "wait", 1, DeadlineKind::Heartbeat, 5_i64)
      store.redis.zcard(store.key("ready")).should eq(0)
      store.redis.zcard(store.key("deadlines")).should eq(0)

      # the snapshot write (private: reached through a subclass method)
      ZombieProbe.new(store.redis).snapshot("zombie")
      store.redis.exists(store.key("snap", "zombie")).should eq(0)

      # a positioned attribute sync is refused (-2) and writes nothing
      JoobQPro::Workflows.register_attribute("customer", AttributeType::Keyword, store)
      reply = store.redis.eval(Visibility::SYNC, [store.key("attr", "zombie"), store.key("attr_seq", "zombie"), store.key("meta", "zombie")],
        [store.key("idx", "attr") + ":", "zombie", %([{"n":"customer","t":"keyword","v":"acme"}]), "3"])
      reply.should eq(-2)
      store.redis.exists(store.key("attr", "zombie")).should eq(0)
      store.redis.exists(store.key("attr_seq", "zombie")).should eq(0)
      store.redis.keys(store.key("idx", "attr", "*")).should be_empty
    end

    it "is swept by Retention#retire, and an unknown id is still refused" do
      store.redis.hincrby(store.key("meta", "zombie2"), "wake", 1)
      Retention.new(store).retire("zombie2").should be_true
      store.redis.exists(store.key("meta", "zombie2")).should eq(0)
      Retention.new(store).retire("never-was").should be_false
    end

    it "still refuses to retire an open run" do
      client.start("hold", id: "open")
      Retention.new(store).retire("open").should be_false
      store.exists?("open").should be_true
    end
  end
end
