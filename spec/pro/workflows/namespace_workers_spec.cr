require "./engine_support"

include JoobQPro::Workflows

# The same workflow name and step id in every namespace, with an input that says whose it is.
private def flow(who : String) : Definition
  step = Wf.work("only", input: JSON.parse(%({"name":"from-#{who}"})))
  Definition.new("flow", [step], queries: {"out" => "${steps.only.output}"}).validate!
end

private def store_of(name : String) : Store
  Store.new(Wf.store.redis, namespace: name)
end

private def worker_of(name : String) : Worker
  worker = Worker.new(store_of(name), scheduler: false, activity_workers: 1, orchestrators: 1)
  worker.register(flow(name))
  worker
end

# Decides the run once, so its first activity is queued, without any worker consuming it.
private def decide(store : Store, id : String) : Nil
  definitions = DefinitionCache.new(store)
  definitions.register(flow(store.namespace))
  Orchestrator.new(store, definitions).process(id)
end

private def job_on(store : Store, queue : String, id : String) : ActivityJob
  raw = store.redis.lrange(JoobQ::Keys.queue(queue), 0, -1).map(&.as(String)).find { |payload| ActivityJob.from_json(payload).workflow_id == id }
  raise "expected #{id} on #{queue}" unless raw
  ActivityJob.from_json(raw)
end

describe "activity jobs and namespaces (no Redis needed)" do
  it "writes a default job exactly as earlier versions did, and reads one without a namespace" do
    job = ActivityJob.new("wf", "only", 1, "activity", "DoActivity", "{}")
    job.queue.should eq("wf_activities")
    JSON.parse(job.to_json).as_h.has_key?("namespace").should be_false
    legacy = ActivityJob.from_json(job.to_json)
    legacy.namespace.should be_nil
    legacy.namespace_name.should eq("default")
    ActivityJob.new("wf", "only", 1, "activity", "DoActivity", "{}", namespace: "default").namespace.should be_nil
  end

  it "carries a named namespace and its queue" do
    effect = Effect::Dispatch.new("only", 1, "activity", "DoActivity", JSON::Any.new(nil), nil, nil)
    job = ActivityJob.from("wf", effect, nil, Namespace.new("acme"))
    job.queue.should eq("acme.wf_activities")
    job.namespace.should eq("acme")
    JSON.parse(job.to_json)["namespace"].as_s.should eq("acme")
    ActivityJob.from_json(job.to_json).namespace_name.should eq("acme")
    pinned = ActivityJob.from("wf", effect, BuildPin.new("v1", "b1"), Namespace.new("acme"))
    pinned.queue.should eq("acme.wf_activities~v1")
  end

  it "gives a named and a default job of the same step different admission identities" do
    named = ActivityJob.new("wf", "only", 1, "activity", "DoActivity", "{}", namespace: "acme")
    plain = ActivityJob.new("wf", "only", 1, "activity", "DoActivity", "{}")
    named.delivery_payload("acme.wf_activities", 30.seconds)[0].should_not eq(plain.delivery_payload("wf_activities", 30.seconds)[0])
  end

  it "refuses a job of another namespace, naming both" do
    job = ActivityJob.new("wf", "only", 1, "activity", "DoActivity", "{}", namespace: "b")
    expect_raises(NamespaceMismatch, /"b".*"a"/) { ActivityRunner.run(job, Store.new(namespace: "a")) }
    expect_raises(NamespaceMismatch, /"b".*default/) { ActivityRunner.run(job, Store.new) }
    plain = ActivityJob.new("wf", "only", 1, "activity", "DoActivity", "{}")
    expect_raises(NamespaceMismatch, /default.*"a"/) { ActivityRunner.run(plain, Store.new(namespace: "a")) }
  end

  it "refuses a missing store: for a named namespace" do
    job = ActivityJob.new("wf", "only", 1, "activity", "DoActivity", "{}", namespace: "a")
    Runtime.store = Store.new
    expect_raises(NamespaceMismatch, /pass store:/) { RemoteActivities.begin(job) }
    expect_raises(NamespaceMismatch, /pass store:/) { RemoteActivities.complete(job, JSON::Any.new("x")) }
    expect_raises(NamespaceMismatch, /pass store:/) { RemoteActivities.fail(job, "Boom", "boom") }
    expect_raises(NamespaceMismatch, /pass store:/) { RemoteActivities.heartbeat(job) }
    expect_raises(NamespaceMismatch, /pass store:/) { job.perform }
    expect_raises(NamespaceMismatch, /pass store:/) { ActivityContext.new("wf", "only", 1, nil, namespace: "a") }
  end

  it "keeps Runtime.store for the default namespace only" do
    expect_raises(ArgumentError, /default namespace.*"a"/) { Runtime.store = Store.new(namespace: "a") }
    Runtime.store = Store.new(namespace: "default")
    Runtime.store.namespace.should eq("default")
  end

  it "wakes remote workers on the namespace's own channel" do
    store = Store.new(namespace: "acme")
    store.scope.activity_channel.should eq("joobq_pro:ns:acme:activities")
  end
end

describe "workers of a namespace" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_all do
    Wf.clean if Wf.redis_up?
  end

  it "runs only its own namespace's activity jobs" do
    a = worker_of("a")
    b_store = store_of("b")
    b_client = Client.new(b_store)
    b_client.register(flow("b"))
    begin
      a.start
      a.client.start("flow", id: "same")
      b_client.start("flow", id: "same")
      decide(b_store, "same") # b's activity is queued, and nothing of b consumes it

      eventually { a.client.query("same", "out") == JSON::Any.new("from-a") }.should be_true
      b_store.redis.llen(JoobQ::Keys.queue("b.wf_activities")).should eq(1) # a's worker never took b's job
      b_store.redis.llen(JoobQ::Keys.queue("wf_activities")).should eq(0)
      b_store.redis.llen(JoobQ::Keys.queue("a.wf_activities")).should eq(0)
      b_client.describe("same").step("only").status.should eq(StepStatus::Scheduled)
      job_on(b_store, "b.wf_activities", "same").namespace.should eq("b")
      Wf::Trace.entries.should eq(["do:from-a"])

      b = worker_of("b")
      begin
        b.start
        eventually { b.client.query("same", "out") == JSON::Any.new("from-b") }.should be_true
        a.client.query("same", "out").should eq(JSON::Any.new("from-a"))
        Wf::Trace.entries.sort!.should eq(["do:from-a", "do:from-b"])
      ensure
        b.stop
      end
    ensure
      a.stop
    end
  end

  it "keeps two workers of different namespaces in one process apart" do
    a = worker_of("a")
    b = worker_of("b")
    begin
      a.start
      b.start
      JoobQ.queues["a.wf_activities"].should be(a.queue)
      JoobQ.queues["b.wf_activities"].should be(b.queue)
      a.queue.name.should eq("a.wf_activities")
      b.queue.name.should eq("b.wf_activities")

      a.stop
      JoobQ.queues["a.wf_activities"]?.should be_nil
      JoobQ.queues["b.wf_activities"].should be(b.queue) # stopping a did not take b's entry
      a.client.start("flow", id: "after")
      b.client.start("flow", id: "after")
      eventually { b.client.query("after", "out") == JSON::Any.new("from-b") }.should be_true
    ensure
      a.stop
      b.stop
    end
  end

  it "keeps the default namespace's worker on wf_activities, beside a named one" do
    plain = Worker.new(Wf.store, scheduler: false, activity_workers: 1, orchestrators: 1)
    plain.register(flow("default"))
    named = worker_of("a")
    begin
      plain.start
      named.start
      plain.queue.name.should eq("wf_activities")
      JoobQ.queues["wf_activities"].should be(plain.queue)
      JoobQ.queues["a.wf_activities"].should be(named.queue)
      plain.client.start("flow", id: "d")
      eventually { plain.client.query("d", "out") == JSON::Any.new("from-default") }.should be_true
    ensure
      plain.stop
      named.stop
    end
  end

  it "runs an old-format job (no namespace) on a default worker" do
    store = Wf.store
    definitions = DefinitionCache.new(store)
    definitions.register(flow("default"))
    store.start(flow("default"), "old", JSON::Any.new(nil))
    Orchestrator.new(store, definitions).process("old")
    queued = store.redis.lpop(JoobQ::Keys.queue("wf_activities")).to_s
    legacy = JSON.parse(queued).as_h.reject("namespace").to_json # what an earlier version wrote
    legacy.should_not contain("namespace")
    worker = Worker.new(store, scheduler: false, activity_workers: 1, orchestrators: 1)
    worker.queue.perform(ActivityJob.from_json(legacy))
    Client.new(store).query("old", "out").should eq(JSON::Any.new("from-default"))
  end

  it "never runs a job popped from the wrong queue against its own store" do
    a_worker = worker_of("a")
    a_store = a_worker.client.store
    b_store = store_of("b")
    a_worker.client.start("flow", id: "same")
    Client.new(b_store).register(flow("b"))
    Client.new(b_store).start("flow", id: "same")
    decide(a_store, "same")
    decide(b_store, "same")
    foreign = job_on(b_store, "b.wf_activities", "same")

    expect_raises(NamespaceMismatch) { a_worker.queue.perform(foreign) }

    a_store.load("same").not_nil![0].step("only").status.should eq(StepStatus::Scheduled)
    b_store.load("same").not_nil![0].step("only").status.should eq(StepStatus::Scheduled)
    Wf::Trace.entries.should be_empty
  end

  it "dead-letters a foreign job that reaches a started worker's queue, once, and leaves the run alone" do
    redis = Wf.store.redis
    redis.del(JoobQ::Keys::DEAD_LETTER, JoobQ::Keys::DEAD_LETTER_COUNTS)
    a = worker_of("a")
    begin
      a.start
      a.client.start("flow", id: "same")
      eventually { a.client.describe("same").status.completed? }.should be_true # the history stops growing
      before = a.client.history("same").size
      foreign = ActivityJob.new("same", "only", 1, "activity", "DoActivity", %({"name":"from-b"}), namespace: "b")
      foreign.queue.should eq("b.wf_activities") # the queue it belongs on

      redis.rpush(JoobQ::Keys.queue("a.wf_activities"), foreign.to_json) # a stray: it was put on a's queue

      dead = -> { redis.zrange(JoobQ::Keys::DEAD_LETTER, 0, -1).map(&.to_s).select(&.includes?(foreign.jid.to_s)) }
      eventually { dead.call.size == 1 }.should be_true
      sleep 300.milliseconds # a second delivery or a retry would show by now
      dead.call.size.should eq(1)
      entry = JSON.parse(dead.call.first)
      entry["queue"].as_s.should eq("b.wf_activities") # a redrive puts it back on its own namespace's queue
      entry["retries"].as_i.should eq(0)
      redis.llen(JoobQ::Keys.queue("a.wf_activities")).should eq(0) # not re-queued
      redis.llen(JoobQ::Keys.processing("a.wf_activities")).should eq(0)
      redis.llen(JoobQ::Keys.queue("b.wf_activities")).should eq(0)
      Wf::Trace.entries.should eq(["do:from-a"]) # the foreign activity never ran
      a.client.history("same").size.should eq(before)
      a.client.query("same", "out").should eq(JSON::Any.new("from-a"))
    ensure
      a.stop
      redis.del(JoobQ::Keys::DEAD_LETTER, JoobQ::Keys::DEAD_LETTER_COUNTS)
    end
  end

  it "runs a job through RemoteActivities only against a store of its namespace" do
    a_store = store_of("a")
    Client.new(a_store).register(flow("a"))
    Client.new(a_store).start("flow", id: "remote")
    decide(a_store, "remote")
    job = job_on(a_store, "a.wf_activities", "remote")

    RemoteActivities.begin(job, a_store).should be_true
    RemoteActivities.complete(job, JSON::Any.new("done"), a_store).should be_true
    Client.new(a_store).query("remote", "out").should eq(JSON::Any.new("done"))
  end

  it "sends a task queue's activities to the namespace's own queue and channel" do
    a_store = store_of("a")
    remote = Step.new("a", StepKind::Activity, [] of String, activity: "flow/a", input: JSON.parse(%({"name":"a"})))
    definition = Definition.new("flow", [remote], task_queue: "sdk-q", queries: {"out" => "${steps.a.output}"}).validate!
    a_client = Client.new(a_store)
    a_client.register(definition)
    channel = "joobq_pro:ns:a:activities"
    woken = Channel({String, String}).new(8)
    subscribed = Channel(Nil).new
    listener = Redis.new(host: ENV["REDIS_HOST"]? || "localhost", port: (ENV["REDIS_PORT"]? || "6379").to_i)
    spawn do
      listener.subscribe(channel, ACTIVITY_CHANNEL) do |on|
        on.subscribe { |_, _| subscribed.send(nil) }
        on.message { |from, message| woken.send({from, message}) }
      end
    rescue
      nil # the listener was closed when the example ended
    end
    2.times do
      select
      when subscribed.receive
      when timeout(5.seconds) then raise "could not subscribe"
      end
    end

    a_client.start("flow", id: "remote")
    definitions = DefinitionCache.new(a_store)
    definitions.register(definition)
    Orchestrator.new(a_store, definitions).process("remote")

    select
    when message = woken.receive then message.should eq({channel, "a.wf_activities:sdk-q"})
    when timeout(5.seconds) then raise "no wake-up was published"
    end
    a_store.redis.llen(JoobQ::Keys.queue("a.wf_activities:sdk-q")).should eq(1)
    a_store.redis.llen(JoobQ::Keys.queue("wf_activities:sdk-q")).should eq(0)
    a_store.redis.llen(JoobQ::Keys.queue("a.wf_activities")).should eq(0)
    job = ActivityJob.from_json(a_store.redis.lpop(JoobQ::Keys.queue("a.wf_activities:sdk-q")).to_s)
    {job.queue, job.namespace}.should eq({"a.wf_activities:sdk-q", "a"})
    RemoteActivities.begin(job, a_store).should be_true
    RemoteActivities.complete(job, JSON.parse(%("A")), a_store).should be_true
    a_client.query("remote", "out").should eq(JSON::Any.new("A"))
    expect_raises(NamespaceMismatch) { RemoteActivities.begin(job, Wf.store) }
  ensure
    listener.try(&.close)
  end

  describe "the registries of a namespace" do
    it "sends a pinned run to the build set's queue of its namespace and retires only there" do
      a_store = store_of("a")
      b_store = store_of("b")
      a_builds = BuildIds.new(a_store)
      b_builds = BuildIds.new(b_store)
      a_builds.register("v1")
      b_builds.register("v1")
      a_builds.promote("flow", "v1")
      b_builds.promote("flow", "v1")
      Client.new(a_store).register(flow("a"))
      Client.new(b_store).register(flow("b"))
      Client.new(a_store).start("flow", id: "pinned")
      Client.new(b_store).start("flow", id: "pinned")
      decide(a_store, "pinned")
      decide(b_store, "pinned")

      a_builds.backlog("v1").should eq(1)
      b_builds.backlog("v1").should eq(1)
      a_store.redis.llen(JoobQ::Keys.queue("a.wf_activities~v1")).should eq(1)
      a_store.redis.llen(JoobQ::Keys.queue("wf_activities~v1")).should eq(0)
      job_on(a_store, "a.wf_activities~v1", "pinned").build_set.should eq("v1")

      a_client = Client.new(a_store)
      a_client.terminate("pinned")
      a_builds.clear_default("flow")
      a_builds.retire("v1", force: true)
      a_store.redis.exists(JoobQ::Keys.queue("a.wf_activities~v1")).should eq(0)
      a_store.redis.llen(JoobQ::Keys.queue("b.wf_activities~v1")).should eq(1) # a's retire left b's queued job
      b_builds.set_of("v1").should eq("v1")
      b_builds.resolve("flow").not_nil!.set.should eq("v1")
    end

    it "does not change b's default when a promotes a build" do
      a_builds = BuildIds.new(store_of("a"))
      b_builds = BuildIds.new(store_of("b"))
      a_builds.register("v1")
      a_builds.promote("flow", "v1")
      b_builds.resolve("flow").should be_nil
      a_builds.resolve("flow").not_nil!.set.should eq("v1")
    end

    it "keeps a scheduler leader per namespace, both leading while a worker runs" do
      a = Worker.new(store_of("a"), activity_workers: 1, orchestrators: 1)
      b = Worker.new(store_of("b"), activity_workers: 1, orchestrators: 1)
      begin
        a.start
        b.start
        eventually { Scheduler.leader_status(a.client.store)[:alive] && Scheduler.leader_status(b.client.store)[:alive] }.should be_true
        Wf.store.redis.exists(Wf.store.key("sched", "leader")).should eq(0)
      ensure
        a.stop
        b.stop
      end
    end
  end

  describe "the reconciler of a namespace" do
    it "redispatches a lost activity onto its own queue only" do
      a_store = store_of("a")
      b_store = store_of("b")
      Client.new(a_store).register(flow("a"))
      Client.new(a_store).start("flow", id: "lost")
      decide(a_store, "lost")
      a_store.redis.del(JoobQ::Keys.queue("a.wf_activities")) # the job vanishes
      definitions = DefinitionCache.new(a_store)
      definitions.register(flow("a"))
      a_store.redis.zrange(a_store.key("deadlines"), 0, -1).should_not be_empty
      a_store.redis.zadd(a_store.key("deadlines"), 1, a_store.redis.zrange(a_store.key("deadlines"), 0, -1).first.to_s)

      Reconciler.new(a_store, definitions).tick

      a_store.redis.llen(JoobQ::Keys.queue("a.wf_activities")).should eq(1)
      a_store.redis.llen(JoobQ::Keys.queue("wf_activities")).should eq(0)
      b_store.redis.llen(JoobQ::Keys.queue("b.wf_activities")).should eq(0)
    end
  end
end
