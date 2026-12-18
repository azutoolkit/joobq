require "file_utils"

# Type-checks the ```crystal blocks that scripts/check_docs.py does not run: README.md's, and the
# `<!-- illustrative: ... -->` blocks of docs/. Each is compiled with `--no-codegen` after a prelude
# (`require "joobq"`, the job classes the examples name, the variables they assume).
#
#     crystal run scripts/check_docs_types.cr -- README.md $(find docs -name '*.md')
#
# Left out: JoobQ Pro blocks (`<!-- illustrative: Pro: ... -->`, or ones naming the shard: it is not
# in this repository) and blocks with `<!-- skip: reason -->` on the line before the fence.
module DocsTypes
  record Snippet, file : String, line : Int32, source : String

  FENCE_OPEN = /\A```crystal(\s.*)?\z/
  WORKERS    = 4
  PRO        = /JoobQPro|joobq_pro/

  # The job classes the examples enqueue without defining them: name => {queue, constructor}.
  JOBS = {
    "EmailJob"             => {"default", "@email_address : String = \"x\""},
    "PriorityJob"          => {"priority", ""},
    "Job1"                 => {"single", ""},
    "ExampleJob"           => {"example", "@x : Int32 = 0, @message : String = \"\""},
    "FailJob"              => {"failures", ""},
    "ProcessOrderJob"      => {"orders", "@order_id : Int64 = 0_i64"},
    "SendPasswordResetJob" => {"emails-urgent", ""},
    "SendNewsletterJob"    => {"emails-bulk", ""},
  }

  # Variables and methods the examples use without defining them.
  ASSUMED = {
    "job_id" => %(UUID.random.to_s),
    "job1"   => "EmailJob.new",
    "job2"   => "EmailJob.new",
    "job3"   => "EmailJob.new",
  }

  def self.snippets(file : String, readme : Bool) : Array(Snippet)
    found = [] of Snippet
    lines = File.read_lines(file)
    index = 0
    while index < lines.size
      if lines[index].matches?(FENCE_OPEN)
        marker = index > 0 ? lines[index - 1].strip : ""
        wanted = (readme && !marker.starts_with?("<!-- example:")) || marker.starts_with?("<!-- illustrative:")
        wanted = false if marker.starts_with?("<!-- skip") || marker.starts_with?("<!-- illustrative: Pro:")
        start = index + 1
        index += 1
        body = [] of String
        while index < lines.size && lines[index].strip != "```"
          body << lines[index]
          index += 1
        end
        source = body.join('\n') + "\n"
        found << Snippet.new(file, start + 1, source) if wanted && !source.matches?(PRO)
      end
      index += 1
    end
    found
  end

  def self.prelude(snippet : Snippet) : String
    source = snippet.source
    String.build do |io|
      io << %(require "joobq"\nrequire "uuid"\n)
      JOBS.each do |name, (queue, args)|
        next unless source.matches?(/\b#{name}\b/)
        next if source.matches?(/(struct|class) #{name}\b/)
        io << "struct #{name}\n  include JoobQ::Job\n  @queue = #{queue.inspect}\n"
        io << "  def initialize(#{args})\n  end\n\n  def perform\n  end\nend\n"
      end
      io << "def charge(token : String); end\n" if source.includes?("charge(")
      ASSUMED.each do |name, definition|
        io << name << " = " << definition << "\n" if source.matches?(/\b#{name}\b/) && !source.matches?(/\b#{name}\s*=[^=]/)
      end
    end
  end

  # Returns nil when the snippet compiles, otherwise the compiler's first error line.
  def self.failure(snippet : Snippet, dir : String, id : Int32) : String?
    path = File.join(dir, "snippet_#{id}.cr")
    # A block that requires something of the application's (its initializer) gets the prelude instead.
    body = snippet.source.gsub(/^require "\.[^"]*"\n/m, "")
    File.write(path, prelude(snippet) + body)
    error = IO::Memory.new
    status = Process.run("crystal", ["build", "--no-codegen", "--no-color", path], error: error, output: Process::Redirect::Close)
    return if status.success?
    error.to_s.lines.find(&.starts_with?("Error")) || error.to_s.lines.first? || "compile failed"
  end

  def self.run(files : Array(String)) : Int32
    root = Dir.current
    dir = File.tempname("joobq-docs-types")
    Dir.mkdir_p(dir)
    File.symlink(root, File.join(dir, "joobq"))
    ENV["CRYSTAL_PATH"] = "#{dir}:#{File.join(root, "lib")}:#{`crystal env CRYSTAL_PATH`.strip}"
    all = files.flat_map { |file| snippets(file, File.basename(file) == "README.md") }

    results = Channel({Snippet, String?}).new
    queue = Channel({Snippet, Int32}).new
    WORKERS.times do
      spawn do
        while job = queue.receive?
          snippet, id = job
          results.send({snippet, failure(snippet, dir, id)})
        end
      end
    end
    spawn do
      all.each_with_index { |snippet, id| queue.send({snippet, id}) }
      queue.close
    end

    failed = all.compact_map do
      snippet, error = results.receive
      next unless error
      puts "#{snippet.file}:#{snippet.line}: #{error}"
      snippet
    end
    puts "#{all.size} snippets checked, #{failed.size} failed"
    failed.empty? ? 0 : 1
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end

exit DocsTypes.run(ARGV.to_a)
