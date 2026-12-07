module Geode
  module Targets
    # Engine-agnostic filesystem target with no `.import` or project-specific sidecar handling.
    class Generic < Target
      def name : String
        "generic"
      end

      def validate_project(ctx : Core::BuildContext) : Array(Core::Diagnostic)
        [] of Core::Diagnostic
      end

      def post_build(ctx : Core::BuildContext, cooked : Array(Core::Artifact)) : TargetBuildReport
        TargetBuildReport.new
      end

      def audit(ctx : Core::BuildContext, strict : Bool) : Array(Core::Diagnostic)
        [] of Core::Diagnostic
      end
    end
  end
end
