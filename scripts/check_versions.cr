# Fails when the README or the docs pin this shard, or claim a Crystal version, that disagrees with shard.yml.
#
#     crystal run scripts/check_versions.cr
#     crystal run scripts/check_versions.cr -- --repo azu README.md docs
#
# Two rules, read from shard.yml so the docs cannot drift as releases go by:
#
# - A dependency entry for this shard (`github: azutoolkit/<repo>` followed by a `version:` line) must name the
#   current major and minor version: `~> 1.6.0` and `= 1.6.2` pass while shard.yml says 1.6.x, `= 1.5.2` does
#   not. A two-part `~> 1.4` passes while the major version is the same, and a `>=` constraint passes when it is
#   not above the current version.
# - Prose that states the Crystal floor ("Crystal 1.22.1 or newer", "Crystal 1.22+", "Crystal 1.22 or later")
#   must state the `crystal:` floor of shard.yml, to the precision it is written in. Text inside code fences is
#   not prose and is not checked.
#
# The same file is copied into each Azu Toolkit repository; only REPO differs.

REPO = "joobq"

def numbers(text : String) : Array(Int32)
  text.split('.').map(&.to_i)
end

def same_prefix?(claim : Array(Int32), actual : Array(Int32)) : Bool
  claim.each_with_index.all? { |part, index| actual.fetch(index, 0) == part }
end

def compare(left : Array(Int32), right : Array(Int32)) : Int32
  {left.size, right.size}.max.times do |index|
    order = left.fetch(index, 0) <=> right.fetch(index, 0)
    return order unless order.zero?
  end
  0
end

args = ARGV.to_a
repo = REPO
if position = args.index("--repo")
  repo = args[position + 1]? || abort("--repo expects a repository name")
  args.delete_at(position, 2)
end
targets = args.empty? ? ["README.md", "docs"] : args

shard = File.read("shard.yml")
version = shard[/^version:\s*["']?([\d.]+)/m, 1]? || abort("shard.yml has no version")
floor = shard[/^crystal:\s*["']?\s*>=\s*([\d.]+)/m, 1]? || abort("shard.yml has no crystal: \">= x\" floor")
current = numbers(version)
crystal = numbers(floor)

files = targets.flat_map do |target|
  if Dir.exists?(target)
    Dir.glob(File.join(target, "**", "*.md")).sort!
  elsif File.exists?(target)
    [target]
  else
    [] of String
  end
end

pin = /github:\s*azutoolkit\/#{Regex.escape(repo)}\s*$/
constraint = /^\s*version:\s*["']?\s*(~>|>=|=|<=|<|>)?\s*([\d.]+)/
claim = /\bCrystal\s+(?:>=\s*)?(\d+\.\d+(?:\.\d+)?)(?:\+|\s+or\s+(?:newer|later))/

problems = [] of String
files.each do |file|
  lines = File.read_lines(file)
  fence = false
  lines.each_with_index do |line, index|
    fence = !fence if line.lstrip.starts_with?("```")
    if line =~ pin
      lines[index + 1, 2].each_with_index do |following, offset|
        next unless match = following.match(constraint)
        operator, value = match[1]? || "=", numbers(match[2])
        ok = case operator
             when ">=", ">" then compare(value, current) <= 0
             when "<", "<=" then compare(value, current) > 0
             when "~>"
               # `~> 1.0` allows any 1.x; `~> 1.6.0` allows 1.6.x only.
               value.size == 2 ? value[0] == current[0] && compare(value, current) <= 0 : value[0, 2] == current[0, 2]
             else
               value[0, 2] == current[0, 2]
             end
        problems << "#{file}:#{index + offset + 2}: pins #{repo} #{operator} #{match[2]}, but shard.yml is #{version}" unless ok
        break
      end
    end
    next if fence
    line.scan(claim) do |found|
      stated = numbers(found[1])
      next if same_prefix?(stated, crystal)
      problems << "#{file}:#{index + 1}: says Crystal #{found[1]}, but shard.yml requires >= #{floor}"
    end
  end
end

if problems.empty?
  puts "versions: #{files.size} files agree with shard.yml (#{repo} #{version}, Crystal >= #{floor})"
else
  STDERR.puts problems.join("\n")
  STDERR.puts "versions: #{problems.size} disagreement(s) with shard.yml"
  exit 1
end
