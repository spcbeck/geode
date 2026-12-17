require "spec"
require "../../scripts/sync_subpackages_lib"

private def make_dep(name : String, current : String) : SyncSubpackages::SubpackageDep
  SyncSubpackages::SubpackageDep.new(
    name,
    "spcbeck/#{name}",
    SemanticVersion.parse(current),
    "~> #{current}",
  )
end

describe SyncSubpackages do
  describe ".satisfies_constraint?" do
    it "handles ~> X.Y.Z constraints" do
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.0"), "~> 0.11.0").should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.5"), "~> 0.11.0").should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.12.0"), "~> 0.11.0").should be_false
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.10.9"), "~> 0.11.0").should be_false
    end

    it "handles ~> X.Y constraints" do
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.0"), "~> 0.11").should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.12.3"), "~> 0.11").should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("1.0.0"), "~> 0.11").should be_false
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.10.0"), "~> 0.11").should be_false
    end

    it "handles compound and comparison operators" do
      compound = ">= 0.11.0, < 1.0.0"
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.0"), compound).should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.12.0"), compound).should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("1.0.0"), compound).should be_false
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.10.0"), compound).should be_false

      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.1"), "0.11.1").should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.2"), "0.11.1").should be_false
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.2"), "!= 0.11.1").should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.1"), "!= 0.11.1").should be_false
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.1"), "<= 0.11.1").should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.2"), "<= 0.11.1").should be_false
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.2"), "> 0.11.1").should be_true
      SyncSubpackages.satisfies_constraint?(SemanticVersion.parse("0.11.1"), "> 0.11.1").should be_false
    end
  end

  describe ".resolve_compatible_updates" do
    it "holds back luster minor bump when strata and prism pin ~> 0.11.0 while allowing facet bump" do
      deps = [
        make_dep("facet", "0.7.0"),
        make_dep("luster", "0.11.0"),
        make_dep("strata", "0.7.0"),
        make_dep("prism", "0.5.0"),
      ]
      latest = {
        "facet"  => SemanticVersion.parse("0.7.1"),
        "luster" => SemanticVersion.parse("0.12.0"),
        "strata" => SemanticVersion.parse("0.7.0"),
        "prism"  => SemanticVersion.parse("0.5.0"),
      }

      report = SyncSubpackages.resolve_compatible_updates(deps, latest) do |dep, _|
        case dep.name
        when "strata", "prism"
          {"luster" => "~> 0.11.0"}
        else
          {} of String => String
        end
      end

      report.existing_conflicts.should be_empty

      by_name = report.results.index_by(&.dep.name)
      by_name["facet"].updated?.should be_true
      by_name["facet"].selected.should eq(SemanticVersion.parse("0.7.1"))

      luster = by_name["luster"]
      luster.updated?.should be_false
      luster.held_back?.should be_true
      luster.selected.should eq(SemanticVersion.parse("0.11.0"))
      luster.reasons.should eq([
        "blocked by prism 0.5.0 (requires luster ~> 0.11.0)",
        "blocked by strata 0.7.0 (requires luster ~> 0.11.0)",
      ])
    end

    it "cascades holdbacks across passes when only one dependent updated to ~> 0.12.0" do
      deps = [
        make_dep("luster", "0.11.0"),
        make_dep("strata", "0.7.0"),
        make_dep("prism", "0.5.0"),
      ]
      latest = {
        "luster" => SemanticVersion.parse("0.12.0"),
        "strata" => SemanticVersion.parse("0.8.0"),
        "prism"  => SemanticVersion.parse("0.5.0"),
      }

      report = SyncSubpackages.resolve_compatible_updates(deps, latest) do |dep, ver|
        case {dep.name, ver.to_s}
        when {"strata", "0.8.0"}
          {"luster" => "~> 0.12.0"}
        when {"strata", "0.7.0"}, {"prism", "0.5.0"}
          {"luster" => "~> 0.11.0"}
        else
          {} of String => String
        end
      end

      report.existing_conflicts.should be_empty

      by_name = report.results.index_by(&.dep.name)
      by_name["luster"].held_back?.should be_true
      by_name["luster"].selected.should eq(SemanticVersion.parse("0.11.0"))
      by_name["strata"].held_back?.should be_true
      by_name["strata"].selected.should eq(SemanticVersion.parse("0.7.0"))
      by_name["strata"].reasons.should eq([
        "requires luster ~> 0.12.0 (selected luster 0.11.0)",
      ])
    end

    it "updates luster, strata, and prism together once both dependents require ~> 0.12.0" do
      deps = [
        make_dep("luster", "0.11.0"),
        make_dep("strata", "0.7.0"),
        make_dep("prism", "0.5.0"),
      ]
      latest = {
        "luster" => SemanticVersion.parse("0.12.0"),
        "strata" => SemanticVersion.parse("0.8.0"),
        "prism"  => SemanticVersion.parse("0.6.0"),
      }

      report = SyncSubpackages.resolve_compatible_updates(deps, latest) do |dep, ver|
        case {dep.name, ver.to_s}
        when {"strata", "0.8.0"}, {"prism", "0.6.0"}
          {"luster" => "~> 0.12.0"}
        when {"strata", "0.7.0"}, {"prism", "0.5.0"}
          {"luster" => "~> 0.11.0"}
        else
          {} of String => String
        end
      end

      report.existing_conflicts.should be_empty

      by_name = report.results.index_by(&.dep.name)
      by_name["luster"].updated?.should be_true
      by_name["luster"].selected.should eq(SemanticVersion.parse("0.12.0"))
      by_name["strata"].updated?.should be_true
      by_name["strata"].selected.should eq(SemanticVersion.parse("0.8.0"))
      by_name["prism"].updated?.should be_true
      by_name["prism"].selected.should eq(SemanticVersion.parse("0.6.0"))
    end

    it "allows luster patch bump while dependents still require ~> 0.11.0" do
      deps = [
        make_dep("luster", "0.11.0"),
        make_dep("strata", "0.7.0"),
        make_dep("prism", "0.5.0"),
      ]
      latest = {
        "luster" => SemanticVersion.parse("0.11.1"),
        "strata" => SemanticVersion.parse("0.7.0"),
        "prism"  => SemanticVersion.parse("0.5.0"),
      }

      report = SyncSubpackages.resolve_compatible_updates(deps, latest) do |dep, _|
        case dep.name
        when "strata", "prism"
          {"luster" => "~> 0.11.0"}
        else
          {} of String => String
        end
      end

      report.existing_conflicts.should be_empty

      luster = report.results.first
      luster.updated?.should be_true
      luster.held_back?.should be_false
      luster.selected.should eq(SemanticVersion.parse("0.11.1"))
    end

    it "reports existing conflicts when current shard.yml constraints are already incompatible" do
      deps = [
        make_dep("luster", "0.12.0"),
        make_dep("strata", "0.7.0"),
      ]
      latest = {
        "luster" => SemanticVersion.parse("0.12.0"),
        "strata" => SemanticVersion.parse("0.7.0"),
      }

      report = SyncSubpackages.resolve_compatible_updates(deps, latest) do |dep, _|
        dep.name == "strata" ? {"luster" => "~> 0.11.0"} : ({} of String => String)
      end

      report.existing_conflicts.should eq([
        "strata 0.7.0 requires luster ~> 0.11.0 (current luster 0.12.0)",
      ])
    end
  end
end
