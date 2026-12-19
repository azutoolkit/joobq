require "json"
require "compress/gzip"
require "digest/sha256"

module JoobQPro::Workflows
  # Raised when a run cannot be archived (the backend failed, or the run is over a limit). The run is left in place.
  class ArchiveError < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-750"
  end

  # The run is over the archive's `max_events` or `max_bytes`: trying again cannot help.
  class ArchiveTooLarge < ArchiveError
    joobq_pro_error_code "JQ-751"
  end

  # The archive will never take this run (for instance an id it refuses): trying again cannot help.
  class ArchiveRefused < ArchiveError; end

  # An archived history that was redacted cannot be replayed (the events carry no data).
  class ArchiveRedacted < ArchiveError
    joobq_pro_error_code "JQ-752"
  end

  # Where a closed run is listed: no payloads.
  struct ArchiveEntry
    include JSON::Serializable

    getter run_id : String
    getter archived_at : Int64
    getter bytes : Int64

    def initialize(@run_id, @archived_at, @bytes)
    end
  end

  # What is known about an archived run without reading its events.
  struct ArchiveSummary
    include JSON::Serializable

    getter workflow_id : String
    getter name : String
    getter def_hash : String
    getter status : WorkflowStatus
    getter run : Int32
    getter root_id : String
    getter continued_from : String?
    getter continued_to : String?
    getter parent_id : String?
    getter started_at : Int64?
    getter closed_at : Int64?
    getter events : Int32

    def initialize(state : State, @events)
      @workflow_id = state.workflow_id
      @name = state.name
      @def_hash = state.def_hash
      @status = state.status
      @run = state.run
      @root_id = state.root_id
      @continued_from = state.continued_from
      @continued_to = state.continued_to
      @parent_id = state.parent_id
      @started_at = state.started_at
      @closed_at = state.closed_at
    end
  end

  # A closed run as stored by an `Archive`: its whole history (after redaction, if the archive has hooks) and, when
  # it was not redacted, its final state.
  struct ArchivedRun
    include JSON::Serializable

    FORMAT = 1

    getter format : Int32 = FORMAT
    getter run_id : String
    getter archived_at : Int64
    # True when an event redactor was applied: the events keep their type, step, attempt, time and position,
    # whatever else the hook left. Such a history cannot be replayed.
    getter redacted : Bool = false
    getter summary : ArchiveSummary
    # The final state; nil when events were redacted and no state redactor was given (a state repeats the payloads).
    getter state : State?
    getter events : Array(HistoryEvent)

    def initialize(@run_id, @archived_at, @summary, @state, @events, @redacted = false)
    end

    # The run's state: the stored one, else folded from the events (not for a redacted history, whose events cannot
    # be folded reliably).
    def final_state : State?
      state || (redacted ? nil : State.fold(events))
    end
  end

  # Hooks that remove sensitive values from a history before it is archived.
  module Redaction
    alias EventHook = Proc(HistoryEvent, HistoryEvent)
    alias StateHook = Proc(State, State)

    # Drops every event's payload; type, step, attempt, time and position stay (what `Replay.redact` does).
    def self.strip : EventHook
      ->(event : HistoryEvent) { Replay.redact(event) }
    end

    # Replaces the value of every object key named in `keys` (case-insensitive, at any depth) with `replacement`. With
    # `substring: true` a key matches when it contains one of the names (`token` also catches `access_token`).
    def self.mask(keys : Array(String), replacement : String = "[redacted]", substring : Bool = false) : EventHook
      names = keys.map(&.downcase).to_set
      ->(event : HistoryEvent) do
        HistoryEvent.new(event.type, mask_value(event.data, names, replacement, substring), event.step_id, event.attempt, event.ts, event.seq)
      end
    end

    # Clears every field of a state that can hold a payload: input, output, failure, signals, search attributes, the
    # schedule origin, the continuation and carried updates, updates, and the input, output and error of every step,
    # compensation and update step. Identifiers, statuses and timestamps stay. Pair it with `strip` (or any event hook).
    def self.strip_state : StateHook
      null = JSON::Any.new(nil)
      ->(state : State) do
        state.input = null
        state.output = nil
        state.failure = nil
        state.signals = {} of String => Array(JSON::Any)
        state.search_attributes = {} of String => JSON::Any
        state.schedule = nil
        state.continuation = nil
        state.carried_updates = {} of String => UpdateState
        state.updates = {} of String => UpdateState
        state.scopes.each_value { |scope| scope.cancel_reason = nil } # free text from the operator
        [state.steps, state.compensations, state.update_steps].each do |group|
          group.each_value do |step|
            step.input = null
            step.output = null
            step.error = nil
          end
        end
        state
      end
    end

    def self.mask_value(value : JSON::Any, names : Set(String), replacement : String, substring : Bool = false) : JSON::Any
      case raw = value.raw
      when Hash
        JSON::Any.new(raw.each_with_object({} of String => JSON::Any) do |(key, inner), masked|
          lower = key.downcase
          hit = substring ? names.any? { |name| lower.includes?(name) } : names.includes?(lower)
          masked[key] = hit ? JSON::Any.new(replacement) : mask_value(inner, names, replacement, substring)
        end)
      when Array
        JSON::Any.new(raw.map { |inner| mask_value(inner, names, replacement, substring) })
      else
        value
      end
    end
  end

  # Long-term storage for closed runs. `Retention` writes a run here before deleting it from Redis and deletes it only
  # when `write` returned, so a failing archive leaves the run where it is. Subclass it for object storage, a
  # database, ...: implement `persist`, `read`, `list` and `delete`; `write` (limits, redaction, serialization) is shared.
  #
  #     archive = JoobQPro::Workflows::FileArchive.new("/var/lib/joobq/archive",
  #       event_redactor: JoobQPro::Workflows::Redaction.mask(%w[password card]))
  #     client = JoobQPro::Workflows::Client.new(store, archive: archive)
  abstract class Archive
    DEFAULT_MAX_EVENTS = 100_000
    DEFAULT_MAX_BYTES  = 64_i64 * 1024 * 1024

    getter max_events : Int32
    # Longest serialized run (JSON, before compression) the archive accepts or reads back.
    getter max_bytes : Int64
    getter event_redactor : Redaction::EventHook?
    getter state_redactor : Redaction::StateHook?

    MAX_ID_BYTES = 512

    # Run ids are workflow ids, so they include child ids (`parent/step/1`); a backend must accept any of them.
    def self.valid_id?(id : String) : Bool
      !id.empty? && id.bytesize <= MAX_ID_BYTES && id.valid_encoding? && !id.includes?('\0')
    end

    # A `state_redactor` without an `event_redactor` is refused: the events would be archived with every payload.
    def initialize(@max_events : Int32 = DEFAULT_MAX_EVENTS, @max_bytes : Int64 = DEFAULT_MAX_BYTES,
                   @event_redactor : Redaction::EventHook? = nil, @state_redactor : Redaction::StateHook? = nil)
      if @state_redactor && @event_redactor.nil?
        raise ArgumentError.new("a state_redactor needs an event_redactor too (the events carry the same payloads)")
      end
    end

    # Stores the closed run `run_id` (idempotent: writing it again replaces it). Raises ArchiveTooLarge for a run over
    # the limits and ArchiveError (or whatever the backend raises) when it could not be stored durably. Returns what was stored.
    def write(run_id : String, state : State, events : Array(HistoryEvent), now : Int64 = Time.utc.to_unix_ms) : ArchivedRun
      raise ArgumentError.new("invalid run id #{run_id.inspect}") unless Archive.valid_id?(run_id)
      raise ArchiveTooLarge.new("run #{run_id} has #{events.size} events (limit #{max_events})") if events.size > max_events

      stored = events
      if hook = event_redactor
        stored = events.map do |event|
          redacted = hook.call(event)
          HistoryEvent.new(event.type, redacted.data, event.step_id, event.attempt, event.ts, event.seq) # a hook edits data only
        end
      end
      kept = if state_hook = state_redactor
               state_hook.call(State.from_json(state.to_json)) # a copy: the hook may change it
             elsif event_redactor.nil?
               state
             end
      run = ArchivedRun.new(run_id, now, ArchiveSummary.new(state, events.size), kept, stored, !event_redactor.nil?)
      json = run.to_json
      raise ArchiveTooLarge.new("run #{run_id} is #{json.bytesize} bytes (limit #{max_bytes})") if json.bytesize > max_bytes

      persist(run, json)
      run
    end

    # Durably stores `json` (the serialization of `run`); must replace an earlier copy atomically.
    abstract def persist(run : ArchivedRun, json : String) : Nil

    # The archived run, or nil when there is none. Raises ArchiveError for a copy that cannot be read.
    abstract def read(run_id : String) : ArchivedRun?

    # Archived runs, newest first.
    abstract def list(offset : Int32 = 0, limit : Int32 = 50) : Array(ArchiveEntry)

    # Removes an archived run; false when there was none.
    abstract def delete(run_id : String) : Bool

    def exists?(run_id : String) : Bool
      !read(run_id).nil?
    end
  end

  # An archive that keeps one gzip-compressed JSON file per run in a directory.
  #
  # - **Names.** A file is named by the SHA-256 of the run id (`ab/abcdef….json.gz`, sharded by the first two hex digits), so
  #   any run id works (child ids contain `/`, ids may be long or unicode) and case-insensitive filesystems cannot make two
  #   ids collide. The id and the archive time are kept inside, in the gzip header, so `list` reads headers only, and in the JSON.
  # - **Atomic and durable.** A run is written to a temporary file with mode 0600 (directories 0700: workflow payloads),
  #   flushed and fsynced, renamed over its name, and the directory is fsynced, so when `write` returns the copy
  #   survives a crash, and a reader sees the old copy or the new one, never half of one.
  # - **Bounded.** Each run is limited to `max_events` and `max_bytes` (uncompressed; reading is capped the same, so a
  #   damaged or hostile file cannot expand without limit), and the archive to `max_runs`: the oldest (by their stored archive
  #   time) go first, checked every `TRIM_EVERY` writes and by `trim`, which logs what it removes. `purge(before)` removes by age.
  class FileArchive < Archive
    Log = ::Log.for("workflows.archive")

    EXTENSION  = ".json.gz"
    TRIM_EVERY = 100
    STALE_TEMP = 1.hour

    getter dir : String
    getter max_runs : Int32

    # A file found on disk: what the header says, where it is, and its modification time (to notice a rewrite).
    private record Found, entry : ArchiveEntry, path : String, mtime : Int64

    def initialize(@dir : String, @max_runs : Int32 = 50_000, max_events : Int32 = DEFAULT_MAX_EVENTS,
                   max_bytes : Int64 = DEFAULT_MAX_BYTES, event_redactor : Redaction::EventHook? = nil,
                   state_redactor : Redaction::StateHook? = nil)
      super(max_events, max_bytes, event_redactor, state_redactor)
      @writes = Atomic(Int32).new(0)
    end

    def persist(run : ArchivedRun, json : String) : Nil
      final = path(run.run_id)
      shard = File.dirname(final)
      temp = File.join(shard, ".#{File.basename(final)}.#{Random::Secure.hex(6)}.tmp")
      begin
        make_dir(@dir)
        make_dir(shard)
        File.open(temp, "w", perm: 0o600) do |file|
          Compress::Gzip::Writer.open(file, sync_close: false) do |gzip|
            gzip.header.name = run.run_id
            gzip.header.comment = run.archived_at.to_s
            gzip << json
          end
          file.flush
          file.fsync
        end
        File.rename(temp, final)
        sync_dir(shard) # the rename itself must survive a crash before Redis forgets the run
        sync_dir(@dir)
      rescue ex : File::Error | IO::Error
        raise ArchiveError.new("could not write archive of #{run.run_id}: #{ex.message}")
      ensure
        File.delete?(temp)
      end
      trim if @writes.add(1) % TRIM_EVERY == TRIM_EVERY - 1
    end

    def read(run_id : String) : ArchivedRun?
      File.open(path(run_id)) do |io|
        Compress::Gzip::Reader.open(io) do |gzip|
          text = IO::Sized.new(gzip, max_bytes + 1).gets_to_end
          raise ArchiveTooLarge.new("archived run #{run_id} is over #{max_bytes} bytes") if text.bytesize > max_bytes

          run = ArchivedRun.from_json(text)
          raise ArchiveError.new("archived run #{run_id} is stored under another id") unless run.run_id == run_id
          run
        end
      end
    rescue File::NotFoundError
      nil
    rescue ex : Compress::Gzip::Error | JSON::ParseException | JSON::SerializableError | IO::Error | File::Error
      raise ArchiveError.new("archived run #{run_id} cannot be read (#{ex.class.name.split("::").last})")
    end

    def exists?(run_id : String) : Bool
      File.file?(path(run_id))
    end

    # Newest first by the time the file was written; only the files of the requested page are opened (for their headers).
    def list(offset : Int32 = 0, limit : Int32 = 50) : Array(ArchiveEntry)
      light = names.compact_map do |file|
        info = File.info?(file) || next
        {file, info.modification_time.to_unix_ms, info.size}
      end
      page = light.sort_by { |(file, mtime, _)| {-mtime, file} }[offset, limit]? || [] of {String, Int64, Int64}
      page.map { |(file, mtime, size)| header_entry(file, size, mtime) }
    end

    def delete(run_id : String) : Bool
      File.delete?(path(run_id))
    end

    def count : Int32
      names.size
    end

    # Removes the oldest archived runs beyond `max_runs` (by the time stored in the file), and temporary files a crash
    # left behind. Returns how many runs it removed.
    def trim : Int32
      sweep_temp
      return 0 if names.size <= max_runs

      all = files
      excess = all.size - max_runs
      return 0 if excess <= 0

      removed = all.sort_by { |file| {file.entry.archived_at, file.entry.run_id} }.first(excess).select { |file| delete_unchanged(file) }
      Log.info &.emit("Archive trimmed", removed: removed.size, kept: max_runs, oldest: removed.map(&.entry.run_id).first(5).join(","))
      removed.size
    end

    # Removes archived runs written before `before`; returns how many.
    def purge(before : Time) : Int32
      cutoff = before.to_unix_ms
      files.select { |file| file.entry.archived_at < cutoff }.count { |file| delete_unchanged(file) }
    end

    private def digest(run_id : String) : String
      raise ArgumentError.new("invalid run id #{run_id.inspect}") unless Archive.valid_id?(run_id)

      Digest::SHA256.hexdigest(run_id)
    end

    private def path(run_id : String) : String
      name = digest(run_id)
      File.join(@dir, name[0, 2], name + EXTENSION)
    end

    # Deletes the file only if it is still the one that was listed (a later write of the same run replaced it otherwise).
    private def delete_unchanged(file : Found) : Bool
      info = File.info?(file.path) || return false
      return false unless info.modification_time.to_unix_ms == file.mtime

      File.delete?(file.path)
    end

    # Creates a directory (0700) unless it exists; another process may create it at the same moment.
    private def make_dir(dir : String) : Nil
      return if Dir.exists?(dir)

      make_dir(File.dirname(dir)) unless Dir.exists?(File.dirname(dir))
      Dir.mkdir(dir, 0o700)
    rescue File::AlreadyExistsError
    end

    private def sync_dir(dir : String) : Nil
      File.open(dir) { |handle| handle.fsync }
    end

    # Paths of the archived files, without opening them.
    private def names : Array(String)
      found = [] of String
      return found unless Dir.exists?(@dir)

      Dir.each_child(@dir) do |shard|
        next unless shard.size == 2 && !shard.starts_with?('.')

        shard_dir = File.join(@dir, shard)
        next unless File.directory?(shard_dir)

        Dir.each_child(shard_dir) { |name| found << File.join(shard_dir, name) if !name.starts_with?('.') && name.ends_with?(EXTENSION) }
      end
      found
    end

    private def files : Array(Found)
      names.compact_map do |file|
        info = File.info?(file) || next
        mtime = info.modification_time.to_unix_ms
        Found.new(header_entry(file, info.size, mtime), file, mtime)
      end
    end

    # The run id and archive time from the gzip header (parsed here, with bounded reads); a file whose header is
    # unreadable, or names a run other than the one its file name is the digest of, is listed under its file name.
    private def header_entry(file : String, size : Int64, mtime : Int64) : ArchiveEntry
      stem = File.basename(file, EXTENSION)
      File.open(file) do |io|
        name, comment = gzip_name_and_comment(io)
        at = comment.try(&.to_i64?)
        return ArchiveEntry.new(name, at, size) if name && at && Digest::SHA256.hexdigest(name) == stem
      end
      ArchiveEntry.new("?#{stem}", mtime, size)
    rescue IO::Error | File::Error
      ArchiveEntry.new("?#{File.basename(file, EXTENSION)}", mtime, size)
    end

    # Reads just the name and comment fields of a gzip header, at most MAX_ID_BYTES / 32 bytes of each.
    private def gzip_name_and_comment(io : IO) : {String?, String?}
      fixed = Bytes.new(10)
      return {nil, nil} unless io.read_fully?(fixed) && fixed[0] == 0x1f && fixed[1] == 0x8b
      flags = fixed[3]
      if flags & 4 != 0 # extra field: skip it
        length = io.read_bytes(UInt16, IO::ByteFormat::LittleEndian)
        io.skip(length)
      end
      name = flags & 8 != 0 ? c_string(io, MAX_ID_BYTES) : nil
      comment = flags & 16 != 0 ? c_string(io, 32) : nil
      {name, comment}
    end

    private def c_string(io : IO, limit : Int32) : String?
      bytes = IO::Memory.new
      (limit + 1).times do
        byte = io.read_byte || return
        return String.new(bytes.to_slice) if byte == 0
        bytes.write_byte(byte)
      end
      nil
    end

    private def sweep_temp : Nil
      return unless Dir.exists?(@dir)

      Dir.each_child(@dir) do |shard|
        shard_dir = File.join(@dir, shard)
        next unless shard.size == 2 && File.directory?(shard_dir)

        Dir.each_child(shard_dir) do |name|
          next unless name.starts_with?('.') && name.ends_with?(".tmp")

          file = File.join(shard_dir, name)
          File.delete?(file) if File.info?(file).try { |info| Time.utc - info.modification_time > STALE_TEMP }
        end
      end
    rescue ex
      Log.warn &.emit("Could not sweep temporary archive files", error: ex.message)
    end
  end
end
