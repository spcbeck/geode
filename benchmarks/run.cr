require "compress/zlib"
require "digest/crc32"
require "file_utils"
require "json"
require "option_parser"
require "process"
require "system"

module BenchRunner
  record RunSample,
    wall_ms : Float64,
    peak_rss_mb : Float64

  record BenchResult,
    tier : String,
    group : String,
    label : String,
    tool : String,
    mode : String,
    jobs : Int32,
    runs : Int32,
    median_ms : Float64,
    mean_ms : Float64,
    min_ms : Float64,
    max_ms : Float64,
    peak_rss_mb : Float64,
    output_files : Int32,
    output_bytes : Int64,
    note : String = ""

  record SkippedTool,
    name : String,
    tier : String,
    install_hint : String

  class Runner
    getter scale : String
    getter warmup : Int32
    getter runs : Int32
    getter jobs : Int32
    getter tiers : Set(Int32)
    getter geode_bin : String
    getter corpus_dir : String
    getter results_dir : String
    getter regenerate : Bool
    getter use_hyperfine : Bool

    @results = [] of BenchResult
    @skipped = [] of SkippedTool
    @mutation_seq = 0_i64
    @has_usr_time : Bool
    @is_macos : Bool

    def initialize(
      @scale : String,
      @warmup : Int32,
      @runs : Int32,
      @jobs : Int32,
      @tiers : Set(Int32),
      @geode_bin : String,
      @corpus_dir : String,
      @results_dir : String,
      @regenerate : Bool,
      @use_hyperfine : Bool,
    )
      @has_usr_time = File::Info.executable?("/usr/bin/time")
      @is_macos = {% if flag?(:darwin) %} true {% else %} false {% end %}
    end

    def run_all : Nil
      ensure_corpus!
      meta = JSON.parse(File.read(File.join(@corpus_dir, "corpus_meta.json")))
      FileUtils.mkdir_p(@results_dir)

      puts "==> Running geode benchmark suite (scale=#{@scale}, jobs=#{@jobs}, warmup=#{@warmup}, runs=#{@runs})"

      run_tier1 if @tiers.includes?(1)
      run_tier2(meta) if @tiers.includes?(2)
      run_tier3 if @tiers.includes?(3)

      write_reports(meta)
    end

    private def ensure_corpus! : Nil
      meta_path = File.join(@corpus_dir, "corpus_meta.json")
      needs_gen = @regenerate || !File.exists?(meta_path)
      if !needs_gen
        begin
          existing = JSON.parse(File.read(meta_path))
          needs_gen = existing["scale"]?.try(&.as_s) != @scale
        rescue
          needs_gen = true
        end
      end

      return unless needs_gen

      puts "==> Generating '#{@scale}' corpus at #{@corpus_dir}..."
      gen_script = File.expand_path("generate_corpus.cr", __DIR__)
      status = Process.run(
        "crystal",
        ["run", "--release", gen_script, "--", "--scale", @scale, "--dir", @corpus_dir],
        output: Process::Redirect::Inherit,
        error: Process::Redirect::Inherit
      )
      raise "Failed to generate corpus (exit=#{status.exit_code})" unless status.success?
    end

    private def which(cmd : String) : String?
      Process.find_executable(cmd)
    end

    private def measure_exec(
      cmd : String,
      args : Array(String),
      chdir : String? = nil,
    ) : RunSample
      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      actual_cmd = cmd
      actual_args = args
      if @has_usr_time
        actual_cmd = "/usr/bin/time"
        time_flag = @is_macos ? "-l" : "-v"
        actual_args = [time_flag, cmd] + args
      end

      t0 = Time.instant
      status = Process.run(
        actual_cmd,
        actual_args,
        chdir: chdir,
        output: stdout_io,
        error: stderr_io
      )
      wall_ms = (Time.instant - t0).total_milliseconds

      err_str = stderr_io.to_s
      unless status.success?
        out_str = stdout_io.to_s
        raise "Benchmark command failed (exit #{status.exit_code}): #{cmd} #{args.join(" ")}\n--- stdout ---\n#{out_str[0, Math.min(out_str.size, 800)]}\n--- stderr ---\n#{err_str[0, Math.min(err_str.size, 1200)]}"
      end

      rss_mb = parse_rss_mb(err_str)
      RunSample.new(wall_ms: wall_ms, peak_rss_mb: rss_mb)
    end

    private def parse_rss_mb(stderr_text : String) : Float64
      if @is_macos
        if m = stderr_text.match(/^\s*(\d+)\s+maximum resident set size/m)
          return m[1].to_f64 / (1024.0 * 1024.0)
        end
      else
        if m = stderr_text.match(/Maximum resident set size \(kbytes\):\s*(\d+)/)
          return m[1].to_f64 / 1024.0
        end
      end
      0.0
    end

    private def benchmark_case(
      tier : String,
      group : String,
      label : String,
      tool : String,
      mode : String,
      jobs : Int32,
      cmd : String,
      args : Array(String),
      output_dir : String,
      chdir : String? = nil,
      note : String = "",
      &prepare : -> Nil
    ) : BenchResult
      puts "  [#{tier}] #{label} (#{mode}, -j #{jobs})..."

      @warmup.times do
        prepare.call
        measure_exec(cmd, args, chdir: chdir)
      end

      samples = [] of RunSample
      @runs.times do
        prepare.call
        samples << measure_exec(cmd, args, chdir: chdir)
      end

      walls = samples.map(&.wall_ms).sort
      rss_vals = samples.map(&.peak_rss_mb).sort
      median_ms = median(walls)
      mean_ms = walls.sum / walls.size.to_f64
      min_ms = walls.first
      max_ms = walls.last
      peak_rss_mb = median(rss_vals)

      files, bytes = dir_stats(output_dir)

      res = BenchResult.new(
        tier: tier,
        group: group,
        label: label,
        tool: tool,
        mode: mode,
        jobs: jobs,
        runs: @runs,
        median_ms: median_ms,
        mean_ms: mean_ms,
        min_ms: min_ms,
        max_ms: max_ms,
        peak_rss_mb: peak_rss_mb,
        output_files: files,
        output_bytes: bytes,
        note: note
      )
      @results << res
      res
    end

    private def median(sorted : Array(Float64)) : Float64
      return 0.0 if sorted.empty?
      mid = sorted.size // 2
      if sorted.size.odd?
        sorted[mid]
      else
        (sorted[mid - 1] + sorted[mid]) / 2.0
      end
    end

    private def dir_stats(dir : String) : {Int32, Int64}
      return {0, 0_i64} unless Dir.exists?(dir)
      count = 0
      bytes = 0_i64
      Dir.glob(File.join(dir, "**", "*")).each do |p|
        if File.file?(p)
          count += 1
          bytes += File.size(p)
        end
      end
      {count, bytes}
    end

    private def next_future_time : Time
      @mutation_seq += 1
      Time.utc + (@mutation_seq * 2 + 2).seconds
    end

    private def mutate_orch_subset!(percent_count : Int32) : Nil
      t = next_future_time
      files = Dir.glob(File.join(@corpus_dir, "src", "orch_raw", "*.txt")).sort!
      count = Math.min(percent_count, files.size)
      count.times do |i|
        path = files[i]
        content = String.build(4096) do |sb|
          sb << "id=#{i} seq=#{@mutation_seq}\n"
          40.times { |line| sb << line << ":geode-bench-mutated-" << @mutation_seq << '\n' }
        end
        File.write(path, content)
        File.utime(t, t, path)
      end
    end

    private def mutate_domain_subset! : Nil
      t = next_future_time
      # Mutate 1 UI sprite PNG (valid PNG) + 1 WAV file (valid PCM sample tweak)
      ui_path = File.join(@corpus_dir, "src", "sprites", "ui", "ui_000.png")
      if File.exists?(ui_path)
        write_valid_mutated_png(ui_path, 64, 64, @mutation_seq.to_i)
        File.utime(t, t, ui_path)
      end

      wav_path = File.join(@corpus_dir, "src", "audio", "sfx", "sfx_000.wav")
      if File.exists?(wav_path)
        raw = File.read(wav_path).to_slice.dup
        if raw.size > 48
          raw[44] = (raw[44] ^ 0x03_u8)
          raw[46] = (raw[46] ^ 0x05_u8)
          File.write(wav_path, raw)
          File.utime(t, t, wav_path)
        end
      end
    end

    private def write_valid_mutated_png(path : String, width : Int32, height : Int32, seq : Int32) : Nil
      stride = width * 4
      raw = Bytes.new(height * (1 + stride), 0_u8)
      margin = 8
      r_val = ((50 + seq * 37) % 200 + 30).to_u8
      g_val = ((90 + seq * 53) % 200 + 30).to_u8
      b_val = ((130 + seq * 71) % 200 + 30).to_u8

      height.times do |y|
        row_off = y * (1 + stride)
        raw[row_off] = 0_u8
        next if y < margin || y >= height - margin
        width.times do |x|
          next if x < margin || x >= width - margin
          off = row_off + 1 + x * 4
          raw[off] = r_val
          raw[off + 1] = g_val
          raw[off + 2] = b_val
          raw[off + 3] = 255_u8
        end
      end

      compressed = IO::Memory.new
      Compress::Zlib::Writer.open(compressed) { |z| z.write(raw) }
      idat = compressed.to_slice

      File.open(path, "wb") do |io|
        io.write(Bytes[137, 80, 78, 71, 13, 10, 26, 10])
        ihdr = IO::Memory.new(13)
        ihdr.write_bytes(width.to_u32, IO::ByteFormat::BigEndian)
        ihdr.write_bytes(height.to_u32, IO::ByteFormat::BigEndian)
        ihdr.write_byte(8_u8)
        ihdr.write_byte(6_u8)
        ihdr.write_byte(0_u8)
        ihdr.write_byte(0_u8)
        ihdr.write_byte(0_u8)
        write_png_chunk(io, "IHDR", ihdr.to_slice)
        write_png_chunk(io, "IDAT", idat)
        write_png_chunk(io, "IEND", Bytes.empty)
      end
    end

    private def write_png_chunk(io : IO, chunk_type : String, data : Bytes) : Nil
      io.write_bytes(data.size.to_u32, IO::ByteFormat::BigEndian)
      tb = chunk_type.to_slice
      io.write(tb)
      io.write(data) unless data.empty?
      buf = Bytes.new(4 + data.size)
      buf[0, 4].copy_from(tb)
      buf[4, data.size].copy_from(data) unless data.empty?
      io.write_bytes(Digest::CRC32.checksum(buf), IO::ByteFormat::BigEndian)
    end

    # =========================================================================
    # Tier 1: Orchestration & Cache Overhead
    # =========================================================================
    private def run_tier1 : Nil
      puts "\n==> Tier 1: Orchestration & Cache Overhead"
      geode_abs = File.expand_path(@geode_bin)
      tier1_manifest = File.join(@corpus_dir, "geode_tier1.yml")
      orch_files = Dir.glob(File.join(@corpus_dir, "src", "orch_raw", "*.txt")).size
      dirty_count = Math.max(2, (orch_files * 0.01).round.to_i)

      # --- geode ---
      geode_out = File.join(@corpus_dir, "out_tier1_geode")
      geode_cache = File.join(@corpus_dir, ".geode-cache-tier1")

      benchmark_case(
        "Tier 1", "orch", "geode (2-wave exec DAG)", "geode", "Cold", @jobs,
        geode_abs, ["-m", tier1_manifest, "build", "--quiet", "-j", @jobs.to_s],
        geode_out, note: "#{orch_files} files x 2 stages"
      ) do
        FileUtils.rm_rf(geode_out)
        FileUtils.rm_rf(geode_cache)
      end

      # Ensure warm cache exists before Warm 0%-dirty runs
      Process.run(geode_abs, ["-m", tier1_manifest, "build", "--quiet", "-j", @jobs.to_s])

      benchmark_case(
        "Tier 1", "orch", "geode (2-wave exec DAG)", "geode", "Warm (0% dirty)", @jobs,
        geode_abs, ["-m", tier1_manifest, "build", "--quiet", "-j", @jobs.to_s],
        geode_out
      ) { }

      benchmark_case(
        "Tier 1", "orch", "geode (2-wave exec DAG)", "geode", "Incremental (1% dirty)", @jobs,
        geode_abs, ["-m", tier1_manifest, "build", "--quiet", "-j", @jobs.to_s],
        geode_out, note: "#{dirty_count} dirty sources"
      ) do
        mutate_orch_subset!(dirty_count)
      end

      # --- make ---
      if make_bin = which("make")
        make_out = File.join(@corpus_dir, "out_tier1_make")
        benchmark_case(
          "Tier 1", "orch", "GNU make (2-stage DAG)", "make", "Cold", @jobs,
          make_bin, ["-f", "Makefile.tier1", "-j", @jobs.to_s],
          make_out, chdir: @corpus_dir
        ) do
          FileUtils.rm_rf(make_out)
        end

        Process.run(make_bin, ["-f", "Makefile.tier1", "-j", @jobs.to_s], chdir: @corpus_dir)

        benchmark_case(
          "Tier 1", "orch", "GNU make (2-stage DAG)", "make", "Warm (0% dirty)", @jobs,
          make_bin, ["-f", "Makefile.tier1", "-j", @jobs.to_s],
          make_out, chdir: @corpus_dir
        ) { }

        benchmark_case(
          "Tier 1", "orch", "GNU make (2-stage DAG)", "make", "Incremental (1% dirty)", @jobs,
          make_bin, ["-f", "Makefile.tier1", "-j", @jobs.to_s],
          make_out, chdir: @corpus_dir, note: "#{dirty_count} dirty sources"
        ) do
          mutate_orch_subset!(dirty_count)
        end
      else
        @skipped << SkippedTool.new("make", "Tier 1", "xcode-select --install (macOS) / apt install make")
      end

      # --- ninja ---
      if ninja_bin = which("ninja")
        ninja_out = File.join(@corpus_dir, "out_tier1_ninja")
        benchmark_case(
          "Tier 1", "orch", "Ninja (2-stage DAG)", "ninja", "Cold", @jobs,
          ninja_bin, ["-f", "build.ninja.tier1", "-j", @jobs.to_s],
          ninja_out, chdir: @corpus_dir
        ) do
          FileUtils.rm_rf(ninja_out)
          FileUtils.rm_f(File.join(@corpus_dir, ".ninja_log"))
          FileUtils.rm_f(File.join(@corpus_dir, ".ninja_deps"))
        end

        Process.run(ninja_bin, ["-f", "build.ninja.tier1", "-j", @jobs.to_s], chdir: @corpus_dir)

        benchmark_case(
          "Tier 1", "orch", "Ninja (2-stage DAG)", "ninja", "Warm (0% dirty)", @jobs,
          ninja_bin, ["-f", "build.ninja.tier1", "-j", @jobs.to_s],
          ninja_out, chdir: @corpus_dir
        ) { }

        benchmark_case(
          "Tier 1", "orch", "Ninja (2-stage DAG)", "ninja", "Incremental (1% dirty)", @jobs,
          ninja_bin, ["-f", "build.ninja.tier1", "-j", @jobs.to_s],
          ninja_out, chdir: @corpus_dir, note: "#{dirty_count} dirty sources"
        ) do
          mutate_orch_subset!(dirty_count)
        end
      else
        @skipped << SkippedTool.new("ninja", "Tier 1", "brew install ninja")
      end
    end

    # =========================================================================
    # Tier 2: Real Asset Cooking & Scaling
    # =========================================================================
    private def run_tier2(meta : JSON::Any) : Nil
      puts "\n==> Tier 2: Real Asset Cooking & Parallel Scaling"
      geode_abs = File.expand_path(@geode_bin)
      manifest = File.join(@corpus_dir, "geode.yml")
      out_root = File.join(@corpus_dir, "out_geode")
      cache_dir = File.join(@corpus_dir, ".geode-cache")

      # 2a: Audio (chime.audio vs make + ffmpeg)
      benchmark_case(
        "Tier 2a", "audio", "geode chime.audio (LUFS + OGG)", "geode", "Cold", @jobs,
        geode_abs, ["-m", manifest, "build", "--only", "sfx_audio", "--quiet", "-j", @jobs.to_s],
        File.join(out_root, "assets", "audio", "sfx"),
        note: "mono -16 LUFS, Vorbis q=0.6"
      ) do
        FileUtils.rm_rf(out_root)
        FileUtils.rm_rf(cache_dir)
      end

      if which("ffmpeg") && (make_bin = which("make"))
        ff_out = File.join(@corpus_dir, "out_ffmpeg")
        benchmark_case(
          "Tier 2a", "audio", "make + ffmpeg (loudnorm + OGG)", "make+ffmpeg", "Cold", @jobs,
          make_bin, ["-f", "Makefile.audio", "-j", @jobs.to_s],
          File.join(ff_out, "assets", "audio", "sfx"),
          chdir: @corpus_dir,
          note: "mono -16 LUFS, Vorbis q=6"
        ) do
          FileUtils.rm_rf(ff_out)
        end
      else
        @skipped << SkippedTool.new("ffmpeg", "Tier 2a", "brew install ffmpeg")
      end

      # 2b: PBR Textures (luster.pbr vs make + magick)
      benchmark_case(
        "Tier 2b", "pbr", "geode luster.pbr (resize+ORM+bleed)", "geode", "Cold", @jobs,
        geode_abs, ["-m", manifest, "build", "--only", "pbr_textures", "--quiet", "-j", @jobs.to_s],
        File.join(out_root, "assets", "textures"),
        note: "resize + ORM pack + normal GL + bleed"
      ) do
        FileUtils.rm_rf(out_root)
        FileUtils.rm_rf(cache_dir)
      end

      if which("magick") && (make_bin = which("make"))
        mg_out = File.join(@corpus_dir, "out_magick")
        benchmark_case(
          "Tier 2b", "pbr", "make + ImageMagick (resize only)", "make+magick", "Cold", @jobs,
          make_bin, ["-f", "Makefile.pbr", "-j", @jobs.to_s],
          File.join(mg_out, "assets", "textures"),
          chdir: @corpus_dir,
          note: "resize only (no ORM packing/bleed)"
        ) do
          FileUtils.rm_rf(mg_out)
        end
      else
        @skipped << SkippedTool.new("magick (ImageMagick)", "Tier 2b", "brew install imagemagick")
      end

      # 2c: 2D Sprites & Atlas (strata.sprite + strata.atlas vs AssetPack)
      benchmark_case(
        "Tier 2c", "2d", "geode strata.sprite + strata.atlas", "geode", "Cold", @jobs,
        geode_abs, ["-m", manifest, "build", "--tag", "2d", "--quiet", "-j", @jobs.to_s],
        out_root,
        note: "WebP sprites + 2048 MaxRects atlas"
      ) do
        FileUtils.rm_rf(out_root)
        FileUtils.rm_rf(cache_dir)
      end

      if assetpack_bin = which("assetpack")
        ap_out = File.join(@corpus_dir, "out_assetpack")
        benchmark_case(
          "Tier 2c", "2d", "PixiJS AssetPack", "assetpack", "Cold", @jobs,
          assetpack_bin, ["-c", "assetpack.config.mjs"],
          ap_out, chdir: @corpus_dir,
          note: "WebP/PNG UI + {tps} 2048 atlas"
        ) do
          FileUtils.rm_rf(ap_out)
        end
      else
        @skipped << SkippedTool.new("AssetPack (PixiJS)", "Tier 2c", "npm i -g @assetpack/core")
      end

      # 2d: 3D glTF Optimize + LODs (facet.3d vs gltfpack / gltf-transform)
      benchmark_case(
        "Tier 2d", "3d", "geode facet.3d (opt + 2 LODs)", "geode", "Cold", @jobs,
        geode_abs, ["-m", manifest, "build", "--only", "prop_models", "--quiet", "-j", @jobs.to_s],
        File.join(out_root, "assets", "models", "props"),
        note: "weld+tangents+quantize + 0.5/0.2 LODs"
      ) do
        FileUtils.rm_rf(out_root)
        FileUtils.rm_rf(cache_dir)
      end

      if which("gltfpack") && (make_bin = which("make"))
        gp_out = File.join(@corpus_dir, "out_gltfpack")
        benchmark_case(
          "Tier 2d", "3d", "make + gltfpack (opt + 2 LODs)", "make+gltfpack", "Cold", @jobs,
          make_bin, ["-f", "Makefile.models_gltfpack", "-j", @jobs.to_s],
          gp_out, chdir: @corpus_dir
        ) do
          FileUtils.rm_rf(gp_out)
        end
      else
        @skipped << SkippedTool.new("gltfpack", "Tier 2d", "npm i -g gltfpack (or build zeux/meshoptimizer)")
      end

      if which("gltf-transform") && (make_bin = which("make"))
        gt_out = File.join(@corpus_dir, "out_gltf_transform")
        benchmark_case(
          "Tier 2d", "3d", "make + gltf-transform (opt only)", "make+gltf-transform", "Cold", @jobs,
          make_bin, ["-f", "Makefile.models_gltf_transform", "-j", @jobs.to_s],
          gt_out, chdir: @corpus_dir
        ) do
          FileUtils.rm_rf(gt_out)
        end
      else
        @skipped << SkippedTool.new("gltf-transform", "Tier 2d", "npm i -g @gltf-transform/cli")
      end

      # 2e: Full Multi-Domain geode Pipeline (scaling + warm + incremental)
      benchmark_case(
        "Tier 2e", "full", "geode full pipeline (-j 1)", "geode", "Cold (-j 1)", 1,
        geode_abs, ["-m", manifest, "build", "--quiet", "-j", "1"],
        out_root, note: "all 5 pipelines"
      ) do
        FileUtils.rm_rf(out_root)
        FileUtils.rm_rf(cache_dir)
      end

      benchmark_case(
        "Tier 2e", "full", "geode full pipeline (-j #{@jobs})", "geode", "Cold (-j #{@jobs})", @jobs,
        geode_abs, ["-m", manifest, "build", "--quiet", "-j", @jobs.to_s],
        out_root, note: "all 5 pipelines"
      ) do
        FileUtils.rm_rf(out_root)
        FileUtils.rm_rf(cache_dir)
      end

      # Ensure warm build exists
      Process.run(geode_abs, ["-m", manifest, "build", "--quiet", "-j", @jobs.to_s])

      benchmark_case(
        "Tier 2e", "full", "geode full pipeline (-j #{@jobs})", "geode", "Warm (0% dirty)", @jobs,
        geode_abs, ["-m", manifest, "build", "--quiet", "-j", @jobs.to_s],
        out_root
      ) { }

      benchmark_case(
        "Tier 2e", "full", "geode full pipeline (-j #{@jobs})", "geode", "Incremental (~1% dirty)", @jobs,
        geode_abs, ["-m", manifest, "build", "--quiet", "-j", @jobs.to_s],
        out_root, note: "1 sprite + 1 wav mutated"
      ) do
        mutate_domain_subset!
      end

      # Optional supplementary hyperfine JSON export
      if @use_hyperfine
        if hf_bin = which("hyperfine")
          hf_out = File.join(@results_dir, "hyperfine_tier2.json")
          puts "  [hyperfine] Exporting supplementary comparison to #{hf_out}..."
          Process.run(
            hf_bin,
            [
              "--warmup", "1",
              "--runs", @runs.to_s,
              "--export-json", hf_out,
              "--prepare", "rm -rf #{out_root} #{cache_dir}",
              "#{geode_abs} -m #{manifest} build --quiet -j #{@jobs}",
            ],
            output: Process::Redirect::Inherit,
            error: Process::Redirect::Inherit
          )
        else
          @skipped << SkippedTool.new("hyperfine", "Extra", "brew install hyperfine")
        end
      end
    end

    # =========================================================================
    # Tier 3: CI Gate & Validation
    # =========================================================================
    private def run_tier3 : Nil
      puts "\n==> Tier 3: CI Gate & Validation"
      geode_abs = File.expand_path(@geode_bin)
      manifest = File.join(@corpus_dir, "geode.yml")
      out_root = File.join(@corpus_dir, "out_geode")
      baseline_path = File.join(@corpus_dir, "baseline.json")

      # Ensure clean cooked state before Tier 3 checks
      Process.run(geode_abs, ["-m", manifest, "build", "--quiet", "-j", @jobs.to_s])

      benchmark_case(
        "Tier 3", "ci", "geode check --strict", "geode", "Budget & duplicate audit", @jobs,
        geode_abs, ["-m", manifest, "check", "--strict", "--json", "-j", @jobs.to_s],
        out_root
      ) { }

      benchmark_case(
        "Tier 3", "ci", "geode inspect --snapshot", "geode", "Inventory snapshot", @jobs,
        geode_abs, ["-m", manifest, "inspect", "--snapshot", baseline_path, "--json", "-j", @jobs.to_s],
        out_root
      ) { }

      benchmark_case(
        "Tier 3", "ci", "geode diff <baseline>", "geode", "Regression diff gate", @jobs,
        geode_abs, ["-m", manifest, "diff", baseline_path, "--json", "-j", @jobs.to_s],
        out_root
      ) { }
    end

    # =========================================================================
    # Reporting
    # =========================================================================
    private def fmt_ms(ms : Float64) : String
      if ms >= 1000.0
        "#{(ms / 1000.0).round(2)} s"
      else
        "#{ms.round(1)} ms"
      end
    end

    private def fmt_bytes(bytes : Int64) : String
      if bytes >= 1024_i64 * 1024_i64
        "#{(bytes.to_f64 / (1024.0 * 1024.0)).round(2)} MB"
      elsif bytes >= 1024_i64
        "#{(bytes.to_f64 / 1024.0).round(1)} KB"
      else
        "#{bytes} B"
      end
    end

    private def tool_version(cmd : String, args : Array(String)) : String
      bin = which(cmd)
      return "not installed" unless bin
      out_io = IO::Memory.new
      err_io = IO::Memory.new
      if Process.run(bin, args, output: out_io, error: err_io).success?
        line = (out_io.to_s.strip.empty? ? err_io.to_s : out_io.to_s).lines.first?.try(&.strip) || "unknown"
        return line
      end
      "installed"
    rescue
      "installed"
    end

    private def write_reports(meta : JSON::Any) : Nil
      geode_ver = tool_version(File.expand_path(@geode_bin), ["--version"])
      cpu_count = System.cpu_count
      os_info = `uname -srm`.strip
      now = Time.local
      stamp = now.to_s("%Y%m%d_%H%M%S")

      # JSON artifact
      json_payload = {
        "generated_at" => now.to_rfc3339,
        "environment"  => {
          "os"        => os_info,
          "cpu_cores" => cpu_count,
          "jobs"      => @jobs,
          "geode"     => geode_ver,
          "crystal"   => tool_version("crystal", ["--version"]),
          "ffmpeg"    => tool_version("ffmpeg", ["-version"]),
          "magick"    => tool_version("magick", ["--version"]),
          "make"      => tool_version("make", ["--version"]),
          "ninja"     => tool_version("ninja", ["--version"]),
          "assetpack" => tool_version("assetpack", ["--version"]),
          "gltfpack"  => tool_version("gltfpack", ["-v"]),
        },
        "config" => {
          "scale"  => @scale,
          "warmup" => @warmup,
          "runs"   => @runs,
          "tiers"  => @tiers.to_a.sort!,
        },
        "corpus"  => meta,
        "results" => @results.map do |r|
          {
            "tier"         => r.tier,
            "group"        => r.group,
            "label"        => r.label,
            "tool"         => r.tool,
            "mode"         => r.mode,
            "jobs"         => r.jobs,
            "runs"         => r.runs,
            "median_ms"    => r.median_ms.round(2),
            "mean_ms"      => r.mean_ms.round(2),
            "min_ms"       => r.min_ms.round(2),
            "max_ms"       => r.max_ms.round(2),
            "peak_rss_mb"  => r.peak_rss_mb.round(2),
            "output_files" => r.output_files,
            "output_bytes" => r.output_bytes,
            "note"         => r.note,
          }
        end,
        "skipped" => @skipped.map do |s|
          {"name" => s.name, "tier" => s.tier, "install_hint" => s.install_hint}
        end,
      }

      json_str = json_payload.to_pretty_json
      latest_json = File.join(@results_dir, "latest.json")
      stamped_json = File.join(@results_dir, "bench_#{stamp}.json")
      File.write(latest_json, json_str)
      File.write(stamped_json, json_str)

      # Markdown report
      counts = meta["counts"]
      md = String.build do |io|
        io.puts "# Geode Benchmark Report (`#{@scale}` corpus)"
        io.puts ""
        io.puts "- **Host:** `#{os_info}` (#{cpu_count} logical CPUs, `-j #{@jobs}`)"
        io.puts "- **Geode:** `#{geode_ver}`"
        io.puts "- **Corpus:** `#{@scale}` (#{counts["orch_files"]} orch files, #{counts["pbr_textures"]} PBR PNGs, #{counts["ui_sprites"]} UI sprites, #{counts["atlas_sprites"]} atlas sprites, #{counts["audio_wavs"]} WAVs, #{counts["glb_models"]} GLBs; #{fmt_bytes(meta["total_src_bytes"].as_i64)} raw)"
        io.puts "- **Methodology:** #{@warmup} warmup run(s), #{@runs} timed run(s); median wall-clock time; Peak RSS via `/usr/bin/time`"
        io.puts ""

        append_tier_table(io, "Tier 1 — Orchestration & Cache Overhead", ["Tier 1"])
        append_tier_table(io, "Tier 2 — Real Asset Cooking & Parallel Scaling", ["Tier 2a", "Tier 2b", "Tier 2c", "Tier 2d", "Tier 2e"])
        append_tier_table(io, "Tier 3 — CI Gate & Validation", ["Tier 3"])

        unless @skipped.empty?
          io.puts "## Skipped Optional Competitors"
          io.puts ""
          io.puts "| Tool | Tier | Install Command |"
          io.puts "| :--- | :--- | :--- |"
          @skipped.each do |s|
            io.puts "| #{s.name} | #{s.tier} | `#{s.install_hint}` |"
          end
          io.puts ""
        end
      end

      latest_md = File.join(@results_dir, "latest.md")
      File.write(latest_md, md)
      puts ""
      puts md
      puts "Saved results to #{latest_md} and #{latest_json}"
    end

    private def append_tier_table(io : IO, heading : String, tier_names : Array(String)) : Nil
      rows = @results.select { |r| tier_names.includes?(r.tier) }
      return if rows.empty?

      io.puts "## #{heading}"
      io.puts ""
      io.puts "| Suite | Tool | Mode | Median | Min – Max | Peak RSS | Output | Notes |"
      io.puts "| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- |"

      # Compute reference timings for simple speedup annotations
      t2e_j1 = rows.find { |r| r.tier == "Tier 2e" && r.jobs == 1 }

      rows.each do |r|
        rss_str = r.peak_rss_mb > 0.0 ? "#{r.peak_rss_mb.round(1)} MB" : "n/a"
        out_str = "#{r.output_files} files (#{fmt_bytes(r.output_bytes)})"
        note_str = r.note

        if r.tier == "Tier 2e" && r.mode.starts_with?("Cold (-j ") && r.jobs > 1 && t2e_j1 && r.median_ms > 0
          speedup = (t2e_j1.median_ms / r.median_ms).round(2)
          note_str = note_str.empty? ? "#{speedup}x vs -j 1" : "#{note_str}; #{speedup}x vs -j 1"
        end

        io.puts "| #{r.label} | `#{r.tool}` | #{r.mode} | **#{fmt_ms(r.median_ms)}** | #{fmt_ms(r.min_ms)} – #{fmt_ms(r.max_ms)} | #{rss_str} | #{out_str} | #{note_str} |"
      end
      io.puts ""
    end
  end
end

scale = "small"
warmup = 1
runs = 3
jobs = System.cpu_count.to_i
tiers = Set{1, 2, 3}
geode_bin = File::Info.executable?("./bin/geode") ? "./bin/geode" : "geode"
corpus_dir = "benchmarks/corpus"
results_dir = "benchmarks/results"
regenerate = false
use_hyperfine = false

OptionParser.parse do |parser|
  parser.banner = "Usage: crystal run --release benchmarks/run.cr -- [options]"
  parser.on("--scale NAME", "Corpus scale: small, medium, large (default: small)") { |v| scale = v }
  parser.on("--warmup N", "Warmup runs per case (default: 1)") { |v| warmup = v.to_i }
  parser.on("--runs N", "Timed runs per case (default: 3)") { |v| runs = v.to_i }
  parser.on("-j N", "--jobs N", "Parallel worker count (default: #{jobs})") { |v| jobs = v.to_i }
  parser.on("--tiers LIST", "Comma-separated tiers to run: 1,2,3 (default: 1,2,3)") do |v|
    tiers = v.split(",").map(&.strip.to_i).to_set
  end
  parser.on("--geode PATH", "Path to geode binary (default: ./bin/geode or geode)") { |v| geode_bin = v }
  parser.on("--corpus PATH", "Corpus directory (default: benchmarks/corpus)") { |v| corpus_dir = v }
  parser.on("--results PATH", "Results directory (default: benchmarks/results)") { |v| results_dir = v }
  parser.on("--regenerate", "Force regenerating corpus") { regenerate = true }
  parser.on("--hyperfine", "Export supplementary hyperfine JSON if hyperfine is installed") { use_hyperfine = true }
  parser.on("-h", "--help", "Show help") do
    puts parser
    exit 0
  end
end

BenchRunner::Runner.new(
  scale: scale,
  warmup: warmup,
  runs: runs,
  jobs: jobs,
  tiers: tiers,
  geode_bin: geode_bin,
  corpus_dir: corpus_dir,
  results_dir: results_dir,
  regenerate: regenerate,
  use_hyperfine: use_hyperfine
).run_all
