module Geode
  # Abstract asset pipeline provider implemented by built-in shards and external adapters.
  abstract class Provider
    abstract def name : String
    abstract def version : String

    # Scans source inputs for `pipeline` and emits independent `WorkUnit`s.
    abstract def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)

    # Returns a canonical option signature string mixed into the SHA-256 cache key.
    abstract def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String

    # Executes the pure asset cook and returns produced artifacts.
    abstract def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome

    # Audits cooked artifacts (or inputs) against pipeline budgets.
    abstract def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)

    # Extracts normalized telemetry for cooked assets.
    abstract def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
  end
end
