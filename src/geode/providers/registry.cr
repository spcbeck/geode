module Geode
  module Providers
    # Maps provider identifiers (e.g. `"facet.3d"`, `"luster.pbr"`, `"exec"`) to `Provider` instances.
    class Registry
      def initialize
        @providers = {} of String => Provider
      end

      def register(provider : Provider) : Nil
        @providers[provider.name] = provider
      end

      def fetch(name : String) : Provider
        @providers[name]? || raise ConfigError.new("Unknown provider '#{name}' (registered: #{names.join(", ")})")
      end

      def fetch?(name : String) : Provider?
        @providers[name]?
      end

      def all : Array(Provider)
        @providers.values
      end

      def registered?(name : String) : Bool
        @providers.has_key?(name)
      end

      def names : Array(String)
        @providers.keys.sort!
      end
    end
  end
end
