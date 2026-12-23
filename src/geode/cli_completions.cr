module Geode
  module CLI
    # Generates shell completion scripts for `geode` (`bash`, `zsh`, `fish`).
    module Completions
      record CommandSpec,
        name : String,
        summary : String,
        flags : Array(String)

      GLOBAL_FLAGS = ["-m", "--manifest", "-v", "--version", "-h", "--help"]
      TARGETS      = ["godot4", "ue5", "web", "generic"]
      SHELLS       = ["bash", "zsh", "fish"]

      COMMANDS = [
        CommandSpec.new("init", "Scaffold a starter geode.yml", ["--source-root", "--res-root", "--target", "--force", "--json", "--help"]),
        CommandSpec.new("build", "Plan and cook pipelines", ["--profile", "--only", "--tag", "--group", "--include-deps", "-f", "--filter", "--output-root", "--cow", "--force", "--dry-run", "--keep-going", "--strict", "--sync-godot", "--godot-bin", "--sync-ue5", "--ue5-editor-cmd", "--emit-script-only", "--no-seed-imports", "--verbose", "-q", "--quiet", "-j", "--jobs", "--json", "--help"]),
        CommandSpec.new("sync", "One-shot Godot 4 or UE5 build, sync, and check", ["--profile", "--only", "--tag", "--group", "--include-deps", "-f", "--filter", "--output-root", "--godot-bin", "--ue5-editor-cmd", "--emit-script-only", "--no-build", "--no-check", "--no-seed-imports", "--prune-orphans", "--force", "--keep-going", "--strict", "--dry-run", "--verbose", "-q", "--quiet", "-j", "--jobs", "--json", "--help"]),
        CommandSpec.new("check", "Validate asset and target budgets", ["--profile", "--only", "--tag", "--group", "--include-deps", "-f", "--filter", "--output-root", "--strict", "-j", "--jobs", "--json", "--help"]),
        CommandSpec.new("inspect", "Summarize cooked asset metrics", ["--profile", "--only", "--tag", "--group", "--include-deps", "-f", "--filter", "--output-root", "--snapshot", "-j", "--jobs", "--json", "--help"]),
        CommandSpec.new("diff", "Compare cooked metrics against a snapshot or git ref", ["--profile", "--only", "--tag", "--group", "--include-deps", "-f", "--filter", "--output-root", "--git-ref", "--snapshot-path", "--max-vram-delta", "--max-disk-delta", "--max-triangles-delta", "--max-draw-calls-delta", "--max-audio-ram-delta", "--fail-on-added", "--visual", "--baseline-dir", "--heatmap-dir", "--montage", "--min-ssim", "--min-fg-ssim", "--max-changed-percent", "--max-fg-changed-percent", "--max-mae", "--pixel-threshold", "--gain", "-j", "--jobs", "--json", "--help"]),
        CommandSpec.new("watch", "Watch source_root and geode.yml for changes", ["--profile", "--only", "--tag", "--group", "--include-deps", "--debounce-ms", "--settle-ms", "--max-cycles", "--no-initial-build", "--keep-going", "--clean-stale", "--verbose", "-q", "--quiet", "-j", "--jobs", "--json", "--help"]),
        CommandSpec.new("imports", "Enforce, check, or prune Godot 4 .import files", ["--profile", "--only", "--tag", "--group", "--include-deps", "--output-root", "--check", "--dry-run", "--prune-orphans", "--strict", "--fail-unknown", "--sync-glb-textures", "--no-sync-glb-textures", "-j", "--jobs", "--json", "--help"]),
        CommandSpec.new("audit-unused", "Audit or prune unreferenced extracted GLB textures", ["--profile", "--only", "--tag", "--group", "--include-deps", "--output-root", "--prune", "--dry-run", "--strict", "-j", "--jobs", "--json", "--help"]),
        CommandSpec.new("clean", "Clear or garbage-collect .geode-cache/, staging dirs, or stale outputs", ["--profile", "--cache", "--gc", "--max-age", "--max-size", "--stale", "--staging", "--all", "--output-root", "--dry-run", "--json", "--help"]),
        CommandSpec.new("doctor", "Verify runtime, companion shards, tools, and manifest", ["--profile", "--strict", "--json", "--help"]),
        CommandSpec.new("completions", "Generate shell completions (bash, zsh, fish)", ["--help"]),
      ]

      def self.generate(shell : String) : String
        case shell.strip.downcase
        when "bash" then bash_script
        when "zsh"  then zsh_script
        when "fish" then fish_script
        else
          raise ConfigError.new("Unsupported shell '#{shell}' (expected bash, zsh, or fish)")
        end
      end

      private def self.bash_script : String
        cmd_names = COMMANDS.map(&.name).join(" ")
        cases = COMMANDS.map do |spec|
          flags = (spec.flags + GLOBAL_FLAGS).uniq.join(" ")
          <<-BASH
            #{spec.name})
              COMPREPLY=( $(compgen -W "#{flags}" -- "$cur") )
              return 0
              ;;
            BASH
        end.join("\n")

        <<-BASH
          # bash completion for geode
          _geode_completions() {
            local cur prev cmd i
            COMPREPLY=()
            cur="${COMP_WORDS[COMP_CWORD]}"
            prev="${COMP_WORDS[COMP_CWORD-1]}"

            if [[ "$prev" == "-m" || "$prev" == "--manifest" ]]; then
              COMPREPLY=( $(compgen -f -- "$cur") )
              return 0
            fi

            if [[ "$prev" == "--target" ]]; then
              COMPREPLY=( $(compgen -W "#{TARGETS.join(" ")}" -- "$cur") )
              return 0
            fi

            cmd=""
            i=1
            while [[ $i -lt $COMP_CWORD ]]; do
              case "${COMP_WORDS[$i]}" in
                -m|--manifest)
                  i=$((i + 2))
                  continue
                  ;;
                -*)
                  ;;
                *)
                  cmd="${COMP_WORDS[$i]}"
                  break
                  ;;
              esac
              i=$((i + 1))
            done

            if [[ -z "$cmd" ]]; then
              COMPREPLY=( $(compgen -W "#{cmd_names} #{GLOBAL_FLAGS.join(" ")}" -- "$cur") )
              return 0
            fi

            if [[ "$cmd" == "completions" && "$cur" != -* ]]; then
              COMPREPLY=( $(compgen -W "#{SHELLS.join(" ")}" -- "$cur") )
              return 0
            fi

            case "$cmd" in
          #{cases}
              *)
                ;;
            esac
            return 0
          }

          complete -o default -F _geode_completions geode
          BASH
      end

      private def self.zsh_script : String
        cmd_entries = COMMANDS.map do |spec|
          desc = spec.summary.gsub("'", "'\\''")
          "    '#{spec.name}:#{desc}'"
        end.join("\n")

        subcmd_cases = COMMANDS.map do |spec|
          opts = spec.flags.map do |flag|
            case flag
            when "-m", "--manifest", "--snapshot", "--snapshot-path", "--montage"
              "'#{flag}[path]:file:_files'"
            when "--source-root", "--res-root", "--output-root", "--baseline-dir", "--heatmap-dir"
              "'#{flag}[directory]:dir:_directories'"
            when "--target"
              "'#{flag}[target name]:target:(#{TARGETS.join(" ")})'"
            else
              "'#{flag}'"
            end
          end.join(" ")

          extra_args = spec.name == "completions" ? " '1:shell:(#{SHELLS.join(" ")})'" : " '*:file:_files'"
          <<-ZSH
            #{spec.name})
              _arguments -s #{opts}#{extra_args}
              ;;
            ZSH
        end.join("\n")

        <<-ZSH
          #compdef geode

          _geode_commands() {
            local -a commands
            commands=(
          #{cmd_entries}
            )
            _describe -t commands 'geode command' commands
          }

          _geode() {
            local context state state_descr line
            typeset -A opt_args

            _arguments -C \
              '(-m --manifest)'{-m,--manifest}'[Path to geode.yml]:manifest:_files' \
              '(-v --version)'{-v,--version}'[Print version and exit]' \
              '(-h --help)'{-h,--help}'[Show help message]' \
              '1:command:_geode_commands' \
              '*::arg:->args' && return 0

            case "$state" in
              args)
                case "$line[1]" in
          #{subcmd_cases}
                esac
                ;;
            esac
          }

          _geode "$@"
          ZSH
      end

      private def self.fish_script : String
        lines = ["# fish completion for geode"]
        lines << "complete -c geode -n '__fish_use_subcommand' -s m -l manifest -r -F -d 'Path to geode.yml'"
        lines << "complete -c geode -n '__fish_use_subcommand' -s v -l version -d 'Print version and exit'"
        lines << "complete -c geode -n '__fish_use_subcommand' -s h -l help -d 'Show help message'"

        COMMANDS.each do |spec|
          desc = spec.summary.gsub("'", "\\'")
          lines << "complete -c geode -n '__fish_use_subcommand' -a '#{spec.name}' -d '#{desc}'"

          spec.flags.each do |flag|
            if flag.starts_with?("--")
              long_name = flag.lchop("--")
              extra = case flag
                      when "--target"
                        " -x -a '#{TARGETS.join(" ")}'"
                      when "--source-root", "--res-root", "--output-root", "--snapshot", "--snapshot-path", "--baseline-dir", "--heatmap-dir", "--montage"
                        " -r"
                      when "--profile", "--only", "--tag", "--group", "--jobs", "--debounce-ms", "--settle-ms", "--max-cycles", "--git-ref", "--max-vram-delta", "--max-disk-delta", "--max-triangles-delta", "--max-draw-calls-delta", "--max-audio-ram-delta", "--min-ssim", "--min-fg-ssim", "--max-changed-percent", "--max-fg-changed-percent", "--max-mae", "--pixel-threshold", "--gain"
                        " -r"
                      else
                        ""
                      end
              lines << "complete -c geode -n '__fish_seen_subcommand_from #{spec.name}' -l #{long_name}#{extra}"
            elsif flag.starts_with?("-")
              short_name = flag.lchop("-")
              lines << "complete -c geode -n '__fish_seen_subcommand_from #{spec.name}' -s #{short_name}"
            end
          end
        end

        lines << "complete -c geode -n '__fish_seen_subcommand_from completions' -x -a '#{SHELLS.join(" ")}'"
        lines.join("\n") + "\n"
      end
    end
  end
end
