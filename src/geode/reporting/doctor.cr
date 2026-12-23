require "json"

module Geode
  module Reporting
    # Single diagnostic check entry produced by `geode doctor`.
    struct DoctorCheck
      include JSON::Serializable

      getter name : String
      getter category : String
      getter status : String
      getter detail : String
      @[JSON::Field(emit_null: false)]
      getter hint : String? = nil

      def initialize(
        @name : String,
        @category : String,
        @status : String,
        @detail : String,
        @hint : String? = nil,
      )
      end
    end

    # Machine-readable environment, toolchain, manifest, and project health report for `geode doctor`.
    struct DoctorReport
      include JSON::Serializable

      getter? passed : Bool
      getter geode_version : String
      getter crystal_version : String
      getter? execution_context : Bool
      getter default_jobs : Int32
      getter shards : Hash(String, String)
      @[JSON::Field(emit_null: false)]
      getter manifest_path : String? = nil
      getter checks : Array(DoctorCheck)

      def initialize(
        @passed : Bool,
        @geode_version : String,
        @crystal_version : String,
        @execution_context : Bool,
        @default_jobs : Int32,
        @shards : Hash(String, String),
        @manifest_path : String? = nil,
        @checks : Array(DoctorCheck) = [] of DoctorCheck,
      )
      end
    end

    # Verifies Crystal runtime capabilities, companion shard versions, native/CLI tools, and manifest health.
    module Doctor
      EXTERNAL_TOOLS = [
        {"rsvg-convert", "Required for strata.svg librsvg rasterization"},
        {"cwebp", "Optional faster WebP encoder used by luster/facet"},
        {"lame", "Optional CLI fallback MP3 encoder for chime"},
        {"ffmpeg", "Optional CLI fallback media encoder for chime"},
        {"flac", "Optional FLAC decoder/transcoder helper for chime"},
        {"godot", "Godot 4 CLI executable"},
        {"git", "Required for geode diff --git-ref"},
      ]

      def self.run(
        manifest_path : String = "geode.yml",
        manifest_explicit : Bool = false,
        profile : String? = nil,
        strict : Bool = false,
      ) : DoctorReport
        checks = [] of DoctorCheck
        exec_ctx = {% if flag?(:without_mt) %}false{% else %}true{% end %}
        registry = Geode.default_registry

        shards = {
          "facet"       => Facet::VERSION,
          "crystalline" => Crystalline::VERSION,
          "luster"      => Luster::VERSION,
          "chime"       => Chime::VERSION,
          "strata"      => Strata::VERSION,
          "prism"       => Prism::VERSION,
        }

        checks << if exec_ctx
          DoctorCheck.new(
            name: "runtime.execution_context",
            category: "runtime",
            status: "ok",
            detail: "Multi-threaded execution contexts active (#{Geode.default_jobs} logical CPU worker(s) default)"
          )
        else
          DoctorCheck.new(
            name: "runtime.execution_context",
            category: "runtime",
            status: "warn",
            detail: "Built with -Dwithout_mt (parallel worker pools fall back to single-threaded execution)",
            hint: "Rebuild without -Dwithout_mt for multi-threaded execution"
          )
        end

        checks << DoctorCheck.new(
          name: "runtime.providers",
          category: "runtime",
          status: "ok",
          detail: "#{registry.names.size} built-in providers registered"
        )

        mp3_encode = Chime::Codec::MP3.encode_supported?
        checks << if mp3_encode
          DoctorCheck.new(
            name: "toolchain.chime.mp3_encode",
            category: "toolchain",
            status: "ok",
            detail: "MP3 encoding supported"
          )
        else
          DoctorCheck.new(
            name: "toolchain.chime.mp3_encode",
            category: "toolchain",
            status: "warn",
            detail: "MP3 encoding unavailable (no libmp3lame, lame, or ffmpeg detected)",
            hint: "Install libmp3lame, lame, or ffmpeg for MP3 encoding"
          )
        end

        without_mpg123 = {% if flag?(:without_mpg123) %}true{% else %}false{% end %}
        checks << if without_mpg123
          DoctorCheck.new(
            name: "toolchain.chime.mp3_decode",
            category: "toolchain",
            status: "warn",
            detail: "Built with -Dwithout_mpg123 (libmpg123 decoding disabled)"
          )
        else
          DoctorCheck.new(
            name: "toolchain.chime.mp3_decode",
            category: "toolchain",
            status: "ok",
            detail: "libmpg123 decoding enabled"
          )
        end

        expanded_manifest = File.expand_path(manifest_path)
        has_manifest = File.file?(expanded_manifest)
        loaded_config : Manifest::Config? = nil

        if has_manifest
          begin
            cfg = Geode.load_manifest(expanded_manifest, profile: profile)
            Manifest::Loader.validate_providers!(cfg, registry)
            waves = Manifest::Loader.topological_order(cfg.pipelines)
            loaded_config = cfg

            checks << DoctorCheck.new(
              name: "manifest.graph",
              category: "manifest",
              status: "ok",
              detail: "#{cfg.pipelines.size} pipeline(s), #{waves.size} wave(s), target=#{cfg.target}"
            )

            audit_diags = Manifest::Loader.audit(cfg, registry, expanded_manifest)
            if audit_diags.empty?
              checks << DoctorCheck.new(
                name: "manifest.audit",
                category: "manifest",
                status: "ok",
                detail: "All pipeline options, budgets, and target rules audited cleanly"
              )
            else
              audit_diags.each do |diag|
                checks << DoctorCheck.new(
                  name: "manifest.#{diag.rule}",
                  category: "manifest",
                  status: diag.error? ? "error" : "warn",
                  detail: diag.message
                )
              end
            end

            ctx = Core::BuildContext.new(manifest: cfg, manifest_path: expanded_manifest, profile: profile)
            target = Targets.resolve(cfg.target)

            checks << if Dir.exists?(ctx.source_root)
              DoctorCheck.new(
                name: "project.source_root",
                category: "project",
                status: "ok",
                detail: ctx.source_root
              )
            else
              DoctorCheck.new(
                name: "project.source_root",
                category: "project",
                status: "warn",
                detail: "source_root directory does not exist: #{ctx.source_root}",
                hint: "Create #{ctx.source_root} or update source_root in #{expanded_manifest}"
              )
            end

            checks << if Dir.exists?(ctx.res_root)
              DoctorCheck.new(
                name: "project.res_root",
                category: "project",
                status: "ok",
                detail: ctx.res_root
              )
            else
              DoctorCheck.new(
                name: "project.res_root",
                category: "project",
                status: "warn",
                detail: "res_root directory does not exist yet: #{ctx.res_root}",
                hint: "It will be created on build or initialize the target project directory"
              )
            end

            target_diags = target.validate_project(ctx)
            if target_diags.empty?
              checks << DoctorCheck.new(
                name: "project.target",
                category: "project",
                status: "ok",
                detail: "Target '#{target.name}' validation passed"
              )
            else
              target_diags.each do |diag|
                checks << DoctorCheck.new(
                  name: "project.#{diag.rule}",
                  category: "project",
                  status: diag.error? ? "error" : "warn",
                  detail: diag.message
                )
              end
            end
          rescue ex : Error | File::Error
            checks << DoctorCheck.new(
              name: "manifest.load",
              category: "manifest",
              status: "error",
              detail: ex.message || "Failed to load manifest '#{expanded_manifest}'"
            )
          end
        elsif manifest_explicit
          checks << DoctorCheck.new(
            name: "manifest.file",
            category: "manifest",
            status: "error",
            detail: "Manifest not found: #{expanded_manifest}"
          )
        else
          checks << DoctorCheck.new(
            name: "manifest.file",
            category: "manifest",
            status: "warn",
            detail: "No geode.yml found at #{expanded_manifest}",
            hint: "Run 'geode init' to scaffold a starter manifest"
          )
        end

        uses_svg = loaded_config.try(&.pipelines.any? { |pipeline| pipeline.provider == "strata.svg" }) == true
        EXTERNAL_TOOLS.each do |(tool_name, desc)|
          found = Process.find_executable(tool_name)
          if found
            checks << DoctorCheck.new(
              name: "toolchain.bin.#{tool_name}",
              category: "toolchain",
              status: "ok",
              detail: found
            )
          elsif tool_name == "rsvg-convert" && uses_svg
            checks << DoctorCheck.new(
              name: "toolchain.bin.#{tool_name}",
              category: "toolchain",
              status: "warn",
              detail: "#{tool_name} not found on PATH (needed by strata.svg pipelines unless using resvg backend)",
              hint: desc
            )
          else
            checks << DoctorCheck.new(
              name: "toolchain.bin.#{tool_name}",
              category: "toolchain",
              status: "info",
              detail: "#{tool_name} not found on PATH (#{desc})"
            )
          end
        end

        if loaded_config.try(&.target) == "ue5"
          ue5_cfg = loaded_config.try(&.ue5)
          editor_cmd = ue5_cfg.try(&.editor_cmd).try(&.strip)
          editor_cmd = ENV["UE5_EDITOR_CMD"]? if editor_cmd.nil? || editor_cmd.empty?
          editor_found = if cmd = editor_cmd
                           !cmd.empty? && (File.file?(cmd) && File::Info.executable?(cmd) ? cmd : Process.find_executable(cmd))
                         else
                           Process.find_executable("UnrealEditor-Cmd") || Process.find_executable("UnrealEditor-Cmd.exe")
                         end
          checks << if editor_found
            DoctorCheck.new(
              name: "toolchain.bin.ue5_editor_cmd",
              category: "toolchain",
              status: "ok",
              detail: editor_found.to_s
            )
          else
            DoctorCheck.new(
              name: "toolchain.bin.ue5_editor_cmd",
              category: "toolchain",
              status: "warn",
              detail: "UnrealEditor-Cmd not found (optional when cooking on macOS and transferring staging folder to Windows)",
              hint: "Set ue5.editor_cmd, UE5_EDITOR_CMD, or run geode sync --emit-script-only"
            )
          end

          dxc_found = Process.find_executable("dxc") || Process.find_executable("dxc.exe")
          checks << if dxc_found
            DoctorCheck.new(
              name: "toolchain.bin.dxc",
              category: "toolchain",
              status: "ok",
              detail: dxc_found
            )
          else
            DoctorCheck.new(
              name: "toolchain.bin.dxc",
              category: "toolchain",
              status: "info",
              detail: "dxc not found on PATH (optional HLSL shader compiler for UE5 shader validation)"
            )
          end
        end

        passed = checks.none? { |chk| chk.status == "error" } && (!strict || checks.none? { |chk| chk.status == "warn" })

        DoctorReport.new(
          passed: passed,
          geode_version: Geode::VERSION,
          crystal_version: Crystal::VERSION,
          execution_context: exec_ctx,
          default_jobs: Geode.default_jobs,
          shards: shards,
          manifest_path: has_manifest ? expanded_manifest : nil,
          checks: checks
        )
      end
    end
  end
end
