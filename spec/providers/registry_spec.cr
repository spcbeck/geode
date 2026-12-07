require "../spec_helper"

private class MockProvider < Geode::Provider
  def name : String
    "mock.tool"
  end

  def version : String
    "0.0.1"
  end

  def discover(pipeline : Geode::Manifest::PipelineEntry, ctx : Geode::Core::BuildContext) : Array(Geode::Core::WorkUnit)
    [] of Geode::Core::WorkUnit
  end

  def fingerprint(unit : Geode::Core::WorkUnit, ctx : Geode::Core::BuildContext) : String
    "mock"
  end

  def cook(unit : Geode::Core::WorkUnit, ctx : Geode::Core::BuildContext) : Geode::Core::CookOutcome
    Geode::Core::CookOutcome.new(unit_id: unit.id, artifacts: [] of Geode::Core::Artifact)
  end

  def check(unit : Geode::Core::WorkUnit, ctx : Geode::Core::BuildContext) : Array(Geode::Core::Diagnostic)
    [] of Geode::Core::Diagnostic
  end

  def inspect(unit : Geode::Core::WorkUnit, ctx : Geode::Core::BuildContext) : Array(Geode::Core::AssetRecord)
    [] of Geode::Core::AssetRecord
  end
end

describe Geode::Providers::Registry do
  it "registers and fetches providers, and raises ConfigError on unknown providers" do
    registry = Geode::Providers::Registry.new
    registry.register(MockProvider.new)

    registry.registered?("mock.tool").should be_true
    registry.names.should eq(["mock.tool"])
    registry.fetch("mock.tool").version.should eq("0.0.1")

    expect_raises(Geode::ConfigError, /Unknown provider 'missing'/) do
      registry.fetch("missing")
    end
  end
end
