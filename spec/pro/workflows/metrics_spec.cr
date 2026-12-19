require "./engine_support"

include JoobQPro::Workflows

private def metric(name : String) : Float64
  line = JoobQPro::Prometheus.render.lines.find { |l| l.starts_with?(name + " ") } || raise "missing #{name}"
  line.split(' ').last.to_f
end

private def decisions : Float64
  metric(%(joobq_pro_workflow_decision_seconds_bucket{le="+Inf"}))
end

describe "workflow metrics (real Redis)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  describe "conflicts" do
    it "counts a refused optimistic append once, and nothing for ok or blind appends" do
      store = Wf.store
      definition = Wf.define(Wf.work("only"))
      store.start(definition, "metrics-1", JSON::Any.new(nil))
      state, seq = store.load("metrics-1").not_nil!
      change = Store::Change.new([HistoryEvent.build(EventType::SignalReceived, name: "x")], wake: false)
      counter = JoobQPro::Prometheus::WORKFLOW_CONFLICTS

      before = counter.value
      store.commit("metrics-1", state, seq, change).code.should eq(Store::Code::Ok)
      store.append_blind("metrics-1", [HistoryEvent.build(EventType::SignalReceived, name: "y")]).code.should eq(Store::Code::Ok)
      (counter.value - before).should eq 0

      store.commit("metrics-1", state, seq, change).code.should eq(Store::Code::SeqConflict)
      (counter.value - before).should eq 1
    end
  end

  describe "orchestrator" do
    it "observes each decision pass of a finished workflow" do
      before_count = decisions
      before_sum = metric("joobq_pro_workflow_decision_seconds_sum")

      Wf.with_engine(Wf.define(Wf.work("only"))) do |_, client|
        client.result(client.start("flow"), 10.seconds)
      end

      (decisions - before_count).should be >= 1
      (metric("joobq_pro_workflow_decision_seconds_sum") - before_sum).should be > 0
    end

    it "observes only passes that commit a decision" do
      store = Wf.store
      definition = Wf.define(Wf.work("only"))
      definitions = DefinitionCache.new(store)
      definitions.register(definition)
      store.start(definition, "metrics-quiet", JSON::Any.new(nil))
      orchestrator = Orchestrator.new(store, definitions)

      before = decisions
      orchestrator.process("metrics-quiet") # schedules the activity, then finds nothing left to decide
      (decisions - before).should eq 1

      store.wake("metrics-quiet")
      orchestrator.process("metrics-quiet") # nothing to decide while the activity is pending
      (decisions - before).should eq 1
    end

    it "counts the retries it commits" do
      policy = RetryPolicy.new(max_attempts: 3, initial_ms: 50, backoff: 1.0)
      flaky = Step.new("flaky", StepKind::Activity, activity: "FlakyActivity",
        input: JSON.parse(%({"succeed_on":3})), retry: policy)
      retries = JoobQPro::Prometheus::ACTIVITY_RETRIES
      before = retries.value

      Wf.with_engine(Wf.define(flaky)) do |_, client|
        client.result(client.start("flow"), 10.seconds)["flaky"].as_s.should eq("ok on 3")
      end

      (retries.value - before).should eq 2
    end

    # Not specced: "a pass that ends in seq_conflict adds no retries". A conflict needs a second writer between the
    # pass's load and commit, which the real orchestrator exposes no seam for; the implementation counts only in
    # the `.ok?` branch of the case, so review covers it.
  end
end
