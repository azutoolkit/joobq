require "./engine_support"

include JoobQPro::Workflows

private def hold : Definition
  Definition.new("hold", [Step.signal("wait", "go")]).validate!
end

private def tenant(name : String) : {Store, Client}
  store = Store.new(Wf.store.redis, namespace: name)
  client = Client.new(store)
  client.register(hold)
  {store, client}
end

private def signalled?(client : Client, id : String) : Bool
  client.history(id).any?(&.type.signal_received?)
end

describe "workflow namespace names (no Redis needed)" do
  it "keeps today's keys and queue" do
    Store.new.key("hist", "x").should eq("joobq_pro:wf:hist:x")
    Store.new.prefix.should eq("joobq_pro:wf:")
    Store.new.namespace.should eq("default")
    Store::PREFIX.should eq("joobq_pro:wf:")
    QUEUE.should eq("wf_activities")
  end

  it "is what no namespace and \"default\" both name" do
    Store.new(namespace: "default").prefix.should eq(Store.new.prefix)
    Store.new(namespace: nil).namespace.should eq("default")
  end

  describe "names" do
    it "derives a prefix that cannot alias a default key" do
      Store.new(namespace: "acme").prefix.should eq("joobq_pro:ns:acme:wf:")
      Store.new(namespace: "acme").namespace.should eq("acme")
      Store.new(namespace: "a_b-9").key("idx", "all").should eq("joobq_pro:ns:a_b-9:wf:idx:all")
    end

    it "accepts a name that looks like a key segment, without aliasing the default keys" do
      store = Store.new(namespace: "hist")
      store.key("hist", "x").should eq("joobq_pro:ns:hist:wf:hist:x")
      store.key("hist", "x").should_not eq(Store.new.key("hist", "x"))
      store.prefix.should_not start_with(Store.new.key("hist", ""))
    end

    it "accepts 63 characters and refuses 64" do
      Store.new(namespace: "a" * 63).namespace.should eq("a" * 63)
      expect_raises(ArgumentError, /namespace/) { Store.new(namespace: "a" * 64) }
    end

    ["Bad:ns", "Upper", "", "-lead", "_lead", "has space", "dot.ted", "ünï", "wf:", "a/b", "default "].each do |name|
      it "rejects #{name.inspect}" do
        expect_raises(ArgumentError, /invalid namespace/) { Store.new(namespace: name) }
      end
    end
  end
end

describe "workflow namespaces" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_all do
    Wf.clean if Wf.redis_up?
  end

  describe "the default namespace" do
    it "reads a run written by a store without a namespace through \"default\"" do
      written = Client.new(Wf.store)
      written.register(hold)
      written.start("hold", id: "legacy")

      reader = Client.new(Store.new(Wf.store.redis, namespace: "default"))
      reader.describe("legacy").workflow_id.should eq("legacy")
      reader.list.map(&.workflow_id).should eq(["legacy"])
    end
  end

  describe "two tenants on one Redis" do
    it "starts the same id in both as two runs" do
      a_store, a = tenant("a")
      b_store, b = tenant("b")

      a.try_start("hold", {"who" => "a"}, id: "same").should eq({"same", true})
      b.try_start("hold", {"who" => "b"}, id: "same").should eq({"same", true})
      a.try_start("hold", {"who" => "a2"}, id: "same").should eq({"same", false})

      a.describe("same").input["who"].as_s.should eq("a")
      b.describe("same").input["who"].as_s.should eq("b")
      a_store.count.should eq(1)
      b_store.count.should eq(1)
    end

    it "does not show one tenant's runs to the other" do
      a_store, a = tenant("a")
      b_store, b = tenant("b")
      a.start("hold", id: "only-a")
      a.start("hold", id: "both")
      b.start("hold", id: "both")
      b.start("hold", id: "only-b")

      a.list.map(&.workflow_id).sort!.should eq(["both", "only-a"])
      b.list.map(&.workflow_id).sort!.should eq(["both", "only-b"])
      a_store.ids.should_not contain("only-b")
      b_store.ids.should_not contain("only-a")
      a_store.count.should eq(2)
      a_store.count(WorkflowStatus::Running).should eq(2)
      b_store.ids(WorkflowStatus::Running).sort!.should eq(["both", "only-b"])
      a.history("only-b").should be_empty
      b.history("only-a").should be_empty
      expect_raises(WorkflowNotFound) { b.describe("only-a") }
      expect_raises(WorkflowNotFound) { a.describe("only-b") }
      Client.new(Wf.store).list.should be_empty # the default namespace sees neither
    end

    it "signals only its own tenant" do
      _, a = tenant("a")
      _, b = tenant("b")
      a.start("hold", id: "same")
      b.start("hold", id: "same")
      b.start("hold", id: "only-b")

      a.signal("same", "go", {"n" => 1}).should be_true

      signalled?(a, "same").should be_true
      signalled?(b, "same").should be_false
      expect_raises(WorkflowNotFound) { a.signal("only-b", "go") }
      signalled?(b, "only-b").should be_false
    end

    it "keeps terminate and cancel inside the tenant" do
      _, a = tenant("a")
      b_store, b = tenant("b")
      a.start("hold", id: "same")
      b.start("hold", id: "same")
      a.start("hold", id: "cancel-me")
      b.start("hold", id: "cancel-me")

      a.terminate("same").should be_true
      a.cancel("cancel-me").should be_true

      a.describe("same").status.should eq(WorkflowStatus::Terminated)
      b.describe("same").status.should eq(WorkflowStatus::Running)
      b.describe("cancel-me").status.should eq(WorkflowStatus::Running)
      b_store.count(WorkflowStatus::Running).should eq(2)
    end

    it "retires inside the tenant and leaves the other's keys" do
      a_store, a = tenant("a")
      b_store, b = tenant("b")
      a.start("hold", id: "same")
      b.start("hold", id: "same")
      a.terminate("same")
      b.terminate("same")
      b_keys = Wf.store.redis.keys("#{b_store.prefix}*").map(&.to_s).sort!
      b_keys.should_not be_empty

      a.retire("same").should be_true

      a_store.exists?("same").should be_false
      a_store.count.should eq(0)
      Wf.store.redis.keys("#{a_store.prefix}*").map(&.to_s).reject(&.includes?(":def:")).should be_empty
      Wf.store.redis.keys("#{b_store.prefix}*").map(&.to_s).sort!.should eq(b_keys)
      b_store.exists?("same").should be_true
      b_store.count.should eq(1)
    end

    it "searches attributes per tenant, with the same name typed differently" do
      a_store, a = tenant("a")
      b_store, b = tenant("b")
      JoobQPro::Workflows.register_attribute("tier", AttributeType::Keyword, a_store)
      JoobQPro::Workflows.register_attribute("tier", AttributeType::Int, b_store)
      a.start("hold", id: "same", search_attributes: {tier: "gold"})
      a.start("hold", id: "a-only", search_attributes: {tier: "gold"})
      b.start("hold", id: "same", search_attributes: {tier: 3})
      b.start("hold", id: "b-only", search_attributes: {tier: 3})

      a.list(Filter.new.eq("tier", "gold")).map(&.workflow_id).sort!.should eq(["a-only", "same"])
      b.list(Filter.new.eq("tier", 3)).map(&.workflow_id).sort!.should eq(["b-only", "same"])
      JoobQPro::Workflows.list(Filter.new.eq("tier", 3), store: b_store).map(&.workflow_id).sort!.should eq(["b-only", "same"])
      a.list(Filter.new.eq("tier", "gold"), limit: 1).size.should eq(1)
      expect_raises(AttributeError) { a.list(Filter.new.eq("tier", 3)) }
    end

    it "keeps the same definition name with different content per tenant" do
      a_store = Store.new(Wf.store.redis, namespace: "a")
      b_store = Store.new(Wf.store.redis, namespace: "b")
      a = Client.new(a_store)
      b = Client.new(b_store)
      a.register(Definition.new("hold", [Step.signal("wait", "go")]).validate!)
      b.register(Definition.new("hold", [Step.signal("wait", "stop")]).validate!)

      a_hash = a_store.latest_definition("hold").not_nil!.hash_id
      b_hash = b_store.latest_definition("hold").not_nil!.hash_id
      a_hash.should_not eq(b_hash)
      a_store.definition("hold", b_hash).should be_nil
      b_store.definition("hold", a_hash).should be_nil
      a.start("hold", id: "same")
      b.start("hold", id: "same")
      a.describe("same").def_hash.should eq(a_hash)
      b.describe("same").def_hash.should eq(b_hash)
      Store.new(Wf.store.redis).latest_definition("hold").should be_nil
    end

    it "keeps the same schedule id apart, with a leader per tenant" do
      a_store, _ = tenant("a")
      b_store, _ = tenant("b")
      a = Schedules.new(a_store)
      b = Schedules.new(b_store)
      a.create(Schedule.new("nightly", "hold", interval_ms: 60_000_i64, now: 1_000_i64), now: 1_000_i64)
      b.create(Schedule.new("nightly", "hold", interval_ms: 3_600_000_i64, now: 1_000_i64), now: 1_000_i64)

      a.get("nightly").not_nil!.interval_ms.should eq(60_000)
      b.get("nightly").not_nil!.interval_ms.should eq(3_600_000)
      a.delete("nightly").should be_true
      a.get("nightly").should be_nil
      b.get("nightly").should_not be_nil
      b.count.should eq(1)

      leader_a = Scheduler.new(a)
      leader_b = Scheduler.new(b)
      begin
        leader_a.leader?.should be_true
        leader_b.leader?.should be_true # one leader per namespace, not one overall
        Scheduler.leader_status(a_store)[:alive].should be_true
        Wf.store.redis.exists(a_store.key("sched", "leader")).should eq(1)
        Wf.store.redis.exists(b_store.key("sched", "leader")).should eq(1)
        Wf.store.redis.exists(Wf.store.key("sched", "leader")).should eq(0)
      ensure
        leader_a.resign
        leader_b.resign
      end
    end

    it "keeps build ids per tenant" do
      a_store, _ = tenant("a")
      b_store, _ = tenant("b")
      a = BuildIds.new(a_store)
      b = BuildIds.new(b_store)
      a.register("v1").should eq("v1")
      a.register("v2", compatible_with: "v1").should eq("v1")
      a.promote("hold", "v2")
      b.register("v2").should eq("v2") # the same build name, in a set of its own
      b.register("v3").should eq("v3")

      a.resolve("hold").not_nil!.set.should eq("v1")
      b.resolve("hold").should be_nil # promoting in a left b without a default
      b.promote("hold", "v3")
      b.promote("*", "v2")
      a.resolve("hold").not_nil!.set.should eq("v1")
      b.resolve("hold").not_nil!.set.should eq("v3")
      a.resolve("other").should be_nil
      expect_raises(UnknownBuild) { a.promote("hold", "v3") }
      a.set_of("v2").should eq("v1")
      b.set_of("v2").should eq("v2")
    end

    it "refuses a Schedules whose client works in another namespace" do
      a_store, a_client = tenant("a")
      b_store, _ = tenant("b")
      expect_raises(ArgumentError, /schedules. store/) { Schedules.new(b_store, a_client) }
      Schedules.new(a_store, a_client).client.should be(a_client)
      Schedules.new(a_store).client.store.should be(a_store)
    end
  end
end
