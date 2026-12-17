module Geode
  module Core
    # Atomic unit of asset processing discovered by a provider for a pipeline.
    struct WorkUnit
      getter id : String
      getter pipeline : Manifest::PipelineEntry
      getter provider_name : String
      getter inputs : Array(String)
      getter output_dir : String
      getter expected_outputs : Array(String)
      getter depends_on_pipelines : Array(String)
      getter meta : Hash(String, String)

      def initialize(
        @id : String,
        @pipeline : Manifest::PipelineEntry,
        @provider_name : String,
        @inputs : Array(String),
        @output_dir : String,
        @expected_outputs : Array(String) = [] of String,
        @depends_on_pipelines : Array(String) = [] of String,
        @meta : Hash(String, String) = {} of String => String,
      )
      end
    end

    # Result of executing (or restoring from cache) a single `WorkUnit`.
    struct CookOutcome
      getter unit_id : String
      getter artifacts : Array(Artifact)
      getter warnings : Array(Diagnostic)
      getter? cached : Bool
      getter duration_ms : Float64
      getter cache_key : String?

      def initialize(
        @unit_id : String,
        @artifacts : Array(Artifact),
        @warnings : Array(Diagnostic) = [] of Diagnostic,
        @cached : Bool = false,
        @duration_ms : Float64 = 0.0,
        @cache_key : String? = nil,
      )
      end
    end
  end
end
