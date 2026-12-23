require "json"

module Geode
  module Manifest
    # Options for scaffolding a starter `geode.yml` via `Initializer.run`.
    struct InitOptions
      getter manifest_path : String
      getter source_root : String
      getter res_root : String?
      getter target : String?
      getter? force : Bool

      def initialize(
        @manifest_path : String = "geode.yml",
        @source_root : String = "./assets_src",
        @res_root : String? = nil,
        @target : String? = nil,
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
      getter detected_pipelines : Array(String) = [] of String

      def initialize(
        @manifest_path : String,
        @target : String,
        @source_root : String,
        @res_root : String,
        @detected_godot : Bool,
        @detected_imports : Array(String),
        @detected_pipelines : Array(String) = [] of String,
      )
      end
    end

    # Scaffolds a starter `geode.yml` with auto-detection for target, source folders, and legacy tool configs.
    module Initializer
      alias DetectedDirs = NamedTuple(
        audio: String?,
        sprite: String?,
        atlas: String?,
        tileset: String?,
        svg: String?,
        sky: String?,
        geo: String?,
        shader: String?,
        lut: String?,
        bake: String?,
        atmo: String?,
        ibl: String?,
        vol: String?,
      )

      def self.run(options : InitOptions = InitOptions.new) : InitReport
        dest = File.expand_path(options.manifest_path)
        if File.exists?(dest) && !options.force?
          raise ConfigError.new("Manifest already exists at '#{dest}' (pass --force to overwrite)")
        end

        target_name = if raw_target = options.target
                        Targets.resolve(raw_target).name
                      else
                        "godot4"
                      end

        base_dir = File.dirname(dest)
        source_root_abs = File.expand_path(options.source_root, base_dir)
        res_root, detected_godot = detect_res_root(base_dir, options.res_root, target_name)
        detected_uproject = target_name == "ue5" ? detect_uproject(base_dir) : nil
        detected_imports = [] of String

        dirs : DetectedDirs = {
          audio:   first_existing_dir(source_root_abs, ["audio"]),
          sprite:  first_existing_dir(source_root_abs, ["ui", "sprites"]),
          atlas:   first_existing_dir(source_root_abs, ["atlases"]),
          tileset: first_existing_dir(source_root_abs, ["tilesets", "tiles"]),
          svg:     first_existing_dir(source_root_abs, ["svg", "icons"]),
          sky:     first_existing_dir(source_root_abs, ["skyboxes", "sky", "hdri"]),
          geo:     first_existing_dir(source_root_abs, ["geo", "crystalline"]),
          shader:  first_existing_dir(source_root_abs, ["shaders"]),
          lut:     first_existing_dir(source_root_abs, ["luts"]),
          bake:    first_existing_dir(source_root_abs, ["procedural"]),
          atmo:    first_existing_dir(source_root_abs, ["atmo"]),
          ibl:     first_existing_dir(source_root_abs, ["ibl"]),
          vol:     first_existing_dir(source_root_abs, ["vol"]),
        }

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

        godot_import_cfg = if target_name == "godot4" && File.file?(File.join(base_dir, "godot_imports.json"))
                             "./godot_imports.json"
                           end
        detected_imports << godot_import_cfg if godot_import_cfg

        detected_pipelines = collect_detected_pipelines(
          luster_manifest: luster_manifest,
          chime_manifest: chime_manifest,
          dirs: dirs
        )

        yaml_content = render_manifest(
          target_name: target_name,
          source_root: options.source_root,
          res_root: res_root,
          luster_manifest: luster_manifest,
          chime_manifest: chime_manifest,
          facet_pipeline: facet_pipeline,
          facet_budget: facet_budget,
          godot_import_cfg: godot_import_cfg,
          detected_uproject: detected_uproject,
          dirs: dirs
        )

        Providers::Helpers.ensure_dir(base_dir)
        File.write(dest, yaml_content)

        InitReport.new(
          manifest_path: dest,
          target: target_name,
          source_root: options.source_root,
          res_root: res_root,
          detected_godot: detected_godot,
          detected_imports: detected_imports,
          detected_pipelines: detected_pipelines
        )
      end

      private def self.first_existing_dir(base : String, candidates : Array(String)) : String?
        candidates.each do |rel|
          return rel if Dir.exists?(File.join(base, rel))
        end
        nil
      end

      private def self.collect_detected_pipelines(
        luster_manifest : String?,
        chime_manifest : String?,
        dirs : DetectedDirs,
      ) : Array(String)
        providers = [] of String
        providers << "luster.pbr" unless luster_manifest
        providers << "crystalline.geo" if dirs[:geo]
        providers << "facet.3d"
        providers << "luster.sky" if dirs[:sky]
        providers << "strata.sprite" if dirs[:sprite]
        providers << "strata.atlas" if dirs[:atlas]
        providers << "strata.tileset" if dirs[:tileset]
        providers << "strata.svg" if dirs[:svg]
        providers << "chime.audio" if dirs[:audio] && chime_manifest.nil?
        providers << "prism.shader" if dirs[:shader]
        providers << "prism.lut" if dirs[:lut]
        providers << "prism.bake" if dirs[:bake]
        providers << "prism.atmo" if dirs[:atmo]
        providers << "prism.ibl" if dirs[:ibl]
        providers << "prism.vol" if dirs[:vol]
        providers.uniq!
        providers
      end

      private def self.detect_uproject(base_dir : String) : String?
        Dir.glob(File.join(base_dir, "*.uproject")).sort!.first?.try { |uproj_path| "./#{File.basename(uproj_path)}" } ||
          Dir.glob(File.join(File.expand_path("..", base_dir), "*.uproject")).sort!.first?.try { |uproj_path| "../#{File.basename(uproj_path)}" }
      end

      private def self.detect_res_root(base_dir : String, explicit : String?, target_name : String) : {String, Bool}
        if exp = explicit
          has_proj = target_name == "godot4" && File.file?(File.join(File.expand_path(exp, base_dir), "project.godot"))
          return {exp, has_proj}
        end

        if target_name == "ue5"
          return {"./ArtStaging", false}
        end

        unless target_name == "godot4"
          return {"./dist", false}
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
        target_name : String,
        source_root : String,
        res_root : String,
        luster_manifest : String?,
        chime_manifest : String?,
        facet_pipeline : String?,
        facet_budget : String?,
        godot_import_cfg : String?,
        detected_uproject : String?,
        dirs : DetectedDirs,
      ) : String
        is_godot = target_name == "godot4"
        is_web = target_name == "web"
        is_ue5 = target_name == "ue5"
        audio_source = dirs[:audio]
        sprite_source = dirs[:sprite]

        String.build do |io|
          io.puts "version: 1"
          io.puts "target: #{target_name}"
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
            YAML

          if is_godot
            io.puts <<-YAML
                  godot:
                    prune_orphans: false
              YAML
          end

          io.puts <<-YAML
              release:
                pipelines:
                  "*":
                    options:
                      strict: true
            YAML

          if is_godot
            io.puts <<-YAML
                  godot:
                    enforce_imports_on_build: true
                    prune_orphans: true
                    strict_imports: true
              YAML
          end

          io.puts ""
          io.puts "pipelines:"

          unless luster_manifest
            tex_format = is_web ? "webp" : "png"
            io.puts <<-YAML
                - name: textures
                  provider: luster.pbr
                  source: textures
                  output: assets/textures
                  options:
                    max_size: 2048
                    format: #{tex_format}
              YAML
            io.puts "      emit_material: true" if is_godot
            io.puts <<-YAML
                  budgets:
                    max_size: 2048
                    require_pot: true
              YAML
          end

          if geo_src = dirs[:geo]
            io.puts <<-YAML
                - name: procedural_geo
                  provider: crystalline.geo
                  source: #{geo_src}
                  output: assets/models_geo
                  options:
                    emit_uv2: true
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

          if sky_src = dirs[:sky]
            sky_format = is_web ? "png" : "ktx2"
            io.puts <<-YAML
                - name: skyboxes
                  provider: luster.sky
                  source: #{sky_src}
                  output: assets/skyboxes
                  options:
                    format: #{sky_format}
                    face_size: 512
              YAML
          end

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

          if atlas_src = dirs[:atlas]
            io.puts <<-YAML
                - name: sprite_atlas
                  provider: strata.atlas
                  source: #{atlas_src}
                  output: assets/atlases
                  options:
                    name: atlas
                    pot: true
              YAML
            io.puts "      emit_godot_atlas: true" if is_godot
          else
            io.puts <<-YAML
                # - name: sprite_atlas
                #   provider: strata.atlas
                #   source: sprites
                #   output: assets/atlases
                #   options:
                #     name: atlas
                #     pot: true
              YAML
            io.puts "  #     emit_godot_atlas: true" if is_godot
          end

          if ts_src = dirs[:tileset]
            io.puts <<-YAML
                - name: tilesets
                  provider: strata.tileset
                  source: #{ts_src}
                  output: assets/tilesets
                  options:
                    name: tileset
                    format: png
              YAML
          end

          if svg_src = dirs[:svg]
            io.puts <<-YAML
                - name: svg_icons
                  provider: strata.svg
                  source: #{svg_src}
                  output: assets/svg
                  options:
                    format: png
                    scale: 2.0
              YAML
          end

          unless chime_manifest
            if is_ue5
              if src = audio_source
                io.puts <<-YAML
                    - name: audio
                      provider: chime.audio
                      source: #{src}
                      output: assets/audio
                      options:
                        format: wav
                        sample_rate: 48000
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
                    #     format: wav
                    #     sample_rate: 48000
                    #     target_lufs: -16.0
                    #   budgets:
                    #     forbid_clipping: true
                  YAML
              end
            elsif src = audio_source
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

          if sh_src = dirs[:shader]
            io.puts <<-YAML
                - name: shaders
                  provider: prism.shader
                  source: #{sh_src}
                  output: assets/shaders
                  options:
                    strip_dead_helpers: true
              YAML
          end

          if lut_src = dirs[:lut]
            io.puts <<-YAML
                - name: luts
                  provider: prism.lut
                  source: #{lut_src}
                  output: assets/luts
                  options:
                    format: png
              YAML
          end

          if bake_src = dirs[:bake]
            io.puts <<-YAML
                - name: procedural_textures
                  provider: prism.bake
                  source: #{bake_src}
                  output: assets/procedural
                  options:
                    format: png
              YAML
          end

          if atmo_src = dirs[:atmo]
            io.puts <<-YAML
                - name: atmosphere
                  provider: prism.atmo
                  source: #{atmo_src}
                  output: assets/atmo
                  options:
                    format: hdr
              YAML
          end

          if ibl_src = dirs[:ibl]
            io.puts <<-YAML
                - name: ibl
                  provider: prism.ibl
                  source: #{ibl_src}
                  output: assets/ibl
                  options:
                    format: hdr
              YAML
          end

          if vol_src = dirs[:vol]
            io.puts <<-YAML
                - name: volumetric_fog
                  provider: prism.vol
                  source: #{vol_src}
                  output: assets/vol
                  options:
                    format: png
              YAML
          end

          vram_fmt = is_web ? "etc2" : "bc7"
          max_vram = is_web ? "128MB" : "256MB"
          max_disk = is_web ? "256MB" : "512MB"

          io.puts <<-YAML

            budgets:
              vram_format: #{vram_fmt}
              max_total_vram: "#{max_vram}"
              max_total_disk: "#{max_disk}"
              forbid_duplicates: true
            YAML

          if is_godot
            io.puts "  forbid_orphan_imports: true"
            io.puts <<-YAML

              godot:
                enforce_imports_on_build: true
                prune_orphans: false
                strict_imports: false
              YAML

            if gcfg = godot_import_cfg
              io.puts "  import_config: #{gcfg}"
            end
          elsif is_web
            io.puts <<-YAML

              web:
                emit_manifest: asset-manifest.json
                content_hash_filenames: true
                check_stale_files: true
              YAML
          elsif is_ue5
            io.puts ""
            io.puts "ue5:"
            if uproj = detected_uproject
              io.puts "  uproject: #{uproj}"
            end
            io.puts <<-YAML
                game_mount_prefix: /Game/Imported
                emit_import_manifest: ue5_import_manifest.json
                emit_sync_script: ue5_sync.py
                enforce_naming: false
                max_path_length: 240
              YAML
          end
        end
      end
    end
  end
end
