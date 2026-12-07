module Geode
  # Base exception for all Geode pipeline errors.
  class Error < Exception
  end

  # Raised when `geode.yml`, imported configs, or CLI flags are invalid.
  class ConfigError < Error
  end

  # Raised when pipeline planning fails (missing dependencies, cycles, duplicate names).
  class PlanError < Error
  end

  # Raised when a provider fails to discover, cook, or inspect assets.
  class ProviderError < Error
  end

  # Raised when budget, duplicate, or target hygiene checks fail (maps to exit code 2).
  class CheckFailedError < Error
  end
end
