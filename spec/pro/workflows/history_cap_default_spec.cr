require "./engine_support"

include JoobQPro::Workflows

describe "history cap with the default limits" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "lets a workflow of a few steps complete normally" do
    flow = Wf.define(Wf.work("a"), Wf.work("b", ["a"]), Wf.work("c", ["b"]))

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow")
      client.result(id, 10.seconds).to_json.should eq(%({"a":"a","b":"b","c":"c"}))
      client.describe(id).status.should eq(WorkflowStatus::Completed)
      client.history(id).last.type.should_not eq(EventType::WorkflowFailed)
    end
  end
end
