require "./engine_support"

include JoobQPro::Workflows

# A worker with one more loop whose pass takes 4 seconds, to see what a slow loop does to `stop`.
class SlowLoopWorker < JoobQPro::Workflows::Worker
  def start : self
    super
    spawn_loop("slow", -> { sleep 4.seconds; 10.seconds })
    self
  end
end

# A worker whose stop is held inside the teardown until the spec lets it go.
class GatedWorker < JoobQPro::Workflows::Worker
  getter entered = Channel(Nil).new
  getter release = Channel(Nil).new

  private def stop_build_queue : Nil
    entered.send(nil)
    release.receive
  end
end

# A worker whose first start fails after its loops were spawned.
class FlakyStartWorker < JoobQPro::Workflows::Worker
  @failed = false

  private def start_build_queue(set : String?) : Nil
    unless @failed
      @failed = true
      raise "boom while starting"
    end
    super
  end
end

# A worker whose build-queue step fails.
class FailingStepWorker < JoobQPro::Workflows::Worker
  private def stop_build_queue : Nil
    raise "boom"
  end
end

private def lease_alive? : Bool
  Scheduler.leader_status(Wf.store)[:alive]
end

private def new_worker(klass = Worker, scheduler : Bool = true)
  klass.new(Wf.store, activity_workers: 1, orchestrators: 2, scheduler: scheduler)
end

# The loops are really gone when no pass is made any more (`running?` is cleared by `stop` itself).
private def ended?(worker, window : Time::Span = 500.milliseconds) : Bool
  before = worker.ticks
  sleep window
  worker.ticks == before
end

describe "stopping a workflow worker" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "resigns the scheduler lease at once, so another worker can take it, and ends every loop" do
    worker = new_worker
    worker.start
    eventually { lease_alive? }.should be_true
    worker.running?.should be_true
    Worker.running.should contain(worker)

    worker.stop.should be_true
    worker.running?.should be_false
    Worker.running.should_not contain(worker)
    lease_alive?.should be_false               # not "within the lease time": now
    ended?(worker, 2.5.seconds).should be_true # longer than the slowest loop's sleep (the reconciler's second)

    successor = Scheduler.new(Schedules.new(Wf.store))
    successor.leader?.should be_true
    successor.resign
  end

  it "stays resigned: no loop renews the lease after stop returned" do
    worker = new_worker
    worker.start
    eventually { lease_alive? }.should be_true
    worker.stop
    sleep(Worker::SCHEDULER_EVERY * 2.5)
    lease_alive?.should be_false
  end

  it "does not touch a lease held by another process" do
    other = Scheduler.new(Schedules.new(Wf.store))
    other.leader?.should be_true

    worker = new_worker(scheduler: false)
    worker.start
    worker.stop

    lease_alive?.should be_true
    other.leader?.should be_true
    other.resign
  end

  it "is safe to stop twice, and a stop before the start does not poison the worker" do
    worker = new_worker
    worker.stop # never started: nothing to do
    worker.start
    worker.started?.should be_true
    worker.stop
    worker.stop
    worker.running?.should be_false
  end

  it "can be started again after a stop (start, stop, start, stop)" do
    worker = new_worker
    2.times do
      worker.start
      eventually { lease_alive? }.should be_true
      worker.started?.should be_true
      worker.running?.should be_true
      Worker.running.should contain(worker)
      ticks = worker.ticks
      eventually { worker.ticks > ticks }.should be_true

      worker.stop
      worker.started?.should be_false
      worker.running?.should be_false
      Worker.running.should_not contain(worker)
      lease_alive?.should be_false
      ended?(worker).should be_true
    end
  end

  it "runs a workflow again after a restart" do
    worker = new_worker
    worker.register(Definition.new("hold", [Step.signal("wait", "go")]).validate!)
    2.times do
      worker.start
      id = worker.client.start("hold")
      worker.client.signal(id, "go")
      eventually(10.seconds) { worker.client.describe(id).status.completed? }.should be_true
      worker.stop
    end
  end

  it "keeps a scheduler that was closed from taking the lease again, even when its tick is still running" do
    scheduler = Scheduler.new(Schedules.new(Wf.store))
    scheduler.leader?.should be_true
    scheduler.close
    lease_alive?.should be_false
    scheduler.leader?.should be_false # a late tick
    lease_alive?.should be_false
    scheduler.tick.should eq(0)
  end

  it "frees the lease first when another loop is slow, and returns within its timeout" do
    worker = new_worker(SlowLoopWorker)
    worker.start
    eventually { lease_alive? }.should be_true
    sleep 200.milliseconds # the slow loop is in its 4 second pass

    freed_after = Channel(Time::Span).new(1)
    began = Time.instant
    spawn do
      freed_after.send(Time.instant - began) if eventually(10.seconds) { !lease_alive? }
    end
    worker.stop(2.seconds)
    elapsed = Time.instant - began

    elapsed.should be < 3.seconds
    freed_after.receive.should be < 1.second
    lease_alive?.should be_false
    worker.started?.should be_false
    Worker.running.should_not contain(worker)
  end

  it "makes a second stopper wait for the first one's teardown" do
    worker = new_worker(GatedWorker)
    worker.start
    first = Channel(Bool).new(1)
    second = Channel(Bool).new(1)
    spawn { first.send(worker.stop(5.seconds)) }
    worker.entered.receive # the first stop is inside its teardown, holding the lifecycle lock
    spawn { second.send(worker.stop(5.seconds)) }
    Fiber.yield
    select
    when second.receive
      fail "the second stop returned while the first one's teardown was still under way"
    else
    end
    worker.started?.should be_true # the first teardown has not finished, and the answer says so

    worker.release.send(nil)
    first.receive.should be_true
    second.receive.should be_true # it waited, then found nothing to do
    worker.started?.should be_false
  end

  it "stop answers whether everything went well" do
    normal = new_worker
    normal.start
    normal.stop.should be_true

    failing = new_worker(FailingStepWorker)
    failing.start
    failing.stop.should be_false # a step failed

    slow = new_worker(SlowLoopWorker)
    slow.start
    sleep 200.milliseconds
    slow.stop(1.second).should be_false # a loop was still in its pass when the time ended
    eventually(8.seconds) { slow.ticks > 0 && ended?(slow, 200.milliseconds) }.should be_true
  end

  it "rolls back a start that fails half way, and starts clean on retry" do
    worker = new_worker(FlakyStartWorker)
    expect_raises(Exception, "boom while starting") { worker.start }
    worker.started?.should be_false
    worker.running?.should be_false
    Worker.running.should_not contain(worker)
    lease_alive?.should be_false
    ended?(worker).should be_true

    worker.start.should be(worker)
    eventually { lease_alive? }.should be_true
    worker.started?.should be_true
    worker.stop.should be_true
    lease_alive?.should be_false
  end

  it "shares the registry of running workers with its subclasses" do
    worker = new_worker(SlowLoopWorker)
    worker.start
    Worker.running.should contain(worker)
    SlowLoopWorker.running.should contain(worker)
    worker.stop(1.second)
    Worker.running.should_not contain(worker)
  end

  it "survives start and stop racing each other" do
    worker = new_worker
    done = Channel(Nil).new
    5.times do
      spawn { worker.start; done.send(nil) }
      spawn { worker.stop; done.send(nil) }
    end
    10.times { done.receive }
    worker.stop # whichever order they ran in, one more stop leaves it stopped
    worker.started?.should be_false
    worker.running?.should be_false
    Worker.running.should_not contain(worker)
    lease_alive?.should be_false
    ended?(worker).should be_true
  end

  it "keeps a closing scheduler from taking the lease between its check and its eval" do
    scheduler = Scheduler.new(Schedules.new(Wf.store))
    scheduler.before_lease = -> do
      scheduler.before_lease = nil
      sleep 200.milliseconds # a tick that already passed the closed check
      nil
    end
    taking = Channel(Bool).new(1)
    spawn { taking.send(scheduler.leader?) }
    sleep 50.milliseconds
    scheduler.close # waits for that tick, then resigns what it took
    taking.receive.should be_true
    lease_alive?.should be_false
    scheduler.leader?.should be_false
    lease_alive?.should be_false
  end

  it "carries on past a step that fails" do
    worker = new_worker(FailingStepWorker)
    worker.start
    eventually { lease_alive? }.should be_true

    worker.stop

    worker.started?.should be_false
    lease_alive?.should be_false
    Worker.running.should_not contain(worker)
    ended?(worker).should be_true
  end
end

describe "JoobQPro.shutdown" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "stops every started worker and the metrics loops, and can be called again" do
    worker = new_worker
    worker.start
    eventually { lease_alive? }.should be_true
    collector = JoobQPro::Middleware::Metrics.instance.metrics_collector # starts its loops
    JoobQPro::Percentiles::PercentileTracker.instance

    JoobQPro.shutdown(10.seconds).should be_true

    worker.started?.should be_false
    lease_alive?.should be_false
    ended?(worker).should be_true
    collector.stop_metrics_collection.should be_false # already stopped by the shutdown
    JoobQPro::Alerting::AlertManager.instance.stop_evaluator.should be_false
    JoobQPro::Percentiles::PercentileTracker.instance.stop_snapshot_collector.should be_false

    JoobQPro.shutdown.should be_true # nothing left to stop

    later = new_worker # workers started afterwards are stopped by a later call
    later.start
    JoobQPro.shutdown(10.seconds).should be_true
    later.started?.should be_false
  end

  it "stops the metrics of the tracker and the alert manager even when the middleware was never created" do
    JoobQPro::Percentiles::PercentileTracker.instance # creates it and starts its snapshot loop
    JoobQPro::Middleware::Metrics.stop_if_started.should be_true
    JoobQPro::Percentiles::PercentileTracker.instance.stop_snapshot_collector.should be_false
  end

  it "reports a timeout, yet the lease is already resigned and the slow worker was told to stop" do
    worker = new_worker(SlowLoopWorker)
    worker.start
    eventually { lease_alive? }.should be_true
    sleep 200.milliseconds

    began = Time.instant
    JoobQPro.shutdown(1.second).should be_false
    (Time.instant - began).should be < 2.5.seconds

    lease_alive?.should be_false
    eventually(8.seconds) { !worker.started? }.should be_true # the teardown finishes in the background
  end

  it "reports a metrics loop that did not end" do
    ok = -> { true }
    bad = -> { false }
    slow = -> { sleep 2.seconds; true }
    JoobQPro::Middleware::Metrics.stop_together([ok, ok], 1.second).should be_true
    JoobQPro::Middleware::Metrics.stop_together([ok, bad], 1.second).should be_false
    JoobQPro::Middleware::Metrics.stop_together([ok, slow], 100.milliseconds).should be_false
    JoobQPro::Middleware::Metrics.stop_together([] of Proc(Bool), 1.second).should be_true
  end
end
