require "option_parser"
require "process"
require "semantic_version"
require "yaml"

struct SubpackageDep
  getter name : String
  getter github : String
  getter current : SemanticVersion

  def initialize(@name : String, @github : String, @current : SemanticVersion)
  end
end

struct UpdateResult
  getter dep : SubpackageDep
  getter latest : SemanticVersion
  getter updated : Bool

  def initialize(@dep : SubpackageDep, @latest : SemanticVersion, @updated : Bool)
  end
end

def parse_constraint_version(raw : String) : SemanticVersion
  cleaned = raw.strip.sub(/^[~><=^v\s]+/, "")
  SemanticVersion.parse(cleaned)
end

def load_subpackages(shard_yml_path : String) : Array(SubpackageDep)
  unless File.exists?(shard_yml_path)
    abort "Error: #{shard_yml_path} not found"
  end

  doc = YAML.parse(File.read(shard_yml_path))
  deps = doc["dependencies"]?
  return [] of SubpackageDep unless deps

  result = [] of SubpackageDep
  deps.as_h.each do |key_any, val_any|
    name = key_any.as_s
    val_h = val_any.as_h?
    next unless val_h

    github = val_h["github"]?.try(&.as_s?)
    next unless github && github.starts_with?("spcbeck/")

    version_str = val_h["version"]?.try(&.as_s?)
    next unless version_str

    result << SubpackageDep.new(name, github, parse_constraint_version(version_str))
  end
  result
end

def fetch_remote_latest(github : String) : SemanticVersion
  url = "https://github.com/#{github}.git"
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run("git", ["ls-remote", "--tags", "--refs", url], output: stdout, error: stderr)
  unless status.success?
    abort "Error querying tags for #{github}: #{stderr.to_s.strip}"
  end

  versions = [] of SemanticVersion
  stdout.to_s.each_line do |line|
    parts = line.split('\t')
    next unless parts.size == 2
    ref = parts[1].strip
    next unless ref.starts_with?("refs/tags/")
    tag = ref.lchop("refs/tags/")
    ver_str = tag.starts_with?("v") ? tag[1..] : tag
    sv = SemanticVersion.parse?(ver_str)
    next unless sv
    next unless sv.prerelease.identifiers.empty?
    versions << sv
  end

  latest = versions.max?
  unless latest
    abort "Error: no stable SemVer tags found for #{github}"
  end
  latest
end

def fetch_local_version(name : String, shard_yml_path : String) : SemanticVersion
  geode_dir = File.dirname(File.expand_path(shard_yml_path))
  sibling_shard = File.expand_path(File.join(geode_dir, "..", name, "shard.yml"))
  unless File.exists?(sibling_shard)
    abort "Error: sibling shard.yml not found at #{sibling_shard}"
  end

  doc = YAML.parse(File.read(sibling_shard))
  version_str = doc["version"]?.try(&.as_s?)
  unless version_str
    abort "Error: missing version in #{sibling_shard}"
  end
  parse_constraint_version(version_str)
end

def update_shard_yml_lines(content : String, updates : Hash(String, SemanticVersion)) : String
  return content if updates.empty?

  lines = content.lines(chomp: false)
  in_dependencies = false
  current_dep : String? = nil
  dep_indent : Int32? = nil

  updated_lines = lines.map do |line|
    stripped = line.lstrip
    indent = line.size - stripped.size

    if !stripped.empty? && !stripped.starts_with?('#')
      if indent == 0
        in_dependencies = stripped.starts_with?("dependencies:")
        current_dep = nil
        dep_indent = nil
      elsif in_dependencies
        if dep_indent.nil? || indent <= dep_indent
          if match = stripped.match(/^([A-Za-z0-9_-]+):\s*(?:#.*)?$/)
            current_dep = match[1]
            dep_indent = indent
          else
            current_dep = nil
          end
        elsif (dep = current_dep) && updates.has_key?(dep) && stripped.starts_with?("version:")
          target = updates[dep]
          line = line.sub(/^(\s*version:\s*["']?~>\s*)[^\s"']+(['"]?)/) do |_, m|
            "#{m[1]}#{target}#{m[2]}"
          end
        end
      end
    end

    line
  end

  updated_lines.join
end

def write_github_outputs(results : Array(UpdateResult))
  output_path = ENV["GITHUB_OUTPUT"]?
  return unless output_path && !output_path.empty?

  updated_results = results.select(&.updated)
  changed = !updated_results.empty?

  File.open(output_path, "a") do |io|
    io.puts "changed=#{changed}"
    if changed
      summary = updated_results.map { |r| "#{r.dep.name} #{r.latest}" }.join(", ")
      io.puts "summary=#{summary}"
      io.puts "pr_title=chore(deps): bump #{summary}"
      io.puts "pr_body<<EOF"
      io.puts "Automated update of `geode` subpackage constraints in `shard.yml`."
      io.puts ""
      io.puts "| Shard | Previous | Latest | Repo |"
      io.puts "| :--- | :--- | :--- | :--- |"
      updated_results.each do |r|
        io.puts "| `#{r.dep.name}` | `#{r.dep.current}` | `#{r.latest}` | [#{r.dep.github}](https://github.com/#{r.dep.github}) |"
      end
      io.puts "EOF"
    else
      io.puts "summary="
      io.puts "pr_title="
    end
  end
end

mode = :remote
only_name : String? = nil
explicit_version : String? = nil
check_only = false
shard_yml_path = "shard.yml"

OptionParser.parse do |parser|
  parser.banner = "Usage: crystal run scripts/sync_subpackages.cr -- [options]"

  parser.on("--remote", "Fetch latest stable tags from GitHub (default)") { mode = :remote }
  parser.on("--local", "Read versions from sibling ../<name>/shard.yml") { mode = :local }
  parser.on("--only NAME", "Restrict check/update to a single subpackage") { |name| only_name = name }
  parser.on("--version VER", "Explicit target version (requires --only)") { |ver| explicit_version = ver }
  parser.on("--check", "Check for updates without modifying shard.yml (exits 2 if updates available)") { check_only = true }
  parser.on("--dry-run", "Alias for --check") { check_only = true }
  parser.on("--shard-yml PATH", "Path to shard.yml (default: shard.yml)") { |path| shard_yml_path = path }
  parser.on("-h", "--help", "Show help") do
    puts parser
    exit 0
  end
end

if explicit_version && !only_name
  abort "Error: --version requires --only <name>"
end

deps = load_subpackages(shard_yml_path)
if deps.empty?
  abort "Error: no spcbeck/* dependencies found in #{shard_yml_path}"
end

if target_name = only_name
  deps = deps.select { |d| d.name == target_name }
  if deps.empty?
    abort "Error: subpackage '#{target_name}' not found among spcbeck/* dependencies in #{shard_yml_path}"
  end
end

results = deps.map do |dep|
  latest = if ver = explicit_version
             parse_constraint_version(ver)
           elsif mode == :local
             fetch_local_version(dep.name, shard_yml_path)
           else
             fetch_remote_latest(dep.github)
           end

  updated = latest > dep.current
  UpdateResult.new(dep, latest, updated)
end

updates = {} of String => SemanticVersion
results.each do |r|
  if r.updated
    updates[r.dep.name] = r.latest
    label = check_only ? "update available" : "updated"
    puts "#{r.dep.name}: #{r.dep.current} -> #{r.latest} (#{label})"
  else
    puts "#{r.dep.name}: #{r.dep.current} -> #{r.latest} (up to date)"
  end
end

if !check_only && !updates.empty?
  original = File.read(shard_yml_path)
  updated_content = update_shard_yml_lines(original, updates)
  if updated_content == original
    abort "Error: failed to update version lines in #{shard_yml_path}"
  end
  File.write(shard_yml_path, updated_content)
end

write_github_outputs(results)

if check_only && !updates.empty?
  exit 2
end
