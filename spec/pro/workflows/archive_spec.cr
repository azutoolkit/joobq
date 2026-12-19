require "./engine_support"
require "file_utils"

include JoobQPro::Workflows

# An archive that lives in memory and can be told to fail, to look at the world while it is written, ...
class SpecArchive < Archive
  getter runs = {} of String => ArchivedRun
  getter order = [] of String
  property fail_for = Set(String).new
  property fail_all = false
  property too_large = Set(String).new
  property during : Proc(String, Nil)?

  def persist(run : ArchivedRun, json : String) : Nil
    during.try(&.call(run.run_id))
    raise ArchiveTooLarge.new("too big: #{run.run_id}") if too_large.includes?(run.run_id)
    raise IO::Error.new("disk full") if fail_all || fail_for.includes?(run.run_id)
    runs[run.run_id] = ArchivedRun.from_json(json)
    order << run.run_id
  end

  def read(run_id : String) : ArchivedRun?
    runs[run_id]?
  end

  def list(offset : Int32 = 0, limit : Int32 = 50) : Array(ArchiveEntry)
    runs.values.map { |run| ArchiveEntry.new(run.run_id, run.archived_at, 0_i64) }[offset, limit]? || [] of ArchiveEntry
  end

  def delete(run_id : String) : Bool
    !runs.delete(run_id).nil?
  end
end

private def closed_run(client : Client, id : String) : String
  client.start("arch", {n: 1}, id: id)
  client.terminate(id).should be_true
  id
end

private def archive_file(dir : String, id : String) : String
  name = Digest::SHA256.hexdigest(id)
  File.join(dir, name[0, 2], name + ".json.gz")
end

private def archive_dir : String
  Wf.archive_dir
end

private def sample_events(count : Int32 = 3) : {State, Array(HistoryEvent)}
  events = [HistoryEvent.build(EventType::WorkflowStarted, workflow_id: "r-1", name: "flow", def_hash: "h", input: {card: "4111", note: "hello"}).with_seq(1_i64)]
  (count - 2).times { |i| events << HistoryEvent.build(EventType::SignalReceived, name: "s", payload: {password: "hunter2", n: i}).with_seq(events.size.to_i64 + 1) }
  events << HistoryEvent.build(EventType::WorkflowTerminated, reason: "done").with_seq(events.size.to_i64 + 1)
  {State.fold(events), events}
end

describe FileArchive do
  it "writes a gzip file atomically, reads it back, lists newest first and deletes" do
    dir = archive_dir
    begin
      archive = FileArchive.new(dir)
      state, events = sample_events(5)
      archive.exists?("r-1").should be_false
      archive.read("r-1").should be_nil

      written = archive.write("r-1", state, events, now: 1_000_i64)
      written.summary.events.should eq(5)
      File.file?(archive_file(dir, "r-1")).should be_true
      Dir.glob(File.join(dir, "*", ".*.tmp")).should be_empty
      File.open(archive_file(dir, "r-1"), &.read_byte).should eq(0x1f)                 # gzip magic
      (File.info(archive_file(dir, "r-1")).permissions.value & 0o777).should eq(0o600) # payloads: owner only
      (File.info(dir).permissions.value & 0o777).should eq(0o700)
      (File.info(File.dirname(archive_file(dir, "r-1"))).permissions.value & 0o777).should eq(0o700)

      run = archive.read("r-1").not_nil!
      run.events.map(&.seq).should eq([1, 2, 3, 4, 5])
      run.events.map(&.type).should eq(events.map(&.type))
      run.state.not_nil!.status.should eq(WorkflowStatus::Terminated)
      run.final_state.not_nil!.workflow_id.should eq("r-1")
      run.redacted.should be_false
      run.summary.name.should eq("flow")
      run.summary.status.should eq(WorkflowStatus::Terminated)

      archive.write("r-1", state, events, now: 2_000_i64) # idempotent
      archive.count.should eq(1)
      archive.write("r-2", state, events)
      archive.list.map(&.run_id).sort.should eq(["r-1", "r-2"])
      archive.list(0, 1).size.should eq(1)
      archive.list(5, 10).should be_empty
      archive.delete("r-1").should be_true
      archive.delete("r-1").should be_false
      archive.exists?("r-1").should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "takes any sane run id: child ids, long unicode ids, ids that differ only in case; refuses unusable ones" do
    dir = archive_dir
    begin
      archive = FileArchive.new(dir)
      state, events = sample_events
      long = "ünï-" + "é" * 200 + "/日本語/1"
      ids = ["parent/step/1", "../evil", long, "Case", "case", "CASE"]
      ids.each { |id| archive.write(id, state, events) }
      archive.count.should eq(ids.size)
      ids.each { |id| archive.read(id).not_nil!.run_id.should eq(id) }
      archive.list.map(&.run_id).sort.should eq(ids.sort)
      Dir.children(dir).all? { |name| name.size == 2 }.should be_true # nothing escaped or nested by id
      archive.delete("case").should be_true
      archive.exists?("Case").should be_true

      ["", "a\0b", "x" * 513].each do |bad|
        expect_raises(ArgumentError) { archive.write(bad, state, events) }
        expect_raises(ArgumentError) { archive.read(bad) }
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "refuses a state redactor without an event redactor, and a file stored under another id" do
    expect_raises(ArgumentError, /state_redactor needs an event_redactor/) { SpecArchive.new(state_redactor: Redaction.strip_state) }

    dir = archive_dir
    begin
      archive = FileArchive.new(dir)
      state, events = sample_events
      archive.write("a", state, events)
      FileUtils.mkdir_p(File.dirname(archive_file(dir, "b")))
      FileUtils.cp(archive_file(dir, "a"), archive_file(dir, "b"))
      expect_raises(ArchiveError, /another id/) { archive.read("b") }
      archive.list.map(&.run_id).sort.should eq(["?#{Digest::SHA256.hexdigest("b")}", "a"].sort) # a header that does not match its file name is not trusted
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "enforces its limits on writing and on reading" do
    dir = archive_dir
    begin
      state, events = sample_events(6)
      expect_raises(ArchiveTooLarge, /6 events \(limit 5\)/) { FileArchive.new(dir, max_events: 5).write("r-1", state, events) }
      expect_raises(ArchiveTooLarge, /bytes \(limit 200\)/) { FileArchive.new(dir, max_bytes: 200_i64).write("r-1", state, events) }
      File.exists?(archive_file(dir, "r-1")).should be_false

      big = FileArchive.new(dir)
      big.write("r-1", state, events)
      expect_raises(ArchiveTooLarge) { FileArchive.new(dir, max_bytes: 300_i64).read("r-1") } # a file over the cap is not expanded
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "reports a damaged file as an ArchiveError" do
    dir = archive_dir
    begin
      archive = FileArchive.new(dir)
      state, events = sample_events
      archive.write("r-1", state, events)
      File.write(archive_file(dir, "r-1"), "not gzip at all")
      expect_raises(ArchiveError, /cannot be read/) { archive.read("r-1") }
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps at most max_runs by dropping the oldest, and purges by age" do
    dir = archive_dir
    begin
      archive = FileArchive.new(dir, max_runs: 2)
      state, events = sample_events
      %w[old mid new].each_with_index do |id, i|
        archive.write(id, state, events, now: (Time.utc - (3 - i).hours).to_unix_ms) # the time stored in the file decides, not mtime
      end
      archive.count.should eq(3)
      archive.trim.should eq(1)
      archive.list.map(&.run_id).should eq(["new", "mid"]) # newest first; "old" went
      archive.purge(Time.utc - 90.minutes).should eq(1)    # "mid" is 2 hours old, "new" 1
      archive.list.map(&.run_id).should eq(["new"])

      shard = File.dirname(archive_file(dir, "new"))
      File.write(File.join(shard, ".dead.tmp"), "x")
      File.touch(File.join(shard, ".dead.tmp"), Time.utc - 3.hours)
      File.write(File.join(shard, ".live.tmp"), "x")
      archive.trim
      File.exists?(File.join(shard, ".dead.tmp")).should be_false # a crash's leftover
      File.exists?(File.join(shard, ".live.tmp")).should be_true  # maybe someone's write in progress
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "trims by itself as runs are written" do
    dir = archive_dir
    begin
      archive = FileArchive.new(dir, max_runs: 3)
      state, events = sample_events
      (FileArchive::TRIM_EVERY + 5).times { |i| archive.write("r-#{i}", state, events) }
      archive.count.should be <= 3 + FileArchive::TRIM_EVERY # trimmed on the 100th write...
      archive.count.should be < FileArchive::TRIM_EVERY + 5
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "archive redaction" do
  it "masks named keys at any depth and leaves the original events alone" do
    dir = archive_dir
    begin
      state, events = sample_events(4)
      archive = FileArchive.new(dir, event_redactor: Redaction.mask(%w[password CARD]))
      archive.write("r-1", state, events)
      text = archive.read("r-1").not_nil!.events.to_json
      text.should_not contain("hunter2")
      text.should_not contain("4111")
      text.should contain("[redacted]")
      text.should contain("hello")             # other values stay
      events.to_json.should contain("hunter2") # the source events are untouched
      run = archive.read("r-1").not_nil!
      run.redacted.should be_true
      run.state.should be_nil # a state repeats the payloads: not stored unless a state redactor is given
      run.final_state.should be_nil
      run.events.map(&.seq).should eq(events.map(&.seq))
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "strips payloads, and stores a redacted state when a state hook is given" do
    dir = archive_dir
    begin
      state, events = sample_events(4)
      hook = ->(copy : State) { copy.input = JSON::Any.new("[redacted]"); copy }
      archive = FileArchive.new(dir, event_redactor: Redaction.strip, state_redactor: hook)
      archive.write("r-1", state, events)
      run = archive.read("r-1").not_nil!
      run.events.all? { |event| event.data.raw.nil? }.should be_true
      run.events.map(&.type).should eq(events.map(&.type))
      run.state.not_nil!.input.as_s.should eq("[redacted]")
      state.input.to_json.should contain("4111") # the caller's state is not the hook's copy
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "applies only the data a hook returns: type, step, attempt, time and position are kept" do
    state, events = sample_events(4)
    hook = ->(event : HistoryEvent) { HistoryEvent.new(EventType::WorkflowFailed, JSON::Any.new("x"), "other", 9, 1_i64, 99_i64) }
    archive = SpecArchive.new(event_redactor: hook)
    archive.write("r-1", state, events)
    stored = archive.read("r-1").not_nil!.events
    stored.map(&.type).should eq(events.map(&.type))
    stored.map(&.seq).should eq(events.map(&.seq))
    stored.map(&.step_id).should eq(events.map(&.step_id))
    stored.all? { |event| event.data.as_s == "x" }.should be_true
  end
end

class HookStore < Store
  property after_load : Proc(String, Nil)?

  def load(id : String) : {State, Int64}?
    result = super
    after_load.try(&.call(id))
    result
  end
end

describe "redaction of states" do
  it "clears every field that can hold a payload" do
    marker = "SECRET"
    events = [
      HistoryEvent.build(EventType::WorkflowStarted, workflow_id: "w", name: "flow", def_hash: "h", input: {x: marker},
        search_attributes: {customer: marker}, schedule: {schedule_id: "sch", note: marker}),
      HistoryEvent.build(EventType::SignalReceived, name: "s", payload: marker),
      HistoryEvent.build(EventType::StepScheduled, step_id: "a", attempt: 1, kind: "activity", activity: "A", input: {x: marker}),
      HistoryEvent.build(EventType::StepStarted, step_id: "a", attempt: 1),
      HistoryEvent.build(EventType::StepCompleted, step_id: "a", attempt: 1, output: marker),
      HistoryEvent.build(EventType::StepScheduled, step_id: "b", attempt: 1, kind: "activity", activity: "B", input: marker),
      HistoryEvent.build(EventType::StepStarted, step_id: "b", attempt: 1),
      HistoryEvent.build(EventType::StepFailed, step_id: "b", attempt: 1, type: "boom", message: marker, retryable: false),
      HistoryEvent.build(EventType::StepScheduled, step_id: "compensate:a", attempt: 1, kind: "compensation", activity: "U", input: marker),
      HistoryEvent.build(EventType::StepScheduled, step_id: "update:n:u1", attempt: 1, kind: "activity", activity: "U", input: marker),
      HistoryEvent.build(EventType::UpdateAccepted, update_id: "u1", name: "n", input: marker),
      HistoryEvent.build(EventType::WorkflowContinuedAsNew, new_run_id: "w--r2", name: "flow", input: marker, signals: [] of String, run: 2, root_id: "w", updates: [] of String),
    ].map_with_index { |event, i| event.with_seq(i.to_i64 + 1) }
    state = State.fold(events)
    state.scopes["s"] = ScopeState.new.tap { |scope| scope.cancel_reason = marker }
    state.failure = JSON::Any.new(marker)
    state.output = JSON::Any.new(marker)
    state.to_json.should contain(marker)
    state.continuation.should_not be_nil

    copy = Redaction.strip_state.call(State.from_json(state.to_json))
    copy.to_json.should_not contain(marker)
    copy.workflow_id.should eq("w")
    copy.step("a").status.should eq(StepStatus::Completed) # identifiers and statuses stay
    copy.signals.should be_empty
    copy.search_attributes.should be_empty
    copy.continuation.should be_nil
    copy.updates.should be_empty
  end

  it "matches key names by substring when asked" do
    state, events = sample_events(4)
    hook = Redaction.mask(%w[pass], substring: true)
    masked = events.map { |event| hook.call(event) }.to_json
    masked.should_not contain("hunter2") # "password" contains "pass"
    masked.should contain("4111")        # exact matching would have missed it, substring matching leaves unrelated keys
    plain = events.map { |event| Redaction.mask(%w[pass]).call(event) }.to_json
    plain.should contain("hunter2")
  end
end

describe "history archival (real Redis)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  store = Wf.store
  flow = Definition.new("arch", [Step.signal("wait", "go")]).validate!
  cycle = Definition.new("arch_loop", [Step.signal("wait", "go")], continue_as_new: ContinuePolicy.new(max_runs: 3)).validate!

  it "archives a closed run before deleting it, and reads it back" do
    archive = SpecArchive.new
    client = Client.new(store, archive: archive)
    client.register(flow)
    closed_run(client, "a-1")
    seen_during_write = nil
    archive.during = ->(id : String) { seen_during_write = store.exists?(id); nil }

    client.retire("a-1").should be_true
    seen_during_write.should be_true # the run was still in Redis while it was written
    store.exists?("a-1").should be_false
    store.redis.keys("#{Store::PREFIX}*a-1*").should be_empty

    archived = client.archived("a-1").not_nil!
    archived.summary.status.should eq(WorkflowStatus::Terminated)
    archived.events.map(&.type).should eq([EventType::WorkflowStarted, EventType::WorkflowTerminated])
    archived.final_state.not_nil!.input.to_json.should eq(%({"n":1}))
    client.archived("nobody").should be_nil
    client.archived_runs.map(&.run_id).should eq(["a-1"])
  end

  it "leaves the run in place when the archive fails, and deletes it once the archive works" do
    archive = SpecArchive.new
    client = Client.new(store, archive: archive)
    client.register(flow)
    closed_run(client, "f-1")
    archive.fail_all = true

    expect_raises(ArchiveError, /could not archive f-1.*disk full/) { client.retire("f-1") }
    store.exists?("f-1").should be_true
    client.describe("f-1").status.should eq(WorkflowStatus::Terminated)
    client.history("f-1").size.should eq(2)
    store.count(WorkflowStatus::Terminated).should eq(1) # still indexed
    archive.runs.should be_empty

    archive.fail_all = false
    client.retire("f-1").should be_true
    store.exists?("f-1").should be_false
    archive.runs.keys.should eq(["f-1"])
  end

  it "keeps going past a run it cannot archive when pruning, and reports it" do
    archive = SpecArchive.new
    client = Client.new(store, archive: archive)
    client.register(flow)
    %w[p-1 p-2 p-3].each { |id| closed_run(client, id) } # closed in this order
    archive.fail_for << "p-1"

    client.prune(Time.utc + 1.minute).should eq(2)
    store.exists?("p-1").should be_true
    store.exists?("p-2").should be_false
    store.exists?("p-3").should be_false
    client.archive_failures.map(&.run_id).should eq(["p-1"])
    client.archive_failures.first.message.should contain("disk full")

    archive.fail_for.clear
    client.prune(Time.utc + 1.minute).should eq(1)
    store.exists?("p-1").should be_false
    archive.runs.keys.sort.should eq(["p-1", "p-2", "p-3"])
  end

  it "does not let runs it cannot archive starve the rest of a small prune" do
    archive = SpecArchive.new
    client = Client.new(store, archive: archive)
    client.register(flow)
    %w[s-1 s-2 s-3 s-4].each { |id| closed_run(client, id) }
    archive.fail_for.add("s-1")
    archive.fail_for.add("s-2")

    client.prune(Time.utc + 1.minute, 1).should eq(1) # the two oldest fail; the third goes
    store.exists?("s-3").should be_false
    store.exists?("s-1").should be_true
    store.exists?("s-2").should be_true
  end

  it "stops a chain at the run it cannot archive, oldest first" do
    archive = SpecArchive.new
    client = Client.new(store, archive: archive)
    Wf.with_engine(cycle, scheduler: false) do |_, engine|
      engine.archive = archive
      id = engine.start("arch_loop", id: "c")
      2.times do |i|
        engine.signal(engine.current_run(id), "go")
        eventually { Wf.store.exists?("c--r#{i + 2}") }.should be_true
      end
      eventually { engine.runs(id).size == 3 && engine.describe("c--r3").status.running? }.should be_true
      engine.signal("c--r3", "go")
      engine.result(id, 15.seconds)

      archive.fail_for << "c--r2"
      engine.retire_chain("c--r3").should eq(1) # c goes, c--r2 fails, c--r3 waits behind it
      store.exists?("c").should be_false
      store.exists?("c--r2").should be_true
      store.exists?("c--r3").should be_true
      engine.archive_failures.map(&.run_id).should eq(["c--r2"])
      archive.order.should eq(["c"])

      archive.fail_for.clear
      engine.retire_chain("c--r3").should eq(2)
      archive.order.should eq(["c", "c--r2", "c--r3"]) # oldest first
      archive.runs["c"].summary.status.should eq(WorkflowStatus::ContinuedAsNew)
      archive.runs["c--r3"].summary.status.should eq(WorkflowStatus::Completed)
    end
  end

  it "archives nothing for runs retention keeps" do
    archive = SpecArchive.new
    client = Client.new(store, archive: archive)
    client.register(flow)
    client.start("arch", id: "open-1")
    client.retire("open-1").should be_false # open
    client.retire("missing").should be_false
    archive.order.should be_empty

    closed_run(client, "k-1")
    client.retire("k-1", archive: false).should be_true # an explicit way out for a run the archive cannot take
    archive.order.should be_empty
  end

  it "does not archive a superseded run while its predecessor exists" do
    archive = SpecArchive.new
    client = Client.new(store, archive: archive)
    Wf.with_engine(cycle, scheduler: false) do |_, engine|
      engine.archive = archive
      id = engine.start("arch_loop", id: "g")
      engine.signal(id, "go")
      eventually { Wf.store.exists?("g--r2") && engine.describe("g--r2").status.running? }.should be_true
      engine.signal("g--r2", "go")
      eventually { Wf.store.exists?("g--r3") && engine.describe("g--r3").status.running? }.should be_true

      engine.retire("g--r2").should be_false # g still exists
      archive.order.should be_empty
      engine.retire("g").should be_true
      engine.retire("g--r2").should be_true
      archive.order.should eq(["g", "g--r2"])
      engine.describe("g--r3").status.running?.should be_true
    end
  end

  it "refuses a run over the archive's limits, and the explicit way out deletes it" do
    dir = archive_dir
    begin
      archive = FileArchive.new(dir, max_events: 1)
      client = Client.new(store, archive: archive)
      client.register(flow)
      closed_run(client, "big-1") # two events
      expect_raises(ArchiveTooLarge, /2 events \(limit 1\)/) { client.retire("big-1") }
      store.exists?("big-1").should be_true
      client.prune(Time.utc + 1.minute).should eq(0)
      client.archive_failures.map(&.run_id).should eq(["big-1"])
      client.retire("big-1", archive: false).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "replays a run from the archive once it is gone from Redis" do
    dir = archive_dir
    begin
      archive = FileArchive.new(dir)
      replayed = Definition.new("arch_run", [
        Step.activity("work", "DoActivity", input: JSON.parse(%({"name":"w"}))),
        Step.signal("wait", "go", ["work"]),
      ]).validate!
      Wf.with_engine(replayed, scheduler: false) do |_, engine|
        client = engine
        client.archive = archive
        id = client.start("arch_run", id: "rp-1")
        client.signal(id, "go")
        client.result(id, 15.seconds)
        client.replay(id).ok?.should be_true # live

        client.retire(id).should be_true
        store.exists?(id).should be_false
        expect_raises(WorkflowNotFound) { client.describe(id) }
        result = client.replay(id) # from the archive
        result.ok?.should be_true
        result.events.should eq(client.archived(id).not_nil!.events.size)
        result.status.should eq(WorkflowStatus::Completed)

        changed = Definition.new("arch_run", [Step.activity("work", "DoActivity", input: JSON.parse(%({"name":"other"}))), Step.signal("wait", "go", ["work"])]).validate!
        client.replay(id, changed).ok?.should be_false # an archived history is checked against new code like a live one
        expect_raises(WorkflowNotFound) { client.replay("nobody") }
        expect_raises(HistoryTooLarge) { client.replay(id, max_events: 2_i64) }
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "does not replay a redacted archive, and says so" do
    archive = SpecArchive.new(event_redactor: Redaction.strip)
    client = Client.new(store, archive: archive)
    client.register(flow)
    closed_run(client, "x-1")
    client.retire("x-1").should be_true
    client.archived("x-1").not_nil!.redacted.should be_true
    expect_raises(ArchiveRedacted) { client.replay("x-1") }
  end

  it "needs an archive to be asked for one, and a worker can be given one" do
    plain = Client.new(store)
    expect_raises(ArchiveError, /no archive configured/) { plain.archived("a") }
    expect_raises(WorkflowNotFound) { plain.replay("a") }

    archive = SpecArchive.new
    worker = Worker.new(store, archive: archive)
    worker.client.archive.should be(archive)
  end

  it "archives child workflow runs (their ids contain slashes), lists them and replays them" do
    dir = archive_dir
    begin
      archive = FileArchive.new(dir)
      kid = Definition.new("arch_kid", [Step.activity("work", "DoActivity", input: JSON.parse(%({"name":"k"})))]).validate!
      parent = Definition.new("arch_parent", [Step.child("child", "arch_kid")]).validate!
      Wf.with_engine(kid, parent, scheduler: false) do |_, client|
        client.archive = archive
        id = client.start("arch_parent", id: "par")
        client.result(id, 15.seconds)
        child = "par/child/1"
        eventually { client.describe(child).status.completed? }.should be_true

        client.retire(child).should be_true
        client.prune(Time.utc + 1.minute).should eq(1)
        client.archive_failures.should be_empty
        store.exists?(child).should be_false

        client.archived_runs.map(&.run_id).sort.should eq(["par", child])
        client.archived(child).not_nil!.summary.parent_id.should eq("par")
        client.replay(child).ok?.should be_true
        client.replay("par").ok?.should be_true
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "reports a run the archive will never take once, skips it afterwards and does not starve the rest" do
    archive = SpecArchive.new
    client = Client.new(store, archive: archive)
    client.register(flow)
    %w[t-1 t-2 t-3 t-4].each { |id| closed_run(client, id) }
    archive.too_large.add("t-1")
    archive.too_large.add("t-2")

    client.prune(Time.utc + 1.minute, 1).should eq(1) # t-1 and t-2 are refused; t-3 goes
    client.archive_failures.map(&.run_id).should eq(["t-1", "t-2"])
    client.prune(Time.utc + 1.minute, 1).should eq(1)               # they are skipped without trying again; t-4 goes
    client.archive_failures.map(&.run_id).should eq(["t-1", "t-2"]) # reported once each
    archive.order.should eq(["t-3", "t-4"])
    store.exists?("t-1").should be_true
  end

  it "does not delete a run that closed after retention decided it was open" do
    hooked = HookStore.new
    archive = SpecArchive.new
    client = Client.new(hooked, archive: archive)
    client.register(flow)
    client.start("arch", id: "race-1")
    hooked.after_load = ->(id : String) do
      hooked.after_load = nil
      Client.new(store).terminate(id) # closes between the load and the delete
      nil
    end

    client.retire("race-1").should be_false # the script saw a different status than the one decided on
    store.exists?("race-1").should be_true
    archive.order.should be_empty
    client.retire("race-1").should be_true
    archive.order.should eq(["race-1"])
  end

  it "keeps working without an archive exactly as before" do
    client = Client.new(store)
    client.register(flow)
    closed_run(client, "n-1")
    client.retire("n-1").should be_true
    closed_run(client, "n-2")
    client.prune(Time.utc + 1.minute).should eq(1)
    client.archive_failures.should be_empty
  end
end
