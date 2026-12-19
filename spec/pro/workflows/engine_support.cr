require "./support"
require "file_utils"

module Wf
  struct AddInput
    include JSON::Serializable

    getter a : Int32
    getter b : Int32
  end

  # Records every execution so specs can assert order and counts.
  module Trace
    @@entries = [] of String
    @@lock = Sync::Mutex.new

    def self.add(entry : String) : Nil
      @@lock.synchronize { @@entries << entry }
    end

    def self.entries : Array(String)
      @@lock.synchronize { @@entries.dup }
    end

    def self.clear : Nil
      @@lock.synchronize { @@entries.clear }
    end

    def self.count(entry : String) : Int32
      entries.count(entry)
    end
  end

  class AddActivity
    def perform(input : AddInput, ctx : JoobQPro::Workflows::ActivityContext) : Int32
      Trace.add("add")
      input.a + input.b
    end
  end

  # Fails until it has been tried `fail_times` times (counted per workflow).
  class FlakyActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("flaky:#{ctx.attempt}")
      raise "transient" if ctx.attempt < input["succeed_on"].as_i
      "ok on #{ctx.attempt}"
    end
  end

  class BoomActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("boom")
      raise JoobQPro::Workflows::NonRetryableError.new("kaput")
    end
  end

  # Raises core's error, not the engine's own subclass of it.
  class DeclinedActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("declined:#{ctx.attempt}")
      raise JoobQ::NonRetryableError.new("declined")
    end
  end

  class DoActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("do:#{input["name"]}")
      input["name"].as_s
    end
  end

  class UndoActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("undo:#{input["name"]}")
      "undone"
    end
  end

  class SlowActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("slow")
      sleep input["ms"].as_i.milliseconds
      "slow done"
    end
  end

  JoobQPro::Workflows.register_activity(Wf::AddActivity)
  JoobQPro::Workflows.register_activity(Wf::FlakyActivity)
  JoobQPro::Workflows.register_activity(Wf::BoomActivity)
  JoobQPro::Workflows.register_activity(Wf::DeclinedActivity)
  JoobQPro::Workflows.register_activity(Wf::DoActivity)
  JoobQPro::Workflows.register_activity(Wf::UndoActivity)
  JoobQPro::Workflows.register_activity(Wf::SlowActivity)

  def self.store : JoobQPro::Workflows::Store
    @@store ||= JoobQPro::Workflows::Store.new
  end

  def self.redis_up? : Bool
    store.redis.ping == "PONG"
  rescue
    false
  end

  @@archive_dirs = [] of String

  # A fresh directory for a `FileArchive`; `clean` removes every one handed out.
  def self.archive_dir : String
    dir = File.join(Dir.tempdir, "joobq-archive-spec-#{Random::Secure.hex(6)}")
    @@archive_dirs << dir
    dir
  end

  # Removes only what the engine owns, so a shared Redis is never flushed.
  def self.clean : Nil
    redis = store.redis
    keys = redis.keys("#{JoobQPro::Workflows::Store::PREFIX}*").map(&.to_s)
    keys += redis.keys("joobq_pro:ns:*").map(&.to_s) # the named namespaces (see namespace_isolation_spec)
    queue = JoobQPro::Workflows::QUEUE
    prefix = JoobQ::Keys::PREFIX
    keys += [JoobQ::Keys.queue(queue), JoobQ::Keys.processing(queue), JoobQ::Keys.paused(queue), JoobQ::Keys.delivery_bridge(queue)]
    # everything JoobQ keeps for the engine's queues: the build sets' queues (see JoobQPro::Workflows::BuildIds),
    # definitions' own task queues (see Definition#task_queue) and the activity queues of the named namespaces
    # (`<ns>.wf_activities`, its build-set and task queues, their processing lists)
    keys += redis.keys("#{prefix}:*:#{queue}*").map(&.to_s) + redis.keys("#{prefix}:*:*.#{queue}*").map(&.to_s)
    keys += redis.keys("joobq:delivery-bridge:*").map(&.to_s) # a marker a pre-0.8 Pro left behind
    keys.each_slice(500) { |slice| redis.command(["DEL"] + slice) }
    @@archive_dirs.each { |dir| FileUtils.rm_rf(dir) }
    @@archive_dirs.clear
    Trace.clear
  end

  # Runs the block with a started engine and always stops it.
  def self.with_engine(*definitions : JoobQPro::Workflows::Definition, **options, &)
    worker = JoobQPro::Workflows::Worker.new(store, **options)
    definitions.each { |d| worker.register(d) }
    worker.start
    yield worker, worker.client
  ensure
    worker.try(&.stop)
  end

  # An activity step that runs DoActivity, optionally with an UndoActivity compensation.
  def self.work(id : String, deps = [] of String, undo : Bool = false, **options) : JoobQPro::Workflows::Step
    name = JSON.parse(%({"name":"#{id}"}))
    compensation = undo ? JoobQPro::Workflows::Compensation.new("UndoActivity", name) : nil
    JoobQPro::Workflows::Step.new(id, JoobQPro::Workflows::StepKind::Activity, deps,
      **{activity: "DoActivity", input: name, compensate: compensation}.merge(options))
  end
end
