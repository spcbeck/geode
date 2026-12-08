require "json"

module Geode
  module Manifest
    # Options for scaffolding a starter `geode.yml` via `Initializer.run`.
    struct InitOptions
      getter manifest_path : String
      getter source_root : String
      getter res_root : String?
      getter? force : Bool

      def initialize(
        @manifest_path : String = "geode.yml",
        @source_root : String = "./assets_src",
        @res_root : String? = nil,
        @force : Bool = false,
      )
      end
    end

    # Summary returned by `Initializer.run`.
    struct InitReport
      include JSON::Serializable

      getter manifest_path : String
      getter target : String
      getter source_root : String
      getter res_root : String
      getter? detected_godot : Bool
      getter detected_imports : Array(String)

      def initialize(
        @manifest_path : String,
        @target : String,
        @source_root : String,
        @res_root : String,
        @detected_godot : Bool,
        @detected_imports : Array(String),
      )
      end
    end

    # Scaffolds a starter `geode.yml` with auto-detection for Godot 4 and legacy tool configs.
    module Initializer
      def self.run(options : InitOptions = InitOptions.new) : InitReport
        dest = File.expand_path(options.manifest_path)
        if File.exists?(dest) && !options.force?
          raise ConfigError.new("Manifest already exists at '#{dest}' (pass --force to overwrite)")
        end

        base_dir = File.dirname(dest)
        source_root_abs = File.expand_path(options.source_root, base_dir)
        res_root, detected_godot = detect_res_root(base_dir, options.res_root)
        detected_imports = [] of String

        audio_source = Dir.exists?(File.join(source_root_abs, "audio")) ? "audio" : nil
        sprite_source = if Dir.exists?(File.join(source_root_abs, "ui"))
                          "ui"
                        elsif Dir.exists?(File.join(source_root_abs, "sprites"))
                          "sprites"
                        end

        luster_manifest = File.file?(File.join(base_dir, "luster.yml")) ? "./luster.yml" : nil
        detected_imports << luster_manifest if luster_manifest

        chime_manifest = File.file?(File.join(base_dir, "chime.yml")) ? "./chime.yml" : nil
        detected_imports << chime_manifest if chime_manifest

        facet_pipeline = File.file?(File.join(base_dir, "facet_pipeline.json")) ? "./facet_pipeline.json" : nil
        detected_imports << facet_pipeline if facet_pipeline

        facet_budget = if File.file?(File.join(base_dir, "budgets.json"))
                         "./budgets.json"
                       elsif File.file?(File.join(base_dir, "facet_budgets.json"))
                         "./facet_budgets.json"
                       end
        detected_imports << facet_budget if facet_budget

        godot_import_cfg = File.file?(File.join(base_dir, "godot_imports.json")) ? "./godot_imports.json" : nil
        detected_imports << godot_import_cfg if godot_import_cfg

        yaml_content = render_manifest(
          source_root: options.source_root,
          res_root: res_root,
          luster_manifest: luster_manifest,
          chime_manifest: chime_manifest,
          facet_pipeline: facet_pipeline,
          facet_budget: facet_budget,
          godot_import_cfg: godot_import_cfg,
          audio_source: audio_source,
          sprite_source: sprite_source
        )

        Providers::Helpers.ensure_dir(base_dir)
        File.write(dest, yaml_content)

        InitReport.new(
          manifest_path: dest,
          target: "godot4",
          source_root: options.source_root,
          res_root: res_root,
          detected_godot: detected_godot,
          detected_imports: detected_imports
        )
      end

      private def self.detect_res_root(base_dir : String, explicit : String?) : {String, Bool}
        if exp = explicit
          has_proj = File.file?(File.join(File.expand_path(exp, base_dir), "project.godot"))
          return {exp, has_proj}
        end

        candidates = [
          {".", File.join(base_dir, "project.godot")},
          {"./game", File.join(base_dir, "game", "project.godot")},
          {"..", File.expand_path(File.join("..", "project.godot"), base_dir)},
        ]
        candidates.each do |rel, probe|
          return {rel, true} if File.file?(probe)
        end

        {".", false}
      end

      private def self.render_manifest(
        source_root : String,
        res_root : String,
        luster_manifest : String?,
        chime_manifest : String?,
        facet_pipeline : String?,
        facet_budget : String?,
        godot_import_cfg : String?,
        audio_source : String? = nil,
        sprite_source : String? = nil,
      ) : String
        String.build do |io|
          io.puts "version: 1"
          io.puts "target: godot4"
          io.puts "source_root: #{source_root}"
          io.puts "res_root: #{res_root}"
          io.puts "cache_dir: .geode-cache"

          if luster_manifest || chime_manifest || facet_pipeline || facet_budget
            io.puts ""
            io.puts "imports:"
            if lm = luster_manifest
              io.puts "  luster_manifests:"
              io.puts "    - #{lm}"
            end
            if cm = chime_manifest
              io.puts "  chime_manifests:"
              io.puts "    - #{cm}"
            end
            if fp = facet_pipeline
              io.puts "  facet_pipelines:"
              io.puts "    - #{fp}"
            end
            if fb = facet_budget
              io.puts "  facet_budgets:"
              io.puts "    - #{fb}"
            end
          end

          io.puts <<-YAML

            profiles:
              dev:
                pipelines:
                  "*":
                    options:
                      compress: false
                      lod_tiers: null
                godot:
                  prune_orphans: false
              release:
                pipelines:
                  "*":
                    options:
                      compress: true
                      strict: true
                godot:
                  enforce_imports_on_build: true
                  prune_orphans: true
                  strict_imports: true

            pipelines:
            YAML

          unless luster_manifest
            io.puts <<-YAML
                - name: textures
                  provider: luster.pbr
                  source: textures
                  output: assets/textures
                  options:
                    max_size: 2048
                    format: png
                    emit_material: true
                  budgets:
                    max_size: 2048
                    require_pot: true
              YAML
          end

          io.puts <<-YAML
              - name: models
                provider: facet.3d
                source: models
                output: assets/models
                match: ["**/*.glb", "**/*.gltf"]
                options:
                  dedup: true
                  weld: true
                  tangents: true
                  max_texture_size: 2048
                  format: webp
                  lossless_data: true
                budgets:
                  deep: true
                  max_triangles: "50k"
                  max_draw_calls: 20
                  require_pow2: true
            YAML

          if src = sprite_source
            io.puts <<-YAML
                - name: #{src}_sprites
                  provider: strata.sprite
                  source: #{src}
                  output: assets/#{src}
                  options:
                    format: png
                    trim: true
                    bleed: true
                  budgets:
                    require_lossless: true
              YAML
          else
            io.puts <<-YAML
                # - name: ui_sprites
                #   provider: strata.sprite
                #   source: ui
                #   output: assets/ui
                #   options:
                #     format: png
                #     trim: true
                #     bleed: true
                #   budgets:
                #     require_lossless: true
              YAML
          end

          io.puts <<-YAML
              # - name: sprite_atlas
              #   provider: strata.atlas
              #   source: sprites
              #   output: assets/atlases
              #   options:
              #     name: atlas
              #     pot: true
              #     emit_godot_atlas: true
            YAML

          unless chime_manifest
            if src = audio_source
              io.puts <<-YAML
                  - name: audio
                    provider: chime.audio
                    source: #{src}
                    output: assets/audio
                    options:
                      format: ogg
                      quality: 0.6
                      target_lufs: -16.0
                    budgets:
                      forbid_clipping: true
                YAML
            else
              io.puts <<-YAML
                  # - name: audio
                  #   provider: chime.audio
                  #   source: audio
                  #   output: assets/audio
                  #   options:
                  #     format: ogg
                  #     quality: 0.6
                  #     target_lufs: -16.0
                  #   budgets:
                  #     forbid_clipping: true
                YAML
            end
          end

          io.puts <<-YAML

            budgets:
              vram_format: bc7
              max_total_vram: "256MB"
              max_total_disk: "512MB"
              forbid_duplicates: true
              forbid_orphan_imports: true

            godot:
              enforce_imports_on_build: true
              prune_orphans: false
              strict_imports: false
            YAML

          if gcfg = godot_import_cfg
            io.puts "  import_config: #{gcfg}"
          end
        end
      end
    end
  end
end
