module Geode
  module Targets
    # Resolves a target name from `geode.yml` into a `Target` instance.
    def self.resolve(name : String) : Target
      case name.strip.downcase
      when "godot4"  then Godot4.new
      when "generic" then Generic.new
      else
        raise ConfigError.new("Unsupported target '#{name}' (expected godot4 or generic)")
      end
    end
  end
end
