require "../src/joobq_pro"

{% unless flag?(:preview_mt) && !flag?(:execution_context) %}
  Fiber::ExecutionContext.default.resize(ENV.fetch("CRYSTAL_WORKERS", "4").to_i)
{% end %}
Log.setup(:warn)
mode = ENV.fetch("BENCH_MODE", "canonical")
raise "invalid mode" unless {"canonical", "pending_batch", "terminal_batch", "journal"}.includes?(mode)
store = JoobQ::RedisStore.new(url: ENV.fetch("JOOBQ_SPEC_TLS_REDIS_URL"),
  ca_file: ENV.fetch("JOOBQ_SPEC_TLS_CA_FILE"), pool_size: 16)
JoobQ.config.store = store
runtime = JoobQ::Delivery::Runtime.new(store, "review-#{UUID.random}")
ledger = runtime.register("work") { |_, _| JoobQ::Delivery::Outcome.new }
batches = JoobQPro::Durable::Batches.new(runtime)
nested = JSON.parse(Array.new(32) { |i| {z: [i.to_i64, 1.0, "☃\n" * 16], a: {nested: i, text: "x" * 128}} }.to_json)
expected = JoobQPro::Durable::UniqueJobs.canonical(nested)
iterations = mode == "canonical" ? 5_000 : (mode == "journal" ? 500 : 20)
doc = batches.create("batch")
100.times { |i| doc.members[i.to_s] = JoobQPro::Durable::Dispatch.new("work", "x" * 1024) }
old = batches.journal.read("batch").not_nil![1]
doc.sealed = true
raise "journal setup conflict" unless batches.journal.write("batch", doc, old)
batches.reconcile_one("batch")
if mode == "terminal_batch"
  100.times do
    claim = ledger.claim("fixture") || raise "missing fixture claim"
    raise "settlement failed" unless ledger.settle(claim, JoobQ::Delivery::State::Completed).applied?
  end
  batches.reconcile_one("batch")
end
journal_raw = batches.journal.read("batch").not_nil![1]
commands_before = store.redis.info("stats")["total_commands_processed"].to_i64
before = GC.stats.total_bytes
started = Time.instant
iterations.times do
  case mode
  when "canonical"
    raise "canonical bytes changed" unless JoobQPro::Durable::UniqueJobs.canonical(nested) == expected
  when "pending_batch", "terminal_batch"
    batches.reconcile_one("batch")
  when "journal"
    raise "journal CAS failed" unless batches.journal.write("batch", doc, journal_raw)
    journal_raw = doc.to_json
  end
end
elapsed = Time.instant - started
allocated = GC.stats.total_bytes - before
commands = store.redis.info("stats")["total_commands_processed"].to_i64 - commands_before - 1
snapshot = batches.snapshot("batch")
raise "membership lost" unless snapshot.members.size == 100
if mode == "terminal_batch"
  raise "terminal projection lost" unless snapshot.completed == 100 && snapshot.complete?
else
  raise "invented completion" unless snapshot.completed == 0
end
raise "receipts lost" unless store.redis.hlen(ledger.records_key) == 100
puts({mode: mode, iterations: iterations, members: 100, verified: true,
      workers: ENV.fetch("CRYSTAL_WORKERS", "4"), compiler: Crystal::VERSION,
      tls: true, appendfsync: "always", elapsed_seconds: elapsed.total_seconds,
      operations_per_second: iterations / elapsed.total_seconds,
      allocated_bytes_per_operation: allocated / iterations,
      redis_commands_per_operation: commands / iterations}.to_json)
runtime.stop
store.close
