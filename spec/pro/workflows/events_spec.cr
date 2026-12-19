require "./engine_support"

include JoobQPro::Workflows

# Reads what the engine announced on the JoobQ event stream after `marker`: {type, data}, oldest first.
private def announced(redis, marker : String) : Array({String, JSON::Any})
  redis.command(["XRANGE", JoobQ::RedisEventSink::STREAM, "(#{marker}", "+"]).as(Array).map do |row|
    fields = row.as(Array)[1].as(Array).map(&.to_s).each_slice(2).to_h
    {fields["type"], JSON.parse(fields["data"])}
  end
end

private def mark(redis) : String
  redis.command(["XADD", JoobQ::RedisEventSink::STREAM, "*", "type", "spec.marker", "data", "{}"]).to_s
end

private def positions(entries, id : String) : Array({Int64, String})
  entries.select { |(type, data)| type == "history.appended" && data["workflow_id"].as_s == id }
    .map { |(_, data)| {data["event"]["seq"].as_i64, data["event"]["type"].as_s} }
end

describe "workflow events for live observers" do
  store = Wf.store
  marker = ""

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
    marker = mark(store.redis)
  end

  definition = -> { Wf.define(Step.new("only", StepKind::Activity, activity: "AddActivity", input: JSON.parse(%({"a":1,"b":2})))) }

  it "announces every appended event with its position, and the new status when it changes" do
    store.start(definition.call, "ev1", JSON::Any.new(nil))
    state, seq = store.load("ev1").not_nil!
    store.commit("ev1", state, seq, Store::Change.new([HistoryEvent.build(EventType::WorkflowTerminated, reason: "spec")]))

    entries = announced(store.redis, marker)
    positions(entries, "ev1").should eq([{1, "workflow_started"}, {2, "workflow_terminated"}])
    entries.select { |(type, _)| type == "workflow.updated" }.map { |(_, data)| {data["status"].as_s, data["seq"].as_i} }
      .should eq([{"running", 1}, {"terminated", 2}])
  end

  it "announces a status only when an append changes it" do
    store.start(definition.call, "ev4", JSON::Any.new(nil))
    state, seq = store.load("ev4").not_nil!
    store.commit("ev4", state, seq, Store::Change.new([HistoryEvent.build(EventType::SignalReceived, name: "x", payload: 1)]))

    entries = announced(store.redis, marker)
    positions(entries, "ev4").size.should eq(2)
    entries.select { |(type, _)| type == "workflow.updated" }.map { |(_, data)| data["status"].as_s }.should eq(["running"]) # the start, not the signal
  end

  it "numbers blind appends (signals) correctly and does not announce a status change for them" do
    store.start(definition.call, "ev2", JSON::Any.new(nil))
    Client.new(store).signal("ev2", "go", {ok: true})

    entries = announced(store.redis, marker)
    positions(entries, "ev2").should eq([{1, "workflow_started"}, {2, "signal_received"}])
    entries.count { |(type, _)| type == "workflow.updated" }.should eq(1) # only the start
  end

  it "announces nothing for a write that lost the race" do
    store.start(definition.call, "ev3", JSON::Any.new(nil))
    state, seq = store.load("ev3").not_nil!
    change = Store::Change.new([HistoryEvent.build(EventType::SignalReceived, name: "x", payload: 1)])
    store.commit("ev3", state, seq, change)

    store.commit("ev3", state, seq, change).code.should eq(Store::Code::SeqConflict) # stale position

    positions(announced(store.redis, marker), "ev3").size.should eq(2) # the start and the first signal
  end

  it "announces in history order however many writers append at once" do
    store.start(definition.call, "ev5", JSON::Any.new(nil))
    client = Client.new(store)
    done = Channel(Nil).new
    8.times do |writer|
      spawn do
        10.times { |i| client.signal("ev5", "s#{writer}", i) }
        done.send(nil)
      end
    end
    8.times { done.receive }

    announced_seqs = positions(announced(store.redis, marker), "ev5").map(&.first)
    announced_seqs.should eq((1_i64..81_i64).to_a)
    announced_seqs.should eq(store.events("ev5", 0, 200).map(&.seq))
  end

  it "publishes the same entries on the live channel, under the stream's ids" do
    live = Channel(JSON::Any).new(16)
    subscribed = Channel(Nil).new
    spawn do
      Redis.new(host: ENV["REDIS_HOST"]? || "localhost", port: (ENV["REDIS_PORT"]? || "6379").to_i).subscribe(JoobQ::RedisEventSink::LIVE) do |on|
        on.subscribe { |_, _| subscribed.send(nil) }
        on.message { |_, message| live.send(JSON.parse(message)) }
      end
    end
    subscribed.receive

    store.start(definition.call, "ev6", JSON::Any.new(nil))

    event = select
    when message = live.receive then message
    when timeout(5.seconds) then raise "nothing was published on the live channel"
    end
    event.as_h.keys.should eq(%w[v id ts type data])
    event["v"].as_i.should eq(1)
    event["ts"].as_i64.should be > 0
    event["type"].as_s.should eq("history.appended")
    event["data"]["event"]["type"].as_s.should eq("workflow_started")
    stream_ids = store.redis.command(["XRANGE", JoobQ::RedisEventSink::STREAM, "(#{marker}", "+"]).as(Array).map { |row| row.as(Array)[0].to_s }
    stream_ids.should contain(event["id"].as_s)
  end

  it "announces nothing for appends the script rejects" do
    store.start(definition.call, "ev8", JSON::Any.new(nil))
    state, seq = store.load("ev8").not_nil!
    store.commit("ev8", state, seq, Store::Change.new([HistoryEvent.build(EventType::WorkflowTerminated)]))
    before = announced(store.redis, marker).size
    event = HistoryEvent.build(EventType::SignalReceived, name: "x")

    store.start(definition.call, "ev8", JSON::Any.new(nil)).should be_false    # exists
    store.append_blind("ev8", [event]).code.should eq(Store::Code::Closed)     # closed
    store.append_blind("nobody", [event]).code.should eq(Store::Code::Missing) # missing
    announced(store.redis, marker).size.should eq(before)
  end

  it "does not let a broken event stream fail or half-apply an append" do
    stream = JoobQ::RedisEventSink::STREAM
    kept = store.redis.exists(stream) == 1
    store.redis.rename(stream, "#{stream}:spec-kept") if kept
    store.redis.set(stream, "not a stream")
    begin
      store.start(definition.call, "ev9", JSON::Any.new(nil)).should be_true
      store.redis.zscore(store.key("ready"), "ev9").should_not be_nil # the rest of the append still ran
      store.events("ev9").size.should eq(1)
    ensure
      store.redis.del(stream)
      store.redis.rename("#{stream}:spec-kept", stream) if kept
    end
  end

  it "writes a workflow id with a slash the way the event encoder does" do
    store.start(definition.call, "parent/step/1", JSON::Any.new(nil))

    data = announced(store.redis, marker).first[1]
    data["workflow_id"].as_s.should eq("parent/step/1")
    store.redis.command(["XRANGE", JoobQ::RedisEventSink::STREAM, "(#{marker}", "+"]).to_s.should_not contain("\\/")
  end

  describe "an event that is too big to announce whole" do
    flow = -> { Wf.define(Step.new("only", StepKind::Activity, activity: "AddActivity", input: JSON.parse(%({"a":1,"b":2})))) }
    huge = "y" * 40_000

    it "is announced trimmed, while the stored history keeps everything" do
      store.start(flow.call, "ev10", JSON::Any.new(nil))
      state, seq = store.load("ev10").not_nil!
      store.commit("ev10", state, seq, Store::Change.new([
        HistoryEvent.build(EventType::StepCompleted, step_id: "only", attempt: 1, output: {blob: huge}),
      ]))

      announced_event = announced(store.redis, marker).map(&.last).find { |data| data["event"]?.try(&.["type"]?).try(&.as_s?) == "step_completed" }.not_nil!["event"]
      announced_event["seq"].as_i.should eq(2)
      announced_event["step_id"].as_s.should eq("only")
      announced_event["data"]["output"]["$truncated"].as_i.should be > 40_000
      announced_event["data"]["truncated"].as_a.map(&.as_s).should eq(["output"])

      store.events("ev10").last.data["output"]["blob"].as_s.should eq(huge)
    end

    it "is announced trimmed whatever made it big, so a caller cannot flood the stream with a long reason" do
      store.start(flow.call, "ev15", JSON::Any.new(nil))
      Client.new(store).terminate("ev15", "r" * 60_000)

      terminated = announced(store.redis, marker).map(&.last).select { |data| data["workflow_id"]?.try(&.as_s?) == "ev15" }.last["event"]
      terminated["data"]["reason"].as_s.size.should be < 2000
      terminated.to_json.bytesize.should be < 4000
      store.events("ev15").last.data["reason"].as_s.size.should eq(60_000)
    end

    it "does not break an append whose command carries no announced list" do
      store.start(flow.call, "ev16", JSON::Any.new(nil))
      script = Store::APPEND
      command = {id: "ev16", expected_seq: -1, now: Time.utc.to_unix_ms, status_index: store.key("idx", "status") + ":", events: [HistoryEvent.build(EventType::SignalReceived, name: "x").to_json], announce: true,
                 dispatch: [] of String, timers: [] of String, deadlines: [] of String, drop_deadlines: [] of String,
                 stream: JoobQ::RedisEventSink::STREAM, live: JoobQ::RedisEventSink::LIVE, stream_max: 1000}.to_json
      keys = [store.key("hist", "ev16"), store.key("meta", "ev16"), store.key("ready"), store.key("timers"), store.key("deadlines"), store.key("idx", "all")]

      reply = store.redis.eval(script, keys, [command]).as(Array)

      reply[0].to_s.should eq("ok")
      positions(announced(store.redis, marker), "ev16").last.should eq({2_i64, "signal_received"})
    end

    it "keeps small events byte for byte" do
      store.start(flow.call, "ev11", JSON::Any.new(nil))

      sent = announced(store.redis, marker).first[1]["event"].to_json
      stored = store.events("ev11").first.to_json

      sent.should eq(stored)
    end

    it "gives a blind append (a signal) its right position and a trimmed payload" do
      store.start(flow.call, "ev12", JSON::Any.new(nil))
      Client.new(store).signal("ev12", "go", {blob: huge})

      signal = announced(store.redis, marker).map(&.last).select { |data| data["workflow_id"]?.try(&.as_s?) == "ev12" }.last["event"]
      signal["seq"].as_i.should eq(2)
      signal["data"]["name"].as_s.should eq("go")
      signal["data"]["payload"]["$truncated"].as_i.should be > 40_000
      store.events("ev12").last.data["payload"]["blob"].as_s.size.should eq(40_000)
    end

    it "is announced whole when the limit allows it, and trimmed more eagerly when it is small" do
      generous = Store.new(store.redis, announce_limit: 1_000_000)
      generous.start(flow.call, "ev13", JSON::Any.new(nil), now: Time.utc.to_unix_ms)
      state, seq = generous.load("ev13").not_nil!
      generous.commit("ev13", state, seq, Store::Change.new([HistoryEvent.build(EventType::StepCompleted, step_id: "only", attempt: 1, output: {blob: huge})]))
      whole = announced(store.redis, marker).map(&.last).find { |data| data["workflow_id"]?.try(&.as_s?) == "ev13" && data["event"]["type"].as_s == "step_completed" }.not_nil!
      whole["event"]["data"]["output"]["blob"].as_s.should eq(huge)

      tight = Store.new(store.redis, announce_limit: 10)
      tight.start(flow.call, "ev14", JSON::Any.new(nil))
      announced(store.redis, marker).map(&.last).select { |data| data["workflow_id"]?.try(&.as_s?) == "ev14" }.first["event"]["data"]["name"].as_s.should eq("flow")
    end
  end

  it "announces nothing when the store is told not to" do
    quiet = Store.new(store.redis, announce: false)
    quiet.start(definition.call, "ev7", JSON::Any.new(nil))
    Client.new(quiet).signal("ev7", "go")

    announced(store.redis, marker).should be_empty
  end
end

describe "workflow worker" do
  it "advertises its activity queue while it runs, so operators can see and resize it" do
    pending!("Redis not reachable") unless Wf.redis_up?
    JoobQ.queues.delete(QUEUE)

    idle = Wf.define(Step.new("only", StepKind::Activity, activity: "AddActivity", input: JSON.parse(%({"a":1,"b":2}))))
    Wf.with_engine(idle, activity_workers: 2) do |worker, _|
      JoobQ.queues[QUEUE]?.should be(worker.queue)
      worker.queue.apply_concurrency(3)
      JoobQ.queues[QUEUE].total_workers.should eq(3)
    end

    JoobQ.queues[QUEUE]?.should be_nil # a stopped worker is no longer advertised
  end

  it "does not advertise a queue it was never asked to run" do
    pending!("Redis not reachable") unless Wf.redis_up?
    JoobQ.queues.delete(QUEUE)

    Worker.new(Wf.store)

    JoobQ.queues[QUEUE]?.should be_nil
  end
end
