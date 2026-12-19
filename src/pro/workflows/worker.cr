module JoobQPro::Workflows
  # Runs the workflow engine inside this process: orchestrators and a reconciler
  # decide and enforce time; a joobq queue runs the activities. Run as many
  # processes as you like; they coordinate through Redis.
  class Worker
    ORCHESTRATOR_IDLE = 100.milliseconds
    RECONCILER_EVERY  = 1.second

    SCHEDULER_EVERY = 1.second

    # How long `stop` waits for everything, and for the scheduler loop alone before it resigns anyway.
    STOP_TIMEOUT       = 10.seconds
    SCHEDULER_STOP_MAX = 3.seconds

    # Constants, not class variables: a subclass would get a registry of its own.
    RUNNING      = [] of Worker
    RUNNING_LOCK = Sync::Mutex.new

    # The workers of this process that were started and not stopped (what `JoobQPro.shutdown` stops).
    def self.running : Array(Worker)
      RUNNING_LOCK.synchronize { RUNNING.dup }
    end

    getter client : Client
    # The activity queue of this worker's namespace (`wf_activities`, or `<namespace>.wf_activities`) that it consumes;
    # a worker never touches another namespace's. On a conductor (`conductor_only?`) it is never started: do
    # not pause, resize or clear it from there, that changes the queue for every other consumer.
    getter queue : JoobQ::Queue(ActivityJob)
    # Create, pause and trigger schedules here; with `scheduler: true` (the default) this process also fires them
    # (one process at a time is the leader, so run as many as you like).
    getter schedules : Schedules
    # The build this worker carries (nil: it serves runs that are not pinned only), the set it belongs to once
    # started, and the registry (`BuildIds`) to promote, retire and inspect builds with.
    getter build_id : String?
    getter build_set : String?
    getter builds : BuildIds
    # Activities of runs pinned to this worker's build set; nil without a build id.
    getter build_queue : JoobQ::Queue(ActivityJob)?

    # `build_id` (default: the `JOOBQ_PRO_BUILD_ID` environment variable) names the code this process carries: besides
    # the activity queue it consumes the queue of its build set, so runs pinned to that set run here and
    # nowhere else (see `BuildIds`). `compatible_with` joins the set of an older registered build (workers of a set
    # can run each other's runs); without it the build starts a set of its own. Register and promote it with
    # `builds.promote(workflow, build_id)` once it is up.
    #
    # `activity_workers: 0` (without `delivery`) makes a conductor only: it decides runs (orchestrators, the
    # reconciler, child workflows, and the scheduler when asked) but runs no activity, so it neither starts nor
    # advertises the activity queue nor a build's (starting one would move a job another worker is still
    # running back onto the queue). For a process whose activities run elsewhere, e.g. on a `Definition#task_queue`.
    def initialize(@store : Store = Store.new, @activity_workers : Int32 = 10, @orchestrators : Int32 = 2,
                   @scheduler : Bool = true, build_id : String? = ENV["JOOBQ_PRO_BUILD_ID"]?.presence,
                   @compatible_with : String? = nil, archive : Archive? = nil,
                   @transport : JoobQ::RedisStore = JoobQ::RedisStore.instance,
                   @delivery : JoobQ::Delivery::Runtime? = nil,
                   legacy_quiescent : Bool = false,
                   @activity_timeout : Time::Span = 30.seconds)
      JoobQPro::Licensing.permit!("workflows")
      unless @transport.redis.same?(@store.redis)
        raise ArgumentError.new("Workflow history and activity transport must share one Redis client; pass transport: explicitly")
      end
      if delivery = @delivery
        raise ArgumentError.new("stop legacy workers before enabling leased workflow delivery") unless legacy_quiescent
        raise ArgumentError.new("delivery runtime and workflow transport must match") unless delivery.store.same?(@transport)
      end
      @build_id = build_id
      @builds = BuildIds.new(@store)
      @worker_id = UUID.random.to_s
      @definitions = DefinitionCache.new(@store)
      @client = Client.new(@store, @definitions, archive)
      @schedules = Schedules.new(@store, @client)
      @loops = [] of JoobQ::BackgroundLoop
      @scheduler_runner = nil.as(Scheduler?)
      @scheduler_loop = nil.as(JoobQ::BackgroundLoop?)
      @lifecycle = Sync::Mutex.new
      @state_lock = Sync::Mutex.new # short: guards the loop list, which `running?` reads while a stop may be under way
      @started = Atomic(Bool).new(false)
      @queue_used = false
      @ticks = Atomic(Int64).new(0_i64)
      @passes = Atomic(Int32).new(0) # loop passes under way right now
      @queue = activity_queue(@store.scope.queue)
      DeliveryBridge.new(delivery, @store, @queue.name, @activity_timeout) if delivery = @delivery
    end

    private def activity_queue(name : String) : JoobQ::Queue(ActivityJob)
      history = @store
      JoobQ::Queue(ActivityJob).new(name, @activity_workers, store: @transport,
        handler: ->(job : ActivityJob) { ActivityRunner.run(job, history) })
    end

    def register(definition : Definition) : self
      @definitions.register(definition)
      self
    end

    # Starts the loops and the activity queues. Starting a started worker does nothing; a stopped worker can be
    # started again (it gets a fresh activity queue, so `queue` returns another object after a restart; the old one
    # cannot be restarted). A start that fails half way is rolled back (what was started is stopped) and the error
    # is raised, so a retry starts clean.
    #
    # Restarting right after a `stop` that timed out can run a job twice: the new queue's start moves the
    # processing list of the activity queue back (`reprocess_busy_jobs!`), including a job the old queue
    # still executes. Activities must be safe to run twice.
    def start : self
      JoobQPro::Licensing.permit!("workflows")
      @lifecycle.synchronize do
        return self if @started.get

        @queue = activity_queue(@store.scope.queue) if @queue_used
        @queue_used = true
        # Advertised like any configured queue while this worker runs, so an operator can see, pause and
        # resize it from the console. (Done here, before a WorkerRegistry starts, and not on construction:
        # a process that only builds a Worker to use its client must not look like it consumes the queue.)
        # first: a refusal (a retired build) leaves nothing started or advertised. A conductor serves no build, so it
        # registers none (an operator could promote it, and runs pinned to it would wait for nobody).
        set = conductor_only? ? nil : register_build
        @started.set(true)
        begin
          JoobQ.queues[@queue.name] = @queue unless @delivery || conductor_only?
          @orchestrators.times { |i| spawn_loop("orchestrator-#{i}", orchestrator_body) }
          spawn_loop("reconciler", reconciler_body)
          @scheduler_loop = spawn_loop("scheduler", scheduler_body) if @scheduler
          RUNNING_LOCK.synchronize { RUNNING << self unless RUNNING.includes?(self) }
          unless conductor_only?
            @queue.start unless @delivery
            start_build_queue(set)
          end
          @delivery.try(&.start)
        rescue ex
          ::Log.error &.emit("Workflow worker could not start; rolling back", error: ex.message)
          teardown(Time.instant + STOP_TIMEOUT)
          raise ex
        end
        self
      end
    end

    # Decides runs but runs no activity (see `initialize`).
    def conductor_only? : Bool
      @activity_workers <= 0 && @delivery.nil?
    end

    # True between `start` and `stop` (a lock-free read: it does not wait for a stop under way, and answers true
    # until that stop has finished).
    def started? : Bool
      @started.get
    end

    # True while any of this worker's loops runs. Reads a copy of the loop list, so it never waits for a stop.
    def running? : Bool
      loops_snapshot.any?(&.running?)
    end

    # How many passes this worker's loops have made (an orchestrator, reconciler, scheduler or build-presence
    # iteration each count one). It stops advancing once the loops have really ended.
    def ticks : Int64
      @ticks.get
    end

    # Stops the worker and lets go of what it holds, so another process can take over at once, within `timeout`
    # in total (what is still running after that is told to stop and left behind):
    #
    # 1. the scheduler loop stops and the scheduler lease is resigned for good, before anything slow
    # 2. the activity queues stop claiming (both at the same time)
    # 3. every other loop is told to stop and all are joined together
    #
    # Returns true when everything was done and joined in time, false when a step failed, a loop was still running
    # a pass at the end, or the timeout passed first (what was left has been told to stop). Every step is protected:
    # one that fails is logged and the others still run. A second caller waits for the first one's teardown (so it
    # can wait as long as the first one's timeout) and then finds nothing to do. Stopping a worker that is not
    # started does nothing; after a stop it can be started again.
    def stop(timeout : Time::Span = STOP_TIMEOUT) : Bool
      @lifecycle.synchronize do
        return true unless @started.get

        teardown(Time.instant + timeout)
      end
    end

    # The body of `stop`, without the lifecycle lock (`start` calls it to roll back).
    private def teardown(deadline : Time::Instant) : Bool
      ok = stop_scheduler(deadline)
      queue_steps = [] of Proc(Bool)
      if delivery = @delivery
        queue_steps << -> { delivery.stop(remaining(deadline)).clean }
      elsif !conductor_only?
        queue_steps << -> { @queue.stop!; true }
      end
      queue_steps << -> { stop_build_queue; true }
      ok = join_all(deadline, queue_steps) && ok
      loop_steps = [] of Proc(Bool)
      loops_snapshot.each { |l| loop_steps << -> { l.stop(remaining(deadline)); true } }
      ok = join_all(deadline, loop_steps) && ok
      # BackgroundLoop#stop gives up waiting after its time; a pass still under way means a loop that has not ended
      if @passes.get > 0
        ::Log.warn { "A workflow loop was still running a pass when its stop time ended" }
        ok = false
      end
      @state_lock.synchronize { @loops.clear }
      RUNNING_LOCK.synchronize { RUNNING.delete(self) }
      ok = guarded("deregister the queues") do
        JoobQ.queues.delete(@queue.name) if JoobQ.queues[@queue.name]?.same?(@queue)
        @build_queue.try { |queue| JoobQ.queues.delete(queue.name) if JoobQ.queues[queue.name]?.same?(queue) }
      end && ok
      ok = guarded("leave the build") { @build_id.try { |build| @builds.leave(build, @worker_id) } } && ok
      @build_queue = nil
      @scheduler_loop = nil
      @started.set(false)
      ok
    end

    private def loops_snapshot : Array(JoobQ::BackgroundLoop)
      @state_lock.synchronize { @loops.dup }
    end

    private def remaining(deadline : Time::Instant) : Time::Span
      {deadline - Time.instant, Time::Span.zero}.max
    end

    # The scheduler loop first, then the lease: resigning while the loop runs would be undone by its next tick, and
    # a loop that does not stop in time can no longer take the lease (`Scheduler#close`).
    private def stop_scheduler(deadline : Time::Instant) : Bool
      stopped = guarded("stop the scheduler loop") do
        @scheduler_loop.try { |l| l.stop({remaining(deadline), SCHEDULER_STOP_MAX}.min) }
        @state_lock.synchronize { @loops.delete(@scheduler_loop) }
      end
      guarded("resign the scheduler lease") { @scheduler_runner.try(&.close) } && stopped
    end

    # Runs the steps at the same time and waits for all of them, but not past the deadline. True when every step
    # finished in time and succeeded.
    private def join_all(deadline : Time::Instant, steps : Array(Proc(Bool))) : Bool
      return true if steps.empty?

      done = Channel(Bool).new(steps.size) # buffered: a step that ends after the deadline must not block
      steps.each do |step|
        spawn do
          done.send(guarded("stop") { step.call })
        end
      end
      all = true
      steps.size.times do
        select
        when ok = done.receive
          all &&= ok
        when timeout(remaining(deadline))
          ::Log.warn { "A part of the workflow worker did not stop in time" }
          return false
        end
      end
      all
    end

    # One teardown step: a failure is logged, makes the result false, and does not keep the others from running
    # (the lease, for one, lapses by itself after Scheduler::LEADER_MS, so stopping must not depend on Redis being up).
    private def guarded(what : String, &) : Bool
      yield
      true
    rescue ex
      ::Log.warn &.emit("Workflow worker could not #{what}", error: ex.message)
      false
    end

    # Registers the build, consumes its set's queue and reports in while alive (an operator, and a pinned run
    # waiting for a worker, can tell whether one exists).
    private def register_build : String?
      build = @build_id || return
      @build_set = @builds.register(build, @compatible_with)
    end

    private def start_build_queue(set : String?) : Nil
      build = @build_id || return
      set || return
      queue = activity_queue(@builds.queue_name(set))
      @build_queue = queue
      JoobQ.queues[queue.name] = queue unless @delivery
      @builds.beat(build, @worker_id)
      spawn_loop("build-presence", -> { @builds.beat(build, @worker_id); BuildIds::BEAT })
      if delivery = @delivery
        DeliveryBridge.new(delivery, @store, queue.name, @activity_timeout)
      else
        queue.start
      end
    end

    private def stop_build_queue : Nil
      @build_queue.try(&.stop!) unless @delivery
    end

    private def orchestrator_body : -> Time::Span
      orchestrator = Orchestrator.new(@store, @definitions)
      -> { orchestrator.tick > 0 ? 0.seconds : ORCHESTRATOR_IDLE }
    end

    private def reconciler_body : -> Time::Span
      reconciler = Reconciler.new(@store, @definitions)
      -> { reconciler.tick ? 0.seconds : RECONCILER_EVERY }
    end

    private def scheduler_body : -> Time::Span
      scheduler = Scheduler.new(@schedules)
      @scheduler_runner = scheduler
      -> { scheduler.tick > 0 ? 0.seconds : SCHEDULER_EVERY }
    end

    private def spawn_loop(name : String, body : -> Time::Span) : JoobQ::BackgroundLoop
      loop = JoobQ::BackgroundLoop.new("workflow-#{name}")
      loop.start do
        @ticks.add(1)
        @passes.add(1)
        begin
          body.call
        ensure
          @passes.sub(1)
        end
      end
      @state_lock.synchronize { @loops << loop }
      loop
    end
  end
end
