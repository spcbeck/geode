require "http/client"
require "process"
require "semantic_version"
require "yaml"

module SyncSubpackages
  struct SubpackageDep
    getter name : String
    getter github : String
    getter current : SemanticVersion
    getter constraint : String

    def initialize(@name : String, @github : String, @current : SemanticVersion, @constraint : String = "")
    end
  end

  struct UpdateResult
    getter dep : SubpackageDep
    getter latest : SemanticVersion
    getter selected : SemanticVersion
    getter? updated : Bool
    getter? held_back : Bool
    getter reasons : Array(String)

    def initialize(
      @dep : SubpackageDep,
      @latest : SemanticVersion,
      @selected : SemanticVersion,
      @updated : Bool,
      @held_back : Bool,
      @reasons : Array(String) = [] of String,
    )
    end
  end

  struct ResolutionReport
    getter results : Array(UpdateResult)
    getter existing_conflicts : Array(String)

    def initialize(@results : Array(UpdateResult), @existing_conflicts : Array(String) = [] of String)
    end
  end

  def self.parse_constraint_version(raw : String) : SemanticVersion
    cleaned = raw.strip.sub(/^[~><=^!\s]+/, "").sub(/^v/, "")
    parse_padded_semver(cleaned)[0]
  end

  private def self.parse_padded_semver(raw : String) : Tuple(SemanticVersion, Int32)
    cleaned = raw.strip.sub(/^v/, "")
    core_and_rest = cleaned.split(/[-+]/, 2)
    core = core_and_rest[0]
    parts = core.split('.')
    segment_count = parts.size
    if segment_count == 1 && !core.empty?
      cleaned = "#{core}.0.0" + (core_and_rest.size > 1 ? cleaned[core.size..] : "")
    elsif segment_count == 2
      cleaned = "#{core}.0" + (core_and_rest.size > 1 ? cleaned[core.size..] : "")
    end
    {SemanticVersion.parse(cleaned), segment_count}
  end

  def self.satisfies_constraint?(version : SemanticVersion, constraint : String) : Bool
    clauses = constraint.split(',').map(&.strip).reject(&.empty?)
    return true if clauses.empty?

    clauses.all? do |clause|
      satisfies_clause?(version, clause)
    end
  end

  private def self.satisfies_clause?(version : SemanticVersion, clause : String) : Bool
    return true if clause == "*"

    if clause.starts_with?("~>")
      target_raw = clause[2..].strip
      lower, segments = parse_padded_semver(target_raw)
      upper = if segments >= 3
                SemanticVersion.new(lower.major, lower.minor + 1, 0)
              else
                SemanticVersion.new(lower.major + 1, 0, 0)
              end
      return version >= lower && version < upper
    end

    {">=", "<=", "!=", "==", ">", "<", "="}.each do |operator|
      next unless clause.starts_with?(operator)
      target, _ = parse_padded_semver(clause[operator.size..].strip)
      return compare_op(version, operator, target)
    end

    target, _ = parse_padded_semver(clause)
    version == target
  end

  private def self.compare_op(version : SemanticVersion, op : String, target : SemanticVersion) : Bool
    case op
    when ">="      then version >= target
    when "<="      then version <= target
    when "!="      then version != target
    when "==", "=" then version == target
    when ">"       then version > target
    when "<"       then version < target
    else                false
    end
  end

  def self.load_subpackages(shard_yml_path : String) : Array(SubpackageDep)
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

      result << SubpackageDep.new(name, github, parse_constraint_version(version_str), version_str)
    end
    result
  end

  def self.parse_spcbeck_constraints(shard_yml_content : String) : Hash(String, String)
    doc = YAML.parse(shard_yml_content)
    deps = doc["dependencies"]?
    result = {} of String => String
    return result unless deps

    deps.as_h.each do |key_any, val_any|
      name = key_any.as_s
      val_h = val_any.as_h?
      next unless val_h

      github = val_h["github"]?.try(&.as_s?)
      next unless github && github.starts_with?("spcbeck/")

      version_str = val_h["version"]?.try(&.as_s?)
      next unless version_str

      result[name] = version_str
    end
    result
  end

  def self.fetch_remote_tags(github : String) : Hash(SemanticVersion, String)
    url = "https://github.com/#{github}.git"
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    status = Process.run("git", ["ls-remote", "--tags", "--refs", url], output: stdout, error: stderr)
    unless status.success?
      abort "Error querying tags for #{github}: #{stderr.to_s.strip}"
    end

    tags = {} of SemanticVersion => String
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
      tags[sv] = tag
    end

    if tags.empty?
      abort "Error: no stable SemVer tags found for #{github}"
    end
    tags
  end

  def self.fetch_remote_latest(github : String) : SemanticVersion
    fetch_remote_tags(github).keys.max
  end

  def self.fetch_remote_shard_yml(
    github : String,
    version : SemanticVersion,
    tags : Hash(SemanticVersion, String)? = nil,
  ) : String
    candidates = [] of String
    if tag = tags.try(&.[version]?)
      candidates << tag
    end
    ["v#{version}", version.to_s].each do |candidate|
      candidates << candidate unless candidates.includes?(candidate)
    end

    last_status = 0
    candidates.each do |ref|
      url = "https://raw.githubusercontent.com/#{github}/#{ref}/shard.yml"
      response = HTTP::Client.get(url)
      return response.body if response.status_code == 200
      last_status = response.status_code
    end

    abort "Error fetching shard.yml for #{github}@#{version} (HTTP #{last_status})"
  end

  def self.fetch_local_shard_yml(name : String, shard_yml_path : String) : String
    geode_dir = File.dirname(File.expand_path(shard_yml_path))
    sibling_shard = File.expand_path(File.join(geode_dir, "..", name, "shard.yml"))
    unless File.exists?(sibling_shard)
      abort "Error: sibling shard.yml not found at #{sibling_shard}"
    end
    File.read(sibling_shard)
  end

  def self.fetch_local_version(name : String, shard_yml_path : String) : SemanticVersion
    doc = YAML.parse(fetch_local_shard_yml(name, shard_yml_path))
    version_str = doc["version"]?.try(&.as_s?)
    unless version_str
      abort "Error: missing version in sibling #{name}/shard.yml"
    end
    parse_constraint_version(version_str)
  end

  def self.resolve_compatible_updates(
    all_deps : Array(SubpackageDep),
    latest_versions : Hash(String, SemanticVersion),
    &fetch_constraints : (SubpackageDep, SemanticVersion) -> Hash(String, String)
  ) : ResolutionReport
    dep_by_name = {} of String => SubpackageDep
    selected = {} of String => SemanticVersion
    all_deps.each do |dep|
      dep_by_name[dep.name] = dep
      latest = latest_versions[dep.name]? || dep.current
      selected[dep.name] = latest > dep.current ? latest : dep.current
    end

    reasons_by_name = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
    constraints_cache = {} of Tuple(String, SemanticVersion) => Hash(String, String)

    loop do
      pending_holdbacks = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }

      all_deps.each do |dep|
        ver = selected[dep.name]
        constraints = constraints_cache[{dep.name, ver}] ||= fetch_constraints.call(dep, ver)

        constraints.each do |target_name, constraint_str|
          target_dep = dep_by_name[target_name]?
          next unless target_dep

          target_ver = selected[target_name]
          next if satisfies_constraint?(target_ver, constraint_str)

          dep_bumped = ver > dep.current
          target_bumped = target_ver > target_dep.current

          if target_bumped && (!dep_bumped || satisfies_constraint?(target_dep.current, constraint_str))
            pending_holdbacks[target_name] << "blocked by #{dep.name} #{ver} (requires #{target_name} #{constraint_str})"
          elsif dep_bumped
            pending_holdbacks[dep.name] << "requires #{target_name} #{constraint_str} (selected #{target_name} #{target_ver})"
          end
        end
      end

      break if pending_holdbacks.empty?

      pending_holdbacks.each do |name, new_reasons|
        selected[name] = dep_by_name[name].current
        existing = reasons_by_name[name]
        new_reasons.each do |reason|
          existing << reason unless existing.includes?(reason)
        end
      end
    end

    existing_conflicts = [] of String
    all_deps.each do |dep|
      ver = selected[dep.name]
      constraints = constraints_cache[{dep.name, ver}] ||= fetch_constraints.call(dep, ver)
      constraints.each do |target_name, constraint_str|
        target_dep = dep_by_name[target_name]?
        next unless target_dep

        target_ver = selected[target_name]
        unless satisfies_constraint?(target_ver, constraint_str)
          conflict = "#{dep.name} #{ver} requires #{target_name} #{constraint_str} (current #{target_name} #{target_ver})"
          existing_conflicts << conflict unless existing_conflicts.includes?(conflict)
        end
      end
    end

    results = all_deps.map do |dep|
      latest = latest_versions[dep.name]? || dep.current
      sel = selected[dep.name]
      updated = sel > dep.current
      held_back = latest > dep.current && sel == dep.current
      reasons = held_back ? reasons_by_name[dep.name].sort : [] of String
      UpdateResult.new(dep, latest, sel, updated, held_back, reasons)
    end

    ResolutionReport.new(results, existing_conflicts)
  end

  def self.update_shard_yml_lines(content : String, updates : Hash(String, SemanticVersion)) : String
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
            line = line.sub(/^(\s*version:\s*["']?~>\s*)[^\s"']+(['"]?)/) do |_, match_data|
              "#{match_data[1]}#{target}#{match_data[2]}"
            end
          end
        end
      end

      line
    end

    updated_lines.join
  end

  def self.write_github_outputs(results : Array(UpdateResult))
    output_path = ENV["GITHUB_OUTPUT"]?
    return if output_path.nil? || output_path.empty?

    updated_results = results.select(&.updated?)
    held_back_results = results.select(&.held_back?)
    changed = !updated_results.empty?
    held_back_summary = held_back_results.map do |res|
      "#{res.dep.name} #{res.latest} (#{res.reasons.join("; ")})"
    end.join(", ")

    File.open(output_path, "a") do |io|
      io.puts "changed=#{changed}"
      io.puts "held_back=#{held_back_summary}"
      if changed
        summary = updated_results.map { |res| "#{res.dep.name} #{res.selected}" }.join(", ")
        io.puts "summary=#{summary}"
        io.puts "pr_title=chore(deps): bump #{summary}"
        io.puts "pr_body<<EOF"
        io.puts "Automated update of `geode` subpackage constraints in `shard.yml`."
        io.puts ""
        io.puts "| Shard | Previous | Latest | Repo |"
        io.puts "| :--- | :--- | :--- | :--- |"
        updated_results.each do |res|
          io.puts "| `#{res.dep.name}` | `#{res.dep.current}` | `#{res.selected}` | [#{res.dep.github}](https://github.com/#{res.dep.github}) |"
        end
        unless held_back_results.empty?
          io.puts ""
          io.puts "### Held back"
          io.puts ""
          io.puts "| Shard | Current | Latest | Reason |"
          io.puts "| :--- | :--- | :--- | :--- |"
          held_back_results.each do |res|
            io.puts "| `#{res.dep.name}` | `#{res.dep.current}` | `#{res.latest}` | #{res.reasons.join("; ")} |"
          end
        end
        io.puts "EOF"
      else
        io.puts "summary="
        io.puts "pr_title="
      end
    end
  end
end
