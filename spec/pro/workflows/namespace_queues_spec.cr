require "../spec_helper"

include JoobQPro::Workflows

# The ledger of joobq's delivery runtime accepts only these characters in a queue name.
private LEDGER_QUEUE = /\A[a-zA-Z0-9_.~-]{1,128}\z/

describe "workflow namespace queue names (no Redis needed)" do
  describe "the default namespace" do
    it "keeps the names earlier versions used" do
      scope = Namespace.new
      scope.queue.should eq("wf_activities")
      scope.build_queue("v1").should eq("wf_activities~v1")
      scope.build_queue_prefix.should eq("wf_activities~")
      scope.task_queue("sdk-q").should eq("wf_activities:sdk-q")
      scope.activity_channel.should eq("joobq_pro:activities")
    end

    it "is what the constants and helpers still name" do
      QUEUE.should eq("wf_activities")
      ACTIVITY_CHANNEL.should eq("joobq_pro:activities")
      JoobQPro::Workflows.task_queue_name("sdk-q").should eq("wf_activities:sdk-q")
      BuildIds.queue_name("v1").should eq("wf_activities~v1")
      Namespace.new("default").queue.should eq(QUEUE)
    end

    it "is what a store without a namespace uses" do
      Store.new.scope.queue.should eq("wf_activities")
      Store.new(namespace: "default").scope.activity_channel.should eq(ACTIVITY_CHANNEL)
    end
  end

  describe "a named namespace" do
    it "prefixes every queue with its name and a dot" do
      scope = Namespace.new("acme")
      scope.queue.should eq("acme.wf_activities")
      scope.build_queue("v1").should eq("acme.wf_activities~v1")
      scope.build_queue_prefix.should eq("acme.wf_activities~")
      scope.task_queue("sdk-q").should eq("acme.wf_activities:sdk-q")
    end

    it "has a wake-up channel of its own, under its key space" do
      Namespace.new("acme").activity_channel.should eq("joobq_pro:ns:acme:activities")
      Namespace.new("acme").activity_channel.should_not eq(ACTIVITY_CHANNEL)
    end

    it "derives the names the helpers give for a namespace" do
      scope = Namespace.new("acme")
      JoobQPro::Workflows.task_queue_name("sdk-q", scope).should eq("acme.wf_activities:sdk-q")
      BuildIds.queue_name("v1", scope).should eq("acme.wf_activities~v1")
      BuildPin.new("v1", "b1").queue(scope).should eq("acme.wf_activities~v1")
      Store.new(namespace: "acme").scope.queue.should eq("acme.wf_activities")
    end

    it "gives two namespaces names that never meet, whatever the names are" do
      names = ["a", "b", "wf_activities", "hist", "a-b", "a_b"].map { |n| Namespace.new(n) }
      queues = names.flat_map { |s| [s.queue, s.build_queue("x"), s.task_queue("x")] } +
               [Namespace.new.queue, Namespace.new.build_queue("x"), Namespace.new.task_queue("x")]
      queues.uniq.size.should eq(queues.size)
    end

    it "fits the delivery ledger's queue characters, at the longest name" do
      [Namespace.new("a" * 63), Namespace.new("a_b-9")].each do |scope|
        LEDGER_QUEUE.matches?(scope.queue).should be_true
        LEDGER_QUEUE.matches?(scope.build_queue("build-1")).should be_true
      end
      Namespace.new("a" * 63).build_queue("v" * 50).size.should be <= 128
    end
  end

  describe "engine_queue?" do
    it "names the default namespace's queues" do
      ["wf_activities", "wf_activities~v1", "wf_activities:sdk-q", "wf_activities~v1.2_x"].each do |name|
        Namespace.engine_queue?(name).should be_true
      end
    end

    it "names a named namespace's queues, build-set queues and task queues" do
      ["acme.wf_activities", "acme.wf_activities~v1", "acme.wf_activities:sdk-q", "a.wf_activities", "a_b-9.wf_activities~x",
       ("a" * 63) + ".wf_activities"].each do |name|
        Namespace.engine_queue?(name).should be_true
      end
    end

    it "names every queue a namespace derives" do
      ["default", "acme", "a", "hist", "wf_activities", "a" * 63].each do |name|
        scope = Namespace.new(name)
        [scope.queue, scope.build_queue("v1"), scope.task_queue("q")].each { |queue| Namespace.engine_queue?(queue).should be_true }
      end
    end

    it "leaves other queues alone" do
      ["orders", "email", "wf", "wf_activity", "my_wf_activities", "acme.orders", "acme.wf", "x.y.wf_activities", "Acme.wf_activities",
       ".wf_activities", "-a.wf_activities", ("a" * 64) + ".wf_activities", "acme-wf_activities", "acme:wf_activities", ""].each do |name|
        Namespace.engine_queue?(name).should be_false
      end
    end
  end

  describe "the longest queue name" do
    it "refuses a build queue over the delivery ledger's 128 characters, naming the limit" do
      scope = Namespace.new("a" * 63)
      scope.check_build_queue!("v" * 50) # 63 + 14 + 1 + 50 = 128
      expect_raises(ArgumentError, /129 characters.*128.*shorter namespace or build id/) { scope.check_build_queue!("v" * 51) }
      Namespace.new.check_build_queue!("v" * 64) # the default's longest is far below
    end

    it "is checked when a build is registered" do
      store = Store.new(namespace: "a" * 63)
      expect_raises(ArgumentError, /128/) { BuildIds.new(store).register("b" * 64) }
    end
  end
end
