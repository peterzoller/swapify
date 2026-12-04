class Swapify < Formula
  desc "Hot reload for coding agents on iOS and macOS"
  homepage "https://github.com/tornikegomareli/swapify"
  url "https://github.com/tornikegomareli/swapify/archive/refs/tags/v0.5.0.tar.gz"
  sha256 "82e286e032264d0b2496bd57842607dc2b25bde3cc0a635c4b851a61fc110865"
  license "MIT"
  head "https://github.com/tornikegomareli/swapify.git", branch: "main"

  depends_on xcode: ["26.0", :build]
  depends_on :macos

  def install
    system "make", "install", "PREFIX=#{prefix}", "SWIFT_FLAGS=--disable-sandbox"
  end

  test do
    assert_match version.to_s.delete_prefix("HEAD-"), shell_output("#{bin}/swapify --version") if build.stable?
    assert_path_exists lib/"swapify/SwapifyAgent.dylib"
    assert_path_exists lib/"swapify/SwapifyAgent-iphoneos.dylib"
    assert_path_exists lib/"swapify/SwapifyAgent-macos.dylib"
    assert_match "No swapify.json", shell_output("#{bin}/swapify doctor 2>&1", 1)
  end
end
