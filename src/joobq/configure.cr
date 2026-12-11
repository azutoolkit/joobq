module JoobQ
  alias ThrottlerConfig = Hash(String, NamedTuple(limit: Int32, period: Time::Span))

  # Custom exception for configuration validation errors (config_validator.cr reopens this same class)
  class ConfigValidationError < Exception
    include Coded
    joobq_error_code "JQ-104"
  end

  # `Configure` is responsible for managing the settings for the `JoobQ` job queue system.
  #
  # ### Features
  #
  # - Centralizes job queue configurations, Redis connection setup, and queue properties.
  # - Provides default settings and allows easy customization through environment variables.
  # - Supports defining queues, middlewares, throttling, and scheduling jobs.
  #
  # ### Usage Example
  #
  # ```
  # JoobQ::Configure.instance.queue "my_queue", 5, MyJob, {limit: 10, period: 1.minute}
  # ```
  class Configure
    # `LOG_LEVEL` sets the level of every source when JoobQ is loaded. Without it nothing is set up here: an
    # application that configured `Log` before requiring JoobQ keeps its backends and levels, and one that
    # configured nothing has Crystal's default (`info`, standard output).
    Log.setup_from_env if ENV["LOG_LEVEL"]?.presence

    # Properties and Getters
    # The one queue registry, shared with `JoobQ.queues` and `QueueFactory.queues` (the same Hash, not a copy).
    getter queues = {} of String => BaseQueue
    getter queue_configs = {} of String => NamedTuple(job_class_name: String, workers: Int32, throttle: NamedTuple(limit: Int32, period: Time::Span)?)
    # The zone JoobQ's own time computations use (cron patterns of the scheduler DSL). The process zone,
    # `Time::Location.local`, is never touched.
    getter time_location : Time::Location = Time::Location.load("America/New_York")
    # True once a configuration source set `time_location`, so merging sources keeps the zone one of them chose.
    property? time_location_configured : Bool = false

    getter store : Store = RedisStore.from_env

    # Replaces the store. A Redis store takes `owner_ttl` only when it was set on the configuration; otherwise the TTL
    # of the assigned store stays (and `owner_ttl` reports it).
    def store=(store : Store) : Store
      @owner_ttl.try { |ttl| store.as?(RedisStore).try(&.owner_ttl = ttl) }
      @store = store
    end

    # True once a configuration source (a YAML `redis` section) chose the store, as opposed to the default built from
    # the environment. Merging sources keeps a chosen store whichever source comes last.
    property? store_configured : Bool = false
    property? rest_api_enabled : Bool = false
    property? stats_enabled : Bool = true

    # Whether `JoobQ.forge` fires the YAML `schedulers:` entries (see `YamlSchedules`). On by default; turn it off in a
    # process whose host fires them itself, or they run twice. `JOOBQ_FIRE_YAML_SCHEDULERS` (true/1/yes/on or
    # false/0/no/off, any case) overrides the setting; empty or blank counts as unset, any other value raises
    # `ConfigValidationError`.
    def fire_yaml_schedulers? : Bool
      text = ENV["JOOBQ_FIRE_YAML_SCHEDULERS"]?.try(&.strip.presence) || return @fire_yaml_schedulers

      case text.downcase
      when "true", "1", "yes", "on"  then true
      when "false", "0", "no", "off" then false
      else
        raise ConfigValidationError.new("JOOBQ_FIRE_YAML_SCHEDULERS must be true, 1, yes, on, false, 0, no or off, got #{text.inspect}")
      end
    end

    def fire_yaml_schedulers=(fire : Bool) : Bool
      @fire_yaml_schedulers_set = true
      @fire_yaml_schedulers = fire
    end

    # The value a source gave, whatever the environment says (what merging configurations copies).
    def fire_yaml_schedulers_setting : Bool
      @fire_yaml_schedulers
    end

    # True once a source (YAML `fire_yaml_schedulers` or the setter) gave a value.
    def fire_yaml_schedulers_set? : Bool
      @fire_yaml_schedulers_set
    end

    @fire_yaml_schedulers = true
    @fire_yaml_schedulers_set = false

    # The YAML `schedulers:` entries as one set of loops: `JoobQ.forge` starts it, `JoobQ.shutdown` stops it.
    @yaml_schedules : YamlSchedules? = nil
    @yaml_schedules_lock = Sync::Mutex.new

    def yaml_schedules : YamlSchedules
      @yaml_schedules_lock.synchronize { @yaml_schedules ||= YamlSchedules.new(self) }
    end

    property default_queue : String = "default"
    property retries : Int32 = 3
    # Full jitter on retry delays: jobs that failed together do not all retry at the same moment.
    property? retry_jitter : Bool = true
    property expires : Time::Span = 3.days
    @timeout = 2.seconds
    @timeout_set = false
    @@timeout_warned = Atomic(Int32).new(0)

    # :nodoc:
    # Lets the next `timeout=` warn again (the warning is once per process).
    def self.reset_timeout_warning! : Nil
      @@timeout_warned.set(0)
    end

    private def warn_timeout_not_enforced : Nil
      return unless @@timeout_warned.compare_and_set(0, 1)[1]
      Log.warn &.emit("config.timeout is deprecated in JoobQ Core: Core does not enforce it and never stops a running job; joobq-pro's Job#with_timeout still reads it as its default limit. See docs/reference/configuration.md")
    end

    # The default limit JoobQ Pro's `Job#with_timeout` reads. Core never enforces it.
    def timeout : Time::Span
      @timeout
    end

    # True once a source (YAML `timeout`, `JOOBQ_TIMEOUT` or this setter) gave a value.
    def timeout_set? : Bool
      @timeout_set
    end

    # Deprecated: Core does not enforce it (only JoobQ Pro reads it). Warns once per process.
    def timeout=(span : Time::Span) : Time::Span
      warn_timeout_not_enforced
      @timeout_set = true
      @timeout = span
    end

    property failed_ttl : Time::Span = 7.days
    property dead_letter_ttl : Time::Span = 7.days
    property worker_batch_size : Int32 = 10
    property job_registry : JobSchemaRegistry = JobSchemaRegistry.new

    # Keys for `encrypted_property` (see `JoobQ::Encryption`); when nil, `JOOBQ_PAYLOAD_KEYS` / `JOOBQ_PAYLOAD_KEY`.
    property payload_keys : Encryption::Keys? = nil
    # Whether a worker reads a payload property that is not sealed (written before it was encrypted). False by
    # default: anyone who can write to Redis could otherwise replace a sealed value with a plain one and it would
    # run. Set it to true only while draining jobs stored before the property was encrypted.
    property? allow_plaintext_payloads : Bool = false

    # Whether the management API hides the value of any job argument whose name matches `redacted_payload_keys`
    # (see `JoobQ::PayloadRedaction`). On by default; false shows plain arguments to every API role.
    property? redact_api_payloads : Bool = true
    # Name fragments (case-insensitive, `-` and spaces count as `_`) that mark an argument as secret.
    property redacted_payload_keys : Array(String) = PayloadRedaction::DEFAULT_KEYS.dup

    # Sets the payload encryption keys: `current` seals and opens, each of `previous` only opens. Entries are
    # `id:key` (32 bytes as 64 hex digits or base64).
    def payload_encryption(current : String, previous : Array(String) = [] of String) : Nil
      @payload_keys = Encryption::Keys.parse([current] + previous, "payload_encryption")
    end

    # Crash recovery. A process whose last heartbeat is older than `owner_ttl` is judged dead and its in-flight jobs go
    # back to their queue the next time the reaper looks (every `reaper_interval`), so they are back at most
    # `owner_ttl + reaper_interval` after a crash (60 s by default). Shorter values recover sooner and make a process
    # that stalls (a long GC pause, a frozen container) more likely to be judged dead while it still works.
    # `owner_ttl` must be the same on every process that shares a Redis: a process judges liveness by its own TTL.
    DEFAULT_OWNER_TTL       = RedisStore::DEFAULT_OWNER_TTL
    DEFAULT_REAPER_INTERVAL = 30.seconds
    MIN_REAPER_INTERVAL     = 100.milliseconds
    @owner_ttl : Time::Span? = nil
    @reaper_interval : Time::Span? = nil

    def owner_ttl_set? : Bool
      !@owner_ttl.nil?
    end

    def reaper_interval_set? : Bool
      !@reaper_interval.nil?
    end

    # The TTL in force: the Redis store's (what `owner_ttl=` and `RedisStore#owner_ttl=` both set).
    def owner_ttl : Time::Span
      store.as?(RedisStore).try(&.owner_ttl) || @owner_ttl || DEFAULT_OWNER_TTL
    end

    def owner_ttl=(ttl : Time::Span) : Time::Span
      store.as?(RedisStore).try(&.owner_ttl = ttl) || RedisStore.check_owner_ttl(ttl)
      @owner_ttl = ttl
    end

    # The interval as set, or when unset the default 30 s lowered to the TTL. It is also the cadence of the expired-job
    # scan of every queue, so a very short one costs a scan of every queue each time (100 ms: ten per second).
    def reaper_interval : Time::Span
      @reaper_interval || {DEFAULT_REAPER_INTERVAL, owner_ttl}.min
    end

    def reaper_interval=(interval : Time::Span) : Time::Span
      @reaper_interval = interval
    end

    # What the reaper runs at: never longer than the TTL, which would make recovery wait on the reaper.
    def effective_reaper_interval : Time::Span
      {reaper_interval, owner_ttl}.min
    end

    # Both set together and in conflict is an error. An interval set alone above the TTL in force (a pure expired-job
    # knob before the TTL was a setting) is clamped with a warning, so an existing configuration keeps booting.
    def validate_recovery_timing : Nil
      RedisStore.check_owner_ttl(owner_ttl)
      if reaper_interval < MIN_REAPER_INTERVAL
        raise ConfigValidationError.new("reaper_interval must be at least #{MIN_REAPER_INTERVAL}, got #{reaper_interval}")
      end
      return unless reaper_interval > owner_ttl

      if @owner_ttl && @reaper_interval
        raise ConfigValidationError.new("reaper_interval (#{reaper_interval}) must not be longer than owner_ttl (#{owner_ttl})")
      end
      Log.warn &.emit("reaper_interval is longer than owner_ttl; the reaper runs every owner_ttl instead",
        reaper_interval_seconds: reaper_interval.total_seconds, owner_ttl_seconds: owner_ttl.total_seconds)
    end

    # Pipeline optimization settings (always enabled)
    property pipeline_batch_size : Int32 = 100
    property pipeline_timeout : Float64 = 1.0
    property pipeline_max_commands : Int32 = 1000

    # Validation methods
    def validate_configuration : Nil
      validate_worker_batch_size
      validate_pipeline_settings
      validate_timeouts
      validate_retries
      validate_recovery_timing
    end

    # Validate Redis pool size against configured workers (call after queues are set up)
    def validate_pool_size : Nil
      return unless store.is_a?(RedisStore)
      redis_store = store.as(RedisStore)
      pool_size = redis_store.pool_size

      # Calculate total workers across all queues
      total_workers = queues.values.sum(&.total_workers)
      return if total_workers == 0

      # Recommended pool size: at least (workers * batch_factor) + headroom
      batch_factor = (worker_batch_size / 10.0).ceil.to_i
      recommended_pool_size = (total_workers * batch_factor) + 50

      if pool_size < total_workers
        Log.warn &.emit("Redis pool size is less than total workers",
          pool_size: pool_size,
          total_workers: total_workers,
          recommendation: "Set REDIS_POOL_SIZE to at least #{recommended_pool_size}")
      elsif pool_size < recommended_pool_size
        Log.info &.emit("Redis pool size may be insufficient for optimal performance",
          pool_size: pool_size,
          total_workers: total_workers,
          recommended: recommended_pool_size)
      end
    end

    private def validate_worker_batch_size : Nil
      if @worker_batch_size <= 0
        raise ConfigValidationError.new("worker_batch_size must be greater than 0, got #{@worker_batch_size}")
      end
      if @worker_batch_size > 1000
        raise ConfigValidationError.new("worker_batch_size must be less than or equal to 1000, got #{@worker_batch_size}")
      end
    end

    private def validate_pipeline_settings : Nil
      if @pipeline_batch_size <= 0
        raise ConfigValidationError.new("pipeline_batch_size must be greater than 0, got #{@pipeline_batch_size}")
      end
      if @pipeline_batch_size > @pipeline_max_commands
        raise ConfigValidationError.new("pipeline_batch_size (#{@pipeline_batch_size}) must be less than or equal to pipeline_max_commands (#{@pipeline_max_commands})")
      end
      if @pipeline_timeout <= 0.0
        raise ConfigValidationError.new("pipeline_timeout must be greater than 0, got #{@pipeline_timeout}")
      end
      if @pipeline_max_commands <= 0
        raise ConfigValidationError.new("pipeline_max_commands must be greater than 0, got #{@pipeline_max_commands}")
      end
    end

    private def validate_timeouts : Nil
      if @timeout <= Time::Span.zero
        raise ConfigValidationError.new("timeout must be greater than 0, got #{@timeout}")
      end
      if @expires <= Time::Span.zero
        raise ConfigValidationError.new("expires must be greater than 0, got #{@expires}")
      end
      if @failed_ttl <= Time::Span.zero
        raise ConfigValidationError.new("failed_ttl must be greater than 0, got #{@failed_ttl}")
      end
      if @dead_letter_ttl <= Time::Span.zero
        raise ConfigValidationError.new("dead_letter_ttl must be greater than 0, got #{@dead_letter_ttl}")
      end
    end

    private def validate_retries : Nil
      if @retries < 0
        raise ConfigValidationError.new("retries must be greater than or equal to 0, got #{@retries}")
      end
      if @retries > 100
        raise ConfigValidationError.new("retries must be less than or equal to 100, got #{@retries}")
      end
    end

    # Error Monitoring
    @error_monitor : ErrorMonitor? = nil
    getter error_monitor : ErrorMonitor do
      @error_monitor ||= ErrorMonitor.new
    end

    # Middlewares and Pipeline
    property middlewares : Array(Middleware) = [
      Middleware::Throttle.new,
      Middleware::Retry.new,
      Middleware::Timeout.new,
    ] of Middleware

    # :nodoc:
    getter middleware_pipeline : MiddlewarePipeline do
      MiddlewarePipeline.new(middlewares)
    end

    # Schedulers
    property schedulers : Array(Scheduler) = [] of Scheduler
    property scheduler_configs : Array(NamedTuple(
      timezone: String,
      cron_jobs: Array(NamedTuple(pattern: String, job: String, args: Hash(String, YAML::Any))),
      recurring_jobs: Array(NamedTuple(interval: Time::Span, job: String, args: Hash(String, YAML::Any))))) = [] of NamedTuple(
      timezone: String,
      cron_jobs: Array(NamedTuple(pattern: String, job: String, args: Hash(String, YAML::Any))),
      recurring_jobs: Array(NamedTuple(interval: Time::Span, job: String, args: Hash(String, YAML::Any))))

    # Delayed job scheduler (processes retrying jobs)
    property delayed_job_scheduler : DelayedJobScheduler = DelayedJobScheduler.new

    # Expired job reaper configuration (`reaper_interval` is above)
    property reaper_scan_limit : Int32 = 1000

    # Expired job reaper (scans queues for expired jobs and reclaims dead processes' jobs). Built on first use, with
    # `effective_reaper_interval` of that moment: set `reaper_interval` (and `owner_ttl`) before `forge`.
    getter expired_job_reaper : ExpiredJobReaper do
      ExpiredJobReaper.new(
        store: store,
        interval: effective_reaper_interval,
        scan_limit: reaper_scan_limit
      )
    end

    # DSL: Add custom middlewares
    def use(& : ->)
      yield middlewares
    end

    # Sets the zone of JoobQ's cron patterns and `Scheduler` defaults, by IANA name. Does not change the process zone.
    def time_location=(tz : String = "America/New_York") : Time::Location
      self.time_location = Time::Location.load(tz)
    end

    def time_location=(zone : Time::Location) : Time::Location
      @time_location_configured = true
      @time_location = zone
    end

    # Macro: Define a queue
    #
    # Adds a queue configuration and optionally applies throttling limits.
    macro queue(name, workers, job, throttle = nil)
      {% begin %}
      # Validate worker count at compile time
      {% if workers <= 0 %}
        {% raise "Worker count must be greater than 0, got #{workers}" %}
      {% end %}
      {% if workers > 1000 %}
        {% raise "Worker count must be less than or equal to 1000, got #{workers}" %}
      {% end %}

      queues[{{name}}] = JoobQ::Queue({{job.id}}).new({{name}}, {{workers}}, {{throttle}})
      job_registry.register({{job.id}})
      {% end %}
    end

    # Add a scheduler and execute within its context
    def scheduler(tz : Time::Location = self.time_location, &)
      scheduler = Scheduler.new(time_location: tz)
      @schedulers << scheduler
      with scheduler yield
    end

    # Configure error monitoring
    def error_monitoring(&)
      yield error_monitor
    end

    # Configure error monitoring with parameters
    def error_monitoring(
      alert_thresholds : Hash(String, Int32)? = nil,
      time_window : Time::Span? = nil,
      max_recent_errors : Int32? = nil,
      notify_alert : Proc(Hash(String, String), Nil)? = nil,
    )
      error_monitor.alert_thresholds = alert_thresholds if alert_thresholds
      error_monitor.time_window = time_window if time_window
      error_monitor.max_recent_errors = max_recent_errors if max_recent_errors
      error_monitor.notify_alert = notify_alert if notify_alert
    end

    # Loads and returns a configuration from a YAML file (it also applies the environment's override
    # file), or from the search order when `path` is nil. Installs nothing: pass the
    # result to `JoobQ.set_config`, or use `JoobQ.initialize_config_with(:yaml, ...)` to load and install.
    def self.load_from_yaml(path : String? = nil, env : String? = nil) : Configure
      if path
        YamlConfigLoader.load_with_env_overrides(path, env)
      else
        YamlConfigLoader.load_auto
      end
    end

    # Hybrid configuration - YAML + programmatic. Returns the configuration without installing it.
    def self.load_hybrid(yaml_path : String? = nil, &)
      # Start with YAML configuration
      config = if yaml_path
                 YamlConfigLoader.load_from_file(yaml_path)
               else
                 YamlConfigLoader.load_auto
               end

      # Apply programmatic overrides
      yield config

      config
    end

    # Load from multiple YAML sources with merging. Returns the configuration without installing it.
    def self.load_from_yaml_sources(sources : Array(String)) : Configure
      YamlConfigLoader.load_from_sources(sources)
    end

    # Load from CLI arguments. Returns the configuration without installing it.
    def self.load_from_cli_args(args : Array(String)) : Configure
      YamlConfigLoader.load_from_cli_args(args)
    end

    # Create queues from stored queue_configs using the QueueFactory
    #
    # This method bridges YAML configuration with actual queue instantiation.
    # It should be called after:
    # 1. YAML configuration is loaded
    # 2. Job classes are defined and available
    # 3. Job types are registered with QueueFactory
    #
    # Example:
    # ```
    # # Load YAML config
    # JoobQ.initialize_config_with(:file, "config/joobq.yml")
    # config = JoobQ.config
    #
    # # Register job types (must be done after job classes are defined)
    # QueueFactory.register_job_type(EmailJob)
    # QueueFactory.register_job_type(ImageProcessingJob)
    #
    # # Create queues from YAML configuration
    # config.create_queues_from_yaml_config
    #
    # # Now queues are available
    # JoobQ.start
    # ```
    def create_queues_from_yaml_config
      created_queues = QueueFactory.create_queues_from_config(queue_configs)
      created_queues.each do |name, queue|
        queues[name] = queue
        # Register job type in the job registry
        if job_config = queue_configs[name]?
          Log.debug { "Queue '#{name}' created for job type: #{job_config[:job_class_name]}" }
        end
      end

      Log.info { "Created #{created_queues.size} queues from YAML configuration" }
      created_queues.size
    end

    # Helper macro to register a job type and add it to the factory
    #
    # This combines job registry and queue factory registration in one call.
    #
    # Example:
    # ```
    # config = JoobQ.config
    # config.register_job(EmailJob)
    # config.register_job(ImageProcessingJob)
    # ```
    macro register_job(job_class)
      job_registry.register({{job_class.id}})
      ::JoobQ::QueueFactory.register_job_type({{job_class.id}})
    end
  end
end
