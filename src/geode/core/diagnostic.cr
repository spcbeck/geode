require "json"

module Geode
  module Core
    # Severity level for pipeline, budget, and target diagnostics.
    enum Severity
      Info
      Warning
      Error

      def to_s(io : IO) : Nil
        io << label
      end

      def label : String
        case self
        when Info    then "info"
        when Warning then "warning"
        when Error   then "error"
        else              "error"
        end
      end

      def self.parse(str : String) : Severity
        case str.strip.downcase
        when "info"            then Info
        when "warn", "warning" then Warning
        when "err", "error"    then Error
        else
          raise ConfigError.new("Unknown diagnostic severity '#{str}'")
        end
      end

      def to_json(json : JSON::Builder) : Nil
        json.string(label)
      end

      def self.new(pull : JSON::PullParser) : Severity
        parse(pull.read_string)
      end
    end

    # Unified warning, error, or budget violation emitted by providers or targets.
    struct Diagnostic
      include JSON::Serializable

      getter severity : Severity
      getter provider : String
      getter pipeline : String
      getter path : String
      getter rule : String
      getter message : String

      def initialize(
        @severity : Severity,
        @provider : String,
        @pipeline : String,
        @path : String,
        @rule : String,
        @message : String,
      )
      end

      def error? : Bool
        @severity.error?
      end

      def warning? : Bool
        @severity.warning?
      end
    end
  end
end
