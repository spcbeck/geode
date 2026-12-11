class Geode < Formula
  desc "Unified Crystal asset pipeline orchestrator for facet, crystalline, luster, chime, strata, prism, and Godot 4"
  homepage "https://github.com/spcbeck/geode"
  url "https://github.com/spcbeck/geode/archive/refs/tags/v0.10.0-rc.3.tar.gz"
  sha256 "REPLACE_WITH_RELEASE_TARBALL_SHA256"
  license "MIT"
  head "https://github.com/spcbeck/geode.git", branch: "main"

  depends_on "cmake" => :build
  depends_on "crystal" => :build
  depends_on "pkg-config" => :build
  depends_on "lame"
  depends_on "libogg"
  depends_on "libvorbis"
  depends_on "mpg123"
  depends_on "webp"

  def install
    system "shards", "install", "--production"
    system "shards", "build", "--release", "-Dexecution_context"
    bin.install "bin/geode"
    pkgshare.install "schemas/geode.schema.json"
    generate_completions_from_executable(bin/"geode", "completions")
  end

  test do
    assert_match "geode #{version}", shell_output("#{bin}/geode --version")
    assert_match "geode_version", shell_output("#{bin}/geode doctor --json")
    assert_match "#compdef geode", shell_output("#{bin}/geode completions zsh")
  end
end
