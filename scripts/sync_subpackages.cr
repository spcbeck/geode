require "option_parser"
require "./sync_subpackages_lib"

mode = :remote
only_name : String? = nil
explicit_version : String? = nil
check_only = false
verify_only = false
shard_yml_path = "shard.yml"

OptionParser.parse do |parser|
  parser.banner = "Usage: crystal run scripts/sync_subpackages.cr -- [options]"

  parser.on("--remote", "Fetch latest stable tags from GitHub (default)") { mode = :remote }
  parser.on("--local", "Read versions from sibling ../<name>/shard.yml") { mode = :local }
  parser.on("--only NAME", "Restrict check/update to a single subpackage") { |name| only_name = name }
  parser.on("--version VER", "Explicit target version (requires --only)") { |ver| explicit_version = ver }
  parser.on("--check", "Check for updates without modifying shard.yml (exits 2 if updates available)") { check_only = true }
  parser.on("--dry-run", "Alias for --check") { check_only = true }
  parser.on("--verify", "Verify current shard.yml subpackage constraints are mutually compatible") { verify_only = true }
  parser.on("--shard-yml PATH", "Path to shard.yml (default: shard.yml)") { |path| shard_yml_path = path }
  parser.on("-h", "--help", "Show help") do
    puts parser
    exit 0
  end
end

if explicit_version && !only_name
  abort "Error: --version requires --only <name>"
end

all_deps = SyncSubpackages.load_subpackages(shard_yml_path)
if all_deps.empty?
  abort "Error: no spcbeck/* dependencies found in #{shard_yml_path}"
end

if target_name = only_name
  unless all_deps.any? { |dep| dep.name == target_name }
    abort "Error: subpackage '#{target_name}' not found among spcbeck/* dependencies in #{shard_yml_path}"
  end
end

tags_by_name = {} of String => Hash(SemanticVersion, String)
latest_versions = {} of String => SemanticVersion

all_deps.each do |dep|
  if verify_only || (only_name && dep.name != only_name)
    latest_versions[dep.name] = dep.current
    next
  end

  if ver = explicit_version
    latest_versions[dep.name] = SyncSubpackages.parse_constraint_version(ver)
  elsif mode == :local
    latest_versions[dep.name] = SyncSubpackages.fetch_local_version(dep.name, shard_yml_path)
  else
    tags = SyncSubpackages.fetch_remote_tags(dep.github)
    tags_by_name[dep.name] = tags
    latest_versions[dep.name] = tags.keys.max
  end
end

report = SyncSubpackages.resolve_compatible_updates(all_deps, latest_versions) do |dep, version|
  content = if mode == :local
              SyncSubpackages.fetch_local_shard_yml(dep.name, shard_yml_path)
            else
              SyncSubpackages.fetch_remote_shard_yml(dep.github, version, tags_by_name[dep.name]?)
            end
  SyncSubpackages.parse_spcbeck_constraints(content)
end

if verify_only
  if report.existing_conflicts.empty?
    puts "All #{all_deps.size} subpackage constraints are mutually compatible."
    exit 0
  else
    STDERR.puts "Error: incompatible subpackage constraints detected:"
    report.existing_conflicts.each { |conflict| STDERR.puts "  - #{conflict}" }
    exit 1
  end
end

unless report.existing_conflicts.empty?
  STDERR.puts "Warning: existing subpackage constraint conflicts detected:"
  report.existing_conflicts.each { |conflict| STDERR.puts "  - #{conflict}" }
end

display_results = if target_name = only_name
                    report.results.select { |res| res.dep.name == target_name }
                  else
                    report.results
                  end

updates = {} of String => SemanticVersion
display_results.each do |res|
  if res.updated?
    updates[res.dep.name] = res.selected
    label = check_only ? "update available" : "updated"
    puts "#{res.dep.name}: #{res.dep.current} -> #{res.selected} (#{label})"
  elsif res.held_back?
    puts "#{res.dep.name}: #{res.dep.current} -> #{res.latest} (held back: #{res.reasons.join("; ")})"
  else
    puts "#{res.dep.name}: #{res.dep.current} -> #{res.latest} (up to date)"
  end
end

if !check_only && !updates.empty?
  original = File.read(shard_yml_path)
  updated_content = SyncSubpackages.update_shard_yml_lines(original, updates)
  if updated_content == original
    abort "Error: failed to update version lines in #{shard_yml_path}"
  end
  File.write(shard_yml_path, updated_content)
end

SyncSubpackages.write_github_outputs(display_results)

if check_only && !updates.empty?
  exit 2
end
