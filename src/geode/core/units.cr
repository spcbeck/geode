module Geode
  module Core
    # Shared unit parsing and path-matching helpers.
    module Units
      # Parses a byte size from an integer or suffixed string (`B`, `KB`/`K`, `MB`/`M`, `GB`/`G`).
      def self.parse_bytes(val : String | Int64) : Int64
        if val.is_a?(Int64)
          raise ConfigError.new("Byte size cannot be negative: #{val}") if val < 0
          return val
        end

        raw = val.strip
        raise ConfigError.new("Byte size string cannot be empty") if raw.empty?

        if match = /\A(\d+(?:\.\d+)?)\s*([a-zA-Z]*)\z/.match(raw)
          num = match[1].to_f64
          unit = match[2].downcase
          mult = case unit
                 when "", "b"          then 1.0
                 when "k", "kb", "kib" then 1024.0
                 when "m", "mb", "mib" then 1024.0 * 1024.0
                 when "g", "gb", "gib" then 1024.0 * 1024.0 * 1024.0
                 else
                   raise ConfigError.new("Unknown byte unit '#{match[2]}' in '#{val}'")
                 end
          return (num * mult).round.to_i64
        end

        raise ConfigError.new("Invalid byte size '#{val}'")
      end

      # Parses a count from an integer or suffixed string (`k`, `m`, e.g. `"50k"` -> `50_000`).
      def self.parse_count(val : String | Int64) : Int64
        if val.is_a?(Int64)
          raise ConfigError.new("Count cannot be negative: #{val}") if val < 0
          return val
        end

        raw = val.strip
        raise ConfigError.new("Count string cannot be empty") if raw.empty?

        if match = /\A(\d+(?:\.\d+)?)\s*([a-zA-Z]*)\z/.match(raw)
          num = match[1].to_f64
          unit = match[2].downcase
          mult = case unit
                 when ""  then 1.0
                 when "k" then 1_000.0
                 when "m" then 1_000_000.0
                 else
                   raise ConfigError.new("Unknown count unit '#{match[2]}' in '#{val}'")
                 end
          return (num * mult).round.to_i64
        end

        raise ConfigError.new("Invalid count '#{val}'")
      end

      # Parses a positive duration string (`s`/`sec`, `m`/`min`, `h`/`hr`, `d`/`day`, `w`/`wk`).
      def self.parse_duration(val : String) : Time::Span
        raw = val.strip
        raise ConfigError.new("Duration string cannot be empty") if raw.empty?

        if match = /\A(\d+(?:\.\d+)?)\s*([a-zA-Z]+)\z/.match(raw)
          num = match[1].to_f64
          raise ConfigError.new("Duration must be positive: '#{val}'") if num <= 0.0
          unit = match[2].downcase
          seconds = case unit
                    when "s", "sec", "secs", "second", "seconds" then num
                    when "m", "min", "mins", "minute", "minutes" then num * 60.0
                    when "h", "hr", "hrs", "hour", "hours"       then num * 3600.0
                    when "d", "day", "days"                      then num * 86_400.0
                    when "w", "wk", "wks", "week", "weeks"       then num * 604_800.0
                    else
                      raise ConfigError.new("Unknown duration unit '#{match[2]}' in '#{val}' (expected s, m, h, d, or w)")
                    end
          return Time::Span.new(nanoseconds: (seconds * 1_000_000_000.0).round.to_i64)
        end

        raise ConfigError.new("Invalid duration '#{val}' (expected e.g. 30m, 24h, 7d, 2w)")
      end

      @@glob_cache = Hash(String, Regex).new
      @@glob_mutex = Sync::Mutex.new

      # Matches a glob pattern (`*`, `**`, `?`) against a path using `/` separators.
      def self.glob_match?(pattern : String, path : String) : Bool
        norm_pattern = pattern.gsub('\\', '/')
        norm_path = path.gsub('\\', '/')

        regex = @@glob_mutex.synchronize { @@glob_cache[norm_pattern]? }
        unless regex
          regex_str = String.build do |io|
            io << "\\A"
            i = 0
            chars = norm_pattern.chars
            while i < chars.size
              ch = chars[i]
              if ch == '*'
                if i + 1 < chars.size && chars[i + 1] == '*'
                  if i + 2 < chars.size && chars[i + 2] == '/'
                    io << "(?:.*/)?"
                    i += 3
                  else
                    io << ".*"
                    i += 2
                  end
                else
                  io << "[^/]*"
                  i += 1
                end
              elsif ch == '?'
                io << "[^/]"
                i += 1
              else
                io << Regex.escape(ch.to_s)
                i += 1
              end
            end
            io << "\\z"
          end
          compiled = Regex.new(regex_str)
          regex = @@glob_mutex.synchronize { @@glob_cache[norm_pattern] ||= compiled }
        end

        regex.matches?(norm_path)
      end
    end
  end
end
