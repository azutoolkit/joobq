require "./engine_support"

include JoobQPro::Workflows

private def activity_for(store : Store, id : String) : ActivityJob
  raw = store.redis.lrange(JoobQ::Keys.queue(QUEUE), 0, -1).map(&.as(String)).find do |payload|
    ActivityJob.from_json(payload).workflow_id == id
  end
  raise "expected workflow #{id} to dispatch its activity" unless raw
  store.redis.lrem(JoobQ::Keys.queue(QUEUE), 1, raw).should eq(1)
  ActivityJob.from_json(raw)
end

describe "workflow execution store isolation" do
  it "keeps activity execution on its worker's history after another worker is constructed" do
    port = ENV["JOOBQ_SPEC_SECOND_REDIS_PORT"]?.try(&.to_i) || raise "second Redis required"
    first_transport = JoobQ::RedisStore.instance
    second_transport = JoobQ::RedisStore.new(host: ENV.fetch("REDIS_HOST"), port: port)
    first = Store.new(first_transport.redis)
    second = Store.new(second_transport.redis)
    definition = Wf.define(Wf.work("only"))
    id = "isolation-#{UUID.random}"
    first_worker = Worker.new(first, scheduler: false, transport: first_transport)
    second_worker = Worker.new(second, scheduler: false, transport: second_transport)
    [first, second].each do |store|
      store.start(definition, id, JSON::Any.new(nil))
      definitions = DefinitionCache.new(store)
      definitions.register(definition)
      Orchestrator.new(store, definitions).process(id)
    end
    # Shared transport queues may contain unrelated work from another producer.
    unrelated = ActivityJob.new("unrelated-#{UUID.random}", "only", 1, "activity", "DoActivity", %({"name":"only"}))
    [first, second].each { |store| store.redis.lpush(JoobQ::Keys.queue(QUEUE), unrelated.to_json) }
    first_job = activity_for(first, id)
    first_job.workflow_id.should eq(id)
    first_worker.queue.perform(first_job)
    first.load(id).not_nil![0].step("only").status.should eq(StepStatus::Completed)
    second.load(id).not_nil![0].step("only").status.should eq(StepStatus::Scheduled)
    second_worker.queue.perform(activity_for(second, id))
    second.load(id).not_nil![0].step("only").status.should eq(StepStatus::Completed)
    [first, second].each do |store|
      store.redis.lrange(JoobQ::Keys.queue(QUEUE), 0, -1).should contain(unrelated.to_json)
    end
  ensure
    if transport = second_transport
      keys = transport.redis.keys("#{Store::PREFIX}*").map(&.as(String))
      keys << QUEUE
      keys.each_slice(100) { |batch| transport.redis.command(["DEL"] + batch) }
    end
    second_transport.try(&.close)
    Wf.clean if Wf.redis_up?
  end

  it "rejects mismatched history and transport before starting a worker" do
    independent = JoobQ::RedisStore.new
    expect_raises(ArgumentError, /history and activity transport/) { Worker.new(Store.new(independent.redis)) }
  ensure
    independent.try(&.close)
  end
end
