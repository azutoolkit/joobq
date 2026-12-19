require "./engine_support"

include JoobQPro::Workflows

private LIMIT = 1024
private HALF  = "y" * 700

# Each output fits in a StepCompleted; the child's WorkflowCompleted (closing, exempt) holds both.
class HalfActivity
  def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
    HALF
  end
end

JoobQPro::Workflows.register_activity(HalfActivity)

private def with_size_cap(*definitions : Definition, &)
  store = Store.new(max_event_bytes: LIMIT)
  worker = Worker.new(store, scheduler: true)
  definitions.each { |d| worker.register(d) }
  worker.start
  yield worker.client, store
ensure
  worker.try(&.stop)
end

describe "max_event_bytes on a child's outcome" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "fails the parent's child step with EventTooLarge when the child's output is over the limit" do
    child = Definition.new("big-kid", [Step.activity("a", "HalfActivity"), Step.activity("b", "HalfActivity")]).validate!
    parent = Definition.new("parent", [Step.child("kid", "big-kid")]).validate!

    with_size_cap(child, parent) do |client, store|
      id = client.start("parent")
      expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }

      client.describe("#{id}/kid/1").status.should eq(WorkflowStatus::Completed)
      step = client.describe(id).step("kid")
      step.status.should eq(StepStatus::Failed)
      step.error.not_nil!["type"].as_s.should eq("JoobQPro::Workflows::EventTooLarge")
      eventually { store.redis.zscore(store.key("ready"), "#{id}/kid/1").nil? }.should be_true
    end
  end
end
