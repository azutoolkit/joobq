require "./engine_support"

include JoobQPro::Workflows

# A store that runs a hook between `load` and whatever the caller does next, to land a retirement exactly in the
# window a late reindex leaves open (it read the run, then the run was deleted, then it writes the indexes).
class RetireAfterLoadStore < JoobQPro::Workflows::Store
  property after_load : Proc(String, Nil)?

  def load(id : String) : {State, Int64}?
    loaded = super
    after_load.try(&.call(id))
    loaded
  end
end

private def hold : Definition
  Definition.new("hold", [Step.signal("wait", "go")]).validate!
end

# Every key that mentions the run, plus its entries in the shared indexes.
private def traces(redis, id : String) : Array(String)
  prefix = JoobQPro::Workflows::Store::PREFIX
  found = redis.keys("#{prefix}*:#{id}").map(&.to_s)
  found << "attr_dirty" if redis.zscore("#{prefix}attr_dirty", id)
  redis.keys("#{prefix}idx:attr:*").each do |key|
    members = redis.zrange(key.to_s, 0, -1).map(&.to_s)
    found << key.to_s if members.any? { |m| m == id || m.ends_with?("\0#{id}") }
  end
  found
end

# Starts a run with attributes, then marks it finished so it can be retired.
private def start_finished(client, store, id : String)
  client.start("hold", id: id, search_attributes: {customer: "acme", total: 3})
  store.redis.hset(store.key("meta", id), "closed", "1")
end

describe "a search-attribute sync that runs after the run was retired" do
  store = RetireAfterLoadStore.new(Wf.store.redis)
  client = Client.new(store)
  visibility = Visibility.new(store)

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
    store.after_load = nil
    client.register(hold)
    {"customer" => AttributeType::Keyword, "total" => AttributeType::Int}.each do |name, type|
      JoobQPro::Workflows.register_attribute(name, type, store)
    end
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "leaves nothing behind when a reindex reads the run and it is retired before the write (phantom search hits)" do
    start_finished(client, store, "late")
    traces(store.redis, "late").should_not be_empty # indexed

    store.after_load = ->(id : String) do
      store.after_load = nil
      Retention.new(store).retire(id).should be_true
      nil
    end
    visibility.reindex("late").should be_true

    traces(store.redis, "late").should be_empty
    client.list(Filter.new.eq("customer", "acme")).should be_empty
    client.list(Filter.new.range("total", min: 0)).should be_empty
  end

  it "does not recreate the position record for a run that was retired (empty attribute set)" do
    start_finished(client, store, "gone")
    Retention.new(store).retire("gone").should be_true

    visibility.sync("gone", {} of String => JSON::Any, 7_i64)

    traces(store.redis, "gone").should be_empty
    store.redis.exists(store.key("attr_seq", "gone")).should eq(0)
  end

  it "clears a stale dirty mark when the run is gone" do
    start_finished(client, store, "marked")
    Retention.new(store).retire("marked").should be_true
    visibility.mark("marked")

    visibility.sync("marked", {"customer" => JSON::Any.new("acme")}, 3_i64)

    traces(store.redis, "marked").should be_empty
  end

  it "still syncs a run that exists" do
    start_finished(client, store, "alive")
    visibility.sync("alive", {"customer" => JSON::Any.new("zed")}, 9_i64)

    client.list(Filter.new.eq("customer", "zed")).map(&.workflow_id).should eq(["alive"])
    client.list(Filter.new.eq("customer", "acme")).should be_empty
  end

  it "still cleans up with an unconditional sync after the run is gone" do
    start_finished(client, store, "clean")
    Retention.new(store).retire("clean").should be_true
    visibility.remove("clean")
    traces(store.redis, "clean").should be_empty
  end
end
