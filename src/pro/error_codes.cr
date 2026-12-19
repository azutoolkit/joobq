require "json"

module JoobQPro
  # JoobQ Pro's diagnostic codes, in the ranges JoobQ Core leaves to it: JQ-6xx licensing, JQ-7xx workflows.
  # JQ-780..789 are reserved for batches, uniqueness and rate limits. The mechanism, the JSON shape and the URL
  # (https://joobq.io/errors/JQ-601) are Core's (`JoobQ::ErrorCode`); the website builds one page per code from
  # `JoobQ::ErrorCodes.to_json` and `JoobQPro::ErrorCodes.to_json` together.
  #
  # Codes are permanent: never renumber a code, never reuse a retired one, never change what a code means. Add new
  # codes at the end of their range.
  module ErrorCodes
    private CATALOG = {
      ::JoobQ::ErrorCode.new("JQ-601", "No JoobQ Pro license key",
        "A Pro feature was used and no license key is set, or the file that should hold it is empty or unreadable.",
        "Set JOOBQ_PRO_LICENSE, JOOBQ_PRO_LICENSE_FILE or JoobQPro::Licensing.key to a key from https://app.joobq.io."),
      ::JoobQ::ErrorCode.new("JQ-602", "Invalid JoobQ Pro license key",
        "The key is malformed or its claims are not acceptable: not a JWT, wrong issuer or type, not valid yet, or a " \
        "retired developer key.",
        "Copy the key again from https://app.joobq.io; if the message says the key is not valid yet, check this host's clock."),
      ::JoobQ::ErrorCode.new("JQ-603", "JoobQ Pro license key expired",
        "The key is past its expiry and, for a paid key, past its 7-day grace, so new Pro work is refused; runs in " \
        "flight finish.",
        "Renew the license at https://app.joobq.io and give the process the new key; it is picked up without a restart."),
      ::JoobQ::ErrorCode.new("JQ-604", "JoobQ Pro license signature not trusted",
        "The key was not signed by a key this build trusts, or its signature is damaged.",
        "Use a key issued by https://app.joobq.io, unaltered; a custom build must trust the portal key that signed it."),
      ::JoobQ::ErrorCode.new("JQ-605", "Feature not in the license",
        "The license is valid but does not include the Pro feature that was used.",
        "Get a license that includes the feature named in the message at https://app.joobq.io."),
      ::JoobQ::ErrorCode.new("JQ-701", "Workflow not found",
        "No workflow run has this id (for a replay, the archive has no copy either).",
        "Check the id; a run that was deleted by retention is gone unless it was archived."),
      ::JoobQ::ErrorCode.new("JQ-702", "Workflow did not complete",
        "Waiting for a workflow's result ended with a status other than completed: failed, cancelled or terminated.",
        "Read the failure on the exception (outcome, failure) or the run's history, fix the cause and start a new run."),
      ::JoobQ::ErrorCode.new("JQ-710", "Workflow event too large",
        "One history event is over the store's max_event_bytes, so nothing was written; an oversized step input or " \
        "result fails its step with this type.",
        "Pass less data (store large payloads elsewhere and pass a reference), or raise max_event_bytes on every process."),
      ::JoobQ::ErrorCode.new("JQ-711", "Workflow history too large",
        "The run's history is over the limit a replay or migration accepts, so it was not loaded.",
        "Split a long run with continue-as-new, or raise the limit the call takes if the memory is available."),
      ::JoobQ::ErrorCode.new("JQ-712", "Workflow write conflict",
        "The run kept changing under a write, or a chain of runs kept continuing, and the call gave up after its retries.",
        "Try the call again; if it keeps happening, look for something that writes to the same run in a loop."),
      ::JoobQ::ErrorCode.new("JQ-713", "Workflow migration conflict",
        "The run's history kept changing while it was being migrated to new code, so no migration was applied.",
        "Try again when the run is quieter, or after it has settled (waiting on a signal or timer)."),
      ::JoobQ::ErrorCode.new("JQ-714", "Workflow update timed out",
        "The update was accepted but its handler did not answer within the timeout; it keeps running.",
        "Ask again with the same update id to read its result, or give the call a longer timeout."),
      ::JoobQ::ErrorCode.new("JQ-720", "Invalid workflow schedule",
        "A schedule is not valid: an id, cron expression, interval, time zone or other field is wrong, or it already exists.",
        "Fix the field the message names; a cron expression has five fields (minute hour day month weekday)."),
      ::JoobQ::ErrorCode.new("JQ-721", "Workflow schedule not found",
        "No workflow schedule has this id.",
        "Check the id with the schedules list; workflow schedules are not JoobQ cron schedules."),
      ::JoobQ::ErrorCode.new("JQ-722", "Invalid search attribute",
        "A search attribute has a name, type or value that is not allowed, is not registered, or there are too many.",
        "Register the attribute with its type before using it, and give a value of that type."),
      ::JoobQ::ErrorCode.new("JQ-730", "Worker build refused",
        "The request about a worker build id is not allowed in the build's current state.",
        "Read the reason in the message and check the build set with the builds list."),
      ::JoobQ::ErrorCode.new("JQ-731", "Unknown worker build",
        "The build id was never registered; a worker registers its own when it starts.",
        "Check the id, or start a worker of that build first."),
      ::JoobQ::ErrorCode.new("JQ-732", "Worker build retired",
        "The build id was retired, so it cannot be registered or promoted again.",
        "Use a new build id for the new code."),
      ::JoobQ::ErrorCode.new("JQ-733", "Worker build in use",
        "Runs are still pinned to the build set, or it is the default of a workflow, so it cannot be retired.",
        "Wait for the pinned runs to finish or move them to another build, promote another default first, or retire it with force."),
      ::JoobQ::ErrorCode.new("JQ-740", "Scope cannot be cancelled",
        "The scope is not in the workflow's definition, or it is declared non_cancellable.",
        "Cancel a scope the definition has, or cancel the whole run instead."),
      ::JoobQ::ErrorCode.new("JQ-750", "Workflow archive failed",
        "A run could not be archived, so it was left in place.",
        "Check the archive's backend and its space, then run retention again."),
      ::JoobQ::ErrorCode.new("JQ-751", "Workflow too large to archive",
        "The run is over the archive's max_events or max_bytes; trying again cannot help.",
        "Raise the archive's limits, or let retention delete this run without archiving it."),
      ::JoobQ::ErrorCode.new("JQ-752", "Archived workflow was redacted",
        "The archived history was stored without its data (redaction is on), so it cannot be replayed.",
        "Turn redaction off before runs are archived if you need to replay them; this copy cannot be replayed."),
      ::JoobQ::ErrorCode.new("JQ-760", "Invalid workflow definition",
        "A workflow definition does not pass validation, for example a step refers to one that does not exist.",
        "Fix the step the message names; validate! shows every problem before the workflow is registered."),
    }

    private INDEX = CATALOG.to_a.to_h { |entry| {entry.code, entry} }

    def self.[](code : String) : ::JoobQ::ErrorCode
      INDEX[code]? || raise KeyError.new("Unknown JoobQ Pro error code: #{code}")
    end

    def self.[]?(code : String) : ::JoobQ::ErrorCode?
      INDEX[code]?
    end

    # Every code, ordered by code.
    def self.all : Array(::JoobQ::ErrorCode)
      CATALOG.to_a.sort_by!(&.code)
    end

    def self.to_json : String
      all.to_json
    end

    def self.to_json(io : IO) : Nil
      all.to_json(io)
    end
  end

  # Gives an exception class a diagnostic code: `joobq_pro_error_code "JQ-601"` in the class body. The message then
  # ends with ` [JQ-601] https://joobq.io/errors/JQ-601` exactly once; a subclass inherits the code unless it
  # declares its own. Constructors are untouched.
  module Coded
    macro joobq_pro_error_code(code)
      # A class method by another name: one named like the macro would shadow it in a subclass's body.
      def self.joobq_pro_error_code_entry : ::JoobQ::ErrorCode
        ::JoobQPro::ErrorCodes[{{ code }}]
      end
    end

    # The catalog entry of this error's class.
    def joobq_pro_error_code : ::JoobQ::ErrorCode
      self.class.joobq_pro_error_code_entry
    end

    def message : String?
      self.class.joobq_pro_error_code_entry.tag(super)
    end
  end
end
