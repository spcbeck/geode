require "./spec_helper"

private def extract_first_yaml_fence(markdown_path : String) : String
  content = File.read(markdown_path)
  match = content.match(/```yaml\r?\n(.*?)\r?\n```/m)
  raise "No fenced yaml block found in #{markdown_path}" unless match
  match[1]
end

describe "Phase 7: Experimental watch-list exec recipes" do
  recipes_dir = File.expand_path(File.join(__DIR__, "..", "docs", "recipes"))

  it "ships valid geode.yml manifests for NVIDIA NTC, Khronos Slang, and IAMF 2.0" do
    File.file?(File.join(recipes_dir, "README.md")).should be_true

    [
      {"nvidia-ntc.md", "release"},
      {"khronos-slang.md", "web"},
      {"iamf-spatial-audio.md", nil},
    ].each do |filename, profile_name|
      md_path = File.join(recipes_dir, filename)
      File.file?(md_path).should be_true
      yaml_text = extract_first_yaml_fence(md_path)

      with_temp_dir do |dir|
        manifest_path = File.join(dir, "geode.yml")
        File.write(manifest_path, yaml_text)

        cfg = Geode::Manifest::Loader.load(manifest_path)
        exec_pipe = cfg.pipelines.find! { |pipe| pipe.provider == "exec" }
        exec_pipe.option_string("cook_cmd").should_not be_nil
        exec_pipe.option_string("output_ext").should_not be_nil

        if prof = profile_name
          prof_cfg = Geode::Manifest::Loader.load(manifest_path, profile: prof)
          prof_pipe = prof_cfg.pipelines.find! { |pipe| pipe.provider == "exec" }
          prof_pipe.option_string("cook_cmd").should_not be_nil
        end
      end
    end
  end
end
