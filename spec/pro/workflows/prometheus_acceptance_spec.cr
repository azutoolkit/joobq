require "./engine_support"

include JoobQPro::Workflows

private def sample(text : String, name : String) : Float64
  line = text.lines.find(&.starts_with?(name + " ")) || raise "missing #{name}"
  line.split(' ').last.to_f
end

FAMILIES = %w(joobq_pro_workflow_decision_seconds joobq_pro_schedule_to_start_seconds joobq_pro_queue_backlog
  joobq_pro_workflow_conflicts_total joobq_pro_activity_retries_total)

describe "Prometheus backlog and acceptance (real Redis)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "renders the backlog of each queue, with label values escaped" do
    3.times { |i| Wf.store.redis.rpush(JoobQ::Keys.queue(QUEUE), "job-#{i}") }
    odd = %(we"ird\\q\nx)

    text = JoobQPro::Prometheus.render(queues: ["wf_activities", "empty_q", odd])

    text.should contain("# TYPE joobq_pro_queue_backlog gauge\n")
    text.should contain(%(joobq_pro_queue_backlog{queue="wf_activities"} 3\n))
    text.should contain(%(joobq_pro_queue_backlog{queue="empty_q"} 0\n))
    text.should contain(%(joobq_pro_queue_backlog{queue="we\\"ird\\\\q\\nx"} 0\n))
  end

  it "leaves the backlog out, and keeps the rest, when Redis does not answer" do
    unreachable = JoobQ::RedisStore.new(host: "127.0.0.1", port: 1, pool_size: 1, connect_timeout: 1.second)
    saved = JoobQ.config.store
    JoobQ.config.store = unreachable
    text = begin
      JoobQPro::Prometheus.render(queues: ["wf_activities"])
    ensure
      JoobQ.config.store = saved
    end

    families = text.lines.select(&.starts_with?("# TYPE ")).map(&.split(' ')[2])
    families.sort!.should eq((FAMILIES - ["joobq_pro_queue_backlog"]).sort)
    text.should_not contain("joobq_pro_queue_backlog")
  end

  it "exposes the five metrics after a workflow with a retried activity, labelled only by le and queue" do
    retry = RetryPolicy.new(max_attempts: 3, initial_ms: 50, backoff: 1.0)
    flaky = Step.new("flaky", StepKind::Activity, activity: "FlakyActivity",
      input: JSON.parse(%({"succeed_on":2})), retry: retry)
    before = JoobQPro::Prometheus.render

    Wf.with_engine(Wf.define(flaky)) do |_, client|
      client.result(client.start("flow", {secret: "user-input-42"}), 10.seconds)
    end
    text = JoobQPro::Prometheus.render

    text.lines.select(&.starts_with?("# TYPE ")).map(&.split(' ')[2]).sort!.should eq(FAMILIES.sort)
    {"joobq_pro_workflow_decision_seconds_count", "joobq_pro_schedule_to_start_seconds_count",
     "joobq_pro_activity_retries_total"}.each do |name|
      (sample(text, name) - sample(before, name)).should be > 0
    end
    text.scan(/[{,](\w+)="/).map(&.[1]).to_set.subset_of?(Set{"le", "queue"}).should be_true
    text.should_not contain("user-input-42")
  end
end
