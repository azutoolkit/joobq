# An application that configures `Log` itself and then loads JoobQ. Prints whether its backend still receives
# what it logs (see spec/log_setup_spec.cr).
require "log"

APP_BACKEND = Log::MemoryBackend.new
Log.setup(:debug, APP_BACKEND)

require "../../src/joobq"

Log.for("app").debug { "after joobq" }
puts "KEPT=#{APP_BACKEND.entries.any? { |entry| entry.message == "after joobq" }}"
