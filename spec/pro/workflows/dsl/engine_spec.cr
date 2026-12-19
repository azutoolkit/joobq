require "./support"
require "../engine_support"

module DSLSpec
  def self.with_worker(*blueprints : Blueprint, **options, &)
    worker = Worker.new(Wf.store, **{activity_workers: 2, orchestrators: 1, scheduler: false}.merge(options))
    blueprints.each { |blueprint| worker.register(blueprint) }
    worker.start
    yield worker, worker.client
  ensure
    worker.try(&.stop)
  end
end

describe "Workflow DSL on Redis" do
  before_each { Wf.clean }
  after_each { Wf.clean }

  it "runs typed activities, parallel branches, retries, a timer, a signal and a child" do
    child = DSLSpec.workflow("dsl-child") { step :echo, DSLSpec::Echo }
    main = DSLSpec.workflow "dsl-main" do
      step :sum, Wf::AddActivity, input: {a: input(:a), b: 2}
      parallel do
        step :flaky, Wf::FlakyActivity, input: {succeed_on: 2}, retry: retry_policy(attempts: 2, initial: 10.milliseconds)
        timer :pause, for: 10.milliseconds
      end
      wait_for :approval, signal: :approve, timeout: 5.seconds
      child :kid, workflow: "dsl-child", input: output(:sum)
      step :done, DSLSpec::Echo, input: output(:kid)
    end
    DSLSpec.with_worker(child, main) do |_, client|
      id = client.start("dsl-main", {a: 3})
      eventually { client.describe(id).step("approval").status.waiting? }.should be_true
      client.signal(id, "approve", {by: "docs"}).should be_true
      result = client.result(id, 10.seconds)
      result["sum"].as_i.should eq(5)
      result["flaky"].as_s.should eq("ok on 2")
      result["done"]["echo"].as_i.should eq(5)
    end
  end

  it "uses existing compensation and conditional-skip semantics" do
    main = DSLSpec.workflow "dsl-compensate" do
      step :skip, DSLSpec::Echo, only_if: input(:run_optional)
      step :reserve, Wf::DoActivity, input: {name: "reserve"},
        compensate: compensation(Wf::UndoActivity, input: {name: output(:reserve)})
      step :fail, Wf::BoomActivity
    end
    DSLSpec.with_worker(main) do |_, client|
      id = client.start("dsl-compensate", {run_optional: false})
      error = expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }
      error.failure.try(&.["message"].as_s).should eq("kaput")
      client.describe(id).step("skip").status.skipped?.should be_true
      Wf::Trace.entries.should eq(["do:reserve", "boom", "undo:reserve"])
    end
  end

  it "publishes from a client without installing activities and registers a catalog on a worker" do
    catalog = DSLSpec.workflows do
      workflow "dsl-publish" do
        activity "dsl-client-only", DSLSpec::Echo
        step :run, "dsl-client-only"
      end
    end
    client = Client.new(Wf.store)
    client.register(catalog).size.should eq(1)
    expect_raises(Exception, /no activity registered/) { Activities.fetch("dsl-client-only") }
    worker = Worker.new(Wf.store, scheduler: false)
    begin
      worker.register(catalog).start
      id = client.start("dsl-publish", {value: 7})
      client.result(id, 10.seconds)["run"]["value"].as_i.should eq(7)
    ensure
      worker.stop
    end
  end

  it "resumes an open definition after a worker restart without changing its pinned hash" do
    blueprint = DSLSpec.workflow "dsl-restart" do
      wait_for :wait, signal: :resume, timeout: 10.seconds
      step :result, DSLSpec::Echo, input: output(:wait)
    end
    id = ""
    DSLSpec.with_worker(blueprint) do |_, client|
      id = client.start("dsl-restart")
      eventually { client.describe(id).step("wait").status.waiting? }.should be_true
    end
    DSLSpec.with_worker(blueprint) do |_, client|
      client.describe(id).def_hash.should eq(blueprint.definition.hash_id)
      client.signal(id, "resume", {value: 9})
      client.result(id, 10.seconds)["result"]["value"].as_i.should eq(9)
    end
  end
end

describe "DSL lifecycle on Redis" do
  before_each { Wf.clean }
  after_each { Wf.clean }

  it "uses version gates, update handlers, queries and continuation" do
    flow = DSLSpec.workflow "dsl-updates" do
      change :pricing
      query :answer, ref("updates.calc")
      update :calc, activity: Wf::AddActivity, input: {a: ref("update.input.a"), b: ref("update.input.b")}
      step :old, DSLSpec::Echo, gate: version_gate(:pricing, max: 0)
      wait_for :release, signal: :go, timeout: 10.seconds
      step :new, DSLSpec::Echo, input: ref("updates.calc"), gate: version_gate(:pricing, min: 1)
    end
    loop_flow = DSLSpec.workflow "dsl-loop" do
      step :echo, DSLSpec::Echo
      continue_as_new max_runs: 2
    end
    DSLSpec.with_worker(flow, loop_flow) do |_, client|
      id = client.start("dsl-updates")
      eventually { client.describe(id).step("release").status.waiting? }.should be_true
      outcome = client.update(id, "calc", {a: 4, b: 5}, timeout: 5.seconds)
      outcome.status.completed?.should be_true
      client.query(id, "answer").as_i.should eq(9)
      client.signal(id, "go")
      client.result(id, 10.seconds)["new"].as_i.should eq(9)
      client.describe(id).step("old").status.skipped?.should be_true
      report = client.replay(id)
      report.ok?.should be_true, report.to_json
      chain = client.start("dsl-loop", {value: 8})
      client.result(chain, 10.seconds)["echo"]["value"].as_i.should eq(8)
      client.runs(chain).size.should eq(2)
    end
  end

  it "cancels a scope without cancelling independent work" do
    flow = DSLSpec.workflow "dsl-scopes" do
      parallel do
        scope :optional do
          wait_for :approval, signal: :approve, timeout: 10.seconds
        end
        step :independent, DSLSpec::Echo
      end
      step :done, DSLSpec::Echo
    end
    DSLSpec.with_worker(flow) do |_, client|
      id = client.start("dsl-scopes", {value: 3})
      eventually { client.describe(id).step("approval").status.waiting? }.should be_true
      client.cancel_scope(id, "optional").should be_true
      client.result(id, 10.seconds)["done"]["value"].as_i.should eq(3)
    end
  end

  it "keeps build pinning and replay on the existing engine" do
    flow = DSLSpec.workflow "dsl-build" do
      wait_for :hold, signal: :go, timeout: 10.seconds
      step :done, DSLSpec::Echo
    end
    DSLSpec.with_worker(flow, build_id: "dsl-build-v1") do |_, client|
      client.promote_build("dsl-build", "dsl-build-v1")
      id = client.start("dsl-build", {value: 4})
      client.describe(id).build_id.should eq("dsl-build-v1")
      client.signal(id, "go")
      client.result(id, 10.seconds)["done"]["value"].as_i.should eq(4)
      report = client.replay(id)
      report.ok?.should be_true, report.to_json
    end
  end
end
