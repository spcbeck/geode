class Geode < Formula
  desc "Unified Crystal asset pipeline orchestrator targeting Godot 4"
  homepage "https://github.com/spcbeck/geode"
  url "https://github.com/spcbeck/geode/archive/refs/tags/v0.3.1.tar.gz"
  sha256 "REPLACE_WITH_RELEASE_TARBALL_SHA256"
  license "MIT"
  head "https://github.com/spcbeck/geode.git", branch: "main"

  depends_on "cmake" => :build
  depends_on "crystal" => :build
  depends_on "libogg"
  depends_on "libvorbis"
  depends_on "mpg123"

  def install
    system "shards", "install", "--production"
    system "shards", "build", "--release", "-Dexecution_context"
    bin.install "bin/geode"
    pkgshare.install "schemas/geode.schema.json"
  end

  test do
    assert_match "geode #{version}", shell_output("#{bin}/geode --version")
  end
end
