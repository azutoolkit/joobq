require "./engine_support"

include JoobQPro::Workflows

private LIMIT = 1024
private BIG   = "x" * 4000

# A store capped at `bytes` per event.
private def with_size_cap(*definitions : Definition, bytes : Int32? = LIMIT, &)
  store = Store.new(max_event_bytes: bytes)
  worker = Worker.new(store, scheduler: true)
  definitions.each { |d| worker.register(d) }
  worker.start
  yield worker.client, store
ensure
  worker.try(&.stop)
end

# `{bytes, limit}` of the EventTooLarge that `block` raises.
private def refused(&) : {Int32, Int32}
  begin
    yield
  rescue ex : EventTooLarge
    return {ex.bytes.to_i, ex.limit.to_i}
  end
  raise "the oversized event was not refused"
end

private def holder : Definition
  Definition.new("hold", [Step.signal("wait", "never")]).validate!
end

private def size_of(client : Client, id : String) : Int32
  client.history(id, 0_i64, 1000).size
end

describe "max_event_bytes" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "refuses a signal over the limit with EventTooLarge, leaving the run intact" do
    with_size_cap(holder) do |client, _|
      id = client.start("hold")
      before = size_of(client, id)

      bytes, limit = refused { client.signal(id, "other", {text: BIG}) }
      bytes.should be > LIMIT
      limit.should eq(LIMIT)
      size_of(client, id).should eq(before)
      client.describe(id).status.should eq(WorkflowStatus::Running)
      client.signal(id, "other", {n: 1}).should be_true
      size_of(client, id).should eq(before + 1)
    end
  end

  it "never refuses a closing event, and lifts the limit with nil" do
    with_size_cap(holder) do |client, _|
      id = client.start("hold")
      client.terminate(id, BIG).should be_true
      client.describe(id).status.should eq(WorkflowStatus::Terminated)
    end

    with_size_cap(holder, bytes: nil) do |client, _|
      id = client.start("hold")
      client.signal(id, "other", {text: BIG}).should be_true
    end
  end

  it "defaults to 2 MiB" do
    Store.new.max_event_bytes.should eq(2 * 1024 * 1024)
  end

  it "accepts nil or at least 1024 bytes" do
    Store.new(max_event_bytes: 1024).max_event_bytes.should eq(1024)
    Store.new(max_event_bytes: nil).max_event_bytes.should be_nil
    expect_raises(ArgumentError) { Store.new(max_event_bytes: 1023) }
  end

  it "refuses a start whose input is over the limit, writing nothing" do
    with_size_cap(holder) do |client, store|
      refused { client.start("hold", {text: BIG}, id: "too-big") }[1].should eq(LIMIT)
      store.exists?("too-big").should be_false
    end
  end
end
