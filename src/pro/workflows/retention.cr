module JoobQPro::Workflows
  # A run that retention could not archive (so it was left in place).
  record ArchiveFailure, run_id : String, message : String, at : Int64

  # Removes finished workflows, with everything Redis holds for them: history, snapshot, status and listing
  # entries and every search-attribute index entry (one Lua script, so nothing is left half deleted).
  # Open workflows are never touched.
  #
  # With an `Archive`, a run is written to it first and deleted only after the write returned: a failing archive (down,
  # full, the run over its limits) leaves the run in Redis, and `retire` raises ArchiveError. `retire_chain` stops at
  # the run it could not archive (later runs of the chain stay anyway: oldest go first), `prune` goes on with the
  # others, and both record the failure (`failures`, also logged) instead of raising.
  class Retention
    Log = ::Log.for("workflows.retention")

    MAX_FAILURES = 100
    # `prune` looks at most this many times `limit` runs per status for ones it may remove (runs it must keep, or
    # cannot archive, stay at the front of the index).
    SCAN_FACTOR = 5
    # Runs that can never be archived (over the archive's limits, or an id it refuses) are remembered and skipped, and reported once.
    MAX_SKIPPED = 10_000

    RETIRE = {{ read_file("#{__DIR__}/lua/retire.lua") }}

    MAX_CHAIN = Client::MAX_CHAIN

    CLOSED = [WorkflowStatus::Completed, WorkflowStatus::Failed, WorkflowStatus::Terminated,
              WorkflowStatus::Cancelled, WorkflowStatus::TimedOut, WorkflowStatus::ContinuedAsNew]

    getter archive : Archive?

    def initialize(@store : Store, @archive : Archive? = nil)
      @failures = [] of ArchiveFailure
      @failures_lock = Sync::Mutex.new
      @skipped = Set(String).new
    end

    # The most recent runs `retire_chain` and `prune` could not archive (newest last, at most `MAX_FAILURES`).
    def failures : Array(ArchiveFailure)
      @failures_lock.synchronize { @failures.dup }
    end

    # Deletes one finished run. False when it is unknown or still open, and when a run it continued from still exists or a schedule
    # names it as its open head (use `retire_chain` to remove a chain oldest first). A run that continued as new counts as
    # finished once its successor exists (until then it is the only record of the chain's next input).
    #
    # With an archive the run is archived first (`archive: false` deletes without archiving, e.g. for a run over the
    # archive's limits); ArchiveError when that fails, and the run stays.
    def retire(id : String, archive : Bool = true) : Bool
      state = @store.load(id).try(&.first)
      return false if state && state.status.continued_as_new? && !state.continued_to.try { |to| @store.exists?(to) }
      return false if state && unreported_child?(state)
      return false if state && state.status.continued_as_new? && !release_schedule_head(state)
      return false if state && predecessor_exists?(state)

      export(id, state) if archive && state && state.closed?
      # The script refuses when the run's status is no longer the one decided on here: a run that closed after the load
      # above was not exported.
      @store.redis.eval(RETIRE, [] of String, [id, @store.prefix, state.try(&.status.to_s.underscore) || "",
                                               state.try(&.build_set).try { |set| BuildIds.pinned_key(@store, set) } || ""]) == 1
    end

    # A superseded run that a schedule still names as its running run is the schedule's way into the chain, so it
    # cannot go until the pointer has moved on. When its successor exists the pointer is moved to the end of the
    # chain here (a late write of the old id, or a crash before the move, heals itself) and the run may go; when
    # the successor does not exist yet the run is the open head and stays. True when the run may be deleted.
    private def release_schedule_head(state : State) : Bool
      schedule_id = state.schedule.try(&.["schedule_id"]?.try(&.as_s?)) || return true
      return true unless @store.redis.hget(@store.key("sched", "st", schedule_id), "running_id") == state.workflow_id

      following = state.continued_to
      return false unless following && @store.exists?(following)

      Continuations.follow_schedule(@store, state, Continuations.tail(@store, following))
      true
    end

    # A run is kept while the run it continued from still exists: runs of a chain go oldest first, so a surviving
    # run is never cut off from the successor its predecessor would start again.
    private def predecessor_exists?(state : State) : Bool
      previous = state.continued_from || return false
      @store.load(previous).try(&.first.status.continued_as_new?) || false
    end

    # A finished child whose parent has not recorded its ending yet: the parent's heal would find no child and
    # start it again, so it stays until the parent has heard.
    private def unreported_child?(child : State) : Bool
      parent_id = child.parent_id || return false
      parent = @store.load(parent_id).try(&.first) || return false
      step = parent.step(child.workflow_id.split('/')[-2]? || return false)
      step.status.running? && step.child_id == child.workflow_id
    end

    # Deletes every run of the continue-as-new chain `id` belongs to, oldest first, once the chain has ended (its
    # last run is finished and did not continue). Returns how many runs it removed; 0 while the chain is open.
    def retire_chain(id : String) : Int32
      runs = chain(id)
      last = runs.last? || return 0
      state = @store.load(last).try(&.first)
      return 0 if state.nil? || !state.closed? || state.status.continued_as_new?

      removed = 0
      runs.each do |run|
        break if @archive && skipped?(run) # known to be unarchivable: reported already
        removed += 1 if retire(run)
      rescue ex : ArchiveError
        note_failure(run, ex)
        break # the later runs would be kept anyway while this one exists
      end
      removed
    end

    # Retires up to `limit` runs that finished before `before`; returns how many it removed. Call it again while
    # it returns `limit`. A chain whose last run finished before `before` goes whole (see `retire_chain`); runs
    # that continued as new are removed once they are older than `before` themselves, oldest first, so the chain's
    # surviving runs are always its newest.
    def prune(before : Time, limit : Int32 = 500) : Int32
      cutoff = before.to_unix_ms
      removed = 0
      CLOSED.each do |status|
        offset = 0
        scanned = 0_i64
        while removed < limit && scanned < limit.to_i64 * SCAN_FACTOR
          page = limit - removed
          ids = @store.redis.zrangebyscore(@store.key("idx", "status", status.to_s.underscore), "-inf", cutoff, limit: {offset, page})
          break if ids.empty?

          ids.each do |id|
            removed += status.continued_as_new? ? retire_superseded(id.to_s) : retire_chain(id.to_s)
          end
          scanned += ids.size
          offset += ids.count { |id| @store.exists?(id.to_s) } # runs kept (or not archivable) stay at the front of the index
          break if ids.size < page
        end
      end
      removed
    end

    private def retire_superseded(id : String) : Int32
      return 0 if @archive && skipped?(id)

      retire(id) ? 1 : 0
    rescue ex : ArchiveError
      note_failure(id, ex)
      0
    end

    # Writes the closed run to the archive (nothing to do without one). Anything the archive raises is an ArchiveError.
    private def export(id : String, state : State) : Nil
      archive = @archive || return
      count = @store.redis.llen(@store.key("hist", id))
      raise ArchiveTooLarge.new("run #{id} has #{count} events (limit #{archive.max_events})") if count > archive.max_events

      archive.write(id, state, @store.events(id, 0, Int32::MAX))
    rescue ex : ArchiveError
      raise ex
    rescue ex : ArgumentError
      raise ArchiveRefused.new("could not archive #{id}: #{ex.message}")
    rescue ex : Redis::Error
      raise ex
    rescue ex
      raise ArchiveError.new("could not archive #{id}: #{ex.message}")
    end

    private def skipped?(id : String) : Bool
      @failures_lock.synchronize { @skipped.includes?(id) }
    end

    private def note_failure(id : String, error : Exception) : Nil
      permanent = error.is_a?(ArchiveTooLarge) || error.is_a?(ArchiveRefused)
      @failures_lock.synchronize do
        if permanent
          @skipped.clear if @skipped.size >= MAX_SKIPPED
          return if !@skipped.add?(id) # reported once; retire/prune skip it from now on
        end
        @failures.reject! { |failure| failure.run_id == id }
        Log.error &.emit("Run left in place: archiving failed", workflow: id, error: error.message)
        @failures << ArchiveFailure.new(id, error.message || error.class.name, Time.utc.to_unix_ms)
        @failures.shift if @failures.size > MAX_FAILURES
      end
    end

    # The runs of the chain around `id` that still exist, oldest first.
    def chain(id : String) : Array(String)
      first = id
      MAX_CHAIN.times do
        previous = @store.load(first).try(&.first.continued_from) || break
        break unless @store.exists?(previous)

        first = previous
      end
      ids = [] of String
      current = first
      MAX_CHAIN.times do
        state = @store.load(current).try(&.first) || break
        ids << current
        current = state.continued_to || break
      end
      ids
    end
  end

  class Client
    getter archive : Archive?

    # Sets (or removes) the archive that `retire`, `retire_chain` and `prune` write to first.
    def archive=(archive : Archive?)
      @retention_lock.synchronize do
        @archive = archive
        @retention = nil
      end
    end

    # Deletes a finished run and its search-attribute index entries; false while it is open or unknown. With an
    # archive the run is archived first; raises ArchiveError (the run stays) if that fails. `archive: false` deletes
    # without archiving.
    def retire(id : String, archive : Bool = true) : Bool
      retention.retire(id, archive)
    end

    # Deletes a whole continue-as-new chain once it has ended; returns how many runs went (0 while it is open, and
    # when the oldest run could not be archived: see `archive_failures`).
    def retire_chain(id : String) : Int32
      retention.retire_chain(id)
    end

    # Deletes runs that finished before `before` (see `Retention#prune`). Runs that cannot be archived stay and are
    # listed by `archive_failures`.
    def prune(before : Time, limit : Int32 = 500) : Int32
      retention.prune(before, limit)
    end

    # The runs the last retention calls left in place because archiving failed (newest last).
    def archive_failures : Array(ArchiveFailure)
      retention.failures
    end

    # The archived copy of a run, or nil when the archive has none. Raises ArchiveError without an archive.
    def archived(run_id : String) : ArchivedRun?
      (@archive || raise ArchiveError.new("no archive configured")).read(run_id)
    end

    # Archived runs, newest first.
    def archived_runs(offset : Int32 = 0, limit : Int32 = 50) : Array(ArchiveEntry)
      (@archive || raise ArchiveError.new("no archive configured")).list(offset, limit)
    end

    private def retention : Retention
      @retention_lock.synchronize do
        if @archive.nil? && !@warned_unarchived
          @warned_unarchived = true
          ::Log.for("workflows.retention").warn { "retention deletes runs without archiving them: this client has no archive" }
        end
        @retention ||= Retention.new(@store, @archive)
      end
    end
  end
end
