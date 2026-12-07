require "../spec_helper"

describe Geode::Engine::CacheStore do
  it "stores artifacts, restores missing outputs from blobs, and cleans stale files" do
    with_temp_dir do |dir|
      cache = Geode::Engine::CacheStore.new(File.join(dir, ".geode-cache"))
      out_a = File.join(dir, "out", "a.txt")
      out_b = File.join(dir, "out", "b.txt")
      FileUtils.mkdir_p(File.dirname(out_a))
      File.write(out_a, "cooked-a")
      File.write(out_b, "cooked-b")

      art_a = Geode::Core::Artifact.new(
        path: out_a,
        logical_path: "out/a.txt",
        provider: "exec",
        pipeline: "p",
        sha256: Geode::Engine::CacheStore.hash_file(out_a),
        byte_size: File.size(out_a).to_i64
      )
      key = "abcdef123456"
      cache.store(key, "p:a", [art_a])
      cache.record_outputs({"p:a" => [out_a], "p:b" => [out_b]})

      File.delete(out_a)
      restored = cache.restore_if_valid(key)
      restored.should_not be_nil
      File.read(out_a).should eq("cooked-a")

      active = Set{File.expand_path(out_a)}
      preview = cache.clean(clean_cache: false, clean_stale: true, active_outputs: active, dry_run: true)
      preview.stale_files_removed.should eq([File.expand_path(out_b)])
      File.file?(out_b).should be_true

      cleaned = cache.clean(clean_cache: true, clean_stale: true, active_outputs: active, dry_run: false)
      cleaned.cache_entries_removed.should eq(1)
      cleaned.blobs_removed.should eq(1)
      cleaned.stale_files_removed.should eq([File.expand_path(out_b)])
      File.file?(out_b).should be_false
      File.file?(out_a).should be_true
    end
  end
end
