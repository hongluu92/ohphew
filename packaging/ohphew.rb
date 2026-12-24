# Homebrew formula. It belongs into the tap, hongluu92/homebrew-tap, and is kept here with the source.
class Ohphew < Formula
  desc "Undo button for when AI agents wipe your folders"
  homepage "https://github.com/hongluu92/ohphew"
  url "https://github.com/hongluu92/ohphew/archive/refs/tags/v0.4.1.tar.gz"
  sha256 "454439fa70c3ee32a76cdff9dce069c0f48cdce0328136efa52b4233052db5e5"
  license "MIT"

  depends_on macos: :ventura
  uses_from_macos "swift" => :build

  def install
    ENV["SWIFT_FLAGS"] = "--disable-sandbox"
    system "scripts/make-app.sh"
    prefix.install "dist/OhPhew.app"
    inreplace "packaging/ohphew.sh", "@APP@", opt_prefix/"OhPhew.app"
    bin.install "packaging/ohphew.sh" => "ohphew"
  end

  def caveats
    <<~EOS
      Start the app with:
        ohphew ui
      It is put into ~/Applications. To remove it later, quit it and delete it there.
      Its history is in ~/Library/Application Support/OhPhew.
    EOS
  end

  test do
    ENV["OHPHEW_HOME"] = testpath/"store"
    (testpath/"work/photo.jpg").write "precious"
    system bin/"ohphew", "start", testpath/"work"
    rm testpath/"work/photo.jpg"
    system bin/"ohphew", "restore", "--all"
    assert_equal "precious", (testpath/"work/photo.jpg").read
  end
end
