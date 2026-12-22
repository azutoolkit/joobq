require "redis"
require "json"
require "uuid"
require "uuid/json"
require "log"
require "cron_parser"
require "./joobq/redis_pool_safety"
require "./joobq/store"
require "./joobq/error_context"
require "./joobq/error_monitor"
require "./joobq/api_validation"
require "./joobq/error_codes"
require "./joobq/**"

module JoobQ
  VERSION = {{ read_file("#{__DIR__}/../shard.yml").lines.find(&.starts_with?("version:")).split(":")[1].strip }}

  # Custom exception for configuration errors
  class ConfigNotInitializedError < Exception
    include Coded
    joobq_error_code "JQ-101"
  end

  # Configuration instance with lazy loading
  @@config : Configure? = nil
  @@config_initialized = false

  def self.config : Configure
    initialize_config unless @@config_initialized
    config = @@config
    raise ConfigNotInitializedError.new("JoobQ configuration has not been initialized") unless config
    config
  end

  def self.configure(&)
    with config yield config
  end

  # Initialize configuration with auto-discovery
  def self.initialize_config : Nil
    return if @@config_initialized

    @@config = YamlConfigLoader.load_auto
    @@config_initialized = true
    Log.info { "JoobQ configuration initialized with auto-discovery" }
  end

  # Initialize configuration with specific loading method
  def self.initialize_config_with(loading_method : Symbol, *args, **kwargs) : Nil
    return if @@config_initialized

    case loading_method
    when :yaml
      @@config = Configure.load_from_yaml(*args, **kwargs)
    when :file
      # load_from_file only takes a path argument
      path = args.first?.to_s || raise ArgumentError.new("File path required for :file loading method")
      @@config = YamlConfigLoader.load_from_file(path)
    when :string
      # load_from_string takes content and optional source_path
      content = args.first?.to_s || raise ArgumentError.new("YAML content required for :string loading method")
      source_path = args[1]?.to_s
      @@config = YamlConfigLoader.load_from_string(content, source_path)
    when :sources
      # Convert args to Array(String) for sources
      sources = Array(String).new
      args.each { |arg| sources << arg.to_s }
      @@config = Configure.load_from_yaml_sources(sources)
    when :cli_args
      # Convert args to Array(String) for CLI args
      cli_args = Array(String).new
      args.each { |arg| cli_args << arg.to_s }
      @@config = Configure.load_from_cli_args(cli_args)
    when :env_overrides
      @@config = YamlConfigLoader.load_with_env_overrides(*args, **kwargs)
    else
      raise ArgumentError.new("Unknown loading method: #{loading_method}")
    end

    @@config_initialized = true
    Log.info { "JoobQ configuration initialized with #{loading_method}" }
  end

  # Initialize configuration with hybrid loading method (requires block)
  def self.initialize_config_with(loading_method : Symbol, *args, **kwargs, &) : Nil
    return if @@config_initialized

    case loading_method
    when :hybrid
      @@config = Configure.load_hybrid(*args, **kwargs) { |cfg| yield cfg }
    else
      raise ArgumentError.new("Loading method #{loading_method} does not support blocks")
    end

    @@config_initialized = true
    Log.info { "JoobQ configuration initialized with #{loading_method}" }
  end

  # :nodoc:
  #
  # Reset configuration (useful for testing)
  def self.reset_config : Nil
    @@config = nil
    @@config_initialized = false
    Log.info { "JoobQ configuration reset" }
  end

  # Installs a `Configure` you built (`JoobQ::Configure.new`, or one a YAML loader returned) as the configuration in effect.
  def self.set_config(config : Configure) : Nil
    @@config = config
    @@config_initialized = true
    Log.info { "JoobQ configuration set" }
  end

  def self.store
    config.store
  end

  # The configured store, or nil while no configuration exists. Never loads the configuration, so it is safe to
  # call from code that runs while the configuration itself is being built.
  def self.configured_store? : Store?
    @@config.try(&.store)
  end

  def self.reset
    store.reset
  end

  # The one queue registry, `config.queues`, after creating the YAML-configured queues missing from it. A queue added
  # here (`JoobQ.queues[name] = queue`) is served like any other but not started; the Hash is not synchronized.
  def self.queues
    QueueFactory.queues
  end

  # Enqueues a job instance on its own queue and returns its job id.
  def self.enqueue(job : Job) : String
    store.enqueue(job)
  end

  @[Deprecated("Use JoobQ.enqueue(job)")]
  def self.add(job : Job) : String
    enqueue(job)
  end

  class UnknownQueue < Exception
    getter queue_name : String

    # The message carries a cleaned, truncated name (callers log it or return it); `queue_name` has the raw value.
    def initialize(@queue_name : String)
      super("Unknown queue: #{@queue_name[0, 100].inspect}")
    end
  end

  # Enqueues a serialized job onto a registered queue and returns its job id. Unlike `Queue#add`, which logs a
  # payload that does not fit the queue's job type and moves on, this raises: `UnknownQueue` for a queue that is not
  # registered, and the JSON error (`JSON::ParseException`, `JSON::SerializableError`) for a bad payload.
  def self.enqueue(queue_name : String, json : String) : String
    queue = queues[queue_name]? || raise UnknownQueue.new(queue_name)
    queue.add!(json)
  end

  def self.[](name : String)
    queues[name]
  end

  def self.error_monitor : ErrorMonitor
    config.error_monitor
  end

  # Configuration loading methods
  @[Deprecated("To load and install: JoobQ.initialize_config_with(:yaml, path, env). To get the Configure back without installing it: JoobQ::Configure.load_from_yaml(path, env)")]
  def self.load_from_yaml(path : String? = nil, env : String? = nil) : Configure
    Configure.load_from_yaml(path, env)
  end

  @[Deprecated("To load and install: JoobQ.initialize_config_with(:hybrid, yaml_path) { |config| ... }. To get the Configure back without installing it: JoobQ::Configure.load_hybrid(yaml_path) { |config| ... }")]
  def self.load_hybrid(yaml_path : String? = nil, &)
    Configure.load_hybrid(yaml_path) { |config| yield config }
  end

  @[Deprecated("To load and install: JoobQ.initialize_config_with(:sources, *paths). To get the Configure back without installing it: JoobQ::Configure.load_from_yaml_sources(sources)")]
  def self.load_from_yaml_sources(sources : Array(String)) : Configure
    Configure.load_from_yaml_sources(sources)
  end

  @[Deprecated("To load and install: JoobQ.initialize_config_with(:cli_args, *args). To get the Configure back without installing it: JoobQ::Configure.load_from_cli_args(args)")]
  def self.load_from_cli_args(args : Array(String)) : Configure
    Configure.load_from_cli_args(args)
  end

  @[Deprecated("To load and install: JoobQ.initialize_config. To get the Configure back without installing it: JoobQ::Configure.load_from_yaml")]
  def self.load_auto : Configure
    YamlConfigLoader.load_auto
  end

  @[Deprecated("To load and install: JoobQ.initialize_config_with(:file, path). To get the Configure back without installing it: JoobQ::Configure.load_from_yaml(path), which also applies the environment's override file")]
  def self.load_from_file(path : String) : Configure
    YamlConfigLoader.load_from_file(path)
  end

  @[Deprecated("To load and install: JoobQ.initialize_config_with(:string, yaml_content). It installs; to get a Configure back without installing, write the YAML to a file and use JoobQ::Configure.load_from_yaml(path)")]
  def self.load_from_string(yaml_content : String, source_path : String? = nil) : Configure
    YamlConfigLoader.load_from_string(yaml_content, source_path)
  end

  @[Deprecated("To load and install: JoobQ.initialize_config_with(:env_overrides, base_path, env). To get the Configure back without installing it: JoobQ::Configure.load_from_yaml(base_path, env)")]
  def self.load_with_env_overrides(base_path : String? = nil, env : String? = nil) : Configure
    YamlConfigLoader.load_with_env_overrides(base_path, env)
  end

  @[Deprecated("JoobQ.initialize_config searches for the file itself; there is no replacement for only locating it")]
  def self.find_config_file : String?
    YamlConfigLoader.find_config_file
  end

  # Starts the schedulers, the reaper, the worker heartbeat, the queues and (when enabled) the REST API, then blocks.
  #
  # The heartbeat (`WorkerRegistry`) lists this process on JoobQUI's Workers page and follows the concurrency set
  # there. An application that already started a registry of its own keeps that one.
  #
  # With `trap_signals` (the default), `forge` never returns: SIGTERM, SIGINT and SIGHUP (`Process.on_terminate`
  # traps all three) run `JoobQ.shutdown` with `shutdown_timeout` and then exit the process, with status 0, or 3
  # when jobs were still running at the deadline and had to be returned to their queues. A second signal more
  # than a second after the first exits at once with status 1. Code after the `forge` call does not run.
  #
  # With `trap_signals: false` (also the default when the environment variable `JOOBQ_TRAP_SIGNALS` is `0`,
  # `false` or `no`) the application owns the signals: it calls `JoobQ.shutdown` itself, and `forge` returns
  # once that has finished.
  def self.forge(trap_signals : Bool = trap_signals_default?, shutdown_timeout : Time::Span = SHUTDOWN_TIMEOUT)
    Log.info { "JoobQ starting..." }
    config.validate_recovery_timing
    config.yaml_schedules.validate!
    trap_termination(shutdown_timeout) if trap_signals

    config.schedulers.each do |scheduler|
      scheduler.run
    end
    # The YAML `schedulers:` entries, on schedulers of their own that `JoobQ.shutdown` stops with the others.
    config.yaml_schedules.start

    # Start delayed job scheduler (processes retrying jobs from DELAYED_SET)
    config.delayed_job_scheduler.start

    # Start expired job reaper (scans queues for expired waiting/processing jobs)
    config.expired_job_reaper.start

    register_worker

    queues.each do |key, queue|
      Log.info { "JoobQ starting #{key} queue..." }
      queue.start
    end

    Log.info { "JoobQ initialized and waiting for Jobs..." }

    Log.info { "Rest API Enabled: #{config.rest_api_enabled?}" }
    if config.rest_api_enabled?
      APIServer.start
    end

    if trap_signals
      # the signal handler shuts down and exits the process
      Channel(Nil).new.receive
    else
      until shutdown_finished?
        sleep 100.milliseconds
      end
    end
  end

  # Only a Redis store has a place for the heartbeat.
  private def self.register_worker : Nil
    return unless WorkerRegistry.running.empty?

    config.store.as?(RedisStore).try { |store| WorkerRegistry.new(store).start }
  end
end
