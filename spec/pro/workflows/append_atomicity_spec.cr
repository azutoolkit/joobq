require "./engine_support"

include JoobQPro::Workflows

describe "workflow append failure boundaries" do
  before_each do
    raise "Redis is required for this regression" unless Wf.redis_up?
    Wf.clean
  end
  after_each { Wf.clean }

  it "does not commit history when a dispatch destination has the wrong type" do
    store = Wf.store
    definition = Wf.define(Wf.work("only"))
    store.start(definition, "append-fault", JSON::Any.new(nil))
    state, seq = store.load("append-fault").not_nil!
    before = store.events("append-fault")
    decision = Decider.decide(definition, state, Time.utc.to_unix_ms)
    store.redis.set(JoobQ::Keys.queue(QUEUE), "wrong-type")

    expect_raises(Redis::Error) do
      store.commit("append-fault", state, seq, Store::Change.new(decision.events, decision.effects))
    end
    store.events("append-fault").map(&.to_json).should eq(before.map(&.to_json))
    store.redis.hget(store.key("meta", "append-fault"), "seq").should eq(seq.to_s)
  end
end
