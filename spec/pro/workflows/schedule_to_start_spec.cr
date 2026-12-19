require "./engine_support"

include JoobQPro::Workflows

private def bucket(le : String) : Float64
  name = %(joobq_pro_schedule_to_start_seconds_bucket{le="#{le}"} )
  line = JoobQPro::Prometheus.render.lines.find(&.starts_with?(name)) || raise "missing #{le}"
  line.split(' ').last.to_f
end

# A run with step "only" scheduled `ago` ms ago (no engine running, so nothing consumes it) and its job.
private def scheduled(ago : Int64, id : String = "sts-1") : {Store, ActivityJob}
  store = Wf.store
  store.start(Wf.define(Wf.work("only")), id, JSON::Any.new(nil))
  state, seq = store.load(id).not_nil!
  event = HistoryEvent.build(EventType::StepScheduled, step_id: "only", attempt: 1, kind: "activity",
    activity: "DoActivity", input: {name: "only"}, ts: Time.utc.to_unix_ms - ago)
  store.commit(id, state, seq, Store::Change.new([event], wake: false)).code.should eq(Store::Code::Ok)
  {store, ActivityJob.new(id, "only", 1, "activity", "DoActivity", %({"name":"only"}))}
end

describe "schedule-to-start latency (real Redis)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "keeps the scheduling event's ts, and nil for a snapshot without it" do
    store, _ = scheduled(1500_i64)
    event_ts = store.events("sts-1").find!(&.type.step_scheduled?).ts
    store.load("sts-1").not_nil![0].step("only").scheduled_at.should eq(event_ts)
    StepState.from_json("{}").scheduled_at.should be_nil
  end

  it "observes the wait of a step scheduled 1500 ms ago once, in le=2.5 and not in le=1.0" do
    store, job = scheduled(1500_i64)
    {"1.0", "2.5", "+Inf"}.map { |le| bucket(le) }.tap do |before|
      ActivityRunner.begin_step(store, job).should be_true
      after = {"1.0", "2.5", "+Inf"}.map { |le| bucket(le) }
      after.zip(before).map { |a, b| a - b }.should eq([0.0, 1.0, 1.0])
    end
  end

  it "observes nothing for a stale or duplicate begin" do
    store, job = scheduled(1500_i64)
    ActivityRunner.begin_step(store, job).should be_true
    before = bucket("+Inf")

    ActivityRunner.begin_step(store, job).should be_false # already started
    store.start(Wf.define(Wf.work("only")), "sts-2", JSON::Any.new(nil))
    ActivityRunner.begin_step(store, ActivityJob.new("sts-2", "only", 1, "activity", "DoActivity", "{}")).should be_false # never scheduled
    (bucket("+Inf") - before).should eq 0
  end

  it "observes a scheduled time in the future (clock skew) as zero" do
    store, job = scheduled(-60_000_i64)
    before = bucket("0.01")
    ActivityRunner.begin_step(store, job).should be_true
    (bucket("0.01") - before).should eq 1
  end
end
