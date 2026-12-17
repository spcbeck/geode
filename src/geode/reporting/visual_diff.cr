require "facet"
require "json"
require "luster"
require "path"
require "random/secure"
require "strata"

module Geode
  module Reporting
    # Options controlling perceptual visual diffing and threshold gates.
    struct VisualDiffOptions
      getter pixel_threshold : UInt8
      getter bg_tolerance : UInt8
      getter gain : Float64
      getter heatmap_dir : String?
      getter montage_path : String?
      getter montage_max_pairs : Int32
      getter min_ssim : Float64?
      getter min_fg_ssim : Float64?
      getter max_changed_percent : Float64?
      getter max_fg_changed_percent : Float64?
      getter max_mae : Float64?
      getter? include_unchanged : Bool

      def initialize(
        @pixel_threshold : UInt8 = 8_u8,
        @bg_tolerance : UInt8 = 8_u8,
        @gain : Float64 = 4.0,
        @heatmap_dir : String? = nil,
        @montage_path : String? = nil,
        @montage_max_pairs : Int32 = 24,
        @min_ssim : Float64? = nil,
        @min_fg_ssim : Float64? = nil,
        @max_changed_percent : Float64? = nil,
        @max_fg_changed_percent : Float64? = nil,
        @max_mae : Float64? = nil,
        @include_unchanged : Bool = false,
      )
      end

      def to_img_diff_options(heatmap_path : String? = nil) : Facet::ImgDiff::Options
        Facet::ImgDiff::Options.new(
          pixel_threshold: @pixel_threshold,
          bg_tolerance: @bg_tolerance,
          gain: @gain,
          heatmap_path: heatmap_path,
          min_ssim: @min_ssim,
          min_fg_ssim: @min_fg_ssim,
          max_changed_percent: @max_changed_percent,
          max_fg_changed_percent: @max_fg_changed_percent,
          max_mae: @max_mae
        )
      end
    end

    # Per-asset (or per-atlas-sprite) perceptual comparison result.
    struct VisualDiffItem
      include JSON::Serializable

      getter name : String
      getter kind : String
      getter pipeline : String
      getter provider : String
      getter width : Int32
      getter height : Int32
      getter? resized : Bool
      getter ssim : Float64
      getter fg_ssim : Float64
      getter psnr_db : Float64
      getter mae : Float64
      getter fg_mae : Float64
      getter rmse : Float64
      getter changed_percent : Float64
      getter fg_changed_percent : Float64
      getter max_delta : Int32
      getter? passed : Bool
      getter failures : Array(String)
      @[JSON::Field(emit_null: false)]
      getter heatmap : String? = nil

      def initialize(
        @name : String,
        @kind : String,
        @pipeline : String,
        @provider : String,
        @width : Int32,
        @height : Int32,
        @resized : Bool,
        @ssim : Float64,
        @fg_ssim : Float64,
        @psnr_db : Float64,
        @mae : Float64,
        @fg_mae : Float64,
        @rmse : Float64,
        @changed_percent : Float64,
        @fg_changed_percent : Float64,
        @max_delta : Int32,
        @passed : Bool,
        @failures : Array(String) = [] of String,
        @heatmap : String? = nil,
      )
      end
    end

    # Aggregate perceptual visual diff report attached to `DiffReport#visual`.
    struct VisualDiffSummary
      include JSON::Serializable

      getter baseline_source : String
      getter compared_count : Int32
      getter identical_count : Int32
      getter changed_count : Int32
      getter failed_count : Int32
      getter skipped_count : Int32
      getter atlas_sprites_compared : Int32
      getter atlas_sprites_added : Int32
      getter atlas_sprites_removed : Int32
      getter min_ssim : Float64
      getter min_fg_ssim : Float64
      getter min_psnr_db : Float64
      getter max_mae : Float64
      getter max_changed_percent : Float64
      getter max_fg_changed_percent : Float64
      getter? passed : Bool
      @[JSON::Field(emit_null: false)]
      getter montage : String? = nil
      getter items : Array(VisualDiffItem)

      def initialize(
        @baseline_source : String,
        @compared_count : Int32,
        @identical_count : Int32,
        @changed_count : Int32,
        @failed_count : Int32,
        @skipped_count : Int32,
        @atlas_sprites_compared : Int32,
        @atlas_sprites_added : Int32,
        @atlas_sprites_removed : Int32,
        @min_ssim : Float64,
        @min_fg_ssim : Float64,
        @min_psnr_db : Float64,
        @max_mae : Float64,
        @max_changed_percent : Float64,
        @max_fg_changed_percent : Float64,
        @passed : Bool,
        @items : Array(VisualDiffItem),
        @montage : String? = nil,
      )
      end
    end

    # Reads baseline asset bytes from either a cooked directory or a git ref.
    class VisualBaseline
      getter label : String

      def initialize(@label : String, @dir_root : String? = nil, @git_ref : String? = nil, @git_root : String? = nil)
      end

      def self.from_dir(dir : String) : VisualBaseline
        expanded = File.expand_path(dir)
        unless Dir.exists?(expanded)
          raise ConfigError.new("Baseline directory not found: #{expanded}")
        end
        new(label: "dir:#{expanded}", dir_root: expanded)
      end

      def self.from_git(git_ref : String, res_root : String, base_dir : String) : VisualBaseline
        probe_dir = Dir.exists?(res_root) ? res_root : base_dir
        root_out = IO::Memory.new
        root_err = IO::Memory.new
        status = Process.run("git", ["-C", probe_dir, "rev-parse", "--show-toplevel"], output: root_out, error: root_err)
        unless status.success?
          detail = root_err.to_s.strip
          raise ConfigError.new("Failed to locate git repository at '#{probe_dir}': #{detail}")
        end
        git_root = File.realpath(root_out.to_s.strip)
        new(label: "git:#{git_ref}", git_ref: git_ref, git_root: git_root)
      end

      def read_bytes(current_abs_path : String, ctx : Core::BuildContext) : Bytes?
        if dir = @dir_root
          rel = Providers::Helpers.relative_posix(current_abs_path, ctx.res_root)
          return if rel.empty? || rel.starts_with?("..") || Path[rel].absolute?
          candidate = File.join(dir, rel)
          return unless File.file?(candidate)
          return File.open(candidate, "rb", &.getb_to_end)
        end

        if (ref = @git_ref) && (groot = @git_root)
          abs_file = File.expand_path(current_abs_path)
          rel = Path[abs_file].relative_to(groot).to_s.gsub('\\', '/')
          if rel.starts_with?("..")
            parent_real = File.realpath(File.dirname(abs_file))
            real_file = File.join(parent_real, File.basename(abs_file))
            rel = Path[real_file].relative_to(groot).to_s.gsub('\\', '/')
          end
          return if rel.empty? || rel.starts_with?("..") || Path[rel].absolute?

          show_out = IO::Memory.new
          show_err = IO::Memory.new
          status = Process.run("git", ["-C", groot, "show", "#{ref}:#{rel}"], output: show_out, error: show_err)
          return unless status.success?
          return show_out.to_slice.dup
        end

        nil
      rescue File::Error
        nil
      end
    end

    # Runs perceptual SSIM/PSNR/MAE visual diffing, sprite-by-sprite atlas comparison,
    # heatmap export, and triptych montage generation.
    module VisualDiff
      IMAGE_EXTS = Set{".png", ".webp", ".jpg", ".jpeg", ".tga", ".bmp", ".hdr", ".ktx2", ".dds"}

      private class DirectImageTask
        getter name : String
        getter pipeline : String
        getter provider : String
        getter before_label : String
        getter after_label : String
        getter filename : String
        getter before_bytes : Bytes
        getter after_bytes : Bytes
        getter heatmap_path : String?

        def initialize(
          @name : String,
          @pipeline : String,
          @provider : String,
          @before_label : String,
          @after_label : String,
          @filename : String,
          @before_bytes : Bytes,
          @after_bytes : Bytes,
          @heatmap_path : String?,
        )
        end
      end

      private class AtlasSpriteTask
        getter name : String
        getter pipeline : String
        getter provider : String
        getter before_label : String
        getter after_label : String
        getter before_rgba : Facet::NativeImage::DecodedRGBA
        getter after_rgba : Facet::NativeImage::DecodedRGBA
        getter heatmap_path : String?

        def initialize(
          @name : String,
          @pipeline : String,
          @provider : String,
          @before_label : String,
          @after_label : String,
          @before_rgba : Facet::NativeImage::DecodedRGBA,
          @after_rgba : Facet::NativeImage::DecodedRGBA,
          @heatmap_path : String?,
        )
        end
      end

      private alias DiffTask = DirectImageTask | AtlasSpriteTask

      private struct TaskOutcome
        getter item : VisualDiffItem?
        getter before_rgba : Facet::NativeImage::DecodedRGBA?
        getter after_rgba : Facet::NativeImage::DecodedRGBA?
        getter? skipped : Bool

        def initialize(
          @item : VisualDiffItem? = nil,
          @before_rgba : Facet::NativeImage::DecodedRGBA? = nil,
          @after_rgba : Facet::NativeImage::DecodedRGBA? = nil,
          @skipped : Bool = false,
        )
        end
      end

      def self.run(
        plan : Engine::BuildPlan,
        current : InventorySnapshot,
        ctx : Core::BuildContext,
        baseline : VisualBaseline,
        options : VisualDiffOptions = VisualDiffOptions.new,
      ) : VisualDiffSummary
        covered_atlas_pages = Set(String).new
        pending_tasks = [] of DiffTask

        identical_count = 0
        skipped_count = 0
        atlas_sprites_compared = 0
        atlas_sprites_added = 0
        atlas_sprites_removed = 0

        used_heat_paths = Set(String).new
        heatmap_dir = options.heatmap_dir.try { |dir| File.expand_path(dir) }
        if hdir = heatmap_dir
          Providers::Helpers.ensure_dir(hdir)
        end

        plan.all_units.each do |unit|
          next if unit.pipeline.staging?
          next unless unit.provider_name == "strata.atlas"
          atlas_name = unit.meta["atlas_name"]? || next
          manifest_abs = File.join(unit.output_dir, "#{atlas_name}.json")
          next unless File.file?(manifest_abs)

          before_manifest_bytes = baseline.read_bytes(manifest_abs, ctx)
          next unless before_manifest_bytes

          before_manifest = parse_pack_manifest(String.new(before_manifest_bytes))
          after_manifest = parse_pack_manifest(File.read(manifest_abs))
          next unless before_manifest && after_manifest

          after_manifest.pages.each do |page|
            page_abs = File.expand_path(page.path, unit.output_dir)
            covered_atlas_pages << page_abs
          end

          before_by_name = {} of String => Strata::SpriteEntry
          before_manifest.sprites.each { |sprite| before_by_name[sprite.name] = sprite }
          after_by_name = {} of String => Strata::SpriteEntry
          after_manifest.sprites.each { |sprite| after_by_name[sprite.name] = sprite }

          before_by_name.each_key do |sprite_name|
            atlas_sprites_removed += 1 unless after_by_name.has_key?(sprite_name)
          end
          after_by_name.each_key do |sprite_name|
            atlas_sprites_added += 1 unless before_by_name.has_key?(sprite_name)
          end

          before_pages = {} of Int32 => Facet::NativeImage::DecodedRGBA?
          after_pages = {} of Int32 => Facet::NativeImage::DecodedRGBA?
          manifest_logical = ctx.logical_path(manifest_abs)

          after_by_name.keys.sort!.each do |sprite_name|
            b_entry = before_by_name[sprite_name]?
            next unless b_entry
            a_entry = after_by_name[sprite_name]

            b_page_rgba = load_atlas_page_rgba(before_pages, before_manifest, b_entry.page, unit.output_dir, baseline, ctx, from_baseline: true)
            a_page_rgba = load_atlas_page_rgba(after_pages, after_manifest, a_entry.page, unit.output_dir, baseline, ctx, from_baseline: false)
            unless b_page_rgba && a_page_rgba
              skipped_count += 1
              next
            end

            b_sprite = extract_atlas_sprite(b_page_rgba, b_entry)
            a_sprite = extract_atlas_sprite(a_page_rgba, a_entry)
            atlas_sprites_compared += 1

            item_name = "#{manifest_logical}##{sprite_name}"
            if !options.include_unchanged? && b_sprite.width == a_sprite.width && b_sprite.height == a_sprite.height && b_sprite.pixels == a_sprite.pixels
              identical_count += 1
              next
            end

            heat_path = allocate_heatmap_path(heatmap_dir, item_name, used_heat_paths)
            pending_tasks << AtlasSpriteTask.new(
              name: item_name,
              pipeline: unit.pipeline.name,
              provider: unit.provider_name,
              before_label: "#{baseline.label}:#{item_name}",
              after_label: item_name,
              before_rgba: b_sprite,
              after_rgba: a_sprite,
              heatmap_path: heat_path
            )
          end
        end

        current.assets.each do |rec|
          ext = File.extname(rec.path).downcase
          next unless IMAGE_EXTS.includes?(ext)
          next unless File.file?(rec.path)
          abs_path = File.expand_path(rec.path)
          next if covered_atlas_pages.includes?(abs_path)

          before_bytes = baseline.read_bytes(abs_path, ctx)
          unless before_bytes
            skipped_count += 1
            next
          end

          after_bytes = File.open(abs_path, "rb", &.getb_to_end)
          if !options.include_unchanged? && before_bytes == after_bytes
            identical_count += 1
            next
          end

          heat_path = allocate_heatmap_path(heatmap_dir, rec.logical_path, used_heat_paths)
          pending_tasks << DirectImageTask.new(
            name: rec.logical_path,
            pipeline: rec.pipeline,
            provider: rec.provider,
            before_label: "#{baseline.label}:#{rec.logical_path}",
            after_label: rec.logical_path,
            filename: rec.path,
            before_bytes: before_bytes,
            after_bytes: after_bytes,
            heatmap_path: heat_path
          )
        end

        keep_rgba = !options.montage_path.nil?
        outcomes = Engine::Parallel.map(pending_tasks, ctx.jobs) do |task|
          execute_task(task, options, keep_rgba)
        end

        items = [] of VisualDiffItem
        pair_buffers = {} of String => {Facet::NativeImage::DecodedRGBA, Facet::NativeImage::DecodedRGBA}
        changed_count = 0
        failed_count = 0

        outcomes.each do |outcome|
          if outcome.skipped?
            skipped_count += 1
            next
          end
          item = outcome.item
          next unless item

          is_identical_pixels = item.max_delta == 0 && !item.resized?
          if is_identical_pixels && !options.include_unchanged?
            identical_count += 1
            next
          end

          if is_identical_pixels
            identical_count += 1
          else
            changed_count += 1
          end
          failed_count += 1 unless item.passed?
          items << item

          if keep_rgba && !is_identical_pixels
            if (b_buf = outcome.before_rgba) && (a_buf = outcome.after_rgba)
              pair_buffers[item.name] = {b_buf, a_buf}
            end
          end
        end

        items.sort_by! do |item|
          {item.passed? ? 1 : 0, item.fg_ssim, item.ssim, -item.changed_percent, item.name}
        end

        compared_count = identical_count + changed_count
        min_ssim = 1.0
        min_fg_ssim = 1.0
        min_psnr = 100.0
        max_mae = 0.0
        max_chg = 0.0
        max_fg_chg = 0.0

        if !items.empty?
          min_ssim = items.min_of(&.ssim)
          min_fg_ssim = items.min_of(&.fg_ssim)
          min_psnr = items.min_of(&.psnr_db)
          max_mae = items.max_of(&.mae)
          max_chg = items.max_of(&.changed_percent)
          max_fg_chg = items.max_of(&.fg_changed_percent)
        end

        montage_out : String? = nil
        if (m_dest = options.montage_path) && changed_count > 0
          montage_pairs = items.reject { |item| item.max_delta == 0 && !item.resized? }
          montage_out = build_montage(
            File.expand_path(m_dest),
            montage_pairs,
            pair_buffers,
            options,
            failed_count: failed_count,
            changed_count: changed_count
          )
        end

        VisualDiffSummary.new(
          baseline_source: baseline.label,
          compared_count: compared_count,
          identical_count: identical_count,
          changed_count: changed_count,
          failed_count: failed_count,
          skipped_count: skipped_count,
          atlas_sprites_compared: atlas_sprites_compared,
          atlas_sprites_added: atlas_sprites_added,
          atlas_sprites_removed: atlas_sprites_removed,
          min_ssim: min_ssim,
          min_fg_ssim: min_fg_ssim,
          min_psnr_db: min_psnr,
          max_mae: max_mae,
          max_changed_percent: max_chg,
          max_fg_changed_percent: max_fg_chg,
          passed: failed_count == 0,
          items: items,
          montage: montage_out
        )
      end

      private def self.execute_task(
        task : DiffTask,
        options : VisualDiffOptions,
        keep_rgba : Bool,
      ) : TaskOutcome
        kind : String
        rgba_a : Facet::NativeImage::DecodedRGBA?
        rgba_b : Facet::NativeImage::DecodedRGBA?

        case task
        when DirectImageTask
          kind = "image"
          rgba_a = decode_rgba(task.before_bytes, task.filename)
          rgba_b = decode_rgba(task.after_bytes, task.filename)
        when AtlasSpriteTask
          kind = "atlas_sprite"
          rgba_a = task.before_rgba
          rgba_b = task.after_rgba
        else
          return TaskOutcome.new(skipped: true)
        end

        unless rgba_a && rgba_b
          return TaskOutcome.new(skipped: true)
        end

        heat_path = task.heatmap_path
        img_opts = options.to_img_diff_options(heat_path)
        report, heat_img = Facet::ImgDiff.compare_rgba(
          rgba_a,
          rgba_b,
          task.before_label,
          task.after_label,
          img_opts,
          generate_heatmap: !heat_path.nil?
        )

        emitted_heat : String? = nil
        if (dest = heat_path) && (h_img = heat_img)
          is_identical = report.max_delta == 0 && !report.resized?
          if !is_identical || options.include_unchanged?
            png_bytes = Facet::NativeImage.encode_png(h_img)
            atomic_write_bytes(dest, png_bytes)
            emitted_heat = dest
          end
        end

        item = VisualDiffItem.new(
          name: task.name,
          kind: kind,
          pipeline: task.pipeline,
          provider: task.provider,
          width: report.width,
          height: report.height,
          resized: report.resized?,
          ssim: report.ssim,
          fg_ssim: report.fg_ssim,
          psnr_db: report.psnr_db,
          mae: report.mae,
          fg_mae: report.fg_mae,
          rmse: report.rmse,
          changed_percent: report.changed_percent,
          fg_changed_percent: report.fg_changed_percent,
          max_delta: report.max_delta,
          passed: report.passed?,
          failures: report.failures,
          heatmap: emitted_heat
        )

        TaskOutcome.new(
          item: item,
          before_rgba: keep_rgba ? rgba_a : nil,
          after_rgba: keep_rgba ? rgba_b : nil,
          skipped: false
        )
      end

      def self.decode_rgba(bytes : Bytes, filename : String) : Facet::NativeImage::DecodedRGBA?
        if native = Facet::NativeImage.decode_rgba(bytes)
          return native
        end

        ext = File.extname(filename).downcase
        img = if ext == ".ktx2" || ext == ".dds"
                Luster.decode_container(bytes, filename: filename).base_image
              else
                Luster.decode(bytes, filename: filename)
              end
        luster_to_rgba(img)
      rescue Luster::Error | Facet::Error | ArgumentError
        nil
      end

      private def self.luster_to_rgba(img : Luster::Image) : Facet::NativeImage::DecodedRGBA
        total = img.width * img.height
        rgba = Bytes.new(total.to_i64 * 4_i64)
        if img.color_space.hdr?
          pix = img.pixels
          i = 0
          while i < total
            off = i * 4
            3.times do |ch_idx|
              val = Math.max(0.0_f32, pix[off + ch_idx])
              mapped = val / (1.0_f32 + val)
              rgba[off + ch_idx] = Luster::ColorSpace.linear_to_srgb_u8(mapped)
            end
            alpha = pix[off + 3].clamp(0.0_f32, 1.0_f32)
            rgba[off + 3] = (alpha * 255.0_f32 + 0.5_f32).to_i32.clamp(0, 255).to_u8
            i += 1
          end
        else
          Luster::Codec::Binary.encode_rgba8(img, rgba, img.color_space.srgb?)
        end
        Facet::NativeImage::DecodedRGBA.new(rgba, img.width, img.height)
      end

      private def self.parse_pack_manifest(raw : String) : Strata::Atlas::PackManifest?
        Strata::Atlas::PackManifest.from_json(raw)
      rescue JSON::ParseException | JSON::SerializableError
        nil
      end

      private def self.load_atlas_page_rgba(
        cache : Hash(Int32, Facet::NativeImage::DecodedRGBA?),
        manifest : Strata::Atlas::PackManifest,
        page_idx : Int32,
        unit_output_dir : String,
        baseline : VisualBaseline,
        ctx : Core::BuildContext,
        from_baseline : Bool,
      ) : Facet::NativeImage::DecodedRGBA?
        return cache[page_idx] if cache.has_key?(page_idx)

        page_info = manifest.pages.find { |page| page.index == page_idx } || manifest.pages[page_idx]?
        unless page_info
          cache[page_idx] = nil
          return
        end

        page_abs = File.expand_path(page_info.path, unit_output_dir)
        bytes = if from_baseline
                  baseline.read_bytes(page_abs, ctx)
                else
                  File.file?(page_abs) ? File.open(page_abs, "rb", &.getb_to_end) : nil
                end

        decoded = bytes ? decode_rgba(bytes, page_abs) : nil
        cache[page_idx] = decoded
        decoded
      end

      # Extracts a sprite's logical image from an atlas page, reversing any 90-deg CW
      # rotation applied by `Strata::Transforms::Blit.blit_with_extrude_rgba8` and
      # restoring original canvas trim offsets.
      def self.extract_atlas_sprite(
        page : Facet::NativeImage::DecodedRGBA,
        entry : Strata::SpriteEntry,
      ) : Facet::NativeImage::DecodedRGBA
        reg = entry.region
        pw = page.width
        ph = page.height
        ppix = page.pixels

        sw = entry.rotated? ? reg.h : reg.w
        sh = entry.rotated? ? reg.w : reg.h
        sw = Math.max(1, sw)
        sh = Math.max(1, sh)

        sprite_buf = Bytes.new(sw.to_i64 * sh.to_i64 * 4_i64, 0_u8)
        sy = 0
        while sy < sh
          sx = 0
          while sx < sw
            px = entry.rotated? ? (reg.x + (sh - 1 - sy)) : (reg.x + sx)
            py = entry.rotated? ? (reg.y + sx) : (reg.y + sy)
            if px >= 0 && px < pw && py >= 0 && py < ph
              src_off = (py * pw + px) * 4
              dst_off = (sy * sw + sx) * 4
              sprite_buf[dst_off] = ppix[src_off]
              sprite_buf[dst_off + 1] = ppix[src_off + 1]
              sprite_buf[dst_off + 2] = ppix[src_off + 2]
              sprite_buf[dst_off + 3] = ppix[src_off + 3]
            end
            sx += 1
          end
          sy += 1
        end

        use_orig_canvas = entry.orig_w > 0 &&
                          entry.orig_h > 0 &&
                          (entry.trimmed? || entry.margin_left > 0 || entry.margin_top > 0) &&
                          entry.margin_left >= 0 &&
                          entry.margin_top >= 0 &&
                          entry.margin_left + sw <= entry.orig_w &&
                          entry.margin_top + sh <= entry.orig_h

        return Facet::NativeImage::DecodedRGBA.new(sprite_buf, sw, sh) unless use_orig_canvas

        cw = entry.orig_w
        ch = entry.orig_h
        canvas = Bytes.new(cw.to_i64 * ch.to_i64 * 4_i64, 0_u8)
        row_bytes = sw * 4
        sy = 0
        while sy < sh
          src_off = sy * row_bytes
          dst_off = ((entry.margin_top + sy) * cw + entry.margin_left) * 4
          sprite_buf[src_off, row_bytes].copy_to(canvas + dst_off)
          sy += 1
        end

        Facet::NativeImage::DecodedRGBA.new(canvas, cw, ch)
      end

      private def self.allocate_heatmap_path(
        heatmap_dir : String?,
        logical_name : String,
        used_paths : Set(String),
      ) : String?
        return unless dir = heatmap_dir

        clean = logical_name.lchop("res://").gsub(/[^A-Za-z0-9._-]/, "_").gsub(/^\.+/, "")
        clean = "asset" if clean.empty?
        candidate = File.join(dir, "#{clean}_diff.png")
        suffix = 2
        while used_paths.includes?(File.expand_path(candidate))
          candidate = File.join(dir, "#{clean}_#{suffix}_diff.png")
          suffix += 1
        end
        expanded = File.expand_path(candidate)
        used_paths << expanded
        expanded
      end

      private def self.build_montage(
        dest_path : String,
        items : Array(VisualDiffItem),
        pair_buffers : Hash(String, {Facet::NativeImage::DecodedRGBA, Facet::NativeImage::DecodedRGBA}),
        options : VisualDiffOptions,
        failed_count : Int32,
        changed_count : Int32,
      ) : String?
        max_pairs = Math.max(1, options.montage_max_pairs)
        selected = items.first(max_pairs)
        return if selected.empty?

        tmp_dir = File.join(Dir.tempdir, "geode_montage_#{Random::Secure.hex(6)}")
        FileUtils.mkdir_p(tmp_dir)
        begin
          inputs = [] of String
          labels = [] of String
          max_w = 16
          max_h = 16

          selected.each_with_index do |item, idx|
            pair = pair_buffers[item.name]?
            next unless pair
            b_rgba, a_rgba = pair

            max_w = Math.max(max_w, Math.max(b_rgba.width, a_rgba.width))
            max_h = Math.max(max_h, Math.max(b_rgba.height, a_rgba.height))

            b_path = File.join(tmp_dir, "#{idx}_before.png")
            a_path = File.join(tmp_dir, "#{idx}_after.png")
            File.write(b_path, Facet::NativeImage.encode_png(b_rgba))
            File.write(a_path, Facet::NativeImage.encode_png(a_rgba))

            short_name = short_label(item.name)
            inputs << b_path << a_path
            labels << "BEFORE #{short_name}" << "AFTER #{short_name}"
          end

          return if inputs.empty?

          cell_w = Math.max(16, Math.min(256, max_w))
          cell_h = Math.max(16, Math.min(256, max_h))
          Providers::Helpers.ensure_dir(File.dirname(dest_path))

          montage_opts = Facet::Transforms::MontageOptions.new(
            diff_mode: true,
            diff_options: options.to_img_diff_options,
            title: "GEODE VISUAL DIFF (#{failed_count}/#{changed_count} FAILED)",
            labels: labels,
            tile_width: cell_w,
            tile_height: cell_h
          )
          Facet::Transforms::Montage.build(inputs, dest_path, montage_opts)
          dest_path
        ensure
          FileUtils.rm_rf(tmp_dir)
        end
      end

      private def self.short_label(name : String) : String
        clean = name.lchop("res://").upcase
        clean.size > 24 ? clean[-24..] : clean
      end

      private def self.atomic_write_bytes(dest : String, bytes : Bytes) : Nil
        Providers::Helpers.ensure_dir(File.dirname(dest))
        tmp = "#{dest}.tmp.#{Random::Secure.hex(6)}"
        begin
          File.write(tmp, bytes)
          File.rename(tmp, dest)
        rescue ex
          File.delete?(tmp)
          raise ex
        end
      end
    end
  end
end
