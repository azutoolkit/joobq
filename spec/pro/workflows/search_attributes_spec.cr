require "./engine_support"

include JoobQPro::Workflows

module Wf
  class TagActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      ctx.upsert_search_attributes({"stage" => "tagged", "score" => input["score"].as_i})
      "tagged"
    end
  end

  JoobQPro::Workflows.register_activity(Wf::TagActivity)
end

private def hold(name = "hold") : Definition
  Definition.new(name, [Step.signal("wait", "go")]).validate!
end

private def ids(client, filter, **page) : Array(String)
  client.list(filter, **page).map(&.workflow_id)
end

private def attribute_keys(redis) : Array(String)
  redis.keys("#{Store::PREFIX}idx:attr:*").map(&.to_s) + redis.keys("#{Store::PREFIX}attr:*").map(&.to_s)
end

describe "workflow search attributes" do
  store = Wf.store
  client = Client.new(store)
  visibility = Visibility.new(store)

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
    client.register(hold)
    client.register(hold("other"))
    {"customer" => AttributeType::Keyword, "total" => AttributeType::Int, "ratio" => AttributeType::Float,
     "vip" => AttributeType::Bool, "due" => AttributeType::Time, "stage" => AttributeType::Keyword,
     "score" => AttributeType::Int}.each { |name, type| JoobQPro::Workflows.register_attribute(name, type, store) }
  end

  describe "registry" do
    it "registers names once, with a type that never changes" do
      JoobQPro::Workflows.register_attribute("customer", AttributeType::Keyword, store) # same type: fine
      expect_raises(AttributeError, /already registered as keyword/) { JoobQPro::Workflows.register_attribute("customer", AttributeType::Int, store) }
      expect_raises(AttributeError, /invalid attribute name/) { JoobQPro::Workflows.register_attribute("Bad Name", AttributeType::Int, store) }
      expect_raises(AttributeError, /reserved/) { JoobQPro::Workflows.register_attribute("schedule_id", AttributeType::Keyword, store) }
    end

    it "caps the number of names" do
      expect_raises(AttributeError, /too many search attributes/) do
        (SearchAttributes::MAX_REGISTERED + 1).times { |i| visibility.register("filler_#{i}", AttributeType::Int) }
      end
    end
  end

  describe "setting at start" do
    it "records them in the WorkflowStarted event and the folded state" do
      client.start("hold", id: "a1", search_attributes: {customer: "acme", total: 120, vip: true})

      client.describe("a1").search_attributes.transform_values(&.raw).should eq({"customer" => "acme", "total" => 120_i64, "vip" => true})
      started = client.history("a1").first
      started.type.should eq(EventType::WorkflowStarted)
      started.data["search_attributes"]["customer"].as_s.should eq("acme")
    end

    it "rejects unregistered names, wrong types and values over the limits, starting nothing" do
      expect_raises(AttributeError, /not registered/) { client.start("hold", id: "b1", search_attributes: {nope: 1}) }
      expect_raises(AttributeError, /is a int/) { client.start("hold", id: "b2", search_attributes: {total: "many"}) }
      expect_raises(AttributeError, /is a int/) { client.start("hold", id: "b2", search_attributes: {total: 1.5}) }
      expect_raises(AttributeError, /over 256 bytes/) { client.start("hold", id: "b3", search_attributes: {customer: "x" * 257}) }
      expect_raises(AttributeError, /reserved/) { client.start("hold", id: "b4", search_attributes: {schedule_id: "x"}) }
      expect_raises(AttributeError, /beyond/) { client.start("hold", id: "b5", search_attributes: {total: 2_i64**60}) }
      store.exists?("b1").should be_false
      store.exists?("b3").should be_false
    end

    it "limits how many a workflow can carry" do
      21.times { |i| visibility.register("a#{i}", AttributeType::Int) }
      many = (0...21).to_h { |i| {"a#{i}", i} }
      expect_raises(AttributeError, /at most 20/) { client.start("hold", id: "c1", search_attributes: many) }
      client.start("hold", id: "c2", search_attributes: many.reject("a20"))
      expect_raises(AttributeError, /at most 20/) { client.upsert_search_attributes("c2", {"a20" => 1}) }
    end
  end

  describe "searching" do
    before_each do
      base = Time.utc.to_unix_ms - 1000
      client.start("hold", id: "w1", now: base, search_attributes: {customer: "acme", total: 100, ratio: 0.5, vip: true, due: "2026-01-10T00:00:00Z"})
      client.start("hold", id: "w2", now: base + 10, search_attributes: {customer: "acme-eu", total: 250, ratio: 1.5, vip: false, due: "2026-02-10T00:00:00Z"})
      client.start("other", id: "w3", now: base + 20, search_attributes: {customer: "zeta", total: 250, ratio: 2.5, vip: true, due: "2026-03-10T00:00:00Z"})
      client.start("hold", id: "w4", now: base + 30) # no attributes at all
    end

    it "matches exactly, newest first" do
      ids(client, Filter.new.eq("customer", "acme")).should eq(["w1"]) # not acme-eu
      ids(client, Filter.new.eq("total", 250)).should eq(["w3", "w2"])
      ids(client, Filter.new.eq("vip", true)).should eq(["w3", "w1"])
      ids(client, Filter.new.eq("ratio", 1.5)).should eq(["w2"])
      ids(client, Filter.new.eq("due", Time.utc(2026, 2, 10))).should eq(["w2"])
    end

    it "matches number and time ranges, closed or open ended" do
      ids(client, Filter.new.range("total", min: 100, max: 250)).should eq(["w3", "w2", "w1"])
      ids(client, Filter.new.range("total", min: 101)).should eq(["w3", "w2"])
      ids(client, Filter.new.range("total", max: 99)).should be_empty
      ids(client, Filter.new.range("ratio", min: 1.0, max: 2.0)).should eq(["w2"])
      ids(client, Filter.new.range("due", min: Time.utc(2026, 2, 1), max: Time.utc(2026, 3, 1))).should eq(["w2"])
      ids(client, Filter.new.range("due", max: Time.utc(2026, 2, 1))).should eq(["w1"])
    end

    it "matches text prefixes" do
      ids(client, Filter.new.prefix("customer", "acme")).should eq(["w2", "w1"])
      ids(client, Filter.new.prefix("customer", "acme-")).should eq(["w2"])
      ids(client, Filter.new.prefix("customer", "z")).should eq(["w3"])
      ids(client, Filter.new.prefix("customer", "q")).should be_empty
    end

    it "combines conditions with the workflow type and status, and pages" do
      ids(client, Filter.new.prefix("customer", "acme").range("total", min: 200)).should eq(["w2"])
      ids(client, Filter.new.eq("total", 250).workflow("other")).should eq(["w3"])
      ids(client, Filter.new.eq("vip", true).status(WorkflowStatus::Running)).should eq(["w3", "w1"])
      ids(client, Filter.new.eq("vip", true).status(WorkflowStatus::Completed)).should be_empty
      ids(client, Filter.new.workflow("hold")).should eq(["w4", "w2", "w1"])
      ids(client, Filter.new.range("total", min: 0), offset: 1, limit: 1).should eq(["w2"])
      client.search(Filter.new.range("total", min: 0), 0, 1).matched.should eq(3)
    end

    it "refuses conditions that do not fit the attribute" do
      expect_raises(AttributeError, /prefix needs a keyword/) { client.list(Filter.new.prefix("total", "1")) }
      expect_raises(AttributeError, /range needs a numeric/) { client.list(Filter.new.range("customer", min: 1)) }
      expect_raises(AttributeError, /not registered/) { client.list(Filter.new.eq("nope", 1)) }
      expect_raises(AttributeError, /is a int/) { client.list(Filter.new.eq("total", "x")) }
    end

    it "says when the scan was cut short" do
      page = Visibility.new(store, scan_cap: 2).search(Filter.new.range("total", min: 0))
      page.truncated.should be_true
      page.ids.size.should eq(2)
      Visibility.new(store, scan_cap: 3).search(Filter.new.range("total", min: 0)).truncated.should be_false
    end

    it "is reachable as Workflows.list" do
      JoobQPro::Workflows.list(Filter.new.eq("customer", "zeta"), store: store).map(&.workflow_id).should eq(["w3"])
    end
  end

  describe "changing while running" do
    it "upserts as one event in the history and moves the index entries" do
      client.start("hold", id: "u1", search_attributes: {customer: "acme", total: 10})
      client.upsert_search_attributes("u1", {total: 99, stage: "review"}, remove: ["customer"]).should be_true

      event = client.history("u1").last
      event.type.should eq(EventType::SearchAttributesUpserted)
      event.data["set"]["total"].as_i.should eq(99)
      event.data["remove"].as_a.map(&.as_s).should eq(["customer"])
      client.describe("u1").search_attributes.transform_values(&.raw).should eq({"total" => 99_i64, "stage" => "review"})

      ids(client, Filter.new.eq("total", 10)).should be_empty
      ids(client, Filter.new.eq("total", 99)).should eq(["u1"])
      ids(client, Filter.new.eq("customer", "acme")).should be_empty
      ids(client, Filter.new.prefix("stage", "rev")).should eq(["u1"])
    end

    it "reports a finished workflow as false and an unknown one as not found" do
      client.start("hold", id: "u2")
      client.terminate("u2")
      client.upsert_search_attributes("u2", {total: 1}).should be_false
      expect_raises(WorkflowNotFound) { client.upsert_search_attributes("nope", {total: 1}) }
    end

    it "lets an activity upsert from inside the workflow" do
      definition = Definition.new("tagger", [
        Step.activity("tag", "TagActivity", input: JSON.parse(%({"score":7}))),
      ]).validate!
      Wf.with_engine(definition) do |_, engine_client|
        id = engine_client.start("tagger", search_attributes: {customer: "acme"})
        engine_client.result(id).should eq(JSON.parse(%({"tag":"tagged"})))
        ids(engine_client, Filter.new.eq("stage", "tagged").range("score", min: 5)).should eq([id])
        engine_client.history(id).map(&.type).should contain(EventType::SearchAttributesUpserted)
      end
    end
  end

  describe "keeping the indexes in step" do
    it "repairs an update cut short between the append and the index write" do
      client.start("hold", id: "r1", search_attributes: {total: 1})
      visibility.mark("r1", 0_i64)
      store.modify("r1") do |_, _|
        data = {"set" => JSON::Any.new({"total" => JSON::Any.new(2_i64)}), "remove" => JSON::Any.new([] of JSON::Any)}
        Store::Change.new([HistoryEvent.new(EventType::SearchAttributesUpserted, JSON::Any.new(data))], wake: false)
      end # ... and the process dies here
      ids(client, Filter.new.eq("total", 2)).should be_empty

      visibility.repair(now: Time.utc.to_unix_ms).should eq(1)
      ids(client, Filter.new.eq("total", 2)).should eq(["r1"])
      ids(client, Filter.new.eq("total", 1)).should be_empty
      visibility.repair(now: Time.utc.to_unix_ms).should eq(0)
    end

    it "can rebuild a workflow's entries from its history" do
      client.start("hold", id: "r2", search_attributes: {total: 5})
      store.redis.del(store.key("attr", "r2"))
      store.redis.del(store.key("idx", "attr") + ":total:n")
      visibility.reindex("r2").should be_true
      ids(client, Filter.new.eq("total", 5)).should eq(["r2"])
      visibility.reindex("missing").should be_false
    end
  end

  describe "retiring and pruning" do
    it "removes every index entry with the workflow, and only for finished ones" do
      client.start("hold", id: "d1", search_attributes: {customer: "acme", total: 5, vip: true})
      client.start("hold", id: "d2", search_attributes: {customer: "acme", total: 6})
      attribute_keys(store.redis).should_not be_empty

      client.retire("d1").should be_false # still running
      client.terminate("d1")
      client.retire("d1").should be_true
      client.retire("d1").should be_false # gone

      store.exists?("d1").should be_false
      client.list(Filter.new.prefix("customer", "acme")).map(&.workflow_id).should eq(["d2"])
      store.redis.zcard(store.key("idx", "all")).should eq(1)
      store.redis.zcard(store.key("idx", "status", "terminated")).should eq(0)
      store.redis.exists(store.key("idx", "attr") + ":vip:n").should eq(0)

      client.terminate("d2")
      client.prune(Time.utc + 1.minute).should eq(1)
      attribute_keys(store.redis).reject(&.ends_with?(":attr_schema")).should be_empty
      store.redis.keys("#{Store::PREFIX}hist:*").should be_empty
    end

    it "prunes only what finished before the cutoff" do
      client.start("hold", id: "p1", search_attributes: {total: 1})
      client.terminate("p1")
      client.start("hold", id: "p2", search_attributes: {total: 2}) # open
      client.prune(Time.utc - 1.hour).should eq(0)
      client.prune(Time.utc + 1.hour).should eq(1)
      store.exists?("p2").should be_true
      ids(client, Filter.new.range("total", min: 0)).should eq(["p2"])
    end
  end
end
