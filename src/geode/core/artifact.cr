require "json"

module Geode
  module Core
    # Describes a single cooked output file produced by a provider.
    struct Artifact
      include JSON::Serializable

      getter path : String
      getter logical_path : String
      getter provider : String
      getter pipeline : String
      getter sha256 : String
      getter byte_size : Int64
      getter kind : String

      def initialize(
        @path : String,
        @logical_path : String,
        @provider : String,
        @pipeline : String,
        @sha256 : String,
        @byte_size : Int64,
        @kind : String = "asset",
      )
      end
    end
  end
end
