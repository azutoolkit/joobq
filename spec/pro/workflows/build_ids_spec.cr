require "./engine_support"

include JoobQPro::Workflows

module Wf
  # Records which build set's worker ran it, per workflow and step.
  class BuildEcho
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("echo:#{ctx.workflow_id}:#{ctx.step_id}:#{ctx.build_set || "-"}")
      ctx.build_set || "-"
    end
  end

  JoobQPro::Workflows.register_activity(Wf::BuildEcho)

  def self.worker(build : String?, compatible_with : String? = nil) : JoobQPro::Workflows::Worker
    JoobQPro::Workflows::Worker.new(store, activity_workers: 2, orchestrators: 1, scheduler: false,
      build_id: build, compatible_with: compatible_with)
  end

  # Runs the block with started workers (always stopped).
  def self.with_workers(*workers : JoobQPro::Workflows::Worker, &)
    workers.each(&.start)
    yield
  ensure
    workers.each(&.stop)
  end

  def self.ran_on(workflow_id : String, step : String) : String?
    Trace.entries.find(&.starts_with?("echo:#{workflow_id}:#{step}:")).try(&.split(':').last)
  end
end

private def echo(id : String) : Step
  Step.activity(id, "BuildEcho")
end

# Worker build ids and version routing on the real engine: two workers of different builds against one Redis.
describe "worker build ids (real Redis, real joobq queue)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  describe "the registry" do
    it "registers builds into compatibility sets, promotes per workflow with a wildcard fallback, and retires" do
      builds = BuildIds.new(Wf.store)
      builds.register("b1").should eq("b1")
      builds.register("b2", compatible_with: "b1").should eq("b1") # same set as b1
      builds.register("b2").should eq("b1")                        # idempotent
      builds.register("c1").should eq("c1")
      expect_raises(UnknownBuild) { builds.register("x", compatible_with: "nope") }
      expect_raises(BuildError) { builds.register("c1", compatible_with: "b1") }
      expect_raises(UnknownBuild) { builds.promote("flow", "nope") }
      expect_raises(ArgumentError) { builds.register("bad id") }
      expect_raises(ArgumentError) { builds.register("büild") }
      expect_raises(ArgumentError) { builds.register("x" * 65) }
      BuildIds.valid?("x" * 64).should be_true

      builds.resolve("flow").should be_nil
      builds.promote("*", "b1")
      builds.resolve("flow").should eq(BuildPin.new("b1", "b1"))
      builds.promote("flow", "c1")
      builds.resolve("flow").should eq(BuildPin.new("c1", "c1"))
      builds.resolve("other").should eq(BuildPin.new("b1", "b1"))

      infos = builds.build_ids("flow")
      infos.map(&.set).should eq(["c1", "b1"]) # the current set first
      infos[0].current.should be_true
      infos[0].default_for.should eq(["flow"])
      infos[1].builds.should eq(["b1", "b2"])
      infos[1].default_for.should eq(["*"])

      expect_raises(BuildInUse, /default of flow/) { builds.retire("c1") }
      builds.retire("b2") # b1 still carries the set
      builds.build_ids.find!(&.set.==("b1")).builds.should eq(["b1"])
      expect_raises(BuildRetired) { builds.register("b2") }
      expect_raises(UnknownBuild) { builds.promote("flow", "b2") }
      expect_raises(UnknownBuild) { builds.retire("b2") }

      builds.promote("flow", "b1")
      builds.retire("c1")
      builds.build_ids.map(&.set).should eq(["b1"])
    end

    it "refuses to retire the last build of a set while runs are pinned to it, unless forced" do
      flow = Definition.new("hold", [Step.signal("wait", "go")]).validate!
      Wf.with_engine(flow) do |_, client|
        client.builds.register("old")
        client.builds.register("new")
        client.promote_build("hold", "old")
        id = client.start("hold", nil, id: "held")
        client.pinned_counts.should eq({"old" => 1_i64})

        client.promote_build("hold", "new")
        err = expect_raises(BuildInUse) { client.retire_build("old") }
        err.pinned.should eq(1)
        client.pinned_counts.should eq({"old" => 1_i64})
        client.retire_build("old", force: true) # the run stays pinned, and waits for a worker or a repin
        client.build_ids.find!(&.set.==("old")).builds.should be_empty
        client.pinned_counts.should eq({"old" => 1_i64})

        client.signal(id, "go")
        eventually { client.describe(id).status.completed? }.should be_true
        eventually { client.pinned_counts.empty? }.should be_true # a closed run leaves the index
      end
    end
  end

  describe "pinning" do
    it "pins a new run to the workflow's current build in its history, and leaves a run unpinned without one" do
      flow = Definition.new("pin", [Step.signal("wait", "go")]).validate!
      Wf.with_engine(flow) do |_, client|
        loose = client.start("pin", nil, id: "loose")
        client.describe(loose).build_set.should be_nil
        client.query(loose, "build").to_json.should eq(%({"pinned":false}))

        client.builds.register("2026-10-23.1")
        client.promote_build("pin", "2026-10-23.1")
        pinned = client.start("pin", nil, id: "tied")
        state = client.describe(pinned)
        state.build_set.should eq("2026-10-23.1")
        state.build_id.should eq("2026-10-23.1")
        client.history(pinned).first.data["build_set"].as_s.should eq("2026-10-23.1")
        client.history(loose).first.data["build_set"]?.should be_nil # an old history: any build

        client.builds.register("other")
        explicit = client.start("pin", nil, id: "chosen", build: "other") # an explicit build wins
        client.describe(explicit).build_set.should eq("other")
        expect_raises(UnknownBuild) { client.start("pin", nil, id: "bad", build: "missing") }

        client.pinned_counts.should eq({"2026-10-23.1" => 1_i64, "other" => 1_i64})
        client.replay(pinned).ok?.should be_true # the pin is part of the history and replays
        client.terminate(pinned)
        client.pinned_counts.should eq({"other" => 1_i64})
      end
    end
  end

  describe "two workers, an old build and a new one" do
    it "keeps a run on the build it started on while new runs go to the new build" do
      flow = Definition.new("order", [echo("first"), Step.signal("hold", "go", ["first"]), Step.activity("last", "BuildEcho", ["hold"])]).validate!
      old_worker = Wf.worker("v1")
      new_worker = Wf.worker("v2")
      old_worker.register(flow)
      Wf.with_workers(old_worker, new_worker) do
        client = old_worker.client
        client.promote_build("order", "v1")
        first = client.start("order", nil, id: "run-old")
        eventually { client.describe(first).step("hold").status.waiting? }.should be_true
        Wf.ran_on(first, "first").should eq("v1")

        client.promote_build("order", "v2") # the deploy: new runs go to v2
        second = client.start("order", nil, id: "run-new")
        eventually { client.describe(second).step("hold").status.waiting? }.should be_true
        Wf.ran_on(second, "first").should eq("v2")
        client.pinned_counts.should eq({"v1" => 1_i64, "v2" => 1_i64})
        client.build_ids("order").map { |info| {info.set, info.pinned, info.workers} }.should eq([{"v2", 1_i64, 1}, {"v1", 1_i64, 1}])

        client.signal(first, "go")
        client.signal(second, "go")
        client.result(first, 15.seconds)["last"].as_s.should eq("v1") # finished on the code it started with
        client.result(second, 15.seconds)["last"].as_s.should eq("v2")
        Wf.ran_on(first, "last").should eq("v1")
        Wf.ran_on(second, "last").should eq("v2")

        eventually { client.pinned_counts.empty? }.should be_true # v1 can be drained and retired
        client.retire_build("v1")
        client.build_ids.map(&.set).should eq(["v2"])
      end
    end

    it "runs a compatible build's run on either worker of the set" do
      flow = Definition.new("compat", [echo("a")]).validate!
      v1 = Wf.worker("c1")
      v1b = Wf.worker("c1b", compatible_with: "c1")
      v1.register(flow)
      Wf.with_workers(v1, v1b) do
        client = v1.client
        client.promote_build("compat", "c1b") # pins to the shared set, named by its first build
        id = client.start("compat", nil, id: "shared")
        client.describe(id).build_set.should eq("c1")
        client.result(id, 10.seconds)["a"].as_s.should eq("c1")
        client.build_ids.first.workers.should eq(2)
      end
    end
  end

  describe "a pinned run with no worker of its build" do
    it "waits, says so in a query, never runs on another build, and resumes when a worker of the build comes" do
      flow = Definition.new("wait", [echo("a")]).validate!
      other = Wf.worker("elsewhere")
      other.register(flow)
      Wf.with_workers(other) do
        client = other.client
        client.builds.register("ghost")
        client.promote_build("wait", "ghost")
        id = client.start("wait", nil, id: "stuck")

        eventually { client.describe(id).step("a").status.scheduled? && Wf.store.redis.llen(JoobQ::Keys.queue(BuildIds.queue_name("ghost"))) == 1 }.should be_true
        # `elsewhere` is idle and alive, yet over a stretch of polls it never takes the job
        10.times do
          client.describe(id).step("a").status.scheduled?.should be_true
          Wf.ran_on(id, "a").should be_nil
          Fiber.yield
          sleep 20.milliseconds
        end
        waiting = client.query(id, "build")
        waiting["waiting"].as_bool.should be_true
        waiting["workers"].as_i.should eq(0)
        waiting["backlog"].as_i.should eq(1)
        client.build_ids("wait").first.stalled?.should be_true

        ghost = Wf.worker("ghost")
        Wf.with_workers(ghost) do
          client.result(id, 15.seconds)["a"].as_s.should eq("ghost")
        end
        client.build_ids.find!(&.set.==("ghost")).stalled?.should be_false
      end
    end
  end

  describe "re-pinning and migration" do
    it "re-pins a waiting run to the current build, which then runs it; the old build's copy does not" do
      flow = Definition.new("move", [echo("a")]).validate!
      new_worker = Wf.worker("n1")
      new_worker.register(flow)
      Wf.with_workers(new_worker) do
        client = new_worker.client
        client.builds.register("o1")
        client.promote_build("move", "o1")
        id = client.start("move", nil, id: "mv")
        eventually { client.describe(id).step("a").status.scheduled? }.should be_true
        client.promote_build("move", "n1")
        client.repin(id).should be_true
        client.result(id, 15.seconds)["a"].as_s.should eq("n1")
        client.history(id).map(&.type).should contain(EventType::BuildPinned)
        client.describe(id).build_set.should eq("n1")

        # the copy of the activity still queued for the old build must not run now that the run is elsewhere
        old = Wf.worker("o1")
        Wf.with_workers(old) do
          # the old build's worker takes the stale copy off its queue and finishes with it
          eventually { Wf.store.redis.llen(JoobQ::Keys.queue(BuildIds.queue_name("o1"))) == 0 && Wf.store.redis.llen(JoobQ::Keys.processing(BuildIds.queue_name("o1"))) == 0 }.should be_true
        end
        Wf::Trace.count("echo:#{id}:a:o1").should eq(0)
        Wf::Trace.count("echo:#{id}:a:n1").should eq(1)
        client.replay(id).ok?.should be_true
        client.repin(id).should be_false # closed
      end
    end

    it "moves a run to the new definition and the current build together with migrate(repin: true)" do
      v1 = Definition.new("evolve", [Step.signal("hold", "go"), Step.activity("a", "BuildEcho", ["hold"])]).validate!
      v2 = Definition.new("evolve", [Step.signal("hold", "go"), Step.activity("a", "BuildEcho", ["hold"])], version: 2).validate!
      worker = Wf.worker("m2")
      worker.register(v1)
      Wf.with_workers(worker) do
        client = worker.client
        client.builds.register("m1")
        client.promote_build("evolve", "m1")
        id = client.start("evolve", nil, id: "ev")
        client.promote_build("evolve", "m2")

        plain = client.migrate(id, v2)
        plain.migrated.should be_true
        plain.repinned.should be_false
        client.describe(id).build_set.should eq("m1") # a migration alone keeps the pin

        again = client.migrate(id, v2, repin: true) # same definition: only the pin moves
        again.migrated.should be_true
        again.repinned.should be_true
        client.describe(id).build_set.should eq("m2")
        client.pinned_counts.should eq({"m2" => 1_i64})

        client.signal(id, "go")
        client.result(id, 15.seconds)["a"].as_s.should eq("m2")
        client.replay(id).ok?.should be_true
      end
    end

    it "drains a build by re-pinning everything pinned to it" do
      flow = Definition.new("drain", [Step.signal("hold", "go")]).validate!
      Wf.with_engine(flow) do |_, client|
        client.builds.register("d1")
        client.builds.register("d2")
        client.promote_build("drain", "d1")
        3.times { |i| client.start("drain", nil, id: "dr-#{i}") }
        client.promote_build("drain", "d2")
        client.repin_pinned("d1").should eq(3)
        client.pinned_counts.should eq({"d2" => 3_i64})
        client.retire_build("d1")
      end
    end
  end

  describe "continue-as-new and children" do
    it "keeps a chain on its build (pinned) or moves it to the current build (upgrade)" do
      keep = Definition.new("keep", [Step.signal("hold", "go")], continue_as_new: ContinuePolicy.new(max_runs: 2)).validate!
      move = Definition.new("move_on", [Step.signal("hold", "go")],
        continue_as_new: ContinuePolicy.new(max_runs: 2, build: BuildPolicy::Upgrade)).validate!
      Wf.with_engine(keep, move) do |_, client|
        client.builds.register("k1")
        client.builds.register("k2")
        client.promote_build("*", "k1")
        a = client.start("keep", nil, id: "chain-keep")
        b = client.start("move_on", nil, id: "chain-move")
        client.promote_build("*", "k2")

        client.signal(a, "go")
        client.signal(b, "go")
        eventually { Wf.store.exists?("chain-keep--r2") && Wf.store.exists?("chain-move--r2") }.should be_true
        client.describe("chain-keep--r2").build_set.should eq("k1")
        client.describe("chain-move--r2").build_set.should eq("k2")
        client.pinned_counts.should eq({"k1" => 1_i64, "k2" => 1_i64})
      end
    end

    it "pins a child to its parent's build" do
      kid = Definition.new("kid_flow", [Step.signal("hold", "go")]).validate!
      dad = Definition.new("dad_flow", [Step.child("kid", "kid_flow")]).validate!
      Wf.with_engine(kid, dad) do |_, client|
        client.builds.register("p1")
        client.builds.register("p2")
        client.promote_build("dad_flow", "p1")
        client.promote_build("kid_flow", "p2") # not what the child gets: it follows its parent
        client.start("dad_flow", nil, id: "dad")
        eventually { Wf.store.exists?("dad/kid/1") }.should be_true
        client.describe("dad/kid/1").build_set.should eq("p1")
      end
    end
  end

  describe "registry restarts and clean-up" do
    it "lets a worker restart naming a compatible build that was retired since" do
      builds = BuildIds.new(Wf.store)
      builds.register("r1")
      builds.register("r2", compatible_with: "r1")
      builds.promote("*", "r2")
      builds.retire("r1")
      builds.register("r2", compatible_with: "r1").should eq("r1") # not a conflict, not unknown
      worker = Wf.worker("r2", compatible_with: "r1")
      Wf.with_workers(worker) { worker.build_set.should eq("r1") }
    end

    it "leaves no keys behind for a set that was force-retired, drained and re-pinned away" do
      flow = Definition.new("sweep", [Step.signal("hold", "go")]).validate!
      Wf.with_engine(flow) do |_, client|
        client.builds.register("s1")
        client.builds.register("s2")
        client.promote_build("sweep", "s1")
        client.start("sweep", nil, id: "sw")
        client.promote_build("sweep", "s2")
        client.retire_build("s1", force: true)
        client.repin_pinned("s1", "s2").should eq(1)
        client.pinned_counts.should eq({"s2" => 1_i64}) # also sweeps the drained set
        Wf.store.redis.keys("*s1*").map(&.to_s).reject(&.includes?("retired")).reject(&.includes?("hist")).reject(&.includes?("meta")).reject(&.includes?("snap")).should be_empty
        Wf.store.redis.smembers(Wf.store.key("builds", "known")).map(&.to_s).should eq(["s2"])
      end
    end

    it "deletes the queue and workers of a set when its last build is retired" do
      builds = BuildIds.new(Wf.store)
      builds.register("q1")
      builds.promote("*", "q1")
      builds.beat("q1", "w")
      Wf.store.redis.rpush(JoobQ::Keys.queue(BuildIds.queue_name("q1")), "stale")
      builds.register("q2")
      builds.promote("*", "q2")
      builds.retire("q1")
      Wf.store.redis.exists(JoobQ::Keys.queue(BuildIds.queue_name("q1"))).should eq(0)
      Wf.store.redis.exists(Wf.store.key("builds", "workers", "q1")).should eq(0)
    end

    it "moves a chain whose build set was retired to the current build when its successor starts" do
      flow = Definition.new("hop", [Step.signal("hold", "go")], continue_as_new: ContinuePolicy.new(max_runs: 2)).validate!
      client = Client.new(Wf.store)
      client.register(flow)
      client.builds.register("h1")
      client.builds.register("h2")
      client.promote_build("hop", "h1")
      id = client.start("hop", nil, id: "hp")
      client.promote_build("hop", "h2")
      # close the run by hand, then retire its build before the successor is started
      Wf.store.modify(id) { |state, _| Store::Change.new([Continuations.event(state, state.input)]) }
      client.retire_build("h1")
      client.current_run(id).should eq("hp--r2")
      client.describe("hp--r2").build_set.should eq("h2")
    end
  end

  describe "waiting runs" do
    it "keeps exactly one copy of the job queued while no worker of the build is alive" do
      flow = Definition.new("quiet", [Step.activity("a", "BuildEcho", schedule_to_start_ms: 30_i64)]).validate!
      definitions = DefinitionCache.new(Wf.store)
      definitions.register(flow)
      builds = BuildIds.new(Wf.store)
      builds.register("nobody")
      builds.promote("quiet", "nobody")
      client = Client.new(Wf.store, definitions)
      id = client.start("quiet", nil, id: "qt")
      Orchestrator.new(Wf.store, definitions).process(id)
      client.describe(id).step("a").status.scheduled?.should be_true
      reconciler = Reconciler.new(Wf.store, definitions)
      10.times do
        sleep 40.milliseconds
        reconciler.tick
      end
      Wf.store.redis.llen(JoobQ::Keys.queue(BuildIds.queue_name("nobody"))).should eq(1)
      Wf.store.redis.zcard(Wf.store.key("deadlines")).should eq(1) # still watched
    end

    it "lets a cancelled run on a build without workers unwind through the shared queue" do
      flow = Definition.new("unwind", [Wf.work("one", undo: true), Step.signal("hold", "go", ["one"])]).validate!
      ghost = Wf.worker("gone")
      other = Wf.worker("alive")
      ghost.register(flow)
      id = "uw"
      Wf.with_workers(ghost, other) do
        client = ghost.client
        client.promote_build("unwind", "gone")
        client.start("unwind", nil, id: id)
        eventually { client.describe(id).step("hold").status.waiting? }.should be_true
      end
      other = Wf.worker("alive")
      Wf.with_workers(other) do # the pinned build has no worker now
        client = other.client
        client.cancel(id)
        eventually(10.seconds) { client.describe(id).status.cancelled? }.should be_true
        Wf::Trace.count("undo:one").should eq(1)
      end
    end
  end

  describe "queries and cascade" do
    it "lets a definition's own query named build win over the built-in one" do
      flow = Definition.new("shadow", [Step.signal("hold", "go")], queries: {"build" => "${input}"}).validate!
      Wf.with_engine(flow) do |_, client|
        client.builds.register("sh")
        client.promote_build("shadow", "sh")
        id = client.start("shadow", "mine", id: "shd")
        client.query(id, "build").as_s.should eq("mine")
      end
    end

    it "re-pins the children a run waits for only when asked to cascade" do
      kid = Definition.new("c_kid", [Step.signal("hold", "go")]).validate!
      dad = Definition.new("c_dad", [Step.child("kid", "c_kid")]).validate!
      Wf.with_engine(kid, dad) do |_, client|
        client.builds.register("cs1")
        client.builds.register("cs2")
        client.promote_build("*", "cs1")
        client.start("c_dad", nil, id: "cdad")
        eventually { Wf.store.exists?("cdad/kid/1") }.should be_true
        client.promote_build("*", "cs2")
        client.repin("cdad").should be_true
        client.describe("cdad").build_set.should eq("cs2")
        client.describe("cdad/kid/1").build_set.should eq("cs1")
        client.repin("cdad", "cs1").should be_true
        client.repin("cdad", "cs2", cascade: true)
        client.describe("cdad/kid/1").build_set.should eq("cs2")
      end
    end
  end
end
