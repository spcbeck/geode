require "option_parser"
require "process"
require "yaml"

def discover_watch_dirs(geode_root : String, override_path : String) : Array(String)
  dirs = [] of String
  geode_src = File.expand_path(File.join(geode_root, "src"))
  dirs << geode_src if Dir.exists?(geode_src)

  if File.exists?(override_path)
    doc = YAML.parse(File.read(override_path))
    if deps = doc["dependencies"]?.try(&.as_h?)
      deps.each_value do |val|
        if path_str = val.as_h?.try(&.["path"]?.try(&.as_s?))
          src_dir = File.expand_path(File.join(geode_root, path_str, "src"))
          dirs << src_dir if Dir.exists?(src_dir)
        end
      end
    end
  else
    %w[facet luster chime strata prism crystalline].each do |name|
      src_dir = File.expand_path(File.join(geode_root, "..", name, "src"))
      dirs << src_dir if Dir.exists?(src_dir)
    end
  end

  dirs.uniq
end

def snapshot_mtimes(dirs : Array(String)) : Hash(String, Int128)
  mtimes = {} of String => Int128
  dirs.each do |dir|
    Dir.glob(File.join(dir, "**", "*.cr")) do |path|
      begin
        mtimes[path] = File.info(path).modification_time.to_unix_ns
      rescue File::Error
        # Ignore transient/deleted files during scan
      end
    end
  end
  mtimes
end

def diff_snapshots(prev : Hash(String, Int128), curr : Hash(String, Int128)) : Array(String)
  changed = [] of String
  curr.each do |path, mtime|
    if prev[path]? != mtime
      changed << path
    end
  end
  prev.each_key do |path|
    unless curr.has_key?(path)
      changed << path
    end
  end
  changed.sort
end

def run_build(geode_root : String, release : Bool, override_exists : Bool) : Int32
  args = ["build"]
  args << "--release" if release
  args << "-Dexecution_context"

  env = override_exists ? {"SHARDS_OVERRIDE" => "shard.override.yml"} : nil
  started = Time.utc
  status = Process.run(
    "shards",
    args,
    env: env,
    chdir: geode_root,
    output: Process::Redirect::Inherit,
    error: Process::Redirect::Inherit
  )
  elapsed = (Time.utc - started).total_seconds.round(2)

  if status.success?
    puts "[geode-watch] Build succeeded in #{elapsed}s"
  else
    STDERR.puts "[geode-watch] Build failed (exit #{status.exit_code}) in #{elapsed}s"
  end
  status.exit_code
end

release = false
interval_ms = 500
dry_run = false
once = false

OptionParser.parse do |parser|
  parser.banner = "Usage: crystal run scripts/watch_dev.cr -- [options]"

  parser.on("--release", "Compile with --release") { release = true }
  parser.on("--interval-ms MS", "Polling interval in milliseconds (default: 500)") do |ms|
    interval_ms = ms.to_i
    abort "Error: --interval-ms must be > 0" if interval_ms <= 0
  end
  parser.on("--dry-run", "Print watched directories and build command, then exit") { dry_run = true }
  parser.on("--once", "Run one build and exit") { once = true }
  parser.on("-h", "--help", "Show help") do
    puts parser
    exit 0
  end
end

geode_root = Dir.current
override_path = File.join(geode_root, "shard.override.yml")
override_exists = File.exists?(override_path)
watch_dirs = discover_watch_dirs(geode_root, override_path)

build_cmd = String.build do |io|
  io << "SHARDS_OVERRIDE=shard.override.yml " if override_exists
  io << "shards build"
  io << " --release" if release
  io << " -Dexecution_context"
end

puts "[geode-watch] Build command: #{build_cmd}"
puts "[geode-watch] Watching #{watch_dirs.size} directories:"
watch_dirs.each { |d| puts "  - #{d}" }

exit 0 if dry_run

if once
  code = run_build(geode_root, release, override_exists)
  exit code
end

running = true
Signal::INT.trap do
  running = false
end
Signal::TERM.trap do
  running = false
end

prev = snapshot_mtimes(watch_dirs)
run_build(geode_root, release, override_exists)

puts "[geode-watch] Waiting for .cr changes (Ctrl-C to stop)..."
while running
  sleep(interval_ms.milliseconds)
  break unless running

  curr = snapshot_mtimes(watch_dirs)
  changed = diff_snapshots(prev, curr)
  next if changed.empty?

  puts "[geode-watch] Detected #{changed.size} change(s):"
  changed.first(10).each { |p| puts "  * #{p}" }
  puts "  * ... and #{changed.size - 10} more" if changed.size > 10

  run_build(geode_root, release, override_exists)
  prev = snapshot_mtimes(watch_dirs)
end

puts "\n[geode-watch] Stopped."
