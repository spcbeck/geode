require "chime"
require "facet"
require "json"
require "prism"

module Geode
  module Reporting
    # Unified budget, duplicate, and target hygiene report returned by `Checker.run`.
    struct CheckReport
      include JSON::Serializable

      getter? passed : Bool
      getter profile : String?
      getter target : String
      getter vram_format : String
      getter units_checked : Int32
      getter assets_inspected : Int32
      getter total_disk_bytes : Int64
      getter total_vram_bytes : Int64
      getter estimated_pck_bytes : Int64 = 0_i64
      getter total_audio_ram_bytes : Int64 = 0_i64
      getter total_audio_duration_sec : Float64 = 0.0
      getter duplicate_image_groups : Int32
      getter duplicate_mesh_groups : Int32
      getter duplicate_audio_groups : Int32
      getter error_count : Int32
      getter warning_count : Int32
      getter diagnostics : Array(Core::Diagnostic)
      getter duration_ms : Float64

      def initialize(
        @passed : Bool,
        @profile : String?,
        @target : String,
        @vram_format : String,
        @units_checked : Int32,
        @assets_inspected : Int32,
        @total_disk_bytes : Int64,
        @total_vram_bytes : Int64,
        @duplicate_image_groups : Int32,
        @duplicate_mesh_groups : Int32,
        @error_count : Int32,
        @warning_count : Int32,
        @diagnostics : Array(Core::Diagnostic),
        @duration_ms : Float64,
        @duplicate_audio_groups : Int32 = 0,
        @total_audio_ram_bytes : Int64 = 0_i64,
        @total_audio_duration_sec : Float64 = 0.0,
        @estimated_pck_bytes : Int64 = 0_i64,
      )
      end
    end

    # Runs per-unit provider checks, aggregate VRAM/disk/PCK budgets, duplicate detection, and target audits.
    module Checker
      def self.run(
        plan : Engine::BuildPlan,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        target : Target,
        min_dup_bytes : Int64 = 1024_i64,
      ) : CheckReport
        started = Time.instant
        diagnostics = Manifest::Loader.audit(ctx.manifest, registry, ctx.manifest_path)

        units = plan.all_units
        per_unit_diags = Engine::Parallel.map(units, ctx.jobs) do |unit|
          provider = registry.fetch(unit.provider_name)
          provider.check(unit, ctx)
        end
        per_unit_diags.each { |unit_diags| diagnostics.concat(unit_diags) }

        check_shader_duplicates(plan, ctx, diagnostics)
        check_shader_godot_compile(plan, ctx, diagnostics)

        snapshot = Inspector.run(plan, ctx, registry)
        dup_img_groups = 0
        dup_mesh_groups = 0
        dup_audio_groups = 0

        if budgets = ctx.manifest.budgets
          if max_vram_spec = budgets.max_total_vram
            limit = Core::Units.parse_bytes(max_vram_spec)
            if snapshot.total_vram_bytes > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_total_vram",
                message: "Total estimated #{snapshot.vram_format.upcase} VRAM (#{Formatters.format_bytes(snapshot.total_vram_bytes)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if max_disk_spec = budgets.max_total_disk
            limit = Core::Units.parse_bytes(max_disk_spec)
            if snapshot.total_disk_bytes > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_total_disk",
                message: "Total cooked disk size (#{Formatters.format_bytes(snapshot.total_disk_bytes)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if max_pck_spec = budgets.max_pck_estimate
            limit = Core::Units.parse_bytes(max_pck_spec)
            if snapshot.estimated_pck_bytes > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_pck_estimate",
                message: "Estimated .pck payload (#{Formatters.format_bytes(snapshot.estimated_pck_bytes)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if max_bundle_spec = budgets.max_bundle_bytes
            limit = Core::Units.parse_bytes(max_bundle_spec)
            if snapshot.estimated_pck_bytes > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_bundle_bytes",
                message: "Estimated bundle/.pck payload (#{Formatters.format_bytes(snapshot.estimated_pck_bytes)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if max_audio_ram_spec = budgets.max_total_audio_ram
            limit = Core::Units.parse_bytes(max_audio_ram_spec)
            if snapshot.total_audio_ram_bytes > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_total_audio_ram",
                message: "Total decoded audio PCM RAM (#{Formatters.format_bytes(snapshot.total_audio_ram_bytes)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if max_audio_dur_spec = budgets.max_total_audio_duration
            limit = max_audio_dur_spec.to_f64
            if snapshot.total_audio_duration_sec > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_total_audio_duration",
                message: "Total audio duration (#{snapshot.total_audio_duration_sec.round(2)}s) exceeds budget #{limit.round(2)}s"
              )
            end
          end

          if by_tag = budgets.by_tag
            check_tag_budgets(by_tag, plan, snapshot, ctx, diagnostics)
          end

          if budgets.forbid_duplicates == true
            dup_img_groups, dup_mesh_groups, dup_audio_groups = check_duplicates(plan, snapshot, ctx, min_dup_bytes, diagnostics)
          end

          if budgets.forbid_unused_assets == true && target.is_a?(Targets::Godot4)
            scoped = target.scoped_paths_for_selected_pipelines(ctx)
            unused_report = UnusedAuditor.run(ctx, scoped_paths: scoped, prune: false, dry_run: true, strict: true)
            diagnostics.concat(unused_report.diagnostics)
          end
        end

        diagnostics.concat(target.audit(ctx, ctx.strict?))
        diagnostics = deduplicate_diagnostics(diagnostics)

        error_count = diagnostics.count(&.error?)
        warning_count = diagnostics.count(&.warning?)
        passed = error_count == 0 && (!ctx.strict? || warning_count == 0)
        elapsed = (Time.instant - started).total_milliseconds

        CheckReport.new(
          passed: passed,
          profile: ctx.profile,
          target: target.name,
          vram_format: snapshot.vram_format,
          units_checked: units.size,
          assets_inspected: snapshot.total_assets,
          total_disk_bytes: snapshot.total_disk_bytes,
          total_vram_bytes: snapshot.total_vram_bytes,
          estimated_pck_bytes: snapshot.estimated_pck_bytes,
          total_audio_ram_bytes: snapshot.total_audio_ram_bytes,
          total_audio_duration_sec: snapshot.total_audio_duration_sec,
          duplicate_image_groups: dup_img_groups,
          duplicate_mesh_groups: dup_mesh_groups,
          duplicate_audio_groups: dup_audio_groups,
          error_count: error_count,
          warning_count: warning_count,
          diagnostics: diagnostics,
          duration_ms: elapsed
        )
      end

      private def self.check_tag_budgets(
        by_tag : Hash(String, Manifest::TagBudget),
        plan : Engine::BuildPlan,
        snapshot : InventorySnapshot,
        ctx : Core::BuildContext,
        diagnostics : Array(Core::Diagnostic),
      ) : Nil
        pipelines_by_tag = Hash(String, Set(String)).new { |hash, key| hash[key] = Set(String).new }
        plan.waves.each do |wave|
          wave.pipelines.each do |pipeline|
            next if pipeline.staging?
            pipeline.all_tags.each do |tag|
              pipelines_by_tag[tag] << pipeline.name
            end
          end
        end

        by_tag.keys.sort!.each do |tag|
          pipe_set = pipelines_by_tag[tag]?
          next if pipe_set.nil? || pipe_set.empty?

          tb = by_tag[tag]
          tag_records = snapshot.assets.select { |rec| pipe_set.includes?(rec.pipeline) }
          tag_vram = tag_records.sum(&.vram_bytes)
          tag_disk = tag_records.sum(&.disk_bytes)
          tag_pck = tag_records.sum { |rec| rec.pck_estimate_bytes || rec.disk_bytes }
          tag_audio_ram = tag_records.sum { |rec| rec.audio_ram_bytes || 0_i64 }
          tag_audio_dur = tag_records.sum { |rec| rec.duration_sec || 0.0 }

          if spec = tb.max_total_vram
            limit = Core::Units.parse_bytes(spec)
            if tag_vram > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "tag:#{tag}",
                path: ctx.res_root,
                rule: "budget.tag.max_total_vram",
                message: "Tag '#{tag}' #{snapshot.vram_format.upcase} VRAM (#{Formatters.format_bytes(tag_vram)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if spec = tb.max_total_disk
            limit = Core::Units.parse_bytes(spec)
            if tag_disk > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "tag:#{tag}",
                path: ctx.res_root,
                rule: "budget.tag.max_total_disk",
                message: "Tag '#{tag}' disk size (#{Formatters.format_bytes(tag_disk)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if spec = tb.max_pck_estimate
            limit = Core::Units.parse_bytes(spec)
            if tag_pck > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "tag:#{tag}",
                path: ctx.res_root,
                rule: "budget.tag.max_pck_estimate",
                message: "Tag '#{tag}' estimated .pck payload (#{Formatters.format_bytes(tag_pck)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if spec = tb.max_bundle_bytes
            limit = Core::Units.parse_bytes(spec)
            if tag_pck > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "tag:#{tag}",
                path: ctx.res_root,
                rule: "budget.tag.max_bundle_bytes",
                message: "Tag '#{tag}' estimated bundle/.pck payload (#{Formatters.format_bytes(tag_pck)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if spec = tb.max_total_audio_ram
            limit = Core::Units.parse_bytes(spec)
            if tag_audio_ram > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "tag:#{tag}",
                path: ctx.res_root,
                rule: "budget.tag.max_total_audio_ram",
                message: "Tag '#{tag}' audio PCM RAM (#{Formatters.format_bytes(tag_audio_ram)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if spec = tb.max_total_audio_duration
            limit = spec.to_f64
            if tag_audio_dur > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "tag:#{tag}",
                path: ctx.res_root,
                rule: "budget.tag.max_total_audio_duration",
                message: "Tag '#{tag}' audio duration (#{tag_audio_dur.round(2)}s) exceeds budget #{limit.round(2)}s"
              )
            end
          end
        end
      end

      private def self.deduplicate_diagnostics(diagnostics : Array(Core::Diagnostic)) : Array(Core::Diagnostic)
        deduped = [] of Core::Diagnostic
        index_by_key = {} of {String, String, String} => Int32

        diagnostics.each do |diag|
          key = {diag.rule, File.expand_path(diag.path), diag.message}
          if existing_idx = index_by_key[key]?
            existing = deduped[existing_idx]
            if diag.error? && existing.warning?
              deduped[existing_idx] = Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: existing.provider,
                pipeline: existing.pipeline,
                path: existing.path,
                rule: existing.rule,
                message: existing.message
              )
            end
          else
            index_by_key[key] = deduped.size
            deduped << diag
          end
        end

        deduped
      end

      private def self.check_duplicates(
        plan : Engine::BuildPlan,
        snapshot : InventorySnapshot,
        ctx : Core::BuildContext,
        min_dup_bytes : Int64,
        diagnostics : Array(Core::Diagnostic),
      ) : {Int32, Int32, Int32}
        glb_paths = snapshot.assets
          .select { |rec| rec.category == "3d" && File.file?(rec.path) }
          .map(&.path)
          .uniq!

        tex_dirs = plan.all_units
          .select do |unit|
            next false if unit.pipeline.staging?
            is_exec_image = unit.provider_name == "exec" && (
              unit.pipeline.option_string("category").in?("texture", "sprite", "atlas") ||
              unit.pipeline.option_string("output_ext").try { |ext| Providers::ExecCLI::IMAGE_EXTS.includes?(ext.downcase.starts_with?('.') ? ext.downcase : ".#{ext.downcase}") } == true
            )
            (unit.provider_name.in?("luster.pbr", "luster.sky", "strata.sprite", "strata.atlas", "strata.tileset", "strata.svg", "prism.bake") || is_exec_image) &&
              Dir.exists?(unit.output_dir)
          end
          .map(&.output_dir)
          .uniq!

        dup_mode = (ctx.manifest.budgets.try(&.duplicate_mode) || "bytes").strip.downcase
        use_pixel_hash = dup_mode == "pixels"
        dup_img_groups = 0
        dup_mesh_groups = 0

        web_hashed = ctx.manifest.target == "web" && ctx.manifest.web.try(&.content_hash_filenames) == true

        unless glb_paths.empty? && tex_dirs.empty?
          report = Facet.audit_dups(
            paths: glb_paths,
            min_bytes: min_dup_bytes,
            external_dirs: tex_dirs,
            jobs: ctx.jobs,
            pixel_hash: use_pixel_hash
          )

          report.image_groups.each do |grp|
            next if lod_sibling_only_group?(grp.occurrences.map(&.file), web_hashed: web_hashed)
            dup_img_groups += 1
            locs = grp.occurrences.map { |occ| ctx.logical_path(occ.file) }.uniq!.join(", ")
            kind_label = use_pixel_hash ? "Duplicate image pixels" : "Duplicate image (#{Formatters.format_bytes(grp.byte_size)})"
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "geode.budget",
              pipeline: "*",
              path: grp.occurrences.first.file,
              rule: "budget.duplicate_image",
              message: "#{kind_label} (#{grp.occurrences.size} copies, #{Formatters.format_bytes(grp.wasted_bytes)} wasted) across: #{locs}"
            )
          end

          dup_mesh_groups = append_mesh_dup_diagnostics(report.mesh_groups, ctx, diagnostics, web_hashed: web_hashed)
        end

        dup_audio_groups = check_duplicate_audio(snapshot, ctx, min_dup_bytes, diagnostics)
        {dup_img_groups, dup_mesh_groups, dup_audio_groups}
      rescue ex : Facet::Error
        raise ProviderError.new("Duplicate audit failed: #{ex.message}")
      end

      private def self.append_mesh_dup_diagnostics(
        mesh_groups : Array(Facet::AuditDups::MeshDupGroup),
        ctx : Core::BuildContext,
        diagnostics : Array(Core::Diagnostic),
        web_hashed : Bool = false,
      ) : Int32
        count = 0
        mesh_groups.each do |grp|
          next if lod_sibling_only_group?(grp.occurrences.map(&.file), web_hashed: web_hashed)
          count += 1
          locs = grp.occurrences.map { |occ| ctx.logical_path(occ.file) }.uniq!.join(", ")
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.budget",
            pipeline: "*",
            path: grp.occurrences.first.file,
            rule: "budget.duplicate_mesh",
            message: "Duplicate mesh primitive (#{Formatters.format_bytes(grp.byte_size)}, #{grp.occurrences.size} copies, #{Formatters.format_bytes(grp.wasted_bytes)} wasted) across: #{locs}"
          )
        end
        count
      end

      private def self.lod_sibling_only_group?(files : Array(String), web_hashed : Bool = false) : Bool
        canonical_keys = files.map { |file| canonical_dup_asset_key(file, web_hashed: web_hashed) }.uniq!
        canonical_keys.size <= 1
      end

      private def self.canonical_dup_asset_key(path : String, web_hashed : Bool = false) : String
        expanded = File.expand_path(path)
        ext = File.extname(expanded)
        dir = File.dirname(expanded)
        stem = File.basename(expanded, ext)
        stem = stem.sub(/\.[0-9a-f]{8}\z/, "") if web_hashed
        if ext.downcase.in?(".glb", ".gltf")
          stem = stem.sub(/_lod\d+\z/, "")
          return File.join(dir, "#{stem}#{ext}")
        end
        web_hashed ? File.join(dir, "#{stem}#{ext}") : expanded
      end

      private def self.check_duplicate_audio(
        snapshot : InventorySnapshot,
        ctx : Core::BuildContext,
        min_dup_bytes : Int64,
        diagnostics : Array(Core::Diagnostic),
      ) : Int32
        audio_paths = snapshot.assets
          .select do |rec|
            rec.category == "audio" &&
              File.file?(rec.path) &&
              rec.disk_bytes >= min_dup_bytes &&
              (File.extname(rec.path).downcase != ".mp3" || Chime::Codec::MP3.decode_supported?)
          end
          .map(&.path)
          .uniq!
        return 0 if audio_paths.size < 2

        dup_report = Chime::Deduplicator.run(
          audio_paths,
          mode: Chime::Deduplicator::Mode::Acoustic,
          min_bytes: min_dup_bytes,
          jobs: ctx.jobs
        )

        reported_groups = 0
        dup_report.groups.each do |grp|
          if ctx.manifest.target == "web" && same_stem_sibling_audio_group?(grp.occurrences.map(&.path))
            next
          end
          reported_groups += 1
          locs = grp.occurrences.map { |occ| ctx.logical_path(occ.path) }.sort!.join(", ")
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.budget",
            pipeline: "*",
            path: grp.occurrences.first.path,
            rule: "budget.duplicate_audio",
            message: "Duplicate audio (#{grp.occurrences.size} copies, #{Formatters.format_bytes(grp.wasted_disk_bytes)} wasted) across: #{locs}"
          )
        end

        reported_groups
      rescue ex : Chime::Error
        raise ProviderError.new("Duplicate audio audit failed: #{ex.message}")
      end

      private def self.check_shader_duplicates(
        plan : Engine::BuildPlan,
        ctx : Core::BuildContext,
        diagnostics : Array(Core::Diagnostic),
      ) : Nil
        units_by_pipeline = Hash(String, Array(Core::WorkUnit)).new { |hash, key| hash[key] = [] of Core::WorkUnit }
        plan.all_units.each do |unit|
          next unless unit.provider_name == "prism.shader"
          units_by_pipeline[unit.pipeline.name] << unit
        end

        units_by_pipeline.each do |_pipe_name, pipe_units|
          pipeline = pipe_units.first.pipeline
          next unless pipeline.budget_bool("forbid_duplicate_helpers") == true

          paths = pipe_units.compact_map do |unit|
            out_path = unit.meta["output_path"]?
            cand = (out_path && File.file?(out_path)) ? out_path : unit.inputs.first?
            cand && File.file?(cand) ? cand : nil
          end.uniq!
          next if paths.size < 2

          opts = Prism::Shader::CheckOptions.new(
            target: ctx.manifest.target == "godot4" ? Luster::Target::Godot4 : nil,
            warn_instance_uniforms: Int32::MAX,
            max_instance_uniforms: Int32::MAX,
            forbid_duplicate_helpers: true,
            strict: ctx.strict? || (pipeline.budget_bool("strict") == true)
          )
          report = Prism::Shader::Checker.check_paths(paths, opts, jobs: ctx.jobs)
          report.issues.each do |issue|
            next unless issue.rule == "shader.duplicate_helper"
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity.parse(issue.severity.label),
              provider: "prism.shader",
              pipeline: pipeline.name,
              path: issue.path,
              rule: issue.rule,
              message: issue.message
            )
          end
        end
      rescue ex : Prism::Error
        raise ProviderError.new("Shader duplicate helper audit failed: #{ex.message}")
      end

      private def self.check_shader_godot_compile(
        plan : Engine::BuildPlan,
        ctx : Core::BuildContext,
        diagnostics : Array(Core::Diagnostic),
      ) : Nil
        units_by_pipeline = Hash(String, Array(Core::WorkUnit)).new { |hash, key| hash[key] = [] of Core::WorkUnit }
        plan.all_units.each do |unit|
          next unless unit.provider_name == "prism.shader"
          units_by_pipeline[unit.pipeline.name] << unit
        end

        units_by_pipeline.each do |_pipe_name, pipe_units|
          pipeline = pipe_units.first.pipeline
          next unless pipeline.budget_bool("validate_godot") == true

          paths = pipe_units.compact_map do |unit|
            out_path = unit.meta["output_path"]?
            cand = (out_path && File.file?(out_path)) ? out_path : unit.inputs.first?
            cand && File.file?(cand) ? cand : nil
          end.uniq!
          next if paths.empty?

          issues = Prism::Shader::GodotValidator.validate(
            paths,
            project_root: ctx.res_root,
            godot_bin: pipeline.budget_string("godot_bin")
          )
          issues.each do |issue|
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity.parse(issue.severity.label),
              provider: "prism.shader",
              pipeline: pipeline.name,
              path: issue.path,
              rule: issue.rule,
              message: issue.message
            )
          end
        end
      rescue ex : Prism::Error
        raise ProviderError.new("Headless Godot shader validation failed: #{ex.message}")
      end

      private def self.same_stem_sibling_audio_group?(paths : Array(String)) : Bool
        keys = paths.map do |path|
          expanded = File.expand_path(path)
          {File.dirname(expanded), File.basename(expanded, File.extname(expanded))}
        end.uniq!
        keys.size <= 1
      end
    end
  end
end
